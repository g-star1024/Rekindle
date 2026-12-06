import Foundation

/// 路径解析：与 scripts/run.sh 同款三级探测（环境变量 → 仓库内置 → 系统 PATH）
enum RKPaths {
    private static let android11ANGLENames = ["libEGL.dylib", "libGLESv2.dylib", "libGLESv1_CM.dylib"]

    /// 发布测试通道可在 Info.plist 指定独立可写根目录，避免与正式版共享磁盘、
    /// socket、pid 文件或设置。仅接受单个目录名，防止 bundle 配置意外逃逸出
    /// Application Support。
    static var runtimeRootName: String {
        let configured = Bundle.main.object(forInfoDictionaryKey: "RekindleRuntimeRoot") as? String
        guard let configured,
              !configured.isEmpty,
              !configured.contains("/"),
              configured != ".",
              configured != ".." else { return "Rekindle" }
        return configured
    }

    /// 仓库根（运行时根目录）：两级探测，全平台无硬编码私路径
    /// 1. env REKINDLE_REPO_ROOT（开发/调试指定）
    /// 2. ~/Library/Application Support/Rekindle（首启由 syncBundledRuntimeIfNeeded 从 .app 同步；
    ///    开发机上建议软链到仓库，保持与 CLI 互斥同一 realpath）
    /// 注：不直接以 .app 内 runtime 为根——磁盘镜像/sock/pidfile 需可写且不能捆进 bundle
    static var repoRoot: URL {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["REKINDLE_REPO_ROOT"],
           fm.fileExists(atPath: env) {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        return fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(runtimeRootName, isDirectory: true)
    }

    /// W14 首启同步：repoRoot 落到 Application Support 且缺工具链时，
    /// 从 .app 捆绑 runtime 同步 scripts/tools/agent/内核镜像过去（磁盘镜像由向导一键初始化生成）。
    /// images 永远只补缺，不删除或覆盖用户磁盘及 Android 11 overlay。
    @discardableResult
    static func syncBundledRuntimeIfNeeded() -> Bool {
        let fm = FileManager.default
        let root = repoRoot
        guard root.path.hasPrefix(fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path),
              let res = Bundle.main.resourceURL else { return false }
        let bundled = res.appendingPathComponent("runtime", isDirectory: true)
        let bundledBase = bundled.appendingPathComponent("scripts/make-disks.sh").path
        let bundledA11 = bundled.appendingPathComponent("images/runtime/api30/ramdisk-rekindle.img").path
        let bundledA11QEMU = bundled.appendingPathComponent("tools/qemu-gfxstream/bin/qemu-system-x86_64").path
        let bundledA11Vulkan = bundled.appendingPathComponent("tools/qemu-gfxstream/bin/lib64/vulkan/libvulkan.dylib").path
        let bundledA11ICD = bundled.appendingPathComponent("tools/qemu-gfxstream/bin/lib64/vulkan/MoltenVK_icd.json").path
        let bundledA11ANGLE = android11ANGLENames.map {
            bundled.appendingPathComponent("tools/qemu-gfxstream/lib/\($0)").path
        }
        let needsBase = !fm.fileExists(atPath: root.appendingPathComponent("scripts/make-disks.sh").path)
            && fm.fileExists(atPath: bundledBase)
        let missingA11Runtime = !fm.fileExists(atPath: root.appendingPathComponent("images/runtime/api30/ramdisk-rekindle.img").path)
            || !fm.isExecutableFile(atPath: root.appendingPathComponent("tools/qemu-gfxstream/bin/qemu-system-x86_64").path)
            || !fm.fileExists(atPath: root.appendingPathComponent("tools/qemu-gfxstream/bin/lib64/vulkan/libvulkan.dylib").path)
            || !fm.fileExists(atPath: root.appendingPathComponent("tools/qemu-gfxstream/bin/lib64/vulkan/libMoltenVK.dylib").path)
            || !fm.fileExists(atPath: root.appendingPathComponent("tools/qemu-gfxstream/bin/lib64/vulkan/MoltenVK_icd.json").path)
            || android11ANGLENames.contains(where: {
                !fm.fileExists(atPath: root.appendingPathComponent("tools/qemu-gfxstream/lib/\($0)").path)
            })
        let needsA11 = missingA11Runtime && fm.fileExists(atPath: bundledA11)
            && fm.isExecutableFile(atPath: bundledA11QEMU)
            && fm.fileExists(atPath: bundledA11Vulkan)
            && fm.fileExists(atPath: bundledA11ICD)
            && bundledA11ANGLE.allSatisfy({ fm.fileExists(atPath: $0) })
        guard needsBase || needsA11 else { return false }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            for item in ["scripts", "tools", "agent"] {
                let src = bundled.appendingPathComponent(item, isDirectory: true)
                let dst = root.appendingPathComponent(item, isDirectory: true)
                guard fm.fileExists(atPath: src.path) else { continue }
                if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                try fm.copyItem(at: src, to: dst)
            }
            let images = bundled.appendingPathComponent("images", isDirectory: true)
            if fm.fileExists(atPath: images.path) {
                try copyMissingItems(from: images, to: root.appendingPathComponent("images", isDirectory: true))
            }
            return true
        } catch {
            return false
        }
    }

    private static func copyMissingItems(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in try fm.contentsOfDirectory(atPath: source.path) {
            let src = source.appendingPathComponent(name)
            let dst = destination.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            _ = fm.fileExists(atPath: src.path, isDirectory: &isDirectory)
            if isDirectory.boolValue {
                try copyMissingItems(from: src, to: dst)
            } else if !fm.fileExists(atPath: dst.path) {
                try fm.copyItem(at: src, to: dst)
            }
        }
    }

    static var qemuBin: String {
        let env = ProcessInfo.processInfo.environment
        if let q = env["QEMU_BIN"], FileManager.default.isExecutableFile(atPath: q) { return q }
        let bundled = repoRoot.appendingPathComponent("tools/qemu/bin/qemu-system-x86_64").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        let box = "/Applications/BOX.app/Contents/MacOS/qemu-system-x86_64"
        if FileManager.default.isExecutableFile(atPath: box) { return box }
        return "qemu-system-x86_64" // PATH 兜底
    }

    /// BOX.app 版 QEMU 需显式 -L 数据目录（M0 坑固化）
    static var qemuDataDir: String? {
        qemuBin.hasPrefix("/Applications/BOX.app/") ? "/Applications/BOX.app/Contents/Resources/qemu" : nil
    }

    static var adbBin: String {
        let bundled = repoRoot.appendingPathComponent("tools/platform-tools/adb").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return "adb"
    }

    // 与 run.sh 共用的运行时文件（App 与 CLI 互斥访问同一 VM）
    static func disk(_ name: String) -> String { repoRoot.appendingPathComponent("images/disks/\(name)").path }
    static var kernel: String { repoRoot.appendingPathComponent("images/staging/kernel").path }
    static var initrd: String { repoRoot.appendingPathComponent("images/staging/initrd.img").path }
    static var monitorSock: String { repoRoot.appendingPathComponent("images/m1-monitor.sock").path }
    /// W10 输入注入专用 QMP 控制通道（monitor 单客户端，帧源占用 HMP sock，输入必须走独立通道）
    static var qmpSock: String { repoRoot.appendingPathComponent("images/m1-qmp.sock").path }
    static var pidFile: String { repoRoot.appendingPathComponent("images/m1-qemu.pid").path }
    static var qemuLog: String { repoRoot.appendingPathComponent("images/m1-qemu.log").path }

    /// W8 帧源 screendump 落盘路径（宿主临时目录，避免污染仓库）
    static var liveFramePPM: String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("rekindle-frame.ppm")
    }

    /// W11：guest 帧生产者 agent（bochs VRAM 直读 → TCP 或 virtio-serial 推送）。开发期手动构建：
    /// `cd agent && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -o rekindle-agent .`
    static var agentBinary: String { repoRoot.appendingPathComponent("agent/rekindle-agent").path }
    static var vtouchBinary: String { repoRoot.appendingPathComponent("scripts/vtouch/vtouch").path }

    /// 拾光 HOME：发布版从 .app 资源读取，开发构建回退到仓库资源目录。
    static var launcherBinary: String? {
        if let bundled = Bundle.main.url(forResource: "RekindleLauncher", withExtension: "apk") {
            return bundled.path
        }
        let development = repoRoot.appendingPathComponent("app/Sources/Rekindle/Resources/RekindleLauncher.apk").path
        return FileManager.default.fileExists(atPath: development) ? development : nil
    }

    /// 设置中心唯一持久化配置；GUI 启动参数与 Android 启动后配置共同读取。
    static var settingsFile: URL {
        repoRoot.appendingPathComponent("config/rekindle-settings.json", isDirectory: false)
    }

    static var customWallpaperFile: URL {
        repoRoot.appendingPathComponent("config/wallpapers/custom.png", isDirectory: false)
    }

    static func wallpaperFile(named id: String) -> URL? {
        let fm = FileManager.default
        if id == RKWallpaper.customID {
            return fm.fileExists(atPath: customWallpaperFile.path) ? customWallpaperFile : nil
        }
        guard RKWallpaper(rawValue: id) != nil else { return nil }
        if let bundled = Bundle.main.url(forResource: id, withExtension: "png", subdirectory: "Wallpapers") {
            return bundled
        }
        if let bundled = Bundle.main.url(forResource: id, withExtension: "png") {
            return bundled
        }
        let development = repoRoot.appendingPathComponent(
            "app/Sources/Rekindle/Resources/Wallpapers/\(id).png"
        )
        return fm.fileExists(atPath: development.path) ? development : nil
    }

    // Android 11 使用独立运行时和可写状态，绝不复用 Android 9 数据盘或 socket。
    static var android11QEMU: String { repoRoot.appendingPathComponent("tools/qemu-gfxstream/bin/qemu-system-x86_64").path }
    static var android11QEMUImg: String { repoRoot.appendingPathComponent("tools/qemu-gfxstream/bin/qemu-img").path }
    static var android11QEMUDataDir: String { repoRoot.appendingPathComponent("tools/qemu/share/qemu").path }
    static var android11LibraryDir: String { repoRoot.appendingPathComponent("tools/qemu-gfxstream/lib").path }
    static var android11ANGLELibraries: [String] {
        android11ANGLENames.map { "\(android11LibraryDir)/\($0)" }
    }
    static var android11VulkanLoader: String {
        repoRoot.appendingPathComponent("tools/qemu-gfxstream/bin/lib64/vulkan/libvulkan.dylib").path
    }
    static var android11MoltenVK: String {
        repoRoot.appendingPathComponent("tools/qemu-gfxstream/bin/lib64/vulkan/libMoltenVK.dylib").path
    }
    static var android11VulkanICD: String {
        repoRoot.appendingPathComponent("tools/qemu-gfxstream/bin/lib64/vulkan/MoltenVK_icd.json").path
    }
    static var android11RuntimeRoot: String { repoRoot.appendingPathComponent("images/runtime/api30").path }
    static var android11Kernel: String { "\(android11RuntimeRoot)/bzImage-6.1.190-rekindle" }
    static var android11Initrd: String { "\(android11RuntimeRoot)/ramdisk-rekindle.img" }
    static var android11Root: String { repoRoot.appendingPathComponent("images/android11").path }
    static var android11OverlayDir: String { "\(android11Root)/overlays" }
    /// 已验证的千锤百炼 gfxstream 磁盘链（含 guest GLES 修复与着色器缓存）。
    /// 存在时优先使用，跳过通用覆盖层准备。
    static var android11TakeoverDiskDir: String { "\(android11Root)/takeover/disks" }
    static var android11TakeoverMarker: String { "\(android11TakeoverDiskDir)/system-fcm5.qcow2" }
    static var android11StateDir: String { "\(android11Root)/state" }
    static var android11MonitorSock: String { "\(android11StateDir)/monitor.sock" }
    static var android11QMPSock: String { "\(android11StateDir)/qmp.sock" }
    static var android11SerialSock: String { "\(android11StateDir)/serial.sock" }
    static var android11PIDFile: String { "\(android11StateDir)/qemu.pid" }
    static var android11QemuLog: String { "\(android11StateDir)/qemu.log" }
    static var android11BootIDFile: String { "\(android11StateDir)/boot-id.txt" }
    static var android11LiveFramePPM: String { "\(android11StateDir)/screen.ppm" }
    static var android11IOSurfaceMeta: String { "\(android11StateDir)/iosurface.meta" }
    static var android9BootIDFile: String {
        repoRoot.appendingPathComponent("images/state/android9-boot-id.txt").path
    }

    static func android11Backing(named name: String) -> String {
        "\(android11RuntimeRoot)/\(name)"
    }

    static func android11Overlay(named name: String) -> String {
        "\(android11OverlayDir)/\(name).qcow2"
    }

    /// W11 RKFB 协议监听端口（旧 CLI agent 经 slirp dial；正式 App 由 QEMU 串口 chardev 直连）
    static let rkfbPort: UInt16 = 18999
}
