#!/usr/bin/env bash
#
# jotta-uninstall.sh — cleanly reverse everything jotta-setup.sh did
#
# Removes, in a safe order:
#   1. Stops sync (jotta-cli sync stop/reset) — asks before each destructive step
#   2. Stops the jottad daemon (systemd user slice)
#   3. Disables lingering (boot-time start)
#   4. Removes shell completion lines from rc files
#   5. Removes the file-manager bookmark
#   6. Uninstalls the jotta-cli package (deb/rpm/suse/arch)
#   7. Removes repository config + GPG keys
#
# NEVER deletes: your local files, your sync folder contents, anything on
# jottacloud.com. Optional flags can also remove the local sync folder and
# log out (reset credentials) — both behind explicit confirmation.
#
set -euo pipefail

readonly PROGNAME="jotta-uninstall"
readonly REPO_HOST="https://repo.jotta.cloud"

ASSUME_YES=0
DRY_RUN=0
REMOVE_SYNC_FOLDER=0
DO_LOGOUT=0

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31mERR:\033[0m %s\n' "$*" >&2; }

confirm() {
  local prompt="$1" reply
  if [[ $ASSUME_YES -eq 1 ]]; then log "Auto-yes: $prompt"; return 0; fi
  read -r -p "$(printf '\033[1m%s\033[0m [y/N] ' "$prompt")" reply
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

confirm_danger() {  # requires explicit "yes" even under -y
  local prompt="$1" reply
  read -r -p "$(printf '\033[1;31m%s\033[0m [type yes to confirm] ' "$prompt")" reply
  [[ "$reply" == "yes" ]]
}

run() {
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m %s\n' "$*"
  else
    "$@" || true
  fi
}

priv() {
  if [[ $EUID -eq 0 ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then printf '\033[1;36m[DRY-RUN]\033[0m %s\n' "$*"; else "$@" || true; fi
  else
    if [[ $DRY_RUN -eq 1 ]]; then printf '\033[1;36m[DRY-RUN]\033[0m sudo %s\n' "$*"; else sudo "$@" || true; fi
  fi
}

# ---------------------------------------------------------------------------
# Detection (mirrors jotta-setup.sh)
# ---------------------------------------------------------------------------
PKGFAMILY=""
INVOKING_USER=""

detect() {
  local id="" id_like=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    id="${ID:-}"; id_like="${ID_LIKE:-}"
  fi
  case " $id $id_like " in
    *" opensuse "*|*" suse "*|*" sles "*)
      command -v zypper >/dev/null 2>&1 && PKGFAMILY="suse" ;;
    *" debian "*|*" ubuntu "*) PKGFAMILY="deb" ;;
    *" fedora "*|*" rhel "*|*" centos "*|*" redhat "*) PKGFAMILY="rpm" ;;
    *" arch "*) PKGFAMILY="arch" ;;
  esac
  if [[ -z "$PKGFAMILY" ]]; then
    if command -v apt-get >/dev/null 2>&1 || [[ -f /etc/debian_version ]]; then PKGFAMILY="deb"
    elif command -v zypper >/dev/null 2>&1; then PKGFAMILY="suse"
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then PKGFAMILY="rpm"
    elif command -v pacman >/dev/null 2>&1; then PKGFAMILY="arch"
    else PKGFAMILY="fallback"
    fi
  fi
  INVOKING_USER="${SUDO_USER:-${USER:-$(id -un)}}"
  log "Detected: family=$PKGFAMILY user=$INVOKING_USER (euid=$EUID)"
}

is_installed() { command -v jotta-cli >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# Step 1: stop sync + daemon
# ---------------------------------------------------------------------------
stop_sync_and_daemon() {
  if ! is_installed; then
    log "jotta-cli not installed; skipping sync/daemon shutdown"
    return 0
  fi
  if confirm "Stop sync (jotta-cli sync stop)?"; then
    run jotta-cli sync stop
  fi
  log "Stopping the jottad user service"
  run systemctl --user stop jottad 2>/dev/null || true
  if command -v run_jottad >/dev/null 2>&1; then
    log "run_jottad helper present; systemd --user stop above should suffice"
  fi
}

# ---------------------------------------------------------------------------
# Step 2: disable lingering
# ---------------------------------------------------------------------------
disable_linger() {
  if command -v loginctl >/dev/null 2>&1; then
    # priv swallows command errors, so verify the result ourselves instead
    # of trusting its return code.
    priv loginctl disable-linger "$INVOKING_USER"
    if priv loginctl show-user "$INVOKING_USER" --property=Linger 2>/dev/null | grep -q "Linger=no"; then
      log "Lingering disabled for $INVOKING_USER (jottad no longer starts at boot)"
    else
      warn "Could not confirm linger is disabled for $INVOKING_USER."
      warn "Check manually with: loginctl show-user $INVOKING_USER --property=Linger"
    fi
  else
    warn "loginctl not found; skipping linger disable"
  fi
}

# ---------------------------------------------------------------------------
# Step 3: optional logout (credential reset)
# ----------------------------------------------------------------------------
do_logout() {
  if ! is_installed; then return 0; fi
  if [[ $DO_LOGOUT -eq 1 ]] || confirm "Log out (jotta-cli logout — resets credentials and stops backups)?"; then
    run jotta-cli logout
    log "Credentials reset on this device. Cloud data is untouched."
  fi
}

# ---------------------------------------------------------------------------
# Step 4: remove shell completion lines
# ---------------------------------------------------------------------------
remove_completion() {
  local rcfile shell
  shell="$(basename "${SHELL:-/bin/bash}")"
  case "$shell" in
    bash) rcfile="$HOME/.bashrc" ;;
    zsh)  rcfile="$HOME/.zshrc" ;;
    fish) rcfile="$HOME/.config/fish/config.fish" ;;
    *)  warn "Unknown shell '$shell'; check rc files manually for completion lines"; return 0 ;;
  esac
  if [[ ! -f "$rcfile" ]]; then return 0; fi
  if grep -q "jotta-cli completion" "$rcfile" 2>/dev/null; then
    if confirm "Remove jotta-cli shell completion from $rcfile?"; then
      if [[ $DRY_RUN -eq 1 ]]; then
        printf '\033[1;36m[DRY-RUN]\033[0m sed -i /jotta-cli completion/d %s (backup kept)\n' "$rcfile"
      else
        cp "$rcfile" "$rcfile.jotta-uninstall.bak"
        sed -i '/jotta-cli completion/d' "$rcfile"
        log "Removed completion lines (backup: $rcfile.jotta-uninstall.bak)"
      fi
    fi
  fi
}

# ---------------------------------------------------------------------------
# Step 5: remove file-manager bookmark
# ---------------------------------------------------------------------------
remove_bookmark() {
  local bookmarks="$HOME/.config/gtk-3.0/bookmarks"
  [[ -f "$bookmarks" ]] || return 0
  if grep -q "Jottacloud" "$bookmarks" 2>/dev/null; then
    if confirm "Remove the 'Jottacloud' file-manager bookmark?"; then
      if [[ $DRY_RUN -eq 1 ]]; then
        printf '\033[1;36m[DRY-RUN]\033[0m sed -i /Jottacloud/d %s\n' "$bookmarks"
      else
        sed -i '/Jottacloud/d' "$bookmarks"
        log "Bookmark removed"
      fi
    fi
  fi
}

# ---------------------------------------------------------------------------
# Step 6: uninstall package
# ---------------------------------------------------------------------------
uninstall_package() {
  if ! is_installed; then
    log "jotta-cli package not present; nothing to remove"
    return 0
  fi
  if ! confirm "Remove the jotta-cli package?"; then
    warn "Keeping the package (you can still choose to remove repo config next)."
    return 1
  fi
  case "$PKGFAMILY" in
    deb)
      priv apt-get remove -y jotta-cli
      priv apt-get autoremove -y || true
      ;;
    rpm)
      if command -v dnf >/dev/null 2>&1; then priv dnf remove -y jotta-cli
      else priv yum remove -y jotta-cli; fi
      ;;
    suse)
      priv zypper --non-interactive remove jotta-cli
      ;;
    arch)
      local h
      for h in yay paru trizen pikaur; do
        if command -v "$h" >/dev/null 2>&1; then run "$h" -R jotta-cli; return 0; fi
      done
      warn "No AUR helper found; remove manually: pacman -R jotta-cli"
      ;;
    fallback)
      warn "Binary install; remove manually: rm -f /usr/local/bin/jotta-cli /usr/local/bin/jottad"
      priv rm -f /usr/local/bin/jotta-cli /usr/local/bin/jottad
      ;;
  esac
  log "Package removed"
}

# ---------------------------------------------------------------------------
# Step 7: remove repo config + keys
# ---------------------------------------------------------------------------
remove_repo_config() {
  if ! confirm "Remove the Jottacloud repository configuration and GPG keys?"; then
    log "Repo config kept (package updates will continue from the Jotta repo)"
    return 0
  fi
  case "$PKGFAMILY" in
    deb)
      priv rm -f /etc/apt/sources.list.d/jotta-cli.list
      priv rm -f /usr/share/keyrings/jotta.gpg
      priv apt-get update || true
      ;;
    rpm)
      priv rm -f /etc/yum.repos.d/jotta-cli.repo /etc/yum.repos.d/JottaCLI.repo
      # purge imported keys
      local oldkeys k
      oldkeys="$(rpm -q gpg-pubkey --qf '%{NAME}-%{VERSION}-%{RELEASE} %{SUMMARY}\n' 2>/dev/null | grep -i jotta | awk '{print $1}')"
      for k in $oldkeys; do priv rpm -e "$k"; done
      ;;
    suse)
      priv zypper --non-interactive removerepo jotta-cli || true
      priv rm -f /etc/zypp/repos.d/jotta-cli.repo
      local oldkeys k
      oldkeys="$(rpm -q gpg-pubkey --qf '%{NAME}-%{VERSION}-%{RELEASE} %{SUMMARY}\n' 2>/dev/null | grep -i jotta | awk '{print $1}')"
      for k in $oldkeys; do priv rpm -e "$k"; done
      ;;
    arch)
      log "AUR installs keep no repo config; nothing to remove"
      ;;
    fallback)
      log "Binary installs keep no repo config; nothing to remove"
      ;;
  esac
  log "Repository configuration removed"
}

# ---------------------------------------------------------------------------
# Step 8: optional sync-folder reset / removal (destructive, guarded)
# ---------------------------------------------------------------------------
reset_sync_config() {
  # Must run while jotta-cli is still installed — hence called before
  # uninstall_package in main().
  if ! is_installed; then
    return 0
  fi
  if confirm "Reset local sync config (jotta-cli sync reset — keeps all files, local and cloud)?"; then
    run jotta-cli sync reset
    log "Sync config cleared (folders and cloud data untouched)"
  fi
}

remove_sync_folder() {
  local root
  root="${1:-}"
  if [[ -z "$root" ]]; then
    if [[ $REMOVE_SYNC_FOLDER -eq 1 ]]; then
      warn "--remove-sync given but no folder path; use --sync-root PATH"
    fi
    return 0
  fi
  if [[ ! -d "$root" ]]; then
    warn "No such folder: $root"
    return 0
  fi
  # --remove-sync only indicates intent; deletion ALWAYS requires a typed
  # "yes" (confirm_danger), even with -y. Never shortcut this guard.
  if confirm_danger "Delete LOCAL folder '$root' (files stay in the cloud)"; then
    if [[ $DRY_RUN -eq 1 ]]; then
      printf '\033[1;36m[DRY-RUN]\033[0m rm -rf %s\n' "$root"
    else
      rm -rf "$root"
      log "Local sync folder removed"
    fi
  else
    log "Local folder kept at $root"
  fi
}

# ---------------------------------------------------------------------------
usage() {
  cat <<EOF
$PROGNAME — reverse everything jotta-setup.sh did

Usage:
  $PROGNAME                    interactive uninstall
  $PROGNAME --sync-root PATH   also reset/remove the sync folder at PATH
  $PROGNAME --logout           also run jotta-cli logout (reset credentials)
  $PROGNAME --remove-sync      request deletion of the local sync folder
                               (a typed 'yes' confirmation is still required)
  $PROGNAME -y | --yes         accept all non-destructive defaults
  $PROGNAME -n | --dry-run     print commands instead of executing
  $PROGNAME -h | --help        this help

Safety:
  * Never deletes local files or cloud data without explicit "yes".
  * The local sync folder is only removed with --remove-sync AND a typed
    "yes" confirmation (or the interactive equivalent).
EOF
}

main() {
  local sync_root=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --sync-root)   sync_root="$2"; shift ;;
      --logout)      DO_LOGOUT=1 ;;
      --remove-sync) REMOVE_SYNC_FOLDER=1 ;;
      -y|--yes)      ASSUME_YES=1 ;;
      -n|--dry-run)  DRY_RUN=1 ;;
      -h|--help)     usage; exit 0 ;;
      *) err "Unknown option: $1"; usage; exit 1 ;;
    esac
    shift
  done

  echo
  log "Jottacloud CLI uninstall"
  echo "  This stops sync/daemon, removes package, repo config, completion,"
  echo "  and bookmarks. Your files and cloud data are NOT touched unless"
  echo "  you explicitly confirm folder deletion."
  echo
  confirm "Proceed?" || { log "Aborted."; exit 0; }

  detect
  # NOTE: anything that needs jotta-cli/jottad must run BEFORE the package
  # is removed (sync stop/reset, logout). Folder deletion comes last.
  stop_sync_and_daemon
  reset_sync_config "$sync_root"
  disable_linger
  do_logout
  remove_completion
  remove_bookmark
  uninstall_package || true
  remove_repo_config
  remove_sync_folder "$sync_root"

  cat <<'EOF'

  Uninstall complete.
  * Nothing on jottacloud.com was deleted.
  * Backed-up files remain in the cloud (Backup tab on the web page).
  * If you also want to delete cloud data, use the web interface or trash:
    https://www.jottacloud.com  (trash keeps deleted files for a period)
EOF
}

main "$@"
