# Rekindle · M2 guest 崩溃独立根因分析（subagent 报告）

> 纯研究产出，不改动任何代码/配置。分析日期：2026-10-20。
> 分析对象：2026-10-20 一天内 4 次整机重启（17:42 / 18:00 / 18:18 / 18:39）+ 2 次纯应用崩溃（17:10 / 18:05）。
> 环境：MacBookPro16,1（i9-9980HK，Coffee Lake 8C16T）/ macOS 14.8.1 / BOX.app 捆绑 QEMU 11.1.0（qemu-intel-mac fork）/ HVF / -cpu host / -smp 4 / -m 4096 / q35 / Android-x86 9.0-r2（内核 4.19.110-android-x86_64-g066cc1d，gcc 4.6 编译）/ houdini9_y / NeoX 32 位。

---

## 1. 现象

**A. 整机重启 ×4**：guest uptime 清零、运行态修复（wifi_eth IP 等）全丢。4/4 发生在 vmnet-shared 模式、游戏补丁下载 73–81% 区间。每次崩溃前下载速率从 7–11 MB/s 爆发骤降至 ~0–5 KB/s（断流），数秒内整机死亡。guest uptime 依次约 18 / 18 / 18 / 21.4 min（18 分钟周期假说已被第四次打破）。

**B. 纯应用崩溃 ×2**：游戏进程死亡回 launcher，uptime 连续。logcat 无 FATAL EXCEPTION，tombstones 恒空（Enforcing 下 crash_dump32 被 avc denied，已实锤；现已 setenforce 0）。

## 2. 证据链

| # | 证据 | 指向 |
|---|---|---|
| E1 | kmsg 实时流（`cat /proc/kmsg` 落 host）在崩溃瞬间**零 panic 输出**，日志戛然而止 | guest 内核没有机会执行任何 printk → 死亡路径不是常规 oops/panic，而是**三重 fault（triple fault → CPU 复位）**或 hypervisor 直接复位 |
| E2 | pstore / last_kmsg 空 | 佐证 E1：内核未知晓自己将死 |
| E3 | QEMU 进程存活、无 macOS crash report、`-D` 日志仅 coreaudio 噪音 | 不是 QEMU 进程崩溃；是「VM 复位」。QEMU 对 vCPU shutdown（三重 fault）的默认动作正是 system_reset |
| E4 | 4/4 整机重启都在 vmnet 模式（7–11 MB/s 爆发）；历史会话⑤在 slirp（~1 MB/s 封顶）下 28 分钟零崩溃 | 速率/网络模式强相关，但存在混杂因子（会话时序、补丁阶段不同），需 A/B 确认 |
| E5 | 崩溃前**先断流、后死亡**（rcv_rtt 最高 1473 ms） | 网络数据面先楔死（virtqueue 饥饿/宿主 vmnet 背压），随后整机死。断流是**前驱症状**，不是巧合 |
| E6 | 排除 OOM（MemAvailable 3.1 GB，无 lmk）；排除周期性定时器（up=21.4min） | 收窄到「负载/路径相关」而非「资源耗尽/周期」 |
| E7 | kmsg-live.log 末尾（guest uptime 1314.6s，恰与第四次 up≈21.4min 吻合）：最后几行是 **crash_dump32 被 avc denied** 的 audit —— 整机死前数秒内有一个 32 位进程刚崩、debuggerd 正在尝试 dump | A/B 两类崩溃可能同源：整机死的前驱事件是一次 32 位 native 崩溃。触发链疑似落在「32 位 compat + debuggerd/ptrace + houdini」内核路径上，而非纯网络路径 |
| E8 | m1-serial.log（新启用 serial console）确认 cmdline 生效：`console=ttyS0`、无 quiet，内核 `Spectre V2: no mitigation`、`MDS: Vulnerable ... no microcode`、`Performance Events: unsupported p6 CPU model 158 no PMU driver` | serial 取证通道就绪；同时显示 guest 以 -cpu host 看到裸 CPUID（含 PMU 缺失、无微码） |
| E9 | QEMU 是 BOX.app 定制 fork（qemu-intel-mac），裁剪过（无 VNC），vmnet 后端未经上游同等强度审查 | fork 特有缺陷不能排除，但优先级低于通用 HVF 问题 |
| E10 | 社区实锤（见 §7 参考）：Intel Mac + HVF + `-cpu host` 是 QEMU 著名的不稳定组合 —— issue #1091（**同款 CPU 代际 i9-9880H**、macOS 12、HVF、-cpu host、高负载数分钟内必崩，报 `vmx_write_mem: mmu_gva_to_gpa failed`）、issue #2115（macOS 13 同症状）、ughe 博客及 SO 均记载「-cpu host → 换 -cpu max,enforce / qemu64 后消失」 | H1（见下）有强外部先验 |

**关键判读**：E1+E2+E3 锁定死亡机制为「vCPU 三重 fault → QEMU 默认 system_reset」（或 HVF 直接把 vCPU 打死触发同样路径）。内核连一行都来不及写，符合 triple fault 签名。剩下的问题是：**谁把 vCPU 推进了三重 fault**——guest 内核缺陷被特定负载触发，还是 HVF 在 -cpu host 下对某条指令/某种状态仿真不全体。

## 3. 根因假说（按可信度排序）

### H1. HVF + `-cpu host` 仿真不全体 → 三重 fault（可信度：★★★★★ 最高）

- **机理**：HVF 依赖 Apple Hypervisor.framework，对 guest 可见的 CPU 特性集就是物理 CPU。`-cpu host` 把全部 CPUID/MSR 能力暴露给 guest，但 HVF 对其中部分特性（PMU、部分 MSR、XSAVE 扩展状态、32 位 compat 任务的某些进入路径、APIC 旁路细节）仿真不完整或存在 erratum。guest 内核/houdini 一旦踩上未仿真路径：ring0 异常 → 异常处理链再异常 → #DF → IDT 亦不可用 → **三重 fault → vCPU shutdown → QEMU system_reset**。全程无任何 guest 日志。
- **吻合**：E1/E2/E3（无声死亡）完美吻合；E10（同 CPU 代际社区实锤、规避方案成熟）；负载相关性吻合（高负载=更高概率踩中稀有路径）。#1091 的 `mmu_gva_to_gpa failed` 是 HVF 在替 guest 模拟内存写指令时页表走查失败——本质是同一类「HVF 指令仿真/GVA→GPA 翻译边界」缺陷。
- **矛盾点**：#1091/#2115 的表现是 **QEMU 进程硬崩**（abort），而我们是 guest 复位、QEMU 存活。解释：fork（11.1.0）相对上游 7.x/8.x 的 HVF 代码已演进，同类缺陷在新版的表现形变为 triple-fault 复位而非 abort；也可能我们踩的是略不同的路径。此矛盾把置信度从「实锤」降为「最高优先」，仍需 A/B（B2/B5/B7）验证。
- **验证**：B2（换 -cpu 型号化）+ B7（-no-reboot 捕获死亡现场）+ B5（TCG 对照）。
- **规避/修复**：`-cpu host` → `-cpu max,enforce` 或 `-cpu Haswell-v4`（保留 OSXSAVE/AVX2，砍掉 HVF 仿真不全的长尾特性）；或至少 `-cpu host,pmu=off`（NetBSD PR 60284 记载 pmu=off 即修复 qemu+hvf panic）。代价：houdini 对 CPUID 敏感（翻译器按 CPUID 选代码路径），型号化后需复验游戏能拉起。

### H2. virtio_net RX 高速路径触发 4.19 内核缺陷（GRO/NAPI/mergeable rxbuf）→ 软中断上下文栈溢出/#DF → 三重 fault（★★★★）

- **机理**：vmnet 满速通路下，virtio-net-pci 以 mrg_rxbuf 向 guest 猛灌包，4.19.110 的 virtio_net（2020-03 快照，此后 virtio_net 修过大量 NAPI/GRO/UAF 类问题，如 CVE-2024-56674 一类）在 RCU 软中断高负载下踩缺陷；软中断嵌套硬中断 → 内核栈（8K）溢出 → #DF；若 #DF 的 IST/TSS 栈同样被污染 → 三重 fault。
- **吻合**：E4（vmnet 限定）、E5（断流前驱=数据面先楔死）、E6（非内存耗尽）。rcv_rtt 1473ms 说明 RX 侧已出现秒级调度延迟—— virtqueue/NAPI 处于病态边缘，与「崩溃前数秒断流」构成完整因果链。
- **矛盾点**：内核栈溢出/#DF 在 4.19 上通常会先打印 `Kernel stack overflow` 或 `double fault` 到 console——kmsg 流未见。但注意：kmsg 是 guest 用户态 `cat /proc/kmsg` 经 adb 落 host，**adb 通道本身走在被楔死的网络上**，最后几秒的 printk 极可能随断流丢失！新启用的 serial console（不依赖网络）正是为这个盲区准备的，下次崩溃即可裁决。
- **验证**：serial 日志（等下一次崩溃）+ B3（关 TSO/GSO/GRO/mrg_rxbuf）+ B1（guest 内限速）。
- **规避/修复**：guest `ethtool -K wifi_eth gro off gso off tso off`；或 QEMU 侧 `-device virtio-net-pci,...,mrg_rxbuf=off,guest_tso4=off,guest_tso6=off,gso=off`；或 guest tc 限速至 ≤2 MB/s。长期：换更新内核的镜像（Android-x86 9 内核停在 4.19，无后续维护）。

### H3. houdini/32 位 compat 内核路径异常（E7 指向：debuggerd/ptrace/binfmt_misc）（★★★☆）

- **机理**：E7 显示第四次整机死前数秒，正有 crash_dump32 对 32 位进程做 ptrace 附加/内存抓取（且被 SELinux 连环 deny）。64 位 4.19 内核的 32 位 compat 路径（compat ptrace / `compat_binfmt_elf` / TLS / vsyscall 仿真）叠加 houdini 的 binfmt_misc 与高频翻译执行，是一条极冷门路径；debuggerd 在 HVF 下抓 32 位进程现场（读寄存器/走 guest 页表）若触发内核缺陷或 HVF 的 32 位任务处理 erratum，同样可致三重 fault。
- **吻合**：E7（时间紧邻）；B 类崩溃与 A 类同天交替出现（17:10 应用崩 → 17:42 整机死；18:00 整机死 → 18:05 应用崩 → 18:18 整机死），B 像是 A 的「未遂形态」。
- **矛盾点**：前三次整机死无 crash_dump32 前置证据（但当时 kmsg 覆盖不完整，不能证伪）；且 E5 的断流前驱与网络更亲和。
- **验证**：serial 日志看下次整机死前是否再现 crash_dump32/debuggerd 活动；setenforce 0 后 tombstone 到手，若 B 类崩溃的 fault PC 落在 houdini 代码缓存/compat  syscall 附近则加强本假说。
- **规避/修复**：临时性止血——下载补丁阶段**不跑游戏主进程**（只让下载器跑）或减少 debuggerd 介入；根治依赖换内核/镜像。

### H4. vmnet-shared 宿主侧/QEMU fork 后端缺陷（背压死锁→QEMU 主动 reset）（★★☆）

- **机理**：vmnet-shared 走 macOS InternetSharing NAT，10 MB/s 突发下宿主背压；QEMU vmnet 后端（尤其定制 fork）在 send 阻塞/队列溢出时行为未审计。但 QEMU 存活、无日志、无 crash report，且 QEMU 主动 reset VM 的路径极少。
- **吻合**：E4/E5。**矛盾**：无法解释无声三重 fault 签名（E1-E3），也无法解释 slirp 会话同样跑 QEMU 却稳定；fork 缺陷更可能表现为 QEMU 自身 crash/hang。
- **验证**：B8（换 brew 上游 QEMU 对照）。
- **规避**：不用 vmnet，接受 slirp ~1.5 MB/s；或给 vmnet 加限速。

### H5. EPT/内存子系统压力（page cache 刷盘）（★☆）

- **机理**：10 MB/s 下载对 EPT/内存子系统微不足道（~2500 页/秒），MemAvailable 3.1 GB。仅在「下载+多 GB npk 合并+mmap 大文件」阶段才有压力，而崩溃也发生在低负载下载期（m2 记录 load 0.71）。
- **结论**：基本排除。保留唯一动作：下次崩溃前 host 侧 `vm_stat 1` 顺手记录，零成本。

### H6. 看门狗/ACPI/电源管理复位（★）

- QEMU 命令行无 watchdog 设备、无 `-action panic`；guest 无 PMIC。排除。

### 假说关系图

```
                    高速率脉冲 (vmnet 7-11MB/s)
                    ┌────────┴────────┐
              数据面楔死(E5 断流)   houdini/32位负载升高
                    │                    │
              H2: virtio_net 内核缺陷   H3: compat/debuggerd 路径
                    └────────┬────────┘
                             ▼
                   ring0 异常链（无声）
                             ▼
              H1: HVF -cpu host 放大器（把可恢复异常变成三重 fault）
                             ▼
              QEMU 默认 system_reset → 「整机重启」
```

三个高优先级假说不是互斥的：**负载（网络/翻译）是扳机，HVF -cpu host 是放大器**——这是最自洽的复合模型，也解释了为何 slirp 会话（扳机压力小 7 倍）全程无恙。

## 4. A/B 验证方案（含预期鉴别力）

> 统一基线：vmnet 模式跑补丁下载循环（冷却→爆发→观察），每次实验至少撑过 2×历史最大 uptime（≥45 min）或复现崩溃，记录 serial log 尾部与 QEMU pid。

| # | 实验 | 操作 | 验证的假说 | 预期鉴别力 |
|---|---|---|---|---|
| B7 | **-no-reboot 捕获死亡现场**（首选，零干扰） | run.sh 加 `-no-reboot` 重启 VM；崩溃发生后 VM 停在死亡态而非复位：HMP `info status`（应为 paused/shutdown 而非 running）、`info registers` 看 vCPU 现场、screendump 取证 | 裁决「三重 fault vs QEMU 内部 reset」；拿到死亡时 RIP/CR2 直接区分 H1（怪异上下文）/H2（软中断栈）/H3（32 位 syscall 上下文） | ★★★★★ 一次崩溃即可定方向 |
| B1 | **guest 内限速**（鉴别「速率」vs「vmnet 模式」） | guest：`tc qdisc add dev wifi_eth root tbf rate 15mbit burst 32kbit latency 400ms`（≈1.5 MB/s，对齐 slirp 封顶） | 若限速后 vmnet 也不再崩 → 扳机是「速率」而非「vmnet 模式」→ 支持 H2 速率相关分支；若照崩 → 指向 vmnet 后端/fork（H4） | ★★★★☆ |
| B2 | **CPU 型号化** | `-cpu host` → `-cpu max,enforce`（保守版：`-cpu host,pmu=off`） | 若崩溃消失 → H1 实锤（HVF 对 host 特性集仿真不全） | ★★★★★ 对 H1 一票定音 |
| B3 | **关 virtio-net offload** | `-device virtio-net-pci,netdev=n0,mrg_rxbuf=off,guest_tso4=off,guest_tso6=off,gso=off,csum=off`；guest 侧再 `ethtool -K wifi_eth gro off` | 若崩溃消失/断流前驱消失 → H2 实锤 | ★★★★☆ |
| B5 | **TCG 对照** | `-accel tcg`（保持 vmnet 满速尝试） | TCG 下同负载不崩 → 缺陷在 HVF/guest 交互（H1），与网络后端无关；TCG 下仍崩 → guest 内核/应用层（H2/H3） | ★★★★★（但 TCG 可能跑不满 10 MB/s，若吞吐掉到 slirp 量级则退化为弱证据，需如实记录速率） |
| B4 | **-smp 降核** | `REKINDLE_SMP=2` | 崩溃显著延迟/消失 → 并发相关（H1 的 SMP erratum 或 H2 的 NAPI 竞态） | ★★☆☆☆ 辅助证据 |
| B8 | **上游 QEMU 对照** | brew 装 `qemu`（同 11.x 代）同参数跑 | fork 特有缺陷（H4）鉴别 | ★★☆☆☆（成本高，排后） |
| B6 | **serial 日志裁决 H2**（被动，已就绪） | 等下一次崩溃，读 m1-serial.log 尾部：出现 `Kernel stack overflow`/`double fault`/RCU stall → H2；依然戛然而止 → H1/H3 | 零成本，随主实验自动获得 | ★★★★☆ |

**执行顺序建议**：B7（先行，一次崩溃定方向）→ B2（H1 一票定音，改动最小）→ B3（若 B2 未根治）→ B1（量化速率相关性）→ B5/B4/B8 视残余疑点。

**注意**：B2 换 CPU 型号后必须复验 houdini（`persist.sys.nativebridge=1`、binfmt 注册、游戏拉起），houdini 按 CPUID 选择翻译策略；`-cpu max,enforce` 缺少 host 的 AVX2 时 NeoX 性能会降，但用于定位足够。

## 5. 纯应用崩溃（B 类）：tombstone 到手后的分析预案

前置已就绪：`setenforce 0`（crash_dump32 不再被 avc deny）。崩溃复现后按以下流程：

### 5.1 取证清单（崩溃后 5 分钟内）

```bash
adb pull /data/tombstones/                    # tombstone_XX + .pb
adb logcat -b all -d > logcat-crash.txt       # 全 buffer（含 crash 缓冲区）
adb shell 'cat /sdcard/Android/data/com.netease.dhxy.qihoo/files/.../log.txt' > neox-log.txt  # NeoX 引擎自日志
adb shell 'dumpsys dropbox --print' > dropbox.txt   # system_app_crash/native_crash 条目
# 若进程尚在（假死未死）：adb shell 'debuggerd -b <pid>'   # 活抓 32 位栈
```

### 5.2 tombstone 判读决策树

1. **看 signal**：
   - `SIGSEGV/SIGBUS` + fault addr 在匿名可执行区 → 翻译后 ARM 代码内崩溃（游戏 bug 或翻译产物缺陷）
   - `SIGILL` → **houdini 经典模式**：翻译器生成了当前 vCPU 不认的指令，或 ARM 侧执行到未定义指令。结合 H1 审查 CPUID：`-cpu host` 下 houdini 探测到 AVX2 并启用对应代码路径，若 HVF 的 XSAVE/XRSTOR 边界处理有 erratum，32 位进程上下文切换时 FP/SIMD 状态损坏 → 随机 SIGILL/SIGSEGV。**这条把 B 类崩溃和 H1 串起来了**
   - `SIGABRT` + abort message → NeoX/网易 SDK 主动断言（看 message 与 neox-log.txt 尾部）
2. **看 fault PC 落点**（对照 tombstone 内嵌 memory map）：
   - `libhoudini.so` / `libnb.so` 内 → 翻译器本体缺陷
   - 匿名 `r-xp` 大段（houdini code cache）→ 翻译产物；用 houdini 自带诊断：`setprop persist.sys.nativebridge.log 1`（部分 y 系列支持）重跑复现
   - `libneox*.so` 的 x86 thunk 区 → 引擎 JNI 边界
3. **符号化现实**：
   - tombstone 的 backtrace 是 **32 位 x86 帧**；houdini code cache 地址**无符号可解**（运行时生成的匿名页），ndk-stack/addr2line 只对 libhoudini.so 本体帧有效（y 系列无公开符号，最多解到库内偏移）
   - 退而求其次的映射法：取 tombstone 中各帧 PC → 对照 `/proc/<pid>/maps`（需崩溃前定期快照，`while true; do cat /proc/$(pidof com.netease.dhxy.qihoo)/maps > /data/local/tmp/maps-$(date +%s); sleep 30; done`）→ 至少能判定「帧在翻译缓存 vs 在库内」
   - ARM 侧语义：NeoX 的 `.npk` 解压/校验与渲染是已知重负载点；若崩溃总在补丁合并/校验窗口，重点怀疑引擎在 32 位地址空间下 mmap 大文件失败未兜底（32 位进程用户空间仅 ~3 GB，多 GB npk 合并期地址空间耗尽 → mmap 返回 NULL → 空指针 SIGSEGV，无 FATAL EXCEPTION，与现象吻合）
4. **排除网易自杀**：kmsg 里已有 `crashhunter_di_`（网易 CrashHunter SDK）活动。NeoX 系游戏自带 watchdog：检测主线程 hang 后**自己 kill 进程**——这天然产生「无 FATAL、无 tombstone（自杀走 SIGKILL/SIGABRT 视实现）、回 launcher」的画像。判据：tombstone 若仍为空但 logcat 出现 crashhunter/ntes 关键字 + 死亡前主线程无响应 → 是自杀不是崩溃；根因转到「为什么 hang」（又回到下载断流/合并卡 IO，与 A 类的前驱断流同源）。

### 5.3 与 A 类的交叉验证

- 若 B 类 tombstone 显示 SIGILL/随机 SIGSEGV 且 PC 在 houdini 代码缓存 → H1+H3 复合成立，B2（-cpu max,enforce）应同时治愈 A、B 两类
- 若 B 类实为 CrashHunter 自杀且 hang 由断流引起 → A、B 同源 H2，B1/B3 应同时减少两类事件

## 6. 立即可做的零风险取证增强（供主 agent 决策，本报告不代改）

1. run.sh 加 `-no-reboot`（B7 前提；注意崩溃后 VM 停住需人工 `run.sh stop`）
2. QEMU `-D` 同开 `-d guest_errors`（低音量，HVF 未处理 vm exit/triple fault 会落 m1-qemu.log）
3. 崩溃前后核对 `cat images/m1-qemu.pid` 与 `ps -o lstart -p <pid>`，坐实「QEMU 进程跨 4 次崩溃始终存活」（背景里标注待验证）
4. 崩溃循环期间 host 侧常驻 `vm_stat 1 >> /tmp/vmstat.log`（零成本排除 H5）
5. m1-serial.log 会跨 guest reset 持续追加（file chardev 句柄不随 reset 关闭），下次崩溃后**搜第二个 `Linux version` 出现点，其前的最后 50 行就是死亡现场**

## 7. 参考链接

- [QEMU issue #1091：qemu-system-x86_64 hard crashes with --accel hvf on Intel Mac（i9-9880H，-cpu host，vmx_write_mem: mmu_gva_to_gpa failed）](https://gitlab.com/qemu-project/qemu/-/issues/1091)
- [QEMU issue #2115：HVF accelerator crash in vmx_write_mem (mmu_gva_to_gpa)，macOS 13](https://gitlab.com/qemu-project/qemu/-/issues/2115)
- [ughe：Alpine on Qemu —— Troubleshooting「mmu_gva_to_gpa」：-cpu host 改 -cpu max,enforce 规避](https://ughe.github.io/2021/08/05/alpine-on-qemu)
- [NetBSD PR 60284：guest kernel panics with qemu + hvf；-cpu host,pmu=off 修复](https://gnats.netbsd.org/60284)
- [Black Hat USA 2021：Sleight of ARM: Demystifying Intel Houdini（翻译器架构权威资料）](https://i.blackhat.com/USA21/Wednesday-Handouts/US-21-Hong-Sleight-of-ARM-Demystifying-Intel.pdf)
- [CVE-2024-56674（NVD）：virtio_net NAPI/close-open 竞态崩溃示例（4.19 时代 virtio_net 缺陷谱系参考）](https://nvd.nist.gov/vuln/detail/CVE-2024-56674)
- [linux 4.19.262 ChangeLog（virtnet_poll/napi_poll 修复链参考）](https://www.kernel.org/pub/linux/kernel/v4.x/ChangeLog-4.19.262)
- 内部证据：`docs/m2-apk与houdini探路验证记录.md` §7（三次崩溃画像）、`images/kmsg-live.log`（第四次崩溃前 kmsg 尾）、`images/m1-serial.log`（serial console 首份启动日志）、`scripts/run.sh`（QEMU 参数现状）

---

## 附：一句话结论

**「高速率脉冲诱发」假说可信度：高（作为扳机）——但它更像扳机而非子弹本身；子弹最可能是 HVF + `-cpu host` 在 Coffee Lake + macOS 14 上的仿真不全体（H1，社区同款实锤），virtio_net 高速 RX 路径的 4.19 内核缺陷（H2）是最可疑的扳机指，houdini/32 位 compat 路径（H3）是第二扳机指。最小成本的裁决动作：`-no-reboot` 抓死亡现场（B7）+ 换 `-cpu max,enforce` 对照（B2）+ 被动等 serial 日志尾部（B6）。**
