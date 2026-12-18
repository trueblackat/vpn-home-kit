#!/bin/sh
# v2rayA core-hook: injects /etc/v2raya/ai-proxy-domains.txt into config.json
# right before the catch-all direct rule on --stage=pre-start.
STAGE=""
CONFDIR="/etc/v2raya"
for arg in "$@"; do
    case "$arg" in
        --stage=*) STAGE="${arg#--stage=}" ;;
        --v2raya-confdir=*) CONFDIR="${arg#--v2raya-confdir=}" ;;
    esac
done
[ "$STAGE" = "pre-start" ] || exit 0

CFG="$CONFDIR/config.json"
LIST="$CONFDIR/ai-proxy-domains.txt"
[ -f "$CFG" ] && [ -s "$LIST" ] || exit 0

grep -q '"geosite:anthropic"' "$CFG" 2>/dev/null && exit 0

DOMS=$(awk '
{
    sub(/#.*/, "")
    gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "")
    if ($0 == "") next
    gsub(/\\/, "\\\\"); gsub(/"/, "\\\"")
    if (c++) printf ","
    printf "\"%s\"", $0
}' "$LIST")
[ -n "$DOMS" ] || exit 0

MARKER='{"type":"field","outboundTag":"direct","inboundTag":["rule-http_ipv4","rule-socks","transparent_ipv4","rule-http_ipv6","transparent_ipv6"]}'
RULE="{\"type\":\"field\",\"outboundTag\":\"proxy\",\"inboundTag\":[\"rule-http_ipv4\",\"rule-socks\",\"transparent_ipv4\",\"rule-http_ipv6\",\"transparent_ipv6\"],\"domain\":[$DOMS]}"

TMP="$CFG.ai.tmp"
awk -v marker="$MARKER" -v rule="$RULE" '
{
    idx = index($0, marker)
    if (!done && idx > 0) {
        print substr($0, 1, idx - 1) rule "," substr($0, idx)
        done = 1
    } else {
        print
    }
}
END { if (!done) exit 2 }
' "$CFG" > "$TMP"

if [ $? -eq 0 ] && [ -s "$TMP" ]; then
    mv "$TMP" "$CFG"
    logger -t v2raya-ai-hook "Injected AI/Dev proxy rules into $CFG"
else
    rm -f "$TMP"
    logger -t v2raya-ai-hook "Marker not found in $CFG, skipped injection"
fi
exit 0
