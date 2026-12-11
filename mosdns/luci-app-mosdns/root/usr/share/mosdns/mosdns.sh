#!/bin/sh

script_action=${1}

logfile_path() {
    local configfile raw_path resolved_dir base_name canonical
    configfile=$(uci -q get mosdns.config.configfile)
    if [ "$configfile" = "/var/etc/mosdns.json" ]; then
        raw_path=$(uci -q get mosdns.config.log_file)
    else
        [ ! -f /etc/mosdns/config_custom.yaml ] && return 1
        raw_path=$(awk '/^log:/{f=1;next}f==1{if($0~/file:/){print;exit}if($0~/^[^ ]/)exit}' /etc/mosdns/config_custom.yaml | grep -Eo "/[^'\"[:space:]]+" | head -n 1)
    fi
    [ -n "$raw_path" ] || return 1
    case "$raw_path" in
        *..*|*[[:space:]]*|*\**|*\?*|*\[*|*\]*)
            return 1
            ;;
    esac
    resolved_dir=$(dirname "$raw_path")
    base_name=$(basename "$raw_path")
    [ -n "$base_name" ] && [ "$base_name" != "." ] && [ "$base_name" != ".." ] || return 1
    if command -v readlink >/dev/null 2>&1 && [ -d "$resolved_dir" ]; then
        resolved_dir=$(readlink -f "$resolved_dir" 2>/dev/null) || return 1
    fi
    canonical="${resolved_dir%/}/$base_name"
    case "$canonical" in
        /var/log/*|/tmp/*)
            printf '%s\n' "$canonical"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

print_logfile() {
    local path
    path="$(logfile_path)" || return 1
    [ -n "$path" ] && [ ! -L "$path" ] || return 1
    [ -f "$path" ] || return 0
    cat -- "$path"
}

clean_logfile() {
    local path
    path="$(logfile_path)" || return 1
    [ -n "$path" ] && [ ! -L "$path" ] || return 1
    true > "$path"
}

rotate_logfile() {
    local path max_bytes="${1:-262144}" keep_lines="${2:-200}" log_size tmp_log
    path="$(logfile_path)" || return 0
    [ -n "$path" ] && [ ! -L "$path" ] && [ -f "$path" ] || return 0
    case "$max_bytes" in
        ''|*[!0-9]*) max_bytes=262144 ;;
    esac
    case "$keep_lines" in
        ''|*[!0-9]*) keep_lines=200 ;;
    esac
    log_size=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
    case "$log_size" in
        ''|*[!0-9]*) log_size=0 ;;
    esac
    [ "$log_size" -gt "$max_bytes" ] || return 0
    tmp_log=$(mktemp /tmp/mosdns_logrotate.XXXXXX 2>/dev/null) || tmp_log="/tmp/mosdns_logrotate.$$"
    if tail -n "$keep_lines" "$path" > "$tmp_log" 2>/dev/null; then
        cat "$tmp_log" > "$path" 2>/dev/null || : > "$path"
    else
        : > "$path"
    fi
    rm -f "$tmp_log"
}

get_github_proxy_prefix() {
    local gh_proxy
    gh_proxy=$(uci -q get mosdns.config.github_proxy)
    [ -n "$gh_proxy" ] || return 0
    case "$gh_proxy" in
        *[[:space:]]*) return 1 ;;
    esac
    if echo "$gh_proxy" | grep -Eq '^https://[A-Za-z0-9._-]+(:[0-9]+)?(/.*)?$'; then
        printf '%s/\n' "${gh_proxy%/}"
        return 0
    fi
    echo "Invalid github_proxy URL ignored: $gh_proxy" >&2
    return 1
}

get_curl_resolve_args() {
    local url="$1"
    local dns_server="119.29.29.29"
    local authority=$(echo "$url" | awk -F/ '{print $3}')
    authority="${authority##*@}"
    local host="" port=""
    case "$authority" in
        \[*\]*)
            return 0
            ;;
        *:*)
            host="${authority%%:*}"
            port="${authority##*:}"
            ;;
        *)
            host="$authority"
            ;;
    esac
    case "$port" in
        ""|*[!0-9]*) port="" ;;
    esac
    [ -z "$host" ] && return 0
    case "$host" in
        *[!0-9.]*) ;;
        *) return 0 ;;
    esac
    local ip=$(nslookup "$host" "$dns_server" 2>/dev/null | awk -v dns="$dns_server" '
        /Address/ {
            for(i=1; i<=NF; i++) {
                if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i != dns && $i != "127.0.0.1" && $i != "0.0.0.0") {
                    ip=$i
                }
            }
        }
        END { print ip }
    ')

    local resolve_str=""
    if [ -n "$ip" ]; then
        if [ -n "$port" ] && [ "$port" != "443" ] && [ "$port" != "80" ]; then
            resolve_str="--resolve $host:$port:$ip --resolve $host:443:$ip --resolve $host:80:$ip"
        else
            resolve_str="--resolve $host:443:$ip --resolve $host:80:$ip"
        fi
    fi

    # [B-002-Fix] Resolve GitHub redirect domains to prevent curl timeout
    if [ "$host" = "github.com" ] || [ "$host" = "raw.githubusercontent.com" ]; then
        local extra_domains="release-assets.githubusercontent.com objects.githubusercontent.com"
        for ed in $extra_domains; do
            local e_ip=$(nslookup "$ed" "$dns_server" 2>/dev/null | awk -v dns="$dns_server" '
                /Address/ {
                    for(i=1; i<=NF; i++) {
                        if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i != dns && $i != "127.0.0.1" && $i != "0.0.0.0") {
                            ip=$i
                        }
                    }
                }
                END { print ip }
            ')
            if [ -n "$e_ip" ]; then
                resolve_str="${resolve_str:+$resolve_str }--resolve $ed:443:$e_ip --resolve $ed:80:$e_ip"
            fi
        done
    fi
    echo "$resolve_str"
}

interface_dns() (
    dns_list=""
    if [ "$(uci -q get mosdns.config.custom_local_dns)" = "1" ]; then
        dns_list="$(uci -q get mosdns.config.local_dns)"
    else
        peerdns=$(uci -q get network.wan.peerdns)
        proto=$(uci -q get network.wan.proto)
        if [ "$peerdns" = "0" ] || [ "$proto" = "static" ]; then
            dns_list="$(uci -q get network.wan.dns)"
        else
            interface_status=$(ubus call network.interface.wan status 2>/dev/null)
            if [ -n "$interface_status" ]; then
                dns0=$(echo "$interface_status" | jsonfilter -e "@['dns-server'][0]" 2>/dev/null)
                dns1=$(echo "$interface_status" | jsonfilter -e "@['dns-server'][1]" 2>/dev/null)
                [ -n "$dns0" ] && dns_list="$dns0"
                [ -n "$dns1" ] && dns_list="${dns_list:+$dns_list }$dns1"
            fi
        fi
    fi
    if [ -n "$dns_list" ]; then
        echo "$dns_list"
    else
        echo "119.29.29.29 223.5.5.5"
    fi
)

get_adlist() (
    mkdir -p /var/lock 2>/dev/null
    exec 6>/var/lock/mosdns_adlist_dir.lock
    flock -x 6 2>/dev/null || true
    adblock=$(uci -q get mosdns.config.adblock)
    if [ "$adblock" = 1 ]; then
        mkdir -p /etc/mosdns/rule/adlist
        ad_source=$(uci -q get mosdns.config.ad_source)
        for url in $ad_source;
        do
            if [ "$url" = 'geosite.dat' ]; then
                echo "/var/mosdns/geosite_category-ads-all.txt"
            elif echo "$url" | grep -Eq "^file://" ; then
                echo "$url" | sed 's/^file:\/\///'
            else
                bn=$(basename -- "$url")
                echo "/etc/mosdns/rule/adlist/$bn"
                [ ! -f "/etc/mosdns/rule/adlist/$bn" ] && touch "/etc/mosdns/rule/adlist/$bn"
            fi
        done
    else
        rm -rf /etc/mosdns/rule/adlist /etc/mosdns/rule/.ad_source
        touch /var/mosdns/disable-ads.txt
        echo "/var/mosdns/disable-ads.txt"
    fi
)

adlist_cleanup() {
    [ -n "$AD_TMPDIR" ] && rm -rf "$AD_TMPDIR"
    [ -n "$new_dir" ] && rm -rf "$new_dir"
    [ -n "$src_tmp" ] && rm -rf "$src_tmp"
    flock -u 8 2>/dev/null || true
    exec 8>&- 2>/dev/null || true
}

adlist_update() {
    has_update=0
    [ "$(uci -q get mosdns.config.adblock)" != 1 ] && return 0
    local lock_file=/var/lock/mosdns_ad_update.lock
    mkdir -p /var/lock 2>/dev/null
    exec 8>"$lock_file"
    if ! flock -xn 8 2>/dev/null; then
        exec 8>&- 2>/dev/null || true
        return 0
    fi

    local ad_source AD_TMPDIR="" new_dir="" src_tmp="" gh_proxy mirror url filename full_url resolve_args
    trap 'adlist_cleanup; trap - INT TERM; exit 130' INT
    trap 'adlist_cleanup; trap - INT TERM; exit 143' TERM

    ad_source=$(uci -q get mosdns.config.ad_source)
    AD_TMPDIR=$(mktemp -d /tmp/mosdns_adlist.XXXXXX 2>/dev/null) || {
        AD_TMPDIR="/tmp/mosdns_adlist.$$"
        rm -rf "$AD_TMPDIR"
        mkdir -p "$AD_TMPDIR" || {
            trap - INT TERM
            adlist_cleanup
            return 1
        }
    }
    : > "$AD_TMPDIR/.ad_source"

    for url in $ad_source; do
        if [ "$url" != "geosite.dat" ] && ! echo "$url" | grep -Eq "^file://"; then
            has_update=1
            echo "$url" >> "$AD_TMPDIR/.ad_source"
            filename=$(basename -- "$url")
            mirror=""
            if echo "$url" | grep -Eq "^https://raw.githubusercontent.com"; then
                mirror=$(get_github_proxy_prefix) || mirror=""
            fi
            full_url="$mirror$url"
            resolve_args=$(get_curl_resolve_args "$full_url")
            echo -e "Downloading $full_url"
            if ! curl $resolve_args --connect-timeout 5 -m 90 --ipv4 -fSLo "$AD_TMPDIR/$filename" -- "$full_url"; then
                echo -e "\e[1;31mRules download failed: $full_url"
                has_update=0
                trap - INT TERM
                adlist_cleanup
                return 1
            fi
        fi
    done

    mkdir -p /etc/mosdns/rule
    src_tmp="/etc/mosdns/rule/.ad_source.new.$$"
    if [ "$has_update" -eq 1 ]; then
        new_dir="/etc/mosdns/rule/adlist.new.$$"
        local old_dir="/etc/mosdns/rule/adlist.old.$$"
        rm -rf "$new_dir" "$old_dir"
        mkdir -p "$new_dir"
        if \cp -a "$AD_TMPDIR"/* "$new_dir/"; then
            rm -f "$new_dir/.ad_source"
            if ! (
                mkdir -p /var/lock 2>/dev/null
                exec 6>/var/lock/mosdns_adlist_dir.lock
                flock -x 6 2>/dev/null || true
                if [ -d /etc/mosdns/rule/adlist ]; then
                    mv /etc/mosdns/rule/adlist "$old_dir" || exit 1
                fi
                if ! mv "$new_dir" /etc/mosdns/rule/adlist; then
                    [ -d "$old_dir" ] && mv "$old_dir" /etc/mosdns/rule/adlist
                    exit 1
                fi
                rm -rf "$old_dir"
            ); then
                echo -e "[UPD-B003-②] ⚠️ Failed to move adlist files."
                has_update=0
                trap - INT TERM
                adlist_cleanup
                return 1
            fi
            new_dir=""
            \cp -f "$AD_TMPDIR/.ad_source" "$src_tmp" && mv -f "$src_tmp" /etc/mosdns/rule/.ad_source && src_tmp=""
        else
            echo -e "[UPD-B003-②] ⚠️ Failed to copy adlist files."
            has_update=0
            trap - INT TERM
            adlist_cleanup
            return 1
        fi
    else
        \cp -f "$AD_TMPDIR/.ad_source" "$src_tmp" && mv -f "$src_tmp" /etc/mosdns/rule/.ad_source && src_tmp=""
    fi

    trap - INT TERM
    adlist_cleanup
    return 0
}

geodat_update() (
    lock_file=/var/lock/mosdns_geodat_update.lock
    work_dir=""
    v2ray_tmp=""
    gh_proxy=""
    mirror=""
    mkdir -p /var/lock 2>/dev/null
    exec 7>"$lock_file"
    if ! flock -xn 7 2>/dev/null; then
        echo "GeoData update already in progress." >&2
        exit 1
    fi
    trap 'rc=$?; [ -n "$work_dir" ] && rm -rf "$work_dir"; [ -n "$v2ray_tmp" ] && rm -rf "$v2ray_tmp"; trap - EXIT INT TERM; exit $rc' EXIT
    trap '[ -n "$work_dir" ] && rm -rf "$work_dir"; [ -n "$v2ray_tmp" ] && rm -rf "$v2ray_tmp"; trap - EXIT INT TERM; exit 130' INT
    trap '[ -n "$work_dir" ] && rm -rf "$work_dir"; [ -n "$v2ray_tmp" ] && rm -rf "$v2ray_tmp"; trap - EXIT INT TERM; exit 143' TERM
    work_dir=$(mktemp -d /tmp/mosdns_geodat.XXXXXX 2>/dev/null) || {
        work_dir="/tmp/mosdns_geodat.$$"
        rm -rf "$work_dir"
        mkdir -p "$work_dir" || exit 1
    }
    mirror=$(get_github_proxy_prefix) || mirror=""
    # geoip.dat - cn-private
    geoip_type=$(uci -q get mosdns.config.geoip_type || echo "geoip-only-cn-private")
    geoip_url="${mirror}https://github.com/Loyalsoldier/geoip/releases/latest/download/${geoip_type}.dat"
    geoip_args=$(get_curl_resolve_args "$geoip_url")
    echo -e "Downloading $geoip_url"
    curl $geoip_args --connect-timeout 5 -m 120 --ipv4 -fSLo "$work_dir/geoip.dat" -- "$geoip_url"
    if [ $? -ne 0 ]; then
        echo -e "[UPD-B001-②] ⚠️ geoip.dat download failed."
        rm -rf "$work_dir"
        exit 1
    fi
    # checksum - geoip.dat
    geosum_url="${mirror}https://github.com/Loyalsoldier/geoip/releases/latest/download/${geoip_type}.dat.sha256sum"
    geosum_args=$(get_curl_resolve_args "$geosum_url")
    echo -e "Downloading $geosum_url"
    curl $geosum_args --connect-timeout 5 -m 20 --ipv4 -fSLo "$work_dir/geoip.dat.sha256sum" -- "$geosum_url"
    if [ $? -ne 0 ]; then
        echo -e "[UPD-B001-③] ⚠️ geoip.dat.sha256sum download failed."
        rm -rf "$work_dir"
        exit 1
    fi
    if [ "$(sha256sum "$work_dir/geoip.dat" | awk '{print $1}')" != "$(cat "$work_dir/geoip.dat.sha256sum" | awk '{print $1}')" ]; then
        echo -e "\e[1;31mgeoip.dat checksum error"
        rm -rf "$work_dir"
        exit 1
    fi

    # geosite.dat
    geosite_url="${mirror}https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat"
    geosite_args=$(get_curl_resolve_args "$geosite_url")
    echo -e "Downloading $geosite_url"
    curl $geosite_args --connect-timeout 5 -m 120 --ipv4 -fSLo "$work_dir/geosite.dat" -- "$geosite_url"
    if [ $? -ne 0 ]; then
        echo -e "[UPD-B001-④] ⚠️ geosite.dat download failed."
        rm -rf "$work_dir"
        exit 1
    fi
    # checksum - geosite.dat
    geositesum_url="${mirror}https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat.sha256sum"
    geositesum_args=$(get_curl_resolve_args "$geositesum_url")
    echo -e "Downloading $geositesum_url"
    curl $geositesum_args --connect-timeout 5 -m 20 --ipv4 -fSLo "$work_dir/geosite.dat.sha256sum" -- "$geositesum_url"
    if [ $? -ne 0 ]; then
        echo -e "[UPD-B001-⑤] ⚠️ geosite.dat.sha256sum download failed."
        rm -rf "$work_dir"
        exit 1
    fi
    if [ "$(sha256sum "$work_dir/geosite.dat" | awk '{print $1}')" != "$(cat "$work_dir/geosite.dat.sha256sum" | awk '{print $1}')" ]; then
        echo -e "\e[1;31mgeosite.dat checksum error"
        rm -rf "$work_dir"
        exit 1
    fi
    rm -rf "$work_dir"/*.sha256sum
    v2ray_tmp="/usr/share/v2ray_tmp.$$"
    rm -rf "$v2ray_tmp"
    mkdir -p "$v2ray_tmp"
    if ! \cp -a "$work_dir/geoip.dat" "$work_dir/geosite.dat" "$v2ray_tmp/"; then
        echo -e "[UPD-B004-①] ⚠️ Failed to copy dat files to $v2ray_tmp"
        rm -rf "$work_dir" "$v2ray_tmp"
        exit 1
    fi
    mkdir -p /usr/share/v2ray
    if ! mv -f "$v2ray_tmp/geoip.dat" /usr/share/v2ray/geoip.dat || \
       ! mv -f "$v2ray_tmp/geosite.dat" /usr/share/v2ray/geosite.dat; then
        echo -e "[UPD-B004-②] ⚠️ Failed to install dat files to /usr/share/v2ray"
        rm -rf "$work_dir" "$v2ray_tmp"
        exit 1
    fi
    rm -rf "$work_dir" "$v2ray_tmp"
)

restart_service() {
    /etc/init.d/mosdns restart 7>&- 8>&-
}

flush_cache() {
    local api_port
    api_port=$(uci -q get mosdns.config.listen_port_api)
    [ -n "$api_port" ] || api_port="9091"
    curl -fsS -- "http://127.0.0.1:${api_port}/plugins/lazy_cache/flush" || exit 1
}

v2dat_dump() {
    # env
    v2dat_dir=/usr/share/v2ray
    adblock=$(uci -q get mosdns.config.adblock)
    ad_source=$(uci -q get mosdns.config.ad_source)
    configfile=$(uci -q get mosdns.config.configfile)
    streaming_media=$(uci -q get mosdns.config.custom_stream_media_dns)
    mkdir -p /var/mosdns
    # Atomic staging directory prevents deleting/truncating live /var/mosdns/geo*.txt
    # while a running mosdns instance or concurrent reload reads them.
    local stage_dir="/var/mosdns/.stage.$$"
    local unpack_ok=1
    rm -rf "$stage_dir"
    mkdir -p "$stage_dir" || return 1
    if [ "$configfile" = "/var/etc/mosdns.json" ]; then
        # default config
        v2dat unpack geoip -o "$stage_dir" -f cn "$v2dat_dir/geoip.dat" || unpack_ok=0
        v2dat unpack geosite -o "$stage_dir" -f cn -f apple -f 'geolocation-!cn' "$v2dat_dir/geosite.dat" || unpack_ok=0
        if [ "$adblock" = 1 ] && echo "$ad_source" | grep -Fq "geosite.dat"; then
            v2dat unpack geosite -o "$stage_dir" -f category-ads-all "$v2dat_dir/geosite.dat" || unpack_ok=0
        fi
        if [ "$streaming_media" = 1 ]; then
            v2dat unpack geosite -o "$stage_dir" -f netflix -f disney -f hulu "$v2dat_dir/geosite.dat" || unpack_ok=0
        else
            touch "$stage_dir/geosite_disney.txt" "$stage_dir/geosite_netflix.txt" "$stage_dir/geosite_hulu.txt" || unpack_ok=0
        fi
        if [ "$unpack_ok" -eq 1 ]; then
            [ -s "$stage_dir/geosite_apple.txt" ] && [ -s "$stage_dir/geosite_geolocation-!cn.txt" ] || unpack_ok=0
            if [ "$adblock" = 1 ] && echo "$ad_source" | grep -Fq "geosite.dat"; then
                [ -s "$stage_dir/geosite_category-ads-all.txt" ] || unpack_ok=0
            fi
            if [ "$streaming_media" = 1 ]; then
                [ -s "$stage_dir/geosite_netflix.txt" ] && [ -s "$stage_dir/geosite_disney.txt" ] && [ -s "$stage_dir/geosite_hulu.txt" ] || unpack_ok=0
            fi
        fi
    else
        # custom config
        v2dat unpack geoip -o "$stage_dir" -f cn "$v2dat_dir/geoip.dat" || unpack_ok=0
        v2dat unpack geosite -o "$stage_dir" -f cn -f 'geolocation-!cn' "$v2dat_dir/geosite.dat" || unpack_ok=0
        geoip_tags=$(uci -q get mosdns.config.geoip_tags)
        geosite_tags=$(uci -q get mosdns.config.geosite_tags)
        if [ -n "$geoip_tags" ]; then
            v2dat unpack geoip -o "$stage_dir" $(echo "$geoip_tags" | sed -r 's/[^[:space:]]+/-f &/g') "$v2dat_dir/geoip.dat" || unpack_ok=0
        fi
        if [ -n "$geosite_tags" ]; then
            v2dat unpack geosite -o "$stage_dir" $(echo "$geosite_tags" | sed -r 's/[^[:space:]]+/-f &/g') "$v2dat_dir/geosite.dat" || unpack_ok=0
        fi
        if [ "$unpack_ok" -eq 1 ]; then
            [ -s "$stage_dir/geosite_geolocation-!cn.txt" ] || unpack_ok=0
        fi
    fi
    if [ "$unpack_ok" -eq 1 ] && [ -s "$stage_dir/geoip_cn.txt" ] && [ -s "$stage_dir/geosite_cn.txt" ]; then
        for f in "$stage_dir"/*.txt; do
            if [ -e "$f" ]; then
                mv -f "$f" /var/mosdns/ || {
                    echo "[INIT-B001-stage] ❌ Failed to promote $f to /var/mosdns/"
                    rm -rf "$stage_dir"
                    return 1
                }
            fi
        done
        rm -rf "$stage_dir"
        return 0
    else
        echo "[INIT-B001-stage] ❌ v2dat_dump staging failed (unpack_ok=$unpack_ok), keeping existing /var/mosdns files"
        rm -rf "$stage_dir"
        return 1
    fi
}

case $script_action in
    "dns")
        interface_dns
    ;;
    "adlist")
        get_adlist
    ;;
    "geodata")
        geodat_update && adlist_update && restart_service
    ;;
    "logfile")
        logfile_path
    ;;
    "adlist_update")
        if adlist_update; then
            if [ "${has_update:-0}" -eq 1 ]; then
                restart_service
            fi
        else
            exit 1
        fi
    ;;
    "flush")
        flush_cache
    ;;
    "v2dat_dump")
        v2dat_dump
    ;;
    "printlog")
        print_logfile
    ;;
    "cleanlog")
        clean_logfile
    ;;
    "logrotate")
        rotate_logfile "$2" "$3"
    ;;
    "version")
        mosdns version
    ;;
    *)
        exit 0
    ;;
esac
