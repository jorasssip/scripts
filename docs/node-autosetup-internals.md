# node-autosetup.sh — устройство (для разработки)

Как пользоваться, формат конфига и коды выхода — в [node-autosetup.md](node-autosetup.md). Здесь то, что нужно знать перед правкой кода.

## Решения

- **Секреты не передаются через argv/URL.** `node-autosetup.sh` читает конфиг `KEY=VALUE` из stdin, разбирает построчно по белому списку (никакого `source`), всё валидирует до изменений. Шагам значения уходят через `export`. Лог маскируется awk-фильтром, которому секреты передаются через окружение. По той же причине в `node.sh` compose заполняется через `awk` + `ENVIRON`, а не `sed "s|..|$SECRET_KEY|"`.
- **`--detach` = transient systemd unit `node-autosetup`.** Смена сети (ipv6/netplan) может порвать SSH, процесс сессии получил бы SIGHUP. Конфиг для юнита лежит в `/run/node-autosetup/config` (tmpfs), юнит удаляет его сразу после чтения. Копия скрипта ставится в `/usr/local/sbin/node-autosetup` через `declare -f`: это работает и при запуске через `bash <(curl …)`, где `$0` = `/dev/fd/63`. Поэтому **весь код `node-autosetup.sh` должен быть в функциях**, глобальные переменные задаются только в `nas_globals`.
- Юнит не наследует окружение. Единственное, что передаётся через `systemd-run --setenv`, — `REMNASETUP_ARCHIVE_URL` (адрес архива для тестов, не секрет, только `https://` или `file:///`). Секреты так передавать нельзя: `--setenv` виден в `systemctl show`.
- Статус для внешней программы — `/var/lib/node-autosetup/status` (key=value, атомарная запись), `node-autosetup --status` / `--log N`. С 1.1.0: `run_id=` (из `RUN_ID` конфига, привязка к запуску программы), `substeps=`/`substep=` (подшаги `node`: RemnaSetup вызывает `nas_substep` из `functions.sh`, который пишет в `$NAS_SUBSTEP_FILE`; вне node-autosetup это no-op), юнит с `RuntimeMaxSec=TIMEOUT_MIN`.
- `--check` печатает машиночитаемые строки `check.<имя>=ok|warn|fail текст` и `existing_node=yes|no` (их читает Nodekeep). Те же проверки (`nas_preflight`) идут перед каждым запуском, `fail` → код 2 до изменений.
- `KEEP_SECRET_KEY` / `KEEP_DNS_TOKEN`: секрет берётся на сервере (compose/.env ноды, `/root/.secrets/certbot/*.ini`) и не покидает его — так программа меняет параметры установленной ноды, не зная ключа. `UPDATE_REMNANODE` по умолчанию `no` (с 1.1.0): переустановка рабочей ноды только явно.
- Все скрипты шагов скачиваются до первого изменения: после отключения IPv6 и смены IP загрузка может сломаться.
- `curl | bash` занимает stdin скриптом, поэтому для передачи конфига через stdin используется `bash <(curl …)`. Через `sudo` процесс-подстановка не проходит: сначала скачать в файл.
- Swap по умолчанию — 2047 МБ: так попросил владелец.

## Проверка

```bash
shellcheck -S warning node-autosetup.sh   # если установлен
bash node-autosetup.sh --config example.env --check   # на сервере, от root
```

Интеграционный тест в Docker. Образы Debian 12 и Ubuntu 24.04 с systemd запускаются с `--privileged --cgroupns=host --tmpfs /run --tmpfs /run/lock`, на volume выносятся `/var/lib/docker` и `/var/lib/containerd` (иначе ломается Docker-in-Docker). Репозиторий монтируется в `/repo`, запуск — `--local /repo` плюс `REMNASETUP_ARCHIVE_URL=file:///…` с архивом рабочей копии. Так проверено: `--check`, `--detach`, `ipv6.sh`, полная установка ноды с Caddy (чистая и повторная), коды 2 и 3, падение юнита. Swap (в контейнере отказывается), удачный netplan (нужен реальный второй IPv4) и `default_qdisc` проверяются только на VPS.
