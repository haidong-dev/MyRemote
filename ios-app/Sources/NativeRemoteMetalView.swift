import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebRTC
import Photos
import CoreImage
import Metal
import simd

/// Event-driven zero-copy Metal NV12 renderer with exact BT.709/BT.601 + Full/Video-Range color decoding,
/// native 3x drawable resolution, and Contrast-Adaptive Sharpening (CAS) for razor-sharp Mac Retina text.
/// Replaces WebRTC's built-in RTCMTLVideoView (which hardcodes BT.601, locks drawableSize, and idles at 60Hz).
final class SharpMetalVideoView: UIView, RTCVideoRenderer {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    private struct RenderUniforms {
        var scale: SIMD2<Float>
        var texSize: SIMD2<Float>
        var dstSize: SIMD2<Float>
        var isBT709: Float
        var isFullRange: Float
    }

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    private let lock = NSLock()
    private let renderQueue = DispatchQueue(label: "myremote.metal.render", qos: .userInteractive)
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestFrameSize: CGSize = .zero
    private var lastReportedW: Int32 = 0
    private var lastReportedH: Int32 = 0
    private var drawScheduled: Bool = false
    private var cachedDrawableSize: CGSize = .zero
    private var pendingCapture: ((UIImage?) -> Void)?
    private var hasPendingCapture: Bool = false
    private var isPaused: Bool = false

    var onFrameSize: ((CGSize) -> Void)?
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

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

    inline float3 sampleRgb(texture2d<float> texY, texture2d<float> texUV, sampler s, float2 tc, constant Uniforms &u) {
        float y = texY.sample(s, tc).r;
        float2 uv = texUV.sample(s, tc).rg;
        return yuvToRgb(y, uv, u.isBT709, u.isFullRange);
    }

    fragment float4 videoFragment(VertexOut in [[stage_in]],
                                  texture2d<float> texY [[texture(0)]],
                                  texture2d<float> texUV [[texture(1)]],
                                  constant Uniforms &u [[buffer(0)]]) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float2 tc = in.texCoord;
        float2 invTex = 1.0 / max(u.texSize, float2(1.0));
        float2 ratio = u.texSize / max(u.dstSize, float2(1.0));
        float scaleDown = max(ratio.x, ratio.y);

        // When downscaling Retina 2940px -> 1290px, perform rotated 4-tap supersampling to preserve thin CJK strokes
        float3 c;
        if (scaleDown > 1.25) {
            float2 d = min(ratio * 0.26, float2(0.85)) * invTex;
            float3 s0 = sampleRgb(texY, texUV, s, tc + float2(-d.x, -d.y * 0.5), u);
            float3 s1 = sampleRgb(texY, texUV, s, tc + float2( d.x,  d.y * 0.5), u);
            float3 s2 = sampleRgb(texY, texUV, s, tc + float2( d.x * 0.5, -d.y), u);
            float3 s3 = sampleRgb(texY, texUV, s, tc + float2(-d.x * 0.5,  d.y), u);
            c = (s0 + s1 + s2 + s3) * 0.25;
        } else {
            c = sampleRgb(texY, texUV, s, tc, u);
        }

        // Lightweight Contrast-Adaptive Sharpening (CAS) tuned for crisp text with zero haloing
        float2 stepUV = (scaleDown > 1.25 ? min(ratio * 0.55, float2(1.4)) : float2(1.0)) * invTex;
        float3 n = sampleRgb(texY, texUV, s, tc + float2(0.0, -stepUV.y), u);
        float3 b = sampleRgb(texY, texUV, s, tc + float2(0.0,  stepUV.y), u);
        float3 l = sampleRgb(texY, texUV, s, tc + float2(-stepUV.x, 0.0), u);
        float3 r = sampleRgb(texY, texUV, s, tc + float2( stepUV.x, 0.0), u);

        float3 mn = min(c, min(min(n, b), min(l, r)));
        float3 mx = max(c, max(max(n, b), max(l, r)));
        float3 amp = sqrt(clamp(min(mn, 1.0 - mx) / max(mx, float3(1e-4)), 0.0, 1.0));
        float strength = scaleDown > 1.25 ? 0.34 : 0.14;
        float3 w = -amp * (strength * 0.25);
        float3 sharp = ((n + b + l + r) * w + c) / max(1.0 + 4.0 * w, float3(0.25));
        return float4(clamp(sharp, 0.0, 1.0), 1.0);
    }
    """

    override init(frame: CGRect) {
        self.device = MTLCreateSystemDefaultDevice()
        self.commandQueue = self.device?.makeCommandQueue()
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        contentScaleFactor = UIScreen.main.scale

        if let dev = device {
            metalLayer.device = dev
            metalLayer.pixelFormat = .bgra8Unorm
            metalLayer.framebufferOnly = true
            metalLayer.presentsWithTransaction = false
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
            buildPipeline(device: dev)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildPipeline(device: MTLDevice) {
        do {
            let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "videoVertex")
            desc.fragmentFunction = lib.makeFunction(name: "videoFragment")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipelineState = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("[SharpMetalVideoView] Metal pipeline build failed: %@", error.localizedDescription)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        if contentScaleFactor != scale {
            contentScaleFactor = scale
        }
        metalLayer.contentsScale = scale
        let targetW = min(4096, max(1, (bounds.width * scale).rounded()))
        let targetH = min(4096, max(1, (bounds.height * scale).rounded()))
        let newSize = CGSize(width: targetW, height: targetH)
        if abs(metalLayer.drawableSize.width - newSize.width) > 0.5 || abs(metalLayer.drawableSize.height - newSize.height) > 0.5 {
            metalLayer.drawableSize = newSize
        }
        lock.lock()
        cachedDrawableSize = newSize
        let hasFrame = latestPixelBuffer != nil
        lock.unlock()
        if hasFrame {
            scheduleDraw()
        }
    }

    func setSize(_ size: CGSize) {}

    func resetState(clearFrame: Bool = false) {
        lock.lock()
        lastReportedW = 0
        lastReportedH = 0
        isPaused = clearFrame
        if clearFrame {
            latestPixelBuffer = nil
            latestFrameSize = .zero
        }
        lock.unlock()
        if clearFrame, let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    func setPaused(_ paused: Bool) {
        lock.lock()
        isPaused = paused
        let hasFrame = latestPixelBuffer != nil
        lock.unlock()
        if !paused && hasFrame {
            scheduleDraw()
        }
    }

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, let cvBuf = frame.buffer as? RTCCVPixelBuffer else { return }
        let pb = cvBuf.pixelBuffer
        let fw = frame.width
        let fh = frame.height

        var notifySize: CGSize?
        var captureCallback: ((UIImage?) -> Void)?

        lock.lock()
        let paused = isPaused
        latestPixelBuffer = pb
        latestFrameSize = CGSize(width: CGFloat(fw), height: CGFloat(fh))
        if fw > 0, fh > 0, (fw != lastReportedW || fh != lastReportedH) {
            lastReportedW = fw
            lastReportedH = fh
            notifySize = latestFrameSize
        }
        if hasPendingCapture {
            captureCallback = pendingCapture
            pendingCapture = nil
            hasPendingCapture = false
        }
        lock.unlock()

        if let sz = notifySize, let cb = onFrameSize {
            DispatchQueue.main.async { cb(sz) }
        }
        if let cap = captureCallback {
            DispatchQueue.global(qos: .userInitiated).async {
                let img = Self.image(from: pb)
                DispatchQueue.main.async { cap(img) }
            }
        }
        if !paused {
            scheduleDraw()
        }
    }

    func captureNextFrame(timeout: TimeInterval = 0.45, completion: @escaping (UIImage?) -> Void) {
        lock.lock()
        if let existing = latestPixelBuffer {
            lock.unlock()
            DispatchQueue.global(qos: .userInitiated).async {
                let img = Self.image(from: existing)
                DispatchQueue.main.async { completion(img) }
            }
            return
        }
        pendingCapture = completion
        hasPendingCapture = true
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let cb = self.pendingCapture
            self.pendingCapture = nil
            self.hasPendingCapture = false
            self.lock.unlock()
            cb?(nil)
        }
    }

    private func scheduleDraw() {
        lock.lock()
        if drawScheduled || isPaused {
            lock.unlock()
            return
        }
        drawScheduled = true
        lock.unlock()

        renderQueue.async { [weak self] in
            self?.drawLatestFrame()
        }
    }

    private func drawLatestFrame() {
        lock.lock()
        drawScheduled = false
        let paused = isPaused
        let pb = latestPixelBuffer
        let dstSize = cachedDrawableSize
        lock.unlock()

        guard !paused,
              let pixelBuffer = pb,
              dstSize.width >= 1, dstSize.height >= 1,
              let queue = commandQueue,
              let pipeline = pipelineState,
              let cache = textureCache else { return }

        autoreleasepool {
            guard let drawable = metalLayer.nextDrawable() else { return }
            let texW = CVPixelBufferGetWidth(pixelBuffer)
            let texH = CVPixelBufferGetHeight(pixelBuffer)
            let uvW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            guard texW > 0, texH > 0, uvW > 0, uvH > 0 else { return }

            var cvTexY: CVMetalTexture?
            var cvTexUV: CVMetalTexture?
            let rY = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, texW, texH, 0, &cvTexY)
            let rUV = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, uvW, uvH, 1, &cvTexUV)
            guard rY == kCVReturnSuccess, rUV == kCVReturnSuccess,
                  let cY = cvTexY, let cUV = cvTexUV,
                  let mtlTexY = CVMetalTextureGetTexture(cY),
                  let mtlTexUV = CVMetalTextureGetTexture(cUV) else { return }

            let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
            let isFullRange: Float = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) ? 1.0 : 0.0
            var isBT709: Float = 1.0
            if let att = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) {
                let s = String(describing: att)
                if s.contains("601") {
                    isBT709 = 0.0
                }
            }

            let srcAspect = Float(texW) / Float(texH)
            let dstAspect = Float(dstSize.width) / Float(dstSize.height)
            let scaleX: Float = dstAspect > srcAspect ? (srcAspect / dstAspect) : 1.0
            let scaleY: Float = dstAspect > srcAspect ? 1.0 : (dstAspect / srcAspect)

            var uniforms = RenderUniforms(
                scale: SIMD2<Float>(scaleX, scaleY),
                texSize: SIMD2<Float>(Float(texW), Float(texH)),
                dstSize: SIMD2<Float>(Float(dstSize.width) * scaleX, Float(dstSize.height) * scaleY),
                isBT709: isBT709,
                isFullRange: isFullRange
            )

            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = drawable.texture
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].storeAction = .store
            rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)

            guard let cmdBuf = queue.makeCommandBuffer(),
                  let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else { return }
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<RenderUniforms>.stride, index: 0)
            enc.setFragmentTexture(mtlTexY, index: 0)
            enc.setFragmentTexture(mtlTexUV, index: 1)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
            cmdBuf.present(drawable)
            cmdBuf.commit()
        }
    }

    private static func image(from pixelBuffer: CVPixelBuffer) -> UIImage? {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cg = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Breaks CADisplayLink strong retain cycle on NativeRemoteMetalContainerView
private final class WeakDisplayLinkProxy: NSObject {
    weak var target: NativeRemoteMetalContainerView?
    init(target: NativeRemoteMetalContainerView) {
        self.target = target
    }
    @objc func tick() {
        target?.stepInertia()
    }
}

/// 120Hz Event-Driven Hardware Metal Video Renderer + Native UIKit Touch / Inertia Scroll / Pinch-Zoom Canvas.
/// Zero WKWebView, zero JS bridge — touches go directly into WebRTC DataChannel!
struct NativeRemoteMetalCanvas: UIViewRepresentable {
    @ObservedObject var client: NativeRemoteClient
    var onRequestKeyboard: () -> Void
    var onEdgeSwipeBack: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(client: client, onRequestKeyboard: onRequestKeyboard, onEdgeSwipeBack: onEdgeSwipeBack)
    }

    func makeUIView(context: Context) -> NativeRemoteMetalContainerView {
        let view = NativeRemoteMetalContainerView()
        view.coordinator = context.coordinator
        context.coordinator.containerView = view
        return view
    }

    func updateUIView(_ uiView: NativeRemoteMetalContainerView, context: Context) {
        context.coordinator.client = client
        context.coordinator.onEdgeSwipeBack = onEdgeSwipeBack
        uiView.attachTrack(client.isBackgroundRenderingPaused ? nil : client.remoteVideoTrack)
        uiView.syncModeAndDevice(portrait: client.isPortraitMode, deviceID: client.activeDevice?.id)
        uiView.syncRequestedZoom(client.requestedZoomScale)
        uiView.syncSnapshotToken(client.snapshotRequestedToken)
    }

    final class Coordinator: NSObject {
        var client: NativeRemoteClient
        let onRequestKeyboard: () -> Void
        var onEdgeSwipeBack: (() -> Void)?
        weak var containerView: NativeRemoteMetalContainerView?

        init(client: NativeRemoteClient, onRequestKeyboard: @escaping () -> Void, onEdgeSwipeBack: (() -> Void)? = nil) {
            self.client = client
            self.onRequestKeyboard = onRequestKeyboard
            self.onEdgeSwipeBack = onEdgeSwipeBack
        }
    }
}

final class NativeRemoteMetalContainerView: UIView, UIGestureRecognizerDelegate {
    weak var coordinator: NativeRemoteMetalCanvas.Coordinator?

    let metalView: SharpMetalVideoView = {
        let v = SharpMetalVideoView(frame: .zero)
        v.backgroundColor = .black
        return v
    }()

    var videoSize: CGSize = CGSize(width: 560, height: 1144) {
        didSet {
            if videoSize != oldValue {
                applyTransform()
            }
        }
    }

    private weak var currentTrack: RTCVideoTrack?
    private weak var twoFingerPanGesture: UIPanGestureRecognizer?
    private var lastModeDeviceKey: String = ""
    private var zoomScale: CGFloat = 1.0
    private var settledDrawableScale: CGFloat = 1.0
    private var isPinching: Bool = false
    private var lastAppliedRequestedZoom: CGFloat = 1.0
    private var lastSnapshotToken: Int = 0
    private var panOffset: CGPoint = .zero
    private var lastEffectiveTopInset: CGFloat = 0
    private var lastAvailH: CGFloat = 1
    private var lastKbShift: CGFloat = 0
    private var keyboardScreenFrame: CGRect = .zero
    private var virtualCursor: CGPoint = CGPoint(x: 0.5, y: 0.5)
    private var twoFingerAccumX: CGFloat = 0
    private var twoFingerAccumY: CGFloat = 0
    private var lastTwoFingerFlushTime: CFTimeInterval = 0
    private var slicePanAccumX: CGFloat = 0
    private var lastSlicePanFlushTime: CFTimeInterval = 0
    private var lastLongPressMoveTime: CFTimeInterval = 0

    // 120Hz CADisplayLink smooth iOS inertia glide for scrolling inside Mac apps
    private var displayLink: CADisplayLink?
    private var inertiaVel: CGPoint = .zero
    private var lastPanPoint: CGPoint = .zero
    private var lastPanTime: CFTimeInterval = 0
    private var scrollAccumX: CGFloat = 0
    private var scrollAccumY: CGFloat = 0
    private var lastWheelFlushTime: CFTimeInterval = 0
    private var isLongPressDragging: Bool = false
    private var isLongPressActive: Bool = false
    private var longPressStartLoc: CGPoint = .zero
    private var longPressDidDrag: Bool = false

    // Subtle top pill for long-press right-click / drag-to-select feedback
    private let longPressHintPill: UILabel = {
        let lbl = UILabel()
        lbl.text = "松手弹出右键 · 拖动选字复制"
        lbl.font = .systemFont(ofSize: 12, weight: .semibold)
        lbl.textColor = .white
        lbl.textAlignment = .center
        lbl.backgroundColor = UIColor(red: 37/255, green: 99/255, blue: 235/255, alpha: 0.92)
        lbl.layer.cornerRadius = 15
        lbl.layer.masksToBounds = true
        lbl.layer.borderColor = UIColor.white.withAlphaComponent(0.3).cgColor
        lbl.layer.borderWidth = 0.8
        lbl.alpha = 0
        lbl.isUserInteractionEnabled = false
        return lbl
    }()

    // Left-edge swipe-right back pill indicator
    private let edgeBackPill: UILabel = {
        let lbl = UILabel()
        lbl.text = "‹ 返回"
        lbl.font = .systemFont(ofSize: 13, weight: .bold)
        lbl.textColor = .white
        lbl.textAlignment = .center
        lbl.backgroundColor = UIColor(red: 15/255, green: 23/255, blue: 42/255, alpha: 0.88)
        lbl.layer.cornerRadius = 18
        lbl.layer.masksToBounds = true
        lbl.layer.borderColor = UIColor.white.withAlphaComponent(0.32).cgColor
        lbl.layer.borderWidth = 1
        lbl.alpha = 0
        lbl.isUserInteractionEnabled = false
        return lbl
    }()
    private var edgeBackArmed: Bool = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        addSubview(metalView)
        addSubview(edgeBackPill)
        addSubview(longPressHintPill)
        metalView.onFrameSize = { [weak self] size in
            guard let self else { return }
            self.videoSize = size
            if self.coordinator?.client.videoSize != size {
                self.coordinator?.client.videoSize = size
            }
        }
        setupGestures()
        NotificationCenter.default.addObserver(self, selector: #selector(onKeyboardWillChange(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(onKeyboardWillChange(_:)), name: UIResponder.keyboardDidShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(onKeyboardWillHide(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopInertia()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func onKeyboardWillChange(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let dur = max(0.22, (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25)
        let curveRaw = (note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
        let opts = UIView.AnimationOptions(rawValue: (curveRaw << 16) | UIView.AnimationOptions.beginFromCurrentState.rawValue)
        keyboardScreenFrame = frame
        UIView.animate(withDuration: dur, delay: 0, options: opts) {
            self.applyTransform()
        }
    }

    @objc private func onKeyboardWillHide(_ note: Notification) {
        let dur = max(0.22, (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25)
        let curveRaw = (note.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt) ?? 7
        let opts = UIView.AnimationOptions(rawValue: (curveRaw << 16) | UIView.AnimationOptions.beginFromCurrentState.rawValue)
        keyboardScreenFrame = .zero
        UIView.animate(withDuration: dur, delay: 0, options: opts) {
            self.applyTransform()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyTransform()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopInertia()
            attachTrack(nil)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, let client = coordinator?.client {
            attachTrack(client.isBackgroundRenderingPaused ? nil : client.remoteVideoTrack)
        }
        applyTransform()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        applyTransform()
    }

    func attachTrack(_ track: RTCVideoTrack?) {
        if currentTrack === track { return }
        if let old = currentTrack {
            old.remove(metalView)
        }
        currentTrack = track
        metalView.resetState(clearFrame: track == nil)
        if let newTrack = track {
            metalView.setPaused(false)
            newTrack.add(metalView)
        }
    }

    func syncModeAndDevice(portrait: Bool, deviceID: String?) {
        let key = "\(portrait)-\(deviceID ?? "")"
        if !lastModeDeviceKey.isEmpty && lastModeDeviceKey != key {
            stopInertia()
            if zoomScale > 1.02 || panOffset != .zero {
                zoomScale = 1.0
                settledDrawableScale = 1.0
                panOffset = .zero
                lastAppliedRequestedZoom = 1.0
                applyTransform()
            }
        }
        lastModeDeviceKey = key
    }

    func syncRequestedZoom(_ target: CGFloat) {
        guard abs(target - lastAppliedRequestedZoom) > 0.01 else { return }
        lastAppliedRequestedZoom = target
        zoomScale = max(1.0, min(4.0, target))
        if zoomScale <= 1.02 { panOffset = .zero }
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            self.applyTransform()
        }
    }

    func syncSnapshotToken(_ token: Int) {
        guard token != lastSnapshotToken else { return }
        lastSnapshotToken = token
        guard token > 0 else { return }
        // Request a fresh crisp frame from Mac so even a completely idle screen delivers a full-res CVPixelBuffer within ~30ms
        Task { @MainActor [weak self] in
            self?.coordinator?.client.sendInput(["type": "keyframe"])
        }
        metalView.captureNextFrame { [weak self] rawImage in
            guard let self else { return }
            let finalImage: UIImage?
            if let rawImage {
                finalImage = rawImage
            } else if self.metalView.bounds.width > 0, self.metalView.bounds.height > 0 {
                let renderer = UIGraphicsImageRenderer(bounds: self.metalView.bounds)
                finalImage = renderer.image { _ in
                    self.metalView.drawHierarchy(in: self.metalView.bounds, afterScreenUpdates: false)
                }
            } else {
                finalImage = nil
            }
            guard let imageToSave = finalImage else {
                Task { @MainActor [weak self] in
                    self?.coordinator?.client.showToast("当前暂无可截取画面")
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: imageToSave)
            }) { [weak self] success, err in
                Task { @MainActor [weak self] in
                    if success {
                        HapticManager.trigger("success")
                        self?.coordinator?.client.showToast("已保存远程原画截图到相册")
                    } else {
                        HapticManager.trigger("warning")
                        self?.coordinator?.client.showToast("截图保存失败，请检查相册权限：\(err?.localizedDescription ?? "")")
                    }
                }
            }
        }
    }

    func resetZoom() {
        zoomScale = 1.0
        panOffset = .zero
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            self.applyTransform()
        }
    }

    private func applyTransform() {
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        // Strictly respect the physical window's top AND horizontal safe areas (Dynamic Island in both Portrait & Landscape)
        let effectiveTopInset: CGFloat
        let effectiveLeftInset: CGFloat
        let effectiveRightInset: CGFloat
        if let win = window {
            let topInWindow = convert(CGPoint.zero, to: win).y
            effectiveTopInset = max(safeAreaInsets.top, max(0, win.safeAreaInsets.top - topInWindow))
            effectiveLeftInset = max(safeAreaInsets.left, win.safeAreaInsets.left)
            effectiveRightInset = max(safeAreaInsets.right, win.safeAreaInsets.right)
        } else {
            effectiveTopInset = safeAreaInsets.top
            effectiveLeftInset = safeAreaInsets.left
            effectiveRightInset = safeAreaInsets.right
        }
        let availW = max(1, w - effectiveLeftInset - effectiveRightInset)
        let availH = max(1, h - effectiveTopInset)

        let vw = max(1, videoSize.width)
        let vh = max(1, videoSize.height)
        let renderW: CGFloat
        let renderH: CGFloat
        if availW / availH > vw / vh {
            renderH = availH
            renderW = availH * vw / vh
        } else {
            renderW = availW
            renderH = availW * vh / vw
        }

        if zoomScale <= 1.02 {
            zoomScale = 1.0
            panOffset = .zero
        } else {
            // Clamp pan against actual video render bounds so zoomed landscape views never drag into empty black margins!
            let maxX = max(0, (renderW * zoomScale - availW) / 2)
            let maxY = max(0, (renderH * zoomScale - availH) / 2)
            panOffset.x = max(-maxX, min(maxX, panOffset.x))
            panOffset.y = max(-maxY, min(maxY, panOffset.y))
        }
        // While actively pinching, animate via pure GPU transform (120Hz zero drawable realloc);
        // once settled, expand Metal drawable bounds up to 2.0x so zoomed 2940px text samples the native video texture 1:1!
        if !isPinching {
            settledDrawableScale = min(2.0, max(1.0, zoomScale))
        }
        let drawableScale = settledDrawableScale
        let residualScale = zoomScale / max(1.0, drawableScale)
        metalView.bounds = CGRect(x: 0, y: 0, width: availW * drawableScale, height: availH * drawableScale)
        let bottomLetterbox = max(0, (availH - renderH) / 2)
        let liveKbOverlap: CGFloat
        if keyboardScreenFrame.height > 40, window != nil {
            let localKb = convert(keyboardScreenFrame, from: nil)
            liveKbOverlap = max(0, bounds.height - localKb.minY)
        } else {
            liveKbOverlap = 0
        }
        let kbShift: CGFloat = liveKbOverlap > 40 ? max(0, liveKbOverlap - bottomLetterbox + 12) : 0
        lastEffectiveTopInset = effectiveTopInset
        lastAvailH = availH
        lastKbShift = kbShift
        let centerX = effectiveLeftInset + availW / 2 + panOffset.x
        metalView.center = CGPoint(x: centerX, y: effectiveTopInset + availH / 2 + panOffset.y - kbShift)
        metalView.transform = abs(residualScale - 1.0) < 0.001 ? .identity : CGAffineTransform(scaleX: residualScale, y: residualScale)
    }

    /// Maps a touch point in self's coordinate space to exact [0, 1] normalized Mac screen coordinates.
    private func normalizedPoint(for location: CGPoint) -> (Double, Double) {
        let local = convert(location, to: metalView)
        let vw = max(1, videoSize.width)
        let vh = max(1, videoSize.height)
        let bw = max(1, metalView.bounds.width)
        let bh = max(1, metalView.bounds.height)

        let videoAspect = vw / vh
        let viewAspect = bw / bh

        let renderW: CGFloat
        let renderH: CGFloat
        let offsetX: CGFloat
        let offsetY: CGFloat

        if viewAspect > videoAspect {
            renderH = bh
            renderW = bh * videoAspect
            offsetX = (bw - renderW) / 2
            offsetY = 0
        } else {
            renderW = bw
            renderH = bw / videoAspect
            offsetX = 0
            offsetY = (bh - renderH) / 2
        }

        let nx = max(0, min(1, Double((local.x - offsetX) / renderW)))
        let ny = max(0, min(1, Double((local.y - offsetY) / renderH)))
        return (nx, ny)
    }

    // MARK: - Native UIKit Gestures

    private func setupGestures() {
        // Single-tap fires with zero delay: tapping twice naturally delivers exactly 2 clicks (never 3!)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.numberOfTouchesRequired = 1

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleRightClickTap(_:)))
        twoFingerTap.numberOfTapsRequired = 1
        twoFingerTap.numberOfTouchesRequired = 2

        let threeFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleResetZoomTap(_:)))
        threeFingerTap.numberOfTapsRequired = 1
        threeFingerTap.numberOfTouchesRequired = 3

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.38
        longPress.delegate = self

        let edgeBack = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgeSwipeBack(_:)))
        edgeBack.edges = .left
        edgeBack.delegate = self

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        pan.require(toFail: edgeBack)

        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.delegate = self
        self.twoFingerPanGesture = twoFingerPan

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self

        addGestureRecognizer(edgeBack)
        addGestureRecognizer(singleTap)
        addGestureRecognizer(twoFingerTap)
        addGestureRecognizer(threeFingerTap)
        addGestureRecognizer(longPress)
        addGestureRecognizer(pan)
        addGestureRecognizer(twoFingerPan)
        addGestureRecognizer(pinch)
    }

    @objc private func handleEdgeSwipeBack(_ gr: UIScreenEdgePanGestureRecognizer) {
        let tx = max(0, gr.translation(in: self).x)
        let vx = gr.velocity(in: self).x
        let y = min(max(gr.location(in: self).y, 84), bounds.height - 84)
        let threshold: CGFloat = 72

        switch gr.state {
        case .began:
            stopInertia()
            edgeBackArmed = false
            bringSubviewToFront(edgeBackPill)
            edgeBackPill.text = "‹ 右滑返回"
            edgeBackPill.frame = CGRect(x: -96, y: y - 18, width: 96, height: 36)
            edgeBackPill.alpha = 0
        case .changed:
            let progress = min(1, tx / threshold)
            let pillX = min(18, -76 + tx * 0.85)
            edgeBackPill.frame = CGRect(x: pillX, y: y - 18, width: 98, height: 36)
            edgeBackPill.alpha = min(1, progress * 1.15)
            let armed = tx >= threshold
            if armed != edgeBackArmed {
                edgeBackArmed = armed
                edgeBackPill.text = armed ? "‹ 松手返回" : "‹ 右滑返回"
                edgeBackPill.backgroundColor = armed
                    ? UIColor(red: 37/255, green: 99/255, blue: 235/255, alpha: 0.94)
                    : UIColor(red: 15/255, green: 23/255, blue: 42/255, alpha: 0.88)
                if armed {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            }
        case .ended:
            let shouldTrigger = tx >= threshold || vx >= 520
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut]) {
                self.edgeBackPill.alpha = 0
                self.edgeBackPill.frame.origin.x = -96
            }
            edgeBackArmed = false
            if shouldTrigger {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                coordinator?.onEdgeSwipeBack?()
            }
        case .cancelled, .failed:
            edgeBackArmed = false
            UIView.animate(withDuration: 0.16) {
                self.edgeBackPill.alpha = 0
                self.edgeBackPill.frame.origin.x = -96
            }
        default:
            break
        }
    }

    private func showTapRipple(at point: CGPoint, isRightClick: Bool = false) {
        let radius: CGFloat = 14
        let layer = CAShapeLayer()
        layer.path = UIBezierPath(ovalIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)).cgPath
        layer.position = point
        layer.fillColor = UIColor.clear.cgColor
        layer.strokeColor = (isRightClick
            ? UIColor(red: 245/255, green: 158/255, blue: 11/255, alpha: 0.95)
            : UIColor(red: 56/255, green: 189/255, blue: 248/255, alpha: 0.95)).cgColor
        layer.lineWidth = 2.0
        self.layer.addSublayer(layer)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.35
        scaleAnim.toValue = 1.65

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.95
        opacityAnim.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scaleAnim, opacityAnim]
        group.duration = 0.24
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards

        CATransaction.begin()
        CATransaction.setCompletionBlock { layer.removeFromSuperlayer() }
        layer.add(group, forKey: "ripple")
        CATransaction.commit()
    }

    @objc private func handleResetZoomTap(_ g: UITapGestureRecognizer) {
        HapticManager.trigger("light")
        resetZoom()
        Task { @MainActor [weak self] in
            guard let client = self?.coordinator?.client else { return }
            client.requestedZoomScale = 1.0
            if client.isPortraitMode {
                client.sendSliceReset()
                client.showToast("已复位竖屏视图位置")
            }
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let tfPan = twoFingerPanGesture else { return false }
        return (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer === tfPan)
            || (gestureRecognizer === tfPan && otherGestureRecognizer is UIPinchGestureRecognizer)
    }

    @objc private func handleSingleTap(_ g: UITapGestureRecognizer) {
        stopInertia()
        HapticManager.trigger("light")
        let loc = g.location(in: self)
        showTapRipple(at: loc, isRightClick: false)
        let (x, y) = normalizedPoint(for: loc)
        virtualCursor = CGPoint(x: x, y: y)
        Task { @MainActor [weak self] in
            self?.coordinator?.client.sendClick(button: 0, x: x, y: y)
        }
    }

    @objc private func handleRightClickTap(_ g: UITapGestureRecognizer) {
        stopInertia()
        HapticManager.trigger("medium")
        let loc = g.location(in: self)
        showTapRipple(at: loc, isRightClick: true)
        let (x, y) = normalizedPoint(for: loc)
        Task { @MainActor [weak self] in
            self?.coordinator?.client.sendClick(button: 2, x: x, y: y)
        }
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        let loc = g.location(in: self)
        let (x, y) = normalizedPoint(for: loc)
        switch g.state {
        case .began:
            stopInertia()
            isLongPressActive = true
            longPressStartLoc = loc
            longPressDidDrag = false
            isLongPressDragging = false
            HapticManager.trigger("medium")
            showTapRipple(at: loc, isRightClick: true)
            bringSubviewToFront(longPressHintPill)
            longPressHintPill.text = "松手右键菜单 · 拖动划选复制"
            let pillW: CGFloat = 200
            longPressHintPill.frame = CGRect(x: (bounds.width - pillW) / 2, y: safeAreaInsets.top + 48, width: pillW, height: 30)
            UIView.animate(withDuration: 0.16) { self.longPressHintPill.alpha = 1 }
            Task { @MainActor [weak self] in
                self?.coordinator?.client.suppressAutoKeyboardUntil = Date().addingTimeInterval(2.0)
            }
        case .changed:
            let dist = hypot(loc.x - longPressStartLoc.x, loc.y - longPressStartLoc.y)
            if !longPressDidDrag && dist >= 10 {
                longPressDidDrag = true
                isLongPressDragging = true
                lastLongPressMoveTime = CACurrentMediaTime()
                longPressHintPill.text = "✏️ 拖选文字中 · 松手自动复制"
                let (sx, sy) = normalizedPoint(for: longPressStartLoc)
                MainActor.assumeIsolated {
                    self.coordinator?.client.suppressAutoKeyboardUntil = Date().addingTimeInterval(2.0)
                    self.coordinator?.client.sendMouseDown(button: 0, x: sx, y: sy)
                    self.coordinator?.client.sendMouseMove(x: x, y: y)
                }
            } else if longPressDidDrag {
                let now = CACurrentMediaTime()
                if now - lastLongPressMoveTime >= 0.016 {
                    lastLongPressMoveTime = now
                    MainActor.assumeIsolated {
                        self.coordinator?.client.sendMouseMove(x: x, y: y)
                    }
                }
            }
        case .ended:
            UIView.animate(withDuration: 0.16) { self.longPressHintPill.alpha = 0 }
            let didDrag = longPressDidDrag
            isLongPressActive = false
            isLongPressDragging = false
            longPressDidDrag = false
            if didDrag {
                MainActor.assumeIsolated {
                    self.coordinator?.client.suppressAutoKeyboardUntil = Date().addingTimeInterval(1.6)
                    self.coordinator?.client.sendMouseMove(x: x, y: y)
                    self.coordinator?.client.sendMouseUp(button: 0, x: x, y: y)
                }
                Task { @MainActor [weak self] in
                    // Auto-copy selected text (Cmd+C) -> Mac clipboard watcher syncs to iPhone in 0.35s!
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    self?.coordinator?.client.sendKeyTap(code: "KeyC", key: "c", meta: true)
                }
            } else {
                // Stationary long-press -> native macOS Right-Click menu (with「复制」etc.)
                let (sx, sy) = normalizedPoint(for: longPressStartLoc)
                MainActor.assumeIsolated {
                    self.coordinator?.client.suppressAutoKeyboardUntil = Date().addingTimeInterval(1.6)
                    self.coordinator?.client.sendClick(button: 2, x: sx, y: sy)
                }
            }
        case .cancelled, .failed:
            UIView.animate(withDuration: 0.16) { self.longPressHintPill.alpha = 0 }
            if isLongPressDragging {
                MainActor.assumeIsolated {
                    self.coordinator?.client.sendMouseUp(button: 0, x: x, y: y)
                }
            }
            isLongPressActive = false
            isLongPressDragging = false
            longPressDidDrag = false
        default:
            break
        }
    }

    private var lastPinchCenter: CGPoint = .zero
    private var isSlicePanning: Bool = false
    private var pinchActivated: Bool = false

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        stopInertia()
        let center = g.location(in: self)
        let isPortraitAt1x = (coordinator?.client.isPortraitMode == true) && zoomScale <= 1.05
        if g.state == .began {
            isPinching = true
            lastPinchCenter = center
            pinchActivated = !isPortraitAt1x
        } else if g.state == .changed {
            // In Portrait mode at 1.0x, 2-finger horizontal slide pans the Mac screen slice (revealing off-screen content).
            // Never let minor finger spread during a 2-finger slide hijack the gesture into local zoom!
            if isSlicePanning {
                lastPinchCenter = center
                return
            }
            if !pinchActivated {
                if abs(g.scale - 1.0) > 0.22 {
                    pinchActivated = true
                    g.scale = 1.0
                    lastPinchCenter = center
                } else {
                    lastPinchCenter = center
                    return
                }
            }
            let oldScale = zoomScale
            let newScale = max(1.0, min(4.0, oldScale * g.scale))
            g.scale = 1.0
            let ratio = newScale / max(0.001, oldScale)
            // Anchor-point pinch math accounting for Dynamic Island top inset & keyboard shift so zooming NEVER jumps!
            let baseCenterY = lastEffectiveTopInset + lastAvailH / 2 - lastKbShift
            let mx = center.x - bounds.width / 2
            let my = center.y - baseCenterY
            panOffset.x = mx - (mx - panOffset.x) * ratio + (center.x - lastPinchCenter.x)
            panOffset.y = my - (my - panOffset.y) * ratio + (center.y - lastPinchCenter.y)
            zoomScale = newScale
            lastPinchCenter = center
            applyTransform()
        } else if g.state == .ended || g.state == .cancelled || g.state == .failed {
            isPinching = false
            pinchActivated = false
            applyTransform()
        }
    }

    @objc private func handleTwoFingerPan(_ g: UIPanGestureRecognizer) {
        if isLongPressActive || isLongPressDragging { return }
        stopInertia()

        // Zoomed-in (> 1.05x): 2-finger drag scrolls Mac content underneath with 16ms coalescing (no 120Hz flooding!)
        if zoomScale > 1.05 {
            let now = CACurrentMediaTime()
            if g.state == .began {
                twoFingerAccumX = 0
                twoFingerAccumY = 0
                lastTwoFingerFlushTime = now
                g.setTranslation(.zero, in: self)
            } else if g.state == .changed {
                let t = g.translation(in: self)
                g.setTranslation(.zero, in: self)
                twoFingerAccumX += t.x * 1.35
                twoFingerAccumY += t.y * 1.35
                if (now - lastTwoFingerFlushTime) >= 0.016 || abs(twoFingerAccumX) >= 12 || abs(twoFingerAccumY) >= 12 {
                    let sx = Int(twoFingerAccumX.rounded(.towardZero))
                    let sy = Int(twoFingerAccumY.rounded(.towardZero))
                    if sx != 0 || sy != 0 {
                        twoFingerAccumX -= CGFloat(sx)
                        twoFingerAccumY -= CGFloat(sy)
                        lastTwoFingerFlushTime = now
                        MainActor.assumeIsolated {
                            self.coordinator?.client.sendWheel(dx: sx, dy: sy)
                        }
                    }
                }
            } else if g.state == .ended || g.state == .cancelled || g.state == .failed {
                let sx = Int(round(twoFingerAccumX))
                let sy = Int(round(twoFingerAccumY))
                twoFingerAccumX = 0
                twoFingerAccumY = 0
                if sx != 0 || sy != 0 {
                    MainActor.assumeIsolated {
                        self.coordinator?.client.sendWheel(dx: sx, dy: sy)
                    }
                }
            }
            return
        }

        // Portrait slice mode at 1.0x: 2-finger horizontal drag shifts the Mac capture viewport across the full 1470pt Mac screen!
        guard coordinator?.client.isPortraitMode == true else { return }
        let nowSlice = CACurrentMediaTime()
        switch g.state {
        case .began:
            isSlicePanning = false
            slicePanAccumX = 0
            lastSlicePanFlushTime = nowSlice
            g.setTranslation(.zero, in: self)
        case .changed:
            if pinchActivated { return }
            let t = g.translation(in: self)
            if !isSlicePanning {
                if abs(t.x) >= 3.0 {
                    isSlicePanning = true
                } else {
                    return
                }
            }
            if abs(t.x) >= 0.5 {
                g.setTranslation(.zero, in: self)
                slicePanAccumX += -t.x * 1.35
                if (nowSlice - lastSlicePanFlushTime) >= 0.016 && abs(slicePanAccumX) >= 1.5 {
                    let dx = Double(slicePanAccumX)
                    slicePanAccumX = 0
                    lastSlicePanFlushTime = nowSlice
                    MainActor.assumeIsolated {
                        self.coordinator?.client.sendSlicePan(dx: dx)
                    }
                }
            }
        case .ended, .cancelled, .failed:
            if isSlicePanning && abs(slicePanAccumX) >= 1.0 {
                let dx = Double(slicePanAccumX)
                MainActor.assumeIsolated {
                    self.coordinator?.client.sendSlicePan(dx: dx)
                }
            }
            slicePanAccumX = 0
            isSlicePanning = false
        default:
            break
        }
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        if isLongPressActive || isLongPressDragging || isSlicePanning { return }
        let pt = g.location(in: self)
        let now = CACurrentMediaTime()

        // Zoomed-in (> 1.05x): 1-finger drag smoothly pans viewport across zoomed Mac screen
        if zoomScale > 1.05 {
            stopInertia()
            if g.state == .began {
                g.setTranslation(.zero, in: self)
            } else if g.state == .changed {
                let t = g.translation(in: self)
                panOffset.x += t.x
                panOffset.y += t.y
                g.setTranslation(.zero, in: self)
                applyTransform()
            }
            return
        }

        switch g.state {
        case .began:
            stopInertia()
            lastPanPoint = pt
            lastPanTime = now
            scrollAccumX = 0
            scrollAccumY = 0
            lastWheelFlushTime = now
            let (x, y) = normalizedPoint(for: pt)
            virtualCursor = CGPoint(x: x, y: y)
            MainActor.assumeIsolated {
                self.coordinator?.client.sendMouseMove(x: x, y: y)
            }
        case .changed:
            let dx = pt.x - lastPanPoint.x
            let dy = pt.y - lastPanPoint.y
            let dt = max(0.006, now - lastPanTime)
            lastPanPoint = pt
            lastPanTime = now

            // Adaptive 1:1 finger-glued Mac trackpad scroll gain (portrait slice vs landscape native desktop)
            let isPortrait = (coordinator?.client.isPortraitMode == true)
            let gain: CGFloat = isPortrait ? 2.35 : 1.55
            let stepX = dx * gain
            let stepY = dy * gain
            let frameScale = CGFloat(0.016 / dt)
            inertiaVel.x = inertiaVel.x * 0.42 + (stepX * frameScale) * 0.58
            inertiaVel.y = inertiaVel.y * 0.42 + (stepY * frameScale) * 0.58

            // Sub-pixel accumulation + 12ms coalescing eliminates 120Hz DataChannel flooding & fractional pixel loss!
            scrollAccumX += stepX
            scrollAccumY += stepY
            if (now - lastWheelFlushTime) >= 0.012 || abs(scrollAccumX) >= 8 || abs(scrollAccumY) >= 8 {
                let sx = Int(scrollAccumX.rounded(.towardZero))
                let sy = Int(scrollAccumY.rounded(.towardZero))
                if sx != 0 || sy != 0 {
                    scrollAccumX -= CGFloat(sx)
                    scrollAccumY -= CGFloat(sy)
                    lastWheelFlushTime = now
                    MainActor.assumeIsolated {
                        self.coordinator?.client.sendWheel(dx: sx, dy: sy)
                    }
                }
            }
        case .ended:
            // Flush any remaining accumulated pixels before starting smooth inertia glide
            let remX = Int(round(scrollAccumX))
            let remY = Int(round(scrollAccumY))
            scrollAccumX = 0
            scrollAccumY = 0
            if remX != 0 || remY != 0 {
                MainActor.assumeIsolated {
                    self.coordinator?.client.sendWheel(dx: remX, dy: remY)
                }
            }
            if (now - lastPanTime) < 0.09 && hypot(inertiaVel.x, inertiaVel.y) > 1.8 {
                // Cap peak flick velocity for controlled iOS-like glide
                inertiaVel.x = max(-95, min(95, inertiaVel.x))
                inertiaVel.y = max(-95, min(95, inertiaVel.y))
                startInertia()
            }
        case .cancelled, .failed:
            scrollAccumX = 0
            scrollAccumY = 0
            stopInertia()
        default:
            break
        }
    }

    private func startInertia() {
        stopInertia()
        let proxy = WeakDisplayLinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(WeakDisplayLinkProxy.tick))
        // Pin inertia ticks to steady 60Hz so 120Hz ProMotion doesn't decay twice as fast or flood WebRTC!
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopInertia() {
        displayLink?.invalidate()
        displayLink = nil
        inertiaVel = .zero
    }

    @objc fileprivate func stepInertia() {
        inertiaVel.x *= 0.945
        inertiaVel.y *= 0.945
        if abs(inertiaVel.x) < 0.7 && abs(inertiaVel.y) < 0.7 {
            stopInertia()
            return
        }
        let sx = Int(round(inertiaVel.x))
        let sy = Int(round(inertiaVel.y))
        if sx != 0 || sy != 0 {
            MainActor.assumeIsolated {
                self.coordinator?.client.sendWheel(dx: sx, dy: sy)
            }
        }
    }
}

// MARK: - Direct Native Keyboard Proxy (Zero-Duplicate LCP Diff for iOS Dictation & Pinyin)

final class DirectTextField: UITextField {
    var onBackspace: (() -> Void)?
    var onPasteText: ((String) -> Void)?
    var onPasteImage: ((Data) -> Void)?
    var onShiftEnter: (() -> Void)?
    var onDismissKeyboard: (() -> Void)?

    private lazy var sleekAccessoryBar: UIView = {
        let bar = UIView(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 38))
        bar.backgroundColor = UIColor(red: 15/255, green: 23/255, blue: 42/255, alpha: 0.98)

        let topBorder = UIView()
        topBorder.backgroundColor = UIColor(red: 51/255, green: 65/255, blue: 85/255, alpha: 1)
        topBorder.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(topBorder)

        // Apple iOS 16+ official UIPasteControl: 1-tap paste from WeChat/other apps with ZERO system permission popup!
        let pasteCfg = UIPasteControl.Configuration()
        pasteCfg.displayMode = .iconAndLabel
        pasteCfg.cornerStyle = .capsule
        pasteCfg.baseBackgroundColor = UIColor(red: 37/255, green: 99/255, blue: 235/255, alpha: 1)
        pasteCfg.baseForegroundColor = .white
        let pasteControl = UIPasteControl(configuration: pasteCfg)
        pasteControl.target = self
        pasteControl.translatesAutoresizingMaskIntoConstraints = false

        let makeQuickBtn: (String, Selector) -> UIButton = { title, sel in
            var cfg = UIButton.Configuration.filled()
            cfg.title = title
            cfg.baseBackgroundColor = UIColor(red: 30/255, green: 41/255, blue: 59/255, alpha: 1)
            cfg.baseForegroundColor = .white
            cfg.cornerStyle = .capsule
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .systemFont(ofSize: 12, weight: .semibold)
                return out
            }
            let b = UIButton(configuration: cfg)
            b.addTarget(self, action: sel, for: .touchUpInside)
            b.translatesAutoresizingMaskIntoConstraints = false
            return b
        }

        let shiftEnterBtn = makeQuickBtn("换行", #selector(handleShiftEnterTap))
        let dismissBtn = makeQuickBtn("收起", #selector(handleDismissTap))

        bar.addSubview(pasteControl)
        bar.addSubview(shiftEnterBtn)
        bar.addSubview(dismissBtn)

        NSLayoutConstraint.activate([
            topBorder.topAnchor.constraint(equalTo: bar.topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 0.7),

            pasteControl.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            pasteControl.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            pasteControl.heightAnchor.constraint(equalToConstant: 28),

            dismissBtn.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            dismissBtn.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            dismissBtn.heightAnchor.constraint(equalToConstant: 28),

            shiftEnterBtn.trailingAnchor.constraint(equalTo: dismissBtn.leadingAnchor, constant: -8),
            shiftEnterBtn.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            shiftEnterBtn.heightAnchor.constraint(equalToConstant: 28)
        ])
        return bar
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [
            UTType.plainText.identifier,
            UTType.utf8PlainText.identifier,
            UTType.image.identifier
        ])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override var inputAccessoryView: UIView? {
        get { nil }
        set {}
    }

    @objc private func handleShiftEnterTap() {
        onShiftEnter?()
    }

    @objc private func handleDismissTap() {
        onDismissKeyboard?()
    }

    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        itemProviders.contains { provider in
            provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
            || provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier)
            || provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
    }

    override func paste(itemProviders: [NSItemProvider]) {
        for provider in itemProviders {
            if provider.canLoadObject(ofClass: NSString.self) {
                provider.loadObject(ofClass: NSString.self) { [weak self] obj, _ in
                    guard let str = obj as? String, !str.isEmpty else { return }
                    DispatchQueue.main.async {
                        self?.onPasteText?(str)
                    }
                }
                return
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, _ in
                    guard let data, !data.isEmpty else { return }
                    DispatchQueue.main.async {
                        self?.onPasteImage?(data)
                    }
                }
                return
            }
        }
    }

    override func paste(_ sender: Any?) {
        if let str = UIPasteboard.general.string, !str.isEmpty {
            onPasteText?(str)
            return
        }
        if let img = UIPasteboard.general.image, let jpeg = img.jpegData(compressionQuality: 0.9) {
            onPasteImage?(jpeg)
            return
        }
        super.paste(sender)
    }

    override func deleteBackward() {
        let wasEmpty = (text ?? "").isEmpty
        super.deleteBackward()
        if wasEmpty {
            onBackspace?()
        }
    }
}

struct NativeRemoteKeyboardProxy: UIViewRepresentable {
    @ObservedObject var client: NativeRemoteClient
    @Binding var isFocused: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(client: client, isFocused: $isFocused)
    }

    func makeUIView(context: Context) -> DirectTextField {
        let tf = DirectTextField(frame: .zero)
        tf.autocorrectionType = .default
        tf.autocapitalizationType = .none
        tf.spellCheckingType = .no
        tf.returnKeyType = .send
        tf.backgroundColor = .clear
        tf.textColor = .clear
        tf.tintColor = .clear
        tf.alpha = 0.01
        tf.delegate = context.coordinator
        tf.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        let c = client
        tf.onBackspace = { [weak c] in
            Task { @MainActor in c?.sendBackspace() }
        }
        tf.onPasteText = { [weak c] text in
            Task { @MainActor in c?.pasteTextToMac(text) }
        }
        tf.onPasteImage = { [weak c] data in
            Task { @MainActor in c?.sendImageData(data) }
        }
        tf.onShiftEnter = { [weak c] in
            Task { @MainActor in c?.sendShiftEnter() }
        }
        tf.onDismissKeyboard = { [weak coord = context.coordinator] in
            DispatchQueue.main.async {
                coord?.isFocused = false
            }
        }
        return tf
    }

    func updateUIView(_ uiView: DirectTextField, context: Context) {
        context.coordinator.client = client
        if isFocused && !uiView.isFirstResponder {
            DispatchQueue.main.async { uiView.becomeFirstResponder() }
        } else if !isFocused && uiView.isFirstResponder {
            DispatchQueue.main.async { uiView.resignFirstResponder() }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var client: NativeRemoteClient
        @Binding var isFocused: Bool
        private var lastSent: String = ""
        private var sendChain: Task<Void, Never>? = nil

        init(client: NativeRemoteClient, isFocused: Binding<Bool>) {
            self.client = client
            _isFocused = isFocused
        }

        /// Strictly FIFO-serialized dispatch so rapid iOS voice dictation revisions NEVER interleave Backspace & Text!
        private func enqueueSend(_ work: @escaping @MainActor (NativeRemoteClient) async -> Void) {
            let prev = sendChain
            let c = client
            sendChain = Task { @MainActor in
                await prev?.value
                await work(c)
            }
        }

        private func syncDiff(with newText: String) {
            if newText == lastSent { return }
            let oldChars = Array(lastSent)
            let newChars = Array(newText)
            var prefixLen = 0
            while prefixLen < oldChars.count && prefixLen < newChars.count && oldChars[prefixLen] == newChars[prefixLen] {
                prefixLen += 1
            }
            let deleteCount = oldChars.count - prefixLen
            let insertText = prefixLen < newChars.count ? String(newChars[prefixLen...]) : ""
            lastSent = newText

            enqueueSend { c in
                if deleteCount > 0 && !insertText.isEmpty {
                    // Atomic backspace + text command executed in order on Mac (zero 25ms vs 32ms timing race!)
                    c.sendText(insertText, backspaces: deleteCount)
                } else if deleteCount > 0 {
                    c.sendText("", backspaces: deleteCount)
                } else if !insertText.isEmpty {
                    c.sendText(insertText)
                }
            }
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            lastSent = ""
            // Preserve any leading word already injected by iOS dictation instead of wiping it!
            let existing = textField.text ?? ""
            if !existing.isEmpty && textField.markedTextRange == nil {
                syncDiff(with: existing)
            } else if existing.isEmpty {
                textField.text = ""
            }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            let finalText = textField.text ?? ""
            if !finalText.isEmpty && finalText != lastSent {
                syncDiff(with: finalText)
            }
            lastSent = ""
            textField.text = ""
            if isFocused {
                DispatchQueue.main.async { self.isFocused = false }
            }
        }

        @objc func editingChanged(_ textField: UITextField) {
            if textField.markedTextRange != nil { return }
            syncDiff(with: textField.text ?? "")
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            syncDiff(with: textField.text ?? "")
            lastSent = ""
            textField.text = ""
            enqueueSend { c in
                try? await Task.sleep(nanoseconds: 35_000_000)
                c.sendEnter()
            }
            return false
        }
    }
}
