# Rekindle vendor hook — sourced by /system/etc/init.sh (runs as root).
# post_bootcomplete is invoked by do_bootcomplete after boot completes.
#
# 执行时机实锤（ramdisk2/init.android_x86_64.rc L17-18）：本文件顶部立即执行段在
# on post-fs 阶段被 source；zygote 属 class main，在 on boot 阶段才 class_start。
# → 此处的 setprop 早于 zygote，对所有 zygote 子进程（含游戏）生效。

echo 0 > /proc/sys/kernel/panic_on_oops
echo 0 > /proc/sys/kernel/panic

# Rekindle 通用配置注入（M4 · ART/Dalvik 32 位地址空间预算治理，非游戏侧改动）：
# host run.sh 按 config/emulator.conf 把 DALVIK_HEAPSIZE/DALVIK_HEAPGROWTHLIMIT 钉进
# 内核 cmdline；此处解析并 setprop（dalvik.vm.heapsize / dalvik.vm.heapgrowthlimit）。
# 与 GRALLOC=/video= 同一注入通道。默认不设 = 保持系统编译值（512m/512m）。
for kv in $(cat /proc/cmdline); do
    case "$kv" in
        DALVIK_HEAPSIZE=*)        setprop dalvik.vm.heapsize "${kv#*=}" ;;
        DALVIK_HEAPGROWTHLIMIT=*) setprop dalvik.vm.heapgrowthlimit "${kv#*=}" ;;
    esac
done

function post_bootcomplete()
{
        # 静态 ARP 固化：slirp 网关/DNS，根治 IPv4 ARP 解析失败导致的整体断线
        ip neigh replace 10.0.2.2 lladdr 52:55:0a:00:02:02 nud permanent dev wifi_eth
        ip neigh replace 10.0.2.3 lladdr 52:55:0a:00:02:03 nud permanent dev wifi_eth
        ip neigh replace 10.0.2.2 lladdr 52:55:0a:00:02:02 nud permanent dev wlan0
        ip neigh replace 10.0.2.3 lladdr 52:55:0a:00:02:03 nud permanent dev wlan0

        # TCP keepalive 调优：10min 探测 / 30s 间隔 / 5 次，加速半死连接回收
        echo 600 > /proc/sys/net/ipv4/tcp_keepalive_time
        echo 30 > /proc/sys/net/ipv4/tcp_keepalive_intvl
        echo 5 > /proc/sys/net/ipv4/tcp_keepalive_probes
}
