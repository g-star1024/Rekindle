import XCTest
@testable import Rekindle

final class RKFrameSourceTests: XCTestCase {
    func testScreenDumpCommandQuotesPathContainingSpaces() {
        let path = "/Users/test/Library/Application Support/Rekindle/images/android11/state/screen.ppm"

        XCTAssertEqual(
            RKFrameSource.monitorScreenDumpCommand(ppmPath: path),
            "screendump \"/Users/test/Library/Application Support/Rekindle/images/android11/state/screen.ppm\""
        )
    }

    func testScreenDumpCommandEscapesBackslashesAndQuotes() {
        XCTAssertEqual(
            RKFrameSource.monitorScreenDumpCommand(ppmPath: "/tmp/a\\b\"c/screen.ppm"),
            "screendump \"/tmp/a\\\\b\\\"c/screen.ppm\""
        )
    }

    func testMonitorErrorExtractsCommandFailure() {
        let response = "screendump /tmp/path with space.ppm\r\nError: Device 'with' not found\r\n(qemu) "

        XCTAssertEqual(
            RKFrameSource.monitorError(in: response),
            "Error: Device 'with' not found"
        )
    }

    func testMonitorErrorIgnoresSuccessfulResponse() {
        XCTAssertNil(RKFrameSource.monitorError(in: "screendump \"/tmp/screen.ppm\"\r\n(qemu) "))
    }

    func testMonitorResponseAcceptsMoreThan64FragmentedReads() {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds), 0)
        defer {
            close(fds[0])
            close(fds[1])
        }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        XCTAssertEqual(setsockopt(fds[0], SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)), 0)
        var bufferSize = 1024 * 1024
        XCTAssertEqual(setsockopt(fds[0], SOL_SOCKET, SO_RCVBUF, &bufferSize, socklen_t(MemoryLayout<Int>.size)), 0)
        XCTAssertEqual(setsockopt(fds[1], SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int>.size)), 0)
        let response = String(repeating: "x", count: 100) + "\r\n(qemu) "
        for byte in response.utf8 {
            XCTAssertEqual(send(fds[1], [byte], 1, 0), 1)
        }

        XCTAssertEqual(RKFrameSource.readUntilPrompt(fds[0], timeout: 5), response)
    }

    func testDecodePPMWaitsForCompleteFrame() throws {
        let path = NSTemporaryDirectory() + "rk-frame-source-delayed.ppm"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let header = Data("P6\n2 1\n255\n".utf8)
        try (header + Data([1, 2])).write(to: URL(fileURLWithPath: path))

        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {
            try? (header + Data([1, 2, 3, 4, 5, 6])).write(to: URL(fileURLWithPath: path))
        }

        let frame = RKFrameSource.decodePPM(path, timeout: 1)
        XCTAssertEqual(frame?.0, 2)
        XCTAssertEqual(frame?.1, 1)
        XCTAssertEqual(frame?.2.count, 8)
    }

    func testDecodePPMWaitsForFileCreation() throws {
        let path = NSTemporaryDirectory() + "rk-frame-source-delayed.ppm"
        defer { try? FileManager.default.removeItem(atPath: path) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            let ppm = Data("P6\n1 1\n255\n".utf8) + Data([1, 2, 3])
            try? ppm.write(to: URL(fileURLWithPath: path))
        }

        let frame = RKFrameSource.decodePPM(path, timeout: 0.3)

        XCTAssertEqual(frame?.0, 1)
        XCTAssertEqual(frame?.1, 1)
        XCTAssertEqual(frame?.2, Data([1, 2, 3, 255]))
    }

    func testDecodePPMRejectsIncompleteFrameAfterTimeout() throws {
        let path = NSTemporaryDirectory() + "rk-frame-source-incomplete.ppm"
        defer { try? FileManager.default.removeItem(atPath: path) }
        try Data("P6\n2 1\n255\n".utf8).write(to: URL(fileURLWithPath: path))

        XCTAssertNil(RKFrameSource.decodePPM(path, timeout: 0.01))
    }

    func testDecodeRawFrameSwizzlesX8R8G8B8() throws {
        let path = NSTemporaryDirectory() + "rk-frame-source-raw-\(UUID().uuidString).bin"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let oldWidth = getenv("REKINDLE_R11_RAW_WIDTH").map { String(cString: $0) }
        let oldHeight = getenv("REKINDLE_R11_RAW_HEIGHT").map { String(cString: $0) }
        setenv("REKINDLE_R11_RAW_WIDTH", "2", 1)
        setenv("REKINDLE_R11_RAW_HEIGHT", "1", 1)
        defer {
            if let oldWidth { setenv("REKINDLE_R11_RAW_WIDTH", oldWidth, 1) } else { unsetenv("REKINDLE_R11_RAW_WIDTH") }
            if let oldHeight { setenv("REKINDLE_R11_RAW_HEIGHT", oldHeight, 1) } else { unsetenv("REKINDLE_R11_RAW_HEIGHT") }
        }
        try Data([30, 20, 10, 255, 60, 50, 40, 255]).write(to: URL(fileURLWithPath: path))
        let frame = RKFrameSource.decodeRawFrame(path, timeout: 0.1)
        XCTAssertEqual(frame?.0, 2)
        XCTAssertEqual(frame?.1, 1)
        XCTAssertEqual(frame?.2, Data([10, 20, 30, 255, 40, 50, 60, 255]))
    }

    func testDecodeRawSharedReadsPublishedSlot() throws {
        let path = NSTemporaryDirectory() + "rk-frame-source-shared-\(UUID().uuidString).bin"
        defer { try? FileManager.default.removeItem(atPath: path) }
        var bytes = Data(repeating: 0, count: 32 + 8 * 2)
        bytes.withUnsafeMutableBytes { raw in
            let h = raw.bindMemory(to: UInt32.self).baseAddress!
            h[0] = 0x524b534d; h[1] = 1; h[2] = 2; h[3] = 1
            h[4] = 8; h[5] = 1; h[6] = 1
            let pixels = raw.baseAddress!.advanced(by: 32).assumingMemoryBound(to: UInt8.self).advanced(by: 8)
            pixels[0] = 30; pixels[1] = 20; pixels[2] = 10; pixels[3] = 255
            pixels[4] = 60; pixels[5] = 50; pixels[6] = 40; pixels[7] = 255
        }
        try bytes.write(to: URL(fileURLWithPath: path))
        let frame = RKFrameSource.decodeRawShared(path, timeout: 0.1)
        XCTAssertEqual(frame?.0, 2)
        XCTAssertEqual(frame?.1, 1)
        XCTAssertEqual(frame?.2, Data([10, 20, 30, 255, 40, 50, 60, 255]))
    }

    func testHMPStreamCandidatePublishesFIFOFrame() throws {
        let root = NSTemporaryDirectory() + "rk-hmp-fifo-\(UUID().uuidString)"
        let monitorPath = root + ".sock"
        let fifoPath = root + ".fifo"
        mkdir(root, 0o700)
        var oldValue: String?
        if let value = getenv("RK_HMP_STREAM_FIFO") { oldValue = String(cString: value) }
        setenv("RK_HMP_STREAM_FIFO", "1", 1)

        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(server, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(monitorPath.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindResult, 0)
        XCTAssertEqual(listen(server, 1), 0)

        DispatchQueue.global().async {
            var clientAddress = sockaddr_un()
            var length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let client = withUnsafeMutablePointer(to: &clientAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(server, $0, &length)
                }
            }
            guard client >= 0 else { return }
            _ = "(qemu) ".withCString { send(client, $0, 7, 0) }
            var command = [UInt8](repeating: 0, count: 128)
            _ = read(client, &command, command.count)
            let fifoFD = open(fifoPath, O_WRONLY)
            let ppm = Data("P6\n2 1\n255\n".utf8) + Data([1, 2, 3, 4, 5, 6])
            ppm.withUnsafeBytes { _ = write(fifoFD, $0.baseAddress, ppm.count) }
            close(fifoFD)
            _ = "(qemu) ".withCString { send(client, $0, 7, 0) }
            close(client)
        }

        let source = RKFrameSource(memoryLimit: 64 * 1024 * 1024)
        source.start(socketPath: monitorPath, ppmPath: fifoPath, targetFps: 60, forceHMP: true)
        let deadline = Date().addingTimeInterval(2)
        while source.latest == nil && Date() < deadline { usleep(10_000) }
        let frame = source.latest
        source.stop()
        close(server)
        XCTAssertEqual(frame?.width, 2)
        XCTAssertEqual(frame?.height, 1)
        XCTAssertEqual(frame?.pixels, Data([1, 2, 3, 255, 4, 5, 6, 255]))
        if let oldValue { setenv("RK_HMP_STREAM_FIFO", oldValue, 1) }
        else { unsetenv("RK_HMP_STREAM_FIFO") }
        try? FileManager.default.removeItem(atPath: root)
        unlink(monitorPath)
        unlink(fifoPath)
    }

    func testHMPStreamAgainstIsolatedQEMUWhenConfigured() throws {
        guard let monitorPath = ProcessInfo.processInfo.environment["RK_HMP_QEMU_MONITOR"] else {
            throw XCTSkip("设置 RK_HMP_QEMU_MONITOR 后运行真实隔离 QEMU 帧源验证")
        }
        let fifoPath = NSTemporaryDirectory() + "rk-hmp-qemu-\(UUID().uuidString).fifo"
        defer { unlink(fifoPath) }
        let oldValue = getenv("RK_HMP_STREAM_FIFO").map { String(cString: $0) }
        setenv("RK_HMP_STREAM_FIFO", "1", 1)
        defer {
            if let oldValue { setenv("RK_HMP_STREAM_FIFO", oldValue, 1) }
            else { unsetenv("RK_HMP_STREAM_FIFO") }
        }

        let source = RKFrameSource(memoryLimit: 256 * 1024 * 1024)
        source.start(socketPath: monitorPath, ppmPath: fifoPath, targetFps: 30, forceHMP: true)
        let deadline = Date().addingTimeInterval(8)
        while source.latest == nil && Date() < deadline { usleep(10_000) }
        let frame = source.latest
        let published = source.totalPublished
        let mode = source.activeMode
        source.stop()
        XCTAssertNotNil(frame)
        XCTAssertGreaterThan(published, 0)
        XCTAssertEqual(mode, "hmp-fifo")
        XCTAssertGreaterThan(frame?.width ?? 0, 0)
        XCTAssertGreaterThan(frame?.height ?? 0, 0)
        XCTAssertEqual(frame?.pixels.count, (frame?.width ?? 0) * (frame?.height ?? 0) * 4)
    }

    func testValidatedRGBAByteCountAccepts1080p() {
        XCTAssertEqual(RKFrameSource.validatedRGBAByteCount(width: 1920, height: 1080), 1920 * 1080 * 4)
    }

    func testValidatedRGBAByteCountRejectsInvalidOrOversizedFrames() {
        XCTAssertNil(RKFrameSource.validatedRGBAByteCount(width: 0, height: 1080))
        XCTAssertNil(RKFrameSource.validatedRGBAByteCount(width: Int.max, height: 2))
        XCTAssertNil(RKFrameSource.validatedRGBAByteCount(width: RKFrameSource.maxFrameBytes / 4 + 1, height: 1))
    }

    func testMonitorResponseRejectsMoreThanLimit() {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer {
            close(fds[0])
            close(fds[1])
        }
        let response = Data(repeating: 0x78, count: RKFrameSource.maxMonitorResponseBytes + 1)
        let writer = DispatchGroup()
        writer.enter()
        DispatchQueue.global().async {
            defer { writer.leave() }
            response.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < response.count {
                    let sent = send(fds[1], base.advanced(by: offset), response.count - offset, 0)
                    guard sent > 0 else { return }
                    offset += sent
                }
            }
        }

        XCTAssertNil(RKFrameSource.readUntilPrompt(fds[0], timeout: 2))
        XCTAssertEqual(writer.wait(timeout: .now() + 2), .success)
    }

    func testMemoryLimitStopsSourceAndReportsFailure() {
        let source = RKFrameSource(memoryLimit: 1, footprintProvider: { 2 })
        let reported = expectation(description: "memory limit reported")
        var message: String?
        source.onFatalError = {
            message = $0
            reported.fulfill()
        }
        let path = NSTemporaryDirectory() + "rk-frame-source-no-monitor-\(UUID().uuidString)"

        source.start(socketPath: path, ppmPath: path + ".ppm", targetFps: 1, forceHMP: true)

        wait(for: [reported], timeout: 2)
        XCTAssertEqual(source.activeMode, "error")
        XCTAssertNil(source.latest)
        XCTAssertTrue(message?.contains("安全上限") == true)
        source.stop()
    }
}
