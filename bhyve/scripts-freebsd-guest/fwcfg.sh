#!/bin/sh
#
# Configure the system from the loader environment
#
# PROVIDE: fwcfg
# REQUIRE: FILESYSTEMS
# BEFORE: hostname netif routing pf
#
# The loader environment carries the per-VM configuration as "fwcfg.*".
#
#   fwcfg.hostname="guest"
#   fwcfg.timezone="Europe/Vienna"
#   fwcfg.netif.hwaddr="58:9c:fc:12:34:56"
#   fwcfg.netif.dhcp="YES"            # else static, using the keys below
#   fwcfg.netif.ip="10.0.2.15"
#   fwcfg.netif.netmask="255.255.255.0"
#   fwcfg.netif.gateway="10.0.2.2"
#   fwcfg.nameserver.0="10.0.2.3"
#   fwcfg.search.0="example.lan"
#
# Enable it with fwcfg_enable="YES" in /etc/rc.conf or /etc/rc.conf.d/fwcfg.

. /etc/rc.subr

name="fwcfg"
desc="Configure the system from the loader environment"
rcvar="fwcfg_enable"
start_cmd="fwcfg_start"
stop_cmd=":"

: ${fwcfg_enable:="NO"}
: ${fwcfg_kenv:="fwcfg"}

find_netif()
{
    local if_mac="$(kenv "$fwcfg_kenv".netif.hwaddr 2>/dev/null)" || return
    local if_name=
    local IFS="
"
    for line in $(ifconfig -f inet:cidr -f ether:colon); do
        case "$line" in
        [[:space:]]*ether[[:space:]]*"$if_mac")
            echo "$if_name"
            return
            ;;
        [A-Za-z]*)
            if_name="${line%%:*}"
            ;;
        esac
    done
}

kenv_list()
{
    local name="$1"
    local i=0
    local value
    local sep=

    while value="$(kenv "${fwcfg_kenv}.${name}.${i}" 2>/dev/null)"; do
        printf '%s%s' "$sep" "$value"
        sep=" "
        i=$((i + 1))
    done
}

fwcfg_resolv_conf()
{
    local interface="$1"
    local nameservers="$2"
    local search="$3"
    local nameserver

    {
        if [ -n "$search" ]; then
            echo "search ${search}"
        fi
        for nameserver in ${nameservers}; do
            echo "nameserver ${nameserver}"
        done
    } | resolvconf -a "$interface"
}

fwcfg_dhclient_conf()
{
    local gateway="$1"
    local nameservers="$2"
    local search="$3"
    local domain sep

    mkdir -p /var/run/fwcfg
    {
        if [ -n "$gateway" ]; then
            printf 'supersede routers %s;\n' "$gateway"
        fi
        if [ -n "$nameservers" ]; then
            printf 'supersede domain-name-servers %s;\n' \
                "$(echo $nameservers | tr ' ' ',')"
        fi
        if [ -n "$search" ]; then
            printf 'supersede domain-search'
            sep=
            for domain in $search; do
                printf '%s "%s"' "$sep" "$domain"
                sep=,
            done
            printf ';\n'
        fi
    } > /var/run/fwcfg/dhclient.conf
}

fwcfg_size_to_mib()
{
    case "$1" in
    *[Gg]) echo $((${1%[Gg]} * 1024)) ;;
    *[Mm]) echo "${1%[Mm]}" ;;
    *) echo "$1" ;;
    esac
}

fwcfg_swap()
{
    local avail_kb enable limit_kb md mem_kb pool size_mib target_kb zvol

    enable="$(kenv "$fwcfg_kenv".swap.enable 2>/dev/null || true)"
    case "$enable" in
    [Nn][Oo]|[Oo][Ff][Ff]|0) return 0 ;;
    esac

    size_mib="$(kenv "$fwcfg_kenv".swap.size 2>/dev/null || true)"
    if [ -n "$size_mib" ]; then
        size_mib="$(fwcfg_size_to_mib "$size_mib")"
    else
        mem_kb=$(($(sysctl -n hw.physmem) / 1024))
        avail_kb="$(df -Pk / | awk 'NR == 2 { print $4 }')"
        target_kb="$mem_kb"
        [ "$target_kb" -le 8388608 ] || target_kb=8388608
        limit_kb=$((avail_kb / 2))
        [ "$target_kb" -le "$limit_kb" ] || target_kb="$limit_kb"
        [ "$target_kb" -ge 262144 ] || target_kb=262144
        size_mib=$((target_kb / 1024))
    fi
    [ "$size_mib" -ge 1 ] || return 0

    startmsg "Setting up ${size_mib} MiB of swap."

    swap_dev_suffix=""
    if kldstat -qm g_eli; then
        swap_dev_suffix=".eli"
    fi

    if pool="$(zfs list -H -o name / 2>/dev/null)"; then
        pool="${pool%%/*}"
        zvol="$pool/swap"
        if ! zfs list "$zvol" >/dev/null 2>&1; then
            zfs create -V "${size_mib}M" \
                -o org.freebsd:swap=on -o checksum=off \
                -o compression=off -o sync=disabled "$zvol"
        fi
        swapon "/dev/zvol/$zvol$swap_dev_suffix" ||
            warn "could not swapon /dev/zvol/$zvol$swap_dev_suffix"
    else
        if [ ! -e /swapfile ]; then
            dd if=/dev/zero of=/swapfile bs=1m \
                count="$size_mib" 2>/dev/null
            chmod 600 /swapfile
        fi
        md="$(mdconfig -a -t vnode -f /swapfile 2>/dev/null)" || {
            warn "could not attach /swapfile"
            return 0
        }
        swapon "/dev/$md$swap_dev_suffix" || \
            warn "could not swapon /dev/$md$swap_dev_suffix"
    fi
}

link_to()
{
    [ "$(readlink "$2" 2>/dev/null || true)" = "$1" ] || ln -sfn "$1" "$2"
}

fwcfg_start()
{
    local if_dhcp
    local if_gw
    local if_ip
    local if_mask
    local if_name
    local nameservers
    local search
    local hostname
    local tz
    local zone

    hostname="$(kenv "$fwcfg_kenv".hostname 2>/dev/null || true)"
    if [ -n "$hostname" ]; then
        startmsg "Configuring hostname to '$hostname'."
        # Before dhclient, so that dhclient-script's check_hostname() leaves
        # the non-empty, non-lease hostname alone.
        hostname "$hostname"

        sed -i '' '/^127\.0\.1\.1[[:space:]]/d' /etc/hosts 2>/dev/null || true
        grep -q '^127\.0\.0\.1[[:space:]].*localhost' /etc/hosts ||
            printf '127.0.0.1 localhost\n' >> /etc/hosts
        printf '127.0.1.1 %s\n' "$hostname" >> /etc/hosts
    fi

    tz="$(kenv "$fwcfg_kenv".timezone 2>/dev/null || true)"
    [ -n "$tz" ] || tz="$(kenv tz 2>/dev/null || true)"
    if [ -n "$tz" ]; then
        zone="/usr/share/zoneinfo/$tz"
        if [ -r "$zone" ]; then
            startmsg "Setting timezone to '$tz'."
            link_to "$zone" /etc/localtime
        else
            warn "unknown timezone '$tz'"
        fi
    fi

    fwcfg_swap

    if_name="$(find_netif)"
    if [ -z "$if_name" ]; then
        warn "no interface with hwaddr" \
            "'$(kenv "$fwcfg_kenv".netif.hwaddr 2>/dev/null)'"
        return 0
    fi

    if_dhcp="$(kenv "$fwcfg_kenv".netif.dhcp 2>/dev/null || true)"
    if_ip="$(kenv "$fwcfg_kenv".netif.ip 2>/dev/null || true)"
    if_mask="$(kenv "$fwcfg_kenv".netif.netmask 2>/dev/null || true)"
    if_gw="$(kenv "$fwcfg_kenv".netif.gateway 2>/dev/null || true)"
    nameservers="$(kenv_list nameserver)"
    search="$(kenv_list search)"

    case "${if_dhcp}" in
    [Yy][Ee][Ss]|1)
        startmsg "Configuring '$if_name' from DHCP."
        if [ -n "$if_ip" ]; then
            warn "ignoring $fwcfg_kenv.netif.ip with dhcp=YES"
        fi
        # dhclient-script does ifconfig, routes and resolv.conf; supersede
        # makes it use our values where we have them.
        fwcfg_dhclient_conf "$if_gw" "$nameservers" "$search"
        dhclient -c /var/run/fwcfg/dhclient.conf "$if_name"
        ;;

    *)
        if [ -z "$if_ip" ]; then
            err 1 "neither $fwcfg_kenv.netif.dhcp nor .netif.ip is set"
        fi

        startmsg "Configuring '$if_name' with $if_ip."
        if [ -n "$if_mask" ]; then
            ifconfig "$if_name" inet "$if_ip" netmask "$if_mask" up
        else
            ifconfig "$if_name" inet "$if_ip" up
        fi

        if [ -n "$if_gw" ]; then
            startmsg "Configuring routing."
            if [ "$if_mask" = "255.255.255.255" ]; then
                route add -host "$if_gw" -interface "$if_name" || true
            fi
            route add default "$if_gw" ||
                route change default "$if_gw"
        fi

        if [ -n "$nameservers" ] || [ -n "$search" ]; then
            startmsg "Configuring dns."
            fwcfg_resolv_conf "$if_name" "$nameservers" "$search"
        fi
        ;;
    esac
}

load_rc_config $name

run_rc_command "$1"
