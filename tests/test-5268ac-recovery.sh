#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
dir=$(mktemp -d /tmp/pfatt-recovery.XXXXXXXX)
trap 'rm -f "$dir/ngctl" "$dir/ping" "$dir/next" "$dir/monitor.sh" "$dir/log" "$dir/trace" "$dir/expected" "$dir/cycle" "$dir/hook" "$dir/wan" "$dir/lan"; rmdir "$dir"' 0

cat > "$dir/ngctl" <<'EOF'
#!/bin/sh
echo "$*" >> "$LAB/trace"
case "$1" in
    show) test -f "$LAB/hook" ;;
    connect)
        if [ "$SCENARIO" = connect-fails ]; then
            echo 'mock connect failure' >&2
            exit 1
        fi
        touch "$LAB/hook"
        ;;
    msg)
        case "$2" in
            waneapfilter:) side=wan ;;
            laneapfilter:) side=lan ;;
            *) exit 2 ;;
        esac
        if [ "$SCENARIO" = "$side-fails" ] || [ "$SCENARIO" = cleanup-fails ]; then
            echo "mock $side filter failure" >&2
            exit 1
        fi
        test -f "$LAB/hook" || exit 2
        touch "$LAB/$side"
        ;;
    rmhook)
        if [ "$SCENARIO" = cleanup-fails ]; then
            echo 'mock cleanup failure' >&2
            exit 1
        fi
        rm -f "$LAB/hook" "$LAB/wan" "$LAB/lan"
        ;;
    *) exit 2 ;;
esac
EOF
cat > "$dir/ping" <<'EOF'
#!/bin/sh
case "$SCENARIO:$(cat "$LAB/cycle")" in
    cycle:2|up:*) exit 0 ;;
    *) exit 1 ;;
esac
EOF
cat > "$dir/next" <<'EOF'
#!/bin/sh
cycle=$(cat "$LAB/cycle")
test "$cycle" -lt "$CYCLES" || exit 1
echo "$((cycle + 1))" > "$LAB/cycle"
EOF
chmod +x "$dir/ngctl" "$dir/ping" "$dir/next"

sed -e "s|/usr/sbin/ngctl|$dir/ngctl|g" \
    -e "s|/sbin/ping|$dir/ping|g" \
    -e "s|^LOG=/var/log/pfatt.log|LOG=$dir/log|" \
    -e "s|^    sleep .*|    if ! $dir/next; then break; fi|" \
    "$root/bin/pfatt-5268AC.sh" > "$dir/monitor.sh"

for scenario in cycle connect-fails wan-fails lan-fails cleanup-fails existing up; do
    rm -f "$dir/hook" "$dir/wan" "$dir/lan"
    : > "$dir/trace"
    : > "$dir/log"
    echo 1 > "$dir/cycle"
    cycles=2
    case "$scenario" in
        cycle) cycles=3 ;;
        existing|up) touch "$dir/hook" ;;
    esac
    LAB=$dir SCENARIO=$scenario CYCLES=$cycles sh "$dir/monitor.sh"

    show='show laneapfilter:eapout'
    connect='connect waneapfilter: laneapfilter: eapout eapout'
    wan='msg waneapfilter: setfilter { matchhook="eapout" ethertype=0x888e }'
    lan='msg laneapfilter: setfilter { matchhook="eapout" ethertype=0x888e }'
    remove='rmhook laneapfilter: eapout'
    case "$scenario" in
        cycle)
            printf '%s\n' "$show" "$connect" "$wan" "$lan" \
                "$show" "$remove" "$show" "$connect" "$wan" "$lan" > "$dir/expected"
            test -f "$dir/hook" && test -f "$dir/wan" && test -f "$dir/lan"
            test "$(grep -c 'OK!' "$dir/log")" -eq 3
            ;;
        connect-fails)
            printf '%s\n' "$show" "$connect" "$show" "$connect" > "$dir/expected"
            grep -q 'ERROR: EAP hook connection failed' "$dir/log"
            grep -q 'mock connect failure' "$dir/log"
            test ! -f "$dir/hook"
            ;;
        wan-fails|lan-fails)
            {
                for _attempt in 1 2; do
                    printf '%s\n' "$show" "$connect" "$wan"
                    if [ "$scenario" = lan-fails ]; then printf '%s\n' "$lan"; fi
                    printf '%s\n' "$remove"
                done
            } > "$dir/expected"
            test "$(grep -c 'ERROR: EAP filter restoration failed' "$dir/log")" -eq 2
            grep -q 'mock .* filter failure' "$dir/log"
            test ! -f "$dir/hook" && test ! -f "$dir/wan" && test ! -f "$dir/lan"
            ;;
        cleanup-fails)
            printf '%s\n' "$show" "$connect" "$wan" "$remove" "$show" > "$dir/expected"
            grep -q 'ERROR: EAP filter restoration failed' "$dir/log"
            grep -q 'ERROR: EAP hook cleanup failed; manual inspection required' "$dir/log"
            grep -q 'mock cleanup failure' "$dir/log"
            test -f "$dir/hook"
            ;;
        existing)
            printf '%s\n' "$show" "$show" > "$dir/expected"
            test -f "$dir/hook" && test ! -f "$dir/wan" && test ! -f "$dir/lan"
            ;;
        up)
            printf '%s\n' "$show" "$remove" "$show" > "$dir/expected"
            test ! -f "$dir/hook"
            ;;
    esac
    diff -u "$dir/expected" "$dir/trace"
    case "$scenario" in
        *-fails)
            if grep -q 'OK!' "$dir/log"; then
                echo "FAIL: $scenario reported success" >&2
                exit 1
            fi
            ;;
    esac
    printf 'PASS: %s\n' "$scenario"
done
