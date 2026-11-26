#!/bin/bash

source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/functions.sh"
source "/opt/remnasetup/scripts/common/languages.sh"

update_all() {
    info "$(get_string update_full_updating)"
    
    cd /opt/remnawave || { error "/opt/remnawave not found"; exit 1; }
    docker compose pull
    docker compose down
    docker compose up -d

    # the subscription page is optional
    if [ -f /opt/remnawave/subscription/docker-compose.yml ]; then
        cd /opt/remnawave/subscription || exit 1
        docker compose pull
        docker compose down
        docker compose up -d
    fi
    
    success "$(get_string update_full_complete)"
}

main() {
    update_all
    read -n 1 -s -r -p "$(get_string update_full_press_key)"
    exit 0
}

main
