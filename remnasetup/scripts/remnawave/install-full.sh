#!/bin/bash

source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/functions.sh"
source "/opt/remnasetup/scripts/common/languages.sh"
source "/opt/remnasetup/scripts/common/panel.sh"

REINSTALL_PANEL=false
REINSTALL_CADDY=false
EXISTING_PANEL=false
EXISTING_CADDY=false

# Only asks — destructive steps run in install_components after all input is collected.
check_component() {
    local component=$1
    local path=$2
    local env_file=$3

    case $component in
        "panel")
            if [ -f "$path/docker-compose.yml" ] && (cd "$path" && docker compose ps -q | grep -q .) || [ -f "$env_file" ]; then
                info "$(get_string "install_full_detected")"
                while true; do
                    question "$(get_string "install_full_reinstall")"
                    REINSTALL="$REPLY"
                    if [[ "$REINSTALL" == "y" || "$REINSTALL" == "Y" ]]; then
                        REINSTALL_PANEL=true
                        EXISTING_PANEL=true
                        panel_ask_wipe_db
                        break
                    elif [[ "$REINSTALL" == "n" || "$REINSTALL" == "N" ]]; then
                        info "$(get_string "install_full_reinstall_denied")"
                        REINSTALL_PANEL=false
                        break
                    else
                        warn "$(get_string "install_full_please_enter_yn")"
                    fi
                done
            else
                REINSTALL_PANEL=true
            fi
            ;;
        "caddy")
            if [ -f "$path/docker-compose.yml" ] || [ -f "$path/Caddyfile" ]; then
                info "$(get_string "install_full_caddy_detected")"
                while true; do
                    question "$(get_string "install_full_caddy_reinstall")"
                    REINSTALL="$REPLY"
                    if [[ "$REINSTALL" == "y" || "$REINSTALL" == "Y" ]]; then
                        REINSTALL_CADDY=true
                        EXISTING_CADDY=true
                        break
                    elif [[ "$REINSTALL" == "n" || "$REINSTALL" == "N" ]]; then
                        info "$(get_string "install_full_caddy_reinstall_denied")"
                        REINSTALL_CADDY=false
                        break
                    else
                        warn "$(get_string "install_full_please_enter_yn")"
                    fi
                done
            else
                REINSTALL_CADDY=true
            fi
            ;;
    esac
}

install_docker() {
    if ! command -v docker &> /dev/null; then
        info "$(get_string "install_full_installing_docker")"
        curl -fsSL https://get.docker.com | sh || {
            error "Docker installation failed"
            exit 1
        }
    fi
}

install_components() {
    if [ "$REINSTALL_PANEL" = true ]; then
        if [ "$EXISTING_PANEL" = true ]; then
            panel_teardown
        fi
        info "$(get_string "install_full_installing")"
        panel_write_files
        docker compose up -d
    fi

    if [ "$REINSTALL_CADDY" = true ]; then
        if [ "$EXISTING_CADDY" = true ] && [ -f /opt/remnawave/caddy/docker-compose.yml ]; then
            (cd /opt/remnawave/caddy && docker compose down) || true
        fi
        info "$(get_string "install_full_installing_caddy")"
        mkdir -p /opt/remnawave/caddy
        cd /opt/remnawave/caddy || exit 1

        cp "/opt/remnasetup/data/caddy/caddyfile" Caddyfile
        cp "/opt/remnasetup/data/docker/caddy-compose.yml" docker-compose.yml

        sed -i "s|\$PANEL_DOMAIN|$PANEL_DOMAIN|g" Caddyfile
        sed -i "s|\$PANEL_PORT|$PANEL_PORT|g" Caddyfile

        docker compose up -d
    fi
}


check_docker() {
    if command -v docker >/dev/null 2>&1; then
        info "$(get_string "install_full_docker_already_installed")"
        return 0
    else
        return 1
    fi
}

show_panel_info() {
    echo ""
    echo -e "${MAGENTA}────────────────────────────────────────────────────────────${RESET}"
    echo -e "${BOLD_CYAN}$(get_string "install_full_panel_info_header")${RESET}"
    echo -e "${MAGENTA}────────────────────────────────────────────────────────────${RESET}"

    echo -e "${BOLD_GREEN}$(get_string "install_full_panel_url")${RESET} ${BLUE}https://${PANEL_DOMAIN}${RESET}"

    echo -e "${MAGENTA}────────────────────────────────────────────────────────────${RESET}"
    echo ""
}

ask_domain() { # prompt_key default -> REPLY
    local key="$1" def="$2" value
    while true; do
        if [[ -n "$def" ]]; then
            question "$(get_string "$key") [$def]"
        else
            question "$(get_string "$key")"
        fi
        value="${REPLY:-$def}"
        if [[ -n "$value" ]]; then
            REPLY="$value"
            return 0
        fi
        warn "$(get_string "install_full_domain_empty")"
    done
}

main() {
    check_component "panel" "/opt/remnawave" "/opt/remnawave/.env"
    check_component "caddy" "/opt/remnawave/caddy" "/opt/remnawave/caddy/.env"

    if [ "$REINSTALL_PANEL" = false ] && [ "$REINSTALL_CADDY" = false ]; then
        info "$(get_string "install_full_no_components")"
        read -n 1 -s -r -p "$(get_string "install_full_press_key")"
        exit 0
    fi

    # Defaults from the current installation (important when only Caddy is reinstalled:
    # a different port here would make Caddy proxy to nothing).
    ask_domain "install_full_enter_panel_domain" "$(env_value /opt/remnawave/.env PANEL_DOMAIN)"
    PANEL_DOMAIN="$REPLY"

    if [ "$REINSTALL_PANEL" = true ]; then
        ask_domain "install_full_enter_sub_domain" "$(env_value /opt/remnawave/.env SUB_PUBLIC_DOMAIN)"
        SUB_DOMAIN="$REPLY"
    fi

    panel_ask_port

    if ! check_docker; then
        install_docker
    fi
    install_components

    success "$(get_string "install_full_complete")"

    show_panel_info

    read -n 1 -s -r -p "$(get_string "install_full_press_key")"
    exit 0
}

main
