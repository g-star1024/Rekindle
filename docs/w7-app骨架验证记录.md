# Rekindle · W7 App 骨架验证记录

> M2 阶段 1（W7）产出验证文档。铁律 9：每步可验证，无证据不交付。
> 状态：✅ 验收通过（2026-10-19 09:37，两轮完整启停循环）

## 1. 交付物

- `app/`：SPM executable 工程（swift-tools-version 5.9，macOS 14+，Intel x86_64）
  - `RKPaths.swift`：与 scripts/run.sh 同款三级路径探测（env → 仓库 tools → 系统）；BOX.app QEMU 自动附 `-L`
  - `RKVMController.swift`：VM 生命周期状态机 `stopped → booting → running`（+`stopping` 过渡态）；QEMU 子进程管理、pidfile 互斥（与 CLI 共用 `images/m1-qemu.pid`）、3s SIGTERM→SIGKILL 兜底、adb 轮询 `sys.boot_completed` 判就绪
  - `RekindleApp.swift`：SwiftUI 主窗口（状态点 + 启停按钮 + 冷启动计时 + 日志区）
- 构建：`cd app && swift build`；运行：`.build/debug/Rekindle`

## 2. 验收证据（App 日志区原文，用户截图 `w7-app-window.png`）

```
[01:19:15Z] start qemu pid=47470
[01:19:36Z] boot_completed=1 in 20s     ← 状态机转"运行中"（绿点）
[01:20:08Z] stop: SIGTERM 47470
[01:20:09Z] qemu exited 0               ← 回"已停止"，pidfile/sock 自动清理
[01:29:16Z] start qemu pid=50637        ← 第二轮循环复验
[01:29:36Z] boot_completed=1 in 20s
[01:37:16Z] stop: SIGTERM 50637
[01:37:16Z] qemu exited 0
```

- 冷启动 20s（App 启动路径与 CLI run.sh 一致）；两轮均 `exit 0` 干净退出
- 互斥验证：CLI VM 存活时 App 启动按钮拒绝并提示（pidfile 检测）

## 3. 已固化坑（W7）

1. **App 内 adb 轮询必须先 `adb connect 127.0.0.1:15555`**：TCP adb 每次 VM 启动后需重连（幂等），漏 connect 则 `getprop` 恒报 device not found、状态卡"启动中"。首版即踩中，已修。
2. **osascript 无辅助访问权限时无法脚本化点击 SwiftUI 按钮**：验收采用用户手点 + shell 侧监控交叉取证。
3. **pgrep 误报**：`-f "qemu-system.*rekindle"` 会匹配到含同字符串的 shell 命令行，监控脚本需锚定 `qemu-system-x86_64` 全名。

## 4. W8+ 输入

- **产品 UI 方向（用户指定）**：参考网易 MuMu / 蓝叠 Air——实例卡片列表 + 顶部工具栏 + 游戏化首页；本窗口为开发控制台临时 UI，W8 渲染对接时同步启动界面重设计。
- 渲染对接（W8-W9）：当前 `-display none`，需接 QEMU monitor `screendump`/共享内存帧缓冲 → IOSurface → Metal；预留 `RKVMController` 显示模式参数。
- 工程化：W14 打包前补 Info.plist/图标/entitlements 构建脚本；`repoRoot` 开发期硬编码回退需替换为 bundle 相对解析。
