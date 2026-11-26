#!/bin/bash

source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/functions.sh"
source "/opt/remnasetup/scripts/common/languages.sh"
source "/opt/remnasetup/scripts/common/warp.sh"

RESTORE_DNS_REQUIRED=false

trap restore_dns EXIT

check_warp_native() {
    if command -v wgcf >/dev/null 2>&1 && [ -f "/etc/wireguard/warp.conf" ]; then
        info "$(get_string "warp_native_already_installed")"

        if [[ "$RECONFIGURE" == "y" || "$RECONFIGURE" == "Y" || "$RECONFIGURE" == "true" ]]; then
            info "RECONFIGURE=$RECONFIGURE, will reinstall..."
            return 0
        fi

        if [[ "$RECONFIGURE" == "n" || "$RECONFIGURE" == "N" || "$RECONFIGURE" == "false" ]]; then
            info "RECONFIGURE=$RECONFIGURE, skipping..."
            pause_press_key "$(get_string "warp_native_press_key")"
            exit 0
        fi

        if is_non_interactive; then
            info "Non-interactive mode: RECONFIGURE not set, skipping reinstall."
            pause_press_key "$(get_string "warp_native_press_key")"
            exit 0
        fi

        while true; do
            question "$(get_string "warp_native_reconfigure")"
            RECONFIGURE="$REPLY"
            if [[ "$RECONFIGURE" == "y" || "$RECONFIGURE" == "Y" ]]; then
                return 0
            elif [[ "$RECONFIGURE" == "n" || "$RECONFIGURE" == "N" ]]; then
                info "$(get_string "warp_native_skip_installation")"
                pause_press_key "$(get_string "warp_native_press_key")"
                exit 0
            else
                warn "$(get_string "warp_native_please_enter_yn")"
            fi
        done
    fi
    return 0
}

main() {
    if ! check_warp_native; then
        return 0
    fi

    if command -v wgcf >/dev/null 2>&1 && [ -f "/etc/wireguard/warp.conf" ]; then
        uninstall_warp_native
        echo ""
    fi

    install_warp_native
    pause_press_key "$(get_string "warp_native_press_key")"
    exit 0
}

main
