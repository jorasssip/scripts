#!/bin/bash

source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/functions.sh"
source "/opt/remnasetup/scripts/common/languages.sh"
source "/opt/remnasetup/scripts/common/node.sh"

check_nginx() {
    if command -v nginx >/dev/null 2>&1; then
        info "$(get_string "install_nginx_node_already_installed")"

        if [[ "$UPDATE_CONFIG" == "y" || "$UPDATE_CONFIG" == "Y" || "$UPDATE_CONFIG" == "true" ]]; then
            info "UPDATE_CONFIG=$UPDATE_CONFIG, will update..."
            return 0
        fi

        if [[ "$UPDATE_CONFIG" == "n" || "$UPDATE_CONFIG" == "N" || "$UPDATE_CONFIG" == "false" ]]; then
            info "UPDATE_CONFIG=$UPDATE_CONFIG, skipping..."
            pause_press_key "$(get_string "install_nginx_node_press_key")"
            exit 0
        fi

        if is_non_interactive; then
            info "Non-interactive mode: UPDATE_CONFIG not set, defaulting to update."
            return 0
        fi

        while true; do
            question "$(get_string "install_nginx_node_update_config")"
            UPDATE_CONFIG="$REPLY"
            if [[ "$UPDATE_CONFIG" == "y" || "$UPDATE_CONFIG" == "Y" ]]; then
                return 0
            elif [[ "$UPDATE_CONFIG" == "n" || "$UPDATE_CONFIG" == "N" ]]; then
                info "$(get_string "install_nginx_node_already_installed")"
                pause_press_key "$(get_string "install_nginx_node_press_key")"
                exit 0
                return 1
            else
                warn "$(get_string "install_nginx_node_please_enter_yn")"
            fi
        done
    fi
    return 0
}

main() {
    if ! check_nginx; then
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
            question "$(get_string "install_nginx_node_enter_domain")"
            DOMAIN="$REPLY"
            if [[ -n "$DOMAIN" ]]; then
                break
            fi
            warn "$(get_string "install_nginx_node_domain_empty")"
        done
    fi

    if [[ -n "$MONITOR_PORT" ]]; then
        if is_valid_port "$MONITOR_PORT"; then
            info "MONITOR_PORT=$MONITOR_PORT"
        else
            error "$(get_string "install_nginx_node_port_must_be_number")"
            exit 1
        fi
    else
        if is_non_interactive; then
            MONITOR_PORT=8443
            info "Non-interactive mode: MONITOR_PORT defaulted to $MONITOR_PORT"
        else
            while true; do
                question "$(get_string "install_nginx_node_enter_port")"
                MONITOR_PORT="$REPLY"
                MONITOR_PORT=${MONITOR_PORT:-8443}
                if is_valid_port "$MONITOR_PORT"; then
                    break
                fi
                warn "$(get_string "install_nginx_node_port_must_be_number")"
            done
        fi
    fi

    if [[ -n "$USE_PROXY_PROTOCOL" ]]; then
        if [[ "$USE_PROXY_PROTOCOL" == "y" || "$USE_PROXY_PROTOCOL" == "Y" || "$USE_PROXY_PROTOCOL" == "n" || "$USE_PROXY_PROTOCOL" == "N" ]]; then
            info "USE_PROXY_PROTOCOL=$USE_PROXY_PROTOCOL"
        else
            error "USE_PROXY_PROTOCOL must be y/n"
            exit 1
        fi
    else
        if is_non_interactive; then
            USE_PROXY_PROTOCOL="n"
            info "Non-interactive mode: USE_PROXY_PROTOCOL defaulted to n"
        else
            while true; do
                question "$(get_string "install_nginx_node_use_proxy_protocol")"
                USE_PROXY_PROTOCOL="$REPLY"
                if [[ "$USE_PROXY_PROTOCOL" == "y" || "$USE_PROXY_PROTOCOL" == "Y" || "$USE_PROXY_PROTOCOL" == "n" || "$USE_PROXY_PROTOCOL" == "N" ]]; then
                    break
                fi
                warn "$(get_string "install_nginx_node_please_enter_yn")"
            done
        fi
    fi

    if [[ -n "$CERT_METHOD" ]]; then
        if [[ "$CERT_METHOD" =~ ^[1-3]$ ]]; then
            info "CERT_METHOD=$CERT_METHOD"
        else
            error "$(get_string "install_nginx_node_cert_method_invalid")"
            exit 1
        fi
    else
        if is_non_interactive; then
            error "CERT_METHOD environment variable is required in non-interactive mode (1=Cloudflare, 2=HTTP-01, 3=Gcore)."
            exit 1
        fi
        echo ""
        info "$(get_string "install_nginx_node_cert_method_prompt")"
        echo -e "${BLUE}1. Cloudflare DNS-01 (wildcard) — $([ "$LANGUAGE" = en ] && echo "recommended: no port 80 needed" || echo "рекомендуется: порт 80 не нужен")${RESET}"
        echo -e "${BLUE}2. HTTP-01 / standalone — $([ "$LANGUAGE" = en ] && echo "80/tcp is opened in ufw only for the check" || echo "80/tcp в ufw открывается только на время проверки")${RESET}"
        echo -e "${BLUE}3. Gcore DNS-01 (wildcard)${RESET}"
        echo ""
        while true; do
            question "$(get_string "install_nginx_node_cert_method_choose")"
            CERT_METHOD="$REPLY"
            if [[ "$CERT_METHOD" =~ ^[1-3]$ ]]; then
                break
            fi
            warn "$(get_string "install_nginx_node_cert_method_invalid")"
        done
    fi

    stop_caddy_if_running

    if ! command -v nginx >/dev/null 2>&1; then
        install_nginx
    fi

    install_certbot

    get_certificates "$DOMAIN" "$CERT_METHOD"

    setup_certbot_renewal "$CERT_METHOD"

    setup_site

    update_nginx_config

    check_certbot_renewal "$CERT_METHOD"

    echo ""
    success "$(get_string "install_nginx_node_installation_complete")"

    echo ""
    if [[ "$USE_PROXY_PROTOCOL" == "y" || "$USE_PROXY_PROTOCOL" == "Y" ]]; then
        echo -e "${BOLD_CYAN}Xray Reality config:${RESET}"
        echo -e "${BLUE}  \"target\": \"127.0.0.1:$MONITOR_PORT\",${RESET}"
        echo -e "${BLUE}  \"xver\": 1${RESET}"
    else
        echo -e "${BOLD_CYAN}Xray Reality config:${RESET}"
        echo -e "${BLUE}  \"target\": \"127.0.0.1:$MONITOR_PORT\",${RESET}"
        echo -e "${BLUE}  \"xver\": 0${RESET}"
    fi
    echo ""

    pause_press_key "$(get_string "install_nginx_node_press_key")"
    exit 0
}

main
