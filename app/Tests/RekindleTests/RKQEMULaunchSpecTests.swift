import XCTest
@testable import Rekindle

final class RKQEMULaunchSpecTests: XCTestCase {
    func testAndroid9KeepsExistingBootChain() {
        var config = RKEmulatorSettings.default
        config.androidVersion = .android9

        let spec = RKQEMULaunchSpec.make(for: config)
        let arguments = spec.arguments.joined(separator: " ")

        XCTAssertEqual(spec.version, .android9)
        XCTAssertEqual(spec.executable, RKPaths.qemuBin)
        XCTAssertTrue(arguments.contains("-name rekindle-m1"))
        XCTAssertTrue(arguments.contains(RKPaths.disk("boot.raw")))
        XCTAssertTrue(arguments.contains(RKPaths.disk("system.qcow2")))
        XCTAssertTrue(arguments.contains(RKPaths.disk("data.qcow2")))
        XCTAssertTrue(arguments.contains("file=\(RKPaths.disk("data.qcow2")),format=qcow2"))
        XCTAssertTrue(arguments.contains("-device VGA"))
        XCTAssertTrue(arguments.contains("-cpu host,pmu=off"))
        XCTAssertTrue(arguments.contains("guest_tso4=off"))
        XCTAssertTrue(arguments.contains("DALVIK_HEAPSIZE=256m"))
        XCTAssertTrue(arguments.contains("name=cc.rekindle.rkfb"))
        XCTAssertTrue(spec.arguments.contains("virtio-multitouch-pci"))
        XCTAssertFalse(spec.arguments.contains("virtio-tablet-pci"))
        XCTAssertEqual(spec.pidFile, RKPaths.pidFile)
        XCTAssertEqual(spec.qmpSocket, RKPaths.qmpSock)
        XCTAssertFalse(spec.forceHMPFrameSource)
        XCTAssertTrue(spec.usesVirtualTouch)
    }

    func testAndroid11UsesIndependentFiveDiskRutabagaChain() {
        var config = RKEmulatorSettings.default
        config.androidVersion = .android11

        let spec = RKQEMULaunchSpec.make(for: config)
        let arguments = spec.arguments.joined(separator: " ")

        XCTAssertEqual(spec.version, .android11)
        XCTAssertEqual(spec.executable, RKPaths.android11QEMU)
        XCTAssertTrue(arguments.contains("-name rekindle-android11"))
        XCTAssertTrue(arguments.contains(RKPaths.android11Kernel))
        XCTAssertTrue(arguments.contains("androidboot.hardware=rekindle"))
        XCTAssertTrue(arguments.contains("virtio-vga-rutabaga"))
        XCTAssertTrue(arguments.contains("gfxstream-vulkan=on"))
        XCTAssertTrue(arguments.contains("wsi=surfaceless"))
        XCTAssertTrue(spec.arguments.contains("virtio-tablet-pci"))
        XCTAssertFalse(spec.arguments.contains("virtio-multitouch-pci"))
        XCTAssertEqual(spec.environment["MVK_CONFIG_USE_MTLHEAP"], "2")
        XCTAssertTrue(spec.forceHMPFrameSource)
        XCTAssertFalse(spec.usesVirtualTouch)

        for disk in RKQEMULaunchSpec.android11Disks {
            let overlay = RKPaths.android11Overlay(named: disk.overlayName)
            let drive = "if=none,id=\(disk.id),format=qcow2,cache=writeback,file=\(overlay)"
            XCTAssertTrue(spec.arguments.contains(drive))
            XCTAssertTrue(spec.requiredFiles.contains(RKPaths.android11Backing(named: disk.backingName)))
        }
        XCTAssertFalse(arguments.contains(RKPaths.disk("data.raw")))
        XCTAssertFalse(arguments.contains("bootindex="))
        XCTAssertEqual(spec.pidFile, RKPaths.android11PIDFile)
        XCTAssertEqual(spec.qmpSocket, RKPaths.android11QMPSock)
        XCTAssertEqual(spec.monitorSocket, RKPaths.android11MonitorSock)
        XCTAssertEqual(spec.framePPM, RKPaths.android11LiveFramePPM)
    }

    func testAndroid11PinsBundledGraphicsRuntime() {
        var config = RKEmulatorSettings.default
        config.androidVersion = .android11

        let spec = RKQEMULaunchSpec.make(for: config)

        XCTAssertEqual(spec.environment["DYLD_FALLBACK_LIBRARY_PATH"], RKPaths.android11LibraryDir)
        XCTAssertNil(spec.environment["DYLD_LIBRARY_PATH"])
        XCTAssertEqual(spec.environment["VK_ICD_FILENAMES"], RKPaths.android11VulkanICD)
        XCTAssertEqual(spec.environment["MVK_CONFIG_USE_MTLHEAP"], "2")
        XCTAssertNil(spec.environment["REKINDLE_REBIND_DRAW"])
        for path in [RKPaths.android11VulkanLoader, RKPaths.android11MoltenVK, RKPaths.android11VulkanICD] {
            XCTAssertTrue(spec.requiredFiles.contains(path), "缺少 Vulkan 必需文件检查：\(path)")
        }
        for path in RKPaths.android11ANGLELibraries {
            XCTAssertTrue(spec.requiredFiles.contains(path), "缺少 ANGLE 必需文件检查：\(path)")
        }
    }

    func testAndroid11SilentProfileDoesNotExposeAnUnbackedAudioDevice() {
        var config = RKEmulatorSettings.default
        config.androidVersion = .android11
        config.audioEnabled = false

        let spec = RKQEMULaunchSpec.make(for: config)

        XCTAssertFalse(spec.arguments.contains("intel-hda"))
        XCTAssertFalse(spec.arguments.contains("hda-duplex"))
        XCTAssertFalse(spec.arguments.contains(where: { $0.hasPrefix("coreaudio,") }))
    }

    func testAndroid11AudioProfileBindsItsHDAOutputToCoreAudio() {
        var config = RKEmulatorSettings.default
        config.androidVersion = .android11
        config.audioEnabled = true

        // Android 11 host audio is an explicit opt-in because CoreAudio/HDA
        // can block QEMU before ADB becomes usable.
        setenv("REKINDLE_ANDROID11_AUDIO", "1", 1)
        defer { unsetenv("REKINDLE_ANDROID11_AUDIO") }

        let spec = RKQEMULaunchSpec.make(for: config)

        XCTAssertTrue(spec.arguments.contains("coreaudio,id=snd0"))
        XCTAssertTrue(spec.arguments.contains("intel-hda"))
        XCTAssertTrue(spec.arguments.contains("hda-output,audiodev=snd0"))
        XCTAssertFalse(spec.arguments.contains("hda-duplex"))
    }

    func testSocketPathLimitRejectsQEMUIncompatiblePaths() {
        let withinLimit = String(repeating: "a", count: RKQEMULaunchSpec.maximumUNIXSocketPathBytes)
        let beyondLimit = String(repeating: "b", count: RKQEMULaunchSpec.maximumUNIXSocketPathBytes + 1)
        let spec = RKQEMULaunchSpec(
            version: .android11,
            executable: "/bin/true",
            arguments: [],
            environment: [:],
            requiredFiles: [],
            monitorSocket: withinLimit,
            qmpSocket: beyondLimit,
            serialSocket: nil,
            pidFile: "/tmp/test.pid",
            logFile: "/tmp/test.log",
            framePPM: "/tmp/test.ppm",
            forceHMPFrameSource: true,
            usesVirtualTouch: false
        )

        XCTAssertEqual(spec.unsupportedSocketPaths, [beyondLimit])
    }

    func testPrepareAndroid11OverlaysCreatesOnlyMissingFiles() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        try RKQEMULaunchSpec.prepareAndroid11Overlays(
            qemuImg: fixture.qemuImg,
            runtimeRoot: fixture.runtime.path,
            overlayDir: fixture.overlays.path,
            stateDir: fixture.state.path
        )
        for disk in RKQEMULaunchSpec.android11Disks {
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: fixture.overlays.appendingPathComponent("\(disk.overlayName).qcow2").path
            ))
        }

        try RKQEMULaunchSpec.prepareAndroid11Overlays(
            qemuImg: fixture.qemuImg,
            runtimeRoot: fixture.runtime.path,
            overlayDir: fixture.overlays.path,
            stateDir: fixture.state.path
        )

        let log = try String(contentsOf: URL(fileURLWithPath: fixture.qemuImg + ".log"), encoding: .utf8)
        let operations = log.split(separator: "\n").map(String.init)
        XCTAssertEqual(operations.filter { $0 == "create" }.count, 5)
        XCTAssertEqual(operations.filter { $0 == "info" }.count, 10)
    }

    func testPrepareAndroid11OverlaysRejectsWrongBackingWithoutDeletingData() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for disk in RKQEMULaunchSpec.android11Disks {
            let overlay = fixture.overlays.appendingPathComponent("\(disk.overlayName).qcow2")
            try "preserve-user-data".write(to: overlay, atomically: true, encoding: .utf8)
        }
        let marker = fixture.overlays.appendingPathComponent("system.qcow2.wrong-backing")
        FileManager.default.createFile(atPath: marker.path, contents: Data())

        XCTAssertThrowsError(try RKQEMULaunchSpec.prepareAndroid11Overlays(
            qemuImg: fixture.qemuImg,
            runtimeRoot: fixture.runtime.path,
            overlayDir: fixture.overlays.path,
            stateDir: fixture.state.path
        )) { error in
            guard let preparationError = error as? RKAndroid11PreparationError,
                  case .invalidBacking(let path) = preparationError else {
                return XCTFail("错误应为 invalidBacking，实际为 \(error)")
            }
            XCTAssertEqual(path, fixture.overlays.appendingPathComponent("system.qcow2").path)
        }
        XCTAssertEqual(
            try String(contentsOf: fixture.overlays.appendingPathComponent("system.qcow2"), encoding: .utf8),
            "preserve-user-data"
        )
    }

    func testPrepareAndroid11OverlaysRejectsMissingRuntime() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rekindle-missing-runtime-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(try RKQEMULaunchSpec.prepareAndroid11Overlays(
            qemuImg: root.appendingPathComponent("qemu-img").path,
            runtimeRoot: root.appendingPathComponent("runtime").path,
            overlayDir: root.appendingPathComponent("overlays").path,
            stateDir: root.appendingPathComponent("state").path
        )) { error in
            guard let preparationError = error as? RKAndroid11PreparationError,
                  case .missingFile = preparationError else {
                return XCTFail("错误应为 missingFile，实际为 \(error)")
            }
        }
    }

    func testAndroid11LaunchMatchesVerifiedGfxstreamKernelParameters() {
        var config = RKEmulatorSettings.default
        config.androidVersion = .android11
        let spec = RKQEMULaunchSpec.make(for: config)
        XCTAssertEqual(value(after: "-L", in: spec.arguments), RKPaths.android11QEMUDataDir)
        XCTAssertEqual(value(after: "-cpu", in: spec.arguments), "host,pmu=off")
        XCTAssertTrue(spec.requiredFiles.contains(RKPaths.android11QEMUDataDir))
        let append = value(after: "-append", in: spec.arguments) ?? ""
        for parameter in ["qemu=1", "androidboot.hardware.gltransport=virtio-gpu-pipe", "gltransport=pipe", "gltransport.threads=2", "gfxstream=on"] {
            XCTAssertTrue(append.split(separator: " ").contains(Substring(parameter)), "缺少 \(parameter)")
        }
        XCTAssertTrue(spec.arguments.contains("chardev:ser0"))
        XCTAssertTrue(spec.arguments.contains("chardev:ser1"))
    }

    func testBootIdentityRequiresExpectedVersionAndNewBootID() {
        let bootID = "123e4567-e89b-12d3-a456-426614174000"
        XCTAssertTrue(RKVMController.bootIdentityMatches(
            release: "9", sdk: "28", bootID: bootID, previousBootID: nil, version: .android9
        ))
        XCTAssertTrue(RKVMController.bootIdentityMatches(
            release: "11", sdk: "30", bootID: bootID, previousBootID: "old", version: .android11
        ))
    }

    func testBootIdentityRejectsWrongVersionAndStaleOrEmptyBootID() {
        let bootID = "123e4567-e89b-12d3-a456-426614174000"
        XCTAssertFalse(RKVMController.bootIdentityMatches(
            release: "9", sdk: "28", bootID: bootID, previousBootID: nil, version: .android11
        ))
        XCTAssertFalse(RKVMController.bootIdentityMatches(
            release: "11", sdk: "28", bootID: bootID, previousBootID: nil, version: .android11
        ))
        XCTAssertFalse(RKVMController.bootIdentityMatches(
            release: "11", sdk: "30", bootID: bootID, previousBootID: bootID, version: .android11
        ))
        XCTAssertFalse(RKVMController.bootIdentityMatches(
            release: "11", sdk: "30", bootID: "", previousBootID: nil, version: .android11
        ))
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    private struct Fixture {
        let root: URL
        let runtime: URL
        let overlays: URL
        let state: URL
        let qemuImg: String
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rekindle-android11-test-\(UUID().uuidString)", isDirectory: true)
        let runtime = root.appendingPathComponent("runtime", isDirectory: true)
        let overlays = root.appendingPathComponent("overlays", isDirectory: true)
        let state = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: overlays, withIntermediateDirectories: true)
        for disk in RKQEMULaunchSpec.android11Disks {
            FileManager.default.createFile(
                atPath: runtime.appendingPathComponent(disk.backingName).path,
                contents: Data()
            )
        }

        let qemuImg = root.appendingPathComponent("qemu-img").path
        let script = #"""
        #!/bin/sh
        printf '%s\n' "$1" >> "$0.log"
        if [ "$1" = "create" ]; then
          /usr/bin/touch "$8"
          exit 0
        fi
        image="$2"
        name=$(/usr/bin/basename "$image")
        case "$name" in
          system.qcow2) raw="system-work.img" ;;
          vendor.qcow2) raw="vendor-work.img" ;;
          product.qcow2) raw="product.img" ;;
          system_ext.qcow2) raw="system_ext-work.img" ;;
          userdata.qcow2) raw="userdata-rekindle.img" ;;
          *) exit 2 ;;
        esac
        runtime=$(/usr/bin/dirname "$(/usr/bin/dirname "$image")")/runtime
        backing="$runtime/$raw"
        if [ -f "$image.wrong-backing" ]; then backing="/wrong/backing.raw"; fi
        printf 'image: %s\nfile format: qcow2\nbacking file: %s\nbacking file format: raw\n' "$image" "$backing"
        """#
        try script.write(toFile: qemuImg, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: qemuImg)
        return Fixture(root: root, runtime: runtime, overlays: overlays, state: state, qemuImg: qemuImg)
    }
}
