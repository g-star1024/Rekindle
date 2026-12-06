import Foundation
import Darwin

/// QMP input-send-event：键盘与兼容鼠标路径。
/// 指针优先使用项目既有 /dev/uinput 虚拟触摸屏，Host 光标保持原生，Guest 不再绘制第二根光标。
/// 移动事件单在途、最新坐标覆盖，避免高频事件在串行队列中堆积。
final class RKInputSender: @unchecked Sendable {
    // Input events must retain ordering, but should not compete with
    // background frame/file work when the QEMU main loop is busy.  Keep the
    // queue serial and promote only this latency-sensitive path.
    private let queue = DispatchQueue(label: "rk.inputsender", qos: .userInteractive)
    // Android 11 candidate only: do not serialize pointer events behind a
    // delayed advisory QMP reply. Replies are drained opportunistically.
    private var fastInputReplies: Bool {
        ProcessInfo.processInfo.environment["REKINDLE_R11_FAST_INPUT"] == "1"
    }
    private var traceInputLatency: Bool {
        ProcessInfo.processInfo.environment["REKINDLE_R11_INPUT_TRACE"] == "1"
    }
    // Android 11/Houdini cannot retire 120 Hz pointer updates reliably; keep
    // only the latest move and flush at display cadence to limit input backlog.
    private let moveFlushInterval: TimeInterval = 1.0 / 60.0
    private var socket: Int32 = -1
    private var activeSocketPath: String?
    private var buffer = Data()
    private var connectionGeneration = 0

    private let moveLock = NSLock()
    private let modeLock = NSLock()
    private var touchMode = false
    private var qmpMultiTouch = false
    private var latestX = 50.0
    private var latestY = 50.0
    private var pendingMove: (x: Double, y: Double)?
    private var moveFlushScheduled = false

    private var touchProcess: Process?
    private var touchStdin: FileHandle?
    private var touchWidth = 1280
    private var touchHeight = 720
    private var touchLogicalWidth = 1280
    private var touchLogicalHeight = 720
    private var leftPressed = false
    private var touchSwipeInProgress = false

    var isTouchMode: Bool {
        modeLock.lock()
        defer { modeLock.unlock() }
        return touchMode || qmpMultiTouch
    }

    private func setTouchMode(_ value: Bool) {
        modeLock.lock()
        touchMode = value
        modeLock.unlock()
    }

    func start(socketPath: String, multiTouch: Bool = false) {
        queue.async {
            self.modeLock.lock()
            self.qmpMultiTouch = multiTouch
            self.modeLock.unlock()
            self.connectionGeneration += 1
            let generation = self.connectionGeneration
            if self.socket >= 0 { close(self.socket); self.socket = -1 }
            self.activeSocketPath = socketPath
            self.buffer.removeAll()
            self.connectOnQueue(socketPath: socketPath, generation: generation, remainingAttempts: 100)
        }
    }

    private func connectOnQueue(socketPath: String, generation: Int, remainingAttempts: Int) {
        guard generation == connectionGeneration else { return }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { print("[input] socket err: \(errno)"); return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let ok = socketPath.withCString { cstr in
            _ = withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
                strcpy(UnsafeMutableRawPointer(pathPtr).assumingMemoryBound(to: CChar.self), cstr)
            }
            return Darwin.connect(fd, withUnsafePointer(to: &addr) {
                UnsafeRawPointer($0).assumingMemoryBound(to: sockaddr.self)
            }, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
        guard ok == 0 else {
            let connectError = errno
            close(fd)
            guard remainingAttempts > 1, generation == connectionGeneration else {
                print("[input] connect err: \(connectError)")
                return
            }
            queue.asyncAfter(deadline: .now() + 0.1) {
                self.connectOnQueue(socketPath: socketPath, generation: generation,
                                    remainingAttempts: remainingAttempts - 1)
            }
            return
        }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        socket = fd
        buffer.removeAll()
        guard readlineOnQueue() != nil,
              sendJSONOnQueue(["execute": "qmp_capabilities"]),
              readlineOnQueue() != nil else {
            close(fd)
            socket = -1
            buffer.removeAll()
            return
        }
        print("[input] QMP connected \(socketPath)")
    }

    func startTouch(
        adbPath: String, serial: String,
        width: Int, height: Int, physicalWidth: Int, physicalHeight: Int
    ) {
        queue.async {
            self.stopTouchOnQueue()
            self.touchWidth = max(2, physicalWidth)
            self.touchHeight = max(2, physicalHeight)
            self.touchLogicalWidth = max(2, width)
            self.touchLogicalHeight = max(2, height)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: adbPath)
            process.arguments = [
                "-s", serial, "shell", "/data/local/tmp/vtouch",
                "\(self.touchWidth)", "\(self.touchHeight)",
            ]
            process.standardInput = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] terminated in
                guard let self else { return }
                self.queue.async {
                    if self.touchProcess === terminated {
                        self.touchStdin = nil
                        self.touchProcess = nil
                        self.leftPressed = false
                        self.setTouchMode(false)
                    }
                }
            }
            do {
                try process.run()
                self.touchProcess = process
                self.touchStdin = (process.standardInput as? Pipe)?.fileHandleForWriting
                self.setTouchMode(true)
                print("[input] virtual touchscreen started \(width)x\(height)")
            } catch {
                print("[input] virtual touchscreen failed: \(error.localizedDescription)")
            }
        }
    }

    func stopTouch() {
        queue.async { self.stopTouchOnQueue() }
    }

    func stop() {
        moveLock.lock()
        pendingMove = nil
        moveFlushScheduled = false
        moveLock.unlock()
        queue.async {
            self.connectionGeneration += 1
            self.stopTouchOnQueue()
            self.activeSocketPath = nil
            if self.socket >= 0 { close(self.socket); self.socket = -1 }
        }
    }

    func moveTo(x: Double, y: Double) {
        let point = (x: min(100, max(0, x)), y: min(100, max(0, y)))
        moveLock.lock()
        latestX = point.x
        latestY = point.y
        pendingMove = point
        if moveFlushScheduled {
            moveLock.unlock()
            return
        }
        moveFlushScheduled = true
        moveLock.unlock()
        queue.asyncAfter(deadline: .now() + self.moveFlushInterval) { self.flushMove() }
    }

    func pressLeft(_ down: Bool) {
        queue.async {
            guard self.leftPressed != down else { return }
            let point = self.currentPoint()
            if self.touchStdin != nil {
                let command = down ? "down" : "up"
                if self.writeTouchOnQueue(command, point: point) {
                    self.leftPressed = down
                    return
                }
            }
            if self.qmpMultiTouch {
                self.performSend(self.multiTouchEvents(point, phase: down ? "begin" : "end"))
                self.leftPressed = down
                return
            }
            // Android pointer mapper 必须在同一输入帧收到绝对坐标与 down，否则会落在默认中心。
            var events = down ? self.absoluteEvents(point) : []
            events.append(["type": "btn", "data": ["button": "left", "down": down]])
            self.performSend(events)
            self.leftPressed = down
        }
    }

    func swipe(next: Bool) {
        queue.async {
            guard self.touchStdin != nil, !self.leftPressed, !self.touchSwipeInProgress else { return }
            self.touchSwipeInProgress = true
            let start = (x: next ? 82.0 : 18.0, y: 50.0)
            let end = (x: next ? 18.0 : 82.0, y: 50.0)
            self.writeTouchOnQueue("down", point: start)
            for step in 1...6 {
                self.queue.asyncAfter(deadline: .now() + Double(step) * 0.024) {
                    let progress = Double(step) / 6
                    let point = (x: start.x + (end.x - start.x) * progress, y: start.y)
                    self.writeTouchOnQueue(step == 6 ? "up" : "move", point: point)
                    if step == 6 { self.touchSwipeInProgress = false }
                }
            }
        }
    }

    func key(_ code: String, down: Bool) {
        queue.async {
            // QMP InputKeyEvent.key 自 QEMU 7.1 起为 KeyValue 联合类型，
            // 直接传字符串会被拒绝（Invalid parameter type ... expected: object）。
            let value: [String: Any] = ["type": "qcode", "data": code]
            self.performSend([["type": "key", "data": ["key": value, "down": down]]])
        }
    }

    private func flushMove() {
        moveLock.lock()
        let pending = pendingMove
        pendingMove = nil
        moveLock.unlock()
        guard let point = pending else {
            finishMoveFlush()
            return
        }
        if qmpMultiTouch {
            if leftPressed {
                performSend(multiTouchEvents(point, phase: "data"))
            }
            finishMoveFlush()
            return
        }
        if touchStdin != nil, !leftPressed {
            // 真触摸模式没有悬停事件；不再移动 Guest 鼠标，避免与 Host 原生光标并存。
            finishMoveFlush()
            return
        }
        if touchStdin != nil, leftPressed,
           writeTouchOnQueue("move", point: point) {
            finishMoveFlush()
            return
        }
        sendAbsoluteOnQueue(point)
        finishMoveFlush()
    }

    private func finishMoveFlush() {
        moveLock.lock()
        let hasMore = pendingMove != nil
        if !hasMore { moveFlushScheduled = false }
        moveLock.unlock()
        if hasMore {
            queue.asyncAfter(deadline: .now() + self.moveFlushInterval) { self.flushMove() }
        }
    }

    private func currentPoint() -> (x: Double, y: Double) {
        moveLock.lock()
        defer { moveLock.unlock() }
        return (latestX, latestY)
    }

    private func absoluteEvents(_ point: (x: Double, y: Double)) -> [[String: Any]] {
        let ax = Int(point.x * 32767 / 100)
        let ay = Int(point.y * 32767 / 100)
        return [
            ["type": "abs", "data": ["axis": "x", "value": ax]],
            ["type": "abs", "data": ["axis": "y", "value": ay]],
        ]
    }

    private func multiTouchEvents(_ point: (x: Double, y: Double), phase: String) -> [[String: Any]] {
        let ax = Int(point.x * 32767 / 100)
        let ay = Int(point.y * 32767 / 100)
        var events: [[String: Any]] = []
        if phase == "begin" || phase == "end" {
            events.append([
                "type": "mtt",
                "data": [
                    "type": phase, "slot": 0, "tracking-id": phase == "begin" ? 1 : -1,
                    "axis": "x", "value": 0,
                ],
            ])
            events.append([
                "type": "btn",
                "data": ["button": "touch", "down": phase == "begin"],
            ])
        }
        if phase != "end" {
            events.append([
                "type": "mtt",
                "data": ["type": "data", "slot": 0, "tracking-id": 1, "axis": "x", "value": ax],
            ])
            events.append([
                "type": "mtt",
                "data": ["type": "data", "slot": 0, "tracking-id": 1, "axis": "y", "value": ay],
            ])
        }
        return events
    }

    private func sendAbsoluteOnQueue(_ point: (x: Double, y: Double)) {
        performSend(absoluteEvents(point))
    }

    @discardableResult
    private func writeTouchOnQueue(_ command: String, point: (x: Double, y: Double)) -> Bool {
        guard let handle = touchStdin else { return false }
        var physicalX = point.x
        if touchLogicalWidth < touchLogicalHeight, touchWidth > touchHeight {
            // wm size 竖屏内容居中放在横向物理帧内；InputReader 也按该物理视口反算逻辑坐标。
            let frameWidth = Double(touchHeight) * Double(touchLogicalWidth) / Double(touchLogicalHeight)
            let frameWidthPercent = frameWidth / Double(touchWidth) * 100
            physicalX = (100 - frameWidthPercent) / 2 + point.x * frameWidthPercent / 100
        }
        let x = Int((physicalX * Double(touchWidth - 1) / 100).rounded())
        let y = Int((point.y * Double(touchHeight - 1) / 100).rounded())
        let line = command == "up" ? "up\n" : "\(command) \(x) \(y)\n"
        do {
            try handle.write(contentsOf: Data(line.utf8))
            return true
        } catch {
            print("[input] virtual touchscreen write failed: \(error.localizedDescription)")
            touchStdin = nil
            leftPressed = false
            touchSwipeInProgress = false
            setTouchMode(false)
            if let process = touchProcess {
                touchProcess = nil
                if process.isRunning { process.terminate() }
            }
            return false
        }
    }

    private func stopTouchOnQueue() {
        touchStdin = nil
        leftPressed = false
        touchSwipeInProgress = false
        setTouchMode(false)
        if let process = touchProcess {
            touchProcess = nil
            if process.isRunning { process.terminate() }
        }
    }

    private func performSend(_ events: [[String: Any]]) {
        guard let socketPath = activeSocketPath else { return }
        let started = traceInputLatency ? ProcessInfo.processInfo.systemUptime : 0
        defer {
            if traceInputLatency {
                let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
                if elapsedMs >= 20 {
                    let latency = String(format: "%.1f", elapsedMs)
                    print("[input] QMP send \(events.count) events took \(latency) ms fast=\(fastInputReplies)")
                }
            }
        }
        // QMP 被 reboot/断链关闭后，在发送前懒重连；失败时重连并重发一次。
        for _ in 0..<2 {
            if socket < 0 {
                connectOnQueue(socketPath: socketPath, generation: connectionGeneration, remainingAttempts: 1)
            }
            guard socket >= 0 else { return }
            if sendJSONOnQueue(["execute": "input-send-event", "arguments": ["events": events]]) {
                if fastInputReplies {
                    drainInputRepliesOnQueue()
                    return
                }
                guard let response = readlineOnQueue() else {
                    if socket >= 0 { close(socket) }
                    socket = -1
                    buffer.removeAll()
                    continue
                }
                if let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
                   let error = object["error"] {
                    print("[input] QMP input-send-event error: \(error)")
                }
                return
            }
            if socket >= 0 { close(socket) }
            socket = -1
            buffer.removeAll()
        }
    }

    private func drainInputRepliesOnQueue() {
        guard socket >= 0 else { return }
        var bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(socket, &bytes, bytes.count, MSG_DONTWAIT)
            if n > 0 { continue }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
            if n == 0 {
                close(socket)
                socket = -1
                buffer.removeAll()
            }
            return
        }
    }

    @discardableResult
    private func sendJSONOnQueue(_ obj: [String: Any]) -> Bool {
        guard socket >= 0, let data = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        var payload = data
        payload.append(0x0A)
        var offset = 0
        while offset < payload.count {
            let written = payload.withUnsafeBytes { bytes -> Int in
                guard let ptr = bytes.baseAddress else { return -1 }
                return Darwin.write(socket, ptr.advanced(by: offset), payload.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    @discardableResult
    private func readlineOnQueue() -> Data? {
        while !buffer.contains(0x0A) {
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(socket, &chunk, chunk.count)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
        guard let newline = buffer.firstIndex(of: 0x0A) else { return nil }
        let line = buffer.prefix(upTo: newline)
        buffer.removeSubrange(...newline)
        return Data(line)
    }
}
