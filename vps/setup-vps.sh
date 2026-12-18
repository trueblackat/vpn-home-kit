#!/usr/bin/env bash
# ==============================================================================
# vpn-home-kit — Clean Ubuntu VPS Provisioner
# Stack:
#   - vpn-stream (nginx:1.27-alpine)  :443 & :2053 SNI multiplexer (ssl_preread)
#   - vpn-caddy  (caddy:2-alpine)     Auto Let's Encrypt HTTPS + h2c XHTTP + decoy
#   - vpn-3xui   (3x-ui 3.12 + Xray)  VLESS Reality self-steal + VLESS XHTTP
#   - vpn-mtg    (nineseconds/mtg:2)  Optional Telegram MTProto FakeTLS behind :443
#
# Usage:
#   sudo bash vps/setup-vps.sh --config vps/config.env
#   sudo bash vps/setup-vps.sh --xhttp-domain x.example.com --reality-domain n.example.com [--with-tg-proxy]
# ==============================================================================
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
VPN_DIR="/opt/vpn"
SECRETS_FILE="$VPN_DIR/.secrets.env"

# Defaults
CONFIG_FILE=""
XHTTP_DOMAIN=""
REALITY_DOMAIN=""
SERVER_IP=""
COUNTRY_FLAG="🇩🇪"
COUNTRY_NAME="Германия"
WITH_TG_PROXY=1
MTG_DOMAIN="www.apple.com"
TZ="Europe/Moscow"
CONFIGURE_UFW=1
CONFIGURE_FAIL2BAN=1
SKIP_DNS_CHECK=0

usage() {
  cat <<'EOF'
Usage: sudo bash setup-vps.sh [OPTIONS]

Options:
  --config FILE              Load variables from env file (see vps/config.example.env)
  --xhttp-domain DOMAIN      Domain for VLESS XHTTP + subscription + hidden 3x-ui panel
  --reality-domain DOMAIN    Domain for VLESS Reality self-steal + clean decoy
  --server-ip IP             Public IPv4 of this VPS (auto-detected if omitted)
  --country-flag EMOJI       Flag emoji for node labels (default: 🇩🇪)
  --country-name TEXT        Country label for node labels (default: Германия)
  --with-tg-proxy            Enable Telegram MTProto FakeTLS proxy behind :443 (default)
  --no-tg-proxy              Disable Telegram MTProto proxy
  --tg-domain DOMAIN         FakeTLS fronting domain for MTProto (default: www.apple.com)
  --tz TZ                    Timezone for 3x-ui (default: Europe/Moscow)
  --no-ufw                   Skip UFW firewall configuration
  --no-fail2ban              Skip fail2ban sshd jail setup
  --skip-dns-check           Skip pre-flight DNS A-record check
  -h, --help                 Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
    --xhttp-domain) XHTTP_DOMAIN="$2"; shift 2 ;;
    --reality-domain) REALITY_DOMAIN="$2"; shift 2 ;;
    --server-ip) SERVER_IP="$2"; shift 2 ;;
    --country-flag) COUNTRY_FLAG="$2"; shift 2 ;;
    --country-name) COUNTRY_NAME="$2"; shift 2 ;;
    --with-tg-proxy) WITH_TG_PROXY=1; shift ;;
    --no-tg-proxy) WITH_TG_PROXY=0; shift ;;
    --tg-domain) MTG_DOMAIN="$2"; shift 2 ;;
    --tz) TZ="$2"; shift 2 ;;
    --no-ufw) CONFIGURE_UFW=0; shift ;;
    --no-fail2ban) CONFIGURE_FAIL2BAN=0; shift ;;
    --skip-dns-check) SKIP_DNS_CHECK=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if [ -n "$CONFIG_FILE" ]; then
  if [ ! -f "$CONFIG_FILE" ]; then
    echo "ERROR: config file not found: $CONFIG_FILE" >&2
    exit 1
  fi
  set -a
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
  set +a
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: run as root (sudo bash setup-vps.sh ...)" >&2
  exit 1
fi

if [ -z "$XHTTP_DOMAIN" ] || [ -z "$REALITY_DOMAIN" ]; then
  echo "ERROR: both XHTTP_DOMAIN and REALITY_DOMAIN are required." >&2
  usage
  exit 1
fi

if [ "$XHTTP_DOMAIN" = "$REALITY_DOMAIN" ]; then
  echo "ERROR: XHTTP_DOMAIN and REALITY_DOMAIN must be two distinct hostnames (e.g. x.example.com and n.example.com)." >&2
  exit 1
fi

echo "==> 1/8 Installing base packages & Docker..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ca-certificates curl openssl python3 python3-minimal jq dnsutils >/dev/null

if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | sh
  systemctl enable --now docker
fi

if docker compose version >/dev/null 2>&1; then
  COMPOSE="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE="docker-compose"
else
  apt-get install -y -qq docker-compose-plugin >/dev/null || apt-get install -y -qq docker-compose-v2 >/dev/null
  COMPOSE="docker compose"
fi

if [ -z "$SERVER_IP" ]; then
  SERVER_IP=$(curl -4 -fsS --max-time 8 https://api.ipify.org || curl -4 -fsS --max-time 8 https://ifconfig.me/ip)
fi
if [ -z "$SERVER_IP" ]; then
  echo "ERROR: could not detect public IPv4. Pass --server-ip <IP>." >&2
  exit 1
fi
echo "    VPS IPv4: $SERVER_IP"
echo "    Domains : XHTTP=$XHTTP_DOMAIN | Reality=$REALITY_DOMAIN"

if [ "$SKIP_DNS_CHECK" -eq 0 ]; then
  echo "==> 2/8 Checking DNS A-records..."
  for d in "$XHTTP_DOMAIN" "$REALITY_DOMAIN"; do
    RESOLVED=$(dig +short A "$d" @1.1.1.1 | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)
    if [ "$RESOLVED" != "$SERVER_IP" ]; then
      echo "ERROR: DNS A-record for $d resolves to '${RESOLVED:-NONE}', expected '$SERVER_IP'." >&2
      echo "       Fix DNS first (or pass --skip-dns-check if testing)." >&2
      exit 1
    fi
    echo "    OK: $d -> $RESOLVED"
  done
else
  echo "==> 2/8 Skipping DNS check (--skip-dns-check)"
fi

if [ "$CONFIGURE_UFW" -eq 1 ]; then
  echo "==> 3/8 Configuring UFW firewall (22, 80, 443, 2053)..."
  apt-get install -y -qq ufw >/dev/null
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw allow 22/tcp >/dev/null
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
  ufw allow 2053/tcp >/dev/null
  ufw --force enable >/dev/null
else
  echo "==> 3/8 Skipping UFW (--no-ufw)"
fi

if [ "$CONFIGURE_FAIL2BAN" -eq 1 ]; then
  echo "==> Configuring fail2ban (sshd)..."
  apt-get install -y -qq fail2ban >/dev/null
  cat > /etc/fail2ban/jail.d/sshd-kit.local <<'F2B'
[sshd]
enabled = true
port = ssh
maxretry = 5
bantime = 3600
findtime = 600
F2B
  systemctl enable --now fail2ban >/dev/null 2>&1 || true
  systemctl restart fail2ban >/dev/null 2>&1 || true
fi

echo "==> 4/8 Preparing /opt/vpn & generating fresh secrets..."
mkdir -p "$VPN_DIR"/{db,nginx,decoy,caddy_data,caddy_config}
chmod 700 "$VPN_DIR/db"

if [ -f "$SCRIPT_DIR/decoy/index.html" ]; then
  cp "$SCRIPT_DIR/decoy/index.html" "$VPN_DIR/decoy/index.html"
else
  printf '<!doctype html><html><head><meta charset="utf-8"><title>Edge</title></head><body>OK</body></html>\n' > "$VPN_DIR/decoy/index.html"
fi

# Pull images up front so x25519 / mtg secret generation uses exact container binaries
docker pull -q ghcr.io/mhsanaei/3x-ui:latest
docker pull -q caddy:2-alpine
docker pull -q nginx:1.27-alpine
if [ "$WITH_TG_PROXY" -eq 1 ]; then
  docker pull -q nineseconds/mtg:2
fi

rand_hex() { openssl rand -hex "$1"; }
rand_alnum() { python3 -c "import secrets,string; a=string.ascii_letters+string.digits; print(''.join(secrets.choice(a) for _ in range($1)))"; }
gen_uuid() { python3 -c "import uuid; print(uuid.uuid4())"; }

if [ -f "$SECRETS_FILE" ]; then
  echo "    Reusing existing secrets from $SECRETS_FILE"
  set -a
  # shellcheck disable=SC1090
  . "$SECRETS_FILE"
  set +a
fi

PANEL_USER="${PANEL_USER:-adm_$(rand_hex 3)}"
PANEL_PASS="${PANEL_PASS:-$(rand_alnum 20)}"
PANEL_PATH="${PANEL_PATH:-/p_$(rand_hex 6)/}"
XHTTP_PATH="${XHTTP_PATH:-/x_$(rand_hex 8)}"
SUB_PATH="${SUB_PATH:-/s_$(rand_hex 6)/}"
SUB_JSON_PATH="${SUB_JSON_PATH:-/j_$(rand_hex 6)/}"
MAIN_SUB_ID="${MAIN_SUB_ID:-$(rand_hex 6)}"
FAMILY_SUB_ID="${FAMILY_SUB_ID:-$(rand_hex 6)}"
UUID_MAIN="${UUID_MAIN:-$(gen_uuid)}"
UUID_FAMILY="${UUID_FAMILY:-$(gen_uuid)}"
UUID_ROUTER="${UUID_ROUTER:-$(gen_uuid)}"
REALITY_SID1="${REALITY_SID1:-$(rand_hex 4)}"
REALITY_SID2="${REALITY_SID2:-$(rand_hex 6)}"

if [ -z "${REALITY_PRIV:-}" ] || [ -z "${REALITY_PUB:-}" ]; then
  X25519_OUT=$(docker run --rm --entrypoint sh ghcr.io/mhsanaei/3x-ui:latest -c 'X=$(find /app/bin -maxdepth 1 -type f -name "xray-*" | head -n1); "$X" x25519')
  REALITY_PRIV=$(printf '%s\n' "$X25519_OUT" | awk '/Private/{print $NF; exit}' | tr -d '\r\n')
  REALITY_PUB=$(printf '%s\n' "$X25519_OUT" | awk '/Public|Password/{print $NF; exit}' | tr -d '\r\n')
  if [ -z "$REALITY_PRIV" ] || [ -z "$REALITY_PUB" ]; then
    echo "ERROR: failed to parse xray x25519 keys:" >&2
    printf '%s\n' "$X25519_OUT" >&2
    exit 1
  fi
fi

if [ "$WITH_TG_PROXY" -eq 1 ]; then
  if [ -z "${MTG_SECRET:-}" ]; then
    MTG_SECRET=$(docker run --rm nineseconds/mtg:2 generate-secret --hex "$MTG_DOMAIN" | tr -d '\r\n')
  fi
  TG_PROXY_URL="tg://proxy?server=${SERVER_IP}&port=443&secret=${MTG_SECRET}"
  cat > "$VPN_DIR/mtg.toml" <<EOF
secret = "$MTG_SECRET"
bind-to = "0.0.0.0:3128"
prefer-ip = "prefer-ipv4"
EOF
  chmod 600 "$VPN_DIR/mtg.toml"
else
  MTG_SECRET=""
  TG_PROXY_URL=""
fi

echo "==> 5/8 Rendering Caddyfile, nginx.conf & docker-compose.yml..."
PANEL_PREFIX="${PANEL_PATH%/}"
SUB_PREFIX="${SUB_PATH%/}"
SUB_JSON_PREFIX="${SUB_JSON_PATH%/}"

cat > "$VPN_DIR/Caddyfile" <<EOF
{
	admin off
}

${XHTTP_DOMAIN} {
	header {
		Strict-Transport-Security "max-age=31536000; includeSubDomains"
		X-Content-Type-Options "nosniff"
		X-Robots-Tag "noindex, nofollow"
		-Server
	}

	@xhttp path ${XHTTP_PATH} ${XHTTP_PATH}/*
	handle @xhttp {
		reverse_proxy h2c://vpn-3xui:10080 {
			flush_interval -1
			transport http {
				versions h2c 2
				read_buffer 0
				write_buffer 0
			}
		}
	}

	@panel path ${PANEL_PREFIX} ${PANEL_PREFIX}/*
	handle @panel {
		reverse_proxy http://vpn-3xui:2054 {
			header_up X-Forwarded-For {remote_host}
			header_up X-Forwarded-Proto https
		}
	}

	@sub path ${SUB_PREFIX}/* ${SUB_JSON_PREFIX}/*
	handle @sub {
		reverse_proxy http://vpn-3xui:29922 {
			header_up X-Forwarded-For {remote_host}
			header_up X-Forwarded-Proto https
		}
	}

	handle {
		root * /srv/decoy
		file_server
	}
}

${REALITY_DOMAIN} {
	header {
		Strict-Transport-Security "max-age=31536000; includeSubDomains"
		X-Content-Type-Options "nosniff"
		X-Robots-Tag "noindex, nofollow"
		-Server
	}
	root * /srv/decoy
	file_server
}
EOF

MTG_MAP_LINE=""
if [ "$WITH_TG_PROXY" -eq 1 ]; then
  MTG_MAP_LINE="        ${MTG_DOMAIN}    vpn-mtg:3128;"
fi

cat > "$VPN_DIR/nginx/nginx.conf" <<EOF
worker_processes auto;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;

events {
    worker_connections 1024;
}

stream {
    resolver 127.0.0.11 valid=10s ipv6=off;

    map \$ssl_preread_server_name \$backend {
        ${XHTTP_DOMAIN}    vpn-caddy:443;
        ${REALITY_DOMAIN}  vpn-3xui:8443;
${MTG_MAP_LINE}
        default            vpn-caddy:443;
    }

    server {
        listen 443;
        listen [::]:443;
        listen 2053;
        listen [::]:2053;
        ssl_preread on;
        proxy_pass \$backend;
        proxy_connect_timeout 5s;
        proxy_timeout 10m;
    }
}
EOF

cat > "$VPN_DIR/docker-compose.yml" <<EOF
services:
  vpn-caddy:
    image: caddy:2-alpine
    container_name: vpn-caddy
    restart: unless-stopped
    ports:
      - "80:80"
    volumes:
      - /opt/vpn/Caddyfile:/etc/caddy/Caddyfile:ro
      - /opt/vpn/decoy:/srv/decoy:ro
      - /opt/vpn/caddy_data:/data
      - /opt/vpn/caddy_config:/config
    networks:
      - edge_net
    mem_limit: 128m

  vpn-3xui:
    image: ghcr.io/mhsanaei/3x-ui:latest
    container_name: vpn-3xui
    restart: unless-stopped
    environment:
      XRAY_VMESS_AEAD_FORCED: "false"
      XUI_ENABLE_FAIL2BAN: "false"
      TZ: "${TZ}"
    ports:
      - "127.0.0.1:2054:2054"
    volumes:
      - /opt/vpn/db:/etc/x-ui
    networks:
      - edge_net
    mem_limit: 192m
EOF

if [ "$WITH_TG_PROXY" -eq 1 ]; then
cat >> "$VPN_DIR/docker-compose.yml" <<'EOF'

  vpn-mtg:
    image: nineseconds/mtg:2
    container_name: vpn-mtg
    restart: unless-stopped
    volumes:
      - /opt/vpn/mtg.toml:/config.toml:ro
    networks:
      - edge_net
    mem_limit: 32m
EOF
fi

cat >> "$VPN_DIR/docker-compose.yml" <<EOF

  vpn-stream:
    image: nginx:1.27-alpine
    container_name: vpn-stream
    restart: unless-stopped
    ports:
      - "443:443"
      - "2053:2053"
    volumes:
      - /opt/vpn/nginx/nginx.conf:/etc/nginx/nginx.conf:ro
    depends_on:
      - vpn-caddy
      - vpn-3xui
$( [ "$WITH_TG_PROXY" -eq 1 ] && printf '      - vpn-mtg\n' )
    networks:
      - edge_net
    mem_limit: 32m

networks:
  edge_net:
    name: edge_net
    driver: bridge
EOF

echo "==> 6/8 Starting 3x-ui and provisioning inbounds + clients via API..."
cd "$VPN_DIR"
$COMPOSE up -d vpn-3xui

for _ in $(seq 1 30); do
  if [ -f "$VPN_DIR/db/x-ui.db" ]; then
    break
  fi
  sleep 1
done

docker exec vpn-3xui /app/x-ui setting \
  -username "$PANEL_USER" \
  -password "$PANEL_PASS" \
  -port 2054 \
  -webBasePath "$PANEL_PATH" >/dev/null
docker restart vpn-3xui >/dev/null

# Wait until 3x-ui HTTP responds on loopback
for _ in $(seq 1 30); do
  if curl -sS -o /dev/null --max-time 2 "http://127.0.0.1:2054${PANEL_PATH}" 2>/dev/null; then
    break
  fi
  sleep 1
done

# Mint temporary admin API token (bypasses CSRF on /login in 3x-ui 3.12+)
python3 - <<'PYSQL'
import sqlite3
con = sqlite3.connect("/opt/vpn/db/x-ui.db")
con.execute("DELETE FROM api_tokens WHERE name='setup-kit'")
con.commit()
con.close()
PYSQL

RAW_TOK=$(docker exec vpn-3xui /app/x-ui setting -getApiToken -tokenName setup-kit -tokenScope admin)
API_TOKEN=$(printf '%s\n' "$RAW_TOK" | awk '/Token:/{print $NF}' | tr -d '\r\n')
if [ -z "$API_TOKEN" ]; then
  API_TOKEN=$(printf '%s\n' "$RAW_TOK" | grep -Eo '[A-Za-z0-9._-]{20,}' | tail -n1)
fi
if [ -z "$API_TOKEN" ]; then
  echo "ERROR: could not mint 3x-ui API token" >&2
  exit 1
fi

export API_TOKEN PANEL_PATH XHTTP_DOMAIN REALITY_DOMAIN XHTTP_PATH SUB_PATH SUB_JSON_PATH
export REALITY_PRIV REALITY_PUB REALITY_SID1 REALITY_SID2 COUNTRY_FLAG TZ
export MAIN_SUB_ID FAMILY_SUB_ID UUID_MAIN UUID_FAMILY UUID_ROUTER

python3 - <<'PYEOF'
import json, os, urllib.request

base = f"http://127.0.0.1:2054/{os.environ['PANEL_PATH'].strip('/')}"
headers = {
    "Authorization": f"Bearer {os.environ['API_TOKEN']}",
    "Content-Type": "application/json",
    "Accept": "application/json",
}

def api_get(path):
    req = urllib.request.Request(base + path, headers=headers)
    with urllib.request.urlopen(req, timeout=15) as r:
        return json.loads(r.read().decode())

def api_post(path, payload):
    req = urllib.request.Request(base + path, data=json.dumps(payload).encode(), headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=15) as r:
        return json.loads(r.read().decode())

# 1. Configure subscription service & panel settings
all_set = api_get("/panel/api/setting/all")
if not all_set.get("success"):
    raise RuntimeError(f"setting/all failed: {all_set}")
cfg = dict(all_set["obj"])
cfg.update({
    "subEnable": True,
    "subPort": 29922,
    "subPath": os.environ["SUB_PATH"],
    "subJsonPath": os.environ["SUB_JSON_PATH"],
    "subURI": f"https://{os.environ['XHTTP_DOMAIN']}{os.environ['SUB_PATH']}",
    "subJsonURI": f"https://{os.environ['XHTTP_DOMAIN']}{os.environ['SUB_JSON_PATH']}",
    "subUpdates": 1,
    "subShowInfo": True,
    "subEncrypt": True,
    "timeLocation": os.environ["TZ"],
})
upd = api_post("/panel/api/setting/update", cfg)
if not upd.get("success"):
    raise RuntimeError(f"setting/update failed: {upd}")
print("    3x-ui settings updated (subEnable=true, subPort=29922)")

# 2. Create IB 1 (Reality) and IB 2 (XHTTP) if absent
inbounds = api_get("/panel/api/inbounds/list").get("obj") or []
by_port = {int(ib["port"]): ib["id"] for ib in inbounds}
flag = os.environ["COUNTRY_FLAG"]

if 8443 not in by_port:
    res1 = api_post("/panel/api/inbounds/add", {
        "enable": True,
        "remark": f"{flag} reality",
        "listen": "0.0.0.0",
        "port": 8443,
        "protocol": "vless",
        "expiryTime": 0,
        "total": 0,
        "settings": {
            "clients": [],
            "decryption": "none",
            "fallbacks": [],
        },
        "streamSettings": {
            "network": "tcp",
            "security": "reality",
            "externalProxy": [{
                "forceTls": "same",
                "dest": os.environ["REALITY_DOMAIN"],
                "port": 443,
                "remark": "",
            }],
            "realitySettings": {
                "show": False,
                "xver": 0,
                "target": "vpn-caddy:443",
                "serverNames": [os.environ["REALITY_DOMAIN"]],
                "privateKey": os.environ["REALITY_PRIV"],
                "minClient": "",
                "maxClient": "",
                "maxTimediff": 0,
                "shortIds": [os.environ["REALITY_SID1"], os.environ["REALITY_SID2"]],
                "settings": {
                    "publicKey": os.environ["REALITY_PUB"],
                    "fingerprint": "chrome",
                    "serverName": os.environ["REALITY_DOMAIN"],
                    "spiderX": "/",
                },
            },
            "tcpSettings": {"acceptProxyProtocol": False, "header": {"type": "none"}},
        },
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic", "fakedns"],
            "metadataOnly": False,
            "routeOnly": False,
        },
    })
    if not res1.get("success"):
        raise RuntimeError(f"IB Reality add failed: {res1}")
    by_port[8443] = res1["obj"]["id"]
    print(f"    Created IB {by_port[8443]} (VLESS Reality self-steal :8443)")

if 10080 not in by_port:
    res2 = api_post("/panel/api/inbounds/add", {
        "enable": True,
        "remark": f"{flag} xhttp",
        "listen": "0.0.0.0",
        "port": 10080,
        "protocol": "vless",
        "expiryTime": 0,
        "total": 0,
        "settings": {
            "clients": [],
            "decryption": "none",
            "fallbacks": [],
        },
        "streamSettings": {
            "network": "xhttp",
            "security": "none",
            "externalProxy": [{
                "forceTls": "tls",
                "dest": os.environ["XHTTP_DOMAIN"],
                "port": 443,
                "remark": "",
            }],
            "xhttpSettings": {
                "path": os.environ["XHTTP_PATH"],
                "host": os.environ["XHTTP_DOMAIN"],
                "headers": {},
                "scMaxBufferedPosts": 30,
                "scMaxEachPostBytes": "1000000",
                "noSSEHeader": False,
                "xPaddingBytes": "100-1000",
                "mode": "packet-up",
            },
            "sockopt": {
                "tcpFastOpen": True,
                "tcpNoDelay": True,
                "tcpKeepAliveIdle": 300,
                "tcpUserTimeout": 10000,
            },
        },
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic", "fakedns"],
            "metadataOnly": False,
            "routeOnly": False,
        },
    })
    if not res2.get("success"):
        raise RuntimeError(f"IB XHTTP add failed: {res2}")
    by_port[10080] = res2["obj"]["id"]
    print(f"    Created IB {by_port[10080]} (VLESS XHTTP h2c :10080)")

ib_reality = by_port[8443]
ib_xhttp = by_port[10080]

# 3. Create clients (main, family, router) if absent
existing_emails = {c.get("email") for c in (api_get("/panel/api/clients/list").get("obj") or [])}

def ensure_client(email, uuid_val, sub_id, flow, ib_ids, comment):
    if email in existing_emails:
        print(f"    Client '{email}' already exists, skipping")
        return
    r = api_post("/panel/api/clients/add", {
        "client": {
            "email": email,
            "subId": sub_id,
            "id": uuid_val,
            "flow": flow,
            "enable": True,
            "limitIp": 0,
            "limitHwid": 0,
            "totalGB": 0,
            "expiryTime": 0,
            "tgId": 0,
            "comment": comment,
        },
        "inboundIds": ib_ids,
    })
    if not r.get("success"):
        raise RuntimeError(f"clients/add({email}) failed: {r}")
    print(f"    Created client '{email}' on inbounds {ib_ids}")

ensure_client("main", os.environ["UUID_MAIN"], os.environ["MAIN_SUB_ID"], "xtls-rprx-vision", [ib_reality, ib_xhttp], "Personal client (Reality + XHTTP)")
ensure_client("family", os.environ["UUID_FAMILY"], os.environ["FAMILY_SUB_ID"], "xtls-rprx-vision", [ib_reality, ib_xhttp], "Family portal client (Reality + XHTTP)")
ensure_client("router", os.environ["UUID_ROUTER"], "", "", [ib_xhttp], "OpenWrt router XHTTP client")
PYEOF

# Remove temporary setup-kit API token immediately
python3 - <<'PYSQL'
import sqlite3
con = sqlite3.connect("/opt/vpn/db/x-ui.db")
con.execute("DELETE FROM api_tokens WHERE name='setup-kit'")
con.commit()
con.close()
PYSQL

echo "==> 7/8 Starting full stack & waiting for Let's Encrypt certificates..."
docker restart vpn-3xui >/dev/null
$COMPOSE up -d

for i in $(seq 1 45); do
  c1=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 4 "https://${XHTTP_DOMAIN}/" 2>/dev/null || echo 000)
  c2=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 4 "https://${REALITY_DOMAIN}/" 2>/dev/null || echo 000)
  if [ "$c1" = "200" ] && [ "$c2" = "200" ]; then
    echo "    HTTPS ready: $XHTTP_DOMAIN ($c1), $REALITY_DOMAIN ($c2)"
    break
  fi
  if [ "$i" -eq 45 ]; then
    echo "WARNING: HTTPS not ready after 45s (codes: $c1, $c2). Check 'docker logs vpn-caddy'." >&2
  fi
  sleep 2
done

MAIN_SUB_URL="https://${XHTTP_DOMAIN}${SUB_PATH}${MAIN_SUB_ID}"
FAMILY_SUB_URL="https://${XHTTP_DOMAIN}${SUB_PATH}${FAMILY_SUB_ID}"
PANEL_URL="https://${XHTTP_DOMAIN}${PANEL_PATH}"

FAM_LINKS=$(curl -sS --max-time 10 "$FAMILY_SUB_URL" | base64 -d 2>/dev/null || true)
FAM_LINK_1=$(printf '%s\n' "$FAM_LINKS" | grep -m1 '^vless://' || true)
FAM_LINK_2=$(printf '%s\n' "$FAM_LINKS" | grep '^vless://' | sed -n '2p' || true)

# Save secrets securely (chmod 600)
cat > "$SECRETS_FILE" <<EOF
# vpn-home-kit VPS secrets — DO NOT COMMIT OR SHARE PUBLICLY!
SERVER_IP=${SERVER_IP}
XHTTP_DOMAIN=${XHTTP_DOMAIN}
REALITY_DOMAIN=${REALITY_DOMAIN}
COUNTRY_FLAG=${COUNTRY_FLAG}
COUNTRY_NAME=${COUNTRY_NAME}
TZ=${TZ}

PANEL_URL=${PANEL_URL}
PANEL_USER=${PANEL_USER}
PANEL_PASS=${PANEL_PASS}
PANEL_PATH=${PANEL_PATH}

XHTTP_PATH=${XHTTP_PATH}
SUB_PATH=${SUB_PATH}
SUB_JSON_PATH=${SUB_JSON_PATH}

MAIN_SUB_ID=${MAIN_SUB_ID}
MAIN_SUB_URL=${MAIN_SUB_URL}
FAMILY_SUB_ID=${FAMILY_SUB_ID}
FAMILY_SUB_URL=${FAMILY_SUB_URL}

UUID_MAIN=${UUID_MAIN}
UUID_FAMILY=${UUID_FAMILY}
UUID_ROUTER=${UUID_ROUTER}

REALITY_PRIV=${REALITY_PRIV}
REALITY_PUB=${REALITY_PUB}
REALITY_SID1=${REALITY_SID1}
REALITY_SID2=${REALITY_SID2}

WITH_TG_PROXY=${WITH_TG_PROXY}
MTG_DOMAIN=${MTG_DOMAIN}
MTG_SECRET=${MTG_SECRET}
TG_PROXY_URL=${TG_PROXY_URL}
EOF
chmod 600 "$SECRETS_FILE"

# Generate ready-to-use hub.env for hub/build_hub.py
cat > "$VPN_DIR/hub.env" <<EOF
# Copy locally to hub/hub.env (gitignored!) to build the OneXray portal page:
#   python3 hub/build_hub.py --env hub/hub.env
HUB_DOMAIN=hub.example.com
PROFILE_TITLE="Family Hub"
COUNTRY_FLAG="${COUNTRY_FLAG}"
COUNTRY_NAME="${COUNTRY_NAME}"
NODE_LINK_1="${FAM_LINK_1}"
NODE_LINK_2="${FAM_LINK_2}"
TG_PROXY_URL="${TG_PROXY_URL}"
EOF
chmod 600 "$VPN_DIR/hub.env"

# Generate ready-to-use OpenWrt XHTTP override profile (/etc/v2raya/confdir/98-xhttp.json)
cat > "$VPN_DIR/router-xhttp.json" <<EOF
{
  "outbounds": [
    {
      "tag": "proxy",
      "protocol": "vless",
      "settings": {
        "vnext": [
          {
            "address": "${SERVER_IP}",
            "port": 2053,
            "users": [
              {
                "id": "${UUID_ROUTER}",
                "encryption": "none"
              }
            ]
          }
        ]
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "tls",
        "tlsSettings": {
          "serverName": "${XHTTP_DOMAIN}",
          "fingerprint": "chrome",
          "alpn": ["h2"]
        },
        "xhttpSettings": {
          "host": "${XHTTP_DOMAIN}",
          "path": "${XHTTP_PATH}",
          "mode": "packet-up",
          "xmux": {
            "maxConcurrency": "16-32",
            "maxConnections": 0,
            "cMaxReuseTimes": 0
          }
        },
        "sockopt": {
          "mark": 128
        }
      }
    }
  ]
}
EOF
chmod 600 "$VPN_DIR/router-xhttp.json"

echo "==> 8/8 Running end-to-end verification..."
docker exec \
  -e SERVER_IP="$SERVER_IP" \
  -e UUID_MAIN="$UUID_MAIN" \
  -e REALITY_DOMAIN="$REALITY_DOMAIN" \
  -e XHTTP_DOMAIN="$XHTTP_DOMAIN" \
  -e REALITY_PUB="$REALITY_PUB" \
  -e REALITY_SID1="$REALITY_SID1" \
  -e XHTTP_PATH="$XHTTP_PATH" \
  vpn-3xui sh -c '
set -e
XRAY_BIN=$(find /app/bin -maxdepth 1 -type f -name "xray-*" | head -n1)
cat >/tmp/e2e_reality.json <<EOF
{"inbounds":[{"port":19921,"listen":"127.0.0.1","protocol":"socks","settings":{"udp":false}}],"outbounds":[{"protocol":"vless","settings":{"vnext":[{"address":"'"$SERVER_IP"'","port":443,"users":[{"id":"'"$UUID_MAIN"'","encryption":"none","flow":"xtls-rprx-vision"}]}]},"streamSettings":{"network":"tcp","security":"reality","realitySettings":{"fingerprint":"chrome","serverName":"'"$REALITY_DOMAIN"'","publicKey":"'"$REALITY_PUB"'","shortId":"'"$REALITY_SID1"'","spiderX":"/"}}}]}
EOF
cat >/tmp/e2e_xhttp.json <<EOF
{"inbounds":[{"port":19922,"listen":"127.0.0.1","protocol":"socks","settings":{"udp":false}}],"outbounds":[{"protocol":"vless","settings":{"vnext":[{"address":"'"$SERVER_IP"'","port":2053,"users":[{"id":"'"$UUID_MAIN"'","encryption":"none"}]}]},"streamSettings":{"network":"xhttp","security":"tls","tlsSettings":{"serverName":"'"$XHTTP_DOMAIN"'","fingerprint":"chrome"},"xhttpSettings":{"host":"'"$XHTTP_DOMAIN"'","path":"'"$XHTTP_PATH"'","mode":"packet-up"}}}]}
EOF
"$XRAY_BIN" run -c /tmp/e2e_reality.json >/dev/null 2>&1 & P1=$!
"$XRAY_BIN" run -c /tmp/e2e_xhttp.json >/dev/null 2>&1 & P2=$!
sleep 2
IP1=$(curl -sS --max-time 8 --socks5-hostname 127.0.0.1:19921 https://api.ipify.org || echo FAIL)
IP2=$(curl -sS --max-time 8 --socks5-hostname 127.0.0.1:19922 https://api.ipify.org || echo FAIL)
kill "$P1" "$P2" 2>/dev/null || true
rm -f /tmp/e2e_reality.json /tmp/e2e_xhttp.json
echo "    E2E Reality (:443)  -> $IP1"
echo "    E2E XHTTP   (:2053) -> $IP2"
'

if [ "$WITH_TG_PROXY" -eq 1 ]; then
  SUBJ=$(openssl s_client -servername "$MTG_DOMAIN" -connect "${SERVER_IP}:443" </dev/null 2>/dev/null | openssl x509 -noout -subject 2>/dev/null || echo "FAIL")
  echo "    E2E Telegram MTProto FakeTLS ($MTG_DOMAIN :443) -> $SUBJ"
fi

echo ""
echo "=================================================================="
echo "SETUP COMPLETE! Secrets saved with chmod 600 (NOT printed here):"
echo "  - $SECRETS_FILE        (panel, passwords, subscriptions, TG proxy)"
echo "  - $VPN_DIR/hub.env     (ready input for hub/build_hub.py)"
echo "  - $VPN_DIR/router-xhttp.json (ready OpenWrt XHTTP override)"
echo "=================================================================="
