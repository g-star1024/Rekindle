# W14：打包独立 .app 验证记录

日期：2026-10-20 ｜ 状态：代码完成 + 三项实机验证通过

## 交付物

| 文件 | 改动 |
|---|---|
| `scripts/make-app.sh` | 打包脚本：release 构建 → bundle 组装 → Info.plist → ad-hoc 签名，产物 `dist/Rekindle.app`（50M） |
| `app/Sources/Rekindle/RKPaths.swift` | repoRoot 去硬编码（两级探测）+ `syncBundledRuntimeIfNeeded()` 首启同步 |
| `app/Sources/Rekindle/RekindleApp.swift` | RKAppDelegate（reopen 窗口根治）+ onAppear 零宽检查 + init 首启同步接线 |
| `assets/icon_1024.png` / `assets/AppIcon.icns` | 程序化绘制品牌图标（海军蓝渐变圆角方底 + 橙色火焰） |
| `images/w14-app.png` / `images/w14-dock.png` | 实机截图：.app 主界面 / Dock 火焰图标 |

## 设计

### 打包（make-app.sh）
`swift build -c release` → 组装 bundle：`Contents/MacOS/Rekindle` + `Resources/AppIcon.icns` + `Resources/runtime/{scripts,tools,agent/rekindle-agent,images/staging/{kernel,initrd.img}}` → Info.plist（CFBundleName 拾光 Rekindle、bundle id `cc.rekindle.app`、0.14.0 build 14、LSMinimumSystemVersion 14.0）→ `codesign --force --deep --sign -` ad-hoc 签名。

### repoRoot 两级探测（去硬编码私路径）
1. env `REKINDLE_REPO_ROOT`（开发/调试指定）
2. `~/Library/Application Support/Rekindle`（首启由 sync 从 .app 同步；开发机软链到仓库，保持与 CLI 互斥同一 realpath）

**不直接以 bundle 内 runtime 为根**——磁盘镜像/sock/pidfile 需可写且不能捆进 bundle。首启 `syncBundledRuntimeIfNeeded()` 仅在「root 落在 Application Support 且缺工具链」时从 bundle 同步 scripts/tools/agent/内核镜像（磁盘镜像由 W12 向导一键初始化生成）。

### 窗口管理根治（w10/w13 两踩：最小化丢窗口 / 状态恢复零宽窗）
- `NSApplicationDelegateAdaptor` + `applicationShouldHandleReopen`：遍历窗口 deminiaturize → 零宽复原 880x720 → makeKeyAndOrderFront。
- onAppear 同样加零宽检查兜底。

### 图标程序化绘制
text_to_image API 两次返回「生成中」占位图 → 弃用，改 Swift/AppKit 本地绘制（#1B2A4A→#0B1226 渐变圆角方底 + #FF9835 flame.fill + 投影），与工具栏品牌一致 → iconset → iconutil 出 .icns。

## 验证记录

| 项 | 结果 | 证据 |
|---|---|---|
| make-app.sh 打包 + ad-hoc 签名 | ✅ | dist/Rekindle.app 50M，codesign 通过 |
| open 启动主界面 | ✅ | images/w14-app.png：主界面正常；envReady=true 经 Application Support 软链直通，W12 向导未误触发 |
| 互斥状态正确（VM 由 CLI 跑着） | ✅ | 同截图：启动蓝 / 停止灰 / 安装 APK 灰 |
| Dock 图标 | ✅ | images/w14-dock.png：火焰图标在 Dock 可见（autohide 唤起后截） |
| 窗口管理：最小化 → reopen 恢复 | ✅ | `tell application "Rekindle" to reopen` → 窗口复原 900x588@(446,279) onscreen（CGWindowList 实证） |
| repoRoot 去硬编码 | ✅ | 两级探测软链路径实机直通；sync 全新机路径静态正确，本机 guard no-op 符合预期 |

## 已知限制

- ad-hoc 签名无开发者证书：Gatekeeper 首次打开需右键「打开」，预期行为。
- 全新机首启 sync 路径未实机演练（本机 Application Support 已软链仓库，guard 不满足 → no-op）；逻辑静态审阅正确，留待真全新环境验证。
- .app 与 CLI 互斥照旧（同一 realpath 下 sock/pidfile 互斥），不属回归。
</content>
