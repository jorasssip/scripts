#!/bin/bash
#
# Shared Remnanode building blocks (Docker, logs, node container, BBR, Caddy / Nginx
# self-steal, certificates). Used by install-full.sh and the single-purpose scripts
# (install-node/-caddy/-nginx/-bbr.sh) — one copy, so a fix applies to every entry point.

check_docker() {
    if command -v docker >/dev/null 2>&1; then
        info "$(get_string "install_node_docker_installed")"
        return 0
    else
        return 1
    fi
}

install_docker() {
    info "$(get_string "install_node_installing_docker")"
    install_docker_engine || {
        error "$(get_string "install_node_docker_error")"
        exit 1
    }
    success "$(get_string "install_node_docker_success")"
}

setup_logs_and_logrotate() {
    info "$(get_string "install_node_setup_logs")"

    if [ ! -d "/var/log/remnanode" ]; then
        mkdir -p /var/log/remnanode
        info "$(get_string "install_node_logs_dir_created")"
    else
        info "$(get_string "install_node_logs_dir_exists")"
    fi

    chmod 755 /var/log/remnanode

    if ! command -v logrotate >/dev/null 2>&1; then
        apt-get update -y && apt-get install -y logrotate
    fi

    if [ ! -f "/etc/logrotate.d/remnanode" ] || ! grep -q "copytruncate" /etc/logrotate.d/remnanode; then
        tee /etc/logrotate.d/remnanode > /dev/null <<EOF
/var/log/remnanode/*.log {
    size 50M
    rotate 5
    compress
    missingok
    notifempty
    copytruncate
}
EOF
        success "$(get_string "install_node_logs_configured")"
    else
        info "$(get_string "install_node_logs_already_configured")"
    fi
}

install_remnanode() {
    info "$(get_string "install_node_installing")"
    # The compose file contains SECRET_KEY: root only (never chmod 777 /opt).
    mkdir -p /opt/remnanode
    chown root:root /opt/remnanode
    chmod 700 /opt/remnanode
    cd /opt/remnanode || exit 1

    # Fill the template with awk: the values reach it through the environment, not argv
    # (a `sed -i "s|...|$SECRET_KEY|"` command line is visible in ps), and the literal
    # replacement does not break on & | \ in the key.
    rm -f docker-compose.yml
    if ! (umask 077 && RS_NODE_PORT="$NODE_PORT" RS_SECRET_KEY="$SECRET_KEY" awk '
        function repl(s, k, v,   i, out) {
            out = ""
            while ((i = index(s, k)) > 0) {
                out = out substr(s, 1, i - 1) v
                s = substr(s, i + length(k))
            }
            return out s
        }
        {
            $0 = repl($0, "$NODE_PORT", ENVIRON["RS_NODE_PORT"])
            $0 = repl($0, "$SECRET_KEY", ENVIRON["RS_SECRET_KEY"])
            print
        }' "/opt/remnasetup/data/docker/node-compose.yml" > docker-compose.yml); then
        error "$(get_string "install_node_error")"
        exit 1
    fi
    chmod 600 docker-compose.yml

    docker compose up -d || {
        error "$(get_string "install_node_error")"
        exit 1
    }
    success "$(get_string "install_node_success")"
}

install_bbr() {
    info "$(get_string "install_bbr_installing")"
    modprobe tcp_bbr 2>/dev/null || true
    remove_legacy_sysctl_lines "net.core.default_qdisc=fq" "net.ipv4.tcp_congestion_control=bbr"
    write_sysctl_conf 99-remnasetup-bbr.conf \
        "net.core.default_qdisc = fq" \
        "net.ipv4.tcp_congestion_control = bbr"
    success "$(get_string "install_bbr_installed")"
}

stop_caddy_if_running() {
    if command -v caddy >/dev/null 2>&1; then
        warn "$(get_string "install_nginx_node_caddy_detected")"
        systemctl stop caddy 2>/dev/null || true
        systemctl disable caddy 2>/dev/null || true
        success "$(get_string "install_nginx_node_caddy_stopped")"
    fi
}

stop_nginx_if_running() {
    if command -v nginx >/dev/null 2>&1; then
        warn "$(get_string "install_full_node_nginx_detected_stopping")"
        systemctl stop nginx 2>/dev/null || true
        systemctl disable nginx 2>/dev/null || true
    fi
}

install_caddy() {
    stop_nginx_if_running
    info "$(get_string "install_caddy_node_installing")"
    apt-get update -y
    apt-get install -y curl gnupg debian-keyring debian-archive-keyring apt-transport-https
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | tee /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -y
    if ! apt-get install -y caddy || ! command -v caddy >/dev/null 2>&1; then
        error "Caddy installation failed"
        exit 1
    fi

    success "$(get_string "install_caddy_node_installed")"
}

update_caddy_config() {
    info "$(get_string "install_caddy_node_updating_config")"
    cp "/opt/remnasetup/data/caddy/caddyfile-node" /etc/caddy/Caddyfile
    sed -i "s/\$DOMAIN/$DOMAIN/g" /etc/caddy/Caddyfile
    sed -i "s/\$MONITOR_PORT/$MONITOR_PORT/g" /etc/caddy/Caddyfile
    # before the restart: Caddy requests the certificate right away
    ufw_allow_http_permanent
    if ! systemctl restart caddy; then
        error "Caddy did not start: journalctl -u caddy -n 50"
        exit 1
    fi
    success "$(get_string "install_caddy_node_config_updated")"
}

install_nginx() {
    info "$(get_string "install_nginx_node_installing")"
    apt-get update -y
    apt-get install -y nginx || {
        error "Nginx installation failed"
        exit 1
    }
    success "$(get_string "install_nginx_node_installed")"
}

install_certbot() {
    info "$(get_string "install_nginx_node_installing_certbot")"
    apt-get install -y certbot
    success "$(get_string "install_nginx_node_certbot_installed")"
}

install_certbot_dns_cloudflare() {
    info "$(get_string "install_nginx_node_installing_cf_plugin")"
    apt-get install -y python3-certbot-dns-cloudflare
    success "$(get_string "install_nginx_node_cf_plugin_installed")"
}

install_certbot_dns_gcore() {
    info "$(get_string "install_nginx_node_installing_gcore_plugin")"
    if ! certbot plugins 2>/dev/null | grep -q "dns-gcore"; then
        apt-get install -y python3-pip >/dev/null 2>&1
        if python3 -m pip install --help 2>&1 | grep -q "break-system-packages"; then
            python3 -m pip install --break-system-packages certbot-dns-gcore
        else
            python3 -m pip install certbot-dns-gcore
        fi

        if certbot plugins 2>/dev/null | grep -q "dns-gcore"; then
            success "$(get_string "install_nginx_node_gcore_plugin_installed")"
        else
            error "$(get_string "install_nginx_node_gcore_plugin_failed")"
            exit 1
        fi
    else
        info "$(get_string "install_nginx_node_gcore_plugin_exists")"
    fi
}

get_certificates() {
    local domain="$1"
    local cert_method="$2"
    local email="$3"
    # Wildcard strictly for the entered domain: nl.example.com -> nl.example.com + *.nl.example.com
    # (not *.example.com: a wildcard covers one level only, and the root zone is not ours to claim).
    domain="${domain,,}"
    domain="${domain#\*.}"
    domain="${domain%.}"
    DOMAIN="$domain"
    local base_domain="$domain"
    local wildcard_domain="*.$base_domain"

    local certbot_hooks=(--deploy-hook "systemctl try-reload-or-restart nginx")
    if [[ "$cert_method" == "2" ]]; then
        # standalone: stopping nginx and opening 80/tcp in ufw is done by remnasetup-acme-hook
        # from /etc/letsencrypt/renewal-hooks (every renewal) and around the first issuance below
        certbot_hooks=()
    fi


    info "$(get_string "install_nginx_node_obtaining_certs") $domain"

    case $cert_method in
        1)
            if [[ -n "$CF_API_KEY" ]]; then
                info "CF_API_KEY=***"
            else
                if is_non_interactive; then
                    error "CF_API_KEY environment variable is required in non-interactive mode."
                    exit 1
                fi
                while true; do
                    question_secret "$(get_string "install_nginx_node_enter_cf_token")"
                    CF_API_KEY="$REPLY"
                    if [[ -n "$CF_API_KEY" ]]; then
                        break
                    fi
                    warn "$(get_string "install_nginx_node_token_empty")"
                done
            fi

            if [[ -n "$CF_EMAIL" ]]; then
                info "CF_EMAIL=$CF_EMAIL"
            else
                if is_non_interactive; then
                    error "CF_EMAIL environment variable is required in non-interactive mode."
                    exit 1
                fi
                while true; do
                    question "$(get_string "install_nginx_node_enter_cf_email")"
                    CF_EMAIL="$REPLY"
                    if [[ -n "$CF_EMAIL" ]]; then
                        break
                    fi
                    warn "$(get_string "install_nginx_node_email_empty")"
                done
            fi

            install_certbot_dns_cloudflare

            mkdir -p ~/.secrets/certbot
            if [[ $CF_API_KEY =~ [A-Z] ]]; then
                cat > ~/.secrets/certbot/cloudflare.ini <<EOL
dns_cloudflare_api_token = $CF_API_KEY
EOL
            else
                cat > ~/.secrets/certbot/cloudflare.ini <<EOL
dns_cloudflare_email = $CF_EMAIL
dns_cloudflare_api_key = $CF_API_KEY
EOL
            fi
            chmod 600 ~/.secrets/certbot/cloudflare.ini

            certbot certonly \
                --dns-cloudflare \
                --dns-cloudflare-credentials ~/.secrets/certbot/cloudflare.ini \
                --dns-cloudflare-propagation-seconds 60 \
                -d "$base_domain" \
                -d "$wildcard_domain" \
                --email "$CF_EMAIL" \
                --agree-tos \
                --non-interactive \
                --cert-name "$base_domain" \
                "${certbot_hooks[@]}" \
                --key-type ecdsa \
                --elliptic-curve secp384r1 || {
                error "$(get_string "install_nginx_node_cert_failed")"
                exit 1
            }
            CERT_DOMAIN="$base_domain"
            ;;
        2)
            if [[ -n "$LE_EMAIL" ]]; then
                info "LE_EMAIL=$LE_EMAIL"
            else
                if is_non_interactive; then
                    error "LE_EMAIL environment variable is required in non-interactive mode."
                    exit 1
                fi
                while true; do
                    question "$(get_string "install_nginx_node_enter_email")"
                    LE_EMAIL="$REPLY"
                    if [[ -n "$LE_EMAIL" ]]; then
                        break
                    fi
                    warn "$(get_string "install_nginx_node_email_empty")"
                done
            fi

            install_acme_hook
            check_port80_free || exit 1
            if ufw_is_active && ! ufw_port80_allowed; then
                info "ufw: 80/tcp is opened only for the HTTP-01 check and closed again afterwards (also on renewals)"
            fi

            # pre: open 80/tcp in ufw if closed, stop nginx; post: undo exactly that
            REMNASETUP_ACME_FORCE=1 "$ACME_HOOK" pre
            certbot certonly \
                --standalone \
                -d "$domain" \
                --email "$LE_EMAIL" \
                --agree-tos \
                --non-interactive \
                --cert-name "$base_domain" \
                "${certbot_hooks[@]}" \
                --key-type ecdsa \
                --elliptic-curve secp384r1
            local certbot_rc=$?
            "$ACME_HOOK" post
            if [[ $certbot_rc -ne 0 ]]; then
                error "$(get_string "install_nginx_node_cert_failed")"
                exit 1
            fi
            CERT_DOMAIN="$domain"
            ;;
        3)
            if [[ -n "$GCORE_API_KEY" ]]; then
                info "GCORE_API_KEY=***"
            else
                if is_non_interactive; then
                    error "GCORE_API_KEY environment variable is required in non-interactive mode."
                    exit 1
                fi
                while true; do
                    question_secret "$(get_string "install_nginx_node_enter_gcore_token")"
                    GCORE_API_KEY="$REPLY"
                    if [[ -n "$GCORE_API_KEY" ]]; then
                        break
                    fi
                    warn "$(get_string "install_nginx_node_token_empty")"
                done
            fi

            if [[ -n "$LE_EMAIL" ]]; then
                info "LE_EMAIL=$LE_EMAIL"
            else
                if is_non_interactive; then
                    error "LE_EMAIL environment variable is required in non-interactive mode."
                    exit 1
                fi
                while true; do
                    question "$(get_string "install_nginx_node_enter_email")"
                    LE_EMAIL="$REPLY"
                    if [[ -n "$LE_EMAIL" ]]; then
                        break
                    fi
                    warn "$(get_string "install_nginx_node_email_empty")"
                done
            fi

            install_certbot_dns_gcore

            mkdir -p ~/.secrets/certbot
            cat > ~/.secrets/certbot/gcore.ini <<EOL
dns_gcore_apitoken = $GCORE_API_KEY
EOL
            chmod 600 ~/.secrets/certbot/gcore.ini

            certbot certonly \
                --authenticator dns-gcore \
                --dns-gcore-credentials ~/.secrets/certbot/gcore.ini \
                --dns-gcore-propagation-seconds 80 \
                -d "$base_domain" \
                -d "$wildcard_domain" \
                --email "$LE_EMAIL" \
                --agree-tos \
                --non-interactive \
                --cert-name "$base_domain" \
                "${certbot_hooks[@]}" \
                --key-type ecdsa \
                --elliptic-curve secp384r1 || {
                error "$(get_string "install_nginx_node_cert_failed")"
                exit 1
            }
            CERT_DOMAIN="$base_domain"
            ;;
    esac

    success "$(get_string "install_nginx_node_cert_obtained")"
}

setup_certbot_renewal() {
    info "$(get_string "install_nginx_node_setup_renewal")"
    setup_certbot_auto_renewal
    success "$(get_string "install_nginx_node_renewal_configured")"
}

# HTTP-01 only, after nginx is up with the self-steal site: from now on the certificate renews
# through the running nginx (webroot) and 80/tcp is open in ufw only for the check.
check_certbot_renewal() {
    [[ "$1" == "2" ]] || return 0
    if [ "$LANGUAGE" = en ]; then info "Checking certificate renewal (trial run)..."; else info "Проверка продления сертификата (пробный запуск)..."; fi
    if "$ACME_HOOK" check; then
        if [ "$LANGUAGE" = en ]; then success "The certificate will renew by itself"; else success "Сертификат будет продлеваться сам"; fi
    elif [ "$LANGUAGE" = en ]; then
        warn "The trial renewal failed. The site works; repeat later: $ACME_HOOK check"
    else
        warn "Пробное продление не прошло. Сайт работает; повторите позже: $ACME_HOOK check"
    fi
}

update_nginx_config() {
    info "$(get_string "install_nginx_node_updating_config")"

    cp "/opt/remnasetup/data/nginx/nginx-node.conf" /etc/nginx/nginx.conf

    rm -f /etc/nginx/conf.d/default.conf
    rm -f /etc/nginx/sites-enabled/default

    if [[ "$USE_PROXY_PROTOCOL" == "y" || "$USE_PROXY_PROTOCOL" == "Y" ]]; then
        cp "/opt/remnasetup/data/nginx/selfsteal-proxy-protocol.conf" /etc/nginx/conf.d/selfsteal.conf
    else
        cp "/opt/remnasetup/data/nginx/selfsteal.conf" /etc/nginx/conf.d/selfsteal.conf
    fi

    sed -i "s|\$DOMAIN|$DOMAIN|g" /etc/nginx/conf.d/selfsteal.conf
    sed -i "s|\$MONITOR_PORT|$MONITOR_PORT|g" /etc/nginx/conf.d/selfsteal.conf

    if [[ -n "$CERT_DOMAIN" && "$CERT_DOMAIN" != "$DOMAIN" ]]; then
        sed -i "s|/etc/letsencrypt/live/$DOMAIN|/etc/letsencrypt/live/$CERT_DOMAIN|g" /etc/nginx/conf.d/selfsteal.conf
    fi

    nginx -t || {
        error "$(get_string "install_nginx_node_config_test_failed")"
        exit 1
    }

    if ! systemctl restart nginx; then
        error "Nginx did not start: journalctl -u nginx -n 50"
        exit 1
    fi
    systemctl enable nginx
    success "$(get_string "install_nginx_node_config_updated")"
}

setup_site() {
    info "$(get_string "install_nginx_node_setup_site")"
    mkdir -p /var/www/site /var/www/html
    rm -rf /var/www/site/*

    RANDOM_META_ID=$(openssl rand -hex 16)
    RANDOM_CLASS=$(openssl rand -hex 8)
    RANDOM_COMMENT=$(openssl rand -hex 12)

    META_NAMES=("render-id" "view-id" "page-id" "config-id")
    RANDOM_META_NAME=${META_NAMES[$RANDOM % ${#META_NAMES[@]}]}

    cp -r "/opt/remnasetup/data/site/"* /var/www/site/

    sed -i "/<meta name=\"viewport\"/a \    <meta name=\"$RANDOM_META_NAME\" content=\"$RANDOM_META_ID\">\n    <!-- $RANDOM_COMMENT -->" /var/www/site/index.html
    sed -i "s/<body/<body class=\"$RANDOM_CLASS\"/" /var/www/site/index.html

    sed -i "1i /* $RANDOM_COMMENT */" /var/www/site/assets/style.css
    sed -i "1i // $RANDOM_COMMENT" /var/www/site/assets/main.js
    chown -R root:root /var/www/site
    find /var/www/site -type d -exec chmod 755 {} +
    find /var/www/site -type f -exec chmod 644 {} +

    success "$(get_string "install_nginx_node_site_configured")"
}
