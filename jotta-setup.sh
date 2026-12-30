#!/usr/bin/env bash
#
# jotta-setup.sh — universal Jottacloud CLI setup & folder-integration tool
#
# Automates the documented installation of the Jottacloud command-line tool
# (jotta-cli / jottad) on any Linux distro, then guides the user through
# login and folder integration (sync folder or backup folder).
#
# Supported package paths:
#   deb-based  : Debian, Ubuntu and derivatives      (repo.jotta.cloud/debian)
#   rpm-based  : RHEL, Fedora, CentOS, Alma, Rocky   (repo.jotta.cloud/redhat)
#   suse-based : openSUSE Leap / Tumbleweed, SLES    (repo.jotta.cloud/redhat via zypper)
#   arch-based : Arch Linux and derivatives          (AUR package jotta-cli)
#   fallback   : any other distro -> pre-compiled binaries from the Jottacloud archive
#
# Docs: https://docs.jottacloud.com/en/collections/178055-our-command-line-tool
#
set -euo pipefail

readonly PROGNAME="jotta-setup"
readonly REPO_HOST="https://repo.jotta.cloud"
readonly REPO_GPG="${REPO_HOST}/jotta.gpg"
readonly TOKEN_URL="https://www.jottacloud.com/web/secure"

# ---------------------------------------------------------------------------
# Globals set during detection
# ---------------------------------------------------------------------------
ARCH=""          # amd64 | i386 | arm64 | armhf | unsupported
PKGFAMILY=""     # deb | rpm | suse | arch | fallback
OSPRETTY=""      # human-readable distro name
INVOKING_USER="" # user that should own login/sync (may differ under sudo)
USER_HOME=""     # invoking user's home directory (not /root under sudo)
SUDO=""
ASSUME_YES=0
DRY_RUN=0
TARGET_PATH=""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
err()  { printf '\033[1;31mERR:\033[0m %s\n' "$*" >&2; }

confirm() {  # confirm "question" -> returns 0 on yes
  local prompt="$1" reply
  if [[ $ASSUME_YES -eq 1 ]]; then log "Auto-yes: $prompt"; return 0; fi
  read -r -p "$(printf '\033[1m%s\033[0m [y/N] ' "$prompt")" reply
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

prompt() {  # prompt "question" "default" -> echoes answer
  local question="$1" def="${2:-}" answer
  if [[ $ASSUME_YES -eq 1 ]]; then echo "$def"; return 0; fi
  read -r -p "$question" answer
  echo "${answer:-$def}"
}

run() {  # run a command, respecting DRY_RUN
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m %s\n' "$*"
  else
    "$@"
  fi
}

priv() {  # prefix with sudo when needed
  if [[ $EUID -eq 0 ]]; then
    run "$@"
  else
    run $SUDO "$@"
  fi
}

write_priv_file() {  # write_priv_file <path> — content on stdin, written as root
  local path="$1"
  if [[ $DRY_RUN -eq 1 ]]; then
    cat >/dev/null
    printf '\033[1;36m[DRY-RUN]\033[0m write %s\n' "$path"
    return 0
  fi
  priv tee "$path" >/dev/null
}

# Files and folders this script creates in the user's home must belong to
# the user, also when the script runs under sudo.
own_by_user() {  # own_by_user <path>...
  [[ $EUID -eq 0 && "$INVOKING_USER" != "root" ]] || return 0
  chown "$INVOKING_USER:" "$@"
}

make_user_dir() {  # make_user_dir <dir> — like mkdir -p, owned by the user
  local dir="$1"
  [[ -d "$dir" ]] && return 0
  make_user_dir "$(dirname "$dir")"
  mkdir "$dir"
  own_by_user "$dir"
}

make_user_file() {  # make_user_file <file> — create it empty if missing
  local file="$1"
  [[ -e "$file" ]] && return 0
  make_user_dir "$(dirname "$file")"
  : > "$file"
  own_by_user "$file"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { err "Required command not found: $1"; exit 1; }
}

# ---------------------------------------------------------------------------
# Detection
# ---------------------------------------------------------------------------
detect_arch() {
  local m
  m="$(uname -m)"
  case "$m" in
    x86_64)        ARCH="amd64" ;;
    i386|i686)     ARCH="i386" ;;
    aarch64|arm64) ARCH="arm64" ;;
    armv6l|armv7l|armhf) ARCH="armhf" ;;
    *)
      ARCH="unsupported"
      err "Unsupported architecture: $m (supported: amd64, i386, arm64, armhf)"
      ;;
  esac
}

detect_pkgfamily() {
  local id="" id_like=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OSPRETTY="${PRETTY_NAME:-Linux}"
    id="${ID:-}"
    id_like="${ID_LIKE:-}"
  else
    OSPRETTY="Unknown Linux"
  fi

  # Tier 1: explicit distro identity (most reliable — a stray foreign package
  # manager on the system cannot misroute us).
  case " $id $id_like " in
    *" opensuse "*|*" opensuse-tumbleweed "*|*" opensuse-leap "*|*" suse "*|*" sles "*)
      command -v zypper >/dev/null 2>&1 && PKGFAMILY="suse" ;;
    *" debian "*|*" ubuntu "*)
      PKGFAMILY="deb" ;;
    *" fedora "*|*" rhel "*|*" centos "*|*" redhat "*)
      PKGFAMILY="rpm" ;;
    *" arch "*)
      PKGFAMILY="arch" ;;
  esac

  # Tier 2: fall back to whichever package manager is present.
  if [[ -z "${PKGFAMILY:-}" ]]; then
    if command -v apt-get >/dev/null 2>&1 || [[ -f /etc/debian_version ]]; then
      PKGFAMILY="deb"
    elif command -v zypper >/dev/null 2>&1; then
      PKGFAMILY="suse"
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
      PKGFAMILY="rpm"
    elif command -v pacman >/dev/null 2>&1; then
      PKGFAMILY="arch"
    else
      PKGFAMILY="fallback"
    fi
  fi
}

detect_priv() {
  if command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  else
    SUDO=""
    [[ $EUID -eq 0 ]] || { err "Not root and sudo not available."; exit 1; }
  fi
  local user
  user="${SUDO_USER:-${USER:-}}"
  [[ -n "$user" ]] || user="$(id -un)"
  INVOKING_USER="$user"
  # Resolve the invoking user's home directory. Under sudo, $HOME is /root
  # but files (sync folder, shell completion, GTK bookmarks) belong to the
  # invoking user, not root.
  USER_HOME="$(getent passwd "$INVOKING_USER" 2>/dev/null | cut -d: -f6)"
  [[ -n "$USER_HOME" && -d "$USER_HOME" ]] || USER_HOME="$HOME"
}

show_environment() {
  log "Detected environment:"
  echo "    OS/arch   : $OSPRETTY ($ARCH)"
  echo "    Family    : $PKGFAMILY"
  echo "    User      : $INVOKING_USER (euid=$EUID, home=$USER_HOME)"
}

# ---------------------------------------------------------------------------
# Install: deb-based (Debian, Ubuntu and derivatives)
# Per: Jottacloud CLI for Linux - Debian Packages
# ---------------------------------------------------------------------------
install_deb() {
  log "Installing jotta-cli from the official Jottacloud apt repository"
  log "Refreshing package index"
  priv apt-get update
  log "Installing dependencies (curl apt-transport-https ca-certificates)"
  priv apt-get install -y curl apt-transport-https ca-certificates
  log "Obtaining the repository signing key"
  priv curl -fsSL "$REPO_GPG" -o /usr/share/keyrings/jotta.gpg
  log "Adding repository to apt sources"
  echo "deb [signed-by=/usr/share/keyrings/jotta.gpg] $REPO_HOST/debian debian main" \
    | write_priv_file /etc/apt/sources.list.d/jotta-cli.list
  log "Refreshing package index"
  priv apt-get update
  log "Installing jotta-cli"
  priv apt-get install -y jotta-cli
}

refresh_deb_key() {
  log "Refreshing the Jottacloud GPG key (fixes expired-key warnings)"
  priv curl -fsSL "$REPO_GPG" -o /usr/share/keyrings/jotta.gpg
  echo "deb [signed-by=/usr/share/keyrings/jotta.gpg] $REPO_HOST/debian debian main" \
    | write_priv_file /etc/apt/sources.list.d/jotta-cli.list
  priv apt-get update
}

# ---------------------------------------------------------------------------
# Shared RPM repo + key management (dnf/yum and zypper)
# The same ed25519 key (jotta.gpg) signs both packages and repomd.xml.
# jotta.gpg is binary; rpm --import needs ASCII armor, so we convert via GPG.
# ---------------------------------------------------------------------------

# Remove all Jotta GPG keys from the rpm database. The key is recognised by
# its summary (the owner name); the package name holds only the key id.
purge_rpm_keys() {
  local oldkeys=() k
  while IFS= read -r k; do
    [[ -n "$k" ]] && oldkeys+=("$k")
  done < <(rpm -q gpg-pubkey --qf '%{NAME}-%{VERSION}-%{RELEASE} %{SUMMARY}\n' 2>/dev/null \
             | grep -i jotta | cut -d' ' -f1)
  [[ ${#oldkeys[@]} -gt 0 ]] || return 0
  for k in "${oldkeys[@]}"; do
    log "Removing old key $k"
    priv rpm -e "$k" || warn "Could not remove old key $k (may not exist)"
  done
}

# Download the binary signing key, convert to ASCII armor via GPG, and import
# Download the binary signing key, convert to ASCII armor, and import into
# the rpm database. Uses an isolated temporary GNUPGHOME so the user's
# personal keyring is never touched, and only the Jottacloud key is exported
# (not every key in the user's keyring). The armor file is a mktemp file
# (0600, no symlink/race window) because rpm --import cannot read from stdin
# on openSUSE/SUSE.
import_rpm_key() {
  require_cmd curl
  require_cmd gpg
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m curl -fsSL %s | GNUPGHOME=tmphome gpg --import && GNUPGHOME=tmphome gpg --export --armor > tmpfile && %s rpm --import tmpfile\n' \
      "$REPO_GPG" "${SUDO:-sudo}"
    return 0
  fi
  local tmphome keyfile
  tmphome="$(mktemp -d)"
  chmod 700 "$tmphome"
  keyfile="$(mktemp)"
  curl -fsSL "$REPO_GPG" | GNUPGHOME="$tmphome" gpg --batch --import
  GNUPGHOME="$tmphome" gpg --batch --export --armor > "$keyfile"
  priv rpm --import "$keyfile"
  rm -f "$keyfile"
  rm -rf "$tmphome"
}

# Generate the .repo file content. Shared by dnf/yum and zypper.
# gpgkey points to the URL so the package manager can re-fetch if needed;
# the key is also pre-imported into the rpm DB via import_rpm_key().
rpm_repo_file() {
  cat <<EOF
[jotta-cli]
name=Jottacloud CLI
baseurl=$REPO_HOST/redhat
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=$REPO_GPG
EOF
}

# Write the .repo file to the correct location for the package manager.
write_rpm_repo() { # write_rpm_repo <dir>
  local dir="$1"
  priv mkdir -p "$dir"
  rpm_repo_file | write_priv_file "$dir/jotta-cli.repo"
}

# ---------------------------------------------------------------------------
# Install: rpm-based (RHEL, Fedora, CentOS, Alma, Rocky)
# ---------------------------------------------------------------------------
rpm_installer() {
  if command -v dnf >/dev/null 2>&1; then echo "dnf"; else echo "yum"; fi
}

install_rpm() {
  local pkgmgr
  pkgmgr="$(rpm_installer)"
  log "Installing jotta-cli from the official Jottacloud rpm repository ($pkgmgr)"
  log "Importing the repository signing key into rpm"
  import_rpm_key
  log "Writing /etc/yum.repos.d/jotta-cli.repo"
  write_rpm_repo /etc/yum.repos.d
  log "Installing jotta-cli"
  priv "$pkgmgr" install -y jotta-cli
}

refresh_rpm_key() {
  log "Purging the old GPG key and importing the current one"
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m rpm -q gpg-pubkey --qf ... | grep -i jotta (find old keys)\n'
  else
    purge_rpm_keys
  fi
  import_rpm_key
}

# ---------------------------------------------------------------------------
# Install: openSUSE / SUSE (zypper)
# ---------------------------------------------------------------------------
refresh_suse_key() {
  log "Refreshing the Jottacloud GPG key for rpm/zypper on openSUSE/SUSE"
  log "Removing any previously imported key, then importing the current one"
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m rpm -q gpg-pubkey --qf ... | grep -i jotta (find old keys)\n'
  else
    purge_rpm_keys
  fi
  import_rpm_key
  # Re-verify the repository against the new key.
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m zypper lr jotta-cli (check repo exists)\n'
    printf '\033[1;36m[DRY-RUN]\033[0m zypper --non-interactive --gpg-auto-import-keys refresh jotta-cli\n'
  elif priv zypper lr jotta-cli >/dev/null 2>&1; then
    log "Refreshing repository metadata to re-verify signatures"
    priv zypper --non-interactive --gpg-auto-import-keys refresh jotta-cli
  else
    warn "Repository 'jotta-cli' not defined; run '--install' to add it."
  fi
}

install_suse() {
  log "Installing jotta-cli on openSUSE/SUSE using the Jottacloud rpm repository"
  log "Importing the repository signing key into rpm"
  import_rpm_key
  log "Writing /etc/zypp/repos.d/jotta-cli.repo"
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m mkdir -p /etc/zypp/repos.d && tee /etc/zypp/repos.d/jotta-cli.repo\n'
  else
    write_rpm_repo /etc/zypp/repos.d
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m zypper --non-interactive refresh jotta-cli\n'
    printf '\033[1;36m[DRY-RUN]\033[0m zypper --non-interactive install jotta-cli\n'
  else
    log "Refreshing repository metadata"
    priv zypper --non-interactive refresh jotta-cli
    log "Installing jotta-cli"
    priv zypper --non-interactive install jotta-cli
  fi
}

# ---------------------------------------------------------------------------
# Install: Arch Linux and derivatives (AUR)
# Per: Jottacloud CLI for Linux - AUR Package
# ---------------------------------------------------------------------------
AUR_HELPER=""

detect_aur_helper() {
  # Check an explicit override first (JOTTA_AUR_HELPER=paru ./jotta-setup.sh ...),
  # then common AUR helpers in order of popularity. All of them share the
  # -S --needed interface, so the same invocation works for whichever is found.
  local h
  if [[ -n "${JOTTA_AUR_HELPER:-}" ]] && command -v "$JOTTA_AUR_HELPER" >/dev/null 2>&1; then
    AUR_HELPER="$JOTTA_AUR_HELPER"
    return 0
  fi
  for h in yay paru trizen pikaur; do
    if command -v "$h" >/dev/null 2>&1; then
      AUR_HELPER="$h"
      return 0
    fi
  done
  return 1
}

install_arch() {
  log "Installing jotta-cli from the AUR"
  if detect_aur_helper; then
    log "Using AUR helper: $AUR_HELPER"
    run "$AUR_HELPER" -S --needed jotta-cli
  else
    warn "No AUR helper found (checked: yay, paru, trizen, pikaur)."
    warn "Set JOTTA_AUR_HELPER=<name> to use a different one."
    warn "Manual fallback (makepkg):"
    cat <<'EOF'
    git clone https://aur.archlinux.org/jotta-cli.git /tmp/jotta-cli
    cd /tmp/jotta-cli && makepkg -si
EOF
    return 1
  fi
}

# ---------------------------------------------------------------------------
# Install fallback: pre-compiled binaries for any other distro
# Per: "What platforms and architectures are supported by Jottacloud CLI?"
# ---------------------------------------------------------------------------
install_fallback() {
  warn "No supported package manager detected on this system."
  warn "Falling back to pre-compiled binaries (manual updates required)."
  confirm "Download and install jotta-cli binaries into /usr/local/bin?" || return 1
  log "The download archive is available at:"
  echo "    https://repo.jotta.cloud/archives/  (see 'our archive' link in the docs)"
  warn "Automatic binary download is not implemented to avoid guessing URLs."
  warn "Please download the tarball for $ARCH from the archive, extract it,"
  warn "and place 'jotta-cli' and 'jottad' in /usr/local/bin, then re-run this script."
  return 1
}

refresh_repo_key() {
  case "$PKGFAMILY" in
    deb)  refresh_deb_key ;;
    rpm)  refresh_rpm_key ;;
    suse) refresh_suse_key ;;
    *)    err "Key refresh not supported for family: $PKGFAMILY" ;;
  esac
}

is_installed() { command -v jotta-cli >/dev/null 2>&1; }

install_cli() {
  if is_installed; then
    log "jotta-cli is already installed:"
    run jotta-cli version || true
    confirm "Run a package upgrade instead?" || return 0
    case "$PKGFAMILY" in
      deb)   priv apt-get install --only-upgrade -y jotta-cli ;;
      rpm)   priv "$(rpm_installer)" update -y jotta-cli ;;
      suse)  priv zypper --non-interactive update jotta-cli ;;
      arch)  if detect_aur_helper; then
               run "$AUR_HELPER" -S --needed jotta-cli
             else
               warn "Reinstall/upgrade via your AUR helper."
             fi ;;
      *)     warn "Binary installs must be updated manually." ;;
    esac
    return 0
  fi
  case "$PKGFAMILY" in
    deb)      install_deb ;;
    rpm)      install_rpm ;;
    suse)     install_suse ;;
    arch)     install_arch ;;
    fallback) install_fallback ;;
  esac
  log "Installation step finished."
}

# ---------------------------------------------------------------------------
# Post-install wiring
# ---------------------------------------------------------------------------
resolve_run_jottad() {
  # Return the absolute path of run_jottad, searching PATH and the standard
  # package binary dirs. A non-interactive login shell (su -, runuser -l)
  # may not source the user's full PATH, so we never rely on PATH lookup alone.
  local p d
  if p="$(command -v run_jottad 2>/dev/null)" && [[ -n "$p" ]]; then
    echo "$p"; return 0
  fi
  for d in /usr/bin /usr/sbin /usr/local/bin /bin; do
    if [[ -x "$d/run_jottad" ]]; then echo "$d/run_jottad"; return 0; fi
  done
  return 1
}

start_daemon() {
  local runner uid
  if ! runner="$(resolve_run_jottad)"; then
    warn "'run_jottad' not found on PATH or in /usr/bin, /usr/sbin, /usr/local/bin."
    warn "It ships with the jotta-cli package; re-run this step after installation."
    return 0
  fi
  uid="$(id -u "$INVOKING_USER")"
  log "Starting jottad in the systemd user slice (as $INVOKING_USER)"

  # Case 1: we already run as the target user (script invoked without sudo,
  # or with sudo -u). PATH and the user's session environment are intact —
  # run the helper directly, no login shell needed.
  if [[ "$(id -un)" == "$INVOKING_USER" ]]; then
    run "$runner" || warn "run_jottad failed; try running it from a normal terminal session."
    return 0
  fi

  # Case 2: elevated (sudo/root) on behalf of another user. jottad runs in a
  # systemd *user* slice, so it needs the user's session manager (XDG_RUNTIME_DIR
  # and the session D-Bus at $XDG_RUNTIME_DIR/bus). 'su - user' gives neither
  # and can fail or hang, so we don't use it.
  if [[ ! -d "/run/user/$uid" ]]; then
    log "No active systemd user session for $INVOKING_USER"
    log "Enabling lingering to start the user manager (also enables boot start)"
    enable_boot_start || true
    if [[ $DRY_RUN -ne 1 ]]; then
      local i=0
      while [[ ! -d "/run/user/$uid" && $i -lt 10 ]]; do sleep 1; i=$((i+1)); done
    fi
  fi
  if [[ -d "/run/user/$uid" || $DRY_RUN -eq 1 ]]; then
    if command -v runuser >/dev/null 2>&1; then
      # runuser without -l keeps a minimal env; we add XDG_RUNTIME_DIR so that
      # 'systemctl --user' inside run_jottad reaches the user's session manager.
      if [[ $DRY_RUN -eq 1 ]]; then
        printf '\033[1;36m[DRY-RUN]\033[0m runuser -u %s -- env XDG_RUNTIME_DIR=/run/user/%s %s\n' \
          "$INVOKING_USER" "$uid" "$runner"
      else
        runuser -u "$INVOKING_USER" -- env "XDG_RUNTIME_DIR=/run/user/$uid" "$runner" \
          || warn "run_jottad failed via runuser; log in as $INVOKING_USER and run: $runner"
      fi
    elif command -v sudo >/dev/null 2>&1; then
      # runuser is unavailable; since we are already root, sudo -u performs the
      # same privilege drop without any further password prompt.
      if [[ $DRY_RUN -eq 1 ]]; then
        printf '\033[1;36m[DRY-RUN]\033[0m sudo -u %s env XDG_RUNTIME_DIR=/run/user/%s %s\n' \
          "$INVOKING_USER" "$uid" "$runner"
      else
        sudo -u "$INVOKING_USER" env "XDG_RUNTIME_DIR=/run/user/$uid" "$runner" \
          || warn "run_jottad failed via sudo -u; log in as $INVOKING_USER and run: $runner"
      fi
    else
      warn "Neither 'runuser' nor 'sudo' available. Log in as $INVOKING_USER and run: $runner"
    fi
  else
    warn "Could not establish a systemd user session for $INVOKING_USER."
    warn "Log in as that user (lingering takes effect next boot) and run: $runner"
  fi
}

enable_boot_start() {
  log "Enabling jottad to start at boot (user session via systemd lingering)"
  require_cmd loginctl
  priv loginctl enable-linger "$INVOKING_USER"
  echo "    jottad now starts at boot time for $INVOKING_USER."
  echo "    See: https://wiki.archlinux.org/title/systemd/User#Automatic_start-up_of_systemd_user_instances"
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

enable_shell_completion() {
  # Adds one marked line that loads the completion at shell start-up.
  local shell rcfile line
  shell="$(basename "${SHELL:-/bin/bash}")"
  case "$shell" in
    bash) rcfile="$USER_HOME/.bashrc" ;;
    zsh)  rcfile="$USER_HOME/.zshrc" ;;
    fish) rcfile="$USER_HOME/.config/fish/config.fish" ;;
    *)    warn "Shell completion not supported for shell: $shell"; return 0 ;;
  esac
  line="$(completion_line "$shell")"
  confirm "Install shell completion for $shell?" || return 0
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m append to %s: %s\n' "$rcfile" "$line"
    return 0
  fi
  if ! is_installed; then err "jotta-cli not installed."; return 1; fi
  if has_legacy_completion "$shell" "$rcfile"; then
    cp -p "$rcfile" "$rcfile.jotta-setup.bak"
    log "Replacing the old generated completion (backup: $rcfile.jotta-setup.bak)"
    strip_legacy_completion "$shell" "$rcfile"
    if has_legacy_completion "$shell" "$rcfile"; then
      # Adding the new line now would leave two completions active.
      err "Completion not set up: remove the old block from $rcfile first, then run: $PROGNAME --completion"
      return 1
    fi
  fi
  if grep -qxF -- "$line" "$rcfile" 2>/dev/null; then
    log "Completion already set up in $rcfile."
    return 0
  fi
  make_user_file "$rcfile"
  printf '%s\n' "$line" >> "$rcfile"
  log "Completion added to $rcfile (takes effect in new shells)."
}

# ---------------------------------------------------------------------------
# Login
# ---------------------------------------------------------------------------
do_login() {
  is_installed || { err "jotta-cli is not installed."; return 1; }
  log "Logging in to Jottacloud"
  echo "    1) Accept the terms and conditions when prompted."
  echo "    2) You need a Personal Login Token."
  echo "       Generate one here: $TOKEN_URL"
  echo "    3) Choose a device name (suggestion: $(hostname))."
  confirm "Open the token page in a browser and continue?" || true
  if command -v xdg-open >/dev/null 2>&1; then
    run xdg-open "$TOKEN_URL" 2>/dev/null || true
  fi
  run jotta-cli login
}

# ---------------------------------------------------------------------------
# Folder integration
# ---------------------------------------------------------------------------
default_sync_root() {
  local desktop
  # xdg-user-dir returns root's dirs when run under sudo; only trust it
  # when we are the invoking user ourselves.
  if [[ "$(id -un)" == "$INVOKING_USER" ]]; then
    desktop="$(xdg-user-dir DESKTOP 2>/dev/null || true)"
    if [[ -n "${desktop}" && -d "${desktop}" ]]; then
      echo "${desktop}/Jottacloud"
      return
    fi
  fi
  echo "$USER_HOME/Jottacloud"
}

setup_sync_folder() {
  local root
  is_installed || { err "jotta-cli is not installed."; return 1; }
  log "Setting up the Jottacloud sync folder"
  if [[ -n "${TARGET_PATH:-}" ]]; then
    root="$TARGET_PATH"
  else
    root="$(prompt "Sync folder location [$(default_sync_root)]: " "$(default_sync_root)")"
  fi
  if [[ -e "$root" && -n "$(ls -A "$root" 2>/dev/null)" ]]; then
    warn "'$root' exists and is not empty."
    confirm "Continue anyway? jotta-cli may mirror remote deletions locally!" || return 1
  fi
  run mkdir -p "$root"
  run jotta-cli sync setup --root "$root"
  log "Starting continuous sync"
  run jotta-cli sync start
  cat <<EOF

    IMPORTANT (from the docs):
    * Only move the sync folder with: jotta-cli sync move NEW_FOLDER
    * Never move/delete it manually — jotta-cli may think files were deleted
      and mirror that deletion on jottacloud.com.
    * Watch activity with:  jotta-cli observe --sync
    * Stop sync with:       jotta-cli sync stop
    * Reset sync with:      jotta-cli sync reset   (does NOT delete files)
EOF
  add_filemanager_bookmark "$root" "Jottacloud"
}

add_backup_folder() {
  local folder
  is_installed || { err "jotta-cli is not installed."; return 1; }
  log "Adding a folder to continuous backup"
  if [[ -n "${TARGET_PATH:-}" ]]; then
    folder="$TARGET_PATH"
  else
    folder="$(prompt "Folder to back up (absolute path): " "")"
  fi
  [[ -n "$folder" && -d "$folder" ]] || { err "Not an existing directory: $folder"; return 1; }
  if ! run jotta-cli add "$folder"; then
    err "jotta-cli add failed for: $folder"
    if getent group jottad >/dev/null 2>&1; then
      warn "This is usually a permissions problem."
      if confirm "Run the permissions fix for this folder now?"; then
        fix_permissions "$folder" || true
        warn "Then add the folder again: $PROGNAME --backup $folder"
      fi
    fi
    return 1
  fi
  log "Backup folder added. Trigger an initial scan with: jotta-cli scan"
}

# ---------------------------------------------------------------------------
# Permissions helper (per 'Jottacloud CLI and permissions on Linux')
# ---------------------------------------------------------------------------
fix_permissions() {
  local folder="${1:-}"
  [[ -z "$folder" && -n "${TARGET_PATH:-}" ]] && folder="$TARGET_PATH"
  [[ -z "$folder" ]] && folder="$(prompt "Folder to fix permissions for: " "")"
  [[ -d "$folder" ]] || { err "Not a directory: $folder"; return 1; }
  if ! getent group jottad >/dev/null 2>&1; then
    warn "Group 'jottad' does not exist; nothing to fix via group sharing."
    return 1
  fi
  log "Adding $INVOKING_USER to the jottad group"
  priv usermod -a -G jottad "$INVOKING_USER"
  log "Changing group ownership of '$folder' to jottad"
  priv chgrp -R jottad "$folder"
  log "Ensuring group read + directory-traverse permissions"
  priv chmod -R g+r "$folder"
  run find "$folder" -type d -exec chmod g+x {} +
  cat <<EOF

    IMPORTANT:
    * Log out and back in (or run 'newgrp jottad') for group membership to apply.
    * Parent folders ($USER_HOME, and each parent of the target) also need
      read+execute for the group.
    * Example (from the docs):
        find $folder -type d -exec chmod g+x {} \;
        chmod -R g+r $folder
EOF
}

# ---------------------------------------------------------------------------
# Status / logs / uninstall
# ---------------------------------------------------------------------------
show_status() {
  is_installed || { err "jotta-cli is not installed."; return 1; }
  log "jotta-cli status:"
  run jotta-cli status || true
  log "Log file location:"
  run jotta-cli logfile || true
  log "Recent sync log (last 20 entries):"
  run jotta-cli sync log -n20 || true
}

uninstall_cli() {
  confirm "Remove the jotta-cli package (repo config kept unless asked)?" || return 0
  case "$PKGFAMILY" in
    deb)  priv apt-get remove -y jotta-cli ;;
    rpm)  priv "$(rpm_installer)" remove -y jotta-cli ;;
    suse) priv zypper --non-interactive remove jotta-cli ;;
    arch) if detect_aur_helper; then
            run "$AUR_HELPER" -R jotta-cli
          else
            warn "Remove via your AUR helper (e.g. yay -R jotta-cli)."
          fi ;;
    *)    warn "Binary installs: remove /usr/local/bin/jotta-cli and jottad manually." ;;
  esac
  if confirm "Also remove the repository configuration?" ; then
    case "$PKGFAMILY" in
      deb)  priv rm -f /etc/apt/sources.list.d/jotta-cli.list /usr/share/keyrings/jotta.gpg ;;
      rpm)  priv rm -f /etc/yum.repos.d/jotta-cli.repo /etc/yum.repos.d/JottaCLI.repo ;;
      suse) priv zypper --non-interactive removerepo jotta-cli || true
            priv rm -f /etc/zypp/repos.d/jotta-cli.repo ;;
    esac
  fi
  cat <<'EOF'

    NOTE: your local sync folder and any backed-up files were NOT touched,
    and nothing on jottacloud.com was deleted.
    If you no longer want sync, run: jotta-cli sync reset
EOF
}

# ---------------------------------------------------------------------------
# File-manager bookmark (best-effort, non-fatal)
# ---------------------------------------------------------------------------
add_filemanager_bookmark() {
  local path="$1" name="$2" bookmarks="$USER_HOME/.config/gtk-3.0/bookmarks"
  command -v xdg-user-dir >/dev/null 2>&1 || return 0
  [[ -d "$USER_HOME/.config" ]] || return 0
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '\033[1;36m[DRY-RUN]\033[0m echo "file://%s %s" >> %s\n' "$path" "$name" "$bookmarks"
    return 0
  fi
  if ! grep -qF "file://$path" "$bookmarks" 2>/dev/null; then
    make_user_file "$bookmarks"
    echo "file://$path $name" >> "$bookmarks"
    log "Added file-manager bookmark: $name (GTK-based file managers)"
  fi
}

# ---------------------------------------------------------------------------
# Full setup
# ---------------------------------------------------------------------------
full_setup() {
  install_cli
  start_daemon
  enable_boot_start
  enable_shell_completion || true
  do_login
  local mode
  mode="$(prompt "Integrate as [s]ync folder or [b]ackup folder? [s]: " "s")"
  case "${mode:0:1}" in
    b|B) add_backup_folder ;;
    *)   setup_sync_folder ;;
  esac
  show_status || true
  log "Setup complete. Useful commands: jotta-cli status | observe --sync | tail"
}

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
usage() {
  cat <<EOF
$PROGNAME — universal Jottacloud CLI setup & folder-integration tool

Usage:
  $PROGNAME                 interactive menu
  $PROGNAME --full          full setup (install, login, folder integration)
  $PROGNAME --install       install or update jotta-cli only
  $PROGNAME --login         log in / register this device
  $PROGNAME --sync ROOT     set up the sync folder at ROOT and start sync
  $PROGNAME --backup DIR    add DIR to continuous backup
  $PROGNAME --linger        enable jottad start at boot (systemd lingering)
  $PROGNAME --completion    set up shell completion for jotta-cli
  $PROGNAME --fix-perms DIR fix group permissions for jottad on DIR
  $PROGNAME --status        show status, logs and recent sync activity
  $PROGNAME --uninstall     remove the package and (optionally) repo config
  $PROGNAME --refresh-key   refresh the repo GPG key (expired-key errors)

Options:
  -y, --yes       accept all defaults (non-interactive where possible)
  -n, --dry-run   print commands instead of executing them
  -h, --help      this help

Supported: Debian/Ubuntu (deb), RHEL/Fedora/CentOS (rpm), openSUSE/SUSE
(zypper), Arch (AUR), and a guided binary fallback for other distros.
Docs: https://docs.jottacloud.com/en/collections/178055-our-command-line-tool
EOF
}

main() {
  local mode="" args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -y|--yes)     ASSUME_YES=1 ;;
      -n|--dry-run) DRY_RUN=1 ;;
      -h|--help)    mode="--help" ;;
      --*)         if [[ -z "$mode" ]]; then mode="$1"; else args+=("$1"); fi ;;
      *)           args+=("$1") ;;
    esac
    shift
  done
  [[ -n "$mode" ]] || mode="menu"
  if [[ "$mode" == "--help" ]]; then usage; exit 0; fi

  case "$mode" in
    --sync|--backup|--fix-perms)
      [[ ${#args[@]} -gt 0 ]] && TARGET_PATH="${args[0]}"
      ;;
  esac

  detect_arch
  detect_pkgfamily
  detect_priv
  show_environment

  case "$mode" in
    --full)          full_setup ;;
    --install)       install_cli ;;
    --login)         do_login ;;
    --sync)          setup_sync_folder ;;
    --backup)        add_backup_folder ;;
    --linger)        enable_boot_start ;;
    --completion)    enable_shell_completion ;;
    --fix-perms)     fix_permissions "" ;;
    --status)        show_status ;;
    --uninstall)     uninstall_cli ;;
    --refresh-key)   refresh_repo_key ;;
    menu)
      cat <<'MENU'

  1) Full setup (install → login → folder)
  2) Install / update the CLI
  3) Log in / register device
  4) Set up the sync folder
  5) Add a backup folder
  6) Enable start-at-boot
  7) Fix folder permissions for jottad
  8) Status & logs
  9) Refresh repository GPG key
  u) Uninstall
  0) Exit
MENU
      read -r -p "Select an option: " choice
      case "$choice" in
        1) full_setup ;;
        2) install_cli ;;
        3) do_login ;;
        4) setup_sync_folder ;;
        5) add_backup_folder ;;
        6) enable_boot_start ;;
        7) fix_permissions "" ;;
        8) show_status ;;
        9) refresh_repo_key ;;
        u) uninstall_cli ;;
        0) exit 0 ;;
        *) err "Invalid choice" ;;
      esac
      ;;
    *)
      err "Unknown mode: $mode"; usage; exit 1
      ;;
  esac
}

main "$@"
