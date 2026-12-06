# Emit the Android app process launched by zygote. Native children may inherit
# the same argv[0] as their parent. Fail closed across ambiguous app restarts.
r11_game_pid() {
    local pid parent key value rest parent_name selected=""
    if [ "$1" != com.netease.dhxy.qihoo ]; then pidof "$1"; return; fi
    for pid in $(pidof "$1"); do
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        parent=""
        while read -r key value rest; do
            if [ "$key" = "PPid:" ]; then parent="$value"; break; fi
        done < "/proc/$pid/status" 2>/dev/null
        case "$parent" in ''|*[!0-9]*) continue ;; esac
        IFS= read -r -d '' parent_name < "/proc/$parent/cmdline" 2>/dev/null || continue
        case "$parent_name" in zygote|zygote32|zygote64) ;; *) continue ;; esac
        [ -z "$selected" ] || return 1
        selected="$pid"
    done
    [ -n "$selected" ] && printf '%s\n' "$selected"
}
