#!/bin/sh
# OpenWrt 24.x VPN Kit Installer (v2rayA + Watchdog + /vpn-status/ + Re:filter + Kill Switch + AI Hook)
# Usage on router:
#   sh install.sh                  # full install (with Kill Switch & AI hook)
#   sh install.sh --no-killswitch  # install Kill Switch file as .off (can enable later in /vpn-status/)
#   sh install.sh --no-ai-hook     # skip expanded AI/dev domain hook (good for parents' router)
set -e

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
FILES="$SCRIPT_DIR/files"

WITH_KS=1
WITH_AI=1
for arg in "$@"; do
    case "$arg" in
        --no-killswitch) WITH_KS=0 ;;
        --no-ai-hook) WITH_AI=0 ;;
        -h|--help)
            echo "Usage: sh $0 [--no-killswitch] [--no-ai-hook]"
            exit 0
            ;;
    esac
done

echo "==> Checking prerequisites..."
for bin in v2raya xray curl nft fw4 uci; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        echo "ERROR: '$bin' not found. Install required packages first:"
        echo "  opkg update && opkg install v2raya xray-core curl ca-bundle kmod-nft-tproxy"
        exit 1
    fi
done

echo "==> Installing scripts & web status UI..."
mkdir -p /usr/bin /etc/hotplug.d/iface /etc/nftables.d /etc/v2raya/confdir /www/cgi-bin /www/vpn-status /usr/share/xray /usr/share/v2ray /tmp/vpn-watchdog

cp "$FILES/usr/bin/vpn-watchdog.sh" /usr/bin/vpn-watchdog.sh
cp "$FILES/usr/bin/update-refilter.sh" /usr/bin/update-refilter.sh
cp "$FILES/etc/hotplug.d/iface/99-restart-v2raya" /etc/hotplug.d/iface/99-restart-v2raya
cp "$FILES/www/cgi-bin/vpn-status" /www/cgi-bin/vpn-status
cp "$FILES/www/vpn-status/index.html" /www/vpn-status/index.html
ln -sf /tmp/vpn-watchdog/status.json /www/vpn-status/status.json
chmod +x /usr/bin/vpn-watchdog.sh /usr/bin/update-refilter.sh /etc/hotplug.d/iface/99-restart-v2raya /www/cgi-bin/vpn-status

echo "==> Installing v2rayA confdir overrides (lightweight logs + clean DNS)..."
cp "$FILES/etc/v2raya/confdir/97-log-warn.json" /etc/v2raya/confdir/97-log-warn.json
cp "$FILES/etc/v2raya/confdir/99-dns.json" /etc/v2raya/confdir/99-dns.json

if [ "$WITH_AI" -eq 1 ]; then
    echo "==> Installing AI/Dev proxy hook..."
    cp "$FILES/usr/bin/v2raya-ai-hook.sh" /usr/bin/v2raya-ai-hook.sh
    cp "$FILES/etc/v2raya/ai-proxy-domains.txt" /etc/v2raya/ai-proxy-domains.txt
    chmod +x /usr/bin/v2raya-ai-hook.sh
    uci set v2raya.config.core_hook='/usr/bin/v2raya-ai-hook.sh'
fi

echo "==> Configuring v2rayA UCI..."
uci set v2raya.config.enabled='1'
uci set v2raya.config.address='0.0.0.0:2017'
uci set v2raya.config.ipv6_support='auto'
uci set v2raya.config.nftables_support='auto'
uci set v2raya.config.log_level='warn'
uci set v2raya.config.log_max_days='1'
uci set v2raya.config.log_disable_color='1'
uci set v2raya.config.v2ray_confdir='/etc/v2raya/confdir'
uci commit v2raya

echo "==> Configuring Kill Switch (auto-detecting WAN l3_device)..."
WAN_DEV=$(ubus call network.interface.wan status 2>/dev/null | awk -F'"' '/"l3_device":/{print $4; exit}')
OIFS='"wan", "pppoe-wan", "wan6"'
if [ -n "$WAN_DEV" ] && [ "$WAN_DEV" != "wan" ] && [ "$WAN_DEV" != "pppoe-wan" ] && [ "$WAN_DEV" != "wan6" ]; then
    OIFS="$OIFS, "$WAN_DEV""
fi

KS_TARGET="/etc/nftables.d/99-vpn-killswitch.nft"
[ "$WITH_KS" -eq 0 ] && KS_TARGET="/etc/nftables.d/99-vpn-killswitch.nft.off"
cat > "$KS_TARGET" <<EOF
# VPN Kill Switch (LAN -> WAN bypass protection)
chain vpn_killswitch_forward {
    type filter hook forward priority -1; policy accept;
    iifname "br-lan" oifname { $OIFS } meta l4proto { tcp, udp } counter reject comment "VPN Kill Switch: block direct LAN->WAN bypass"
}
EOF

if [ "$WITH_KS" -eq 1 ]; then
    fw4 check
    fw4 reload
fi

echo "==> Setting up Re:filter asset symlinks if missing..."
[ -e /usr/share/xray/geoip.dat ] || ln -sf ../v2ray/geoip.dat /usr/share/xray/geoip.dat
[ -e /usr/share/xray/geosite.dat ] || ln -sf ../v2ray/geosite.dat /usr/share/xray/geosite.dat

echo "==> Configuring cron (watchdog */2, Re:filter 05:00, weekly reboot Sun 05:05)..."
touch /etc/crontabs/root
grep -qF '/usr/bin/vpn-watchdog.sh' /etc/crontabs/root || echo '*/2 * * * * /usr/bin/vpn-watchdog.sh >/dev/null 2>&1' >> /etc/crontabs/root
grep -qF '/usr/bin/update-refilter.sh' /etc/crontabs/root || echo '0 5 * * * /usr/bin/update-refilter.sh >/dev/null 2>&1' >> /etc/crontabs/root
grep -qF 'touch /etc/banner && reboot' /etc/crontabs/root || echo '5 5 * * 0 sleep 70 && touch /etc/banner && reboot' >> /etc/crontabs/root
/etc/init.d/cron enable >/dev/null 2>&1 || true
/etc/init.d/cron restart >/dev/null 2>&1 || true

echo "==> Registering files in /etc/sysupgrade.conf..."
for p in     /usr/bin/vpn-watchdog.sh     /etc/hotplug.d/iface/99-restart-v2raya     /www/vpn-status     /www/cgi-bin/vpn-status     /usr/bin/update-refilter.sh     /etc/v2raya/confdir     /etc/v2raya/profiles     /etc/nftables.d/99-vpn-killswitch.nft     /usr/bin/v2raya-ai-hook.sh     /etc/v2raya/ai-proxy-domains.txt     /etc/v2raya/bolt.db     /etc/crontabs/root; do
    grep -qxF "$p" /etc/sysupgrade.conf 2>/dev/null || echo "$p" >> /etc/sysupgrade.conf
done

echo "==> Enabling & restarting v2rayA..."
/etc/init.d/v2raya enable >/dev/null 2>&1 || true
/etc/init.d/v2raya restart >/dev/null 2>&1 || true

echo ""
echo "DONE! Next steps:"
echo "  1. Open v2rayA Web UI: http://<router-ip>:2017/ -> add subscription & paste RoutingA rules."
echo "  2. Run once to download Re:filter lists: /usr/bin/update-refilter.sh"
echo "  3. Open VPN status panel: http://<router-ip>/vpn-status/"
echo "  4. Optional XHTTP+xmux override: edit files/etc/v2raya/confdir/98-xhttp-example.json.template"
echo "     and copy to /etc/v2raya/confdir/98-xhttp.json (chmod 600), then /etc/init.d/v2raya restart."
