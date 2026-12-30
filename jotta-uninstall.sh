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

ASSUME_YES=0
DRY_RUN=0
REMOVE_SYNC_FOLDER=0
DO_LOGOUT=0
FAILED=0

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
USER_HOME=""     # invoking user's home directory (not /root under sudo)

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
  # jotta-setup.sh writes completion and bookmarks to the invoking user's
  # home; under sudo $HOME can be /root, so resolve it the same way here.
  USER_HOME="$(getent passwd "$INVOKING_USER" 2>/dev/null | cut -d: -f6 || true)"
  [[ -n "$USER_HOME" && -d "$USER_HOME" ]] || USER_HOME="$HOME"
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
  # -y must not reset credentials on its own: under -y only --logout does.
  if [[ $DO_LOGOUT -eq 1 ]] || { [[ $ASSUME_YES -eq 0 ]] && confirm "Log out (jotta-cli logout — resets credentials and stops backups)?"; }; then
    run jotta-cli logout
    log "Credentials reset on this device. Cloud data is untouched."
  fi
}

# ---------------------------------------------------------------------------
# Shell completion helpers
# Earlier versions appended the whole output of 'jotta-cli completion' to the
# rc file; now it is one marked line. These helpers are identical in
# jotta-setup.sh and jotta-uninstall.sh.
# ---------------------------------------------------------------------------
STRIPPED_BLOCKS=0

# Print <file> without any exact, contiguous copy of the lines in <blockfile>.
# Sets STRIPPED_BLOCKS to the number of copies left out.
strip_block() {  # strip_block <file> <blockfile>
  local file="$1" blockfile="$2" i=0 j n m
  local -a lines block
  STRIPPED_BLOCKS=0
  mapfile -t lines < "$file"
  mapfile -t block < "$blockfile"
  n=${#lines[@]}
  m=${#block[@]}
  while (( i < n )); do
    if (( m > 0 && i + m <= n )) && [[ "${lines[i]}" == "${block[0]}" ]]; then
      j=1
      while (( j < m )) && [[ "${lines[i+j]}" == "${block[j]}" ]]; do j=$((j+1)); done
      if (( j == m )); then
        i=$((i+m))
        STRIPPED_BLOCKS=$((STRIPPED_BLOCKS+1))
        continue
      fi
    fi
    printf '%s\n' "${lines[i]}"
    i=$((i+1))
  done
}

# The one line that jotta-setup.sh adds to the rc file to load completion.
# jotta-uninstall.sh removes exactly this line and nothing else.
completion_line() {  # completion_line <shell>
  local marker="# added by jotta-setup"
  case "$1" in
    bash|zsh) echo "command -v jotta-cli >/dev/null 2>&1 && source <(jotta-cli completion $1)  $marker" ;;
    fish)     echo "command -q jotta-cli; and jotta-cli completion fish | source  $marker" ;;
    *)        return 1 ;;
  esac
}

# First line of the script that 'jotta-cli completion <shell>' generates.
legacy_completion_pattern() {  # legacy_completion_pattern <shell>
  case "$1" in
    bash) echo '^# bash completion( V2)? for jotta-cli' ;;
    zsh)  echo '^#compdef jotta-cli' ;;
    fish) echo '^# fish completion for jotta-cli' ;;
    *)    return 1 ;;
  esac
}

has_legacy_completion() {  # has_legacy_completion <shell> <rcfile>
  local pattern
  pattern="$(legacy_completion_pattern "$1")" || return 1
  grep -qE -- "$pattern" "$2" 2>/dev/null
}

# Remove old generated completion blocks from <rcfile>, in place. Only exact
# copies of what the installed jotta-cli generates are removed; anything else
# is left alone and reported, so no unrelated line is ever deleted.
strip_legacy_completion() {  # strip_legacy_completion <shell> <rcfile>
  local shell="$1" rcfile="$2" blockfile tmp
  STRIPPED_BLOCKS=0
  has_legacy_completion "$shell" "$rcfile" || return 0
  blockfile="$(mktemp)"
  tmp="$(mktemp)"
  if is_installed; then
    jotta-cli completion "$shell" > "$blockfile" 2>/dev/null || : > "$blockfile"
  fi
  strip_block "$rcfile" "$blockfile" > "$tmp"
  if (( STRIPPED_BLOCKS > 0 )); then
    # Writing into the existing file keeps its owner and permissions.
    cat "$tmp" > "$rcfile"
    log "Removed $STRIPPED_BLOCKS old generated completion block(s) from $rcfile"
  fi
  rm -f "$blockfile" "$tmp"
  if has_legacy_completion "$shell" "$rcfile"; then
    warn "An old generated completion block is still in $rcfile."
    warn "It does not match what this jotta-cli version generates; remove it by hand."
  fi
}

# ---------------------------------------------------------------------------
# Step 4: remove shell completion lines
# ---------------------------------------------------------------------------
remove_completion() {
  local rcfile shell line tmp rc has_line=0 has_legacy=0
  shell="$(basename "${SHELL:-/bin/bash}")"
  case "$shell" in
    bash) rcfile="$USER_HOME/.bashrc" ;;
    zsh)  rcfile="$USER_HOME/.zshrc" ;;
    fish) rcfile="$USER_HOME/.config/fish/config.fish" ;;
    *)  warn "Unknown shell '$shell'; check rc files manually for completion lines"; return 0 ;;
  esac
  [[ -f "$rcfile" ]] || return 0
  line="$(completion_line "$shell")"
  grep -qxF -- "$line" "$rcfile" 2>/dev/null && has_line=1
  has_legacy_completion "$shell" "$rcfile" && has_legacy=1
  [[ $has_line -eq 1 || $has_legacy -eq 1 ]] || return 0
  confirm "Remove jotta-cli shell completion from $rcfile?" || return 0
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m remove jotta-cli completion from %s (backup kept)\n' "$rcfile"
    return 0
  fi
  # cp -p and in-place edits keep the file's owner, also under sudo.
  cp -p "$rcfile" "$rcfile.jotta-uninstall.bak"
  strip_legacy_completion "$shell" "$rcfile"
  # Drop only the exact line that setup added; any other line that mentions
  # jotta-cli is the user's own.
  tmp="$(mktemp)"
  rc=0
  grep -vxF -- "$line" "$rcfile" > "$tmp" || rc=$?
  if [[ $rc -gt 1 ]]; then
    rm -f "$tmp"
    return "$rc"
  fi
  cat "$tmp" > "$rcfile"
  rm -f "$tmp"
  log "Removed completion (backup: $rcfile.jotta-uninstall.bak)"
}

# ---------------------------------------------------------------------------
# Step 5: remove file-manager bookmark
# ---------------------------------------------------------------------------
remove_bookmark() {
  local bookmarks="$USER_HOME/.config/gtk-3.0/bookmarks"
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
      local h found=0
      for h in yay paru trizen pikaur; do
        if command -v "$h" >/dev/null 2>&1; then run "$h" -R jotta-cli; found=1; break; fi
      done
      [[ $found -eq 1 ]] || warn "No AUR helper found; remove manually: pacman -R jotta-cli"
      ;;
    fallback)
      warn "Binary install; remove manually: rm -f /usr/local/bin/jotta-cli /usr/local/bin/jottad"
      priv rm -f /usr/local/bin/jotta-cli /usr/local/bin/jottad
      ;;
  esac
  # run/priv swallow command errors, so verify the result ourselves.
  hash -r
  if [[ $DRY_RUN -ne 1 ]] && is_installed; then
    err "jotta-cli is still installed; see the package manager output above."
    FAILED=1
    return 1
  fi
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
      oldkeys="$(rpm -q gpg-pubkey --qf '%{NAME}-%{VERSION}-%{RELEASE} %{SUMMARY}\n' 2>/dev/null | grep -i jotta | cut -d' ' -f1 || true)"
      for k in $oldkeys; do priv rpm -e "$k"; done
      ;;
    suse)
      priv zypper --non-interactive removerepo jotta-cli || true
      priv rm -f /etc/zypp/repos.d/jotta-cli.repo
      local oldkeys k
      oldkeys="$(rpm -q gpg-pubkey --qf '%{NAME}-%{VERSION}-%{RELEASE} %{SUMMARY}\n' 2>/dev/null | grep -i jotta | cut -d' ' -f1 || true)"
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
  if [[ $REMOVE_SYNC_FOLDER -ne 1 ]]; then
    log "Local folder kept at $root (pass --remove-sync to request deletion)"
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
  $PROGNAME --sync-root PATH   the local sync folder that --remove-sync refers to
  $PROGNAME --logout           also run jotta-cli logout (reset credentials)
  $PROGNAME --remove-sync      request deletion of the folder given by --sync-root
                               (a typed 'yes' confirmation is still required)
  $PROGNAME -y | --yes         answer yes to every step except logout and
                               folder deletion (those need their own flags)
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
      --sync-root)
        [[ $# -ge 2 ]] || { err "--sync-root needs a PATH"; usage; exit 1; }
        sync_root="$2"; shift ;;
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

  if [[ $FAILED -eq 1 ]]; then
    err "Uninstall finished with errors; see the messages above."
    exit 1
  fi

  cat <<'EOF'

  Uninstall complete.
  * Nothing on jottacloud.com was deleted.
  * Backed-up files remain in the cloud (Backup tab on the web page).
  * If you also want to delete cloud data, use the web interface or trash:
    https://www.jottacloud.com  (trash keeps deleted files for a period)
EOF
}

main "$@"
