#!/bin/sh
# Safe atomic Re:filter geoip/geosite updater for OpenWrt
# Downloads to /tmp (RAM), checks size + sha256sum, updates flash & restarts v2rayA only on actual changes.

PROXY_VPN="http://127.0.0.1:20171"
BASE_URL="https://github.com/1andrevich/Re-filter-lists/releases/latest/download"
TMP_DIR="/tmp/refilter-upd"
EVENTS_FILE="/tmp/vpn-watchdog/events.log"
MAX_EVENTS=40

mkdir -p "$TMP_DIR" /tmp/vpn-watchdog
trap 'rm -rf "$TMP_DIR"' EXIT

log_event() {
    local lvl="$1"
    local msg="$2"
    local now_str
    now_str=$(date '+%Y-%m-%d %H:%M:%S')
    printf '%s|%s|%s\n' "$now_str" "$lvl" "$msg" >> "$EVENTS_FILE"
    logger -t update-refilter "[$lvl] $msg"
    if [ -f "$EVENTS_FILE" ]; then
        tail -n "$MAX_EVENTS" "$EVENTS_FILE" > "$EVENTS_FILE.tmp" && mv "$EVENTS_FILE.tmp" "$EVENTS_FILE"
    fi
}

download_file() {
    local url="$1"
    local out="$2"
    local min_bytes="$3"
    rm -f "$out"
    if ! curl -fSL --connect-timeout 10 --max-time 60 -x "$PROXY_VPN" -o "$out" "$url" >/dev/null 2>&1; then
        rm -f "$out"
        curl -fSL --connect-timeout 10 --max-time 60 -o "$out" "$url" >/dev/null 2>&1 || return 1
    fi
    [ -f "$out" ] || return 1
    local sz
    sz=$(wc -c < "$out" 2>/dev/null || echo 0)
    [ "$sz" -ge "$min_bytes" ] || return 1
    return 0
}

update_one() {
    local remote_name="$1"
    local link_path="$2"
    local min_bytes="$3"
    local tmp_file="$TMP_DIR/$remote_name"
    local real_target dir_target new_hash old_hash

    if ! download_file "$BASE_URL/$remote_name" "$tmp_file" "$min_bytes"; then
        return 2
    fi

    real_target=$(readlink -f "$link_path" 2>/dev/null || echo "$link_path")
    new_hash=$(sha256sum "$tmp_file" | awk '{print $1}')
    old_hash=""
    [ -f "$real_target" ] && old_hash=$(sha256sum "$real_target" | awk '{print $1}')

    if [ "$new_hash" = "$old_hash" ]; then
        return 1
    fi

    dir_target=$(dirname "$real_target")
    mkdir -p "$dir_target"
    cp "$tmp_file" "$dir_target/.$(basename "$real_target").new" || return 2
    mv "$dir_target/.$(basename "$real_target").new" "$real_target" || return 2
    return 0
}

CHANGED=""
FAILED=""

update_one "geoip.dat" "/usr/share/xray/geoip.dat" 50000
RC1=$?
[ "$RC1" -eq 0 ] && CHANGED="${CHANGED}geoip "
[ "$RC1" -eq 2 ] && FAILED="${FAILED}geoip "

update_one "geosite.dat" "/usr/share/xray/LoyalsoldierSite.dat" 500000
RC2=$?
[ "$RC2" -eq 0 ] && CHANGED="${CHANGED}geosite "
[ "$RC2" -eq 2 ] && FAILED="${FAILED}geosite "

CHANGED=$(printf '%s' "$CHANGED" | sed 's/ $//')
FAILED=$(printf '%s' "$FAILED" | sed 's/ $//')

if [ -n "$CHANGED" ]; then
    if [ -n "$FAILED" ]; then
        log_event "warn" "Re:filter обновлён частично ($CHANGED), ошибка загрузки: $FAILED"
    fi
    /usr/bin/vpn-watchdog.sh --restart "Обновлены базы Re:filter ($CHANGED)" >/dev/null 2>&1
elif [ -n "$FAILED" ]; then
    log_event "warn" "Не удалось скачать базы Re:filter ($FAILED) — оставлены прежние"
    /usr/bin/vpn-watchdog.sh --check-only >/dev/null 2>&1
else
    log_event "info" "Проверка Re:filter: базы актуальны (без изменений)"
    /usr/bin/vpn-watchdog.sh --check-only >/dev/null 2>&1
fi
