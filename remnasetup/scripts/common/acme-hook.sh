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
