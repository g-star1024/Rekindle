# 拾光 Rekindle · 文档索引

> 验证环境：Intel MacBookPro16,1 / macOS 14.8.1 / QEMU 11.1.0 + HVF / Android-x86 9 / houdini9_y / SwiftShader
> 取证 playbook：`.trae/skills/rekindle-vm-forensics/SKILL.md`（铁律与判定链总入口）

## 里程碑主线（按时间）

| 文档 | 内容 | 状态 |
|---|---|---|
| [m0-预研验证记录.md](m0-预研验证记录.md) | 技术选型预研 | 历史 |
| [w3-三盘持久化开机验证记录.md](w3-三盘持久化开机验证记录.md) | system/vendor/data 三盘启动 | 历史 |
| [w4-显示上屏验证记录.md](w4-显示上屏验证记录.md) | virtio-vga 上屏 | 历史 |
| [w6-mvp联调验证记录.md](w6-mvp联调验证记录.md) | MVP 端到端 | 历史 |
| [w7-app骨架验证记录.md](w7-app骨架验证记录.md) | BOX.app 骨架 | 历史 |
| [w8-渲染对接验证记录.md](w8-渲染对接验证记录.md) | 帧源渲染对接 | 历史 |
| [w10-输入注入验证记录.md](w10-输入注入验证记录.md) | QMP virtio-tablet 键鼠注入 | 历史 |
| [w11-帧源根治卡顿验证记录.md](w11-帧源根治卡顿验证记录.md) | 卡顿根治 | 历史 |
| [w12-首启向导验证记录.md](w12-首启向导验证记录.md) | 首启向导 | 历史 |
| [w13-APK安装GUI验证记录.md](w13-APK安装GUI验证记录.md) | APK 安装 GUI | 历史 |
| [w14-打包app验证记录.md](w14-打包app验证记录.md) | 打包分发 | 历史 |

## M2 会战（当前主线）

| 文档 | 内容 | 状态 |
|---|---|---|
| [m2-apk与houdini探路验证记录.md](m2-apk与houdini探路验证记录.md) | APK 安装 + houdini 翻译层探路 | 收官 |
| [m2-crash-analysis-subagent.md](m2-crash-analysis-subagent.md) | 崩溃分析 | 收官 |
| [m2-下载链路根因验证记录.md](m2-下载链路根因验证记录.md) | **主验证记录（续一~十一）**：下载链路根因 / adb offline / 音频 nodev / 视频三线会战 / 风控评估 | **现役** |
| [m2-交付总结与后续开发优化计划.md](m2-交付总结与后续开发优化计划.md) | M2 交付总结 + P0~P3 四层计划（执行总纲） | **现役** |
| [p2-多游戏兼容矩阵.md](p2-多游戏兼容矩阵.md) | 多游戏兼容矩阵 + 新游戏入库 checklist | **现役·持续追加** |

## 脚本速查（scripts/）

| 脚本 | 用途 |
|---|---|
| `up.sh` | 启动链全自动：冷链 boot→主界面 / resume 快照直达（SNAP=game-main-v4） |
| `smoke.sh` | **P3 冒烟**：六项断言（adb/进程/gate/分辨率/ANR/tombstone）+ 截图，`--tap` 追加 QMP 输入实证 |
| `run.sh` | QEMU 生命周期（boot/stop/shot=screendump），nodev 音频标配 |
| `serial-bridge.py` | serial unix socket ↔ FIFO 桥（adb 全死时兜底通道） |
| `w10-qmp-test.py` | 无头 QMP 输入：`tap X Y`（0..32767 绝对量程） |
| `bootstrap.sh` / `make-disks.sh` / `make-app.sh` | 初次装机 / 三盘制作 / 打包 |

## 多开评估（P3 结论）

- **资源面**：单实例 SMP6/4G；host i9-9980HK 8C16T/32G → 理论双开可行（SwiftShader CPU 渲染下每实例 CPU 占用高，双实例游戏时 host 余量紧张）。
- **技术面**：每实例需独立 qcow2（可用 backing file 差分省盘）、端口偏移（adb hostfwd 15556+）、独立 socket 组与 MAC——改造集中在 run.sh 参数化，工作量 ~1 天。
- **风控红线**：同游戏同 IP 多实例是网易 ntdetect 激活条件（见续十一红线清单）→ **同游戏多开不建议**；合理用途是「不同游戏各一实例」并行，走 p2-多游戏兼容矩阵入库规程。
