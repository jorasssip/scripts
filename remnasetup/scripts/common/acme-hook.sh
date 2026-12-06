#!/bin/bash
#
# remnasetup-acme-hook pre|post — let Let's Encrypt reach port 80 for HTTP-01 certificates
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
    if { [[ $force == 1 ]] || uses_auth standalone; } && ! uses_auth 'nginx|webroot'; then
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

case "${1:-}" in
    pre) do_pre ;;
    post) do_post ;;
    *) echo "Usage: $0 pre|post" >&2; exit 2 ;;
esac
