import AVFoundation
import Foundation
import Speech
import SwiftUI

/// Native Apple Speech (SFSpeechRecognizer) + Voice Readout (AVSpeechSynthesizer)
/// delivering Skydive-style hold-to-talk, live streaming transcript, barge-in, and hands-free result speech.
@MainActor
final class VoiceSpeechController: NSObject, ObservableObject {
    @Published var isListening: Bool = false
    @Published var liveTranscript: String = ""
    @Published var audioLevel: CGFloat = 0.0
    @Published var errorMessage: String = ""
    @Published var voiceReplyEnabled: Bool {
        didSet {
            UserDefaults.standard.set(voiceReplyEnabled, forKey: "myremote_voice_reply_enabled_v1")
            if !voiceReplyEnabled {
                stopSpeaking()
            }
        }
    }

    private let recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer()
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let synthesizer = AVSpeechSynthesizer()
    private var activeSessionID = UUID()

    override init() {
        if UserDefaults.standard.object(forKey: "myremote_voice_reply_enabled_v1") == nil {
            self.voiceReplyEnabled = true
        } else {
            self.voiceReplyEnabled = UserDefaults.standard.bool(forKey: "myremote_voice_reply_enabled_v1")
        }
        super.init()
    }

    // MARK: - Permissions

    func ensurePermissions() async -> Bool {
        let speechOK: Bool = await withCheckedContinuation { cont in
            let current = SFSpeechRecognizer.authorizationStatus()
            if current == .authorized {
                cont.resume(returning: true)
                return
            }
            if current == .denied || current == .restricted {
                cont.resume(returning: false)
                return
            }
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
        guard speechOK else {
            errorMessage = "请在系统设置开启「语音识别」权限"
            return false
        }

        let micOK: Bool = await withCheckedContinuation { cont in
            let session = AVAudioSession.sharedInstance()
            switch session.recordPermission {
            case .granted:
                cont.resume(returning: true)
            case .denied:
                cont.resume(returning: false)
            case .undetermined:
                session.requestRecordPermission { granted in
                    cont.resume(returning: granted)
                }
            @unknown default:
                cont.resume(returning: false)
            }
        }
        guard micOK else {
            errorMessage = "请在系统设置开启「麦克风」权限"
            return false
        }
        return true
    }

    // MARK: - Hold-to-Talk Live Recognition

    func startListening() {
        stopSpeaking() // True barge-in: immediately silence ongoing readout when user starts speaking
        errorMessage = ""
        liveTranscript = ""
        audioLevel = 0.05

        let sessionToken = UUID()
        activeSessionID = sessionToken

        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await self.ensurePermissions()
            guard ok, self.activeSessionID == sessionToken else {
                self.isListening = false
                return
            }
            self.beginAudioEngineRecognition(sessionToken: sessionToken)
        }
    }

    private func beginAudioEngineRecognition(sessionToken: UUID) {
        teardownAudioEngineOnly()

        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "语音识别服务暂不可用"
            isListening = false
            return
        }

        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth, .duckOthers])
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            errorMessage = "无法启动麦克风：\(error.localizedDescription)"
            isListening = false
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if #available(iOS 16.0, *) {
            request.addsPunctuation = true
        }
        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            request.append(buffer)
            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frameLen = Int(buffer.frameLength)
            guard frameLen > 0 else { return }
            var sum: Float = 0
            for i in 0..<frameLen {
                let s = channelData[i]
                sum += s * s
            }
            let rms = sqrt(sum / Float(frameLen))
            let normalized = min(1.0, max(0.06, CGFloat(rms * 10.5)))
            DispatchQueue.main.async {
                guard let self, self.isListening else { return }
                self.audioLevel = self.audioLevel * 0.45 + normalized * 0.55
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
            isListening = true
        } catch {
            teardownAudioEngineOnly()
            errorMessage = "录音启动失败"
            isListening = false
            return
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, err in
            DispatchQueue.main.async {
                guard let self, self.activeSessionID == sessionToken else { return }
                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        self.liveTranscript = text
                    }
                }
                if err != nil && !self.isListening {
                    self.teardownAudioEngineOnly()
                }
            }
        }
    }

    func finishListening(cancelled: Bool) -> String {
        activeSessionID = UUID()
        let captured = cancelled ? "" : liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        isListening = false
        audioLevel = 0
        teardownAudioEngineOnly()
        restorePlaybackAudioSession()
        liveTranscript = ""
        return captured
    }

    private func teardownAudioEngineOnly() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func restorePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Concise Hands-Free Voice Result Readout (TTS)

    func speakResult(_ rawText: String) {
        guard voiceReplyEnabled, !isListening else { return }
        let cleaned = rawText
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "\n", with: "，")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        let concise = cleaned.count > 72 ? String(cleaned.prefix(70)) + "…" : cleaned
        stopSpeaking()
        restorePlaybackAudioSession()

        let utterance = AVSpeechUtterance(string: concise)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = 0.53
        utterance.pitchMultiplier = 1.02
        utterance.volume = 0.92
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
}
