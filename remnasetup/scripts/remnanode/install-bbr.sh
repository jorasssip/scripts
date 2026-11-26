#!/bin/bash

source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/functions.sh"
source "/opt/remnasetup/scripts/common/languages.sh"
source "/opt/remnasetup/scripts/common/node.sh"

check_bbr() {
    if sysctl net.ipv4.tcp_congestion_control | grep -q "bbr"; then
        info "$(get_string "install_bbr_already_configured")"
        pause_press_key "$(get_string "install_bbr_press_key")"
        exit 0
        return 1
    fi
    return 0
}

main() {
    if ! check_bbr; then
        return 0
    fi

    install_bbr
    pause_press_key "$(get_string "install_bbr_press_key")"
    exit 0
}

main
