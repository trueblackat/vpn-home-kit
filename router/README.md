# OpenWrt 24.x VPN-роутер (v2rayA + Re:filter + Kill Switch + мониторинг)

Переносимый комплект настройки домашнего роутера на базе **OpenWrt 24.x** (`fw4` / `nftables`). Проверен на **Netis N6** (`MT7621`, 256 МБ RAM / 128 МБ NAND) и подходит для любых роутеров с **≥ 256 МБ RAM** и **≥ 64 МБ Flash** (Cudy WR3000/H, Xiaomi AX3000T v1, GL.iNet MT3000 и др.).

## Что даёт роутер
- **Прозрачный точечный VPN (`TPROXY` + `Re:filter`):** все российские сервисы (банки, Госуслуги, Ozon, WB, Яндекс, Rutube, VK) идут напрямую с IP провайдера; заблокированные ресурсы и AI-сервисы — автоматически через VPS (на ТВ, приставках, телефонах и ПК без клиентов).
- **Аппаратный Kill Switch (`fw4`):** блокирует прямой обход `LAN → WAN` при падении/рестарте `v2rayA` (можно включать/выключать кнопкой в веб-панели или пропустить флагом `--no-killswitch`).
- **Watchdog + защита от ТСПУ-пауз:** проверка каждые 2 минуты в RAM (без износа флеша), детекция временного ТСПУ-блока TLS (не спамит рестартами), автообновление баз `Re:filter` в 05:00 с проверкой `sha256sum`.
- **Веб-панель `http://<router-ip>/vpn-status/`:** задержка, внешний IP, статус Kill Switch, переключатель подробных/лёгких логов, перезапуск и опциональное переключение между **Основным** и **Резервным** узлами в 1 клик.

---

## Быстрая установка (5–10 минут)

### 1. Установи пакеты на роутер (OpenWrt 24.x)
```sh
opkg update
opkg install v2raya xray-core curl ca-bundle kmod-nft-tproxy luci-i18n-base-ru luci-i18n-firewall-ru
```

### 2. Скопируй `router/` и запусти `install.sh`
С компьютера (подставь IP роутера, например `192.168.1.1`):
```sh
ROUTER=192.168.1.1
scp -O -r router root@$ROUTER:/tmp/openwrt-vpn-kit
```

Запуск на роутере:
- **Рабочий/полный режим** *(Kill Switch + расширенный AI/dev-хук)*:
  ```sh
  ssh root@$ROUTER "sh /tmp/openwrt-vpn-kit/install.sh && rm -rf /tmp/openwrt-vpn-kit"
  ```
- **Семейный / мягкий режим** *(без AI/dev-хука, Kill Switch опционально `--no-killswitch`)*:
  ```sh
  ssh root@$ROUTER "sh /tmp/openwrt-vpn-kit/install.sh --no-ai-hook --no-killswitch && rm -rf /tmp/openwrt-vpn-kit"
  ```

### 3. Подключи подписку и правила в `v2rayA`
1. Открой `http://<router-ip>:2017/` и создай логин/пароль администратора.
2. **Import** → вставь `MAIN_SUB_URL` из `/opt/vpn/.secrets.env` на VPS → выбери узел → **Ready / Start**.
3. **Setting**:
   - **Transparent Proxy / System Proxy:** `On: Follow Rule Port` (`tproxy`)
   - **Rule Port Mode:** `RoutingA` → **Configure** → вставь `routing-a-family.txt` или `routing-a-work.txt`
   - **Prevent DNS Spoofing:** `Do Not Split` *(чистые DNS `77.88.8.8 / 1.1.1.1 / 8.8.8.8` уже подменяются через `/etc/v2raya/confdir/99-dns.json`)*
   - **Save & Apply**
4. Один раз скачай базы `Re:filter`:
   ```sh
   ssh root@$ROUTER "/usr/bin/update-refilter.sh"
   ```

### 4. Рекомендуется: перевод туннеля роутера на `VLESS XHTTP :2053 + xmux`
Скрипт `vps/setup-vps.sh` уже сгенерировал готовый файл `/opt/vpn/router-xhttp.json` (отдельный клиент `router`, порт `2053`, `xmux`, `fp=chrome` — защищает от 5-минутных ТСПУ-пауз при шторме соединений):
```sh
scp -O router-xhttp.json root@$ROUTER:/etc/v2raya/confdir/98-xhttp.json
ssh root@$ROUTER "chmod 600 /etc/v2raya/confdir/98-xhttp.json && /etc/init.d/v2raya restart"
```

### 5. Опционально: резервный VPS и переключение в 1 клик
Если у тебя два VPS, положи их профили в `/etc/v2raya/profiles/primary.json` и `/etc/v2raya/profiles/backup.json` (`chmod 600`) — в веб-панели `http://<router-ip>/vpn-status/` автоматически появится кнопка **«Узел: Основной → Резерв»**.
