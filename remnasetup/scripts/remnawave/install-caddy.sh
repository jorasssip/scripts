#!/bin/bash

source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/functions.sh"
source "/opt/remnasetup/scripts/common/languages.sh"
source "/opt/remnasetup/scripts/common/panel.sh"

REINSTALL_CADDY=false

check_component() {
    if [ -f "/opt/remnawave/caddy/docker-compose.yml" ] || [ -f "/opt/remnawave/caddy/Caddyfile" ]; then
        info "$(get_string "install_caddy_detected")"
        while true; do
            question "$(get_string "install_caddy_reinstall")"
            REINSTALL="$REPLY"
            if [[ "$REINSTALL" == "y" || "$REINSTALL" == "Y" ]]; then
                REINSTALL_CADDY=true
                break
            elif [[ "$REINSTALL" == "n" || "$REINSTALL" == "N" ]]; then
                info "$(get_string "install_caddy_reinstall_denied")"
                read -n 1 -s -r -p "$(get_string "install_caddy_press_key")"
                exit 0
            else
                warn "$(get_string "install_caddy_please_enter_yn")"
            fi
        done
    else
        REINSTALL_CADDY=true
    fi
}

install_docker() {
    if ! command -v docker &> /dev/null; then
        info "$(get_string "install_caddy_installing")"
        install_docker_engine || { error "Docker installation failed"; exit 1; }
    fi
}

install_caddy() {
    if [ "$REINSTALL_CADDY" = true ]; then
        info "$(get_string "install_caddy_installing")"
        # the running Caddy is stopped only now, when all the answers are known
        if [ -f /opt/remnawave/caddy/docker-compose.yml ]; then
            warn "$(get_string "install_caddy_stopping")"
            (cd /opt/remnawave/caddy && docker compose down) || true
        fi

        panel_write_caddy

        cd /opt/remnawave/caddy && docker compose up -d
    fi
}

check_docker() {
    if command -v docker >/dev/null 2>&1; then
        info "$(get_string "install_caddy_detected")"
        return 0
    else
        return 1
    fi
}

main() {
    check_component

    question "$(get_string "install_caddy_enter_panel_domain")"
    PANEL_DOMAIN="$REPLY"
    if [[ "$PANEL_DOMAIN" != "n" && "$PANEL_DOMAIN" != "N" && -n "$PANEL_DOMAIN" ]]; then
        # default = the port the installed panel really listens on
        local current_port
        current_port=$(grep -E '^APP_PORT=' /opt/remnawave/.env 2>/dev/null | head -1 | cut -d'=' -f2- | tr -d '"')
        current_port=${current_port:-3000}
        while true; do
            question "$(get_string "install_caddy_enter_panel_port") [$current_port]"
            PANEL_PORT="${REPLY:-$current_port}"
            if [[ "$PANEL_PORT" == "n" || "$PANEL_PORT" == "N" ]]; then
                PANEL_PORT="$current_port"
                break
            fi
            is_valid_port "$PANEL_PORT" && break
            warn "$(get_string "install_full_node_port_must_be_number")"
        done
    else
        PANEL_DOMAIN=""
        PANEL_PORT=""
    fi

    # default = the subscription page installed next to the panel ("n" = none)
    panel_detect_subscription
    question "$(get_string "install_caddy_enter_sub_domain")${SUB_DOMAIN:+ [$SUB_DOMAIN]}"
    SUB_DOMAIN="${REPLY:-$SUB_DOMAIN}"
    if [[ "$SUB_DOMAIN" != "n" && "$SUB_DOMAIN" != "N" && -n "$SUB_DOMAIN" ]]; then
        local sub_port="${SUB_PORT:-3010}"
        while true; do
            question "$(get_string "install_caddy_enter_sub_port") [$sub_port]"
            SUB_PORT="${REPLY:-$sub_port}"
            is_valid_port "$SUB_PORT" && break
            warn "$(get_string "install_full_node_port_must_be_number")"
        done
    else
        SUB_DOMAIN=""
        SUB_PORT=""
    fi

    if [[ -z "$PANEL_DOMAIN" && -z "$SUB_DOMAIN" ]]; then
        error "No domain entered, nothing was changed / Домены не указаны, ничего не изменено"
        exit 1
    fi

    if ! check_docker; then
        install_docker
    fi
    install_caddy

    success "$(get_string "install_caddy_complete")"
    read -n 1 -s -r -p "$(get_string "install_caddy_press_key")"
    exit 0
}

main
