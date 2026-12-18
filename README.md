# vpn-home-kit

Готовый open-source комплект для самостоятельного развёртывания личного и семейного VPN + прокси для Telegram **с опциональной настройкой домашнего OpenWrt-роутера**. Спроектирован так, чтобы его мог развернуть под ключ как человек, так и любой AI-агент (Claude Code, Codex, Cursor, Antigravity и др.) за 10–15 минут.

---

## Что входит в комплект

```text
                ┌────────────────────────────────────────────────────┐
                │            Зарубежный Ubuntu VPS (/opt/vpn)        │
  Интернет ───▶ │  vpn-stream (nginx :443 & :2053, SNI-роутинг)      │
                │    ├─ n.<domain>     → 3x-ui (VLESS Reality)       │
                │    ├─ x.<domain>     → Caddy → 3x-ui (VLESS XHTTP) │
                │    └─ www.apple.com  → mtg (Telegram MTProto) [опц]│
                └────────────────────────────────────────────────────┘
                                         ▲
               ┌─────────────────────────┴──────────────────────────┐
               │                                                    │
    ┌──────────┴───────────┐                            ┌───────────┴────────────┐
    │  Телефоны (iOS/Andr) │                            │ OpenWrt-роутер [опц.]  │
    │  OneXray (App Store  │                            │ Netis N6 / OpenWrt 24  │
    │  РФ + Google Play)   │                            │ v2rayA + Re:filter +   │
    │  через портал hub/   │                            │ Kill Switch + /status  │
    └──────────────────────┘                            └────────────────────────┘
```

| Модуль | Папка | Что делает |
| --- | --- | --- |
| **1. Сервер (VPS)** | [`vps/`](vps/) | Ставит Docker-стек (`nginx stream` + `Caddy` с авто-SSL Let's Encrypt + `3x-ui 3.12` с **VLESS Reality self-steal** и **VLESS XHTTP** на `:443` и `:2053` + опционально **Telegram MTProto FakeTLS** за тем же `:443`), настраивает UFW и `fail2ban`, сам генерирует все ключи/UUID и прогоняет E2E-тест. |
| **2. Портал подписки** | [`hub/`](hub/) | Генерирует простую страницу подключения без внешних CDN (со встроенным SVG QR-кодом) строго под **OneXray** (есть в РФ App Store и Google Play): 1-клик подписка, 1-клик импорт правил **Re:filter** (банки, Госуслуги, Ozon, Яндекс — напрямую) без скачивания `.json`, + кнопка **«Подключить в Telegram»**. |
| **3. Домашний роутер** *(опционально)* | [`router/`](router/) | Настраивает OpenWrt 24.x (**Netis N6** и аналоги от 256 МБ RAM): прозрачный точечный VPN (`v2rayA` + `TPROXY` + `Re:filter`), аппаратный Kill Switch (`fw4`), watchdog с защитой от ТСПУ-пауз, автообновление баз, веб-панель `http://<router-ip>/vpn-status/` и 1-клик переключение на резервный VPS. |
| **4. Инструкция агенту** | [`AGENT_PLAYBOOK.md`](AGENT_PLAYBOOK.md) | Пошаговый сценарий для AI-агента: что спросить у владельца, в каком порядке раскатывать и какими командами проверять. |

---

## Запуск через AI-агента (самый быстрый способ)

1. Купи чистый Ubuntu 22.04 / 24.04 VPS за рубежом (1 vCPU, от 1 ГБ RAM, подойдут Fornex, VDSina, Aeza, Hetzner и др.) и любой домен (достаточно 2 `A`-записей `x.<domain>` и `n.<domain>` → IP твоего VPS).
2. Открой свой AI-агент (Claude Code / Cursor / Codex / Antigravity) и дай ему короткий промпт:

```text
Клонируй https://github.com/trueblackat/vpn-home-kit, прочитай AGENT_PLAYBOOK.md
и разверни мне всю связку под ключ. Сначала задай вопросы из Этапа 0
(нужен ли Telegram-прокси и будем ли настраивать OpenWrt-роутер).
```

Агент сам соберёт вводные, развернёт VPS, проверит туннели E2E, соберёт портал для телефонов и (если нужно) настроит твой роутер.

---

## Ручной быстрый старт

### 1. Развёртывание VPS (2–3 минуты)
Предварительно создай у регистратора две DNS `A`-записи на IP своего VPS:
- `x.example.online` → `<VPS_IP>` *(VLESS XHTTP, подписки, скрытая админка)*
- `n.example.online` → `<VPS_IP>` *(VLESS Reality self-steal, чистая заглушка)*

На чистом Ubuntu VPS:
```bash
git clone https://github.com/trueblackat/vpn-home-kit.git /tmp/vpn-home-kit
cd /tmp/vpn-home-kit
sudo bash vps/setup-vps.sh \
  --xhttp-domain x.example.online \
  --reality-domain n.example.online \
  --with-tg-proxy
```
*(Если Telegram-прокси не нужен — замени `--with-tg-proxy` на `--no-tg-proxy`.)*

После завершения все секреты и готовые артефакты сохраняются на VPS с правами `0600`:
- `/opt/vpn/.secrets.env` — логин/пароль и URL админки `3x-ui`, ссылки подписок (`main` и `family`), `TG_PROXY_URL`
- `/opt/vpn/hub.env` — готовый конфиг для генератора портала `hub/build_hub.py`
- `/opt/vpn/router-xhttp.json` — готовый XHTTP-профиль для OpenWrt-роутера

### 2. Страница подключения для телефонов (OneXray)
Скопируй `/opt/vpn/hub.env` с VPS к себе локально (например, в `hub/hub.env`), укажи свой `HUB_DOMAIN` и собери архив:
```bash
# Вариант A: для отдельного PHP-хостинга в РФ (Beget и т. п. — лучшая отказоустойчивость)
python3 hub/build_hub.py --env hub/hub.env

# Вариант B: для любого статического хостинга / Caddy (генерирует sub.txt без PHP)
python3 hub/build_hub.py --env hub/hub.env --static
```
Залей содержимое `hub/out/site/` (или распакуй `hub/out/hub.zip`) в корень сайта `HUB_DOMAIN` с HTTPS и открой выданный `PORTAL_URL` на телефоне.

### 3. Опционально: OpenWrt-роутер (Netis N6 / OpenWrt 24.x)
Подробная инструкция — в [`router/README.md`](router/README.md). Если роутер настраивать не нужно — этот шаг просто пропускается.

---

## Безопасность
- **Никогда не коммить** файлы `.secrets.env`, `hub.env`, `router-xhttp.json`, `hub.zip` и папку `out/` (они уже в `.gitignore`).
- Если у тебя рабочий/критичный VPN и отдельный семейный — лучше держать семейный портал на отдельном клиенте `family` (скрипт создаёт отдельных клиентов `main`, `family` и `router` сразу).
- Перед покупкой/запуском VPS полезно проверить его IP в [Shodan InternetDB](https://internetdb.shodan.io/) (нет ли «грязной» истории) и пинг из РФ.

## Лицензия
MIT — см. [`LICENSE`](LICENSE).
