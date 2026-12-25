# CLAUDE.md — jorasssip/scripts

Сборник bash-скриптов для быстрой настройки Linux-серверов (Debian/Ubuntu) под VPN-ноды Remnawave. Скрипты запускаются на серверах как `bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/<ref>/<file>)`, поэтому каждый файл в корне самодостаточен.

## Напоминание владельцу (удалить этот раздел, когда сделано)

Когда владелец пишет **с ПК** (локальная сессия, не облачная и не с телефона), в начале разговора напомнить: на серверах, где автообновление уже настроено, нужно заново запустить `autoupdate.sh`, лучше через Nodekeep. Предложить сделать это вместе, на серверах ничего не менять без его согласия.

- **Зачем:** с коммита `0c81d2a` (25.12.2026) плановая перезагрузка пропускается и во время ручного `apt-get update`. Уже созданный юнит сам не обновляется. Срочности нет.
- **Где нужно:** `/etc/systemd/system/autoupdate-reboot.service` есть, но `grep lists/lock` по нему ничего не находит. Нет файла (`reboot=never` или автообновление не настроено) — ничего не делать.
- **Как:** сначала прочитать `/etc/jorasssip-autoupdate.conf` и запустить с тем же пресетом и теми же параметрами (`--reboot`, `--reboot-time`, `--reboot-day`, `--no-restart`, `--containers`), иначе ручные настройки сбросятся на значения пресета. Если часовой пояс сервера не UTC, добавить `--keep-tz`.
- **Nodekeep:** `autoupdate.sh` нет в списке закреплённых скриптов ниже. Сначала проверить в Nodekeep, умеет ли он его запускать; если нет — добавить пункт или запустить по SSH.
- **После:** проверить `grep lists/lock` и `--status` на каждом сервере, затем удалить этот раздел.

## Структура

| Файл | Назначение |
|------|------------|
| `menu.sh` | интерактивное меню: выбор нескольких скриптов, вопросы заранее, запуск по порядку, лог в `/var/log/jorasssip-scripts/` |
| `node-autosetup.sh` | тихая установка ноды для автоматизации по SSH: swap → IPv6 off → netplan primary IP → RemnaSetup. Документация: `docs/node-autosetup.md` |
| `swapfile.sh` | swap-файл + `vm.swappiness` (`--enable --size N --swappiness N`, `--disable`) |
| `ipv6.sh` | `on` / `off` / `status`, через `/etc/sysctl.d` |
| `netplan-primary-ip.sh` | основной исходящий IPv4 через Netplan policy routing (таблица 100), автооткат через 180 с; `1 IP` / `2`. Копия из отдельного репо jorasssip/netplan-primary-ip |
| `ufw.sh`, `fail2ban.sh`, `hidepid.sh` | файрвол (`--profile node` по умолчанию / `web` для страницы подписок и сайта), защита SSH, hidepid=2 |
| `autoupdate.sh` | ночные обновления и плановая перезагрузка, пресеты `node/site/panel/bot/sub/monitor`, `--status`, `--uninstall`; состояние в `/etc/jorasssip-autoupdate.conf` (его читает `status_7` в `menu.sh`) |
| `remnasetup.sh` | установщик RemnaSetup: скачивает архив репо (`REMNASETUP_REF`), проверяет, кладёт `remnasetup/` в `/opt/remnasetup`, запускает |
| `remnasetup/` | форк Capybara-z/RemnaSetup (панель/нода). Общий код ноды — `scripts/common/node.sh`, WARP — `warp.sh`, ввод — `functions.sh` (`question`, `is_non_interactive`) |
| `docs/` | подробная документация отдельных функций |

## Ключевые решения

- **Секреты не передаются через argv/URL.** `node-autosetup.sh` читает конфиг `KEY=VALUE` из stdin, разбирает построчно по белому списку (никакого `source`), всё валидирует до изменений. Шагам значения уходят через `export`. Лог маскируется awk-фильтром, которому секреты передаются через окружение. По той же причине в `node.sh` compose заполняется через `awk` + `ENVIRON`, а не `sed "s|..|$SECRET_KEY|"`.
- **`--detach` = transient systemd unit `node-autosetup`.** Смена сети (ipv6/netplan) может порвать SSH, процесс сессии получил бы SIGHUP. Конфиг для юнита лежит в `/run/node-autosetup/config` (tmpfs), юнит удаляет его сразу после чтения. Копия скрипта ставится в `/usr/local/sbin/node-autosetup` через `declare -f`: это работает и при запуске через `bash <(curl …)`, где `$0` = `/dev/fd/63`. Поэтому **весь код `node-autosetup.sh` должен быть в функциях**, глобальные переменные задаются только в `nas_globals`.
- Юнит не наследует окружение. Единственное, что передаётся через `systemd-run --setenv`, — `REMNASETUP_ARCHIVE_URL` (адрес архива для тестов, не секрет, только `https://` или `file:///`). Секреты так передавать нельзя: `--setenv` виден в `systemctl show`.
- Статус для внешней программы — `/var/lib/node-autosetup/status` (key=value, атомарная запись), `node-autosetup --status` / `--log N`. С 1.1.0: `run_id=` (из `RUN_ID` конфига, привязка к запуску программы), `substeps=`/`substep=` (подшаги `node`: RemnaSetup вызывает `nas_substep` из `functions.sh`, который пишет в `$NAS_SUBSTEP_FILE`; вне node-autosetup это no-op), юнит с `RuntimeMaxSec=TIMEOUT_MIN`.
- `--check` печатает машиночитаемые строки `check.<имя>=ok|warn|fail текст` и `existing_node=yes|no` (их читает Nodekeep). Те же проверки (`nas_preflight`) идут перед каждым запуском, `fail` → код 2 до изменений.
- `KEEP_SECRET_KEY` / `KEEP_DNS_TOKEN`: секрет берётся на сервере (compose/.env ноды, `/root/.secrets/certbot/*.ini`) и не покидает его — так программа меняет параметры установленной ноды, не зная ключа. `UPDATE_REMNANODE` по умолчанию `no` (с 1.1.0): переустановка рабочей ноды только явно.
- Все скрипты шагов скачиваются до первого изменения: после отключения IPv6 и смены IP загрузка может сломаться.
- RemnaSetup в неинтерактивном режиме (`NON_INTERACTIVE=true` или нет tty): `install-full.sh::apply_non_interactive_defaults` проверяет обязательные переменные заранее. `question()` при EOF завершает скрипт, а не зацикливается. Неинтерактивные команды `remnasetup.sh` возвращают код выхода скрипта.
- `netplan-primary-ip.sh` без вопросов отключает cloud-init для сети только при `DISABLE_CLOUD_INIT_NET=yes`.
- Порт 80 в `ufw.sh --http auto`: Caddy — открыт постоянно; certbot HTTP-01 (standalone/nginx/webroot) — закрыт, ставится хук `remnasetup-acme-hook` (renewal-hooks pre/post), открывающий 80 только на продление; nginx хук останавливает только для standalone. **`ufw.sh` содержит побайтную копию `remnasetup/scripts/common/acme-hook.sh` (`write_acme_hook`, файл в корне должен быть самодостаточным) — менять обе.** Проверка: `awk '/<<.ACME_HOOK_EOF./{f=1;next}/^ACME_HOOK_EOF$/{f=0}f' ufw.sh | diff - remnasetup/scripts/common/acme-hook.sh`.
- Nodekeep (меню сервера) закрепляет `swapfile.sh`, `ipv6.sh`, `netplan-primary-ip.sh`, `ufw.sh`, `fail2ban.sh` по коммиту и SHA-256: аргументы и поведение без флагов не ломать, новые возможности — новыми флагами.
- `autoupdate.sh`: перезагружает только свой таймер `autoupdate-reboot` (штатный `Automatic-Reboot` выключен: он считает время по поясу сервера). Все времена с суффиксом `UTC`. `remove_legacy` узнаёт прежнюю ручную настройку по содержимому файлов и переносит её в `/var/backups/autoupdate`. Не считать большие числа в awk: `mawk` из Debian 12 обрезает `%d` до 32 бит. Перед стартом таймеров нужен `reset-failed`, иначе несколько запусков подряд упираются в start limit systemd.
- `menu.sh`: названия в таблицах берутся из `PADDED` (выровнены вручную до 20 знаков), потому что `printf %-20s` считает байты и ломает кириллицу. Новый пункт меню добавлять и туда.

## Проверка

Тестов нет. Перед коммитом:

```bash
for f in *.sh remnasetup/remnasetup.sh remnasetup/scripts/*/*.sh; do bash -n "$f" || echo "FAIL $f"; done
shellcheck -S warning node-autosetup.sh   # если установлен
bash node-autosetup.sh --config example.env --check   # на сервере, от root
```

Интеграционный тест в Docker. Образы Debian 12 и Ubuntu 24.04 с systemd запускаются с `--privileged --cgroupns=host --tmpfs /run --tmpfs /run/lock`, на volume выносятся `/var/lib/docker` и `/var/lib/containerd` (иначе ломается Docker-in-Docker). Репозиторий монтируется в `/repo`, запуск — `--local /repo` плюс `REMNASETUP_ARCHIVE_URL=file:///…` с архивом рабочей копии. Так проверено: `--check`, `--detach`, `ipv6.sh`, полная установка ноды с Caddy (чистая и повторная), коды 2 и 3, падение юнита. Swap (в контейнере отказывается), удачный netplan (нужен реальный второй IPv4) и `default_qdisc` проверяются только на VPS.

## Подводные камни

- Файлы `*.sh` с LF (`.gitattributes`). На Windows не сохранять с CRLF: bash упадёт.
- `menu.sh` при запуске из локального клона берёт скрипты рядом с собой, иначе качает с GitHub по `--ref`.
- `curl | bash` занимает stdin скриптом, поэтому для передачи конфига через stdin используется `bash <(curl …)`. Через `sudo` процесс-подстановка не проходит: сначала скачать в файл.
- `ipv6.sh off` отказывается, если SSH идёт по IPv6. `swapfile.sh` отказывается в контейнерах (без `--force`).
- Значение по умолчанию для swap в node-autosetup — 2047 МБ (так попросил владелец), в `menu.sh` — 2G.
