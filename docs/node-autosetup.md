# node-autosetup — тихая установка ноды одной командой

`node-autosetup.sh` настраивает сервер под ноду Remnawave без единого вопроса. Он рассчитан на запуск из внешней программы по SSH (например, из Rust). Шаги идут по порядку, ненужные пропускаются:

| # | Шаг       | Когда выполняется               | Что делает                                                        |
|---|-----------|---------------------------------|-------------------------------------------------------------------|
| 1 | `swap`    | `SWAP=yes`                      | `swapfile.sh --enable --size 2047 --swappiness 10`                |
| 2 | `ipv6`    | `DISABLE_IPV6=yes`              | `ipv6.sh off`                                                     |
| 3 | `netplan` | задан `PRIMARY_IPV4`            | `netplan-primary-ip.sh 1 <IP>` — новый основной исходящий IPv4     |
| 4 | `node`    | `NODE_MODE=full` или `node`     | RemnaSetup: `install-node` (полная) или `install-node-only`       |

Первая ошибка останавливает всю цепочку. Особенно это важно после `netplan`: если сеть откатилась, ставить ноду дальше нельзя.

## Как передаются значения и почему не в ссылке

Секреты (`SECRET_KEY`, токены Cloudflare/Gcore, почта) **никогда не попадают в URL или аргументы команды**. Иначе они оказались бы:

- в `ps` и `/proc/<pid>/cmdline` у всех процессов;
- в `auth.log` и `journald`: sshd и аудит могут записывать exec-команды;
- в истории shell;
- в логах GitHub, если положить их в query string ссылки.

Вместо этого:

1. **Команда без секретов.** Она только скачивает скрипт, закреплённый на коммите, и запускает его с `--stdin --detach`.
2. **Конфиг уходит в stdin того же SSH-канала**, то есть внутри шифрованного SSH. Это строки `KEY=VALUE`. Программа пишет их в канал и закрывает его (EOF).
3. **Скрипт разбирает конфиг построчно по белому списку ключей.** Конфиг никогда не выполняется через `source`/`eval`, поэтому `$(...)` в значении ничего не запустит. Все значения проверяются **до любых изменений на сервере**. Сообщения об ошибках называют только ключ, но не значение.
4. **С `--detach` скрипт:**
   - сохраняет нормализованный конфиг в `/run/node-autosetup/config` (tmpfs: в оперативной памяти, на диск не пишется, права `600`, только root);
   - ставит свою копию без секретов в `/usr/local/sbin/node-autosetup`;
   - запускает её systemd-юнитом `node-autosetup` и сразу возвращает управление.
5. **Юнит читает конфиг и тут же удаляет файл** (`shred -u`). Дальше значения живут только в памяти процессов.
6. **Скриптам-шагам значения передаются через переменные окружения** (`export`). Это не argv: `/proc/<pid>/environ` читает только root. Кроме того, RemnaSetup включает `hidepid=2`.
7. **Лог `/var/log/node-autosetup.log` (права `600`) пишется через фильтр.** Фильтр заменяет каждое значение секрета на `***`. В journald вывод шагов не попадает.

Почему `--detach`: `ipv6 off` и `netplan apply` могут на секунду порвать SSH-соединение. Процесс, привязанный к SSH-сессии, получил бы SIGHUP и умер посреди настройки сети. Юнит systemd от сессии не зависит. Программа просто переподключается и читает статус.

Что остаётся на сервере после установки, потому что это нужно самим сервисам:
- `SECRET_KEY` в `/opt/remnanode/docker-compose.yml` (`600`, каталог `700`);
- токены Cloudflare/Gcore в `/root/.secrets/certbot/*.ini` (`600`): по ним certbot продлевает сертификат.

## Команда запуска

Под root (`<REF>` — коммит репозитория, см. «Безопасность»):

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/jorasssip/scripts/<REF>/node-autosetup.sh) --stdin --detach
```

`bash <(...)`, а не `curl ... | bash`: при `curl | bash` stdin занят самим скриптом, а он нужен для конфига.

Если пользователь не root, нужен sudo без пароля. Процесс-подстановка `<(...)` через sudo не передаётся, поэтому сначала скачиваем файл:

```bash
f=$(mktemp) && curl -fsSL https://raw.githubusercontent.com/jorasssip/scripts/<REF>/node-autosetup.sh -o "$f" && sudo -n bash "$f" --stdin --detach; rc=$?; rm -f "$f"; exit $rc
```

С проверкой хэша файла (sha256 считается заранее у себя: `sha256sum node-autosetup.sh` на нужном коммите):

```bash
f=$(mktemp) && curl -fsSL https://raw.githubusercontent.com/jorasssip/scripts/<REF>/node-autosetup.sh -o "$f" && echo "<SHA256>  $f" | sha256sum -c --quiet && sudo -n bash "$f" --stdin --detach; rc=$?; rm -f "$f"; exit $rc
```

Ответ при успехе — одна строка в stdout, код выхода `0`:

```
started unit=node-autosetup run_id=<RUN_ID> status_cmd="/usr/local/sbin/node-autosetup --status" log=/var/log/node-autosetup.log
```

Юнит ограничен по времени: `RuntimeMaxSec` = `TIMEOUT_MIN` (по умолчанию 60 минут). Если его превысить, systemd остановит юнит, а статус станет `failed` с сообщением `stopped by SIGTERM (TIMEOUT_MIN=… reached …)`.

### Коды выхода

| Код | Значение                                                                         |
|-----|----------------------------------------------------------------------------------|
| 0   | запущено (`--detach`) / выполнено (без `--detach`) / проверка пройдена (`--check`) |
| 1   | ошибка во время настройки                                                        |
| 2   | неверный конфиг, аргументы или не пройдена проверка сервера (`fail`); **ничего не изменено** |
| 3   | установка уже идёт (юнит `node-autosetup` активен); в stderr есть `run_id=` идущего запуска |

При коде `2` в stderr идут строки вида `[!] config: DOMAIN: required for NODE_MODE=full, ...`, по одной на каждую проблему.

## Формат конфига

Формат такой:
- одна строка — `KEY=VALUE`;
- пустые строки и строки с `#` игнорируются, `\r` (Windows) отбрасывается;
- кавычки **не нужны и не снимаются**: всё после `=` (без пробелов по краям) и есть значение;
- пустое значение означает «по умолчанию»;
- неизвестный или повторяющийся ключ — ошибка;
- максимум 64 KB.

Булевы значения: `yes/no`, `y/n`, `true/false`, `1/0`, `on/off`.

### Подготовка сервера

| Ключ                         | По умолчанию | Описание |
|------------------------------|--------------|----------|
| `SWAP`                       | `no`         | создать swap-файл `/swapfile` (если есть — пересоздаётся под нужный размер) |
| `SWAP_SIZE`                  | `2047`       | размер в МБ (или `512M`, `2G`) |
| `SWAPPINESS`                 | `10`         | `vm.swappiness`, 0–200 |
| `DISABLE_IPV6`               | `no`         | отключить IPv6 (сохраняется после перезагрузки). Откажется, если SSH-сессия идёт по IPv6 или нет IPv4 default route |
| `PRIMARY_IPV4`               | —            | новый основной исходящий IPv4 через Netplan policy routing. Нужен netplan (Ubuntu). Если адрес уже основной, шаг пропускается |
| `NETPLAN_DISABLE_CLOUD_INIT` | `yes`        | если сетевой конфиг создан cloud-init (`50-cloud-init.yaml`), отключить cloud-init для сети, чтобы новый IP не пропал после перезагрузки. Об этом подробнее ниже |

### Нода (RemnaSetup)

| Ключ               | По умолчанию | Описание |
|--------------------|--------------|----------|
| `NODE_MODE`        | `full`       | `full` — Docker + self-steal сайт (Caddy/Nginx) + нода (+ WARP/BBR); `node` — только контейнер ноды; `none` — ноду не ставить |
| `SECRET_KEY`       | —            | **обязателен** для `full`/`node`: ключ ноды из панели (Nodes → нода). Символы `A-Z a-z 0-9 + / = . _ -`, от 16 знаков |
| `NODE_PORT`        | `3001`       | порт ноды для панели |
| `UPDATE_REMNANODE` | `no`         | нода уже установлена: `yes` — переустановить с новыми значениями (короткий перерыв для клиентов), `no` — не трогать. До 1.1.0 по умолчанию было `yes` |
| `KEEP_SECRET_KEY`  | `no`         | `yes` — взять `SECRET_KEY` установленной ноды (`/opt/remnanode/docker-compose.yml` или `.env`); `SECRET_KEY` при этом пустой. Ключ не покидает сервер. Нужно для смены параметров уже установленной ноды |
| `DOMAIN`           | —            | **обязателен** для `full`: домен self-steal сайта, например `nl.example.com` |
| `MONITOR_PORT`     | `8443`       | локальный порт сайта (Reality `target: 127.0.0.1:<порт>`), не 80/443 |
| `WEBSERVER`        | `caddy`      | `caddy` (сертификат выпускает сам, нужен 80/tcp) или `nginx` |
| `PROXY_PROTOCOL`   | `no`         | только nginx: proxy protocol (`xver: 1` в Xray) |
| `CERT_METHOD`      | —            | только nginx, **обязателен**: `cloudflare` (DNS-01, wildcard), `http` (HTTP-01 standalone), `gcore` (DNS-01, wildcard) |
| `CF_API_KEY`       | —            | `cloudflare`: API token (рекомендуется) или Global API key |
| `CF_EMAIL`         | —            | `cloudflare`: почта аккаунта |
| `GCORE_API_KEY`    | —            | `gcore`: API token |
| `LE_EMAIL`         | —            | `http` и `gcore`: почта для Let's Encrypt |
| `KEEP_DNS_TOKEN`   | `no`         | только nginx + `cloudflare`/`gcore`: взять токен из `/root/.secrets/certbot/cloudflare.ini` / `gcore.ini`; `CF_API_KEY`/`GCORE_API_KEY` пустые |
| `INSTALL_WARP`     | `no`         | только `full`: WARP native (wgcf) |
| `BBR`              | `yes`        | только `full`: включить BBR |
| `LANGUAGE`         | `ru`         | язык вывода RemnaSetup: `ru`/`en` |
| `SCRIPTS_REF`      | `main`       | ветка, тег или коммит `jorasssip/scripts`: откуда качать `swapfile.sh`, `ipv6.sh`, `netplan-primary-ip.sh` и RemnaSetup. Ставь тот же коммит, что и в команде запуска |

### Служебные

| Ключ          | По умолчанию | Описание |
|---------------|--------------|----------|
| `RUN_ID`      | —            | идентификатор запуска от вызывающей программы (`A-Z a-z 0-9 -`, 8–64 знака). Попадает в статус как `run_id=`: по нему программа после обрыва связи или своего перезапуска отличает свой запуск от прошлого |
| `TIMEOUT_MIN` | `60`         | 10–240: предельное время юнита в минутах (`--detach`) |

Секретными считаются `SECRET_KEY`, `CF_API_KEY`, `GCORE_API_KEY`, `CF_EMAIL`, `LE_EMAIL`. Они маскируются в логе и в сводке.

### Пример

```ini
# подготовка
SWAP=yes
DISABLE_IPV6=yes
PRIMARY_IPV4=203.0.113.20

# нода
NODE_MODE=full
SECRET_KEY=eyJub2RlQ2VydFBlbSI6Ii0tLS0tQkVHSU4...
NODE_PORT=3001
DOMAIN=nl.example.com
WEBSERVER=nginx
CERT_METHOD=cloudflare
CF_API_KEY=Abc123...
CF_EMAIL=admin@example.com
INSTALL_WARP=yes
BBR=yes

SCRIPTS_REF=<тот же коммит, что в команде>
```

Минимальный вариант: только swap и нода на Caddy.

```ini
SWAP=yes
SECRET_KEY=...
DOMAIN=nl.example.com
```

## Прогресс и результат

Статус лежит в `/var/lib/node-autosetup/status`. Он переписывается атомарно, права `644`, секретов в нём нет. Читать удобнее командой, которая заодно замечает внезапно умерший юнит:

```bash
node-autosetup --status
```

Пример вывода:

```
state=running
step=node
steps=swap,ipv6,netplan,node
done=swap,ipv6,netplan
substeps=packages,docker,bbr,site,node
run_id=6f1c2a9e-0d4b-4c55-9a51-3f7d2c8e1b20
message=running node
started=2026-12-06T10:00:00Z
updated=2026-12-06T10:01:12Z
version=1.0.0
log=/var/log/node-autosetup.log
substep=docker
```

- `substeps` — подшаги шага `node` в порядке выполнения: `packages`, `docker`, `warp`, `bbr`, `site` (Caddy/Nginx и сертификат), `node` (контейнер). Для `NODE_MODE=node` — `docker,node`.
- `substep` — текущий подшаг. Строка есть, только пока идёт шаг `node`. Её пишет RemnaSetup функцией `nas_substep` в `/var/lib/node-autosetup/substep`.
- `message` при `failed` содержит последнюю строку ошибки из лога, уже с маской: `step node failed with exit code 1: Caddy: could not get certificate …`.

| `state`   | Значение |
|-----------|----------|
| `none`    | запусков ещё не было |
| `queued`  | юнит создан, ещё не стартовал |
| `running` | идёт шаг `step` (`prepare` — скачивание скриптов) |
| `done`    | все шаги выполнены |
| `failed`  | шаг `step` упал, причина в `message`. Если юнит умер без записи статуса (kill, перезагрузка, OOM), `--status` покажет `failed` |

`--status` всегда выходит с кодом `0`, состояние надо брать из `state=`. Опрашивать раз в 3–5 секунд. Если SSH отвалился (на шагах `ipv6`/`netplan` это нормально), переподключиться и продолжить опрос. Полный шаг `node` занимает от 2 до 10 минут: Docker, сертификат, WARP.

Последние строки лога (секреты замаскированы), например чтобы показать пользователю причину ошибки:

```bash
node-autosetup --log 50
```

## Пример на Rust

Пример на крейте [`ssh2`](https://crates.io/crates/ssh2). С `russh` логика та же: `exec` → записать конфиг → `eof` → прочитать вывод и код выхода.

```rust
use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::Duration;
use ssh2::Session;

const REF: &str = "<commit sha>";

fn build_config(pairs: &[(&str, &str)]) -> Result<String, String> {
    let mut cfg = String::new();
    for (k, v) in pairs {
        // значение — одна строка; остальное (формат, длина) проверит сам скрипт
        if v.contains('\n') || v.contains('\r') {
            return Err(format!("{k}: value must be a single line"));
        }
        cfg.push_str(&format!("{k}={v}\n"));
    }
    Ok(cfg)
}

/// Код выхода и (stdout, stderr) одной команды; `input` уходит в stdin.
fn exec(sess: &Session, cmd: &str, input: &[u8]) -> anyhow::Result<(i32, String, String)> {
    let mut ch = sess.channel_session()?;
    ch.exec(cmd)?;
    ch.write_all(input)?;
    ch.send_eof()?;
    let (mut out, mut err) = (String::new(), String::new());
    ch.read_to_string(&mut out)?;
    ch.stderr().read_to_string(&mut err)?;
    ch.wait_close()?;
    Ok((ch.exit_status()?, out, err))
}

fn connect(host: &str) -> anyhow::Result<Session> {
    let tcp = TcpStream::connect((host, 22))?;
    let mut sess = Session::new()?;
    sess.set_tcp_stream(tcp);
    sess.handshake()?;
    sess.userauth_pubkey_file("root", None, "/path/to/key".as_ref(), None)?;
    Ok(sess)
}

fn install(host: &str, config: &str) -> anyhow::Result<()> {
    let sess = connect(host)?;
    let cmd = format!(
        "bash <(curl -fsSL https://raw.githubusercontent.com/jorasssip/scripts/{REF}/node-autosetup.sh) --stdin --detach"
    );
    let (code, out, err) = exec(&sess, &cmd, config.as_bytes())?;
    match code {
        0 => println!("{}", out.trim()),           // started unit=node-autosetup ...
        2 => anyhow::bail!("invalid config:\n{err}"), // ничего не изменено
        3 => println!("already running, polling"),
        _ => anyhow::bail!("start failed ({code}):\n{err}"),
    }
    drop(sess);

    // опрос; соединение может рваться на шагах ipv6/netplan — переподключаемся
    loop {
        std::thread::sleep(Duration::from_secs(5));
        let Ok(sess) = connect(host) else { continue };
        let Ok((_, status, _)) = exec(&sess, "/usr/local/sbin/node-autosetup --status", b"") else { continue };
        let get = |k: &str| status.lines()
            .find_map(|l| l.strip_prefix(&format!("{k}=")))
            .unwrap_or("").to_string();
        match get("state").as_str() {
            "done" => return Ok(()),
            "failed" => {
                let (_, log, _) = exec(&sess, "/usr/local/sbin/node-autosetup --log 40", b"")?;
                anyhow::bail!("step {} failed: {}\n{log}", get("step"), get("message"));
            }
            _ => println!("step {} (done: {})", get("step"), get("done")),
        }
    }
}
```

Секреты в программе держи только в памяти и не пиши их в свои логи. Конфиг строится в памяти и уходит прямо в канал.

## Безопасность: закрепление версии

Скрипт выполняется от root и получает секреты, поэтому:

- **В команде запуска указывай коммит (`<REF>` = полный SHA), а не `main`.** Иначе любое изменение ветки (или взлом аккаунта GitHub) сразу попадёт на все новые серверы.
- **`SCRIPTS_REF` в конфиге — тот же SHA.** По нему качаются `swapfile.sh`, `ipv6.sh`, `netplan-primary-ip.sh` и RemnaSetup (через `REMNASETUP_REF`).
- **Для полной гарантии добавь проверку sha256 файла** (команда выше). Хэш вшей в программу вместе с SHA коммита.
- Все скрипты шагов скачиваются **до первого изменения**: отключение IPv6 и смена основного IP не могут сломать загрузку следующих шагов. Каждый файл проверяется на shebang и `bash -n`.

## Проверка сервера (`--check`)

`--check` ничего не меняет. Он проверяет конфиг и сервер и печатает в stdout по строке на каждую проверку:

```
check.os=ok Ubuntu 24.04.5 LTS
check.systemd=ok systemd-run available
check.disk=ok 17840 MB free on /
check.existing_node=ok no node installed
check.port_3001=ok free
check.port_443=ok free
check.port_8443=ok free
check.port_80=ok free
check.dns=warn nl3.example.com -> 198.51.100.7, not this server: the HTTP-01 certificate will most likely fail
check.github=ok raw.githubusercontent.com reachable, <REF> found
existing_node=no
```

Статусы такие:
- `ok` — проверка пройдена;
- `warn` — можно продолжать, но стоит посмотреть;
- `fail` — запуск невозможен, код выхода `2`.

Те же проверки выполняются перед каждым обычным запуском. Тогда на экран попадают только `warn` и `fail` (в stderr), а любой `fail` останавливает запуск до изменений.

Проверки:
- `os`, `systemd`, `running` (уже идёт);
- `swap` (в контейнере — `fail`);
- `ipv6` (нет IPv4 default route или SSH по IPv6 — `fail`);
- `netplan` (нет netplan — `fail`; адрес ещё не назначен интерфейсу — `warn`: скрипт добавит его сам, но провайдер должен был выдать его этому серверу);
- `disk` (меньше 3 ГБ — `fail`);
- `existing_node`;
- `keep_secret` и `keep_dns` (при `KEEP_*`);
- `port_<N>`: занят чужим процессом — `fail`; процессы ноды, Caddy, Nginx допустимы, ведь переустановка их заменит;
- `dns`: A-запись домена не на этот сервер — `warn`;
- `github`: доступность нужного коммита.

С `--detach` отсутствие systemd считается `fail`.

## Отладка без программы

Проверить конфиг и сервер, ничего не меняя:

```bash
bash node-autosetup.sh --config node.env --check
```

Запуск на переднем плане (вывод в терминал и в лог). Не подходит, если SSH может оборваться:

```bash
bash node-autosetup.sh --config node.env
```

Скрипты шагов из локальной папки (клон репо) вместо GitHub:

```bash
bash node-autosetup.sh --config node.env --local /root/scripts --detach
```

В этом режиме RemnaSetup всё равно скачивает свой архив с GitHub по `SCRIPTS_REF`. Для полностью локального теста собери архив из клона и передай его через `REMNASETUP_ARCHIVE_URL`. Переменная работает и с `--detach`: это единственная переменная окружения, которую скрипт передаёт в юнит (`systemd-run --setenv`), и принимается только `https://` или `file:///`.

```bash
mkdir -p /tmp/src/scripts-test && cp -r /root/scripts/. /tmp/src/scripts-test/
tar -czf /tmp/repo.tar.gz -C /tmp/src scripts-test   # в архиве одна корневая папка
REMNASETUP_ARCHIVE_URL=file:///tmp/repo.tar.gz bash node-autosetup.sh --config node.env --local /root/scripts --detach
```

### Тест в Docker

На Debian 12 и Ubuntu 24.04 сценарий проверяется в контейнере с systemd. Запускать с флагами `--privileged --cgroupns=host --tmpfs /run --tmpfs /run/lock`. Для Docker внутри контейнера `/var/lib/docker` и `/var/lib/containerd` нужно вынести на volume. Без этого `docker pull` падает с `failed to convert whiteout file`: overlay поверх overlay.

Что в контейнере проверить нельзя:
- **шаг `swap`**: `swapfile.sh` отказывается работать в контейнере;
- **удачный `netplan`**: нужен настоящий второй публичный IPv4;
- **`net.core.default_qdisc`**: в сетевом namespace контейнера его нет.

Это проверяется только на VPS.

`--config FILE` не удаляет файл: это режим для ручных тестов. Удали файл сам.

## Подводные камни

- **`NETPLAN_DISABLE_CLOUD_INIT=yes` по умолчанию.** На части провайдеров cloud-init перегенерирует `50-cloud-init.yaml` при загрузке, и новый основной IP пропадёт. Обратная сторона: изменения сети со стороны провайдера (новый IP в панели хостера) cloud-init больше не применит, их нужно вносить в netplan вручную. Флаг влияет только на этот случай; в интерактивном режиме `netplan-primary-ip.sh` по-прежнему спрашивает.
- **Шаг `netplan` включает автооткат через 180 с.** Если проверки не прошли (новый IP не отвечает наружу), сеть вернётся, шаг завершится ошибкой, нода ставиться не будет.
- **`DISABLE_IPV6=yes` при подключении по IPv6.** `ipv6.sh` откажется (защита от потери доступа). Подключайся к серверу по IPv4.
- **Swap в контейнере (LXC/OpenVZ).** `swapfile.sh` откажется: swap там управляется хостом. Шаг упадёт; выключи `SWAP` для таких серверов.
- **Caddy и порт 80.** Caddy выпускает сертификат через 80/tcp. Если включён ufw, RemnaSetup откроет его сам. DNS сайта (`DOMAIN`) должен уже указывать на сервер, иначе сертификат не выпустится.
- **`shred` на SSD и журналируемых ФС не гарантирует затирание.** Поэтому конфиг кладётся в `/run` (tmpfs), а не на диск.
- **Повторный запуск безопасен.** Swap пересоздаётся, IPv6 и netplan идемпотентны (уже основной IP пропускается), нода по умолчанию переустанавливается с новыми значениями.
