# Rekindle · M2 第三方 APK 与 houdini 探路验证记录

> M2 阶段产出验证文档。铁律 9：每步可验证，无证据不交付。
> 状态：✅ houdini 启用与游戏拉起验收通过；补丁下载推进中（CDN 限流对抗期）
> 样本 APK：大话西游（com.netease.dhxy.qihoo，1.7GB，仅含 ARM so，无 x86 原生库）

## 1. 结论速览

| 事项 | 结论 | 证据 |
|---|---|---|
| 纯 ARM APK 能否跑 | ✅ 能（Intel houdini 9_y 翻译层） | 游戏拉起至隐私弹窗/下载界面，截图链 run27-run56 |
| houdini 是否冷启动自愈 | ✅ 三次 guest 重启均自愈 | `getprop persist.sys.nativebridge` = 1；binfmt_misc arm_exe/arm_dyn 注册在案 |
| 大话西游补丁真实体积 | 会话口径 1.76GB 是假象；按 tmppatchlist 精确度量剩余 ≈2.0GB（25 包） | §5 度量方法 |
| 进度条回退根因 | **cosmetic**：下载器重启后重校验、按会话重显示 1.76GB；字节零丢失 | §5 |
| CDN 限流对抗 | iptables REJECT 冷却 ❌ 递减无效；`svc wifi disable` 真零流量 30-35min ✅ 实证重置 | §6 |
| guest 崩溃 | 三次，均无损恢复；根因未收敛（排除 OOM） | §7 |

## 2. houdini 四步启用法（已固化，可复用）

前提：禁 kext 铁律不动；全部在 guest 用户态完成。

1. **取件**：houdini9_y.sfs（42.8MB，Android-x86 9 配套 y 系列翻译层）
2. **推送**：
   ```bash
   adb root
   adb push houdini9_y.sfs /system/etc/houdini9_y.sfs
   adb push enable_nativebridge /system/bin/enable_nativebridge   # 官方启用脚本
   adb shell 'setprop persist.sys.nativebridge 1'
   ```
3. **生效**：重启或手动执行 `enable_nativebridge`；注册 binfmt_misc 的 arm_exe/arm_dyn 条目，loop 挂载 sfs
4. **验证**：
   ```bash
   adb shell 'getprop persist.sys.nativebridge'        # 期望 1
   adb shell 'cat /proc/sys/fs/binfmt_misc/status'     # enabled
   adb shell 'ls /proc/sys/fs/binfmt_misc/ | grep arm' # arm_exe / arm_dyn
   ```
   日志侧可见 houdini 初始化 `9.0.1b_y RELEASE`。

**冷启动自愈**：`persist.sys.nativebridge=1` 后，Android-x86 init 在每次 boot 自动执行 enable_nativebridge。三次 guest 崩溃重启后均验证 `nativebridge=1`、游戏可直接拉起，无需人工重挂。

## 3. 大话西游拉起链路

1. `adb install` 1.7GB APK（仅 ARM so）→ 装得上（houdini 兜底）
2. monkey 拉起 → 隐私弹窗 → 同意 → 进入 NeoX 引擎资源更新流程
3. 主资源 8.28GB 下载完成（第一阶段），随后进入 1.76GB 补丁阶段（第二阶段，本记录主战场）
4. 补丁目录（真实路径，纠正早期误判）：
   ```
   /sdcard/Android/data/com.netease.dhxy.qihoo/files/NeoX/Documents/Patch/
     patch/    74MB   # 已落位补丁
     tmp/      ~2.3GB # 在途 npk（下载+合并缓冲区）
     tmplist/  7MB    # 待办包 header/indices 清单（进度真值来源）
   ```
   注：`files/orbit/Patch` 一直是空壳（1MB），勿再看。

## 4. data.raw 扩容

游戏资源需求超出原数据盘 → data.raw 扩至 28G 稀疏盘（guest 内 27G 可用）。扩配同步：VM `-smp 4 -m 4096`（run.sh 已固化），MemTotal 4036620 kB。
遗留债务：`scripts/make-disks.sh` 与 28G 现状不一致，需回写。

## 5. 进度条回退根因（实锤 cosmetic）

**现象**：每次下载器重启（guest 崩溃或断网冷却后），进度条从 84% 跌回 5%~19%，"本次需下载" 恒显示 1.76GB。

**取证**：
- 回退后 3 分钟内 % 从 5% 爬回 70%，期间 `netstat -tn` **零外部连接**——不是下载，是本地校验计数
- tmp/ 内已完成包字节级吻合清单：`res_windows_2.1.458.npk` 本地 167,483,956 B = 清单 159.7MB 整，重启后不重下
- **精确度量法**（进度真值）：
  ```bash
  # 1. 拉全量清单（398 条，总计 17.7GB，含全平台全画质）
  adb shell "cat .../Patch/tmplist/tmppatchlist" > tmplist-full.txt
  # 2. 待办包名（tmplist 目录下 *_header.txt 去后缀，27 个）
  # 3. 路径扁平化匹配（清单路径 / → _），求和 → 剩余 ≈2.0GB（25 包）
  ```
- 清单格式：`flags type version path size md5 baseversion`（明文，来自 `https://dhxy.update.netease.com/pl/nxpatchlist_android.txt`）

**结论**：进度条是**会话口径**——下载器每次重启重新校验本地 npk 并重显 1.76GB，% 反映本会话校验+下载量，非全局剩余。字节零丢失，无需修。看进度用 tmplist 度量法，别看进度条。

**附带发现**：游戏按 flags 误选了 3 个 Windows PC 包（res_windows_2.1.458 / screen / ui4，共 247MB，占待办 12%）。疑似渠道包客户端平台识别偏差，无害，不干预。

## 6. CDN 限流对抗（核心敌人）

**限流特征**：按客户端 IP 限流；每轮放行约 300-500MB 配额后压到 10-95KB/s；GSLB（g17-06.gph.netease.com）轮换节点，换 IP 无效（限流跟客户端 IP）。

| 方案 | 结论 | 证据 |
|---|---|---|
| iptables REJECT 冷却 11-20min | ❌ 递减无效 | 收益逐轮 130→90→70→35MB；REJECT 期间游戏持续重试（数千包）喂养限流器 |
| 杀进程冷却 | ❌ | 同上，重试包不死的根源是游戏行为 |
| **svc wifi disable 真零流量 30-35min** | ✅ 实证有效 | 三轮验证：恢复后爆发 9.31 / 10.98 / 10.33 MB/s，单轮配额 ~400-500MB |
| host 代下载（方案 B） | ⏸ 搁置 | 清单明文已拿到（tmppatchlist 399 行），但资源真实 URL 前缀四轮 404（/pl/、/res/、/discrete/、/cache/、裸路径），log.txt 不落资源 URL |

**真零流量冷却 SOP**（一轮 ~35min）：
```bash
adb shell 'svc wifi disable'     # adb 随即挂死，预期行为，直接停掉该命令
sleep 1800                        # 真零流量冷却（游戏连重试包都发不出）
# HMP 恢复（host 侧，nc -U 连 monitor sock）：
#   Alt-F1 → svc wifi enable → stop adbd → start adbd → Alt-F7
adb connect localhost:15555
adb shell 'input tap 635 451'     # 点「网络丢失-确定」重试
# 验证：2-3 分钟后速度应回 MB/s 级；截图 + du tmp/ 增速取证
```
注意：wifi 断开后 adbd 随之死亡，**必须**走 HMP 重启 adbd；恢复后若 iptables 报 Permission denied，重新 `adb root`。

## 7. 三次 guest 崩溃与恢复 SOP

**崩溃画像**：uptime 归零、`adb error: closed/offline`；不仅高压合并期（load 6+）崩，低负载下载期（load 0.71）也崩；MemAvailable 全程 >2.3GB，**排除 OOM**。疑似 houdini 翻译层或内核缺陷，根因未收敛（遗留）。

**恢复 SOP**（三次均无损跑通）：
```bash
SOCK=.../images/m1-monitor.sock
printf 'info status\n' | nc -U $SOCK        # VM running？
printf 'screendump /tmp/x.ppm\n' | nc -U $SOCK  # 画面取证
# HMP sendkey：Alt-F1 进控制台，逐键输入：
#   ip addr flush dev wifi_eth   ← VirtWifi 残留 IP 修复（遗留：需冷启动固化）
#   stop adbd / start adbd
# Alt-F7 回 GUI
adb connect localhost:15555 && adb root
# 验证：nativebridge=1、Patch/tmp 零损失、monkey 拉起游戏
```
**数据韧性**：第二、三次崩溃后 Patch/tmp（2.3GB+）零损失挺过重启，游戏按清单续传（进度条回退是校验口径，见 §5）。

**ANR 铁律**：任何 ANR 弹窗只点 Wait，禁止杀进程（杀进程 = 校验重头来）。

## 8. 证据锚点

- 截图链（host /tmp/，未入库）：run27（获取版本信息）→ run30（80%@0.10MB/s 限流）→ run36（94%@18KB/s）→ hmp-check（崩溃后 launcher）→ run37（崩溃后 10.33MB/s 爆发）→ run42-43（9.31MB/s 冷却法首验）→ run49（10.98MB/s 二验）→ run54-56（回退 5%→70% 零流量校验实锤）
- tmppatchlist 明文清单：host /tmp/tmplist-full.txt（398 行，17.7GB 全量；windows 子集 14 条 4.6GB；实选 25 包 ≈2.0GB）
- HMP 交互：host 无 socat，用 `nc -U`；sendkey 逐键 0.09s 间隔，特殊字符映射 spc/dot/slash/semicolon/minus/shift-minus

## 9. 遗留清单

| 项 | 状态 |
|---|---|
| guest 崩溃根因（非 OOM，疑 houdini/内核） | 未查明，低优先（恢复 SOP 已跑通） |
| wifi_eth 残留 IP 冷启动固化 | 已复发多次，待做（init 脚本或 dhcpcd hook） |
| make-disks.sh 与 data.raw 28G 现状不一致 | 待回写 |
| 方案 B（host 代下载）URL 前缀 | 四次 404，正式搁置 |
| 补丁剩余 ~2.0GB 下完 → 进游戏主界面取证 | 进行中（冷却爆发循环） |
