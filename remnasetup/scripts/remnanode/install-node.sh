#!/bin/bash

source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/functions.sh"
source "/opt/remnasetup/scripts/common/languages.sh"
source "/opt/remnasetup/scripts/common/node.sh"

check_remnanode() {
    if [ -f "/opt/remnanode/docker-compose.yml" ]; then
        info "$(get_string "install_node_already_installed")"

        if [[ "$SKIP_REMNANODE" == "true" ]]; then
            info "SKIP_REMNANODE=true, exiting..."
            pause_press_key "$(get_string "install_node_press_key")"
            exit 0
        fi

        if [[ "$UPDATE_REMNANODE" == "true" || "$UPDATE_REMNANODE" == "y" || "$UPDATE_REMNANODE" == "Y" ]]; then
            info "UPDATE_REMNANODE=true, will update..."
            return 0
        fi

        if [[ "$UPDATE_REMNANODE" == "n" || "$UPDATE_REMNANODE" == "N" || "$UPDATE_REMNANODE" == "false" ]]; then
            info "UPDATE_REMNANODE=$UPDATE_REMNANODE, skipping..."
            pause_press_key "$(get_string "install_node_press_key")"
            exit 0
        fi

        if is_non_interactive; then
            info "Non-interactive mode: UPDATE_REMNANODE not set, defaulting to update."
            return 0
        fi

        while true; do
            question "$(get_string "install_node_update_settings")"
            REINSTALL="$REPLY"
            if [[ "$REINSTALL" == "y" || "$REINSTALL" == "Y" ]]; then
                return 0
            elif [[ "$REINSTALL" == "n" || "$REINSTALL" == "N" ]]; then
                info "$(get_string "install_node_already_installed")"
                pause_press_key "$(get_string "install_node_press_key")"
                exit 0
                return 1
            else
                warn "$(get_string "install_node_please_enter_yn")"
            fi
        done
    fi
    return 0
}

main() {
    check_remnanode

    if [[ -n "$NODE_PORT" ]]; then
        if is_valid_port "$NODE_PORT"; then
            info "NODE_PORT=$NODE_PORT"
        else
            error "$(get_string "install_node_port_must_be_number")"
            exit 1
        fi
    else
        if is_non_interactive; then
            NODE_PORT=3001
            info "Non-interactive mode: NODE_PORT defaulted to $NODE_PORT"
        else
            while true; do
                question "$(get_string "install_node_enter_app_port")"
                NODE_PORT="$REPLY"
                NODE_PORT=${NODE_PORT:-3001}
                if is_valid_port "$NODE_PORT"; then
                    break
                fi
                warn "$(get_string "install_node_port_must_be_number")"
            done
        fi
    fi

    if [[ -n "$SECRET_KEY" ]]; then
        info "SECRET_KEY=***"
    else
        if is_non_interactive; then
            error "SECRET_KEY environment variable is required in non-interactive mode."
            exit 1
        fi
        while true; do
            question "$(get_string "install_node_enter_ssl_cert")"
            SECRET_KEY="$REPLY"
            if [[ -n "$SECRET_KEY" ]]; then
                break
            fi
            warn "$(get_string "install_node_ssl_cert_empty")"
        done
    fi

    nas_substep docker
    if ! check_docker; then
        install_docker
    fi

    setup_logs_and_logrotate

    # Stop the running node only now that all input is collected (an aborted or failed
    # prompt must not leave the node down).
    if [ -f /opt/remnanode/docker-compose.yml ]; then
        (cd /opt/remnanode && docker compose down 2>/dev/null) || true
        rm -f /opt/remnanode/.env
    fi

    nas_substep node
    install_remnanode

    success "$(get_string "install_node_complete")"
    pause_press_key "$(get_string "install_node_press_key")"
    exit 0
}

main
