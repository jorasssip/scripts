#!/bin/bash
#
# Shared helpers for (re)installing the Remnawave panel.
#
# Reinstalling used to run `docker volume rm remnawave-db-data` right after a single
# "Reinstall? y" — before any other input and without a backup, wiping every user and node.
# Now: the database is kept by default (existing credentials are reused so the panel can
# still connect to it), it is dumped before anything is stopped, and all destructive steps
# run only after every question has been answered.

PANEL_DIR="/opt/remnawave"
PANEL_ENV="$PANEL_DIR/.env"
PANEL_BACKUP_DIR="/opt/backups"
PANEL_DB_CONTAINER="remnawave-db"
PANEL_DB_VOLUME="remnawave-db-data"
PANEL_METRICS_PORT=3001

PANEL_WIPE_DB=false
PANEL_KEEP_DB=false

# Value of KEY from an env file (quotes stripped).
env_value() {
    local file="$1" key="$2"
    [ -f "$file" ] || return 0
    grep -E "^${key}=" "$file" | head -1 | cut -d'=' -f2- | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'\$//"
}

panel_db_volume_exists() {
    docker volume inspect "$PANEL_DB_VOLUME" >/dev/null 2>&1
}

# Ask whether the existing database should be deleted. Default: keep it.
panel_ask_wipe_db() {
    PANEL_WIPE_DB=false
    PANEL_KEEP_DB=false
    panel_db_volume_exists || return 0

    if [[ "$WIPE_DB" == "true" || "$WIPE_DB" == "y" || "$WIPE_DB" == "Y" ]]; then
        PANEL_WIPE_DB=true
    elif [[ -n "$WIPE_DB" ]]; then
        PANEL_WIPE_DB=false
    else
        warn "$(get_string "panel_wipe_db_warning")"
        while true; do
            question "$(get_string "panel_wipe_db_question")"
            case "$REPLY" in
                y|Y) PANEL_WIPE_DB=true; break ;;
                n|N|"") PANEL_WIPE_DB=false; break ;;
                *) warn "$(get_string "install_full_please_enter_yn")" ;;
            esac
        done
    fi

    if [[ "$PANEL_WIPE_DB" != "true" ]]; then
        if [[ -z "$(env_value "$PANEL_ENV" POSTGRES_USER)" || -z "$(env_value "$PANEL_ENV" POSTGRES_PASSWORD)" ]]; then
            error "$(get_string "panel_keep_db_no_credentials")"
            exit 1
        fi
        PANEL_KEEP_DB=true
        info "$(get_string "panel_keep_db_info")"
    fi
}

# Dump the running database to /opt/backups before anything is stopped.
# Returns 1 if a dump was needed but failed.
panel_dump_db() {
    if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$PANEL_DB_CONTAINER"; then
        return 0
    fi
    local user dump
    user=$(env_value "$PANEL_ENV" POSTGRES_USER)
    user=${user:-postgres}
    mkdir -p "$PANEL_BACKUP_DIR"
    chmod 700 "$PANEL_BACKUP_DIR"
    dump="$PANEL_BACKUP_DIR/remnawave-db-before-reinstall-$(date +%F_%H-%M-%S).sql.gz"
    if docker exec "$PANEL_DB_CONTAINER" pg_dumpall -c -U "$user" | gzip -9 > "$dump" \
        && [ "${PIPESTATUS[0]}" -eq 0 ] && [ -s "$dump" ]; then
        chmod 600 "$dump"
        success "$(get_string "panel_db_dump_created"): $dump"
        return 0
    fi
    rm -f "$dump"
    return 1
}

# Destructive part of a reinstall — call only after all questions were answered.
panel_teardown() {
    if ! panel_dump_db; then
        error "$(get_string "panel_db_dump_failed")"
        if [[ "$PANEL_WIPE_DB" == "true" ]]; then
            question "$(get_string "panel_db_dump_failed_continue")"
            [[ "$REPLY" == "y" || "$REPLY" == "Y" ]] || exit 1
        fi
    fi

    warn "$(get_string "install_full_stopping")"
    if [ -f "$PANEL_DIR/docker-compose.yml" ]; then
        (cd "$PANEL_DIR" && docker compose down) || true
    fi
    if [[ "$PANEL_WIPE_DB" == "true" ]]; then
        docker volume rm "$PANEL_DB_VOLUME" 2>/dev/null || true
    fi

    # Keep the old credentials for panel_write_env, then remove the old files.
    if [ -f "$PANEL_ENV" ]; then
        cp -p "$PANEL_ENV" "$PANEL_ENV.old"
        chmod 600 "$PANEL_ENV.old"
    fi
    rm -f "$PANEL_ENV" "$PANEL_DIR/docker-compose.yml"
}

panel_generate_login() {
    tr -dc 'a-zA-Z' < /dev/urandom | head -c 15
}

# Write .env and docker-compose.yml for the panel.
panel_write_files() {
    mkdir -p "$PANEL_DIR"
    chmod 700 "$PANEL_DIR"
    cd "$PANEL_DIR" || exit 1

    cp "/opt/remnasetup/data/docker/panel.env" .env
    chmod 600 .env
    cp "/opt/remnasetup/data/docker/panel-compose.yml" docker-compose.yml

    local old="$PANEL_ENV.old"
    if [[ "$PANEL_KEEP_DB" == "true" && -f "$old" ]]; then
        # The database still has the old role and password; secrets stay the same as well.
        DB_USER=$(env_value "$old" POSTGRES_USER)
        DB_PASSWORD=$(env_value "$old" POSTGRES_PASSWORD)
        APP_SECRET=$(env_value "$old" APP_SECRET)
        METRICS_USER=$(env_value "$old" METRICS_USER)
        METRICS_PASS=$(env_value "$old" METRICS_PASS)
        WEBHOOK_SECRET_HEADER=$(env_value "$old" WEBHOOK_SECRET_HEADER)
    fi
    DB_USER=${DB_USER:-$(panel_generate_login)}
    DB_PASSWORD=${DB_PASSWORD:-$(openssl rand -hex 24)}
    APP_SECRET=${APP_SECRET:-$(openssl rand -hex 64)}
    METRICS_USER=${METRICS_USER:-$(panel_generate_login)}
    METRICS_PASS=${METRICS_PASS:-$(openssl rand -hex 64)}
    WEBHOOK_SECRET_HEADER=${WEBHOOK_SECRET_HEADER:-$(openssl rand -hex 64)}

    sed -i "s|\$PANEL_DOMAIN|$PANEL_DOMAIN|g" .env
    sed -i "s|\$PANEL_PORT|$PANEL_PORT|g" .env
    sed -i "s|\$METRICS_USER|$METRICS_USER|g" .env
    sed -i "s|\$METRICS_PASS|$METRICS_PASS|g" .env
    sed -i "s|\$DB_USER|$DB_USER|g" .env
    sed -i "s|\$DB_PASSWORD|$DB_PASSWORD|g" .env
    sed -i "s|\$APP_SECRET|$APP_SECRET|g" .env
    sed -i "s|\$SUB_DOMAIN|$SUB_DOMAIN|g" .env
    sed -i "s|\$WEBHOOK_SECRET_HEADER|$WEBHOOK_SECRET_HEADER|g" .env

    sed -i "s|\$PANEL_PORT|$PANEL_PORT|g" docker-compose.yml
    rm -f "$old"
}

# Ask for the panel port (default: from the existing .env, else 3000).
panel_ask_port() {
    local def
    def=$(env_value "$PANEL_ENV" APP_PORT)
    def=${def:-3000}
    if [[ -n "$PANEL_PORT" ]]; then
        def="$PANEL_PORT"
    fi
    while true; do
        question "$(get_string "panel_enter_port" "$def")"
        PANEL_PORT="${REPLY:-$def}"
        if is_valid_port "$PANEL_PORT" && [[ "$PANEL_PORT" != "$PANEL_METRICS_PORT" && "$PANEL_PORT" != "6767" ]]; then
            break
        fi
        warn "$(get_string "panel_port_invalid")"
    done
}

# Write Caddyfile and docker-compose.yml to /opt/remnawave/caddy for PANEL_DOMAIN/PANEL_PORT
# and/or SUB_DOMAIN/SUB_PORT (empty domain = no such site).
panel_write_caddy() {
    local dir="$PANEL_DIR/caddy" tpl="/opt/remnasetup/data/caddy/caddyfile"
    local panel_host=remnawave sub_host=remnawave-subscription-page
    mkdir -p "$dir" || return 1
    if [ -f "$PANEL_DIR/docker-compose.yml" ]; then
        cp "/opt/remnasetup/data/docker/caddy-compose.yml" "$dir/docker-compose.yml"
    else
        # no panel here, so no remnawave-network: host network, sites are on 127.0.0.1
        panel_host=127.0.0.1 sub_host=127.0.0.1
        cat > "$dir/docker-compose.yml" <<'COMPOSE'
services:
    caddy:
        image: caddy:2.9
        container_name: 'caddy'
        restart: always
        network_mode: host
        volumes:
            - ./Caddyfile:/etc/caddy/Caddyfile
            - caddy-ssl-data:/data

volumes:
    caddy-ssl-data:
        name: caddy-ssl-data
COMPOSE
    fi
    {
        if [[ -n "$PANEL_DOMAIN" ]]; then
            awk '/^:443 [{]/ { exit } { print }' "$tpl" |
                sed -e "s|\$PANEL_DOMAIN|$PANEL_DOMAIN|g" -e "s|http://remnawave:\$PANEL_PORT|http://$panel_host:$PANEL_PORT|g"
        fi
        if [[ -n "$SUB_DOMAIN" ]]; then
            printf 'https://%s {\n    encode\n    reverse_proxy * http://%s:%s\n}\n\n' "$SUB_DOMAIN" "$sub_host" "$SUB_PORT"
        fi
        awk '/^:443 [{]/ { f = 1 } f' "$tpl"
        echo
    } > "$dir/Caddyfile"
}

# Domain and port of the subscription page installed next to the panel (SUB_DOMAIN/SUB_PORT,
# empty when there is none), so that rewriting the Caddyfile does not take it offline.
panel_detect_subscription() {
    SUB_DOMAIN="" SUB_PORT=""
    [ -f "$PANEL_DIR/subscription/docker-compose.yml" ] || return 0
    SUB_DOMAIN=$(env_value "$PANEL_ENV" SUB_PUBLIC_DOMAIN)
    SUB_DOMAIN="${SUB_DOMAIN%%/*}"
    [[ "$SUB_DOMAIN" != "$PANEL_DOMAIN" ]] || SUB_DOMAIN=""
    SUB_PORT=$(env_value "$PANEL_DIR/subscription/.env" APP_PORT)
    SUB_PORT="${SUB_PORT:-3010}"
}

export -f env_value
