# remnasetup.sh и remnasetup/ — устройство (для разработки)

Возможности и отличия от оригинала — в [remnasetup/README.md](../remnasetup/README.md). Здесь то, что нужно знать перед правкой кода.

## Установщик `remnasetup.sh`

- Скачивает архив репозитория, проверяет состав и синтаксис и только потом заменяет `/opt/remnasetup`. При ошибке остаётся прежняя установка.
- `REMNASETUP_REF` — ветка, тег или коммит (по умолчанию `main`). `REMNASETUP_ARCHIVE_URL` — свой архив для тестов, можно `file://`.
- Обязательные файлы перечислены в цикле `for required in …`: при переименовании править и там.
- `hidepid.sh` копируется из корня репозитория, выбранный язык меню сохраняется.
- Аргументы передаются дальше: `install-node`, `install-node-only`, `install-caddy-node`, `install-nginx-node`, `install-bbr`, `install-warp`, `update-node`.

## Папка `remnasetup/`

| Путь | Что внутри |
|------|------------|
| `remnasetup.sh` | меню, статус, неинтерактивные команды |
| `scripts/common/node.sh` | общий код ноды |
| `scripts/common/panel.sh` | общий код панели |
| `scripts/common/warp.sh` | WARP |
| `scripts/common/functions.sh` | ввод: `question`, `is_non_interactive`; `nas_substep` для node-autosetup |
| `scripts/common/acme-hook.sh` | хук certbot для порта 80 |
| `scripts/remnanode`, `remnawave`, `backups` | установка и обновление ноды и панели, бэкапы |
| `data/` | шаблоны compose, Caddy, Nginx и сайт-заглушка |

## Решения

- RemnaSetup в неинтерактивном режиме (`NON_INTERACTIVE=true` или нет tty): `install-full.sh::apply_non_interactive_defaults` проверяет обязательные переменные заранее. `question()` при EOF завершает скрипт, а не зацикливается. Неинтерактивные команды `remnasetup.sh` возвращают код выхода скрипта.
- В `node.sh` compose заполняется через `awk` + `ENVIRON`, а не `sed "s|..|$SECRET_KEY|"`: иначе ключ виден в `ps`.
- HTTP-01: первый выпуск — `standalone` (nginx ещё не настроен), потом `check_certbot_renewal` переводит сертификат на `webroot` и делает пробное продление. Неудача установку не прерывает. При первом выпуске (`REMNASETUP_ACME_FORCE=1`) nginx останавливается всегда, даже если рядом уже есть `webroot`.
- `acme-hook.sh` побайтно продублирован в `ufw.sh`, менять обе копии. Проверка — в [ufw.md](ufw.md).
- `apt-get` в `functions.sh` — обёртка: ждёт занятый apt до 5 минут. `DPkg::Lock::Timeout` не действует на блокировку списков (`apt-get update`), поэтому там повтор в цикле. Такой же цикл есть в корневых скриптах (`apt_update`, `nas_apt_update`).
- Docker ставится через `install_docker_engine`: `curl | sh` при неудачной загрузке возвращает успех.
- Caddy панели: оба файла пишет `panel_write_caddy` из `panel.sh`. Сайт страницы подписок сохраняется (`panel_detect_subscription`); без панели на сервере Caddy работает в сети хоста. Контейнеры останавливаются только после всех ответов.
- Удаление WARP не трогает чужие туннели в `/etc/wireguard`; пакет `wireguard` удаляется, только если других `*.conf` нет.
- Очистка S3 удаляет только `remnawave-backup-*.7z`. Скрипт авто-бэкапа копируется в `/opt/backups/auto_backup/` при настройке: чтобы получить исправления, авто-бэкап нужно настроить заново.
