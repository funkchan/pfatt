#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
dir=$(mktemp -d /tmp/pfatt.XXXXXXXX)
logdir=/var/log/pfatt-tests
mkdir -p "$logdir"
logfile=$logdir/$(basename "$dir").log
trap 'rm -rf "$dir" "$logfile"' 0

ont_mac=02:00:00:00:00:01
rg_mac=02:00:00:00:00:02
gw_mac=02:00:00:00:00:03
ont_mac_upper=02:00:00:00:00:01
rg_mac_upper=02:00:00:00:00:02

# Use a distinct upper-case form without relying on locale tools in the stub.
ont_mac_upper=02:00:00:00:00:0A
rg_mac_upper=02:00:00:00:00:0B
ont_mac=02:00:00:00:00:0a
rg_mac=02:00:00:00:00:0b
gw_mac=02:00:00:00:00:0c

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    if [ -f "$dir/output" ]; then cat "$dir/output" >&2; fi
    if [ -f "$dir/trace" ]; then printf 'trace:\n' >&2; cat "$dir/trace" >&2; fi
    if [ -f "$logfile" ]; then printf 'log:\n' >&2; cat "$logfile" >&2; fi
    exit 1
}

pass() {
    printf 'PASS: %s\n' "$1"
}

cat > "$dir/ifconfig" <<EOF
#!/bin/sh
echo "ifconfig \$*" >> "\$TRACE"
scenario=\${IFCONFIG_SCENARIO:-default}
ont_opts=\${ONT_OPTS:-options=81249b<RXCSUM,TXCSUM,VLAN_MTU,VLAN_HWTAGGING,VLAN_HWCSUM,VLAN_HWFILTER,VLAN_HWTSO>}
rg_opts=\${RG_OPTS:-options=81249b<RXCSUM,TXCSUM,VLAN_MTU,VLAN_HWTAGGING,VLAN_HWCSUM,VLAN_HWFILTER,VLAN_HWTSO>}
ont_mac=$ont_mac
rg_mac=$rg_mac
gw_mac=$gw_mac

emit_iface() {
    name=\$1
    mac=\$2
    opts=\$3
    printf '%s: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500\n' "\$name"
    printf '\t%s\n' "\$opts"
    printf '\tcapabilities=%s\n' "\${opts#options=}"
    printf '\tether %s\n' "\$mac"
    printf '\tstatus: active\n'
}

if [ "\$1" = -a ]; then
    case \$scenario in
        missing-ont)
            emit_iface rg0 "\$rg_mac" "\$rg_opts"
            ;;
        duplicate-ont|override)
            emit_iface ont0 "\$ont_mac" "\$ont_opts"
            emit_iface ont1 "\$ont_mac" "\$ont_opts"
            emit_iface rg0 "\$rg_mac" "\$rg_opts"
            ;;
        mixed-case)
            emit_iface ont0 $ont_mac_upper "\$ont_opts"
            emit_iface rg0 $rg_mac_upper "\$rg_opts"
            ;;
        *)
            emit_iface ont0 "\$ont_mac" "\$ont_opts"
            emit_iface rg0 "\$rg_mac" "\$rg_opts"
            ;;
    esac
    exit 0
fi

iface=\$1
if [ "\$1" = -m ]; then
    iface=\$2
fi
if [ "\$iface" = ngeth0 ]; then
    printf 'ngeth0: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500\n'
    printf '\tether %s\n' "\$gw_mac"
    printf '\tinet ngeth0-address\n'
    exit 0
fi

mac=
opts=
case \$iface in
    ont0|ont1)
        mac=\$ont_mac
        opts=\$ont_opts
        if [ "\$scenario" = mixed-case ] && [ "\$iface" = ont0 ]; then
            mac=$ont_mac_upper
        fi
        ;;
    rg0)
        mac=\$rg_mac
        opts=\$rg_opts
        if [ "\$scenario" = mixed-case ]; then
            mac=$rg_mac_upper
        fi
        ;;
    *)
        exit 1
        ;;
esac
if [ "\$scenario" = missing-ont ] && [ "\$iface" != rg0 ]; then
    exit 1
fi
if [ \$# -eq 1 ] || [ "\$1" = -m ]; then
    emit_iface "\$iface" "\$mac" "\$opts"
fi
EOF

cat > "$dir/ngctl" <<'EOF'
#!/bin/sh
echo "ngctl $*" >> "$TRACE"
case "$1" in
    list)
        if [ "${NGCTL_SCENARIO:-}" = conflict ]; then
            echo 'There are 3 total nodes:'
            echo '  Name: ont0 Type: ether ID: 00000001 Num hooks: 0'
            echo '  Name: rg0 Type: ether ID: 00000002 Num hooks: 0'
            echo '  Name: o2m Type: one2many ID: 00000003 Num hooks: 3'
        else
            echo 'There are 2 total nodes:'
            echo '  Name: ont0 Type: ether ID: 00000001 Num hooks: 0'
            echo '  Name: rg0 Type: ether ID: 00000002 Num hooks: 0'
        fi
        ;;
    show)
        printf 'show %s\n' "$2"
        printf '  Local hook      Peer name       Peer type    Peer ID         Peer hook\n'
        ;;
    *) exit 0 ;;
esac
EOF
cat > "$dir/php" <<'EOF'
#!/bin/sh
echo "php $*" >> "$TRACE"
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
chmod +x "$dir/ngctl" "$dir/php" "$dir/ifconfig" "$dir/tcpdump"

sed -e "s|/usr/sbin/ngctl|$dir/ngctl|g" \
    -e "s|/usr/local/bin/php|$dir/php|g" \
    -e "s|/sbin/ifconfig|$dir/ifconfig|g" \
    -e "s|/usr/sbin/tcpdump|$dir/tcpdump|g" \
    -e "s|^CONF=/conf/pfatt.conf|CONF=$dir/pfatt.conf|" \
    -e "s|^CONFIG_XML=/conf/config.xml|CONFIG_XML=$dir/config.xml|" \
    -e "s|^LOG=/var/log/pfatt.log|LOG=$logfile|" \
    -e "s|^CARRIER_TIMEOUT=10|CARRIER_TIMEOUT=1|" \
    -e "s|^LINK_WAIT=60|LINK_WAIT=1|" \
    "$root/bin/pfatt.sh" > "$dir/pfatt.sh"

write_config() {
    cat > "$dir/pfatt.conf" <<EOF
ONT_HWADDR=${1:-$ont_mac}
RG_HWADDR=${2:-$rg_mac}
RG_ETHER_ADDR=${3:-$gw_mac}
LOG=$logfile
EOF
    if [ "${4:-}" ]; then
        printf '%s\n' "$4" >> "$dir/pfatt.conf"
    fi
}

run_script() {
    : > "$dir/trace"
    : > "$logfile"
    : > "$dir/output"
    TRACE=$dir/trace IFCONFIG_SCENARIO=${IFCONFIG_SCENARIO:-default} \
        NGCTL_SCENARIO=${NGCTL_SCENARIO:-} ONT_OPTS=${ONT_OPTS:-} \
        sh "$dir/pfatt.sh" "$@" > "$dir/output" 2>&1
}

# MAC lookup is case-insensitive.
write_config "$ont_mac_upper" "$rg_mac_upper"
IFCONFIG_SCENARIO=mixed-case
if ! run_script; then
    fail 'case-insensitive MAC lookup'
fi
grep -q '^ngctl mkpeer ont0:' "$dir/trace" || fail 'case-insensitive MAC lookup did not select ont0'
grep -q '^ngctl mkpeer rg0:' "$dir/trace" || fail 'case-insensitive MAC lookup did not select rg0'
pass 'MAC lookup is case-insensitive'
IFCONFIG_SCENARIO=default

# Missing MAC now triggers boot auto-detect. With no EAPOL fixture here,
# detect must fail and must not build netgraph.
write_config
IFCONFIG_SCENARIO=missing-ont
if run_script; then
    fail 'missing MAC unexpectedly succeeded'
fi
grep -q 'auto-detect: saved ONT MAC is not present on any NIC' "$logfile" ||
    fail 'missing MAC did not trigger auto-detect'
grep -q 'php ' "$dir/trace" && fail 'missing MAC made changes'
grep -q 'ngctl mkpeer' "$dir/trace" && fail 'missing MAC built netgraph'
pass 'missing MAC triggers auto-detect and fails without netgraph'
IFCONFIG_SCENARIO=default

# Duplicate MAC.
write_config
IFCONFIG_SCENARIO=duplicate-ont
if run_script; then
    fail 'duplicate MAC unexpectedly succeeded'
fi
grep -q 'multiple interfaces found for ONT MAC' "$dir/output" ||
    grep -q 'multiple interfaces found for ONT MAC' "$logfile" ||
    fail 'duplicate MAC did not report a clear error'
pass 'duplicate MAC fails clearly'
IFCONFIG_SCENARIO=default

# Both roles must not resolve to the same interface.
write_config "$ont_mac" "$rg_mac" "$gw_mac" 'ONT_IF=ont0
RG_IF=ont0'
if run_script; then
    fail 'same interface unexpectedly succeeded'
fi
grep -Eq 'same interface|does not match the configured MAC' "$dir/output" ||
    fail 'same interface did not fail clearly'
pass 'ONT and RG resolving to the same interface fails clearly'

# Config validation: missing file now triggers boot auto-detect.
rm -f "$dir/pfatt.conf"
if run_script; then
    fail 'missing config unexpectedly succeeded'
fi
grep -q 'auto-detect: config file is missing' "$logfile" ||
    fail 'missing config did not trigger auto-detect'
grep -q 'php ' "$dir/trace" && fail 'missing config built netgraph'
pass 'missing config triggers auto-detect and fails without netgraph'

# Config validation: invalid MAC / placeholders.
write_config 'xx:xx:xx:xx:xx:xx' "$rg_mac" "$gw_mac"
if run_script; then
    fail 'placeholder MAC unexpectedly succeeded'
fi
grep -q 'ONT_HWADDR is not a valid MAC address' "$dir/output" || fail 'invalid MAC did not fail clearly'
pass 'invalid MAC fails clearly'

# Config validation: missing required key.
cat > "$dir/pfatt.conf" <<EOF
RG_HWADDR=$rg_mac
RG_ETHER_ADDR=$gw_mac
LOG=$logfile
EOF
if run_script; then
    fail 'missing ONT_HWADDR unexpectedly succeeded'
fi
grep -q 'ONT_HWADDR is required' "$dir/output" || fail 'missing key did not fail clearly'
pass 'missing required key fails clearly'

# Override wins over MAC lookup, including when the MAC is duplicated.
write_config "$ont_mac" "$rg_mac" "$gw_mac" 'ONT_IF=ont1'
IFCONFIG_SCENARIO=override
if ! run_script; then
    fail 'override precedence'
fi
grep -q '^ngctl mkpeer ont1:' "$dir/trace" || fail 'override did not use ont1'
grep -q '^ngctl mkpeer ont0:' "$dir/trace" && fail 'override still used MAC lookup interface ont0'
pass 'explicit interface override wins over MAC lookup'
IFCONFIG_SCENARIO=default

# Dry-run prints commands and does not execute setup.
write_config
if ! run_script --dry-run; then
    fail 'dry-run'
fi
grep -q 'php -r pfSense_ngctl_attach' "$dir/output" || fail 'dry-run did not print php attach'
grep -q 'ngctl mkpeer ont0: one2many lower one' "$dir/output" || fail 'dry-run did not print netgraph build'
grep -q 'ngctl msg vlan0: addfilter { vlan=0 hook="vlan0" }' "$dir/output" || fail 'dry-run did not print vlan0 filter'
grep -q 'ifconfig ont0 up' "$dir/output" || fail 'dry-run did not print interface up'
grep -q '^php ' "$dir/trace" && fail 'dry-run executed php'
grep -q 'ngctl mkpeer' "$dir/trace" && fail 'dry-run executed ngctl mkpeer'
grep -q 'ifconfig ont0 up' "$dir/trace" && fail 'dry-run brought an interface up'
pass 'dry-run prints commands without running them'

# Preflight conflict still stops before changes.
write_config
NGCTL_SCENARIO=conflict
if run_script; then
    fail 'preflight conflict unexpectedly succeeded'
fi
grep -q 'Conflicting netgraph node: o2m' "$logfile" || fail 'preflight conflict was not logged'
grep -q 'php ' "$dir/trace" && fail 'preflight conflict made changes'
grep -q 'ifconfig ont0 promisc' "$dir/trace" && fail 'preflight conflict changed interface flags'
pass 'preflight conflict stops before changes'
NGCTL_SCENARIO=

# Capability-aware flags: only reported vlanhw caps are cleared.
write_config
ONT_OPTS='options=481249b<RXCSUM,TXCSUM,VLAN_MTU,VLAN_HWTAGGING>'
if ! run_script; then
    fail 'capability-aware flags with only VLAN_HWTAGGING'
fi
grep -q '^ifconfig ont0 promisc -vlanhwtag$' "$dir/trace" || fail 'did not clear only VLAN_HWTAGGING'
grep -q -- '-vlanhwfilter' "$dir/trace" && fail 'cleared vlanhwfilter that the NIC did not report'
grep -q -- '-vlanhwtso' "$dir/trace" && fail 'cleared vlanhwtso that the NIC did not report'
grep -q 'applying promisc -vlanhwtag on ont0' "$logfile" || fail 'did not log applied flags'
pass 'capability-aware flags clear only reported VLAN_HWTAGGING'
ONT_OPTS=

write_config
ONT_OPTS='options=80008<RXCSUM,TXCSUM>'
if ! run_script; then
    fail 'capability-aware flags with no vlanhw caps'
fi
grep -q '^ifconfig ont0 promisc$' "$dir/trace" || fail 'NIC without vlanhw caps did not get plain promisc'
grep -q -- '-vlanhw' "$dir/trace" && fail 'cleared vlanhw flags on a NIC that reported none'
pass 'capability-aware flags leave unsupported vlanhw caps alone'
ONT_OPTS=

write_config
if ! run_script; then
    fail 'capability-aware flags with all vlanhw caps'
fi
grep -q '^ifconfig ont0 promisc -vlanhwtag -vlanhwfilter -vlanhwtso$' "$dir/trace" ||
    fail 'did not clear every reported vlanhw cap'
pass 'capability-aware flags clear every reported vlanhw cap'

# Status shows list, hooks, and ngeth0.
write_config
if ! run_script --status; then
    fail 'status'
fi
grep -q '=== ngctl list ===' "$dir/output" || fail 'status missing ngctl list'
grep -q '=== o2m hooks ===' "$dir/output" || fail 'status missing o2m hooks'
grep -q '=== waneapfilter hooks ===' "$dir/output" || fail 'status missing waneapfilter hooks'
grep -q '=== laneapfilter hooks ===' "$dir/output" || fail 'status missing laneapfilter hooks'
grep -q '=== ngeth0 ===' "$dir/output" || fail 'status missing ngeth0'
grep -q 'inet ngeth0-address' "$dir/output" || fail 'status missing ngeth0 addresses'
pass 'status shows netgraph hooks and ngeth0 addresses'

# Reset requires --yes and warns that WAN drops.
write_config
if run_script --reset; then
    fail 'reset without --yes unexpectedly succeeded'
fi
grep -q 'drops WAN' "$dir/output" || fail 'reset did not warn that WAN drops'
grep -q 'requires --yes' "$dir/output" || fail 'reset did not require --yes'
grep -q 'ngctl shutdown' "$dir/trace" && fail 'reset without --yes tore down nodes'
pass 'reset requires --yes and warns that WAN drops'

if ! run_script --reset --yes; then
    fail 'reset --yes'
fi
printf '%s\n' \
    'ngctl shutdown waneapfilter:' \
    'ngctl shutdown laneapfilter:' \
    'ngctl shutdown ont0:' \
    'ngctl shutdown rg0:' \
    'ngctl shutdown o2m:' \
    'ngctl shutdown vlan0:' \
    'ngctl shutdown ngeth0:' > "$dir/expected"
grep 'ngctl shutdown' "$dir/trace" > "$dir/got"
diff -u "$dir/expected" "$dir/got" || fail 'reset order'
pass 'reset --yes tears down nodes in the historical order'
