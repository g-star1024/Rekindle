import SwiftUI
import Metal
import QuartzCore
import CoreVideo
import IOSurface

/// W8 上屏容器（技术文档 §2.3）：CAMetalLayer + CVDisplayLink 60Hz。
/// 帧来自 RKFrameSource（CPU BGRA/RGBA），经 replaceRegion 上传对应格式的 MTLTexture 后全屏 quad 采样。
/// 说明：IOSurface 零拷贝仅在"生产者是 GPU/DMA"时收益；当前帧源本就是 CPU 内存，
/// replaceRegion 即最小拷贝路径，IOSurface 桥接留待 W11 guest agent DMA 生产者。
final class RKMetalInFlightLimiter {
    enum AcquireResult: Equatable {
        case acquired
        case busy
        case stalled
    }

    private let slots: DispatchSemaphore
    private let stallTimeout: CFAbsoluteTime
    private let now: () -> CFAbsoluteTime
    private let lock = NSLock()
    private var busySince: CFAbsoluteTime?
    private var stallReported = false

    init(maxInFlight: Int = 2, stallTimeout: CFAbsoluteTime = 2,
         now: @escaping () -> CFAbsoluteTime = { ProcessInfo.processInfo.systemUptime }) {
        precondition(maxInFlight > 0)
        slots = DispatchSemaphore(value: maxInFlight)
        self.stallTimeout = stallTimeout
        self.now = now
    }

    func acquire() -> AcquireResult {
        guard slots.wait(timeout: .now()) != .success else {
            lock.lock()
            busySince = nil
            stallReported = false
            lock.unlock()
            return .acquired
        }
        lock.lock()
        defer { lock.unlock() }
        let timestamp = now()
        if busySince == nil { busySince = timestamp }
        if timestamp - busySince! >= stallTimeout, !stallReported {
            stallReported = true
            return .stalled
        }
        return .busy
    }

    func complete() {
        lock.lock()
        busySince = nil
        stallReported = false
        lock.unlock()
        slots.signal()
    }
}

struct RKDisplayGeometry {
    /// 渲染与输入共用的等比缩放区域，坐标使用 AppKit 的左下原点。
    static func aspectFit(viewSize: CGSize, contentSize: CGSize) -> CGRect {
        guard viewSize.width > 0, viewSize.height > 0,
              contentSize.width > 0, contentSize.height > 0 else { return .zero }
        let scale = min(viewSize.width / contentSize.width, viewSize.height / contentSize.height)
        let width = contentSize.width * scale
        let height = contentSize.height * scale
        return CGRect(x: (viewSize.width - width) / 2,
                      y: (viewSize.height - height) / 2,
                      width: width, height: height)
    }

    /// 返回 guest 左上原点的百分比坐标；黑边区域不注入输入。
    static func guestPercent(point: CGPoint, viewSize: CGSize, contentSize: CGSize,
                             clamp: Bool) -> (x: Double, y: Double)? {
        let content = aspectFit(viewSize: viewSize, contentSize: contentSize)
        guard content.width > 0, content.height > 0 else { return nil }
        if !clamp, !content.contains(point) { return nil }
        let fx = min(max((point.x - content.minX) / content.width, 0), 1)
        let fy = min(max((content.maxY - point.y) / content.height, 0), 1)
        return (Double(fx * 100), Double(fy * 100))
    }
}

struct RKDisplayContainer: NSViewRepresentable {
    let source: RKFrameSource
    let input: RKInputSender
    let isPortrait: Bool
    let onFPS: @MainActor (Int) -> Void

    func makeNSView(context: Context) -> RKMetalView {
        RKMetalView(frameSource: source, input: input, isPortrait: isPortrait, onFPS: onFPS)
    }
    func updateNSView(_ nsView: RKMetalView, context: Context) {
        nsView.setPortrait(isPortrait)
    }
}

final class RKMetalView: NSView {
    private let frameSource: RKFrameSource
    private let input: RKInputSender
    private let onFPS: @MainActor (Int) -> Void
    private var device: MTLDevice?
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var texture: MTLTexture?
    private var nativeTexture: MTLTexture?
    private var nativeSurfaceGeneration: UInt64 = 0
    private var lastSeq: UInt64 = 0
    private var uploadedPortrait: Bool?
    private let portraitLock = NSLock()
    private var portrait: Bool
    private var displayLink: CVDisplayLink?
    private let inFlight = RKMetalInFlightLimiter()
    private var presented = 0
    private var windowStart = ProcessInfo.processInfo.systemUptime
    /// 无新帧时跳过 Metal 重绘，避免 60Hz 空转（实测源 3fps 时仍在 55fps 重绘）。
    private var needsRedraw = true
    private let redrawLock = NSLock()
    private var keyMonitor: Any?
    private var cursorHidden = false
    private var horizontalScrollAccumulator: CGFloat = 0
    private var lastHorizontalSwipe = ProcessInfo.processInfo.systemUptime
    private var windowObservers: [NSObjectProtocol] = []
    private var appActiveObserver: NSObjectProtocol?
    private var screensWakeObserver: NSObjectProtocol?

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    init(frameSource: RKFrameSource, input: RKInputSender, isPortrait: Bool,
         onFPS: @MainActor @escaping (Int) -> Void) {
        self.frameSource = frameSource
        self.input = input
        self.portrait = isPortrait
        self.onFPS = onFPS
        super.init(frame: .zero)
        wantsLayer = true
        focusRingType = .none
        self.layer = CAMetalLayer()
        let dev = MTLCreateSystemDefaultDevice()
        device = dev
        queue = dev?.makeCommandQueue()
        setupLayerAndPipeline(dev)
        // #region debug-point Metal.viewInit
        RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.viewInit", milliseconds: 0)
        // #endregion
        startDisplayLink()
        installKeyMonitor()
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.markNeedsRedraw()
            self?.startDisplayLink()
        }
        screensWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.markNeedsRedraw()
            self?.startDisplayLink()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        if let appActiveObserver { NotificationCenter.default.removeObserver(appActiveObserver) }
        if let screensWakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(screensWakeObserver) }
        restoreCursor()
        if let dl = displayLink { CVDisplayLinkStop(dl) }
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        metalLayer?.drawableSize = CGSize(width: max(1, bounds.width * scale),
                                          height: max(1, bounds.height * scale))
        markNeedsRedraw()
    }

    private func markNeedsRedraw() {
        redrawLock.lock()
        needsRedraw = true
        redrawLock.unlock()
    }

    // MARK: - setup

    private func setupLayerAndPipeline(_ device: MTLDevice?) {
        guard let device, let ml = metalLayer else { return }
        ml.device = device
        ml.pixelFormat = .bgra8Unorm
        ml.framebufferOnly = true
        ml.maximumDrawableCount = 3
        ml.isOpaque = true
        ml.borderWidth = 0
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        struct VOut { float4 position [[position]]; float2 uv; };
        vertex VOut rk_vert(uint vid [[vertex_id]]) {
            float2 pos[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };
            float2 uv[4]  = { float2(0.0, 1.0),   float2(1.0, 1.0),  float2(0.0, 0.0),  float2(1.0, 0.0) };
            VOut o; o.position = float4(pos[vid], 0.0, 1.0); o.uv = uv[vid]; return o;
        }
        fragment float4 rk_frag(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            return float4(tex.sample(s, in.uv).rgb, 1.0);
        }
        """
        guard let lib = try? device.makeLibrary(source: src, options: nil),
              let vfn = lib.makeFunction(name: "rk_vert"),
              let ffn = lib.makeFunction(name: "rk_frag") else { return }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try? device.makeRenderPipelineState(descriptor: desc)
    }

    private func startDisplayLink() {
        if let displayLink {
            guard !CVDisplayLinkIsRunning(displayLink) else { return }
            let status = CVDisplayLinkStart(displayLink)
            RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.displayLinkStart", milliseconds: Double(status))
            return
        }
        var link: CVDisplayLink?
        let createStatus = CVDisplayLinkCreateWithActiveCGDisplays(&link)
        guard createStatus == kCVReturnSuccess, let link else {
            RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.displayLinkCreate", milliseconds: Double(createStatus))
            return
        }
        displayLink = link
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(link, { _, _, _, _, _, ctx in
            guard let ctx else { return kCVReturnSuccess }
            autoreleasepool {
                Unmanaged<RKMetalView>.fromOpaque(ctx).takeUnretainedValue().draw()
            }
            return kCVReturnSuccess
        }, ctx)
        let status = CVDisplayLinkStart(link)
        // #region debug-point Metal.displayLinkStart
        RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.displayLinkStart", milliseconds: Double(status))
        // #endregion
    }

    // MARK: - draw（CVDisplayLink 线程）

    private func draw() {
        // #region debug-point Metal.drawEntered
        RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.drawEntered", milliseconds: 0)
        // #endregion
        guard let ml = metalLayer, let queue, let pipeline else {
            // #region debug-point Metal.configurationMissing
            let missing = (metalLayer == nil ? 1 : 0) | (queue == nil ? 2 : 0) | (pipeline == nil ? 4 : 0)
            RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.configurationMissing", milliseconds: Double(missing))
            // #endregion
            return
        }
        let isPortraitNow = currentPortrait()
        let hasNewFrame = frameSource.latest.map { $0.seq != lastSeq } ?? false
        let nativeSurface = frameSource.latestNativeSurface
        let hasNewNativeSurface = nativeSurface.map { $0.generation != nativeSurfaceGeneration } ?? false
        let portraitChanged = uploadedPortrait != isPortraitNow
        redrawLock.lock()
        let forceRedraw = needsRedraw
        redrawLock.unlock()
        guard texture == nil || hasNewFrame || hasNewNativeSurface || portraitChanged || forceRedraw else { return }

        let limiter = inFlight
        // #region debug-point B:metal-limiter-latency
        let limiterStartedAt = ProcessInfo.processInfo.systemUptime
        let acquireResult = limiter.acquire()
        RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.limiterAcquire", milliseconds: (ProcessInfo.processInfo.systemUptime - limiterStartedAt) * 1000)
        switch acquireResult {
        case .busy:
            RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.limiterBusy", milliseconds: 0)
            return
        case .stalled:
            RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.limiterStalled", milliseconds: 0)
            frameSource.reportRenderingFailure("Metal 在途命令持续 2 秒未完成，正在停止虚拟机")
            return
        case .acquired:
            break
        }
        let drawableStartedAt = ProcessInfo.processInfo.systemUptime
        let nextDrawable = ml.nextDrawable()
        RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.nextDrawable", milliseconds: (ProcessInfo.processInfo.systemUptime - drawableStartedAt) * 1000)
        guard let drawable = nextDrawable else {
            RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.drawableUnavailable", milliseconds: 0)
            limiter.complete()
            return
        }
        // #endregion debug-point B:metal-limiter-latency

        let isPortrait = isPortraitNow
        if hasNewNativeSurface, let nativeSurface,
           let surface = IOSurfaceLookup(nativeSurface.id) {
            let nativePixelFormat: MTLPixelFormat = nativeSurface.pixelFormat == "bgra"
                ? .bgra8Unorm : .rgba8Unorm
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: nativePixelFormat,
                                                                       width: nativeSurface.width,
                                                                       height: nativeSurface.height,
                                                                       mipmapped: false)
            descriptor.usage = [.shaderRead]
            nativeTexture = device?.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
            nativeSurfaceGeneration = nativeSurface.generation
        }
        if let f = frameSource.latest, f.seq != lastSeq || uploadedPortrait != isPortrait {
            // #region debug-point A:metal-upload-latency
            let uploadStartedAt = ProcessInfo.processInfo.systemUptime
            upload(f, portrait: isPortrait)
            // #region debug-point Metal.textureUnavailable
            if texture == nil {
                RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.textureUnavailable", milliseconds: 0)
            }
            // #endregion
            RKMetalStallDebug.record(hypothesisId: "A", location: "Metal.textureUpload", milliseconds: (ProcessInfo.processInfo.systemUptime - uploadStartedAt) * 1000)
            RKMetalStallDebug.record(hypothesisId: "A", location: "Metal.frameAge", milliseconds: (ProcessInfo.processInfo.systemUptime - f.timestamp) * 1000)
            RKMetalStallDebug.record(hypothesisId: "A", location: "Metal.uploadedFrames", milliseconds: 0)
            // #endregion debug-point A:metal-upload-latency
            lastSeq = f.seq
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        rpd.colorAttachments[0].storeAction = .store

        guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            limiter.complete()
            return
        }
        let activeTexture = nativeTexture ?? texture
        if let tex = activeTexture, bounds.width > 0, bounds.height > 0 {
            // 渲染与鼠标共用同一等比缩放区域，避免拉伸后点击坐标漂移。
            let fitted = RKDisplayGeometry.aspectFit(
                viewSize: bounds.size,
                contentSize: CGSize(width: tex.width, height: tex.height)
            )
            let sx = Double(drawable.texture.width) / Double(bounds.width)
            let sy = Double(drawable.texture.height) / Double(bounds.height)
            enc.setViewport(MTLViewport(originX: Double(fitted.minX) * sx,
                                        originY: Double(fitted.minY) * sy,
                                        width: Double(fitted.width) * sx,
                                        height: Double(fitted.height) * sy,
                                        znear: 0, zfar: 1))
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
        // #region debug-point B:metal-completion-latency
        let submittedAt = ProcessInfo.processInfo.systemUptime
        cmd.addCompletedHandler { _ in
            RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.commandCompletion", milliseconds: (ProcessInfo.processInfo.systemUptime - submittedAt) * 1000)
            limiter.complete()
        }
        cmd.present(drawable)
        cmd.commit()
        redrawLock.lock()
        needsRedraw = false
        redrawLock.unlock()
        RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.commandSubmit", milliseconds: (ProcessInfo.processInfo.systemUptime - submittedAt) * 1000)
        RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.drawnFrames", milliseconds: 0)
        // #endregion debug-point B:metal-completion-latency

        presented += 1
        let dt = ProcessInfo.processInfo.systemUptime - windowStart
        if dt >= 1 {
            let fps = Int((Double(presented) / dt).rounded())
            presented = 0
            windowStart = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { self.onFPS(fps) }
        }
    }

    private func upload(_ f: RKFrameSource.Frame, portrait isPortrait: Bool) {
        guard let device else { return }
        let pixelFormat: MTLPixelFormat = switch f.pixelFormat {
        case .bgra: .bgra8Unorm
        case .rgba: .rgba8Unorm
        }

        // wm size 只旋转 Android 逻辑画面；Bochs 物理帧仍保持横向，有效内容居中。
        // 竖屏时仅上传物理帧中央的有效区域，避免把左右黑边和整帧拉伸进竖屏窗口。
        let shouldCrop = isPortrait && f.width > f.height
        let cropWidth = shouldCrop
            ? min(f.width, max(1, Int((Double(f.height * f.height) / Double(f.width)).rounded())))
            : f.width
        let cropHeight = f.height
        let cropX = shouldCrop ? (f.width - cropWidth) / 2 : 0

        if texture == nil || texture!.width != cropWidth || texture!.height != cropHeight || texture!.pixelFormat != pixelFormat {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
                                                             width: cropWidth, height: cropHeight, mipmapped: false)
            d.usage = .shaderRead
            texture = device.makeTexture(descriptor: d)
        }
        f.pixels.withUnsafeBytes { ptr in
            guard let baseAddress = ptr.baseAddress else { return }
            texture?.replace(region: MTLRegionMake2D(0, 0, cropWidth, cropHeight),
                             mipmapLevel: 0, withBytes: baseAddress.advanced(by: cropX * 4),
                             bytesPerRow: f.width * 4)
        }
        uploadedPortrait = isPortrait
    }

    func setPortrait(_ value: Bool) {
        portraitLock.lock()
        portrait = value
        portraitLock.unlock()
    }

    private func currentPortrait() -> Bool {
        portraitLock.lock()
        defer { portraitLock.unlock() }
        return portrait
    }

    // MARK: - W10 输入注入（鼠标绝对坐标 → virtio-tablet，按键 → virtio-keyboard）

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // #region debug-point Metal.viewWindowChanged
        RKMetalStallDebug.record(hypothesisId: "B", location: "Metal.viewWindowChanged", milliseconds: window == nil ? 1 : 0)
        // #endregion
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowObservers.removeAll()
        restoreCursor()
        guard let window else { return }
        startDisplayLink()
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.restoreCursor()
            self?.releaseGuestInput()
        })
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.updateCursorVisibility()
        })
        windowObservers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.startDisplayLink()
        })
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }

    /// 与 draw() 的等比视口共用几何，返回 guest 画面百分比坐标（左上原点 0-100）。
    private func guestPercent(_ pt: NSPoint, clamp doClamp: Bool) -> (x: Double, y: Double)? {
        guard let tex = texture else { return nil }
        return RKDisplayGeometry.guestPercent(
            point: pt,
            viewSize: bounds.size,
            contentSize: CGSize(width: tex.width, height: tex.height),
            clamp: doClamp
        )
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        guard let g = guestPercent(pt, clamp: false) else { return }   // 视窗外点击不注入
        input.moveTo(x: g.x, y: g.y)
        input.pressLeft(true)
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let g = guestPercent(pt, clamp: true) { input.moveTo(x: g.x, y: g.y) }
        input.pressLeft(false)   // 总是抬起，防卡在按下态
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard let g = guestPercent(pt, clamp: true) else { return }
        input.moveTo(x: g.x, y: g.y)
    }

    private func updateCursorVisibility() {
        // 真触摸模式下 Guest 不绘制鼠标，始终保留唯一一根 Host 原生光标。
        guard !input.isTouchMode else {
            restoreCursor()
            return
        }
        guard texture != nil, window?.isKeyWindow == true, mouseIsInside else {
            restoreCursor()
            return
        }
        if !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        }
    }

    private func restoreCursor() {
        guard cursorHidden else { return }
        NSCursor.unhide()
        cursorHidden = false
    }

    private var mouseIsInside: Bool {
        guard let window else { return false }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(point)
    }

    override func mouseEntered(with event: NSEvent) {
        updateCursorVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        restoreCursor()
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursorVisibility()
        let pt = convert(event.locationInWindow, from: nil)
        guard let g = guestPercent(pt, clamp: true) else { return }
        input.moveTo(x: g.x, y: g.y)
    }

    override func scrollWheel(with event: NSEvent) {
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        guard abs(dx) > abs(dy) else {
            horizontalScrollAccumulator = 0
            super.scrollWheel(with: event)
            return
        }
        horizontalScrollAccumulator += dx
        let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 72 : 3
        let now = ProcessInfo.processInfo.systemUptime
        if abs(horizontalScrollAccumulator) >= threshold, now - lastHorizontalSwipe > 0.45 {
            // 手指向左进入下一页，向右返回上一页，与 Guest 触摸滑动方向一致。
            input.swipe(next: horizontalScrollAccumulator < 0)
            horizontalScrollAccumulator = 0
            lastHorizontalSwipe = now
        }
        if event.phase == .ended || event.phase == .cancelled {
            horizontalScrollAccumulator = 0
        }
    }

    // 键盘走本地事件监视器而非响应链：SwiftUI hosting 会在状态刷新（FPS 回调）时
    // 抢回第一响应者，keyDown 稳定丢失（w10 实锤：makeFR/isFR=true 但 keyDown 零触发）。
    // 本窗口为 key 时按键一律注给 guest（模拟器惯例，同 UTM/VirtualBox）。
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            switch event.type {
            case .keyDown:
                // 系统快捷键（截图、表情面板、Cmd+Q/H/W 等）完整交还 macOS。
                guard !event.modifierFlags.contains(.command) else { return event }
                if !event.isARepeat, let q = Self.keyMap[event.keyCode] { input.key(q, down: true) }
                return nil   // 已注入，吞掉防系统提示音
            case .keyUp:
                if let q = Self.keyMap[event.keyCode] { input.key(q, down: false) }
                return event.modifierFlags.contains(.command) ? event : nil
            case .flagsChanged:
                // Command 不注入 Guest，并清除截图快捷键开始前可能按下的修饰键。
                if event.keyCode == 0x37 || event.keyCode == 0x36 ||
                    event.modifierFlags.contains(.command) {
                    releaseGuestModifiers()
                    return event
                }
                injectFlags(event)
                return nil
            default:
                return event
            }
        }
    }

    static func releaseGuestInput(
        sendKey: (String, Bool) -> Void,
        pressLeft: (Bool) -> Void
    ) {
        releaseGuestModifiers(sendKey: sendKey)
        pressLeft(false)
    }

    static func releaseGuestModifiers(sendKey: (String, Bool) -> Void) {
        for key in ["shift", "shift_r", "ctrl", "ctrl_r", "alt", "alt_r", "meta_l", "meta_r"] {
            sendKey(key, false)
        }
    }

    private func releaseGuestInput() {
        Self.releaseGuestInput(
            sendKey: { input.key($0, down: $1) },
            pressLeft: { input.pressLeft($0) }
        )
    }

    private func releaseGuestModifiers() {
        Self.releaseGuestModifiers { input.key($0, down: $1) }
    }

    /// 修饰键没有独立 down/up 事件，按 modifierFlags 当前状态注入；Command 始终留给 macOS。
    private func injectFlags(_ event: NSEvent) {
        let mods: [(kc: UInt16, mask: NSEvent.ModifierFlags, q: String)] = [
            (0x38, .shift, "shift"), (0x3C, .shift, "shift_r"),
            (0x3B, .control, "ctrl"), (0x3E, .control, "ctrl_r"),
            (0x3A, .option, "alt"), (0x3D, .option, "alt_r"),
        ]
        for m in mods where m.kc == event.keyCode {
            input.key(m.q, down: event.modifierFlags.contains(m.mask))
        }
    }

    /// macOS keyCode → QEMU QKeyCode（常用键；未映射的按键直接忽略）
    private static let keyMap: [UInt16: String] = [
        0x00: "a", 0x01: "s", 0x02: "d", 0x03: "f", 0x04: "h", 0x05: "g",
        0x06: "z", 0x07: "x", 0x08: "c", 0x09: "v", 0x0B: "b", 0x0C: "q",
        0x0D: "w", 0x0E: "e", 0x0F: "r", 0x10: "y", 0x11: "t",
        0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5",
        0x18: "equal", 0x19: "9", 0x1A: "7", 0x1B: "minus", 0x1C: "8", 0x1D: "0",
        0x1E: "bracket_right", 0x1F: "o", 0x20: "u", 0x21: "bracket_left",
        0x22: "i", 0x23: "p", 0x25: "l", 0x26: "j", 0x27: "apostrophe",
        0x28: "k", 0x29: "semicolon", 0x2A: "backslash", 0x2B: "comma",
        0x2C: "slash", 0x2D: "n", 0x2E: "m", 0x2F: "dot", 0x32: "grave_accent",
        0x24: "ret", 0x30: "tab", 0x31: "spc", 0x33: "backspace", 0x35: "esc",
        0x7B: "left", 0x7C: "right", 0x7D: "down", 0x7E: "up",
        0x73: "home", 0x77: "end", 0x74: "pgup", 0x79: "pgdn", 0x75: "delete",
    ]
}
