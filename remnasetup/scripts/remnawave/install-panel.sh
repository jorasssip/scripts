#!/bin/bash

source "/opt/remnasetup/scripts/common/languages.sh"
source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/functions.sh"
source "/opt/remnasetup/scripts/common/panel.sh"

REINSTALL_PANEL=false
EXISTING_PANEL=false

# Only asks — nothing is stopped or deleted here (see panel_teardown).
check_component() {
    if [ -f "/opt/remnawave/docker-compose.yml" ] && (cd /opt/remnawave && docker compose ps -q | grep -q .) || [ -f "/opt/remnawave/.env" ]; then
        info "$(get_string "install_panel_detected")"
        while true; do
            question "$(get_string "install_panel_reinstall")"
            REINSTALL="$REPLY"
            if [[ "$REINSTALL" == "y" || "$REINSTALL" == "Y" ]]; then
                REINSTALL_PANEL=true
                EXISTING_PANEL=true
                panel_ask_wipe_db
                break
            elif [[ "$REINSTALL" == "n" || "$REINSTALL" == "N" ]]; then
                info "$(get_string "install_panel_reinstall_denied")"
                read -n 1 -s -r -p "$(get_string "install_panel_press_key")"
                exit 1
            else
                warn "$(get_string "install_panel_please_enter_yn")"
            fi
        done
    else
        REINSTALL_PANEL=true
    fi
}

install_docker() {
    if ! command -v docker &> /dev/null; then
        info "$(get_string "install_panel_installing_docker")"
        curl -fsSL https://get.docker.com | sh || {
            error "Docker installation failed"
            exit 1
        }
    fi
}

install_panel() {
    if [ "$REINSTALL_PANEL" = true ]; then
        if [ "$EXISTING_PANEL" = true ]; then
            panel_teardown
        fi
        info "$(get_string "install_panel_installing")"
        panel_write_files
        docker compose up -d
    fi
}

check_docker() {
    if command -v docker >/dev/null 2>&1; then
        info "$(get_string "install_panel_docker_installed")"
        return 0
    else
        return 1
    fi
}

main() {
    check_component

    while true; do
        question "$(get_string "install_panel_enter_panel_domain")"
        PANEL_DOMAIN="$REPLY"
        if [[ -n "$PANEL_DOMAIN" ]]; then
            break
        fi
        warn "$(get_string "install_panel_domain_empty")"
    done

    while true; do
        question "$(get_string "install_panel_enter_sub_domain")"
        SUB_DOMAIN="$REPLY"
        if [[ -n "$SUB_DOMAIN" ]]; then
            break
        fi
        warn "$(get_string "install_panel_domain_empty")"
    done

    panel_ask_port

    if ! check_docker; then
        install_docker
    fi
    install_panel

    success "$(get_string "install_panel_complete")"
    read -n 1 -s -r -p "$(get_string "install_panel_press_key")"
    exit 0
}

main
