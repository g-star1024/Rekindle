import Foundation
import Darwin
import Compression

// #region debug-point A:runtime-metrics
enum RKMetalStallDebug {
    private struct Metric {
        let hypothesisId: String
        let location: String
        var count = 0
        var total = 0.0
        var minimum = Double.greatestFiniteMagnitude
        var maximum = 0.0
    }

    private static let lock = NSLock()
    private static var metrics: [String: Metric] = [:]
    private static var lastFlush = ProcessInfo.processInfo.systemUptime
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 1
        configuration.timeoutIntervalForResource = 1
        return URLSession(configuration: configuration)
    }()

    static func record(hypothesisId: String, location: String, milliseconds: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        var metric = metrics[location] ?? Metric(hypothesisId: hypothesisId, location: location)
        metric.count += 1
        metric.total += milliseconds
        metric.minimum = min(metric.minimum, milliseconds)
        metric.maximum = max(metric.maximum, milliseconds)
        metrics[location] = metric
        let shouldFlush = now - lastFlush >= 2.0
        let pending = shouldFlush ? Array(metrics.values) : []
        if shouldFlush {
            metrics.removeAll()
            lastFlush = now
        }
        lock.unlock()
        if !pending.isEmpty { post(pending) }
    }

    private static func post(_ metrics: [Metric]) {
        let envURL = URL(fileURLWithPath: "/tmp/rekindle-debug-metal-stalls/metal-stalls.env")
        guard let text = try? String(contentsOf: envURL, encoding: .utf8) else { return }
        let env = text.components(separatedBy: .newlines).reduce(into: [String: String]()) { result, line in
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { result[parts[0]] = parts[1] }
        }
        guard let eventURL = env["DEBUG_SERVER_URL"], let endpoint = URL(string: eventURL) else { return }
        for metric in metrics {
            let event: [String: Any] = [
                "sessionId": "metal-stalls",
                "runId": env["DEBUG_RUN_ID"] ?? "pre-fix",
                "hypothesisId": metric.hypothesisId,
                "location": metric.location,
                "msg": "[DEBUG] Rekindle runtime metric",
                "data": [
                    "count": metric.count,
                    "avgMs": metric.total / Double(metric.count),
                    "minMs": metric.minimum,
                    "maxMs": metric.maximum,
                ],
                "ts": Int(Date().timeIntervalSince1970 * 1000),
            ]
            guard let body = try? JSONSerialization.data(withJSONObject: event) else { continue }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            session.dataTask(with: request).resume()
        }
    }
}
// #endregion debug-point A:runtime-metrics

/// 帧源双模（W11）：
/// - rkfb（默认）：listen RKFB 端口 ← guest agent（bochs VRAM 直读 + 脏 tile 增量推送）。
///   agent 未连接期间（booting 阶段 adbd 未起）fallback 到 HMP screendump 低频保活开机画面；
///   agent 连接建立后独占 RKFB 通道，静态画面 guest 不推帧（host 保持最后一帧）。
/// - hmp：QEMU monitor `screendump` 轮询 → PPM(P6) 解码（W8 基线路径，A/B 对照保留）。
/// 切换：环境变量 RK_FRAME_SOURCE=rkfb|hmp。
///
/// 路线依据（2026-10-19 基准，docs/w8、docs/w11）：
/// - BOX QEMU 11.1.0 无 ivshmem → 宿主共享内存零拷贝不可用；
/// - 1024×768 screendump 往返 avg 16.4ms（≈61fps 上限），且在 QEMU 主循环同步执行挤占设备模拟；
/// - W11 VRAM 直读 guest 侧 fb读 0.5ms/帧，slirp TCP 实测 8+MB/s，两端零丢帧。
///
/// 线程模型：独立后台线程；latest 帧经 NSLock 发布，消费方（RKMetalView）在
/// CVDisplayLink 回调线程读取。monitor 连接被 CLI（run.sh shot）抢占或 VM 退出时自动重连/静默。
final class RKFrameSource {
    static let maxFrameBytes = 64 * 1024 * 1024
    static let maxMonitorResponseBytes = 1024 * 1024
    static let defaultMemoryLimit: UInt64 = 2 * 1024 * 1024 * 1024

    struct Frame {
        enum PixelFormat {
            case bgra
            case rgba
        }

        let width: Int
        let height: Int
        let pixels: Data
        let pixelFormat: PixelFormat
        let seq: UInt64
        // #region debug-point A:frame-publication-time
        let timestamp = ProcessInfo.processInfo.systemUptime
        // #endregion debug-point A:frame-publication-time
    }

    struct NativeSurface {
        let id: UInt32
        let width: Int
        let height: Int
        let generation: UInt64
        let pixelFormat: String
    }

    private let lock = NSLock()
    private let memoryLimit: UInt64
    private let footprintProvider: () -> UInt64?
    var onFatalError: ((String) -> Void)?
    private var _latest: Frame?
    private var _nativeSurface: NativeSurface?
    private var _running = false
    private var _seq: UInt64 = 0
    private var _publishedFPS = 0
    private var _totalPublished = 0
    private var _lastPublishTime: CFAbsoluteTime?
    private var _activeMode = "stopped"
    private var _targetFps = 30
    private var fpsCount = 0
    private var fpsWindowStart = ProcessInfo.processInfo.systemUptime
    private var worker: Thread?

    init(
        memoryLimit: UInt64 = RKFrameSource.defaultMemoryLimit,
        footprintProvider: @escaping () -> UInt64? = RKFrameSource.physicalFootprint
    ) {
        self.memoryLimit = memoryLimit
        self.footprintProvider = footprintProvider
    }

    var latest: Frame? { lock.lock(); defer { lock.unlock() }; return _latest }
    var latestNativeSurface: NativeSurface? { lock.lock(); defer { lock.unlock() }; return _nativeSurface }
    var publishedFPS: Int {
        lock.lock()
        defer { lock.unlock() }
        // 无新帧时读数也必须归零，不能永久保留最后一次非空窗口的值。
        if ProcessInfo.processInfo.systemUptime - fpsWindowStart > 2 { return 0 }
        return _publishedFPS
    }
    var totalPublished: Int { lock.lock(); defer { lock.unlock() }; return _totalPublished }
    var lastFrameAge: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return _lastPublishTime.map { max(0, ProcessInfo.processInfo.systemUptime - $0) }
    }
    var targetFps: Int { lock.lock(); defer { lock.unlock() }; return _targetFps }
    var activeMode: String { lock.lock(); defer { lock.unlock() }; return _activeMode }
    private func setActiveMode(_ mode: String) {
        lock.lock()
        _activeMode = mode
        lock.unlock()
    }

    private func pollNativeSurfaceMetadata() {
        let env = ProcessInfo.processInfo.environment
        guard env["REKINDLE_R11_IOSURFACE"] == "1" || env["REKINDLE_ANDROID11_IOSURFACE"] == "1" else { return }
        let path = env["REKINDLE_R11_IOSURFACE_META"] ?? RKPaths.android11IOSurfaceMeta
        guard !path.isEmpty,
              let line = try? String(contentsOfFile: path, encoding: .utf8),
              line.split(whereSeparator: { $0 == " " || $0 == "\n" }).count >= 4,
              let parts = Optional(line.split(whereSeparator: { $0 == " " || $0 == "\n" }).map({ String($0) })),
              let id = UInt32(parts[0]), let width = Int(parts[1]), let height = Int(parts[2]),
              let generation = UInt64(parts[3]), width > 0, height > 0 else { return }
        lock.lock()
        if _nativeSurface?.generation != generation || _nativeSurface?.id != id {
            let pixelFormat = parts.count >= 5 ? parts[4].lowercased() : "rgba"
            _nativeSurface = NativeSurface(id: id, width: width, height: height,
                                          generation: generation, pixelFormat: pixelFormat)
        }
        lock.unlock()
    }

    /// 运行时调速（booting 降频优化）：runLoop 下一轮即生效。
    /// screendump 在 QEMU 主循环同步执行，booting 阶段低帧率可显著减少对冷启动的挤占。
    func setTargetFps(_ fps: Int) {
        lock.lock()
        _targetFps = max(1, fps)
        lock.unlock()
    }

    func start(socketPath: String, ppmPath: String, targetFps: Int = 30, forceHMP: Bool = false) {
        lock.lock()
        if _running { lock.unlock(); return }
        _running = true
        _targetFps = max(1, targetFps)
        lock.unlock()
        let mode = forceHMP ? "hmp" : (ProcessInfo.processInfo.environment["RK_FRAME_SOURCE"] ?? "rkfb")
        let t = Thread { [weak self] in
            if mode == "hmp" { self?.runLoopHMP(socketPath: socketPath, ppmPath: ppmPath) }
            else { self?.runLoopRKFB(socketPath: socketPath, ppmPath: ppmPath) }
        }
        t.name = "rk.framesource"
        t.qualityOfService = .userInitiated
        worker = t
        t.start()
    }

    func stop() {
        lock.lock()
        _running = false
        _latest = nil
        _publishedFPS = 0
        _totalPublished = 0
        _lastPublishTime = nil
        _activeMode = "stopped"
        fpsCount = 0
        fpsWindowStart = ProcessInfo.processInfo.systemUptime
        _seq = 0
        lock.unlock()
    }

    fileprivate func isRunning() -> Bool { lock.lock(); defer { lock.unlock() }; return _running }

    func reportRenderingFailure(_ message: String) {
        fail(message)
    }

    private func checkMemoryLimit() -> Bool {
        guard let footprint = footprintProvider(), footprint > memoryLimit else { return true }
        let usedMB = footprint / 1024 / 1024
        let limitMB = memoryLimit / 1024 / 1024
        fail("画面处理内存 \(usedMB)MB 超过 \(limitMB)MB 安全上限，正在停止虚拟机")
        return false
    }

    private func fail(_ message: String) {
        lock.lock()
        guard _running else { lock.unlock(); return }
        _running = false
        _latest = nil
        _activeMode = "error"
        let callback = onFatalError
        lock.unlock()
        DispatchQueue.main.async { callback?(message) }
    }

    static func physicalFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : nil
    }

    static func validatedRGBAByteCount(width: Int, height: Int) -> Int? {
        guard width > 0, height > 0 else { return nil }
        let (pixels, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (bytes, byteOverflow) = pixels.multipliedReportingOverflow(by: 4)
        guard !pixelOverflow, !byteOverflow, bytes <= maxFrameBytes else { return nil }
        return bytes
    }

    private func runLoopHMP(socketPath: String, ppmPath: String) {
        if ProcessInfo.processInfo.environment["RK_HMP_STREAM_FIFO"] == "1" {
            runLoopHMPStream(socketPath: socketPath, fifoPath: ppmPath)
            return
        }
        setActiveMode("hmp")
        let rawFrame = ProcessInfo.processInfo.environment["REKINDLE_R11_RAW_PPM"] == "1"
        let rawShared = ProcessInfo.processInfo.environment["REKINDLE_R11_RAW_SHM"] == "1"
        let command = Self.monitorScreenDumpCommand(ppmPath: ppmPath)
        var fd: Int32 = -1
        // Candidate-only backpressure: when QEMU's synchronous screendump takes
        // longer than the requested frame interval, do not immediately submit
        // another command and starve input/device emulation.  The desktop
        // default remains the fixed target FPS unless explicitly enabled.
        let adaptiveRate = ProcessInfo.processInfo.environment["RK_ADAPTIVE_HMP_RATE"] == "1"
        var adaptiveFps = targetFps
        while isRunning() {
            guard checkMemoryLimit() else { break }
            // 自定义 Thread 不会按帧排空自动释放对象；池必须包住单轮而不是整个循环。
            autoreleasepool {
                let t0 = ProcessInfo.processInfo.systemUptime
                pollNativeSurfaceMetadata()
                let requestedFps = targetFps
                if adaptiveRate {
                    adaptiveFps = min(requestedFps, max(1, adaptiveFps))
                } else {
                    adaptiveFps = requestedFps
                }
                let interval = 1.0 / Double(max(1, adaptiveFps))
                if fd < 0 { fd = Self.monitorConnect(socketPath) }
                guard fd >= 0 else { usleep(250_000); return }
                // HMP 可能先于 PPM 写完返回；等待本次完整帧期间不得重删仍在写入的文件。
                // #region debug-point E:hmp-file-and-monitor-latency
                let removalStartedAt = ProcessInfo.processInfo.systemUptime
                if !rawShared { try? FileManager.default.removeItem(atPath: ppmPath) }
                RKMetalStallDebug.record(hypothesisId: "E", location: "HMP.removePPM", milliseconds: rawShared ? 0 : (ProcessInfo.processInfo.systemUptime - removalStartedAt) * 1000)
                let monitorStartedAt = ProcessInfo.processInfo.systemUptime
                let monitorSucceeded = Self.monitorCommand(fd, command)
                RKMetalStallDebug.record(hypothesisId: "E", location: "HMP.monitorCommand", milliseconds: (ProcessInfo.processInfo.systemUptime - monitorStartedAt) * 1000)
                if monitorSucceeded {
                    let decodeStartedAt = ProcessInfo.processInfo.systemUptime
                    let decoded = rawShared
                        ? Self.decodeRawShared(ppmPath, timeout: 2.0)
                        : rawFrame
                        ? Self.decodeRawFrame(ppmPath, timeout: 2.0)
                        : Self.decodePPM(ppmPath, timeout: 2.0)
                    RKMetalStallDebug.record(hypothesisId: "A", location: "HMP.decodeTotal", milliseconds: (ProcessInfo.processInfo.systemUptime - decodeStartedAt) * 1000)
                    if let (w, h, rgba) = decoded {
                        let publishStartedAt = ProcessInfo.processInfo.systemUptime
                        publish(width: w, height: h, pixels: rgba, pixelFormat: .rgba)
                        RKMetalStallDebug.record(hypothesisId: "A", location: "HMP.publish", milliseconds: (ProcessInfo.processInfo.systemUptime - publishStartedAt) * 1000)
                        RKMetalStallDebug.record(hypothesisId: "A", location: "HMP.publishedFrames", milliseconds: 0)
                    }
                } else {
                    close(fd)
                    fd = -1
                }
                let remain = interval - (ProcessInfo.processInfo.systemUptime - t0)
                if adaptiveRate {
                    let work = ProcessInfo.processInfo.systemUptime - t0
                    if work > interval * 1.10 {
                        // Leave headroom for input/QMP traffic instead of
                        // allowing an overloaded monitor loop to self-amplify.
                        let sustainable = Int((0.85 / max(work, 0.001)).rounded(.down))
                        adaptiveFps = max(1, min(adaptiveFps - 1, sustainable))
                    } else if adaptiveFps < requestedFps {
                        // Recover slowly so a transient fast frame cannot
                        // immediately recreate the burst.
                        adaptiveFps += 1
                    }
                }
                RKMetalStallDebug.record(hypothesisId: "A", location: "HMP.iterationWork", milliseconds: interval > 0 ? max(0, interval - remain) * 1000 : 0)
                // #endregion debug-point E:hmp-file-and-monitor-latency
                if remain > 0 { usleep(useconds_t(remain * 1_000_000)) }
            }
        }
        if fd >= 0 { close(fd) }
    }

    /// Candidate-only HMP path: QEMU writes each PPM frame into a FIFO instead
    /// of a regular file. This removes the per-frame disk write while keeping
    /// the existing HMP/QEMU capture semantics unchanged.
    private func runLoopHMPStream(socketPath: String, fifoPath: String) {
        setActiveMode("hmp-fifo")
        let command = Self.monitorScreenDumpCommand(ppmPath: fifoPath)
        _ = unlink(fifoPath)
        guard mkfifo(fifoPath, S_IRUSR | S_IWUSR) == 0 else {
            setActiveMode("hmp")
            runLoopHMP(socketPath: socketPath, ppmPath: fifoPath)
            return
        }
        defer { _ = unlink(fifoPath) }
        var monitorFD: Int32 = -1
        while isRunning() {
            guard checkMemoryLimit() else { break }
            autoreleasepool {
                let t0 = ProcessInfo.processInfo.systemUptime
                let interval = 1.0 / Double(targetFps)
                if monitorFD < 0 { monitorFD = Self.monitorConnect(socketPath) }
                guard monitorFD >= 0 else { usleep(250_000); return }
                let fifoFD = open(fifoPath, O_RDONLY | O_NONBLOCK)
                guard fifoFD >= 0 else { usleep(10_000); return }
                let commandStartedAt = ProcessInfo.processInfo.systemUptime
                // A full 1920x1080 PPM exceeds FIFO capacity. Do not wait for
                // HMP's prompt before draining the FIFO, or QEMU blocks while
                // writing the frame and the prompt never arrives.
                let commandOK = Self.monitorSend(monitorFD, command)
                RKMetalStallDebug.record(hypothesisId: "E", location: "HMP.fifoMonitorCommand", milliseconds: (ProcessInfo.processInfo.systemUptime - commandStartedAt) * 1000)
                let decoded = commandOK ? Self.decodePPMStream(fifoFD, timeout: 2.0) : nil
                let response = commandOK ? Self.readUntilPrompt(monitorFD, timeout: 2.0) : nil
                if let decoded, response != nil {
                    publish(width: decoded.0, height: decoded.1, pixels: decoded.2, pixelFormat: .rgba)
                    RKMetalStallDebug.record(hypothesisId: "A", location: "HMP.fifoPublishedFrames", milliseconds: 0)
                } else {
                    close(monitorFD)
                    monitorFD = -1
                }
                close(fifoFD)
                let remain = interval - (ProcessInfo.processInfo.systemUptime - t0)
                RKMetalStallDebug.record(hypothesisId: "A", location: "HMP.fifoIterationWork", milliseconds: interval > 0 ? max(0, interval - remain) * 1000 : 0)
                if remain > 0 { usleep(useconds_t(remain * 1_000_000)) }
            }
        }
        if monitorFD >= 0 { close(monitorFD) }
    }

    private func publish(width: Int, height: Int, pixels: Data, pixelFormat: Frame.PixelFormat) {
        lock.lock()
        _seq += 1
        _latest = Frame(width: width, height: height, pixels: pixels, pixelFormat: pixelFormat, seq: _seq)
        _totalPublished += 1
        _lastPublishTime = ProcessInfo.processInfo.systemUptime
        fpsCount += 1
        let dt = ProcessInfo.processInfo.systemUptime - fpsWindowStart
        if dt >= 1 {
            _publishedFPS = Int((Double(fpsCount) / dt).rounded())
            fpsCount = 0
            fpsWindowStart = ProcessInfo.processInfo.systemUptime
        }
        lock.unlock()
    }

    // MARK: - QEMU monitor 客户端（HMP over unix socket）

    static func monitorScreenDumpCommand(ppmPath: String) -> String {
        let escaped = ppmPath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "screendump \"\(escaped)\""
    }

    private static func monitorConnect(_ path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return -1 }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard r == 0 else { close(fd); return -1 }
        guard readUntilPrompt(fd) != nil else { close(fd); return -1 } // 排空 banner
        return fd
    }

    @discardableResult
    private static func monitorCommand(_ fd: Int32, _ cmd: String) -> Bool {
        guard monitorSend(fd, cmd) else { return false }
        guard let response = readUntilPrompt(fd) else { return false }
        if let error = monitorError(in: response) {
            print("[framesource] HMP command failed: \(error)")
            return false
        }
        return true
    }

    @discardableResult
    private static func monitorSend(_ fd: Int32, _ cmd: String) -> Bool {
        var payload = Data(cmd.utf8)
        payload.append(0x0A)
        let sent = payload.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        return sent == payload.count
    }

    static func monitorError(in response: String) -> String? {
        for rawLine in response.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("Error:") || line.hasPrefix("unknown command") {
                return line
            }
        }
        return nil
    }

    static func readUntilPrompt(_ fd: Int32, timeout: TimeInterval = 5) -> String? {
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let prompt = Data("(qemu) ".utf8)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        // HMP 可能逐字节回显命令；不能按固定读取次数截断有效响应。
        while ProcessInfo.processInfo.systemUptime < deadline { // SO_RCVTIMEO 1s + 总时限兜底
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            guard n <= maxMonitorResponseBytes - buf.count else { return nil }
            buf.append(contentsOf: chunk[0..<n])
            if buf.range(of: prompt) != nil { return String(decoding: buf, as: UTF8.self) }
        }
        return nil
    }

    // MARK: - PPM(P6) 解码 → RGBA（与 Android screencap 通道顺序对齐）

    static func decodePPM(_ path: String, timeout: TimeInterval = 0) -> (Int, Int, Data)? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        // #region debug-point A:ppm-stage-latency
        var waitMilliseconds = 0.0
        var readMilliseconds = 0.0
        var convertMilliseconds = 0.0
        defer {
            RKMetalStallDebug.record(hypothesisId: "E", location: "PPM.attributeWait", milliseconds: waitMilliseconds)
            RKMetalStallDebug.record(hypothesisId: "E", location: "PPM.fileRead", milliseconds: readMilliseconds)
            RKMetalStallDebug.record(hypothesisId: "A", location: "PPM.rgbToRGBA", milliseconds: convertMilliseconds)
        }
        while true {
            let waitStartedAt = ProcessInfo.processInfo.systemUptime
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            waitMilliseconds += (ProcessInfo.processInfo.systemUptime - waitStartedAt) * 1000
            let fileSize = (attributes?[.size] as? NSNumber)?.uint64Value ?? UInt64.max
            var raw: Data?
            if fileSize <= UInt64(maxFrameBytes) {
                let readStartedAt = ProcessInfo.processInfo.systemUptime
                raw = try? Data(contentsOf: URL(fileURLWithPath: path))
                readMilliseconds += (ProcessInfo.processInfo.systemUptime - readStartedAt) * 1000
            }
            if let raw {
                // QEMU 头固定 "P6\n<w> <h>\n255\n"
                var i = 0
                func token() -> String? {
                    while i < raw.count, raw[i] == 0x20 || raw[i] == 0x0A || raw[i] == 0x0D || raw[i] == 0x09 { i += 1 }
                    let start = i
                    while i < raw.count, raw[i] != 0x20, raw[i] != 0x0A, raw[i] != 0x0D, raw[i] != 0x09 { i += 1 }
                    guard i > start else { return nil }
                    return String(decoding: raw[start..<i], as: UTF8.self)
                }
                if token() == "P6", let ws = token(), let hs = token(), token() == "255",
                   let w = Int(ws), let h = Int(hs), i < raw.count,
                   let rgbaBytes = validatedRGBAByteCount(width: w, height: h) {
                    i += 1 // maxval 后单个空白分隔符
                    let n = rgbaBytes / 4
                    if raw.count - i >= n * 3 {
                        var rgba = Data(count: rgbaBytes)
                        let convertStartedAt = ProcessInfo.processInfo.systemUptime
                        raw.withUnsafeBytes { (sp: UnsafeRawBufferPointer) in
                            rgba.withUnsafeMutableBytes { (dp: UnsafeMutableRawBufferPointer) in
                                let s = sp.bindMemory(to: UInt8.self).baseAddress!.advanced(by: i)
                                let d = dp.bindMemory(to: UInt8.self).baseAddress!
                                for p in 0..<n {
                                    d[p * 4] = s[p * 3]
                                    d[p * 4 + 1] = s[p * 3 + 1]
                                    d[p * 4 + 2] = s[p * 3 + 2]
                                    d[p * 4 + 3] = 255
                                }
                            }
                        }
                        convertMilliseconds = (ProcessInfo.processInfo.systemUptime - convertStartedAt) * 1000
                        return (w, h, rgba)
                    }
                }
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { return nil }
            usleep(2_000)
        }
        // #endregion debug-point A:ppm-stage-latency
    }

    /// Candidate-only decoder for QEMU's raw x8r8g8b8 screendump. On the
    /// little-endian host the byte order is B,G,R,X; convert directly to the
    /// RGBA frame consumed by RKMetalView without the P6 3-byte repack.
    static func decodeRawFrame(_ path: String, timeout: TimeInterval = 0) -> (Int, Int, Data)? {
        let env = ProcessInfo.processInfo.environment
        let width = max(1, Int(env["REKINDLE_R11_RAW_WIDTH"] ?? "1920") ?? 1920)
        let height = max(1, Int(env["REKINDLE_R11_RAW_HEIGHT"] ?? "1080") ?? 1080)
        guard let bytes = validatedRGBAByteCount(width: width, height: height) else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? -1
            if size == bytes, let raw = try? Data(contentsOf: URL(fileURLWithPath: path)), raw.count == bytes {
                var rgba = Data(count: bytes)
                raw.withUnsafeBytes { sp in
                    rgba.withUnsafeMutableBytes { dp in
                        let s = sp.bindMemory(to: UInt8.self).baseAddress!
                        let d = dp.bindMemory(to: UInt8.self).baseAddress!
                        for p in 0..<(bytes / 4) {
                            d[p * 4] = s[p * 4 + 2]
                            d[p * 4 + 1] = s[p * 4 + 1]
                            d[p * 4 + 2] = s[p * 4]
                            d[p * 4 + 3] = 255
                        }
                    }
                }
                return (width, height, rgba)
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { return nil }
            usleep(2_000)
        }
    }

    /// Candidate-only double-buffered shared-memory decoder. The QEMU side
    /// writes x8r8g8b8 into the inactive slot, then publishes sequence/slot;
    /// retrying when the sequence changes prevents a torn desktop frame.
    static func decodeRawShared(_ path: String, timeout: TimeInterval = 0) -> (Int, Int, Data)? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let headerBytes = 32
        while true {
            let fd = open(path, O_RDONLY)
            if fd >= 0 {
                var st = stat()
                if fstat(fd, &st) == 0, st.st_size >= headerBytes {
                    let mapSize = Int(st.st_size)
                    let mappedOptional = mmap(nil, mapSize, PROT_READ, MAP_SHARED, fd, 0)
                    if let mapped = mappedOptional, mapped != MAP_FAILED {
                        let header = mapped.assumingMemoryBound(to: UInt32.self)
                        let magic = header[0]
                        let width = Int(header[2])
                        let height = Int(header[3])
                        let stride = Int(header[4])
                        let seq1 = header[5]
                        let slot = Int(header[6] & 1)
                        if magic == 0x524b534d, width > 0, height > 0,
                           stride >= width * 4,
                           let bytes = validatedRGBAByteCount(width: width, height: height),
                           mapSize >= headerBytes + stride * height * 2,
                           seq1 != 0 {
                            let src = mapped.advanced(by: headerBytes + slot * stride * height)
                                .assumingMemoryBound(to: UInt8.self)
                            var rgba = Data(count: bytes)
                            rgba.withUnsafeMutableBytes { out in
                                let dst = out.bindMemory(to: UInt8.self).baseAddress!
                                for y in 0..<height {
                                    let row = src.advanced(by: y * stride)
                                    for x in 0..<width {
                                        let si = x * 4
                                        let di = (y * width + x) * 4
                                        dst[di] = row[si + 2]
                                        dst[di + 1] = row[si + 1]
                                        dst[di + 2] = row[si]
                                        dst[di + 3] = 255
                                    }
                                }
                            }
                            let seq2 = header[5]
                            _ = munmap(mapped, mapSize)
                            close(fd)
                            if seq1 == seq2 { return (width, height, rgba) }
                        } else {
                            _ = munmap(mapped, mapSize)
                            close(fd)
                        }
                    } else {
                        close(fd)
                    }
                } else {
                    close(fd)
                }
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { return nil }
            usleep(2_000)
        }
    }

    private static func decodePPMStream(_ fd: Int32, timeout: TimeInterval) -> (Int, Int, Data)? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var raw = Data()
        var headerEnd = -1
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while ProcessInfo.processInfo.systemUptime < deadline {
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                raw.append(contentsOf: chunk[0..<n])
                if headerEnd < 0, let range = raw.range(of: Data("255\n".utf8)) {
                    headerEnd = range.upperBound
                    var i = 0
                    func token() -> String? {
                        while i < headerEnd, raw[i] == 0x20 || raw[i] == 0x0A || raw[i] == 0x0D || raw[i] == 0x09 { i += 1 }
                        let start = i
                        while i < headerEnd, raw[i] != 0x20, raw[i] != 0x0A, raw[i] != 0x0D, raw[i] != 0x09 { i += 1 }
                        guard i > start else { return nil }
                        return String(decoding: raw[start..<i], as: UTF8.self)
                    }
                    guard token() == "P6", let ws = token(), let hs = token(), token() == "255",
                          let w = Int(ws), let h = Int(hs), let rgbaBytes = validatedRGBAByteCount(width: w, height: h) else { return nil }
                    let need = headerEnd + (rgbaBytes / 4) * 3
                    while raw.count < need && ProcessInfo.processInfo.systemUptime < deadline {
                        let m = read(fd, &chunk, chunk.count)
                        if m > 0 { raw.append(contentsOf: chunk[0..<m]) }
                        else { usleep(2_000) }
                    }
                    guard raw.count >= need else { return nil }
                    var rgba = Data(count: rgbaBytes)
                    raw.withUnsafeBytes { sp in
                        rgba.withUnsafeMutableBytes { dp in
                            let s = sp.bindMemory(to: UInt8.self).baseAddress!.advanced(by: headerEnd)
                            let d = dp.bindMemory(to: UInt8.self).baseAddress!
                            for p in 0..<(rgbaBytes / 4) {
                                d[p * 4] = s[p * 3]; d[p * 4 + 1] = s[p * 3 + 1]
                                d[p * 4 + 2] = s[p * 3 + 2]; d[p * 4 + 3] = 255
                            }
                        }
                    }
                    return (w, h, rgba)
                }
            } else {
                usleep(2_000)
            }
        }
        return nil
    }

    // MARK: - W11 RKFB 帧源（guest agent → TCP/virtio-serial → Host TCP → 脏 tile 重组）

    /// listen RKFB 端口，agent 连接后按协议收帧重组 framebuf 发布；
    /// 未连接期间 fallback HMP 低频（booting 开机画面不黑屏），连接建立后独占。
    private func runLoopRKFB(socketPath: String, ppmPath: String) {
        setActiveMode("rkfb-wait")
        let listenFd = socket(AF_INET, SOCK_STREAM, 0)
        guard listenFd >= 0 else { return }
        var on: Int32 = 1
        _ = setsockopt(listenFd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = RKPaths.rkfbPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bindR = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindR == 0, listen(listenFd, 1) == 0 else {
            // 端口被占（如 hostbench 调测中）→ 退回 HMP 基线
            close(listenFd)
            runLoopHMP(socketPath: socketPath, ppmPath: ppmPath)
            return
        }

        var connFd: Int32 = -1
        var pendingFd: Int32 = -1
        var hmpFd: Int32 = -1
        let hmpCommand = Self.monitorScreenDumpCommand(ppmPath: ppmPath)
        // banner 协商的帧参数（连接建立后有效）
        var fw = 0, fh = 0, ftile = 0, ftilesX = 0, ftilesY = 0
        var ftileBytes = 0, ftileCount = 0
        var compressedFrames = false
        var wholeFrameCompressed = false
        var framebuf = Data()

        while isRunning() {
            guard checkMemoryLimit() else { break }
            // 每轮释放 banner、payload、Data 等自动释放对象，避免积累到线程退出。
            autoreleasepool {
                if connFd < 0 {
                    if pendingFd < 0 {
                        var pfd = Darwin.pollfd(fd: listenFd, events: Int16(POLLIN), revents: 0)
                        let r = poll(&pfd, 1, 100)
                        if r > 0, pfd.revents & Int16(POLLIN) != 0 {
                            let c = accept(listenFd, nil, nil)
                            if c >= 0 { pendingFd = c }
                        }
                    }
                    if pendingFd >= 0 {
                        // QEMU chardev 可早于 agent 数分钟连接；异步等完整 banner，期间保持 HMP 开机画面。
                        var pfd = Darwin.pollfd(fd: pendingFd, events: Int16(POLLIN), revents: 0)
                        let r = poll(&pfd, 1, 100)
                        if r > 0, pfd.revents & Int16(POLLIN) != 0 {
                            var hdr = [UInt8](repeating: 0, count: 32)
                            let n = hdr.withUnsafeMutableBytes {
                                recv(pendingFd, $0.baseAddress, $0.count, MSG_PEEK | MSG_DONTWAIT)
                            }
                            if n == hdr.count {
                                if Self.readFull(pendingFd, &hdr), Array(hdr[0..<4]) == Array("RKFB".utf8) {
                                    compressedFrames = Self.u32(hdr, 4) >= 2
                                    wholeFrameCompressed = Self.u32(hdr, 4) >= 3
                                    fw = Int(Self.u32(hdr, 8)); fh = Int(Self.u32(hdr, 12))
                                    ftile = Int(Self.u32(hdr, 20))
                                    ftilesX = Int(Self.u32(hdr, 24)); ftilesY = Int(Self.u32(hdr, 28))
                                    let (tileCount, overflow) = ftilesX.multipliedReportingOverflow(by: ftilesY)
                                    if let frameBytes = Self.validatedRGBAByteCount(width: fw, height: fh),
                                       let tileBytes = Self.validatedRGBAByteCount(width: ftile, height: ftile),
                                       tileBytes <= frameBytes, !overflow, tileCount > 0,
                                       ftilesX == (fw + ftile - 1) / ftile,
                                       ftilesY == (fh + ftile - 1) / ftile {
                                        ftileBytes = tileBytes
                                        ftileCount = tileCount
                                        framebuf = Data(count: frameBytes)
                                        connFd = pendingFd
                                        pendingFd = -1
                                        setActiveMode("rkfb")
                                        if hmpFd >= 0 { close(hmpFd); hmpFd = -1 } // monitor 单客户端，让位
                                    } else {
                                        close(pendingFd)
                                        pendingFd = -1
                                    }
                                } else {
                                    close(pendingFd)
                                    pendingFd = -1
                                }
                            } else if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
                                close(pendingFd)
                                pendingFd = -1
                            }
                        }
                        if pendingFd >= 0, r > 0,
                           pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                            close(pendingFd)
                            pendingFd = -1
                        }
                    }
                    if connFd < 0 {
                        setActiveMode("hmp-fallback")
                        // agent 未连接：HMP 低频保活（booting 阶段可见开机画面）
                        if hmpFd < 0 { hmpFd = Self.monitorConnect(socketPath) }
                        if hmpFd >= 0 {
                            if Self.monitorCommand(hmpFd, hmpCommand),
                               let (w, h, rgba) = Self.decodePPM(ppmPath) {
                                publish(width: w, height: h, pixels: rgba, pixelFormat: .rgba)
                            } else {
                                close(hmpFd); hmpFd = -1
                            }
                        }
                        usleep(100_000) // poll 100ms + HMP ~16ms + 100ms ≈ 5fps
                        return
                    }
                }

                // 有连接：收一帧 [seq u32][dirty u32] + 逐 tile [idx u32][payload]
                var fh8 = [UInt8](repeating: 0, count: 8)
                guard Self.readFull(connFd, &fh8) else {
                    close(connFd); connFd = -1
                    return
                }
                // 方向切换会重启 guest agent，但 QEMU chardev 仍复用同一连接。
                // 新 banner 必须在这里重新协商，否则会被当成损坏帧并永久落回 HMP。
                if Array(fh8[0..<4]) == Array("RKFB".utf8) {
                    var banner = [UInt8](repeating: 0, count: 32)
                    banner.replaceSubrange(0..<8, with: fh8)
                    var tail = [UInt8](repeating: 0, count: 24)
                    guard Self.readFull(connFd, &tail) else {
                        close(connFd); connFd = -1
                        return
                    }
                    banner.replaceSubrange(8..<32, with: tail)
                    let bw = Int(Self.u32(banner, 8)), bh = Int(Self.u32(banner, 12))
                    let bt = Int(Self.u32(banner, 20))
                    let bx = Int(Self.u32(banner, 24)), by = Int(Self.u32(banner, 28))
                    let (tileCount, overflow) = bx.multipliedReportingOverflow(by: by)
                    compressedFrames = Self.u32(banner, 4) >= 2
                    wholeFrameCompressed = Self.u32(banner, 4) >= 3
                    if let frameBytes = Self.validatedRGBAByteCount(width: bw, height: bh),
                       let tileBytes = Self.validatedRGBAByteCount(width: bt, height: bt),
                       tileBytes <= frameBytes, !overflow, tileCount > 0,
                       bx == (bw + bt - 1) / bt, by == (bh + bt - 1) / bt {
                        fw = bw; fh = bh; ftile = bt; ftilesX = bx; ftilesY = by
                        ftileBytes = tileBytes; ftileCount = tileCount
                        framebuf = Data(count: frameBytes)
                        print("[framesource] rkfb re-banner \(bw)x\(bh) tile=\(bt) \(bx)x\(by)")
                        fflush(stdout)
                        return
                    }
                    close(connFd); connFd = -1
                    return
                }
                let dirty = Int(Self.u32(fh8, 4))
                guard dirty <= ftileCount else {
                    close(connFd); connFd = -1
                    return
                }
                if wholeFrameCompressed && dirty == ftileCount {
                    var lenBuf = [UInt8](repeating: 0, count: 4)
                    guard Self.readFull(connFd, &lenBuf) else {
                        close(connFd); connFd = -1
                        return
                    }
                    let compressedLen = Int(Self.u32(lenBuf, 0))
                    guard compressedLen > 0, compressedLen <= framebuf.count * 2 + 1024 else {
                        close(connFd); connFd = -1
                        return
                    }
                    var compressed = [UInt8](repeating: 0, count: compressedLen)
                    guard Self.readFull(connFd, &compressed) else {
                        close(connFd); connFd = -1
                        return
                    }
                    let frameBytes = framebuf.count
                    let decoded = framebuf.withUnsafeMutableBytes { dst in
                        compressed.withUnsafeBytes { src in
                            compression_decode_buffer(
                                dst.bindMemory(to: UInt8.self).baseAddress!, frameBytes,
                                src.bindMemory(to: UInt8.self).baseAddress!, compressed.count,
                                nil, COMPRESSION_ZLIB)
                        }
                    }
                    guard decoded == framebuf.count else {
                        close(connFd); connFd = -1
                        return
                    }
                    publish(width: fw, height: fh, pixels: framebuf, pixelFormat: .rgba)
                    return
                }
                var idxBuf = [UInt8](repeating: 0, count: 4)
                var payload = [UInt8](repeating: 0, count: ftileBytes)
                var ok = true
                for _ in 0..<dirty {
                    guard Self.readFull(connFd, &idxBuf) else { ok = false; break }
                    let rawTi = Self.u32(idxBuf, 0)
                    let compressedTile = compressedFrames && (rawTi & 0x80000000) != 0
                    let ti = Int(rawTi & 0x7fffffff)
                    guard ti >= 0, ti < ftileCount else { ok = false; break }
                    let tx = ti % ftilesX, ty = ti / ftilesX
                    let x0 = tx * ftile, y0 = ty * ftile
                    let x1 = min(x0 + ftile, fw), y1 = min(y0 + ftile, fh)
                    let rowBytes = (x1 - x0) * 4, rows = y1 - y0
                    let decodedCount = rowBytes * rows
                    if compressedTile {
                        var lenBuf = [UInt8](repeating: 0, count: 4)
                        guard Self.readFull(connFd, &lenBuf) else { ok = false; break }
                        let compressedLen = Int(Self.u32(lenBuf, 0))
                        guard compressedLen > 0, compressedLen <= decodedCount * 2 + 1024 else { ok = false; break }
                        var compressed = [UInt8](repeating: 0, count: compressedLen)
                        guard Self.readFull(connFd, &compressed) else { ok = false; break }
                        var decoded = [UInt8](repeating: 0, count: decodedCount)
                        let n = decoded.withUnsafeMutableBytes { dst in
                            compressed.withUnsafeBytes { src in
                                compression_decode_buffer(
                                    dst.bindMemory(to: UInt8.self).baseAddress!, decodedCount,
                                    src.bindMemory(to: UInt8.self).baseAddress!, compressed.count,
                                    nil, COMPRESSION_ZLIB)
                            }
                        }
                        guard n == decodedCount else { ok = false; break }
                        framebuf.withUnsafeMutableBytes { dp in
                            let base = dp.bindMemory(to: UInt8.self).baseAddress!
                            decoded.withUnsafeBytes { sp in
                                let s = sp.bindMemory(to: UInt8.self).baseAddress!
                                for y in 0..<rows {
                                    memcpy(base + (y0 + y) * fw * 4 + x0 * 4, s + y * rowBytes, rowBytes)
                                }
                            }
                        }
                    } else {
                        guard Self.readFull(connFd, &payload, count: decodedCount) else { ok = false; break }
                        framebuf.withUnsafeMutableBytes { dp in
                            let base = dp.bindMemory(to: UInt8.self).baseAddress!
                            payload.withUnsafeBytes { sp in
                                let s = sp.bindMemory(to: UInt8.self).baseAddress!
                                for y in 0..<rows {
                                    memcpy(base + (y0 + y) * fw * 4 + x0 * 4, s + y * rowBytes, rowBytes)
                                }
                            }
                        }
                    }
                }
                guard ok else { close(connFd); connFd = -1; return }
                publish(width: fw, height: fh, pixels: framebuf, pixelFormat: .rgba)
            }
        }
        if connFd >= 0 { close(connFd) }
        if pendingFd >= 0 { close(pendingFd) }
        if hmpFd >= 0 { close(hmpFd) }
        close(listenFd)
    }

    /// 读满 count 字节（TCP 流式，read 可能短读）；EOF/错误返回 false
    private static func readFull(_ fd: Int32, _ buf: inout [UInt8], count: Int? = nil) -> Bool {
        let total = count ?? buf.count
        var off = 0
        while off < total {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress!.advanced(by: off), total - off) }
            guard n > 0 else { return false }
            off += n
        }
        return true
    }

    private static func u32(_ b: [UInt8], _ off: Int) -> UInt32 {
        UInt32(b[off]) | UInt32(b[off + 1]) << 8 | UInt32(b[off + 2]) << 16 | UInt32(b[off + 3]) << 24
    }
}

/// `Rekindle --framebench [秒]`：无头帧源自检（W8 取证，不依赖 GUI 会话）
enum RKFrameSourceSelfTest {
    @discardableResult
    static func run(seconds: Int) -> Int32 {
        let duration = max(1, seconds)
        let isAndroid11 = RKEmulatorSettings.load().androidVersion == .android11
        let sock = isAndroid11 ? RKPaths.android11MonitorSock : RKPaths.monitorSock
        let ppm = isAndroid11 ? RKPaths.android11LiveFramePPM : RKPaths.liveFramePPM
        let src = RKFrameSource()
        let fps = max(1, Int(ProcessInfo.processInfo.environment["RK_FRAMEBENCH_FPS"] ?? "60") ?? 60)
        src.start(socketPath: sock, ppmPath: ppm, targetFps: fps, forceHMP: true)
        let t0 = ProcessInfo.processInfo.systemUptime
        for second in 1...duration {
            sleep(1)
            guard src.isRunning() else { break }
            if second == 1 || second % 10 == 0 {
                let footprintMB = RKFrameSource.physicalFootprint().map { "\($0 / 1024 / 1024)MB" } ?? "unknown"
                let frameSize = src.latest.map { "\($0.width)x\($0.height)" } ?? "none"
                print("[framebench] t=\(second)s fps=\(src.publishedFPS) total=\(src.totalPublished) frame=\(frameSize) footprint=\(footprintMB)")
                fflush(stdout)
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        let mode = src.activeMode
        let total = src.totalPublished
        let currentFPS = src.publishedFPS
        let f = src.latest
        let lastAge = src.lastFrameAge
        src.stop()
        let age = lastAge.map { String(format: "%.2fs", $0) } ?? "n/a"
        if let f {
            print("framebench: mode=\(mode) total=\(total) elapsed=\(String(format: "%.2f", elapsed))s fps=\(String(format: "%.2f", Double(total) / elapsed)) currentFPS=\(currentFPS) last=\(f.width)x\(f.height) lastAge=\(age)")
            return 0
        }
        print("framebench: mode=\(mode) total=\(total) elapsed=\(String(format: "%.2f", elapsed))s（monitor \(sock) 不可用或帧源已停止）")
        return 1
    }
}
