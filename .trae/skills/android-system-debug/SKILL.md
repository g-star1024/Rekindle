---
name: android-system-debug
description: Android 系统级排障专家（zygote/ART 堆、netd 网络栈、ConnectivityService 验证、logcat/tombstone 取证、ANR 处置）。Use when guest 内系统服务崩溃循环、zygote SIGABRT、网络验证失败、应用 ANR/自杀、堆 GC 死亡螺旋。配合 rekindle-vm-forensics（VM/QEMU 层）与 spock-adb（设备自动化层）使用。Do not use for 普通应用功能开发。
---

# Android 系统级排障专家

面向 Android-x86 9 (Pie) guest，但方法论通用。证据优先：任何定性必须有 logcat/tombstone/getprop 实锤。

## 血泪铁律（本项目实测，违反即返工）

1. **绝不 `stop;start` 重启 Android 运行时** —— 会打断 netd：接口有 IP 但 `ip route` 主表全空，同子网 ping 网关都 "Network is unreachable"，adb hostfwd 随之失效。要重读 build.prop 就整机 reboot，不要 stop/start。
2. **ART 堆参数别乱拔高**：`dalvik.vm.heapsize=1024m` 会让 zygote/zygote64 冷启动 SIGABRT（`heap.cc:441] Check failed: region_space_mem_map != nullptr No region space mem map`），表现为 netd 陪葬式崩溃循环、boot_completed 永远为空。安全实证值：`heapgrowthlimit=512m` + `heapsize=512m`。
3. **netd 初始化完成前绝不发 `disable_ipv6=1`**（预防性时序铁律；boot13 实际根因是 zygote，但时序仍须守）。
4. **改 guest 配置只走持久化**（/system/build.prop 为 ext4 rw，改后 sync），不要依赖运行时 setprop + 重启运行时（见铁律 1）。

## 服务崩溃循环归因：谁是因谁是果

看到 `init.svc.netd=restarting` 别急着查 netd —— 按此顺序归因：

1. `logcat -d -b crash | tail -30` 看 F DEBUG 段：zygote/zygote64 是否在 SIGABRT
2. zygote 崩 → init 每次重启 zygote 会 onrestart 连带 netd（`service 'netd' died` 是陪葬，非 netd 自身故障）
3. zygote Abort message 直接给根因（堆配置、lib 缺失、bridge 配置）
4. zygote 没崩才查 netd 自身：`logcat -d | grep -iE "netd|fatal"` + `dmesg | tail`

实证案例（boot13）：netd restarting 表象 → crash buffer 实锤 zygote64 `No region space mem map` → 回退 heapsize 1024m→512m 即愈。

## ART 堆排障

- 死亡螺旋签名：logcat 反复 `GC Alloc` / 堆占用贴顶（如 191MB/192MB、0% free）→ 应用 `System.exit` 或 OOM。对照 `getprop dalvik.vm.heapgrowthlimit` 精确吻合即实锤堆耗尽。
- `heapgrowthlimit` = 普通应用上限；`heapsize` = largeHeap 上限。改 growthlimit 即可救不声明 largeHeap 的应用；heapsize 别超 512m（32 位地址空间 + region space 需要大块连续映射，过大直接 zygote 起不来）。
- 改完必须**整机 reboot 验证** `getprop` 生效；zygote 只在启动时读一次。
- 游戏进程实时堆：`dumpsys meminfo <pkg>` 或 `logcat | grep -E "dalvikvm.*GC_"`。

## 网络栈分层诊断（L2→验证）

按层自底向上，每层有判据：

| 层 | 检查 | 通过判据 |
|----|------|---------|
| L2 | `ip neigh show` | 网关 ARP PERMANENT 或 REACHABLE |
| L3 | `ip addr` / `ip route` | 有 inet + default via 10.0.2.2；`ping -c1 -W2 10.0.2.2` 通 |
| DNS | `getprop net.dns1` | slirp 内建 fec0::3 或 10.0.2.3 均可 |
| v6 出站 | `ping6` 公网 | **slirp 不能路由 IPv6 出站**，必须禁 |
| 系统验证 | logcat `NetworkMonitor` | PROBE_HTTPS 200，不出现 `validation failed` |

- **DNS 红鲱鱼排除法**：游戏域名 `ping unknown host` 先别怪 DNS —— 用 host 机 `dig @223.5.5.5 <域名>` 对照，全公网 NXDOMAIN 说明域名本就不在公网 DNS（游戏走 HTTPDNS/直连 CDN IP），DNS 故障假说排除。
- **IPv6 验证陷阱（本项目实锤）**：guest 有 slirp ULA 地址、DNS 中继正常返回 AAAA，但出站 v6 全黑 → NetworkMonitor 探测 2001::1:443 10s 超时 → `validation failed` → 依赖网络验证的应用版本校验超时 exit(1)。修复：`echo 1 > /proc/sys/net/ipv6/conf/all/disable_ipv6`（+default）**且** `setprop net.dns1 10.0.2.3; setprop net.dns2 223.5.5.5` 换 IPv4 DNS。
- slirp 静态 ARP 双绑每次 boot 后重做：
  ```
  ip neigh replace 10.0.2.2 lladdr 52:55:0a:00:02:02 dev wifi_eth nud permanent
  ip neigh replace 10.0.2.3 lladdr 52:55:0a:00:02:03 dev wifi_eth nud permanent
  ```

## logcat 取证技巧

- 关键窗口易滚没：立刻 `logcat -d` 全量导出到文件再分析，别依赖 `-t` 时间过滤回头找。
- 分层 buffer：`-b crash`（崩溃栈）、`-b system`（服务）、`-b main`（应用）。
- 应用自杀定性链：进程消失 + tombstone 空 + logcat 有 `System.exit`/crashhunter = 主动退出（找触发因：网络验证失败/堆耗尽），非 native crash。

## ANR 处置

- 检测：`dumpsys window | grep mCurrentFocus` 含 "Not Responding"
- 处置：**只点 Wait**：`input tap 400 420`。绝不 force-stop（下载中 force-stop 会毁进度+触发后续崩溃链）。

## 持久化改动清单（本项目已落地）

- `/system/build.prop`（ext4 rw，loop0）：`heapgrowthlimit=512m`、`heapsize=512m`，sync 后冷启动验证 getprop。
