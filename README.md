# scripts

Сборник скриптов для быстрой настройки Linux-серверов.

## ⭐ Меню — все скрипты в одном

Цветное меню со статусом сервера: выберите один скрипт или сразу несколько (`1 4 5`, `1-3`, `a` — быстрая настройка ноды: swap + IPv6 + ufw + fail2ban). Меню заранее спросит все параметры (Enter — значение по умолчанию), покажет очередь, после подтверждения выполнит в правильном порядке (swap → IPv6 → netplan → ufw → fail2ban → RemnaSetup → автообновление) и выведет итог. Пункт 6 открывает меню RemnaSetup. Скрипты каждый раз скачиваются свежими, весь вывод пишется в `/var/log/jorasssip-scripts/`.

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/menu.sh)
```

Если вы не root:

```bash
curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/menu.sh | sudo bash
```

Каждый скрипт можно запускать и отдельно — команды ниже. О самом меню: [docs/menu.md](docs/menu.md).

## 🤖 Тихая установка ноды (node-autosetup)

Для автоматизации из своей программы по SSH. Одна команда, без единого вопроса: swap (2047 МБ, swappiness 10), отключение IPv6, основной IPv4 через netplan, нода через RemnaSetup. Каждый шаг включается своим ключом. Все значения, включая `SECRET_KEY` и токены, передаются строками `KEY=VALUE` **через stdin SSH-канала**: в URL и командной строке их нет, в лог они попадают замаскированными. Установка идёт systemd-юнитом и не прерывается, если SSH оборвался при смене сети. Прогресс показывает `node-autosetup --status`.

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/<COMMIT>/node-autosetup.sh) --stdin --detach < node.env
```

Формат конфига, коды выхода, статус, пример на Rust и модель безопасности описаны в [docs/node-autosetup.md](docs/node-autosetup.md).

## Swapfile

Создаёт и включает swap-файл на 2048 МБ:

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/swapfile.sh) --enable --size 2048
```

Все параметры: [docs/swapfile.md](docs/swapfile.md).

## fail2ban

Защита SSH от перебора паролей: бан после 2 неудачных попыток на 30 дней, повторные нарушители банятся всё дольше (до года):

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/fail2ban.sh) --maxretry 2 --bantime 30d
```

Все параметры: [docs/fail2ban.md](docs/fail2ban.md).

## IPv6

Отключает IPv6 (настройка сохраняется после перезагрузки). Чтобы включить обратно, замените `off` на `on`:

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/ipv6.sh) off
```

Все параметры: [docs/ipv6.md](docs/ipv6.md).

## ufw

Файрвол для ноды (только IPv4): весь входящий трафик закрыт, исходящий открыт. Открыты SSH и 443/tcp для всех, а порт ноды (определяется сам, без ноды 3001/tcp) — только для IP панели. Скрипт спросит IP панели, сам установит ufw/sudo, найдёт порт SSH и не даст отрезать текущую SSH-сессию:

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/ufw.sh)
```

Без вопросов (несколько панелей — через запятую, порт ноды меняется флагом `--node-port`):

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/ufw.sh) --panel-ip 203.0.113.10 --yes
```

Для страницы подписок или сайта — профиль `web`: только SSH, 443/tcp и решение по порту 80, без IP панели и порта ноды (в `menu.sh` — вопрос «Профиль», по умолчанию нода):

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/ufw.sh) --profile web --yes
```

Если на сервере работает Hysteria (443/udp уже разрешён или его слушает нода), порт остаётся открытым; вручную — `--udp443` / `--no-udp443`.

Важно: при каждом запуске все старые правила ufw сбрасываются (ufw сохраняет их копию в `/etc/ufw/*.rules.<дата>`). Docker обходит ufw: порты, опубликованные через `-p`, будут открыты всем — скрипт предупредит об этом.

Порт 80 и сертификаты, по умолчанию (`auto`):
- Caddy (сайт в `/etc/caddy/Caddyfile` или запущенный контейнер caddy) — 80/tcp открыт постоянно: Caddy сам продлевает сертификаты в любой момент;
- certbot с HTTP-01 (`standalone`, `nginx` или `webroot` в `/etc/letsencrypt/renewal/*.conf`) — 80/tcp закрыт, скрипт ставит хук certbot (`/usr/local/sbin/remnasetup-acme-hook`), который открывает порт только на время продления и закрывает после. Если хук поставить не удалось, 80 остаётся открытым, чтобы продление не упало;
- Cloudflare/Gcore DNS-01 — порт 80 не нужен.

Вручную: `--http` / `--no-http`. Ставить ufw можно и до установки ноды.

Все параметры: [docs/ufw.md](docs/ufw.md).

## Netplan primary IP

Меняет основной исходящий IPv4 на Ubuntu через Netplan policy routing: с бэкапом, проверкой и автоматическим откатом через 180 секунд, если что-то пошло не так. Интерактивно предлагает два действия: 1 — установить/заменить новый основной IPv4, 2 — вернуть исходный единственный IPv4:

```bash
curl -fsSL https://raw.githubusercontent.com/jorasssip/scripts/main/netplan-primary-ip.sh | sudo bash
```

Без вопросов — установить новый основной IPv4 (`NEW_IP` заменить на адрес) или откатиться к исходному:

```bash
curl -fsSL https://raw.githubusercontent.com/jorasssip/scripts/main/netplan-primary-ip.sh | sudo bash -s -- 1 NEW_IP
```

```bash
curl -fsSL https://raw.githubusercontent.com/jorasssip/scripts/main/netplan-primary-ip.sh | sudo bash -s -- 2
```

Требования к серверу, защита от потери доступа и cloud-init: [docs/netplan-primary-ip.md](docs/netplan-primary-ip.md).

## hidepid

Скрывает чужие процессы: обычный пользователь в `ps` и `/proc` видит только свои, поэтому не прочитает аргументы процессов root (например, пароль `7z -p…` во время бэкапа). Root и группа `proc` видят всё. Применяется сразу и при каждой загрузке (юнит `proc-hidepid.service`), выключается командой `off`. **RemnaSetup включает его автоматически при каждом запуске**; отдельно:

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/hidepid.sh) on
```

Важно: systemd официально не поддерживает глобальный hidepid. На сервере, куда заходит только root, ничего не меняется; у других пользователей вне группы `proc` могут сломаться пользовательские сессии (D-Bus) — скрипт покажет таких пользователей, админов добавьте в группу: `usermod -aG proc <user>`.

Все параметры: [docs/hidepid.md](docs/hidepid.md).

## Автообновление

Ночные обновления безопасности без сюрпризов: списки пакетов в 00:00 UTC, установка в 01:00 UTC (03:00 и 04:00 МСК), с низким приоритетом и не больше половины ядра. Зависшее скачивание списков прерывается через 30 минут и не держит блокировку apt. Часовой пояс сервера переводится в UTC (`--keep-tz` — не менять).

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/autoupdate.sh) --preset node
```

| Пресет | Перезагрузка (UTC) | Дополнительно |
|--------|--------------------|---------------|
| `node` | только если система просит, 01:20–01:58 | время своё у каждого сервера, чтобы ноды реже перезагружались одновременно |
| `site` | только если система просит, 02:00 | |
| `panel` | по субботам, 02:05 | |
| `bot` | по субботам, 02:05 | `needrestart` не перезапускает службы бота после обновления библиотек |
| `sub` | по субботам, 02:05 | после загрузки проверяет контейнеры и запускает остановленные |
| `monitor` | по воскресеньям, 02:00 | чтобы мониторинг видел субботние перезагрузки; ждёт конца бэкапа |

Любую часть пресета можно изменить: `--reboot never|needed|weekly`, `--reboot-time 02:30`, `--reboot-day Sun`, `--no-restart bot.service,bot1.service`, `--containers caddy,remnawave-subscription-page`, `--wait-for kuma-backup.service`. Без вопросов — `--yes`, состояние — `--status`, вернуть настройки системы — `--uninstall`.

Перезагрузка ждёт конца обновления и пропускается, если в этот момент кто-то вручную работает с apt. Время ноды выбирается по `machine-id` из 20 вариантов, поэтому у двух нод оно может совпасть: тогда задайте `--reboot-time`. Ставятся только обновления, разрешённые `unattended-upgrades` (по умолчанию безопасность); Docker и сторонние репозитории не обновляются.

Все параметры: [docs/autoupdate.md](docs/autoupdate.md).

## RemnaSetup

Установка и обновление панели **Remnawave** (с Caddy, страницей подписок, бэкапами в Telegram/S3) и ноды **Remnanode** (Caddy или Nginx self-steal, BBR, WARP, IPv6). Главный экран показывает статус сервера по ролям — панель, страница подписок, нода (сайт-заглушка, сертификат, WARP), система (BBR, IPv6, hidepid, ufw, fail2ban, Docker); `remnasetup.sh status` выводит его без меню. Исправленный форк [Capybara-z/RemnaSetup](https://github.com/Capybara-z/RemnaSetup); среди прочего wildcard-сертификат для ноды выпускается строго на введённый домен (`nl.domain.com` → `*.nl.domain.com`), а переустановка панели не удаляет базу без спроса. Полный список изменений — в [remnasetup/README.md](remnasetup/README.md).

```bash
bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/remnasetup.sh)
```

## Автор

[jorasssip](https://github.com/jorasssip). Лицензия: [MIT](LICENSE). RemnaSetup — © 2024 Capybara, MIT ([remnasetup/LICENSE](remnasetup/LICENSE)).
