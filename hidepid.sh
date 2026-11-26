#!/usr/bin/env bash
#
# hidepid.sh — hide other users' processes in /proc (hidepid=2) on Debian/Ubuntu.
#
# Author:  jorasssip — https://github.com/jorasssip/scripts
# License: MIT (see LICENSE).
#
# With hidepid=2 a non-root user sees only their own processes in /proc and `ps`, so
# command lines of root processes (passwords passed as arguments, e.g. `7z -p...` of
# backups) are no longer readable by other accounts. Root and members of the `proc`
# group still see everything.
#
# Usage:
#   bash hidepid.sh on  [--yes]
#   bash hidepid.sh off
#   bash hidepid.sh [status]
#   bash hidepid.sh --help
#
# Caveat: systemd upstream does not support a global hidepid (github.com/systemd/systemd
# issues 29893, 44942): for NON-root users outside the `proc` group user sessions can
# lose their D-Bus session bus, and polkit checks may fail. On a server where only root
# logs in nothing changes. The script adds polkitd and systemd-logind to the `proc` group
# and lists login users that would be affected.

set -Eeuo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

GROUP="proc"
UNIT="proc-hidepid.service"
UNIT_FILE="/etc/systemd/system/$UNIT"
LOGIND_DROPIN="/etc/systemd/system/systemd-logind.service.d/hidepid.conf"
ASSUME_YES=0
QUIET=0

# ---------- output helpers ----------

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ok]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: hidepid.sh [on|off|status] [--yes]

  on        Mount /proc with hidepid=2 now and at every boot
            (root and the '$GROUP' group still see all processes)
  off       Back to the default (everyone sees all processes)
  status    Show the current state (default)

Options:
  -y, --yes   Do not ask for confirmation
  -q, --quiet No output unless something changes or fails (implies --yes)
  -h, --help  Show this help

Add an admin account to the exception group: usermod -aG $GROUP <user>
EOF
}

# ---------- helpers ----------

require_root() {
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run as root (e.g. via sudo)."
}

has_systemd() {
    [[ -d /run/systemd/system ]]
}

# Current hidepid value of /proc ("0" when not set). Kernels >= 5.8 print names.
current_hidepid() {
    local opts
    opts=$(awk '$2 == "/proc" && $3 == "proc" { o = $4 } END { print o }' /proc/mounts)
    case ",$opts," in
        *,hidepid=2,* | *,hidepid=invisible,*) echo 2 ;;
        *,hidepid=1,* | *,hidepid=noaccess,*) echo 1 ;;
        *,hidepid=4,* | *,hidepid=ptraceable,*) echo 4 ;;
        *) echo 0 ;;
    esac
}

proc_gid() {
    getent group "$GROUP" | cut -d: -f3
}

# Human login accounts (UID >= 1000 with a real shell) that are not in the group.
affected_users() {
    local user uid shell members
    members=",$(getent group "$GROUP" | cut -d: -f4),"
    while IFS=: read -r user _ uid _ _ _ shell; do
        ((uid >= 1000 && uid < 65534)) || continue
        case "$shell" in */nologin | */false | "") continue ;; esac
        [[ $members == *",$user,"* ]] && continue
        echo "$user"
    done < <(getent passwd)
}

ask_yn() {
    local var
    ((ASSUME_YES == 1)) && return 0
    { : </dev/tty; } 2>/dev/null || return 0
    read -rp "$1 [y/N]: " var </dev/tty || var=""
    [[ $var =~ ^[YyДд] ]]
}

remount() { # hidepid value
    if [[ $1 == 0 ]]; then
        mount -o remount,hidepid=0 /proc
    else
        mount -o "remount,hidepid=$1,gid=$(proc_gid)" /proc
    fi
}

# ---------- actions ----------

do_status() {
    local hp
    hp=$(current_hidepid)
    echo
    if [[ $hp == 2 ]]; then
        ok "/proc: hidepid=2 (other users' processes are hidden)"
    else
        info "/proc: hidepid=$hp (all users can see all processes)"
    fi
    if getent group "$GROUP" >/dev/null; then
        echo "Exception group: $GROUP ($(getent group "$GROUP" | cut -d: -f4 | sed 's/^$/no members/'))"
    fi
    if has_systemd; then
        if systemctl is-enabled --quiet "$UNIT" 2>/dev/null; then
            echo "At boot:         enabled ($UNIT)"
        else
            echo "At boot:         not configured"
        fi
    fi
}

already_on() {
    [[ $(current_hidepid) == 2 ]] || return 1
    has_systemd || return 0
    systemctl is-enabled --quiet "$UNIT" 2>/dev/null
}

do_on() {
    local users gid
    # --quiet (RemnaSetup runs this on every start): nothing to do -> no output at all
    if ((QUIET == 1)) && already_on; then
        exit 0
    fi
    users=$(affected_users)
    if ((QUIET == 1)); then
        [[ -n $users ]] && warn "hidepid: not in group '$GROUP': $(paste -sd, <<<"$users"). Admins: usermod -aG $GROUP <user>"
    elif [[ -n $users ]]; then
        warn "These login users are not in the '$GROUP' group:"
        while IFS= read -r u; do printf '      %s\n' "$u" >&2; done <<<"$users"
        warn "They will see only their own processes; systemd does not support global hidepid and"
        warn "their sessions may lose the D-Bus session bus. Admins: usermod -aG $GROUP <user>"
    fi
    ask_yn "Hide other users' processes in /proc (hidepid=2)?" || { echo "Aborted. Nothing was changed."; exit 0; }

    if ! getent group "$GROUP" >/dev/null; then
        groupadd --system "$GROUP"
        ok "Created group '$GROUP'"
    fi
    gid=$(proc_gid)

    # polkitd must see the processes it authorizes
    if id polkitd >/dev/null 2>&1; then
        usermod -aG "$GROUP" polkitd
        ok "polkitd added to '$GROUP'"
    fi

    if has_systemd; then
        mkdir -p "$(dirname "$LOGIND_DROPIN")"
        cat >"$LOGIND_DROPIN" <<EOF
# Managed by hidepid.sh (github.com/jorasssip/scripts)
# logind tracks sessions through /proc: keep its view complete under hidepid=2
[Service]
SupplementaryGroups=$GROUP
EOF
        # A oneshot unit instead of an fstab line: /proc is mounted by systemd itself before
        # fstab is read; the unit is explicit and easy to revert (hidepid.sh off).
        cat >"$UNIT_FILE" <<EOF
# Managed by hidepid.sh (github.com/jorasssip/scripts)
[Unit]
Description=Mount /proc with hidepid=2 (group $GROUP is exempt)
DefaultDependencies=no
After=systemd-remount-fs.service
Before=sysinit.target systemd-logind.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'mount -o remount,hidepid=2,gid=\$(getent group $GROUP | cut -d: -f3) /proc'
ExecStop=/bin/mount -o remount,hidepid=0 /proc

[Install]
WantedBy=sysinit.target
EOF
        chmod 644 "$UNIT_FILE" "$LOGIND_DROPIN"
        systemctl daemon-reload
        systemctl enable --quiet "$UNIT"
        ok "Enabled $UNIT (applied at every boot)"
    else
        warn "systemd is not running: applied until reboot only."
    fi

    remount 2 || die "Remount failed (container without CAP_SYS_ADMIN?)."
    [[ $(current_hidepid) == 2 ]] || die "/proc does not report hidepid=2 after remount."
    if has_systemd; then
        # pick up the supplementary group; existing sessions stay
        systemctl restart systemd-logind 2>/dev/null || warn "Could not restart systemd-logind (reboot to apply)."
    fi
    if ((QUIET == 1)); then
        printf '\033[1;32m[ok]\033[0m hidepid=2: other users can no longer see root processes (group %s is exempt)\n' "$GROUP"
        return 0
    fi
    ok "/proc is mounted with hidepid=2,gid=$gid"
    echo "Check as a normal user: ps aux   (only own processes are listed)"
}

do_off() {
    if has_systemd; then
        systemctl disable --quiet "$UNIT" 2>/dev/null || true
        rm -f "$UNIT_FILE" "$LOGIND_DROPIN"
        rmdir --ignore-fail-on-non-empty "$(dirname "$LOGIND_DROPIN")" 2>/dev/null || true
        systemctl daemon-reload
        systemctl restart systemd-logind 2>/dev/null || true
    fi
    remount 0 || die "Remount failed."
    ok "/proc is back to the default (hidepid=0). The '$GROUP' group is kept."
}

# ---------- main ----------

main() {
    local action=""
    while (($#)); do
        case "${1,,}" in
            on | enable) action="on" ;;
            off | disable) action="off" ;;
            status) action="status" ;;
            -y | --yes) ASSUME_YES=1 ;;
            -q | --quiet) QUIET=1; ASSUME_YES=1 ;;
            -h | --help) usage; exit 0 ;;
            *) usage >&2; die "Unknown argument: $1" ;;
        esac
        shift
    done
    action="${action:-status}"

    if ((QUIET == 1)); then
        # only errors and a one-line result; info/ok messages are muted
        info() { :; }
        ok() { :; }
        case "$action" in
            on) require_root; do_on ;;
            off) require_root; do_off ;;
            status) do_status ;;
        esac
        return
    fi

    printf '\n\033[1;35m🔒 /proc hidepid\033[0m\n'
    case "$action" in
        status) do_status ;;
        on) require_root; do_on; do_status ;;
        off) require_root; do_off; do_status ;;
    esac
}

main "$@"
