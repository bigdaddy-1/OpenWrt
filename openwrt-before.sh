#!/bin/bash
#
# Copyright (c) 2019-2020 P3TERX <https://p3terx.com>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#
# https://github.com/P3TERX/Actions-OpenWrt
# File name: diy-part1.sh
# Description: OpenWrt DIY script part 1 (Before Update feeds)
#

# Uncomment a feed source
#sed -i 's/^#\(.*helloworld\)/\1/' feeds.conf.default

# Add a feed source
#echo 'src-git helloworld https://github.com/fw876/helloworld' >>feeds.conf.default
#echo 'src-git passwall https://github.com/xiaorouji/openwrt-passwall' >>feeds.conf.default

# libcronet (sing-box Naive) is only packaged in immortalwrt. Keep luci, routing,
# telephony, and the NSS feeds from the tree.
sed -i 's|^src-git packages .*|src-git packages https://github.com/immortalwrt/packages.git;master|' feeds.conf.default

# 自定义插件
# Modify default frpc-upx
git clone https://github.com/kuoruan/openwrt-upx.git ./package/openwrt-upx
# git clone https://github.com/rufengsuixing/luci-app-zerotier.git ./package/luci-app-zerotier
git clone https://github.com/jerrykuku/luci-theme-argon.git ./package/luci-theme-argon

# Modify default mdns config
cat > ./mdns <<\EOF
config mdns_repeater 'main'
        option enable '1'
        list interface 'br-lan'
        list interface 'ztj32b5oay'
EOF

# Modify default ttyd config
cat > ./ttyd <<\EOF
config ttyd
        option command '/bin/login -f root'
        option debug '7'
EOF

# Modify default SING-BOX config
cat > ./sing-box <<\EOF
#!/bin/sh /etc/rc.common

START=98
USE_PROCD=1
EXTRA_COMMANDS="run_instance update"

CONFIG_URL=SURL
SELECTED_MODE="${SELECTED_MODE:-tun}"
SKG_ID=65534
TUN_REDIRECT_PORT=8011
TPROXY_REDIRECT_PORT=8012
DNS_REDIRECT_PORT=5253
FWMARK_MAIN=255
FWMARK_POLICY_ROUTING=101
POLICY_ROUTE_TABLE=9000
TUN_INTERFACE=tun0
ZT_INTERFACE="$(uci -q get network.zerotier.device)"
LAN_INTERFACE="$(uci -q get network.lan.device)"
LOOP_INTERFACE="$(uci -q get network.loopback.device)"

APPBINARY=/usr/bin/sing-box
DIRECTORY=/etc/sing-box/
CONFIGFILE=/etc/sing-box/config.json
LINKFILE="/etc/nftables.d/singbox-${SELECTED_MODE}.nft"
NFTFILE="/tmp/singbox-${SELECTED_MODE}.nft"
capabilities='cap_dac_override,cap_net_raw,cap_net_bind_service,cap_net_admin'

chown nobody:nogroup "$APPBINARY" 2>/dev/null

# One download round: up to 3 attempts. Returns 0 when the remote
# configuration was fetched; sets CONFIG_CHANGED=1 when the local file changed.
check_config_update() {
    [ -z "$CONFIG_URL" ] && return 0

    local tmpfile="/tmp/sing-box.config.tmp"
    local retries=0
    local max_retries=3
    local downloaded=0
    local remote_sha256 check_err

    while [ $retries -lt $max_retries ]; do
        if wget -qO "$tmpfile" --timeout=5 --tries=1 "$CONFIG_URL" && [ -s "$tmpfile" ]; then
            downloaded=1
            break
        fi
        retries=$((retries + 1))
        [ $retries -ge $max_retries ] && break
        echo "Failed to download configuration. Retrying ($retries/$max_retries)..."
        sleep 2
    done

    if [ "$downloaded" -ne 1 ]; then
        echo "Failed to download configuration after $max_retries retries."
        rm -f "$tmpfile"
        return 1
    fi

    remote_sha256=$(sha256sum "$tmpfile" | awk '{print $1}')
    if [ -f "$CONFIGFILE" ] && [ "$(sha256sum "$CONFIGFILE" | awk '{print $1}')" = "$remote_sha256" ]; then
        echo "No update is necessary, the local file is identical to the remote file..."
        rm -f "$tmpfile"
        return 0
    fi

    if ! check_err=$("$APPBINARY" check -c "$tmpfile" 2>&1); then
        echo "ERROR: downloaded configuration failed validation, keeping local configuration."
        [ -n "$check_err" ] && echo "$check_err"
        rm -f "$tmpfile"
        return 1
    fi

    if [ -f "$CONFIGFILE" ]; then
        echo "Configuration file changed, updating..."
    else
        echo "Configuration file not found, downloading..."
    fi
    chmod 644 "$tmpfile"
    mv -f "$tmpfile" "$CONFIGFILE"
    CONFIG_CHANGED=1
    return 0
}

generate_nftables_rules() {
    echo "Generating nftables rules for $SELECTED_MODE mode to $NFTFILE"

    cat >"$NFTFILE" <<NFT_EOF
    set localnetwork {
        type ipv4_addr
        flags interval, timeout
        timeout 1d
        elements = { 0.0.0.0/8 timeout never, 10.0.0.0/8 timeout never, 100.64.0.0/10 timeout never, 127.0.0.0/8 timeout never, 169.254.0.0/16 timeout never, 172.16.0.0/12 timeout never, 192.168.0.0/16 timeout never, 224.0.0.0/3 timeout never }
    }

    set localnetwork6 {
        type ipv6_addr
        flags interval, timeout
        timeout 1d
        elements = { fc00::/7 timeout never, ff00::/8 timeout never, fe80::/10 timeout never, 2002::/16 timeout never, ::/127 timeout never, 2001::/32 timeout never, 2001:db8::/32 timeout never, 100::/64 timeout never, 64:ff9b::/96 timeout never, ::ffff:0.0.0.0/96 timeout never }
    }

    chain proxy_prerouting {
        type filter hook prerouting priority mangle; policy accept;
NFT_EOF
    if [ "$SELECTED_MODE" == "tproxy" ]; then
        cat >>"$NFTFILE" <<NFT_EOF
        socket transparent 1 accept
NFT_EOF
    elif [ "$SELECTED_MODE" == "tun" ]; then
        cat >>"$NFTFILE" <<NFT_EOF
        ct state { established,related } accept
NFT_EOF
    fi
    cat >>"$NFTFILE" <<NFT_EOF
        ct direction reply return
        ip daddr @localnetwork meta mark set 0xff return
        ip6 daddr @localnetwork6 meta mark set 0xff return
        iifname "$ZT_INTERFACE" meta mark set 0xff return
NFT_EOF
    if [ "$SELECTED_MODE" == "tproxy" ]; then
        cat >>"$NFTFILE" <<NFT_EOF
        meta l4proto { tcp,udp } ct state new ct mark set 0xff
        ct mark 0xff meta l4proto { tcp,udp } mark set "$FWMARK_POLICY_ROUTING" tproxy to :"$TPROXY_REDIRECT_PORT"
NFT_EOF
    elif [ "$SELECTED_MODE" == "tun" ]; then
        cat >>"$NFTFILE" <<NFT_EOF
        iifname "$TUN_INTERFACE" meta mark set 0xff return
        meta l4proto udp ct state new mark set "$FWMARK_POLICY_ROUTING"
NFT_EOF
    fi
    cat >>"$NFTFILE" <<NFT_EOF
    }

    chain proxy_output {
        type route hook output priority mangle; policy accept;
        ct state { established, related } accept
        skgid == "$SKG_ID" return
        ip daddr @localnetwork return
        ip6 daddr @localnetwork6 return
        oifname "$ZT_INTERFACE" return
NFT_EOF
    if [ "$SELECTED_MODE" == "tproxy" ]; then
        cat >>"$NFTFILE" <<NFT_EOF
        meta l4proto { tcp, udp } mark set "$FWMARK_POLICY_ROUTING"
NFT_EOF
    fi
    if [ "$SELECTED_MODE" == "tun" ]; then
        cat >>"$NFTFILE" <<NFT_EOF
        oifname "$TUN_INTERFACE" return
        meta l4proto udp ct state new mark set "$FWMARK_POLICY_ROUTING"
NFT_EOF
    fi
    cat >>"$NFTFILE" <<NFT_EOF
    }

    chain nat_optnat {
        type nat hook output priority -100; policy accept;
        meta skgid "$SKG_ID" return
        fib daddr type local meta nfproto ipv4 meta l4proto { tcp, udp } th dport 53 dnat to :"$DNS_REDIRECT_PORT"
        fib daddr type local meta nfproto ipv6 meta l4proto { tcp, udp } th dport 53 dnat to :"$DNS_REDIRECT_PORT"
NFT_EOF
    if [ "$SELECTED_MODE" == "tun" ]; then
        cat >>"$NFTFILE" <<NFT_EOF
        ip daddr @localnetwork return
        ip6 daddr @localnetwork6 return
        oifname "$ZT_INTERFACE" return
        meta l4proto tcp jump nat_redir
NFT_EOF
    fi
    cat >>"$NFTFILE" <<NFT_EOF
    }

    chain nat_dstnat {
        type nat hook prerouting priority dstnat; policy accept;
        meta l4proto { tcp, udp } th dport 53 redirect to :"$DNS_REDIRECT_PORT"
NFT_EOF
    if [ "$SELECTED_MODE" == "tun" ]; then
        cat >>"$NFTFILE" <<NFT_EOF
        iifname "$ZT_INTERFACE" return
        iifname "$TUN_INTERFACE" return
        meta mark 0xff return
        meta l4proto tcp jump nat_redir
NFT_EOF
    fi
    cat >>"$NFTFILE" <<NFT_EOF
    }

NFT_EOF

    if [ "$SELECTED_MODE" == "tun" ]; then
        cat >>"$NFTFILE" <<NFT_EOF
    chain nat_pstnat {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "$TUN_INTERFACE" return comment "\Disable NAT for TUN IPv4 & IPv6\"
    }

    chain nat_redir {
        meta l4proto tcp redirect to :"$TUN_REDIRECT_PORT"
    }

    chain input {
        type filter hook input priority filter; policy accept;
        iifname "$TUN_INTERFACE" accept comment "\Allow traffic from TUN to router\"
    }

    chain forward {
        type filter hook forward priority filter; policy drop;
        oifname "$TUN_INTERFACE" accept comment "\Sing-box TUN Forward\"
        iifname "$TUN_INTERFACE" accept comment "\Sing-box TUN Forward\"
    }
NFT_EOF
    fi

    cleanup_tunnel_routing

    ln -sf "$NFTFILE" "$LINKFILE"

    ip rule add fwmark "$FWMARK_MAIN" lookup main pref 101 2>/dev/null
    ip rule add fwmark "$FWMARK_POLICY_ROUTING" iif "$LAN_INTERFACE" table "$POLICY_ROUTE_TABLE" pref 10 2>/dev/null
    ip rule add fwmark "$FWMARK_POLICY_ROUTING" iif "$LOOP_INTERFACE" table "$POLICY_ROUTE_TABLE" pref 11 2>/dev/null

    ip -6 rule add fwmark "$FWMARK_MAIN" lookup main pref 101 2>/dev/null
    ip -6 rule add fwmark "$FWMARK_POLICY_ROUTING" iif "$LAN_INTERFACE" table "$POLICY_ROUTE_TABLE" pref 10 2>/dev/null
    ip -6 rule add fwmark "$FWMARK_POLICY_ROUTING" iif "$LOOP_INTERFACE" table "$POLICY_ROUTE_TABLE" pref 11 2>/dev/null

    if [ "$SELECTED_MODE" == "tproxy" ]; then
        ip -6 route add local default dev lo table "$POLICY_ROUTE_TABLE" 2>/dev/null
        ip route add local default dev lo table "$POLICY_ROUTE_TABLE" 2>/dev/null
    elif [ "$SELECTED_MODE" == "tun" ]; then
        setup_tun
    fi
}

setup_tun() {
    ip link set "$TUN_INTERFACE" down 2>/dev/null
    ip tuntap del dev "$TUN_INTERFACE" mode tun 2>/dev/null
    ip tuntap add dev "$TUN_INTERFACE" mode tun user root 2>/dev/null
    ip link set "$TUN_INTERFACE" up 2>/dev/null
    ip route replace default dev "$TUN_INTERFACE" table "$POLICY_ROUTE_TABLE" 2>/dev/null
    ip -6 route replace default dev "$TUN_INTERFACE" table "$POLICY_ROUTE_TABLE" 2>/dev/null
}

run_instance() {
    exec 1000>&-
    [ "$SELECTED_MODE" == "tun" ] && setup_tun
    exec capsh --caps="${capabilities}+eip" -- -c "capsh --user=nobody --addamb='${capabilities}' -- -c '$APPBINARY run -c $CONFIGFILE --disable-color'"
}

cleanup_tunnel_routing() {
    ip rule del fwmark $FWMARK_MAIN lookup main 2>/dev/null
    ip -6 rule del fwmark $FWMARK_MAIN lookup main 2>/dev/null
    ip rule del table $POLICY_ROUTE_TABLE 2>/dev/null
    ip -6 rule del table $POLICY_ROUTE_TABLE 2>/dev/null
    ip route flush table $POLICY_ROUTE_TABLE 2>/dev/null
    ip -6 route flush table $POLICY_ROUTE_TABLE 2>/dev/null

    ip link set "$TUN_INTERFACE" down 2>/dev/null
    ip tuntap del dev "$TUN_INTERFACE" mode tun 2>/dev/null
}

cleanup_nftables() {
    local nft_path="/etc/nftables.d/singbox-*.nft"
    local nft_file=$(ls ${nft_path} 2>/dev/null | head -n 1)

    if [ -n "$nft_file" ]; then
        CURRENT_MODE=$(basename "$nft_file" | sed -E 's/singbox-(.*)\.nft/\1/')
    else
        CURRENT_MODE="inactive"
    fi

    rm -f ${nft_path} >/dev/null 2>&1
}

# procd instance "update": download now, then every 60 seconds until it
# succeeds once. Restart the service only if the configuration changed, or if
# the service was waiting for a missing configuration ($1 = start).
update() {
    exec 1000>&-
    CONFIG_CHANGED=0
    until check_config_update; do
        if [ -s "$CONFIGFILE" ]; then
            echo "Keeping local configuration. Will retry every 60 seconds.."
        else
            echo "ERROR: $CONFIGFILE is missing. Will retry every 60 seconds.."
        fi
        sleep 60
    done
    if [ -s "$CONFIGFILE" ] && { [ "$CONFIG_CHANGED" -eq 1 ] || [ "$1" = start ]; }; then
        echo "Restarting SING-BOX ($SELECTED_MODE) to apply the configuration.."
        ubus call rc init '{"name":"sing-box","action":"restart"}'
    fi
}

start_service() {
    local wait_config=
    cleanup_nftables
    if [ -s "$CONFIGFILE" ] && "$APPBINARY" check -c "$CONFIGFILE" >/dev/null 2>&1; then
        echo "Using local configuration. Generating nftables rules..."
        generate_nftables_rules
        procd_open_instance
        procd_set_param respawn 3600 5 10
        procd_set_param netdev "$ZT_INTERFACE"
        procd_set_param command /etc/init.d/sing-box run_instance
        procd_set_param stdout 1
        procd_set_param stderr 1
        procd_close_instance
        echo "SING-BOX ($SELECTED_MODE) has been successfully started.."
    else
        wait_config=start
        if [ -s "$CONFIGFILE" ]; then
            echo "ERROR: $CONFIGFILE failed validation. SING-BOX will start after a valid configuration is downloaded.."
        else
            echo "ERROR: $CONFIGFILE is missing. SING-BOX will start after it is downloaded.."
        fi
    fi

    procd_open_instance update
    procd_set_param command /etc/init.d/sing-box update $wait_config
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
    /etc/init.d/firewall restart >/dev/null 2>&1
}

restart() {
    if procd_running sing-box; then
        stop
    fi
    start
}

reload_service() {
    restart
}

stop_service() {
    cleanup_nftables
}

service_stopped() {
    cleanup_tunnel_routing
    echo "SING-BOX ($CURRENT_MODE) service has been stopped.."
    /etc/init.d/firewall restart >/dev/null 2>&1
}
EOF

# Modify default MOSDNS config
cat > ./mosdns <<\EOF
#!/bin/sh /etc/rc.common

START=99
USE_PROCD=1
EXTRA_COMMANDS="update"

APPBINARY=/usr/bin/mosdns
DIRECTORY=/etc/mosdns
CONFIGFILE=$DIRECTORY/config.yaml
RULE_FILES="direct-list.txt apple-cn.txt cn.txt private.txt"
capabilities='cap_net_bind_service,cap_net_admin'

chown network:nogroup "$APPBINARY" 2>/dev/null

files_ready() {
    local name
    for name in $RULE_FILES; do
        [ -s "$DIRECTORY/$name" ] || return 1
    done
}

# One download round: up to 3 attempts. Returns 0 only when every file was
# fetched; sets FILES_CHANGED=1 when a file was replaced.
check_files() {
    local rules="https://raw.githubusercontent.com/Loyalsoldier/v2ray-rules-dat/release/"
    local geoip="https://raw.githubusercontent.com/Loyalsoldier/geoip/release/text/"
    local attempt=1

    download() {
        local name="$1"
        local base="$2"
        local path="$DIRECTORY/$name"
        local tmp="$path.download.$attempt"
        local fetch="SURL2/convert/_start_/${base}${name}/_end_/${name}?type=plain-text&target=plain-text&del=true"

        if wget -q --timeout=30 --tries=1 -O "$tmp" "$fetch" && [ -s "$tmp" ]; then
            if [ -f "$path" ] && [ "$(sha256sum <"$tmp" | awk '{print $1}')" = "$(sha256sum <"$path" | awk '{print $1}')" ]; then
                rm -f "$tmp"
                echo "$name is identical to the local file, no update is necessary."
            else
                mv "$tmp" "$path"
                chmod 644 "$path"
                FILES_CHANGED=1
                echo "$name changed, updated."
            fi
            return 0
        fi
        rm -f "$tmp"
        if [ -s "$path" ]; then
            echo "Download failed for $name, keeping existing file."
        else
            echo "Failed to download $name"
        fi
        return 1
    }

    umask 022
    while :; do
        local failed=0 name
        for name in direct-list.txt apple-cn.txt; do
            download "$name" "$rules" || failed=1
        done
        for name in cn.txt private.txt; do
            download "$name" "$geoip" || failed=1
        done
        if [ "$failed" -eq 0 ]; then
            echo "File download operation completed."
            return 0
        fi
        [ "$attempt" -ge 3 ] && return 1
        echo "Download attempt $attempt failed. Retrying in 3 seconds..."
        attempt=$((attempt + 1))
        sleep 3
    done
}

# procd instance "update": download now, then every 60 seconds until it
# succeeds once. Restart the service only if a file changed, or if the
# service was waiting for missing files ($1 = start).
update() {
    exec 1000>&-
    FILES_CHANGED=0
    until check_files; do
        if files_ready; then
            echo "Download failed, using existing local files in $DIRECTORY. Will retry every 60 seconds.."
        else
            echo "ERROR: required mosdns files are missing. Will retry every 60 seconds.."
        fi
        sleep 60
    done
    if [ "$FILES_CHANGED" -eq 1 ] || [ "$1" = start ]; then
        echo "Restarting MOS-DNS to apply the downloaded files.."
        ubus call rc init '{"name":"mosdns","action":"restart"}'
    fi
}

start_service() {
    local wait_files=
    if files_ready; then
        procd_open_instance
        procd_set_param command capsh --caps="${capabilities}+eip" -- -c "capsh --user=network --addamb='${capabilities}' -- -c '$APPBINARY start -d $DIRECTORY -c $CONFIGFILE'"
        procd_set_param stdout 1
        procd_set_param stderr 1
        procd_close_instance
        echo "MOS-DNS service has been successfully started."
    else
        wait_files=start
        echo "ERROR: required mosdns files are missing. MOS-DNS will start after they are downloaded.."
    fi

    procd_open_instance update
    procd_set_param command /etc/init.d/mosdns update $wait_files
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}

restart() {
    if procd_running mosdns; then
        stop
    fi
    start
}

reload_service() {
    restart
}

service_stopped() {
    echo "MOS-DNS service has been stopped."
}
EOF

# Modify default packages
clone_sparse_checkout() {
    local repo_url=$1
    local branch=$2
    local sparse_checkout_files=("${@:3}")

    rm -rf .git
    git init
    git remote add -f origin "$repo_url"
    git config core.sparsecheckout true

    for file in "${sparse_checkout_files[@]}"; do
        echo "$file" >>.git/info/sparse-checkout
    done

    git pull origin "$branch"
}
mkdir -p ./package/luci-data
cd ./package/luci-data
clone_sparse_checkout "https://github.com/immortalwrt/packages.git" "master" "mosdns" "sing-box"
mv ./net/mosdns/ ./net/sing-box/ ..
clone_sparse_checkout "https://github.com/immortalwrt/luci.git" "master" "luci-app-zerotier"
