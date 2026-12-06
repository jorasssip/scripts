#!/bin/bash
#
# RemnaSetup — main menu with a live server status.
# Fork of github.com/Capybara-z/RemnaSetup (MIT, (c) 2024 Capybara), github.com/jorasssip/scripts
#
#   bash /opt/remnasetup/remnasetup.sh                 # interactive menu
#   bash /opt/remnasetup/remnasetup.sh install-node    # non-interactive commands, see --help

SCRIPT_DIR="/opt/remnasetup"

# character-accurate padding of Cyrillic labels needs a UTF-8 locale
if locale -a 2>/dev/null | grep -qiE '^c\.utf-?8$'; then
    export LC_ALL=C.UTF-8
fi

. /opt/remnasetup/scripts/common/colors.sh
. /opt/remnasetup/scripts/common/functions.sh
. /opt/remnasetup/scripts/common/languages.sh

# ---------- style ----------

R=$'\033[0m' B=$'\033[1m'
RED=$'\033[1;31m' GRN=$'\033[1;32m' YLW=$'\033[1;33m' MAG=$'\033[1;35m' CYN=$'\033[1;36m' GRY=$'\033[0;90m'
LABEL_W=20

t() { if [[ "$LANGUAGE" == "en" ]]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

pad() { # text width -> text padded with spaces (counts characters, not bytes)
    local s="$1" w="$2" n
    n=$((w - ${#s}))
    ((n < 1)) && n=1
    printf '%s%*s' "$s" "$n" ""
}

# row COLOR LABEL TEXT   (gray = not installed / not configured)
row() {
    local mark="●"
    [[ "$1" == "$GRY" ]] && mark="○"
    printf '  %s%s%s %s%s%s\n' "$1" "$mark" "$R" "$(pad "$2" "$LABEL_W")" "$1" "$3$R"
}

section_title() {
    printf '\n  %s%s%s %s%s%s\n' "$MAG" "▸" "$R" "$B" "$1" "$R"
}

hr() { printf '  %s──────────────────────────────────────────────────────%s\n' "$GRY" "$R"; }

draw_box() { # title
    local title="$1" ver="v3.x" inner=54 n
    n=$((inner - 2 - ${#title} - ${#ver} - 2))
    ((n < 1)) && n=1
    printf '\n  %s╭──────────────────────────────────────────────────────╮%s\n' "$MAG" "$R"
    printf '  %s│%s  %s%s%s%*s%s%s%s  %s│%s\n' "$MAG" "$R" "$B" "$title" "$R" "$n" "" "$GRY" "$ver" "$R" "$MAG" "$R"
    printf '  %s╰──────────────────────────────────────────────────────╯%s\n' "$MAG" "$R"
}

# ---------- facts ----------

DOCKER_PS=""
refresh_docker() {
    DOCKER_PS=""
    if command -v docker >/dev/null 2>&1; then
        DOCKER_PS=$(docker ps -a --format '{{.Names}}|{{.State}}|{{.Status}}|{{.Image}}' 2>/dev/null)
    fi
}
c_field() { awk -F'|' -v n="$1" -v f="$2" '$1 == n { print $f; exit }' <<<"$DOCKER_PS"; }
c_exists() { [[ -n "$(c_field "$1" 1)" ]]; }

env_get() { # file key
    [ -f "$1" ] || return 0
    grep -E "^$2=" "$1" 2>/dev/null | head -1 | cut -d'=' -f2- | sed -e 's/^"//' -e 's/"$//'
}

has_panel() { c_exists remnawave || [ -f /opt/remnawave/docker-compose.yml ]; }
has_subpage() { c_exists remnawave-subscription-page || [ -f /opt/remnawave/subscription/docker-compose.yml ]; }
has_node() { c_exists remnanode || [ -f /opt/remnanode/docker-compose.yml ]; }

# container_row LABEL CONTAINER [extra text]
container_row() {
    local label="$1" name="$2" extra="${3:-}" state status health up text
    state=$(c_field "$name" 2)
    status=$(c_field "$name" 3)
    if [[ -z "$state" ]]; then
        row "$RED" "$label" "$(t "контейнер $name не найден" "container $name not found")"
        return
    fi
    up=$(sed -E 's/^Up ([^(]*).*/\1/; s/ +$//' <<<"$status")
    case "$status" in
        *"(healthy)"*) health=" · healthy" ;;
        *"(unhealthy)"*) health=" · unhealthy" ;;
        *"(health: starting)"*) health=" · starting" ;;
        *) health="" ;;
    esac
    if [[ "$state" == "running" ]]; then
        text="$(t "работает" "running") $up$health"
        [[ -n "$extra" ]] && text+=" ${GRY}· $extra"
        if [[ "$health" == " · unhealthy" ]]; then
            row "$YLW" "$label" "$text"
        else
            row "$GRN" "$label" "$text"
        fi
    else
        row "$RED" "$label" "$(t "остановлен" "stopped") ($state)"
    fi
}

image_tag() { local img; img=$(c_field "$1" 4); echo "${img##*/}"; }

ago() { # seconds -> short
    local s=$1
    if ((s < 3600)); then t "$((s / 60)) мин назад" "$((s / 60)) min ago"
    elif ((s < 86400)); then t "$((s / 3600)) ч назад" "$((s / 3600)) h ago"
    else t "$((s / 86400)) дн назад" "$((s / 86400)) d ago"; fi
}

svc_active() { systemctl is-active --quiet "$1" 2>/dev/null; }

# ---------- sections ----------

draw_host() {
    local os="" ip mem disk load
    # shellcheck disable=SC1091
    [ -r /etc/os-release ] && os=$(. /etc/os-release && echo "$PRETTY_NAME")
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }')
    mem=$(awk '/^MemTotal/ { t = $2 } /^MemAvailable/ { a = $2 } END { printf "%.1f/%.1f GB", (t - a) / 1048576, t / 1048576 }' /proc/meminfo)
    disk=$(df -h / 2>/dev/null | awk 'NR == 2 { print $3 "/" $2 }')
    load=$(cut -d' ' -f1-3 /proc/loadavg)
    printf '  %shost%s  %s · %s · %s\n' "$GRY" "$R" "$(hostname 2>/dev/null)" "$os" "${ip:-?}"
    printf '  %sres%s   RAM %s · %s %s · load %s\n' "$GRY" "$R" "$mem" "$(t "диск" "disk")" "$disk" "$load"
}

draw_backups_row() {
    local cron dest last age
    cron=$(crontab -l 2>/dev/null | grep -F "/opt/backups/auto_backup/backup.sh" | head -1)
    if [[ -n "$cron" ]]; then
        dest="local"
        grep -qE '^BOT_TOKEN=..' /opt/backups/auto_backup/backup.sh 2>/dev/null && dest="Telegram"
        grep -qE '^S3_ENDPOINT=..' /opt/backups/auto_backup/backup.sh 2>/dev/null && dest="S3"
        last=$(ls -t /opt/backups/remnawave-backup-*.7z 2>/dev/null | head -1)
        if [[ -n "$last" ]]; then
            age=$(( $(date +%s) - $(stat -c %Y "$last") ))
            row "$GRN" "$(t "Авто-бэкап" "Auto backup")" "$dest · $(awk '{ print $1, $2, $3, $4, $5 }' <<<"$cron") ${GRY}· $(t "последний" "last") $(ago "$age")"
        else
            row "$YLW" "$(t "Авто-бэкап" "Auto backup")" "$dest · $(t "копий ещё нет" "no backups yet")"
        fi
    else
        row "$YLW" "$(t "Авто-бэкап" "Auto backup")" "$(t "не настроен" "not configured")"
    fi
}

draw_panel_section() {
    local domain sub
    section_title "$(t "Панель Remnawave" "Remnawave panel")"
    domain=$(env_get /opt/remnawave/.env PANEL_DOMAIN)
    sub=$(env_get /opt/remnawave/.env SUB_PUBLIC_DOMAIN)
    container_row "$(t "Панель" "Panel")" remnawave "$(image_tag remnawave)"
    [[ -n "$domain" ]] && row "$GRN" "$(t "Домен" "Domain")" "https://$domain"
    container_row "$(t "База данных" "Database")" remnawave-db
    container_row "Valkey (cache)" remnawave-redis
    if c_exists caddy || [ -f /opt/remnawave/caddy/docker-compose.yml ]; then
        container_row "Caddy" caddy
    else
        row "$YLW" "Caddy" "$(t "не установлен — панель недоступна снаружи" "not installed — panel is not reachable")"
    fi
    if has_subpage; then
        container_row "$(t "Подписки" "Subscription page")" remnawave-subscription-page "${sub:+https://$sub}"
    else
        row "$GRY" "$(t "Подписки" "Subscription page")" "$(t "не установлена" "not installed")${sub:+ · SUB_PUBLIC_DOMAIN=$sub}"
    fi
    draw_backups_row
}

draw_subpage_section() { # subscription page on its own server
    section_title "$(t "Страница подписок" "Subscription page")"
    container_row "$(t "Подписки" "Subscription page")" remnawave-subscription-page
    local panel_url
    panel_url=$(env_get /opt/remnawave/subscription/.env REMNAWAVE_PANEL_URL)
    [[ -n "$panel_url" ]] && row "$GRN" "$(t "Панель" "Panel")" "$panel_url"
    if c_exists caddy; then container_row "Caddy" caddy; fi
}

# Self-steal web server of a node: nginx (selfsteal.conf) or Caddy (Caddyfile).
draw_selfsteal_rows() {
    local conf dom port cert code pp="" end days color
    if [ -f /etc/nginx/conf.d/selfsteal.conf ]; then
        conf=/etc/nginx/conf.d/selfsteal.conf
        dom=$(awk '$1 == "server_name" && $2 != "_;" { gsub(";", "", $2); print $2; exit }' "$conf" | head -1)
        # first server_name belongs to the :80 block, the TLS one is the same domain
        port=$(grep -oE 'listen 127\.0\.0\.1:[0-9]+' "$conf" | head -1 | cut -d: -f2)
        if svc_active nginx; then
            row "$GRN" "Self-steal" "nginx · $dom → 127.0.0.1:$port"
        else
            row "$RED" "Self-steal" "nginx $(t "не запущен" "is not running") · $dom"
        fi
        grep -q proxy_protocol "$conf" && pp="--haproxy-protocol"
        cert=$(awk '$1 == "ssl_certificate" { gsub(";", "", $2); print $2; exit }' "$conf")
        if [[ -n "$cert" && -f "$cert" ]]; then
            end=$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2)
            days=$(( ( $(date -d "$end" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
            if ((days > 14)); then color="$GRN"; elif ((days > 0)); then color="$YLW"; else color="$RED"; fi
            row "$color" "$(t "Сертификат" "Certificate")" "$(t "ещё $days дн" "$days days left") ${GRY}· $(openssl x509 -noout -ext subjectAltName -in "$cert" 2>/dev/null | grep -oE 'DNS:[^,]+' | sed 's/DNS://' | paste -sd' ' -)"
            draw_renewal_row "$(basename "$(dirname "$cert")")"
        else
            row "$RED" "$(t "Сертификат" "Certificate")" "$(t "файл не найден" "file not found"): ${cert:-?}"
        fi
    elif [ -f /etc/caddy/Caddyfile ] && grep -qE '^[^ ]+:[0-9]+ \{' /etc/caddy/Caddyfile; then
        dom=$(grep -oE '^[^ ]+:[0-9]+' /etc/caddy/Caddyfile | head -1)
        port=${dom##*:}
        dom=${dom%:*}
        if svc_active caddy; then
            row "$GRN" "Self-steal" "Caddy · $dom:$port"
        else
            row "$RED" "Self-steal" "Caddy $(t "не запущен" "is not running") · $dom"
        fi
        if ufw_is_active && ! ufw_port80_allowed; then
            row "$YLW" "$(t "Сертификат" "Certificate")" "$(t "80/tcp закрыт в ufw — Caddy не сможет выпустить/продлить" "80/tcp is closed in ufw — Caddy cannot issue/renew")"
        else
            row "$GRN" "$(t "Сертификат" "Certificate")" "$(t "выпускает и продлевает Caddy (HTTP-01, порт 80)" "issued and renewed by Caddy (HTTP-01, port 80)")"
        fi
    else
        row "$GRY" "Self-steal" "$(t "не настроен (Caddy или Nginx)" "not configured (Caddy or Nginx)")"
        return
    fi
    if [[ -n "$dom" && -n "$port" ]] && command -v curl >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        code=$(curl -sk $pp -o /dev/null -w '%{http_code}' --max-time 3 \
            --resolve "$dom:$port:127.0.0.1" "https://$dom:$port/" 2>/dev/null)
        if [[ "$code" =~ ^(200|301|302|304)$ ]]; then
            row "$GRN" "$(t "Сайт-заглушка" "Decoy site")" "$(t "отвечает" "responds") $code"
        else
            row "$RED" "$(t "Сайт-заглушка" "Decoy site")" "$(t "не отвечает" "no response") (${code:-000})"
        fi
    fi
}

# How the certbot lineage renews, and whether ufw would block it.
draw_renewal_row() {
    local conf="/etc/letsencrypt/renewal/$1.conf" auth
    [ -f "$conf" ] || return 0
    auth=$(awk -F' = ' '$1 == "authenticator" { print $2; exit }' "$conf")
    case "$auth" in
        dns-*)
            row "$GRN" "$(t "Продление" "Renewal")" "DNS-01 (${auth#dns-}) · certbot.timer ${GRY}· $(t "порт 80 не нужен" "no port 80 needed")"
            ;;
        standalone | nginx | webroot)
            if [ -x /etc/letsencrypt/renewal-hooks/pre/remnasetup-acme ]; then
                row "$GRN" "$(t "Продление" "Renewal")" "HTTP-01 · certbot.timer ${GRY}· $(t "хук открывает 80/tcp в ufw на время проверки" "hook opens 80/tcp in ufw for the check")"
            elif ufw_is_active && ! ufw_port80_allowed; then
                row "$YLW" "$(t "Продление" "Renewal")" "HTTP-01 · $(t "80/tcp закрыт в ufw — продление упадёт, переустановите Nginx self-steal" "80/tcp closed in ufw — renewal will fail, reinstall Nginx self-steal")"
            else
                row "$GRN" "$(t "Продление" "Renewal")" "HTTP-01 · certbot.timer"
            fi
            ;;
        *) row "$GRY" "$(t "Продление" "Renewal")" "${auth:-?}" ;;
    esac
}

draw_warp_row() {
    local hs age
    if [ ! -f /etc/wireguard/warp.conf ]; then
        row "$GRY" "WARP native" "$(t "не установлен" "not installed")"
        return
    fi
    if svc_active wg-quick@warp || ip link show warp >/dev/null 2>&1; then
        hs=$(wg show warp latest-handshakes 2>/dev/null | awk '{ print $2; exit }')
        if [[ -n "$hs" && "$hs" -gt 0 ]]; then
            age=$(( $(date +%s) - hs ))
            if ((age < 300)); then
                row "$GRN" "WARP native" "$(t "подключён" "connected") · handshake $(ago "$age")$([ -f /etc/cron.d/warp-native ] && echo " ${GRY}· watchdog")"
            else
                row "$YLW" "WARP native" "handshake $(ago "$age")"
            fi
        else
            row "$YLW" "WARP native" "$(t "интерфейс поднят, handshake нет" "interface up, no handshake")"
        fi
    else
        row "$RED" "WARP native" "$(t "установлен, но не запущен" "installed but not running")"
    fi
}

draw_node_section() {
    local port
    section_title "$(t "Нода Remnanode" "Remnanode")"
    port=$(grep -oE 'NODE_PORT=[0-9]+' /opt/remnanode/docker-compose.yml 2>/dev/null | head -1 | cut -d= -f2)
    container_row "$(t "Нода" "Node")" remnanode "${port:+$(t "порт" "port") $port · }$(image_tag remnanode)"
    draw_selfsteal_rows
    draw_warp_row
    if [ -f /etc/logrotate.d/remnanode ]; then
        row "$GRN" "$(t "Логи" "Logs")" "/var/log/remnanode · logrotate"
    else
        row "$YLW" "$(t "Логи" "Logs")" "$(t "logrotate не настроен" "logrotate not configured")"
    fi
}

draw_system_section() {
    local cc v6 hp opts n
    section_title "$(t "Система" "System")"
    cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null)
    if [[ "$cc" == "bbr" ]]; then row "$GRN" "BBR" "$(t "включён" "enabled") (fq + bbr)"
    else row "$GRY" "BBR" "$(t "выключен" "disabled") (${cc:-?})"; fi

    if [ ! -d /proc/sys/net/ipv6 ] || [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" == 1 ]]; then
        v6="$(t "выключен" "disabled")"; row "$GRN" "IPv6" "$v6"
    else
        row "$YLW" "IPv6" "$(t "включён" "enabled")"
    fi

    opts=$(awk '$2 == "/proc" && $3 == "proc" { o = $4 } END { print o }' /proc/mounts)
    case ",$opts," in
        *,hidepid=2,* | *,hidepid=invisible,*) row "$GRN" "hidepid" "$(t "чужие процессы скрыты" "other users' processes hidden")" ;;
        *) row "$YLW" "hidepid" "$(t "выключен" "disabled")${HIDEPID_ERR:+ · $HIDEPID_ERR}" ;;
    esac

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
        n=$(ufw status 2>/dev/null | grep -c ALLOW)
        row "$GRN" "ufw" "active · $(t "правил" "rules"): $n"
    else
        row "$YLW" "ufw" "$(t "не включён" "not active")"
    fi
    if command -v fail2ban-client >/dev/null 2>&1 && fail2ban-client ping >/dev/null 2>&1; then
        row "$GRN" "fail2ban" "$(t "работает" "running")"
    else
        row "$YLW" "fail2ban" "$(t "не запущен" "not running")"
    fi
    if command -v docker >/dev/null 2>&1; then
        n=$(awk -F'|' '$2 == "running"' <<<"$DOCKER_PS" | grep -c .)
        row "$GRN" "Docker" "$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?') · $(t "контейнеров запущено" "containers running"): $n"
    else
        row "$GRY" "Docker" "$(t "не установлен" "not installed")"
    fi
}

draw_status() { # all | panel | node | backup
    local what="${1:-all}" any=0
    if [[ "$what" == all || "$what" == panel || "$what" == backup ]]; then
        if has_panel; then
            if [[ "$what" == backup ]]; then section_title "$(t "Бэкапы" "Backups")"; draw_backups_row
            else draw_panel_section; fi
            any=1
        elif has_subpage && [[ "$what" != backup ]]; then
            draw_subpage_section; any=1
        fi
    fi
    if [[ "$what" == all || "$what" == node ]] && has_node; then
        draw_node_section; any=1
    fi
    if ((any == 0)) && [[ "$what" == all ]]; then
        printf '\n  %s%s%s\n' "$GRY" "$(t "Панель, страница подписок и нода на этом сервере не найдены — начните с пункта 1 или 2." \
            "No panel, subscription page or node on this server yet — start with item 1 or 2.")" "$R"
    elif ((any == 0)) && [[ "$what" == panel ]]; then
        printf '\n  %s%s%s\n' "$GRY" "$(t "Панель на этом сервере не установлена." "The panel is not installed on this server.")" "$R"
    elif ((any == 0)) && [[ "$what" == node ]]; then
        printf '\n  %s%s%s\n' "$GRY" "$(t "Нода на этом сервере не установлена." "No node on this server.")" "$R"
    elif ((any == 0)) && [[ "$what" == backup ]]; then
        printf '\n  %s%s%s\n' "$GRY" "$(t "Бэкапы делаются на сервере с панелью — здесь её нет." "Backups run on the panel server — there is no panel here.")" "$R"
    fi
    if [[ "$what" == all || "$what" == node ]]; then
        draw_system_section
    fi
}

# ---------- menus ----------

# item KEY TITLE DESCRIPTION
item() { printf '  %s%s%s  %s %s%s%s\n' "$CYN$B" "$1" "$R" "$(pad "$2" 24)" "$GRY" "$3" "$R"; }

footer() {
    echo
    printf '  %sRemnaSetup by capybara (MIT) · %s github.com/jorasssip/scripts%s\n' "$GRY" "$(t "форк" "fork")" "$R"
}

ask_choice() {
    local c
    echo
    read -r -p "$(printf '  %s%s%s: ' "$B" "$(t "Выбор" "Choice")" "$R")" c || exit 0
    REPLY="${c,,}"
}

screen() { # title status-filter
    clear
    draw_box "$1"
    draw_host
    draw_status "$2"
    echo
    hr
}

# Returns the script's exit code: the non-interactive commands pass it on to the caller.
run_script() {
    local script="$1" title="$2" rc
    clear 2>/dev/null
    printf '\n%s━━━ %s ━━━%s\n\n' "$MAG" "$title" "$R"
    if [ -f "$script" ]; then
        bash "$script"
        rc=$?
        if [ $rc -ne 0 ]; then
            echo
            warn "$(get_string "script_error") (exit $rc)"
            is_non_interactive || read -n 1 -s -r -p "$(get_string "press_any_key")"
        fi
        return $rc
    else
        error "$(get_string "script_not_found"): $script"
        is_non_interactive || read -n 1 -s -r -p "$(get_string "press_any_key")"
        return 1
    fi
}

invalid() { printf '  %s✘ %s%s\n' "$RED" "$(t "Не понял выбор" "Invalid choice")" "$R"; sleep 1.2; }

menu_panel() {
    local d="$SCRIPT_DIR/scripts/remnawave"
    while true; do
        refresh_docker
        screen "$(t "RemnaSetup · Панель Remnawave" "RemnaSetup · Remnawave panel")" panel
        item 1 "$(t "Полная установка" "Full install")" "$(t "панель + Caddy" "panel + Caddy")"
        item 2 "$(t "Только панель" "Panel only")" "$(t "без reverse proxy" "without reverse proxy")"
        item 3 "$(t "Страница подписок" "Subscription page")" "$(t "рядом с панелью или отдельно" "with the panel or standalone")"
        item 4 "Caddy" "$(t "reverse proxy для панели/подписок" "reverse proxy for panel/subscriptions")"
        echo
        item 5 "$(t "Обновить всё" "Update all")" "$(t "панель + страница подписок" "panel + subscription page")"
        item 6 "$(t "Обновить панель" "Update panel")" ""
        item 7 "$(t "Обновить подписки" "Update subscription page")" ""
        echo
        printf '  %s0%s  %s\n' "$CYN$B" "$R" "$(t "Назад" "Back")"
        ask_choice
        case "$REPLY" in
            1) run_script "$d/install-full.sh" "$(t "Полная установка панели" "Full panel install")" ;;
            2) run_script "$d/install-panel.sh" "$(t "Установка панели" "Panel install")" ;;
            3) run_script "$d/install-subscription.sh" "$(t "Страница подписок" "Subscription page")" ;;
            4) run_script "$d/install-caddy.sh" "Caddy" ;;
            5) run_script "$d/update-full.sh" "$(t "Обновление" "Update")" ;;
            6) run_script "$d/update-panel.sh" "$(t "Обновление панели" "Panel update")" ;;
            7) run_script "$d/update-subscription.sh" "$(t "Обновление подписок" "Subscription page update")" ;;
            0 | b | q) return ;;
            "") ;;
            *) invalid ;;
        esac
    done
}

menu_node() {
    local d="$SCRIPT_DIR/scripts/remnanode"
    while true; do
        refresh_docker
        screen "$(t "RemnaSetup · Нода Remnanode" "RemnaSetup · Remnanode")" node
        item 1 "$(t "Полная установка" "Full install")" "$(t "нода + Caddy/Nginx + BBR + WARP" "node + Caddy/Nginx + BBR + WARP")"
        item 2 "$(t "Только нода" "Node only")" "Remnanode (docker)"
        item 3 "Caddy self-steal" "$(t "сайт-заглушка, сертификат автоматически" "decoy site, automatic certificate")"
        item 4 "Nginx self-steal" "$(t "wildcard на введённый домен, proxy protocol" "wildcard for the entered domain, proxy protocol")"
        item 5 "WARP native" "$(t "исходящий трафик через Cloudflare WARP" "outgoing traffic via Cloudflare WARP")"
        item 6 "BBR" "$(t "TCP congestion control" "TCP congestion control")"
        item 7 "IPv6" "$(t "включить / выключить" "enable / disable")"
        echo
        item 8 "$(t "Обновить ноду" "Update node")" "docker compose pull + up"
        echo
        printf '  %s0%s  %s\n' "$CYN$B" "$R" "$(t "Назад" "Back")"
        ask_choice
        case "$REPLY" in
            1) run_script "$d/install-full.sh" "$(t "Полная установка ноды" "Full node install")" ;;
            2) run_script "$d/install-node.sh" "Remnanode" ;;
            3) run_script "$d/install-caddy.sh" "Caddy self-steal" ;;
            4) run_script "$d/install-nginx.sh" "Nginx self-steal" ;;
            5) run_script "$d/install-warp.sh" "WARP native" ;;
            6) run_script "$d/install-bbr.sh" "BBR" ;;
            7) run_script "$d/install-ipv6.sh" "IPv6" ;;
            8) run_script "$d/update.sh" "$(t "Обновление ноды" "Node update")" ;;
            0 | b | q) return ;;
            "") ;;
            *) invalid ;;
        esac
    done
}

menu_backup() {
    local d="$SCRIPT_DIR/scripts/backups"
    while true; do
        refresh_docker
        screen "$(t "RemnaSetup · Бэкапы" "RemnaSetup · Backups")" backup
        item 1 "$(t "Создать бэкап" "Create backup")" "$(t "дамп БД + .env, архив 7z с паролем" "DB dump + .env, password-protected 7z")"
        item 2 "$(t "Восстановить" "Restore")" "$(t "из локального архива или Telegram" "from a local archive or Telegram")"
        item 3 "$(t "Авто-бэкап" "Auto backup")" "$(t "по расписанию: локально, Telegram, S3" "scheduled: local, Telegram, S3")"
        echo
        printf '  %s0%s  %s\n' "$CYN$B" "$R" "$(t "Назад" "Back")"
        ask_choice
        case "$REPLY" in
            1) run_script "$d/backup.sh" "$(t "Бэкап" "Backup")" ;;
            2) run_script "$d/restore.sh" "$(t "Восстановление" "Restore")" ;;
            3) run_script "$d/auto_backup.sh" "$(t "Авто-бэкап" "Auto backup")" ;;
            0 | b | q) return ;;
            "") ;;
            *) invalid ;;
        esac
    done
}

main_menu() {
    while true; do
        refresh_docker
        screen "$(t "RemnaSetup · статус сервера" "RemnaSetup · server status")" all
        item 1 "$(t "Панель Remnawave" "Remnawave panel")" "$(t "установка и обновление, подписки, Caddy" "install & update, subscriptions, Caddy")"
        item 2 "$(t "Нода Remnanode" "Remnanode")" "$(t "нода, self-steal, WARP, BBR, IPv6" "node, self-steal, WARP, BBR, IPv6")"
        item 3 "$(t "Бэкапы" "Backups")" "$(t "бэкап, восстановление, авто-бэкап" "backup, restore, auto backup")"
        echo
        printf '  %sr%s  %s     %sl%s  %s     %s0%s  %s\n' \
            "$CYN$B" "$R" "$(t "Обновить статус" "Refresh")" "$CYN$B" "$R" "Language / Язык" "$CYN$B" "$R" "$(t "Выход" "Exit")"
        footer
        ask_choice
        case "$REPLY" in
            1) menu_panel ;;
            2) menu_node ;;
            3) menu_backup ;;
            r | "") ;;
            l)
                rm -f "$LANGUAGE_FILE"
                LANGUAGE=""
                select_language
                ;;
            0 | q | exit)
                echo
                info "$(get_string "exiting")"
                exit 0
                ;;
            *) invalid ;;
        esac
    done
}

# ---------- non-interactive commands ----------

handle_command() {
    local cmd="$1"
    case "$cmd" in
        install-node) run_script "${SCRIPT_DIR}/scripts/remnanode/install-full.sh" "Remnanode" ;;
        install-node-only) run_script "${SCRIPT_DIR}/scripts/remnanode/install-node.sh" "Remnanode" ;;
        install-caddy-node) run_script "${SCRIPT_DIR}/scripts/remnanode/install-caddy.sh" "Caddy self-steal" ;;
        install-nginx-node) run_script "${SCRIPT_DIR}/scripts/remnanode/install-nginx.sh" "Nginx self-steal" ;;
        install-bbr) run_script "${SCRIPT_DIR}/scripts/remnanode/install-bbr.sh" "BBR" ;;
        install-warp) run_script "${SCRIPT_DIR}/scripts/remnanode/install-warp.sh" "WARP native" ;;
        update-node) run_script "${SCRIPT_DIR}/scripts/remnanode/update.sh" "Remnanode update" ;;
        status)
            refresh_docker
            draw_box "$(t "RemnaSetup · статус сервера" "RemnaSetup · server status")"
            draw_host
            draw_status all
            echo
            ;;
        -h | --help | *)
            [[ "$cmd" == -h || "$cmd" == --help ]] || error "$(get_string "invalid_choice"): $cmd"
            echo ""
            echo "Available commands:"
            echo "  status               - Show the server status and exit"
            echo "  install-node         - Full node installation"
            echo "  install-node-only    - Install Remnanode only"
            echo "  install-caddy-node   - Install Caddy only"
            echo "  install-nginx-node   - Install Nginx only"
            echo "  install-bbr          - Install BBR only"
            echo "  install-warp         - Install WARP only"
            echo "  update-node          - Update Remnanode"
            [[ "$cmd" == -h || "$cmd" == --help ]] && exit 0
            exit 1
            ;;
    esac
    # exit code of the command (run_script returns the script's one)
    exit $?
}

# hidepid=2 on every start (idempotent, silent when already active): root processes'
# command lines — e.g. the 7z backup password — are hidden from other users.
HIDEPID_ERR=""
ensure_hidepid() {
    local hp="$SCRIPT_DIR/scripts/common/hidepid.sh" out
    [ -f "$hp" ] || return 0
    [[ ${EUID:-$(id -u)} -eq 0 ]] || return 0
    if ! out=$(bash "$hp" on --quiet 2>&1); then
        HIDEPID_ERR=$(tail -1 <<<"$out" | sed 's/\x1B\[[0-9;]*m//g; s/^\[x\] //')
    elif [[ -n "$out" ]]; then
        printf '%s\n' "$out"
        sleep 1
    fi
}

main() {
    ensure_hidepid
    if [[ -n "$1" ]]; then
        LANGUAGE="${LANGUAGE:-ru}"
        export LANGUAGE
        if [[ -z "$NON_INTERACTIVE" ]]; then
            NON_INTERACTIVE=true
        fi
        export NON_INTERACTIVE
        select_language
        handle_command "$1"
    fi

    select_language
    main_menu
}

main "$@"
