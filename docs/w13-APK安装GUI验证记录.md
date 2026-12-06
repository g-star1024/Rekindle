# W13：APK 安装 GUI 验证记录

日期：2026-10-20 ｜ 状态：代码完成 + UI 接线实机验证通过（端到端安装验证待 App 自管 VM 时机）

## 交付物

| 文件 | 改动 |
|---|---|
| `app/Sources/Rekindle/RKVMController.swift` | 新增 `@Published apkInstalling` + `installApk(at:)`（adb install -r 封装） |
| `app/Sources/Rekindle/RekindleApp.swift` | 工具栏「安装 APK」按钮（NSOpenPanel）+ 实例卡片 onDrop 拖拽双路径 |
| `images/w13-ui.png` | UI 接线实机截图（按钮禁用态正确呈现） |

## 设计

- **入口双路径**：工具栏按钮 → NSOpenPanel 选 `.apk`；或直接把 `.apk` 文件拖进实例卡片（onDrop `.fileURL`，拖拽中高亮 accent 边框）。
- **执行**：`installApk(at:)` guard `state == .running && !apkInstalling` → `Task.detached` 跑 `adb -s 127.0.0.1:15555 install -r <path>`（大文件耗时，不阻塞主线程）→ 回 MainActor 解析输出尾行：`Success` → 状态栏 ✓；否则取最后一行作为失败原因。
- **互斥**：`apkInstalling` 期间按钮禁用（图标变 hourglass、文案「安装中…」），拖拽同样拒收。
- **adb 目标**：与 App 内既有 connect/getprop/push 一致写死 `127.0.0.1:15555`（App 自洽；手动 shell 里 `adb connect localhost:15555` 注册的串行号不同，仅影响手动操作，不影响 App）。

## 验证记录

| 项 | 结果 | 证据 |
|---|---|---|
| `swift build` 编译通过 | ✅ | Build complete! (9.23s) |
| 工具栏按钮呈现 + 禁用态（VM 未由 App 管理时 state=.stopped） | ✅ | images/w13-ui.png：启动蓝 / 停止灰 / **安装 APK 灰** |
| W12 回归：envReady=true 直通主界面，向导未误触发 | ✅ | 同截图，主界面正常 |
| 端到端安装（App 自管 VM 下选 APK 装成功） | ⏳ 待验 | 需 App 自管 VM 时机：当前 VM 由 run.sh 跑着大话西游补丁下载任务（重启 guest = 补丁文件可能被删，铁律），App/CLI 互斥下按钮禁用即正确行为 |

## 已知限制

- 安装结果仅体现在状态栏 + 日志，无进度百分比（adb install 本身不吐进度，大 APK 期间按钮 hourglass 兜底）。
- 失败原因取 adb 输出最后一行，个别失败模式（如签名冲突的多行输出）展示可能不完整，日志里有全文。
