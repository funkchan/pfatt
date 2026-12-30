#!/bin/sh
# pfSense + AT&T residential gateway bypass (BGW210 tested).
# Historical netgraph topology, plus an optional ng_bpf EAPOL-Logoff filter
# on the RG->ONT eapout path.
set -eu

export PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin

CONF=/conf/pfatt.conf
CONFIG_XML=/conf/config.xml
LOG=/var/log/pfatt.log
MODE=setup
CONFIRM=0
DETECT_TIMEOUT=90
CARRIER_TIMEOUT=10
LINK_WAIT=60
DETECT_REASON=
DETECT_WORK=
DETECT_PIDFILE=
DETECT_ONT_POSITIVE=0
DETECT_USED_LEFTOVER=0
DETECT_ALLOW_LEFTOVER=0

ONT_HWADDR=
RG_HWADDR=
RG_ETHER_ADDR=
ONT_IF=
RG_IF=
ONT_IF_OVERRIDE=
RG_IF_OVERRIDE=
IGNORE_LOGOFF=1
EAPLOGOFF_NODE=eaplogoff
EAPLOGOFF_LAN_HOOK=lan
EAPLOGOFF_WAN_HOOK=wan
# Match untagged EAPOL-Logoff: ether[12:2]==0x888e and ether[15]==2.
# A match is dropped; every non-match, including a short frame, is forwarded.
# Return 65535 so ng_bpf does not truncate a matched frame before dropping it.
EAPLOGOFF_LAN_PROG='setprogram { thisHook="lan" ifMatch="" ifNotMatch="wan" bpf_prog_len=6 bpf_prog=[ { code=40 jt=0 jf=0 k=12 } { code=21 jt=0 jf=2 k=34958 } { code=48 jt=0 jf=0 k=15 } { code=21 jt=1 jf=0 k=2 } { code=6 jt=0 jf=0 k=0 } { code=6 jt=0 jf=0 k=65535 } ] }'
# Pass every frame from the ONT toward the RG, without truncation.
EAPLOGOFF_WAN_PROG='setprogram { thisHook="wan" ifMatch="lan" ifNotMatch="" bpf_prog_len=1 bpf_prog=[ { code=6 jt=0 jf=0 k=65535 } ] }'
DETECT_ONT_IF=
DETECT_RG_IF=
DETECT_ONT_HWADDR=
DETECT_RG_HWADDR=
DETECT_RG_ETHER_ADDR=

usage() {
    cat <<'EOF'
Usage: pfatt.sh [--dry-run] [--status] [--reset --yes]
       pfatt.sh --detect [--yes] [--detect-timeout SECONDS]

  (no args)     Build the pfatt netgraph and prepare ngeth0.
  --dry-run     Print setup or reset commands without running them.
  --status      Show netgraph nodes, o2m/filter hooks, and ngeth0 addresses.
  --reset       Tear down pfatt netgraph nodes. Requires --yes. Drops WAN.
  --detect      Learn ONT_HWADDR, RG_HWADDR, and RG_ETHER_ADDR from live NICs.
  --detect-timeout SECONDS
                How long --detect listens for EAPOL (default 90).
  --carrier-timeout SECONDS
                How long to wait for carrier after bringing a port up (default 10).
  --link-wait SECONDS
                Extra boot wait for a saved port that still has no carrier (default 60).
  --yes         Confirm --reset or skip the --detect prompt.
EOF
}

getTimestamp() {
    date "+%Y-%m-%d %H:%M:%S :: [pfatt.sh] ::"
}

die() {
    printf '%s ERROR: %s\n' "$(getTimestamp)" "$*" >&2
    exit 1
}

is_symlink() {
    [ -L "$1" ]
}

refuse_symlink() {
    if is_symlink "$1"; then
        die "$1 is a symlink; refusing to follow it"
    fi
}

validate_log_path() {
    case $LOG in
        /var/log/?*) ;;
        *) die "LOG must be an absolute path under /var/log" ;;
    esac
    case $LOG in
        *..*) die "LOG must not contain .." ;;
    esac
}

ensure_log_file() {
    validate_log_path
    refuse_symlink "$LOG"
    if [ ! -e "$LOG" ]; then
        ( umask 077; : > "$LOG" ) || die "cannot create $LOG"
    fi
    chmod 600 "$LOG" || die "cannot set mode 600 on $LOG"
}

conf_is_open() {
    find "$1" \( -perm -0040 -o -perm -0004 \) | grep -q .
}

secure_conf_file() {
    refuse_symlink "$CONF"
    if [ -f "$CONF" ] && conf_is_open "$CONF"; then
        printf '%s WARNING: %s is group- or world-readable; setting mode 600\n' \
            "$(getTimestamp)" "$CONF" >&2
        chmod 600 "$CONF" || die "cannot set mode 600 on $CONF"
    fi
}

stop_detect_listeners() {
    if [ -n "$DETECT_PIDFILE" ] && [ -f "$DETECT_PIDFILE" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            pid=${line#* }
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null || true
            fi
            if [ -n "$pid" ]; then
                wait "$pid" 2>/dev/null || true
            fi
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                kill -9 "$pid" 2>/dev/null || true
                wait "$pid" 2>/dev/null || true
            fi
        done < "$DETECT_PIDFILE"
    fi
    DETECT_PIDFILE=
}

cleanup_detect_runtime() {
    stop_detect_listeners
    if [ -n "$DETECT_WORK" ] && [ -d "$DETECT_WORK" ]; then
        rm -rf "$DETECT_WORK"
    fi
    DETECT_WORK=
}

trap 'cleanup_detect_runtime' EXIT
trap 'cleanup_detect_runtime; exit 1' INT TERM HUP

is_mac() {
    printf '%s\n' "$1" | awk '
        BEGIN { ok = 0 }
        /^[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]$/ { ok = 1 }
        END { exit ok ? 0 : 1 }
    '
}

is_ifname() {
    printf '%s\n' "$1" | awk '
        BEGIN { ok = 0 }
        /^[A-Za-z][A-Za-z0-9]*$/ { ok = 1 }
        END { exit ok ? 0 : 1 }
    '
}

tolower_mac() {
    printf '%s\n' "$1" | awk '{ print tolower($0) }'
}

# Print every interface whose ether address matches MAC (case-insensitive).
iface_for_mac() {
    want=$(tolower_mac "$1")
    /sbin/ifconfig -a | awk -v want="$want" '
        /^[^[:space:]]/ {
            iface = $1
            sub(/:$/, "", iface)
        }
        $1 == "ether" {
            mac = tolower($2)
            if (mac == want) print iface
        }
    '
}

count_lines() {
    printf '%s\n' "$1" | awk 'NF { n++ } END { print n + 0 }'
}

load_config() {
    if [ ! -f "$CONF" ]; then
        die "config file not found: $CONF"
    fi
    refuse_symlink "$CONF"
    secure_conf_file
    if [ ! -r "$CONF" ]; then
        die "config file is not readable: $CONF"
    fi

    ONT_HWADDR=
    RG_HWADDR=
    RG_ETHER_ADDR=
    ONT_IF_OVERRIDE=
    RG_IF_OVERRIDE=
    IGNORE_LOGOFF=1
    seen_ont_hwaddr=0
    seen_rg_hwaddr=0
    seen_rg_ether=0
    seen_ignore_logoff=0
    cr=$(printf '\r')

    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%"$cr"}
        case $line in
            ''|\#*) continue ;;
        esac
        # Allow leading whitespace and full-line comments already handled.
        trimmed=$(printf '%s\n' "$line" | awk '{ sub(/^[[:space:]]+/, ""); print }')
        case $trimmed in
            ''|\#*) continue ;;
        esac
        case $trimmed in
            *=*) ;;
            *) die "invalid config line in $CONF: $trimmed" ;;
        esac
        key=${trimmed%%=*}
        value=${trimmed#*=}
        key=$(printf '%s\n' "$key" | awk '{ sub(/[[:space:]]+$/, ""); print }')
        value=$(printf '%s\n' "$value" | awk '{ sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, ""); print }')
        case $value in
            \"*\") value=${value#\"}; value=${value%\"} ;;
            \'*\') value=${value#\'}; value=${value%\'} ;;
        esac
        case $key in
            ONT_HWADDR)
                if [ "$seen_ont_hwaddr" -eq 1 ]; then
                    die "duplicate config key in $CONF: ONT_HWADDR"
                fi
                ONT_HWADDR=$value
                seen_ont_hwaddr=1
                ;;
            RG_HWADDR)
                if [ "$seen_rg_hwaddr" -eq 1 ]; then
                    die "duplicate config key in $CONF: RG_HWADDR"
                fi
                RG_HWADDR=$value
                seen_rg_hwaddr=1
                ;;
            RG_ETHER_ADDR)
                if [ "$seen_rg_ether" -eq 1 ]; then
                    die "duplicate config key in $CONF: RG_ETHER_ADDR"
                fi
                RG_ETHER_ADDR=$value
                seen_rg_ether=1
                ;;
            ONT_IF)
                if [ -n "$ONT_IF_OVERRIDE" ]; then
                    die "duplicate config key in $CONF: ONT_IF"
                fi
                ONT_IF_OVERRIDE=$value
                ;;
            RG_IF)
                if [ -n "$RG_IF_OVERRIDE" ]; then
                    die "duplicate config key in $CONF: RG_IF"
                fi
                RG_IF_OVERRIDE=$value
                ;;
            LOG) LOG=$value ;;
            IGNORE_LOGOFF)
                if [ "$seen_ignore_logoff" -eq 1 ]; then
                    die "duplicate config key in $CONF: IGNORE_LOGOFF"
                fi
                IGNORE_LOGOFF=$value
                seen_ignore_logoff=1
                ;;
            *) die "unknown config key in $CONF: $key" ;;
        esac
    done < "$CONF"

    if [ "$seen_ont_hwaddr" -ne 1 ] || [ -z "$ONT_HWADDR" ]; then
        die "ONT_HWADDR is required in $CONF"
    fi
    if [ "$seen_rg_hwaddr" -ne 1 ] || [ -z "$RG_HWADDR" ]; then
        die "RG_HWADDR is required in $CONF"
    fi
    if [ "$seen_rg_ether" -ne 1 ] || [ -z "$RG_ETHER_ADDR" ]; then
        die "RG_ETHER_ADDR is required in $CONF"
    fi
    if ! is_mac "$ONT_HWADDR"; then
        die "ONT_HWADDR is not a valid MAC address"
    fi
    if ! is_mac "$RG_HWADDR"; then
        die "RG_HWADDR is not a valid MAC address"
    fi
    if ! is_mac "$RG_ETHER_ADDR"; then
        die "RG_ETHER_ADDR is not a valid MAC address"
    fi
    if [ "$(tolower_mac "$ONT_HWADDR")" = "$(tolower_mac "$RG_HWADDR")" ]; then
        die "ONT_HWADDR and RG_HWADDR must be different"
    fi
    if [ -n "$ONT_IF_OVERRIDE" ] && ! is_ifname "$ONT_IF_OVERRIDE"; then
        die "ONT_IF override is not a valid interface name"
    fi
    if [ -n "$RG_IF_OVERRIDE" ] && ! is_ifname "$RG_IF_OVERRIDE"; then
        die "RG_IF override is not a valid interface name"
    fi
    if [ -z "$LOG" ]; then
        die "LOG must not be empty"
    fi
    case $IGNORE_LOGOFF in
        0|1) ;;
        *) die "IGNORE_LOGOFF must be 0 or 1" ;;
    esac
    validate_log_path
}

iface_ether() {
    /sbin/ifconfig "$1" | awk '$1 == "ether" { print tolower($2); exit }'
}

iface_has_carrier() {
    /sbin/ifconfig "$1" 2>/dev/null | awk '
        $1 == "status:" && $2 == "active" { found = 1 }
        END { exit found ? 0 : 1 }
    '
}

is_physical_ifname() {
    name=$1
    case $name in
        *.*) return 1 ;;
        lo|lo[0-9]*) return 1 ;;
        enc|enc[0-9]*) return 1 ;;
        pflog|pflog[0-9]*) return 1 ;;
        pfsync|pfsync[0-9]*) return 1 ;;
        ngeth*|ovpn*|tun*) return 1 ;;
        vlan|vlan[0-9]*) return 1 ;;
        bridge|bridge[0-9]*) return 1 ;;
        lagg|lagg[0-9]*) return 1 ;;
        gif|gif[0-9]*) return 1 ;;
        gre|gre[0-9]*) return 1 ;;
        wg|wg[0-9]*) return 1 ;;
    esac
    is_ifname "$name"
}

iface_is_assigned() {
    want=$1
    assigned_list=$2
    for assigned in $assigned_list; do
        if [ "$assigned" = "$want" ]; then
            return 0
        fi
        parent=${assigned%%.*}
        if [ "$parent" = "$want" ] && [ "$parent" != "$assigned" ]; then
            return 0
        fi
    done
    return 1
}

wait_for_carrier() {
    iface=$1
    limit=$2
    elapsed=0
    while [ "$elapsed" -lt "$limit" ]; do
        if iface_has_carrier "$iface"; then
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    iface_has_carrier "$iface"
}

bring_up_unassigned_port() {
    iface=$1
    assigned_list=$2
    if ! is_physical_ifname "$iface"; then
        return 0
    fi
    if iface_is_assigned "$iface" "$assigned_list"; then
        return 0
    fi
    ensure_log_file
    printf '%s bringing up unassigned port %s before carrier check\n' "$(getTimestamp)" "$iface"
    printf '%s bringing up unassigned port %s before carrier check\n' "$(getTimestamp)" "$iface" >> "$LOG"
    /sbin/ifconfig "$iface" up
    wait_for_carrier "$iface" "$CARRIER_TIMEOUT" || true
}

bring_up_detect_ports() {
    if ! assigned=$(assigned_interfaces); then
        exit 1
    fi
    report=$(/sbin/ifconfig -a) || die "cannot inspect interfaces"
    printf '%s\n' "$report" | awk '
        /^[^[:space:]]/ {
            iface = $1
            sub(/:$/, "", iface)
            print iface
        }
    ' | while IFS= read -r iface || [ -n "$iface" ]; do
        bring_up_unassigned_port "$iface" "$assigned"
    done
}

bring_up_saved_ports() {
    if ! assigned=$(assigned_interfaces); then
        exit 1
    fi
    bring_up_unassigned_port "$1" "$assigned"
    bring_up_unassigned_port "$2" "$assigned"
}

mac_present() {
    matches=$(iface_for_mac "$1")
    n=$(count_lines "$matches")
    [ "$n" -ge 1 ]
}

resolve_one() {
    role=$1
    mac=$2
    override=$3

    if [ -n "$override" ]; then
        if ! /sbin/ifconfig "$override" >/dev/null 2>&1; then
            die "$role override interface $override does not exist"
        fi
        actual=$(iface_ether "$override")
        if [ -z "$actual" ]; then
            die "$role override interface $override has no ether address"
        fi
        if [ "$actual" != "$(tolower_mac "$mac")" ]; then
            die "$role override interface $override does not match the configured MAC"
        fi
        printf '%s\n' "$override"
        return 0
    fi

    matches=$(iface_for_mac "$mac")
    n=$(count_lines "$matches")
    if [ "$n" -eq 0 ]; then
        die "no interface found for $role MAC"
    fi
    if [ "$n" -gt 1 ]; then
        die "multiple interfaces found for $role MAC"
    fi
    printf '%s\n' "$matches"
}

resolve_interfaces() {
    if ! ONT_IF=$(resolve_one ONT "$ONT_HWADDR" "$ONT_IF_OVERRIDE"); then
        exit 1
    fi
    if ! RG_IF=$(resolve_one RG "$RG_HWADDR" "$RG_IF_OVERRIDE"); then
        exit 1
    fi
    if [ "$ONT_IF" = "$RG_IF" ]; then
        die "ONT and RG resolved to the same interface: $ONT_IF"
    fi
    if ! is_ifname "$ONT_IF" || ! is_ifname "$RG_IF"; then
        die "resolved interface name is invalid"
    fi
}

preflight() {
    if ! nodes=$(/usr/sbin/ngctl list); then
        message="Cannot inspect netgraph; no network changes made."
    elif ! message=$(printf '%s\n' "$nodes" | awk -v ont="$ONT_IF" -v rg="$RG_IF" '
        NR == 1 {
            if ($1 != "There" || $2 != "are" || $3 !~ /^[0-9]+$/ ||
                $4 != "total" || $5 != "nodes:") {
                print "Unexpected netgraph listing."
                exit 2
            }
            expected = $3
            next
        }
        NF == 0 { next }
        $1 != "Name:" || $3 != "Type:" || $5 != "ID:" ||
        $7 != "Num" || $8 != "hooks:" || $9 !~ /^[0-9]+$/ {
            print "Unexpected netgraph node entry."
            invalid = 1
            next
        }
        {
            seen++
            if ($2 == "o2m" || $2 == "vlan0" || $2 == "ngeth0" ||
                $2 == "waneapfilter" || $2 == "laneapfilter" ||
                $2 == "eaplogoff") {
                print "Conflicting netgraph node: " $2
                conflict = 1
            }
            if (($2 == ont || $2 == rg) && ($4 != "ether" || $9 != 0)) {
                print "Interface netgraph node is in use or not an ether node: " $2
                conflict = 1
            }
        }
        END {
            if (NR == 0 || seen != expected || invalid) {
                print "Cannot reliably inspect netgraph."
                exit 2
            }
            if (conflict) exit 1
        }
    '); then
        message="$message
Netgraph preflight failed; no network changes made."
    else
        return 0
    fi
    printf '%s\n' "$message"
    printf '%s\n' "$message" >&2
    return 1
}

iface_report() {
    if /sbin/ifconfig -m "$1" 2>/dev/null; then
        return 0
    fi
    /sbin/ifconfig "$1"
}

# True if the NIC reports the named capability in options= or capabilities=.
has_cap() {
    report=$1
    cap=$2
    printf '%s\n' "$report" | awk -v cap="$cap" '
        {
            line = toupper($0)
            if (line ~ /OPTIONS=/ || line ~ /CAPABILITIES=/) {
                n = split(line, parts, /[^A-Z0-9_]+/)
                for (i = 1; i <= n; i++) {
                    if (parts[i] == cap) found = 1
                }
            }
        }
        END { exit found ? 0 : 1 }
    '
}

print_cmd() {
    printf '+'
    for arg in "$@"; do
        printf ' %s' "$arg"
    done
    printf '\n'
}

run() {
    if [ "$MODE" = dry-run ]; then
        print_cmd "$@"
        return 0
    fi
    "$@"
}

ng_bpf_loaded() {
    /sbin/kldstat -q -m ng_bpf >/dev/null 2>&1
}

ensure_ng_bpf() {
    if [ "$IGNORE_LOGOFF" != 1 ]; then
        return 0
    fi
    if [ ! -x /sbin/kldstat ]; then
        die "kldstat is not available; cannot check for the ng_bpf kernel module"
    fi
    if ng_bpf_loaded; then
        printf '%s ng_bpf already loaded\n' "$(getTimestamp)"
        return 0
    fi
    printf '%s loading ng_bpf kernel module... ' "$(getTimestamp)"
    if [ "$MODE" = dry-run ]; then
        printf '\n'
        print_cmd /sbin/kldload ng_bpf
        return 0
    fi
    if [ ! -x /sbin/kldload ]; then
        printf 'FAILED!\n'
        die "kldload is not available; cannot load ng_bpf"
    fi
    if ! /sbin/kldload ng_bpf; then
        printf 'FAILED!\n'
        die "failed to load ng_bpf; the EAPOL-Logoff filter requires this kernel module"
    fi
    if ! ng_bpf_loaded; then
        printf 'FAILED!\n'
        die "ng_bpf did not appear after kldload"
    fi
    printf 'OK!\n'
}

connect_eap_bridge() {
    if [ "$IGNORE_LOGOFF" = 1 ]; then
        printf '%s   inserting %s bpf between etf nodes... ' "$(getTimestamp)" "$EAPLOGOFF_NODE"
        run /usr/sbin/ngctl mkpeer laneapfilter: bpf eapout "$EAPLOGOFF_LAN_HOOK"
        run /usr/sbin/ngctl name "laneapfilter:eapout" "$EAPLOGOFF_NODE"
        run /usr/sbin/ngctl connect "${EAPLOGOFF_NODE}:" waneapfilter: "$EAPLOGOFF_WAN_HOOK" eapout
        printf 'OK!\n'

        printf '%s   programming %s EAPOL-Logoff hooks... ' "$(getTimestamp)" "$EAPLOGOFF_NODE"
        # Both hooks exist before setprogram so match/nomatch resolve to live peers.
        run /usr/sbin/ngctl msg "${EAPLOGOFF_NODE}:" "$EAPLOGOFF_LAN_PROG"
        run /usr/sbin/ngctl msg "${EAPLOGOFF_NODE}:" "$EAPLOGOFF_WAN_PROG"
        printf 'OK!\n'
        return 0
    fi

    printf '%s   bridging etf for %s <-> %s... ' "$(getTimestamp)" "$ONT_IF" "$RG_IF"
    run /usr/sbin/ngctl connect waneapfilter: laneapfilter: eapout eapout
    printf 'OK!\n'
}

stat_field() {
    text=$1
    field=$2
    printf '%s\n' "$text" | awk -v field="$field" '
        {
            for (i = 1; i <= NF; i++) {
                if ($i ~ ("^" field "=")) {
                    sub("^" field "=", "", $i)
                    print $i
                    exit
                }
            }
        }
    '
}

show_eaplogoff_status() {
    printf '\n=== eaplogoff hooks ===\n'
    if ! /usr/sbin/ngctl show "${EAPLOGOFF_NODE}:"; then
        printf 'eaplogoff: not present (IGNORE_LOGOFF inactive or graph down)\n'
        return 0
    fi

    printf '\n=== eaplogoff stats ===\n'
    if ! lan_stats=$(/usr/sbin/ngctl msg "${EAPLOGOFF_NODE}:" "getstats \"${EAPLOGOFF_LAN_HOOK}\""); then
        printf 'eaplogoff lan stats: unavailable\n'
        lan_stats=
    else
        printf '%s\n' "$lan_stats"
    fi
    if ! wan_stats=$(/usr/sbin/ngctl msg "${EAPLOGOFF_NODE}:" "getstats \"${EAPLOGOFF_WAN_HOOK}\""); then
        printf 'eaplogoff wan stats: unavailable\n'
        wan_stats=
    else
        printf '%s\n' "$wan_stats"
    fi

    lan_recv=$(stat_field "$lan_stats" recvFrames)
    lan_match=$(stat_field "$lan_stats" recvMatchFrames)
    wan_recv=$(stat_field "$wan_stats" recvFrames)
    wan_xmit=$(stat_field "$lan_stats" xmitFrames)
    printf 'EAPOL-Logoff filter: active\n'
    if [ -n "$lan_match" ]; then
        printf 'dropped EAPOL-Logoff: %s\n' "$lan_match"
    else
        printf 'dropped EAPOL-Logoff: unavailable\n'
    fi
    if [ -n "$lan_recv" ] && [ -n "$lan_match" ]; then
        printf 'passed RG->ONT: %s\n' "$((lan_recv - lan_match))"
    else
        printf 'passed RG->ONT: unavailable\n'
    fi
    if [ -n "$wan_recv" ]; then
        printf 'passed ONT->RG: %s\n' "$wan_recv"
    elif [ -n "$wan_xmit" ]; then
        printf 'passed ONT->RG: %s\n' "$wan_xmit"
    else
        printf 'passed ONT->RG: unavailable\n'
    fi
}

apply_ont_flags() {
    report=$(iface_report "$ONT_IF") || die "cannot inspect capabilities on $ONT_IF"
    applied=promisc
    if has_cap "$report" VLAN_HWTAGGING; then
        applied="$applied -vlanhwtag"
    fi
    if has_cap "$report" VLAN_HWFILTER; then
        applied="$applied -vlanhwfilter"
    fi
    if has_cap "$report" VLAN_HWTSO; then
        applied="$applied -vlanhwtso"
    fi
    printf '%s applying %s on %s\n' "$(getTimestamp)" "$applied" "$ONT_IF"
    set -- /sbin/ifconfig "$ONT_IF" promisc
    if has_cap "$report" VLAN_HWTAGGING; then
        set -- "$@" -vlanhwtag
    fi
    if has_cap "$report" VLAN_HWFILTER; then
        set -- "$@" -vlanhwfilter
    fi
    if has_cap "$report" VLAN_HWTSO; then
        set -- "$@" -vlanhwtso
    fi
    run "$@"
}

apply_rg_flags() {
    printf '%s applying promisc on %s\n' "$(getTimestamp)" "$RG_IF"
    run /sbin/ifconfig "$RG_IF" promisc
}

setup() {
    printf '%s pfSense + AT&T U-verse Residential Gateway for true bridge mode\n' "$(getTimestamp)"
    printf '%s Configuration:\n' "$(getTimestamp)"
    printf '%s        ONT_IF: %s\n' "$(getTimestamp)" "$ONT_IF"
    printf '%s         RG_IF: %s\n' "$(getTimestamp)" "$RG_IF"
    printf '%s    ONT_HWADDR: %s\n' "$(getTimestamp)" "$ONT_HWADDR"
    printf '%s     RG_HWADDR: %s\n' "$(getTimestamp)" "$RG_HWADDR"
    printf '%s RG_ETHER_ADDR: %s\n' "$(getTimestamp)" "$RG_ETHER_ADDR"
    printf '%s IGNORE_LOGOFF: %s\n' "$(getTimestamp)" "$IGNORE_LOGOFF"

    preflight
    ensure_ng_bpf

    apply_ont_flags
    apply_rg_flags

    printf '%s attaching interfaces to ng_ether... ' "$(getTimestamp)"
    run /usr/local/bin/php -r "pfSense_ngctl_attach('.', '${ONT_IF}');"
    run /usr/local/bin/php -r "pfSense_ngctl_attach('.', '${RG_IF}');"
    printf 'OK!\n'

    printf '%s building netgraph nodes...\n' "$(getTimestamp)"

    printf '%s   creating ng_one2many... ' "$(getTimestamp)"
    run /usr/sbin/ngctl mkpeer "${ONT_IF}:" one2many lower one
    run /usr/sbin/ngctl name "${ONT_IF}:lower" o2m
    printf 'OK!\n'

    printf '%s   creating vlan node and interface... ' "$(getTimestamp)"
    run /usr/sbin/ngctl mkpeer o2m: vlan many0 downstream
    run /usr/sbin/ngctl name o2m:many0 vlan0
    run /usr/sbin/ngctl mkpeer vlan0: eiface vlan0 ether

    run /usr/sbin/ngctl msg vlan0: 'addfilter { vlan=0 hook="vlan0" }'
    run /usr/sbin/ngctl msg ngeth0: set "$RG_ETHER_ADDR"
    printf 'OK!\n'

    printf '%s   defining etf for %s (ONT)... ' "$(getTimestamp)" "$ONT_IF"
    run /usr/sbin/ngctl mkpeer o2m: etf many1 downstream
    run /usr/sbin/ngctl name o2m:many1 waneapfilter
    run /usr/sbin/ngctl connect waneapfilter: "${ONT_IF}:" nomatch upper
    printf 'OK!\n'

    printf '%s   defining etf for %s (RG)... ' "$(getTimestamp)" "$RG_IF"
    run /usr/sbin/ngctl mkpeer "${RG_IF}:" etf lower downstream
    run /usr/sbin/ngctl name "${RG_IF}:lower" laneapfilter
    run /usr/sbin/ngctl connect laneapfilter: "${RG_IF}:" nomatch upper
    printf 'OK!\n'

    connect_eap_bridge

    printf '%s   defining filters for EAP traffic... ' "$(getTimestamp)"
    run /usr/sbin/ngctl msg waneapfilter: 'setfilter { matchhook="eapout" ethertype=0x888e }'
    run /usr/sbin/ngctl msg laneapfilter: 'setfilter { matchhook="eapout" ethertype=0x888e }'
    printf 'OK!\n'

    printf '%s   enabling one2many links... ' "$(getTimestamp)"
    run /usr/sbin/ngctl msg o2m: setconfig '{ xmitAlg=2 failAlg=1 enabledLinks=[ 1 1 ] }'
    printf 'OK!\n'

    printf '%s   removing waneapfilter:nomatch hook... ' "$(getTimestamp)"
    run /usr/sbin/ngctl rmhook waneapfilter: nomatch
    printf 'OK!\n'

    printf '%s enabling %s interface... ' "$(getTimestamp)" "$RG_IF"
    run /sbin/ifconfig "$RG_IF" up
    printf 'OK!\n'

    printf '%s enabling %s interface... ' "$(getTimestamp)" "$ONT_IF"
    run /sbin/ifconfig "$ONT_IF" up
    printf 'OK!\n'

    printf '%s enabling promiscuous mode on %s... ' "$(getTimestamp)" "$RG_IF"
    run /sbin/ifconfig "$RG_IF" promisc
    printf 'OK!\n'

    printf '%s enabling promiscuous mode on %s... ' "$(getTimestamp)" "$ONT_IF"
    apply_ont_flags
    printf 'OK!\n'

    printf '%s ngeth0 should now be available to configure as your pfSense WAN\n' "$(getTimestamp)"
    printf '%s done!\n' "$(getTimestamp)"
}

show_status() {
    printf '=== ngctl list ===\n'
    if ! /usr/sbin/ngctl list; then
        printf 'Cannot inspect netgraph.\n' >&2
        return 1
    fi
    printf '\n=== o2m hooks ===\n'
    /usr/sbin/ngctl show o2m: || printf 'o2m: not present\n'
    printf '\n=== waneapfilter hooks ===\n'
    /usr/sbin/ngctl show waneapfilter: || printf 'waneapfilter: not present\n'
    printf '\n=== laneapfilter hooks ===\n'
    /usr/sbin/ngctl show laneapfilter: || printf 'laneapfilter: not present\n'
    show_eaplogoff_status
    printf '\n=== ngeth0 ===\n'
    /sbin/ifconfig ngeth0 || printf 'ngeth0: not present\n'
}

shutdown_node() {
    node=$1
    if [ "$MODE" = dry-run ]; then
        print_cmd /usr/sbin/ngctl shutdown "${node}:"
        return 0
    fi
    if /usr/sbin/ngctl shutdown "${node}:"; then
        printf '%s shutdown %s: OK\n' "$(getTimestamp)" "$node"
    else
        printf '%s shutdown %s: not present or already down\n' "$(getTimestamp)" "$node"
    fi
}

reset_graph() {
    printf 'WARNING: --reset tears down pfatt netgraph nodes and drops WAN connectivity.\n' >&2
    if [ "$MODE" != dry-run ] && [ "$CONFIRM" -ne 1 ]; then
        die "--reset requires --yes"
    fi

    # Same order as the historical reset block, with the Logoff filter first.
    shutdown_node "$EAPLOGOFF_NODE"
    shutdown_node waneapfilter
    shutdown_node laneapfilter
    shutdown_node "$ONT_IF"
    shutdown_node "$RG_IF"
    shutdown_node o2m
    shutdown_node vlan0
    shutdown_node ngeth0
}

pfatt_nodes_present() {
    if ! nodes=$(/usr/sbin/ngctl list); then
        die "Cannot inspect netgraph; detect refused."
    fi
    printf '%s\n' "$nodes" | awk '
        $1 == "Name:" && ($2 == "o2m" || $2 == "vlan0" || $2 == "ngeth0" ||
            $2 == "waneapfilter" || $2 == "laneapfilter" ||
            $2 == "eaplogoff") { found = 1 }
        END { exit found ? 0 : 1 }
    '
}

refuse_detect_if_graph_up() {
    if pfatt_nodes_present; then
        die "pfatt netgraph nodes already exist; the authenticated gateway is quiet. Run --reset --yes first, or let the boot path handle detect before netgraph is built."
    fi
}

xml_assigned_interfaces() {
    if [ ! -e "$CONFIG_XML" ] || [ ! -r "$CONFIG_XML" ]; then
        die "cannot read $CONFIG_XML; refusing to detect so a LAN/OPT port cannot be chosen"
    fi
    refuse_symlink "$CONFIG_XML"
    awk '
        function emit_token(tok) {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", tok)
            if (tok ~ /^[A-Za-z][A-Za-z0-9._]*$/) print tok
        }
        function emit_list(text,    n, parts, i) {
            gsub(/,/, " ", text)
            n = split(text, parts, /[[:space:]]+/)
            for (i = 1; i <= n; i++) emit_token(parts[i])
        }
        function tag_value(line, tag,    start, finish, open, closer) {
            open = "<" tag ">"
            closer = "</" tag ">"
            start = index(line, open)
            if (start == 0) return ""
            line = substr(line, start + length(open))
            finish = index(line, closer)
            if (finish == 0) return ""
            return substr(line, 1, finish - 1)
        }
        /<interfaces>/ { section = "interfaces" }
        /<bridges>/ { section = "bridges" }
        /<laggs>/ { section = "laggs" }
        /<vlans>/ { section = "vlans" }
        /<qinqs>/ { section = "qinqs" }
        /<ppps>/ { section = "ppps" }
        {
            if (section == "interfaces" || section == "vlans" ||
                section == "qinqs" || section == "ppps") {
                value = tag_value($0, "if")
                if (value != "") emit_token(value)
            }
            if (section == "bridges" || section == "laggs" || section == "ppps") {
                value = tag_value($0, "members")
                if (value != "") emit_list(value)
                value = tag_value($0, "member")
                if (value != "") emit_token(value)
                value = tag_value($0, "ports")
                if (value != "") emit_list(value)
            }
        }
        /<\/interfaces>/ { if (section == "interfaces") section = "" }
        /<\/bridges>/ { if (section == "bridges") section = "" }
        /<\/laggs>/ { if (section == "laggs") section = "" }
        /<\/vlans>/ { if (section == "vlans") section = "" }
        /<\/qinqs>/ { if (section == "qinqs") section = "" }
        /<\/ppps>/ { if (section == "ppps") section = "" }
    ' "$CONFIG_XML"
}

live_member_interfaces() {
    /sbin/ifconfig -a | awk '
        $1 == "member:" || $1 == "laggport:" { print $2 }
    '
}

assigned_interfaces() {
    xml=$(xml_assigned_interfaces) || exit 1
    xml=$(printf '%s\n' "$xml" | awk 'NF && !seen[$0]++')
    if [ -z "$xml" ]; then
        die "parsed zero assigned interfaces from $CONFIG_XML; refusing to detect"
    fi
    live=$(live_member_interfaces)
    assigned=$(printf '%s\n%s\n' "$xml" "$live" | awk 'NF && !seen[$0]++')
    printf '%s\n' "$assigned"
}

# Print candidate ifaces, one per line. Log every excluded NIC and why.
collect_candidates() {
    if ! assigned=$(assigned_interfaces); then
        exit 1
    fi
    report=$(/sbin/ifconfig -a) || die "cannot inspect interfaces"
    printf '%s\n' "$report" | awk -v assigned="$assigned" '
        function excluded(name, reason) {
            printf "exclude %s: %s\n", name, reason > "/dev/stderr"
        }
        function flush() {
            if (iface == "") return
            if (iface ~ /\./ || iface ~ /^(lo|enc|pflog|pfsync)[0-9]*$/ ||
                iface ~ /^(ngeth|ovpn|tun|vlan|bridge|lagg|gif|gre|wg)/) {
                excluded(iface, "not a physical NIC")
                return
            }
            if (ether == "") {
                excluded(iface, "no ether address")
                return
            }
            if (status != "active") {
                excluded(iface, "status is not active")
                return
            }
            if (inet) {
                excluded(iface, "has an IPv4 address")
                return
            }
            if (inet6) {
                excluded(iface, "has a global or ULA IPv6 address")
                return
            }
            n = split(assigned, names, /[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                if (names[i] == "") continue
                if (names[i] == iface || index(names[i], iface ".") == 1) {
                    excluded(iface, "assigned to a pfSense interface or a bridge/lagg/VLAN parent")
                    return
                }
            }
            print iface
        }
        /^[^[:space:]]/ {
            flush()
            iface = $1
            sub(/:$/, "", iface)
            ether = ""
            status = ""
            inet = 0
            inet6 = 0
            next
        }
        $1 == "ether" { ether = tolower($2) }
        $1 == "status:" { status = $2 }
        $1 == "inet" { inet = 1 }
        $1 == "inet6" {
            addr = tolower($2)
            sub(/%.*$/, "", addr)
            # Ignore IPv6 link-local fe80::/10, with or without a %scope suffix.
            if (addr !~ /^fe[89ab][0-9a-f]:/) inet6 = 1
        }
        END { flush() }
    '
}

is_unicast_mac() {
    printf '%s\n' "$1" | awk '
        BEGIN { ok = 0 }
        {
            split(tolower($0), b, ":")
            if (length(b[1]) == 2) {
                hex = "0123456789abcdef"
                v = (index(hex, substr(b[1], 1, 1)) - 1) * 16 + (index(hex, substr(b[1], 2, 1)) - 1)
                if (v % 2 == 0 && tolower($0) != "00:00:00:00:00:00") ok = 1
            }
        }
        END { exit ok ? 0 : 1 }
    '
}

eapol_source_mac() {
    awk '
        {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]$/ &&
                    (i + 1) <= NF && $(i + 1) == ">") {
                    print tolower($i)
                    exit
                }
            }
        }
    ' "$1"
}

listen_for_eapol() {
    candidates=$1
    work=$2
    DETECT_WORK=$work
    DETECT_PIDFILE=$work/pids
    : > "$DETECT_PIDFILE"
    for iface in $candidates; do
        /usr/sbin/tcpdump -i "$iface" -e -n -c 1 'ether proto 0x888e' \
            > "$work/$iface.out" 2> "$work/$iface.err" &
        printf '%s %s\n' "$iface" "$!" >> "$DETECT_PIDFILE"
    done

    elapsed=0
    while [ "$elapsed" -lt "$DETECT_TIMEOUT" ]; do
        alive=0
        while IFS= read -r line || [ -n "$line" ]; do
            pid=${line#* }
            if kill -0 "$pid" 2>/dev/null; then
                alive=1
            fi
        done < "$DETECT_PIDFILE"
        if [ "$alive" -eq 0 ]; then
            break
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done

    stop_detect_listeners
}

detect_roles() {
    refuse_detect_if_graph_up

    printf '%s detect: bringing unassigned physical ports up before carrier check\n' "$(getTimestamp)"
    bring_up_detect_ports
    printf '%s detect: collecting candidate NICs\n' "$(getTimestamp)"
    candidates=$(collect_candidates)
    if [ -z "$candidates" ]; then
        die "detect found no candidate NICs"
    fi
    printf '%s detect: candidates: %s\n' "$(getTimestamp)" "$(printf '%s' "$candidates" | tr '\n' ' ')"

    work=$(mktemp -d /tmp/pfatt-detect.XXXXXXXX)
    DETECT_WORK=$work

    printf '%s detect: listening for EAPOL for %s seconds\n' "$(getTimestamp)" "$DETECT_TIMEOUT"
    listen_for_eapol "$candidates" "$work"

    DETECT_ONT_POSITIVE=0
    DETECT_USED_LEFTOVER=0
    DETECT_RG_IF=
    DETECT_RG_ETHER_ADDR=
    DETECT_ONT_IF=
    rg_count=0
    ont_count=0
    : > "$work/sources"

    for iface in $candidates; do
        src=
        start=0
        if [ -s "$work/$iface.out" ]; then
            src=$(eapol_source_mac "$work/$iface.out")
            if grep -qi 'eapol start' "$work/$iface.out"; then
                start=1
            fi
        fi
        if [ -n "$src" ] && is_mac "$src" && is_unicast_mac "$src"; then
            printf '%s %s %s\n' "$iface" "$src" "$start" >> "$work/sources"
            printf '%s detect: EAPOL on %s from unicast source\n' "$(getTimestamp)" "$iface"
        elif [ -n "$src" ]; then
            printf '%s detect: ignoring EAPOL on %s because the source MAC is not unicast\n' \
                "$(getTimestamp)" "$iface"
        fi
    done

    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        iface=${line%% *}
        rest=${line#* }
        src=${rest%% *}
        start=${rest#* }
        if [ "$start" = 1 ]; then
            rg_count=$((rg_count + 1))
            DETECT_RG_IF=$iface
            DETECT_RG_ETHER_ADDR=$src
        fi
    done < "$work/sources"

    if [ "$rg_count" -eq 0 ]; then
        # Fall back to a unique unicast EAPOL source when no Start frame was labeled.
        eapol_count=0
        while IFS= read -r line || [ -n "$line" ]; do
            [ -n "$line" ] || continue
            eapol_count=$((eapol_count + 1))
            iface=${line%% *}
            rest=${line#* }
            src=${rest%% *}
            DETECT_RG_IF=$iface
            DETECT_RG_ETHER_ADDR=$src
        done < "$work/sources"
        if [ "$eapol_count" -eq 1 ]; then
            rg_count=1
        elif [ "$eapol_count" -eq 0 ]; then
            printf '%s detect: no EAPOL frames seen. candidates:\n' "$(getTimestamp)"
            for iface in $candidates; do
                printf '  %s\n' "$iface"
            done
            die "detect failed: zero ports saw EAPOL"
        else
            die "detect failed: multiple EAPOL ports and no unique RG EAPOL-Start"
        fi
    fi
    if [ "$rg_count" -gt 1 ]; then
        die "detect failed: multiple EAPOL ports"
    fi

    DETECT_RG_HWADDR=$(iface_ether "$DETECT_RG_IF")
    if [ -z "$DETECT_RG_HWADDR" ] || ! is_mac "$DETECT_RG_HWADDR"; then
        die "detect failed: RG NIC has no usable MAC"
    fi

    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        iface=${line%% *}
        rest=${line#* }
        src=${rest%% *}
        if [ "$iface" != "$DETECT_RG_IF" ] &&
            [ "$src" != "$(tolower_mac "$DETECT_RG_ETHER_ADDR")" ]; then
            ont_count=$((ont_count + 1))
            DETECT_ONT_IF=$iface
            printf '%s detect: positive ONT evidence on %s from a source other than the RG MAC\n' \
                "$(getTimestamp)" "$iface"
        fi
    done < "$work/sources"

    if [ "$ont_count" -gt 1 ]; then
        die "detect failed: more than one port had positive ONT evidence"
    fi
    if [ "$ont_count" -eq 1 ]; then
        DETECT_ONT_POSITIVE=1
    else
        remain=
        remain_count=0
        for iface in $candidates; do
            if [ "$iface" != "$DETECT_RG_IF" ]; then
                remain="$remain $iface"
                remain_count=$((remain_count + 1))
            fi
        done
        if [ "$DETECT_ALLOW_LEFTOVER" -ne 1 ]; then
            printf '%s detect: remaining ONT candidates:%s\n' "$(getTimestamp)" "$remain"
            die "detect failed: ONT was not positively identified"
        fi
        if [ "$remain_count" -ne 1 ]; then
            printf '%s detect: remaining ONT candidates:%s\n' "$(getTimestamp)" "$remain"
            die "detect failed: expected exactly one remaining ONT candidate"
        fi
        for iface in $remain; do
            DETECT_ONT_IF=$iface
        done
        DETECT_USED_LEFTOVER=1
        printf '%s WARNING: ONT was not positively identified; using the only leftover candidate %s\n' \
            "$(getTimestamp)" "$DETECT_ONT_IF"
    fi

    DETECT_ONT_HWADDR=$(iface_ether "$DETECT_ONT_IF")
    if [ -z "$DETECT_ONT_HWADDR" ] || ! is_mac "$DETECT_ONT_HWADDR"; then
        die "detect failed: ONT NIC has no usable MAC"
    fi
    if [ "$(tolower_mac "$DETECT_ONT_HWADDR")" = "$(tolower_mac "$DETECT_RG_HWADDR")" ]; then
        die "detect failed: ONT and RG resolved to the same MAC"
    fi

    cleanup_detect_runtime
}

show_detect_result() {
    printf 'Detected pfatt ports:\n'
    printf '  ONT interface: %s\n' "$DETECT_ONT_IF"
    printf '  RG interface:  %s\n' "$DETECT_RG_IF"
    printf '  ONT_HWADDR=%s\n' "$DETECT_ONT_HWADDR"
    printf '  RG_HWADDR=%s\n' "$DETECT_RG_HWADDR"
    printf '  RG_ETHER_ADDR=%s\n' "$DETECT_RG_ETHER_ADDR"
}

confirm_detect() {
    if [ "$CONFIRM" -eq 1 ] && [ "$DETECT_USED_LEFTOVER" -ne 1 ]; then
        return 0
    fi
    if [ "$DETECT_USED_LEFTOVER" -eq 1 ]; then
        printf 'WARNING: the ONT port was not positively identified. The leftover candidate may be a LAN-side port.\n'
        printf 'Confirm leftover ONT candidate %s? [y/N] ' "$DETECT_ONT_IF"
    else
        printf 'Write these values to %s? [y/N] ' "$CONF"
    fi
    if ! IFS= read -r answer; then
        die "detect cancelled; config not written"
    fi
    case $answer in
        y|Y|yes|YES) return 0 ;;
        *) die "detect cancelled; config not written" ;;
    esac
}

saved_ignore_logoff() {
    if [ ! -f "$CONF" ]; then
        printf '1\n'
        return 0
    fi
    awk '
        {
            line = $0
            sub(/\r$/, "", line)
            sub(/^[[:space:]]+/, "", line)
            if (line ~ /^IGNORE_LOGOFF=/) {
                value = line
                sub(/^IGNORE_LOGOFF=/, "", value)
                sub(/[[:space:]]+$/, "", value)
                gsub(/^["'\'']|["'\'']$/, "", value)
                print value
                found = 1
                exit
            }
        }
        END { if (!found) print "1" }
    ' "$CONF"
}

write_detected_config() {
    conf_dir=$(dirname "$CONF")
    bak=${CONF}.bak
    refuse_symlink "$CONF"
    refuse_symlink "$bak"
    preserved_ignore_logoff=$(saved_ignore_logoff)
    case $preserved_ignore_logoff in
        0|1) ;;
        *) preserved_ignore_logoff=1 ;;
    esac
    if [ -f "$CONF" ]; then
        bak_tmp=$(mktemp "$conf_dir/pfatt.conf.bak.XXXXXXXX") || die "could not create backup temp file"
        refuse_symlink "$bak_tmp"
        if ! cp "$CONF" "$bak_tmp"; then
            rm -f "$bak_tmp"
            die "could not back up $CONF"
        fi
        chmod 600 "$bak_tmp"
        mv "$bak_tmp" "$bak"
        chmod 600 "$bak"
        printf '%s detect: backed up existing config to %s\n' "$(getTimestamp)" "$bak"
    fi
    tmp=$(mktemp "$conf_dir/pfatt.conf.tmp.XXXXXXXX") || die "could not create config temp file"
    refuse_symlink "$tmp"
    umask 077
    cat > "$tmp" <<EOF
# Generated by pfatt.sh --detect. Placeholders are replaced with learned values.
ONT_HWADDR=$DETECT_ONT_HWADDR
RG_HWADDR=$DETECT_RG_HWADDR
RG_ETHER_ADDR=$DETECT_RG_ETHER_ADDR
IGNORE_LOGOFF=$preserved_ignore_logoff
LOG=$LOG
EOF
    chmod 600 "$tmp"
    mv "$tmp" "$CONF"
    chmod 600 "$CONF"
    printf '%s detect: wrote %s\n' "$(getTimestamp)" "$CONF"
}

run_detect() {
    interactive=$1
    if [ "$interactive" -eq 1 ]; then
        DETECT_ALLOW_LEFTOVER=1
    else
        DETECT_ALLOW_LEFTOVER=0
    fi
    detect_roles
    show_detect_result
    if [ "$interactive" -eq 1 ]; then
        confirm_detect
    elif [ "$DETECT_ONT_POSITIVE" -ne 1 ] || [ "$DETECT_USED_LEFTOVER" -eq 1 ]; then
        die "unattended detect requires a positively identified ONT; config not rewritten"
    fi
    write_detected_config
}

saved_port_for_mac() {
    mac=$1
    override=$2
    if [ -n "$override" ]; then
        printf '%s\n' "$override"
        return 0
    fi
    matches=$(iface_for_mac "$mac")
    n=$(count_lines "$matches")
    if [ "$n" -eq 1 ]; then
        printf '%s\n' "$matches"
        return 0
    fi
    return 1
}

boot_detect_reason() {
    DETECT_REASON=
    if [ ! -f "$CONF" ]; then
        DETECT_REASON="config file is missing"
        return 0
    fi
    load_config
    if ! mac_present "$ONT_HWADDR"; then
        DETECT_REASON="saved ONT MAC is not present on any NIC"
        return 0
    fi
    if ! mac_present "$RG_HWADDR"; then
        DETECT_REASON="saved RG MAC is not present on any NIC"
        return 0
    fi
    if ! ont_port=$(saved_port_for_mac "$ONT_HWADDR" "$ONT_IF_OVERRIDE"); then
        return 1
    fi
    if ! rg_port=$(saved_port_for_mac "$RG_HWADDR" "$RG_IF_OVERRIDE"); then
        return 1
    fi
    bring_up_saved_ports "$ont_port" "$rg_port"
    if ! iface_has_carrier "$ont_port"; then
        printf '%s saved ONT port %s has no carrier; waiting up to %s seconds for link\n' \
            "$(getTimestamp)" "$ont_port" "$LINK_WAIT"
        wait_for_carrier "$ont_port" "$LINK_WAIT" || true
    fi
    if ! iface_has_carrier "$rg_port"; then
        printf '%s saved RG port %s has no carrier; waiting up to %s seconds for link\n' \
            "$(getTimestamp)" "$rg_port" "$LINK_WAIT"
        wait_for_carrier "$rg_port" "$LINK_WAIT" || true
    fi
    if ! iface_has_carrier "$ont_port"; then
        DETECT_REASON="saved ONT port has no carrier"
        return 0
    fi
    if ! iface_has_carrier "$rg_port"; then
        DETECT_REASON="saved RG port has no carrier"
        return 0
    fi
    return 1
}

parse_args() {
    while [ $# -gt 0 ]; do
        case $1 in
            --dry-run)
                if [ "$MODE" = setup ]; then
                    MODE=dry-run
                elif [ "$MODE" = reset ]; then
                    MODE=dry-run-reset
                elif [ "$MODE" != dry-run ] && [ "$MODE" != dry-run-reset ]; then
                    die "--dry-run cannot be combined with $MODE"
                fi
                ;;
            --status)
                if [ "$MODE" != setup ]; then
                    die "--status cannot be combined with other modes"
                fi
                MODE=status
                ;;
            --reset)
                if [ "$MODE" = dry-run ]; then
                    MODE=dry-run-reset
                elif [ "$MODE" != setup ]; then
                    die "--reset cannot be combined with other modes"
                else
                    MODE=reset
                fi
                ;;
            --detect)
                if [ "$MODE" != setup ]; then
                    die "--detect cannot be combined with other modes"
                fi
                MODE=detect
                ;;
            --detect-timeout)
                if [ $# -lt 2 ]; then
                    die "--detect-timeout requires a value"
                fi
                DETECT_TIMEOUT=$2
                shift
                ;;
            --carrier-timeout)
                if [ $# -lt 2 ]; then
                    die "--carrier-timeout requires a value"
                fi
                CARRIER_TIMEOUT=$2
                shift
                ;;
            --link-wait)
                if [ $# -lt 2 ]; then
                    die "--link-wait requires a value"
                fi
                LINK_WAIT=$2
                shift
                ;;
            --yes)
                CONFIRM=1
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                usage >&2
                die "unknown argument: $1"
                ;;
        esac
        shift
    done
    if [ "$CONFIRM" -eq 1 ] && [ "$MODE" != reset ] && [ "$MODE" != dry-run-reset ] &&
        [ "$MODE" != detect ]; then
        die "--yes is only valid with --reset or --detect"
    fi
    case $DETECT_TIMEOUT in
        ''|*[!0-9]*) die "--detect-timeout must be a positive integer" ;;
    esac
    if [ "$DETECT_TIMEOUT" -lt 1 ]; then
        die "--detect-timeout must be a positive integer"
    fi
    case $CARRIER_TIMEOUT in
        ''|*[!0-9]*) die "--carrier-timeout must be a positive integer" ;;
    esac
    if [ "$CARRIER_TIMEOUT" -lt 1 ]; then
        die "--carrier-timeout must be a positive integer"
    fi
    case $LINK_WAIT in
        ''|*[!0-9]*) die "--link-wait must be a positive integer" ;;
    esac
    if [ "$LINK_WAIT" -lt 1 ]; then
        die "--link-wait must be a positive integer"
    fi
}

parse_args "$@"
validate_log_path

if [ "$MODE" = status ]; then
    show_status
    exit $?
fi

if [ "$MODE" = detect ]; then
    ensure_log_file
    if [ "$CONFIRM" -eq 1 ]; then
        run_detect 0
    else
        run_detect 1
    fi
    exit 0
fi

if [ "$MODE" = setup ]; then
    if boot_detect_reason; then
        ensure_log_file
        printf '%s auto-detect: %s\n' "$(getTimestamp)" "$DETECT_REASON" >> "$LOG"
        # Keep set -e active: wrapping this in `if` would ignore detect failures.
        { run_detect 0; } >> "$LOG" 2>&1
    fi
fi

load_config
resolve_interfaces

case $MODE in
    dry-run)
        setup
        ;;
    dry-run-reset)
        MODE=dry-run
        reset_graph
        ;;
    reset)
        printf 'WARNING: --reset tears down pfatt netgraph nodes and drops WAN connectivity.\n' >&2
        if [ "$CONFIRM" -ne 1 ]; then
            die "--reset requires --yes"
        fi
        # Keep set -e active: wrapping this in `if` would ignore failures.
        ensure_log_file
        { reset_graph; } >> "$LOG" 2>&1
        ;;
    setup)
        ensure_log_file
        # Keep set -e active: wrapping this in `if` would ignore preflight failure.
        { setup; } >> "$LOG" 2>&1
        ;;
    *)
        die "internal error: unknown mode $MODE"
        ;;
esac
