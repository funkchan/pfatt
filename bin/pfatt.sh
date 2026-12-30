#!/bin/sh
# pfSense + AT&T residential gateway bypass (BGW210 tested).
# Netgraph topology is unchanged from the historical pfatt.sh sequence.
set -eu

export PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin

CONF=/conf/pfatt.conf
LOG=/var/log/pfatt.log
MODE=setup
CONFIRM=0

ONT_HWADDR=
RG_HWADDR=
RG_ETHER_ADDR=
ONT_IF=
RG_IF=
ONT_IF_OVERRIDE=
RG_IF_OVERRIDE=

usage() {
    cat <<'EOF'
Usage: pfatt.sh [--dry-run] [--status] [--reset --yes]

  (no args)     Build the pfatt netgraph and prepare ngeth0.
  --dry-run     Print setup or reset commands without running them.
  --status      Show netgraph nodes, o2m/filter hooks, and ngeth0 addresses.
  --reset       Tear down pfatt netgraph nodes. Requires --yes. Drops WAN.
  --yes         Confirm --reset.
EOF
}

getTimestamp() {
    date "+%Y-%m-%d %H:%M:%S :: [pfatt.sh] ::"
}

die() {
    printf '%s ERROR: %s\n' "$(getTimestamp)" "$*" >&2
    exit 1
}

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
    if [ ! -r "$CONF" ]; then
        die "config file is not readable: $CONF"
    fi

    seen_ont_hwaddr=0
    seen_rg_hwaddr=0
    seen_rg_ether=0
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
}

iface_ether() {
    /sbin/ifconfig "$1" | awk '$1 == "ether" { print tolower($2); exit }'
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
                $2 == "waneapfilter" || $2 == "laneapfilter") {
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

    preflight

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

    printf '%s   bridging etf for %s <-> %s... ' "$(getTimestamp)" "$ONT_IF" "$RG_IF"
    run /usr/sbin/ngctl connect waneapfilter: laneapfilter: eapout eapout
    printf 'OK!\n'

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

    # Same order as the historical reset block.
    shutdown_node waneapfilter
    shutdown_node laneapfilter
    shutdown_node "$ONT_IF"
    shutdown_node "$RG_IF"
    shutdown_node o2m
    shutdown_node vlan0
    shutdown_node ngeth0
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
    if [ "$CONFIRM" -eq 1 ] && [ "$MODE" != reset ] && [ "$MODE" != dry-run-reset ]; then
        die "--yes is only valid with --reset"
    fi
}

parse_args "$@"

if [ "$MODE" = status ]; then
    show_status
    exit $?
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
        { reset_graph; } >> "$LOG" 2>&1
        ;;
    setup)
        # Keep set -e active: wrapping this in `if` would ignore preflight failure.
        { setup; } >> "$LOG" 2>&1
        ;;
    *)
        die "internal error: unknown mode $MODE"
        ;;
esac
