#!/bin/sh
# 99-custom.sh 就是immortalwrt固件首次启动时运行的脚本 位于固件内的/etc/uci-defaults/99-custom.sh
# Log file for debugging
LOGFILE="/etc/config/uci-defaults-log.txt"
echo "Starting 99-custom.sh at $(date)" >>$LOGFILE
# 设置默认防火墙规则，方便单网口虚拟机首次访问 WebUI 
# 因为本项目中 单网口模式是dhcp模式 直接就能上网并且访问web界面 避免新手每次都要修改/etc/config/network中的静态ip
# 当你刷机运行后 都调整好了 你完全可以在web页面自行关闭 wan口防火墙的入站数据
# 具体操作方法：网络——防火墙 在wan的入站数据 下拉选项里选择 拒绝 保存并应用即可。
uci set firewall.@zone[1].input='ACCEPT'

# 设置主机名映射，解决安卓原生 TV 无法联网的问题
uci add dhcp domain
uci set "dhcp.@domain[-1].name=time.android.com"
uci set "dhcp.@domain[-1].ip=203.107.6.88"

# 检查配置文件pppoe-settings是否存在 该文件由build.sh动态生成
SETTINGS_FILE="/etc/config/pppoe-settings"
if [ ! -f "$SETTINGS_FILE" ]; then
    echo "PPPoE settings file not found. Skipping." >>$LOGFILE
else
    # 读取pppoe信息($enable_pppoe、$pppoe_account、$pppoe_password)
    . "$SETTINGS_FILE"
fi

# 检查配置文件network-settings是否存在 该文件由 GitHub Actions 工作流动态生成
# 提供变量：$network_mode（dhcp/static）、$static_ip、$static_gateway、$static_netmask、$static_dns
# 仅对单网口设备（旁路由场景）生效；多网口设备此文件被忽略
network_mode="dhcp"
static_ip=""
static_gateway=""
static_netmask=""
static_dns=""
NET_SETTINGS_FILE="/etc/config/network-settings"
# 仅允许 IPv4 字符与点；DNS 字段额外允许空格（多个 DNS）
# 注意：这里使用 while/read 解析 KEY=VALUE 而不是 . source 文件，
# 防止文件内容含 $(...) / 反引号等 shell 元字符在首启时被作为命令执行（命令注入纵深防御）
if [ ! -f "$NET_SETTINGS_FILE" ]; then
    echo "network-settings file not found. Using default dhcp mode." >>$LOGFILE
else
    while IFS='=' read -r _nk _nv; do
        # 跳过空行与注释
        case "$_nk" in
            ''|'#'*) continue ;;
        esac
        # 统一去除值的 CR/LF 与首尾空白
        _nv=$(echo "$_nv" | tr -d '\r\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        case "$_nk" in
            network_mode)
                # 白名单：仅接受 dhcp / static
                case "$_nv" in
                    dhcp|static) network_mode="$_nv" ;;
                    *) echo "network-settings: ignore invalid network_mode='$_nv'" >>$LOGFILE ;;
                esac
                ;;
            static_ip)
                # 白名单：只允许数字与点
                case "$_nv" in
                    ''|*[!0-9.]*) [ -n "$_nv" ] && echo "network-settings: ignore invalid static_ip='$_nv'" >>$LOGFILE ;;
                    *) static_ip="$_nv" ;;
                esac
                ;;
            static_gateway)
                case "$_nv" in
                    ''|*[!0-9.]*) [ -n "$_nv" ] && echo "network-settings: ignore invalid static_gateway='$_nv'" >>$LOGFILE ;;
                    *) static_gateway="$_nv" ;;
                esac
                ;;
            static_netmask)
                case "$_nv" in
                    ''|*[!0-9.]*) [ -n "$_nv" ] && echo "network-settings: ignore invalid static_netmask='$_nv'" >>$LOGFILE ;;
                    *) static_netmask="$_nv" ;;
                esac
                ;;
            static_dns)
                # DNS 字段允许空格分隔多个 IP；先归一化逗号/分号到空格
                _nv=$(echo "$_nv" | tr ',;' '  ')
                case "$_nv" in
                    *[!0-9.\ ]*) echo "network-settings: ignore invalid static_dns='$_nv'" >>$LOGFILE ;;
                    *) static_dns="$_nv" ;;
                esac
                ;;
        esac
    done < "$NET_SETTINGS_FILE"
    unset _nk _nv
    echo "network-settings loaded: mode=$network_mode ip=$static_ip gw=$static_gateway dns='$static_dns'" >>$LOGFILE
fi

# 1. 先获取所有物理接口列表
ifnames=""
for iface in /sys/class/net/*; do
    iface_name=$(basename "$iface")
    if [ -e "$iface/device" ] && echo "$iface_name" | grep -Eq '^eth|^en'; then
        ifnames="$ifnames $iface_name"
    fi
done
ifnames=$(echo "$ifnames" | awk '{$1=$1};1')

count=$(echo "$ifnames" | wc -w)
echo "Detected physical interfaces: $ifnames" >>$LOGFILE
echo "Interface count: $count" >>$LOGFILE

# 2. 根据板子型号映射WAN和LAN接口
board_name=$(cat /tmp/sysinfo/board_name 2>/dev/null || echo "unknown")
echo "Board detected: $board_name" >>$LOGFILE

wan_ifname=""
lan_ifnames=""
# 此处特殊处理个别开发板网口顺序问题
case "$board_name" in
    "radxa,e20c"|"friendlyarm,nanopi-r5c")
        wan_ifname="eth1"
        lan_ifnames="eth0"
        echo "Using $board_name mapping: WAN=$wan_ifname LAN=$lan_ifnames" >>"$LOGFILE"
        ;;
    *)
        # 默认第一个接口为WAN，其余为LAN
        wan_ifname=$(echo "$ifnames" | awk '{print $1}')
        lan_ifnames=$(echo "$ifnames" | cut -d ' ' -f2-)
        echo "Using default mapping: WAN=$wan_ifname LAN=$lan_ifnames" >>"$LOGFILE"
        ;;
esac

# 3. 配置网络
if [ "$count" -eq 1 ]; then
    if [ "$network_mode" = "static" ] && [ -n "$static_ip" ] && [ -n "$static_gateway" ]; then
        # 单网口设备，旁路由静态 IP 模式
        uci set network.lan.proto='static'
        uci set network.lan.ipaddr="$static_ip"
        uci set network.lan.netmask="${static_netmask:-255.255.255.0}"
        uci set network.lan.gateway="$static_gateway"
        uci -q delete network.lan.dns
        if [ -n "$static_dns" ]; then
            for d in $static_dns; do
                uci add_list network.lan.dns="$d"
            done
        else
            # 未填写 DNS 时退化为网关
            uci add_list network.lan.dns="$static_gateway"
        fi
        uci commit network

        # 旁路由：关闭 LAN 上的 DHCPv4 服务器（避免与上游主路由 DHCP 抢答），保留 dnsmasq DNS 转发
        uci set dhcp.lan.ignore='1'
        # 一并关闭 IPv6 RA/DHCPv6 派发，防止与上游主路由抢 IPv6 默认网关
        uci set dhcp.lan.dhcpv6='disabled'
        uci set dhcp.lan.ra='disabled'
        uci -q delete dhcp.lan.ra_flags
        uci commit dhcp

        echo "single-nic static mode applied: ip=$static_ip mask=${static_netmask:-255.255.255.0} gw=$static_gateway dns='$static_dns'" >>$LOGFILE
    else
        # 单网口设备，DHCP 模式（默认）
        uci set network.lan.proto='dhcp'
        uci -q delete network.lan.ipaddr
        uci -q delete network.lan.netmask
        uci -q delete network.lan.gateway
        uci -q delete network.lan.dns
        uci commit network

        # 清理可能从上一版 static 模式残留的 dhcp.lan 配置（幂等：让 dhcp 模式始终回到 OpenWrt 默认）
        # 场景：用户先刷 static 模式 → sysupgrade 保留配置 → 再刷 dhcp 模式新固件时若不还原会留下 ignore=1
        uci -q delete dhcp.lan.ignore
        uci -q delete dhcp.lan.dhcpv6
        uci -q delete dhcp.lan.ra
        uci -q delete dhcp.lan.ra_flags
        uci commit dhcp

        echo "single-nic dhcp mode applied (dhcp.lan residuals cleaned)" >>$LOGFILE
    fi
elif [ "$count" -gt 1 ]; then
    # 多网口设备配置
    # 配置WAN
    uci set network.wan=interface
    uci set network.wan.device="$wan_ifname"
    uci set network.wan.proto='dhcp'

    # 配置WAN6
    uci set network.wan6=interface
    uci set network.wan6.device="$wan_ifname"
    uci set network.wan6.proto='dhcpv6'

    # 查找 br-lan 设备 section
    section=$(uci show network | awk -F '[.=]' '/\.@?device\[[0-9]+\]\.name=.br-lan.$/ {print $2; exit}')
    if [ -z "$section" ]; then
        echo "error：cannot find device 'br-lan'." >>$LOGFILE
    else
        # 删除原有ports
        uci -q delete "network.$section.ports"
        # 添加LAN接口端口
        for port in $lan_ifnames; do
            uci add_list "network.$section.ports"="$port"
        done
        echo "Updated br-lan ports: $lan_ifnames" >>$LOGFILE
    fi

    # LAN口设置静态IP
    uci set network.lan.proto='static'
    # 多网口设备 支持修改为别的管理后台地址 在Github Action 的UI上自行输入即可 
    uci set network.lan.netmask='255.255.255.0'
    # 设置路由器管理后台地址
    IP_VALUE_FILE="/etc/config/custom_router_ip.txt"
    if [ -f "$IP_VALUE_FILE" ]; then
        CUSTOM_IP=$(cat "$IP_VALUE_FILE")
        # 用户在UI上设置的路由器后台管理地址
        uci set network.lan.ipaddr=$CUSTOM_IP
        echo "custom router ip is $CUSTOM_IP" >> $LOGFILE
    else
        uci set network.lan.ipaddr='192.168.100.1'
        echo "default router ip is 192.168.100.1" >> $LOGFILE
    fi

    # PPPoE设置
    echo "enable_pppoe value: $enable_pppoe" >>$LOGFILE
    if [ "$enable_pppoe" = "yes" ]; then
        echo "PPPoE enabled, configuring..." >>$LOGFILE
        uci set network.wan.proto='pppoe'
        uci set network.wan.username="$pppoe_account"
        uci set network.wan.password="$pppoe_password"
        uci set network.wan.peerdns='1'
        uci set network.wan.auto='1'
        uci set network.wan6.proto='none'
        echo "PPPoE config done." >>$LOGFILE
    else
        echo "PPPoE not enabled." >>$LOGFILE
    fi

    uci commit network
fi

# 设置所有网口可访问网页终端
uci delete ttyd.@ttyd[0].interface

# 设置所有网口可连接 SSH
uci set dropbear.@dropbear[0].Interface=''
uci commit

# 设置编译作者信息
FILE_PATH="/etc/openwrt_release"
NEW_DESCRIPTION="Packaged by wukongdaily"
sed -i "s/DISTRIB_DESCRIPTION='[^']*'/DISTRIB_DESCRIPTION='$NEW_DESCRIPTION'/" "$FILE_PATH"

# 若luci-app-advancedplus (进阶设置)已安装 则去除zsh的调用 防止命令行报 /usb/bin/zsh: not found的提示
if [ -f /usr/lib/lua/luci/controller/advancedplus.lua ]; then
    sed -i '/\/usr\/bin\/zsh/d' /etc/profile
    sed -i '/\/bin\/zsh/d' /etc/init.d/advancedplus
    sed -i '/\/usr\/bin\/zsh/d' /etc/init.d/advancedplus
    echo "fix ttyd show msg: /usb/bin/zsh: not found" >>$LOGFILE
fi

# 只有安装了 luci-app-quickfile 才执行
if [ -f /usr/bin/quickfile ]; then
    uci set nginx.global.uci_enable='true'
    uci del nginx._lan 2>/dev/null
    uci del nginx._redirect2ssl 2>/dev/null

    uci add nginx server
    uci rename nginx.@server[-1]='_lan'

    uci set nginx._lan.server_name='_lan'
    uci add_list nginx._lan.listen='80 default_server'
    uci add_list nginx._lan.listen='[::]:80 default_server'
    uci add_list nginx._lan.include='conf.d/*.locations'
    uci set nginx._lan.access_log='off; # logd openwrt'

    uci commit nginx
    echo "fix quickfile nginx config" >>$LOGFILE
fi

# 若安装了dockerd 则设置docker的防火墙规则
# 扩大docker涵盖的子网范围 '172.16.0.0/12'
# 方便各类docker容器的端口顺利通过防火墙 
if command -v dockerd >/dev/null 2>&1; then
    echo "检测到 Docker，正在配置防火墙规则..."
    FW_FILE="/etc/config/firewall"

    # 删除所有名为 docker 的 zone
    uci delete firewall.docker

    # 先获取所有 forwarding 索引，倒序排列删除
    for idx in $(uci show firewall | grep "=forwarding" | cut -d[ -f2 | cut -d] -f1 | sort -rn); do
        src=$(uci get firewall.@forwarding[$idx].src 2>/dev/null)
        dest=$(uci get firewall.@forwarding[$idx].dest 2>/dev/null)
        echo "Checking forwarding index $idx: src=$src dest=$dest"
        if [ "$src" = "docker" ] || [ "$dest" = "docker" ]; then
            echo "Deleting forwarding @forwarding[$idx]"
            uci delete firewall.@forwarding[$idx]
        fi
    done
    # 提交删除
    uci commit firewall

# 追加新的 zone + forwarding 配置
cat <<EOF >>"$FW_FILE"

config zone 'docker'
  option input 'ACCEPT'
  option output 'ACCEPT'
  option forward 'ACCEPT'
  option name 'docker'
  list subnet '172.16.0.0/12'

config forwarding
  option src 'docker'
  option dest 'lan'

config forwarding
  option src 'docker'
  option dest 'wan'

config forwarding
  option src 'lan'
  option dest 'docker'
EOF

else
    echo "未检测到 Docker，跳过防火墙配置。"
fi

exit 0
