#!/usr/bin/env bash
#
# remnasetup.sh — install and start RemnaSetup (Remnawave panel / Remnanode installer).
#
# Fork of github.com/Capybara-z/RemnaSetup (MIT, (c) 2024 Capybara) with fixes, kept in
# the remnasetup/ folder of github.com/jorasssip/scripts.
#
# Usage:
#   bash <(curl -fsSL raw.githubusercontent.com/jorasssip/scripts/main/remnasetup.sh)
#   bash remnasetup.sh [install-node | install-node-only | install-caddy-node |
#                       install-nginx-node | install-bbr | install-warp | update-node]
#
# Environment:
#   REMNASETUP_REF          branch/tag of jorasssip/scripts to install (default: main)
#   REMNASETUP_ARCHIVE_URL  full .tar.gz URL instead (testing; file:// works too)
#
# The new tree is downloaded, checked and staged first; /opt/remnasetup is replaced only
# when everything is valid, owned by root:root (scripts there are run as root).

set -u

TARGET_DIR="/opt/remnasetup"
REPO="jorasssip/scripts"
REF="${REMNASETUP_REF:-main}"
ARCHIVE_URL="${REMNASETUP_ARCHIVE_URL:-https://codeload.github.com/${REPO}/tar.gz/${REF}}"
TEMP_DIR=""
STAGE_DIR="/opt/.remnasetup.new.$$"
PREVIOUS_DIR="/opt/.remnasetup.previous.$$"
LOCK_FILE="/run/lock/remnasetup-installer.lock"

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

cleanup() {
    # restore the previous installation if the swap was interrupted
    if [[ ( -e "$PREVIOUS_DIR" || -L "$PREVIOUS_DIR" ) && ! -e "$TARGET_DIR" && ! -L "$TARGET_DIR" ]]; then
        mv -T "$PREVIOUS_DIR" "$TARGET_DIR" || true
    fi
    [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]] && rm -rf "$TEMP_DIR"
    [[ -d "$STAGE_DIR" ]] && rm -rf "$STAGE_DIR"
    return 0
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

[[ "$(id -u)" == "0" ]] || fail "Run as root / Запустите от root (sudo -i)."
if [[ ! -f /etc/debian_version ]] || ! command -v apt-get >/dev/null 2>&1; then
    fail "Only Debian/Ubuntu (apt) are supported / Поддерживаются только Debian/Ubuntu."
fi
if [[ ! "$REF" =~ ^[A-Za-z0-9._/-]+$ || "$REF" == *..* ]]; then
    fail "REMNASETUP_REF contains unsafe characters."
fi

# DPkg::Lock::Timeout does not cover the package list lock of `apt-get update`: retry (up to 3 min).
apt_update() {
    local out i
    for ((i = 0; i < 36; i++)); do
        out=$(LC_ALL=C apt-get -qq -o DPkg::Lock::Timeout=180 update 2>&1) && return 0
        [[ $out == *"Could not get lock"* || $out == *"Unable to lock"* ]] || break
        sleep 5
    done
    printf '%s\n' "$out" >&2
    return 1
}

APT_UPDATED=0
need() { # command package
    command -v "$1" >/dev/null 2>&1 && return 0
    if ((APT_UPDATED == 0)); then
        apt_update || fail "apt-get update failed."
        APT_UPDATED=1
    fi
    info "Installing $2..."
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=180 install -y -qq "$2" >/dev/null ||
        fail "Could not install $2."
}
need flock util-linux
need curl curl
need tar tar

mkdir -p "$(dirname "$LOCK_FILE")"
exec 9>"$LOCK_FILE" || fail "Could not open the installer lock."
flock -n 9 || fail "Another RemnaSetup installer is already running."

TEMP_DIR="$(mktemp -d)" || fail "Could not create a temporary directory."

info "Downloading RemnaSetup (${REPO}@${REF})..."
curl -fsSL --retry 3 --connect-timeout 15 "$ARCHIVE_URL" -o "$TEMP_DIR/repo.tar.gz" ||
    fail "Download failed; the existing installation was not changed."
mkdir -p "$TEMP_DIR/extract"
tar -xzf "$TEMP_DIR/repo.tar.gz" -C "$TEMP_DIR/extract" ||
    fail "The archive is invalid; the existing installation was not changed."

shopt -s nullglob
roots=("$TEMP_DIR/extract"/*/)
shopt -u nullglob
((${#roots[@]} == 1)) || fail "Unexpected archive layout."
SOURCE_DIR="${roots[0]%/}/remnasetup"

for required in remnasetup.sh scripts/common/colors.sh scripts/common/functions.sh \
    scripts/common/languages.sh scripts/common/panel.sh scripts/common/node.sh \
    scripts/common/warp.sh scripts/common/acme-hook.sh data/docker/node-compose.yml \
    data/nginx/selfsteal.conf data/site/index.html; do
    [[ -f "$SOURCE_DIR/$required" ]] || fail "Missing file in the archive: remnasetup/$required"
done

syntax_failed=0
while IFS= read -r -d '' f; do
    bash -n "$f" || syntax_failed=1
done < <(find "$SOURCE_DIR" -type f -name '*.sh' -print0)
((syntax_failed == 0)) || fail "A script in the archive has a syntax error; nothing was changed."

[[ -f "${roots[0]%/}/hidepid.sh" ]] || fail "Missing file in the archive: hidepid.sh"
bash -n "${roots[0]%/}/hidepid.sh" || fail "hidepid.sh has a syntax error; nothing was changed."

mkdir -p "$STAGE_DIR" || fail "Could not create the staging directory."
cp -a "$SOURCE_DIR/." "$STAGE_DIR/" || fail "Could not stage the files."
# RemnaSetup applies hidepid=2 on every start; the script lives once, in the repo root
cp "${roots[0]%/}/hidepid.sh" "$STAGE_DIR/scripts/common/hidepid.sh" || fail "Could not stage hidepid.sh."
# keep the chosen menu language
[[ -f "$TARGET_DIR/.language" ]] && cp -p "$TARGET_DIR/.language" "$STAGE_DIR/.language"

chown -R root:root "$STAGE_DIR"
find "$STAGE_DIR" -type d -exec chmod 755 {} +
find "$STAGE_DIR" -type f -exec chmod 644 {} +
find "$STAGE_DIR" -type f -name '*.sh' -exec chmod 755 {} +

if [[ -e "$TARGET_DIR" || -L "$TARGET_DIR" ]]; then
    mv -T "$TARGET_DIR" "$PREVIOUS_DIR" || fail "Could not move the existing installation aside."
fi
if ! mv -T "$STAGE_DIR" "$TARGET_DIR"; then
    [[ -e "$PREVIOUS_DIR" ]] && mv -T "$PREVIOUS_DIR" "$TARGET_DIR"
    fail "Could not activate the new installation; the previous one was restored."
fi
rm -rf "$PREVIOUS_DIR"
rm -rf "$TEMP_DIR"
TEMP_DIR=""
trap - EXIT INT TERM HUP

info "Installed to ${TARGET_DIR}. Starting RemnaSetup..."
cd "$TARGET_DIR" || exit 1
# stdin from the terminal: the menu must not read the rest of a `curl | bash` pipe
if { : </dev/tty; } 2>/dev/null; then
    exec bash "$TARGET_DIR/remnasetup.sh" "$@" </dev/tty
fi
exec bash "$TARGET_DIR/remnasetup.sh" "$@"
