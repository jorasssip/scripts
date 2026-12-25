#!/bin/bash

source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/functions.sh"
source "/opt/remnasetup/scripts/common/languages.sh"

BACKUP_DIR="/opt/backups"
WORK_DIR="$BACKUP_DIR/restore_work"
DATE=$(date +%F_%H-%M-%S)
DB_VOLUME="remnawave-db-data"
REMWAVE_DIR="/opt/remnawave"
PANEL_CONTAINER="remnawave"
DB_CONTAINER="remnawave-db"

info "$(get_string "restore_start")"

# Documents (backup archives) the user sent or forwarded to the bot in CHAT_ID.
# getUpdates has no chat filter (the old ?chat_id= was ignored) and keeps updates for
# 24 hours; the old code looked at only 5 updates and joined all names into one line.
telegram_documents_json() {
    local bot_token=$1 chat_id=$2
    curl -fsS --max-time 30 "https://api.telegram.org/bot${bot_token}/getUpdates?limit=100" |
        jq -c --arg chat "$chat_id" '[.result[] | (.message // .channel_post) | select(. != null)
            | select((.chat.id | tostring) == $chat) | select(.document != null) | .document]'
}

get_telegram_backups() {
    local bot_token=$1 chat_id=$2
    telegram_documents_json "$bot_token" "$chat_id" 2>/dev/null |
        jq -r '.[].file_name // empty' |
        grep -E '^remnawave-backup-[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}\.7z$' |
        sort -u
}

download_telegram_backup() {
    local bot_token=$1 chat_id=$2 file_name=$3 file_id file_path
    file_id=$(telegram_documents_json "$bot_token" "$chat_id" 2>/dev/null |
        jq -r --arg name "$file_name" '[.[] | select(.file_name == $name)] | last | .file_id // empty')
    [ -n "$file_id" ] || return 1
    # Bot API can only download files up to 20 MB
    file_path=$(curl -fsS "https://api.telegram.org/bot${bot_token}/getFile?file_id=${file_id}" | jq -r '.result.file_path // empty')
    [ -n "$file_path" ] || return 1
    curl -fsS "https://api.telegram.org/file/bot${bot_token}/${file_path}" -o "$BACKUP_DIR/$file_name" || return 1
    [ -s "$BACKUP_DIR/$file_name" ]
}

# y = local, n = Telegram (the old code compared the answer with "telegram", so the
# Telegram branch was unreachable and "n" silently restored from local files)
while true; do
    question "$(get_string "restore_select_source")"
    if [[ "$REPLY" == "y" || "$REPLY" == "Y" ]]; then
        SOURCE="local"
        break
    elif [[ "$REPLY" == "n" || "$REPLY" == "N" ]]; then
        SOURCE="telegram"
        break
    else
        warn "$(get_string "restore_please_answer_yn")"
    fi
done

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

if [ "$SOURCE" = "telegram" ]; then
    if ! command -v jq &>/dev/null; then
        apt-get update -y >/dev/null && apt-get install -y jq >/dev/null || {
            error "jq is required for restoring from Telegram"
            exit 1
        }
    fi
    question_secret "$(get_string "restore_enter_bot_token")"
    BOT_TOKEN="$REPLY"
    
    question "$(get_string "restore_enter_chat_id")"
    CHAT_ID="$REPLY"
    
    while true; do
        info "$(get_string "restore_send_backup")"
        read -n 1 -s -r
        info "$(get_string "restore_getting_backups")"
        mapfile -t TG_BACKUPS < <(get_telegram_backups "$BOT_TOKEN" "$CHAT_ID")
        if [ ${#TG_BACKUPS[@]} -eq 0 ]; then
            warn "$(get_string "restore_no_backups")"
        else
            break
        fi
    done
    
    echo "$(get_string "restore_available_backups"):"
    for i in "${!TG_BACKUPS[@]}"; do
        echo "$((i+1)). ${TG_BACKUPS[$i]}"
    done
    
    while true; do
        question "$(get_string "restore_enter_backup_number")"
        if [[ "$REPLY" =~ ^[0-9]+$ ]] && (( REPLY >= 1 && REPLY <= ${#TG_BACKUPS[@]} )); then
            SELECTED_BACKUP="${TG_BACKUPS[$((REPLY-1))]}"
            info "$(get_string "restore_selected_backup" "$SELECTED_BACKUP")"
            break
        else
            warn "$(get_string "restore_invalid_choice")"
        fi
    done
    
    info "$(get_string "restore_downloading_archive")"
    if ! download_telegram_backup "$BOT_TOKEN" "$CHAT_ID" "$SELECTED_BACKUP"; then
        error "$(get_string "restore_download_failed")"
        read -n 1 -s -r -p "$(get_string "restore_press_key")"; exit 1
    fi
    ARCHIVE_PATH="$BACKUP_DIR/$SELECTED_BACKUP"
else
    mapfile -t ARCHIVES < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'remnawave-backup-*.7z' | sort)
    
    if [[ ${#ARCHIVES[@]} -eq 0 ]]; then
        info "$(get_string "restore_no_local_backups" "$BACKUP_DIR")"
        read -n 1 -s -r -p "$(get_string "restore_press_key_continue")"
        echo
        
        while true; do
            mapfile -t ARCHIVES < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'remnawave-backup-*.7z' | sort)
            if [[ ${#ARCHIVES[@]} -eq 0 ]]; then
                warn "$(get_string "restore_no_backups_found" "$BACKUP_DIR")"
                read -n 1 -s KEY
                if [[ "$KEY" == "n" || "$KEY" == "N" ]]; then
                    info "$(get_string "restore_exit")"
                    exit 0
                fi
            else
                break
            fi
        done
    fi
    
    echo "$(get_string "restore_available_local_backups"):"
    for i in "${!ARCHIVES[@]}"; do
        echo "$((i+1)). ${ARCHIVES[$i]}"
    done
    
    while true; do
        question "$(get_string "restore_enter_backup_number")"
        if [[ "$REPLY" =~ ^[0-9]+$ ]] && (( REPLY >= 1 && REPLY <= ${#ARCHIVES[@]} )); then
            ARCHIVE_PATH="${ARCHIVES[$((REPLY-1))]}"
            info "$(get_string "restore_selected_backup" "$ARCHIVE_PATH")"
            break
        else
            warn "$(get_string "restore_invalid_choice")"
        fi
    done
fi

while true; do
    question_secret "$(get_string "restore_enter_password")"
    PASSWORD="$REPLY"
    if [ ${#PASSWORD} -ge 8 ]; then
        break
    else
        warn "$(get_string "restore_password_short")"
    fi
done

if ! command -v docker &>/dev/null; then
    warn "$(get_string "restore_docker_not_found")"
    install_docker_engine || { error "Docker installation failed"; exit 1; }
    systemctl start docker
    systemctl enable docker
fi

if ! command -v 7z &>/dev/null; then
    warn "$(get_string "restore_7z_not_found")"
    apt-get install -y p7zip-full
fi

if [ ! -d "$REMWAVE_DIR" ]; then
    info "$(get_string "restore_creating_directory" "$REMWAVE_DIR")"
    mkdir -p "$REMWAVE_DIR"
fi

info "$(get_string "restore_checking_archive")"
TMP_RESTORE_DIR="$WORK_DIR/unpack"
# leftovers of an interrupted restore: 7z would ask about overwriting (invisibly, and hang),
# or an old dump could be picked instead of the chosen one
rm -rf "$WORK_DIR"
mkdir -p "$TMP_RESTORE_DIR"
7z x -y -p"$PASSWORD" "$ARCHIVE_PATH" -o"$TMP_RESTORE_DIR" >/dev/null 2>&1
if [ $? -ne 0 ]; then
    error "$(get_string "restore_invalid_password")"
    read -n 1 -s -r -p "$(get_string "restore_press_key")"; exit 1
fi

info "$(get_string "restore_restoring_configs")"

ENV_FILE=$(find "$TMP_RESTORE_DIR" -name ".env" -type f 2>/dev/null | head -n1)
COMPOSE_FILE=$(find "$TMP_RESTORE_DIR" -name "docker-compose.yml" -type f 2>/dev/null | head -n1)
SQL_DUMP_FILE=$(find "$TMP_RESTORE_DIR" -name "remnawave-db-*.sql.gz" -type f 2>/dev/null | head -n1)
LEGACY_DB_FILE=$(find "$TMP_RESTORE_DIR" -name "remnawave-db-backup-*.tar.gz" -type f 2>/dev/null | head -n1)

if [ -z "$ENV_FILE" ] || [ -z "$COMPOSE_FILE" ]; then
    error "$(get_string "restore_configs_not_found")"
    rm -rf "$WORK_DIR"
    read -n 1 -s -r -p "$(get_string "restore_press_key")"; exit 1
fi

if [ -z "$SQL_DUMP_FILE" ] && [ -z "$LEGACY_DB_FILE" ]; then
    error "$(get_string "restore_db_backup_not_found")"
    rm -rf "$WORK_DIR"
    read -n 1 -s -r -p "$(get_string "restore_press_key")"; exit 1
fi

info "$(get_string "restore_backup_before")"
RESERVE_ARCHIVE="remnawave-backup-before-restore-$DATE.7z"
RESERVE_TMP="$WORK_DIR/reserve"
mkdir -p "$RESERVE_TMP"

if [ -f "$REMWAVE_DIR/.env" ] && [ -f "$REMWAVE_DIR/docker-compose.yml" ]; then
    cp "$REMWAVE_DIR/.env" "$RESERVE_TMP/"
    cp "$REMWAVE_DIR/docker-compose.yml" "$RESERVE_TMP/"

    CURRENT_DB_USER=$(grep -E '^POSTGRES_USER=' "$REMWAVE_DIR/.env" | head -1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" | xargs)
    CURRENT_DB_USER=${CURRENT_DB_USER:-postgres}

    # The current database is deleted below, so the safety dump must really exist.
    RESERVE_OK=true
    if docker ps --format '{{.Names}}' | grep -qx "$DB_CONTAINER"; then
        docker exec "$DB_CONTAINER" pg_dumpall -c -U "$CURRENT_DB_USER" | gzip -9 > "$RESERVE_TMP/remnawave-db-$DATE.sql.gz"
        if [ "${PIPESTATUS[0]}" -ne 0 ] || [ ! -s "$RESERVE_TMP/remnawave-db-$DATE.sql.gz" ]; then
            RESERVE_OK=false
        fi
    elif docker volume inspect "$DB_VOLUME" >/dev/null 2>&1; then
        # database volume exists, but the container is not running: nothing can be dumped
        RESERVE_OK=false
    fi

    (cd "$RESERVE_TMP" && 7z a -t7z -m0=lzma2 -mx=9 -mfb=273 -md=64m -ms=on -mhe=on -p"$PASSWORD" "$BACKUP_DIR/$RESERVE_ARCHIVE" . >/dev/null 2>&1) || RESERVE_OK=false

    if [ "$RESERVE_OK" != true ]; then
        error "$(get_string "panel_db_dump_failed")"
        question "$(get_string "panel_db_dump_failed_continue")"
        if [[ "$REPLY" != "y" && "$REPLY" != "Y" ]]; then
            rm -rf "$WORK_DIR"
            exit 1
        fi
    fi

    if [ "$SOURCE" = "telegram" ] && [ -f "$BACKUP_DIR/$RESERVE_ARCHIVE" ]; then
        curl -F "chat_id=$CHAT_ID" \
             -F document=@"$BACKUP_DIR/$RESERVE_ARCHIVE" \
             "https://api.telegram.org/bot$BOT_TOKEN/sendDocument" >/dev/null 2>&1
    fi

    success "$(get_string "restore_backup_saved" "$BACKUP_DIR/$RESERVE_ARCHIVE")"
fi
rm -rf "$RESERVE_TMP"

if [ -d "$REMWAVE_DIR" ]; then
    info "$(get_string "restore_stopping_containers")"
    cd "$REMWAVE_DIR" && docker compose down 2>/dev/null
fi

info "$(get_string "restore_removing_old_data")"
docker volume rm "$DB_VOLUME" 2>/dev/null || true
rm -f "$REMWAVE_DIR/.env" "$REMWAVE_DIR/docker-compose.yml"

cp "$ENV_FILE" "$REMWAVE_DIR/"
cp "$COMPOSE_FILE" "$REMWAVE_DIR/"

NEW_DB_USER=$(grep -E '^POSTGRES_USER=' "$REMWAVE_DIR/.env" | head -1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" | xargs)
NEW_DB_USER=${NEW_DB_USER:-postgres}

if [ -n "$SQL_DUMP_FILE" ]; then
    info "$(get_string "restore_starting_database")"
    cd "$REMWAVE_DIR" && docker compose up -d $DB_CONTAINER

    info "$(get_string "restore_waiting_db")"
    DB_READY=false
    for _ in $(seq 1 60); do
        if docker exec "$DB_CONTAINER" pg_isready -U "$NEW_DB_USER" >/dev/null 2>&1; then
            DB_READY=true
            break
        fi
        sleep 2
    done

    if [ "$DB_READY" != true ]; then
        error "$(get_string "restore_db_not_ready")"
        rm -rf "$WORK_DIR"
        read -n 1 -s -r -p "$(get_string "restore_press_key")"; exit 1
    fi

    info "$(get_string "restore_restoring_database")"
    # psql exits 0 even when statements fail; keep the log and report errors instead of
    # deleting it together with WORK_DIR. (A few "role already exists" / "current user
    # cannot be dropped" errors from pg_dumpall -c are expected and harmless.)
    RESTORE_LOG="$BACKUP_DIR/restore-$DATE.log"
    gunzip -c "$SQL_DUMP_FILE" | docker exec -i "$DB_CONTAINER" psql -q -U "$NEW_DB_USER" -d postgres >/dev/null 2>"$RESTORE_LOG"
    if [ "${PIPESTATUS[1]}" -ne 0 ]; then
        error "$(get_string "restore_db_restore_error")"
        tail -n 20 "$RESTORE_LOG"
        rm -rf "$WORK_DIR"
        read -n 1 -s -r -p "$(get_string "restore_press_key")"; exit 1
    fi
    RESTORE_ERRORS=$(grep -c 'ERROR:' "$RESTORE_LOG" 2>/dev/null || true)
    if [ "${RESTORE_ERRORS:-0}" -gt 0 ]; then
        warn "psql reported $RESTORE_ERRORS error(s), see $RESTORE_LOG:"
        grep 'ERROR:' "$RESTORE_LOG" | sort | uniq -c | sort -rn | head -n 10
    else
        rm -f "$RESTORE_LOG"
    fi
else
    info "$(get_string "restore_starting_containers")"
    cd "$REMWAVE_DIR" && docker compose up -d
    sleep 10

    info "$(get_string "restore_stopping_containers_again")"
    docker compose down

    info "$(get_string "restore_clearing_database")"
    docker run --rm \
        -v ${DB_VOLUME}:/volume \
        alpine \
        sh -c "rm -rf /volume/*"

    info "$(get_string "restore_restoring_database")"
    LEGACY_DIR=$(dirname "$LEGACY_DB_FILE")
    LEGACY_NAME=$(basename "$LEGACY_DB_FILE")
    docker run --rm \
        -v ${DB_VOLUME}:/volume \
        -v "$LEGACY_DIR":/backup \
        alpine \
        tar xzf /backup/$LEGACY_NAME -C /volume
fi

info "$(get_string "restore_removing_temp")"
rm -rf "$WORK_DIR"

info "$(get_string "restore_starting_remnawave")"
cd "$REMWAVE_DIR" && docker compose up -d

success "$(get_string "restore_complete")"
read -n 1 -s -r -p "$(get_string "restore_press_key")"
exit 0 