import Foundation
import SwiftUI

/// W12 首启向导：环境就绪检测 + 一键初始化（make-disks.sh）
/// 设计：全部检查通过 → ContentView 自动放行主界面；缺失 → 本视图列出检查项，
/// 磁盘/内核镜像类缺失可一键初始化，工具链缺失给出手动修复提示。

// MARK: - 检测模型

struct RKSetupItem: Identifiable {
    let id = UUID()
    let name: String
    let ok: Bool
    /// 缺失时的修复提示（ok=true 时为空）
    let hint: String
    /// 是否可被「一键初始化」修复（磁盘/内核镜像类）
    let setupFixable: Bool
}

struct RKSetupReport {
    let items: [RKSetupItem]
    /// 一键初始化前置齐备（ISO + 构建工具 + python3）
    let canSetup: Bool
    /// canSetup=false 时的原因说明
    let setupHint: String
    /// 是否有初始化可修复的缺失项（决定是否显示初始化按钮）
    let needsSetup: Bool
    var envReady: Bool { items.allSatisfy { $0.ok } }
}

enum RKSetupCheck {
    static func run() -> RKSetupReport {
        let fm = FileManager.default
        // GUI 会话 PATH 常缺 /usr/local/bin（Intel brew）与 /opt/homebrew/bin
        func executable(_ path: String) -> Bool {
            if path.hasPrefix("/") { return fm.isExecutableFile(atPath: path) }
            // 坑：[Substring]+[String] 会退化成 [Any]，Any 插值打 Substring 变字符数组调试串 → 必须显式 map(String.init)
            let envPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            for dir in envPath.split(separator: ":").map(String.init) + ["/usr/local/bin", "/usr/local/sbin", "/opt/homebrew/bin", "/opt/homebrew/sbin"] {
                if fm.isExecutableFile(atPath: "\(dir)/\(path)") { return true }
            }
            return false
        }

        // HVF：sysctlbyname 直读，免起进程
        var hvfVal: Int32 = 0
        var hvfSize = MemoryLayout<Int32>.size
        let hvf = sysctlbyname("kern.hv_support", &hvfVal, &hvfSize, nil, 0) == 0 && hvfVal == 1

        let qemuOK = executable(RKPaths.qemuBin)
        let adbOK = executable(RKPaths.adbBin)
        let kernelOK = fm.fileExists(atPath: RKPaths.kernel) && fm.fileExists(atPath: RKPaths.initrd)
        let baseDisksOK = ["boot.raw", "system.qcow2"].allSatisfy {
            fm.fileExists(atPath: RKPaths.disk($0))
        }
        let dataDiskOK = fm.fileExists(atPath: RKPaths.disk("data.qcow2"))
            || fm.fileExists(atPath: RKPaths.disk("data.raw"))
        let disksOK = baseDisksOK && dataDiskOK

        let items = [
            RKSetupItem(name: "HVF 硬件虚拟化", ok: hvf,
                        hint: "需支持 VT-x 的 Intel Mac", setupFixable: false),
            RKSetupItem(name: "QEMU 引擎", ok: qemuOK,
                        hint: "安装 BOX.app 或用 QEMU_BIN 环境变量指定", setupFixable: false),
            RKSetupItem(name: "adb 工具", ok: adbOK,
                        hint: "brew install android-platform-tools", setupFixable: false),
            RKSetupItem(name: "客系统内核镜像 (kernel/initrd)", ok: kernelOK,
                        hint: "一键初始化从 ISO 提取", setupFixable: true),
            RKSetupItem(name: "虚拟磁盘 (boot/system/data)", ok: disksOK,
                        hint: "一键初始化生成三盘", setupFixable: true),
        ]

        // 一键初始化前置：ISO + make-disks.sh 依赖（bsdtar/unsquashfs/mke2fs/python3）
        let iso = RKPaths.repoRoot.appendingPathComponent("images/android-x86_64-9.0-r2.iso").path
        var missing: [String] = []
        if !fm.fileExists(atPath: iso) { missing.append("Android ISO") }
        for tool in ["bsdtar", "unsquashfs", "mke2fs", "python3"] where !executable(tool) {
            missing.append(tool)
        }
        let canSetup = missing.isEmpty
        let setupHint = canSetup ? "" :
            "一键初始化前置缺失：\(missing.joined(separator: "、"))（brew install squashfs e2fsprogs）"

        let needsSetup = items.contains { !$0.ok && $0.setupFixable }
        return RKSetupReport(items: items, canSetup: canSetup, setupHint: setupHint, needsSetup: needsSetup)
    }
}

// MARK: - 向导视图

struct RKSetupWizardView: View {
    @ObservedObject var vm: RKVMController

    var body: some View {
        ZStack {
            RKTheme.background.ignoresSafeArea()
            RadialGradient(
                colors: [RKTheme.accent.opacity(0.10), .clear],
                center: .top,
                startRadius: 10,
                endRadius: 430
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    HStack(spacing: 12) {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .frame(width: 42, height: 42)
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                        Text("拾光 Rekindle")
                            .font(.system(size: 22, weight: .semibold, design: .rounded))
                        Spacer()
                        Button("重新检测", action: vm.recheckSetup)
                            .buttonStyle(.bordered)
                            .disabled(vm.setupRunning)
                    }

                    VStack(alignment: .leading, spacing: 7) {
                        Text("准备 Android 实例")
                            .font(.system(size: 28, weight: .semibold))
                        Text("环境就绪后，拾光会自动启动 Android 并进入定制主屏。")
                            .font(.system(size: 12))
                            .foregroundStyle(RKTheme.muted)
                    }

                    VStack(spacing: 0) {
                        ForEach(Array(vm.setupItems.enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 {
                                Rectangle()
                                    .fill(RKTheme.separator)
                                    .frame(height: 1)
                                    .padding(.leading, 35)
                            }
                            HStack(spacing: 13) {
                                Image(systemName: item.ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                    .foregroundStyle(item.ok ? Color(red: 0.30, green: 0.78, blue: 0.52) : RKTheme.accent)
                                    .font(.system(size: 19))
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.name)
                                        .font(.system(size: 13, weight: .medium))
                                    if !item.ok {
                                        Text(item.hint)
                                            .font(.system(size: 11))
                                            .foregroundStyle(RKTheme.muted)
                                    }
                                }
                                Spacer()
                                Text(item.ok ? "就绪" : "待处理")
                                    .font(.system(size: 10))
                                    .foregroundStyle(RKTheme.muted)
                            }
                            .padding(.vertical, 13)
                        }
                    }

                    if vm.setupItems.contains(where: { !$0.ok && $0.setupFixable }) {
                        Button(action: vm.runSetup) {
                            Label(vm.setupRunning ? "正在初始化…" : "初始化磁盘镜像",
                                  systemImage: vm.setupRunning ? "hourglass" : "wand.and.stars")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!vm.canSetup || vm.setupRunning)
                    }
                    if !vm.canSetup && !vm.setupHint.isEmpty {
                        Text(vm.setupHint)
                            .font(.system(size: 11))
                            .foregroundStyle(RKTheme.accent)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if vm.setupRunning || !vm.logLines.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("初始化输出")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(RKTheme.muted)
                            RKLogView(lines: vm.logLines)
                                .frame(height: 150)
                        }
                    }
                }
                .padding(38)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
        }
    }
}
