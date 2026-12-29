# Jolla-CLI-Linux — universal Jottacloud CLI setup tools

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

## Supported distros

| Family | Distributions | Method |
|---|---|---|
| deb | Debian, Ubuntu + derivatives | Official apt repo (`repo.jotta.cloud/debian`) |
| rpm | RHEL, Fedora, CentOS, Alma, Rocky | Official yum/dnf repo (`repo.jotta.cloud/redhat`) |
| suse | **openSUSE Leap / Tumbleweed**, SLES | Same RPM repo via `zypper` (key streamed into `rpm --import`) |
| arch | Arch Linux + derivatives | AUR package `jotta-cli` (yay/paru/trizen/pikaur, `JOTTA_AUR_HELPER` override) |
| fallback | any other distro | guided pre-compiled binary install from the Jottacloud archive |

Architectures: amd64, i386, arm64, armhf (kernel ≥ 2.6.23).

### openSUSE note

The Jottacloud RPM repository works on openSUSE with zypper. The script:

1. streams the signing key into rpm: `curl -fsSL https://repo.jotta.cloud/jotta.gpg | rpm --import -`
   (never written to disk — no temp-file race window)
2. adds the repo: `sudo zypper ar -f https://repo.jotta.cloud/redhat jotta-cli`
3. installs: `sudo zypper install jotta-cli`

openSUSE Leap ≥ 15.6 and Tumbleweed ship rpm versions that can verify the
repo's ed25519-signed key (SUSE backported the support; plain EL8 rpm cannot).
For expired-key errors run `./jotta-setup.sh --refresh-key`, which purges old
Jotta keys from the rpm DB, imports the current one, and re-verifies the repo.

## Setup usage

```bash
chmod +x jotta-setup.sh
./jotta-setup.sh            # interactive menu
./jotta-setup.sh --full     # install → login → folder integration
./jotta-setup.sh --status   # status, logs, sync activity
```

Non-interactive:

```bash
./jotta-setup.sh --install -y
./jotta-setup.sh --sync ~/Jottacloud -y
./jotta-setup.sh --backup /home/user/Documents -y
./jotta-setup.sh --linger -y          # start jottad at boot (systemd linger)
./jotta-setup.sh --fix-perms /data -y # fix jottad group access to a folder
./jotta-setup.sh --refresh-key        # fix expired GPG key errors
./jotta-setup.sh --dry-run --full     # print commands without executing
JOTTA_AUR_HELPER=paru ./jotta-setup.sh --install   # force a specific AUR helper
```

### How the daemon is started

`jottad` runs in a systemd **user** slice. The script resolves `run_jottad`
to an absolute path and, when elevated, drops privileges with
`runuser -u <user> -- env XDG_RUNTIME_DIR=/run/user/<uid> ...`
(falls back to `sudo -u`), so the user's session manager/D-Bus is reachable.
Boot-time start uses `loginctl enable-linger <user>`.
No `su -` login shells are used.

## Uninstall usage

```bash
chmod +x jotta-uninstall.sh
./jotta-uninstall.sh --dry-run -y    # preview everything first
./jotta-uninstall.sh                # interactive, each step confirmed
./jotta-uninstall.sh --logout -y     # also reset credentials
./jotta-uninstall.sh --sync-root ~/Jottacloud --remove-sync
                                     # request local sync-folder deletion
                                     # (a typed 'yes' is STILL required)
```

Reverses, in safe order: sync stop → sync-config reset (while the CLI still
exists) → linger disable (verified, not assumed) → logout → shell completion
lines (with `.bak` backup) → file-manager bookmark → package removal →
repo config + GPG keys → optional local sync-folder deletion.

**Never touches**: cloud data, backed-up files. The local sync folder is only
deleted with `--sync-root PATH` plus a typed `yes` that cannot be bypassed by
`-y` or piped input.

## Documentation references

- [Debian packages](https://docs.jottacloud.com/en/articles/1436855-jottacloud-cli-for-linux-debian-packages)
- [RPM packages](https://docs.jottacloud.com/en/articles/1436860-jottacloud-cli-for-linux-rpm-packages)
- [AUR package](https://docs.jottacloud.com/en/articles/5996448-jottacloud-cli-for-linux-aur-package)
- [Supported platforms/architectures](https://docs.jottacloud.com/en/articles/1437302-what-platforms-and-architectures-are-supported-by-jottacloud-cli)
- [Login and basic use](https://docs.jottacloud.com/en/articles/1437248-login-and-basic-use-with-jottacloud-cli)
- [Using the Sync Folder](https://docs.jottacloud.com/en/articles/5859533-using-the-sync-folder-with-jottacloud-cli)
- [Permissions on Linux](https://docs.jottacloud.com/en/articles/2932989-jottacloud-cli-and-permissions-on-linux)
- [CLI Configuration](https://docs.jottacloud.com/en/articles/2750154-jottacloud-cli-configuration)
