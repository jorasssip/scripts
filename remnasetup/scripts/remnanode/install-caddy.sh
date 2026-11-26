#!/bin/bash

source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/functions.sh"
source "/opt/remnasetup/scripts/common/languages.sh"
source "/opt/remnasetup/scripts/common/node.sh"

check_caddy() {
    if command -v caddy >/dev/null 2>&1; then
        info "$(get_string "install_caddy_node_already_installed")"

        if [[ "$UPDATE_CONFIG" == "y" || "$UPDATE_CONFIG" == "Y" || "$UPDATE_CONFIG" == "true" ]]; then
            info "UPDATE_CONFIG=$UPDATE_CONFIG, will update..."
            return 0
        fi

        if [[ "$UPDATE_CONFIG" == "n" || "$UPDATE_CONFIG" == "N" || "$UPDATE_CONFIG" == "false" ]]; then
            info "UPDATE_CONFIG=$UPDATE_CONFIG, skipping..."
            pause_press_key "$(get_string "install_caddy_node_press_key")"
            exit 0
        fi

        if is_non_interactive; then
            info "Non-interactive mode: UPDATE_CONFIG not set, defaulting to update."
            return 0
        fi

        while true; do
            question "$(get_string "install_caddy_node_update_config")"
            UPDATE_CONFIG="$REPLY"
            if [[ "$UPDATE_CONFIG" == "y" || "$UPDATE_CONFIG" == "Y" ]]; then
                return 0
            elif [[ "$UPDATE_CONFIG" == "n" || "$UPDATE_CONFIG" == "N" ]]; then
                info "$(get_string "install_caddy_node_already_installed")"
                pause_press_key "$(get_string "install_caddy_node_press_key")"
                exit 0
                return 1
            else
                warn "$(get_string "install_caddy_node_please_enter_yn")"
            fi
        done
    fi
    return 0
}

main() {
    if ! check_caddy; then
        return 1
    fi

    if [[ -n "$DOMAIN" ]]; then
        info "DOMAIN=$DOMAIN"
    else
        if is_non_interactive; then
            error "DOMAIN environment variable is required in non-interactive mode."
            exit 1
        fi
        while true; do
            question "$(get_string "install_caddy_node_enter_domain")"
            DOMAIN="$REPLY"
            if [[ -n "$DOMAIN" ]]; then
                break
            fi
            warn "$(get_string "install_caddy_node_domain_empty")"
        done
    fi

    if [[ -n "$MONITOR_PORT" ]]; then
        if is_valid_port "$MONITOR_PORT"; then
            info "MONITOR_PORT=$MONITOR_PORT"
        else
            error "$(get_string "install_caddy_node_port_must_be_number")"
            exit 1
        fi
    else
        if is_non_interactive; then
            MONITOR_PORT=8443
            info "Non-interactive mode: MONITOR_PORT defaulted to $MONITOR_PORT"
        else
            while true; do
                question "$(get_string "install_caddy_node_enter_port")"
                MONITOR_PORT="$REPLY"
                MONITOR_PORT=${MONITOR_PORT:-8443}
                if is_valid_port "$MONITOR_PORT"; then
                    break
                fi
                warn "$(get_string "install_caddy_node_port_must_be_number")"
            done
        fi
    fi

    if ! command -v caddy >/dev/null 2>&1; then
        install_caddy
        setup_site
    fi

    update_caddy_config

    success "$(get_string "install_caddy_node_installation_complete")"
    pause_press_key "$(get_string "install_caddy_node_press_key")"
    exit 0
}

main
