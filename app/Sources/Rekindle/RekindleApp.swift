import SwiftUI
import AppKit
import Metal
import UniformTypeIdentifiers

private extension Notification.Name {
    static let rkOpenSettings = Notification.Name("cc.rekindle.open-settings")
}

private func rkMainWindow() -> NSWindow? {
    NSApp.windows.first {
        !($0 is NSPanel) &&
        $0.identifier?.rawValue != "com_apple_SwiftUI_Settings_window" &&
        $0.sheetParent == nil &&
        $0.canBecomeMain &&
        $0.canBecomeKey &&
        $0.styleMask.contains(.titled)
    }
}

func rkOrientationLayout(
    currentContentSize current: NSSize,
    visibleFrameSize visible: NSSize,
    portrait: Bool,
    toolbarHeight: CGFloat
) -> (contentSize: NSSize, minimumContentSize: NSSize) {
    let androidContentHeight = max(1, current.height - toolbarHeight)
    let limit = max(960, (portrait ? visible.height : visible.width) - 40 - (portrait ? toolbarHeight : 0))
    let longSide = min(max(960, max(current.width, androidContentHeight)), limit)
    let contentSize = portrait
        ? NSSize(width: longSide * 9 / 16, height: longSide + toolbarHeight)
        : NSSize(width: longSide, height: longSide * 9 / 16 + toolbarHeight)
    let minimumContentSize = portrait
        ? NSSize(width: 540, height: 960 + toolbarHeight)
        : NSSize(width: 960, height: 540 + toolbarHeight)
    return (contentSize, minimumContentSize)
}

private func rkShowMainWindow() {
    if let window = rkMainWindow() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        if window.frame.width < 100 || window.frame.height < 100 {
            window.setFrame(NSRect(x: 100, y: 100, width: 1152, height: 648), display: true)
        }
        window.makeKeyAndOrderFront(nil)
    }
    NSApp.activate()
}

final class RKAppDelegate: NSObject, NSApplicationDelegate {
    var vm: RKVMController?

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        rkShowMainWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        vm?.stop()
    }
}

@main
struct RekindleApp: App {
    @NSApplicationDelegateAdaptor(RKAppDelegate.self) private var appDelegate
    @StateObject private var vm = RKVMController()

    init() {
        RKPaths.syncBundledRuntimeIfNeeded()
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--framebench") {
            let secs = idx + 1 < args.count ? (Int(args[idx + 1]) ?? 5) : 5
            exit(RKFrameSourceSelfTest.run(seconds: secs))
        }
    }

    var body: some Scene {
        WindowGroup("拾光 Rekindle") {
            ContentView(vm: vm)
                .preferredColorScheme(vm.settings.appearance.colorScheme)
                .tint(vm.settings.themeColor.color)
                .environment(\.rkAccent, vm.settings.themeColor.color)
                .onAppear { appDelegate.vm = vm }
        }
        .windowResizability(.contentMinSize)

        MenuBarExtra("Rekindle", systemImage: "flame.fill") {
            RKMenuBarContent(vm: vm)
                .tint(vm.settings.themeColor.color)
                .environment(\.rkAccent, vm.settings.themeColor.color)
        }
        .menuBarExtraStyle(.menu)
    }
}

// MARK: - 视觉系统

enum RKTheme {
    private static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    static let background = adaptive(
        light: NSColor(calibratedRed: 0.955, green: 0.960, blue: 0.970, alpha: 1),
        dark: NSColor(calibratedRed: 0.025, green: 0.034, blue: 0.052, alpha: 1)
    )
    static let surface = adaptive(
        light: NSColor(calibratedWhite: 1.0, alpha: 1),
        dark: NSColor(calibratedRed: 0.050, green: 0.066, blue: 0.094, alpha: 1)
    )
    static let raised = adaptive(
        light: NSColor(calibratedRed: 0.910, green: 0.925, blue: 0.945, alpha: 1),
        dark: NSColor(calibratedRed: 0.078, green: 0.098, blue: 0.132, alpha: 1)
    )
    static let accent = Color(red: 0.82, green: 0.36, blue: 0.10)
    static let separator = adaptive(
        light: NSColor.black.withAlphaComponent(0.10),
        dark: NSColor.white.withAlphaComponent(0.09)
    )
    static let muted = adaptive(
        light: NSColor.black.withAlphaComponent(0.56),
        dark: NSColor.white.withAlphaComponent(0.56)
    )
}

private struct RKAccentEnvironmentKey: EnvironmentKey {
    static let defaultValue = RKTheme.accent
}

extension EnvironmentValues {
    var rkAccent: Color {
        get { self[RKAccentEnvironmentKey.self] }
        set { self[RKAccentEnvironmentKey.self] = newValue }
    }
}

extension RKAppearanceMode {
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

extension RKThemeColor {
    var color: Color {
        switch self {
        case .ember: Color(red: 0.82, green: 0.36, blue: 0.10)
        case .ocean: Color(red: 0.12, green: 0.43, blue: 0.78)
        case .violet: Color(red: 0.45, green: 0.32, blue: 0.82)
        case .forest: Color(red: 0.10, green: 0.48, blue: 0.32)
        case .rose: Color(red: 0.75, green: 0.20, blue: 0.38)
        }
    }
}

@MainActor
private final class RKNativeTitleBar: NSObject {
    private weak var vm: RKVMController?
    private let openSettings: () -> Void
    private let controlsView = NSStackView()
    private let brandView = NSStackView()

    init(vm: RKVMController, openSettings: @escaping () -> Void) {
        self.vm = vm
        self.openSettings = openSettings
        super.init()
        makeControls()
        makeBrand()
    }

    func install(on window: NSWindow) {
        window.toolbar = nil
        guard let titleBar = window.standardWindowButton(.closeButton)?.superview else { return }
        installAccessory(controlsView, in: titleBar, trailing: true)
        installAccessory(brandView, in: titleBar, trailing: false)
        update(isRunning: vm?.state == .running)
    }

    func update(isRunning: Bool) {
        controlsView.isHidden = !isRunning
    }

    private func installAccessory(_ view: NSView, in titleBar: NSView, trailing: Bool) {
        if view.superview !== titleBar {
            view.removeFromSuperview()
            titleBar.addSubview(view)
        }
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.centerYAnchor.constraint(equalTo: titleBar.centerYAnchor),
            trailing
                ? view.trailingAnchor.constraint(equalTo: titleBar.trailingAnchor, constant: -8)
                : view.centerXAnchor.constraint(equalTo: titleBar.centerXAnchor)
        ])
    }

    private func makeBrand() {
        brandView.orientation = .horizontal
        brandView.alignment = .centerY
        brandView.spacing = 6

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16)
        ])

        let label = NSTextField(labelWithString: "Rekindle")
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .labelColor
        brandView.addArrangedSubview(icon)
        brandView.addArrangedSubview(label)
    }

    private func makeControls() {
        controlsView.orientation = .horizontal
        controlsView.alignment = .centerY
        controlsView.spacing = 2
        controlsView.translatesAutoresizingMaskIntoConstraints = false

        let buttons = [
            ("rotate.right", "切换横竖屏"),
            ("chevron.backward", "返回"),
            ("house", "主屏"),
            ("square.stack", "最近任务"),
            ("gearshape", "设置中心 (⌘,)")
        ]
        for (tag, descriptor) in buttons.enumerated() {
            let button = NSButton()
            button.tag = tag
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.setButtonType(.momentaryPushIn)
            button.focusRingType = .exterior
            button.refusesFirstResponder = false
            button.toolTip = descriptor.1
            button.setAccessibilityLabel(descriptor.1)
            if tag == 4 {
                button.keyEquivalent = ","
                button.keyEquivalentModifierMask = .command
            }
            button.contentTintColor = .controlTextColor
            button.target = self
            button.action = #selector(performControl(_:))
            if var image = NSImage(systemSymbolName: descriptor.0, accessibilityDescription: descriptor.1) {
                image = image.withSymbolConfiguration(
                    NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
                ) ?? image
                button.image = image
            }
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 28),
                button.heightAnchor.constraint(equalToConstant: 28)
            ])
            controlsView.addArrangedSubview(button)
        }
        NSLayoutConstraint.activate([
            controlsView.widthAnchor.constraint(equalToConstant: 148),
            controlsView.heightAnchor.constraint(equalToConstant: 28)
        ])
    }

    @objc private func performControl(_ sender: NSButton) {
        switch sender.tag {
        case 0: vm?.toggleOrientation()
        case 1: vm?.sendAndroidKey(4)
        case 2: vm?.sendAndroidKey(3)
        case 3: vm?.sendAndroidKey(187)
        case 4: openSettings()
        default: break
        }
    }
}

struct ContentView: View {
    @ObservedObject var vm: RKVMController
    @Environment(\.rkAccent) private var accent
    @Environment(\.colorScheme) private var colorScheme
    @State private var settingsWindow: RKSettingsWindowController?
    @State private var apkDropTargeted = false
    @State private var autoStartRequested = false
    @State private var nativeTitleBar: RKNativeTitleBar?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if vm.envReady {
                androidWindow
            } else {
                RKSetupWizardView(vm: vm)
            }
        }
        .frame(
            minWidth: vm.isPortrait ? 540 : 960,
            idealWidth: vm.isPortrait ? 720 : 1152,
            minHeight: vm.isPortrait ? 960 : 540,
            idealHeight: vm.isPortrait ? 1280 : 648
        )
        .background(RKTheme.background)
        .preferredColorScheme(vm.settings.appearance.colorScheme)
        .tint(accent)
        .onAppear {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
            configureWindows()
            vm.recheckSetup()
            autoStartIfPossible()
            vm.syncAppearance(dark: colorScheme == .dark)
        }
        .onChange(of: vm.envReady) {
            autoStartIfPossible()
        }
        .onChange(of: vm.state) { _, state in
            nativeTitleBar?.update(isRunning: state == .running)
            if state == .running { vm.syncAppearance(dark: colorScheme == .dark) }
        }
        .onChange(of: colorScheme) { _, scheme in
            vm.syncAppearance(dark: scheme == .dark)
            updateWindowAppearance()
        }
        .onChange(of: vm.isPortrait) { _, portrait in
            applyOrientation(portrait)
        }
        .onReceive(NotificationCenter.default.publisher(for: .rkOpenSettings)) { _ in
            openSettings()
        }
    }

    private var androidWindow: some View {
        ZStack {
            Color.black

            if vm.state != .stopped {
                RKDisplayContainer(source: vm.frameSource, input: vm.inputSender,
                                   isPortrait: vm.isPortrait, onFPS: vm.updateRenderFPS)
                    .opacity(vm.state == .running ? 1 : 0)
            }

            if vm.state != .running {
                RKStartupView(vm: vm, openSettings: openSettings)
                    .transition(.opacity)
            }

            if vm.apkInstalling {
                Label("正在安装 APK…", systemImage: "arrow.down.app")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(.ultraThinMaterial, in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 24)
            }

            if apkDropTargeted {
                RoundedRectangle(cornerRadius: 20)
                    .stroke(accent, lineWidth: 2)
                    .background(RoundedRectangle(cornerRadius: 20).fill(Color.black.opacity(0.68)))
                    .overlay {
                        VStack(spacing: 14) {
                            Image(systemName: "arrow.down.app")
                                .font(.system(size: 38, weight: .light))
                            Text("松开以安装 APK")
                                .font(.system(size: 21, weight: .semibold))
                            Text(vm.state == .running ? "应用将安装到当前 Android 实例" : "请先启动 Android 实例")
                                .font(.system(size: 12))
                                .foregroundStyle(RKTheme.muted)
                        }
                        .foregroundStyle(.white)
                    }
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: vm.state)
        .onDrop(of: [UTType.fileURL], isTargeted: $apkDropTargeted) { providers in
            handleApkDrop(providers)
        }
    }

    private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = RKSettingsWindowController()
        }
        settingsWindow?.show(vm: vm)
    }

    private func autoStartIfPossible() {
        guard !autoStartRequested, vm.envReady, vm.canStart else { return }
        autoStartRequested = true
        vm.start()
    }

    private func applyOrientation(_ portrait: Bool) {
        DispatchQueue.main.async {
            guard let window = rkMainWindow() else { return }
            let current = window.contentRect(forFrameRect: window.frame).size
            let visible = window.screen?.visibleFrame.size ?? NSSize(width: 1920, height: 1080)
            let toolbarHeight: CGFloat = 0
            let layout = rkOrientationLayout(
                currentContentSize: current,
                visibleFrameSize: visible,
                portrait: portrait,
                toolbarHeight: toolbarHeight
            )
            window.contentAspectRatio = layout.contentSize
            window.contentMinSize = layout.minimumContentSize
            window.setContentSize(layout.contentSize)
        }
    }

    private func updateWindowAppearance() {
        DispatchQueue.main.async {
            guard let window = rkMainWindow() else { return }
            window.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
            window.backgroundColor = .windowBackgroundColor
        }
    }

    private func configureWindows() {
        DispatchQueue.main.async {
            guard let window = rkMainWindow() else { return }
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = false
            window.styleMask.remove(.fullSizeContentView)
            if nativeTitleBar == nil {
                nativeTitleBar = RKNativeTitleBar(vm: vm) {
                    openSettings()
                }
            }
            nativeTitleBar?.install(on: window)
            window.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
            window.backgroundColor = .windowBackgroundColor
            let restoredContent = window.contentRect(forFrameRect: window.frame).size
            let width = max(960, restoredContent.width)
            window.setContentSize(NSSize(width: width, height: width * 9 / 16))
            window.contentAspectRatio = NSSize(width: 16, height: 9)
            window.contentMinSize = NSSize(width: 960, height: 540)
            if window.isMiniaturized { window.deminiaturize(nil) }
            if window.frame.width < 100 || window.frame.height < 100 {
                window.setFrame(NSRect(x: 100, y: 100, width: 1152, height: 648), display: true)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
    }

    private func handleApkDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }) else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url, url.pathExtension.lowercased() == "apk" else { return }
            DispatchQueue.main.async { vm.installApk(at: url) }
        }
        return true
    }
}

private struct RKMenuBarContent: View {
    @ObservedObject var vm: RKVMController
    @Environment(\.rkAccent) private var accent

    var body: some View {
        Button("Rekindle") { rkShowMainWindow() }
        Divider()
        if vm.canStop {
            Button("停止") { vm.stop() }
        } else {
            Button("启动") { vm.start() }
                .disabled(!vm.canStart)
        }
        Divider()
        Button("设置…") {
            rkShowMainWindow()
            NotificationCenter.default.post(name: .rkOpenSettings, object: nil)
        }
        Button("退出") { NSApp.terminate(nil) }
    }
}

// MARK: - 品牌启动画面

private struct RKStartupActivityRing: View {
    @Environment(\.rkAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let duration = 2.6

    var body: some View {
        Group {
            if reduceMotion {
                ring(rotation: 24)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let progress = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: duration) / duration
                    ring(rotation: progress * 360)
                }
            }
        }
        .frame(width: 142, height: 142)
        .accessibilityHidden(true)
    }

    private func ring(rotation: Double) -> some View {
        Circle()
            .trim(from: 0.08, to: 0.72)
            .stroke(
                AngularGradient(colors: [.clear, accent], center: .center),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
            )
            .rotationEffect(.degrees(rotation))
            .frame(width: 142, height: 142)
    }
}

struct RKStartupView: View {
    @ObservedObject var vm: RKVMController
    @Environment(\.rkAccent) private var accent
    let openSettings: () -> Void

    private var stopped: Bool { vm.state == .stopped }

    private var phase: String {
        switch vm.state {
        case .booting:
            return vm.statusLine.isEmpty ? "正在启动" : vm.statusLine
        case .stopping: return "正在安全关闭 Android"
        default: return ""
        }
    }

    var body: some View {
        ZStack {
            RKTheme.background
            RadialGradient(
                colors: [accent.opacity(0.16), accent.opacity(0.025), .clear],
                center: .center,
                startRadius: 5,
                endRadius: 340
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .offset(y: -110)

            VStack(spacing: 0) {
                Spacer()

                ZStack {
                    Circle()
                        .stroke(accent.opacity(0.10), lineWidth: 1)
                        .frame(width: 142, height: 142)
                    if !stopped {
                        RKStartupActivityRing()
                    }
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .shadow(color: accent.opacity(0.20), radius: 28)
                }
                .frame(width: 142, height: 142)
                .padding(.bottom, 28)

                Text("拾光")
                    .font(.system(size: 44, weight: .medium, design: .rounded))
                    .tracking(5)
                Text("REKINDLE")
                    .font(.system(size: 10, weight: .medium))
                    .tracking(7)
                    .foregroundStyle(RKTheme.muted)
                    .padding(.top, 8)

                if stopped {
                    Button(action: vm.start) {
                        Label("启动 Android", systemImage: "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .padding(.top, 34)
                }

                Spacer()

                Group {
                    if case .booting = vm.state {
                        VStack(spacing: 10) {
                            HStack {
                                Text(phase)
                                    .lineLimit(1)
                                Spacer(minLength: 16)
                                Text("\(Int((vm.bootProgress * 100).rounded()))%")
                                    .monospacedDigit()
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(RKTheme.muted)
                            ProgressView(value: vm.bootProgress, total: 1)
                                .progressViewStyle(.linear)
                                .tint(accent)
                        }
                        .frame(width: 420)
                    } else {
                        HStack(spacing: 10) {
                            if !stopped {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(accent)
                            }
                            Text(stopped ? (vm.startupError == nil ? "Android 已暂停" : "主屏准备失败") : phase)
                                .font(.system(size: 12))
                                .foregroundStyle(RKTheme.muted)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 4)

                if stopped, let startupError = vm.startupError {
                    Text(startupError)
                        .font(.system(size: 11))
                        .foregroundStyle(accent)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 520)
                        .padding(.top, 12)
                }
            }
            .padding(38)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 15))
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .foregroundStyle(RKTheme.muted)
            .accessibilityLabel("设置中心")
            .help("设置中心")
            .padding(18)
        }
    }
}

// MARK: - 设置中心

enum RKSettingsTab: String, CaseIterable, Identifiable {
    case general = "实例"
    case appearance = "外观"
    case performance = "性能"
    case display = "显示"
    case device = "设备"
    case disk = "磁盘"
    case apps = "应用"
    case files = "文件"
    case logs = "日志"
    case about = "关于"

    var id: String { rawValue }

    var accessibilityLabel: String { rawValue }

    var accessibilityIdentifier: String {
        switch self {
        case .general: "settings.general"
        case .appearance: "settings.appearance"
        case .performance: "settings.performance"
        case .display: "settings.display"
        case .device: "settings.device"
        case .disk: "settings.disk"
        case .apps: "settings.apps"
        case .files: "settings.files"
        case .logs: "settings.logs"
        case .about: "settings.about"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "desktopcomputer"
        case .appearance: "paintpalette"
        case .performance: "speedometer"
        case .display: "display"
        case .device: "iphone"
        case .disk: "internaldrive"
        case .apps: "square.grid.2x2"
        case .files: "folder"
        case .logs: "doc.text"
        case .about: "info.circle"
        }
    }

    var hasConfigurationActions: Bool {
        switch self {
        case .general, .appearance, .performance, .display, .device: true
        default: false
        }
    }
}

@MainActor
private final class RKSettingsWindowController {
    private var window: NSPanel?

    func show(vm: RKVMController) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 660),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "设置中心"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.contentMinSize = NSSize(width: 720, height: 520)
        window.contentView = NSHostingView(rootView: RKSettingsCenter(vm: vm, onClose: { [weak window] in
            window?.close()
        }))
        window.setContentSize(NSSize(width: 900, height: 660))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        self.window = window
    }
}

private struct RKWindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> RKWindowDragView {
        RKWindowDragView()
    }

    func updateNSView(_ nsView: RKWindowDragView, context: Context) {}
}

private final class RKWindowDragView: NSView {
    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}

struct RKSettingsCenter: View {
    @ObservedObject var vm: RKVMController
    let onClose: () -> Void
    @Environment(\.rkAccent) private var accent
    @State private var tab: RKSettingsTab = .general
    @State private var draft = RKEmulatorSettings.default
    @State private var showDiscardConfirmation = false
    @State private var errorMessage: String?

    private var hasUnsavedChanges: Bool {
        draft.normalized() != vm.settings
    }

    private var restartRequired: Bool {
        vm.state != .stopped && vm.settings.hasBootChanges(comparedTo: vm.activeSettings)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 18, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                Text("设置中心")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button(action: requestClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(RKTheme.muted)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭设置中心")
                .help("关闭")
            }
            .padding(.horizontal, 24)
            .frame(height: 28)
            .background(RKWindowDragArea())

            Rectangle().fill(RKTheme.separator).frame(height: 1)

            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(RKSettingsTab.allCases) { item in
                        Button { tab = item } label: {
                            HStack(spacing: 8) {
                                Image(systemName: item.systemImage)
                                    .font(.system(size: 13, weight: tab == item ? .semibold : .regular))
                                    .frame(width: 16, height: 16)
                                Text(item.rawValue)
                                    .font(.system(size: 13, weight: tab == item ? .semibold : .regular))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .frame(height: 16, alignment: .leading)
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(tab == item ? Color.primary : RKTheme.muted)
                            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                            .padding(.horizontal, 12)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(tab == item ? accent.opacity(0.15) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(item.accessibilityLabel)
                        .accessibilityIdentifier(item.accessibilityIdentifier)
                        .accessibilityAddTraits(tab == item ? .isSelected : [])
                    }
                    Spacer()
                    Text("\(vm.state == .stopped ? vm.settings.androidVersion.displayName : vm.activeSettings.androidVersion.displayName) · x86_64")
                        .font(.system(size: 10))
                        .foregroundStyle(RKTheme.muted)
                        .frame(height: 28)
                        .padding(.horizontal, 12)
                }
                .padding(.horizontal, 12)
                .padding(.top, 16)
                .frame(width: 156)
                .background(RKTheme.surface.opacity(0.45))

                Rectangle().fill(RKTheme.separator).frame(width: 1)

                Group {
                    switch tab {
                    case .general:
                        RKGeneralSettings(vm: vm, settings: $draft)
                    case .appearance:
                        RKAppearanceSettings(vm: vm, settings: $draft)
                    case .performance:
                        RKPerformanceSettings(vm: vm, settings: $draft)
                    case .display:
                        RKDisplaySettings(settings: $draft)
                    case .device:
                        RKDeviceSettings(vm: vm, settings: $draft)
                    case .disk:
                        RKDiskSettings(vm: vm)
                    case .apps:
                        RKAppsSettings(vm: vm)
                    case .files:
                        RKFilesSettings(vm: vm)
                    case .logs:
                        RKLogView(lines: vm.logLines)
                            .padding(24)
                    case .about:
                        RKAboutSettings()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(RKTheme.background)
            }
            .frame(maxHeight: .infinity)

            if restartRequired || vm.isSwitching {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.clockwise.circle")
                        .foregroundStyle(accent)
                    Text(vm.isSwitching
                         ? "正在停止当前系统，确认退出后启动 \(vm.switchTarget?.displayName ?? vm.settings.androidVersion.displayName)"
                         : vm.settings.androidVersion != vm.activeSettings.androidVersion
                            ? "已选择 \(vm.settings.androidVersion.displayName)，两个系统的数据保持独立"
                            : "部分已保存设置将在重启 Android 后生效")
                        .font(.system(size: 12))
                    Spacer()
                    Button(vm.settings.androidVersion == vm.activeSettings.androidVersion
                           ? "立即重启"
                           : "重启到 \(vm.settings.androidVersion.displayName)", action: vm.restart)
                        .buttonStyle(.bordered)
                        .disabled(vm.diskOperationInProgress || vm.state == .stopping)
                        .accessibilityIdentifier("settings.restart")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(accent.opacity(0.07))
                .overlay(alignment: .top) {
                    Rectangle().fill(RKTheme.separator).frame(height: 1)
                }
            }

            if tab.hasConfigurationActions {
                Rectangle().fill(RKTheme.separator).frame(height: 1)
                HStack(spacing: 12) {
                    Button("恢复默认") { draft = .default }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .foregroundStyle(RKTheme.muted)
                    Text(hasUnsavedChanges ? "有未保存的修改" : "所有更改已保存")
                        .font(.system(size: 11))
                        .foregroundStyle(RKTheme.muted)
                    Spacer()
                    Button("保存设置", action: save)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!hasUnsavedChanges)
                        .keyboardShortcut("s", modifiers: .command)
                }
                .padding(.horizontal, 20)
                .frame(height: 28)
                .background(RKTheme.background)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
        .background(RKTheme.background.ignoresSafeArea())
        .preferredColorScheme(vm.settings.appearance.colorScheme)
        .tint(accent)
        .interactiveDismissDisabled(hasUnsavedChanges)
        .onAppear { draft = vm.settings }
        .onChange(of: vm.settings) { _, newValue in
            if !hasUnsavedChanges { draft = newValue }
        }
        .alert("有未保存的修改", isPresented: $showDiscardConfirmation) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃修改", role: .destructive) { onClose() }
        } message: {
            Text("关闭设置中心将丢失尚未保存的修改。")
        }
        .alert("设置保存失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "未知错误")
        }
    }

    private func requestClose() {
        if hasUnsavedChanges {
            showDiscardConfirmation = true
        } else {
            onClose()
        }
    }

    private func save() {
        let value = draft.normalized()
        do {
            try vm.saveSettings(value)
            draft = value
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct RKGeneralSettings: View {
    @ObservedObject var vm: RKVMController
    @Binding var settings: RKEmulatorSettings
    @Environment(\.rkAccent) private var accent

    private var displayedVersion: RKAndroidVersion {
        vm.state == .stopped ? settings.androidVersion : vm.activeSettings.androidVersion
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                RKSettingsHeader(
                    title: "默认实例",
                    subtitle: "选择下次启动的 Android 版本，并查看本次实际运行状态"
                )

                RKSettingsSection(title: "系统版本") {
                    RKSettingControlRow(
                        title: "运行环境",
                        detail: "桌面端已固定使用 Android 11；Android 9 运行链路已停用"
                    ) {
                        Text("Android 11")
                            .foregroundStyle(.primary)
                            .accessibilityLabel("Android 11")
                            .accessibilityIdentifier("settings.general.androidVersion.android11")
                    }
                }

                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(accent.opacity(0.10))
                            .frame(width: 46, height: 46)
                        Circle()
                            .fill(vm.state == .running ? Color(red: 0.30, green: 0.78, blue: 0.52) : RKTheme.muted)
                            .frame(width: 10, height: 10)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(displayedVersion.displayName) · x86_64")
                            .font(.system(size: 15, weight: .semibold))
                            .accessibilityIdentifier("settings.general.displayedVersion")
                        Text(vm.statusLine.isEmpty ? vm.state.rawValue : vm.statusLine)
                            .font(.system(size: 11))
                            .foregroundStyle(RKTheme.muted)
                            .lineLimit(2)
                    }
                    Spacer()
                    if vm.diskOperationInProgress {
                        ProgressView()
                            .controlSize(.small)
                    } else if vm.canStart {
                        Button("启动 \(settings.androidVersion.displayName)", action: vm.start)
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("settings.general.start")
                    } else {
                        Button(vm.isSwitching ? "正在切换…" : vm.state == .stopping ? "正在停止…" : "停止 Android", action: vm.stop)
                            .buttonStyle(.bordered)
                            .disabled(!vm.canStop)
                    }
                }
                .padding(16)
                .background(RKTheme.surface, in: RoundedRectangle(cornerRadius: 12))

                RKSettingsSection(title: "运行信息") {
                    RKSettingRow(
                        label: "本次运行版本",
                        value: vm.state == .stopped ? "未运行" : vm.activeSettings.androidVersion.displayName
                    )
                    .accessibilityIdentifier("settings.general.activeVersion")
                    RKSettingRow(label: "下次启动版本", value: vm.settings.androidVersion.displayName)
                        .accessibilityIdentifier("settings.general.savedVersion")
                    if let target = vm.switchTarget {
                        RKSettingRow(label: "切换目标", value: target.displayName)
                    }
                    RKSettingRow(label: "画面尺寸", value: vm.frameSource.latest.map { "\($0.width) × \($0.height)" } ?? "—")
                    RKSettingRow(label: "渲染 / 采集", value: vm.state == .stopped ? "—" : "\(vm.renderFPS) / \(vm.sourceFPS) FPS")
                    RKSettingRow(label: "ADB 地址", value: vm.state == .stopped ? "未连接" : vm.adbAddress)
                    RKSettingRow(
                        label: "本次启动配置",
                        value: vm.state == .stopped ? "—" : "\(vm.activeSettings.cpuCores) 核 · \(vm.activeSettings.memoryMB / 1024) GB · \(vm.activeSettings.displayWidth) × \(vm.activeSettings.displayHeight)"
                    )
                }

            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }
}

struct RKAppearanceSettings: View {
    @ObservedObject var vm: RKVMController
    @Binding var settings: RKEmulatorSettings
    @Environment(\.rkAccent) private var accent
    @State private var importError: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                RKSettingsSection(title: "外观模式") {
                    Picker("外观模式", selection: $settings.appearance) {
                        ForEach(RKAppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .accessibilityLabel("外观模式")
                }

                RKSettingsSection(title: "主题色") {
                    HStack(spacing: 10) {
                        ForEach(RKThemeColor.allCases) { theme in
                            Button {
                                settings.themeColor = theme
                            } label: {
                                VStack(spacing: 7) {
                                    Circle()
                                        .fill(theme.color)
                                        .frame(width: 28, height: 28)
                                        .overlay {
                                            if settings.themeColor == theme {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 11, weight: .bold))
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                    Text(theme.title)
                                        .font(.system(size: 11))
                                        .foregroundStyle(Color.primary)
                                }
                                .frame(maxWidth: .infinity, minHeight: 64)
                                .background(
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(settings.themeColor == theme ? theme.color.opacity(0.12) : Color.clear)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(theme.title)
                            .accessibilityAddTraits(settings.themeColor == theme ? .isSelected : [])
                        }
                    }
                }

                RKSettingsSection(title: "桌面背景") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 12)], spacing: 12) {
                        ForEach(RKWallpaper.allCases) { wallpaper in
                            wallpaperCard(
                                id: wallpaper.rawValue,
                                title: wallpaper.title,
                                url: RKPaths.wallpaperFile(named: wallpaper.rawValue)
                            )
                        }
                        if let custom = RKPaths.wallpaperFile(named: RKWallpaper.customID) {
                            wallpaperCard(id: RKWallpaper.customID, title: "自定义", url: custom)
                        }
                    }
                    Button("选择自定义图片…", action: chooseWallpaper)
                    if let importError {
                        Text(importError)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                }

            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }

    @ViewBuilder
    private func wallpaperCard(id: String, title: String, url: URL?) -> some View {
        let selected = settings.wallpaper == id
        Button {
            settings.wallpaper = id
        } label: {
            VStack(spacing: 7) {
                ZStack {
                    Rectangle().fill(RKTheme.raised)
                    if let url, let image = NSImage(contentsOf: url) {
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "photo")
                            .foregroundStyle(RKTheme.muted)
                    }
                }
                .frame(height: 82)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(accent, Color.white)
                            .padding(6)
                    }
                }
                Text(title)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .foregroundStyle(Color.primary)
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 11)
                    .fill(selected ? accent.opacity(0.10) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .stroke(selected ? accent : RKTheme.separator, lineWidth: selected ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint("桌面背景")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func chooseWallpaper() {
        let panel = NSOpenPanel()
        panel.title = "选择桌面背景图"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            settings.wallpaper = try vm.importCustomWallpaper(at: url)
            importError = nil
        } catch {
            importError = error.localizedDescription
        }
    }
}

struct RKAboutSettings: View {
    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.14.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "14"
        return "\(short) (\(build))"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 16) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .frame(width: 64, height: 64)
                            .clipShape(RoundedRectangle(cornerRadius: 15))
                        VStack(alignment: .leading, spacing: 5) {
                            Text("拾光 Rekindle")
                                .font(.system(size: 22, weight: .semibold))
                            Text("在 Mac 上运行独立 Android 实例")
                                .font(.system(size: 12))
                                .foregroundStyle(RKTheme.muted)
                        }
                        Spacer()
                    }

                    Rectangle().fill(RKTheme.separator).frame(height: 1)

                    VStack(spacing: 0) {
                        RKSettingRow(label: "版本", value: version)
                        RKSettingRow(label: "平台", value: "macOS 14 或更高版本")
                        RKSettingRow(label: "实例", value: "Android 11 · x86_64")
                        RKSettingRow(label: "显示", value: "Metal · Rekindle Frame Bridge")
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RKTheme.surface, in: RoundedRectangle(cornerRadius: 14))

                RKSettingsSection(title: "引用信息") {
                    aboutText("Rekindle 使用 QEMU 提供虚拟化与设备模拟，客系统基于 Android Open Source Project。客户端使用 Swift、SwiftUI、AppKit、Metal 与 Core Video 构建。")
                    HStack(spacing: 16) {
                        Link("QEMU 项目", destination: URL(string: "https://www.qemu.org")!)
                        Link("Android Open Source Project", destination: URL(string: "https://source.android.com")!)
                    }
                    .font(.system(size: 12))
                    .padding(.vertical, 6)
                    aboutText("QEMU 按 GNU GPLv2 等对应许可证发布；AOSP 各组件遵循其源码附带的 Apache License 2.0 等许可证。第三方组件权利归各自项目与贡献者所有。")
                }

                RKSettingsSection(title: "用户协议") {
                    aboutText("使用本客户端即表示您同意在遵守适用法律法规及第三方应用条款的前提下使用软件。请妥善保管虚拟磁盘、导入文件和个人数据；修改 Root、ADB、机型或磁盘配置前，应确认操作影响并保留必要备份。")
                    aboutText("不得利用本客户端实施侵犯他人权益、绕过安全保护或破坏系统及网络安全的行为。")
                }

                RKSettingsSection(title: "免责声明") {
                    aboutText("本软件按现状提供，不承诺适用于所有硬件、系统版本或第三方应用。因兼容性、配置调整、虚拟磁盘损坏或第三方软件造成的数据丢失与服务中断，请依据适用法律自行评估并承担相应风险。重要数据请另行备份。")
                }

                RKSettingsSection(title: "隐私说明") {
                    aboutText("客户端不设置账号体系，不内置广告或遥测上报。设置、运行日志、自定义背景与虚拟磁盘均保存在本机；默认 ADB 连接仅使用本机回环地址。客户端本身不会主动上传您的文件、背景图或 Android 使用数据。")
                    aboutText("您在实例内使用网络服务或第三方应用时产生的数据处理，由对应服务提供方依据其隐私政策负责。")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 32)
        }
    }

    private func aboutText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(RKTheme.muted)
            .lineSpacing(4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
    }
}

struct RKPerformanceSettings: View {
    @ObservedObject var vm: RKVMController
    @Binding var settings: RKEmulatorSettings

    private var memoryOptions: [Int] {
        var values = [2048, 4096, 6144, 8192, 12288, 16384, 32768, 65536]
        if !values.contains(settings.memoryMB) { values.append(settings.memoryMB) }
        return values.sorted()
    }

    private var frameRateOptions: [Int] {
        var values = [15, 24, 30, 60, 90, 120]
        if !values.contains(settings.frameRate) { values.append(settings.frameRate) }
        return values.sorted()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                RKSettingsHeader(title: "性能", subtitle: "分配虚拟硬件资源并控制画面采集与音频")

                RKSettingsSection(title: "计算资源") {
                    RKSettingControlRow(title: "CPU 核心", detail: "重启后生效 · 宿主机可用 \(ProcessInfo.processInfo.processorCount) 核") {
                        Stepper(value: $settings.cpuCores, in: 1...32) {
                            Text("\(settings.cpuCores) 核")
                                .monospacedDigit()
                        }
                    }
                    RKSettingControlRow(title: "内存", detail: "重启后生效") {
                        Menu {
                            ForEach(memoryOptions, id: \.self) { value in
                                Button(value >= 1024 ? "\(value / 1024) GB" : "\(value) MB") {
                                    settings.memoryMB = value
                                }
                            }
                        } label: {
                            Text(settings.memoryMB >= 1024 ? "\(settings.memoryMB / 1024) GB" : "\(settings.memoryMB) MB")
                        }
                        .frame(width: 110)
                    }
                }

                RKSettingsSection(title: "画面与音频") {
                    RKSettingControlRow(title: "帧率上限", detail: "限制画面刷新频率，保存后立即生效") {
                        Menu {
                            ForEach(frameRateOptions, id: \.self) { value in
                                Button("\(value) FPS") { settings.frameRate = value }
                            }
                        } label: {
                            Text("\(settings.frameRate) FPS")
                        }
                        .frame(width: 110)
                    }
                    RKSettingControlRow(title: "Android 音频", detail: "重启后生效") {
                        Toggle("音频", isOn: $settings.audioEnabled)
                            .labelsHidden()
                    }
                }

                RKSettingsSection(title: "macOS 图形与内存") {
                    if let gpu = MTLCreateSystemDefaultDevice() {
                        RKSettingRow(label: "宿主渲染后端", value: "Metal")
                        RKSettingRow(label: "GPU", value: gpu.name)
                        RKSettingRow(
                            label: "内存架构",
                            value: gpu.hasUnifiedMemory ? "Apple 统一内存" : "系统管理显存"
                        )
                        RKSettingRow(
                            label: "推荐工作集",
                            value: ByteCountFormatter.string(fromByteCount: Int64(gpu.recommendedMaxWorkingSetSize), countStyle: .memory)
                        )
                    } else {
                        RKSettingRow(label: "Metal", value: "当前设备不可用")
                    }
                }

            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }
}

struct RKDisplaySettings: View {
    @Binding var settings: RKEmulatorSettings

    private var resolutionOptions: [(id: String, width: Int, height: Int)] {
        var values = [
            (id: "1024x576", width: 1024, height: 576),
            (id: "1280x720", width: 1280, height: 720),
            (id: "1536x864", width: 1536, height: 864),
            (id: "1920x1080", width: 1920, height: 1080),
            (id: "2560x1440", width: 2560, height: 1440),
        ]
        let current = "\(settings.displayWidth)x\(settings.displayHeight)"
        if !values.contains(where: { $0.id == current }) {
            values.append((id: current, width: settings.displayWidth, height: settings.displayHeight))
        }
        return values
    }

    private var resolution: Binding<String> {
        Binding(
            get: { "\(settings.displayWidth)x\(settings.displayHeight)" },
            set: { value in
                let parts = value.split(separator: "x").compactMap { Int($0) }
                guard parts.count == 2 else { return }
                settings.displayWidth = parts[0]
                settings.displayHeight = parts[1]
            }
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                RKSettingsHeader(title: "显示", subtitle: "设置实例的画面尺寸与显示密度")

                RKSettingsSection(title: "分辨率") {
                    RKSettingControlRow(title: "预设", detail: "常用 16:9 分辨率") {
                        Menu {
                            ForEach(resolutionOptions, id: \.id) { option in
                                Button("\(option.width) × \(option.height)") {
                                    resolution.wrappedValue = option.id
                                }
                            }
                        } label: {
                            Text("\(settings.displayWidth) × \(settings.displayHeight)")
                        }
                        .frame(width: 160)
                    }
                    RKSettingControlRow(title: "自定义尺寸", detail: "640–4096 像素；宽 × 高须为 1024 的倍数") {
                        HStack(spacing: 8) {
                            TextField("宽度", value: $settings.displayWidth, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 76)
                            Text("×")
                                .foregroundStyle(RKTheme.muted)
                            TextField("高度", value: $settings.displayHeight, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 76)
                        }
                    }
                }

                RKSettingsSection(title: "显示密度") {
                    RKSettingControlRow(title: "DPI", detail: "范围 120–640，影响 Android 界面与文字缩放") {
                        Stepper(value: $settings.dpi, in: 120...640, step: 10) {
                            Text("\(settings.dpi) DPI")
                                .monospacedDigit()
                        }
                    }
                }

            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }
}

struct RKDeviceSettings: View {
    @ObservedObject var vm: RKVMController
    @Binding var settings: RKEmulatorSettings

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                RKSettingsHeader(title: "设备", subtitle: "配置设备型号、ADB 连接与 Root 权限")

                RKSettingsSection(title: "机型") {
                    RKSettingControlRow(title: "设备型号", detail: "重启后生效") {
                        Menu {
                            ForEach(RKDeviceProfile.allCases) { profile in
                                Button(profile.title) { settings.deviceProfile = profile }
                            }
                        } label: {
                            Text(settings.deviceProfile.title)
                        }
                        .frame(width: 190)
                    }
                    RKSettingRow(label: "本次启动机型", value: vm.state == .stopped ? "—" : vm.activeSettings.deviceProfile.title)
                }

                RKSettingsSection(title: "ADB 与 Root") {
                    RKSettingControlRow(title: "ADB 端口", detail: "仅监听 127.0.0.1，范围 1024–65535，重启后生效") {
                        TextField("端口", value: $settings.adbPort, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 100)
                    }
                    RKSettingRow(label: "当前 ADB 地址", value: vm.state == .stopped ? "未连接" : vm.adbAddress)
                    RKSettingControlRow(title: "Root 权限", detail: "关闭后使用兼容模式") {
                        Toggle("Root", isOn: $settings.adbdRootEnabled)
                            .labelsHidden()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }
}

struct RKDiskSettings: View {
    @ObservedObject var vm: RKVMController
    @State private var targetGiB = 32
    @State private var showResetConfirmation = false
    @State private var errorMessage: String?
    @State private var operationMessage: String?

    private var android9Selected: Bool { vm.settings.androidVersion == .android9 }
    private var unavailable: Bool {
        vm.state != .stopped || vm.diskOperationInProgress || !android9Selected
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                RKSettingsHeader(title: "磁盘", subtitle: "两个版本的数据完全独立；当前仅提供 Android 9 数据盘操作")

                if !android9Selected {
                    Text("下次启动版本为 Android 11。其五盘 overlay 会独立保留，本页的 Android 9 磁盘操作不可用。")
                        .font(.system(size: 11))
                        .foregroundStyle(RKTheme.muted)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RKTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                }

                RKSettingsSection(title: "Android 9 用户数据盘") {
                    RKSettingRow(label: "虚拟磁盘", value: "data.raw · ext4")
                    RKSettingRow(label: "当前容量", value: "\(vm.dataDiskSizeGiB) GiB")
                    RKSettingControlRow(title: "扩容到", detail: "只扩大 raw 磁盘与 ext4 文件系统，不会清除数据") {
                        HStack(spacing: 8) {
                            TextField("目标容量", value: $targetGiB, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                                .disabled(unavailable)
                            Text("GiB")
                                .foregroundStyle(RKTheme.muted)
                        }
                    }
                }

                HStack {
                    Text("仅支持扩容，目标容量必须大于当前容量")
                        .font(.system(size: 11))
                        .foregroundStyle(RKTheme.muted)
                    Spacer()
                    Button("扩容数据盘", action: expand)
                        .buttonStyle(.borderedProminent)
                        .disabled(unavailable || targetGiB <= vm.dataDiskSizeGiB)
                }

                if vm.diskOperationInProgress {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在执行磁盘操作，请勿关闭应用…")
                            .font(.system(size: 12))
                            .foregroundStyle(RKTheme.muted)
                    }
                } else if let operationMessage {
                    Label(operationMessage, systemImage: "checkmark.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(red: 0.30, green: 0.78, blue: 0.52))
                }

                Rectangle().fill(RKTheme.separator).frame(height: 1)

                VStack(alignment: .leading, spacing: 10) {
                    Text("恢复出厂设置")
                        .font(.system(size: 14, weight: .semibold))
                    Text("重建 Android 9 用户数据盘，永久删除其中的应用、账号和文件。Android 11 数据与设置中心的配置不会改变。")
                        .font(.system(size: 12))
                        .foregroundStyle(RKTheme.muted)
                        .lineSpacing(4)
                    Button("恢复出厂设置…", role: .destructive) {
                        showResetConfirmation = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(unavailable)
                }

            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .onAppear {
            targetGiB = max(32, vm.dataDiskSizeGiB + 4)
        }
        .alert("确认恢复出厂设置？", isPresented: $showResetConfirmation) {
            Button("取消", role: .cancel) {}
            Button("永久删除并重建", role: .destructive, action: reset)
        } message: {
            Text("此操作不可撤销。Android 9 用户数据盘中的所有应用、账号和文件都将被永久删除；Android 11 数据不受影响。")
        }
        .alert("磁盘操作失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "未知错误")
        }
    }

    private func expand() {
        let target = targetGiB
        operationMessage = nil
        Task {
            do {
                try await vm.expandDataDisk(toGiB: target)
                operationMessage = "数据盘已扩容到 \(target) GiB"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func reset() {
        operationMessage = nil
        Task {
            do {
                try await vm.resetDataDisk()
                targetGiB = vm.dataDiskSizeGiB
                operationMessage = "用户数据盘已重建"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct RKSettingsHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 21, weight: .semibold))
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(RKTheme.muted)
        }
    }
}

struct RKSettingsSection<Content: View>: View {
    let title: String
    let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(RKTheme.muted)
            VStack(spacing: 0) { content }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RKTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

struct RKSettingControlRow<Content: View>: View {
    let title: String
    let detail: String?
    let content: Content

    init(title: String, detail: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.detail = detail
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(RKTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            content
                .font(.system(size: 12))
        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(RKTheme.separator).frame(height: 1)
        }
    }
}

struct RKSettingRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 16) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(RKTheme.muted)
            Spacer()
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(RKTheme.separator).frame(height: 1)
        }
    }
}

struct RKAppsSettings: View {
    @ObservedObject var vm: RKVMController
    @Environment(\.rkAccent) private var accent
    @State private var uninstallTarget: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("已安装应用")
                        .font(.system(size: 16, weight: .semibold))
                    Text("APK 拖入 Android 窗口即可安装")
                        .font(.system(size: 11))
                        .foregroundStyle(RKTheme.muted)
                }
                Spacer()
                if vm.apkInstalling { ProgressView().controlSize(.small) }
                Button {
                    vm.refreshApps()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(vm.state != .running || vm.appsLoading)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)

            Rectangle().fill(RKTheme.separator).frame(height: 1)

            if vm.appsLoading {
                Spacer()
                HStack { Spacer(); ProgressView(); Spacer() }
                Spacer()
            } else if vm.installedPackages.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "square.dashed")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(RKTheme.muted)
                    Text(vm.state == .running ? "暂无第三方应用" : "启动 Android 后查看应用")
                        .font(.system(size: 13))
                        .foregroundStyle(RKTheme.muted)
                }
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                List(vm.installedPackages, id: \.self) { package in
                    HStack(spacing: 12) {
                        Image(systemName: "app")
                            .font(.system(size: 19))
                            .foregroundStyle(accent)
                            .frame(width: 26)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(package.split(separator: ".").last.map(String.init) ?? package)
                                .font(.system(size: 13, weight: .medium))
                            Text(package)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(RKTheme.muted)
                        }
                        Spacer()
                        Button("启动") { vm.launchApp(package: package) }
                            .buttonStyle(.bordered)
                        Button("卸载", role: .destructive) { uninstallTarget = package }
                            .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 6)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
        .onAppear {
            if vm.state == .running { vm.refreshApps() }
        }
        .alert("卸载应用？", isPresented: Binding(
            get: { uninstallTarget != nil },
            set: { if !$0 { uninstallTarget = nil } }
        ), presenting: uninstallTarget) { package in
            Button("取消", role: .cancel) { uninstallTarget = nil }
            Button("卸载", role: .destructive) {
                vm.uninstallApp(package: package)
                uninstallTarget = nil
            }
        } message: { package in
            Text("将卸载“\(package)”并删除其应用数据。")
        }
    }
}

struct RKFilesSettings: View {
    @ObservedObject var vm: RKVMController
    @Environment(\.rkAccent) private var accent
    @State private var remotePath = "/sdcard/Download/"
    @State private var selectedDownloadFile: String?
    @State private var dropTargeted = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("导入到 Android")
                        .font(.system(size: 16, weight: .semibold))
                    HStack {
                        Image(systemName: "folder")
                            .foregroundStyle(accent)
                        Text("/sdcard/Download/")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(RKTheme.muted)
                        Spacer()
                        Button("选择文件…", action: importFile)
                            .buttonStyle(.borderedProminent)
                            .disabled(vm.state != .running || vm.adbOperation != nil)
                    }
                    Text("也可以把文件拖放到下方区域")
                        .font(.system(size: 11))
                        .foregroundStyle(RKTheme.muted)

                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.2, dash: [6, 5]))
                        .foregroundStyle(dropTargeted ? accent : Color.primary.opacity(0.20))
                        .background(RoundedRectangle(cornerRadius: 12).fill(dropTargeted ? accent.opacity(0.07) : Color.white.opacity(0.025)))
                        .frame(height: 100)
                        .overlay {
                            Label("拖入文件以导入", systemImage: "arrow.down.doc")
                                .font(.system(size: 12))
                                .foregroundStyle(dropTargeted ? accent : RKTheme.muted)
                        }
                        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                            handleImportDrop(providers)
                        }
                }

                Rectangle().fill(RKTheme.separator).frame(height: 1)

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("导出到 Mac")
                            .font(.system(size: 16, weight: .semibold))
                        Spacer()
                        Button {
                            vm.refreshDownloadFiles()
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("刷新 Download 文件列表")
                        .disabled(vm.state != .running || vm.adbOperation != nil || vm.apkInstalling || vm.downloadFilesLoading)
                    }
                    HStack(spacing: 10) {
                        TextField("Android 文件路径", text: $remotePath)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                        Button("导出…", action: exportFile)
                            .buttonStyle(.bordered)
                            .disabled(vm.state != .running || vm.adbOperation != nil || remotePath.isEmpty)
                    }
                    Text("点选 /sdcard/Download/ 中的文件回填路径，也可以直接输入完整路径。")
                        .font(.system(size: 11))
                        .foregroundStyle(RKTheme.muted)

                    if vm.downloadFilesLoading {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在读取 Download…")
                                .font(.system(size: 12))
                                .foregroundStyle(RKTheme.muted)
                        }
                        .frame(maxWidth: .infinity, minHeight: 96)
                    } else if vm.downloadFiles.isEmpty {
                        Text(vm.state == .running ? "目录为空或尚未刷新，点击“刷新”读取文件" : "启动 Android 后可读取 Download 文件")
                            .font(.system(size: 12))
                            .foregroundStyle(RKTheme.muted)
                            .frame(maxWidth: .infinity, minHeight: 64)
                    } else {
                        List(vm.downloadFiles, id: \.self, selection: $selectedDownloadFile) { fileName in
                            Label(fileName, systemImage: "doc")
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .tag(fileName)
                                .accessibilityLabel("选择文件 \(fileName)")
                        }
                        .listStyle(.inset)
                        .scrollContentBackground(.hidden)
                        .frame(height: 180)
                        .focusable()
                        .accessibilityLabel("Download 文件列表")
                        .accessibilityHint("点选或使用方向键选择文件，回填导出路径")
                    }
                }

                if vm.adbOperation != nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在传输…")
                            .font(.system(size: 12))
                            .foregroundStyle(RKTheme.muted)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .onChange(of: selectedDownloadFile) { _, fileName in
            guard let fileName else { return }
            remotePath = "/sdcard/Download/\(fileName)"
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            vm.importFile(at: url)
        }
    }

    private func exportFile() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = URL(fileURLWithPath: remotePath).lastPathComponent
        if panel.runModal() == .OK, let url = panel.url {
            vm.exportFile(remotePath: remotePath, to: url)
        }
    }

    private func handleImportDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    DispatchQueue.main.async { vm.importFile(at: url) }
                }
            }
            return true
        }
        return false
    }
}

// MARK: - 共用组件

struct RKLogView: View {
    let lines: [String]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.72))
                        .textSelection(.enabled)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.black.opacity(0.30), in: RoundedRectangle(cornerRadius: 10))
    }
}
