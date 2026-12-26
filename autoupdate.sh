#!/usr/bin/env bash
#
# autoupdate.sh — nightly unattended updates with predictable reboots (Debian/Ubuntu).
#
# Author:  jorasssip — https://github.com/jorasssip/scripts
# License: MIT (see LICENSE).
#
# What it configures (presets only differ in reboots and extras):
#   - package lists at 00:00 UTC, unattended-upgrades at 01:00 UTC (stock apt timers);
#   - a 30 minute limit for the list download, so a hung `apt-get update` cannot hold
#     the apt lock for weeks; low CPU/IO priority and at most half a core for both;
#   - reboots by one own timer: never / only when the system asks for it / weekly.
#     The reboot waits for a running upgrade and is skipped while apt/dpkg is in use;
#   - optional: services needrestart must not restart (bots), containers to check at boot.
#
# All times are UTC, whatever the time zone of the server is.
#
# Usage:
#   bash autoupdate.sh                         # asks for the preset
#   bash autoupdate.sh --preset node --yes
#   bash autoupdate.sh --status | --uninstall
#   bash autoupdate.sh --help

set -Eeuo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

UNIT_DIR="/etc/systemd/system"
STATE_FILE="/etc/jorasssip-autoupdate.conf"
APT_CONF="/etc/apt/apt.conf.d/90-autoupdate"
NEEDRESTART_CONF="/etc/needrestart/conf.d/90-autoupdate.conf"
REBOOT_UNIT="autoupdate-reboot"
CHECK_UNIT="autoupdate-containers"
CHECK_BIN="/usr/local/sbin/autoupdate-containers"
BACKUP_ROOT="/var/backups/autoupdate"
MARK="Managed by autoupdate.sh (github.com/jorasssip/scripts)"
STALE_SECONDS=3600 # apt-daily running longer than this is considered hung

ACTION="apply"
PRESET=""
REBOOT=""       # never | needed | weekly
REBOOT_TIME=""  # HH:MM UTC
REBOOT_DAY=""   # Mon..Sun
NO_RESTART=""   # auto | none | a.service,b.service
CONTAINERS=""   # auto | none | a,b
WAIT_FOR=""     # auto | none | a.service,b.service
SET_UTC=1
ASSUME_YES=0
BACKUP_DIR=""

# ---------- output helpers ----------

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ok]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: autoupdate.sh [--preset NAME] [options]
       autoupdate.sh --status | --uninstall

Presets (times are UTC):
  node      reboot only when needed, 01:20-01:58 (time picked per server)
  site      reboot only when needed, 02:00
  panel     reboot every Saturday, 02:05 (after an hourly backup at :00)
  bot       reboot every Saturday, 02:05; bot services are not restarted by needrestart
  sub       reboot every Saturday, 02:05; running containers are checked after boot
  monitor   reboot every Sunday, 02:00 (so it watches the Saturday reboots);
            waits for the running backup services

Options (override the preset):
  --reboot MODE        never, needed or weekly
  --reboot-time HH:MM  Reboot time, UTC
  --reboot-day DAY     Mon, Tue, Wed, Thu, Fri, Sat, Sun (weekly mode)
  --no-restart LIST    Services needrestart must not restart: a.service,b.service,
                       auto (running custom *bot* services) or none
  --containers LIST    Docker containers to check after boot: a,b, auto (all running) or none
  --wait-for LIST      Services the reboot waits for while they are running: a.service,
                       auto (custom *backup* services) or none
  --keep-tz            Do not switch the server time zone to UTC

Other:
  --status             Show the current configuration
  --uninstall          Remove everything and return to the distribution defaults
  -y, --yes            Do not ask for confirmation
  -h, --help           Show this help
EOF
}

# ---------- helpers ----------

require_root() {
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run as root (e.g. via sudo)."
}

require_system() {
    [[ -f /etc/debian_version ]] || die "Only Debian/Ubuntu are supported."
    [[ -d /run/systemd/system ]] || die "systemd is not running."
}

have_tty() { { : </dev/tty; } 2>/dev/null; }

ask_yn() {
    local var
    ((ASSUME_YES == 1)) && return 0
    have_tty || die "No terminal to confirm: add --yes."
    read -rp "$1 [Y/n]: " var </dev/tty || var="n"
    [[ -z $var || $var =~ ^[YyДд] ]]
}

current_tz() {
    timedatectl show -p Timezone --value 2>/dev/null || date +%Z
}

# Stable time between 01:20 and 01:58 (20 slots, 2 minutes apart), so that nodes rarely reboot
# together: after the nightly upgrade (starts by 01:10) and before 05:00 Moscow time.
node_slot() {
    local n
    n=$(cat /etc/machine-id 2>/dev/null || hostname)
    n=$(cksum <<<"$n" | cut -d' ' -f1)
    n=$((80 + n % 20 * 2))
    printf '%02d:%02d\n' $((n / 60)) $((n % 60))
}

state_get() {
    [[ -r $STATE_FILE ]] || return 0
    awk -F= -v k="$1" '$1 == k { print substr($0, length(k) + 2); exit }' "$STATE_FILE"
}

# Running services with a unit file created by hand whose name contains "bot".
detect_bot_services() {
    local f u out=()
    for f in "$UNIT_DIR"/*bot*.service; do
        [[ -f $f && ! -L $f ]] || continue
        u=$(basename "$f")
        [[ $u != "$REBOOT_UNIT"* && $u != weekly-reboot.service ]] || continue
        systemctl is-active --quiet "$u" && out+=("$u")
    done
    local IFS=,
    echo "${out[*]-}"
}

# Backup services with a unit file created by hand, running or not.
detect_backup_services() {
    local f out=()
    for f in "$UNIT_DIR"/*backup*.service; do
        [[ -f $f && ! -L $f && $f != *@.service ]] || continue
        out+=("$(basename "$f")")
    done
    local IFS=,
    echo "${out[*]-}"
}

detect_containers() {
    command -v docker >/dev/null 2>&1 || return 0
    docker ps --format '{{.Names}}' 2>/dev/null | sort | paste -sd, -
}

# ---------- arguments ----------

choose_preset() {
    local v
    have_tty || die "Choose a preset: --preset node|site|panel|bot|sub|monitor"
    cat >/dev/tty <<EOF

  1) node      2) panel     3) bot
  4) sub       5) site      6) monitor
EOF
    read -rp "Preset [1]: " v </dev/tty || die "No input."
    case "${v:-1}" in
        1 | node) PRESET=node ;;
        2 | panel) PRESET=panel ;;
        3 | bot) PRESET=bot ;;
        4 | sub) PRESET=sub ;;
        5 | site) PRESET=site ;;
        6 | monitor) PRESET=monitor ;;
        *) die "Unknown preset: $v" ;;
    esac
}

apply_preset() {
    local mode time day="Sat" norestart="none" containers="none" waitfor="none"
    case "$PRESET" in
        node) mode=needed time=$(node_slot) ;;
        site) mode=needed time=02:00 ;;
        panel) mode=weekly time=02:05 ;;
        bot) mode=weekly time=02:05 norestart=auto ;;
        sub) mode=weekly time=02:05 containers=auto ;;
        monitor) mode=weekly time=02:00 day=Sun waitfor=auto ;;
        *) die "Unknown preset: '$PRESET' (node, site, panel, bot, sub, monitor)" ;;
    esac
    REBOOT="${REBOOT:-$mode}"
    REBOOT_TIME="${REBOOT_TIME:-$time}"
    REBOOT_DAY="${REBOOT_DAY:-$day}"
    NO_RESTART="${NO_RESTART:-$norestart}"
    CONTAINERS="${CONTAINERS:-$containers}"
    WAIT_FOR="${WAIT_FOR:-$waitfor}"
}

# Checks service names, adds the missing .service, prints the list.
check_services() {
    local item fixed=()
    for item in ${1//,/ }; do
        [[ $item =~ ^[A-Za-z0-9_.@-]+$ ]] || die "Bad service name: '$item'"
        [[ $item == *.service ]] || item+=".service"
        systemctl cat "$item" >/dev/null 2>&1 || die "Service not found: $item"
        fixed+=("$item")
    done
    local IFS=,
    echo "${fixed[*]-}"
}

validate() {
    local item
    [[ $REBOOT =~ ^(never|needed|weekly)$ ]] || die "--reboot must be never, needed or weekly"
    [[ $REBOOT_TIME =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "--reboot-time must be HH:MM (UTC), got '$REBOOT_TIME'"
    REBOOT_DAY="${REBOOT_DAY,,}"
    REBOOT_DAY="${REBOOT_DAY^}"
    [[ $REBOOT_DAY =~ ^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)$ ]] || die "--reboot-day must be Mon..Sun, got '$REBOOT_DAY'"

    if [[ $NO_RESTART == auto ]]; then
        NO_RESTART=$(detect_bot_services)
        [[ -n $NO_RESTART ]] || warn "No running custom *bot* services found: use --no-restart a.service,b.service"
    fi
    [[ $NO_RESTART != none ]] || NO_RESTART=""
    NO_RESTART=$(check_services "$NO_RESTART") || exit 1

    [[ $WAIT_FOR != auto ]] || WAIT_FOR=$(detect_backup_services)
    [[ $WAIT_FOR != none ]] || WAIT_FOR=""
    WAIT_FOR=$(check_services "$WAIT_FOR") || exit 1
    for item in ${WAIT_FOR//,/ }; do
        # ordering waits for the end of a job only for oneshot services
        [[ $(systemctl show "$item" -p Type --value) == oneshot ]] || die "--wait-for: $item is not Type=oneshot, the reboot would not wait for it"
    done

    if [[ $CONTAINERS == auto ]]; then
        CONTAINERS=$(detect_containers)
        [[ -n $CONTAINERS ]] || warn "No running containers found: nothing to check after boot."
    fi
    [[ $CONTAINERS != none ]] || CONTAINERS=""
    for item in ${CONTAINERS//,/ }; do
        [[ $item =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "Bad container name: '$item'"
        docker inspect --type container "$item" >/dev/null 2>&1 || die "Container not found: $item"
    done
}

reboot_text() {
    case "$REBOOT" in
        never) echo "never (manual only)" ;;
        needed) echo "only when the system asks for it, at $REBOOT_TIME UTC" ;;
        weekly) echo "every $REBOOT_DAY at $REBOOT_TIME UTC" ;;
    esac
}

# ---------- apply ----------

# A list download that hangs holds /var/lib/apt/lists/lock and blocks every apt run.
# Only `apt-get update` is stopped here, never a running installation.
stop_hung_update() {
    local started now up
    [[ $(systemctl show apt-daily.service -p ActiveState --value) == activating ]] || return 0
    started=$(systemctl show apt-daily.service -p InactiveExitTimestampMonotonic --value)
    # not awk: the old mawk of Debian 12 cuts %d to 32 bits
    read -r up _ </proc/uptime
    now=$((${up%.*} * 1000000))
    if (((now - started) / 1000000 > STALE_SECONDS)); then
        warn "apt-daily.service has been running for $(((now - started) / 3600000000)) h: stopping the hung list download."
        systemctl stop apt-daily.service
    fi
}

apt_busy() {
    fuser -s /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock 2>/dev/null
}

# DPkg::Lock::Timeout does not cover the package list lock of `apt-get update`: retry (up to 3 min).
apt_update() {
    local out i
    for ((i = 0; i < 36; i++)); do
        out=$(LC_ALL=C apt-get -y -qq -o DPkg::Lock::Timeout=300 update 2>&1) && return 0
        [[ $out == *"Could not get lock"* || $out == *"Unable to lock"* ]] || break
        sleep 5
    done
    printf '%s\n' "$out" >&2
    return 1
}

install_packages() {
    local need=() p
    for p in unattended-upgrades psmisc; do
        [[ $(dpkg-query -W -f '${db:Status-Status}' "$p" 2>/dev/null) == installed ]] || need+=("$p")
    done
    ((${#need[@]})) || return 0
    info "Installing: ${need[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt_update || die "apt-get update failed."
    apt-get -y -qq -o DPkg::Lock::Timeout=300 install "${need[@]}" >/dev/null || die "Could not install: ${need[*]}"
    ok "Installed: ${need[*]}"
}

wait_apt() {
    local i
    for i in {1..60}; do
        apt_busy || return 0
        ((i > 1)) || info "apt/dpkg is busy, waiting (up to 5 min)..."
        sleep 5
    done
    die "apt/dpkg is still busy. Nothing was changed, try again later."
}

backup_file() { # move a file to the backup directory, keeping its path
    [[ -e $1 ]] || return 0
    mkdir -p "$BACKUP_DIR$(dirname "$1")"
    mv -f "$1" "$BACKUP_DIR$1"
}

# Earlier manual setups did the same with other file names. Left in place they would
# reboot the server a second time. Files are recognized by content and moved to a backup.
remove_legacy() {
    local f="/etc/apt/apt.conf.d" found=0
    if grep -qs '^// reboot only if /var/run/reboot-required exists' "$f/90-auto-reboot"; then
        backup_file "$f/90-auto-reboot"; found=1
    fi
    if [[ $(cat "$f/90-no-auto-reboot" 2>/dev/null) == 'Unattended-Upgrade::Automatic-Reboot "false";' ]]; then
        backup_file "$f/90-no-auto-reboot"; found=1
    fi
    if grep -qs '^Description=Weekly reboot timer' "$UNIT_DIR/weekly-reboot.timer"; then
        systemctl disable --now --quiet weekly-reboot.timer 2>/dev/null || true
        backup_file "$UNIT_DIR/weekly-reboot.timer"
        backup_file "$UNIT_DIR/weekly-reboot.service"
        found=1
    fi
    if grep -qs '^Description=Run the container check 1 minute after boot' "$UNIT_DIR/check-containers.timer"; then
        systemctl disable --now --quiet check-containers.timer 2>/dev/null || true
        backup_file "$UNIT_DIR/check-containers.timer"
        backup_file "$UNIT_DIR/check-containers.service"
        backup_file /usr/local/sbin/check-containers
        found=1
    fi
    if grep -qs '^# Do not restart bots automatically' /etc/needrestart/conf.d/90-bots.conf; then
        backup_file /etc/needrestart/conf.d/90-bots.conf; found=1
    fi
    ((found == 0)) || ok "Earlier manual setup replaced (old files: $BACKUP_DIR)"
}

remove_own_units() {
    local u
    for u in "$REBOOT_UNIT" "$CHECK_UNIT"; do
        if [[ -e $UNIT_DIR/$u.timer ]]; then
            systemctl disable --now --quiet "$u.timer" 2>/dev/null || true
        fi
        rm -f "$UNIT_DIR/$u.timer" "$UNIT_DIR/$u.service"
    done
    rm -f "$CHECK_BIN" "$NEEDRESTART_CONF"
}

# Also clears the start counter: several runs in a row would hit the systemd start limit.
reset_failed() {
    local u
    for u in apt-daily.{timer,service} apt-daily-upgrade.{timer,service} "$REBOOT_UNIT".{timer,service} "$CHECK_UNIT".{timer,service}; do
        systemctl reset-failed "$u" 2>/dev/null || true
    done
}

write_timers() {
    local t
    for t in apt-daily apt-daily-upgrade; do
        mkdir -p "$UNIT_DIR/$t.timer.d" "$UNIT_DIR/$t.service.d"
    done
    for t in "apt-daily 00:00" "apt-daily-upgrade 01:00"; do
        cat >"$UNIT_DIR/${t% *}.timer.d/night.conf" <<EOF
# $MARK
[Timer]
OnCalendar=
OnCalendar=*-*-* ${t#* }:00 UTC
RandomizedDelaySec=10min
Persistent=false
EOF
    done
    cat >"$UNIT_DIR/apt-daily.service.d/limits.conf" <<EOF
# $MARK
[Service]
TimeoutStartSec=30min
Nice=19
IOSchedulingClass=idle
CPUQuota=50%
EOF
    cat >"$UNIT_DIR/apt-daily-upgrade.service.d/limits.conf" <<EOF
# $MARK
[Service]
# no start timeout: killing dpkg midway can break packages
Nice=19
IOSchedulingClass=idle
CPUQuota=50%
EOF
    cat >"$APT_CONF" <<EOF
// $MARK
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
// reboots are done by $REBOOT_UNIT.timer
Unattended-Upgrade::Automatic-Reboot "false";
EOF
}

write_reboot() {
    local calendar="*-*-*" condition=""
    [[ $REBOOT != never ]] || return 0
    if [[ $REBOOT == weekly ]]; then
        calendar="$REBOOT_DAY *-*-*"
    else
        condition="ExecCondition=/usr/bin/test -e /run/reboot-required"
    fi
    cat >"$UNIT_DIR/$REBOOT_UNIT.service" <<EOF
# $MARK
[Unit]
Description=Planned reboot after unattended updates ($REBOOT)
# waits if the nightly upgrade (or a listed service) is still running
After=apt-daily.service apt-daily-upgrade.service${WAIT_FOR:+ ${WAIT_FOR//,/ }}

[Service]
Type=oneshot
$condition
# skip this time if apt/dpkg is being used manually
ExecCondition=/bin/sh -c '! fuser -s /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock'
ExecStart=/bin/systemctl --no-block reboot
EOF
    cat >"$UNIT_DIR/$REBOOT_UNIT.timer" <<EOF
# $MARK
[Unit]
Description=Planned reboot timer ($REBOOT)

[Timer]
OnCalendar=$calendar $REBOOT_TIME:00 UTC
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
EOF
}

write_needrestart() {
    local s
    [[ -n $NO_RESTART ]] || return 0
    mkdir -p "$(dirname "$NEEDRESTART_CONF")"
    {
        echo "# $MARK"
        echo "# These services are not restarted automatically after library updates"
        for s in ${NO_RESTART//,/ }; do
            s="${s//./\\.}"
            printf '$nrconf{override_rc}{qr(^%s$)} = 0;\n' "${s//@/\\@}"
        done
    } >"$NEEDRESTART_CONF"
}

write_container_check() {
    [[ -n $CONTAINERS ]] || return 0
    cat >"$CHECK_BIN" <<EOF
#!/bin/bash
# $MARK
# After boot: make sure the containers are up, start the ones that are not.
names="${CONTAINERS//,/ }"
EOF
    cat >>"$CHECK_BIN" <<'EOF'
tries=${CHECK_TRIES:-20} pause=${CHECK_PAUSE:-30}
ok() { # running, and healthy if it has a healthcheck
    [ "$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}healthy{{end}}' "$1" 2>/dev/null)" = "running healthy" ]
}
for i in $(seq 1 "$tries"); do
    bad=""
    for n in $names; do ok "$n" || bad="$bad $n"; done
    [ -z "$bad" ] && { echo "OK: $names"; exit 0; }
    echo "not ready:$bad (try $i/$tries)"
    for n in $bad; do
        [ "$(docker inspect -f '{{.State.Running}}' "$n" 2>/dev/null)" = true ] || docker start "$n"
    done
    sleep "$pause"
done
echo "FAILED:$bad"
exit 1
EOF
    chmod 755 "$CHECK_BIN"
    cat >"$UNIT_DIR/$CHECK_UNIT.service" <<EOF
# $MARK
[Unit]
Description=Check that containers are up after boot
Wants=docker.service
After=docker.service

[Service]
Type=oneshot
ExecStart=$CHECK_BIN
TimeoutStartSec=20min
EOF
    cat >"$UNIT_DIR/$CHECK_UNIT.timer" <<EOF
# $MARK
[Unit]
Description=Run the container check 1 minute after boot

[Timer]
OnBootSec=1min
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF
}

write_state() {
    cat >"$STATE_FILE" <<EOF
# $MARK
preset=${PRESET:-custom}
reboot=$REBOOT
reboot_time=$REBOOT_TIME
reboot_day=$REBOOT_DAY
no_restart=$NO_RESTART
containers=$CONTAINERS
wait_for=$WAIT_FOR
EOF
}

verify() {
    local u value failed=0
    local units=(apt-daily.timer apt-daily-upgrade.timer)
    [[ $REBOOT == never ]] || units+=("$REBOOT_UNIT.timer")
    [[ -z $CONTAINERS ]] || units+=("$CHECK_UNIT.timer")
    for u in "${units[@]}"; do
        if ! systemctl is-enabled --quiet "$u" || ! systemctl is-active --quiet "$u"; then
            warn "$u is not active"; failed=1
        fi
    done
    for u in Update-Package-Lists Unattended-Upgrade; do
        value=$(apt-config dump "APT::Periodic::$u" | awk -F'"' 'NR == 1 { print $2 }')
        [[ $value == 1 ]] || { warn "APT::Periodic::$u is '$value': overridden by another file in /etc/apt/apt.conf.d"; failed=1; }
    done
    value=$(apt-config dump Unattended-Upgrade::Automatic-Reboot | awk -F'"' 'NR == 1 { print $2 }')
    [[ $value == false ]] || { warn "Automatic-Reboot is '$value': overridden by another file in /etc/apt/apt.conf.d"; failed=1; }
    ((failed == 0)) || die "Configured, but the check failed (see above)."
}

do_apply() {
    local tz
    tz=$(current_tz)
    echo
    echo "  Preset:        $PRESET"
    echo "  Package lists: every day 00:00 UTC (+ up to 10 min), limit 30 min"
    echo "  Upgrades:      every day 01:00 UTC (+ up to 10 min)"
    echo "  Reboot:        $(reboot_text)"
    [[ -z $WAIT_FOR || $REBOOT == never ]] || echo "  Waits for:     $WAIT_FOR"
    [[ -z $NO_RESTART ]] || echo "  Not restarted: $NO_RESTART"
    [[ -z $CONTAINERS ]] || echo "  Checked:       $CONTAINERS (1 min after boot)"
    if ((SET_UTC == 1)) && [[ $tz != Etc/UTC && $tz != UTC ]]; then
        echo "  Time zone:     $tz -> Etc/UTC (cron jobs will run by UTC)"
    fi
    if [[ $REBOOT != never && ! $REBOOT_TIME > "01:15" ]]; then
        warn "The reboot is before the nightly upgrade (01:00-01:10 UTC): updates will wait for the next one."
    fi
    echo
    ask_yn "Apply?" || { echo "Aborted. Nothing was changed."; exit 0; }

    stop_hung_update
    install_packages
    wait_apt

    BACKUP_DIR="$BACKUP_ROOT/$(date -u +%Y%m%d-%H%M%S)"
    # Timers are stopped first: a change of time zone or schedule must not fire them.
    systemctl stop apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
    remove_legacy
    remove_own_units
    if ((SET_UTC == 1)) && [[ $tz != Etc/UTC && $tz != UTC ]]; then
        timedatectl set-timezone Etc/UTC || die "Could not change the time zone."
        [[ ! -e /etc/timezone ]] || echo "Etc/UTC" >/etc/timezone
        systemctl try-restart cron.service rsyslog.service 2>/dev/null || true
        ok "Time zone: Etc/UTC"
    fi
    write_timers
    write_reboot
    write_needrestart
    write_container_check
    write_state
    chmod 644 "$APT_CONF" "$STATE_FILE"

    systemctl unmask --quiet apt-daily.timer apt-daily.service apt-daily-upgrade.timer apt-daily-upgrade.service 2>/dev/null || true
    systemctl daemon-reload
    reset_failed
    systemctl enable --quiet apt-daily.timer apt-daily-upgrade.timer
    systemctl start apt-daily.timer apt-daily-upgrade.timer
    [[ $REBOOT == never ]] || systemctl enable --now --quiet "$REBOOT_UNIT.timer"
    [[ -z $CONTAINERS ]] || systemctl enable --now --quiet "$CHECK_UNIT.timer"
    verify
    ok "Automatic updates are configured"
    if [[ $REBOOT == needed && -e /run/reboot-required ]]; then
        warn "The system already asks for a reboot: it will happen at $REBOOT_TIME UTC."
    fi
}

# ---------- status / uninstall ----------

do_status() {
    local preset t
    preset=$(state_get preset)
    echo
    if [[ -n $preset ]]; then
        REBOOT=$(state_get reboot) REBOOT_TIME=$(state_get reboot_time) REBOOT_DAY=$(state_get reboot_day)
        ok "Configured, preset: $preset"
        echo "Reboot:          $(reboot_text)"
        t=$(state_get wait_for); [[ -z $t ]] || echo "Reboot waits:    $t"
        t=$(state_get no_restart); [[ -z $t ]] || echo "Not restarted:   $t"
        t=$(state_get containers); [[ -z $t ]] || echo "Checked at boot: $t"
    else
        info "Not configured by this script (distribution defaults or a manual setup)"
    fi
    echo "Time zone:       $(current_tz)"
    if [[ -e /run/reboot-required ]]; then
        echo "Reboot required: yes"
    else
        echo "Reboot required: no"
    fi
    [[ $(systemctl show apt-daily.service -p ActiveState --value) != activating ]] ||
        warn "apt-daily.service is running since $(systemctl show apt-daily.service -p InactiveExitTimestamp --value)"
    echo
    systemctl list-timers --all --no-pager 'apt-daily*' "$REBOOT_UNIT.timer" "$CHECK_UNIT.timer" weekly-reboot.timer | sed '/^$/,$d'
}

do_uninstall() {
    local f
    ask_yn "Remove the configuration and return to the distribution defaults?" || { echo "Aborted. Nothing was changed."; exit 0; }
    systemctl stop apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
    remove_own_units
    for f in "$UNIT_DIR"/apt-daily{,-upgrade}.timer.d/night.conf "$UNIT_DIR"/apt-daily{,-upgrade}.service.d/limits.conf; do
        if grep -qsF "$MARK" "$f"; then
            rm -f "$f"
        fi
        rmdir "$(dirname "$f")" 2>/dev/null || true
    done
    rm -f "$APT_CONF" "$STATE_FILE"
    systemctl daemon-reload
    reset_failed
    systemctl enable --quiet apt-daily.timer apt-daily-upgrade.timer
    systemctl start apt-daily.timer apt-daily-upgrade.timer
    ok "Removed. The distribution default schedule is active again, planned reboots are off."
    echo "The time zone was not changed back."
}

# ---------- main ----------

main() {
    while (($#)); do
        case "$1" in
            --preset | --reboot | --reboot-time | --reboot-day | --no-restart | --containers | --wait-for)
                [[ $# -ge 2 && -n $2 ]] || die "$1 requires a value"
                case "$1" in
                    --preset) PRESET="${2,,}" ;;
                    --reboot) REBOOT="${2,,}" ;;
                    --reboot-time) REBOOT_TIME="$2" ;;
                    --reboot-day) REBOOT_DAY="$2" ;;
                    --no-restart) NO_RESTART="$2" ;;
                    --containers) CONTAINERS="$2" ;;
                    --wait-for) WAIT_FOR="$2" ;;
                esac
                shift
                ;;
            --keep-tz) SET_UTC=0 ;;
            --status) ACTION="status" ;;
            --uninstall) ACTION="uninstall" ;;
            -y | --yes) ASSUME_YES=1 ;;
            -h | --help) usage; exit 0 ;;
            *) usage >&2; die "Unknown option: $1" ;;
        esac
        shift
    done

    require_system
    printf '\n\033[1;35m🔄 Automatic updates\033[0m\n'
    case "$ACTION" in
        status) do_status ;;
        uninstall) require_root; do_uninstall ;;
        apply)
            require_root
            [[ -n $PRESET ]] || choose_preset
            apply_preset
            validate
            do_apply
            do_status
            ;;
    esac
}

main "$@"
