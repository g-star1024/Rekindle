#!/system/bin/sh
# 设备端战斗 FPS 轮询：每 2s 增量快照 SurfaceFlinger --latency，崩溃/冻结不丢已落盘数据
LAYER='SurfaceView - com.netease.dhxy.qihoo/com.netease.dhxy.Client#0'
OUT=/sdcard/fps_battle.txt
echo "=== poll start $(date) ===" > $OUT
i=1
while [ $i -le 60 ]; do
  echo "--- snap $i ---" >> $OUT
  dumpsys SurfaceFlinger --latency "$LAYER" >> $OUT 2>&1
  i=$((i+1))
  sleep 2
done
echo "=== poll end $(date) ===" >> $OUT
