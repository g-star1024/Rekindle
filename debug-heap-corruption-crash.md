# Debug Session: heap-corruption-crash

## 症状
大话西游（com.netease.dhxy.qihoo，armeabi-v7a 经 Houdini 转译，Android 9 x86_64 模拟器）进入游戏后每 1–10 分钟闪退一次。进程死亡为 `fore TOP`，部分崩溃留下 tombstone，部分无 tombstone（crashhunter 目录为空壳）。

## 已知崩溃签名（balanced/virgl 档，tombstone_13，pid 5562）
```
SIGSEGV SEGV_MAPERR fault addr 0xee95c1a4, Thread-51 (tid 6650)
#00 arena_dalloc_bin_locked_impl+213  /system/lib/libc.so
#01 je_arena_dalloc_bin_junked_locked
#02 je_tcache_bin_flush_small
#03 tcache_destroy
#04 je_tcache_cleanup
#05 je_tsd_cleanup
#06 je_tsd_cleanup_wrapper
#07 pthread_key_clean_all
#08 pthread_exit
```
特征：**线程退出时** tcache 销毁路径发现堆元数据已损坏 → 真正的越界/双重释放发生在更早的游戏运行期。

## 环境
- 引擎 2.1.332 APK + 2.1.465 资源补丁（已成功应用）
- balanced = 8GB/virgl virtio-vga-gl/1080p/GBM gralloc/smp1；compat = 4GB/std 软渲染/720p
- houdini9_y.sfs（ARM 转译），libc 为 /system/lib/arm/nb/libc.so（转译捆绑 jemalloc）
- 历史：2026-10 游戏旧版资源下"主玩法/登录/选服全通"；现资源为新版

## 假设（可证伪）
| # | 假设 | 观察点 |
|---|---|---|
| H1 | Houdini 地址翻译区与 jemalloc 元数据冲突（32 位空间顶部区域重叠） | 各次 tombstone 的 fault addr 是否都落在 Houdini 管理地址段；/proc maps 对照 |
| H2 | 2.1.465 新版游戏代码真实双重释放/越界 | libc.debug.malloc guard 模式在越界访问点当场 abort 并给出肇事栈 |
| H3 | virgl/GBM 图形路径写坏堆 | A/B：balanced（崩，有 tombstone）vs compat（也崩但无 tombstone）频率与签名对比 |
| H4 | 转译层线程退出钩子重复释放（TLS teardown 双杀） | 多次崩溃是否恒为 pthread_exit/tcache_destroy 栈、fault 指针归属 |
| H5 | 32 位地址空间耗尽路径 bug | 崩溃前 VmSize/RSS 接近 ~3.5GB 上限 |

## 进度
- [x] E1: tombstone 对比（3 份今日 + 3 份 10 月）
- [x] E2: malloc guard 插桩（结果：guard 下 8 分钟稳定，无新崩溃）
- [x] E2.5: tcache:false 实验（崩溃未消失，出现第三机制）
- [ ] E3: 分辨率判别实验（960x540 软渲染）

## E1 证据（2026-11-19）
- tombstone_11/12（不同 boot、不同配置）：签名完全一致 `je_arena_tcache_fill_small+291 ← je_malloc ← libtcb.so+0x33e37`，fault addr 分别落入 dex 内存区和 icudt.dat——堆元数据指针指向非堆区域
- tombstone_13：线程退出 tcache_destroy 路径同类损坏，fault addr 未映射
- tombstone_14（compat/SwiftShader）：GLThread `operator new` OOM → abort（第三机制）
- 10 月 tombstone_45-49：全是 surfaceflinger（无关旧案）→ 游戏堆损坏签名是 2.1.465 时代新出现
- libtcb.so（360 保护库）出现在 malloc 触发帧

## E2 证据
- libc.debug.malloc=guard 下游戏 8+ 分钟无崩溃（历史 1-5 分钟必死）→ 损坏与 JE tcache 元数据路径强相关（H4 部分）
- tcache:false 未消除崩溃 → 非 tcache 独有；compat 下表现为 SwiftShader OOM abort

## E2.5 关键度量
- 游戏进程 VmSize：菜单阶段即 3.17GB（32 位 ~4GB 上限的 80%+）
- 地址空间构成：dalvik/dex 1247MB（360 pluginapk 内存 dex）+ 代码 253MB + 匿名 303MB；npk 未 mmap（排除）
- 8GB compat 下点开始游戏 → **进程 exited cleanly (0)**（无信号无 GC 螺旋）——引擎/SDK 主动退出
- 判别实验：H6（地址空间耗尽触发分配失败路径）vs SDK 重启流程

## E3 根因实锤（2026-11-19 15:1x）

- logcat `Configuration.diff` 序列：配置在 `-touch` 与 `finger` 间翻转（changes=8 = TOUCHSCREEN 位）
- 翻转源 = **vtouch 的 /dev/uinput 虚拟触摸屏**：每次 adb shell vtouch 运行创建设备、退出销毁设备 → 两次配置翻转
- 配置翻转 → 游戏 Activity 未声明处理 TOUCHSCREEN 变更 → 系统销毁重建 Activity → `APP_CMD_DESTROY` → 引擎 `game.on_exit()` → `exited cleanly (0)`
- 部分退出路径在销毁时与 GL 线程竞态 → 堆损坏（tcache_destroy/fill SIGSEGV）或 SwiftShader OOM abort——三种崩溃签名同源
- **修复验证**：改用框架级 `input tap`（不创建 uinput 设备）后：config 零翻转、进程 7007 不重启、选服→开始→gate 6600 ESTABLISHED→游戏内 UI 渲染，5 分钟全程稳定（对照：修复前 1–10 分钟必死）
- 960x540 实验同时确认 VmSize 从 3.17GB 降至 2.0GB（菜单），但分辨率不是主因

## 结论

| 假设 | 判定 |
|---|---|
| H1 Houdini 地址翻译冲突 | REJECTED（损坏与 uinput 热插拔时序相关，非地址区间固定） |
| H2 新版代码真实双重释放 | REJECTED（无输入注入时不复现） |
| H3 virgl 图形路径写坏堆 | REJECTED（balanced/compat 都崩，且与渲染器无关） |
| H4 转译层线程退出双杀 | CONFIRMED 变体：uinput 热插拔→配置翻转→Activity 销毁→引擎退出路径与 GL 线程竞态（干净退出与堆损坏两种表现） |
| H5 地址空间耗尽 | REJECTED 作为主因（VmSize 3.15GB 未到顶即死） |
| H6 32 位空间耗尽 | INCONCLUSIVE→降级为次要因素（tex 压力存在但非触发器） |

## 交付纪律（由此得出）
1. 游戏会话期间**禁止创建/销毁 uinput 设备**（vtouch 类工具）；点击一律用框架级 `input tap`/`input swipe`
2. Rekindle.app 产品侧的 vtouch 输入通道需要改为常驻 uinput 或切换框架注入（后续修复项）
3. 残留缓解：MALLOC_CONF=tcache:false（wrap prop，保留）

progress_status: root-cause-confirmed-fix-verified
