#!/usr/bin/env bash
# 无 VM 参数回归：所有脚本均在临时伪仓库中执行，不接触真实镜像、ADB 或 QEMU。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/rekindle-cli-args.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

FIXTURE="${TMP_ROOT}/repo"
CALLS="${TMP_ROOT}/calls.log"
export CALLS
mkdir -p "$FIXTURE/scripts" "$FIXTURE/tools/platform-tools" "$FIXTURE/stub-bin"
cp "$SCRIPT_DIR/up.sh" "$SCRIPT_DIR/run.sh" "$SCRIPT_DIR/smoke.sh" "$SCRIPT_DIR/libconf.sh" "$FIXTURE/scripts/"

PASS=0
pass() { PASS=$((PASS + 1)); echo "PASS · $*"; }
fail() { echo "FAIL · $*" >&2; exit 1; }

assert_output() {
  local actual="$1" expected="$2" label="$3"
  [[ "$actual" == *"$expected"* ]] || fail "$label：缺少输出 $expected"
}

assert_log() {
  local expected="$1" label="$2" actual=""
  [[ -f "$CALLS" ]] && actual="$(cat "$CALLS")"
  [[ "$actual" == *"$expected"* ]] || fail "$label：调用日志缺少 $expected"
}

expect_usage_error() {
  local label="$1"
  shift
  local rc output
  if PATH="$FIXTURE/stub-bin:/usr/bin:/bin" bash "$@" >"$TMP_ROOT/error.out" 2>&1; then
    fail "$label：非法参数意外成功"
  else
    rc=$?
  fi
  [[ "$rc" -eq 2 ]] || fail "$label：期望退出码 2，实际 $rc"
  output="$(cat "$TMP_ROOT/error.out")"
  assert_output "$output" "FAIL:" "$label"
  assert_output "$output" "用法：" "$label"
  pass "$label"
}

cat >"$FIXTURE/tools/platform-tools/adb" <<'EOF'
#!/usr/bin/env bash
printf 'adb %s\n' "$*" >>"$CALLS"
case "$*" in
  *"shell getprop sys.boot_completed"*) printf '1\n' ;;
  *"shell su 0 ip -4 route show default"*) printf 'default via 10.0.2.2 dev wifi_eth\n' ;;
  *"shell su 0 ip neigh show"*) printf 'neigh one PERMANENT\nneigh two PERMANENT\n' ;;
  *"shell pidof "*) printf '4242\n' ;;
  *"shell su 0 cat /proc/net/tcp"*) printf '1\n' ;;
  *"shell wm size"*) printf 'Physical size: 1920x1080\n' ;;
  *"exec-out screencap -p"*) printf 'fake-png\n' ;;
esac
exit 0
EOF
chmod +x "$FIXTURE/tools/platform-tools/adb"

cat >"$FIXTURE/stub-bin/python3" <<'EOF'
#!/usr/bin/env bash
printf 'python3 %s\n' "$*" >>"$CALLS"
exit 0
EOF
chmod +x "$FIXTURE/stub-bin/python3"

# 帮助与参数错误必须零副作用。
for script in up.sh run.sh smoke.sh; do
  for flag in --help -h; do
    output="$(PATH="$FIXTURE/stub-bin:/usr/bin:/bin" bash "$FIXTURE/scripts/$script" "$flag" 2>&1)" \
      || fail "$script $flag 意外失败"
    assert_output "$output" "用法：" "$script $flag"
    pass "$script $flag"
  done
  expect_usage_error "$script --help 拒绝额外参数" "$FIXTURE/scripts/$script" --help extra
done

expect_usage_error "up 拒绝未知命令" "$FIXTURE/scripts/up.sh" unknown
expect_usage_error "up resume 拒绝额外参数" "$FIXTURE/scripts/up.sh" resume extra
expect_usage_error "run 拒绝未知命令" "$FIXTURE/scripts/run.sh" unknown
expect_usage_error "run boot 拒绝额外参数" "$FIXTURE/scripts/run.sh" boot extra
expect_usage_error "run resume 拒绝多余快照名" "$FIXTURE/scripts/run.sh" resume one two
expect_usage_error "smoke 拒绝未知参数" "$FIXTURE/scripts/smoke.sh" unknown
expect_usage_error "smoke --tap 拒绝额外参数" "$FIXTURE/scripts/smoke.sh" --tap extra

[[ ! -e "$CALLS" ]] || fail "帮助或参数错误调用了 ADB/QMP"
[[ ! -e "$FIXTURE/images" ]] || fail "帮助或参数错误创建了 images/证据目录"
pass "帮助与参数错误未调用 ADB/QMP、未创建 images/证据目录"

# bundled 与 PATH 均无 adb 时，smoke 必须先失败，不得创建证据或进入 up/VM/QMP。
mkdir -p "$FIXTURE/no-adb-bin"
ln -s /usr/bin/dirname "$FIXTURE/no-adb-bin/dirname"
mv "$FIXTURE/tools/platform-tools/adb" "$FIXTURE/tools/platform-tools/adb.disabled"
mv "$FIXTURE/scripts/up.sh" "$FIXTURE/scripts/up.sh.real"
cat >"$FIXTURE/scripts/up.sh" <<'EOF'
#!/usr/bin/env bash
printf 'up.sh %s\n' "$*" >>"$CALLS"
exit 0
EOF
chmod +x "$FIXTURE/scripts/up.sh"
if PATH="$FIXTURE/no-adb-bin" /bin/bash "$FIXTURE/scripts/smoke.sh" >"$TMP_ROOT/missing-adb.out" 2>&1; then
  rc=0
else
  rc=$?
fi
mv "$FIXTURE/scripts/up.sh.real" "$FIXTURE/scripts/up.sh"
mv "$FIXTURE/tools/platform-tools/adb.disabled" "$FIXTURE/tools/platform-tools/adb"
[[ "$rc" -eq 1 ]] || fail "smoke 缺少 ADB：期望退出码 1，实际 $rc"
output="$(cat "$TMP_ROOT/missing-adb.out")"
assert_output "$output" "FAIL: 未找到可执行的 adb" "smoke 缺少 ADB"
[[ ! -e "$CALLS" ]] || fail "smoke 缺少 ADB 时调用了 up/ADB/QMP"
[[ ! -e "$FIXTURE/images" ]] || fail "smoke 缺少 ADB 时创建了 images/证据目录"
pass "smoke 缺少 ADB 前置失败且未调用 up/ADB/QMP、未创建证据目录"

# run.sh 使用真实分派，仅 ADB 由 stub 替代。
: >"$CALLS"
output="$(PATH="$FIXTURE/stub-bin:/usr/bin:/bin" bash "$FIXTURE/scripts/run.sh" adb 2>&1)" \
  || fail "run.sh adb 分派失败：$output"
assert_log "adb connect 127.0.0.1:15555" "run.sh adb"
assert_log "adb -s 127.0.0.1:15555 shell getprop sys.boot_completed" "run.sh adb"
pass "run.sh adb 分派到既有 ADB 基元"

output="$(PATH="$FIXTURE/stub-bin:/usr/bin:/bin" bash "$FIXTURE/scripts/run.sh" stop 2>&1)" \
  || fail "run.sh stop 分派失败：$output"
assert_output "$output" "已停止" "run.sh stop"
pass "run.sh stop 在伪仓库安全分派"

# up.sh 使用真实分派；QEMU 基元替换为记录参数与 loadvm 环境的 stub。
cat >"$FIXTURE/scripts/run.sh" <<'EOF'
#!/usr/bin/env bash
printf 'run.sh %s loadvm=%s\n' "$*" "${REKINDLE_LOADVM:-}" >>"$CALLS"
exit 0
EOF
chmod +x "$FIXTURE/scripts/run.sh"

: >"$CALLS"
output="$(REKINDLE_SNAP=fixture-snapshot PATH="$FIXTURE/stub-bin:/usr/bin:/bin" bash "$FIXTURE/scripts/up.sh" resume 2>&1)" \
  || fail "up.sh resume 分派失败：$output"
assert_output "$output" "OK · 主界面在线" "up.sh resume"
assert_log "run.sh boot loadvm=fixture-snapshot" "up.sh resume"
assert_log "run.sh shot loadvm=" "up.sh resume"
pass "up.sh resume 复用 run.sh boot/shot 并传递既有快照环境变量"

# smoke.sh 的 VM、ADB 和 QMP 均为伪实现；断言默认与 --tap 的真实参数分派。
mkdir -p "$FIXTURE/images"
printf '%s\n' "$$" >"$FIXTURE/images/m1-qemu.pid"

: >"$CALLS"
output="$(PATH="$FIXTURE/stub-bin:/usr/bin:/bin" bash "$FIXTURE/scripts/smoke.sh" 2>&1)" \
  || fail "smoke.sh 默认分派失败：$output"
assert_output "$output" "SMOKE PASS · 6 项全绿" "smoke.sh"
[[ "$(cat "$CALLS")" != *"python3"* ]] || fail "smoke.sh 默认路径意外调用 QMP"
pass "smoke.sh 默认路径完成六项伪冒烟且不调用 QMP"

: >"$CALLS"
output="$(PATH="$FIXTURE/stub-bin:/usr/bin:/bin" bash "$FIXTURE/scripts/smoke.sh" --tap 2>&1)" \
  || fail "smoke.sh --tap 分派失败：$output"
assert_output "$output" "SMOKE PASS · 7 项全绿" "smoke.sh --tap"
assert_log "w10-qmp-test.py tap 16252 26443" "smoke.sh --tap"
pass "smoke.sh --tap 追加既有 QMP tap 分派"

echo "CLI ARGS PASS · ${PASS} 项 · 无真实 ADB/QEMU/VM"
