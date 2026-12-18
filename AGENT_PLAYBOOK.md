# AGENT_PLAYBOOK — Инструкция для AI-агента по развёртыванию `vpn-home-kit`

Этот файл предназначен для AI-агента, которому пользователь поручил развернуть личный/семейный VPN (+ опционально Telegram-прокси и домашний OpenWrt-роутер) с нуля.

## Главные правила безопасности для агента
1. **Никогда не печатай сырые секреты в публичные логи/коммиты** (пароль админки, `REALITY_PRIV`, UUID, `MTG_SECRET`, `HUB_SECRET_TOKEN`). Храни локальные копии только с правами `chmod 600` вне git.
2. **Не трогай чужие сервисы**, если VPS не совсем чистый — сначала проверь `ss -tulpn` и `docker ps`, чтобы не сломать существующие сайты на `:80`/`:443`.
3. **Не ломай доступ по SSH:** перед включением UFW убедись, что порт SSH (обычно `22/tcp`, проверь `/etc/ssh/sshd_config`) разрешён.

---

## Этап 0 — Собери вводные у пользователя (спроси 1 раз до начала работ)

Спроси у пользователя коротко:
1. **VPS:** IP-адрес и SSH-доступ (пользователь `root` или sudoer, чистый Ubuntu 22.04/24.04?). Локация сервера (для подписи, например `🇩🇪 Германия` или `🇳🇱 Нидерланды`).
2. **Домен:** какой домен он привяжет к VPS? Нужно создать **две `A`-записи** на IP VPS:
   - `x.<домен>` → `<VPS_IP>` (VLESS XHTTP + подписка + скрытая админка)
   - `n.<домен>` → `<VPS_IP>` (VLESS Reality self-steal + заглушка)
3. **Telegram-прокси:** нужен ли отдельный **MTProto FakeTLS** прокси для Telegram (работает на том же `:443` без VPN)? *(По умолчанию: да.)*
4. **Портал подписки (`hub/`):** где хостить страницу подключения для OneXray?
   - *Вариант A (рекомендуется):* отдельный дешёвый хостинг в РФ (Beget и др.) на отдельном поддомене `hub.<домен>` — работает даже при недоступности VPS.
   - *Вариант B (0 ₽ доп. хостинга):* статикой (`--static`) под секретным путём на самом VPS через Caddy (или на Cloudflare/GitHub Pages).
   - *Вариант C:* без портала — просто выдать готовую ссылку подписки из `3x-ui` и файл `hub/onexray-refilter.json`.
5. **Домашний роутер OpenWrt (опционально):** настраиваем роутер сейчас или пропускаем?
   - Если **да**: модель роутера (проверено на **Netis N6**, OpenWrt 24.x, ≥ 256 МБ RAM), LAN IP роутера (например `192.168.1.1`), профиль правил (**семейный** `routing-a-family.txt` или **рабочий с AI/dev** `routing-a-work.txt`), нужен ли аппаратный Kill Switch (`да` / `--no-killswitch`).

---

## Этап 1 — Проверка VPS и DNS

1. Проверь SSH-доступ и ресурсы VPS:
   ```bash
   ssh root@<VPS_IP> "uname -a; free -h; df -h /; ss -tulpn | grep -E ':(80|443|2053)\b' || true"
   ```
   - Если порты `80`/`443` уже заняты — остановись и согласуй с пользователем.
   - Минимум: **≥ 1 ГБ RAM** (при 1 ГБ желательно добавить 1–2 ГБ swap) и **≥ 4 ГБ свободного диска**.
2. Проверь, что обе DNS `A`-записи уже обновились:
   ```bash
   dig +short A x.<domain> @1.1.1.1
   dig +short A n.<domain> @1.1.1.1
   ```
   Обе должны вернуть `<VPS_IP>`. Не запускай `setup-vps.sh` раньше — иначе Caddy упрётся в rate-limit Let's Encrypt.

---

## Этап 2 — Раскатка серверного стека (`vps/setup-vps.sh`)

1. Скопируй папку `vps/` на сервер и запусти установщик:
   ```bash
   scp -r vps root@<VPS_IP>:/tmp/vpn-setup
   ssh root@<VPS_IP> "bash /tmp/vpn-setup/setup-vps.sh \
     --xhttp-domain x.<domain> \
     --reality-domain n.<domain> \
     --country-flag '🇩🇪' \
     --country-name 'Германия' \
     --with-tg-proxy && rm -rf /tmp/vpn-setup"
   ```
   *(Если Telegram-прокси не нужен — передай `--no-tg-proxy`.)*
2. Убедись по выводу шага `8/8`:
   - `HTTPS ready: x.<domain> (200), n.<domain> (200)`
   - `E2E Reality (:443)  -> <VPS_IP>`
   - `E2E XHTTP   (:2053) -> <VPS_IP>`
   - Если включён TG-прокси: `E2E Telegram MTProto FakeTLS (www.apple.com :443)` вернул сертификат `CN = www.apple.com`.
3. Скачай секреты с VPS себе локально (с правами `600`, вне git!):
   ```bash
   mkdir -p secrets && chmod 700 secrets
   scp root@<VPS_IP>:/opt/vpn/.secrets.env secrets/vps.env
   scp root@<VPS_IP>:/opt/vpn/hub.env secrets/hub.env
   scp root@<VPS_IP>:/opt/vpn/router-xhttp.json secrets/router-xhttp.json
   chmod 600 secrets/*
   ```

---

## Этап 3 — Портал подписки под OneXray (`hub/build_hub.py`)

Если пользователь выбрал Вариант A или B:
1. В `secrets/hub.env` пропиши реальный `HUB_DOMAIN` (например `hub.<domain>` для Варианта A, либо `x.<domain>` для Варианта B).
2. Собери бандл:
   - Для PHP-хостинга (Beget, Apache):
     ```bash
     python3 hub/build_hub.py --env secrets/hub.env --out secrets/hub-out
     ```
   - Для статики (Caddy на VPS / Nginx / Pages):
     ```bash
     python3 hub/build_hub.py --env secrets/hub.env --out secrets/hub-out --static
     ```
3. Выложи содержимое `secrets/hub-out/site/` на хостинг:
   - **Beget / shared-хостинг:** распаковать `secrets/hub-out/hub.zip` в `public_html/` поддомена `hub.<domain>` с включённым SSL Let's Encrypt.
   - **Статика прямо на VPS (Вариант B):** скопируй `secrets/hub-out/site/<TOKEN>/` в `/opt/vpn/decoy/<TOKEN>/` на VPS (`chmod -R a+rX`), и портал сразу станет доступен по `https://x.<domain>/<TOKEN>/` без доп. хостинга! *(Заодно в `Caddyfile` для `@sub` уже ничего менять не нужно — Caddy отдаст `/<TOKEN>/index.html` и `/<TOKEN>/sub.txt` из `/srv/decoy`.)*
4. Проверь живой URL по HTTPS:
   - Корень `/` отдаёт нейтральную `404` / заглушку.
   - `/<TOKEN>/` отдаёт `200 OK`, содержит ссылки App Store + Google Play + `onexray://onexray.com/sub/add?` + `onexray://onexray.com/config/add?type=custom&data=` (+ `tg://proxy?` если включён).
   - `/<TOKEN>/sub.php` (или `sub.txt`) декодируется из Base64 в 2 рабочие ссылки `vless://`.
5. **Обязательно предупреди пользователя о нюансе OneXray:**
   После нажатия **«Добавить правила в OneXray»** правила импортируются, но **активируются вручную**: в OneXray нужно открыть **Подключение → Маршрутизация → Своя маршрутизация** и напротив **Family Re:filter** нажать **Выбрать** (иначе останется режим «Всё через VPN»).

---

## Этап 4 (опционально) — Настройка OpenWrt-роутера (Netis N6 / OpenWrt 24.x)

Выполняй **только если пользователь подтвердил настройку роутера** на Этапе 0!

1. Проверь роутер по SSH (`ROUTER=<LAN_IP>`, например `192.168.1.1`):
   ```bash
   ssh root@$ROUTER "cat /etc/openwrt_release; free -m; df -h /overlay"
   ```
   Нужно: OpenWrt 24.x (`fw4`), RAM ≥ 256 МБ (минимум 128 МБ), свободного места в `/overlay` ≥ 35 МБ.
2. Поставь нужные пакеты на роутер:
   ```bash
   ssh root@$ROUTER "opkg update && opkg install v2raya xray-core curl ca-bundle kmod-nft-tproxy luci-i18n-base-ru luci-i18n-firewall-ru"
   ```
3. Залей `router/` и запусти установщик:
   ```bash
   scp -O -r router root@$ROUTER:/tmp/openwrt-vpn-kit
   # Полный рабочий режим (Kill Switch + AI/Dev хук):
   ssh root@$ROUTER "sh /tmp/openwrt-vpn-kit/install.sh && rm -rf /tmp/openwrt-vpn-kit"
   # ИЛИ мягкий семейный режим (без AI-хука и/или без Kill Switch):
   # ssh root@$ROUTER "sh /tmp/openwrt-vpn-kit/install.sh --no-ai-hook --no-killswitch && rm -rf /tmp/openwrt-vpn-kit"
   ```
4. Скопируй готовый XHTTP-профиль `secrets/router-xhttp.json` на роутер:
   ```bash
   scp -O secrets/router-xhttp.json root@$ROUTER:/etc/v2raya/confdir/98-xhttp.json
   ssh root@$ROUTER "chmod 600 /etc/v2raya/confdir/98-xhttp.json"
   ```
5. Скачай базы Re:filter и проверь конфиг Xray:
   ```bash
   ssh root@$ROUTER "/usr/bin/update-refilter.sh"
   ```
6. Попроси пользователя выполнить 1-минутную первичную настройку в `http://<ROUTER>:2017/` (v2rayA):
   - Создать логин/пароль администратора.
   - **Import** → вставить `MAIN_SUB_URL` → выбрать узел → **Ready / Start**.
   - **Setting**: `Transparent Proxy = On: Follow Rule Port`, `Implementation = tproxy`, `Rule Port Mode = RoutingA` (вставить содержимое `router/routing-a-family.txt` или `router/routing-a-work.txt`), `Prevent DNS Spoofing = Do Not Split` → **Save & Apply**.
7. Проведи сквозную проверку на роутере:
   ```bash
   ssh root@$ROUTER "/usr/bin/vpn-watchdog.sh --check-only && cat /tmp/vpn-watchdog/status.json"
   ```
   Убедись, что `status: "ok"`, `vpn_exit_ip == <VPS_IP>`, `isp_public_ip != <VPS_IP>`, `direct_ok: true`, а панель `http://<ROUTER>/vpn-status/` открывается и показывает зелёный статус.

---

## Справочник известных граблей (чтобы не тратить время)

- **`3x-ui 3.12+` и `/login` → HTTP 403 CSRF:** не логинься через cookie-форму в скриптах — используй временный Bearer-токен (`/app/x-ui setting -getApiToken`) и удаляй его из `api_tokens` в SQLite с хоста (`sqlite3` внутри контейнера отсутствует).
- **`3x-ui 3.12+` и добавление клиентов:** эндпоинт `/panel/api/inbounds/addClient` устарел (404); клиенты создаются через `POST /panel/api/clients/add` с массивом `inboundIds: [1, 2]`.
- **`Xray 26+` и `xray x25519`:** формат вывода сменился на `Password (PublicKey): <KEY>` — всегда бери последнее поле `$NF`, а не `$2`.
- **`nginx:1.27-alpine` stream:** обязательно указывай `resolver 127.0.0.11 valid=10s ipv6=off;` внутри `stream {}`, иначе nginx не резолвит имена Docker-контейнеров.
- **OpenWrt `scp`:** на OpenWrt 24 используется Dropbear без SFTP-подсистемы, поэтому с macOS/Linux всегда передавай флаг **`scp -O`** (legacy SCP protocol).
- **OneXray deep links:** официальные схемы — `onexray://onexray.com/sub/add?url=...` и `onexray://onexray.com/config/add?type=custom&data=<percent-encoded-base64-json>#Name` (не `onexray://import`).
