# Rekindle · W6 MVP 联调验证记录

> M1 收尾验收文档。铁律 9：每步可验证，无证据不交付。
> 状态：✅ M1 DoD 验收通过（2026-10-19 08:50，cocoa/无头双形态）
> 前置：W4 图形闸口已闭环（docs/w4 §5.2），GLES"硬件加速"按闸口决定重定义为 SwiftShader 软件渲染，硬件化押注 M2 RKDisplayView。

## 1. M1 DoD 对照（周期规划 §里程碑）

| DoD 项 | 结果 | 证据 |
|---|---|---|
| 启动 | ✅ 冷启动 **21s**（QEMU 起 → `sys.boot_completed=1`，HVF 无头）；adb 免手动补丁直连就绪 | 本文 §3 复现命令 |
| GLES 渲染栈 | ✅（闸口重定义）`ro.opengles.version=196608`（ES 3.0）；`dumpsys SurfaceFlinger`：`GLES: Google Inc., Google SwiftShader, OpenGL ES 3.0 SwiftShader 4.1.0.7`；Compose 现代应用完整渲染实证 | `m1-screen-20261019-084008.png` |
| adb install 装应用 | ✅ FlorisBoard 0.5.2 stable（minSdk=26 ≤ API 28，纯 Kotlin 无原生码）安装 `Success`，LAUNCHER 启动出引导页 | 同上截图 + §2 供应链记录 |
| 音频输出 | ✅ coreaudio 链路：AudioFlinger active track + QEMU 日志零报错；**用户耳测确认听到**（2026-10-19 09:05，8 连发触摸音） | 命令输出（§3） |
| 持久化 | ✅ 跨重启探针：FlorisBoard 仍安装、`sound_effects_enabled=1`（重启前写入）仍在 | `pm list packages` / `settings get` |

## 2. 测试应用供应链记录（铁律：官方渠道 + 公开校验值）

- 来源：GitHub 官方 Release `florisboard/florisboard` v0.5.2（同 Release 附官方 `.apk.sha256` 文件）
- SHA256：`139624e579018e7fb28fc946cd7740096d964d4b97d88f65ffd37e1b23d20de0` — 下载后 `shasum -a 256 -c` 校验 **OK**
- 选型说明：候选 F-Droid（网络不可达）、NewPipe/Fossify（无公开校验文件）；FlorisBoard 为唯一"官方渠道+公开 SHA256"齐备项。APK 为一次性测试夹具，不入库。

## 3. 复现命令

```sh
scripts/run.sh boot                      # 无头启动（gui 形态见 W4 §2）
scripts/run.sh adb                       # 免手动网络补丁直连
adb install -r -g <apk>                  # 装应用
adb shell monkey -p dev.patrickgold.florisboard -c android.intent.category.LAUNCHER 1
adb shell "settings put system sound_effects_enabled 1; input keyevent 82"
adb shell dumpsys media.audio_flinger | grep -E "Standby|active"   # 音频取证
```

## 4. 已固化坑（W6）

1. **触摸音效取证窗口短**：SoundPool 轨道 ~3s 进 standby，`input keyevent` 后须 1s 内 dumpsys。
2. **验证截图遇黑屏先 `wake`**：空闲熄屏坑同 W4 §3.1，非回归。
3. **Android 9 耳测发声手段**：无 `cmd media_session volume` / `cmd notification post`（均 10+ 才有）；用 `media volume --stream 1 --set 7` 拉满 SYSTEM 音量 + `input keyevent 82` 连发触摸音。

## 5. M1 结论与 M2 输入

- M1 命令行全流程闭环：启动(21s) → GLES 3.0(SwiftShader) → adb install → 音频 → 持久化。
- 遗留进 M2：① 显示性能（RKDisplayView framebuffer 纹理路线，技术文档 §2.3）；② 客系统熄屏策略产品化（W4 §7）。
- **M1 全部 DoD 项通过，里程碑闭环。**
