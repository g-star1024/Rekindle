#!/bin/bash
# k2-blitz.sh — 方案K2闪电战：抢在 CCPlayer×swiftshader 死锁形成前完成 360 登录
# 背景：主线程被 CCPlayer.onRequestUpdateTexture 等锁永久 Blocked 后一切 tap 失效，
#       死锁在登录背景视频播放数分钟后形成。本脚本把「重启→跳CG→填账密→进入游戏」
#       压缩到最短，与死锁赛跑。
# 用法：bash k2-blitz.sh
set -u
ADB="adb -s 127.0.0.1:15555"
PKG=com.netease.dhxy.qihoo
ACT=com.netease.ntunisdk.external.protocol.ProtocolLauncher
ACCT='biecallwo@126.com'
PWD360='142303521oo'
LOG() { echo "[k2 $(date +%H:%M:%S)] $*"; }

LOG "force-stop + 冷启动"
$ADB shell "am force-stop $PKG"
sleep 2
$ADB shell "am start -n $PKG/$ACT" >/dev/null
sleep 3

# ---- 阶段1：等 360 面板（原生 View 可被 uiautomator 探测）;期间周期性 tap 跳 CG ----
PANEL=0
for i in $(seq 1 90); do
  N=$($ADB shell 'uiautomator dump /sdcard/wd.xml >/dev/null 2>&1; grep -c "gamecenter.pluginapk" /sdcard/wd.xml' 2>/dev/null | tr -dc '0-9')
  if [ "${N:-0}" -ge 1 ]; then PANEL=1; LOG "360 面板出现 (第 ${i}s)"; break; fi
  # CG/加载期：每3秒 tap 一次跳过按钮位(22,165) —— 面板未出现前该坐标无功能控件，安全
  if [ $((i % 3)) -eq 0 ]; then $ADB shell "input tap 22 165"; fi
  sleep 1
done
if [ "$PANEL" != "1" ]; then LOG "FAIL: 90s 内面板未出现（可能协议框挡路或死锁），退出人工接管"; exit 1; fi

# ---- 阶段2：若当前是短信验证码面板则切到密码面板 ----
ISPWD=$($ADB shell 'uiautomator dump /sdcard/wd.xml >/dev/null 2>&1; grep -c "lp_pwd_input_edit" /sdcard/wd.xml' 2>/dev/null | tr -dc '0-9')
if [ "${ISPWD:-0}" -lt 1 ]; then
  LOG "当前短信面板 → tap (544,436) 切密码登录"
  $ADB shell "input tap 544 436"; sleep 1.2
else
  LOG "已是密码面板"
fi

# ---- 阶段3：勾选→账号→密码→进入游戏（总预算 ~5s）----
LOG "勾选协议 (539,473)";        $ADB shell "input tap 539 473"; sleep 0.5
LOG "焦点账号框 (646,293)";      $ADB shell "input tap 646 293"; sleep 0.5
LOG "输入账号";                  $ADB shell "input text '$ACCT'"; sleep 0.5
LOG "焦点密码框 (608,331)";      $ADB shell "input tap 608 331"; sleep 0.5
LOG "输入密码";                  $ADB shell "input text '$PWD360'"; sleep 0.5
$ADB exec-out screencap -p > /tmp/k2-prelogin.png
LOG "提交前进面板存证 /tmp/k2-prelogin.png"
LOG "点「进入游戏」(640,384)";   $ADB shell "input tap 640 384"
sleep 2
$ADB exec-out screencap -p > /tmp/k2-postlogin.png
LOG "提交后画面 /tmp/k2-postlogin.png —— 人工判定：滑块/错误提示/进游戏"
