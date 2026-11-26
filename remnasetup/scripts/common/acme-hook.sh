#!/bin/bash
#
# remnasetup-acme-hook pre|post — let Let's Encrypt reach port 80 for HTTP-01 (standalone)
# certificates on a server protected by ufw.
#
# Installed to /usr/local/sbin/remnasetup-acme-hook and linked into
# /etc/letsencrypt/renewal-hooks/{pre,post}/, so certbot.timer runs it around every renewal
# (also for certificates issued by older RemnaSetup versions). RemnaSetup calls it around
# the first `certbot certonly --standalone` as well.
#
#   pre:  if a standalone certificate exists — open 80/tcp in ufw when it is closed and
#         stop nginx when it is running (standalone binds port 80 itself)
#   post: undo exactly what pre did: start nginx again, delete the temporary ufw rule.
#         A rule that existed before is never removed.
#
# Set REMNASETUP_ACME_FORCE=1 to act even when no standalone renewal config exists yet
# (first issuance).

set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

STATE_DIR="/var/lib/remnasetup"
UFW_STATE="$STATE_DIR/acme-ufw-opened"
NGINX_STATE="$STATE_DIR/acme-nginx-stopped"
COMMENT="RemnaSetup ACME (temporary)"

log() { logger -t remnasetup-acme "$*" 2>/dev/null || true; echo "remnasetup-acme: $*"; }

uses_standalone() {
    [[ "${REMNASETUP_ACME_FORCE:-0}" == "1" ]] && return 0
    grep -lqs '^authenticator = standalone' /etc/letsencrypt/renewal/*.conf
}

ufw_active() {
    command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'
}

# 80/tcp (or 80) already allowed from anywhere
port80_allowed() {
    ufw status 2>/dev/null | grep -Eq '^80(/tcp)?[[:space:]]+ALLOW([[:space:]]+IN)?[[:space:]]+Anywhere'
}

do_pre() {
    uses_standalone || exit 0
    mkdir -p "$STATE_DIR"
    if ufw_active && ! port80_allowed; then
        if ufw allow 80/tcp comment "$COMMENT" >/dev/null; then
            touch "$UFW_STATE"
            log "opened 80/tcp in ufw for the ACME HTTP-01 challenge"
        else
            log "could not open 80/tcp in ufw"
        fi
    fi
    if systemctl is-active --quiet nginx 2>/dev/null; then
        systemctl stop nginx && touch "$NGINX_STATE"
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
