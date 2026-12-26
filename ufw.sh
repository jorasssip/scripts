#!/usr/bin/env bash
#
# ufw.sh — basic firewall with ufw (Debian/Ubuntu, IPv4 only).
#
# Author:  jorasssip — https://github.com/jorasssip/scripts
# License: MIT (see LICENSE).
#
# Rules: deny all incoming, allow all outgoing, allow SSH and 443/tcp from anywhere,
# profile node: allow the node port (default 3001/tcp) only from the panel IP(s);
# profile web (subscription page, site): nothing else. 80/tcp — see --http, 443/udp — --udp443.
#
# Usage:
#   bash ufw.sh                                        # interactive (asks for panel IP)
#   bash ufw.sh --panel-ip 203.0.113.10 --yes          # non-interactive, node
#   bash ufw.sh --profile web --yes                    # subscription page / site
#   bash ufw.sh --status | --disable | --help

set -Eeuo pipefail

# `su` without `-` on Debian does not add sbin dirs to PATH (ufw lives in /usr/sbin)
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

DEF_NODE_PORT=3001
HTTPS_PORT=443
UFW_DEFAULTS="/etc/default/ufw"
APT_OPTS=(-y -qq -o DPkg::Lock::Timeout=180)

# ---------- output helpers ----------

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ok]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: ufw.sh [options]

Profile node (default): without --panel-ip the script asks for the panel IP interactively.

Settings:
  --profile P         node (default) or web — subscription page / site: no panel rule
  --panel-ip LIST     Panel IPv4 address(es) or CIDR(s), comma separated (profile node).
                      Only these may connect to the node port.
  --node-port N       Node port opened for the panel          (default: the port of the
                      installed node, otherwise ${DEF_NODE_PORT})
  --ssh-port LIST     SSH port(s), comma separated            (default: auto-detect)
  --http / --no-http  Keep 80/tcp open / closed. Default: auto —
                        Caddy (Caddyfile site or caddy container): open, Caddy renews by itself;
                        certbot with HTTP-01 (standalone, nginx, webroot): closed, a certbot
                        renewal hook opens it only while a certificate renews;
                        otherwise closed (DNS-01 needs no port 80)
  --udp443 / --no-udp443
                      Open / close 443/udp (Hysteria2, QUIC). Default: auto — open when the
                      current rules allow it or the node (rw-core, xray, hysteria) listens there
  -y, --yes           Do not ask for confirmation

Actions:
  --status            Show ufw status
  --disable           Disable ufw (rules are kept)
  -h, --help          Show this help

Applied rules (all existing ufw rules are reset first, ufw backs them up):
  default deny incoming, default allow outgoing
  allow <ssh ports>/tcp            from anywhere
  allow ${HTTPS_PORT}/tcp                  from anywhere
  allow 80/tcp                     from anywhere (only with --http / auto)
  allow 443/udp                    from anywhere (only with --udp443 / auto)
  allow <node port>/tcp            from panel IP(s) only (profile node)
IPv6 is disabled in ufw (IPV6=no): only IPv4 rules are created.

Examples:
  ufw.sh --panel-ip 203.0.113.10
  ufw.sh --panel-ip 203.0.113.10,198.51.100.0/24 --node-port 3001 --yes
  ufw.sh --profile web --ssh-port 22 --yes
EOF
}

# ---------- validation ----------

# Strict IPv4 or IPv4/CIDR check. Rejects leading zeros, octets > 255,
# "everything" (/0, 0.0.0.0) and loopback — they make no sense as a panel address.
valid_ipv4() {
    local ip="$1" addr prefix="" o
    if [[ $ip == */* ]]; then
        addr="${ip%/*}"
        prefix="${ip#*/}"
        [[ $prefix =~ ^(0|[1-9][0-9]?)$ ]] && ((prefix >= 1 && prefix <= 32)) || return 1
    else
        addr="$ip"
    fi
    [[ $addr =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do
        [[ $o =~ ^(0|[1-9][0-9]*)$ ]] && ((o <= 255)) || return 1
    done
    [[ $addr == "0.0.0.0" || $addr == "255.255.255.255" || $addr == 127.* ]] && return 1
    return 0
}

# Validate and normalize a comma/space separated IPv4 list. Prints space separated list.
normalize_panel_ips() {
    local raw="$1" item out=() seen=" "
    for item in ${raw//,/ }; do
        if ! valid_ipv4 "$item"; then
            if [[ $item == *:* ]]; then
                warn "'$item' is IPv6 — only IPv4 is supported (IPv6 is disabled in ufw)."
            else
                warn "Invalid IPv4 address/CIDR: '$item'."
            fi
            return 1
        fi
        [[ $seen == *" $item "* ]] && continue
        seen+="$item "
        out+=("$item")
    done
    ((${#out[@]} > 0)) || { warn "Panel IP is empty."; return 1; }
    echo "${out[*]}"
}

valid_port() {
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$1 <= 65535))
}

validate_port_list() {
    local p
    [[ $1 =~ ^[0-9]+(,[0-9]+)*$ ]] || die "Invalid port list: '$1' (example: 22,2222)."
    for p in ${1//,/ }; do
        valid_port "$p" || die "Invalid port: '$p'."
    done
}

# ---------- system checks ----------

require_debian() {
    if [[ ! -f /etc/debian_version ]] || ! command -v apt-get >/dev/null 2>&1; then
        die "Only Debian/Ubuntu (apt) are supported."
    fi
}

has_systemd() {
    [[ -d /run/systemd/system ]]
}

os_name() {
    local name=""
    # shellcheck disable=SC1091
    [[ -r /etc/os-release ]] && name=$(. /etc/os-release && echo "${PRETTY_NAME:-}")
    echo "${name:-Debian-based}"
}

pkg_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q '^install ok installed$'
}

# DPkg::Lock::Timeout does not cover the package list lock of `apt-get update`: retry (up to 3 min).
apt_update() {
    local out i
    for ((i = 0; i < 36; i++)); do
        out=$(LC_ALL=C apt-get "${APT_OPTS[@]}" update 2>&1) && return 0
        [[ $out == *"Could not get lock"* || $out == *"Unable to lock"* ]] || break
        sleep 5
    done
    printf '%s\n' "$out" >&2
    return 1
}

# Install ufw (and sudo, if missing). Runs apt-get update only when something is missing.
install_packages() {
    local pkgs=() p
    for p in ufw sudo; do
        pkg_installed "$p" || pkgs+=("$p")
    done
    if ((${#pkgs[@]} == 0)); then
        ok "ufw and sudo are already installed"
        return 0
    fi
    info "Installing: ${pkgs[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt_update || die "apt-get update failed."
    apt-get "${APT_OPTS[@]}" install --no-install-recommends "${pkgs[@]}" >/dev/null ||
        die "Failed to install: ${pkgs[*]}"
    command -v ufw >/dev/null 2>&1 || die "ufw is not available after installation."
    ok "Installed: ${pkgs[*]}"
}

# SSH ports sshd listens on: ssh.socket (socket activation, Ubuntu 22.10+) or sshd config.
detect_ssh_ports() {
    local ports=""
    if has_systemd && systemctl is-active --quiet ssh.socket 2>/dev/null; then
        ports=$(systemctl show ssh.socket -p Listen --value 2>/dev/null |
            grep -oE ':[0-9]+ ' | tr -d ': ' | sort -un | paste -sd, -)
    fi
    if [[ -z $ports ]] && command -v sshd >/dev/null 2>&1; then
        ports=$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }' | sort -un | paste -sd, -)
    fi
    echo "${ports:-22}"
}

# Local ports of currently established SSH sessions (so we never lock ourselves out).
# Uses $SSH_CONNECTION (lost under sudo) and established sockets owned by sshd.
active_ssh_ports() {
    local ports=() conn
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        read -r _ _ _ conn <<<"$SSH_CONNECTION"
        [[ -n $conn ]] && ports+=("$conn")
    fi
    if command -v ss >/dev/null 2>&1; then
        while read -r conn; do
            [[ -n $conn ]] && ports+=("$conn")
        done < <(ss -Htnp state established 2>/dev/null |
            awk '/"sshd/ { n = split($3, a, ":"); print a[n] }')
    fi
    ((${#ports[@]})) && printf '%s\n' "${ports[@]}" | sort -un | paste -sd, -
    return 0
}

# Build the final SSH port list and make sure the current session's port is in it.
resolve_ssh_ports() {
    local active p list
    [[ -z $SSH_PORTS ]] && SSH_PORTS=$(detect_ssh_ports)
    validate_port_list "$SSH_PORTS"
    active=$(active_ssh_ports)
    list=",${SSH_PORTS},"
    for p in ${active//,/ }; do
        valid_port "$p" || continue
        if [[ $list != *",$p,"* ]]; then
            warn "Active SSH session on port $p is not in the SSH port list — adding it to avoid a lockout."
            SSH_PORTS+=",$p"
            list+="$p,"
        fi
    done
    SSH_PORTS=$(tr ',' '\n' <<<"$SSH_PORTS" | sort -un | paste -sd, -)
}

check_firewalld() {
    has_systemd || return 0
    systemctl is-active --quiet firewalld 2>/dev/null || return 0
    warn "firewalld is active and conflicts with ufw."
    if ((ASSUME_YES == 0)) && ! ask_yn "Stop and disable firewalld?" "Y"; then
        die "Aborted: ufw cannot work together with firewalld."
    fi
    systemctl disable --now firewalld >/dev/null 2>&1 || die "Failed to stop firewalld."
    ok "firewalld stopped and disabled"
}

# Docker publishes ports through its own iptables chains — ufw does NOT filter them.
check_docker() {
    local published line
    command -v docker >/dev/null 2>&1 || return 0
    published=$(docker ps --format '{{.Names}}  {{.Ports}}' 2>/dev/null |
        grep -E '(0\.0\.0\.0|\[::\]|:::):[0-9]+->' || true)
    [[ -n $published ]] || return 0
    echo
    warn "Docker containers with published ports detected:"
    while IFS= read -r line; do printf '      %s\n' "$line" >&2; done <<<"$published"
    warn "Docker bypasses ufw: these ports are reachable from ANY IP regardless of the rules above."
    warn "Use network_mode: host, or bind ports to 127.0.0.1 (e.g. \"127.0.0.1:8080:8080\")."
}

check_ipv6() {
    command -v ip >/dev/null 2>&1 || return 0
    if [[ -n $(ip -6 addr show scope global 2>/dev/null) ]]; then
        echo
        warn "This server has a global IPv6 address, but ufw is IPv4-only now — IPv6 traffic is NOT filtered."
        warn "Disable IPv6: bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/ipv6.sh) off"
    fi
}

# ---------- interactive helpers ----------

HAVE_TTY=0
if { : </dev/tty; } 2>/dev/null; then HAVE_TTY=1; fi

ask() {
    local prompt="$1" def="${2:-}" var
    if [[ -n $def ]]; then
        read -rp "$prompt [$def]: " var </dev/tty || var=""
    else
        read -rp "$prompt: " var </dev/tty || var=""
    fi
    echo "${var:-$def}"
}

ask_yn() {
    local prompt="$1" def="$2" var
    if ((HAVE_TTY == 0)); then
        [[ $def =~ ^[Yy] ]]
        return
    fi
    read -rp "$prompt [$def]: " var </dev/tty || var=""
    var="${var:-$def}"
    [[ $var =~ ^[YyДд] ]]
}

ask_panel_ips() {
    local raw normalized
    while true; do
        raw=$(ask "Panel IPv4 address (several: comma separated)")
        if normalized=$(normalize_panel_ips "$raw"); then
            PANEL_IPS="$normalized"
            return 0
        fi
    done
}

# ---------- actions ----------

require_ufw() {
    command -v ufw >/dev/null 2>&1 || die "ufw is not installed. Run the script without --status/--disable first."
}

show_status() {
    require_ufw
    ufw status verbose
}

do_disable() {
    require_ufw
    ufw disable
    ok "ufw disabled. Rules are kept: re-enable with 'ufw enable'."
}

# Turn off IPv6 handling in ufw so only iptables (IPv4) rules are managed.
set_ipv4_only() {
    if [[ -f $UFW_DEFAULTS ]] && grep -q '^IPV6=' "$UFW_DEFAULTS"; then
        sed -i 's/^IPV6=.*/IPV6=no/' "$UFW_DEFAULTS"
    else
        echo "IPV6=no" >>"$UFW_DEFAULTS"
    fi
}

ACME_HOOK="/usr/local/sbin/remnasetup-acme-hook"

# Caddy issues and renews certificates by itself via HTTP-01 at any time: a Caddyfile site
# on the host or a running caddy container (subscription page, panel).
caddy_present() {
    # a Caddyfile left after switching to Nginx (caddy.service disabled) does not count
    if [[ -f /etc/caddy/Caddyfile ]] && grep -qE '^[^ #]+:[0-9]+ \{' /etc/caddy/Caddyfile &&
        { ! has_systemd || systemctl is-active --quiet caddy || systemctl is-enabled --quiet caddy 2>/dev/null; }; then
        return 0
    fi
    command -v docker >/dev/null 2>&1 &&
        docker ps --format '{{.Image}}' 2>/dev/null | grep -Eq '(^|/)caddy(:|$)'
}

# certbot renews at least one certificate via HTTP-01 (standalone, nginx or webroot)
certbot_http01() {
    grep -Eqs '^authenticator = (standalone|nginx|webroot)$' /etc/letsencrypt/renewal/*.conf
}

# NODE_PORT of the installed node (RemnaSetup writes it to docker-compose.yml or .env)
installed_node_port() {
    local p
    p=$(cat /opt/remnanode/.env /opt/remnanode/docker-compose.yml 2>/dev/null |
        grep -oE '^[^#]*\b(NODE_PORT|APP_PORT)["'"'"']?[[:space:]]*[=:][[:space:]]*["'"'"']?[0-9]+' | grep -oE '[0-9]+$' | head -n1) || true
    ! valid_port "$p" || echo "$p"
}

# Hysteria2 works over 443/udp: the reset must not cut it off.
resolve_udp443() {
    local rules listeners
    UDP443_OPEN=0
    case "$UDP443_MODE" in
        yes) UDP443_OPEN=1 ;;
        auto)
            # `show added` also lists the rules of a disabled ufw
            rules=$(ufw show added 2>/dev/null || true)
            listeners=$(ss -Hulnp 'sport = :443' 2>/dev/null || true)
            if grep -Eq '^ufw allow (in )?443(/udp)?( |$)' <<<"$rules" ||
                grep -Eq '"(rw-core|xray|hysteria)' <<<"$listeners"; then
                UDP443_OPEN=1
            fi
            ;;
    esac
}

# Decide whether 80/tcp stays open. Caddy needs it permanently; certbot with HTTP-01 gets it
# only while renewing through remnasetup-acme-hook (installed by apply_rules); DNS-01 never.
resolve_http() {
    HTTP_REASON=""
    HTTP_HOOK=0
    case "$HTTP_MODE" in
        yes) HTTP_OPEN=1; HTTP_REASON="--http" ;;
        no)
            HTTP_OPEN=0
            ! certbot_http01 || HTTP_HOOK=1
            ! caddy_present || warn "Caddy renews certificates through port 80: with --no-http they will expire."
            ;;
        auto)
            HTTP_OPEN=0
            if caddy_present; then
                HTTP_OPEN=1; HTTP_REASON="Caddy renews certificates by itself"
            elif certbot_http01; then
                HTTP_HOOK=1
            elif ufw status 2>/dev/null | grep -q '# HTTP (ACME / Caddy)'; then
                HTTP_OPEN=1; HTTP_REASON="kept from the current rules"
            fi
            ;;
    esac
}

# Identical copy of remnasetup/scripts/common/acme-hook.sh (this file must stay
# self-contained: it runs as `bash <(curl …)`). Change both.
write_acme_hook() {
    install -d -m 755 /usr/local/sbin /etc/letsencrypt/renewal-hooks/pre /etc/letsencrypt/renewal-hooks/post || return 1
    cat >"$ACME_HOOK.tmp" <<'ACME_HOOK_EOF' || return 1
#!/bin/bash
#
# remnasetup-acme-hook pre|post|check — let Let's Encrypt reach port 80 for HTTP-01 certificates
# on a server protected by ufw, while 80/tcp stays closed the rest of the time.
#
# Installed to /usr/local/sbin/remnasetup-acme-hook and linked into
# /etc/letsencrypt/renewal-hooks/{pre,post}/, so certbot.timer runs it around every renewal
# (also for certificates issued by older RemnaSetup versions or by hand). Installed by
# RemnaSetup (Nginx self-steal) and by ufw.sh (auto mode, certbot with HTTP-01).
# RemnaSetup calls it around the first `certbot certonly --standalone` as well.
# ufw.sh carries an identical copy (write_acme_hook) — change both.
#
#   pre:  if a certificate renews via HTTP-01 (authenticator standalone, nginx or webroot) —
#         open 80/tcp in ufw when it is closed; for standalone only (and no nginx/webroot
#         certificate on the server) also stop nginx, because standalone binds port 80 itself
#   post: undo exactly what pre did: start nginx again, delete the temporary ufw rule.
#         A rule that existed before is never removed.
#   check: make sure the HTTP-01 certificates renew behind the current firewall. A standalone
#         certificate is switched to webroot when the running nginx already answers the
#         challenge (then nginx is not stopped any more); the old root cron job that stopped
#         nginx is removed; every certificate gets a trial renewal (certbot --dry-run). A failed
#         switch is rolled back. Exit code 1: some certificate would not renew.
#
# Set REMNASETUP_ACME_FORCE=1 to act as for standalone even when no renewal config exists
# yet (first issuance).

set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

STATE_DIR="/var/lib/remnasetup"
UFW_STATE="$STATE_DIR/acme-ufw-opened"
NGINX_STATE="$STATE_DIR/acme-nginx-stopped"
COMMENT="RemnaSetup ACME (temporary)"

log() { logger -t remnasetup-acme "$*" 2>/dev/null || true; echo "remnasetup-acme: $*"; }

# authenticator = <one of the alternatives> in any renewal config
uses_auth() {
    grep -Eqs "^authenticator = ($1)\$" /etc/letsencrypt/renewal/*.conf
}

ufw_active() {
    command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'
}

# 80/tcp (or 80) already allowed from anywhere
port80_allowed() {
    ufw status 2>/dev/null | grep -Eq '^80(/tcp)?[[:space:]]+ALLOW([[:space:]]+IN)?[[:space:]]+Anywhere'
}

do_pre() {
    local force="${REMNASETUP_ACME_FORCE:-0}"
    [[ $force == 1 ]] || uses_auth 'standalone|nginx|webroot' || exit 0
    mkdir -p "$STATE_DIR"
    if ufw_active && ! port80_allowed; then
        if ufw allow 80/tcp comment "$COMMENT" >/dev/null; then
            touch "$UFW_STATE"
            log "opened 80/tcp in ufw for the ACME HTTP-01 challenge"
        else
            log "could not open 80/tcp in ufw"
        fi
    fi
    # nginx/webroot answer the challenge through the running nginx: never stop it then
    # (the first issuance, force, is always standalone and needs port 80 for itself)
    if [[ $force == 1 ]] || { uses_auth standalone && ! uses_auth 'nginx|webroot'; }; then
        if systemctl is-active --quiet nginx 2>/dev/null; then
            systemctl stop nginx && touch "$NGINX_STATE"
        fi
    fi
    exit 0
}

do_post() {
    if [[ -f "$NGINX_STATE" ]]; then
        systemctl start nginx || log "could not start nginx"
        rm -f "$NGINX_STATE"
    fi
    if [[ -f "$UFW_STATE" ]]; then
        ufw delete allow 80/tcp >/dev/null 2>&1 || log "could not delete the temporary 80/tcp rule"
        rm -f "$UFW_STATE"
        log "closed 80/tcp in ufw again"
    fi
    exit 0
}

WEBROOT="/var/www/html"

# the running nginx serves /.well-known/acme-challenge/ of this name from $WEBROOT
nginx_answers() {
    local dir="$WEBROOT/.well-known/acme-challenge" token="remnasetup-$$-$RANDOM" got
    command -v curl >/dev/null 2>&1 || return 1
    systemctl is-active --quiet nginx 2>/dev/null || return 1
    mkdir -p "$dir" && echo "$token" >"$dir/$token" || return 1
    got=$(curl -fsS --max-time 5 -H "Host: $1" "http://127.0.0.1/.well-known/acme-challenge/$token" 2>/dev/null)
    rm -f "$dir/$token"
    [[ $got == "$token" ]]
}

trial_renewal() { # certificate name
    local out
    # Without a terminal certbot sleeps up to 8 minutes first. The option that turns it off is
    # hidden from `certbot --help`, so it cannot be looked up there (certbot 1.21-2.9 have it).
    out=$(timeout 180 certbot renew --cert-name "$1" --dry-run --no-random-sleep-on-renew 2>&1 </dev/null) && return 0
    (do_post) # a certbot stopped by the timeout does not run its post hook: close 80/tcp here
    printf '%s\n' "$out" | grep -vE '^(- )*-?$|^Saving debug log' | tail -n 8 >&2
    return 1
}

# Edited by hand and not with `certbot reconfigure`: Debian 12 and Ubuntu 22.04 do not have it.
to_webroot() { # renewal config
    sed -i -E '/^(pre_hook|post_hook) = .*nginx/d; /^webroot_path = /d' "$1" &&
        sed -i "s|^authenticator = standalone\$|authenticator = webroot\nwebroot_path = $WEBROOT,|" "$1" || return 1
    grep -q '^renew_hook = ' "$1" ||
        sed -i 's/^authenticator = webroot$/&\nrenew_hook = systemctl reload nginx/' "$1"
}

do_check() {
    local conf name backup failed=0 old='systemctl stop nginx.*certbot renew' dir
    command -v certbot >/dev/null 2>&1 || exit 0
    for conf in /etc/letsencrypt/renewal/*.conf; do
        grep -Eqs '^authenticator = (standalone|nginx|webroot)$' "$conf" || continue
        name=$(basename "$conf" .conf)
        if grep -q '^authenticator = standalone$' "$conf" && nginx_answers "$name"; then
            backup=$(mktemp) && cp -p "$conf" "$backup" || exit 1
            if to_webroot "$conf" && trial_renewal "$name"; then
                rm -f "$backup"
                log "$name: renews through the running nginx (webroot), trial renewal passed"
                continue
            fi
            cat "$backup" >"$conf"
            rm -f "$backup"
            log "$name: webroot did not work, standalone is kept"
        fi
        if trial_renewal "$name"; then
            log "$name: trial renewal passed"
        else
            log "$name: trial renewal FAILED, see /var/log/letsencrypt/letsencrypt.log"
            failed=1
        fi
    done
    # Older setups: a weekly job stops nginx, which webroot needs running
    if ((failed == 0)) && crontab -u root -l 2>/dev/null | grep -q "$old"; then
        dir=/var/backups/remnasetup
        mkdir -p "$dir" && crontab -u root -l >"$dir/crontab.$(date -u +%Y%m%d-%H%M%S)" || exit 1
        { crontab -u root -l | grep -v "$old" || true; } | crontab -u root -
        systemctl enable --now certbot.timer >/dev/null 2>&1 || true
        log "removed the old cron job that stopped nginx (copy in $dir), certbot.timer renews"
    fi
    exit "$failed"
}

case "${1:-}" in
    pre) do_pre ;;
    post) do_post ;;
    check) do_check ;;
    *) echo "Usage: $0 pre|post|check" >&2; exit 2 ;;
esac
ACME_HOOK_EOF
    chmod 755 "$ACME_HOOK.tmp" && mv -f "$ACME_HOOK.tmp" "$ACME_HOOK" || return 1
    printf '#!/bin/sh\nexec %s pre\n' "$ACME_HOOK" >/etc/letsencrypt/renewal-hooks/pre/remnasetup-acme &&
        printf '#!/bin/sh\nexec %s post\n' "$ACME_HOOK" >/etc/letsencrypt/renewal-hooks/post/remnasetup-acme &&
        chmod 755 /etc/letsencrypt/renewal-hooks/pre/remnasetup-acme /etc/letsencrypt/renewal-hooks/post/remnasetup-acme
}

print_summary() {
    local ip
    echo
    info "Rules to apply (IPv4 only):"
    echo "  default    deny incoming, allow outgoing"
    echo "  SSH        ${SSH_PORTS}/tcp  from anywhere"
    echo "  HTTPS      ${HTTPS_PORT}/tcp  from anywhere"
    if ((HTTP_OPEN == 1)); then
        echo "  HTTP       80/tcp  from anywhere  ($HTTP_REASON)"
    elif ((HTTP_HOOK == 1)); then
        echo "  HTTP       80/tcp  only while certbot renews (HTTP-01, renewal hook)"
    fi
    ((UDP443_OPEN == 0)) || echo "  Hysteria2  443/udp  from anywhere"
    for ip in $PANEL_IPS; do
        echo "  Node       ${NODE_PORT}/tcp  from ${ip}"
    done
    echo
}

apply_rules() {
    local p ip

    info "Resetting ufw rules (old rules are backed up by ufw to /etc/ufw/*.<date>)"
    ufw --force reset >/dev/null
    set_ipv4_only

    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null

    for p in ${SSH_PORTS//,/ }; do
        ufw allow in proto tcp from any to any port "$p" comment 'SSH' >/dev/null
    done
    ufw allow in proto tcp from any to any port "$HTTPS_PORT" comment 'HTTPS' >/dev/null
    ((UDP443_OPEN == 0)) || ufw allow in proto udp from any to any port 443 comment 'Hysteria2' >/dev/null
    if ((HTTP_HOOK == 1)); then
        if write_acme_hook; then
            ok "certbot renewal hook installed: 80/tcp opens only while a certificate renews"
        else
            warn "Could not install the certbot renewal hook — keeping 80/tcp open so renewals do not fail."
            HTTP_OPEN=1
        fi
    fi
    if ((HTTP_OPEN == 1)); then
        ufw allow 80/tcp comment 'HTTP (ACME / Caddy)' >/dev/null
    fi
    # a temporary certbot rule (remnasetup-acme-hook) was removed by the reset
    rm -f /var/lib/remnasetup/acme-ufw-opened
    for ip in $PANEL_IPS; do
        ufw allow in proto tcp from "$ip" to any port "$NODE_PORT" comment 'Panel -> node' >/dev/null
    done

    info "Enabling ufw"
    if ! ufw --force enable >/dev/null 2>&1; then
        ufw --force enable >&2 || true
        die "Failed to enable ufw (no iptables/netfilter support? containers need NET_ADMIN)."
    fi
    if has_systemd; then
        systemctl enable --quiet ufw >/dev/null 2>&1 || warn "Failed to enable ufw.service at boot."
    fi
    ufw status | grep -q '^Status: active' || die "ufw is not active after enabling."
    ok "ufw is active"

    # The rules are new: make sure the certificates still renew
    if ((HTTP_HOOK == 1)) && [[ -x $ACME_HOOK ]]; then
        info "Checking certificate renewal (trial run, up to a minute)"
        if "$ACME_HOOK" check; then
            ok "Certificates renew with these rules"
        else
            warn "A trial renewal failed (see above). The rules are applied; the certificate stays valid until its expiry date."
        fi
    fi
}

do_apply() {
    require_debian
    info "OS: $(os_name)"

    if [[ $PROFILE == web ]]; then
        [[ -z $PANEL_IPS ]] || die "--panel-ip is for --profile node (the web profile has no node port)."
    elif [[ -n $PANEL_IPS ]]; then
        PANEL_IPS=$(normalize_panel_ips "$PANEL_IPS") || die "Fix --panel-ip and try again."
    elif ((HAVE_TTY == 1)); then
        ask_panel_ips
    else
        die "No terminal for input — pass the panel IP: --panel-ip 203.0.113.10"
    fi
    local installed
    installed=$(installed_node_port)
    if [[ -z $NODE_PORT ]]; then
        NODE_PORT="${installed:-$DEF_NODE_PORT}"
    elif [[ $PROFILE == node && -n $installed && $installed != "$NODE_PORT" ]]; then
        warn "The installed node listens on port $installed, but $NODE_PORT will be opened: the panel will lose this node."
    fi
    valid_port "$NODE_PORT" || die "Invalid node port: '$NODE_PORT'."

    install_packages
    resolve_ssh_ports
    check_firewalld
    resolve_http
    resolve_udp443

    if [[ $(ufw status 2>/dev/null | head -n1) == "Status: active" ]]; then
        echo
        warn "ufw is already active. ALL current rules will be replaced:"
        ufw status numbered 2>/dev/null | grep '^\[' | while IFS= read -r line; do
            printf '      %s\n' "$line" >&2
        done || true
    fi

    print_summary
    if ((ASSUME_YES == 0)) && ((HAVE_TTY == 1)) && ! ask_yn "Apply these rules?" "Y"; then
        echo "Aborted. Nothing was changed."
        exit 0
    fi

    apply_rules
    echo
    ufw status verbose
    check_docker
    check_ipv6
    echo
    echo "Useful commands:"
    echo "  Status:      ufw status verbose"
    [[ $PROFILE == node ]] && echo "  Add panel:   ufw allow in proto tcp from <IP> to any port ${NODE_PORT} comment 'Panel -> node'"
    echo "  Disable:     ufw disable"
}

# ---------- main ----------

PANEL_IPS=""
NODE_PORT=""
SSH_PORTS=""
ASSUME_YES=0
HTTP_MODE="auto"
HTTP_OPEN=0
HTTP_HOOK=0
HTTP_REASON=""
PROFILE="node"
UDP443_MODE="auto"
UDP443_OPEN=0

main() {
    local action="apply" orig_args=("$@")

    need_val() { [[ $# -ge 2 && -n $2 ]] || die "$1 requires a value"; }

    while (($#)); do
        case "$1" in
            --panel-ip) need_val "$@"; PANEL_IPS="$2"; shift ;;
            --node-port) need_val "$@"; NODE_PORT="$2"; shift ;;
            --ssh-port) need_val "$@"; SSH_PORTS="$2"; shift ;;
            --profile) need_val "$@"; PROFILE="$2"; shift ;;
            --panel-ip=* | --node-port=* | --ssh-port=* | --profile=*)
                set -- "${1%%=*}" "${1#*=}" "${@:2}"
                continue
                ;;
            -y | --yes) ASSUME_YES=1 ;;
            --http) HTTP_MODE="yes" ;;
            --no-http) HTTP_MODE="no" ;;
            --udp443) UDP443_MODE="yes" ;;
            --no-udp443) UDP443_MODE="no" ;;
            --status) action="status" ;;
            --disable) action="disable" ;;
            -h | --help) usage; exit 0 ;;
            *) die "Unknown option: $1 (see --help)" ;;
        esac
        shift
    done

    [[ $PROFILE == node || $PROFILE == web ]] || die "Unknown profile: '$PROFILE' (node or web)."
    if [[ $PROFILE == web ]]; then
        printf '\n\033[1;35m🛡  ufw firewall (subscription page / site)\033[0m\n\n'
    else
        printf '\n\033[1;35m🛡  ufw node firewall\033[0m\n\n'
    fi

    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        if command -v sudo >/dev/null 2>&1 && [[ -f $0 && -r $0 ]]; then
            info "Not root — restarting with sudo"
            exec sudo -- bash "$0" "${orig_args[@]}"
        fi
        if command -v sudo >/dev/null 2>&1; then
            die "Run as root: curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/ufw.sh | sudo bash"
        fi
        die "Run as root (sudo is not installed — log in as root or use 'su -'); the script will install sudo."
    fi

    case "$action" in
        status) show_status ;;
        disable) do_disable ;;
        apply) do_apply ;;
    esac
}

main "$@"
