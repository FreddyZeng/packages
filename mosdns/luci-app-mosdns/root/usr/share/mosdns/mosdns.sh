#!/bin/sh

script_action=${1}

logfile_path() {
    configfile=$(uci -q get mosdns.config.configfile)
    if [ "$configfile" = "/var/etc/mosdns.json" ]; then
        uci -q get mosdns.config.log_file
    else
        [ ! -f /etc/mosdns/config_custom.yaml ] && exit 1
        awk '/^log:/{f=1;next}f==1{if($0~/file:/){print;exit}if($0~/^[^ ]/)exit}' /etc/mosdns/config_custom.yaml | grep -Eo "/[^'\"]+"
    fi
}

print_logfile() {
    cat $(logfile_path);
}

clean_logfile() {
    true > $(logfile_path);
}

get_curl_resolve_args() {
    local url="$1"
    local dns_server="119.29.29.29"
    local domain=$(echo "$url" | awk -F/ '{print $3}')
    [ -z "$domain" ] && return
    local ip=$(nslookup "$domain" "$dns_server" 2>/dev/null | awk -v dns="$dns_server" '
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
        resolve_str="--resolve $domain:443:$ip --resolve $domain:80:$ip"
    else
        resolve_str="--resolve $domain:443:119.29.29.29 --resolve $domain:80:119.29.29.29"
    fi

    # [B-002-Fix] Resolve GitHub redirect domains to prevent curl timeout
    if [ "$domain" = "github.com" ] || [ "$domain" = "raw.githubusercontent.com" ]; then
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
                resolve_str="$resolve_str --resolve $ed:443:$e_ip --resolve $ed:80:$e_ip"
            else
                resolve_str="$resolve_str --resolve $ed:443:119.29.29.29 --resolve $ed:80:119.29.29.29"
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
    adblock=$(uci -q get mosdns.config.adblock)
    if [ "$adblock" = 1 ]; then
        mkdir -p /etc/mosdns/rule/adlist
        ad_source=$(uci -q get mosdns.config.ad_source)
        for url in $ad_source;
        do
            if [ $(echo $url) = 'geosite.dat' ]; then
                echo "/var/mosdns/geosite_category-ads-all.txt"
            elif echo "$url" | grep -Eq "^file://" ; then
                echo "$url" | sed 's/file:\/\///'
            else
                echo "/etc/mosdns/rule/adlist/$(basename $url)"
                [ ! -f "/etc/mosdns/rule/adlist/$(basename $url)" ] && touch /etc/mosdns/rule/adlist/$(basename $url)
            fi
        done
    else
        rm -rf /etc/mosdns/rule/adlist /etc/mosdns/rule/.ad_source
        touch /var/mosdns/disable-ads.txt
        echo "/var/mosdns/disable-ads.txt"
    fi
)

adlist_update() {
    [ "$(uci -q get mosdns.config.adblock)" != 1 ] && return 0
    lock_file=/var/lock/mosdns_ad_update.lock
    ad_source=$(uci -q get mosdns.config.ad_source)
    : > /etc/mosdns/rule/.ad_source
    if [ -f "$lock_file" ]; then
        has_update=0
        exit 0
    else
        : > $lock_file
    fi
    AD_TMPDIR=$(mktemp -d) || exit 1
    has_update=0
    for url in $ad_source;
    do
        if [ "$url" != "geosite.dat" ] && [ $(echo "$url" | grep -c -E "^file://") -eq 0 ]; then
            has_update=1
            echo "$url" >> /etc/mosdns/rule/.ad_source
            filename=$(basename $url)
            if echo "$url" | grep -Eq "^https://raw.githubusercontent.com" ; then
                [ -n "$(uci -q get mosdns.config.github_proxy)" ] && mirror="$(uci -q get mosdns.config.github_proxy)/"
            else
                mirror=""
            fi
            local full_url="$mirror$url"
            local resolve_args=$(get_curl_resolve_args "$full_url")
            echo -e "Downloading $full_url"
            curl $resolve_args --connect-timeout 5 -m 90 --ipv4 -kfSLo "$AD_TMPDIR/$filename" "$full_url"
        fi
    done
    if [ $? -ne 0 ]; then
        echo -e "\e[1;31mRules download failed."
        rm -rf "$AD_TMPDIR" "$lock_file"
        exit 1
    else
        [ $has_update -eq 1 ] && {
            mkdir -p /etc/mosdns/rule/adlist.new
            \cp -a "$AD_TMPDIR"/* /etc/mosdns/rule/adlist.new/
            if [ $? -eq 0 ]; then
                [ -d /etc/mosdns/rule/adlist ] && rm -rf /etc/mosdns/rule/adlist
                mv /etc/mosdns/rule/adlist.new /etc/mosdns/rule/adlist
            else
                echo -e "[UPD-B003-②] ⚠️ Failed to copy adlist files."
                rm -rf /etc/mosdns/rule/adlist.new
            fi
        }
    fi
    rm -rf "$AD_TMPDIR" "$lock_file"
}

geodat_update() (
    TMPDIR=$(mktemp -d) || exit 1
    [ -n "$(uci -q get mosdns.config.github_proxy)" ] && mirror="$(uci -q get mosdns.config.github_proxy)/"
    # geoip.dat - cn-private
    geoip_type=$(uci -q get mosdns.config.geoip_type || echo "geoip-only-cn-private")
    local geoip_url="${mirror}https://github.com/Loyalsoldier/geoip/releases/latest/download/${geoip_type}.dat"
    local geoip_args=$(get_curl_resolve_args "$geoip_url")
    echo -e "Downloading $geoip_url"
    curl $geoip_args --connect-timeout 5 -m 120 --ipv4 -kfSLo "$TMPDIR/geoip.dat" "$geoip_url"
    if [ $? -ne 0 ]; then
        echo -e "[UPD-B001-②] ⚠️ geoip.dat download failed."
        rm -rf "$TMPDIR"
        exit 1
    fi
    # checksum - geoip.dat
    local geosum_url="${mirror}https://github.com/Loyalsoldier/geoip/releases/latest/download/${geoip_type}.dat.sha256sum"
    local geosum_args=$(get_curl_resolve_args "$geosum_url")
    echo -e "Downloading $geosum_url"
    curl $geosum_args --connect-timeout 5 -m 20 --ipv4 -kfSLo "$TMPDIR/geoip.dat.sha256sum" "$geosum_url"
    if [ $? -ne 0 ]; then
        echo -e "[UPD-B001-③] ⚠️ geoip.dat.sha256sum download failed."
        rm -rf "$TMPDIR"
        exit 1
    fi
    if [ "$(sha256sum "$TMPDIR/geoip.dat" | awk '{print $1}')" != "$(cat "$TMPDIR/geoip.dat.sha256sum" | awk '{print $1}')" ]; then
        echo -e "\e[1;31mgeoip.dat checksum error"
        rm -rf "$TMPDIR"
        exit 1
    fi

    # geosite.dat
    local geosite_url="${mirror}https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat"
    local geosite_args=$(get_curl_resolve_args "$geosite_url")
    echo -e "Downloading $geosite_url"
    curl $geosite_args --connect-timeout 5 -m 120 --ipv4 -kfSLo "$TMPDIR/geosite.dat" "$geosite_url"
    if [ $? -ne 0 ]; then
        echo -e "[UPD-B001-④] ⚠️ geosite.dat download failed."
        rm -rf "$TMPDIR"
        exit 1
    fi
    # checksum - geosite.dat
    local geositesum_url="${mirror}https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat.sha256sum"
    local geositesum_args=$(get_curl_resolve_args "$geositesum_url")
    echo -e "Downloading $geositesum_url"
    curl $geositesum_args --connect-timeout 5 -m 20 --ipv4 -kfSLo "$TMPDIR/geosite.dat.sha256sum" "$geositesum_url"
    if [ $? -ne 0 ]; then
        echo -e "[UPD-B001-⑤] ⚠️ geosite.dat.sha256sum download failed."
        rm -rf "$TMPDIR"
        exit 1
    fi
    if [ "$(sha256sum "$TMPDIR/geosite.dat" | awk '{print $1}')" != "$(cat "$TMPDIR/geosite.dat.sha256sum" | awk '{print $1}')" ]; then
        echo -e "\e[1;31mgeosite.dat checksum error"
        rm -rf "$TMPDIR"
        exit 1
    fi
    rm -rf "$TMPDIR"/*.sha256sum
    mkdir -p /usr/share/v2ray_tmp
    \cp -a "$TMPDIR"/* /usr/share/v2ray_tmp/
    if [ $? -ne 0 ]; then
        echo -e "[UPD-B004-①] ⚠️ Failed to copy dat files to /usr/share/v2ray_tmp"
        rm -rf "$TMPDIR" /usr/share/v2ray_tmp
        exit 1
    fi
    mkdir -p /usr/share/v2ray
    mv -f /usr/share/v2ray_tmp/geoip.dat /usr/share/v2ray/geoip.dat
    mv -f /usr/share/v2ray_tmp/geosite.dat /usr/share/v2ray/geosite.dat
    rm -rf "$TMPDIR" /usr/share/v2ray_tmp
)

restart_service() {
    /etc/init.d/mosdns restart
}

flush_cache() {
    curl -s 127.0.0.1:$(uci -q get mosdns.config.listen_port_api)/plugins/lazy_cache/flush || exit 1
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
    rm -rf "$stage_dir"
    mkdir -p "$stage_dir" || return 1
    if [ "$configfile" = "/var/etc/mosdns.json" ]; then
        # default config
        v2dat unpack geoip -o "$stage_dir" -f cn "$v2dat_dir/geoip.dat"
        v2dat unpack geosite -o "$stage_dir" -f cn -f apple -f 'geolocation-!cn' "$v2dat_dir/geosite.dat"
        [ "$adblock" = 1 ] && [ $(echo "$ad_source" | grep -c geosite.dat) -ge '1' ] && v2dat unpack geosite -o "$stage_dir" -f category-ads-all "$v2dat_dir/geosite.dat"
        if [ "$streaming_media" = 1 ]; then
            v2dat unpack geosite -o "$stage_dir" -f netflix -f disney -f hulu "$v2dat_dir/geosite.dat"
        else
            touch "$stage_dir/geosite_disney.txt" "$stage_dir/geosite_netflix.txt" "$stage_dir/geosite_hulu.txt"
        fi
    else
        # custom config
        v2dat unpack geoip -o "$stage_dir" -f cn "$v2dat_dir/geoip.dat"
        v2dat unpack geosite -o "$stage_dir" -f cn -f 'geolocation-!cn' "$v2dat_dir/geosite.dat"
        geoip_tags=$(uci -q get mosdns.config.geoip_tags)
        geosite_tags=$(uci -q get mosdns.config.geosite_tags)
        [ -n "$geoip_tags" ] && v2dat unpack geoip -o "$stage_dir" $(echo "$geoip_tags" | sed -r 's/\S+/-f &/g') "$v2dat_dir/geoip.dat"
        [ -n "$geosite_tags" ] && v2dat unpack geosite -o "$stage_dir" $(echo "$geosite_tags" | sed -r 's/\S+/-f &/g') "$v2dat_dir/geosite.dat"
    fi
    if [ -s "$stage_dir/geoip_cn.txt" ] && [ -s "$stage_dir/geosite_cn.txt" ]; then
        for f in "$stage_dir"/*.txt; do
            [ -e "$f" ] && mv -f "$f" /var/mosdns/
        done
        rm -rf "$stage_dir"
        return 0
    else
        echo "[INIT-B001-stage] ❌ v2dat_dump staging failed (geoip_cn or geosite_cn empty), keeping existing /var/mosdns files"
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
        adlist_update && [ "$has_update" -eq 1 ] && restart_service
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
    "version")
        mosdns version
    ;;
    *)
        exit 0
    ;;
esac
