#!/system/bin/sh
# 网络+内存长时监控：每 30s 记录时间/ping 网关/系统内存/游戏进程 VmSize&VmRSS
# 抓断线规律 + 验证 32 位进程虚拟地址空间耗尽假设
OUT=/sdcard/netmon.log
echo "=== netmon start $(date) ===" > $OUT
while true; do
  echo "--- $(date '+%H:%M:%S') ---" >> $OUT
  ping -c 3 -W 2 10.0.2.2 2>&1 | tail -2 >> $OUT
  grep -E 'MemFree|MemAvailable' /proc/meminfo >> $OUT
  PID=$(pidof com.netease.dhxy.qihoo)
  if [ -n "$PID" ]; then
    grep -E 'VmSize|VmRSS' /proc/$PID/status >> $OUT
  else
    echo "game: not running" >> $OUT
  fi
  sleep 30
done
