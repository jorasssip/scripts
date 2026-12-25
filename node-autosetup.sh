#!/usr/bin/env bash
#
# node-autosetup.sh — unattended node setup in one SSH command:
#   swapfile → IPv6 off → primary IPv4 (netplan) → Remnanode via RemnaSetup.
#
# Author:  jorasssip — https://github.com/jorasssip/scripts
# License: MIT (see LICENSE).
#
# All values (including secrets) are passed as a KEY=VALUE config on STDIN — never in
# the URL or on the command line, so they do not show up in `ps`, shell history,
# auth.log/journald or GitHub logs. Full description: docs/node-autosetup.md
#
# Usage:
#   bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/<REF>/node-autosetup.sh) --stdin --detach < config
#   node-autosetup --status          # after the first --detach run
#   node-autosetup --log [N]
#   node-autosetup --help

set -Euo pipefail

# Everything lives in functions: --detach saves a copy of the script with `declare -f`,
# which works even when the script was started as `bash <(curl ...)`.

nas_globals() {
    NAS_VERSION="1.1.1"
    REPO="jorasssip/scripts"
    UNIT="node-autosetup"
    BIN="/usr/local/sbin/node-autosetup"
    RUN_DIR="/run/node-autosetup" # tmpfs: the saved config never touches the disk
    CONFIG_FILE="$RUN_DIR/config"
    STATE_DIR="/var/lib/node-autosetup"
    STATUS_FILE="$STATE_DIR/status"
    SUBSTEP_FILE="$STATE_DIR/substep" # written by RemnaSetup (nas_substep) during the node step
    LOG_FILE="/var/log/node-autosetup.log"
    LOCK_FILE="/run/lock/node-autosetup.lock"
    MAX_CONFIG_BYTES=65536

    # key -> default value (an empty value in the config also means "default")
    declare -gA DEFAULTS=(
        [SWAP]=no [SWAP_SIZE]=2047 [SWAPPINESS]=10
        [DISABLE_IPV6]=no
        [PRIMARY_IPV4]="" [NETPLAN_DISABLE_CLOUD_INIT]=yes
        [NODE_MODE]=full [SECRET_KEY]="" [NODE_PORT]=3001
        [DOMAIN]="" [MONITOR_PORT]=8443 [WEBSERVER]=caddy [PROXY_PROTOCOL]=no
        [CERT_METHOD]="" [CF_API_KEY]="" [CF_EMAIL]="" [LE_EMAIL]="" [GCORE_API_KEY]=""
        [INSTALL_WARP]=no [BBR]=yes [UPDATE_REMNANODE]=no
        [KEEP_SECRET_KEY]=no [KEEP_DNS_TOKEN]=no
        [LANGUAGE]=ru [SCRIPTS_REF]=main
        [RUN_ID]="" [TIMEOUT_MIN]=60
    )
    # values that are masked in the log and never printed
    SECRET_KEYS=(SECRET_KEY CF_API_KEY GCORE_API_KEY CF_EMAIL LE_EMAIL)

    declare -gA CFG=()
    STEPS=() DONE_STEPS=() SUBSTEPS=()
    CHECK_FAIL=0 CHECK_OUT=0 EXISTING_NODE=no
    LOCAL_DIR="" WORK_DIR="" MASK_VALUES="" MASK_PID=""
    DETACHED=0 STARTED_AT="" CURRENT_STEP="-"
}

# ---------- output ----------

nas_info() { printf '==> %s\n' "$*"; }
nas_ok()   { printf '[ok] %s\n' "$*"; }
nas_warn() { printf '[!] %s\n' "$*" >&2; }
nas_die()  { printf '[x] %s\n' "$1" >&2; exit "${2:-1}"; }

nas_usage() {
    cat <<'EOF'
Usage: node-autosetup.sh MODE [options]

Unattended node setup: swapfile -> IPv6 off -> primary IPv4 (netplan) -> Remnanode.
Settings are read as KEY=VALUE lines from STDIN or a file, never from arguments.

Modes:
  --stdin            Read the config from STDIN (until EOF)
  --config FILE      Read the config from FILE (the file is left as is)
  --status           Print the state of the last run (key=value lines)
  --log [N]          Print the last N lines of the log (default 100)
  -h, --help         Show this help

Options for --stdin / --config:
  --detach           Validate, then run in the background as systemd unit
                     "node-autosetup" (survives an SSH disconnect) and return at once.
                     Without it the setup runs in the foreground.
  --check            Only validate the config and the server, change nothing
  --local DIR        Take swapfile.sh, ipv6.sh, ... from DIR instead of GitHub

Exit codes: 0 ok, 1 setup failed, 2 invalid config/usage or a failed check, 3 already running.
--check prints one line per check: check.<name>=ok|warn|fail <text>, then existing_node=yes|no.

Config keys (defaults in brackets):
  SWAP=yes|no [no]               SWAP_SIZE=MB [2047]   SWAPPINESS=0-200 [10]
  DISABLE_IPV6=yes|no [no]
  PRIMARY_IPV4=IPv4 []           NETPLAN_DISABLE_CLOUD_INIT=yes|no [yes]
  NODE_MODE=full|node|none [full]
  SECRET_KEY=...                 NODE_PORT=port [3001]
  DOMAIN=...                     MONITOR_PORT=port [8443]
  WEBSERVER=caddy|nginx [caddy]  PROXY_PROTOCOL=yes|no [no]
  CERT_METHOD=cloudflare|http|gcore   (nginx only)
  CF_API_KEY, CF_EMAIL | LE_EMAIL | GCORE_API_KEY, LE_EMAIL
  INSTALL_WARP=yes|no [no]       BBR=yes|no [yes]      UPDATE_REMNANODE=yes|no [no]
  KEEP_SECRET_KEY=yes|no [no]    keep the SECRET_KEY of the installed node (SECRET_KEY empty)
  KEEP_DNS_TOKEN=yes|no [no]     keep the Cloudflare/Gcore token in /root/.secrets/certbot
  LANGUAGE=ru|en [ru]            SCRIPTS_REF=branch|tag|commit [main]
  RUN_ID=id []                   caller's run id, echoed as run_id= in --status
  TIMEOUT_MIN=10-240 [60]        --detach: the unit is stopped after this many minutes

Details: https://github.com/jorasssip/scripts/blob/main/docs/node-autosetup.md
EOF
}

# ---------- config parsing / validation ----------

# Parse KEY=VALUE text into CFG. The text is never sourced or evaluated. Error messages
# name the line and the key only — never the value (it may be a secret).
nas_parse_config() {
    local text="$1" line key val n=0 rc=0
    local -A seen=()
    for key in "${!DEFAULTS[@]}"; do CFG[$key]="${DEFAULTS[$key]}"; done

    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
        if [[ ! $line =~ ^[[:space:]]*([A-Za-z0-9_]+)[[:space:]]*=(.*)$ ]]; then
            nas_warn "config line $n: expected KEY=VALUE"
            rc=1
            continue
        fi
        key="${BASH_REMATCH[1]^^}" val="${BASH_REMATCH[2]}"
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        if [[ -z ${DEFAULTS[$key]+x} ]]; then
            nas_warn "config line $n: unknown key $key"
            rc=1
            continue
        fi
        if [[ -n ${seen[$key]:-} ]]; then
            nas_warn "config line $n: duplicate key $key"
            rc=1
            continue
        fi
        seen[$key]=1
        [[ -n $val ]] && CFG[$key]="$val"
    done <<<"$text"
    return "$rc"
}

nas_bool() {
    case "${1,,}" in
        yes | y | true | 1 | on) echo yes ;;
        no | n | false | 0 | off) echo no ;;
        *) return 1 ;;
    esac
}

nas_yn() { [[ $1 == yes ]] && echo y || echo n; }

nas_valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$1 <= 65535)); }

nas_valid_ipv4() {
    local o
    [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do
        [[ $o =~ ^(0|[1-9][0-9]*)$ ]] && ((o <= 255)) || return 1
    done
    [[ $1 != 0.* && $1 != 127.* && $1 != 255.255.255.255 ]]
}

nas_valid_email() { [[ $1 =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; }

# Check and normalise CFG. Prints every problem, returns 1 if there was any.
nas_validate() {
    local e=() k v
    for k in SWAP DISABLE_IPV6 NETPLAN_DISABLE_CLOUD_INIT PROXY_PROTOCOL INSTALL_WARP BBR UPDATE_REMNANODE KEEP_SECRET_KEY KEEP_DNS_TOKEN; do
        if v=$(nas_bool "${CFG[$k]}"); then CFG[$k]="$v"; else e+=("$k: expected yes or no"); fi
    done

    [[ ${CFG[SWAP_SIZE]} =~ ^[1-9][0-9]{0,6}[MmGg]?$ ]] || e+=("SWAP_SIZE: MB (e.g. 2047) or with M/G suffix")
    [[ ${CFG[SWAPPINESS]} =~ ^[0-9]{1,3}$ ]] && ((10#${CFG[SWAPPINESS]} <= 200)) || e+=("SWAPPINESS: 0-200")
    [[ -z ${CFG[PRIMARY_IPV4]} ]] || nas_valid_ipv4 "${CFG[PRIMARY_IPV4]}" ||
        e+=("PRIMARY_IPV4: a single IPv4 address without prefix, e.g. 203.0.113.20")

    CFG[NODE_MODE]="${CFG[NODE_MODE],,}"
    [[ ${CFG[NODE_MODE]} =~ ^(full|node|none)$ ]] || e+=("NODE_MODE: full, node or none")
    CFG[LANGUAGE]="${CFG[LANGUAGE],,}"
    [[ ${CFG[LANGUAGE]} =~ ^(ru|en)$ ]] || e+=("LANGUAGE: ru or en")
    [[ ${CFG[SCRIPTS_REF]} =~ ^[A-Za-z0-9._/-]+$ && ${CFG[SCRIPTS_REF]} != *..* ]] ||
        e+=("SCRIPTS_REF: branch, tag or commit (A-Z a-z 0-9 . _ / -)")
    [[ -z ${CFG[RUN_ID]} || ${CFG[RUN_ID]} =~ ^[A-Za-z0-9-]{8,64}$ ]] || e+=("RUN_ID: 8-64 characters A-Z a-z 0-9 -")
    [[ ${CFG[TIMEOUT_MIN]} =~ ^[0-9]{2,3}$ ]] && ((10#${CFG[TIMEOUT_MIN]} >= 10 && 10#${CFG[TIMEOUT_MIN]} <= 240)) ||
        e+=("TIMEOUT_MIN: 10-240 minutes")

    if [[ ${CFG[NODE_MODE]} != none ]]; then
        # base64 / hex / JWT alphabet: also guarantees the value is safe inside the
        # double-quoted YAML string of docker-compose.yml
        if [[ ${CFG[KEEP_SECRET_KEY]} == yes ]]; then
            [[ -z ${CFG[SECRET_KEY]} ]] || e+=("SECRET_KEY: must be empty with KEEP_SECRET_KEY=yes")
        elif [[ -z ${CFG[SECRET_KEY]} ]]; then
            e+=("SECRET_KEY: required (Remnawave panel -> Nodes -> the node's secret key)")
        elif [[ ! ${CFG[SECRET_KEY]} =~ ^[A-Za-z0-9+/=._-]{16,}$ ]]; then
            e+=("SECRET_KEY: unexpected format (allowed: A-Z a-z 0-9 + / = . _ -, 16+ chars)")
        fi
        nas_valid_port "${CFG[NODE_PORT]}" || e+=("NODE_PORT: port 1-65535")
    fi

    if [[ ${CFG[NODE_MODE]} == full ]]; then
        CFG[DOMAIN]="${CFG[DOMAIN],,}"
        [[ ${CFG[DOMAIN]} =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] ||
            e+=("DOMAIN: required for NODE_MODE=full, e.g. nl.example.com")
        CFG[WEBSERVER]="${CFG[WEBSERVER],,}"
        [[ ${CFG[WEBSERVER]} =~ ^(caddy|nginx)$ ]] || e+=("WEBSERVER: caddy or nginx")
        if ! nas_valid_port "${CFG[MONITOR_PORT]}" || [[ ${CFG[MONITOR_PORT]} == 80 || ${CFG[MONITOR_PORT]} == 443 ]]; then
            e+=("MONITOR_PORT: port 1-65535 except 80 and 443")
        fi
        [[ ${CFG[NODE_PORT]} != "${CFG[MONITOR_PORT]}" ]] || e+=("NODE_PORT must differ from MONITOR_PORT")
        [[ ${CFG[NODE_PORT]} != 443 ]] || e+=("NODE_PORT: 443 is taken by Xray")

        if [[ ${CFG[WEBSERVER]} == nginx ]]; then
            case "${CFG[CERT_METHOD],,}" in
                1 | cloudflare | cf) CFG[CERT_METHOD]=1 ;;
                2 | http | http-01 | standalone) CFG[CERT_METHOD]=2 ;;
                3 | gcore) CFG[CERT_METHOD]=3 ;;
                "") e+=("CERT_METHOD: required for WEBSERVER=nginx (cloudflare, http or gcore)") ;;
                *) e+=("CERT_METHOD: cloudflare, http or gcore") ;;
            esac
            case "${CFG[CERT_METHOD]}" in
                1)
                    if [[ ${CFG[KEEP_DNS_TOKEN]} == yes ]]; then
                        [[ -z ${CFG[CF_API_KEY]} ]] || e+=("CF_API_KEY: must be empty with KEEP_DNS_TOKEN=yes")
                    else
                        [[ ${CFG[CF_API_KEY]} =~ ^[A-Za-z0-9_-]{20,}$ ]] ||
                            e+=("CF_API_KEY: required for CERT_METHOD=cloudflare (API token or Global API key)")
                    fi
                    nas_valid_email "${CFG[CF_EMAIL]}" || e+=("CF_EMAIL: required for CERT_METHOD=cloudflare")
                    ;;
                2)
                    nas_valid_email "${CFG[LE_EMAIL]}" || e+=("LE_EMAIL: required for CERT_METHOD=http")
                    ;;
                3)
                    if [[ ${CFG[KEEP_DNS_TOKEN]} == yes ]]; then
                        [[ -z ${CFG[GCORE_API_KEY]} ]] || e+=("GCORE_API_KEY: must be empty with KEEP_DNS_TOKEN=yes")
                    else
                        [[ ${CFG[GCORE_API_KEY]} =~ ^[A-Za-z0-9\$_.:+/=-]{8,}$ ]] ||
                            e+=("GCORE_API_KEY: required for CERT_METHOD=gcore")
                    fi
                    nas_valid_email "${CFG[LE_EMAIL]}" || e+=("LE_EMAIL: required for CERT_METHOD=gcore")
                    ;;
            esac
        fi
    fi

    nas_plan_steps
    ((${#STEPS[@]} > 0)) || e+=("nothing to do: SWAP=no, DISABLE_IPV6=no, no PRIMARY_IPV4, NODE_MODE=none")

    if ((${#e[@]})); then
        for v in "${e[@]}"; do nas_warn "config: $v"; done
        return 1
    fi
}

nas_plan_steps() {
    STEPS=() SUBSTEPS=()
    [[ ${CFG[SWAP]} == yes ]] && STEPS+=(swap)
    [[ ${CFG[DISABLE_IPV6]} == yes ]] && STEPS+=(ipv6)
    [[ -n ${CFG[PRIMARY_IPV4]} ]] && STEPS+=(netplan)
    [[ ${CFG[NODE_MODE]} != none ]] && STEPS+=(node)
    # sub-steps of "node", in the order RemnaSetup reports them through nas_substep
    case "${CFG[NODE_MODE]}" in
        full)
            SUBSTEPS=(packages docker)
            [[ ${CFG[INSTALL_WARP]} == yes ]] && SUBSTEPS+=(warp)
            [[ ${CFG[BBR]} == yes ]] && SUBSTEPS+=(bbr)
            SUBSTEPS+=(site node)
            ;;
        node) SUBSTEPS=(docker node) ;;
    esac
    return 0
}

# ---------- server checks (read-only) ----------

# One result: with --check it is printed as check.<name>=<ok|warn|fail> <text> (stdout, for
# programs); otherwise only problems are printed (stderr). Any fail -> exit 2 before changes.
nas_check() { # name status text
    local name="$1" st="$2" text="${3//[$'\n\r']/ }"
    [[ $st == fail ]] && CHECK_FAIL=1
    if ((CHECK_OUT)); then
        printf 'check.%s=%s %s\n' "$name" "$st" "$text"
    elif [[ $st != ok ]]; then
        printf '[%s] %s: %s\n' "$([[ $st == fail ]] && echo x || echo !)" "$name" "$text" >&2
    fi
}

nas_detect_container() {
    local virt=""
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        virt=$(systemd-detect-virt --container 2>/dev/null || true)
        [[ $virt == none ]] && virt=""
    fi
    if [[ -z $virt ]]; then
        if [[ -f /proc/user_beancounters ]]; then virt=openvz
        elif [[ -f /.dockerenv ]]; then virt=docker
        elif [[ -f /run/.containerenv ]]; then virt=podman
        fi
    fi
    echo "$virt"
}

# Established sessions to the local SSH port(s) over real IPv6 (v4-mapped ones are ignored).
nas_ssh_ipv6_sessions() {
    [[ -r /proc/net/tcp6 ]] || { echo 0; return; }
    local p ports="" hex=""
    command -v sshd >/dev/null 2>&1 && ports=$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }' | sort -un | tr '\n' ' ')
    for p in ${ports:-22}; do hex+=$(printf '%04X ' "$p"); done
    awk -v ports="$hex" '
        BEGIN { n = split(ports, a, " "); for (i = 1; i <= n; i++) want[a[i]] = 1 }
        NR > 1 && $4 == "01" {
            split($2, l, ":"); split($3, r, ":")
            if ((l[2] in want) && substr(r[1], 1, 24) != "0000000000000000FFFF0000") c++
        }
        END { print c + 0 }' /proc/net/tcp6
}

nas_local_ipv4s() { ip -4 -o addr show 2>/dev/null | awk '{ split($4, a, "/"); print a[1] }'; }

# Name of the process listening on a TCP port (empty = free). Needs root for -p.
nas_port_owner() {
    ss -Hltnp "sport = :$1" 2>/dev/null | head -n1 | sed -n 's/.*users:(("\([^"]*\)".*/\1/p;t;s/.*/?/p'
}

# The secret of the installed node: docker-compose.yml (RemnaSetup) or .env (older installs).
nas_installed_secret_key() {
    local f v
    for f in /opt/remnanode/docker-compose.yml /opt/remnanode/.env; do
        [[ -r $f ]] || continue
        v=$(sed -n -E 's/^[[:space:]]*-?[[:space:]]*SECRET_KEY[[:space:]]*[=:][[:space:]]*//p' "$f" | head -n1)
        v="${v%$'\r'}" v="${v%\"}" v="${v#\"}" v="${v%\'}" v="${v#\'}"
        [[ -n $v ]] && { printf '%s' "$v"; return 0; }
    done
    return 1
}

nas_ini_value() { # file key -> value, returns 1 when the key is missing
    local v
    [[ -r $1 ]] || return 1
    v=$(sed -n -E "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" "$1" | head -n1 | tr -d '\r')
    [[ -n $v ]] && printf '%s' "$v"
}

# KEEP_*: read the current secret on the server; it never leaves the server.
nas_resolve_kept() {
    local v
    if [[ ${CFG[NODE_MODE]} != none && ${CFG[KEEP_SECRET_KEY]} == yes ]]; then
        if v=$(nas_installed_secret_key) && [[ $v =~ ^[A-Za-z0-9+/=._-]{16,}$ ]]; then
            CFG[SECRET_KEY]="$v" CFG[KEEP_SECRET_KEY]=no
            nas_check keep_secret ok "SECRET_KEY of the installed node will be kept"
        else
            nas_check keep_secret fail "KEEP_SECRET_KEY: no valid SECRET_KEY in /opt/remnanode (docker-compose.yml or .env)"
        fi
    fi
    if [[ ${CFG[NODE_MODE]} == full && ${CFG[WEBSERVER]} == nginx && ${CFG[KEEP_DNS_TOKEN]} == yes ]]; then
        case "${CFG[CERT_METHOD]}" in
            1)
                v=$(nas_ini_value /root/.secrets/certbot/cloudflare.ini dns_cloudflare_api_token) ||
                    v=$(nas_ini_value /root/.secrets/certbot/cloudflare.ini dns_cloudflare_api_key) || true
                if [[ $v =~ ^[A-Za-z0-9_-]{20,}$ ]]; then
                    CFG[CF_API_KEY]="$v" CFG[KEEP_DNS_TOKEN]=no
                    nas_check keep_dns ok "Cloudflare token from /root/.secrets/certbot will be kept"
                else
                    nas_check keep_dns fail "KEEP_DNS_TOKEN: no Cloudflare token in /root/.secrets/certbot/cloudflare.ini"
                fi
                ;;
            3)
                v=$(nas_ini_value /root/.secrets/certbot/gcore.ini dns_gcore_apitoken) || true
                if [[ $v =~ ^[A-Za-z0-9\$_.:+/=-]{8,}$ ]]; then
                    CFG[GCORE_API_KEY]="$v" CFG[KEEP_DNS_TOKEN]=no
                    nas_check keep_dns ok "Gcore token from /root/.secrets/certbot will be kept"
                else
                    nas_check keep_dns fail "KEEP_DNS_TOKEN: no Gcore token in /root/.secrets/certbot/gcore.ini"
                fi
                ;;
            *) CFG[KEEP_DNS_TOKEN]=no ;;
        esac
    else
        CFG[KEEP_DNS_TOKEN]=no
    fi
}

# Read-only checks before any change. detach=1 also requires systemd.
nas_preflight() {
    local detach="${1:-0}" virt free_mb ips a dns owner p ok_owner
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        nas_check root fail "run as root (or via sudo)"
        return
    fi
    if [[ -f /etc/debian_version ]] && command -v apt-get >/dev/null 2>&1; then
        nas_check os ok "$( . /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Debian/Ubuntu}")"
    else
        nas_check os fail "only Debian/Ubuntu are supported"
    fi
    if [[ -d /run/systemd/system ]] && command -v systemd-run >/dev/null 2>&1; then
        nas_check systemd ok "systemd-run available"
        if nas_unit_active; then
            nas_check running fail "already running (unit $UNIT, run_id=$(nas_status_value run_id))"
        fi
    else
        nas_check systemd "$( ((detach)) && echo fail || echo warn)" "no systemd: --detach is not possible"
    fi

    virt=$(nas_detect_container)
    if [[ ${CFG[SWAP]} == yes ]]; then
        if [[ -n $virt ]]; then
            nas_check swap fail "container ($virt): swap is managed by the host, set SWAP=no"
        else
            nas_check swap ok "not a container"
        fi
    fi
    if [[ ${CFG[DISABLE_IPV6]} == yes ]]; then
        if ! awk 'NR > 1 && $2 == "00000000" { f = 1 } END { exit !f }' /proc/net/route 2>/dev/null; then
            nas_check ipv6 fail "no IPv4 default route: disabling IPv6 would cut the server off"
        elif (($(nas_ssh_ipv6_sessions) > 0)); then
            nas_check ipv6 fail "an SSH session is connected over IPv6: connect over IPv4"
        else
            nas_check ipv6 ok "IPv4 default route present, no SSH over IPv6"
        fi
    fi
    if [[ -n ${CFG[PRIMARY_IPV4]} ]]; then
        if ! command -v netplan >/dev/null 2>&1; then
            nas_check netplan fail "PRIMARY_IPV4 needs netplan (Ubuntu); this server has no netplan"
        elif ! nas_local_ipv4s | grep -qxF "${CFG[PRIMARY_IPV4]}"; then
            # normal case: netplan-primary-ip.sh adds the address itself (and rolls back on failure)
            nas_check netplan warn "${CFG[PRIMARY_IPV4]} is not on an interface yet and will be added; the provider must have issued it to this server"
        else
            nas_check netplan ok "${CFG[PRIMARY_IPV4]} is assigned"
        fi
    fi

    if [[ ${CFG[NODE_MODE]} != none ]]; then
        free_mb=$(df -Pm / 2>/dev/null | awk 'NR == 2 { print $4 }')
        if [[ -z $free_mb ]]; then
            nas_check disk warn "free space unknown"
        elif ((free_mb < 3072)); then
            nas_check disk fail "${free_mb} MB free on /, at least 3 GB needed (Docker images)"
        elif ((free_mb < 5120)); then
            nas_check disk warn "${free_mb} MB free on /"
        else
            nas_check disk ok "${free_mb} MB free on /"
        fi
        if [[ -f /opt/remnanode/docker-compose.yml ]] || docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx remnanode; then
            EXISTING_NODE=yes
            if [[ ${CFG[UPDATE_REMNANODE]} == yes ]]; then
                nas_check existing_node warn "a node is installed and will be reinstalled (short outage for clients)"
            else
                nas_check existing_node warn "a node is installed and will be kept (UPDATE_REMNANODE=no)"
            fi
        else
            nas_check existing_node ok "no node installed"
        fi
        nas_resolve_kept
        # ports: free, or held by the node stack itself (a reinstall replaces it)
        ok_owner='^(rw-core|xray|remnanode|node|caddy|nginx|docker-proxy)$'
        local ports=("${CFG[NODE_PORT]}")
        [[ ${CFG[NODE_MODE]} == full ]] && ports+=(443 "${CFG[MONITOR_PORT]}")
        [[ ${CFG[NODE_MODE]} == full && (${CFG[WEBSERVER]} == caddy || ${CFG[CERT_METHOD]} == 2) ]] && ports+=(80)
        if command -v ss >/dev/null 2>&1; then
            for p in "${ports[@]}"; do
                owner=$(nas_port_owner "$p")
                if [[ -z $owner ]]; then
                    nas_check "port_$p" ok "free"
                elif [[ $owner =~ $ok_owner ]]; then
                    nas_check "port_$p" ok "used by $owner (node stack)"
                else
                    nas_check "port_$p" fail "busy: $owner"
                fi
            done
        else
            nas_check ports warn "ss not found, ports not checked"
        fi
    fi

    if [[ ${CFG[NODE_MODE]} == full ]]; then
        dns=$(getent ahostsv4 "${CFG[DOMAIN]}" 2>/dev/null | awk '{ print $1 }' | sort -u | tr '\n' ' ')
        dns="${dns% }"
        ips=$(nas_local_ipv4s | tr '\n' ' ')
        [[ -n ${CFG[PRIMARY_IPV4]} ]] && ips+=" ${CFG[PRIMARY_IPV4]}"
        if [[ -z $dns ]]; then
            a="no A record for ${CFG[DOMAIN]}"
        else
            a=""
            for p in $dns; do [[ " $ips " == *" $p "* ]] && a=match; done
            [[ $a == match ]] && a="" || a="${CFG[DOMAIN]} -> $dns, not this server"
        fi
        if [[ -z $a ]]; then
            nas_check dns ok "${CFG[DOMAIN]} -> $dns"
        elif [[ ${CFG[WEBSERVER]} == caddy || ${CFG[CERT_METHOD]} == 2 ]]; then
            nas_check dns warn "$a: the HTTP-01 certificate will most likely fail"
        else
            nas_check dns warn "$a (DNS-01 certificate does not need it)"
        fi
    fi

    if [[ -n $LOCAL_DIR ]]; then
        for p in $(nas_step_files); do
            [[ -f $LOCAL_DIR/$p ]] || nas_check local fail "--local: $LOCAL_DIR/$p not found"
        done
    elif ! command -v curl >/dev/null 2>&1; then
        nas_check github warn "curl is not installed (will be installed with apt)"
    elif curl -fsS -o /dev/null --connect-timeout 10 --max-time 20 \
        "https://raw.githubusercontent.com/${REPO}/${CFG[SCRIPTS_REF]}/swapfile.sh" 2>/dev/null; then
        nas_check github ok "raw.githubusercontent.com reachable, ${CFG[SCRIPTS_REF]} found"
    else
        nas_check github fail "cannot download from raw.githubusercontent.com (${REPO}@${CFG[SCRIPTS_REF]})"
    fi
}

nas_print_summary() {
    local k
    nas_info "node-autosetup v${NAS_VERSION}, scripts ${REPO}@${CFG[SCRIPTS_REF]}"
    nas_info "Steps: ${STEPS[*]}"
    for k in $(printf '%s\n' "${!CFG[@]}" | sort); do
        if nas_is_secret "$k"; then
            [[ -n ${CFG[$k]} ]] && printf '    %s=***\n' "$k"
        elif [[ -n ${CFG[$k]} ]]; then
            printf '    %s=%s\n' "$k" "${CFG[$k]}"
        fi
    done
}

nas_is_secret() {
    local s
    for s in "${SECRET_KEYS[@]}"; do [[ $1 == "$s" ]] && return 0; done
    return 1
}

# Normalised config, one KEY=VALUE per line (values are validated: no newlines).
nas_dump_config() {
    local k
    for k in $(printf '%s\n' "${!CFG[@]}" | sort); do
        printf '%s=%s\n' "$k" "${CFG[$k]}"
    done
}

nas_read_input() { # source -> config text on stdout
    local src="$1" text
    if [[ $src == - ]]; then
        [[ ! -t 0 ]] || nas_die "--stdin: pipe the config into STDIN (KEY=VALUE lines)." 2
        text=$(head -c $((MAX_CONFIG_BYTES + 1))) || true
    else
        [[ -f $src && -r $src ]] || nas_die "--config: cannot read $src" 2
        text=$(head -c $((MAX_CONFIG_BYTES + 1)) -- "$src") || true
    fi
    ((${#text} <= MAX_CONFIG_BYTES)) || nas_die "Config is larger than ${MAX_CONFIG_BYTES} bytes." 2
    printf '%s' "$text"
}

# ---------- state ----------

nas_now() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

nas_set_status() { # state step message
    local tmp msg="${3//[$'\n\r']/ }"
    mkdir -p "$STATE_DIR" && chmod 755 "$STATE_DIR"
    tmp=$(mktemp "$STATUS_FILE.XXXXXX") || return 0
    {
        printf 'state=%s\n' "$1"
        printf 'step=%s\n' "$2"
        printf 'steps=%s\n' "$(IFS=,; echo "${STEPS[*]}")"
        printf 'done=%s\n' "$(IFS=,; echo "${DONE_STEPS[*]}")"
        printf 'substeps=%s\n' "$(IFS=,; echo "${SUBSTEPS[*]}")"
        printf 'run_id=%s\n' "${CFG[RUN_ID]:-}"
        printf 'message=%s\n' "$msg"
        printf 'started=%s\n' "${STARTED_AT:-$(nas_now)}"
        printf 'updated=%s\n' "$(nas_now)"
        printf 'version=%s\n' "$NAS_VERSION"
        printf 'log=%s\n' "$LOG_FILE"
    } >"$tmp"
    chmod 644 "$tmp"
    mv -f "$tmp" "$STATUS_FILE"
}

nas_status_value() { awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2); exit }' "$STATUS_FILE" 2>/dev/null; }

nas_unit_active() {
    local st
    st=$(systemctl show -p ActiveState --value "$UNIT" 2>/dev/null) || return 1
    [[ $st == active || $st == activating || $st == reloading || $st == deactivating ]]
}

nas_cmd_status() {
    if [[ ! -f $STATUS_FILE ]]; then
        printf 'state=none\n'
        return 0
    fi
    local state
    state=$(awk -F= '$1 == "state" { print $2; exit }' "$STATUS_FILE")
    if [[ ($state == running || $state == queued) ]] && command -v systemctl >/dev/null 2>&1 && ! nas_unit_active; then
        # the unit died without writing a final state (killed, reboot, OOM)
        sed -e 's/^state=.*/state=failed/' \
            -e 's/^message=.*/message=the setup process stopped unexpectedly, see the log/' "$STATUS_FILE"
        return 0
    fi
    cat "$STATUS_FILE"
    # the current sub-step of "node" (written by RemnaSetup: nas_substep), letters only
    if [[ $state == running ]] && grep -qx 'step=node' "$STATUS_FILE" && [[ -r $SUBSTEP_FILE ]]; then
        printf 'substep=%s\n' "$(head -c 32 "$SUBSTEP_FILE" | tr -cd 'a-z0-9_')"
    fi
}

nas_cmd_log() {
    local n="${1:-100}"
    [[ $n =~ ^[0-9]+$ ]] || nas_die "--log: N must be a number" 2
    [[ ${EUID:-$(id -u)} -eq 0 ]] || nas_die "Run as root." 2
    [[ -f $LOG_FILE ]] || { echo "(no log yet: $LOG_FILE)"; return 0; }
    tail -n "$n" "$LOG_FILE"
}

# ---------- logging with secret masking ----------

# Replaces every secret value with *** (literal match, not regex) and strips colours.
# The secrets reach awk through its environment, never through its arguments.
nas_mask_stream() {
    NAS_MASK="$MASK_VALUES" awk '
        BEGIN { n = split(ENVIRON["NAS_MASK"], s, "\n") }
        {
            line = $0
            gsub(/\033\[[0-9;?]*[A-Za-z]/, "", line)
            for (i = 1; i <= n; i++) {
                if (length(s[i]) < 4) continue
                out = ""
                while ((p = index(line, s[i])) > 0) {
                    out = out substr(line, 1, p - 1) "***"
                    line = substr(line, p + length(s[i]))
                }
                line = out line
            }
            print line
            fflush()
        }'
}

nas_setup_logging() {
    local k
    MASK_VALUES=""
    for k in "${SECRET_KEYS[@]}"; do
        [[ -n ${CFG[$k]} ]] && MASK_VALUES+="${CFG[$k]}"$'\n'
    done
    (umask 077 && touch "$LOG_FILE") && chmod 600 "$LOG_FILE"
    if ((DETACHED)); then
        exec > >(nas_mask_stream >>"$LOG_FILE") 2>&1
    else
        exec > >(nas_mask_stream | tee -a "$LOG_FILE") 2>&1
    fi
    MASK_PID=$!
}

# ---------- steps ----------

nas_step_file() {
    case "$1" in
        swap) echo swapfile.sh ;;
        ipv6) echo ipv6.sh ;;
        netplan) echo netplan-primary-ip.sh ;;
        node) echo remnasetup.sh ;;
    esac
}

nas_step_files() {
    local s
    for s in "${STEPS[@]}"; do nas_step_file "$s"; done
}

# DPkg::Lock::Timeout does not cover the package list lock of `apt-get update`: retry (up to 3 min).
nas_apt_update() {
    local out i
    for ((i = 0; i < 36; i++)); do
        out=$(LC_ALL=C apt-get -qq -o DPkg::Lock::Timeout=300 update 2>&1) && return 0
        [[ $out == *"Could not get lock"* || $out == *"Unable to lock"* ]] || break
        sleep 5
    done
    printf '%s\n' "$out" >&2
    return 1
}

nas_ensure_curl() {
    [[ -n $LOCAL_DIR ]] && return 0
    command -v curl >/dev/null 2>&1 && return 0
    nas_info "Installing curl..."
    nas_apt_update &&
        apt-get -o DPkg::Lock::Timeout=300 install -y -qq curl >/dev/null
}

# Download every script before the first change: later steps (IPv6 off, new primary
# IPv4) must not be able to break the downloads of the following ones.
nas_fetch_scripts() {
    local f dst url
    for f in $(nas_step_files); do
        if [[ -n $LOCAL_DIR ]]; then
            cp -- "$LOCAL_DIR/$f" "$WORK_DIR/$f" || return 1
        else
            url="https://raw.githubusercontent.com/${REPO}/${CFG[SCRIPTS_REF]}/${f}"
            curl -fsSL --retry 3 --connect-timeout 15 -o "$WORK_DIR/$f" "$url" || {
                nas_warn "Download failed: $url"
                return 1
            }
        fi
        dst="$WORK_DIR/$f"
        [[ -s $dst && $(head -c 2 "$dst") == "#!" ]] || { nas_warn "$f: not a script"; return 1; }
        bash -n "$dst" || { nas_warn "$f: syntax error"; return 1; }
        nas_ok "$f ready"
    done
}

nas_step_swap() {
    bash "$WORK_DIR/swapfile.sh" --enable --size "${CFG[SWAP_SIZE]}" --swappiness "${CFG[SWAPPINESS]}"
}

nas_step_ipv6() {
    bash "$WORK_DIR/ipv6.sh" off
}

nas_step_netplan() {
    local src
    src=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit } }')
    if [[ $src == "${CFG[PRIMARY_IPV4]}" ]]; then
        nas_ok "${CFG[PRIMARY_IPV4]} is already the primary outgoing IPv4, skipping"
        return 0
    fi
    DISABLE_CLOUD_INIT_NET="${CFG[NETPLAN_DISABLE_CLOUD_INIT]}" \
        bash "$WORK_DIR/netplan-primary-ip.sh" 1 "${CFG[PRIMARY_IPV4]}"
}

# RemnaSetup reads its answers from environment variables (exported only into this
# subshell — `export` is a builtin, so the values never appear in a process's argv).
nas_step_node() {
    local cmd=install-node
    [[ ${CFG[NODE_MODE]} == node ]] && cmd=install-node-only
    (
        export NON_INTERACTIVE=true
        export LANGUAGE="${CFG[LANGUAGE]}"
        export REMNASETUP_REF="${CFG[SCRIPTS_REF]}"
        export SECRET_KEY="${CFG[SECRET_KEY]}"
        export NODE_PORT="${CFG[NODE_PORT]}"
        if [[ ${CFG[UPDATE_REMNANODE]} == yes ]]; then
            export UPDATE_REMNANODE=true
        else
            export UPDATE_REMNANODE=false
        fi
        if [[ ${CFG[NODE_MODE]} == full ]]; then
            export DOMAIN="${CFG[DOMAIN]}"
            export MONITOR_PORT="${CFG[MONITOR_PORT]}"
            export WEBSERVER="${CFG[WEBSERVER]}"
            export INSTALL_WARP="$(nas_yn "${CFG[INSTALL_WARP]}")"
            export BBR_ANSWER="$(nas_yn "${CFG[BBR]}")"
            if [[ ${CFG[WEBSERVER]} == nginx ]]; then
                export USE_PROXY_PROTOCOL="$(nas_yn "${CFG[PROXY_PROTOCOL]}")"
                export CERT_METHOD="${CFG[CERT_METHOD]}"
                case "${CFG[CERT_METHOD]}" in
                    1) export CF_API_KEY="${CFG[CF_API_KEY]}" CF_EMAIL="${CFG[CF_EMAIL]}" ;;
                    2) export LE_EMAIL="${CFG[LE_EMAIL]}" ;;
                    3) export GCORE_API_KEY="${CFG[GCORE_API_KEY]}" LE_EMAIL="${CFG[LE_EMAIL]}" ;;
                esac
            fi
        fi
        # RemnaSetup reports its sub-steps into this file (functions.sh: nas_substep)
        export NAS_SUBSTEP_FILE="$SUBSTEP_FILE"
        exec bash "$WORK_DIR/remnasetup.sh" "$cmd"
    )
}

# ": <last error line of the log>" (already masked), for the status message.
nas_last_error() {
    local line
    sleep 0.3 # let the masking filter flush
    line=$(grep -E '^\[x\]|(^|[^A-Za-z])(ERROR|Error|error)[: ]' "$LOG_FILE" 2>/dev/null | tail -n1 | cut -c1-200) || true
    line="${line#\[x\] }"
    [[ -n $line ]] && printf ': %s' "$line"
    return 0
}

nas_run_step() {
    local step="$1" rc start
    CURRENT_STEP="$step"
    nas_set_status running "$step" "running $step"
    printf '\n━━━ %s · %s ━━━\n' "$(date '+%F %T')" "$step"
    start=$SECONDS
    rm -f "$SUBSTEP_FILE"
    "nas_step_$step" </dev/null
    rc=$?
    if ((rc != 0)); then
        nas_warn "Step $step failed (exit $rc) after $((SECONDS - start))s"
        nas_set_status failed "$step" "step $step failed with exit code $rc$(nas_last_error)"
        return 1
    fi
    DONE_STEPS+=("$step")
    nas_ok "Step $step done in $((SECONDS - start))s"
}

# ---------- run ----------

nas_on_exit() {
    local rc=$?
    if [[ -n $STARTED_AT && -f $STATUS_FILE ]] && grep -qE '^state=(running|queued)$' "$STATUS_FILE"; then
        if ((rc == 143)); then
            nas_set_status failed "$CURRENT_STEP" "stopped by SIGTERM (TIMEOUT_MIN=${CFG[TIMEOUT_MIN]} reached or the unit was stopped)"
        else
            nas_set_status failed "$CURRENT_STEP" "interrupted (exit $rc)"
        fi
    fi
    [[ -n $WORK_DIR && -d $WORK_DIR ]] && rm -rf "$WORK_DIR"
    if [[ -n $MASK_PID ]]; then
        exec 1>&- 2>&-
        wait "$MASK_PID" 2>/dev/null || true
    fi
    return "$rc"
}

nas_run() {
    local step
    export HOME="${HOME:-/root}" TERM="${TERM:-dumb}"
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

    mkdir -p "$(dirname "$LOCK_FILE")"
    exec 8>"$LOCK_FILE" || nas_die "Cannot open $LOCK_FILE"
    flock -n 8 || nas_die "Another node-autosetup run is in progress." 3

    STARTED_AT=$(nas_now)
    trap nas_on_exit EXIT
    trap 'exit 143' TERM HUP
    trap 'exit 130' INT

    nas_setup_logging
    printf '\n===== %s node-autosetup v%s (%s) =====\n' "$(date '+%F %T')" "$NAS_VERSION" \
        "$( ((DETACHED)) && echo "systemd unit $UNIT" || echo foreground)"
    nas_print_summary
    nas_set_status running prepare "downloading scripts"

    WORK_DIR=$(mktemp -d) || nas_die "mktemp failed"
    if ! nas_ensure_curl || ! nas_fetch_scripts; then
        nas_set_status failed prepare "could not download the scripts (${REPO}@${CFG[SCRIPTS_REF]})"
        exit 1
    fi

    for step in "${STEPS[@]}"; do
        nas_run_step "$step" || exit 1
    done

    CURRENT_STEP="-"
    nas_set_status done - "all steps completed: ${STEPS[*]}"
    printf '\n'
    nas_ok "All steps completed: ${STEPS[*]}"
    exit 0
}

# Read the config saved by --detach (tmpfs) and delete it right away.
nas_run_saved() {
    local text
    DETACHED=1
    [[ -f $CONFIG_FILE ]] || {
        nas_set_status failed prepare "saved config $CONFIG_FILE not found"
        nas_die "Saved config $CONFIG_FILE not found."
    }
    text=$(<"$CONFIG_FILE")
    shred -u -- "$CONFIG_FILE" 2>/dev/null || rm -f -- "$CONFIG_FILE"
    if ! nas_parse_config "$text" || ! nas_validate; then
        nas_set_status failed prepare "saved config is invalid"
        exit 2
    fi
    nas_run
}

nas_detach() {
    local tmp args
    [[ -d /run/systemd/system ]] && command -v systemd-run >/dev/null 2>&1 ||
        nas_die "--detach needs systemd (systemd-run); run without --detach instead." 2
    if nas_unit_active; then
        nas_die "Already running (systemd unit $UNIT, run_id=$(nas_status_value run_id)). Progress: node-autosetup --status" 3
    fi

    # The unit does not inherit our environment. Pass on only the RemnaSetup archive
    # override (tests with a local tree) — it is an address, not a secret.
    local env_args=()
    if [[ -n ${REMNASETUP_ARCHIVE_URL:-} ]]; then
        [[ $REMNASETUP_ARCHIVE_URL =~ ^(https://|file:///)[A-Za-z0-9._~:/?#@!\&\'()*+,\;=%-]+$ ]] ||
            nas_die "REMNASETUP_ARCHIVE_URL must be an https:// or file:/// URL." 2
        env_args+=(--setenv="REMNASETUP_ARCHIVE_URL=$REMNASETUP_ARCHIVE_URL")
        nas_info "RemnaSetup archive: $REMNASETUP_ARCHIVE_URL"
    fi

    # config -> tmpfs, root only
    mkdir -p "$RUN_DIR" && chmod 700 "$RUN_DIR" || nas_die "Cannot create $RUN_DIR"
    (umask 077 && nas_dump_config >"$CONFIG_FILE") || nas_die "Cannot write $CONFIG_FILE"

    # a copy of this script (no secrets in it) for the unit and for --status / --log
    tmp=$(mktemp "${BIN}.XXXXXX") || nas_die "Cannot write ${BIN}"
    {
        printf '#!/usr/bin/env bash\n'
        printf '# node-autosetup v%s — saved copy of node-autosetup.sh from %s@%s\n' \
            "$NAS_VERSION" "$REPO" "${CFG[SCRIPTS_REF]}"
        printf '# Docs: https://github.com/%s/blob/main/docs/node-autosetup.md\n' "$REPO"
        printf 'set -Euo pipefail\n\n'
        declare -f
        printf '\nnas_main "$@"\n'
    } >"$tmp"
    chmod 755 "$tmp" && mv -f "$tmp" "$BIN" || nas_die "Cannot install ${BIN}"

    nas_set_status queued - "waiting for systemd unit $UNIT"
    systemctl reset-failed "$UNIT" >/dev/null 2>&1 || true
    args=(--run-saved)
    [[ -n $LOCAL_DIR ]] && args+=(--local "$LOCAL_DIR")
    if ! systemd-run --quiet --unit="$UNIT" --collect -p RuntimeMaxSec="${CFG[TIMEOUT_MIN]}min" \
        --description="node-autosetup: unattended node setup" \
        "${env_args[@]}" /bin/bash "$BIN" "${args[@]}"; then
        shred -u -- "$CONFIG_FILE" 2>/dev/null || rm -f -- "$CONFIG_FILE"
        nas_set_status failed - "systemd-run failed"
        nas_die "systemd-run failed."
    fi
    printf 'started unit=%s run_id=%s status_cmd="%s --status" log=%s\n' "$UNIT" "${CFG[RUN_ID]:-}" "$BIN" "$LOG_FILE"
}

nas_main() {
    nas_globals
    local mode="" src="" detach=0 check=0 log_n=""
    while (($#)); do
        case "$1" in
            --stdin) mode=setup src=- ;;
            --config)
                [[ $# -ge 2 && -n $2 ]] || nas_die "--config requires a file" 2
                mode=setup src="$2"
                shift
                ;;
            --config=*) mode=setup src="${1#*=}" ;;
            --detach) detach=1 ;;
            --check) check=1 ;;
            --local)
                [[ $# -ge 2 && -d $2 ]] || nas_die "--local requires a directory" 2
                LOCAL_DIR=$(cd "$2" && pwd)
                shift
                ;;
            --status) mode=status ;;
            --log)
                mode=log
                if [[ $# -ge 2 && $2 =~ ^[0-9]+$ ]]; then log_n="$2"; shift; fi
                ;;
            --run-saved) mode=run-saved ;;
            -h | --help) nas_usage; return 0 ;;
            *) nas_usage >&2; nas_die "Unknown option: $1" 2 ;;
        esac
        shift
    done

    case "$mode" in
        status) nas_cmd_status; return ;;
        log) nas_cmd_log "$log_n"; return ;;
        run-saved)
            [[ ${EUID:-$(id -u)} -eq 0 ]] || nas_die "Run as root." 2
            nas_run_saved
            ;;
        setup)
            local text
            text=$(nas_read_input "$src") || exit 2
            local parsed=0 valid=0
            nas_parse_config "$text" || parsed=1
            nas_validate || valid=1 # report every problem at once
            ((parsed == 0 && valid == 0)) || nas_die "Invalid config, nothing was changed." 2
            if ((!check && detach)) && command -v systemctl >/dev/null 2>&1 && nas_unit_active; then
                nas_die "Already running (systemd unit $UNIT, run_id=$(nas_status_value run_id)). Progress: node-autosetup --status" 3
            fi
            ((check)) && CHECK_OUT=1
            nas_preflight "$detach"
            if ((check)); then
                printf 'existing_node=%s\n' "$EXISTING_NODE"
                ((CHECK_FAIL == 0)) || nas_die "Server checks failed (--check: nothing was changed)." 2
                nas_ok "Config and server checks passed (--check: nothing was changed)."
                return 0
            fi
            ((CHECK_FAIL == 0)) || nas_die "Server checks failed, nothing was changed." 2
            if ((detach)); then
                nas_detach
            else
                nas_run
            fi
            ;;
        *) nas_usage >&2; exit 2 ;;
    esac
}

nas_main "$@"
