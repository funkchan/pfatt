#!/bin/sh
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
dir=$(mktemp -d /tmp/pfatt-detect.XXXXXXXX)
logdir=/var/log/pfatt-tests
mkdir -p "$logdir"
logfile=$logdir/$(basename "$dir").log
trap 'rm -rf "$dir" "$logfile"' 0
mkdir -p "$dir/state"

ont_mac=02:00:00:00:00:0a
rg_mac=02:00:00:00:00:0b
gw_mac=02:00:00:00:00:0c
lan_mac=02:00:00:00:00:0d
spare_mac=02:00:00:00:00:0e
extra_mac=02:00:00:00:00:0f
isp_mac=02:00:00:00:00:10

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    if [ -f "$dir/output" ]; then cat "$dir/output" >&2; fi
    if [ -f "$dir/trace" ]; then printf 'trace:\n' >&2; cat "$dir/trace" >&2; fi
    if [ -f "$logfile" ]; then printf 'log:\n' >&2; cat "$logfile" >&2; fi
    if [ -f "$dir/pfatt.conf" ]; then printf 'conf:\n' >&2; cat "$dir/pfatt.conf" >&2; fi
    exit 1
}

pass() {
    printf 'PASS: %s\n' "$1"
}

cat > "$dir/ifconfig" <<EOF
#!/bin/sh
echo "ifconfig \$*" >> "\$TRACE"
scenario=\${IFCONFIG_SCENARIO:-success}

emit() {
    name=\$1
    mac=\$2
    status=\$3
    addr=\$4
    addr6=\$5
    if [ "\$scenario" = admin-down ]; then
        if [ -f "$dir/state/up.\$name" ]; then
            status=active
        else
            status='no carrier'
        fi
    fi
    printf '%s: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500\n' "\$name"
    printf '\tether %s\n' "\$mac"
    if [ -n "\$addr" ]; then
        printf '\tinet %s\n' "\$addr"
    fi
    if [ -n "\$addr6" ]; then
        printf '\tinet6 %s\n' "\$addr6"
    fi
    printf '\tstatus: %s\n' "\$status"
}

if [ "\$1" = -a ]; then
    case \$scenario in
        assigned)
            emit lan0 $lan_mac active ''
            emit ont0 $ont_mac active ''
            emit rg0 $rg_mac active ''
            emit lo0 00:00:00:00:00:00 active ''
            ;;
        addressed)
            emit spare0 $spare_mac active addressed
            emit ont0 $ont_mac active ''
            emit rg0 $rg_mac active ''
            ;;
        multi-ont)
            emit ont0 $ont_mac active ''
            emit extra0 $extra_mac active ''
            emit rg0 $rg_mac active ''
            ;;
        no-carrier)
            emit ont0 $ont_mac 'no carrier' ''
            emit rg0 $rg_mac active ''
            emit spare0 $spare_mac active ''
            ;;
        missing-mac)
            emit spare0 $spare_mac active ''
            emit rg0 $rg_mac active ''
            ;;
        link-local)
            emit ont0 $ont_mac active '' 'fe80::1%ont0 prefixlen 64 scopeid 0x1'
            emit rg0 $rg_mac active '' 'fe80::2%rg0 prefixlen 64 scopeid 0x2'
            ;;
        global-v6)
            emit spare0 $spare_mac active '' '2001:db8::1 prefixlen 64'
            emit ont0 $ont_mac active ''
            emit rg0 $rg_mac active ''
            ;;
        admin-down)
            emit ont0 $ont_mac 'no carrier' ''
            emit rg0 $rg_mac 'no carrier' ''
            ;;
        bridge)
            emit lan0 $lan_mac active ''
            emit ont0 $ont_mac active ''
            emit rg0 $rg_mac active ''
            printf 'bridge0: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500\n'
            printf '\tmember: lan0 flags=143<LEARNING,DISCOVER,STP>\n'
            ;;
        lagg)
            emit lan0 $lan_mac active ''
            emit ont0 $ont_mac active ''
            emit rg0 $rg_mac active ''
            printf 'lagg0: flags=8843<UP,BROADCAST,RUNNING,SIMPLEX,MULTICAST> metric 0 mtu 1500\n'
            printf '\tlaggport: lan0 flags=1c<ACTIVE,COLLECTING,DISTRIBUTING>\n'
            ;;
        vlanparent)
            emit lan0 $lan_mac active ''
            emit ont0 $ont_mac active ''
            emit rg0 $rg_mac active ''
            ;;
        slow-link)
            emit ont0 $ont_mac 'no carrier' ''
            emit rg0 $rg_mac active ''
            ;;
        *)
            emit ont0 $ont_mac active ''
            emit rg0 $rg_mac active ''
            ;;
    esac
    exit 0
fi

if [ "\$2" = up ]; then
    : > "$dir/state/up.\$1"
    exit 0
fi

iface=\$1
if [ "\$1" = -m ]; then
    iface=\$2
fi
mac=
status=active
addr6=
case \$scenario:\$iface in
    *:ont0) mac=$ont_mac ;;
    *:rg0) mac=$rg_mac ;;
    *:lan0) mac=$lan_mac ;;
    *:spare0) mac=$spare_mac ;;
    *:extra0) mac=$extra_mac ;;
    *) exit 1 ;;
esac
if [ "\$scenario" = no-carrier ] && [ "\$iface" = ont0 ]; then
    status='no carrier'
fi
if [ "\$scenario" = slow-link ] && [ "\$iface" = ont0 ]; then
    countfile="$dir/state/slow.ont0"
    count=0
    if [ -f "\$countfile" ]; then
        count=\$(cat "\$countfile")
    fi
    count=\$((count + 1))
    printf '%s\n' "\$count" > "\$countfile"
    if [ "\$count" -lt 5 ]; then
        status='no carrier'
    fi
fi
if [ "\$scenario" = link-local ] && [ "\$iface" = ont0 ]; then
    addr6='fe80::1%ont0 prefixlen 64 scopeid 0x1'
fi
if [ "\$scenario" = link-local ] && [ "\$iface" = rg0 ]; then
    addr6='fe80::2%rg0 prefixlen 64 scopeid 0x2'
fi
if [ "\$scenario" = global-v6 ] && [ "\$iface" = spare0 ]; then
    addr6='2001:db8::1 prefixlen 64'
fi
if [ \$# -eq 1 ] || [ "\$1" = -m ]; then
    emit "\$iface" "\$mac" "\$status" '' "\$addr6"
fi
EOF

cat > "$dir/tcpdump" <<EOF
#!/bin/sh
echo "tcpdump \$*" >> "\$TRACE"
iface=
while [ \$# -gt 0 ]; do
    case \$1 in
        -i) iface=\$2; shift 2 ;;
        *) shift ;;
    esac
done
scenario=\${TCPDUMP_SCENARIO:-success}
case \$scenario:\$iface in
    success:rg0|assigned:rg0|addressed:rg0|multi-ont:rg0|no-carrier:rg0|missing-mac:rg0|link-local:rg0|global-v6:rg0|admin-down:rg0|bridge:rg0|lagg:rg0|vlanparent:rg0|positive:rg0|slow-link:rg0)
        printf '00:00:00.000000 %s > 01:80:c2:00:00:03, ethertype EAPOL (0x888e), length 60: EAPOL start\n' $gw_mac
        exit 0
        ;;
    success:ont0|assigned:ont0|addressed:ont0|link-local:ont0|global-v6:ont0|admin-down:ont0|bridge:ont0|lagg:ont0|vlanparent:ont0|positive:ont0|slow-link:ont0)
        printf '00:00:00.000000 %s > 01:80:c2:00:00:03, ethertype EAPOL (0x888e), length 60: EAP packet\n' $isp_mac
        exit 0
        ;;
    no-carrier:spare0|missing-mac:spare0)
        printf '00:00:00.000000 %s > 01:80:c2:00:00:03, ethertype EAPOL (0x888e), length 60: EAP packet\n' $isp_mac
        exit 0
        ;;
    leftover:rg0)
        printf '00:00:00.000000 %s > 01:80:c2:00:00:03, ethertype EAPOL (0x888e), length 60: EAPOL start\n' $gw_mac
        exit 0
        ;;
    multi-eapol:rg0|multi-eapol:ont0)
        printf '00:00:00.000000 %s > 01:80:c2:00:00:03, ethertype EAPOL (0x888e), length 60: EAPOL start\n' $gw_mac
        exit 0
        ;;
    hang:*)
        printf '%s\n' "\$\$" > "$dir/state/tcpdump.\$iface.pid"
        trap 'exit 0' TERM INT
        while :; do sleep 1; done
        ;;
    *)
        exit 0
        ;;
esac
EOF

cat > "$dir/ngctl" <<'EOF'
#!/bin/sh
echo "ngctl $*" >> "$TRACE"
if [ "$1" = list ]; then
    if [ "${NGCTL_SCENARIO:-}" = graph ]; then
        echo 'There are 3 total nodes:'
        echo '  Name: ont0 Type: ether ID: 00000001 Num hooks: 0'
        echo '  Name: rg0 Type: ether ID: 00000002 Num hooks: 0'
        echo '  Name: eaplogoff Type: bpf ID: 00000003 Num hooks: 2'
    else
        echo 'There are 2 total nodes:'
        echo '  Name: ont0 Type: ether ID: 00000001 Num hooks: 0'
        echo '  Name: rg0 Type: ether ID: 00000002 Num hooks: 0'
    fi
    exit 0
fi
exit 0
EOF
cat > "$dir/php" <<'EOF'
#!/bin/sh
echo "php $*" >> "$TRACE"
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
chmod +x "$dir/ifconfig" "$dir/tcpdump" "$dir/ngctl" "$dir/php" "$dir/kldstat" "$dir/kldload"

cat > "$dir/config.xml" <<'EOF'
<pfsense>
  <interfaces>
    <lan>
      <if>lan0</if>
    </lan>
    <opt1>
      <if>optspare</if>
    </opt1>
  </interfaces>
</pfsense>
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

run_script() {
    : > "$dir/trace"
    : > "$logfile"
    : > "$dir/output"
    TRACE=$dir/trace \
        IFCONFIG_SCENARIO=${IFCONFIG_SCENARIO:-success} \
        TCPDUMP_SCENARIO=${TCPDUMP_SCENARIO:-success} \
        NGCTL_SCENARIO=${NGCTL_SCENARIO:-} \
        sh "$dir/pfatt.sh" "$@" > "$dir/output" 2>&1
}

write_config() {
    cat > "$dir/pfatt.conf" <<EOF
ONT_HWADDR=${1:-$ont_mac}
RG_HWADDR=${2:-$rg_mac}
RG_ETHER_ADDR=${3:-$gw_mac}
LOG=$logfile
EOF
}

# Placeholders only in the shipped example.
if grep -E '([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}' "$root/bin/pfatt.conf.example"; then
    fail 'example config contains a real-looking MAC'
fi
grep -q 'ONT_HWADDR=xx:xx:xx:xx:xx:xx' "$root/bin/pfatt.conf.example" ||
    fail 'example config is missing placeholder MACs'
pass 'example config uses placeholders only'

# Assigned LAN port is never a candidate.
rm -f "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
IFCONFIG_SCENARIO=assigned
TCPDUMP_SCENARIO=assigned
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'assigned-port exclusion'
fi
grep -q 'exclude lan0: assigned to a pfSense interface' "$dir/output" ||
    fail 'assigned LAN was not logged as excluded'
grep -q 'exclude lo0: not a physical NIC' "$dir/output" ||
    fail 'loopback was not logged as excluded'
grep -q "ONT_HWADDR=$ont_mac" "$dir/pfatt.conf" || fail 'assigned scenario wrote the wrong ONT MAC'
grep -q "RG_HWADDR=$rg_mac" "$dir/pfatt.conf" || fail 'assigned scenario wrote the wrong RG MAC'
pass 'assigned ports are excluded from detect'
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=success

# Addressed port is excluded.
rm -f "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
IFCONFIG_SCENARIO=addressed
TCPDUMP_SCENARIO=addressed
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'addressed-port exclusion'
fi
grep -q 'exclude spare0: has an IPv4 address' "$dir/output" ||
    fail 'addressed port was not logged as excluded'
grep -q "ONT_HWADDR=$ont_mac" "$dir/pfatt.conf" || fail 'addressed scenario wrote the wrong ONT MAC'
pass 'addressed ports are excluded from detect'
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=success

# Detect preserves IGNORE_LOGOFF=0 when rewriting the config.
write_config
printf 'IGNORE_LOGOFF=0\n' >> "$dir/pfatt.conf"
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'detect preserve IGNORE_LOGOFF'
fi
grep -q 'IGNORE_LOGOFF=0' "$dir/pfatt.conf" || fail 'detect did not preserve IGNORE_LOGOFF=0'
pass 'detect preserves IGNORE_LOGOFF when rewriting config'

# Single RG plus one remaining ONT succeeds and writes a backup.
write_config
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'detect success'
fi
grep -q "ONT_HWADDR=$ont_mac" "$dir/pfatt.conf" || fail 'success did not write ONT_HWADDR'
grep -q "RG_HWADDR=$rg_mac" "$dir/pfatt.conf" || fail 'success did not write RG_HWADDR'
grep -q "RG_ETHER_ADDR=$gw_mac" "$dir/pfatt.conf" || fail 'success did not write RG_ETHER_ADDR'
grep -q 'IGNORE_LOGOFF=1' "$dir/pfatt.conf" || fail 'success did not write default IGNORE_LOGOFF'
test -f "$dir/pfatt.conf.bak" || fail 'backup was not written'
find "$dir/pfatt.conf" -perm 600 | grep -q . || fail 'config mode is not 600'
pass 'single RG plus ONT detect writes config and backup'

# Zero EAPOL ports fail and write nothing.
write_config
cp "$dir/pfatt.conf" "$dir/pfatt.conf.orig"
TCPDUMP_SCENARIO=none
if run_script --detect --yes --detect-timeout 2; then
    fail 'zero EAPOL unexpectedly succeeded'
fi
grep -q 'zero ports saw EAPOL' "$dir/output" || fail 'zero EAPOL did not fail clearly'
cmp -s "$dir/pfatt.conf" "$dir/pfatt.conf.orig" || fail 'zero EAPOL wrote a new config'
pass 'zero EAPOL ports fail without writing'
TCPDUMP_SCENARIO=success

# Multiple EAPOL ports fail and write nothing.
write_config
cp "$dir/pfatt.conf" "$dir/pfatt.conf.orig"
TCPDUMP_SCENARIO=multi-eapol
if run_script --detect --yes --detect-timeout 2; then
    fail 'multiple EAPOL unexpectedly succeeded'
fi
grep -q 'multiple EAPOL ports' "$dir/output" || fail 'multiple EAPOL did not fail clearly'
cmp -s "$dir/pfatt.conf" "$dir/pfatt.conf.orig" || fail 'multiple EAPOL wrote a new config'
pass 'multiple EAPOL ports fail without writing'
TCPDUMP_SCENARIO=success

# More than one remaining ONT candidate fails.
write_config
cp "$dir/pfatt.conf" "$dir/pfatt.conf.orig"
IFCONFIG_SCENARIO=multi-ont
TCPDUMP_SCENARIO=multi-ont
if run_script --detect --yes --detect-timeout 2; then
    fail 'multiple ONT candidates unexpectedly succeeded'
fi
grep -Eq 'ONT was not positively identified|expected exactly one remaining ONT candidate' "$dir/output" ||
    fail 'multiple ONT candidates did not fail clearly'
cmp -s "$dir/pfatt.conf" "$dir/pfatt.conf.orig" || fail 'multiple ONT candidates wrote a new config'
pass 'multiple ONT candidates fail without writing'
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=success

# Refuse detect while pfatt netgraph nodes exist.
write_config
NGCTL_SCENARIO=graph
if run_script --detect --yes --detect-timeout 2; then
    fail 'detect during active graph unexpectedly succeeded'
fi
grep -q 'pfatt netgraph nodes already exist' "$dir/output" ||
    fail 'detect did not refuse an active graph'
grep -q 'tcpdump ' "$dir/trace" && fail 'detect listened while graph was up'
pass 'detect refuses to run while pfatt netgraph nodes exist'
NGCTL_SCENARIO=

# Boot: missing saved MAC triggers auto-detect, writes config, then setup.
rm -f "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
write_config "$extra_mac" "$rg_mac" "$gw_mac"
IFCONFIG_SCENARIO=missing-mac
TCPDUMP_SCENARIO=missing-mac
if ! run_script; then
    fail 'missing-MAC boot trigger'
fi
grep -q 'auto-detect: saved ONT MAC is not present on any NIC' "$logfile" ||
    fail 'missing MAC did not trigger boot auto-detect'
grep -q "ONT_HWADDR=$spare_mac" "$dir/pfatt.conf" ||
    fail 'missing-MAC boot detect did not rewrite ONT_HWADDR'
test -f "$dir/pfatt.conf.bak" || fail 'missing-MAC boot detect did not write a backup'
grep -q '^php ' "$dir/trace" || fail 'missing-MAC boot detect did not continue to setup'
pass 'missing saved MAC triggers boot auto-detect'
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=success

# Boot: no carrier on the saved ONT port triggers auto-detect.
# After a cable move the old MAC is still present, but the old port has no link.
write_config
IFCONFIG_SCENARIO=no-carrier
TCPDUMP_SCENARIO=no-carrier
if ! run_script; then
    fail 'no-carrier boot trigger'
fi
grep -q 'auto-detect: saved ONT port has no carrier' "$logfile" ||
    fail 'no-carrier did not trigger boot auto-detect'
grep -q "ONT_HWADDR=$spare_mac" "$dir/pfatt.conf" ||
    fail 'no-carrier boot detect did not learn the new ONT MAC'
test -f "$dir/pfatt.conf.bak" || fail 'no-carrier boot detect did not write a backup'
pass 'no-carrier on a saved port triggers boot auto-detect'
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=success

# Link-local IPv6 must not exclude a candidate port.
rm -f "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
IFCONFIG_SCENARIO=link-local
TCPDUMP_SCENARIO=link-local
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'link-local candidate'
fi
grep -q 'exclude ont0: has a global or ULA IPv6 address' "$dir/output" &&
    fail 'link-local ont0 was excluded'
grep -q 'exclude rg0: has a global or ULA IPv6 address' "$dir/output" &&
    fail 'link-local rg0 was excluded'
grep -q "ONT_HWADDR=$ont_mac" "$dir/pfatt.conf" || fail 'link-local detect wrote the wrong ONT MAC'
pass 'link-local IPv6 ports stay detect candidates'
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=success

# Global IPv6 excludes a port.
rm -f "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
IFCONFIG_SCENARIO=global-v6
TCPDUMP_SCENARIO=global-v6
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'global v6 exclusion'
fi
grep -q 'exclude spare0: has a global or ULA IPv6 address' "$dir/output" ||
    fail 'global IPv6 port was not excluded'
grep -q "ONT_HWADDR=$ont_mac" "$dir/pfatt.conf" || fail 'global v6 scenario wrote the wrong ONT MAC'
pass 'global IPv6 ports are excluded from detect'
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=success

# Admin-down ports report no carrier until ifconfig up.
rm -f "$dir/state"/up.* "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
IFCONFIG_SCENARIO=admin-down
TCPDUMP_SCENARIO=admin-down
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'admin-down detect'
fi
grep -q 'bringing up unassigned port ont0' "$dir/output" ||
    fail 'admin-down detect did not bring ont0 up'
grep -q 'bringing up unassigned port rg0' "$dir/output" ||
    fail 'admin-down detect did not bring rg0 up'
grep -q '^ifconfig ont0 up$' "$dir/trace" || fail 'admin-down detect did not issue ifconfig ont0 up'
grep -q '^ifconfig rg0 up$' "$dir/trace" || fail 'admin-down detect did not issue ifconfig rg0 up'
grep -q "ONT_HWADDR=$ont_mac" "$dir/pfatt.conf" || fail 'admin-down detect wrote the wrong ONT MAC'
pass 'detect brings admin-down ports up before judging carrier'

write_config
rm -f "$dir/state"/up.*
IFCONFIG_SCENARIO=admin-down
TCPDUMP_SCENARIO=admin-down
if ! run_script; then
    fail 'admin-down boot'
fi
grep -q 'auto-detect:' "$logfile" && fail 'admin-down boot re-detected despite carrier after up'
grep -q 'bringing up unassigned port ont0' "$logfile" ||
    fail 'admin-down boot did not log bringing ont0 up'
grep -q '^php ' "$dir/trace" || fail 'admin-down boot did not continue with saved config'
pass 'boot brings admin-down saved ports up before the no-carrier check'
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=success

# Timed-out tcpdump processes must not be left running.
rm -f "$dir/state"/tcpdump.*.pid "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
TCPDUMP_SCENARIO=hang
if run_script --detect --yes --detect-timeout 2; then
    fail 'hanging tcpdump unexpectedly succeeded'
fi
for pidfile in "$dir/state"/tcpdump.*.pid; do
    test -f "$pidfile" || fail 'hanging tcpdump did not record a pid'
    pid=$(cat "$pidfile")
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        fail "tcpdump pid $pid was still running after the detect window"
    fi
done
pass 'tcpdump processes are gone after the detect timeout'
TCPDUMP_SCENARIO=success

write_xml() {
    cat > "$dir/config.xml" <<EOF
$1
EOF
}

# Bridge member is never a candidate.
write_xml '<interfaces><lan><if>lan0</if></lan></interfaces>
<bridges><bridged><members>lan0</members></bridged></bridges>'
rm -f "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
IFCONFIG_SCENARIO=bridge
TCPDUMP_SCENARIO=bridge
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'bridge member exclusion'
fi
grep -q 'exclude lan0:' "$dir/output" || fail 'bridge member was not excluded'
grep -q "ONT_HWADDR=$ont_mac" "$dir/pfatt.conf" || fail 'bridge scenario wrote the wrong ONT MAC'
pass 'bridge members are excluded from detect'

# Lagg member is never a candidate.
write_xml '<interfaces><lan><if>lan0</if></lan></interfaces>
<laggs><lagg><members>lan0</members></lagg></laggs>'
rm -f "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
IFCONFIG_SCENARIO=lagg
TCPDUMP_SCENARIO=lagg
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'lagg member exclusion'
fi
grep -q 'exclude lan0:' "$dir/output" || fail 'lagg member was not excluded'
pass 'lagg members are excluded from detect'

# Unassigned VLAN parent is never a candidate.
write_xml '<interfaces><lan><if>opt0</if></lan></interfaces>
<vlans><vlan><if>lan0</if><tag>100</tag><vlanif>lan0.100</vlanif></vlan></vlans>'
rm -f "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
IFCONFIG_SCENARIO=vlanparent
TCPDUMP_SCENARIO=vlanparent
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'vlan parent exclusion'
fi
grep -q 'exclude lan0:' "$dir/output" || fail 'unassigned VLAN parent was not excluded'
pass 'unassigned VLAN parents are excluded from detect'

# Empty assigned-interface parse is refused.
write_xml '<interfaces></interfaces>'
rm -f "$dir/pfatt.conf"
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=success
if run_script --detect --yes --detect-timeout 2; then
    fail 'empty parse unexpectedly succeeded'
fi
grep -q 'parsed zero assigned interfaces' "$dir/output" ||
    fail 'empty parse was not refused'
test ! -f "$dir/pfatt.conf" || fail 'empty parse wrote a config'
pass 'detect refuses an empty assigned-interface parse'

# Empty XML parse must refuse even when ifconfig shows a live bridge member.
write_xml '<interfaces></interfaces>'
rm -f "$dir/pfatt.conf"
IFCONFIG_SCENARIO=bridge
TCPDUMP_SCENARIO=bridge
if run_script --detect --yes --detect-timeout 2; then
    fail 'empty parse with live bridge member unexpectedly succeeded'
fi
grep -q 'parsed zero assigned interfaces' "$dir/output" ||
    fail 'empty parse with live bridge member was not refused'
test ! -f "$dir/pfatt.conf" || fail 'empty parse with live bridge member wrote a config'
pass 'detect refuses an empty XML parse even with a live bridge member'

# Restore a normal assigned LAN for later cases.
write_xml '<interfaces><lan><if>lan0</if></lan></interfaces>'

# Positive ONT evidence identifies the ONT without leftover fallback.
rm -f "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=positive
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'positive ONT evidence'
fi
grep -q 'positive ONT evidence on ont0' "$dir/output" ||
    fail 'positive ONT evidence was not logged'
grep -q "ONT_HWADDR=$ont_mac" "$dir/pfatt.conf" || fail 'positive ONT detect wrote the wrong MAC'
pass 'positive ONT evidence identifies the ONT port'

# Leftover fallback is refused at boot.
write_config
cp "$dir/pfatt.conf" "$dir/pfatt.conf.orig"
IFCONFIG_SCENARIO=no-carrier
TCPDUMP_SCENARIO=leftover
if run_script; then
    fail 'boot leftover fallback unexpectedly succeeded'
fi
grep -q 'ONT was not positively identified' "$logfile" ||
    fail 'boot did not refuse leftover ONT fallback'
cmp -s "$dir/pfatt.conf" "$dir/pfatt.conf.orig" ||
    fail 'boot leftover fallback rewrote the config'
grep -q 'php ' "$dir/trace" && fail 'boot leftover fallback built netgraph'
pass 'boot refuses leftover ONT fallback and keeps the old config'

# Boot keeps the old config when the ONT is not positively identified.
write_config
cp "$dir/pfatt.conf" "$dir/pfatt.conf.orig"
rm -f "$dir/pfatt.conf.bak"
IFCONFIG_SCENARIO=missing-mac
TCPDUMP_SCENARIO=leftover
if run_script; then
    fail 'missing-MAC leftover boot unexpectedly succeeded'
fi
cmp -s "$dir/pfatt.conf" "$dir/pfatt.conf.orig" ||
    fail 'boot rewrote config without positive ONT evidence'
pass 'boot keeps the old config when the ONT is not positively identified'

# Carrier wait: a slow link that returns before LINK_WAIT must not re-detect.
write_config
rm -f "$dir/state/slow.ont0"
IFCONFIG_SCENARIO=slow-link
TCPDUMP_SCENARIO=slow-link
if ! run_script --link-wait 3; then
    fail 'carrier wait'
fi
grep -q 'waiting up to' "$dir/output" || grep -q 'waiting up to' "$logfile" ||
    fail 'carrier wait was not logged'
grep -q 'auto-detect:' "$logfile" && fail 'carrier wait re-detected after link returned'
grep -q '^php ' "$dir/trace" || fail 'carrier wait did not continue with saved config'
pass 'boot waits for a slow saved port before considering re-detect'

# Symlink config is refused.
write_config
rm -f "$dir/pfatt.conf.real"
mv "$dir/pfatt.conf" "$dir/pfatt.conf.real"
ln -s "$dir/pfatt.conf.real" "$dir/pfatt.conf"
IFCONFIG_SCENARIO=success
if run_script; then
    fail 'symlink config unexpectedly succeeded'
fi
grep -q 'symlink' "$dir/output" || fail 'symlink config was not refused'
pass 'symlink config is refused'
rm -f "$dir/pfatt.conf"
mv "$dir/pfatt.conf.real" "$dir/pfatt.conf"

# Signal trap kills tcpdump listeners.
rm -f "$dir/state"/tcpdump.*.pid "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
TCPDUMP_SCENARIO=hang
TRACE=$dir/trace IFCONFIG_SCENARIO=success TCPDUMP_SCENARIO=hang NGCTL_SCENARIO='' \
    sh "$dir/pfatt.sh" --detect --yes --detect-timeout 20 > "$dir/output" 2>&1 &
script_pid=$!
sleep 1
kill -TERM "$script_pid" 2>/dev/null || true
wait "$script_pid" 2>/dev/null || true
sleep 1
for pidfile in "$dir/state"/tcpdump.*.pid; do
    test -f "$pidfile" || fail 'signal trap test did not start tcpdump'
    pid=$(cat "$pidfile")
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
        fail "tcpdump pid $pid survived SIGTERM"
    fi
done
pass 'signal trap cleanup kills tcpdump listeners'
TCPDUMP_SCENARIO=success
IFCONFIG_SCENARIO=success

# The log must exist with mode 600 before detect writes the bring-up message.
rm -f "$logfile" "$dir/pfatt.conf" "$dir/pfatt.conf.bak"
write_xml '<interfaces><lan><if>lan0</if></lan></interfaces>'
IFCONFIG_SCENARIO=admin-down
TCPDUMP_SCENARIO=admin-down
rm -f "$dir/state"/up.*
if ! run_script --detect --yes --detect-timeout 2; then
    fail 'log mode before bring-up'
fi
test -f "$logfile" || fail 'detect did not create the log'
find "$logfile" -perm 600 | grep -q . || fail 'log mode is not 600'
grep -q 'bringing up unassigned port' "$logfile" ||
    fail 'bring-up message was not written to the secured log'
pass 'detect creates the log mode 600 before the first bring-up write'
IFCONFIG_SCENARIO=success
TCPDUMP_SCENARIO=success
