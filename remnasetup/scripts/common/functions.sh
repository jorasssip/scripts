#!/bin/bash

source "/opt/remnasetup/scripts/common/colors.sh"
source "/opt/remnasetup/scripts/common/languages.sh"

info() {
    echo -e "${BOLD_CYAN}[INFO]${RESET} $1"
}

warn() {
    echo -e "${BOLD_YELLOW}[WARN]${RESET} $1"
}

error() {
    echo -e "${BOLD_RED}[ERROR]${RESET} $1"
}

success() {
    echo -e "${BOLD_GREEN}[SUCCESS]${RESET} $1"
}

menu() {
    echo -e "${BOLD_MAGENTA}$1${RESET}"
    read -p "$(echo -e "${BOLD_CYAN}$(get_string "select_menu_option"):${RESET}") " choice
    echo "$choice"
}

question() {
    # EOF (no terminal / non-interactive run without the needed variable) must not
    # turn every "ask until valid" loop into an endless loop.
    if ! read -r -p "$(echo -e "${BOLD_CYAN}$1${RESET}") " REPLY; then
        echo
        error "No input available (non-interactive run?). Pass the value via environment variables."
        exit 1
    fi
}

# Same as question, but the answer is not echoed (passwords, API tokens).
question_secret() {
    if ! read -r -s -p "$(echo -e "${BOLD_CYAN}$1${RESET}") " REPLY; then
        echo
        error "No input available (non-interactive run?). Pass the value via environment variables."
        exit 1
    fi
    echo
}

is_valid_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

# Persist sysctl settings in /etc/sysctl.d (Debian 13 / Ubuntu 26.04 no longer read
# /etc/sysctl.conf at boot). $1 = file name, rest = "key = value" lines.
write_sysctl_conf() {
    local file="/etc/sysctl.d/$1"
    shift
    command -v sysctl >/dev/null 2>&1 || apt-get install -y procps >/dev/null 2>&1 || true
    mkdir -p /etc/sysctl.d
    {
        echo "# Managed by RemnaSetup (github.com/jorasssip/scripts)"
        printf '%s\n' "$@"
    } > "$file"
    chmod 644 "$file"
    sysctl -q -p "$file" >/dev/null 2>&1 || true
}

# Every apt-get call of RemnaSetup waits for a busy apt (nightly updates on a fresh server)
# instead of failing. DPkg::Lock::Timeout does not cover the list lock of `update`: retry it.
apt-get() {
    local arg out rc=1 i
    for arg in "$@"; do [[ "$arg" == -* ]] || break; done
    if [[ "$arg" != update ]]; then
        command apt-get -o DPkg::Lock::Timeout=300 "$@"
        return
    fi
    for ((i = 0; i < 60; i++)); do
        out=$(LC_ALL=C command apt-get "$@" 2>&1)
        rc=$?
        [[ $rc -ne 0 && ( "$out" == *"Could not get lock"* || "$out" == *"Unable to lock"* ) ]] || break
        sleep 5
    done
    [[ -z "$out" ]] || printf '%s\n' "$out"
    return $rc
}

# Official Docker install script. Downloaded first: `curl | sh` reports success even when
# the download fails (sh runs an empty script).
install_docker_engine() {
    local script conf rc=1
    script=$(mktemp) && conf=$(mktemp) || return 1
    echo 'DPkg::Lock::Timeout "300";' > "$conf"
    chmod 644 "$conf"
    if curl -fsSL --retry 3 https://get.docker.com -o "$script" && [ -s "$script" ]; then
        APT_CONFIG="$conf" sh "$script" && command -v docker >/dev/null 2>&1 && rc=0
    fi
    rm -f "$script" "$conf"
    return $rc
}

ACME_HOOK="/usr/local/sbin/remnasetup-acme-hook"

# Install remnasetup-acme-hook and link it into certbot's renewal-hooks directories: every
# renewal of a standalone (HTTP-01) certificate then opens 80/tcp in ufw and stops nginx for
# the challenge, and undoes it afterwards — including certificates issued before this fix.
install_acme_hook() {
    install -m 755 /opt/remnasetup/scripts/common/acme-hook.sh "$ACME_HOOK" || return 1
    mkdir -p /etc/letsencrypt/renewal-hooks/pre /etc/letsencrypt/renewal-hooks/post
    printf '#!/bin/sh\nexec %s pre\n' "$ACME_HOOK" > /etc/letsencrypt/renewal-hooks/pre/remnasetup-acme
    printf '#!/bin/sh\nexec %s post\n' "$ACME_HOOK" > /etc/letsencrypt/renewal-hooks/post/remnasetup-acme
    chmod 755 /etc/letsencrypt/renewal-hooks/pre/remnasetup-acme /etc/letsencrypt/renewal-hooks/post/remnasetup-acme
}

ufw_is_active() {
    command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'
}

ufw_port80_allowed() {
    ufw status 2>/dev/null | grep -Eq '^80(/tcp)?[[:space:]]+ALLOW([[:space:]]+IN)?[[:space:]]+Anywhere'
}

# Caddy obtains and renews certificates on its own schedule via HTTP-01 (TLS-ALPN is not
# possible: 443 belongs to Xray), so with ufw active port 80 has to stay open.
ufw_allow_http_permanent() {
    ufw_is_active || return 0
    ufw_port80_allowed && return 0
    ufw allow 80/tcp comment 'HTTP (ACME / Caddy)' >/dev/null &&
        warn "ufw: 80/tcp opened permanently — Caddy needs it to issue and renew certificates (only ACME and a redirect are served there)"
}

# Fail early (with the culprit) if something other than nginx/caddy listens on port 80.
check_port80_free() {
    local users
    command -v ss >/dev/null 2>&1 || return 0
    users=$(ss -Hltnp 'sport = :80' 2>/dev/null | grep -oE 'users:\(\("[^"]+"' | cut -d'"' -f2 | sort -u | grep -vxE 'nginx|caddy' | paste -sd, -)
    if [[ -n "$users" ]]; then
        error "Port 80 is used by: $users — certbot standalone needs it. Stop that service or use DNS-01 (Cloudflare/Gcore)."
        return 1
    fi
}

# Renewal uses the hooks stored in /etc/letsencrypt/renewal/*.conf by `certbot certonly`
# (pre/post hooks for standalone, deploy hook for DNS-01) and the packaged certbot.timer.
# Older RemnaSetup versions added a weekly root cron job that stopped nginx and did not
# start it again when the renewal failed — remove it.
setup_certbot_auto_renewal() {
    install_acme_hook
    if crontab -u root -l 2>/dev/null | grep -q "/usr/bin/certbot renew"; then
        crontab -u root -l 2>/dev/null | grep -v "/usr/bin/certbot renew" | crontab -u root -
    fi
    if [ -d /run/systemd/system ] && systemctl list-unit-files certbot.timer >/dev/null 2>&1; then
        systemctl enable --now certbot.timer >/dev/null 2>&1 || true
    fi
}

# Remove lines previously appended to /etc/sysctl.conf by older RemnaSetup versions.
remove_legacy_sysctl_lines() {
    [ -f /etc/sysctl.conf ] || return 0
    local pattern
    for pattern in "$@"; do
        sed -i "\\|^${pattern}\$|d" /etc/sysctl.conf
    done
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

check_root() {
    if [ "$(id -u)" != "0" ]; then
        error "$(get_string "root_required")"
        exit 1
    fi
}

check_directory() {
    if [ ! -d "$1" ]; then
        error "$(get_string "directory_not_exist" "$1")"
        exit 1
    fi
}

check_file() {
    if [ ! -f "$1" ]; then
        error "$(get_string "file_not_exist" "$1")"
        exit 1
    fi
}

create_directory() {
    if [ ! -d "$1" ]; then
        mkdir -p "$1"
    fi
}

backup_file() {
    if [ -f "$1" ]; then
        cp "$1" "$1.bak"
    fi
}

restore_file() {
    if [ -f "$1.bak" ]; then
        mv "$1.bak" "$1"
    fi
}

detect_package_manager() {
    if command -v apt-get &> /dev/null; then
        echo "apt"
    elif command -v yum &> /dev/null; then
        echo "yum"
    elif command -v dnf &> /dev/null; then
        echo "dnf"
    elif command -v apk &> /dev/null; then
        echo "apk"
    else
        echo "unknown"
    fi
}

update_package_list() {
    local pm=$(detect_package_manager)
    case "$pm" in
        apt)
            apt-get update -y
            ;;
        yum)
            yum check-update -y || true
            ;;
        dnf)
            dnf check-update -y || true
            ;;
        apk)
            apk update
            ;;
        *)
            error "Unsupported package manager"
            return 1
            ;;
    esac
}

install_packages() {
    local pm=$(detect_package_manager)
    local packages="$@"
    
    case "$pm" in
        apt)
            apt-get install -y $packages
            ;;
        yum)
            yum install -y $packages
            ;;
        dnf)
            dnf install -y $packages
            ;;
        apk)
            apk add --no-cache $packages
            ;;
        *)
            error "Unsupported package manager"
            return 1
            ;;
    esac
}

ensure_package() {
    local package="$1"
    if command_exists "$package"; then
        return 0
    fi

    local install_name="$package"
    case "$package" in
        7z)
            local pm=$(detect_package_manager)
            if [ "$pm" = "apt" ]; then
                install_name="p7zip-full"
            else
                install_name="p7zip"
            fi
            ;;
    esac
    
    info "Installing $install_name..."
    update_package_list
    install_packages "$install_name"
}

is_non_interactive() {
    if [[ "$NON_INTERACTIVE" == "true" || "$NON_INTERACTIVE" == "1" ]]; then
        return 0
    fi
    if [[ "$CI" == "true" || "$CI" == "1" ]]; then
        return 0
    fi
    if [ ! -t 0 ]; then
        return 0
    fi
    return 1
}

# node-autosetup progress: the current sub-step of a node install (packages, docker, warp,
# bbr, site, node) for `node-autosetup --status`. Silent no-op outside node-autosetup.
nas_substep() {
    [[ -n "${NAS_SUBSTEP_FILE:-}" ]] && printf '%s\n' "$1" >"$NAS_SUBSTEP_FILE" 2>/dev/null
    return 0
}

pause_press_key() {
    local prompt="$1"
    if is_non_interactive; then
        return 0
    fi
    read -n 1 -s -r -p "$prompt"
    echo
}

export -f info
export -f warn
export -f error
export -f success
export -f menu
export -f setup_certbot_auto_renewal install_acme_hook ufw_is_active ufw_port80_allowed ufw_allow_http_permanent check_port80_free
export -f question
export -f question_secret
export -f is_valid_port
export -f write_sysctl_conf
export -f remove_legacy_sysctl_lines
export -f command_exists
export -f check_root
export -f check_directory
export -f check_file
export -f create_directory
export -f backup_file
export -f restore_file
export -f detect_package_manager
export -f update_package_list
export -f install_packages
export -f ensure_package
export -f is_non_interactive
export -f pause_press_key
export -f nas_substep
export -f apt-get install_docker_engine
