import AVFoundation
import Foundation
import Speech
import SwiftUI

// MARK: - Non-Isolated CoreAudio / Speech Pipeline
// CRITICAL: Must NEVER be @MainActor!
// On iOS 18+ / Swift 6 runtime, closures created inside @MainActor methods inherit @MainActor isolation
// and crash immediately (SIGTRAP / dispatch_assert_queue_fail) when CoreAudio's IOThread or Speech's XPC
// queue invokes them off the main thread. Keeping AVAudioEngine, installTap, recognitionTask, and TCC
// permission callbacks strictly inside this non-isolated helper eliminates 100% of those crashes.

private final class SafeSpeechAudioPipeline: @unchecked Sendable {
    private let lock = NSLock()
    private let pipelineQueue = DispatchQueue(label: "com.myremote.speech.audio.pipeline", qos: .userInitiated)

    private var engine: AVAudioEngine?
    private weak var tappedNode: AVAudioInputNode?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var activeToken: UUID = UUID()
    private var lastLevelDispatchTime: CFAbsoluteTime = 0
    private var configObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?

    private let recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer()

    struct Callbacks: Sendable {
        let onStarted: @Sendable (UUID) -> Void
        let onLevel: @Sendable (UUID, CGFloat) -> Void
        let onTranscript: @Sendable (UUID, String, Bool) -> Void
        let onError: @Sendable (UUID, String, Bool) -> Void // (token, message, recoverable)
        let onAudioConfigChanged: @Sendable (UUID) -> Void
    }

    static func requestSpeechPermission(_ completion: @escaping @Sendable (Bool) -> Void) {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current == .authorized {
            completion(true)
            return
        }
        if current == .denied || current == .restricted {
            completion(false)
            return
        }
        SFSpeechRecognizer.requestAuthorization { status in
            completion(status == .authorized)
        }
    }

    static func requestMicrophonePermission(_ completion: @escaping @Sendable (Bool) -> Void) {
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted:
            completion(true)
        case .denied:
            completion(false)
        case .undetermined:
            session.requestRecordPermission { granted in
                completion(granted)
            }
        @unknown default:
            completion(false)
        }
    }

    func start(token: UUID, callbacks: Callbacks) {
        pipelineQueue.async { [weak self] in
            guard let self else { return }
            self.stopLocked()

            self.lock.lock()
            self.activeToken = token
            self.lock.unlock()

            guard let recognizer = self.recognizer, recognizer.isAvailable else {
                callbacks.onError(token, "语音识别服务暂不可用，请检查网络或系统听写设置", false)
                return
            }

            // 1. Configure & activate AVAudioSession BEFORE creating AVAudioEngine!
            // Accessing AVAudioEngine.inputNode before .playAndRecord is active caches a 0Hz/0ch format and crashes installTap.
            let audioSession = AVAudioSession.sharedInstance()
            do {
                try audioSession.setCategory(
                    .playAndRecord,
                    mode: .default,
                    options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers]
                )
                try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
            } catch {
                callbacks.onError(token, "无法启动麦克风：\(error.localizedDescription)", false)
                return
            }

            guard audioSession.isInputAvailable else {
                callbacks.onError(token, "当前设备没有可用的麦克风输入", false)
                return
            }

            // 2. Always construct a brand-new AVAudioEngine per session so stale hardware graphs can never poison format validation.
            let newEngine = AVAudioEngine()
            let inputNode = newEngine.inputNode
            let hwFormat = inputNode.inputFormat(forBus: 0)
            let outFormat = inputNode.outputFormat(forBus: 0)

            // Guard strictly against 0Hz / 0ch formats (which otherwise throw an uncatchable ObjC NSException in installTap!)
            guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
                  outFormat.sampleRate > 0, outFormat.channelCount > 0 else {
                callbacks.onError(token, "音频路由正在切换，请稍候重试", true)
                return
            }

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if #available(iOS 16.0, *) {
                request.addsPunctuation = true
            }

            // 3. Install tap with format: nil (uses the node's native hardware format safely) inside a strictly non-isolated closure.
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self, weak request] buffer, _ in
                guard buffer.frameLength > 0, buffer.format.sampleRate > 0, buffer.format.channelCount > 0 else { return }
                request?.append(buffer)
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                guard now - self.lastLevelDispatchTime >= 0.075 else { return }
                self.lastLevelDispatchTime = now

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
                callbacks.onLevel(token, normalized)
            }

            // 4. Observe audio engine route/config changes & interruptions cleanly so AirPods/Bluetooth switches never crash.
            let cfgObs = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: newEngine,
                queue: nil
            ) { [weak self] _ in
                guard let self, self.isCurrentToken(token) else { return }
                callbacks.onAudioConfigChanged(token)
            }
            let intObs = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: audioSession,
                queue: nil
            ) { [weak self] note in
                guard let self, self.isCurrentToken(token) else { return }
                if let typeVal = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                   let type = AVAudioSession.InterruptionType(rawValue: typeVal),
                   type == .began {
                    callbacks.onAudioConfigChanged(token)
                }
            }

            newEngine.prepare()
            do {
                try newEngine.start()
            } catch {
                NotificationCenter.default.removeObserver(cfgObs)
                NotificationCenter.default.removeObserver(intObs)
                inputNode.removeTap(onBus: 0)
                newEngine.stop()
                request.endAudio()
                callbacks.onError(token, "录音引擎启动失败：\(error.localizedDescription)", true)
                return
            }

            // 5. Start Speech recognition task inside non-isolated context.
            let task = recognizer.recognitionTask(with: request) { [weak self] result, err in
                guard let self, self.isCurrentToken(token) else { return }
                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    callbacks.onTranscript(token, text, result.isFinal)
                }
                if let err {
                    callbacks.onError(token, err.localizedDescription, true)
                }
            }

            self.lock.lock()
            if self.activeToken != token {
                self.lock.unlock()
                NotificationCenter.default.removeObserver(cfgObs)
                NotificationCenter.default.removeObserver(intObs)
                task.cancel()
                inputNode.removeTap(onBus: 0)
                newEngine.stop()
                request.endAudio()
                return
            }
            self.engine = newEngine
            self.tappedNode = inputNode
            self.recognitionRequest = request
            self.recognitionTask = task
            self.configObserver = cfgObs
            self.interruptionObserver = intObs
            self.lock.unlock()

            callbacks.onStarted(token)
        }
    }

    func stop(restorePlayback: Bool) {
        pipelineQueue.async { [weak self] in
            guard let self else { return }
            self.stopLocked()
            if restorePlayback {
                let session = AVAudioSession.sharedInstance()
                try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try? session.setActive(true, options: .notifyOthersOnDeactivation)
            }
        }
    }

    private func isCurrentToken(_ token: UUID) -> Bool {
        lock.lock()
        let ok = (activeToken == token)
        lock.unlock()
        return ok
    }

    private func stopLocked() {
        lock.lock()
        activeToken = UUID()
        let eng = engine
        let node = tappedNode
        let req = recognitionRequest
        let task = recognitionTask
        let cfgObs = configObserver
        let intObs = interruptionObserver
        engine = nil
        tappedNode = nil
        recognitionRequest = nil
        recognitionTask = nil
        configObserver = nil
        interruptionObserver = nil
        lock.unlock()

        if let cfgObs { NotificationCenter.default.removeObserver(cfgObs) }
        if let intObs { NotificationCenter.default.removeObserver(intObs) }
        if let eng {
            if eng.isRunning {
                eng.stop()
            }
            node?.removeTap(onBus: 0)
            eng.reset()
        }
        req?.endAudio()
        task?.cancel()
    }

    deinit {
        stopLocked()
    }
}

// MARK: - MainActor SwiftUI Voice Controller

/// Native Apple Speech (SFSpeechRecognizer) + Voice Readout (AVSpeechSynthesizer)
/// delivering Skydive-style Hold-to-Talk, Hands-Free Live Voice Mode (VAD auto-commit),
/// 0ms local emergency stop keywords, barge-in, and concise voice readout.
@MainActor
final class VoiceSpeechController: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var isListening: Bool = false
    @Published var isLiveVoiceMode: Bool = false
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

    /// Invoked in Live Voice Mode when user finishes a sentence (VAD silence pause).
    var onLiveUtteranceCommitted: ((String) -> Void)?
    /// Invoked immediately (0ms) if user says an emergency stop phrase like "停" / "别动" / "停止".
    var onEmergencyStopSpoken: (() -> Void)?

    private let pipeline = SafeSpeechAudioPipeline()
    private let synthesizer = AVSpeechSynthesizer()
    private var activeSessionID = UUID()

    // Live Voice VAD & anti-echo state
    private var silenceCommitWorkItem: DispatchWorkItem?
    private var pendingRestartWorkItem: DispatchWorkItem?
    private var pausedLiveForTTS: Bool = false
    private var lastEmergencyTriggerAt: Date = .distantPast
    private var lastSpokenMilestoneAt: Date = .distantPast
    private var consecutiveLiveErrors: Int = 0

    override init() {
        if UserDefaults.standard.object(forKey: "myremote_voice_reply_enabled_v1") == nil {
            self.voiceReplyEnabled = true
        } else {
            self.voiceReplyEnabled = UserDefaults.standard.bool(forKey: "myremote_voice_reply_enabled_v1")
        }
        super.init()
        synthesizer.delegate = self
    }

    // MARK: - Permissions (Strictly Non-Isolated Callbacks)

    func ensurePermissions() async -> Bool {
        let speechOK: Bool = await withCheckedContinuation { cont in
            SafeSpeechAudioPipeline.requestSpeechPermission { ok in
                cont.resume(returning: ok)
            }
        }
        guard speechOK else {
            errorMessage = "请在系统设置开启「语音识别」权限"
            return false
        }

        let micOK: Bool = await withCheckedContinuation { cont in
            SafeSpeechAudioPipeline.requestMicrophonePermission { ok in
                cont.resume(returning: ok)
            }
        }
        guard micOK else {
            errorMessage = "请在系统设置开启「麦克风」权限"
            return false
        }
        return true
    }

    // MARK: - Hands-Free Live Voice Mode (Skydive Style)

    func toggleLiveVoiceMode() {
        if isLiveVoiceMode {
            stopLiveVoiceMode()
        } else {
            startLiveVoiceMode()
        }
    }

    func startLiveVoiceMode() {
        stopSpeaking()
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil
        errorMessage = ""
        liveTranscript = ""
        consecutiveLiveErrors = 0
        isLiveVoiceMode = true
        pausedLiveForTTS = false
        startListeningInternal(liveMode: true)
    }

    func stopLiveVoiceMode() {
        isLiveVoiceMode = false
        pausedLiveForTTS = false
        consecutiveLiveErrors = 0
        silenceCommitWorkItem?.cancel()
        silenceCommitWorkItem = nil
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil
        activeSessionID = UUID()
        isListening = false
        audioLevel = 0
        pipeline.stop(restorePlayback: true)
        liveTranscript = ""
    }

    // MARK: - Hold-to-Talk Live Recognition

    func startListening() {
        if isLiveVoiceMode {
            silenceCommitWorkItem?.cancel()
            silenceCommitWorkItem = nil
            pendingRestartWorkItem?.cancel()
            pendingRestartWorkItem = nil
            isLiveVoiceMode = false
        }
        stopSpeaking() // True barge-in: immediately silence ongoing readout when user starts speaking
        errorMessage = ""
        liveTranscript = ""
        audioLevel = 0.05
        startListeningInternal(liveMode: false)
    }

    private nonisolated func makePipelineCallbacks(liveMode: Bool) -> SafeSpeechAudioPipeline.Callbacks {
        SafeSpeechAudioPipeline.Callbacks(
            onStarted: { [weak self] tok in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == tok else { return }
                    self.isListening = true
                    self.consecutiveLiveErrors = 0
                }
            },
            onLevel: { [weak self] tok, normalized in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == tok, self.isListening else { return }
                    self.audioLevel = self.audioLevel * 0.45 + normalized * 0.55
                }
            },
            onTranscript: { [weak self] tok, text, isFinal in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == tok else { return }
                    self.handleTranscriptUpdate(sessionToken: tok, text: text, isFinal: isFinal, liveMode: liveMode)
                }
            },
            onError: { [weak self] tok, msg, recoverable in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == tok else { return }
                    self.handlePipelineError(sessionToken: tok, message: msg, recoverable: recoverable, liveMode: liveMode)
                }
            },
            onAudioConfigChanged: { [weak self] tok in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == tok else { return }
                    self.handleAudioConfigChanged(liveMode: liveMode)
                }
            }
        )
    }

    private func startListeningInternal(liveMode: Bool) {
        let sessionToken = UUID()
        activeSessionID = sessionToken
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await self.ensurePermissions()
            guard ok, self.activeSessionID == sessionToken else {
                self.isListening = false
                if liveMode { self.isLiveVoiceMode = false }
                return
            }
            let callbacks = self.makePipelineCallbacks(liveMode: liveMode)
            self.pipeline.start(token: sessionToken, callbacks: callbacks)
        }
    }

    private func handleTranscriptUpdate(sessionToken: UUID, text: String, isFinal: Bool, liveMode: Bool) {
        if !text.isEmpty {
            liveTranscript = text

            // 0ms local emergency stop keyword detection
            if Self.isEmergencyStopPhrase(text),
               Date().timeIntervalSince(lastEmergencyTriggerAt) > 1.2 {
                lastEmergencyTriggerAt = Date()
                silenceCommitWorkItem?.cancel()
                silenceCommitWorkItem = nil
                liveTranscript = ""
                onEmergencyStopSpoken?()
                if liveMode && isLiveVoiceMode {
                    restartLiveListeningAfterBriefPause(delay: 0.35)
                }
                return
            }

            if liveMode && isLiveVoiceMode {
                scheduleSilenceAutoCommit(sessionToken: sessionToken)
            }
        }
        if isFinal && liveMode && isLiveVoiceMode {
            commitLiveUtteranceIfAny(sessionToken: sessionToken)
        }
    }

    private func handlePipelineError(sessionToken: UUID, message: String, recoverable: Bool, liveMode: Bool) {
        if liveMode && isLiveVoiceMode && !pausedLiveForTTS {
            // If we already captured partial speech before Apple Speech timed out, commit it first!
            if !liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                commitLiveUtteranceIfAny(sessionToken: sessionToken)
                return
            }
            if recoverable && consecutiveLiveErrors < 3 {
                consecutiveLiveErrors += 1
                restartLiveListeningAfterBriefPause(delay: 0.45)
                return
            }
            errorMessage = message
            stopLiveVoiceMode()
        } else {
            if !isListening {
                errorMessage = message
            }
            pipeline.stop(restorePlayback: true)
            isListening = false
            audioLevel = 0
        }
    }

    private func handleAudioConfigChanged(liveMode: Bool) {
        if liveMode && isLiveVoiceMode && !pausedLiveForTTS {
            restartLiveListeningAfterBriefPause(delay: 0.5)
        } else if isListening {
            pipeline.stop(restorePlayback: true)
            isListening = false
            audioLevel = 0
        }
    }

    private func scheduleSilenceAutoCommit(sessionToken: UUID) {
        silenceCommitWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.commitLiveUtteranceIfAny(sessionToken: sessionToken)
            }
        }
        silenceCommitWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.05, execute: work)
    }

    private func commitLiveUtteranceIfAny(sessionToken: UUID) {
        guard isLiveVoiceMode, activeSessionID == sessionToken else { return }
        silenceCommitWorkItem?.cancel()
        silenceCommitWorkItem = nil
        let spoken = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        liveTranscript = ""
        guard !spoken.isEmpty else { return }

        if Self.isEmergencyStopPhrase(spoken) {
            onEmergencyStopSpoken?()
        } else {
            onLiveUtteranceCommitted?(spoken)
        }
        restartLiveListeningAfterBriefPause(delay: 0.30)
    }

    private func restartLiveListeningAfterBriefPause(delay: Double = 0.30) {
        guard isLiveVoiceMode, !pausedLiveForTTS else { return }
        activeSessionID = UUID()
        pipeline.stop(restorePlayback: false)
        isListening = false
        audioLevel = 0
        pendingRestartWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.isLiveVoiceMode, !self.pausedLiveForTTS else { return }
                self.startListeningInternal(liveMode: true)
            }
        }
        pendingRestartWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private static func isEmergencyStopPhrase(_ raw: String) -> Bool {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。？！?!，, ."))
        switch cleaned {
        case "停", "停下", "停一下", "停止", "别动", "不要动", "先停", "暂停", "取消操作", "立刻停止", "马上停":
            return true
        default:
            return false
        }
    }

    func finishListening(cancelled: Bool) -> String {
        silenceCommitWorkItem?.cancel()
        silenceCommitWorkItem = nil
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil
        activeSessionID = UUID()
        let captured = cancelled ? "" : liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        isListening = false
        audioLevel = 0
        pipeline.stop(restorePlayback: true)
        liveTranscript = ""
        return captured
    }

    // MARK: - Concise Hands-Free Voice Result & Milestone Readout (TTS)

    /// Brief mid-task voice status feedback (throttled so it feels natural like Skydive, never chatty).
    func speakMilestone(_ rawText: String) {
        guard voiceReplyEnabled else { return }
        guard Date().timeIntervalSince(lastSpokenMilestoneAt) > 2.4 else { return }
        let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 18 else { return }
        lastSpokenMilestoneAt = Date()
        speakResult(cleaned)
    }

    func speakResult(_ rawText: String) {
        guard voiceReplyEnabled else { return }
        if isListening && !isLiveVoiceMode { return }

        let cleaned = rawText
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "\n", with: "，")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        // Anti-echo: pause live mic while TTS speaks, then auto-resume on finish
        if isLiveVoiceMode && isListening {
            pausedLiveForTTS = true
            silenceCommitWorkItem?.cancel()
            silenceCommitWorkItem = nil
            pendingRestartWorkItem?.cancel()
            pendingRestartWorkItem = nil
            activeSessionID = UUID()
            pipeline.stop(restorePlayback: true)
            isListening = false
            audioLevel = 0
        }

        let concise = cleaned.count > 72 ? String(cleaned.prefix(70)) + "…" : cleaned
        stopSpeaking()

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

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.pausedLiveForTTS else { return }
            self.pausedLiveForTTS = false
            if self.isLiveVoiceMode {
                self.startListeningInternal(liveMode: true)
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechSynthesizer) {
        Task { @MainActor [weak self] in
            guard let self, self.pausedLiveForTTS else { return }
            self.pausedLiveForTTS = false
        }
    }
}
