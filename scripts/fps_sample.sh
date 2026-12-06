#!/usr/bin/env bash
# FPS 采样：dumpsys SurfaceFlinger --latency 定点窗口法（M3-3 定型）
# 前置：guest 需 setprop service.sf.present_timestamp 1（zygote 重启后失效需重设）
# 用法: fps_sample.sh <层名> <窗口秒数> [采样开始时点击坐标 x y]
# 层名例: 'SurfaceView - com.netease.dhxy.qihoo/com.netease.dhxy.Client#0'
set -u
ADB="adb -s 127.0.0.1:15555"
LAYER="$1"; WIN="${2:-10}"; TAPX="${3:-}"; TAPY="${4:-}"

dump() { $ADB shell "dumpsys SurfaceFlinger --latency '$1'" 2>/dev/null | awk '$2>0 && $2<1e15 {print $2}' | sort -n; }

T0=$(dump "$LAYER")
MAX0=$(echo "$T0" | tail -1)
[ -z "$MAX0" ] && { echo "NO_DATA: 层无有效帧时间戳（present_timestamp 未开或层名错）"; exit 1; }

if [ -n "$TAPX" ]; then
  $ADB shell input tap "$TAPX" "$TAPY" &
fi
sleep "$WIN"
T1=$(dump "$LAYER")

NEW=$(echo "$T1" | awk -v m="$MAX0" '$1>m {print $1}')
N=$(echo "$NEW" | grep -c .)
FPS=$(echo "$N $WIN" | awk '{printf "%.1f", $1/$2}')

echo "$NEW" | awk 'NR>1{d=($1-p)/1e6; p=$1;
  if(d<17)a++; else if(d<25)b++; else if(d<40)c++; else e++}
  {p=$1}
  END{printf "window=%ss new_frames=%d fps=%s | 间隔分布: <17ms:%d 17-25:%d 25-40:%d >40ms:%d\n", '"$WIN"', '"$N"', "'"$FPS"'", a,b,c,e}'
