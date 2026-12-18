#!/bin/sh
# OpenWrt VPN Watchdog (v2rayA)
# State & logs live in /tmp (RAM tmpfs) — zero flash wear.

STATE_DIR="/tmp/vpn-watchdog"
LOCK_DIR="$STATE_DIR/lock"
STATE_FILE="$STATE_DIR/state"
EVENTS_FILE="$STATE_DIR/events.log"
STATUS_JSON="$STATE_DIR/status.json"

PROXY_VPN="http://127.0.0.1:20171"
PROXY_RULE="http://127.0.0.1:20172"
FAIL_THRESHOLD=3
RESTART_COOLDOWN=300
MAX_EVENTS=40

MODE="${1:-auto}"

mkdir -p "$STATE_DIR"

# Atomic lock with stale-lock recovery (>120s)
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    if [ -d "$LOCK_DIR" ]; then
        LOCK_TS=$(cat "$LOCK_DIR/ts" 2>/dev/null || echo 0)
        NOW_CHK=$(date +%s)
        if [ $((NOW_CHK - LOCK_TS)) -gt 120 ]; then
            rm -rf "$LOCK_DIR"
            mkdir "$LOCK_DIR" 2>/dev/null || exit 0
        else
            exit 0
        fi
    else
        exit 0
    fi
fi
date +%s > "$LOCK_DIR/ts"
trap 'rm -rf "$LOCK_DIR"' EXIT

NOW_TS=$(date +%s)
NOW_STR=$(date '+%Y-%m-%d %H:%M:%S')

# Defaults
FAIL_COUNT=0
LAST_STATUS="unknown"
LAST_RESTART_TS=0
LAST_RESTART_STR=""
LAST_RESTART_REASON=""
RESTARTS_TOTAL=0
LAST_ISP_IP=""
LAST_VPN_IP=""
LAST_VPN_IP_TS=0
LAST_WAN_IP=""

[ -f "$STATE_FILE" ] && . "$STATE_FILE"

json_esc() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g; s/	/ /g' | tr -d '\r\n'
}

add_event() {
    local lvl="$1"
    local msg="$2"
    printf '%s|%s|%s\n' "$NOW_STR" "$lvl" "$msg" >> "$EVENTS_FILE"
    logger -t vpn-watchdog "[$lvl] $msg"
    if [ -f "$EVENTS_FILE" ]; then
        tail -n "$MAX_EVENTS" "$EVENTS_FILE" > "$EVENTS_FILE.tmp" && mv "$EVENTS_FILE.tmp" "$EVENTS_FILE"
    fi
}

find_vps_cfg() {
    VPS_CFG="/etc/v2raya/config.json"
    for f in /etc/v2raya/confdir/*.json; do
        [ -f "$f" ] && grep -q '"tag"[[:space:]]*:[[:space:]]*"proxy"' "$f" 2>/dev/null && VPS_CFG="$f"
    done
    VPS_HOST=$(awk 'BEGIN{RS="\"tag\"[[:space:]]*:[[:space:]]*\"proxy\""} NR==2{if(match($0,/"address"[[:space:]]*:[[:space:]]*"[^"]+"/)){s=substr($0,RSTART,RLENGTH); sub(/.*:[[:space:]]*"/,"",s); sub(/"$/,"",s); print s}}' "$VPS_CFG" 2>/dev/null)
    VPS_PORT=$(awk 'BEGIN{RS="\"tag\"[[:space:]]*:[[:space:]]*\"proxy\""} NR==2{if(match($0,/"port"[[:space:]]*:[[:space:]]*[0-9]+/)){s=substr($0,RSTART,RLENGTH); sub(/.*:[[:space:]]*/,"",s); print s}}' "$VPS_CFG" 2>/dev/null)
    [ -z "$VPS_HOST" ] && VPS_HOST=""
    [ -z "$VPS_PORT" ] && VPS_PORT="443"
}

find_vps_cfg

check_direct() {
    ping -c 1 -W 3 77.88.8.8 >/dev/null 2>&1 || ping -c 1 -W 3 77.88.8.1 >/dev/null 2>&1
}

check_tspu_tls_block() {
    [ -n "$VPS_HOST" ] || return 1
    local c80 c_tls
    c80=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 "http://$VPS_HOST/" 2>/dev/null)
    case "$c80" in
        200|301|302|307|308|400|403|404) ;;
        *) return 1 ;;
    esac
    c_tls=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 4 "https://$VPS_HOST:$VPS_PORT/" 2>/dev/null)
    [ "$c_tls" = "000" ] || [ -z "$c_tls" ]
}

check_vpn() {
    local out code secs ms
    out=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 6 -x "$PROXY_VPN" https://www.google.com/generate_204 2>/dev/null)
    code=$(printf '%s' "$out" | awk '{print $1}')
    secs=$(printf '%s' "$out" | awk '{print $2}')
    if [ "$code" = "204" ] || [ "$code" = "200" ]; then
        ms=$(awk -v s="${secs:-0}" 'BEGIN { printf "%d", s * 1000 }')
        printf 'OK %s' "$ms"
        return 0
    fi
    out=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 6 -x "$PROXY_VPN" https://cp.cloudflare.com/generate_204 2>/dev/null)
    code=$(printf '%s' "$out" | awk '{print $1}')
    secs=$(printf '%s' "$out" | awk '{print $2}')
    if [ "$code" = "204" ] || [ "$code" = "200" ]; then
        ms=$(awk -v s="${secs:-0}" 'BEGIN { printf "%d", s * 1000 }')
        printf 'OK %s' "$ms"
        return 0
    fi
    printf 'FAIL 0'
    return 1
}

get_ip_via() {
    local proxy="$1"
    local ip
    ip=$(curl -s --max-time 4 -x "$proxy" https://api.ipify.org 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
    if [ -z "$ip" ]; then
        ip=$(curl -s --max-time 4 -x "$proxy" https://ifconfig.me/ip 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
    fi
    printf '%s' "$ip"
}

get_isp_ip() {
    local ip
    ip=$(curl -s --max-time 4 -x "$PROXY_RULE" https://api.ipify.org 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
    if [ -z "$ip" ]; then
        ip=$(curl -s --max-time 4 -x "$PROXY_RULE" https://api.2ip.io/ 2>/dev/null | awk -F'"' '/"ip":/{print $4; exit}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
    fi
    printf '%s' "$ip"
}

KS_ON="/etc/nftables.d/99-vpn-killswitch.nft"
KS_OFF="/etc/nftables.d/99-vpn-killswitch.nft.off"
LOG_WARN_ON="/etc/v2raya/confdir/97-log-warn.json"
LOG_WARN_OFF="/etc/v2raya/confdir/97-log-warn.json.off"
ACTIVE_PROFILE="/etc/v2raya/confdir/98-xhttp.json"
PROFILE_PRIMARY="/etc/v2raya/profiles/primary.json"
PROFILE_BACKUP="/etc/v2raya/profiles/backup.json"

write_log_warn_file() {
    mkdir -p /etc/v2raya/confdir
    cat > "$LOG_WARN_ON" <<'LWEOF'
{
  "log": {
    "access": "none",
    "error": "",
    "loglevel": "warning"
  }
}
LWEOF
}

write_killswitch_file() {
    cat > "$KS_ON" <<'KSEOF'
# VPN Kill Switch (LAN -> WAN bypass protection)
chain vpn_killswitch_forward {
    type filter hook forward priority -1; policy accept;
    iifname "br-lan" oifname { "wan", "pppoe-wan", "wan6" } meta l4proto { tcp, udp } counter reject comment "VPN Kill Switch: block direct LAN->WAN bypass"
}
KSEOF
}

if [ "$MODE" = "--restart" ]; then
    REASON="${2:-Ручной перезапуск из веб-статуса}"
    add_event "warn" "$REASON — перезапускаю v2rayA..."
    /etc/init.d/v2raya restart >/dev/null 2>&1
    LAST_RESTART_TS=$NOW_TS
    LAST_RESTART_STR="$NOW_STR"
    LAST_RESTART_REASON="$REASON"
    RESTARTS_TOTAL=$((RESTARTS_TOTAL + 1))
    FAIL_COUNT=0
    LAST_VPN_IP_TS=0
    sleep 15
elif [ "$MODE" = "--killswitch-off" ]; then
    [ -f "$KS_ON" ] && mv "$KS_ON" "$KS_OFF"
    fw4 reload >/dev/null 2>&1
    nft delete chain inet fw4 vpn_killswitch_forward >/dev/null 2>&1 || true
    add_event "warn" "Kill Switch ОТКЛЮЧЁН — при падении v2rayA трафик LAN может идти напрямую в WAN"
elif [ "$MODE" = "--killswitch-on" ]; then
    if [ -f "$KS_OFF" ]; then
        mv "$KS_OFF" "$KS_ON"
    elif [ ! -f "$KS_ON" ]; then
        write_killswitch_file
    fi
    if fw4 check >/dev/null 2>&1; then
        fw4 reload >/dev/null 2>&1
        add_event "ok" "Kill Switch ВКЛЮЧЁН — прямой обход v2rayA (LAN -> WAN) заблокирован"
    else
        add_event "error" "Не удалось включить Kill Switch: ошибка проверки fw4"
    fi
elif [ "$MODE" = "--debug-on" ]; then
    [ -f "$LOG_WARN_ON" ] && mv "$LOG_WARN_ON" "$LOG_WARN_OFF"
    uci set v2raya.config.log_level='info'
    uci set v2raya.config.log_max_days='1'
    uci commit v2raya
    add_event "warn" "Включён режим подробных логов (info) для дебага — перезапускаю v2rayA..."
    /etc/init.d/v2raya restart >/dev/null 2>&1
    LAST_RESTART_TS=$NOW_TS
    LAST_RESTART_STR="$NOW_STR"
    LAST_RESTART_REASON="Включение дебаг-логов (info)"
    RESTARTS_TOTAL=$((RESTARTS_TOTAL + 1))
    FAIL_COUNT=0
    sleep 15
elif [ "$MODE" = "--debug-off" ]; then
    if [ -f "$LOG_WARN_OFF" ]; then
        mv "$LOG_WARN_OFF" "$LOG_WARN_ON"
    elif [ ! -f "$LOG_WARN_ON" ]; then
        write_log_warn_file
    fi
    uci set v2raya.config.log_level='warn'
    uci set v2raya.config.log_max_days='1'
    uci commit v2raya
    rm -f /var/log/v2raya/v2raya.*.log 2>/dev/null || true
    : > /var/log/v2raya/v2raya.log 2>/dev/null || true
    add_event "info" "Включён лёгкий режим логов (warn) и очищены логи в RAM — перезапускаю v2rayA..."
    /etc/init.d/v2raya restart >/dev/null 2>&1
    LAST_RESTART_TS=$NOW_TS
    LAST_RESTART_STR="$NOW_STR"
    LAST_RESTART_REASON="Переход на лёгкие логи (warn)"
    RESTARTS_TOTAL=$((RESTARTS_TOTAL + 1))
    FAIL_COUNT=0
    sleep 15
elif [ "$MODE" = "--use-backup" ]; then
    if [ -f "$PROFILE_BACKUP" ]; then
        mkdir -p /etc/v2raya/confdir
        cp "$PROFILE_BACKUP" "$ACTIVE_PROFILE.tmp" && chmod 600 "$ACTIVE_PROFILE.tmp" && mv "$ACTIVE_PROFILE.tmp" "$ACTIVE_PROFILE"
        add_event "warn" "Переключение на резервный узел VPN — перезапускаю v2rayA..."
        /etc/init.d/v2raya restart >/dev/null 2>&1
        LAST_RESTART_TS=$NOW_TS
        LAST_RESTART_STR="$NOW_STR"
        LAST_RESTART_REASON="Переключение на резервный узел"
        RESTARTS_TOTAL=$((RESTARTS_TOTAL + 1))
        FAIL_COUNT=0
        LAST_VPN_IP=""
        LAST_VPN_IP_TS=0
        sleep 15
    else
        add_event "error" "Не найден профиль резервного узла $PROFILE_BACKUP"
    fi
elif [ "$MODE" = "--use-primary" ]; then
    if [ -f "$PROFILE_PRIMARY" ]; then
        mkdir -p /etc/v2raya/confdir
        cp "$PROFILE_PRIMARY" "$ACTIVE_PROFILE.tmp" && chmod 600 "$ACTIVE_PROFILE.tmp" && mv "$ACTIVE_PROFILE.tmp" "$ACTIVE_PROFILE"
        add_event "ok" "Возврат на основной узел VPN — перезапускаю v2rayA..."
        /etc/init.d/v2raya restart >/dev/null 2>&1
        LAST_RESTART_TS=$NOW_TS
        LAST_RESTART_STR="$NOW_STR"
        LAST_RESTART_REASON="Возврат на основной узел"
        RESTARTS_TOTAL=$((RESTARTS_TOTAL + 1))
        FAIL_COUNT=0
        LAST_VPN_IP=""
        LAST_VPN_IP_TS=0
        sleep 15
    else
        add_event "error" "Не найден профиль основного узла $PROFILE_PRIMARY"
    fi
fi

find_vps_cfg

WAN_JSON=$(ubus call network.interface.wan status 2>/dev/null || true)
WAN_UP=$(printf '%s' "$WAN_JSON" | awk -F': ' '/"up":/{gsub(/[, ]/,"",$2); print $2; exit}')
WAN_UPTIME=$(printf '%s' "$WAN_JSON" | awk -F': ' '/"uptime":/{gsub(/[, ]/,"",$2); print $2; exit}')
WAN_LOCAL_IP=$(ip -4 addr show dev pppoe-wan 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)
[ -z "$WAN_LOCAL_IP" ] && WAN_LOCAL_IP=$(printf '%s' "$WAN_JSON" | awk -F'"' '/"address":/{print $4; exit}')

if [ -n "$WAN_LOCAL_IP" ] && [ -n "$LAST_WAN_IP" ] && [ "$WAN_LOCAL_IP" != "$LAST_WAN_IP" ]; then
    add_event "info" "Сменился WAN IP: $LAST_WAN_IP -> $WAN_LOCAL_IP"
fi
[ -n "$WAN_LOCAL_IP" ] && LAST_WAN_IP="$WAN_LOCAL_IP"

V2RAYA_PID=$(pidof v2raya 2>/dev/null | awk '{print $1}')
XRAY_PID=$(pidof xray 2>/dev/null | awk '{print $1}')

DIRECT_OK=0
if check_direct; then
    DIRECT_OK=1
fi

VPN_OK=0
VPN_LATENCY_MS=0
CUR_STATUS="down"

if [ "$DIRECT_OK" -eq 0 ]; then
    CUR_STATUS="no_internet"
    FAIL_COUNT=0
    if [ "$LAST_STATUS" != "no_internet" ]; then
        add_event "error" "Пропал прямой интернет (WAN), рестарт v2rayA не выполняю"
    fi
else
    RES=$(check_vpn)
    R_STAT=$(printf '%s' "$RES" | awk '{print $1}')
    R_MS=$(printf '%s' "$RES" | awk '{print $2}')
    if [ "$R_STAT" = "OK" ]; then
        VPN_OK=1
        VPN_LATENCY_MS="$R_MS"
        CUR_STATUS="ok"
        if [ "$LAST_STATUS" != "ok" ] && [ "$LAST_STATUS" != "unknown" ]; then
            add_event "ok" "VPN работает (задержка ${VPN_LATENCY_MS} мс)"
        elif [ "$LAST_STATUS" = "unknown" ]; then
            add_event "ok" "Мониторинг запущен — VPN работает (${VPN_LATENCY_MS} мс)"
        fi
        FAIL_COUNT=0

        NEW_ISP_IP=$(get_isp_ip)
        if [ -n "$NEW_ISP_IP" ] && [ "$NEW_ISP_IP" != "$LAST_VPN_IP" ]; then
            if [ -n "$LAST_ISP_IP" ] && [ "$NEW_ISP_IP" != "$LAST_ISP_IP" ]; then
                add_event "info" "Сменился внешний IP провайдера: $LAST_ISP_IP -> $NEW_ISP_IP"
            fi
            LAST_ISP_IP="$NEW_ISP_IP"
        fi

        if [ -z "$LAST_VPN_IP" ] || [ $((NOW_TS - LAST_VPN_IP_TS)) -ge 900 ]; then
            NEW_VPN_IP=$(get_ip_via "$PROXY_VPN")
            if [ -n "$NEW_VPN_IP" ]; then
                LAST_VPN_IP="$NEW_VPN_IP"
                LAST_VPN_IP_TS=$NOW_TS
            fi
        fi
    else
        if [ -n "$V2RAYA_PID" ] && [ -n "$XRAY_PID" ] && check_tspu_tls_block; then
            CUR_STATUS="tspu_block"
            FAIL_COUNT=0
            if [ "$LAST_STATUS" != "tspu_block" ]; then
                add_event "warn" "ТСПУ временно режет TLS:$VPS_PORT к $VPS_HOST (HTTP:80 жив) — рестарт v2rayA пропущен, ждём автоснятия (~5 мин)"
            fi
        else
            FAIL_COUNT=$((FAIL_COUNT + 1))
            if [ "$FAIL_COUNT" -lt "$FAIL_THRESHOLD" ]; then
                CUR_STATUS="degraded"
                add_event "warn" "Сбой проверки VPN ($FAIL_COUNT/$FAIL_THRESHOLD) при живом WAN"
            else
                CUR_STATUS="down"
                if [ "$MODE" = "auto" ]; then
                    SINCE_RESTART=$((NOW_TS - LAST_RESTART_TS))
                    if [ "$SINCE_RESTART" -ge "$RESTART_COOLDOWN" ]; then
                        add_event "error" "VPN недоступен $FAIL_COUNT проверок подряд — авторестарт v2rayA"
                        /etc/init.d/v2raya restart >/dev/null 2>&1
                        LAST_RESTART_TS=$NOW_TS
                        LAST_RESTART_STR="$NOW_STR"
                        LAST_RESTART_REASON="Авторестарт watchdog ($FAIL_COUNT сбоя подряд)"
                        RESTARTS_TOTAL=$((RESTARTS_TOTAL + 1))
                        LAST_VPN_IP_TS=0
                        sleep 15
                        RES2=$(check_vpn)
                        R2_STAT=$(printf '%s' "$RES2" | awk '{print $1}')
                        R2_MS=$(printf '%s' "$RES2" | awk '{print $2}')
                        if [ "$R2_STAT" = "OK" ]; then
                            VPN_OK=1
                            VPN_LATENCY_MS="$R2_MS"
                            CUR_STATUS="ok"
                            FAIL_COUNT=0
                            add_event "ok" "После авторестарта VPN поднялся (${VPN_LATENCY_MS} мс)"
                            NEW_VPN_IP=$(get_ip_via "$PROXY_VPN")
                            [ -n "$NEW_VPN_IP" ] && LAST_VPN_IP="$NEW_VPN_IP" && LAST_VPN_IP_TS=$NOW_TS
                        else
                            add_event "error" "После авторестарта VPN всё ещё недоступен (следующая попытка через 5 мин)"
                        fi
                    fi
                fi
            fi
        fi
    fi
fi

LAST_STATUS="$CUR_STATUS"

cat > "$STATE_FILE.tmp" <<EOF
FAIL_COUNT=$FAIL_COUNT
LAST_STATUS="$LAST_STATUS"
LAST_RESTART_TS=$LAST_RESTART_TS
LAST_RESTART_STR="$LAST_RESTART_STR"
LAST_RESTART_REASON="$LAST_RESTART_REASON"
RESTARTS_TOTAL=$RESTARTS_TOTAL
LAST_ISP_IP="$LAST_ISP_IP"
LAST_VPN_IP="$LAST_VPN_IP"
LAST_VPN_IP_TS=$LAST_VPN_IP_TS
LAST_WAN_IP="$LAST_WAN_IP"
EOF
mv "$STATE_FILE.tmp" "$STATE_FILE"

SYS_UPTIME_SEC=$(awk '{printf "%d", $1}' /proc/uptime 2>/dev/null || echo 0)
MEM_AVAIL_MB=$(awk '/MemAvailable:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
MEM_TOTAL_MB=$(awk '/MemTotal:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
LOAD_AVG=$(awk '{print $1", "$2", "$3}' /proc/loadavg 2>/dev/null || echo "-")

KS_OUT=$(nft list chain inet fw4 vpn_killswitch_forward 2>/dev/null || true)
if printf '%s' "$KS_OUT" | grep -q 'reject'; then
    KS_ENABLED=1
    KS_PACKETS=$(printf '%s' "$KS_OUT" | awk '/counter packets/{for(i=1;i<=NF;i++) if($i=="packets"){print $(i+1); exit}}')
    [ -z "$KS_PACKETS" ] && KS_PACKETS=0
else
    KS_ENABLED=0
    KS_PACKETS=0
fi

V2_LOG_LVL=$(uci -q get v2raya.config.log_level 2>/dev/null || echo "info")
if [ "$V2_LOG_LVL" = "info" ] || [ "$V2_LOG_LVL" = "debug" ] || [ "$V2_LOG_LVL" = "trace" ]; then
    DEBUG_LOGS=1
else
    DEBUG_LOGS=0
fi
V2_LOG_KB=$(du -sk /var/log/v2raya 2>/dev/null | awk '{print $1}')
[ -z "$V2_LOG_KB" ] && V2_LOG_KB=0

VPS_SNI=$(awk 'BEGIN{RS="\"tag\"[[:space:]]*:[[:space:]]*\"proxy\""} NR==2{if(match($0,/"serverName"[[:space:]]*:[[:space:]]*"[^"]+"/)){s=substr($0,RSTART,RLENGTH); sub(/.*:[[:space:]]*"/,"",s); sub(/"$/,"",s); print s}}' "$VPS_CFG" 2>/dev/null)
[ -z "$VPS_SNI" ] && VPS_SNI="$VPS_HOST"

ACTIVE_NODE="primary"
HAS_BACKUP=0
if [ -f "$PROFILE_BACKUP" ] && [ -f "$PROFILE_PRIMARY" ]; then
    HAS_BACKUP=1
    if [ -f "$ACTIVE_PROFILE" ] && cmp -s "$ACTIVE_PROFILE" "$PROFILE_BACKUP"; then
        ACTIVE_NODE="backup"
    fi
fi

{
    printf '{\n'
    printf '  "updated_at": "%s",\n' "$(json_esc "$NOW_STR")"
    printf '  "updated_ts": %s,\n' "$NOW_TS"
    printf '  "status": "%s",\n' "$(json_esc "$CUR_STATUS")"
    printf '  "active_node": "%s",\n' "$(json_esc "$ACTIVE_NODE")"
    printf '  "has_backup": %s,\n' "$([ "$HAS_BACKUP" -eq 1 ] && echo true || echo false)"
    printf '  "vps_host": "%s",\n' "$(json_esc "$VPS_SNI")"
    printf '  "vps_port": "%s",\n' "$(json_esc "$VPS_PORT")"
    printf '  "direct_ok": %s,\n' "$([ "$DIRECT_OK" -eq 1 ] && echo true || echo false)"
    printf '  "vpn_ok": %s,\n' "$([ "$VPN_OK" -eq 1 ] && echo true || echo false)"
    printf '  "vpn_latency_ms": %s,\n' "${VPN_LATENCY_MS:-0}"
    printf '  "fail_count": %s,\n' "${FAIL_COUNT:-0}"
    printf '  "fail_threshold": %s,\n' "$FAIL_THRESHOLD"
    printf '  "killswitch_enabled": %s,\n' "$([ "$KS_ENABLED" -eq 1 ] && echo true || echo false)"
    printf '  "killswitch_packets": %s,\n' "${KS_PACKETS:-0}"
    printf '  "debug_logs": %s,\n' "$([ "$DEBUG_LOGS" -eq 1 ] && echo true || echo false)"
    printf '  "v2raya_log_kb": %s,\n' "${V2_LOG_KB:-0}"
    printf '  "wan_up": %s,\n' "$([ "$WAN_UP" = "true" ] && echo true || echo false)"
    printf '  "wan_uptime_sec": %s,\n' "${WAN_UPTIME:-0}"
    printf '  "wan_local_ip": "%s",\n' "$(json_esc "$WAN_LOCAL_IP")"
    printf '  "isp_public_ip": "%s",\n' "$(json_esc "$LAST_ISP_IP")"
    printf '  "vpn_exit_ip": "%s",\n' "$(json_esc "$LAST_VPN_IP")"
    printf '  "v2raya_running": %s,\n' "$([ -n "$V2RAYA_PID" ] && echo true || echo false)"
    printf '  "xray_running": %s,\n' "$([ -n "$XRAY_PID" ] && echo true || echo false)"
    printf '  "restarts_total": %s,\n' "${RESTARTS_TOTAL:-0}"
    printf '  "last_restart_at": "%s",\n' "$(json_esc "$LAST_RESTART_STR")"
    printf '  "last_restart_reason": "%s",\n' "$(json_esc "$LAST_RESTART_REASON")"
    printf '  "router_uptime_sec": %s,\n' "${SYS_UPTIME_SEC:-0}"
    printf '  "mem_avail_mb": %s,\n' "${MEM_AVAIL_MB:-0}"
    printf '  "mem_total_mb": %s,\n' "${MEM_TOTAL_MB:-0}"
    printf '  "load_avg": "%s",\n' "$(json_esc "$LOAD_AVG")"
    printf '  "events": [\n'
    if [ -f "$EVENTS_FILE" ]; then
        awk -F'|' '
        { lines[NR] = $0 }
        END {
            first = 1
            for (i = NR; i >= 1; i--) {
                split(lines[i], a, "|")
                t = a[1]; l = a[2]
                m = substr(lines[i], length(t) + length(l) + 3)
                gsub(/\\/, "\\\\", m)
                gsub(/"/, "\\\"", m)
                if (!first) printf ",\n"
                first = 0
                printf "    {\"time\":\"%s\",\"level\":\"%s\",\"msg\":\"%s\"}", t, l, m
            }
            if (!first) printf "\n"
        }' "$EVENTS_FILE"
    fi
    printf '  ]\n}\n'
} > "$STATUS_JSON.tmp" && mv "$STATUS_JSON.tmp" "$STATUS_JSON"
