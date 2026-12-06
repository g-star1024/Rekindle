---
name: rekindle-vm-forensics
description: Rekindle 安卓模拟器（QEMU HVF Android-x86）崩溃与连接故障取证 playbook。Use when QEMU 消失、guest 卡死、adb offline、游戏下载中断、整机自发重启。Do not use for 普通 Android 应用开发调试。
---

# Rekindle VM 取证 Playbook

QEMU 11.1.0 BOX.app（qemu-intel-mac fork）+ HVF + Android-x86 9 + houdini。证据目录 images/，脚本 scripts/。

## 铁律（违反即任务失败）

- 禁 kext；无证据不交付；下载中绝不 force-stop 游戏；ANR 只 tap Wait（坐标 400 420）
- vmnet 下绝不 `ip addr flush` / `ip link set down`
- adb offline 时绝不高频重连（adb server 会自动 hammer，打挂 guest 通路）
- 补丁文件安全优先于一切实验

## 崩溃三分法（先定位死亡层级）

1. **QEMU 进程消失** → `ls -lt ~/Library/Logs/DiagnosticReports/` + `/Library/Logs/DiagnosticReports/`；有 qemu .diag/.ips = QEMU 崩；无 = 看 uptime 判 Mac 整机重启
2. **Mac 整机重启** → `uptime` 与上次 boot 时间比对；确认是否人为（系统更新/断电）再计入自发崩溃编年史
3. **QEMU 活 guest 死** → `bash scripts/run.sh shot`（screendump）+ serial 日志尾部

## HVF 三重 fault 判定链（整机自发重启主嫌疑）

- guest kmsg 戛然而止 + pstore 空 + QEMU 存活后被复位 = vCPU 三重 fault → QEMU 默认 system_reset
- 崩溃前驱模式：下载速度骤降到 KB/s（截图取证）→ 数秒后死
- serial 日志若见 `unsupported p6 CPU model ... no PMU driver` = guest 摸了 HVF 仿真不全的特性
- 规避三件套（已在 run.sh 默认开启，REKINDLE_CPU 可覆盖）：
  - `-cpu host,pmu=off`（砍 PMU，NetBSD PR 60284 记载可修 qemu+hvf panic）
  - `-no-reboot`（三重 fault 停机不复位 → QMP `info registers`/`info cpus` 捕死亡现场）
  - `-d guest_errors`（guest 异常细节进 m1-qemu.log）
- 若再崩且 -no-reboot 生效：QMP human-monitor-command `info registers` 看 RIP/CR2/RFLAGS 判定 fault 类型；serial 日志尾部找 guest 栈

## adb offline 决策树（实证，勿再绕弯）

症状：`adb connect` 成功但 devices 显示 offline，或 offline/not found 翻转。

1. **先停 hammering**：`adb disconnect <target>; adb kill-server`；静置 60s
2. `nc -zv 127.0.0.1 15555` 通 ≠ guest 通！**libslirp 对 host 立即完成 TCP 握手，connect 成功是假象**
3. 手工 CNXN 探针（scripts/ 下有先例，python socket 发 24B header+"host::\0"）：
   - 响应 CNXN/AUTH = adbd 正常，问题在 host adb（版本/key）→ kill-server 重试
   - TIMEOUT = guest 网络断或 adbd 死 → 走 serial shell 取证（见下）
4. serial shell 查：`ps -A | grep adbd`、`netstat -tlnp | grep 5555`、`ip -o link show`、`ip route`、`ping -c1 -W2 10.0.2.2`
5. **已实锤根因（2026-10-20 boot3/boot4）**：slirp 不回应 guest IPv4 ARP 请求（virtwifi 双接口 wifi_eth/wlan0 拓扑下），网关 ARP 解析失败 → 全 v4 断 → adbd CNXN 永远收不到。修复（serial shell，安全）：
   ```
   ip neigh replace 10.0.2.2 lladdr 52:55:0a:00:02:02 dev wifi_eth nud permanent
   ```
   ping 通即恢复，adb 立即可连。每次 boot 后需重做（未持久化；根治待 ramdisk/init 脚本层）。
6. guest 接口名是 wifi_eth/wlan0（virtwifi，同 MAC 52:54:00:12:34:56），不是 eth0；wlan0 DORMANT 时若路由选了它会黑洞，冗余路由 `ip route del 10.0.2.0/24 dev wlan0`

## serial console 双向通道（adb 全死时的兜底）

- run.sh 默认 `-serial unix:images/m1-serial.sock,server=on,wait=off` + cmdline `console=ttyS0`（去 quiet）
- 必须先起桥（QEMU unix serial 只接受单客户端）：`nohup python3 scripts/serial-bridge.py >/dev/null 2>&1 &`（flock 防重，QEMU 重启自动重连）
- 发命令：`echo 'cmd' > images/m1-serial.in`；读输出：`tail images/m1-serial.log`（root shell，提示符 `console:/ #`）
- 能力：网络手术、adbd 重启、logcat、甚至 `monkey -p <pkg> 1` 拉游戏——不依赖 adb
- 大文件回传：guest `base64 /sdcard/x.png` 输出进 serial 日志，host 抠出解码
- file 后端（-serial file:）只出不进，纯 panic 捕获；交互必须用桥

## 下载守护模板（实证节奏）

/scripts 外置 /tmp/m1-guard.sh：25s×45 轮循环：pidof 空即 abort；记 rx 字节（/proc/net/dev）；dumpsys mCurrentFocus 含 "Not Responding" → `input tap 400 420`；每 3 轮 exec-out screencap 存证。nohup 后台跑，日志 images/m1-guard.log。

## 应用崩溃（houdini/NeoX）判定

- tombstone：`/data/tombstones/`（adb root 或 serial shell 读）；SIGILL/代码缓存区 SIGSEGV → houdini 翻译/HVF CPUID 路径；SIGABRT → NeoX 断言
- tombstone 空 + logcat 有 crashhunter 关键字 = 网易 CrashHunter SDK 检测 hang 自杀（假性崩溃）
- 32 位 houdini 帧无符号：崩溃前定期快照 `/proc/<pid>/maps` 判定帧落 ARM 库还是翻译缓存

## 网络模式速查

| 模式 | 设备序列号 | 速度 | 崩溃相关性 | 限制 |
|------|-----------|------|-----------|------|
| slirp (REKINDLE_NET=user) | 127.0.0.1:15555 | ~1.4MB/s | 历史唯一干净全程 | v4 ARP 需静态绑定（见上） |
| vmnet-shared | 192.168.64.2:5555 | 7-134MB/s | 4/4 自发重启在此模式 | 需 root/entitlement；sudo 非交互不可用 |

- slirp DNS `net.dns1=fec0::3` 是内建转发器，天然可用，无需修复、无需 adb root
- 速率假说（H2）：vmnet 高速爆发与崩溃相关；slirp 限速天然符合规避

## 视频死锁取证（SwiftShader 环形死锁指纹，p1-video 定案）

- **播放成功指纹**（logcat）：ijk `Info (2000,0)` + NeoX 创建 `YUVToRGB_OES.nfx`；秒退指纹 = ijk 读线程自重试 ×3（~2.2s 间隔）后 Error(-1414092869)
- **环形死锁四环链**（ANR trace 判定，traces.txt）：
  1. 主线程 Blocked 于 `CCPlayer.onRequestUpdateTexture` 等 CCPlayer 锁
  2. 持锁线程：`updateTexImage → GLConsumer::syncForReleaseLocked → eglCreateSyncKHR →` 等 SwiftShader 全局 recursive_mutex（libEGL_swiftshader.so 内 futex）
  3. Swap 线程：`eglSwapBuffers → FrameBufferAndroid::lock → dequeueBuffer → waitForFreeSlotThenRelock →` 等 BufferQueue 空槽
  4. 空槽释放需经第 2 环 → 环形。真机 GPU fence 不抢全局锁故无恙；**guest 内无修复面（无 SwiftShader 构建链），降码率只改时序不改结构**
- **ANR 取证法**：ANR 弹窗截图 + `su 0 cat /data/anr/traces.txt`（主线程搜 Blocked，沿 held by tid 追 native stack 到 futex）；弹窗 tap Wait 无效≠点击丢失，是主线程仍卡死 ANR 反复触发
- **终态**：Patch 区视频三件套用 256B/212195B 占位件（login.mp4/video_xxt.mp4/xxt_main_bg.mp4），路径 `/data/media/0/Android/data/<pkg>/files/NeoX/Documents/Patch/patch/discrete/sound/`

## 快照与文件操作铁律（p1-audio/video 血泪）

- **savevm 连盘拍摄**：内部快照连 data.qcow2 一起拍 → loadvm 会把磁盘回滚到拍摄时点，Patch 区实验全部失效需重做
- **loadvm×audio 铁律**：换音频标配（如 nodev↔coreaudio）必须重拍快照，否则 resume 后音频状态错配
- **adb exec-out "su 0 cat" 拉二进制 = CRLF 污染**（size 膨胀 ~0.4%，mp4 moov 损坏）→ 必须 `su 0 cp → /data/local/tmp → chmod 644 → adb pull`
- **strace 方法论**：houdini ARM 进程发真 x86 syscall；attach 必须 `su 0`；启动期 strace 拖慢 4 倍+ → 晚挂 35s，全量窗口 ≥70s

## 风控取证法（p2 定案）

- 网易 crashhunter 指纹全景：`su 0 cat /data/data/<pkg>/files/uniTrace/crashhunter/crashhunter.di`（JSON：is_emulator/model/mfr/is_rooted/gl_renderer/local_ip/imei/电池）
- crashhunter = 崩溃监控 SDK 非风控执行体；风控模块痕迹看 `files/unisdkntdetectcache`（0 字节 = 未激活）
- 本栈暴露面 100%（QEMU/SwiftShader/10.0.2.15/root）但 dhxy 实测放行；**风险在行为层（多开/脚本/批量）不在设备层**

## QMP 无头输入（坐标实证工具）

- `python3 scripts/w10-qmp-test.py tap X Y`（X/Y = 0..32767 绝对量程，socket images/m1-qmp.sock）
- 百分比→量程换算：`v = pct * 32767 / 100`；与 guest 分辨率解耦，构造上即 1:1
