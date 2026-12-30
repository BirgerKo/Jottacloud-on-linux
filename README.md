# Jotta-CLI-Linux — universal Jottacloud CLI setup tools

Two single-file Bash tools that install the Jottacloud command-line client
(`jotta-cli` / `jottad`) on any Linux distro, guide the user through login and
folder integration (sync folder or continuous backup) — and cleanly reverse
everything again.

Based on the official documentation:
<https://docs.jottacloud.com/en/collections/178055-our-command-line-tool>

## Files

| File | Purpose |
|---|---|
| `jotta-setup.sh` | Install, login, sync/backup folder integration, helpers |
| `jotta-uninstall.sh` | Fully reverse the setup (safe, guarded) |
| `tests/dry-run-checks.sh` | Behaviour checks that need no network and change nothing (run in CI) |
| `tests/container-lifecycle.sh` | Install, key refresh, completion and uninstall in a throwaway container (run in CI) |

## Supported distros

| Family | Distributions | Method |
|---|---|---|
| deb | Debian, Ubuntu + derivatives | Official apt repo (`repo.jotta.cloud/debian`) |
| rpm | RHEL, Fedora, CentOS, Alma, Rocky | Official yum/dnf repo (`repo.jotta.cloud/redhat`) |
| suse | **openSUSE Leap / Tumbleweed**, SLES | Same RPM repo via `zypper` — unified `.repo` file + key import (shared with dnf/yum) |
| arch | Arch Linux + derivatives | AUR package `jotta-cli` (yay/paru/trizen/pikaur, `JOTTA_AUR_HELPER` override) |
| fallback | any other distro | guided pre-compiled binary install from the Jottacloud archive |

Architectures: amd64, i386, arm64, armhf (kernel ≥ 2.6.23).

### RPM repository (dnf/yum and zypper)

Both dnf/yum and zypper use the same unified approach:

1. imports the signing key (`jotta.gpg`, binary ed25519) into the rpm
   database — converts to ASCII armor via GPG, writes to a `mktemp` file
   (0600 permissions, no race window), then `rpm --import <tmpfile>`
   (`rpm --import` requires armored input and cannot read from stdin on
   openSUSE/SUSE rpm — `import read failed(0)`)
2. writes a `.repo` file with `gpgcheck=1`, `repo_gpgcheck=1`, and
   `gpgkey=https://repo.jotta.cloud/jotta.gpg`:
   - dnf/yum: `/etc/yum.repos.d/jotta-cli.repo`
   - zypper: `/etc/zypp/repos.d/jotta-cli.repo`
3. refreshes metadata and installs: `jotta-cli`

The same ed25519 key (`DD0330E4...BBF96E71`) signs both the `.rpm` packages
and the repo metadata (`repomd.xml`). The old RSA4096 key (`public.asc`,
`E2CBEED2...9947F9F0F`) was rotated out on 2026-03-13.

openSUSE Leap ≥ 15.6 and Tumbleweed ship rpm versions that can verify the
repo's ed25519-signed key (SUSE backported the support; plain EL8 rpm cannot).
For expired-key errors run menu option **9** (or `--refresh-key`), which purges
old Jotta keys from the rpm DB, imports the current one, and re-verifies the repo.

## Quick start

```bash
chmod +x jotta-setup.sh
./jotta-setup.sh            # interactive menu
./jotta-setup.sh --full     # install → login → folder integration
./jotta-setup.sh --status   # status, logs, sync activity
```

## Interactive menu reference (`./jotta-setup.sh`)

Running the script with no arguments opens this menu:

```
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
```

### 1) Full setup

The complete journey in one go — recommended for first-time users. Runs, in
order: **option 2** (install), daemon start, **option 6** (boot start),
shell completion, **option 3** (login), then asks whether you want a
**sync folder** or a **backup folder** (options 4/5) and finishes with a
status summary. Any prompt can be pre-answered with `-y`.

Equivalent flag: `--full`

### 2) Install / update the CLI

Installs `jotta-cli` from the official Jottacloud repository for your
detected distro family (deb / rpm / suse / AUR / guided binary fallback).
If `jotta-cli` is already installed, offers a package **upgrade** instead.
Creates the repo config and imports the GPG key; safe to re-run.

Equivalent flag: `--install`

### 3) Log in / register device

Authenticates this machine with Jottacloud. Walks you through the three
documented steps: accept the terms, paste a **Personal Login Token**
(generated at <https://www.jottacloud.com/web/secure> — the script offers to
open it in your browser), and choose a device name (defaults to your
hostname). Nothing is backed up until this is done.

Equivalent flag: `--login`

### 4) Set up the sync folder

Creates a two-way synced folder — anything you drop into it uploads to
Jottacloud, and anything added on the web/other devices downloads here.
Asks for the folder location (default `~/Jottacloud` or Desktop), runs
`jotta-cli sync setup --root <folder>` and `sync start`, and optionally adds
a file-manager bookmark. Refuses to continue into a non-empty folder without
explicit confirmation, and prints the safety rules (never move/delete the
folder manually — only via `jotta-cli sync move`).

Equivalent flag: `--sync ROOT`

### 5) Add a backup folder

One-way continuous backup of an existing folder (`jotta-cli add`). Unlike
sync, the cloud copy is a backup (with versioning/trash), not a mirror —
deleting a local file does not delete it from the cloud. If `jottad` cannot
read the folder, offers the permissions fix (**option 7**) automatically.

Equivalent flag: `--backup DIR`

### 6) Enable start-at-boot

`jottad` runs in a systemd **user** slice, which normally starts when you log
in. This enables *lingering* (`loginctl enable-linger <user>`) so the daemon
starts at **boot** without anyone logging in — for servers, NAS boxes, or
headless machines.

Equivalent flag: `--linger`

### 7) Fix folder permissions for jottad

On deb/rpm installs the `jottad` daemon runs as its own user/group, which
often can't read your files. This adds you to the `jottad` group, sets group
ownership on the chosen folder, and applies the recommended group
read/traverse permissions — then reminds you to log out/in for group
membership to take effect.

Equivalent flag: `--fix-perms DIR`

### 8) Status & logs

Shows `jotta-cli status` (current activity, sync state), the log file
location, and the last 20 sync-log entries. Read-only; safe anytime.

Equivalent flag: `--status`

### 9) Refresh repository GPG key

Fixes the recurring "key expired / signature error" problem after Jottacloud
rotates their signing key: re-downloads the current key and re-verifies the
repository (on deb: refreshes keyring + `apt-get update`; on rpm: purge and
re-import; on SUSE: purge rpm key, stream-import the new one, then
`zypper refresh`).

Equivalent flag: `--refresh-key`

### u) Uninstall

Removes the package and (after asking) the repository config. **Lightweight
version** — for the complete reverse (linger disable, shell completion,
bookmarks, guarded sync-folder deletion) use `jotta-uninstall.sh` instead.

Equivalent flag: `--uninstall`

### 0) Exit

Leaves the menu without doing anything.

## Command-line mode

Every menu choice also has a flag, for scripting and headless use:

```bash
./jotta-setup.sh --full          # option 1
./jotta-setup.sh --install -y    # option 2, accept defaults
./jotta-setup.sh --login         # option 3
./jotta-setup.sh --sync ~/Jottacloud -y        # option 4
./jotta-setup.sh --backup /data/Documents -y   # option 5
./jotta-setup.sh --linger        # option 6
./jotta-setup.sh --completion    # shell completion only (part of option 1)
./jotta-setup.sh --fix-perms /data -y          # option 7
./jotta-setup.sh --status        # option 8
./jotta-setup.sh --refresh-key   # option 9
./jotta-setup.sh --uninstall     # option u
./jotta-setup.sh --dry-run --full   # preview: print commands, change nothing
./jotta-setup.sh -h              # help
```

Environment override for Arch users:

```bash
JOTTA_AUR_HELPER=paru ./jotta-setup.sh --install
```

## Uninstall reference (`./jotta-uninstall.sh`)

The uninstall script is step-by-step interactive; every step asks before
acting. Steps that need the CLI run **before** the package is removed:

1. **Stop sync and the daemon** — `jotta-cli sync stop` + `systemctl --user stop jottad`
2. **Reset sync config** (optional) — `jotta-cli sync reset`; clears the local
   sync bookkeeping. Keeps all files, local and cloud.
3. **Disable lingering** — and *verifies* the result instead of assuming success.
4. **Log out** (optional, `--logout`) — `jotta-cli logout`; resets this
   device's credentials. Cloud data untouched.
5. **Remove shell completion lines** from your rc file, with a `.bak` backup.
6. **Remove the file-manager bookmark.**
7. **Remove the package** (apt/dnf/yum/zypper/AUR helper).
8. **Remove repo config and GPG keys** (asked separately — you can keep the
   package but drop the repo, or vice versa).
9. **Delete the local sync folder** (optional, `--sync-root PATH
   --remove-sync`) — the only destructive step: requires the flag **and** a
   typed `yes` that cannot be bypassed by `-y` or piped input.

```bash
./jotta-uninstall.sh --dry-run -y          # preview everything, change nothing
./jotta-uninstall.sh --logout -y           # also reset credentials
./jotta-uninstall.sh --sync-root ~/Jottacloud --remove-sync
                                           # request folder deletion (typed 'yes' still required)
```

**Never touches**: cloud data, backed-up files.

## How the daemon is started

`jottad` runs in a systemd **user** slice. The setup script resolves
`run_jottad` to an absolute path and, when elevated, drops privileges with
`runuser -u <user> -- env XDG_RUNTIME_DIR=/run/user/<uid> ...`
(falls back to `sudo -u`), so the user's session manager/D-Bus is reachable.
Boot-time start uses `loginctl enable-linger <user>`.
No `su -` login shells are used.

## Documentation references

- [Debian packages](https://docs.jottacloud.com/en/articles/1436855-jottacloud-cli-for-linux-debian-packages)
- [RPM packages](https://docs.jottacloud.com/en/articles/1436860-jottacloud-cli-for-linux-rpm-packages)
- [AUR package](https://docs.jottacloud.com/en/articles/5996448-jottacloud-cli-for-linux-aur-package)
- [Supported platforms/architectures](https://docs.jottacloud.com/en/articles/1437302-what-platforms-and-architectures-are-supported-by-jottacloud-cli)
- [Login and basic use](https://docs.jottacloud.com/en/articles/1437248-login-and-basic-use-with-jottacloud-cli)
- [Using the Sync Folder](https://docs.jottacloud.com/en/articles/5859533-using-the-sync-folder-with-jottacloud-cli)
- [Permissions on Linux](https://docs.jottacloud.com/en/articles/2932989-jottacloud-cli-and-permissions-on-linux)
- [CLI Configuration](https://docs.jottacloud.com/en/articles/2750154-jottacloud-cli-configuration)
