# CLAUDE.md — jorasssip/scripts

Bash-скрипты для быстрой настройки серверов Debian/Ubuntu под VPN-ноды Remnawave. Запускаются как `bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/<ref>/<file>)`, поэтому каждый файл в корне самодостаточен.

## Карта

**Перед работой со скриптом прочитать его документ, остальные не открывать.** В конце каждого есть раздел «Для разработки».

| Файл | Назначение | Документ |
|------|------------|----------|
| `menu.sh` | общее интерактивное меню | `docs/menu.md` |
| `swapfile.sh` | swap-файл и swappiness | `docs/swapfile.md` |
| `ipv6.sh` | включить / выключить IPv6 | `docs/ipv6.md` |
| `netplan-primary-ip.sh` | основной исходящий IPv4 | `docs/netplan-primary-ip.md` |
| `ufw.sh` | файрвол, порт 80 для сертификатов | `docs/ufw.md` |
| `fail2ban.sh` | защита SSH | `docs/fail2ban.md` |
| `hidepid.sh` | скрыть чужие процессы | `docs/hidepid.md` |
| `autoupdate.sh` | ночные обновления и перезагрузка | `docs/autoupdate.md` |
| `node-autosetup.sh` | тихая установка ноды по SSH | код: `docs/node-autosetup-internals.md`; использование (большой): `docs/node-autosetup.md` |
| `remnasetup.sh`, `remnasetup/` | установщик и форк RemnaSetup | код: `docs/remnasetup.md`; возможности: `remnasetup/README.md` |

## Общие правила

- **Секреты не передаются через argv, URL и `systemd-run --setenv`** и не попадают в лог.
- **Nodekeep** закрепляет `swapfile.sh`, `ipv6.sh`, `netplan-primary-ip.sh`, `ufw.sh`, `fail2ban.sh` по коммиту и SHA-256, а также запускает `node-autosetup.sh`. Аргументы и поведение без флагов не ломать, новые возможности — новыми флагами.
- **`ufw.sh` содержит копию `remnasetup/scripts/common/acme-hook.sh`**, менять обе.
- **Весь код `node-autosetup.sh` — в функциях**, глобальные переменные только в `nas_globals`.
- Файлы `*.sh` — с LF: с CRLF bash упадёт.
- Поведение изменилось — обновить документ скрипта, а если изменились команды, то и `README.md`. Подробности писать в `docs/`, не сюда.

## Проверка перед коммитом

Автотестов нет.

```bash
for f in *.sh remnasetup/remnasetup.sh remnasetup/scripts/*/*.sh; do bash -n "$f" || echo "FAIL $f"; done
awk '/<<.ACME_HOOK_EOF./{f=1;next}/^ACME_HOOK_EOF$/{f=0}f' ufw.sh | diff - remnasetup/scripts/common/acme-hook.sh
```

Тест установки в Docker — `docs/node-autosetup-internals.md`.
