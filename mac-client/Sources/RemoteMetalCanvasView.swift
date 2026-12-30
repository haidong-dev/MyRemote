import SwiftUI
import AppKit
import CoreVideo
import Metal
import simd
@preconcurrency import WebRTC

struct RemoteMetalCanvasView: NSViewRepresentable {
    @ObservedObject var client: MacRemoteClient
    var onTopEdgeHover: (() -> Void)? = nil

    func makeNSView(context: Context) -> RemoteMetalContainerNSView {
        let view = RemoteMetalContainerNSView(client: client)
        view.onTopEdgeHover = onTopEdgeHover
        return view
    }

    func updateNSView(_ nsView: RemoteMetalContainerNSView, context: Context) {
        nsView.onTopEdgeHover = onTopEdgeHover
        nsView.updateVideoTrack(client.videoTrack)
    }
}

/// Event-driven zero-copy Metal canvas (replaces RTCMTLNSVideoView's 60fps main-thread MTKView polling loop).
/// Draws ONLY when a new decoded WebRTC frame arrives, on a dedicated background Metal queue, so Intel & Apple Silicon Macs
/// stay cool (<5% idle CPU) and mouse/window-drag events on the main thread are NEVER starved.
final class RemoteMetalContainerNSView: NSView, RTCVideoRenderer {
    private struct RenderUniforms {
        var scale: SIMD2<Float>
        var texSize: SIMD2<Float>
        var dstSize: SIMD2<Float>
        var isBT709: Float
        var isFullRange: Float
    }

    private enum PendingFrame {
        case pixelBuffer(CVPixelBuffer)
        case i420(any RTCI420BufferProtocol)
    }

    private weak var client: MacRemoteClient?
    var onTopEdgeHover: (() -> Void)?

    // Dedicated event-driven CAMetalLayer (no subviews to hijack hitTest / mouseDownCanMoveWindow)
    private let metalLayer = CAMetalLayer()
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var nv12Pipeline: MTLRenderPipelineState?
    private var i420Pipeline: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?
    private var i420TexY: MTLTexture?
    private var i420TexU: MTLTexture?
    private var i420TexV: MTLTexture?

    private let frameLock = NSLock()
    private let renderQueue = DispatchQueue(label: "myremote.mac.metal.render", qos: .userInteractive)
    private var latestFrame: PendingFrame?
    private var latestFrameSize: CGSize = CGSize(width: 2940, height: 1912)
    private var lastReportedW: Int32 = 0
    private var lastReportedH: Int32 = 0
    private var drawScheduled = false

    private weak var currentTrack: RTCVideoTrack?
    private var trackingAreaRef: NSTrackingArea?
    private var localKeyMonitor: Any?

    // 60Hz coalesced pointer + trailing-edge flush (keeps dragging silky-smooth without flooding WindowServer at 125Hz)
    private var lastMoveSentAt: CFTimeInterval = 0
    private var lastMoveNorm: CGPoint = CGPoint(x: -1, y: -1)
    private var pendingMoveNorm: CGPoint?
    private var pendingMoveDrag: Bool = false
    private var pendingMoveButton: Int = 0
    private var trailingMoveTimer: Timer?
    private var activeDragButton: Int? = nil

    private var wheelAccX: Double = 0
    private var wheelAccY: Double = 0
    private var wheelTimer: Timer?
    private var lastModifierFlags: NSEvent.ModifierFlags = []

    // Native multi-touch trackpad gesture state (3/4-finger swipe -> remote Spaces / Displays + Mission Control)
    private var touchStartPositions: [ObjectIdentifier: NSPoint] = [:]
    private var gestureTriggeredInStroke: Bool = false
    private var lastGestureSentAt: CFTimeInterval = 0
    private var magnifyAccum: CGFloat = 0

    // Multi-display seamless edge-crossing state
    private var edgeDwellSide: Int = 0 // -1 left, +1 right, 0 none
    private var edgeDwellStartedAt: CFTimeInterval = 0
    private var lastEdgeSwitchAt: CFTimeInterval = 0

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 scale;
        float2 texSize;
        float2 dstSize;
        float isBT709;
        float isFullRange;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    vertex VertexOut videoVertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
        const float2 pos[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 uv[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(pos[vid] * u.scale, 0.0, 1.0);
        out.texCoord = uv[vid];
        return out;
    }

    inline float3 yuvToRgb(float yRaw, float2 uvRaw, float isBT709, float isFullRange) {
        float y = isFullRange > 0.5 ? yRaw : (yRaw - 16.0 / 255.0) * (255.0 / 219.0);
        float2 uv = isFullRange > 0.5 ? (uvRaw - float2(0.5)) : (uvRaw - float2(128.0 / 255.0)) * (255.0 / 224.0);
        float3 rgb;
        if (isBT709 > 0.5) {
            rgb.r = y + 1.574800 * uv.y;
            rgb.g = y - 0.187324 * uv.x - 0.468124 * uv.y;
            rgb.b = y + 1.855600 * uv.x;
        } else {
            rgb.r = y + 1.402000 * uv.y;
            rgb.g = y - 0.344136 * uv.x - 0.714136 * uv.y;
            rgb.b = y + 1.772000 * uv.x;
        }
        return clamp(rgb, 0.0, 1.0);
    }

    inline float3 sampleNV12(texture2d<float> texY, texture2d<float> texUV, sampler s, float2 tc, constant Uniforms &u) {
        return yuvToRgb(texY.sample(s, tc).r, texUV.sample(s, tc).rg, u.isBT709, u.isFullRange);
    }

    fragment float4 videoFragmentNV12(VertexOut in [[stage_in]],
                                      texture2d<float> texY [[texture(0)]],
                                      texture2d<float> texUV [[texture(1)]],
                                      constant Uniforms &u [[buffer(0)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float2 tc = in.texCoord;
        float2 invTex = 1.0 / max(u.texSize, float2(1.0));
        float2 ratio = u.texSize / max(u.dstSize, float2(1.0));
        float scaleDown = max(ratio.x, ratio.y);

        float3 c;
        if (scaleDown > 1.25) {
            float2 d = min(ratio * 0.24, float2(0.8)) * invTex;
            float3 s0 = sampleNV12(texY, texUV, s, tc + float2(-d.x, -d.y * 0.5), u);
            float3 s1 = sampleNV12(texY, texUV, s, tc + float2( d.x,  d.y * 0.5), u);
            float3 s2 = sampleNV12(texY, texUV, s, tc + float2( d.x * 0.5, -d.y), u);
            float3 s3 = sampleNV12(texY, texUV, s, tc + float2(-d.x * 0.5,  d.y), u);
            c = (s0 + s1 + s2 + s3) * 0.25;
        } else {
            c = sampleNV12(texY, texUV, s, tc, u);
        }

        // Light CAS sharpening for crisp macOS UI fonts
        float3 n = sampleNV12(texY, texUV, s, tc + float2(0.0, -invTex.y), u);
        float3 b = sampleNV12(texY, texUV, s, tc + float2(0.0,  invTex.y), u);
        float3 l = sampleNV12(texY, texUV, s, tc + float2(-invTex.x, 0.0), u);
        float3 r = sampleNV12(texY, texUV, s, tc + float2( invTex.x, 0.0), u);
        float3 mn = min(c, min(min(n, b), min(l, r)));
        float3 mx = max(c, max(max(n, b), max(l, r)));
        float3 sharp = clamp(c + (c - (n + b + l + r) * 0.25) * 0.18, mn, mx);
        return float4(sharp, 1.0);
    }

    fragment float4 videoFragmentI420(VertexOut in [[stage_in]],
                                      texture2d<float> texY [[texture(0)]],
                                      texture2d<float> texU [[texture(1)]],
                                      texture2d<float> texV [[texture(2)]],
                                      constant Uniforms &u [[buffer(0)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float y = texY.sample(s, in.texCoord).r;
        float uVal = texU.sample(s, in.texCoord).r;
        float vVal = texV.sample(s, in.texCoord).r;
        return float4(yuvToRgb(y, float2(uVal, vVal), u.isBT709, u.isFullRange), 1.0);
    }
    """

    init(client: MacRemoteClient) {
        self.client = client
        self.device = MTLCreateSystemDefaultDevice()
        self.commandQueue = self.device?.makeCommandQueue()
        super.init(frame: .zero)

        wantsLayer = true
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.displaySyncEnabled = false
        metalLayer.maximumDrawableCount = 3
        metalLayer.backgroundColor = NSColor(red: 0.04, green: 0.055, blue: 0.08, alpha: 1.0).cgColor
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        layer = metalLayer

        setupMetalPipelines()

        allowedTouchTypes = [.indirect]
        wantsRestingTouches = false

        registerForDraggedTypes([.fileURL])
        installLocalKeyMonitor()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        trailingMoveTimer?.invalidate()
        wheelTimer?.invalidate()
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
        }
        if let t = currentTrack {
            t.remove(self)
        }
    }

    private func setupMetalPipelines() {
        guard let device else { return }
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        guard let lib = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vfn = lib.makeFunction(name: "videoVertex") else { return }

        if let fNV12 = lib.makeFunction(name: "videoFragmentNV12") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vfn
            desc.fragmentFunction = fNV12
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            nv12Pipeline = try? device.makeRenderPipelineState(descriptor: desc)
        }
        if let fI420 = lib.makeFunction(name: "videoFragmentI420") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vfn
            desc.fragmentFunction = fI420
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            i420Pipeline = try? device.makeRenderPipelineState(descriptor: desc)
        }
    }

    // Critical for macOS remote desktop: NEVER let AppKit hijack mouseDown/mouseDragged to move the local window!
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        window?.isMovableByWindowBackground = false
        if let scale = window?.backingScaleFactor {
            metalLayer.contentsScale = scale
        }
        window?.makeFirstResponder(self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingAreaRef { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let newW = max(1, (bounds.width * scale).rounded())
        let newH = max(1, (bounds.height * scale).rounded())
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        if metalLayer.drawableSize.width != newW || metalLayer.drawableSize.height != newH {
            metalLayer.drawableSize = CGSize(width: newW, height: newH)
            scheduleDraw()
        }
    }

    func updateVideoTrack(_ track: RTCVideoTrack?) {
        if currentTrack === track { return }
        if let old = currentTrack {
            old.remove(self)
        }
        currentTrack = track
        if let newTrack = track {
            newTrack.add(self)
        }
    }

    // MARK: - RTCVideoRenderer (Event-Driven Zero-Copy Metal)

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        let w: Int32
        let h: Int32
        let pending: PendingFrame

        if let cvBuf = frame.buffer as? RTCCVPixelBuffer {
            let pb = cvBuf.pixelBuffer
            w = Int32(CVPixelBufferGetWidth(pb))
            h = Int32(CVPixelBufferGetHeight(pb))
            pending = .pixelBuffer(pb)
        } else {
            let i420 = frame.buffer.toI420()
            w = i420.width
            h = i420.height
            pending = .i420(i420)
        }
        guard w > 0, h > 0 else { return }

        frameLock.lock()
        latestFrame = pending
        latestFrameSize = CGSize(width: Int(w), height: Int(h))
        let sizeChanged = (w != lastReportedW || h != lastReportedH)
        if sizeChanged {
            lastReportedW = w
            lastReportedH = h
        }
        frameLock.unlock()

        if sizeChanged {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.client?.videoSize = CGSize(width: Int(w), height: Int(h))
                self.client?.hasReceivedVideo = true
            }
        }
        scheduleDraw()
    }

    private func scheduleDraw() {
        frameLock.lock()
        if drawScheduled {
            frameLock.unlock()
            return
        }
        drawScheduled = true
        frameLock.unlock()

        renderQueue.async { [weak self] in
            self?.drawLatestFrame()
        }
    }

    private func drawLatestFrame() {
        autoreleasepool {
            frameLock.lock()
            drawScheduled = false
            guard let frame = latestFrame else {
                frameLock.unlock()
                return
            }
            frameLock.unlock()

            guard let commandQueue, let drawable = metalLayer.nextDrawable() else { return }

            let dstW = Float(drawable.texture.width)
            let dstH = Float(drawable.texture.height)
            guard dstW > 0, dstH > 0 else { return }

            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = drawable.texture
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.055, blue: 0.08, alpha: 1.0)
            rpd.colorAttachments[0].storeAction = .store

            switch frame {
            case .pixelBuffer(let pb):
                guard let pipeline = nv12Pipeline, let cache = textureCache else { return }
                let w = CVPixelBufferGetWidth(pb)
                let h = CVPixelBufferGetHeight(pb)
                var yTexRef: CVMetalTexture?
                var uvTexRef: CVMetalTexture?
                guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .r8Unorm, w, h, 0, &yTexRef) == kCVReturnSuccess,
                      CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .rg8Unorm, w / 2, h / 2, 1, &uvTexRef) == kCVReturnSuccess,
                      let yRef = yTexRef, let uvRef = uvTexRef,
                      let yTex = CVMetalTextureGetTexture(yRef),
                      let uvTex = CVMetalTextureGetTexture(uvRef) else { return }

                let texW = Float(w)
                let texH = Float(h)
                let viewAspect = dstW / dstH
                let vidAspect = texW / max(1, texH)
                let sx: Float = (vidAspect < viewAspect) ? (vidAspect / viewAspect) : 1.0
                let sy: Float = (vidAspect > viewAspect) ? (viewAspect / vidAspect) : 1.0

                let fmt = CVPixelBufferGetPixelFormatType(pb)
                let isFullRange: Float = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? 1.0 : 0.0
                var isBT709: Float = 1.0
                if let matrix = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) {
                    if CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4) { isBT709 = 0.0 }
                }

                var uniforms = RenderUniforms(
                    scale: SIMD2<Float>(sx, sy),
                    texSize: SIMD2<Float>(texW, texH),
                    dstSize: SIMD2<Float>(dstW, dstH),
                    isBT709: isBT709,
                    isFullRange: isFullRange
                )
                guard let cb = commandQueue.makeCommandBuffer(),
                      let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
                enc.setRenderPipelineState(pipeline)
                enc.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
                enc.setFragmentTexture(yTex, index: 0)
                enc.setFragmentTexture(uvTex, index: 1)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                enc.endEncoding()
                cb.present(drawable)
                cb.commit()

            case .i420(let buf):
                guard let pipeline = i420Pipeline, let device else { return }
                let w = Int(buf.width)
                let h = Int(buf.height)
                let cw = Int(buf.chromaWidth)
                let ch = Int(buf.chromaHeight)
                guard w > 0, h > 0, cw > 0, ch > 0 else { return }

                if i420TexY == nil || i420TexY?.width != w || i420TexY?.height != h {
                    let yDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
                    yDesc.usage = .shaderRead
                    i420TexY = device.makeTexture(descriptor: yDesc)
                    let cDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: cw, height: ch, mipmapped: false)
                    cDesc.usage = .shaderRead
                    i420TexU = device.makeTexture(descriptor: cDesc)
                    i420TexV = device.makeTexture(descriptor: cDesc)
                }
                guard let tY = i420TexY, let tU = i420TexU, let tV = i420TexV else { return }
                tY.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: buf.dataY, bytesPerRow: Int(buf.strideY))
                tU.replace(region: MTLRegionMake2D(0, 0, cw, ch), mipmapLevel: 0, withBytes: buf.dataU, bytesPerRow: Int(buf.strideU))
                tV.replace(region: MTLRegionMake2D(0, 0, cw, ch), mipmapLevel: 0, withBytes: buf.dataV, bytesPerRow: Int(buf.strideV))

                let texW = Float(w)
                let texH = Float(h)
                let viewAspect = dstW / dstH
                let vidAspect = texW / max(1, texH)
                let sx: Float = (vidAspect < viewAspect) ? (vidAspect / viewAspect) : 1.0
                let sy: Float = (vidAspect > viewAspect) ? (viewAspect / vidAspect) : 1.0

                var uniforms = RenderUniforms(
                    scale: SIMD2<Float>(sx, sy),
                    texSize: SIMD2<Float>(texW, texH),
                    dstSize: SIMD2<Float>(dstW, dstH),
                    isBT709: 1.0,
                    isFullRange: 1.0
                )
                guard let cb = commandQueue.makeCommandBuffer(),
                      let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
                enc.setRenderPipelineState(pipeline)
                enc.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
                enc.setFragmentTexture(tY, index: 0)
                enc.setFragmentTexture(tU, index: 1)
                enc.setFragmentTexture(tV, index: 2)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                enc.endEncoding()
                cb.present(drawable)
                cb.commit()
            }
        }
    }

    private func videoDisplayRect() -> CGRect {
        frameLock.lock()
        let vSize = latestFrameSize
        frameLock.unlock()
        guard bounds.width > 0, bounds.height > 0, vSize.width > 0, vSize.height > 0 else {
            return bounds
        }
        let vAspect = vSize.width / vSize.height
        let cAspect = bounds.width / bounds.height
        let w: CGFloat
        let h: CGFloat
        if vAspect > cAspect {
            w = bounds.width
            h = w / vAspect
        } else {
            h = bounds.height
            w = h * vAspect
        }
        return CGRect(
            x: (bounds.width - w) * 0.5,
            y: (bounds.height - h) * 0.5,
            width: w,
            height: h
        )
    }

    private func normalizedPoint(for event: NSEvent) -> CGPoint? {
        let local = convert(event.locationInWindow, from: nil)
        let r = videoDisplayRect()
        guard r.width > 1, r.height > 1 else { return nil }
        let nx = max(0.0, min(1.0, (local.x - r.minX) / r.width))
        // AppKit origin is bottom-left; remote Mac CGEvent origin is top-left
        let ny = max(0.0, min(1.0, 1.0 - (local.y - r.minY) / r.height))
        return CGPoint(x: nx, y: ny)
    }

    // MARK: - Native Mouse & Trackpad Events (60Hz Coalesced + Trailing Flush + Reliable Drag)

    private func cancelPendingTrailingMove() {
        trailingMoveTimer?.invalidate()
        trailingMoveTimer = nil
        pendingMoveNorm = nil
    }

    private func sendMouseMoveNow(_ pt: CGPoint, isDrag: Bool, button: Int) {
        let now = CACurrentMediaTime()
        lastMoveSentAt = now
        lastMoveNorm = pt
        var payload: [String: Any] = [
            "type": "mouse_move",
            "x": Double(pt.x),
            "y": Double(pt.y),
            "drag": isDrag
        ]
        if isDrag {
            payload["button"] = button
        }
        client?.sendInput(payload)
        if !isDrag && client?.isAuxStream != true {
            checkEdgeDisplayCrossing(normX: pt.x, now: now)
        }
    }

    private func emitMouseMove(_ event: NSEvent, isDrag: Bool, button: Int = 0) {
        let local = convert(event.locationInWindow, from: nil)
        if !isDrag && NSEvent.pressedMouseButtons == 0 && local.y >= bounds.height - 8 {
            onTopEdgeHover?()
        }
        guard let pt = normalizedPoint(for: event) else { return }
        if !isDrag && abs(pt.x - lastMoveNorm.x) < 0.00035 && abs(pt.y - lastMoveNorm.y) < 0.00035 {
            return
        }
        let now = CACurrentMediaTime()
        // 60Hz (16ms) cap prevents flooding remote WindowServer during window drags; trailing timer guarantees final position never drops!
        let minInterval: CFTimeInterval = (client?.pairType == "relay") ? 0.024 : 0.016
        let elapsed = now - lastMoveSentAt
        if elapsed >= minInterval {
            cancelPendingTrailingMove()
            sendMouseMoveNow(pt, isDrag: isDrag, button: button)
        } else {
            pendingMoveNorm = pt
            pendingMoveDrag = isDrag
            pendingMoveButton = button
            if trailingMoveTimer == nil {
                let wait = max(0.004, minInterval - elapsed)
                trailingMoveTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.trailingMoveTimer = nil
                        if let p = self.pendingMoveNorm {
                            let drag = self.pendingMoveDrag
                            let btn = self.pendingMoveButton
                            self.pendingMoveNorm = nil
                            self.sendMouseMoveNow(p, isDrag: drag, button: btn)
                        }
                    }
                }
            }
        }
    }

    private func checkEdgeDisplayCrossing(normX: CGFloat, now: CFTimeInterval) {
        guard let c = client, c.displays.count > 1 else {
            edgeDwellSide = 0
            return
        }
        guard now - lastEdgeSwitchAt > 0.9 else { return }
        let side: Int = normX <= 0.002 ? -1 : (normX >= 0.998 ? 1 : 0)
        if side == 0 {
            edgeDwellSide = 0
            return
        }
        if side != edgeDwellSide {
            edgeDwellSide = side
            edgeDwellStartedAt = now
            return
        }
        if now - edgeDwellStartedAt >= 0.28 {
            edgeDwellSide = 0
            if c.switchAdjacentDisplay(delta: side) {
                lastEdgeSwitchAt = now
            }
        }
    }

    // MARK: - Native Trackpad 3/4-Finger Swipe & Pinch Gestures (Spaces + Multi-Display + Mission Control)

    override func touchesBegan(with event: NSEvent) {
        let touches = event.touches(matching: .touching, in: self)
        if touches.count >= 3 {
            for t in touches {
                let key = ObjectIdentifier(t.identity as AnyObject)
                if touchStartPositions[key] == nil {
                    touchStartPositions[key] = t.normalizedPosition
                }
            }
        }
        super.touchesBegan(with: event)
    }

    override func touchesMoved(with event: NSEvent) {
        let touches = event.touches(matching: .touching, in: self)
        guard touches.count >= 3, !gestureTriggeredInStroke else {
            super.touchesMoved(with: event)
            return
        }
        let now = CACurrentMediaTime()
        guard now - lastGestureSentAt > 0.38 else { return }

        var sumDX: CGFloat = 0
        var sumDY: CGFloat = 0
        var count: CGFloat = 0
        for t in touches {
            let key = ObjectIdentifier(t.identity as AnyObject)
            if let start = touchStartPositions[key] {
                sumDX += (t.normalizedPosition.x - start.x)
                sumDY += (t.normalizedPosition.y - start.y)
                count += 1
            } else {
                touchStartPositions[key] = t.normalizedPosition
            }
        }
        guard count >= 3 else { return }
        let avgDX = sumDX / count
        let avgDY = sumDY / count

        // Horizontal 3/4-finger swipe: switch physical displays if multi-monitor (and neighbor exists), else switch macOS Spaces!
        if abs(avgDX) > 0.14 && abs(avgDX) > abs(avgDY) * 1.35 {
            gestureTriggeredInStroke = true
            lastGestureSentAt = now
            let goRight = avgDX < 0 // natural macOS swipe: swipe fingers left -> move to right screen/space
            let optHeld = event.modifierFlags.contains(.option)
            if let c = client {
                if c.displays.count > 1 && !optHeld {
                    if !c.switchAdjacentDisplay(delta: goRight ? 1 : -1) {
                        goRight ? c.switchSpaceRight() : c.switchSpaceLeft()
                    }
                } else {
                    goRight ? c.switchSpaceRight() : c.switchSpaceLeft()
                }
            }
            return
        }

        // Vertical 3/4-finger swipe: up -> Mission Control, down -> App Exposé
        if abs(avgDY) > 0.15 && abs(avgDY) > abs(avgDX) * 1.35 {
            gestureTriggeredInStroke = true
            lastGestureSentAt = now
            if avgDY > 0 {
                client?.triggerMissionControl()
            } else {
                client?.triggerAppExpose()
            }
            return
        }
    }

    override func touchesEnded(with event: NSEvent) {
        let remaining = event.touches(matching: .touching, in: self)
        if remaining.count < 3 {
            touchStartPositions.removeAll()
            gestureTriggeredInStroke = false
        }
        super.touchesEnded(with: event)
    }

    override func touchesCancelled(with event: NSEvent) {
        touchStartPositions.removeAll()
        gestureTriggeredInStroke = false
        super.touchesCancelled(with: event)
    }

    override func swipe(with event: NSEvent) {
        let now = CACurrentMediaTime()
        guard now - lastGestureSentAt > 0.35 else { return }
        if event.deltaX != 0 {
            lastGestureSentAt = now
            let goRight = event.deltaX < 0
            if let c = client {
                if c.displays.count > 1 {
                    if !c.switchAdjacentDisplay(delta: goRight ? 1 : -1) {
                        goRight ? c.switchSpaceRight() : c.switchSpaceLeft()
                    }
                } else {
                    goRight ? c.switchSpaceRight() : c.switchSpaceLeft()
                }
            }
        } else if event.deltaY > 0 {
            lastGestureSentAt = now
            client?.triggerMissionControl()
        } else if event.deltaY < 0 {
            lastGestureSentAt = now
            client?.triggerAppExpose()
        }
    }

    override func magnify(with event: NSEvent) {
        magnifyAccum += event.magnification
        if magnifyAccum >= 0.14 {
            magnifyAccum = 0
            client?.sendInput(["type": "app_zoom", "action": "in"])
        } else if magnifyAccum <= -0.14 {
            magnifyAccum = 0
            client?.sendInput(["type": "app_zoom", "action": "out"])
        }
    }

    override func mouseMoved(with event: NSEvent) {
        emitMouseMove(event, isDrag: false)
    }

    override func mouseDragged(with event: NSEvent) {
        emitMouseMove(event, isDrag: true, button: 0)
    }

    override func rightMouseDragged(with event: NSEvent) {
        emitMouseMove(event, isDrag: true, button: 2)
    }

    override func otherMouseDragged(with event: NSEvent) {
        emitMouseMove(event, isDrag: true, button: 1)
    }

    private func sendMouseDown(_ event: NSEvent, button: Int) {
        window?.makeFirstResponder(self)
        cancelPendingTrailingMove()
        guard let pt = normalizedPoint(for: event) else { return }
        lastMoveNorm = pt
        lastMoveSentAt = CACurrentMediaTime()
        activeDragButton = button
        let flags = event.modifierFlags
        client?.sendInput([
            "type": "mouse_down",
            "button": button,
            "x": Double(pt.x),
            "y": Double(pt.y),
            "meta": flags.contains(.command),
            "ctrl": flags.contains(.control),
            "alt": flags.contains(.option),
            "shift": flags.contains(.shift)
        ])
    }

    private func sendMouseUp(_ event: NSEvent, button: Int) {
        cancelPendingTrailingMove()
        if activeDragButton == button {
            activeDragButton = nil
        }
        guard let pt = normalizedPoint(for: event) else { return }
        lastMoveNorm = pt
        lastMoveSentAt = CACurrentMediaTime()
        client?.sendInput(["type": "mouse_up", "button": button, "x": Double(pt.x), "y": Double(pt.y)])
    }

    override func mouseDown(with event: NSEvent) {
        sendMouseDown(event, button: 0)
    }

    override func mouseUp(with event: NSEvent) {
        sendMouseUp(event, button: 0)
    }

    override func rightMouseDown(with event: NSEvent) {
        sendMouseDown(event, button: 2)
    }

    override func rightMouseUp(with event: NSEvent) {
        sendMouseUp(event, button: 2)
    }

    override func otherMouseDown(with event: NSEvent) {
        sendMouseDown(event, button: 1)
    }

    override func otherMouseUp(with event: NSEvent) {
        sendMouseUp(event, button: 1)
    }

    override func scrollWheel(with event: NSEvent) {
        // Finger touched trackpad again -> immediately stop any residual buffered scroll!
        if event.phase == .began || event.phase == .mayBegin {
            wheelTimer?.invalidate()
            wheelTimer = nil
            wheelAccX = 0
            wheelAccY = 0
        }

        var rawX = Double(event.scrollingDeltaX)
        var rawY = Double(event.scrollingDeltaY)

        if event.hasPreciseScrollingDeltas {
            if !event.momentumPhase.isEmpty {
                // Softly damp trackpad momentum tail over WAN so scrolling stops cleanly where you expect instead of flying away
                if abs(rawX) < 1.5 && abs(rawY) < 1.5 { return }
                rawX *= 0.35
                rawY *= 0.35
            } else {
                rawX *= 0.85
                rawY *= 0.85
            }
        } else {
            // Discrete mouse wheel notch: 12px per unit (previously 28px jumped half a screen per click!)
            rawX *= 12.0
            rawY *= 12.0
        }

        // NSEvent.scrollingDeltaX/Y already share the exact sign convention of remote macOS CGEvent(scrollWheelEvent2Source:)
        wheelAccX += rawX
        wheelAccY += rawY

        if event.phase == .ended || event.phase == .cancelled || event.momentumPhase == .ended {
            wheelTimer?.invalidate()
            flushWheel()
            return
        }

        if wheelTimer == nil {
            wheelTimer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    self?.flushWheel()
                }
            }
        }
    }

    private func flushWheel() {
        wheelTimer = nil
        var dx = Int(wheelAccX.rounded(.towardZero))
        var dy = Int(wheelAccY.rounded(.towardZero))
        wheelAccX -= Double(dx)
        wheelAccY -= Double(dy)

        // Axis lock: prevent slight finger tilt from drifting horizontally while scrolling vertically (and vice versa)
        if abs(dy) >= abs(dx) * 2 && abs(dy) >= 2 {
            dx = 0
            wheelAccX = 0
        } else if abs(dx) >= abs(dy) * 2 && abs(dx) >= 2 {
            dy = 0
            wheelAccY = 0
        }

        // Clamp per-tick jump so scroll velocity stays smooth and controllable
        dx = max(-90, min(90, dx))
        dy = max(-90, min(90, dy))

        if dx != 0 || dy != 0 {
            client?.sendInput(["type": "wheel", "dx": dx, "dy": dy])
        }
    }

    // MARK: - Native Keyboard + Hotkey Forwarding (Zero Browser Interception)

    private func installLocalKeyMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self,
                  let win = self.window,
                  win.isKeyWindow,
                  self.client?.isInSession == true,
                  self.client?.isScreenLocked == false else {
                return event
            }
            // Don't hijack typing when a SwiftUI TextField (e.g. unlock password) is focused
            if win.firstResponder is NSTextView {
                return event
            }
            // Reserve Cmd+Shift+Q to quit local MyRemote Desktop app itself
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.type == .keyDown && mods == [.command, .shift] && event.keyCode == 12 {
                return event
            }

            switch event.type {
            case .keyDown:
                self.handleRemoteKey(event, isDown: true)
                return nil
            case .keyUp:
                self.handleRemoteKey(event, isDown: false)
                return nil
            case .flagsChanged:
                self.handleModifierFlagsChanged(event)
                return nil
            default:
                return event
            }
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if client?.isInSession == true && client?.isScreenLocked == false {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func handleRemoteKey(_ event: NSEvent, isDown: Bool) {
        guard let code = Self.domCode(for: event.keyCode) else { return }
        let flags = event.modifierFlags
        let meta = flags.contains(.command)
        let ctrl = flags.contains(.control)
        let alt = flags.contains(.option)
        let shift = flags.contains(.shift)

        // Option+Tab -> Remote Cmd+Tab | Option+Space -> Remote Cmd+Space
        if alt && (code == "Tab" || code == "Space") {
            if isDown {
                client?.sendInput(["type": "key_up", "code": "AltLeft", "key": "Alt", "meta": false, "ctrl": false, "alt": false, "shift": shift])
            }
            client?.sendInput([
                "type": isDown ? "key_down" : "key_up",
                "code": code,
                "key": event.charactersIgnoringModifiers ?? "",
                "meta": true,
                "ctrl": false,
                "alt": false,
                "shift": shift
            ])
            return
        }

        // Ctrl+Option+1/2/3/4 -> jump directly to remote physical Display 1..4
        if ctrl && alt && !meta && !shift {
            let directMap: [String: Int] = ["Digit1": 1, "Digit2": 2, "Digit3": 3, "Digit4": 4]
            if let idx = directMap[code] {
                if isDown {
                    client?.switchDisplayByIndex(idx)
                }
                return
            }
        }

        // Ctrl+Option+Left/Right -> instant remote physical display switch
        if ctrl && alt && (code == "ArrowLeft" || code == "ArrowRight") {
            if isDown {
                client?.switchAdjacentDisplay(delta: code == "ArrowRight" ? 1 : -1)
            }
            return
        }

        // Ctrl+Arrow -> Remote macOS Spaces & Mission Control (never stolen by local macOS!)
        if ctrl && !meta && !alt && !shift && (code == "ArrowLeft" || code == "ArrowRight" || code == "ArrowUp" || code == "ArrowDown") {
            if isDown {
                switch code {
                case "ArrowLeft": client?.switchSpaceLeft()
                case "ArrowRight": client?.switchSpaceRight()
                case "ArrowUp": client?.triggerMissionControl()
                case "ArrowDown": client?.triggerAppExpose()
                default: break
                }
            }
            return
        }

        // Before sending Cmd+V, synchronously ensure local NSPasteboard (including iPhone Universal Clipboard!) is pushed to remote Mac!
        if isDown && meta && code == "KeyV" {
            client?.syncLocalClipboardIfChanged(force: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
                self?.client?.sendInput([
                    "type": "key_down",
                    "code": "KeyV",
                    "key": "v",
                    "meta": true,
                    "ctrl": ctrl,
                    "alt": alt,
                    "shift": shift
                ])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) {
                    self?.client?.sendInput([
                        "type": "key_up",
                        "code": "KeyV",
                        "key": "v",
                        "meta": true,
                        "ctrl": ctrl,
                        "alt": alt,
                        "shift": shift
                    ])
                }
            }
            return
        }
        if !isDown && meta && code == "KeyV" {
            return
        }

        client?.sendInput([
            "type": isDown ? "key_down" : "key_up",
            "code": code,
            "key": event.charactersIgnoringModifiers ?? "",
            "meta": meta,
            "ctrl": ctrl,
            "alt": alt,
            "shift": shift
        ])
    }

    private func handleModifierFlagsChanged(_ event: NSEvent) {
        let current = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let changed = current.symmetricDifference(lastModifierFlags)
        lastModifierFlags = current

        let map: [(NSEvent.ModifierFlags, String, String)] = [
            (.command, "MetaLeft", "Meta"),
            (.shift, "ShiftLeft", "Shift"),
            (.option, "AltLeft", "Alt"),
            (.control, "ControlLeft", "Control"),
            (.capsLock, "CapsLock", "CapsLock")
        ]
        for (flag, code, key) in map where changed.contains(flag) {
            let isDown = current.contains(flag)
            client?.sendInput([
                "type": isDown ? "key_down" : "key_up",
                "code": code,
                "key": key,
                "meta": current.contains(.command),
                "ctrl": current.contains(.control),
                "alt": current.contains(.option),
                "shift": current.contains(.shift)
            ])
        }
    }

    // MARK: - Drag & Drop File Transfer

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        for url in urls {
            client?.sendFileToRemote(url: url)
        }
        return true
    }

    // Complete macOS Virtual KeyCode -> W3C DOM KeyboardEvent.code map
    private static func domCode(for keyCode: UInt16) -> String? {
        switch keyCode {
        case 0: return "KeyA"
        case 1: return "KeyS"
        case 2: return "KeyD"
        case 3: return "KeyF"
        case 4: return "KeyH"
        case 5: return "KeyG"
        case 6: return "KeyZ"
        case 7: return "KeyX"
        case 8: return "KeyC"
        case 9: return "KeyV"
        case 11: return "KeyB"
        case 12: return "KeyQ"
        case 13: return "KeyW"
        case 14: return "KeyE"
        case 15: return "KeyR"
        case 16: return "KeyY"
        case 17: return "KeyT"
        case 18: return "Digit1"
        case 19: return "Digit2"
        case 20: return "Digit3"
        case 21: return "Digit4"
        case 22: return "Digit6"
        case 23: return "Digit5"
        case 24: return "Equal"
        case 25: return "Digit9"
        case 26: return "Digit7"
        case 27: return "Minus"
        case 28: return "Digit8"
        case 29: return "Digit0"
        case 30: return "BracketRight"
        case 31: return "KeyO"
        case 32: return "KeyU"
        case 33: return "BracketLeft"
        case 34: return "KeyI"
        case 35: return "KeyP"
        case 36: return "Enter"
        case 37: return "KeyL"
        case 38: return "KeyJ"
        case 39: return "Quote"
        case 40: return "KeyK"
        case 41: return "Semicolon"
        case 42: return "Backslash"
        case 43: return "Comma"
        case 44: return "Slash"
        case 45: return "KeyN"
        case 46: return "KeyM"
        case 47: return "Period"
        case 48: return "Tab"
        case 49: return "Space"
        case 50: return "Backquote"
        case 51: return "Backspace"
        case 53: return "Escape"
        case 54: return "MetaRight"
        case 55: return "MetaLeft"
        case 56: return "ShiftLeft"
        case 57: return "CapsLock"
        case 58: return "AltLeft"
        case 59: return "ControlLeft"
        case 60: return "ShiftRight"
        case 61: return "AltRight"
        case 62: return "ControlRight"
        case 76: return "NumpadEnter"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 109: return "F10"
        case 111: return "F12"
        case 115: return "Home"
        case 116: return "PageUp"
        case 117: return "Delete"
        case 118: return "F4"
        case 119: return "End"
        case 120: return "F2"
        case 121: return "PageDown"
        case 122: return "F1"
        case 123: return "ArrowLeft"
        case 124: return "ArrowRight"
        case 125: return "ArrowDown"
        case 126: return "ArrowUp"
        default: return nil
        }
    }
}
