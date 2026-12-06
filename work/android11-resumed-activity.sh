# Read Android 11's top-resumed record without dumping every window under the
# global WM lock. A stack's top activity is only a search hint.
r11_resumed_in_package() {
    dumpsys -t 3 activity -p "$1" activities | awk '$1 == "ResumedActivity:" {
        sub(/ResumedActivity:/, "mResumedActivity:"); print
    }'
}

r11_resumed_activity() {
    local target="$1" resumed candidate candidates
    resumed=$(r11_resumed_in_package "$target")
    if [ -z "$resumed" ]; then
        candidates=$(cmd activity stack list | sed -n 's/.*topActivity=ComponentInfo{\([a-zA-Z0-9_.]*\)\/.*/\1/p' |
            awk '!seen[$0]++ && ++n <= 4')
        for candidate in $candidates; do
            [ "$candidate" != "$target" ] || continue
            resumed=$(r11_resumed_in_package "$candidate")
            [ -z "$resumed" ] || break
        done
    fi
    [ -n "$resumed" ] && printf '%s\n' "$resumed"
}
