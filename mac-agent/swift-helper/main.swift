import Foundation
import ScreenCaptureKit
import VideoToolbox
import AudioToolbox
import CoreAudio
import CoreMedia
import CoreVideo
import CoreGraphics
import ApplicationServices
import AppKit

@_silgen_name("CoreDockSendNotification")
func CoreDockSendNotification(_ notification: CFString, _ unknown: UnsafeMutableRawPointer?) -> Int32

// MARK: - Global Shutdown Coordinator & Safe AX Cast Helpers
private let shutdownFlagLock = NSLock()
private var _isShuttingDown = false

func isProcessShuttingDown() -> Bool {
    shutdownFlagLock.lock()
    let v = _isShuttingDown
    shutdownFlagLock.unlock()
    return v
}

func markProcessShuttingDown() {
    shutdownFlagLock.lock()
    _isShuttingDown = true
    shutdownFlagLock.unlock()
}

private func cfToAXUIElement(_ ref: CFTypeRef?) -> AXUIElement? {
    guard let ref = ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
    return unsafeBitCast(ref, to: AXUIElement.self)
}

private func cfToAXValue(_ ref: CFTypeRef?) -> AXValue? {
    guard let ref = ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    return unsafeBitCast(ref, to: AXValue.self)
}

// MARK: - Protocol: stdout frames = [4B BE len][4B BE duration_us][Annex-B H.264/H.265 or Control/Opus bytes]
let stdoutLock = NSLock()
let stderrLock = NSLock()
private var stdoutBroken = false
var onStdoutBroken: (() -> Void)?

func logErr(_ msg: String) {
    let line = "[capture-helper] " + msg + "\n"
    line.withCString { cstr in
        stderrLock.lock()
        _ = Darwin.write(STDERR_FILENO, cstr, strlen(cstr))
        stderrLock.unlock()
    }
}

private func writeAllFD(_ fd: Int32, _ ptr: UnsafeRawPointer, _ count: Int) -> Bool {
    var written = 0
    while written < count {
        let n = Darwin.write(fd, ptr.advanced(by: written), count - written)
        if n > 0 {
            written += n
        } else if n < 0 && errno == EINTR {
            continue
        } else {
            return false
        }
    }
    return true
}

func writeFrame(_ annexB: Data, durationUs: UInt32, requiredVideoSessionGen: UInt64? = nil) {
    var packet = Data(capacity: 8 + annexB.count)
    var lenBE = UInt32(annexB.count).bigEndian
    var durBE = durationUs.bigEndian
    withUnsafeBytes(of: &lenBE) { packet.append(contentsOf: $0) }
    withUnsafeBytes(of: &durBE) { packet.append(contentsOf: $0) }
    packet.append(annexB)

    stdoutLock.lock()
    if stdoutBroken {
        stdoutLock.unlock()
        return
    }
    if let reqGen = requiredVideoSessionGen, reqGen != H264Encoder.currentSessionGen() {
        stdoutLock.unlock()
        return
    }
    let ok = packet.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return true }
        return writeAllFD(STDOUT_FILENO, base, raw.count)
    }
    if !ok {
        stdoutBroken = true
    }
    stdoutLock.unlock()
    if !ok {
        onStdoutBroken?()
    }
}

// Control JSON messages over stdout use durationUs = 0xFFFFFFFF
func writeControlJSON(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    writeFrame(data, durationUs: 0xFFFFFFFF)
}

// 20ms Opus audio packets over stdout use durationUs = 0xFFFFFFFE
func writeAudioFrame(_ opusPacket: Data) {
    writeFrame(opusPacket, durationUs: 0xFFFFFFFE)
}

// MARK: - Office Privacy Screen (Hardware Backlight 0% + Guaranteed Restore)
final class PrivacyScreenManager {
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let lock = NSLock()
    private static var isPrivacyOn = false
    private static var savedBrightness: Float = 0.65
    private static var dimmedDisplayID: CGDirectDisplayID? = nil
    private static var dsHandle: UnsafeMutableRawPointer? = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)

    static func setEnabled(_ enabled: Bool) {
        if enabled && isProcessShuttingDown() {
            return
        }
        lock.lock()
        defer { lock.unlock() }
        if enabled && isProcessShuttingDown() {
            return
        }
        guard let h = dsHandle,
              let getSym = dlsym(h, "DisplayServicesGetBrightness"),
              let setSym = dlsym(h, "DisplayServicesSetBrightness") else {
            logErr("DisplayServices unavailable for privacy screen")
            return
        }
        let getFn = unsafeBitCast(getSym, to: GetBrightnessFn.self)
        let setFn = unsafeBitCast(setSym, to: SetBrightnessFn.self)
        let mainID = CGMainDisplayID()

        if enabled {
            if !isPrivacyOn {
                var cur: Float = 0.65
                if getFn(mainID, &cur) == 0 && cur > 0.05 {
                    savedBrightness = cur
                }
                dimmedDisplayID = mainID
            }
            let targetID = dimmedDisplayID ?? mainID
            _ = setFn(targetID, 0.0)
            isPrivacyOn = true
            logErr("Privacy screen ENABLED on display \(targetID) (savedBrightness=\(savedBrightness) -> 0.0)")
        } else if isPrivacyOn {
            let targetID = dimmedDisplayID ?? mainID
            _ = setFn(targetID, max(0.25, savedBrightness))
            isPrivacyOn = false
            dimmedDisplayID = nil
            logErr("Privacy screen DISABLED on display \(targetID) (restored brightness=\(savedBrightness))")
        }
    }
}

// MARK: - Native macOS AudioToolbox Opus Encoder (48kHz Stereo, 20ms frames, Zero External Deps)
private let kOpusNeedMoreData: OSStatus = 0x6E656564 // 'need'

final class OpusAudioEncoder: @unchecked Sendable {
    private var converter: AudioConverterRef?
    private var currentSampleRate: Double = 48000
    private var pcmRing: [Float] = []
    private var ringReadIdx: Int = 0
    private var scratchInterleaved: [Float] = []
    private var scratchChunk = [Float](repeating: 0, count: 960 * 2)
    private var scratchOutBuf = [UInt8](repeating: 0, count: 1275)
    private var consecutiveSilentFrames: Int = 0
    private let lock = NSLock()
    private var _enabled: Bool = false

    var enabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _enabled
    }

    func setEnabled(_ on: Bool) {
        lock.lock()
        _enabled = on
        pcmRing.removeAll(keepingCapacity: true)
        ringReadIdx = 0
        consecutiveSilentFrames = 0
        if let c = converter {
            AudioConverterReset(c)
        }
        lock.unlock()
    }

    init() {
        lock.lock()
        createConverterLocked(sampleRate: 48000)
        lock.unlock()
    }

    private func createConverterLocked(sampleRate: Double) {
        if let old = converter {
            AudioConverterDispose(old)
            converter = nil
        }
        let safeRate = (sampleRate.isFinite && sampleRate >= 8000 && sampleRate <= 192000) ? sampleRate : 48000
        currentSampleRate = safeRate
        var inDesc = AudioStreamBasicDescription(
            mSampleRate: safeRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 960,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var conv: AudioConverterRef?
        let st = AudioConverterNew(&inDesc, &outDesc, &conv)
        if st == noErr, let c = conv {
            var bitrate: UInt32 = 64000
            AudioConverterSetProperty(c, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitrate)
            self.converter = c
            self.pcmRing.reserveCapacity(960 * 2 * 8)
            logErr("AudioToolbox Opus encoder ready (in=\(Int(safeRate))Hz -> 48kHz stereo, 64kbps + DTX)")
        } else {
            logErr("AudioToolbox Opus init failed (in=\(Int(safeRate))Hz): \(st)")
        }
    }

    deinit {
        if let c = converter {
            AudioConverterDispose(c)
            converter = nil
        }
    }

    func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard !isProcessShuttingDown() else { return }
        lock.lock()
        let isOn = _enabled
        lock.unlock()
        guard isOn else { return }

        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return }
        let asbd = asbdPtr.pointee
        guard (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0, asbd.mBitsPerChannel == 32 else { return }
        guard asbd.mSampleRate.isFinite && asbd.mSampleRate >= 8000 && asbd.mSampleRate <= 192000 else { return }
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var ablSize: Int = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &ablSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard ablSize > 0 else { return }
        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.assumingMemoryBound(to: AudioBufferList.self)
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: ablSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        var packetsToSend: [Data] = []
        withExtendedLifetime(blockBuffer) {
            let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
            guard !buffers.isEmpty else { return }

            lock.lock()
            defer { lock.unlock() }
            guard _enabled else { return }

            if abs(asbd.mSampleRate - currentSampleRate) > 1.0 || converter == nil {
                logErr("Audio input sample rate \(Int(asbd.mSampleRate))Hz != converter \(Int(currentSampleRate))Hz; reinitializing Opus AudioConverter")
                pcmRing.removeAll(keepingCapacity: true)
                ringReadIdx = 0
                consecutiveSilentFrames = 0
                createConverterLocked(sampleRate: asbd.mSampleRate)
            }
            guard let c = converter else { return }

            let needed = numFrames * 2
            if scratchInterleaved.count < needed {
                scratchInterleaved = [Float](repeating: 0, count: needed)
            }
            var actualFrames = 0
            let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            if isNonInterleaved && buffers.count >= 2,
               let lPtr = buffers[0].mData?.assumingMemoryBound(to: Float.self),
               let rPtr = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                let availL = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                let availR = Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size
                actualFrames = min(numFrames, availL, availR)
                for i in 0..<actualFrames {
                    scratchInterleaved[i * 2] = lPtr[i]
                    scratchInterleaved[i * 2 + 1] = rPtr[i]
                }
            } else if let ptr = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                let ch = Int(max(1, asbd.mChannelsPerFrame))
                if ch >= 2 {
                    actualFrames = min(numFrames, Int(buffers[0].mDataByteSize) / (MemoryLayout<Float>.size * ch))
                    for i in 0..<actualFrames {
                        scratchInterleaved[i * 2] = ptr[i * ch]
                        scratchInterleaved[i * 2 + 1] = ptr[i * ch + 1]
                    }
                } else {
                    actualFrames = min(numFrames, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
                    for i in 0..<actualFrames {
                        scratchInterleaved[i * 2] = ptr[i]
                        scratchInterleaved[i * 2 + 1] = ptr[i]
                    }
                }
            }
            guard actualFrames > 0 else { return }

            pcmRing.append(contentsOf: scratchInterleaved[0..<(actualFrames * 2)])
            let chunkFrames = max(1, Int((currentSampleRate * 0.020).rounded()))
            let chunkFloats = chunkFrames * 2
            if scratchChunk.count < chunkFloats {
                scratchChunk = [Float](repeating: 0, count: chunkFloats)
            }
            while pcmRing.count - ringReadIdx >= chunkFloats {
                var peak: Float = 0
                for i in 0..<chunkFloats {
                    let s = pcmRing[ringReadIdx + i]
                    scratchChunk[i] = s
                    let a = abs(s)
                    if a > peak { peak = a }
                }
                ringReadIdx += chunkFloats
                if ringReadIdx >= chunkFloats * 4 {
                    pcmRing.removeFirst(ringReadIdx)
                    ringReadIdx = 0
                }
                // DTX silence suppression: after 25 consecutive silent frames (~500ms), pause transmitting zero packets
                if peak < 0.00015 {
                    consecutiveSilentFrames += 1
                    if consecutiveSilentFrames > 25 {
                        continue
                    }
                } else {
                    consecutiveSilentFrames = 0
                }
                if let packet = encodeOpusFrameLocked(converter: c, frameCount: chunkFrames) {
                    packetsToSend.append(packet)
                }
            }
            if pcmRing.count - ringReadIdx > chunkFloats * 10 {
                pcmRing.removeAll(keepingCapacity: true)
                ringReadIdx = 0
            }
        }

        // Write packets AFTER releasing lock so a full/stalled stdout pipe never deadlocks OpusAudioEncoder.lock!
        if !packetsToSend.isEmpty && !isProcessShuttingDown() {
            for packet in packetsToSend {
                writeAudioFrame(packet)
            }
        }
    }

    private func encodeOpusFrameLocked(converter: AudioConverterRef, frameCount: Int) -> Data? {
        var outPacketDesc = AudioStreamPacketDescription()
        var outPacketCount: UInt32 = 1

        struct InputCtx {
            var dataPtr: UnsafeMutableRawPointer
            var byteSize: UInt32
            var frameCount: UInt32
            var consumed: Bool
        }

        let inBytes = UInt32(frameCount * 2 * MemoryLayout<Float>.size)
        let err: OSStatus = scratchChunk.withUnsafeMutableBytes { inRaw in
            var ctx = InputCtx(dataPtr: inRaw.baseAddress!, byteSize: inBytes, frameCount: UInt32(frameCount), consumed: false)
            return scratchOutBuf.withUnsafeMutableBytes { outRaw in
                var outABL = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(outRaw.count),
                        mData: outRaw.baseAddress
                    )
                )
                return AudioConverterFillComplexBuffer(
                    converter,
                    { _, ioNumberDataPackets, ioData, _, inUserData -> OSStatus in
                        guard let user = inUserData else { return -1 }
                        let ctxPtr = user.assumingMemoryBound(to: InputCtx.self)
                        if ctxPtr.pointee.consumed {
                            ioNumberDataPackets.pointee = 0
                            return kOpusNeedMoreData
                        }
                        ctxPtr.pointee.consumed = true
                        ioNumberDataPackets.pointee = ctxPtr.pointee.frameCount
                        ioData.pointee.mNumberBuffers = 1
                        ioData.pointee.mBuffers.mNumberChannels = 2
                        ioData.pointee.mBuffers.mDataByteSize = ctxPtr.pointee.byteSize
                        ioData.pointee.mBuffers.mData = ctxPtr.pointee.dataPtr
                        return noErr
                    },
                    &ctx,
                    &outPacketCount,
                    &outABL,
                    &outPacketDesc
                )
            }
        }
        if (err == noErr || err == kOpusNeedMoreData) && outPacketCount > 0 && outPacketDesc.mDataByteSize > 0 {
            let byteCount = min(Int(outPacketDesc.mDataByteSize), scratchOutBuf.count)
            if byteCount > 0 {
                return Data(scratchOutBuf.prefix(byteCount))
            }
        }
        return nil
    }
}

// MARK: - Hardware H.264 Encoder (VideoToolbox)
final class H264Encoder: @unchecked Sendable {
    private var session: VTCompressionSession?
    private var width: Int32
    private var height: Int32
    private var fps: Int32
    var bitrateKbps: Int
    var isRelayLink: Bool = true
    private var isMobile: Bool
    private var forceNextKeyframe = true
    private let lock = NSLock()

    init(width: Int32, height: Int32, fps: Int32, bitrateKbps: Int, isMobile: Bool = false, lazySetup: Bool = false) {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.isMobile = isMobile
        if !lazySetup {
            setupSession(width: width, height: height, bitrateKbps: bitrateKbps)
        }
    }

    deinit {
        if let s = session {
            VTCompressionSessionInvalidate(s)
            session = nil
        }
    }

    func reconfigure(width: Int32, height: Int32, fps newFps: Int32? = nil, isMobile newIsMobile: Bool? = nil) {
        lock.lock()
        // Advance session generation FIRST so in-flight callbacks from the previous VTCompressionSession are dropped immediately
        H264Encoder.resetEncodedPtsTracking()
        if let s = session {
            VTCompressionSessionInvalidate(s)
            session = nil
        }
        self.width = width
        self.height = height
        if let f = newFps {
            self.fps = f
        }
        if let m = newIsMobile {
            self.isMobile = m
        }
        self.forceNextKeyframe = true
        setupSession(width: width, height: height, bitrateKbps: bitrateKbps)
        lock.unlock()
    }

    static var useHEVC: Bool = false
    private static let ptsLock = NSLock()
    private static var lastEncodedSamplePts: CMTime = .invalid
    private static var activeSessionGen: UInt64 = 0

    func bitrateSnapshot() -> (kbps: Int, isRelay: Bool) {
        lock.lock()
        let res = (self.bitrateKbps, self.isRelayLink)
        lock.unlock()
        return res
    }

    private static func resetEncodedPtsTracking() {
        ptsLock.lock()
        lastEncodedSamplePts = .invalid
        activeSessionGen &+= 1
        ptsLock.unlock()
    }

    static func currentSessionGen() -> UInt64 {
        ptsLock.lock()
        let g = activeSessionGen
        ptsLock.unlock()
        return g
    }

    private func setupSession(width: Int32, height: Int32, bitrateKbps: Int) {
        H264Encoder.resetEncodedPtsTracking()
        let myGen = H264Encoder.currentSessionGen()
        let codecType: CMVideoCodecType = H264Encoder.useHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var sess: VTCompressionSession?
        var lowLatencyRCActive = false
        var status: OSStatus = -1
        let genRefcon = UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: myGen))
        let cb: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
            guard status == noErr, let sb = sampleBuffer else { return }
            let cbGen = UInt64(UInt(bitPattern: refcon))
            if cbGen != H264Encoder.currentSessionGen() { return }
            H264Encoder.handleEncodedSample(sb, sessionGen: cbGen)
        }
        if #available(macOS 11.3, *) {
            let lowLatencySpec: [String: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
                kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true
            ]
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: codecType,
                encoderSpecification: lowLatencySpec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: cb,
                refcon: genRefcon,
                compressionSessionOut: &sess
            )
            if status == noErr, sess != nil {
                lowLatencyRCActive = true
            }
        }
        if !lowLatencyRCActive {
            let encoderSpec: [String: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
            ]
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: codecType,
                encoderSpecification: encoderSpec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: cb,
                refcon: genRefcon,
                compressionSessionOut: &sess
            )
        }
        guard status == noErr, let s = sess else {
            logErr("VTCompressionSessionCreate (\(H264Encoder.useHEVC ? "HEVC" : "H264")) failed: \(status)")
            return
        }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        // Use full Apple Silicon hardware motion estimation so vertical text scrolling encodes as clean motion vectors instead of smeared blur!
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanFalse)
        // Long GOP eliminates gratuitous 8s IDR spikes & blur pulses; WebRTC RTCP PLI/FIR still triggers instant IDR on actual loss.
        let keyIntervalSec: Double = isMobile ? 10.0 : 60.0
        if H264Encoder.useHEVC {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: Int(Double(fps) * keyIntervalSec)))
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: keyIntervalSec))
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        } else {
            // H.264 High Profile + CABAC + BT.709 (100% compatible with iOS WebRTC.framework hardware decode)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: Int(Double(fps) * keyIntervalSec)))
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: keyIntervalSec))
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        applyBitrate(s, kbps: bitrateKbps)
        VTCompressionSessionPrepareToEncodeFrames(s)
        self.session = s
        let codecLabel = H264Encoder.useHEVC ? "H.265/HEVC Main" : "H.264 High/CABAC"
        logErr("VideoToolbox \(codecLabel) ready: \(width)x\(height) @ \(fps)fps, \(bitrateKbps)kbps (mobile=\(isMobile), lowLatencyRC=\(lowLatencyRCActive))")
    }

    private func applyBitrate(_ s: VTCompressionSession, kbps: Int) {
        let clamped = max(400, min(40000, kbps))
        let bps = clamped * 1000
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
        // Relax QP caps enough on relay/weak links so VideoToolbox never silently drops scrolling frames to satisfy conflicting QP+bitrate goals.
        if #available(macOS 12.0, *) {
            let maxQP: Int
            if isRelayLink {
                if clamped <= 1200 {
                    maxQP = 46
                } else if clamped <= 1800 {
                    maxQP = 42
                } else if clamped <= 2600 {
                    maxQP = 38
                } else {
                    maxQP = 34
                }
            } else if clamped >= 8000 {
                maxQP = 26
            } else if clamped >= 3600 {
                maxQP = 30
            } else {
                maxQP = 34
            }
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: NSNumber(value: maxQP))
        }
        // Use 2-second DataRateLimits window so VideoToolbox does not undershoot average bitrate or drop frames during IDR/scroll bursts.
        if isRelayLink {
            let mult: Double = clamped <= 1800 ? 1.75 : 1.95
            let bytesPer2Sec = Double(bps) / 8.0 * mult * 2.0
            let limits: [NSNumber] = [NSNumber(value: Int(bytesPer2Sec)), NSNumber(value: 2)]
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
        } else {
            let peakMult: Double = clamped >= 10000 ? 2.2 : 2.0
            let bytesPer2Sec = Double(bps) / 8.0 * peakMult * 2.0
            let limits: [NSNumber] = [NSNumber(value: Int(bytesPer2Sec)), NSNumber(value: 2)]
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
        }
    }

    func updateExpectedFrameRate(fps newFps: Int32) {
        lock.lock()
        let clamped = max(15, min(144, newFps))
        if clamped == self.fps {
            lock.unlock()
            return
        }
        self.fps = clamped
        if let s = session {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: clamped))
        }
        lock.unlock()
        logErr("Adaptive FPS updated live to \(clamped) fps")
    }

    func updateBitrate(kbps: Int, isRelay: Bool? = nil) {
        lock.lock()
        let clamped = max(400, min(40000, kbps))
        let nextRelay = isRelay ?? self.isRelayLink
        if clamped == self.bitrateKbps && nextRelay == self.isRelayLink {
            lock.unlock()
            return
        }
        self.bitrateKbps = clamped
        self.isRelayLink = nextRelay
        if let s = session {
            // Do NOT force an IDR keyframe on ABR bitrate adjustments (avoids congestion spikes on weak links!)
            applyBitrate(s, kbps: clamped)
        }
        lock.unlock()
        logErr("Bitrate updated to \(clamped) kbps (relay=\(nextRelay))")
    }

    func requestKeyframe() {
        lock.lock()
        forceNextKeyframe = true
        lock.unlock()
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime, forceKey overrideForceKey: Bool = false) {
        lock.lock()
        guard let s = session else {
            lock.unlock()
            return
        }
        // Skip 1-2 stale in-flight SCStream frames during live adaptive resolution switching
        let pbW = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let pbH = Int32(CVPixelBufferGetHeight(pixelBuffer))
        if pbW != self.width || pbH != self.height {
            lock.unlock()
            return
        }
        let forceKey = overrideForceKey || forceNextKeyframe
        var frameProps: [String: Any]? = nil
        if forceKey {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true]
        }
        // Keep session alive & synchronized with reconfigure() during submission
        let status = VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps as CFDictionary?,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
        if status == noErr && forceKey {
            forceNextKeyframe = false
        }
        lock.unlock()
        if status != noErr && status != kVTInvalidSessionErr {
            logErr("VTCompressionSessionEncodeFrame status=\(status)")
        }
    }

    private static func handleEncodedSample(_ sampleBuffer: CMSampleBuffer, sessionGen: UInt64) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var lengthAtOffset: Int = 0
        var totalLen: Int = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLen,
            dataPointerOut: &dataPtr
        ) == kCMBlockBufferNoErr, totalLen > 0 else { return }

        let contiguousData: Data?
        if lengthAtOffset < totalLen || dataPtr == nil {
            var copied = Data(count: totalLen)
            let copyStatus = copied.withUnsafeMutableBytes { raw -> OSStatus in
                guard let dst = raw.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLen, destination: dst)
            }
            guard copyStatus == kCMBlockBufferNoErr else { return }
            contiguousData = copied
        } else {
            contiguousData = nil
        }

        let startCode = Data([0x00, 0x00, 0x00, 0x01])
        var out = Data()
        out.reserveCapacity(totalLen + 160)

        // CoreMedia: absence of kCMSampleAttachmentKey_NotSync (including nil attachments array) means sync/keyframe
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        }

        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if H264Encoder.useHEVC {
                var psCount: Int = 0
                _ = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(formatDesc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &psCount, nalUnitHeaderLengthOut: nil)
                let limit = psCount > 0 ? psCount : 3
                for idx in 0..<limit {
                    var psPtr: UnsafePointer<UInt8>?
                    var psSize: Int = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(formatDesc, parameterSetIndex: idx, parameterSetPointerOut: &psPtr, parameterSetSizeOut: &psSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let ps = psPtr, psSize > 0 {
                        out.append(startCode)
                        out.append(ps, count: psSize)
                    }
                }
            } else {
                var spsPtr: UnsafePointer<UInt8>?
                var spsSize: Int = 0
                var ppsPtr: UnsafePointer<UInt8>?
                var ppsSize: Int = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDesc, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                   CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDesc, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                   let sps = spsPtr, let pps = ppsPtr {
                    out.append(startCode)
                    out.append(sps, count: spsSize)
                    out.append(startCode)
                    out.append(pps, count: ppsSize)
                }
            }
        }

        let parseNALUs: (UnsafeRawPointer) -> Void = { rawBase in
            var offset = 0
            while offset + 4 <= totalLen {
                var naluLenBE: UInt32 = 0
                memcpy(&naluLenBE, rawBase.advanced(by: offset), 4)
                let naluLen = Int(UInt32(bigEndian: naluLenBE))
                offset += 4
                guard naluLen > 0, offset + naluLen <= totalLen else { break }
                out.append(startCode)
                let u8 = rawBase.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
                out.append(u8, count: naluLen)
                offset += naluLen
            }
        }
        withExtendedLifetime(blockBuffer) {
            if let buf = contiguousData {
                buf.withUnsafeBytes { raw in
                    if let p = raw.baseAddress {
                        parseNALUs(p)
                    }
                }
            } else if let base = dataPtr {
                parseNALUs(UnsafeRawPointer(base))
            }
        }

        guard !out.isEmpty else { return }
        // Compute true capture PTS delta so Pion advances WebRTC RTP timestamps accurately even under stdout/pacer bursts!
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)
        var durUs: UInt32 = 16667
        if dur.isValid && !dur.isIndefinite && dur.seconds > 0 && dur.seconds < 1.0 {
            durUs = UInt32(dur.seconds * 1_000_000.0)
        }
        ptsLock.lock()
        guard sessionGen == activeSessionGen else {
            ptsLock.unlock()
            return
        }
        if pts.isValid && !pts.isIndefinite {
            let prev = lastEncodedSamplePts
            lastEncodedSamplePts = pts
            ptsLock.unlock()
            if prev.isValid && !prev.isIndefinite {
                let deltaSec = CMTimeGetSeconds(CMTimeSubtract(pts, prev))
                if deltaSec.isFinite && deltaSec > 0 {
                    let clampedSec = min(2.0, max(0.005, deltaSec))
                    durUs = UInt32(clampedSec * 1_000_000.0)
                }
            }
        } else {
            ptsLock.unlock()
        }
        writeFrame(out, durationUs: durUs, requiredVideoSessionGen: sessionGen)
    }
}

// MARK: - ScreenCaptureKit Delegate
final class CaptureDelegate: NSObject, SCStreamOutput, SCStreamDelegate {
    let encoder: H264Encoder
    let audioEncoder = OpusAudioEncoder()
    var onStreamStopped: ((SCStream, Error) -> Void)?
    private let idleQueue = DispatchQueue(label: "myremote.idle.refresh", qos: .userInteractive)
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPts: CMTime = .zero
    private var lastEncodedPts: CMTime = .zero
    private var recentFrameTimes: [CFAbsoluteTime] = []
    private var idleWork1: DispatchWorkItem?
    private var idleWork2: DispatchWorkItem?
    private var idleWork3: DispatchWorkItem?

    init(encoder: H264Encoder) {
        self.encoder = encoder
    }

    func reset() {
        idleQueue.sync {
            idleWork1?.cancel()
            idleWork2?.cancel()
            idleWork3?.cancel()
            idleWork1 = nil
            idleWork2 = nil
            idleWork3 = nil
            lastPixelBuffer = nil
            lastEncodedPts = .zero
            recentFrameTimes.removeAll(keepingCapacity: true)
        }
    }

    private func encodeMonotonic(pixelBuffer: CVPixelBuffer, candidatePts: CMTime, duration: CMTime) {
        var pts = candidatePts
        if lastEncodedPts.isValid && lastEncodedPts.seconds > 0 && CMTimeCompare(pts, lastEncodedPts) <= 0 {
            pts = CMTimeAdd(lastEncodedPts, CMTime(value: 1, timescale: 1000))
        }
        lastEncodedPts = pts
        encoder.encode(pixelBuffer: pixelBuffer, pts: pts, duration: duration, forceKey: false)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio {
            audioEncoder.processSampleBuffer(sampleBuffer)
            return
        }
        guard type == .screen else { return }
        // Only encode complete frames (skip idle/blank/suspended status notifications)
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let frameStatus = SCFrameStatus(rawValue: statusRaw),
           frameStatus != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let dur = CMSampleBufferGetDuration(sampleBuffer)

        // Dispatch at .userInteractive QoS for monotonic PTS ordering & motion-aware post-scroll crisp refinement
        idleQueue.async { [weak self] in
            guard let self = self else { return }
            self.encodeMonotonic(pixelBuffer: pixelBuffer, candidatePts: pts, duration: dur)
            self.idleWork1?.cancel()
            self.idleWork2?.cancel()
            self.idleWork3?.cancel()

            let nowMono = CFAbsoluteTimeGetCurrent()
            self.recentFrameTimes.append(nowMono)
            self.recentFrameTimes.removeAll { nowMono - $0 > 0.35 }
            let isMotionBurst = self.recentFrameTimes.count >= 3
            let snap = self.encoder.bitrateSnapshot()
            let isWeakLink = snap.isRelay || snap.kbps <= 4500

            // Always do one quick sharpness pass so static desktop text snaps razor-sharp instead of staying at initial QP!
            self.lastPixelBuffer = pixelBuffer
            self.lastPts = pts
            let frameDur = CMTime(value: 1, timescale: isWeakLink ? 30 : 60)

            if !isMotionBurst {
                // Minor 1-2 frame update: one quick sharpness pass, then release IOSurface immediately
                let dSingle: Double = isWeakLink ? 0.14 : 0.08
                let wSingle = DispatchWorkItem { [weak self] in
                    guard let self = self, let pb = self.lastPixelBuffer else { return }
                    let p = CMTimeAdd(self.lastPts, CMTime(value: Int64(dSingle * 1000), timescale: 1000))
                    self.encodeMonotonic(pixelBuffer: pb, candidatePts: p, duration: frameDur)
                    self.lastPixelBuffer = nil
                }
                self.idleWork1 = wSingle
                self.idleQueue.asyncAfter(deadline: .now() + dSingle, execute: wSingle)
                return
            }

            // Motion/scroll burst just happened: 2-stage crisp refinement ladder + quick IOSurface release
            let d1: Double = isWeakLink ? 0.10 : 0.06
            let d2: Double = isWeakLink ? 0.24 : 0.16

            let w1 = DispatchWorkItem { [weak self] in
                guard let self = self, let pb = self.lastPixelBuffer else { return }
                let p1 = CMTimeAdd(self.lastPts, CMTime(value: Int64(d1 * 1000), timescale: 1000))
                self.encodeMonotonic(pixelBuffer: pb, candidatePts: p1, duration: frameDur)
            }
            let w2 = DispatchWorkItem { [weak self] in
                guard let self = self, let pb = self.lastPixelBuffer else { return }
                let p2 = CMTimeAdd(self.lastPts, CMTime(value: Int64(d2 * 1000), timescale: 1000))
                self.encodeMonotonic(pixelBuffer: pb, candidatePts: p2, duration: frameDur)
                // Release IOSurface immediately after final crisp refresh so SCStream's buffer pool stays free!
                self.lastPixelBuffer = nil
            }
            self.idleWork1 = w1
            self.idleWork2 = w2
            self.idleQueue.asyncAfter(deadline: .now() + d1, execute: w1)
            self.idleQueue.asyncAfter(deadline: .now() + d2, execute: w2)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        logErr("SCStream stopped with error: \(error.localizedDescription)")
        onStreamStopped?(stream, error)
    }
}

// MARK: - Native Portrait Slice & Stream Manager
final class CaptureController: @unchecked Sendable {
    let maxDimension = 2940
    var preferredFps: Int32 = 30
    var preferredMaxWidth: Int = 2940
    var showRemoteCursorOverride: Bool? = nil
    private var _currentDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var currentDisplayID: CGDirectDisplayID {
        get { stateLock.withLock { _currentDisplayID } }
        set { stateLock.withLock { _currentDisplayID = newValue } }
    }
    let encoder: H264Encoder
    let delegate: CaptureDelegate
    let injector: InputInjector
    private let captureQueue = DispatchQueue(label: "myremote.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "myremote.capture.audio", qos: .userInteractive)
    private let stateLock = NSLock()
    private let cleanupLock = NSLock()
    private var streamOpChain: Task<Void, Never>?
    private var stream: SCStream?
    private let physicalMainDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var _isSlice = false
    private var isSlice: Bool {
        get { stateLock.withLock { _isSlice } }
        set { stateLock.withLock { _isSlice = newValue } }
    }
    var isPortraitSlice: Bool { isSlice }
    private var didEnterSliceMode = false
    private var originalDisplayModes: [CGDirectDisplayID: CGDisplayMode] = [:]
    private var savedAllWindows: [(AXUIElement, CGPoint, CGSize)] = []
    private var zoomedAppPIDs: Set<pid_t> = []
    private var _desiredZoomSteps: Int = 0
    private var desiredZoomSteps: Int {
        get { stateLock.withLock { _desiredZoomSteps } }
        set { stateLock.withLock { _desiredZoomSteps = newValue } }
    }
    private var pendingPortraitAfterUnlock: Bool = false
    private var lastReportedLockState: Bool? = nil
    private var lockMonitorTimer: DispatchSourceTimer?
    private var streamRecoverAttempts: Int = 0
    private var recoveryScheduled: Bool = false
    private var cleanedUp: Bool = false

    /// Serializes all SCStream lifecycle transitions (start/stop/switch/resize/recover) so concurrent tasks never leak or race.
    func enqueueStreamOp(_ op: @escaping @Sendable () async -> Void) {
        guard !isProcessShuttingDown() else { return }
        stateLock.lock()
        if isProcessShuttingDown() {
            stateLock.unlock()
            return
        }
        let prev = streamOpChain
        let next = Task {
            await prev?.value
            guard !isProcessShuttingDown() else { return }
            await op()
        }
        streamOpChain = next
        stateLock.unlock()
    }

    private func screenForDisplayID(_ id: CGDirectDisplayID) -> NSScreen? {
        for s in NSScreen.screens {
            if let num = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               num.uint32Value == id {
                return s
            }
        }
        let b = CGDisplayBounds(id)
        return NSScreen.screens.first(where: { abs($0.frame.width - b.width) < 2 && abs($0.frame.height - b.height) < 2 })
    }

    static func isScreenLocked() -> Bool {
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
           let locked = dict["CGSSessionScreenIsLocked"] as? Bool, locked {
            return true
        }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.loginwindow"
    }

    func startLockMonitor() {
        guard !isProcessShuttingDown() else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 0.35, repeating: 1.0)
        t.setEventHandler { [weak self] in
            guard let self, !isProcessShuttingDown() else { return }
            let locked = Self.isScreenLocked()
            let prev = self.stateLock.withLock { () -> Bool? in
                let p = self.lastReportedLockState
                if p != locked {
                    self.lastReportedLockState = locked
                }
                return p
            }
            if prev != locked {
                writeControlJSON(["type": "screen_locked", "locked": locked])
                logErr("Screen lock state changed: locked=\(locked)")
                if prev == true && !locked {
                    // Unlocked! Wait briefly for WindowServer to finish transitioning from loginwindow to desktop, then refresh capture / enter deferred portrait!
                    self.enqueueStreamOp { [weak self] in
                        guard let self, !isProcessShuttingDown() else { return }
                        try? await Task.sleep(nanoseconds: 450_000_000)
                        guard !isProcessShuttingDown() else { return }
                        let shouldEnterPortrait = self.stateLock.withLock { () -> Bool in
                            let v = self.pendingPortraitAfterUnlock
                            self.pendingPortraitAfterUnlock = false
                            return v
                        }
                        if shouldEnterPortrait {
                            await self.switchDisplayMode(mode: "portrait")
                        } else {
                            await self.stopStream()
                            do {
                                try await self.startCaptureForDisplay(displayID: self.currentDisplayID, isVirtual: false)
                            } catch {
                                logErr("Post-unlock capture restart failed: \(error.localizedDescription)")
                                self.scheduleStreamRecovery()
                            }
                        }
                    }
                }
            }
        }
        stateLock.withLock {
            lockMonitorTimer?.cancel()
            lockMonitorTimer = t
        }
        t.resume()
    }
    private var lastFittedPID: pid_t = -1
    private var lastFittedWinTitle: String = ""
    private var healAttempts: Int = 0
    private var lastHealAt: Date = .distantPast
    private var portraitFitTimer: DispatchSourceTimer?

    init(encoder: H264Encoder, injector: InputInjector) {
        self.encoder = encoder
        self.delegate = CaptureDelegate(encoder: encoder)
        self.injector = injector
        self.delegate.onStreamStopped = { [weak self] stoppedStream, _ in
            guard let self, !isProcessShuttingDown() else { return }
            self.enqueueStreamOp { [weak self] in
                guard let self, !isProcessShuttingDown() else { return }
                guard self.stream === stoppedStream else {
                    logErr("Ignoring didStopWithError from stale SCStream instance")
                    return
                }
                await self.stopStream()
                self.scheduleStreamRecovery()
            }
        }
        startPortraitAutoFitWatcher()
    }

    private func scheduleStreamRecovery() {
        guard !isProcessShuttingDown() else { return }
        let attempt: Int? = stateLock.withLock {
            if recoveryScheduled { return nil }
            recoveryScheduled = true
            streamRecoverAttempts += 1
            return streamRecoverAttempts
        }
        guard let attempt else { return }

        let delayMs = attempt <= 8 ? min(4000, 500 * attempt) : 5000
        if attempt <= 8 {
            logErr("Auto-recovering SCStream after stop (attempt \(attempt)/8, delay=\(delayMs)ms)...")
        } else {
            logErr("Auto-recovering SCStream in low-frequency retry mode (attempt \(attempt), delay=5000ms)...")
        }

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            guard let self, !isProcessShuttingDown() else { return }
            self.enqueueStreamOp { [weak self] in
                guard let self else { return }
                self.stateLock.withLock { self.recoveryScheduled = false }
                guard !isProcessShuttingDown() else { return }
                if self.stream != nil { return }
                await self.stopStream()
                do {
                    try await self.startCaptureForDisplay(displayID: self.currentDisplayID, isVirtual: false)
                } catch {
                    logErr("SCStream recovery attempt \(attempt) failed: \(error.localizedDescription)")
                    self.scheduleStreamRecovery()
                }
            }
        }
    }

    private func startPortraitAutoFitWatcher() {
        let q = DispatchQueue(label: "myremote.portrait.autofit", qos: .utility)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.8, repeating: 0.6)
        t.setEventHandler { [weak self] in
            guard !isProcessShuttingDown() else { return }
            self?.autoFitFrontWindowIfNeeded(force: false)
        }
        stateLock.withLock {
            portraitFitTimer?.cancel()
            portraitFitTimer = t
        }
        t.resume()
    }

    /// Automatically snaps any newly clicked / activated standard Mac app window ONCE (never loops/bounces!)
    func autoFitFrontWindowIfNeeded(force: Bool = false) {
        guard isSlice && !Self.isScreenLocked() else { return }
        autoFitSliceIfNeeded(force: force)
    }

    func listRunningApps() {
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        let excludedBundles: Set<String> = ["com.apple.Preview", "com.apple.finder"]
        let apps = NSWorkspace.shared.runningApplications
            .filter {
                $0.activationPolicy == .regular &&
                ($0.localizedName ?? "").isEmpty == false &&
                !excludedBundles.contains($0.bundleIdentifier ?? "")
            }
            .map { app -> [String: Any] in
                [
                    "pid": Int(app.processIdentifier),
                    "name": app.localizedName ?? "App",
                    "bundle": app.bundleIdentifier ?? "",
                    "active": app.processIdentifier == frontPID
                ]
            }
        writeControlJSON(["type": "app_list", "apps": apps])
    }

    func listAllApps() {
        let fm = FileManager.default
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities"]
        let excluded: Set<String> = ["Preview.app", "Migration Assistant.app", "Boot Camp Assistant.app", "Grapher.app", "Digital Color Meter.app", "ColorSync Utility.app", "Audio MIDI Setup.app", "Bluetooth File Exchange.app", "VoiceOver Utility.app"]
        var results: [[String: String]] = []
        var seen = Set<String>()
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") && !excluded.contains(item) {
                let fullPath = (dir as NSString).appendingPathComponent(item)
                let displayName = fm.displayName(atPath: fullPath).replacingOccurrences(of: ".app", with: "")
                if seen.insert(displayName).inserted {
                    results.append(["name": displayName, "path": fullPath])
                }
            }
        }
        results.sort { $0["name", default: ""].localizedCaseInsensitiveCompare($1["name", default: ""]) == .orderedAscending }
        writeControlJSON(["type": "all_apps", "apps": results])
    }

    private func launchViaOpen(_ targetPath: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = [targetPath]
        try? p.run()
    }

    private func unminimizeAndRaiseWindows(pid: pid_t) {
        let axApp = AXUIElementCreateApplication(pid)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement] else { return }
        for win in wins {
            var minRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute as CFString, &minRef) == .success,
               let isMin = minRef as? Bool, isMin {
                AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    func openApp(path: String) {
        launchViaOpen(path)
        if isSlice {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                self?.fitFrontWindowToSlice()
            }
        }
        logErr("Launching app via /usr/bin/open: \(path)")
    }

    func activateApp(pid: pid_t) {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.unhide()
        // On macOS 14+, background helpers cannot steal focus via NSRunningApplication.activate() alone.
        // Combining /usr/bin/open + AX un-minimize/raise + activateIgnoringOtherApps reliably brings any app to front!
        if let bundlePath = app.bundleURL?.path {
            launchViaOpen(bundlePath)
        }
        app.activate(options: [.activateIgnoringOtherApps, .activateAllWindows])
        unminimizeAndRaiseWindows(pid: pid)
        if isSlice {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
                self?.unminimizeAndRaiseWindows(pid: pid)
                self?.fitFrontWindowToSlice()
            }
        }
        logErr("Activated app: \(app.localizedName ?? "") (pid=\(pid))")
    }

    func activateAppByName(_ name: String) {
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return }
        if let app = NSWorkspace.shared.runningApplications.first(where: { a in
            guard a.activationPolicy == .regular else { return false }
            let loc = (a.localizedName ?? "").lowercased()
            let bundleFile = a.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() ?? ""
            return loc == target || bundleFile == target || loc.contains(target) || bundleFile.contains(target)
        }) {
            activateApp(pid: app.processIdentifier)
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", name]
        try? p.run()
        if isSlice {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                self?.fitFrontWindowToSlice()
            }
        }
    }

    func runQuickAction(_ action: String) {
        switch action {
        case "finder":
            let finderURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
            NSWorkspace.shared.openApplication(at: finderURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
            if isSlice {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.fitFrontWindowToSlice()
                }
            }
        case "spotlight":
            postCmdKey(0x31) // Cmd + Space
        case "settings":
            if let url = URL(string: "x-apple.systempreferences:") {
                NSWorkspace.shared.open(url)
            }
        case "vol_up":
            adjustSystemVolume(delta: 0.08)
        case "vol_down":
            adjustSystemVolume(delta: -0.08)
        case "vol_mute":
            toggleSystemMute()
        case "lock_screen":
            let src = CGEventSource(stateID: .privateState)
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 0x0C, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 0x0C, keyDown: false) {
                down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                down.flags = [.maskCommand, .maskControl]
                up.flags = [.maskCommand, .maskControl]
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
        case "cmd_q": postCmdKey(0x0C)
        case "cmd_tab": postCmdKey(0x30)
        case "cmd_c": postCmdKey(0x08)
        case "cmd_v": postCmdKey(0x09)
        case "cmd_z": postCmdKey(0x06)
        case "cmd_a": postCmdKey(0x00)
        case "cmd_s": postCmdKey(0x01)
        case "cmd_shift_4":
            let src = CGEventSource(stateID: .privateState)
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 0x15, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 0x15, keyDown: false) {
                down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                down.flags = [.maskCommand, .maskShift]
                up.flags = [.maskCommand, .maskShift]
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
        case "mission_control":
            // Direct macOS Dock IPC: triggers native Mission Control (All Windows spread view) regardless of shortcut settings
            let rc = CoreDockSendNotification("com.apple.expose.awake" as CFString, nil)
            logErr("Triggered CoreDockSendNotification(com.apple.expose.awake) rc=\(rc)")
        case "app_expose":
            let rc = CoreDockSendNotification("com.apple.expose.front.awake" as CFString, nil)
            logErr("Triggered CoreDockSendNotification(com.apple.expose.front.awake) rc=\(rc)")
        case "space_left", "space_right":
            // Switch macOS Space (Control + Left/Right Arrow) via .privateState so local/remote modifiers never stick
            let vk: CGKeyCode = (action == "space_left") ? 0x7B : 0x7C
            let src = CGEventSource(stateID: .privateState)
            if let down = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false) {
                down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                down.flags = [.maskControl, .maskSecondaryFn]
                up.flags = [.maskControl, .maskSecondaryFn]
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            logErr("Triggered remote Space switch: \(action)")
        case "esc":
            // Send Escape tagged with 0x52454D using .privateState (safe: ignored by Triple-ESC local takeover listener)
            let src = CGEventSource(stateID: .privateState)
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 0x35, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 0x35, keyDown: false) {
                down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                down.flags = []
                up.flags = []
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            logErr("Sent remote Escape key to dismiss popup/modal")
        case "close_win":
            postCmdKey(0x0D) // Cmd + W (close current tab or popup window)
            logErr("Sent remote Cmd+W to close active tab/window")
        case "fit_window":
            if isSlice {
                if let app = NSWorkspace.shared.frontmostApplication {
                    sliceLock.lock()
                    userWidenedPIDs.remove(app.processIdentifier)
                    sliceLock.unlock()
                }
                fitFrontWindowToSlice()
            }
        case "desktop":
            // Direct macOS Dock IPC: 1st call slides all windows aside to show full Desktop; 2nd call slides all windows back!
            let rc = CoreDockSendNotification("com.apple.showdesktop.awake" as CFString, nil)
            logErr("Triggered CoreDockSendNotification(com.apple.showdesktop.awake) rc=\(rc)")
        default:
            break
        }
    }

    private func defaultOutputAudioDevice() -> AudioDeviceID? {
        var devID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return (st == noErr && devID != 0) ? devID : nil
    }

    private func adjustSystemVolume(delta: Float32) {
        if let devID = defaultOutputAudioDevice() {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(devID, &addr) {
                var vol: Float32 = 0.5
                var size = UInt32(MemoryLayout<Float32>.size)
                if AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &vol) == noErr {
                    var next = max(0.0, min(1.0, vol + delta))
                    if AudioObjectSetPropertyData(devID, &addr, 0, nil, size, &next) == noErr {
                        return
                    }
                }
            }
        }
        let step = delta > 0 ? "+ 10" : "- 10"
        runOsascript("set volume output volume ((output volume of (get volume settings)) \(step))")
    }

    private func toggleSystemMute() {
        if let devID = defaultOutputAudioDevice() {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(devID, &addr) {
                var muted: UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                if AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &muted) == noErr {
                    var next: UInt32 = muted == 0 ? 1 : 0
                    if AudioObjectSetPropertyData(devID, &addr, 0, nil, size, &next) == noErr {
                        return
                    }
                }
            }
        }
        runOsascript("set volume output muted (not (output muted of (get volume settings)))")
    }

    private func runOsascript(_ script: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        try? p.run()
    }

    func listDisplays() async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return }
        let mainID = CGMainDisplayID()
        // Sort left-to-right by physical display origin.x so swipe/edge crossing matches real monitor layout
        let sorted = content.displays.sorted { a, b in
            CGDisplayBounds(a.displayID).origin.x < CGDisplayBounds(b.displayID).origin.x
        }
        let items: [[String: Any]] = sorted.enumerated().map { idx, d in
            [
                "id": Int(d.displayID),
                "index": idx + 1,
                "width": d.width,
                "height": d.height,
                "main": d.displayID == mainID,
                "active": d.displayID == currentDisplayID
            ]
        }
        writeControlJSON(["type": "display_list", "displays": items])
    }

    func captureAISnapshot(reqID: String) async {
        guard !isProcessShuttingDown() else { return }
        let targetID = currentDisplayID
        let frontAppName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        let runningNames: [String] = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !($0.localizedName ?? "").isEmpty }
            .compactMap { $0.localizedName }
            .prefix(20)
            .map { $0 }

        var capturedImage: CGImage? = nil
        var logicalW = Int(CGDisplayBounds(targetID).width)
        var logicalH = Int(CGDisplayBounds(targetID).height)
        let activeSliceRect = isSlice ? injector.currentSliceRect() : nil
        var didCropSlice = false

        if #available(macOS 14.0, *),
           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
           let display = content.displays.first(where: { $0.displayID == targetID }) ?? content.displays.first {
            let b = CGDisplayBounds(display.displayID)
            logicalW = max(1, Int(b.width))
            logicalH = max(1, Int(b.height))
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            if let sr = activeSliceRect, sr.width >= 200, sr.height >= 200 {
                // In portrait slice mode, capture ONLY the exact slice visible on iPhone!
                // Eliminates background windows (e.g. System Settings on the right 2/3) and gives VLM 3x sharper target UI.
                let outW = min(960, max(540, Int((sr.width * 2.0).rounded()))) & ~1
                let outH = max(360, Int((Double(outW) * Double(sr.height) / Double(sr.width)).rounded())) & ~1
                cfg.sourceRect = sr
                cfg.width = outW
                cfg.height = outH
                logicalW = max(1, Int(sr.width))
                logicalH = max(1, Int(sr.height))
                didCropSlice = true
            } else {
                let maxW = 1280
                let outW = min(maxW, max(640, logicalW)) & ~1
                let outH = max(360, Int((Double(outW) * Double(logicalH) / Double(logicalW)).rounded())) & ~1
                cfg.width = outW
                cfg.height = outH
            }
            cfg.showsCursor = true
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            capturedImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        }

        guard let cgImg = capturedImage else {
            writeControlJSON([
                "type": "ai_snapshot_resp",
                "req_id": reqID,
                "error": "capture_failed"
            ])
            return
        }

        let rep = NSBitmapImageRep(cgImage: cgImg)
        guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) else {
            writeControlJSON([
                "type": "ai_snapshot_resp",
                "req_id": reqID,
                "error": "jpeg_encode_failed"
            ])
            return
        }

        let captureRect: CGRect
        if let sr = activeSliceRect, didCropSlice {
            captureRect = sr
        } else {
            captureRect = CGDisplayBounds(targetID)
        }
        let uiElements = Self.extractFrontWindowUIElements(in: captureRect)
        var displaysSummary: [[String: Any]] = []
        if #available(macOS 14.0, *),
           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
            let mainID = CGMainDisplayID()
            let sorted = content.displays.sorted {
                CGDisplayBounds($0.displayID).origin.x < CGDisplayBounds($1.displayID).origin.x
            }
            displaysSummary = sorted.enumerated().map { idx, d in
                [
                    "index": idx + 1,
                    "id": Int(d.displayID),
                    "main": d.displayID == mainID,
                    "active": d.displayID == currentDisplayID
                ]
            }
        }

        writeControlJSON([
            "type": "ai_snapshot_resp",
            "req_id": reqID,
            "image_b64": jpegData.base64EncodedString(),
            "width": cgImg.width,
            "height": cgImg.height,
            "logical_width": logicalW,
            "logical_height": logicalH,
            "front_app": frontAppName,
            "running_apps": runningNames,
            "ui_elements": uiElements,
            "displays": displaysSummary,
            "is_portrait_slice": isSlice,
            "cropped": didCropSlice,
            "locked": Self.isScreenLocked()
        ])
    }

    /// Fast bounded BFS over the frontmost app's Accessibility tree so the AI sees exact
    /// interactive control coordinates (0..1000 in captureRect space) alongside the screenshot.
    private static func extractFrontWindowUIElements(in captureRect: CGRect) -> [[String: Any]] {
        guard captureRect.width >= 100, captureRect.height >= 100 else { return [] }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return [] }
        let axApp = AXUIElementCreateApplication(frontApp.processIdentifier)

        var focusedWinRef: CFTypeRef?
        var rootWindow: AXUIElement? = nil
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedWinRef) == .success,
           let w = focusedWinRef {
            rootWindow = (w as! AXUIElement)
        } else {
            var winsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
               let arr = winsRef as? [AXUIElement], let first = arr.first {
                rootWindow = first
            }
        }
        guard let root = rootWindow else { return [] }

        let interactiveRoles: Set<String> = [
            "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField",
            "AXTab", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXComboBox",
            "AXMenuItem", "AXMenuButton", "AXRow", "AXCell"
        ]
        let roleCN: [String: String] = [
            "AXButton": "按钮",
            "AXLink": "链接",
            "AXTextField": "输入框",
            "AXTextArea": "输入区",
            "AXSearchField": "搜索框",
            "AXTab": "标签",
            "AXRadioButton": "单选",
            "AXCheckBox": "勾选框",
            "AXPopUpButton": "下拉",
            "AXComboBox": "下拉框",
            "AXMenuItem": "菜单项",
            "AXMenuButton": "菜单",
            "AXRow": "列表项",
            "AXCell": "单元格"
        ]

        func axString(_ el: AXUIElement, _ attr: String) -> String {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
                  let s = ref as? String else { return "" }
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func axFrame(_ el: AXUIElement) -> CGRect? {
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let pVal = posRef, let sVal = sizeRef else { return nil }
            var pt = CGPoint.zero
            var sz = CGSize.zero
            guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
                  AXValueGetValue(sVal as! AXValue, .cgSize, &sz) else { return nil }
            guard sz.width >= 10, sz.height >= 10, sz.width <= captureRect.width * 1.1 else { return nil }
            return CGRect(origin: pt, size: sz)
        }

        var results: [[String: Any]] = []
        var seenKey = Set<String>()
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        let maxVisited = 260
        let maxResults = 42
        let maxDepth = 7

        while head < queue.count && head < maxVisited && results.count < maxResults {
            let (el, depth) = queue[head]
            head += 1

            let role = axString(el, kAXRoleAttribute)
            if interactiveRoles.contains(role) {
                var label = axString(el, kAXTitleAttribute)
                if label.isEmpty { label = axString(el, kAXDescriptionAttribute) }
                if label.isEmpty { label = axString(el, "AXPlaceholderValue") }
                if label.isEmpty && (role == "AXTextField" || role == "AXSearchField" || role == "AXTextArea") {
                    label = axString(el, kAXValueAttribute)
                    if label.isEmpty { label = roleCN[role] ?? "输入框" }
                }
                if !label.isEmpty, let frame = axFrame(el) {
                    let cx = frame.midX
                    let cy = frame.midY
                    if captureRect.contains(CGPoint(x: cx, y: cy)) {
                        let nx = Int(((cx - captureRect.minX) / captureRect.width * 1000.0).rounded())
                        let ny = Int(((cy - captureRect.minY) / captureRect.height * 1000.0).rounded())
                        let shortLabel = String(label.replacingOccurrences(of: "\n", with: " ").prefix(36))
                        let dedup = "\(role)|\(shortLabel)|\(nx/25)|\(ny/25)"
                        if seenKey.insert(dedup).inserted {
                            results.append([
                                "role": roleCN[role] ?? role,
                                "label": shortLabel,
                                "nx": max(0, min(1000, nx)),
                                "ny": max(0, min(1000, ny))
                            ])
                        }
                    }
                }
            }

            if depth < maxDepth {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for child in children.prefix(32) {
                        if queue.count >= maxVisited { break }
                        queue.append((child, depth + 1))
                    }
                }
            }
        }
        return results
    }

    func listDisplayResolutions() {
        if isSlice {
            writeControlJSON(["type": "resolution_list", "mode": "portrait", "items": []])
            return
        }

        let targetID = currentDisplayID
        let curMode = CGDisplayCopyDisplayMode(targetID)
        let curW = curMode?.width ?? 0
        let curH = curMode?.height ?? 0
        guard let allModes = CGDisplayCopyAllDisplayModes(targetID, nil) as? [CGDisplayMode] else { return }

        var seen = Set<String>()
        var usable: [(Int, Int, Bool)] = []
        for m in allModes where m.isUsableForDesktopGUI() {
            let isHiDPI = m.pixelWidth >= m.width * 2
            guard isHiDPI && m.width >= 1024 else { continue }
            let key = "\(m.width)x\(m.height)"
            if seen.insert(key).inserted {
                usable.append((m.width, m.height, m.width == curW && m.height == curH))
            }
        }
        usable.sort { $0.0 < $1.0 }
        let items: [[String: Any]] = usable.map { w, h, active in
            let tag = (w == 1470 && h == 956) ? " · 推荐" : ""
            return [
                "id": "\(w)x\(h)",
                "label": "\(w)×\(h) HiDPI\(tag)",
                "width": w,
                "height": h,
                "active": active
            ]
        }
        writeControlJSON(["type": "resolution_list", "mode": "landscape", "items": items])
    }

    func setDisplayResolution(id: String) async {
        if id.hasPrefix("portrait_") {
            return
        }

        let parts = id.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return }
        let targetID = currentDisplayID
        stateLock.withLock {
            if originalDisplayModes[targetID] == nil, let curMode = CGDisplayCopyDisplayMode(targetID) {
                originalDisplayModes[targetID] = curMode
            }
        }
        guard let allModes = CGDisplayCopyAllDisplayModes(targetID, nil) as? [CGDisplayMode] else { return }
        if let targetMode = allModes.first(where: { $0.width == w && $0.height == h && $0.pixelWidth >= $0.width * 2 && $0.isUsableForDesktopGUI() })
            ?? allModes.first(where: { $0.width == w && $0.height == h && $0.isUsableForDesktopGUI() }) {
            let err = CGDisplaySetDisplayMode(targetID, targetMode, nil)
            logErr("Set macOS display \(targetID) mode to \(w)x\(h) status=\(err.rawValue)")
            try? await Task.sleep(nanoseconds: 350_000_000)
            await stopStream()
            do {
                try await startCaptureForDisplay(displayID: targetID, isVirtual: false)
            } catch {
                logErr("setDisplayResolution capture restart failed: \(error.localizedDescription)")
                scheduleStreamRecovery()
            }
            listDisplayResolutions()
        }
    }

    func setAdaptiveFps(_ newFps: Int32) async {
        let clamped = max(15, min(144, newFps))
        preferredFps = clamped
        encoder.updateExpectedFrameRate(fps: clamped)
        if let s = self.stream, let cfg = self.lastStreamConfig {
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: clamped)
            try? await s.updateConfiguration(cfg)
        }
    }

    func setAdaptiveScale(_ newScale: Double) async {
        guard !isSlice else { return }
        let clamped = max(0.5, min(1.0, newScale))
        guard baseCaptureWidth > 0, baseCaptureHeight > 0 else { return }
        let newW = max(960, Int((Double(baseCaptureWidth) * clamped).rounded()) & ~1)
        let newH = max(540, Int((Double(baseCaptureHeight) * clamped).rounded()) & ~1)
        adaptiveScale = clamped
        guard let s = self.stream, let cfg = self.lastStreamConfig else { return }
        if cfg.width == newW && cfg.height == newH { return }
        encoder.reconfigure(width: Int32(newW), height: Int32(newH), fps: preferredFps, isMobile: false)
        cfg.width = newW
        cfg.height = newH
        do {
            try await s.updateConfiguration(cfg)
            logErr("Adaptive resolution updated live to \(newW)x\(newH) (scale=\(String(format: "%.2f", clamped)))")
        } catch {
            logErr("Adaptive resolution updateConfiguration failed: \(error.localizedDescription)")
        }
    }

    func applyVideoPrefs(fps newFps: Int32? = nil, maxWidth newMaxW: Int? = nil, showCursor: Bool? = nil, displayID: CGDirectDisplayID? = nil) async {
        let curBitrate = encoder.bitrateSnapshot().kbps
        // Fast live path when only FPS or cursor visibility changed: zero flicker, zero SCStream/VideoToolbox rebuild!
        if newMaxW == nil, displayID == nil, let s = self.stream, let cfg = self.lastStreamConfig {
            if let f = newFps {
                let effectiveFps = (f == 30 && curBitrate >= 16000) ? 60 : f
                await setAdaptiveFps(effectiveFps)
            }
            if let c = showCursor {
                showRemoteCursorOverride = c
                cfg.showsCursor = c
                try? await s.updateConfiguration(cfg)
            }
            return
        }
        if let f = newFps {
            // Keep smooth 60fps on high-bitrate Wi-Fi sessions even if an iOS client replays an old savedTargetFps=30!
            let effectiveFps = (f == 30 && curBitrate >= 16000) ? 60 : f
            preferredFps = max(15, min(144, effectiveFps))
        }
        if let w = newMaxW { preferredMaxWidth = max(960, min(2940, w)) }
        if let c = showCursor { showRemoteCursorOverride = c }
        if let d = displayID {
            let wasSlice = isSlice
            isSlice = false
            currentDisplayID = d
            if wasSlice {
                desiredZoomSteps = 0
                resetAppZoomIfNeeded()
                restoreFrontWindow()
            }
        }
        await stopStream()
        do {
            try await startCaptureForDisplay(displayID: currentDisplayID, isVirtual: false)
        } catch {
            logErr("applyVideoPrefs capture restart failed: \(error.localizedDescription)")
            scheduleStreamRecovery()
        }
        logErr("Applied UU video prefs: fps=\(preferredFps) maxW=\(preferredMaxWidth) cursor=\(String(describing: showRemoteCursorOverride)) display=\(currentDisplayID)")
    }

    func sendAppZoom(action: String) {
        let keyCode: CGKeyCode
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontPID = frontApp?.processIdentifier
        let steps: Int = stateLock.withLock {
            switch action {
            case "in":
                _desiredZoomSteps = min(8, _desiredZoomSteps + 1)
                if let pid = frontPID { zoomedAppPIDs.insert(pid) }
            case "out":
                _desiredZoomSteps = max(-4, _desiredZoomSteps - 1)
                if let pid = frontPID { zoomedAppPIDs.insert(pid) }
            default:
                _desiredZoomSteps = 0
                if let pid = frontPID { zoomedAppPIDs.remove(pid) }
            }
            return _desiredZoomSteps
        }
        switch action {
        case "in": keyCode = 0x18 // Equal (= / +)
        case "out": keyCode = 0x1B // Minus (-)
        default: keyCode = 0x1D // Digit0 (0)
        }
        let appName = frontApp?.localizedName ?? "unknown"
        logErr("App zoom action=\(action) steps=\(steps) keyCode=\(keyCode) frontmost=\(appName)")
        postCmdKey(keyCode)
    }

    func sendAppZoomSteps(_ steps: Int) {
        // Explicit A+/A- only; never replay unsolicited Cmd+/- bursts on reconnect or landscape switch!
        desiredZoomSteps = max(-4, min(8, steps))
    }

    func resetAppZoomIfNeeded() {
        let pids = stateLock.withLock { () -> [pid_t] in
            let list = Array(zoomedAppPIDs)
            zoomedAppPIDs.removeAll()
            return list
        }
        guard !pids.isEmpty else { return }
        for pid in pids {
            if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
                app.activate()
                usleep(60_000)
                postCmdKey(0x1D) // Cmd+0
                logErr("Auto-reset Mac app zoom (Cmd+0) for pid=\(pid)")
                usleep(30_000)
            }
        }
    }

    private func postCmdKey(_ keyCode: CGKeyCode) {
        // .privateState: synthetic Cmd must NEVER leak into the real HID modifier state (prevents stuck Cmd / Cmd+click)
        let src = CGEventSource(stateID: .privateState)
        if let cmdDown = CGEvent(keyboardEventSource: src, virtualKey: 0x37, keyDown: true),
           let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false),
           let cmdUp = CGEvent(keyboardEventSource: src, virtualKey: 0x37, keyDown: false) {
            for ev in [cmdDown, down, up, cmdUp] {
                ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
            }
            cmdDown.flags = .maskCommand
            down.flags = .maskCommand
            up.flags = .maskCommand
            cmdUp.flags = []
            cmdDown.post(tap: .cghidEventTap)
            usleep(12_000)
            down.post(tap: .cghidEventTap)
            usleep(25_000)
            up.post(tap: .cghidEventTap)
            usleep(12_000)
            cmdUp.post(tap: .cghidEventTap)
        }
    }

    /// Captures the current display as a crisp JPEG/PNG and streams it directly to iPhone via remote_file_*.
    func captureAndSendScreenshotToPhone() async {
        guard !isProcessShuttingDown() else { return }
        let targetID = currentDisplayID
        var cgImg: CGImage? = nil
        if #available(macOS 14.0, *),
           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
           let display = content.displays.first(where: { $0.displayID == targetID }) ?? content.displays.first {
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            let b = CGDisplayBounds(display.displayID)
            let outW = min(2560, max(1280, Int(b.width * 2))) & ~1
            let outH = max(720, Int((Double(outW) * Double(b.height) / max(1.0, Double(b.width))).rounded())) & ~1
            cfg.width = outW
            cfg.height = outH
            cfg.showsCursor = true
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cgImg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        }
        guard let img = cgImg else {
            writeControlJSON(["type": "remote_file_notice", "message": "Mac 截屏失败，请检查录屏权限"])
            return
        }
        let rep = NSBitmapImageRep(cgImage: img)
        guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.90]), !jpeg.isEmpty else {
            return
        }
        let ts = Int(Date().timeIntervalSince1970)
        InputInjector.sendImageDataToPhone(jpeg, name: "Mac截屏-\(ts).jpg")
    }

    /// Native AXUIElement window layout engine (maximize / left / right / center / split two apps side-by-side).
    func arrangeWindows(layout: String, appLeft: String, appRight: String) {
        let targetID = currentDisplayID
        guard let screen = screenForDisplayID(targetID) ?? NSScreen.main else { return }
        let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let vis = screen.visibleFrame
        // Convert AppKit bottom-left visibleFrame to AX top-left coordinates
        let axTop = primaryH - (vis.origin.y + vis.size.height)
        let axLeft = vis.origin.x
        let axW = vis.size.width
        let axH = vis.size.height

        func setFrontWindowFrame(forAppName name: String?, rect: CGRect) {
            if let name, !name.isEmpty {
                activateAppByName(name)
                usleep(220_000)
            }
            guard let app = NSWorkspace.shared.frontmostApplication else { return }
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var winRef: CFTypeRef?
            var targetWin: AXUIElement? = nil
            if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success, let w = winRef {
                targetWin = (w as! AXUIElement)
            } else if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winRef) == .success,
                      let arr = winRef as? [AXUIElement], let first = arr.first {
                targetWin = first
            }
            guard let win = targetWin else { return }
            var pos = rect.origin
            var sz = rect.size
            if let pv = AXValueCreate(.cgPoint, &pos) {
                AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pv)
            }
            if let sv = AXValueCreate(.cgSize, &sz) {
                AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sv)
            }
            if let pv = AXValueCreate(.cgPoint, &pos) {
                AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pv)
            }
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }

        switch layout {
        case "left":
            setFrontWindowFrame(forAppName: appLeft.isEmpty ? nil : appLeft, rect: CGRect(x: axLeft, y: axTop, width: floor(axW / 2.0), height: axH))
        case "right":
            let half = floor(axW / 2.0)
            setFrontWindowFrame(forAppName: appRight.isEmpty ? nil : appRight, rect: CGRect(x: axLeft + half, y: axTop, width: axW - half, height: axH))
        case "center":
            let cw = floor(axW * 0.78)
            let ch = floor(axH * 0.84)
            setFrontWindowFrame(forAppName: nil, rect: CGRect(x: axLeft + floor((axW - cw) / 2.0), y: axTop + floor((axH - ch) / 2.0), width: cw, height: ch))
        case "split":
            let half = floor(axW / 2.0)
            if !appLeft.isEmpty {
                setFrontWindowFrame(forAppName: appLeft, rect: CGRect(x: axLeft, y: axTop, width: half, height: axH))
            }
            if !appRight.isEmpty {
                setFrontWindowFrame(forAppName: appRight, rect: CGRect(x: axLeft + half, y: axTop, width: axW - half, height: axH))
            }
        default: // maximize
            setFrontWindowFrame(forAppName: nil, rect: CGRect(x: axLeft, y: axTop, width: axW, height: axH))
        }
    }

    func switchDisplayByCommand(index: Int, direction: String) async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return }
        let sorted = content.displays.sorted {
            CGDisplayBounds($0.displayID).origin.x < CGDisplayBounds($1.displayID).origin.x
        }
        guard !sorted.isEmpty else { return }
        var targetID = currentDisplayID
        if index >= 1 && index <= sorted.count {
            targetID = sorted[index - 1].displayID
        } else if direction == "main" {
            targetID = CGMainDisplayID()
        } else if direction == "next" || direction == "prev" {
            let curIdx = sorted.firstIndex(where: { $0.displayID == currentDisplayID }) ?? 0
            let delta = (direction == "prev") ? -1 : 1
            let nextIdx = (curIdx + delta + sorted.count) % sorted.count
            targetID = sorted[nextIdx].displayID
        }
        if targetID != currentDisplayID {
            await applyVideoPrefs(displayID: targetID)
            await listDisplays()
        }
    }

    func startMainDisplay(targetDisplayID: CGDirectDisplayID = 0) async throws {
        await stopStream()
        isSlice = false
        if desiredZoomSteps == 0 {
            resetAppZoomIfNeeded()
        }
        if targetDisplayID == 0 {
            restoreFrontWindow()
        }
        let chosenID = targetDisplayID != 0 ? targetDisplayID : physicalMainDisplayID
        try await startCaptureForDisplay(displayID: chosenID, isVirtual: false)
    }

    func snapshotAllWindowsBeforePortrait() {
        sliceLock.lock()
        savedAllWindows.removeAll()
        sliceLock.unlock()
        var captured: [(AXUIElement, CGPoint, CGSize)] = []
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular
        }
        for app in apps {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var winsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
                  let wins = winsRef as? [AXUIElement] else { continue }
            for axWin in wins {
                var posRef: CFTypeRef?
                var sizeRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(axWin, kAXPositionAttribute as CFString, &posRef) == .success,
                   AXUIElementCopyAttributeValue(axWin, kAXSizeAttribute as CFString, &sizeRef) == .success,
                   let pv = cfToAXValue(posRef), let sv = cfToAXValue(sizeRef) {
                    var origPos = CGPoint.zero
                    var origSize = CGSize.zero
                    AXValueGetValue(pv, .cgPoint, &origPos)
                    AXValueGetValue(sv, .cgSize, &origSize)
                    if origSize.width >= 100 && origSize.height >= 100 {
                        captured.append((axWin, origPos, origSize))
                    }
                }
            }
        }
        sliceLock.lock()
        savedAllWindows = captured
        sliceLock.unlock()
        logErr("Snapshotted \(captured.count) original landscape windows before switching to portrait")
    }

    /// Safety net: pull ONLY orphaned windows that ended up off ALL active displays back onto the main display.
    /// Multi-display safe: windows intentionally placed on a secondary monitor are NEVER dragged back!
    func clampAllWindowsOnScreen() {
        let b = CGDisplayBounds(physicalMainDisplayID)
        guard b.width >= 800 else { return }
        var activeDisplayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(16, &activeDisplayIDs, &displayCount)
        let allDisplayRects: [CGRect] = (0..<Int(displayCount)).map { CGDisplayBounds(activeDisplayIDs[$0]) }
        let validRects = allDisplayRects.isEmpty ? [b] : allDisplayRects

        var minY: CGFloat = b.origin.y + 25
        var visH: CGFloat = b.height - 25
        if let s = screenForDisplayID(physicalMainDisplayID) {
            let menuBarH = max(0, s.frame.maxY - s.visibleFrame.maxY)
            minY = b.origin.y + menuBarH
            visH = max(300, s.visibleFrame.height)
        }
        var moved = 0
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var winsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
                  let wins = winsRef as? [AXUIElement] else { continue }
            for axWin in wins {
                var posRef: CFTypeRef?, sizeRef: CFTypeRef?
                var pos = CGPoint.zero, size = CGSize.zero
                guard AXUIElementCopyAttributeValue(axWin, kAXPositionAttribute as CFString, &posRef) == .success,
                      AXUIElementCopyAttributeValue(axWin, kAXSizeAttribute as CFString, &sizeRef) == .success,
                      let pv = cfToAXValue(posRef), let sv = cfToAXValue(sizeRef) else { continue }
                AXValueGetValue(pv, .cgPoint, &pos)
                AXValueGetValue(sv, .cgSize, &size)
                guard size.width >= 100, size.height >= 100 else { continue }
                let winRect = CGRect(origin: pos, size: size)
                // If the window's titlebar/center sits comfortably inside ANY active display (e.g. external monitor), leave it alone!
                let onAnyDisplay = validRects.contains { dRect in
                    let inter = dRect.intersection(winRect)
                    return !inter.isNull && inter.width >= min(160, size.width * 0.5) && inter.height >= 60
                }
                if onAnyDisplay { continue }
                var newSize = CGSize(width: min(size.width, b.width), height: min(size.height, visH))
                if newSize != size, let sAX = AXValueCreate(.cgSize, &newSize) {
                    AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, sAX)
                }
                var newPos = CGPoint(
                    x: min(max(b.minX, pos.x), b.maxX - newSize.width),
                    y: min(max(minY, pos.y), minY + visH - newSize.height)
                )
                if let pAX = AXValueCreate(.cgPoint, &newPos) {
                    AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, pAX)
                }
                moved += 1
                logErr("Pulled orphaned off-screen window back: \(app.localizedName ?? "") (\(Int(pos.x)),\(Int(pos.y))) -> (\(Int(newPos.x)),\(Int(newPos.y)))")
            }
        }
        if moved > 0 { logErr("Clamped \(moved) off-screen windows back onto the main display") }
    }

    func restoreFrontWindow() {
        let enteredSlice = stateLock.withLock { () -> Bool in
            let v = didEnterSliceMode
            didEnterSliceMode = false
            return v
        }
        sliceLock.lock()
        let snapshot = savedAllWindows
        savedAllWindows.removeAll()
        activeSliceOffsetX = 0
        lastFittedActualWidth = 0
        lastFittedPID = -1
        lastFittedWinTitle = ""
        manualSlicePanActive = false
        sliceLock.unlock()

        guard enteredSlice || !snapshot.isEmpty else {
            return
        }
        defer { clampAllWindowsOnScreen() }

        var restored = 0
        var restoredWins: [AXUIElement] = []
        for (axWin, origPos, origSize) in snapshot {
            var p = origPos
            var s = origSize
            if let pAX = AXValueCreate(.cgPoint, &p) {
                AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, pAX)
            }
            if let sAX = AXValueCreate(.cgSize, &s) {
                AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, sAX)
            }
            restoredWins.append(axWin)
            restored += 1
        }

        // Safety net: also expand any standard window opened/shrunk DURING portrait mode (not in initial snapshot) that stayed <= 820pt wide on the main display!
        let mainBounds = CGDisplayBounds(physicalMainDisplayID)
        var expanded = 0
        if enteredSlice && mainBounds.width >= 1100 {
            let mainScreen = screenForDisplayID(physicalMainDisplayID)
            let vf = mainScreen?.visibleFrame
            let targetW = vf?.width ?? mainBounds.width
            let targetH = vf?.height ?? max(700, mainBounds.height - 100)
            let topY: CGFloat = mainScreen.map { max(0, $0.frame.maxY - $0.visibleFrame.maxY) } ?? 30
            let leftInset: CGFloat = mainScreen.map { max(0, $0.visibleFrame.origin.x - $0.frame.origin.x) } ?? 0
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                var winsRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
                      let wins = winsRef as? [AXUIElement] else { continue }
                for axWin in wins {
                    if restoredWins.contains(where: { CFEqual($0, axWin) }) { continue }
                    var posRef: CFTypeRef?, szRef: CFTypeRef?
                    var curPos = CGPoint.zero, curSize = CGSize.zero
                    if AXUIElementCopyAttributeValue(axWin, kAXPositionAttribute as CFString, &posRef) == .success,
                       let pv = cfToAXValue(posRef) {
                        AXValueGetValue(pv, .cgPoint, &curPos)
                    }
                    if AXUIElementCopyAttributeValue(axWin, kAXSizeAttribute as CFString, &szRef) == .success,
                       let sv = cfToAXValue(szRef) {
                        AXValueGetValue(sv, .cgSize, &curSize)
                    }
                    // Only expand windows actually positioned on the main display's X and Y bounds (never vertically stacked external monitors!)
                    guard curPos.x >= mainBounds.minX - 20 && curPos.x <= mainBounds.maxX &&
                          curPos.y >= mainBounds.minY - 20 && curPos.y <= mainBounds.maxY else { continue }
                    if curSize.width >= 440 && curSize.width <= 820 && curSize.height >= 600 {
                        var p = CGPoint(x: mainBounds.origin.x + leftInset, y: mainBounds.origin.y + topY)
                        var s = CGSize(width: targetW, height: targetH)
                        if let pAX = AXValueCreate(.cgPoint, &p) {
                            AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, pAX)
                        }
                        if let sAX = AXValueCreate(.cgSize, &s) {
                            AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, sAX)
                        }
                        expanded += 1
                    }
                }
            }
        }
        logErr("Restored \(restored) snapshotted windows + expanded \(expanded) portrait-narrowed windows back to landscape")
    }

    func setAudioEnabled(_ enabled: Bool) {
        delegate.audioEncoder.setEnabled(enabled)
        logErr("System audio streaming \(enabled ? "ENABLED" : "MUTED")")
        // Dynamically enable/disable SCStream audio capture on demand so muted sessions waste zero CoreAudio CPU
        enqueueStreamOp { [weak self] in
            guard let self, let s = self.stream, let cfg = self.lastStreamConfig else { return }
            if cfg.capturesAudio != enabled {
                cfg.capturesAudio = enabled
                try? await s.updateConfiguration(cfg)
            }
        }
    }

    func cleanupAndRestoreSync() {
        markProcessShuttingDown()
        // Serialize all concurrent shutdown callers: a second caller blocks here until full restoration completes (never exits early mid-restore!)
        cleanupLock.lock()
        defer { cleanupLock.unlock() }
        let alreadyCleaned = stateLock.withLock { () -> Bool in
            if cleanedUp { return true }
            cleanedUp = true
            portraitFitTimer?.cancel()
            portraitFitTimer = nil
            lockMonitorTimer?.cancel()
            lockMonitorTimer = nil
            return false
        }
        if alreadyCleaned {
            return
        }
        InputInjector.stopAutoClipboardSync()

        isSlice = false
        delegate.audioEncoder.setEnabled(false)
        PrivacyScreenManager.setEnabled(false)
        desiredZoomSteps = 0
        resetAppZoomIfNeeded()
        injector.releaseAllButtonsAndModifiers()
        let modesToRestore = stateLock.withLock { () -> [CGDirectDisplayID: CGDisplayMode] in
            let copy = originalDisplayModes
            originalDisplayModes.removeAll()
            return copy
        }
        for (restoreID, origMode) in modesToRestore {
            _ = CGDisplaySetDisplayMode(restoreID, origMode, nil)
            logErr("Restored original macOS display resolution on display \(restoreID)")
        }
        restoreFrontWindow()
        usleep(50_000)
    }

    func emergencyLocalTakeover() {
        logErr("LOCAL_TAKEOVER: Triple-ESC detected on Mac keyboard! Restoring main display and ending remote session.")
        markProcessShuttingDown()
        // Immediately restore hardware backlight first so physical Mac screen lights up even if stdout is stalled
        PrivacyScreenManager.setEnabled(false)
        // Send local_takeover asynchronously with bounded wait so a full stdout pipe can never deadlock recovery
        let notified = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            writeControlJSON(["type": "local_takeover"])
            notified.signal()
        }
        cleanupAndRestoreSync()
        _ = notified.wait(timeout: .now() + .milliseconds(80))
        exit(0)
    }

    func switchDisplayMode(mode: String) async {
        do {
            if mode == "portrait" || mode == "slice" {
                if Self.isScreenLocked() {
                    stateLock.withLock { pendingPortraitAfterUnlock = true }
                    writeControlJSON(["type": "screen_locked", "locked": true])
                    if isSlice || stream == nil { try await startMainDisplay() }
                    return
                }
                stateLock.withLock { pendingPortraitAfterUnlock = false }
                if isSlice && stream != nil {
                    let isManual = sliceLock.withLock { manualSlicePanActive }
                    if !isManual {
                        fitFrontWindowToSlice()
                    }
                    encoder.requestKeyframe()
                    return
                }
                try await startSliceMode()
            } else {
                stateLock.withLock { pendingPortraitAfterUnlock = false }
                if !isSlice && stream != nil {
                    encoder.requestKeyframe()
                    return
                }
                try await startMainDisplay()
            }
        } catch {
            logErr("switchDisplayMode(\(mode)) failed: \(error.localizedDescription)")
            scheduleStreamRecovery()
        }
    }

    // MARK: - Native Slice Mode (竖屏 = 原生屏竖条: zero virtual display, zero mirroring, zero private API!)

    private let sliceLock = NSLock()
    private var activeSliceOffsetX: CGFloat = 0
    private var lastStreamConfig: SCStreamConfiguration?
    private var baseCaptureWidth: Int = 0
    private var baseCaptureHeight: Int = 0
    private var adaptiveScale: Double = 1.0
    private var manualSlicePanActive: Bool = false
    private var slicePanUpdating: Bool = false
    private var pendingSliceUpdate: Bool = false
    private var lastFittedActualWidth: CGFloat = 0
    private var userWidenedPIDs: Set<pid_t> = []

    private func leftDockInset() -> CGFloat {
        if let s = screenForDisplayID(physicalMainDisplayID) {
            let ld = s.visibleFrame.origin.x - s.frame.origin.x
            if ld >= 0 && ld <= 200 { return ld }
        }
        return 0
    }

    private func applySliceOffsetLive() {
        sliceLock.lock()
        pendingSliceUpdate = true
        if slicePanUpdating {
            sliceLock.unlock()
            return
        }
        slicePanUpdating = true
        sliceLock.unlock()
        enqueueStreamOp { [weak self] in
            guard let self else { return }
            while true {
                let nextTarget: CGFloat? = self.sliceLock.withLock {
                    let shouldRun = self.pendingSliceUpdate
                    self.pendingSliceUpdate = false
                    if !shouldRun {
                        self.slicePanUpdating = false
                        return nil
                    }
                    return self.activeSliceOffsetX
                }
                guard let rawOff = nextTarget else { break }
                guard self.isSlice, let s = self.stream, let cfg = self.lastStreamConfig else {
                    self.sliceLock.withLock { self.slicePanUpdating = false }
                    break
                }
                let b = CGDisplayBounds(self.physicalMainDisplayID)
                let ld = self.leftDockInset()
                let curR = self.currentSliceRect(offsetX: ld)
                let maxOff = max(ld, b.width - curR.width)
                let targetOff = max(ld, min(maxOff, rawOff))
                cfg.sourceRect = CGRect(x: targetOff, y: 0, width: curR.width, height: curR.height)
                // Atomically synchronize InputInjector crop origin with SCStream sourceRect inside streamOpChain
                self.injector.setTargetDisplay(self.physicalMainDisplayID, croppedHeight: curR.height, croppedWidth: curR.width, croppedOriginX: targetOff)
                try? await s.updateConfiguration(cfg)
            }
        }
    }

    func panSlice(dx: CGFloat) {
        guard isSlice else { return }
        let b = CGDisplayBounds(physicalMainDisplayID)
        let ld = leftDockInset()
        let r = currentSliceRect(offsetX: ld)
        let maxOff = max(ld, b.width - r.width)
        sliceLock.lock()
        let base = max(ld, activeSliceOffsetX)
        let next = max(ld, min(maxOff, base + dx))
        manualSlicePanActive = true
        let changed = abs(next - activeSliceOffsetX) >= 0.5
        if changed {
            activeSliceOffsetX = next
        }
        sliceLock.unlock()
        guard changed else { return }
        applySliceOffsetLive()
    }

    func resetSlicePan() {
        guard isSlice else { return }
        sliceLock.lock()
        manualSlicePanActive = false
        sliceLock.unlock()
        fitFrontWindowToSlice()
        let off = sliceLock.withLock { activeSliceOffsetX }
        logErr("Reset manual slice pan to auto-framed position offsetX=\(Int(off))pt")
    }

    /// Portrait strip on the physical main display: full height (menu bar → above Dock), accounts for left Dock if present.
    private func currentSliceRect(offsetX: CGFloat? = nil) -> CGRect {
        let b = CGDisplayBounds(physicalMainDisplayID)
        var bottomDock: CGFloat = 0
        var leftDock: CGFloat = 0
        if let s = screenForDisplayID(physicalMainDisplayID) {
            let d = s.visibleFrame.origin.y - s.frame.origin.y
            if d >= 0 && d <= 200 { bottomDock = d }
            let ld = s.visibleFrame.origin.x - s.frame.origin.x
            if ld >= 0 && ld <= 200 { leftDock = ld }
        }
        let h = max(400, b.height - bottomDock)
        let usableW = max(320, b.width - leftDock)
        let w = min(usableW, (h * 0.5505).rounded())
        sliceLock.lock()
        let curOff = activeSliceOffsetX
        sliceLock.unlock()
        let effOff = max(leftDock, min(b.width - w, offsetX ?? curOff))
        return CGRect(x: b.origin.x + effOff, y: b.origin.y, width: w, height: h)
    }

    private func preferredSliceWindowWidth(for bundleID: String?, defaultWidth: CGFloat) -> CGFloat {
        // OpenCode hides its left sidebar toggle below 860pt; keep it at 860pt so the top-left sidebar button
        // and right Review/Files pane remain accessible (default slice frames the main chat column; 2-finger pan reveals both sides).
        if bundleID == "ai.opencode.desktop" {
            return 860
        }
        return defaultWidth
    }

    /// Computes the optimal horizontal slice offset for the frontmost app based on its ACTUAL width after shrinking.
    /// - OpenCode (ai.opencode.desktop) -> leftDock + 16pt (frames main chat pane at 860pt desktop layout with top-left sidebar toggle visible)
    /// - Apps that fit <= sliceW (Safari, Notes, Terminal, Finder) -> x = leftDock (100% full window, zero clipping)
    /// - Apps with ~500pt min-width (Antigravity, Chrome, ChatGPT) -> shift right by excess-7 (~24pt) to expose the full right edge & Send button
    /// - Wide 2-column apps (> sliceW + 48pt, e.g. System Settings) -> align to the right content pane
    private func updateSliceOffsetForActualWindowWidth(_ actualW: CGFloat, bundleID: String? = nil) {
        guard isSlice else { return }
        let b = CGDisplayBounds(physicalMainDisplayID)
        let ld = leftDockInset()
        let r = currentSliceRect(offsetX: ld)
        let maxOff = max(ld, b.width - r.width)
        let excess = actualW - r.width
        let relDesired: CGFloat
        if bundleID == "ai.opencode.desktop" && actualW >= 800 {
            relDesired = 16
        } else if excess <= 8 {
            relDesired = 0
        } else if excess <= 48 {
            relDesired = max(0, (excess - 7).rounded())
        } else {
            relDesired = max(0, (actualW - r.width).rounded())
        }
        let desired = max(ld, min(maxOff, ld + relDesired))
        sliceLock.lock()
        let prevOff = activeSliceOffsetX
        let shouldUpdate = abs(desired - prevOff) >= 2
        if shouldUpdate {
            activeSliceOffsetX = desired
        }
        sliceLock.unlock()
        guard shouldUpdate else { return }
        applySliceOffsetLive()
        logErr("Auto-framed slice offsetX=\(Int(desired))pt (leftDock=\(Int(ld))pt) for front window width=\(Int(actualW))pt bundle=\(bundleID ?? "unknown")")
    }

    func startSliceMode() async throws {
        await stopStream()
        let ld = leftDockInset()
        let needsSnap = sliceLock.withLock {
            manualSlicePanActive = false
            activeSliceOffsetX = ld
            lastFittedActualWidth = 0
            lastFittedPID = -1
            lastFittedWinTitle = ""
            healAttempts = 0
            userWidenedPIDs.removeAll()
            return savedAllWindows.isEmpty
        }
        if needsSnap {
            snapshotAllWindowsBeforePortrait()
        }
        stateLock.withLock {
            _isSlice = true
            didEnterSliceMode = true
        }
        fitFrontWindowToSlice()
        try await startCaptureForDisplay(displayID: physicalMainDisplayID, isVirtual: false)
        let r = currentSliceRect()
        logErr("Entered native portrait slice mode: \(Int(r.width))x\(Int(r.height))pt")
        // Post-wake / Electron settle pass: ensure front window actually shrank after SCStream & wake stabilize
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !isProcessShuttingDown(), self.isSlice else { return }
            let isManual = self.sliceLock.withLock { self.manualSlicePanActive }
            if !isManual {
                self.autoFitFrontWindowIfNeeded(force: true)
            }
        }
    }

    private func readAXSize(_ axWin: AXUIElement) -> CGSize {
        var sizeRef: CFTypeRef?
        var sz = CGSize.zero
        if AXUIElementCopyAttributeValue(axWin, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let sv = cfToAXValue(sizeRef) {
            AXValueGetValue(sv, .cgSize, &sz)
        }
        return sz
    }

    private func readAXPosition(_ axWin: AXUIElement) -> CGPoint {
        var posRef: CFTypeRef?
        var pt = CGPoint.zero
        if AXUIElementCopyAttributeValue(axWin, kAXPositionAttribute as CFString, &posRef) == .success,
           let pv = cfToAXValue(posRef) {
            AXValueGetValue(pv, .cgPoint, &pt)
        }
        return pt
    }

    private func isAXPopupWindow(_ axWin: AXUIElement, size: CGSize) -> Bool {
        var subroleRef: CFTypeRef?
        let subrole = (AXUIElementCopyAttributeValue(axWin, kAXSubroleAttribute as CFString, &subroleRef) == .success) ? (subroleRef as? String ?? "") : ""
        return ["AXDialog", "AXSheet", "AXSystemDialog", "AXFloatingWindow"].contains(subrole) || size.width < 300 || size.height < 240
    }

    private func isAXMinimized(_ axWin: AXUIElement) -> Bool {
        var minRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axWin, kAXMinimizedAttribute as CFString, &minRef) == .success,
           let m = minRef as? Bool {
            return m
        }
        return false
    }

    private func extractWindowsForApp(_ app: NSRunningApplication) -> (popupWin: AXUIElement?, mainWin: AXUIElement?) {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var popupWin: AXUIElement? = nil
        var mainWin: AXUIElement? = nil

        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let axWin = cfToAXUIElement(focusedRef) {
            let sz = readAXSize(axWin)
            if isAXPopupWindow(axWin, size: sz) {
                popupWin = axWin
            } else if !isAXMinimized(axWin) {
                mainWin = axWin
            }
        }

        if mainWin == nil {
            var mainRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &mainRef) == .success,
               let axWin = cfToAXUIElement(mainRef) {
                let sz = readAXSize(axWin)
                if !isAXPopupWindow(axWin, size: sz) && !isAXMinimized(axWin) {
                    mainWin = axWin
                }
            }
        }

        if mainWin == nil {
            var winsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
               let wins = winsRef as? [AXUIElement] {
                var bestWin: AXUIElement? = nil
                var bestArea: CGFloat = 0
                for w in wins {
                    if isAXMinimized(w) { continue }
                    let sz = readAXSize(w)
                    if isAXPopupWindow(w, size: sz) { continue }
                    let area = sz.width * sz.height
                    if area > bestArea {
                        bestArea = area
                        bestWin = w
                    }
                }
                mainWin = bestWin
            }
        }
        return (popupWin, mainWin)
    }

    /// Resolves the best visible standard Mac window to fit into the portrait slice.
    /// Falls back from frontmostApplication's focused window -> main window -> AXWindows -> topmost on-screen window!
    private func resolvePortraitTargetWindow() -> (app: NSRunningApplication, popupWin: AXUIElement?, mainWin: AXUIElement?)? {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != "com.apple.loginwindow" {
            let extracted = extractWindowsForApp(front)
            if extracted.mainWin != nil || extracted.popupWin != nil {
                return (front, extracted.popupWin, extracted.mainWin)
            }
        }
        // Fallback: frontmost app is a menubar/accessory app, Finder desktop, or transiently has no focused AX window ->
        // pick the topmost visible layer-0 standard window on screen!
        if let winList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            var triedPIDs = Set<pid_t>()
            for info in winList {
                let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
                guard layer == 0 else { continue }
                guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                      let w = (boundsDict["Width"] as? NSNumber)?.doubleValue,
                      let h = (boundsDict["Height"] as? NSNumber)?.doubleValue,
                      w >= 300, h >= 240 else { continue }
                guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      !triedPIDs.contains(pid) else { continue }
                triedPIDs.insert(pid)
                guard let app = NSRunningApplication(processIdentifier: pid),
                      app.activationPolicy == .regular,
                      app.bundleIdentifier != "com.apple.loginwindow" else { continue }
                let extracted = extractWindowsForApp(app)
                if extracted.mainWin != nil {
                    return (app, extracted.popupWin, extracted.mainWin)
                }
            }
        }
        return nil
    }

    /// Moves/sizes the frontmost standard window into the slice (AX only — NO Window→Fill, which would fill the whole screen).
    private func fitFrontWindowToSlice() {
        guard let target = resolvePortraitTargetWindow() else {
            let frontName = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
            logErr("fitFrontWindowToSlice skipped: no resizable window found (front=\(frontName))")
            return
        }
        let app = target.app
        let r = currentSliceRect()
        var topY: CGFloat = r.origin.y + 25
        var availH: CGFloat = r.height - 25
        var leftDock: CGFloat = 0
        if let s = screenForDisplayID(physicalMainDisplayID) {
            let menuBarH = max(0, s.frame.maxY - s.visibleFrame.maxY)
            topY = r.origin.y + menuBarH
            availH = max(300, s.visibleFrame.height)
            let ld = s.visibleFrame.origin.x - s.frame.origin.x
            if ld >= 0 && ld <= 200 { leftDock = ld }
        }
        if let popupWin = target.popupWin {
            let popSz = readAXSize(popupWin)
            let w = min(popSz.width, r.width - 16)
            var p = CGPoint(x: r.origin.x + max(8, (r.width - w) / 2), y: topY + max(10, (availH - popSz.height) / 2))
            if let pAX = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(popupWin, kAXPositionAttribute as CFString, pAX) }
        }
        guard let axWin = target.mainWin else { return }

        let curSize = readAXSize(axWin)
        let b = CGDisplayBounds(physicalMainDisplayID)
        let targetW = preferredSliceWindowWidth(for: app.bundleIdentifier, defaultWidth: r.width)
        var p = CGPoint(x: b.origin.x + leftDock, y: topY)
        if let pAX = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, pAX) }
        var s = CGSize(width: targetW, height: availH)
        if let sAX = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, sAX) }
        // Read back ACTUAL window width after shrinking; if first attempt was ignored/clamped, retry size-first then position!
        var actualSz = readAXSize(axWin)
        if actualSz.width > targetW + 60 && abs(actualSz.width - curSize.width) < 4 {
            if let sAX = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, sAX) }
            if let pAX = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, pAX) }
            actualSz = readAXSize(axWin)
        }
        var titleRef: CFTypeRef?
        let title = (AXUIElementCopyAttributeValue(axWin, kAXTitleAttribute as CFString, &titleRef) == .success) ? (titleRef as? String ?? "") : ""
        if actualSz.width >= 200 {
            sliceLock.lock()
            lastFittedPID = app.processIdentifier
            lastFittedWinTitle = title
            lastFittedActualWidth = actualSz.width
            sliceLock.unlock()
            if abs(curSize.width - actualSz.width) >= 10 || actualSz.width > r.width + 8 {
                logErr("Fitted portrait window bundle=\(app.bundleIdentifier ?? "unknown") (\(Int(curSize.width))x\(Int(curSize.height)) -> \(Int(actualSz.width))x\(Int(actualSz.height))pt, targetW=\(Int(targetW)))")
            }
            updateSliceOffsetForActualWindowWidth(actualSz.width, bundleID: app.bundleIdentifier)
        }
    }

    /// Watcher hook: keep newly focused windows inside the slice (bounded retries per window, never loops).
    /// Respects local user manual widening so it never fights the user at the Mac desk!
    private func autoFitSliceIfNeeded(force: Bool = false) {
        guard let target = resolvePortraitTargetWindow(),
              let axWin = target.mainWin else { return }
        let app = target.app
        sliceLock.lock()
        let widened = userWidenedPIDs.contains(app.processIdentifier)
        sliceLock.unlock()
        if widened && !force { return }
        var titleRef: CFTypeRef?
        let title = (AXUIElementCopyAttributeValue(axWin, kAXTitleAttribute as CFString, &titleRef) == .success) ? (titleRef as? String ?? "") : ""
        let pos = readAXPosition(axWin)
        let size = readAXSize(axWin)
        let r = currentSliceRect()
        let b = CGDisplayBounds(physicalMainDisplayID)
        let ld = leftDockInset()
        let expectedW = preferredSliceWindowWidth(for: app.bundleIdentifier, defaultWidth: r.width)
        let outside = pos.x < b.minX + ld - 2 || pos.x > b.minX + ld + 120 || (pos.x + size.width) > (b.minX + ld + expectedW + 120) || (expectedW > r.width + 60 && size.width < expectedW - 60)

        let now = Date()
        enum FitAction {
            case fitNewWindow
            case frameNewWindow
            case widenedByUser
            case skip
            case healWindow
        }
        let action: FitAction = sliceLock.withLock {
            if app.processIdentifier != lastFittedPID || title != lastFittedWinTitle {
                lastFittedPID = app.processIdentifier
                lastFittedWinTitle = title
                manualSlicePanActive = false
                lastFittedActualWidth = outside ? 0 : (size.width >= 200 ? size.width : 0)
                healAttempts = 0
                lastHealAt = now
                if outside {
                    return .fitNewWindow
                } else if size.width >= 200 {
                    return .frameNewWindow
                }
                return .skip
            }
            // Only treat as user manual widening if we ACTUALLY shrank this window earlier (prevFittedW >= 200) and it was widened well past that!
            let prevFittedW = lastFittedActualWidth
            let refW = max(expectedW, prevFittedW)
            if !force && prevFittedW >= 200 && size.width > refW + 120 {
                userWidenedPIDs.insert(app.processIdentifier)
                return .widenedByUser
            }
            if manualSlicePanActive && !force {
                return .skip
            }
            guard outside else { return .skip }
            if !force {
                guard healAttempts < 4, now.timeIntervalSince(lastHealAt) > 1.5 else { return .skip }
                healAttempts += 1
            }
            lastHealAt = now
            return .healWindow
        }

        switch action {
        case .fitNewWindow, .healWindow:
            fitFrontWindowToSlice()
        case .frameNewWindow:
            updateSliceOffsetForActualWindowWidth(size.width, bundleID: app.bundleIdentifier)
        case .widenedByUser:
            logErr("User manually widened \(app.localizedName ?? "window") to \(Int(size.width))pt; pausing auto portrait fit")
        case .skip:
            break
        }
    }

    private func stopStream() async {
        // Stop SCStream FIRST before resetting delegate so trailing frames never re-arm idle refresh timers!
        if let s = stream {
            stream = nil
            try? await s.stopCapture()
        }
        delegate.reset()
    }

    private func wakeDisplayIfNeeded() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = ["-u", "-d", "-t", "15"]
        try? p.run()
    }

    private func startCaptureForDisplay(displayID: CGDirectDisplayID, isVirtual: Bool) async throws {
        // Wake Mac display automatically if it went to display-sleep while user is away!
        wakeDisplayIfNeeded()

        var targetDisplay: SCDisplay?
        for attempt in 0..<10 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let found = content.displays.first(where: { $0.displayID == displayID }) {
                targetDisplay = found
                break
            }
            if let mainFound = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) {
                // When mirrored, macOS may expose only the mirror set's primary displayID
                if !isVirtual || mainFound.height > mainFound.width {
                    targetDisplay = mainFound
                    break
                }
            }
            if !isVirtual, let anyFirst = content.displays.first {
                targetDisplay = anyFirst
                break
            }
            if attempt == 0 {
                wakeDisplayIfNeeded()
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }

        guard let display = targetDisplay else {
            throw NSError(domain: "MyRemote", code: 2, userInfo: [NSLocalizedDescriptionKey: "Display \(displayID) not found in SCShareableContent"])
        }

        var outW: Int
        var outH: Int
        let targetFps: Int32
        var cropOriginX: CGFloat = 0
        var cropHeight: CGFloat? = nil
        var cropWidth: CGFloat? = nil
        if isSlice {
            // Native portrait slice: capture ONLY the portrait strip at >= 1440px wide (exceeds iPhone 15 Pro Max's 1290px width for razor-sharp Retina text!)
            let b = CGDisplayBounds(physicalMainDisplayID)
            let r = currentSliceRect()
            cropOriginX = r.origin.x - b.origin.x
            cropWidth = r.width
            cropHeight = r.height
            outW = max(1440, Int(r.width * 2)) & ~1
            outH = Int((CGFloat(outW) * r.height / r.width).rounded()) & ~1
            // Guard against H.264 4096px hardware encoder ceiling on 4K 1x displays (e.g. 2160pt tall -> 4320px!)
            let maxSide = max(outW, outH)
            if maxSide > 3840 {
                let scale = 3840.0 / Double(maxSide)
                outW = max(2, Int((Double(outW) * scale).rounded()) & ~1)
                outH = max(2, Int((Double(outH) * scale).rounded()) & ~1)
            }
            targetFps = preferredFps
        } else {
            // Capture true native physical pixels (Retina 2x -> 2940 1:1; 1x external monitor -> true 1x without 2.34x fake upscaling)
            var scaleFactor: Double = 2.0
            if let mode = CGDisplayCopyDisplayMode(display.displayID), mode.width > 0 {
                scaleFactor = max(1.0, min(2.0, Double(mode.pixelWidth) / Double(mode.width)))
            } else if let scr = screenForDisplayID(display.displayID) {
                scaleFactor = max(1.0, min(2.0, Double(scr.backingScaleFactor)))
            }
            outW = Int((Double(display.width) * scaleFactor).rounded())
            outH = Int((Double(display.height) * scaleFactor).rounded())
            let capW = min(maxDimension, preferredMaxWidth)
            if outW > capW {
                let scale = Double(capW) / Double(outW)
                outW = capW
                outH = Int(Double(outH) * scale)
            }
            targetFps = preferredFps
        }
        outW = (outW / 2) * 2
        outH = (outH / 2) * 2
        if isSlice {
            baseCaptureWidth = 0
            baseCaptureHeight = 0
            adaptiveScale = 1.0
        } else {
            baseCaptureWidth = outW
            baseCaptureHeight = outH
            if adaptiveScale < 0.99 {
                outW = max(960, Int((Double(baseCaptureWidth) * adaptiveScale).rounded()) & ~1)
                outH = max(540, Int((Double(baseCaptureHeight) * adaptiveScale).rounded()) & ~1)
            }
        }
        currentDisplayID = display.displayID

        injector.setTargetDisplay(display.displayID, croppedHeight: cropHeight, croppedWidth: cropWidth, croppedOriginX: cropOriginX)
        // Pure-native iOS WebRTC.framework + Desktop browsers both hardware-decode H.264 High/CABAC + Full-Range sRGB!
        encoder.reconfigure(width: Int32(outW), height: Int32(outH), fps: targetFps, isMobile: isSlice)
        logErr("READY \(outW) \(outH) @ \(targetFps)fps displayID=\(display.displayID) slice=\(isSlice)")

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = outW
        config.height = outH
        config.preservesAspectRatio = true
        if #available(macOS 14.0, *) {
            config.captureResolution = .best
        }
        if let ch = cropHeight, let cw = cropWidth {
            config.sourceRect = CGRect(x: cropOriginX, y: 0, width: cw, height: ch)
        }
        config.minimumFrameInterval = CMTime(value: 1, timescale: targetFps)
        // Full-Range sRGB + explicit BT.709 YCbCr matrix so ScreenCaptureKit matches VideoToolbox ITU_R_709_2!
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        config.showsCursor = showRemoteCursorOverride ?? (isVirtual || isSlice)
        config.queueDepth = 6
        config.capturesAudio = delegate.audioEncoder.enabled
        config.sampleRate = 48000
        config.channelCount = 2

        let s = SCStream(filter: filter, configuration: config, delegate: delegate)
        self.lastStreamConfig = config
        try s.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: captureQueue)
        try? s.addStreamOutput(delegate, type: .audio, sampleHandlerQueue: audioQueue)
        try await s.startCapture()
        self.stream = s
        stateLock.withLock { self.streamRecoverAttempts = 0 }
    }
}

// MARK: - CGEvent Input Injection
final class InputInjector: @unchecked Sendable {
    private let lock = NSLock()
    private var targetDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var displayBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var displayBoundsCachedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var croppedHeight: CGFloat? = nil
    private var croppedWidth: CGFloat? = nil
    private var croppedOriginX: CGFloat = 0
    private var leftButtonDown = false
    private var rightButtonDown = false
    private var middleButtonDown = false
    private var lastMousePoint: CGPoint? = nil
    private var lastLeftClickTime: CFAbsoluteTime = 0
    private var lastLeftClickPoint: CGPoint = .zero
    private var lastLeftDownPoint: CGPoint = .zero
    private var leftClickCount: Int64 = 1
    private var mouseEventNumber: Int64 = 100
    private var activeDragEventNumber: Int64 = 100
    private let hidSource = CGEventSource(stateID: .hidSystemState)
    private let fileIOQueue = DispatchQueue(label: "myremote.file.io", qos: .userInitiated)
    private var incomingImageChunks: [String] = []
    private var incomingImageBytes: Int = 0
    private var incomingImageOversized: Bool = false
    private var incomingFileChunks: [String] = []
    private var incomingFileBytes: Int = 0
    private var incomingFileOversized: Bool = false
    private var incomingFileName: String = "dropped-file"
    private var lastCJKPasteTime: CFAbsoluteTime = 0
    private static let unlockLock = NSLock()
    private static var isUnlocking = false

    func releaseAllButtonsAndModifiers() {
        lock.lock()
        let wasLeft = leftButtonDown
        let wasRight = rightButtonDown
        let wasMiddle = middleButtonDown
        let pt = lastMousePoint ?? CGPoint(x: 100, y: 100)
        leftButtonDown = false
        rightButtonDown = false
        middleButtonDown = false
        lock.unlock()

        if wasLeft, let ev = CGEvent(mouseEventSource: hidSource, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
            ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
            ev.post(tap: .cghidEventTap)
        }
        if wasRight, let ev = CGEvent(mouseEventSource: hidSource, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right) {
            ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
            ev.post(tap: .cghidEventTap)
        }
        if wasMiddle, let ev = CGEvent(mouseEventSource: hidSource, mouseType: .otherMouseUp, mouseCursorPosition: pt, mouseButton: .center) {
            ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
            ev.post(tap: .cghidEventTap)
        }
        Self.releaseAllModifiers()
    }

    static func cleanupOldStagingFiles() {
        let stageDir = FileManager.default.temporaryDirectory.appendingPathComponent("myremote-paste", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        for url in items {
            if let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let mtime = vals.contentModificationDate, mtime < cutoff {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    static func isFocusedElementTextInput() -> Bool {
        // Enable Chromium/Electron accessibility tree on frontmost app (Antigravity, Chrome, VS Code)
        if let frontApp = NSWorkspace.shared.frontmostApplication {
            let axApp = AXUIElementCreateApplication(frontApp.processIdentifier)
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        let sysWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let axEl = cfToAXUIElement(focusedRef) else { return false }
        var roleRef: CFTypeRef?
        let role = (AXUIElementCopyAttributeValue(axEl, kAXRoleAttribute as CFString, &roleRef) == .success) ? (roleRef as? String ?? "") : ""
        let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
        if textRoles.contains(role) {
            logErr("Focused text input detected: role=\(role)")
            return true
        }
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(axEl, kAXSelectedTextAttribute as CFString, &settable) == .success,
           settable.boolValue {
            logErr("Focused editable element detected: role=\(role)")
            return true
        }
        if AXUIElementIsAttributeSettable(axEl, kAXValueAttribute as CFString, &settable) == .success,
           settable.boolValue && role != "AXScrollBar" && role != "AXSlider" {
            logErr("Focused value-settable element detected: role=\(role)")
            return true
        }
        return false
    }

    /// Smart post-click check: returns true only when the user actually clicked an editable text input
    /// (and NOT a button/link/tab/menu while a text box happened to stay focused in the background).
    static func shouldAutoPopupKeyboardAfterClick(at pt: CGPoint) -> Bool {
        if let frontApp = NSWorkspace.shared.frontmostApplication {
            let axApp = AXUIElementCreateApplication(frontApp.processIdentifier)
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            var hitEl: AXUIElement?
            if AXUIElementCopyElementAtPosition(axApp, Float(pt.x), Float(pt.y), &hitEl) == .success, let el = hitEl {
                var hitRoleRef: CFTypeRef?
                let hitRole = (AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &hitRoleRef) == .success) ? (hitRoleRef as? String ?? "") : ""
                let nonInputRoles: Set<String> = [
                    "AXButton", "AXPopUpButton", "AXMenuItem", "AXMenuButton", "AXCheckBox",
                    "AXRadioButton", "AXLink", "AXTab", "AXScrollBar", "AXSlider",
                    "AXToolbar", "AXCloseButton", "AXMinimizeButton", "AXFullScreenButton", "AXDisclosureTriangle"
                ]
                if nonInputRoles.contains(hitRole) {
                    return false
                }
                let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
                if textRoles.contains(hitRole) {
                    logErr("Clicked text input directly: role=\(hitRole)")
                    return true
                }
            }
        }
        return isFocusedElementTextInput()
    }

    /// When user taps the bottom「键盘」button directly without tapping an input box first:
    /// if no text input is currently focused, automatically locate and focus the bottom-most editable
    /// text box (e.g. chat/reply box in Antigravity, WeChat, browser) in the frontmost window!
    static func focusBestTextInputIfNeeded() {
        if isFocusedElementTextInput() {
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        var winVal: AnyObject?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
              let winCF = winVal,
              CFGetTypeID(winCF) == AXUIElementGetTypeID() else { return }
        let winEl = unsafeBitCast(winCF, to: AXUIElement.self)

        var queue: [AXUIElement] = [winEl]
        var visited = 0
        var bestEl: AXUIElement?
        var bestCenter: CGPoint = .zero
        var bestY: CGFloat = -1
        let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox"]

        while !queue.isEmpty && visited < 260 {
            let el = queue.removeFirst()
            visited += 1

            var roleVal: AnyObject?
            let role = (AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleVal) == .success) ? (roleVal as? String ?? "") : ""
            if textRoles.contains(role) {
                var posVal: AnyObject?
                var sizeVal: AnyObject?
                if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
                   AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success,
                   let pVal = cfToAXValue(posVal), let sVal = cfToAXValue(sizeVal) {
                    var pt = CGPoint.zero
                    var sz = CGSize.zero
                    AXValueGetValue(pVal, .cgPoint, &pt)
                    AXValueGetValue(sVal, .cgSize, &sz)
                    if sz.width >= 80 && sz.height >= 16 && pt.y > bestY {
                        bestY = pt.y
                        bestEl = el
                        bestCenter = CGPoint(x: pt.x + min(sz.width * 0.5, 120), y: pt.y + sz.height * 0.5)
                    }
                }
            }

            var childrenVal: AnyObject?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenVal) == .success,
               let children = childrenVal as? [AXUIElement] {
                for ch in children.prefix(40) {
                    queue.append(ch)
                }
            }
        }

        if let target = bestEl {
            AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            // Send clean .mouseMoved + click (NEVER CGWarpMouseCursorPosition, which breaks WindowServer hit-testing!)
            if bestCenter.x > 0 && bestCenter.y > 0 {
                let src = CGEventSource(stateID: .privateState)
                if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: bestCenter, mouseButton: .left) {
                    mv.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    mv.post(tap: .cghidEventTap)
                }
                if let dn = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: bestCenter, mouseButton: .left) {
                    dn.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    dn.post(tap: .cghidEventTap)
                }
                usleep(18_000)
                if let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: bestCenter, mouseButton: .left) {
                    up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    up.post(tap: .cghidEventTap)
                }
            }
            logErr("Auto-focused bottom text input in \(app.localizedName ?? "app") at \(bestCenter)")
        }
    }

    func setTargetDisplay(_ id: CGDirectDisplayID, croppedHeight: CGFloat? = nil, croppedWidth: CGFloat? = nil, croppedOriginX: CGFloat = 0) {
        let freshBounds = CGDisplayBounds(id)
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        targetDisplayID = id
        self.croppedHeight = croppedHeight
        self.croppedWidth = croppedWidth
        self.croppedOriginX = croppedOriginX
        displayBounds = freshBounds
        displayBoundsCachedAt = now
        lock.unlock()
        logErr("InputInjector target display=\(id) bounds=\(freshBounds) croppedX=\(croppedOriginX) croppedW=\(croppedWidth ?? freshBounds.size.width) croppedH=\(croppedHeight ?? freshBounds.size.height)")
    }

    func currentSliceRect() -> CGRect? {
        lock.lock()
        defer { lock.unlock() }
        guard let cw = croppedWidth, let ch = croppedHeight, cw > 0, ch > 0 else { return nil }
        return CGRect(x: croppedOriginX, y: 0, width: cw, height: ch)
    }

    private func pointFor(x: Double, y: Double, fullScreen: Bool = false) -> CGPoint {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let needRefresh = (now - displayBoundsCachedAt) > 2.0
        let did = targetDisplayID
        var b = displayBounds
        let effH = croppedHeight ?? b.size.height
        let effW = croppedWidth ?? b.size.width
        let offX = croppedOriginX
        lock.unlock()

        if needRefresh {
            let fresh = CGDisplayBounds(did)
            lock.lock()
            if targetDisplayID == did {
                displayBounds = fresh
                displayBoundsCachedAt = now
                b = fresh
            }
            lock.unlock()
        }
        if fullScreen {
            let px = b.origin.x + max(0, min(1, x)) * b.size.width
            let py = b.origin.y + max(0, min(1, y)) * b.size.height
            return CGPoint(x: px, y: py)
        }
        let finalH = croppedHeight ?? b.size.height
        let finalW = croppedWidth ?? b.size.width
        let px = b.origin.x + offX + max(0, min(1, x)) * (needRefresh ? finalW : effW)
        let py = b.origin.y + max(0, min(1, y)) * (needRefresh ? finalH : effH)
        return CGPoint(x: px, y: py)
    }

    func handle(_ dict: [String: Any], controller: CaptureController) {
        guard !isProcessShuttingDown() else { return }
        guard let type = dict["type"] as? String else { return }
        switch type {
        case "display_mode":
            if let mode = dict["mode"] as? String {
                controller.enqueueStreamOp { await controller.switchDisplayMode(mode: mode) }
            }
        case "set_fps":
            if let f = (dict["fps"] as? NSNumber)?.int32Value {
                controller.enqueueStreamOp { await controller.applyVideoPrefs(fps: f) }
            }
        case "set_res":
            if let maxW = (dict["max_width"] as? NSNumber)?.intValue {
                controller.enqueueStreamOp { await controller.applyVideoPrefs(maxWidth: maxW) }
            }
        case "set_cursor":
            if let show = dict["show"] as? Bool {
                controller.enqueueStreamOp { await controller.applyVideoPrefs(showCursor: show) }
            }
        case "list_displays":
            Task { await controller.listDisplays() }
        case "switch_display":
            if let did = (dict["id"] as? NSNumber)?.uint32Value {
                controller.enqueueStreamOp {
                    await controller.applyVideoPrefs(displayID: did)
                    await controller.listDisplays()
                }
            }
        case "ai_switch_display":
            let idx = (dict["index"] as? NSNumber)?.intValue ?? 0
            let dir = (dict["direction"] as? String) ?? ""
            controller.enqueueStreamOp {
                await controller.switchDisplayByCommand(index: idx, direction: dir)
            }
        case "list_resolutions":
            controller.listDisplayResolutions()
        case "set_display_resolution":
            if let resId = dict["id"] as? String {
                controller.enqueueStreamOp { await controller.setDisplayResolution(id: resId) }
            }
        case "app_zoom":
            if let action = dict["action"] as? String {
                controller.sendAppZoom(action: action)
            }
        case "app_zoom_set":
            if let steps = (dict["steps"] as? NSNumber)?.intValue {
                controller.sendAppZoomSteps(steps)
            }
        case "list_apps":
            controller.listRunningApps()
        case "list_all_apps":
            controller.listAllApps()
        case "activate_app":
            if let pid = (dict["pid"] as? NSNumber)?.int32Value, pid > 0 {
                controller.activateApp(pid: pid)
            }
        case "open_app":
            if let path = dict["path"] as? String {
                controller.openApp(path: path)
            }
        case "quick_action":
            if let action = dict["action"] as? String {
                controller.runQuickAction(action)
            }
        case "quality":
            if let kbps = (dict["kbps"] as? NSNumber)?.intValue {
                let isRelay = dict["relay"] as? Bool
                controller.encoder.updateBitrate(kbps: kbps, isRelay: isRelay)
            }
        case "adaptive_fps":
            if let fps = (dict["fps"] as? NSNumber)?.int32Value {
                controller.enqueueStreamOp {
                    await controller.setAdaptiveFps(fps)
                }
            }
        case "adaptive_scale":
            if let scale = (dict["scale"] as? NSNumber)?.doubleValue {
                controller.enqueueStreamOp {
                    await controller.setAdaptiveScale(scale)
                }
            }
        case "keyframe":
            controller.encoder.requestKeyframe()
        case "mouse_move":
            guard let x = (dict["x"] as? NSNumber)?.doubleValue,
                  let y = (dict["y"] as? NSNumber)?.doubleValue else { return }
            let pt = pointFor(x: x, y: y)
            let explicitDrag = dict["drag"] as? Bool
            let explicitBtn = (dict["button"] as? NSNumber)?.intValue
            let (dx, dy, evType, btn, evNum, clickState, isDrag, staleReleaseLeft, staleReleaseRight, staleReleaseMid):
                (Int64, Int64, CGEventType, CGMouseButton, Int64, Int64, Bool, Bool, Bool, Bool) = lock.withLock {
                var relL = false
                var relR = false
                var relM = false
                if explicitDrag == false {
                    if leftButtonDown { leftButtonDown = false; relL = true }
                    if rightButtonDown { rightButtonDown = false; relR = true }
                    if middleButtonDown { middleButtonDown = false; relM = true }
                }
                let dX = lastMousePoint.map { Int64((pt.x - $0.x).rounded()) } ?? 0
                let dY = lastMousePoint.map { Int64((pt.y - $0.y).rounded()) } ?? 0
                lastMousePoint = pt

                let effLeft = leftButtonDown || (explicitDrag == true && (explicitBtn ?? 0) == 0)
                let effRight = rightButtonDown || (explicitDrag == true && explicitBtn == 2)
                let effMid = middleButtonDown || (explicitDrag == true && explicitBtn == 1)
                let dragging = effLeft || effRight || effMid
                let t: CGEventType = effLeft ? .leftMouseDragged : (effRight ? .rightMouseDragged : (effMid ? .otherMouseDragged : .mouseMoved))
                let b: CGMouseButton = effRight ? .right : (effMid ? .center : .left)
                return (dX, dY, t, b, activeDragEventNumber, max(1, leftClickCount), dragging, relL, relR, relM)
            }
            if staleReleaseLeft, let up = CGEvent(mouseEventSource: hidSource, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
                up.setIntegerValueField(.mouseEventNumber, value: evNum)
                up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                up.post(tap: .cghidEventTap)
            }
            if staleReleaseRight, let up = CGEvent(mouseEventSource: hidSource, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right) {
                up.setIntegerValueField(.mouseEventNumber, value: evNum)
                up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                up.post(tap: .cghidEventTap)
            }
            if staleReleaseMid, let up = CGEvent(mouseEventSource: hidSource, mouseType: .otherMouseUp, mouseCursorPosition: pt, mouseButton: .center) {
                up.setIntegerValueField(.mouseEventNumber, value: evNum)
                up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                up.post(tap: .cghidEventTap)
            }
            // Avoid CGWarpMouseCursorPosition during hover/drag: it suppresses macOS WindowServer resize-edge hit-testing!
            if let ev = CGEvent(mouseEventSource: hidSource, mouseType: evType, mouseCursorPosition: pt, mouseButton: btn) {
                ev.setIntegerValueField(.mouseEventDeltaX, value: dx)
                ev.setIntegerValueField(.mouseEventDeltaY, value: dy)
                if isDrag {
                    ev.setIntegerValueField(.mouseEventNumber, value: evNum)
                    ev.setIntegerValueField(.mouseEventClickState, value: clickState)
                    ev.setDoubleValueField(.mouseEventPressure, value: 1.0)
                }
                ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                ev.post(tap: .cghidEventTap)
            }
        case "mouse_down":
            guard let x = (dict["x"] as? NSNumber)?.doubleValue,
                  let y = (dict["y"] as? NSNumber)?.doubleValue else { return }
            let btnIdx = (dict["button"] as? NSNumber)?.intValue ?? 0
            // Prevent any stuck modifier key (Cmd/Ctrl/Alt/Shift) turning normal clicks into modified clicks (including omitted modifier keys!)
            let hidFlags = CGEventSource.flagsState(.hidSystemState)
            let wantMeta = (dict["meta"] as? Bool) ?? false
            let wantCtrl = (dict["ctrl"] as? Bool) ?? false
            let wantAlt = (dict["alt"] as? Bool) ?? false
            let wantShift = (dict["shift"] as? Bool) ?? false
            let stuckCmd = !wantMeta && hidFlags.contains(.maskCommand)
            let stuckCtrl = !wantCtrl && hidFlags.contains(.maskControl)
            let stuckAlt = !wantAlt && hidFlags.contains(.maskAlternate)
            let stuckShift = !wantShift && hidFlags.contains(.maskShift)
            if stuckCmd || stuckCtrl || stuckAlt || stuckShift {
                Self.releaseAllModifiers()
            }
            let pt = pointFor(x: x, y: y)
            let needPreMove: Bool = lock.withLock {
                let prev = lastMousePoint
                return prev == nil || hypot(pt.x - prev!.x, pt.y - prev!.y) > 2
            }
            if needPreMove {
                if let mv = CGEvent(mouseEventSource: hidSource, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                    mv.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    mv.post(tap: .cghidEventTap)
                }
                usleep(1500)
            }
            if btnIdx == 2 {
                let evNum: Int64 = lock.withLock {
                    lastMousePoint = pt
                    rightButtonDown = true
                    mouseEventNumber &+= 1
                    activeDragEventNumber = mouseEventNumber
                    return activeDragEventNumber
                }
                if let ev = CGEvent(mouseEventSource: hidSource, mouseType: .rightMouseDown, mouseCursorPosition: pt, mouseButton: .right) {
                    ev.setIntegerValueField(.mouseEventNumber, value: evNum)
                    ev.setDoubleValueField(.mouseEventPressure, value: 1.0)
                    ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    ev.post(tap: .cghidEventTap)
                }
            } else if btnIdx == 1 {
                let evNum: Int64 = lock.withLock {
                    lastMousePoint = pt
                    middleButtonDown = true
                    mouseEventNumber &+= 1
                    activeDragEventNumber = mouseEventNumber
                    return activeDragEventNumber
                }
                if let ev = CGEvent(mouseEventSource: hidSource, mouseType: .otherMouseDown, mouseCursorPosition: pt, mouseButton: .center) {
                    ev.setIntegerValueField(.mouseEventNumber, value: evNum)
                    ev.setDoubleValueField(.mouseEventPressure, value: 1.0)
                    ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    ev.post(tap: .cghidEventTap)
                }
            } else {
                let now = CFAbsoluteTimeGetCurrent()
                let (clickState, evNum): (Int64, Int64) = lock.withLock {
                    lastMousePoint = pt
                    if (now - lastLeftClickTime) <= 0.48 && hypot(pt.x - lastLeftClickPoint.x, pt.y - lastLeftClickPoint.y) <= 8 {
                        leftClickCount = (leftClickCount % 3) + 1
                    } else {
                        leftClickCount = 1
                    }
                    lastLeftClickTime = now
                    lastLeftClickPoint = pt
                    lastLeftDownPoint = pt
                    leftButtonDown = true
                    mouseEventNumber &+= 1
                    activeDragEventNumber = mouseEventNumber
                    return (leftClickCount, activeDragEventNumber)
                }
                if let ev = CGEvent(mouseEventSource: hidSource, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left) {
                    ev.setIntegerValueField(.mouseEventClickState, value: clickState)
                    ev.setIntegerValueField(.mouseEventNumber, value: evNum)
                    ev.setDoubleValueField(.mouseEventPressure, value: 1.0)
                    ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    ev.post(tap: .cghidEventTap)
                }
            }
        case "mouse_up":
            guard let x = (dict["x"] as? NSNumber)?.doubleValue,
                  let y = (dict["y"] as? NSNumber)?.doubleValue else { return }
            let btnIdx = (dict["button"] as? NSNumber)?.intValue ?? 0
            let pt = pointFor(x: x, y: y)
            if btnIdx == 2 {
                let evNum: Int64 = lock.withLock {
                    lastMousePoint = pt
                    rightButtonDown = false
                    return activeDragEventNumber
                }
                if let ev = CGEvent(mouseEventSource: hidSource, mouseType: .rightMouseUp, mouseCursorPosition: pt, mouseButton: .right) {
                    ev.setIntegerValueField(.mouseEventNumber, value: evNum)
                    ev.setDoubleValueField(.mouseEventPressure, value: 0.0)
                    ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    ev.post(tap: .cghidEventTap)
                }
            } else if btnIdx == 1 {
                let evNum: Int64 = lock.withLock {
                    lastMousePoint = pt
                    middleButtonDown = false
                    return activeDragEventNumber
                }
                if let ev = CGEvent(mouseEventSource: hidSource, mouseType: .otherMouseUp, mouseCursorPosition: pt, mouseButton: .center) {
                    ev.setIntegerValueField(.mouseEventNumber, value: evNum)
                    ev.setDoubleValueField(.mouseEventPressure, value: 0.0)
                    ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    ev.post(tap: .cghidEventTap)
                }
            } else {
                let (clickState, downPt, evNum): (Int64, CGPoint, Int64) = lock.withLock {
                    lastMousePoint = pt
                    leftButtonDown = false
                    return (leftClickCount, lastLeftDownPoint, activeDragEventNumber)
                }
                if let ev = CGEvent(mouseEventSource: hidSource, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
                    ev.setIntegerValueField(.mouseEventClickState, value: clickState)
                    ev.setIntegerValueField(.mouseEventNumber, value: evNum)
                    ev.setDoubleValueField(.mouseEventPressure, value: 0.0)
                    ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    ev.post(tap: .cghidEventTap)
                }
                // Only run AX text-input auto-keyboard popup & portrait auto-fit in mobile portrait slice mode!
                // On desktop sessions, enabling AXManualAccessibility on every click stalls Electron/Chrome window dragging.
                if controller.isPortraitSlice {
                    let clickPt = pt
                    let isStationaryClick = hypot(pt.x - downPt.x, pt.y - downPt.y) <= 14
                    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.09) {
                        guard !isProcessShuttingDown() else { return }
                        if isStationaryClick && InputInjector.shouldAutoPopupKeyboardAfterClick(at: clickPt) {
                            writeControlJSON(["type": "focus_text"])
                        }
                        controller.autoFitFrontWindowIfNeeded(force: false)
                    }
                }
            }
        case "wheel":
            let dx = Int32(clamping: (dict["dx"] as? NSNumber)?.int64Value ?? 0)
            let dy = Int32(clamping: (dict["dy"] as? NSNumber)?.int64Value ?? 0)
            if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                // Mark as continuous precision trackpad scroll so Electron/Chromium/Safari engage zero-latency smooth compositor scrolling!
                ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                ev.post(tap: .cghidEventTap)
            }
        case "key_down", "key_up":
            guard let code = dict["code"] as? String else { return }
            let isDown = (type == "key_down")
            guard let keyCode = jsCodeToMacKeyCode[code] else { return }
            var flags: CGEventFlags = []
            if (dict["meta"] as? Bool) == true { flags.insert(.maskCommand) }
            if (dict["ctrl"] as? Bool) == true { flags.insert(.maskControl) }
            if (dict["alt"] as? Bool) == true { flags.insert(.maskAlternate) }
            if (dict["shift"] as? Bool) == true { flags.insert(.maskShift) }
            if let ev = CGEvent(keyboardEventSource: hidSource, virtualKey: keyCode, keyDown: isDown) {
                ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                ev.flags = flags
                ev.post(tap: .cghidEventTap)
            }
        case "release_modifiers":
            Self.releaseAllModifiers()
        case "focus_input":
            DispatchQueue.global(qos: .userInteractive).async {
                InputInjector.focusBestTextInputIfNeeded()
            }
        case "pull_file":
            DispatchQueue.global(qos: .utility).async {
                InputInjector.pushClipboardFileOrImageToPhone(explicitRequest: true)
            }
        case "privacy_screen":
            if let enabled = dict["enabled"] as? Bool {
                PrivacyScreenManager.setEnabled(enabled)
            }
        case "audio_enabled":
            if let enabled = dict["enabled"] as? Bool {
                controller.setAudioEnabled(enabled)
            }
        case "unlock_screen":
            if let pwd = dict["password"] as? String, !pwd.isEmpty {
                DispatchQueue.global(qos: .userInteractive).async {
                    InputInjector.wakeAndUnlockMac(password: pwd)
                }
            }
        case "clipboard":
            if let text = dict["text"] as? String {
                Self.performLocalClipboardWrite {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                }
            }
        case "get_clipboard":
            let raw = NSPasteboard.general.string(forType: .string) ?? ""
            let text = raw.count > 30_000 ? String(raw.prefix(30_000)) : raw
            var resp: [String: Any] = ["type": "clipboard_data", "text": text]
            if (dict["silent"] as? Bool) == true {
                resp["silent"] = true
            }
            writeControlJSON(resp)
        case "image_start":
            incomingImageChunks.removeAll()
            incomingImageBytes = 0
            incomingImageOversized = false
        case "image_chunk":
            if let b64 = dict["data"] as? String {
                // Guard against runaway memory (>45MB base64 ≈ 33MB raw)
                if incomingImageOversized || incomingImageBytes + b64.count > 45 * 1024 * 1024 {
                    incomingImageOversized = true
                    incomingImageChunks.removeAll()
                } else {
                    incomingImageChunks.append(b64)
                    incomingImageBytes += b64.count
                }
            }
        case "image_end":
            let chunks = incomingImageChunks
            let oversized = incomingImageOversized
            incomingImageChunks.removeAll()
            incomingImageBytes = 0
            incomingImageOversized = false
            if oversized {
                logErr("Rejected oversized incoming image (>45MB base64)")
                writeControlJSON(["type": "image_pasted", "ok": false, "error": "image_too_large"])
                return
            }
            let clipboardOnly = (dict["clipboardOnly"] as? Bool) ?? true
            // Offload Base64 decoding, PNG conversion, disk write & AX focus off stdin thread so mouse/keyboard stay 100% responsive!
            fileIOQueue.async {
                guard !isProcessShuttingDown() else { return }
                let joined = chunks.joined()
                guard let imgData = Data(base64Encoded: joined), let nsImg = NSImage(data: imgData) else {
                    writeControlJSON(["type": "image_pasted", "ok": false])
                    return
                }
                let isPNG = imgData.starts(with: [0x89, 0x50, 0x4E, 0x47])
                let isGIF = imgData.starts(with: [0x47, 0x49, 0x46, 0x38])
                let isWEBP = imgData.count >= 12 && imgData.starts(with: [0x52, 0x49, 0x46, 0x46]) && Array(imgData[8..<12]) == [0x57, 0x45, 0x42, 0x50]
                let ext = isPNG ? "png" : (isGIF ? "gif" : (isWEBP ? "webp" : "jpg"))
                let isFinder = (NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder")

                // Prepare staged file / PNG representation BEFORE clearing NSPasteboard so clipboardTimer never observes a half-written pasteboard
                var stageFileURL: URL? = nil
                var preparedPNG: Data? = nil
                var preparedTIFF: Data? = nil
                if isFinder {
                    let stageDir = FileManager.default.temporaryDirectory.appendingPathComponent("myremote-paste", isDirectory: true)
                    try? FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
                    let df = DateFormatter()
                    df.dateFormat = "HHmmss-SSS"
                    let stageFile = stageDir.appendingPathComponent("粘贴图片-\(df.string(from: Date())).\(ext)")
                    try? imgData.write(to: stageFile)
                    stageFileURL = stageFile
                } else if isPNG {
                    preparedPNG = imgData
                } else if let tiff = nsImg.tiffRepresentation,
                          let rep = NSBitmapImageRep(data: tiff),
                          let png = rep.representation(using: .png, properties: [:]) {
                    preparedPNG = png
                    preparedTIFF = tiff
                }

                Self.performLocalClipboardWrite {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    if let stageFile = stageFileURL {
                        pb.writeObjects([stageFile as NSURL])
                    } else {
                        var wrote = false
                        if let png = preparedPNG {
                            if let tiff = preparedTIFF {
                                pb.declareTypes([.png, .tiff], owner: nil)
                                wrote = pb.setData(png, forType: .png)
                                pb.setData(tiff, forType: .tiff)
                            } else {
                                pb.declareTypes([.png], owner: nil)
                                wrote = pb.setData(png, forType: .png)
                            }
                        }
                        if !wrote {
                            pb.writeObjects([nsImg])
                        }
                    }
                }
                if !clipboardOnly && !isFinder {
                    let ts = Int(Date().timeIntervalSince1970)
                    let desktopFile = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent("Desktop/iPhone-\(ts).\(ext)")
                    try? imgData.write(to: desktopFile)
                }
                if !isFinder {
                    InputInjector.focusBestTextInputIfNeeded()
                }
                let privateSrc = CGEventSource(stateID: .privateState)
                if let down = CGEvent(keyboardEventSource: privateSrc, virtualKey: 0x09, keyDown: true),
                   let up = CGEvent(keyboardEventSource: privateSrc, virtualKey: 0x09, keyDown: false) {
                    down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    down.flags = .maskCommand
                    up.flags = .maskCommand
                    down.post(tap: .cghidEventTap)
                    usleep(30_000)
                    up.post(tap: .cghidEventTap)
                }
                logErr("Received clipboard image (\(imgData.count) bytes, ext=\(ext), clipboardOnly=\(clipboardOnly)) -> copied & pasted!")
                writeControlJSON(["type": "image_pasted", "ok": true])
            }
        case "file_start":
            incomingFileChunks.removeAll()
            incomingFileBytes = 0
            incomingFileOversized = false
            let rawName = (dict["name"] as? String) ?? "dropped-file"
            let cleanName = URL(fileURLWithPath: rawName).lastPathComponent
            if cleanName.isEmpty || cleanName == "." || cleanName == ".." || cleanName == "/" || cleanName.contains("/") || cleanName.contains("\0") {
                incomingFileName = "dropped-file"
            } else {
                incomingFileName = cleanName
            }
        case "file_chunk":
            if let b64 = dict["data"] as? String {
                if incomingFileOversized || incomingFileBytes + b64.count > 45 * 1024 * 1024 {
                    incomingFileOversized = true
                    incomingFileChunks.removeAll()
                } else {
                    incomingFileChunks.append(b64)
                    incomingFileBytes += b64.count
                }
            }
        case "file_end":
            let chunks = incomingFileChunks
            let fileName = incomingFileName
            let oversized = incomingFileOversized
            incomingFileChunks.removeAll()
            incomingFileBytes = 0
            incomingFileOversized = false
            if oversized {
                logErr("Rejected oversized incoming file \(fileName) (>45MB base64)")
                writeControlJSON(["type": "file_saved", "ok": false, "name": fileName, "error": "file_too_large"])
                return
            }
            let autoPaste = (dict["autoPaste"] as? Bool) ?? true
            let clipboardOnly = (dict["clipboardOnly"] as? Bool) ?? false
            fileIOQueue.async {
                guard !isProcessShuttingDown() else { return }
                let joined = chunks.joined()
                guard let fileData = Data(base64Encoded: joined) else {
                    writeControlJSON(["type": "file_saved", "ok": false, "name": fileName])
                    return
                }
                let stageDir = FileManager.default.temporaryDirectory.appendingPathComponent("myremote-paste", isDirectory: true)
                try? FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
                let target = stageDir.appendingPathComponent(fileName)
                let stageDirStd = stageDir.standardizedFileURL.path
                let stagePrefix = stageDirStd.hasSuffix("/") ? stageDirStd : (stageDirStd + "/")
                guard target.standardizedFileURL.path.hasPrefix(stagePrefix) else {
                    logErr("Blocked path traversal in file_end: \(fileName)")
                    writeControlJSON(["type": "file_saved", "ok": false, "name": fileName])
                    return
                }
                if FileManager.default.fileExists(atPath: target.path) {
                    try? FileManager.default.removeItem(at: target)
                }
                do {
                    try fileData.write(to: target)
                    if autoPaste || clipboardOnly {
                        Self.performLocalClipboardWrite {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.writeObjects([target as NSURL])
                        }
                    }
                    if autoPaste {
                        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.finder" {
                            InputInjector.focusBestTextInputIfNeeded()
                        }
                        let privateSrc = CGEventSource(stateID: .privateState)
                        if let down = CGEvent(keyboardEventSource: privateSrc, virtualKey: 0x09, keyDown: true),
                           let up = CGEvent(keyboardEventSource: privateSrc, virtualKey: 0x09, keyDown: false) {
                            down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                            up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                            down.flags = .maskCommand
                            up.flags = .maskCommand
                            down.post(tap: .cghidEventTap)
                            usleep(30_000)
                            up.post(tap: .cghidEventTap)
                        }
                    }
                    logErr("Staged & pasted file \(target.lastPathComponent) (\(fileData.count) bytes, autoPaste=\(autoPaste), clipboardOnly=\(clipboardOnly))")
                    writeControlJSON(["type": "file_saved", "ok": true, "name": target.lastPathComponent, "pasted": autoPaste])
                } catch {
                    logErr("Failed saving dropped file: \(error.localizedDescription)")
                    writeControlJSON(["type": "file_saved", "ok": false, "name": fileName])
                }
            }
        case "text":
            if let text = dict["text"] as? String, !text.isEmpty {
                let backspaces = (dict["backspaces"] as? NSNumber)?.intValue ?? 0
                injectTextString(text, backspaces: backspaces)
            }
        case "slice_pan":
            if let dx = (dict["dx"] as? NSNumber)?.doubleValue {
                controller.panSlice(dx: CGFloat(dx))
            }
        case "slice_reset":
            controller.resetSlicePan()
        case "ai_snapshot":
            let reqID = (dict["req_id"] as? String) ?? ""
            Task { await controller.captureAISnapshot(reqID: reqID) }
        case "ai_fit_window":
            controller.autoFitFrontWindowIfNeeded(force: true)
        case "ai_activate_app":
            if let appName = dict["app"] as? String, !appName.isEmpty {
                DispatchQueue.main.async {
                    controller.activateAppByName(appName)
                }
            }
        case "ai_send_file_to_phone":
            if let filePath = dict["path"] as? String, !filePath.isEmpty {
                Self.sendLocalFileToPhone(path: filePath)
            }
        case "ai_paste_file_to_app":
            if let filePath = dict["path"] as? String, !filePath.isEmpty {
                let targetApp = (dict["app"] as? String) ?? ""
                Self.pasteLocalFileToApp(path: filePath, appName: targetApp, controller: controller)
            }
        case "ai_screenshot_to_phone":
            Task { await controller.captureAndSendScreenshotToPhone() }
        case "ai_copy_to_phone":
            let selectAll = (dict["select_all"] as? Bool) ?? false
            let copyURL = (dict["copy_url"] as? Bool) ?? false
            Self.aiInputQueue.async {
                guard !isProcessShuttingDown() else { return }
                Self.releaseAllModifiers()
                if copyURL {
                    Self.postPrivateHotkey(keys: ["cmd", "l"])
                    usleep(130_000)
                    Self.postPrivateHotkey(keys: ["cmd", "c"])
                } else if selectAll {
                    Self.postPrivateHotkey(keys: ["cmd", "a"])
                    usleep(130_000)
                    Self.postPrivateHotkey(keys: ["cmd", "c"])
                } else {
                    Self.postPrivateHotkey(keys: ["cmd", "c"])
                }
                usleep(220_000)
                let copied = NSPasteboard.general.string(forType: .string) ?? ""
                writeControlJSON(["type": "clipboard_data", "text": copied, "auto": false])
            }
        case "ai_window_arrange":
            let layout = (dict["layout"] as? String) ?? "maximize"
            let appLeft = (dict["app_left"] as? String) ?? ""
            let appRight = (dict["app_right"] as? String) ?? ""
            DispatchQueue.main.async {
                controller.arrangeWindows(layout: layout, appLeft: appLeft, appRight: appRight)
            }
        case "ai_highlight":
            guard let x = (dict["x"] as? NSNumber)?.doubleValue,
                  let y = (dict["y"] as? NSNumber)?.doubleValue else { return }
            let fullScreen = (dict["full_screen"] as? Bool) ?? true
            let label = (dict["label"] as? String) ?? ""
            let pt = pointFor(x: x, y: y, fullScreen: fullScreen)
            Self.postAIOverlayCue(at: pt, label: label, kind: "highlight")
        case "ai_click":
            guard let x = (dict["x"] as? NSNumber)?.doubleValue,
                  let y = (dict["y"] as? NSNumber)?.doubleValue else { return }
            let fullScreen = (dict["full_screen"] as? Bool) ?? true
            let btnIdx = (dict["button"] as? NSNumber)?.intValue ?? 0
            let clicks = max(1, min(3, (dict["clicks"] as? NSNumber)?.intValue ?? 1))
            let label = (dict["label"] as? String) ?? ""
            let pt = pointFor(x: x, y: y, fullScreen: fullScreen)
            Self.postAIOverlayCue(at: pt, label: label.isEmpty ? "AI 点击" : label, kind: "click")
            Self.aiInputQueue.async {
                guard !isProcessShuttingDown() else { return }
                Self.postAIClick(at: pt, btnIdx: btnIdx, clicks: clicks)
            }
        case "ai_type":
            let text = (dict["text"] as? String) ?? ""
            let enter = (dict["enter"] as? Bool) ?? false
            let fullScreen = (dict["full_screen"] as? Bool) ?? true
            let label = (dict["label"] as? String) ?? ""
            let hasXY = (dict["x"] as? NSNumber) != nil && (dict["y"] as? NSNumber) != nil
            let clickPt: CGPoint? = hasXY ? pointFor(
                x: (dict["x"] as? NSNumber)!.doubleValue,
                y: (dict["y"] as? NSNumber)!.doubleValue,
                fullScreen: fullScreen
            ) : nil
            if let pt = clickPt {
                Self.postAIOverlayCue(at: pt, label: label.isEmpty ? "AI 输入中" : label, kind: "type")
            }
            Self.aiInputQueue.async {
                guard !isProcessShuttingDown() else { return }
                if let pt = clickPt {
                    Self.postAIClick(at: pt, btnIdx: 0, clicks: 1)
                    usleep(220_000)
                }
                if !text.isEmpty {
                    self.injectTextString(text, backspaces: 0)
                }
                if enter {
                    // Wait slightly longer after CJK Cmd+V paste so Chrome/WeChat commits clipboard content before Return.
                    usleep(text.isEmpty ? 40_000 : 240_000)
                    Self.postPrivateHotkey(keys: ["enter"])
                }
            }
        case "ai_drag":
            guard let x1 = (dict["x1"] as? NSNumber)?.doubleValue,
                  let y1 = (dict["y1"] as? NSNumber)?.doubleValue,
                  let x2 = (dict["x2"] as? NSNumber)?.doubleValue,
                  let y2 = (dict["y2"] as? NSNumber)?.doubleValue else { return }
            let fullScreen = (dict["full_screen"] as? Bool) ?? true
            let p1 = pointFor(x: x1, y: y1, fullScreen: fullScreen)
            let p2 = pointFor(x: x2, y: y2, fullScreen: fullScreen)
            Self.aiInputQueue.async {
                guard !isProcessShuttingDown() else { return }
                Self.releaseAllModifiers()
                let src = CGEventSource(stateID: .privateState)
                if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p1, mouseButton: .left) {
                    mv.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    mv.post(tap: .cghidEventTap)
                }
                usleep(20_000)
                if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p1, mouseButton: .left) {
                    down.setIntegerValueField(.mouseEventClickState, value: 1)
                    down.setDoubleValueField(.mouseEventPressure, value: 1.0)
                    down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    down.post(tap: .cghidEventTap)
                }
                let steps = 12
                for i in 1...steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    let cur = CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t)
                    if let drag = CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: cur, mouseButton: .left) {
                        drag.setDoubleValueField(.mouseEventPressure, value: 1.0)
                        drag.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                        drag.post(tap: .cghidEventTap)
                    }
                    usleep(16_000)
                }
                if let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: p2, mouseButton: .left) {
                    up.setIntegerValueField(.mouseEventClickState, value: 1)
                    up.setDoubleValueField(.mouseEventPressure, value: 0.0)
                    up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    up.post(tap: .cghidEventTap)
                }
            }
        case "ai_scroll":
            let dx = Int32(clamping: (dict["dx"] as? NSNumber)?.int64Value ?? 0)
            let dy = Int32(clamping: (dict["dy"] as? NSNumber)?.int64Value ?? -360)
            let hasXY = (dict["x"] as? NSNumber) != nil && (dict["y"] as? NSNumber) != nil
            let fullScreen = (dict["full_screen"] as? Bool) ?? true
            let pt: CGPoint? = hasXY ? pointFor(
                x: (dict["x"] as? NSNumber)!.doubleValue,
                y: (dict["y"] as? NSNumber)!.doubleValue,
                fullScreen: fullScreen
            ) : nil
            Self.aiInputQueue.async {
                guard !isProcessShuttingDown() else { return }
                let src = CGEventSource(stateID: .privateState)
                if let pt = pt, let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                    mv.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    mv.post(tap: .cghidEventTap)
                    usleep(15_000)
                }
                let chunks = 6
                let stepX = dx / Int32(chunks)
                let stepY = dy / Int32(chunks)
                for _ in 0..<chunks {
                    if let ev = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: stepY, wheel2: stepX, wheel3: 0) {
                        ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                        ev.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                        ev.post(tap: .cghidEventTap)
                    }
                    usleep(14_000)
                }
            }
        case "ai_hotkey":
            guard let keys = dict["keys"] as? [String], !keys.isEmpty else { return }
            Self.aiInputQueue.async {
                guard !isProcessShuttingDown() else { return }
                Self.postPrivateHotkey(keys: keys)
            }
        default:
            break
        }
    }

    private static let aiInputQueue = DispatchQueue(label: "myremote.ai.input", qos: .userInteractive)

    /// Emits a lightweight Darwin distributed notification so myremote-menubar draws a Skydive-style
    /// glowing AI target ring & label on screen without adding any AppKit UI overhead to capture-helper.
    private static func postAIOverlayCue(at pt: CGPoint, label: String, kind: String) {
        let info: [String: Any] = [
            "x": Double(pt.x),
            "y": Double(pt.y),
            "label": String(label.prefix(28)),
            "kind": kind,
            "ts": Date().timeIntervalSince1970
        ]
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.myremote.ai.overlay"),
            object: nil,
            userInfo: info,
            deliverImmediately: true
        )
    }

    private static func postAIClick(at pt: CGPoint, btnIdx: Int, clicks: Int) {
        Self.releaseAllModifiers()
        let src = CGEventSource(stateID: .privateState)
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
            mv.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
            mv.post(tap: .cghidEventTap)
        }
        usleep(20_000)
        let downType: CGEventType = (btnIdx == 2) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (btnIdx == 2) ? .rightMouseUp : .leftMouseUp
        let btn: CGMouseButton = (btnIdx == 2) ? .right : .left
        for c in 1...clicks {
            if let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: pt, mouseButton: btn) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(c))
                down.setDoubleValueField(.mouseEventPressure, value: 1.0)
                down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                down.post(tap: .cghidEventTap)
            }
            usleep(28_000)
            if let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: pt, mouseButton: btn) {
                up.setIntegerValueField(.mouseEventClickState, value: Int64(c))
                up.setDoubleValueField(.mouseEventPressure, value: 0.0)
                up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                up.post(tap: .cghidEventTap)
            }
            if c < clicks { usleep(45_000) }
        }
    }

    private func injectTextString(_ text: String, backspaces: Int) {
        if backspaces > 0 {
            let privateSrc = CGEventSource(stateID: .privateState)
            let count = min(backspaces, 128)
            for _ in 0..<count {
                if let down = CGEvent(keyboardEventSource: privateSrc, virtualKey: 0x33, keyDown: true),
                   let up = CGEvent(keyboardEventSource: privateSrc, virtualKey: 0x33, keyDown: false) {
                    down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    down.flags = []
                    up.flags = []
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                    usleep(4_000)
                }
            }
            usleep(12_000)
        }
        // Fast-path for multi-character CJK phrases: clipboard + Cmd+V via .privateState source, preserving & restoring user's prior text clipboard!
        let hasNonASCII = text.unicodeScalars.contains { $0.value > 127 }
        if text.count >= 2 && hasNonASCII {
            let nowMono = CFAbsoluteTimeGetCurrent()
            let elapsed = nowMono - lastCJKPasteTime
            if elapsed < 0.06 {
                usleep(UInt32((0.06 - elapsed) * 1_000_000))
            }

            var injectedChangeCount = 0
            Self.performLocalClipboardWrite {
                let pb = NSPasteboard.general
                Self.clipboardLock.lock()
                let alreadyWaitingRestore = (Self.pendingClipboardRestoreWork != nil)
                Self.pendingClipboardRestoreWork?.cancel()
                Self.pendingClipboardRestoreWork = nil
                Self.clipboardLock.unlock()

                if !alreadyWaitingRestore {
                    let savedString = pb.string(forType: .string)
                    let hadOnlyPlainText = (savedString != nil && (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?.isEmpty ?? true))
                    Self.clipboardLock.lock()
                    Self.pendingSavedClipboardText = hadOnlyPlainText ? savedString : nil
                    Self.clipboardLock.unlock()
                }

                pb.clearContents()
                pb.setString(text, forType: .string)
                injectedChangeCount = pb.changeCount
            }

            let privateSrc = CGEventSource(stateID: .privateState)
            if let down = CGEvent(keyboardEventSource: privateSrc, virtualKey: 0x09, keyDown: true),
               let up = CGEvent(keyboardEventSource: privateSrc, virtualKey: 0x09, keyDown: false) {
                down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.post(tap: .cghidEventTap)
                usleep(12_000)
                up.post(tap: .cghidEventTap)
            }
            lastCJKPasteTime = CFAbsoluteTimeGetCurrent()

            let expectedCount = injectedChangeCount
            let restoreWork = DispatchWorkItem {
                guard !isProcessShuttingDown() else { return }
                Self.clipboardLock.lock()
                let prevText = Self.pendingSavedClipboardText
                Self.pendingSavedClipboardText = nil
                Self.pendingClipboardRestoreWork = nil
                Self.clipboardLock.unlock()
                guard let prev = prevText else { return }
                Self.performLocalClipboardWrite {
                    let pb2 = NSPasteboard.general
                    if pb2.changeCount == expectedCount {
                        pb2.clearContents()
                        pb2.setString(prev, forType: .string)
                    }
                }
            }
            Self.clipboardLock.lock()
            if Self.pendingSavedClipboardText != nil {
                Self.pendingClipboardRestoreWork = restoreWork
                Self.clipboardLock.unlock()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.28, execute: restoreWork)
            } else {
                Self.clipboardLock.unlock()
            }
        } else {
            // Single characters, punctuation & ASCII strings: inject via .privateState Unicode CGEvent in <=16 UTF-16 chunks
            let privateSrc = CGEventSource(stateID: .privateState)
            let utf16 = Array(text.utf16)
            var idx = 0
            while idx < utf16.count {
                var end = min(idx + 16, utf16.count)
                if end < utf16.count && end > idx + 1 {
                    let tail = utf16[end - 1]
                    if tail >= 0xD800 && tail <= 0xDBFF {
                        end -= 1
                    }
                }
                var slice = Array(utf16[idx..<end])
                if let down = CGEvent(keyboardEventSource: privateSrc, virtualKey: 0, keyDown: true),
                   let up = CGEvent(keyboardEventSource: privateSrc, virtualKey: 0, keyDown: false) {
                    down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
                    down.flags = []
                    up.flags = []
                    down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                    up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
                idx = end
                if idx < utf16.count { usleep(4_000) }
            }
        }
    }

    private static func mapAIKeyName(_ raw: String) -> CGKeyCode? {
        let k = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch k {
        case "enter", "return": return 0x24
        case "tab": return 0x30
        case "space", " ": return 0x31
        case "backspace", "delete": return 0x33
        case "forwarddelete", "del": return 0x75
        case "esc", "escape": return 0x35
        case "left", "arrowleft": return 0x7B
        case "right", "arrowright": return 0x7C
        case "down", "arrowdown": return 0x7D
        case "up", "arrowup": return 0x7E
        case "home": return 0x73
        case "end": return 0x77
        case "pageup": return 0x74
        case "pagedown": return 0x79
        case "f1": return 0x7A; case "f2": return 0x78; case "f3": return 0x63; case "f4": return 0x76
        case "f5": return 0x60; case "f6": return 0x61; case "f7": return 0x62; case "f8": return 0x64
        case "f9": return 0x65; case "f10": return 0x6D; case "f11": return 0x67; case "f12": return 0x6F
        case "a": return 0x00; case "s": return 0x01; case "d": return 0x02; case "f": return 0x03
        case "h": return 0x04; case "g": return 0x05; case "z": return 0x06; case "x": return 0x07
        case "c": return 0x08; case "v": return 0x09; case "b": return 0x0B; case "q": return 0x0C
        case "w": return 0x0D; case "e": return 0x0E; case "r": return 0x0F; case "y": return 0x10
        case "t": return 0x11; case "1": return 0x12; case "2": return 0x13; case "3": return 0x14
        case "4": return 0x15; case "6": return 0x16; case "5": return 0x17; case "=": return 0x18
        case "9": return 0x19; case "7": return 0x1A; case "-": return 0x1B; case "8": return 0x1C
        case "0": return 0x1D; case "]": return 0x1E; case "o": return 0x1F; case "u": return 0x20
        case "[": return 0x21; case "i": return 0x22; case "p": return 0x23; case "l": return 0x25
        case "j": return 0x26; case "'": return 0x27; case "k": return 0x28; case ";": return 0x29
        case "\\": return 0x2A; case ",": return 0x2B; case "/": return 0x2C; case "n": return 0x2D
        case "m": return 0x2E; case ".": return 0x2F; case "`": return 0x32
        default:
            return jsCodeToMacKeyCode[raw]
        }
    }

    private static func postPrivateHotkey(keys: [String]) {
        var flags: CGEventFlags = []
        var mainKey: CGKeyCode? = nil
        for raw in keys {
            let k = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch k {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default:
                if let vk = mapAIKeyName(raw) {
                    mainKey = vk
                }
            }
        }
        guard let vk = mainKey else { return }
        let src = CGEventSource(stateID: .privateState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false) {
            down.flags = flags
            up.flags = []
            down.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
            up.setIntegerValueField(.eventSourceUserData, value: 0x52454D)
            down.post(tap: .cghidEventTap)
            usleep(22_000)
            up.post(tap: .cghidEventTap)
        }
    }

    private static let clipboardLock = NSLock()
    private static let fileTransferQueue = DispatchQueue(label: "myremote.file.transfer", qos: .utility)
    private static var lastClipboardChangeCount: Int = NSPasteboard.general.changeCount
    private static var suppressClipboardSyncUntil: CFAbsoluteTime = 0
    private static var localClipboardWriteDepth: Int = 0
    private static var pendingSavedClipboardText: String? = nil
    private static var pendingClipboardRestoreWork: DispatchWorkItem? = nil
    private static var activeTransferID: Int = 0
    private static var clipboardTimer: DispatchSourceTimer?

    static func releaseAllModifiers() {
        for vk: CGKeyCode in [0x37, 0x36, 0x38, 0x3C, 0x3B, 0x3E, 0x3A, 0x3D] {
            if let up = CGEvent(keyboardEventSource: nil, virtualKey: vk, keyDown: false) {
                up.flags = []
                up.post(tap: .cghidEventTap)
            }
        }
    }

    static func recordLocalClipboardChangeCount(_ count: Int) {
        clipboardLock.lock()
        lastClipboardChangeCount = count
        suppressClipboardSyncUntil = max(suppressClipboardSyncUntil, CFAbsoluteTimeGetCurrent() + 0.45)
        clipboardLock.unlock()
    }

    static func performLocalClipboardWrite(_ body: () -> Void) {
        clipboardLock.lock()
        localClipboardWriteDepth += 1
        clipboardLock.unlock()
        defer {
            let count = NSPasteboard.general.changeCount
            clipboardLock.lock()
            lastClipboardChangeCount = count
            suppressClipboardSyncUntil = max(suppressClipboardSyncUntil, CFAbsoluteTimeGetCurrent() + 0.45)
            localClipboardWriteDepth = max(0, localClipboardWriteDepth - 1)
            clipboardLock.unlock()
        }
        body()
    }

    static func stopAutoClipboardSync() {
        clipboardLock.lock()
        clipboardTimer?.cancel()
        clipboardTimer = nil
        pendingClipboardRestoreWork?.cancel()
        pendingClipboardRestoreWork = nil
        clipboardLock.unlock()
    }

    private static func nextTransferID() -> Int {
        clipboardLock.lock()
        activeTransferID += 1
        let tid = activeTransferID
        clipboardLock.unlock()
        return tid
    }

    private static func currentTransferID() -> Int {
        clipboardLock.lock()
        let tid = activeTransferID
        clipboardLock.unlock()
        return tid
    }

    static func startAutoClipboardSync() {
        let queue = DispatchQueue(label: "myremote.clipboard.sync", qos: .utility)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.35)
        timer.setEventHandler {
            guard !isProcessShuttingDown() else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let pb = NSPasteboard.general
            let current = pb.changeCount
            clipboardLock.lock()
            if localClipboardWriteDepth > 0 || now < suppressClipboardSyncUntil {
                lastClipboardChangeCount = current
                clipboardLock.unlock()
                return
            }
            let prev = lastClipboardChangeCount
            if current != prev {
                lastClipboardChangeCount = current
            }
            clipboardLock.unlock()
            guard current != prev else { return }
            if pushClipboardFileOrImageToPhone(explicitRequest: false) {
                return
            }
            guard let raw = pb.string(forType: .string), !raw.isEmpty else { return }
            let text = raw.count > 30_000 ? String(raw.prefix(30_000)) : raw
            writeControlJSON(["type": "clipboard_data", "text": text, "auto": true])
        }
        clipboardLock.lock()
        clipboardTimer?.cancel()
        clipboardTimer = timer
        clipboardLock.unlock()
        timer.resume()
    }

    /// Streams a copied Mac file (from Finder Cmd+C) or image (screenshot / Copy Image) back to iPhone!
    @discardableResult
    static func pushClipboardFileOrImageToPhone(explicitRequest: Bool) -> Bool {
        let pb = NSPasteboard.general
        // 1. Check copied file URL from Finder / Spotlight / File Search (check metadata BEFORE reading to prevent OOM)
        var fileURL: URL? = nil
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let first = urls.first, first.isFileURL {
            fileURL = first
        } else if let rawURLStr = pb.string(forType: .fileURL),
                  let parsed = URL(string: rawURLStr), parsed.isFileURL {
            fileURL = parsed
        }

        if let url = fileURL {
            let fileName = url.lastPathComponent.isEmpty ? "Mac文件" : url.lastPathComponent
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if vals?.isDirectory == true {
                writeControlJSON(["type": "remote_file_notice", "message": "暂不支持直接同步文件夹（\(fileName)），请先压缩为 ZIP"])
                return true
            }
            let fsize = vals?.fileSize ?? 0
            if fsize <= 0 {
                if explicitRequest {
                    writeControlJSON(["type": "remote_file_notice", "message": "\(fileName) 是空文件，无法同步"])
                }
                return true
            }
            let maxFileBytes = 25 * 1024 * 1024
            if fsize > maxFileBytes {
                let mbText = String(format: "%.1f", Double(fsize) / (1024.0 * 1024.0))
                writeControlJSON(["type": "remote_file_notice", "message": "\(fileName) 超过 25MB 上限（\(mbText) MB）"])
                return true
            }
            let tid = nextTransferID()
            let ext = url.pathExtension.lowercased()
            let isImage = ["png", "jpg", "jpeg", "heic", "webp", "gif"].contains(ext)
            fileTransferQueue.async {
                guard Self.currentTransferID() == tid else { return }
                guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                    writeControlJSON(["type": "remote_file_notice", "message": "读取文件失败：\(fileName)"])
                    return
                }
                Self.streamDataToPhone(data: data, name: fileName, isImage: isImage, transferID: tid)
            }
            return true
        }

        // 2. Check copied image (e.g. macOS screenshot Cmd+Ctrl+Shift+4 or right-click Copy Image)
        if let img = NSImage(pasteboard: pb),
           let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.90]),
           !jpeg.isEmpty {
            let maxImageBytes = 20 * 1024 * 1024
            if jpeg.count > maxImageBytes {
                let mbText = String(format: "%.1f", Double(jpeg.count) / (1024.0 * 1024.0))
                writeControlJSON(["type": "remote_file_notice", "message": "图片超过 20MB 上限（\(mbText) MB）"])
                return true
            }
            let tid = nextTransferID()
            let ts = Int(Date().timeIntervalSince1970)
            fileTransferQueue.async {
                Self.streamDataToPhone(data: jpeg, name: "Mac图片-\(ts).jpg", isImage: true, transferID: tid)
            }
            return true
        }
        if explicitRequest {
            writeControlJSON(["type": "remote_file_empty"])
        }
        return false
    }

    /// Streams any local Mac file (<= 25MB) directly to the connected iPhone over the existing remote_file_* protocol.
    static func sendLocalFileToPhone(path: String) {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            writeControlJSON(["type": "remote_file_notice", "message": "未找到文件：\(url.lastPathComponent)"])
            return
        }
        guard let data = try? Data(contentsOf: url) else {
            writeControlJSON(["type": "remote_file_notice", "message": "无法读取文件：\(url.lastPathComponent)"])
            return
        }
        let maxBytes = 25 * 1024 * 1024
        if data.count > maxBytes {
            let mb = String(format: "%.1f", Double(data.count) / (1024.0 * 1024.0))
            writeControlJSON(["type": "remote_file_notice", "message": "文件超过 25MB 上限（\(mb) MB）"])
            return
        }
        let ext = url.pathExtension.lowercased()
        let isImage = ["png", "jpg", "jpeg", "webp", "heic", "gif", "bmp"].contains(ext)
        let tid = nextTransferID()
        let name = url.lastPathComponent
        fileTransferQueue.async {
            Self.streamDataToPhone(data: data, name: name, isImage: isImage, transferID: tid)
        }
    }

    static func sendImageDataToPhone(_ data: Data, name: String) {
        let tid = nextTransferID()
        fileTransferQueue.async {
            Self.streamDataToPhone(data: data, name: name, isImage: true, transferID: tid)
        }
    }

    /// Replaces impossible touchscreen drag-and-drop: puts a real NSURL file object on macOS Pasteboard,
    /// activates the target app (e.g. WeChat / DingTalk / Mail / Chrome / Finder), and presses Cmd+V safely!
    static func pasteLocalFileToApp(path: String, appName: String, controller: CaptureController) {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if !appName.isEmpty {
            DispatchQueue.main.async {
                controller.activateAppByName(appName)
            }
        }
        aiInputQueue.async {
            guard !isProcessShuttingDown() else { return }
            if !appName.isEmpty {
                usleep(320_000)
            }
            DispatchQueue.main.sync {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([url as NSURL])
            }
            usleep(120_000)
            Self.postPrivateHotkey(keys: ["cmd", "v"])
        }
    }

    private static func streamDataToPhone(data: Data, name: String, isImage: Bool, transferID: Int) {
        guard currentTransferID() == transferID else { return }
        let b64 = data.base64EncodedString()
        writeControlJSON(["type": "remote_file_start", "name": name, "size": data.count, "is_image": isImage, "transfer_id": transferID])
        let chunkSize = 16_000
        var idx = b64.startIndex
        var sentChunks = 0
        while idx < b64.endIndex {
            if currentTransferID() != transferID {
                logErr("Aborted superseded file transfer #\(transferID): \(name)")
                return
            }
            let end = b64.index(idx, offsetBy: chunkSize, limitedBy: b64.endIndex) ?? b64.endIndex
            let piece = String(b64[idx..<end])
            writeControlJSON(["type": "remote_file_chunk", "data": piece, "transfer_id": transferID])
            idx = end
            sentChunks += 1
            if sentChunks % 4 == 0 {
                usleep(2_000)
            }
        }
        guard currentTransferID() == transferID else { return }
        writeControlJSON(["type": "remote_file_end", "name": name, "size": data.count, "is_image": isImage, "transfer_id": transferID])
        logErr("Streamed Mac file to iPhone (#\(transferID)): \(name) (\(data.count) bytes, image=\(isImage))")
    }

    /// Maps printable ASCII characters to real macOS hardware CGKeyCode + Shift flag so macOS Lock Screen (Secure Input) accepts them!
    private static func macKeyForASCII(_ ch: Character) -> (CGKeyCode, Bool)? {
        switch ch {
        case "a": return (0x00, false); case "A": return (0x00, true)
        case "s": return (0x01, false); case "S": return (0x01, true)
        case "d": return (0x02, false); case "D": return (0x02, true)
        case "f": return (0x03, false); case "F": return (0x03, true)
        case "h": return (0x04, false); case "H": return (0x04, true)
        case "g": return (0x05, false); case "G": return (0x05, true)
        case "z": return (0x06, false); case "Z": return (0x06, true)
        case "x": return (0x07, false); case "X": return (0x07, true)
        case "c": return (0x08, false); case "C": return (0x08, true)
        case "v": return (0x09, false); case "V": return (0x09, true)
        case "b": return (0x0B, false); case "B": return (0x0B, true)
        case "q": return (0x0C, false); case "Q": return (0x0C, true)
        case "w": return (0x0D, false); case "W": return (0x0D, true)
        case "e": return (0x0E, false); case "E": return (0x0E, true)
        case "r": return (0x0F, false); case "R": return (0x0F, true)
        case "y": return (0x10, false); case "Y": return (0x10, true)
        case "t": return (0x11, false); case "T": return (0x11, true)
        case "1": return (0x12, false); case "!": return (0x12, true)
        case "2": return (0x13, false); case "@": return (0x13, true)
        case "3": return (0x14, false); case "#": return (0x14, true)
        case "4": return (0x15, false); case "$": return (0x15, true)
        case "6": return (0x16, false); case "^": return (0x16, true)
        case "5": return (0x17, false); case "%": return (0x17, true)
        case "=": return (0x18, false); case "+": return (0x18, true)
        case "9": return (0x19, false); case "(": return (0x19, true)
        case "7": return (0x1A, false); case "&": return (0x1A, true)
        case "-": return (0x1B, false); case "_": return (0x1B, true)
        case "8": return (0x1C, false); case "*": return (0x1C, true)
        case "0": return (0x1D, false); case ")": return (0x1D, true)
        case "]": return (0x1E, false); case "}": return (0x1E, true)
        case "o": return (0x1F, false); case "O": return (0x1F, true)
        case "u": return (0x20, false); case "U": return (0x20, true)
        case "[": return (0x21, false); case "{": return (0x21, true)
        case "i": return (0x22, false); case "I": return (0x22, true)
        case "p": return (0x23, false); case "P": return (0x23, true)
        case "l": return (0x25, false); case "L": return (0x25, true)
        case "j": return (0x26, false); case "J": return (0x26, true)
        case "'": return (0x27, false); case "\"": return (0x27, true)
        case "k": return (0x28, false); case "K": return (0x28, true)
        case ";": return (0x29, false); case ":": return (0x29, true)
        case "\\": return (0x2A, false); case "|": return (0x2A, true)
        case ",": return (0x2B, false); case "<": return (0x2B, true)
        case "/": return (0x2C, false); case "?": return (0x2C, true)
        case "n": return (0x2D, false); case "N": return (0x2D, true)
        case "m": return (0x2E, false); case "M": return (0x2E, true)
        case ".": return (0x2F, false); case ">": return (0x2F, true)
        case " ": return (0x31, false)
        case "`": return (0x32, false); case "~": return (0x32, true)
        default: return nil
        }
    }

    static func wakeAndUnlockMac(password: String) {
        guard !isProcessShuttingDown(), CaptureController.isScreenLocked() else {
            logErr("wakeAndUnlockMac skipped: screen is already unlocked")
            return
        }
        unlockLock.lock()
        if isUnlocking {
            unlockLock.unlock()
            return
        }
        isUnlocking = true
        unlockLock.unlock()
        defer {
            unlockLock.lock()
            isUnlocking = false
            unlockLock.unlock()
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = ["-u", "-t", "5"]
        try? p.run()
        usleep(450_000)

        // Re-verify lock state after display wake so we NEVER type plaintext password into an unlocked desktop app!
        guard !isProcessShuttingDown(), CaptureController.isScreenLocked() else {
            logErr("wakeAndUnlockMac aborted after wake: screen is no longer locked")
            return
        }

        // Use isolated .privateState so synthetic Cmd/Shift flags NEVER pollute real HID state and are NOT affected by .hidSystemState CapsLock
        let src = CGEventSource(stateID: .privateState)
        defer {
            for vk: CGKeyCode in [0x37, 0x36, 0x38, 0x3C] {
                if let up = CGEvent(keyboardEventSource: nil, virtualKey: vk, keyDown: false) {
                    up.flags = []
                    up.post(tap: .cghidEventTap)
                }
            }
        }
        // Wake lock screen with Shift (never Space, which types a leading space into the password field!)
        if let shDown = CGEvent(keyboardEventSource: src, virtualKey: 0x38, keyDown: true),
           let shUp = CGEvent(keyboardEventSource: src, virtualKey: 0x38, keyDown: false) {
            shDown.flags = []
            shUp.flags = []
            shDown.post(tap: .cghidEventTap)
            usleep(15_000)
            shUp.post(tap: .cghidEventTap)
            usleep(220_000)
        }
        // Clear any stray characters in the password box (Cmd+A then Backspace)
        if let aDown = CGEvent(keyboardEventSource: src, virtualKey: 0x00, keyDown: true),
           let aUp = CGEvent(keyboardEventSource: src, virtualKey: 0x00, keyDown: false) {
            aDown.flags = .maskCommand
            aUp.flags = []
            aDown.post(tap: .cghidEventTap)
            usleep(15_000)
            aUp.post(tap: .cghidEventTap)
            usleep(25_000)
        }
        if let bsDown = CGEvent(keyboardEventSource: src, virtualKey: 0x33, keyDown: true),
           let bsUp = CGEvent(keyboardEventSource: src, virtualKey: 0x33, keyDown: false) {
            bsDown.flags = []
            bsUp.flags = []
            bsDown.post(tap: .cghidEventTap)
            usleep(15_000)
            bsUp.post(tap: .cghidEventTap)
            usleep(35_000)
        }

        // Type password using real hardware CGKeyCodes (loginwindow Secure Input ignores virtualKey=0 Unicode events!)
        for ch in password {
            if let (vk, rawShift) = macKeyForASCII(ch) {
                let needShift = rawShift
                if needShift, let shDown = CGEvent(keyboardEventSource: src, virtualKey: 0x38, keyDown: true) {
                    shDown.flags = .maskShift
                    shDown.post(tap: .cghidEventTap)
                    usleep(10_000)
                }
                if let down = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false) {
                    let keyFlags: CGEventFlags = needShift ? .maskShift : []
                    down.flags = keyFlags
                    up.flags = keyFlags
                    down.post(tap: .cghidEventTap)
                    usleep(14_000)
                    up.post(tap: .cghidEventTap)
                }
                if needShift, let shUp = CGEvent(keyboardEventSource: src, virtualKey: 0x38, keyDown: false) {
                    shUp.flags = []
                    usleep(10_000)
                    shUp.post(tap: .cghidEventTap)
                }
                usleep(18_000)
            } else {
                var slice = Array(String(ch).utf16)
                if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                    down.flags = []
                    up.flags = []
                    down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                    up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                    usleep(18_000)
                }
            }
        }
        usleep(50_000)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: 0x24, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: 0x24, keyDown: false) {
            down.flags = []
            up.flags = []
            down.post(tap: .cghidEventTap)
            usleep(20_000)
            up.post(tap: .cghidEventTap)
        }
        logErr("Executed hardware-keycode wake & unlock screen sequence (.privateState)")
    }
}

let jsCodeToMacKeyCode: [String: CGKeyCode] = [
    "KeyA": 0x00, "KeyS": 0x01, "KeyD": 0x02, "KeyF": 0x03, "KeyH": 0x04, "KeyG": 0x05,
    "KeyZ": 0x06, "KeyX": 0x07, "KeyC": 0x08, "KeyV": 0x09, "KeyB": 0x0B, "KeyQ": 0x0C,
    "KeyW": 0x0D, "KeyE": 0x0E, "KeyR": 0x0F, "KeyY": 0x10, "KeyT": 0x11, "Digit1": 0x12,
    "Digit2": 0x13, "Digit3": 0x14, "Digit4": 0x15, "Digit6": 0x16, "Digit5": 0x17,
    "Equal": 0x18, "Digit9": 0x19, "Digit7": 0x1A, "Minus": 0x1B, "Digit8": 0x1C,
    "Digit0": 0x1D, "BracketRight": 0x1E, "KeyO": 0x1F, "KeyU": 0x20, "BracketLeft": 0x21,
    "KeyI": 0x22, "KeyP": 0x23, "Enter": 0x24, "KeyL": 0x25, "KeyJ": 0x26, "Quote": 0x27,
    "KeyK": 0x28, "Semicolon": 0x29, "Backslash": 0x2A, "Comma": 0x2B, "Slash": 0x2C,
    "KeyN": 0x2D, "KeyM": 0x2E, "Period": 0x2F, "Tab": 0x30, "Space": 0x31, "Backquote": 0x32,
    "Backspace": 0x33, "Escape": 0x35, "MetaLeft": 0x37, "MetaRight": 0x36,
    "ShiftLeft": 0x38, "CapsLock": 0x39, "AltLeft": 0x3A, "ControlLeft": 0x3B,
    "ShiftRight": 0x3C, "AltRight": 0x3D, "ControlRight": 0x3E,
    "F1": 0x7A, "F2": 0x78, "F3": 0x63, "F4": 0x76, "F5": 0x60, "F6": 0x61,
    "F7": 0x62, "F8": 0x64, "F9": 0x65, "F10": 0x6D, "F11": 0x67, "F12": 0x6F,
    "F13": 0x69, "F14": 0x6B, "F15": 0x71, "F16": 0x6A, "F17": 0x40, "F18": 0x4F, "F19": 0x50, "F20": 0x5A,
    "Numpad0": 0x52, "Numpad1": 0x53, "Numpad2": 0x54, "Numpad3": 0x55, "Numpad4": 0x56,
    "Numpad5": 0x57, "Numpad6": 0x58, "Numpad7": 0x59, "Numpad8": 0x5B, "Numpad9": 0x5C,
    "NumpadDecimal": 0x41, "NumpadMultiply": 0x43, "NumpadAdd": 0x45, "NumpadDivide": 0x4B,
    "NumpadEnter": 0x4C, "NumpadSubtract": 0x4E, "NumpadEqual": 0x51, "IntlBackslash": 0x0A,
    "Delete": 0x75, "Home": 0x73, "End": 0x77, "PageUp": 0x74, "PageDown": 0x79,
    "ArrowLeft": 0x7B, "ArrowRight": 0x7C, "ArrowDown": 0x7D, "ArrowUp": 0x7E
]

// MARK: - Global Triple-ESC Listener (instant local Mac takeover)
final class TripleEscMonitor: @unchecked Sendable {
    private var escTimestamps: [CFAbsoluteTime] = []
    private var eventTap: CFMachPort?
    private let onTrigger: () -> Void

    init(onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
    }

    func start() {
        Thread.detachNewThread { [weak self] in
            guard let self = self else { return }
            withExtendedLifetime(self) {
                let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
                let userInfo = Unmanaged.passUnretained(self).toOpaque()
                guard let tap = CGEvent.tapCreate(
                    tap: .cgSessionEventTap,
                    place: .headInsertEventTap,
                    options: .listenOnly,
                    eventsOfInterest: mask,
                    callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                        if (type == .tapDisabledByTimeout || type == .tapDisabledByUserInput), let refcon = refcon {
                            let mon = Unmanaged<TripleEscMonitor>.fromOpaque(refcon).takeUnretainedValue()
                            if let t = mon.eventTap {
                                CGEvent.tapEnable(tap: t, enable: true)
                                logErr("Re-enabled triple-ESC event tap after system disable")
                            }
                            return Unmanaged.passUnretained(event)
                        }
                        if type == .keyDown, let refcon = refcon {
                            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                            // Ignore our own remote-injected events (source user data == 0x52454D)
                            let tag = event.getIntegerValueField(.eventSourceUserData)
                            if keyCode == 0x35 && tag != 0x52454D {
                                let mon = Unmanaged<TripleEscMonitor>.fromOpaque(refcon).takeUnretainedValue()
                                mon.recordEsc()
                            }
                        }
                        return Unmanaged.passUnretained(event)
                    },
                    userInfo: userInfo
                ) else {
                    logErr("Warning: Could not create triple-ESC event tap")
                    return
                }
                self.eventTap = tap
                let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
                CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
                CGEvent.tapEnable(tap: tap, enable: true)
                logErr("Triple-ESC local takeover listener active")
                CFRunLoopRun()
            }
        }
    }

    private func recordEsc() {
        let now = CFAbsoluteTimeGetCurrent()
        escTimestamps.append(now)
        escTimestamps = escTimestamps.filter { now - $0 <= 1.2 }
        if escTimestamps.count >= 3 {
            escTimestamps.removeAll()
            onTrigger()
        }
    }
}

// MARK: - Main Entrypoint
@main
struct CaptureHelperMain {
    static var sigSources: [DispatchSourceSignal] = []
    static var escMonitor: TripleEscMonitor?

    static func main() async {
        // Prevent SIGPIPE from killing capture-helper before privacy screen / resolution / windows are restored!
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let startInPortrait = CommandLine.arguments.contains("--portrait")
        let isAuxStream = CommandLine.arguments.contains("--aux")
        var requestedDisplayID: CGDirectDisplayID = 0
        if let idx = CommandLine.arguments.firstIndex(of: "--display-id"), idx + 1 < CommandLine.arguments.count,
           let parsed = UInt32(CommandLine.arguments[idx + 1]) {
            requestedDisplayID = CGDirectDisplayID(parsed)
        }
        H264Encoder.useHEVC = CommandLine.arguments.contains("--hevc")
        if !isAuxStream {
            InputInjector.cleanupOldStagingFiles()
        }

        // Keep display awake for the entire active remote session; exits automatically when capture-helper ends
        let keepAwake = Process()
        keepAwake.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        keepAwake.arguments = ["-u", "-d", "-w", "\(ProcessInfo.processInfo.processIdentifier)"]
        try? keepAwake.run()

        // If the display was asleep, wait up to 1.5s for it to wake BEFORE starting ScreenCaptureKit (prevents black frames!)
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            logErr("Main display is asleep at startup; waiting for wake...")
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    break
                }
            }
        }

        // lazySetup: true avoids throwing away an unused initial VTCompressionSession before startCaptureForDisplay configures real size
        // Safe slow-start bitrate (3200kbps desktop / 2400kbps mobile) protects DTLS/SCTP handshake on cellular/relay links
        let encoder = H264Encoder(
            width: startInPortrait ? 1440 : 2940,
            height: startInPortrait ? 2560 : 1912,
            fps: 30,
            bitrateKbps: startInPortrait ? 2400 : 4000,
            isMobile: startInPortrait,
            lazySetup: true
        )
        let injector = InputInjector()
        let controller = CaptureController(encoder: encoder, injector: injector)

        let gracefulExit: @Sendable (String) -> Void = { reason in
            logErr("Graceful shutdown triggered (\(reason)) -> aux=\(isAuxStream)")
            if !isAuxStream {
                controller.cleanupAndRestoreSync()
            }
            exit(0)
        }
        onStdoutBroken = {
            DispatchQueue.global(qos: .userInteractive).async {
                gracefulExit("stdout EPIPE")
            }
        }
        for sig in [SIGTERM, SIGINT] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global(qos: .userInteractive))
            src.setEventHandler { gracefulExit("signal \(sig)") }
            src.resume()
            sigSources.append(src)
        }

        if !isAuxStream {
            let monitor = TripleEscMonitor {
                controller.emergencyLocalTakeover()
            }
            Self.escMonitor = monitor
            monitor.start()
            InputInjector.startAutoClipboardSync()
        }

        do {
            // Complete initial stream startup BEFORE starting lockMonitorTimer to prevent startup SCStream race
            if startInPortrait && !isAuxStream {
                await controller.switchDisplayMode(mode: "portrait")
            } else {
                try await controller.startMainDisplay(targetDisplayID: requestedDisplayID)
            }
            if !isAuxStream {
                controller.startLockMonitor()
            }

            let inputQueue = DispatchQueue(label: "myremote.stdin.input", qos: .userInteractive)
            let moveCoalesceLock = NSLock()
            var pendingMoveObj: [String: Any]? = nil
            var moveDrainScheduled = false

            DispatchQueue.global(qos: .userInteractive).async {
                while let line = readLine(strippingNewline: true) {
                    guard !isProcessShuttingDown() else { break }
                    guard let data = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        continue
                    }
                    // Fast-path real-time ABR/keyframe/FPS controls directly so blocking text backspaces or AX scans NEVER stall encoder feedback!
                    let msgType = obj["type"] as? String ?? ""
                    if msgType == "quality" || msgType == "keyframe" || msgType == "adaptive_fps" || msgType == "adaptive_scale" {
                        injector.handle(obj, controller: controller)
                    } else if msgType == "mouse_move" {
                        // Latest-wins coalescing prevents stale drag/move backlog when WindowServer repaints a dragged window!
                        moveCoalesceLock.lock()
                        pendingMoveObj = obj
                        let shouldSchedule = !moveDrainScheduled
                        if shouldSchedule { moveDrainScheduled = true }
                        moveCoalesceLock.unlock()
                        if shouldSchedule {
                            inputQueue.async {
                                guard !isProcessShuttingDown() else { return }
                                moveCoalesceLock.lock()
                                let latest = pendingMoveObj
                                pendingMoveObj = nil
                                moveDrainScheduled = false
                                moveCoalesceLock.unlock()
                                if let latest {
                                    injector.handle(latest, controller: controller)
                                }
                            }
                        }
                    } else {
                        // Flush any coalesced pending mouse_move strictly BEFORE click/up/key events to preserve exact order!
                        moveCoalesceLock.lock()
                        let flushedMove = pendingMoveObj
                        pendingMoveObj = nil
                        moveCoalesceLock.unlock()
                        inputQueue.async {
                            guard !isProcessShuttingDown() else { return }
                            if let flushedMove {
                                injector.handle(flushedMove, controller: controller)
                            }
                            injector.handle(obj, controller: controller)
                        }
                    }
                }
                gracefulExit("stdin EOF")
            }

            while true {
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
            }
        } catch {
            logErr("Fatal capture error: \(error.localizedDescription)")
            controller.cleanupAndRestoreSync()
            exit(1)
        }
    }
}
