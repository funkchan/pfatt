#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
dir=$(mktemp -d /tmp/pfatt-preflight.XXXXXXXX)
trap 'rm -f "$dir/ngctl" "$dir/php" "$dir/ifconfig" "$dir/pfatt.sh" "$dir/pfatt.log" "$dir/trace" "$dir/output"; rmdir "$dir"' 0

cat > "$dir/ngctl" <<'EOF'
#!/bin/sh
echo "ngctl $*" >> "$TRACE"
if [ "$1" != list ]; then
    exit 0
fi
case "$SCENARIO" in
    failed) echo 'mock ngctl failure' >&2; exit 1 ;;
    malformed) echo 'unexpected output'; exit 0 ;;
    truncated) echo 'There are 2 total nodes:'; exit 0 ;;
    absent)
        echo 'There are 1 total nodes:'
        echo '  Name: <unnamed> Type: socket ID: 00000001 Num hooks: 0'
        exit 0
        ;;
esac
case "$SCENARIO" in
    conflict|partial) count=3 ;;
    *) count=2 ;;
esac
echo "There are $count total nodes:"
echo "  Name: ont0 Type: ether ID: 00000001 Num hooks: 0"
case "$SCENARIO" in
    busy) echo '  Name: rg0 Type: ether ID: 00000002 Num hooks: 1' ;;
    wrongtype) echo '  Name: rg0 Type: vlan ID: 00000002 Num hooks: 0' ;;
    *) echo '  Name: rg0 Type: ether ID: 00000002 Num hooks: 0' ;;
esac
case "$SCENARIO" in
    conflict) echo '  Name: o2m Type: one2many ID: 00000003 Num hooks: 3' ;;
    partial) echo '  Name: vlan0 Type: vlan ID: 00000003 Num hooks: 1' ;;
esac
EOF
cat > "$dir/php" <<'EOF'
#!/bin/sh
echo "php $*" >> "$TRACE"
EOF
cat > "$dir/ifconfig" <<'EOF'
#!/bin/sh
echo "ifconfig $*" >> "$TRACE"
EOF
chmod +x "$dir/ngctl" "$dir/php" "$dir/ifconfig"

sed -e "s|/usr/sbin/ngctl|$dir/ngctl|g" \
    -e "s|/usr/local/bin/php|$dir/php|g" \
    -e "s|/sbin/ifconfig|$dir/ifconfig|g" \
    -e "s|^LOG=/var/log/pfatt.log|LOG=$dir/pfatt.log|" \
    -e "s|^ONT_IF='xx0'|ONT_IF='ont0'|" \
    -e "s|^RG_IF='xx1'|RG_IF='rg0'|" \
    "$root/bin/pfatt.sh" > "$dir/pfatt.sh"

for scenario in conflict partial busy wrongtype failed malformed truncated; do
    : > "$dir/trace"
    : > "$dir/pfatt.log"
    if SCENARIO=$scenario TRACE=$dir/trace sh "$dir/pfatt.sh" > "$dir/output" 2>&1; then
        printf 'FAIL: %s unexpectedly succeeded\n' "$scenario" >&2
        exit 1
    fi
    if [ "$(cat "$dir/trace")" != 'ngctl list' ]; then
        printf 'FAIL: %s made changes after preflight\n' "$scenario" >&2
        exit 1
    fi
    if ! grep -q 'no network changes made' "$dir/output" || ! grep -q 'no network changes made' "$dir/pfatt.log"; then
        printf 'FAIL: %s did not report the failure to stderr and log\n' "$scenario" >&2
        exit 1
    fi
    printf 'PASS: %s stops before changes\n' "$scenario"
done

for scenario in clean absent; do
    : > "$dir/trace"
    SCENARIO=$scenario TRACE=$dir/trace sh "$dir/pfatt.sh" > "$dir/output" 2>&1
    if ! grep -q '^php ' "$dir/trace" || ! grep -q '^ngctl mkpeer ont0:' "$dir/trace" ||
        ! grep -q '^ifconfig ont0 up$' "$dir/trace"; then
        printf 'FAIL: %s setup did not proceed\n' "$scenario" >&2
        exit 1
    fi
    printf 'PASS: %s setup proceeds\n' "$scenario"
done
