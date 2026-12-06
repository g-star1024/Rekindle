import Foundation
import Combine
import AppKit

/// VM 生命周期状态机（W7 交付核心）
/// stopped ──start()──▶ booting ──boot_completed=1──▶ running
///    ▲                    │                            │
///    └───────进程退出──────┴────────stop()──────────────┘（stopping 为过渡态）
enum RKVMState: String {
    case stopped = "已停止"
    case booting = "启动中"
    case running = "运行中"
    case stopping = "停止中"
}

enum RKScreenOrientation: String {
    case landscape
    case portrait

    var toggled: RKScreenOrientation { self == .landscape ? .portrait : .landscape }
    var isPortrait: Bool { self == .portrait }
}

private struct RKForegroundOrientation {
    let package: String
    let requestedOrientation: Int?
}

private enum RKCompatibilitySessionState: String {
    case pending
    case ready
    case active
}

private struct RKCompatibilitySession {
    let state: RKCompatibilitySessionState
    let package: String
}

private final class RKADBEndpoint: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "127.0.0.1:15555"

    var serial: String {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

func rkWindowHasDrawn(_ windowDump: String, named name: String) -> Bool {
    windowDump.components(separatedBy: "\n  Window #").contains { window in
        window.contains(name) && window.contains("mDrawState=HAS_DRAWN")
    }
}

func rkSystemUIIsReady(pidOutput: String, windowDump: String) -> Bool {
    let statusBar = windowDump.components(separatedBy: "\n  Window #")
        .first { $0.contains("StatusBar") } ?? ""
    let statusBarDrawn = statusBar.contains("mDrawState=HAS_DRAWN")
    let hiddenStatusBarReady = statusBar.contains("mDrawState=READY_TO_SHOW")
        && statusBar.contains("mLastHidden=true")
        && statusBar.contains("isVisible=false")
        && rkWindowHasDrawn(windowDump, named: "com.android.systemui.ImageWallpaper")
    return !pidOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && (statusBarDrawn || hiddenStatusBarReady)
        && !windowDump.contains("Application Not Responding")
}

@MainActor
final class RKVMController: ObservableObject {
    @Published private(set) var state: RKVMState = .stopped
    @Published private(set) var settings = RKEmulatorSettings.load()
    @Published private(set) var activeSettings = RKEmulatorSettings.load()
    @Published private(set) var diskOperationInProgress = false
    @Published private(set) var statusLine: String = ""
    @Published private(set) var logLines: [String] = []
    @Published private(set) var coldBootSeconds: Int?
    @Published private(set) var renderFPS = 0
    @Published private(set) var sourceFPS = 0
    @Published private(set) var startupError: String?
    @Published private(set) var bootProgress = 0.0
    @Published private(set) var isPortrait = false

    // W12 首启向导：环境就绪检测 + 一键初始化状态
    @Published private(set) var setupItems: [RKSetupItem] = []
    @Published private(set) var setupRunning = false
    @Published private(set) var setupHint = ""
    @Published private(set) var canSetup = false
    @Published private(set) var envReady = false

    // W13 APK 安装；P0 应用与文件管理共用 ADB 操作状态
    @Published private(set) var apkInstalling = false
    @Published private(set) var installedPackages: [String] = []
    @Published private(set) var appsLoading = false
    @Published private(set) var downloadFiles: [String] = []
    @Published private(set) var downloadFilesLoading = false
    @Published private(set) var adbOperation: String?

    /// W8：帧源生命周期随 VM（booting 起即可见 GRUB/内核文本）
    let frameSource = RKFrameSource()
    /// W10：输入注入（QMP input-send-event，独立于帧源的 HMP 通道）
    let inputSender = RKInputSender()

    private var qemuProcess: Process?
    private var pollTask: Task<Void, Never>?
    private var orientationPollTask: Task<Void, Never>?
    private var pendingStartSettings: RKEmulatorSettings?
    private var activeLaunchSpec: RKQEMULaunchSpec?
    private var launchGeneration = 0
    private var activeBootID: String?
    private var deviceProfileRestartAttempted = false
    private var appearanceSyncInProgress = false
    private var lastAppearanceDark: Bool?
    private var orientationChangeInProgress = false
    private var foregroundPackage = ""
    private var foregroundRequestedOrientation: Int?
    private var compatibilitySessionKey = ""
    private var manualOrientation: RKScreenOrientation?
    private var manualOrientationPackage = ""

    init() {
        frameSource.onFatalError = { [weak self] message in
            Task { @MainActor in
                self?.handleGraphicsFailure(message)
            }
        }
    }

    var canStart: Bool { state == .stopped && !diskOperationInProgress }
    var canStop: Bool { state == .booting || state == .running }
    var isSwitching: Bool { state == .stopping && pendingStartSettings != nil }
    var switchTarget: RKAndroidVersion? { pendingStartSettings?.androidVersion }
    var adbAddress: String { Self.adbEndpoint.serial }

    func saveSettings(_ newValue: RKEmulatorSettings) throws {
        let value = newValue.normalized()
        try value.save()
        let oldValue = settings
        settings = value
        if value.deviceProfile != oldValue.deviceProfile {
            deviceProfileRestartAttempted = false
        }
        frameSource.setTargetFps(state == .running ? value.frameRate : min(5, value.frameRate))
        appendLog("settings saved: cpu=\(value.cpuCores) mem=\(value.memoryMB)MB display=\(value.displayWidth)x\(value.displayHeight)@\(value.dpi) fps=\(value.frameRate)")
        if value.wallpaper != oldValue.wallpaper, state == .running {
            syncWallpaper(value.wallpaper)
        }
    }

    /// 导入统一转成 PNG，避免 Launcher 处理宿主机图片格式与安全作用域。
    func importCustomWallpaper(at url: URL) throws -> String {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let image = NSImage(contentsOf: url),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: .png, properties: [:]) else {
            throw RKSettingsError.invalidWallpaper
        }
        let destination = RKPaths.customWallpaperFile
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: destination, options: .atomic)
        return RKWallpaper.customID
    }

    private func syncWallpaper(_ id: String) {
        guard let wallpaper = RKPaths.wallpaperFile(named: id)
                ?? RKPaths.wallpaperFile(named: RKWallpaper.aurora.rawValue) else { return }
        let generation = launchGeneration
        statusLine = "正在同步桌面背景…"
        Task.detached(priority: .userInitiated) { [weak self] in
            let pushed = Self.pushWallpaper(wallpaper)
            let refreshed = pushed.succeeded
                ? Self.runADB(["shell", "am", "start", "-n", "\(Self.launcherPackage)/.MainActivity"], timeout: 30)
                : pushed
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.statusLine = refreshed.succeeded ? "桌面背景已更新" : "背景同步失败：\(refreshed.failureDescription)"
                self.appendLog("wallpaper sync: \(refreshed.succeeded ? "ok" : refreshed.failureDescription)")
            }
        }
    }

    func restart() {
        guard canStop else {
            if canStart { start() }
            return
        }
        pendingStartSettings = settings.normalized()
        stopCurrent()
    }

    // MARK: - Start

    func start() {
        start(settings.normalized())
    }

    private func start(_ config: RKEmulatorSettings) {
        guard canStart else { return }
        pendingStartSettings = nil
        startupError = nil
        bootProgress = 0
        do {
            try config.validate()
        } catch {
            let message = error.localizedDescription
            startupError = message
            statusLine = message
            appendLog("settings validation failed: \(message)")
            return
        }

        // App、CLI 与两个版本共用同一条互斥检查，任何存活 pid 都拒绝第二次启动。
        for pidFile in [RKPaths.pidFile, RKPaths.android11PIDFile] {
            if let pid = alivePidFromPidFile(at: pidFile) {
                statusLine = "已有 VM 在运行 (pid \(pid))——请先停止现有实例"
                startupError = statusLine
                return
            }
        }

        let spec = RKQEMULaunchSpec.make(for: config)
        if let socketPath = spec.unsupportedSocketPaths.first {
            let message = "\(config.androidVersion.displayName) 的控制 socket 路径过长（\(socketPath.lengthOfBytes(using: .utf8)) 字节，上限 \(RKQEMULaunchSpec.maximumUNIXSocketPathBytes)）：\(socketPath)"
            startupError = message
            statusLine = message
            appendLog("socket path validation failed: \(message)")
            return
        }
        let fm = FileManager.default
        for path in spec.requiredFiles where !fm.fileExists(atPath: path) {
            statusLine = "\(config.androidVersion.displayName) 缺文件：\(path)"
            startupError = statusLine
            appendLog("required runtime file missing: \(path)")
            return
        }
        if config.androidVersion == .android11 {
            do {
                try RKQEMULaunchSpec.prepareAndroid11Overlays()
            } catch {
                let message = "Android 11 数据盘准备失败：\(error.localizedDescription)"
                startupError = message
                statusLine = message
                appendLog(message)
                return
            }
        }

        launchGeneration += 1
        let generation = launchGeneration
        let bootIDFile = config.androidVersion == .android9
            ? RKPaths.android9BootIDFile : RKPaths.android11BootIDFile
        let previousBootID = try? String(contentsOfFile: bootIDFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        activeBootID = nil
        activeSettings = config
        isPortrait = config.displayHeight > config.displayWidth
        lastAppearanceDark = nil
        foregroundPackage = ""
        foregroundRequestedOrientation = nil
        compatibilitySessionKey = ""
        manualOrientation = nil
        manualOrientationPackage = ""
        apkInstalling = false
        appsLoading = false
        installedPackages = []
        adbOperation = nil
        downloadFilesLoading = false
        downloadFiles = []
        Self.adbEndpoint.serial = "127.0.0.1:\(config.adbPort)"

        let stateDirectory = URL(fileURLWithPath: spec.logFile).deletingLastPathComponent()
        try? fm.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(
            at: URL(fileURLWithPath: bootIDFile).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        fm.createFile(atPath: spec.logFile, contents: nil)
        for path in [spec.monitorSocket, spec.qmpSocket, spec.serialSocket, spec.pidFile, bootIDFile] {
            if let path { try? fm.removeItem(atPath: path) }
        }
        let logHandle = try? FileHandle(forWritingTo: URL(fileURLWithPath: spec.logFile))

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: spec.executable)
        proc.arguments = spec.arguments
        if !spec.environment.isEmpty {
            proc.environment = ProcessInfo.processInfo.environment.merging(spec.environment) { _, new in new }
        }
        proc.standardOutput = logHandle ?? FileHandle.nullDevice
        proc.standardError = proc.standardOutput
        proc.terminationHandler = { [weak self] process in
            Task { @MainActor in
                self?.handleTermination(process: process, spec: spec, exitCode: process.terminationStatus)
            }
        }
        do {
            try proc.run()
        } catch {
            let message = "\(config.androidVersion.displayName) QEMU 启动失败：\(error.localizedDescription)"
            startupError = message
            statusLine = message
            appendLog(message)
            return
        }

        qemuProcess = proc
        activeLaunchSpec = spec
        try? "\(proc.processIdentifier)\n".write(toFile: spec.pidFile, atomically: true, encoding: .utf8)
        bootStart = ProcessInfo.processInfo.systemUptime
        coldBootSeconds = nil
        state = .booting
        bootProgress = 0.12
        statusLine = "\(config.androidVersion.displayName) 虚拟机已启动，正在连接系统…"
        appendLog("start \(config.androidVersion.rawValue) qemu pid=\(proc.processIdentifier) cpu=\(config.cpuCores) mem=\(config.memoryMB)MB")
        frameSource.start(
            socketPath: spec.monitorSocket,
            ppmPath: spec.framePPM,
            targetFps: min(5, config.frameRate),
            forceHMP: spec.forceHMPFrameSource
        )
        appendLog("frame source started: \(spec.forceHMPFrameSource ? "hmp" : "default")")
        inputSender.start(socketPath: spec.qmpSocket, multiTouch: spec.version == .android9)
        appendLog("input sender started (qmp \(spec.qmpSocket), multitouch=\(spec.version == .android9))")
        startPolling(
            for: config,
            spec: spec,
            bootIDFile: bootIDFile,
            previousBootID: previousBootID,
            generation: generation
        )
    }

    /// RKMetalView 回调（主线程）：渲染帧率 + 帧源帧率
    func updateRenderFPS(_ fps: Int) {
        renderFPS = fps
        sourceFPS = frameSource.publishedFPS
    }

    private var bootStart = ProcessInfo.processInfo.systemUptime

    // MARK: - Stop

    private func handleGraphicsFailure(_ message: String) {
        guard canStop else { return }
        startupError = message
        statusLine = message
        appendLog("graphics failure: \(message)")
        stop()
    }

    func stop() {
        pendingStartSettings = nil
        stopCurrent()
    }

    private func stopCurrent() {
        let spec = activeLaunchSpec ?? RKQEMULaunchSpec.make(for: activeSettings)
        guard canStop,
              let pid = qemuProcess?.processIdentifier ?? alivePidFromPidFile(at: spec.pidFile) else { return }
        launchGeneration += 1
        let process = qemuProcess
        state = .stopping
        bootProgress = 0
        if let target = pendingStartSettings?.androidVersion {
            statusLine = "正在停止 \(activeSettings.androidVersion.displayName)，随后启动 \(target.displayName)…"
        } else {
            statusLine = "停止中 (pid \(pid)) …"
        }
        pollTask?.cancel()
        pollTask = nil
        orientationPollTask?.cancel()
        orientationPollTask = nil
        orientationChangeInProgress = false
        frameSource.stop()
        inputSender.stop()
        renderFPS = 0; sourceFPS = 0
        appendLog("stop: SIGTERM \(pid)")
        kill(pid, SIGTERM)
        // 兜底：3s 未退则 SIGKILL；仅真实 terminationHandler 可触发后续启动。
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.state == .stopping,
                  let current = self.qemuProcess, current === process, current.isRunning else { return }
            kill(current.processIdentifier, SIGKILL)
            self.appendLog("stop: SIGKILL \(current.processIdentifier)")
        }
    }

    private func handleTermination(process: Process, spec: RKQEMULaunchSpec, exitCode: Int32) {
        guard qemuProcess === process else {
            appendLog("ignored late qemu exit callback pid=\(process.processIdentifier)")
            return
        }
        launchGeneration += 1
        pollTask?.cancel()
        pollTask = nil
        orientationPollTask?.cancel()
        orientationPollTask = nil
        orientationChangeInProgress = false
        lastAppearanceDark = nil
        isPortrait = false
        qemuProcess = nil
        activeLaunchSpec = nil
        activeBootID = nil
        apkInstalling = false
        appsLoading = false
        installedPackages = []
        adbOperation = nil
        downloadFilesLoading = false
        downloadFiles = []
        frameSource.stop()
        inputSender.stop()
        renderFPS = 0; sourceFPS = 0
        for path in [spec.pidFile, spec.monitorSocket, spec.qmpSocket, spec.serialSocket, spec.framePPM] {
            if let path { try? FileManager.default.removeItem(atPath: path) }
        }
        state = .stopped
        bootProgress = 0
        statusLine = startupError ?? "\(spec.version.displayName) 已停止（exit \(exitCode)）"
        appendLog("qemu exited \(exitCode), version=\(spec.version.rawValue)")
        if let next = pendingStartSettings {
            appendLog("restarting with \(next.androidVersion.displayName) after confirmed qemu exit")
            start(next)
        }
    }

    // MARK: - Boot polling（真实阶段进度：ADB → boot_completed → HOME → agent）

    private func updateBootProgress(_ progress: Double, _ message: String) {
        bootProgress = max(bootProgress, progress)
        statusLine = message
    }

    private func startPolling(
        for config: RKEmulatorSettings,
        spec: RKQEMULaunchSpec,
        bootIDFile: String,
        previousBootID: String?,
        generation: Int
    ) {
        pollTask?.cancel()
        pollTask = Task.detached(priority: .utility) { [weak self] in
            var adbAnnounced = false
            while !Task.isCancelled {
                let probe = Self.runADB(["shell", "getprop", "sys.boot_completed"], timeout: 10)
                if let self {
                    let current = await MainActor.run { self.isCurrentLaunch(generation) }
                    guard current else { return }
                } else { return }
                if probe.succeeded && !adbAnnounced, let self {
                    adbAnnounced = true
                    await MainActor.run {
                        guard self.isCurrentLaunch(generation) else { return }
                        self.updateBootProgress(0.28, "系统已响应，等待启动完成…")
                    }
                }
                if probe.output.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                    if let self {
                        await MainActor.run {
                            guard self.isCurrentLaunch(generation) else { return }
                            self.updateBootProgress(0.48, "系统启动完成，正在应用设备设置…")
                        }
                    }
                    if spec.version == .android11 {
                        if let self {
                            await MainActor.run {
                                guard self.isCurrentLaunch(generation) else { return }
                                self.updateBootProgress(0.40, "等待 SystemUI 就绪，画面采集保持 5fps…")
                            }
                        }
                        guard Self.waitForWindowDrawn(
                            named: "StatusBar",
                            requiringSystemUI: true,
                            timeout: 90
                        ) else {
                            if let self {
                                await MainActor.run {
                                    guard self.isCurrentLaunch(generation) else { return }
                                    let message = "SystemUI 启动超时或出现 ANR；虚拟机仍在运行，画面采集保持 5fps"
                                    self.startupError = message
                                    self.statusLine = message
                                    self.appendLog(message)
                                }
                            }
                            return
                        }
                    }

                    _ = Self.runADB(["shell", "svc", "power", "stayon", "true"])

                    if !Self.deviceProfileIsCurrent(config.deviceProfile) {
                        let attempted = await MainActor.run { [weak self] in
                            self?.deviceProfileRestartAttempted ?? false
                        }
                        if attempted {
                            if let self {
                                await MainActor.run {
                                    guard self.isCurrentLaunch(generation) else { return }
                                    self.appendLog("device profile \(config.deviceProfile.rawValue) is still not active; keeping guest running")
                                }
                            }
                        } else {
                            let applied = Self.applyDeviceProfile(config.deviceProfile)
                            if applied.succeeded, let self {
                                let restarted = await MainActor.run {
                                    guard self.isCurrentLaunch(generation) else { return false }
                                    self.deviceProfileRestartAttempted = true
                                    self.appendLog("device profile written; automatic second boot required")
                                    self.restart()
                                    return true
                                }
                                if restarted { return }
                            } else if let self {
                                await MainActor.run {
                                    guard self.isCurrentLaunch(generation) else { return }
                                    self.appendLog("device profile failed: \(applied.failureDescription)")
                                }
                            }
                        }
                    }

                    _ = Self.runADB(["shell", "wm", "size", "\(config.displayWidth)x\(config.displayHeight)"])
                    _ = Self.runADB(["shell", "wm", "density", "\(config.dpi)"])
                    if let self {
                        let current = await MainActor.run {
                            guard self.isCurrentLaunch(generation) else { return false }
                            self.updateBootProgress(0.72, "正在安装并启动拾光主屏…")
                            return true
                        }
                        guard current else { return }
                    } else { return }
                    if config.adbdRootEnabled {
                        _ = Self.runADB(["root"], timeout: 10)
                        _ = Self.runADB(["wait-for-device"], timeout: 30)
                        // adbd 重启与设备节点恢复存在竞态，必须确认 uid=0 后再继续，否则 agent 会因权限退出。
                        _ = Self.waitForADBRoot(timeout: 30)
                    }
                    if spec.usesVirtualTouch {
                        let touchReady = Self.prepareVirtualTouch(rootEnabled: config.adbdRootEnabled)
                        if let self {
                            let current = await MainActor.run {
                                guard self.isCurrentLaunch(generation) else { return false }
                                if touchReady {
                                    self.inputSender.startTouch(
                                        adbPath: RKPaths.adbBin, serial: Self.adbEndpoint.serial,
                                        width: config.displayWidth, height: config.displayHeight,
                                        physicalWidth: config.displayWidth, physicalHeight: config.displayHeight
                                    )
                                    self.appendLog("virtual touchscreen ready \(config.displayWidth)x\(config.displayHeight)")
                                } else {
                                    self.appendLog("virtual touchscreen unavailable; QMP mouse fallback")
                                }
                                return true
                            }
                            guard current else { return }
                        } else { return }
                    }
                    let wallpaper = RKPaths.wallpaperFile(named: config.wallpaper)
                        ?? RKPaths.wallpaperFile(named: RKWallpaper.aurora.rawValue)
                    let home = Self.prepareAndroidHome(wallpaper: wallpaper)
                    guard home.succeeded else {
                        if let self {
                            await MainActor.run {
                                guard self.isCurrentLaunch(generation) else { return }
                                let message = "拾光主屏启动失败：\(home.failureDescription)；虚拟机仍在运行"
                                self.startupError = message
                                self.statusLine = message
                                self.appendLog(message)
                            }
                        }
                        return
                    }
                    guard Self.waitForWindowDrawn(
                        named: "cc.rekindle.launcher/cc.rekindle.launcher.MainActivity",
                        timeout: 60
                    ) else {
                        if let self {
                            await MainActor.run {
                                guard self.isCurrentLaunch(generation) else { return }
                                let message = "拾光主屏尚未完成首帧绘制；虚拟机仍在运行，画面采集保持 5fps"
                                self.startupError = message
                                self.statusLine = message
                                self.appendLog(message)
                            }
                        }
                        return
                    }
                    try? await Task.sleep(for: .seconds(1))
                    if let self {
                        let current = await MainActor.run {
                            guard self.isCurrentLaunch(generation) else { return false }
                            self.updateBootProgress(0.88, "拾光主屏已启动，正在准备画面通道…")
                            return true
                        }
                        guard current else { return }
                    } else { return }

                    let rkfbCandidate = ProcessInfo.processInfo.environment["REKINDLE_ANDROID11_RKFB"] == "1"
                    if spec.version == .android9 || rkfbCandidate {
                        if config.adbdRootEnabled {
                            if FileManager.default.isExecutableFile(atPath: RKPaths.agentBinary) {
                                _ = Self.runADB(["push", RKPaths.agentBinary, "/data/local/tmp/rekindle-agent"], timeout: 120)
                                let rootReady = Self.waitForADBRoot(timeout: 20)
                                _ = Self.runADB(["shell",
                                                 "kill $(pidof rekindle-agent) 2>/dev/null; \(Self.guestAgentLaunchCommand)"])
                                try? await Task.sleep(for: .seconds(1))
                                let agent = Self.runADB(["shell", "pidof rekindle-agent"], timeout: 8)
                                let agentAlive = agent.succeeded &&
                                    !agent.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                if let self {
                                    await MainActor.run {
                                        guard self.isCurrentLaunch(generation) else { return }
                                        if agentAlive {
                                            self.appendLog("agent pushed & started (rkfb virtio-serial, (spec.version.rawValue))")
                                        } else {
                                            self.appendLog("w11 agent 启动失败：adbd root=\(rootReady)，画面通道不可用")
                                        }
                                    }
                                }
                            } else if let self {
                                await MainActor.run {
                                    guard self.isCurrentLaunch(generation) else { return }
                                    self.appendLog("w11 agent 缺失 \(RKPaths.agentBinary)，帧源停留 HMP fallback")
                                }
                            }
                        } else if let self {
                            await MainActor.run {
                                guard self.isCurrentLaunch(generation) else { return }
                                self.appendLog("adbd root disabled; frame source stays on HMP fallback")
                            }
                        }
                    } else if let self {
                        await MainActor.run {
                            guard self.isCurrentLaunch(generation) else { return }
                            self.appendLog("Android 11 uses HMP/QMP only; vtouch and RKFB agent skipped")
                        }
                    }

                    let release = Self.runADB(["shell", "getprop", "ro.build.version.release"], timeout: 10)
                        .output.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sdk = Self.runADB(["shell", "getprop", "ro.build.version.sdk"], timeout: 10)
                        .output.trimmingCharacters(in: .whitespacesAndNewlines)
                    let bootID = Self.runADB(["shell", "cat", "/proc/sys/kernel/random/boot_id"], timeout: 10)
                        .output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let self {
                        await MainActor.run {
                            guard self.isCurrentLaunch(generation) else { return }
                            let identityValid = Self.bootIdentityMatches(
                                release: release,
                                sdk: sdk,
                                bootID: bootID,
                                previousBootID: previousBootID,
                                version: spec.version
                            )
                            guard identityValid else {
                                let message = "\(spec.version.displayName) 启动身份核验失败：release=\(release) sdk=\(sdk) boot_id=\(bootID)"
                                self.startupError = message
                                self.statusLine = message
                                self.appendLog(message)
                                self.stop()
                                return
                            }
                            self.updateBootProgress(0.96, "主屏、画面通道与系统版本已核验")
                            guard case .booting = self.state else { return }
                            self.activeBootID = bootID
                            try? bootID.write(toFile: bootIDFile, atomically: true, encoding: .utf8)
                            self.frameSource.setTargetFps(config.frameRate)
                            self.appendLog("frame source → \(config.frameRate)fps (running)")
                            let secs = Int(ProcessInfo.processInfo.systemUptime - self.bootStart)
                            self.coldBootSeconds = secs
                            self.state = .running
                            self.startOrientationPolling(generation: generation)
                            self.bootProgress = 1.0
                            self.statusLine = "\(spec.version.displayName) 已就绪（冷启动 \(secs)s）· adb \(Self.adbEndpoint.serial)"
                            self.appendLog("verified release=\(release) sdk=\(sdk) boot_id=\(bootID)")
                        }
                    }
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    nonisolated static func waitForWindowDrawn(
        named name: String,
        requiringSystemUI: Bool = false,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var consecutiveReady = 0
        while !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
            let window = runADB(["shell", "dumpsys", "window", "windows"], timeout: 15)
            let ready: Bool
            if requiringSystemUI {
                let pid = runADB(["shell", "pidof", "com.android.systemui"], timeout: 5)
                ready = window.succeeded && pid.succeeded
                    && rkSystemUIIsReady(pidOutput: pid.output, windowDump: window.output)
            } else {
                ready = window.succeeded && rkWindowHasDrawn(window.output, named: name)
            }
            consecutiveReady = ready ? consecutiveReady + 1 : 0
            if consecutiveReady >= 2 { return true }
            Thread.sleep(forTimeInterval: 2)
        }
        return false
    }

    private func isCurrentLaunch(_ generation: Int) -> Bool {
        launchGeneration == generation && (state == .booting || state == .running)
    }

    nonisolated static func bootIdentityMatches(
        release: String,
        sdk: String,
        bootID: String,
        previousBootID: String?,
        version: RKAndroidVersion
    ) -> Bool {
        release == version.release && sdk == version.sdk
            && !bootID.isEmpty && bootID != previousBootID
    }

    nonisolated private static func prepareVirtualTouch(rootEnabled: Bool) -> Bool {
        guard rootEnabled, FileManager.default.isExecutableFile(atPath: RKPaths.vtouchBinary) else { return false }
        let pushed = runADB(["push", RKPaths.vtouchBinary, "/data/local/tmp/vtouch"], timeout: 60)
        guard pushed.succeeded else { return false }
        let prepared = runADB(["shell", "chmod 755 /data/local/tmp/vtouch; chmod 666 /dev/uinput"], timeout: 15)
        return prepared.succeeded
    }

    nonisolated private static func deviceProfileIsCurrent(_ profile: RKDeviceProfile) -> Bool {
        profile.properties.allSatisfy { key, expected in
            let actual = runADB(["shell", "getprop", key], timeout: 10).output
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return actual == expected
        }
    }

    /// ro.product.* 只能在启动早期读取；先持久化到 build.prop，再由下一次启动加载。
    nonisolated private static func applyDeviceProfile(_ profile: RKDeviceProfile) -> CommandResult {
        let temporary = NSTemporaryDirectory() + "rekindle-build-\(UUID().uuidString).prop"
        defer { try? FileManager.default.removeItem(atPath: temporary) }
        let root = runADB(["root"], timeout: 10)
        guard root.succeeded else { return root }
        _ = runADB(["wait-for-device"], timeout: 30)
        let pulled = runADB(["pull", "/system/build.prop", temporary], timeout: 30)
        guard pulled.succeeded else { return pulled }
        do {
            let original = try String(contentsOfFile: temporary, encoding: .utf8)
            var seen = Set<String>()
            var lines = original.components(separatedBy: .newlines).map { line in
                for (key, value) in profile.properties where line.hasPrefix("\(key)=") {
                    seen.insert(key)
                    return "\(key)=\(value)"
                }
                return line
            }
            for key in profile.properties.keys.sorted() where !seen.contains(key) {
                let line = "\(key)=\(profile.properties[key]!)"
                if lines.last?.isEmpty == true { lines.insert(line, at: lines.count - 1) }
                else { lines.append(line) }
            }
            try lines.joined(separator: "\n").write(toFile: temporary, atomically: true, encoding: .utf8)
        } catch {
            return CommandResult(output: "", exitCode: -1, timedOut: false, launchError: error.localizedDescription)
        }
        let pushed = runADB(["push", temporary, "/data/local/tmp/rekindle-build.prop"], timeout: 30)
        guard pushed.succeeded else { return pushed }
        var result = runADB(["shell", "cp", "/data/local/tmp/rekindle-build.prop", "/system/build.prop"], timeout: 20)
        if result.succeeded {
            result = runADB(["shell", "chmod", "0644", "/system/build.prop"], timeout: 20)
        }
        if result.succeeded {
            result = runADB(["shell", "sync"], timeout: 20)
        }
        _ = runADB(["shell", "rm", "-f", "/data/local/tmp/rekindle-build.prop"], timeout: 10)
        return result
    }

    private struct CommandResult {
        let output: String
        let exitCode: Int32
        let timedOut: Bool
        let launchError: String?

        var succeeded: Bool { launchError == nil && !timedOut && exitCode == 0 }
        var failureDescription: String {
            if let launchError { return launchError }
            if timedOut { return "命令超时" }
            let tail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return tail.isEmpty ? "退出码 \(exitCode)" : tail
        }
    }

    // MARK: - Offline data disk operations

    var dataDiskSizeGiB: Int {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: RKPaths.disk("data.raw"))[.size] as? NSNumber)?.int64Value ?? 0
        return Int((bytes + 1_073_741_823) / 1_073_741_824)
    }

    func expandDataDisk(toGiB target: Int) async throws {
        guard settings.androidVersion == .android9 else { throw RKSettingsError.unsupportedAndroidVersion }
        guard state == .stopped else { throw RKSettingsError.virtualMachineRunning }
        guard target > dataDiskSizeGiB else { throw RKSettingsError.invalidDiskSize }
        diskOperationInProgress = true
        defer { diskOperationInProgress = false }
        appendLog("data disk expansion to \(target) GiB started")
        let result = try await Task.detached(priority: .utility) {
            try Self.resizeDataDisk(toGiB: target)
        }.value
        appendLog(result)
    }

    func resetDataDisk() async throws {
        guard settings.androidVersion == .android9 else { throw RKSettingsError.unsupportedAndroidVersion }
        guard state == .stopped else { throw RKSettingsError.virtualMachineRunning }
        diskOperationInProgress = true
        defer { diskOperationInProgress = false }
        appendLog("factory reset of data disk started")
        let script = RKPaths.repoRoot.appendingPathComponent("scripts/make-disks.sh").path
        let path = "/usr/local/opt/e2fsprogs/sbin:/opt/homebrew/opt/e2fsprogs/sbin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let result = await Task.detached(priority: .utility) {
            Self.runSync("/usr/bin/env", ["PATH=\(path)", "/bin/bash", script, "--data-only"], timeout: 1_200)
        }.value
        guard result.succeeded else { throw RKSettingsError.processFailed(result.failureDescription) }
        appendLog("data disk factory reset completed\n\(result.output.suffix(1_000))")
    }

    nonisolated private static func resizeDataDisk(toGiB target: Int) throws -> String {
        let image = RKPaths.disk("data.raw")
        let attributes = try FileManager.default.attributesOfItem(atPath: image)
        let current = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let bytes = Int64(target) * 1_073_741_824
        guard bytes > current else { throw RKSettingsError.invalidDiskSize }
        let checker = try diskTool("e2fsck")
        let resizer = try diskTool("resize2fs")
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: image))
        do {
            try handle.truncate(atOffset: UInt64(bytes))
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        let checked = runSync(checker, ["-fy", image], timeout: 600)
        guard checked.exitCode == 0 || checked.exitCode == 1 else {
            throw RKSettingsError.processFailed("e2fsck：\(checked.failureDescription)")
        }
        let resized = runSync(resizer, [image], timeout: 600)
        guard resized.succeeded else { throw RKSettingsError.processFailed("resize2fs：\(resized.failureDescription)") }
        return "data disk expanded to \(target) GiB\n\(resized.output.suffix(800))"
    }

    nonisolated private static func diskTool(_ name: String) throws -> String {
        let directories = [
            "/usr/local/opt/e2fsprogs/sbin",
            "/opt/homebrew/opt/e2fsprogs/sbin",
            "/usr/local/sbin",
            "/opt/homebrew/sbin",
        ]
        for directory in directories {
            let candidate = "\(directory)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        throw RKSettingsError.missingDiskTool(name)
    }

    nonisolated private static let adbEndpoint = RKADBEndpoint()

    /// 所有产品侧 ADB 操作统一先 connect；运行中使用启动时锁定的端口，保存新端口不会切断当前会话。
    nonisolated private static func runADB(_ args: [String], timeout: TimeInterval = 20) -> CommandResult {
        let serial = adbEndpoint.serial
        let connected = runSync(RKPaths.adbBin, ["connect", serial], timeout: 5)
        guard connected.succeeded else { return connected }
        return runSync(RKPaths.adbBin, ["-s", serial] + args, timeout: timeout)
    }

    nonisolated private static let launcherPackage = "cc.rekindle.launcher"
    nonisolated private static let wallpaperRemoteDirectory = "/data/data/cc.rekindle.launcher/files"
    nonisolated private static let wallpaperRemoteFile = wallpaperRemoteDirectory + "/wallpaper.png"

    nonisolated private static func pushWallpaper(_ wallpaper: URL) -> CommandResult {
        // 背景未变化时不重复 push/chown/chmod，降低冷启动与切回桌面时的 Guest 负载。
        if let attributes = try? FileManager.default.attributesOfItem(atPath: wallpaper.path),
           let localSize = (attributes[.size] as? NSNumber)?.int64Value {
            let remote = runADB(["shell", "stat", "-c", "%s", wallpaperRemoteFile], timeout: 15)
            if remote.succeeded,
               Int64(remote.output.trimmingCharacters(in: .whitespacesAndNewlines)) == localSize {
                return CommandResult(output: "", exitCode: 0, timedOut: false, launchError: nil)
            }
        }
        let owner = runADB(["shell", "stat", "-c", "%u:%g", "/data/data/\(launcherPackage)"])
        guard owner.succeeded else { return owner }
        let ownership = owner.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let directory = runADB(["shell", "mkdir", "-p", wallpaperRemoteDirectory])
        guard directory.succeeded else { return directory }
        let pushed = runADB(["push", wallpaper.path, wallpaperRemoteFile], timeout: 120)
        guard pushed.succeeded else { return pushed }
        let owned = runADB(["shell", "chown", ownership, wallpaperRemoteFile])
        guard owned.succeeded else { return owned }
        return runADB(["shell", "chmod", "0600", wallpaperRemoteFile])
    }

    /// 安装并激活真正的拾光 HOME，在首帧前推送客户端选择的背景。
    nonisolated private static func prepareAndroidHome(wallpaper: URL?) -> CommandResult {
        guard let launcher = RKPaths.launcherBinary else {
            return CommandResult(output: "", exitCode: -1, timedOut: false,
                                 launchError: "缺少 RekindleLauncher.apk")
        }
        // 每次冷启动都 install -r 会在低性能 Guest 上触发 PackageManager 重负载，
        // 安装命令超时后主屏永远起不来。已安装包与内置 APK 大小一致时直接复用。
        if !Self.installedLauncherMatches(launcher) {
            let install = runADB(["install", "-r", "-t", launcher], timeout: 240)
            if !install.succeeded {
                // 超时不代表失败：安装可能已在 Guest 侧完成，复核后再决定。
                guard install.timedOut && Self.installedLauncherMatches(launcher) else {
                    return install
                }
            }
        }
        let setHome = runADB(["shell", "cmd", "package", "set-home-activity",
                              "cc.rekindle.launcher/.MainActivity"])
        guard setHome.succeeded else { return setHome }
        if let wallpaper {
            let pushed = pushWallpaper(wallpaper)
            guard pushed.succeeded else { return pushed }
        }
        return runADB(["shell", "am", "start", "-W", "-n",
                       "cc.rekindle.launcher/.MainActivity"], timeout: 60)
    }

    /// 已安装的拾光主屏是否与内置 APK 完全一致（按文件大小比对，避免每次冷启动重装）。
    nonisolated private static func installedLauncherMatches(_ launcher: String) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: launcher),
              let localSize = (attributes[.size] as? NSNumber)?.int64Value else { return false }
        let path = runADB(["shell", "pm", "path", "cc.rekindle.launcher"], timeout: 15)
        guard path.succeeded,
              let line = path.output.split(separator: "\n").first(where: { $0.hasPrefix("package:") }) else {
            return false
        }
        let installedPath = String(line.dropFirst("package:".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !installedPath.isEmpty else { return false }
        let size = runADB(["shell", "stat", "-c", "%s", installedPath], timeout: 15)
        guard size.succeeded,
              let remoteSize = Int64(size.output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        return remoteSize == localSize
    }

    /// 同步执行短生命周期命令；后台读取管道并设置硬超时，避免卡死或大量输出写满管道。
    nonisolated private static func runSync(_ launch: String, _ args: [String],
                                            timeout: TimeInterval) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launch.hasPrefix("/") ? launch : "/usr/bin/env")
        process.arguments = launch.hasPrefix("/") ? args : [launch] + args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return CommandResult(output: "", exitCode: -1, timedOut: false,
                                 launchError: error.localizedDescription)
        }

        let readGroup = DispatchGroup()
        readGroup.enter()
        var outputData = Data()
        DispatchQueue.global(qos: .utility).async {
            outputData = pipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let timedOut = process.isRunning
        if timedOut { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        readGroup.wait()
        let output = String(data: outputData, encoding: .utf8) ?? ""
        return CommandResult(output: output, exitCode: process.terminationStatus,
                             timedOut: timedOut, launchError: nil)
    }

    private func alivePidFromPidFile(at path: String) -> Int32? {
        guard let s = try? String(contentsOfFile: path, encoding: .utf8),
              let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return kill(pid, 0) == 0 ? pid : nil
    }

    private func appendLog(_ line: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        logLines.append("[\(ts)] \(line)")
        if logLines.count > 200 { logLines.removeFirst(logLines.count - 200) }
    }

    // MARK: - W12 首启向导（环境检测 + 一键初始化）

    func recheckSetup() {
        // Android 11 走独立的 gfxstream 运行时，不依赖 Android 9 的 ISO/磁盘初始化项。
        if settings.androidVersion == .android11 {
            setupItems = []
            setupHint = ""
            canSetup = false
            envReady = true
            return
        }
        let r = RKSetupCheck.run()
        setupItems = r.items
        setupHint = r.setupHint
        canSetup = r.canSetup
        envReady = r.envReady
    }

    /// 一键初始化：跑 scripts/make-disks.sh（幂等），输出流进日志面板，完成后自动复检
    func runSetup() {
        guard !setupRunning else { return }
        let script = RKPaths.repoRoot.appendingPathComponent("scripts/make-disks.sh").path
        guard FileManager.default.fileExists(atPath: script) else {
            setupHint = "缺脚本：\(script)"
            return
        }
        setupRunning = true
        appendLog("setup: make-disks.sh …")
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [script]
            // GUI 会话 PATH 缺 brew sbin（mke2fs 在 /usr/local/sbin），显式补齐
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/usr/local/bin:/usr/local/sbin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
            p.environment = env
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            pipe.fileHandleForReading.readabilityHandler = { fh in
                let data = fh.availableData
                guard !data.isEmpty, let s = String(data: data, encoding: .utf8) else { return }
                Task { @MainActor in
                    s.split(whereSeparator: \.isNewline).forEach { self.appendLog(String($0)) }
                }
            }
            do {
                try p.run()
            } catch {
                Task { @MainActor in
                    self.appendLog("setup 启动失败：\(error.localizedDescription)")
                    self.setupRunning = false
                }
                return
            }
            p.waitUntilExit()
            Task { @MainActor in
                self.appendLog("setup: make-disks.sh exit \(p.terminationStatus)")
                self.setupRunning = false
                self.recheckSetup()
            }
        }
    }

    // MARK: - Guest 外观与横竖屏

    func syncAppearance(dark: Bool) {
        guard state == .running, !appearanceSyncInProgress, lastAppearanceDark != dark else { return }
        let generation = launchGeneration
        appearanceSyncInProgress = true
        lastAppearanceDark = dark
        Task.detached(priority: .utility) { [weak self] in
            let result = Self.syncAppearanceToGuest(dark: dark)
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.appearanceSyncInProgress = false
                if !result.succeeded { self.lastAppearanceDark = nil }
                self.appendLog("guest appearance \(dark ? "dark" : "light"): \(result.succeeded ? "ok" : result.failureDescription)")
            }
        }
    }

    func toggleOrientation() {
        guard state == .running else { return }
        guard compatibilitySessionKey.isEmpty,
              Self.compatibilityReferenceSizes[foregroundPackage] == nil else {
            statusLine = "该游戏使用固定横屏兼容模式"
            return
        }
        let target: RKScreenOrientation = isPortrait ? .landscape : .portrait
        manualOrientation = target
        // 启动完成后的首次前台轮询尚未返回时，当前画面就是 Launcher。
        manualOrientationPackage = foregroundPackage.isEmpty ? Self.launcherPackage : foregroundPackage
        requestOrientation(target)
    }

    private func startOrientationPolling(generation: Int) {
        orientationPollTask?.cancel()
        orientationPollTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let info = Self.readForegroundOrientation() else { continue }
                if let self {
                    let current = await MainActor.run {
                        self.isCurrentLaunch(generation) && self.state == .running
                    }
                    guard current else { return }
                } else { return }
                let compatibility = Self.readCompatibilitySession(foregroundPackage: info.package)
                guard compatibility.readable else { continue }
                await MainActor.run { [weak self] in
                    guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                    self.handleForegroundOrientation(info, session: compatibility.session)
                }
            }
        }
    }

    // NeoX 大话西游固定创建 1920×1080 SurfaceView buffer。逻辑尺寸只能在 Launcher
    // 前台预切换，游戏 Activity 存活后直接写入 wm size 会触发 NeoX 主动退出。
    nonisolated private static let compatibilityReferenceSizes: [String: (width: Int, height: Int)] = [
        "com.netease.dhxy.qihoo": (width: 1920, height: 1080)
    ]
    nonisolated private static let compatibilitySessionRemoteFile =
        wallpaperRemoteDirectory + "/compatibility_session.txt"

    private func handleForegroundOrientation(
        _ info: RKForegroundOrientation,
        session: RKCompatibilitySession?
    ) {
        // 进行中不更新任何前台/会话快照，下一轮仍会按变化重试。
        guard state == .running, !orientationChangeInProgress else { return }
        let packageChanged = foregroundPackage != info.package
        let orientationBecameKnown = !packageChanged
            && foregroundRequestedOrientation == nil && info.requestedOrientation != nil
        let sessionKey = session.map { "\($0.state.rawValue):\($0.package)" } ?? ""
        let sessionChanged = compatibilitySessionKey != sessionKey
        if packageChanged {
            foregroundPackage = info.package
            // Launcher 的手动方向在临时打开其他 App 后仍保留；普通 App 的覆盖随前台切换释放。
            if manualOrientationPackage != info.package,
               manualOrientationPackage != Self.launcherPackage {
                manualOrientation = nil
                manualOrientationPackage = ""
            }
        }
        foregroundRequestedOrientation = info.requestedOrientation
        compatibilitySessionKey = sessionKey
        if sessionChanged {
            appendLog("compatibility session: \(sessionKey.isEmpty ? "none" : sessionKey), foreground=\(info.package)")
        }

        if let session, let referenceSize = Self.compatibilityReferenceSizes[session.package] {
            if info.package == Self.launcherPackage {
                requestOrientation(
                    .landscape,
                    referenceSize: referenceSize,
                    checkSize: session.state == .pending || packageChanged || orientationBecameKnown || sessionChanged,
                    compatibilityPackage: session.state == .pending ? session.package : nil
                )
            }
            // 已准备好的游戏存活期间不再写入显示配置，避免 NeoX relaunch。
            return
        }
        if Self.compatibilityReferenceSizes[info.package] != nil {
            if packageChanged {
                appendLog("compatibility game entered without a prepared session; runtime resize suppressed")
            }
            return
        }
        if manualOrientation != nil, manualOrientationPackage == info.package { return }
        if info.package == Self.launcherPackage {
            requestOrientation(
                .landscape,
                referenceSize: (activeSettings.displayWidth, activeSettings.displayHeight),
                checkSize: packageChanged || orientationBecameKnown || sessionChanged
            )
        } else if let target = Self.orientation(for: info.requestedOrientation) {
            requestOrientation(
                target,
                referenceSize: (width: activeSettings.displayWidth, height: activeSettings.displayHeight),
                checkSize: packageChanged || orientationBecameKnown || sessionChanged
            )
        } else if sessionChanged {
            requestOrientation(
                isPortrait ? .portrait : .landscape,
                referenceSize: (width: activeSettings.displayWidth, height: activeSettings.displayHeight),
                checkSize: true
            )
        }
    }

    private func requestOrientation(
        _ target: RKScreenOrientation,
        referenceSize: (width: Int, height: Int)? = nil,
        checkSize: Bool = false,
        compatibilityPackage: String? = nil
    ) {
        guard state == .running, !orientationChangeInProgress else { return }
        let generation = launchGeneration
        let current: RKScreenOrientation = isPortrait ? .portrait : .landscape
        guard target != current || checkSize else { return }
        orientationChangeInProgress = true
        statusLine = target.isPortrait ? "正在切换竖屏…" : "正在切换横屏…"
        let config = activeSettings
        let usesVirtualTouch = activeLaunchSpec?.usesVirtualTouch == true
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let initial = Self.readDisplaySize() ?? (config.displayWidth, config.displayHeight)
            let initialLaunchIsCurrent = await MainActor.run {
                self.isCurrentLaunch(generation) && self.state == .running
            }
            guard initialLaunchIsCurrent else { return }
            let reference = referenceSize ?? (width: max(initial.width, initial.height),
                                              height: min(initial.width, initial.height))
            let targetWidth = target.isPortrait ? min(reference.width, reference.height) : max(reference.width, reference.height)
            let targetHeight = target.isPortrait ? max(reference.width, reference.height) : min(reference.width, reference.height)
            if initial.width == targetWidth, initial.height == targetHeight {
                let compatibilityReady = compatibilityPackage.map { Self.markCompatibilityReady(for: $0) }
                await MainActor.run { [weak self] in
                    guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                    self.orientationChangeInProgress = false
                    self.isPortrait = initial.height > initial.width
                    self.statusLine = ""
                    if let compatibilityReady {
                        self.appendLog("compatibility ready \(compatibilityPackage ?? ""): \(compatibilityReady ? "ok" : "failed")")
                    }
                }
                return
            }
            await MainActor.run {
                guard self.isCurrentLaunch(generation), self.state == .running else { return }
                self.inputSender.stopTouch()
            }
            let currentLaunch = await MainActor.run {
                self.isCurrentLaunch(generation) && self.state == .running
            }
            guard currentLaunch else { return }
            let outcome = Self.rotateGuest(
                to: target, initial: initial, targetWidth: targetWidth, targetHeight: targetHeight
            )
            if outcome.changed, config.adbdRootEnabled, config.androidVersion == .android9 {
                let current = await MainActor.run {
                    self.isCurrentLaunch(generation) && self.state == .running
                }
                guard current else { return }
                _ = Self.restartGuestAgent()
            }
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.isPortrait = outcome.height > outcome.width
                if usesVirtualTouch, config.adbdRootEnabled, config.androidVersion == .android9 {
                    self.inputSender.startTouch(
                        adbPath: RKPaths.adbBin, serial: Self.adbEndpoint.serial,
                        width: outcome.width, height: outcome.height,
                        physicalWidth: config.displayWidth, physicalHeight: config.displayHeight
                    )
                }
                if let error = outcome.error {
                    self.statusLine = "屏幕切换失败：\(error)"
                    self.appendLog("orientation \(target.rawValue) failed: \(error)")
                } else {
                    self.statusLine = self.isPortrait ? "已切换竖屏" : "已切换横屏"
                    self.appendLog("orientation \(target.rawValue): \(outcome.width)x\(outcome.height)")
                }
            }
            let currentAfterRotation = await MainActor.run {
                self.isCurrentLaunch(generation) && self.state == .running
            }
            guard currentAfterRotation else { return }
            let compatibilityReady = outcome.error == nil
                ? compatibilityPackage.map { Self.markCompatibilityReady(for: $0) }
                : nil
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.orientationChangeInProgress = false
                if let compatibilityReady {
                    self.appendLog("compatibility ready \(compatibilityPackage ?? ""): \(compatibilityReady ? "ok" : "failed")")
                }
            }
        }
    }

    nonisolated private static func readCompatibilitySession(
        foregroundPackage: String
    ) -> (readable: Bool, session: RKCompatibilitySession?) {
        let path = compatibilitySessionRemoteFile
        let probe = runADB([
            "shell", "if [ -f \(path) ]; then cat \(path); else printf __REKINDLE_MISSING__; fi"
        ], timeout: 8)
        guard probe.succeeded else { return (false, nil) }
        let text = probe.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != "__REKINDLE_MISSING__", !text.isEmpty else { return (true, nil) }
        let parts = text.split(separator: " ").map(String.init)
        guard parts.count == 2,
              let state = RKCompatibilitySessionState(rawValue: parts[0]),
              compatibilityReferenceSizes[parts[1]] != nil else {
            return (true, nil)
        }
        let session = RKCompatibilitySession(state: state, package: parts[1])

        // 用户进入普通 App 时取消兼容会话，避免其他应用继承游戏分辨率。
        if foregroundPackage != launcherPackage, foregroundPackage != session.package {
            _ = runADB(["shell", "rm", "-f", path, path + ".tmp"], timeout: 8)
            return (true, nil)
        }
        // Launcher 前台时清理已退出游戏的陈旧 active 会话。
        if state == .active, foregroundPackage == launcherPackage {
            let process = runADB(["shell", "pidof", session.package], timeout: 8)
            if process.launchError == nil, !process.timedOut, process.exitCode == 1,
               process.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _ = runADB(["shell", "rm", "-f", path, path + ".tmp"], timeout: 8)
                return (true, nil)
            }
        }
        return (true, session)
    }

    nonisolated private static func markCompatibilityReady(for package: String) -> Bool {
        let path = compatibilitySessionRemoteFile
        let current = runADB(["shell", "cat", path], timeout: 8)
        let pending = "\(RKCompatibilitySessionState.pending.rawValue) \(package)"
        guard current.succeeded,
              current.output.trimmingCharacters(in: .whitespacesAndNewlines) == pending else {
            return false
        }
        let owner = runADB(["shell", "stat", "-c", "%u:%g", "/data/data/\(launcherPackage)"], timeout: 8)
        guard owner.succeeded else { return false }
        let ownership = owner.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let ready = "\(RKCompatibilitySessionState.ready.rawValue) \(package)"
        let temporary = path + ".ready.tmp"
        return runADB([
            "shell",
            "printf '\(ready)\\n' > \(temporary) && chown \(ownership) \(temporary) && chmod 0600 \(temporary) && mv \(temporary) \(path)"
        ], timeout: 10).succeeded
    }

    private struct RKRotationOutcome {
        let width: Int
        let height: Int
        let changed: Bool
        let error: String?
    }

    nonisolated private static func rotateGuest(
        to target: RKScreenOrientation,
        initial: (width: Int, height: Int),
        targetWidth: Int,
        targetHeight: Int
    ) -> RKRotationOutcome {
        guard initial.width != targetWidth || initial.height != targetHeight else {
            return RKRotationOutcome(width: initial.width, height: initial.height, changed: false, error: nil)
        }

        let acceleration = runADB(["shell", "settings", "get", "system", "accelerometer_rotation"], timeout: 10)
        if acceleration.succeeded, acceleration.output.trimmingCharacters(in: .whitespacesAndNewlines) != "0" {
            let disabled = runADB(["shell", "settings", "put", "system", "accelerometer_rotation", "0"], timeout: 10)
            guard disabled.succeeded else {
                return RKRotationOutcome(width: initial.width, height: initial.height, changed: false, error: disabled.failureDescription)
            }
        }
        let resized = runADB(["shell", "wm", "size", "\(targetWidth)x\(targetHeight)"], timeout: 20)
        guard resized.succeeded else {
            return RKRotationOutcome(width: initial.width, height: initial.height, changed: false, error: resized.failureDescription)
        }
        let rotation = runADB(["shell", "settings", "get", "system", "user_rotation"], timeout: 10)
        if rotation.succeeded, rotation.output.trimmingCharacters(in: .whitespacesAndNewlines) != "0" {
            let reset = runADB(["shell", "settings", "put", "system", "user_rotation", "0"], timeout: 10)
            guard reset.succeeded else {
                return RKRotationOutcome(width: targetWidth, height: targetHeight, changed: true, error: reset.failureDescription)
            }
        }
        Thread.sleep(forTimeInterval: 1)
        let actual = readDisplaySize() ?? (targetWidth, targetHeight)
        let matches = actual.width == targetWidth && actual.height == targetHeight
        return RKRotationOutcome(
            width: actual.width, height: actual.height, changed: true,
            error: matches ? nil : "Guest 仍为 \(actual.width)×\(actual.height)"
        )
    }

    /// 正式 App 所有入口统一按端口名解析稳定设备节点；不依赖 udev 符号链接，不回退 slirp。
    nonisolated private static var guestAgentLaunchCommand: String {
        "chmod 755 /data/local/tmp/rekindle-agent; modprobe virtio_console; " +
        "RKFB_PORT=; for p in /sys/class/virtio-ports/*; do " +
        "if [ \"$(cat $p/name 2>/dev/null)\" = \"cc.rekindle.rkfb\" ]; then RKFB_PORT=/dev/${p##*/}; break; fi; done; " +
        "if [ -z \"$RKFB_PORT\" ]; then echo 'RKFB virtio port not found' >&2; exit 1; fi; " +
        "nohup /data/local/tmp/rekindle-agent -fps 60 -serial \"$RKFB_PORT\"" +
        (ProcessInfo.processInfo.environment["REKINDLE_R11_RKFB_COMPRESS_FULL"] == "1"
            ? " -tile 256 -compress-full"
            : "") +
        " >/data/local/tmp/agent.log 2>&1 &"
    }

    nonisolated private static func restartGuestAgent() -> CommandResult {
        _ = runADB(["shell", "kill $(pidof rekindle-agent) 2>/dev/null || true"], timeout: 10)
        Thread.sleep(forTimeInterval: 0.3)
        return runADB(["shell", guestAgentLaunchCommand], timeout: 15)
    }

    /// 冷启动早期 `adb root` 会重启 adbd，随后短暂不可用；轮询 uid 确认 root 生效。
    @discardableResult
    nonisolated private static func waitForADBRoot(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if adbIsRoot() { return true }
            _ = runADB(["root"], timeout: 8)
            Thread.sleep(forTimeInterval: 0.5)
        }
        return adbIsRoot()
    }

    nonisolated private static func adbIsRoot() -> Bool {
        let result = runADB(["shell", "id", "-u"], timeout: 8)
        return result.succeeded &&
            result.output.trimmingCharacters(in: .whitespacesAndNewlines) == "0"
    }

    nonisolated private static func readDisplaySize() -> (width: Int, height: Int)? {
        let result = runADB(["shell", "wm", "size"], timeout: 10)
        guard result.succeeded else { return nil }
        return lastSize(in: result.output)
    }

    nonisolated static func lastSize(in text: String) -> (width: Int, height: Int)? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+)x(\d+)"#) else { return nil }
        let source = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard let match = matches.last, match.numberOfRanges == 3,
              let width = Int(source.substring(with: match.range(at: 1))),
              let height = Int(source.substring(with: match.range(at: 2))) else { return nil }
        return (width, height)
    }

    nonisolated private static func readForegroundOrientation() -> RKForegroundOrientation? {
        let result = runADB(["shell", "dumpsys", "activity", "activities"], timeout: 12)
        guard result.succeeded else { return nil }
        // dumpsys activity top 会先列出任务中的后台 Activity；必须读取真正 resumed 的项，
        // 否则返回 Launcher 后仍会被旧任务遮住，手动方向覆盖也无法随前台应用切换释放。
        let package = foregroundPackage(in: result.output)
        guard let package, !package.isEmpty else { return nil }
        var requested = firstCapture(in: result.output, pattern: #"requestedOrientation=(-?\d+)"#).flatMap(Int.init)
        if requested == nil, package != launcherPackage {
            // Android 9 的 ActivityRecord dump 不一定输出 requestedOrientation。
            // 前台窗口的 Configuration 已体现应用要求的横/竖方向，即使 DISPLAY 仍是另一方向也如此。
            let windows = runADB(["shell", "dumpsys", "window", "windows"], timeout: 12)
            if windows.succeeded {
                requested = foregroundWindowOrientation(in: windows.output, package: package)
            }
        }
        return RKForegroundOrientation(package: package, requestedOrientation: requested)
    }

    nonisolated static func foregroundPackage(in text: String) -> String? {
        firstCapture(in: text,
                     pattern: #"mResumedActivity:\s*ActivityRecord\{[^}]*\s([A-Za-z0-9_.]+)/"#)
    }

    /// `monkey` reports success as soon as the input event is injected.  On a
    /// cold Android 11 guest that is earlier than the game's protocol/login
    /// Activity becoming resumed, so callers must not treat the command result
    /// as proof that the game is actually in the foreground.
    nonisolated static func waitForForegroundPackage(
        _ package: String,
        timeout: TimeInterval = 30
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let dump = runADB(["shell", "dumpsys", "activity", "activities"], timeout: 12)
            if dump.succeeded, foregroundPackage(in: dump.output) == package {
                return true
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    nonisolated static func foregroundWindowOrientation(in text: String, package: String) -> Int? {
        var inForegroundWindow = false
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("  Window #") {
                inForegroundWindow = line.contains(" \(package)/")
            }
            guard inForegroundWindow, line.contains("mFullConfiguration=") else { continue }
            if let orientation = firstCapture(in: line, pattern: #"\s(land|port)(?:\s|\})"#) {
                return orientation == "land" ? 0 : 1
            }
        }
        return nil
    }

    nonisolated private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let source = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: source.length)),
              match.numberOfRanges > 1 else { return nil }
        return source.substring(with: match.range(at: 1))
    }

    nonisolated static func orientation(for requested: Int?) -> RKScreenOrientation? {
        switch requested {
        case 0, 6, 8, 11: return .landscape
        case 1, 7, 9, 12: return .portrait
        default: return nil
        }
    }

    nonisolated private static func syncAppearanceToGuest(dark: Bool) -> CommandResult {
        let owner = runADB(["shell", "stat", "-c", "%u:%g", "/data/data/\(launcherPackage)"])
        guard owner.succeeded else { return owner }
        let ownership = owner.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let temporary = NSTemporaryDirectory() + "rekindle-appearance-\(UUID().uuidString).txt"
        defer { try? FileManager.default.removeItem(atPath: temporary) }
        do {
            try "\(dark ? "dark" : "light")\n".write(toFile: temporary, atomically: true, encoding: .utf8)
        } catch {
            return CommandResult(output: "", exitCode: -1, timedOut: false, launchError: error.localizedDescription)
        }
        let remote = wallpaperRemoteDirectory + "/appearance.txt"
        var result = runADB(["shell", "mkdir", "-p", wallpaperRemoteDirectory])
        guard result.succeeded else { return result }
        result = runADB(["push", temporary, remote], timeout: 30)
        guard result.succeeded else { return result }
        result = runADB(["shell", "chown", ownership, remote])
        guard result.succeeded else { return result }
        result = runADB(["shell", "chmod", "0600", remote])
        guard result.succeeded else { return result }

        let night = runADB(["shell", "settings", "get", "secure", "ui_night_mode"], timeout: 10)
        let expected = dark ? "2" : "1"
        if night.succeeded, night.output.trimmingCharacters(in: .whitespacesAndNewlines) != expected {
            result = runADB(["shell", "cmd", "uimode", "night", dark ? "yes" : "no"], timeout: 15)
            guard result.succeeded else { return result }
        }
        return runADB(["shell", "am", "broadcast", "-a", "cc.rekindle.launcher.APPEARANCE_CHANGED", "-p", launcherPackage], timeout: 15)
    }

    // MARK: - 悬浮 Android 导航键

    func sendAndroidKey(_ keyCode: Int) {
        guard state == .running else { return }
        Task.detached(priority: .userInitiated) {
            _ = Self.runADB(["shell", "input", "keyevent", "\(keyCode)"], timeout: 10)
        }
    }

    // MARK: - P0 应用与文件管理

    /// adb install -r 覆盖安装到运行中的客系统（大文件耗时，detached 执行，输出进日志）
    func installApk(at url: URL) {
        guard state == .running, !apkInstalling, adbOperation == nil else { return }
        apkInstalling = true
        let generation = launchGeneration
        let name = url.lastPathComponent
        let accessing = url.startAccessingSecurityScopedResource()
        statusLine = "正在安装 \(name) …"
        appendLog("apk install: \(url.path)")
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let result = Self.runADB(["install", "-r", url.path], timeout: 180)
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.apkInstalling = false
                if result.succeeded, result.output.contains("Success") {
                    self.statusLine = "\(name) 安装完成"
                    self.appendLog("apk install ok: \(name)")
                } else {
                    self.statusLine = "\(name) 安装失败：\(result.failureDescription)"
                    self.appendLog("apk install failed: \(result.failureDescription)")
                }
            }
        }
    }

    nonisolated static func thirdPartyPackages(in output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.hasPrefix("package:") else { return nil }
            let package = String(value.dropFirst("package:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !package.isEmpty, package != launcherPackage else { return nil }
            return package
        }.sorted()
    }

    func refreshApps() {
        guard state == .running, !appsLoading else { return }
        appsLoading = true
        let generation = launchGeneration
        Task.detached(priority: .utility) { [weak self] in
            let result = Self.runADB(["shell", "pm", "list", "packages", "-3"])
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.appsLoading = false
                if result.succeeded {
                    self.installedPackages = Self.thirdPartyPackages(in: result.output)
                    self.appendLog("apps refreshed: \(self.installedPackages.count) third-party packages")
                } else {
                    self.statusLine = "应用列表读取失败：\(result.failureDescription)"
                    self.appendLog("apps refresh failed: \(result.failureDescription)")
                }
            }
        }
    }

    func launchApp(package: String) {
        guard state == .running, adbOperation == nil, !package.isEmpty else { return }
        adbOperation = "正在启动 \(package)"
        statusLine = "正在启动 \(package) …"
        let generation = launchGeneration
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Self.runADB(["shell", "monkey", "-p", package,
                                      "-c", "android.intent.category.LAUNCHER", "1"], timeout: 30)
            let injected = result.succeeded && result.output.contains("Events injected: 1")
            let foreground = injected && Self.waitForForegroundPackage(package, timeout: 30)
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.adbOperation = nil
                if foreground {
                    self.statusLine = "\(package) 已启动"
                    self.appendLog("app launch ok and foreground confirmed: \(package)")
                } else if injected {
                    self.statusLine = "应用已发起启动，但未进入前台：\(package)"
                    self.appendLog("app launch foreground timeout: \(package)")
                } else {
                    self.statusLine = "应用启动失败：\(result.failureDescription)"
                    self.appendLog("app launch failed: \(result.failureDescription)")
                }
            }
        }
    }

    func uninstallApp(package: String) {
        guard state == .running, adbOperation == nil, !package.isEmpty else { return }
        adbOperation = "正在卸载 \(package)"
        statusLine = "正在卸载 \(package) …"
        let generation = launchGeneration
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Self.runADB(["uninstall", package], timeout: 60)
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.adbOperation = nil
                if result.succeeded, result.output.contains("Success") {
                    self.statusLine = "\(package) 已卸载"
                    self.appendLog("app uninstall ok: \(package)")
                    self.refreshApps()
                } else {
                    self.statusLine = "应用卸载失败：\(result.failureDescription)"
                    self.appendLog("app uninstall failed: \(result.failureDescription)")
                }
            }
        }
    }

    nonisolated static func downloadFileNames(in output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let name = String(line)
            let candidate = name.trimmingCharacters(in: .whitespaces)
            guard !candidate.isEmpty else { return nil }
            let daemonStarting = candidate.hasPrefix("* daemon not running; starting now at tcp:")
            let daemonStarted = candidate == "* daemon started successfully *"
            guard !daemonStarting, !daemonStarted else { return nil }
            return name
        }
    }

    func refreshDownloadFiles() {
        guard state == .running, !downloadFilesLoading, adbOperation == nil, !apkInstalling else { return }
        downloadFilesLoading = true
        let generation = launchGeneration
        Task.detached(priority: .utility) { [weak self] in
            let result = Self.runADB(["shell", "ls", "-1", "/sdcard/Download/"])
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.downloadFilesLoading = false
                if result.succeeded {
                    self.downloadFiles = Self.downloadFileNames(in: result.output)
                    self.appendLog("download files refreshed: \(self.downloadFiles.count) entries")
                } else {
                    self.statusLine = "下载目录读取失败：\(result.failureDescription)"
                    self.appendLog("download files refresh failed: \(result.failureDescription)")
                }
            }
        }
    }

    func importFile(at url: URL) {
        guard state == .running, adbOperation == nil, !apkInstalling else { return }
        let name = url.lastPathComponent
        let remotePath = "/sdcard/Download/\(name)"
        let accessing = url.startAccessingSecurityScopedResource()
        adbOperation = "正在导入 \(name)"
        statusLine = "正在导入 \(name) …"
        let generation = launchGeneration
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let directory = Self.runADB(["shell", "mkdir", "-p", "/sdcard/Download"])
            let result = directory.succeeded
                ? Self.runADB(["push", url.path, remotePath], timeout: 180)
                : directory
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.adbOperation = nil
                if result.succeeded {
                    self.statusLine = "已导入到 \(remotePath)"
                    self.appendLog("file import ok: \(remotePath)")
                } else {
                    self.statusLine = "文件导入失败：\(result.failureDescription)"
                    self.appendLog("file import failed: \(result.failureDescription)")
                }
            }
        }
    }

    func exportFile(remotePath: String, to url: URL) {
        let source = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state == .running, adbOperation == nil, !apkInstalling, !source.isEmpty else { return }
        let accessing = url.startAccessingSecurityScopedResource()
        adbOperation = "正在导出 \(url.lastPathComponent)"
        statusLine = "正在导出 \(source) …"
        let generation = launchGeneration
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let result = Self.runADB(["pull", source, url.path], timeout: 180)
            await MainActor.run { [weak self] in
                guard let self, self.isCurrentLaunch(generation), self.state == .running else { return }
                self.adbOperation = nil
                if result.succeeded {
                    self.statusLine = "已导出到 \(url.path)"
                    self.appendLog("file export ok: \(url.path)")
                } else {
                    self.statusLine = "文件导出失败：\(result.failureDescription)"
                    self.appendLog("file export failed: \(result.failureDescription)")
                }
            }
        }
    }
}
