#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
dir=$(mktemp -d /tmp/pfatt-preflight.XXXXXXXX)
logdir=/var/log/pfatt-tests
mkdir -p "$logdir"
logfile=$logdir/$(basename "$dir").log
trap 'rm -rf "$dir" "$logfile"' 0

ont_mac=02:00:00:00:00:01
rg_mac=02:00:00:00:00:02
gw_mac=02:00:00:00:00:03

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
    conflict|partial|logoff-conflict) count=3 ;;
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
    logoff-conflict) echo '  Name: eaplogoff Type: bpf ID: 00000003 Num hooks: 2' ;;
    partial) echo '  Name: vlan0 Type: vlan ID: 00000003 Num hooks: 1' ;;
esac
EOF
cat > "$dir/php" <<'EOF'
#!/bin/sh
echo "php $*" >> "$TRACE"
EOF
cat > "$dir/ifconfig" <<EOF
#!/bin/sh
echo "ifconfig \$*" >> "\$TRACE"
if [ "\$1" = -a ]; then
    cat <<OUT
ont0: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500
	options=81249b<RXCSUM,TXCSUM,VLAN_MTU,VLAN_HWTAGGING,VLAN_HWCSUM,LRO,WOL_MAGIC,VLAN_HWFILTER,VLAN_HWTSO>
	ether $ont_mac
	status: active
rg0: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500
	options=81249b<RXCSUM,TXCSUM,VLAN_MTU,VLAN_HWTAGGING,VLAN_HWCSUM,LRO,WOL_MAGIC,VLAN_HWFILTER,VLAN_HWTSO>
	ether $rg_mac
	status: active
OUT
    exit 0
fi
iface=\$1
if [ "\$1" = -m ]; then
    iface=\$2
fi
case \$iface in
    ont0) mac=$ont_mac ;;
    rg0) mac=$rg_mac ;;
    *) exit 1 ;;
esac
if [ \$# -eq 1 ] || [ "\$1" = -m ]; then
    printf '%s: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500\n' "\$iface"
    printf '\toptions=81249b<RXCSUM,TXCSUM,VLAN_MTU,VLAN_HWTAGGING,VLAN_HWCSUM,LRO,WOL_MAGIC,VLAN_HWFILTER,VLAN_HWTSO>\n'
    printf '\tether %s\n' "\$mac"
    printf '\tstatus: active\n'
fi
EOF
cat > "$dir/tcpdump" <<'EOF'
#!/bin/sh
echo "tcpdump $*" >> "$TRACE"
exit 0
EOF
cat > "$dir/config.xml" <<'EOF'
<interfaces>
  <lan>
    <if>lan0</if>
  </lan>
</interfaces>
EOF
cat > "$dir/kldstat" <<'EOF'
#!/bin/sh
echo "kldstat $*" >> "$TRACE"
exit 0
EOF
cat > "$dir/kldload" <<'EOF'
#!/bin/sh
echo "kldload $*" >> "$TRACE"
exit 0
EOF
chmod +x "$dir/ngctl" "$dir/php" "$dir/ifconfig" "$dir/tcpdump" "$dir/kldstat" "$dir/kldload"

cat > "$dir/pfatt.conf" <<EOF
ONT_HWADDR=$ont_mac
RG_HWADDR=$rg_mac
RG_ETHER_ADDR=$gw_mac
LOG=$logfile
EOF

sed -e "s|/usr/sbin/ngctl|$dir/ngctl|g" \
    -e "s|/usr/local/bin/php|$dir/php|g" \
    -e "s|/sbin/ifconfig|$dir/ifconfig|g" \
    -e "s|/usr/sbin/tcpdump|$dir/tcpdump|g" \
    -e "s|/sbin/kldstat|$dir/kldstat|g" \
    -e "s|/sbin/kldload|$dir/kldload|g" \
    -e "s|^CONF=/conf/pfatt.conf|CONF=$dir/pfatt.conf|" \
    -e "s|^CONFIG_XML=/conf/config.xml|CONFIG_XML=$dir/config.xml|" \
    -e "s|^LOG=/var/log/pfatt.log|LOG=$logfile|" \
    -e "s|^CARRIER_TIMEOUT=10|CARRIER_TIMEOUT=1|" \
    -e "s|^LINK_WAIT=60|LINK_WAIT=1|" \
    "$root/bin/pfatt.sh" > "$dir/pfatt.sh"

for scenario in conflict logoff-conflict partial busy wrongtype failed malformed truncated; do
    : > "$dir/trace"
    : > "$logfile"
    if SCENARIO=$scenario TRACE=$dir/trace sh "$dir/pfatt.sh" > "$dir/output" 2>&1; then
        printf 'FAIL: %s unexpectedly succeeded\n' "$scenario" >&2
        exit 1
    fi
    if grep -q 'php ' "$dir/trace" || grep -q 'ngctl mkpeer' "$dir/trace" ||
        grep -q 'ifconfig ont0 promisc' "$dir/trace"; then
        printf 'FAIL: %s made changes after preflight\n' "$scenario" >&2
        cat "$dir/trace" >&2
        exit 1
    fi
    if ! grep -q 'ngctl list' "$dir/trace"; then
        printf 'FAIL: %s did not inspect netgraph\n' "$scenario" >&2
        exit 1
    fi
    if ! grep -q 'no network changes made' "$logfile"; then
        printf 'FAIL: %s did not report the failure to the log\n' "$scenario" >&2
        cat "$dir/output" >&2
        cat "$logfile" >&2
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
        cat "$dir/trace" >&2
        cat "$dir/output" >&2
        cat "$logfile" >&2
        exit 1
    fi
    printf 'PASS: %s setup proceeds\n' "$scenario"
done
