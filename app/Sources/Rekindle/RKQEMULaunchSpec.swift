import Foundation

struct RKQEMULaunchSpec {
    /// macOS 的 sockaddr_un 为路径结尾预留了一个字节；QEMU 要求路径严格短于 104 UTF-8 字节。
    static let maximumUNIXSocketPathBytes = 103
    struct Android11Disk: Equatable {
        let id: String
        let backingName: String
        let overlayName: String
    }

    static let android11Disks = [
        Android11Disk(id: "system", backingName: "system-work.img", overlayName: "system"),
        Android11Disk(id: "vendor", backingName: "vendor-work.img", overlayName: "vendor"),
        Android11Disk(id: "product", backingName: "product.img", overlayName: "product"),
        Android11Disk(id: "system_ext", backingName: "system_ext-work.img", overlayName: "system_ext"),
        Android11Disk(id: "userdata", backingName: "userdata-rekindle.img", overlayName: "userdata"),
    ]

    let version: RKAndroidVersion
    let executable: String
    let arguments: [String]
    let environment: [String: String]
    let requiredFiles: [String]
    let monitorSocket: String
    let qmpSocket: String
    let serialSocket: String?
    let pidFile: String
    let logFile: String
    let framePPM: String
    let forceHMPFrameSource: Bool
    let usesVirtualTouch: Bool

    var unsupportedSocketPaths: [String] {
        [monitorSocket, qmpSocket, serialSocket]
            .compactMap { $0 }
            .filter { $0.lengthOfBytes(using: .utf8) > Self.maximumUNIXSocketPathBytes }
    }

    static func make(for config: RKEmulatorSettings) -> RKQEMULaunchSpec {
        switch config.androidVersion {
        case .android9: android9(config)
        case .android11: android11(config)
        }
    }

    static func android9(_ config: RKEmulatorSettings) -> RKQEMULaunchSpec {
        let audioBackend = config.audioEnabled ? "coreaudio" : "none"
        var args: [String] = []
        if let datadir = RKPaths.qemuDataDir { args += ["-L", datadir] }
        args += [
            "-name", "rekindle-m1", "-machine", "q35", "-accel", "hvf", "-cpu", "host,pmu=off",
            "-smp", "\(config.cpuCores)", "-m", "\(config.memoryMB)",
            "-kernel", RKPaths.kernel, "-initrd", RKPaths.initrd,
            "-append", "root=/dev/ram0 androidboot.hardware=android_x86_64 quiet SETUPWIZARD=0 DATA=vdc console=ttyS0 video=\(config.displayWidth)x\(config.displayHeight) DALVIK_HEAPSIZE=256m DALVIK_HEAPGROWTHLIMIT=128m",
            "-drive", "file=\(RKPaths.disk("boot.raw")),format=raw,if=none,id=hd0,readonly=on",
            "-device", "virtio-blk-pci,drive=hd0",
            "-drive", "file=\(RKPaths.disk("system.qcow2")),format=qcow2,if=none,id=hd1",
            "-device", "virtio-blk-pci,drive=hd1",
            "-drive", "file=\(RKPaths.disk("data.qcow2")),format=qcow2,if=none,id=hd2",
            "-device", "virtio-blk-pci,drive=hd2",
            "-device", "virtio-net-pci,netdev=n0,mrg_rxbuf=off,guest_tso4=off,guest_tso6=off,gso=off,csum=off",
            "-netdev", "user,id=n0,hostfwd=tcp:127.0.0.1:\(config.adbPort)-:5555",
            "-device", "virtio-serial-pci",
            "-chardev", "socket,id=rkfb0,host=127.0.0.1,port=\(RKPaths.rkfbPort),server=off,reconnect-ms=1000,nodelay=on",
            "-device", "virtserialport,chardev=rkfb0,name=cc.rekindle.rkfb",
            "-audiodev", "\(audioBackend),id=snd0", "-device", "AC97,audiodev=snd0",
            "-device", "VGA,xres=\(config.displayWidth),yres=\(config.displayHeight)",
            "-device", "virtio-multitouch-pci",
            "-device", "virtio-keyboard-pci",
            "-chardev", "socket,id=qmp0,path=\(RKPaths.qmpSock),server=on,wait=off",
            "-mon", "chardev=qmp0,mode=control",
            "-monitor", "unix:\(RKPaths.monitorSock),server,nowait",
            "-display", "none",
            "-D", RKPaths.qemuLog,
        ]
        return RKQEMULaunchSpec(
            version: .android9,
            executable: RKPaths.qemuBin,
            arguments: args,
            environment: [:],
            requiredFiles: [RKPaths.kernel, RKPaths.initrd, RKPaths.disk("boot.raw"),
                            RKPaths.disk("system.qcow2"), RKPaths.disk("data.qcow2")],
            monitorSocket: RKPaths.monitorSock,
            qmpSocket: RKPaths.qmpSock,
            serialSocket: nil,
            pidFile: RKPaths.pidFile,
            logFile: RKPaths.qemuLog,
            framePPM: RKPaths.liveFramePPM,
            forceHMPFrameSource: false,
            usesVirtualTouch: false
        )
    }

    static func android11(_ config: RKEmulatorSettings) -> RKQEMULaunchSpec {
        // Candidate-only override used by the isolated Android 11 A/B runs.
        // The shipped desktop default continues to use the bundled QEMU.
        let qemuExecutable = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_QEMU_OVERRIDE"]
            .flatMap { $0.isEmpty ? nil : $0 } ?? RKPaths.android11QEMU
        // Keep the known-good GL compositor as the default.  Native Vulkan
        // composition is an isolated A/B switch until MoltenVK pipeline
        // validation and real-game latency gates pass.
        let nativeComposition = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_NATIVE_COMPOSITION"] == "1"
        // RKFB is deliberately candidate-only.  The retained Android 11
        // baseline reads HMP/QMP; enabling this flag requires the guest agent
        // and the matching virtio/KMS path to be present in the same run.
        let rkfbCandidate = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_RKFB"] == "1"
        let lowLatencyProfile = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_LOW_LATENCY_PROFILE"] == "1"
        // Native composition is injected by the isolated gfxstream backend via
        // GFXSTREAM_R11_NATIVE_COMPOSITION.  Do not pass VulkanNativeSwapchain
        // as a QEMU property: older QEMU builds reject that property before the
        // backend can initialize, making the candidate appear to fail at boot.
        let gfxstreamFeatures = "GlProgramBinaryLinkStatus:enabled"
        var args = [
            "-name", "rekindle-android11",
            "-L", RKPaths.android11QEMUDataDir,
            "-machine", "q35", "-accel", "hvf", "-cpu", "host,pmu=off",
            "-smp", "\(lowLatencyProfile ? 4 : config.cpuCores)", "-m", "\(config.memoryMB)",
            "-kernel", RKPaths.android11Kernel,
            "-initrd", RKPaths.android11Initrd,
            // 与已验证候选实例逐项一致：Android 9 遗留的 gltransport/gfxstream
            // 参数会让 A11 走非标准传输路径，导致宿主 fence 回复缺失、视频线程死等。
            "-append", "qemu=1 console=ttyS0 androidboot.console=ttyS0 androidboot.hardware=rekindle androidboot.hardware.gltransport=virtio-gpu-pipe androidboot.selinux=permissive printk.devkmsg=on audit_backlog_limit=8192 SETUPWIZARD=0 noapic",
            // The Android 11 gfxstream EGL driver is backed by the Vulkan
            // capset even for GLES clients.  Keep all three capsets available;
            // the guest selects libEGL_gfxstream through its vendor init rc.
            "-device", "virtio-vga-rutabaga,romfile=,hostmem=4G,gfxstream-vulkan=on,x-gfxstream-gles=on,x-gfxstream-composer=on,wsi=surfaceless,xres=\(config.displayWidth),yres=\(config.displayHeight),gfxstream-features=\(gfxstreamFeatures)",
            "-display", "none",
            "-chardev", "file,id=ser0,path=\(RKPaths.android11StateDir)/serial.log",
            "-serial", "chardev:ser0",
            "-chardev", "socket,id=ser1,path=\(RKPaths.android11SerialSock),server=on,wait=off",
            "-serial", "chardev:ser1",
            "-monitor", "unix:\(RKPaths.android11MonitorSock),server=on,wait=off",
            "-qmp", "unix:\(RKPaths.android11QMPSock),server=on,wait=off",
        ]
        let usesTakeoverDisks = FileManager.default.fileExists(atPath: RKPaths.android11TakeoverMarker)
        let takeoverDisks: [(id: String, file: String, format: String)] = [
            ("system", "system-fcm5.qcow2", "qcow2"),
            ("vendor", "vendor-reflection.raw", "raw"),
            ("product", "product.qcow2", "qcow2"),
            ("system_ext", "system_ext.qcow2", "qcow2"),
            ("userdata", "userdata.qcow2", "qcow2"),
        ]
        if usesTakeoverDisks {
            for disk in takeoverDisks {
                let file = "\(RKPaths.android11TakeoverDiskDir)/\(disk.file)"
                args += ["-drive", "if=none,id=\(disk.id),format=\(disk.format),cache=writeback,file=\(file)"]
                args += ["-device", "virtio-blk-pci,drive=\(disk.id),disable-modern=off,disable-legacy=on"]
            }
        } else {
            for disk in android11Disks {
                let overlay = RKPaths.android11Overlay(named: disk.overlayName)
                args += ["-drive", "if=none,id=\(disk.id),format=qcow2,cache=writeback,file=\(overlay)"]
                let device = "virtio-blk-pci,drive=\(disk.id),disable-modern=off,disable-legacy=on"
                args += ["-device", device]
            }
        }
        args += [
            "-netdev", "user,id=n0,hostfwd=tcp:127.0.0.1:\(config.adbPort)-:5555",
            "-device", "virtio-net-pci,netdev=n0",
            "-device", "virtio-tablet-pci",
            "-device", "virtio-keyboard-pci",
        ]
        if rkfbCandidate {
            args += [
                // The bundled QEMU/gfxstream combination aborts with the
                // modern virtio-serial feature set.  Keep this legacy form
                // candidate-only; the retained HMP baseline does not add the
                // controller at all.
                "-device", "virtio-serial-pci,disable-modern=on,disable-legacy=off",
                "-chardev", "socket,id=rkfb0,host=127.0.0.1,port=\(RKPaths.rkfbPort),server=off,reconnect-ms=1000,nodelay=on",
                "-device", "virtserialport,chardev=rkfb0,name=cc.rekindle.rkfb",
            ]
        }
        // CoreAudio/HDA can block QEMU's main thread during device realization
        // (the stack is hda_audio_setup -> coreaudio_init_out -> mach_msg).
        // That leaves the ADB port listening but unresponsive and makes the
        // packaged app appear not to launch.  Android 11 therefore keeps the
        // host audio card disabled by default.  It is an explicit, opt-in A/B
        // switch only; Android 9 retains its existing audio behavior above.
        let android11AudioOptIn = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_AUDIO"] == "1"
        if config.audioEnabled && android11AudioOptIn {
            args += [
                "-audiodev", "coreaudio,id=snd0",
                "-device", "intel-hda",
                "-device", "hda-output,audiodev=snd0",
            ]
        }
        args += [
            "-device", "vmgenid,guid=bfd54ee0-e910-4019-bfbf-437b8f312e6c",
            "-no-reboot",
            "-D", RKPaths.android11QemuLog,
        ]
        var environment = [
            "DYLD_FALLBACK_LIBRARY_PATH": RKPaths.android11LibraryDir + "/r11-patched",
            "DYLD_LIBRARY_PATH": RKPaths.android11LibraryDir + "/r11-patched",
            "ANGLE_DEFAULT_PLATFORM": "metal",
            // Match the retained Android 11 runtime.  Deferred host Vulkan
            // commands add queue latency on the Houdini/GLES path and were
            // already disabled in the known-good formal instance.  Keep this
            // explicit so a desktop restart does not depend on launchctl
            // environment residue from an earlier experiment.
            "ANDROID_EMU_VK_DISABLE_DEFERRED_COMMANDS": "1",
            "GFXSTREAM_R11_LINEAR_TRANSFER_DST": "1",
            "GFXSTREAM_R11_ES3_TF_CAP": "1",
            "GFXSTREAM_R11_RENAME_SAMPLER": "1",
            "GFXSTREAM_R11_SHADOW_COLORBUFFER_IMAGE": "0",
            "MVK_CONFIG_USE_MTLHEAP": "2",
            "VK_ICD_FILENAMES": RKPaths.android11VulkanICD,
            // Metal's presenter must never let the render thread wait
            // indefinitely on the QEMU Big QEMU Lock.  If the guest owns it,
            // keep the last complete frame and retry on the next tick.
            "REKINDLE_R11_METAL_BQL_TRYLOCK": "1",
        ]
        if ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_IOSURFACE"] == "1" {
            // Candidate-only: QEMU publishes completed Metal blits through an
            // IOSurface metadata file. The desktop frame source consumes the
            // same path; the formal PPM path remains unchanged.
            environment["REKINDLE_R11_QEMU_IOSURFACE"] = "1"
            environment["REKINDLE_R11_IOSURFACE_META"] = RKPaths.android11IOSurfaceMeta
            // The backend must not enter the Metal/IＯSurface publisher until
            // the desktop frame source has opted into consuming metadata.
            // This prevents a headless or startup instance from blocking the
            // guest transport on an unconsumed native-present chain.
            environment["REKINDLE_R11_IOSURFACE_CONSUMER_READY"] = "1"
            // Candidate-only present coalescing. Keep these opt-in so the
            // retained formal profile continues to use the validated PPM
            // path until guest pixman keep-alive and game-scene gates pass.
            for (desktopKey, backendKey) in [
                ("REKINDLE_ANDROID11_IOSURFACE_COALESCE", "REKINDLE_R11_QEMU_IOSURFACE_COALESCE"),
                ("REKINDLE_ANDROID11_IOSURFACE_KEEP_PIXMAN", "REKINDLE_R11_QEMU_IOSURFACE_KEEP_PIXMAN"),
                ("REKINDLE_ANDROID11_IOSURFACE_STATS", "REKINDLE_R11_QEMU_IOSURFACE_STATS"),
            ] where ProcessInfo.processInfo.environment[desktopKey] == "1" {
                environment[backendKey] = "1"
            }
            if let interval = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_IOSURFACE_INTERVAL_US"],
               let value = Int(interval), value >= 1000, value <= 50000 {
                environment["REKINDLE_R11_QEMU_IOSURFACE_INTERVAL_US"] = interval
            }
        }
        if nativeComposition {
            environment["GFXSTREAM_R11_NATIVE_COMPOSITION"] = "1"
            environment["MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS"] = "0"
            if let presentMode = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_PRESENT_MODE"],
               ["fifo", "mailbox", "immediate"].contains(presentMode) {
                environment["GFXSTREAM_R11_PRESENT_MODE"] = presentMode
            }
        }
        // The retained Android 11 path otherwise re-reads the same full-size
        // ColorBuffer several times during boot.  A short 8ms merge window is
        // the only readback change that previously produced both boot_completed
        // and a measurable CPU reduction; keep it as the package default while
        // allowing an explicit value (or 0) for A/B runs.
        let readbackCoalesce = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_READBACK_COALESCE_MS"] ?? "8"
        if Int(readbackCoalesce) ?? 0 > 0 {
            environment["GFXSTREAM_R11_READBACK_COALESCE_MS"] = readbackCoalesce
        }
        // The latency profile is deliberately opt-in until the long-running
        // desktop/game soak is complete. The only retained default is the
        // 4-vCPU configuration. Deferred EGL image-fence flushing and fixed
        // readback coalescing are independent experiments: hot-state A/B
        // showed that implicitly combining them can create multi-second
        // readback spikes, so they must be requested explicitly.
        if ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_LOW_LATENCY_PROFILE"] == "1" {
            if ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_EGL_FENCE_DEFER_FLUSH"] == "1" {
                environment["GFXSTREAM_R11_EGL_FENCE_DEFER_FLUSH"] = "1"
            }
            if let coalesceMs = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_READBACK_COALESCE_MS"],
               Int(coalesceMs) ?? 0 > 0 {
                environment["GFXSTREAM_R11_READBACK_COALESCE_MS"] = coalesceMs
            }
        }
        // Candidate-only readback/fence refinements. Keep these explicit
        // opt-ins so a desktop launch cannot silently change the retained
        // Android 11 baseline while an isolated instance is being soaked.
        for (desktopKey, backendKey) in [
            ("REKINDLE_ANDROID11_DEDUP_EGL_FENCE_WAIT", "GFXSTREAM_R11_DEDUP_EGL_FENCE_WAIT"),
            ("REKINDLE_ANDROID11_READBACK_GENERATION_CACHE", "GFXSTREAM_R11_READBACK_GENERATION_CACHE"),
            ("REKINDLE_ANDROID11_PACK_READBACK_NATIVE", "GFXSTREAM_R11_PACK_READBACK_NATIVE"),
            // QEMU-side candidate: make RESOURCE_FLUSH honor the guest dirty
            // rectangle instead of synchronously reading the whole surface.
            ("REKINDLE_ANDROID11_PARTIAL_FLUSH", "GFXSTREAM_R11_PARTIAL_FLUSH"),
        ] {
            if ProcessInfo.processInfo.environment[desktopKey] == "1" {
                environment[backendKey] = "1"
            }
        }
        // ES3 PBO/pack readback is an isolated A/B switch. It can reduce the
        // Metal getBytes() tail, but remains off until a complete game-scene
        // validation proves input, frame freshness, and stability gates.
        if ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_PACK_READBACK"] == "1" {
            environment["GFXSTREAM_R11_PACK_READBACK"] = "1"
            if let syncMode = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_PACK_READBACK_SYNC"],
               ["1", "fence"].contains(syncMode) {
                environment["GFXSTREAM_R11_PACK_READBACK_SYNC"] = syncMode
            }
        }
        if ProcessInfo.processInfo.environment["REKINDLE_R11_ASYNC_SCREEN_DUMP"] == "1" {
            // Candidate-only: move screendump encoding off the QEMU main loop.
            // The default Android 11 baseline remains synchronous.
            environment["REKINDLE_R11_ASYNC_SCREEN_DUMP"] = "1"
        }
        if ProcessInfo.processInfo.environment["REKINDLE_R11_FAST_PPM"] == "1" {
            // Candidate-only: preserve the P6 format while batching the
            // host-side RGB writes in the QEMU screendump path.
            environment["REKINDLE_R11_FAST_PPM"] = "1"
        }
        if ProcessInfo.processInfo.environment["REKINDLE_R11_RAW_PPM"] == "1" {
            // Candidate-only: QEMU emits raw x8r8g8b8 frames and the desktop
            // decoder swizzles them directly, bypassing P6 RGB repacking.
            environment["REKINDLE_R11_RAW_PPM"] = "1"
        }
        if ProcessInfo.processInfo.environment["REKINDLE_R11_FAST_INPUT"] == "1" {
            // Candidate-only: avoid waiting for advisory input-send-event replies.
            environment["REKINDLE_R11_FAST_INPUT"] = "1"
        }
        if ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_LOW_LATENCY_INPUT"] == "1" {
            // Candidate-only desktop input path. QMP input-send-event replies
            // are advisory; the sender drains them opportunistically so a
            // slow gfxstream/QEMU turn cannot serialize subsequent clicks or
            // key presses behind a one-second socket timeout.
            environment["REKINDLE_R11_FAST_INPUT"] = "1"
        }
        // Candidate-only Metal scanout gate. These variables are intentionally
        // not set in the formal/default profile; they are consumed by the
        // isolated patched QEMU presenter and can be reverted without touching
        // the Android 11 disk chain.
        if ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_METAL_SCANOUT_CANDIDATE"] == "1" {
            environment["REKINDLE_R11_METAL_FB_TRYLOCK"] = "1"
            environment["REKINDLE_R11_METAL_FB_TRYLOCK_SKIP"] = "1"
            environment["REKINDLE_R11_METAL_TEXTURE_EXPORT"] = "1"
            environment["REKINDLE_R11_METAL_FB_TRYLOCK_WARMUP_MS"] =
                ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_METAL_SCANOUT_WARMUP_MS"] ?? "120000"
            environment["REKINDLE_R11_METAL_IDLE_SLEEP_US"] =
                ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_METAL_IDLE_SLEEP_US"] ?? "1000"
            environment["REKINDLE_R11_METAL_SKIP_SLEEP_US"] =
                ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_METAL_SKIP_SLEEP_US"] ?? "1000"
            environment["REKINDLE_R11_METAL_PRESENT_TRYLOCK"] = "1"
            // An explicit zero must remain absent because older diagnostic
            // branches use presence checks for their opt-in switches.
            environment.removeValue(forKey: "REKINDLE_R11_METAL_NATIVE_SCANOUT_DIAG")
        }
        if ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_METAL_PRESENT_TRYLOCK"] == "1" {
            // Candidate-only: skip a Metal inflight-fence wait when all
            // drawable slots are occupied. The presenter retries next tick;
            // the formal/default profile keeps the historical bounded wait.
            environment["REKINDLE_R11_METAL_PRESENT_TRYLOCK"] = "1"
        }
        if ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_QEMU_MAIN_QOS"] == "1" {
            // Candidate-only: prioritize QEMU's main event loop on macOS so
            // QMP input dispatch is not starved by vCPU bursts.
            environment["REKINDLE_R11_QEMU_MAIN_QOS"] = "1"
        }
        if ProcessInfo.processInfo.environment["REKINDLE_R11_RAW_SHM"] == "1",
           let path = ProcessInfo.processInfo.environment["REKINDLE_R11_RAW_SHM_PATH"],
           !path.isEmpty {
            environment["REKINDLE_R11_RAW_SHM"] = "1"
            environment["REKINDLE_R11_RAW_SHM_PATH"] = path
        }
        return RKQEMULaunchSpec(
            version: .android11,
            executable: qemuExecutable,
            arguments: args,
            environment: environment,
            requiredFiles: [
                RKPaths.android11QEMUDataDir,
                RKPaths.android11Kernel,
                RKPaths.android11Initrd,
                RKPaths.android11VulkanLoader,
                RKPaths.android11MoltenVK,
                RKPaths.android11VulkanICD,
            ] + RKPaths.android11ANGLELibraries + (usesTakeoverDisks
                ? takeoverDisks.map { "\(RKPaths.android11TakeoverDiskDir)/\($0.file)" }
                : android11Disks.map { RKPaths.android11Backing(named: $0.backingName) }),
            monitorSocket: RKPaths.android11MonitorSock,
            qmpSocket: RKPaths.android11QMPSock,
            serialSocket: RKPaths.android11SerialSock,
            pidFile: RKPaths.android11PIDFile,
            logFile: RKPaths.android11QemuLog,
            framePPM: RKPaths.android11LiveFramePPM,
            forceHMPFrameSource: !rkfbCandidate,
            // Android 11's gfxstream SurfaceView consumes touch coordinates
            // reliably through the bundled vtouch device; QMP pointer events
            // are retained as a fallback when vtouch cannot be installed.
            usesVirtualTouch: true
        )
    }

    static func prepareAndroid11Overlays(
        qemuImg: String = RKPaths.android11QEMUImg,
        runtimeRoot: String = RKPaths.android11RuntimeRoot,
        overlayDir: String = RKPaths.android11OverlayDir,
        stateDir: String = RKPaths.android11StateDir
    ) throws {
        let fm = FileManager.default
        // The takeover marker belongs to the live Android 11 runtime only.
        // Never let it short-circuit validation for an explicitly supplied
        // fixture or isolated test runtime.
        let usesDefaultRuntime = runtimeRoot == RKPaths.android11RuntimeRoot
            && overlayDir == RKPaths.android11OverlayDir
            && stateDir == RKPaths.android11StateDir
        if usesDefaultRuntime && fm.fileExists(atPath: RKPaths.android11TakeoverMarker) { return }
        guard fm.isExecutableFile(atPath: qemuImg) else {
            throw RKAndroid11PreparationError.missingFile(qemuImg)
        }
        try fm.createDirectory(atPath: overlayDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        for disk in android11Disks {
            let backing = "\(runtimeRoot)/\(disk.backingName)"
            guard fm.fileExists(atPath: backing) else {
                throw RKAndroid11PreparationError.missingFile(backing)
            }
            let overlay = "\(overlayDir)/\(disk.overlayName).qcow2"
            if !fm.fileExists(atPath: overlay) {
                _ = try runQEMUImg(qemuImg, ["create", "-f", "qcow2", "-F", "raw", "-b", backing, overlay])
            }
            let info = try runQEMUImg(qemuImg, ["info", overlay])
            guard info.contains("file format: qcow2"),
                  info.contains("backing file: \(backing)"),
                  info.contains("backing file format: raw") else {
                throw RKAndroid11PreparationError.invalidBacking(overlay)
            }
        }
    }

    private static func runQEMUImg(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw RKAndroid11PreparationError.qemuImageFailed(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return text
    }
}

enum RKAndroid11PreparationError: LocalizedError {
    case missingFile(String)
    case invalidBacking(String)
    case qemuImageFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingFile(let path): "Android 11 缺少运行文件：\(path)"
        case .invalidBacking(let path): "Android 11 overlay 或其 backing 不匹配，已停止启动：\(path)"
        case .qemuImageFailed(let message): "Android 11 磁盘检查失败：\(message)"
        }
    }
}
