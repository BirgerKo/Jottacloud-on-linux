#!/usr/bin/env bash
#
# container-lifecycle.sh — full lifecycle test for a throwaway container.
#
# Installs jotta-cli from the real Jottacloud repository, refreshes the key,
# sets up shell completion for a normal user and uninstalls again, checking
# the resulting state after each step. It changes the system it runs on, so
# run it only as root inside a disposable container, with the repository
# mounted at /src:
#
#   docker run --rm -v "$PWD:/src:ro" -w /src debian:12 \
#     bash /src/tests/container-lifecycle.sh
#
set -euo pipefail

readonly SRC="${SRC:-/src}"

step()  { printf '\n##### %s\n' "$*"; }
check() {  # check <description> <command>... — stop with a message if it fails
  local desc="$1"; shift
  if "$@"; then echo "OK:   $desc"; else echo "FAIL: $desc" >&2; exit 1; fi
}
count() {  # count <text> <file> — number of lines containing the text
  grep -cF -- "$1" "$2" || true
}
owner() { stat -c %U "$1"; }
lacks() {  # lacks <text> <string> — true if the string does not contain the text
  ! grep -qF -- "$1" <<<"$2"
}

is_rpm_system() { command -v rpm >/dev/null 2>&1 && ! command -v apt-get >/dev/null 2>&1; }
jotta_keys()    { rpm -q gpg-pubkey --qf '%{SUMMARY}\n' | grep -i jotta || true; }

# The script installs its own prerequisites on apt-based systems. On rpm-based
# images curl and gpg are expected to be present, so add them here.
if command -v dnf >/dev/null 2>&1; then
  dnf install -y curl gnupg2 ca-certificates
elif command -v zypper >/dev/null 2>&1; then
  zypper --non-interactive install -y curl gpg2 ca-certificates
fi

step "Install"
bash "$SRC/jotta-setup.sh" --install -y </dev/null
# 'jotta-cli version' prints the version, then fails because jottad is not
# running in a container. Capture the output first, then look for the version.
version_output="$(jotta-cli version 2>&1 || true)"
echo "$version_output"
check "jotta-cli is installed" grep -q "jotta-cli version" <<<"$version_output"

step "Refresh the repository key"
if is_rpm_system; then
  # Plant a stale key so that the purge has something to remove.
  stale_home="$(mktemp -d)"
  GNUPGHOME="$stale_home" gpg --batch --pinentry-mode loopback --passphrase "" \
    --quick-generate-key "Jotta Stale Test Key <stale@example.com>" ed25519 sign never
  GNUPGHOME="$stale_home" gpg --batch --export --armor > "$stale_home/stale.asc"
  rpm --import "$stale_home/stale.asc"
  rm -rf "$stale_home"
  check "the stale key is in the rpm database before the refresh" \
    grep -q "Stale Test Key" <<<"$(jotta_keys)"
fi
bash "$SRC/jotta-setup.sh" --refresh-key -y </dev/null
if is_rpm_system; then
  keys="$(jotta_keys)"
  echo "$keys"
  check "the stale key is gone after the refresh" \
    lacks "Stale Test Key" "$keys"
  check "exactly one Jottacloud key remains" \
    test "$(grep -c . <<<"$keys")" -eq 1
  check "the remaining key is the Jottacloud packaging key" \
    grep -q "Jottacloud Packaging Team" <<<"$keys"
fi

step "Shell completion for a normal user, run as root on their behalf"
useradd -m tester
rc=/home/tester/.bashrc
rm -f "$rc"
as_tester() { SUDO_USER=tester SHELL=/bin/bash bash "$@" </dev/null; }

as_tester "$SRC/jotta-setup.sh" --completion -y
check "a new rc file belongs to the user"      test "$(owner "$rc")" = tester
check "the completion line is there once"      test "$(count "# added by jotta-setup" "$rc")" -eq 1

# What earlier versions did: append the whole generated script, twice.
{
  jotta-cli completion bash
  echo "# a line of the user's own"
  jotta-cli completion bash
} >> "$rc"
as_tester "$SRC/jotta-setup.sh" --completion -y
check "old generated blocks are removed"       test "$(count "jotta-cli" "$rc")" -eq 1
check "the completion line is still there once" test "$(count "# added by jotta-setup" "$rc")" -eq 1
check "the user's own line is kept"            test "$(count "# a line of the user's own" "$rc")" -eq 1
check "the rc file still belongs to the user"  test "$(owner "$rc")" = tester
check "the setup backup belongs to the user"   test "$(owner "$rc.jotta-setup.bak")" = tester

# A block from another jotta-cli version does not match what the installed
# one generates. Setup must leave it alone and must not add a second completion.
rm -f "$rc.jotta-setup.bak"
cp -p "$rc" "$rc.saved"
sed -i '/# added by jotta-setup$/d' "$rc"
printf '%s\n' "# bash completion V2 for jotta-cli (another version)" \
  "__old_jotta_function() { :; }" >> "$rc"
if as_tester "$SRC/jotta-setup.sh" --completion -y; then
  echo "FAIL: setup succeeded although an unknown old block remains" >&2
  exit 1
fi
check "setup stops when an unknown old block remains" true
check "no completion line is added next to it"  test "$(count "# added by jotta-setup" "$rc")" -eq 0
check "the unknown old block is left alone"     test "$(count "__old_jotta_function" "$rc")" -eq 1
cat "$rc.saved" > "$rc"
rm -f "$rc.saved" "$rc.jotta-setup.bak"

# Before uninstall: an old block that uninstall must clean up, and a line of
# the user's own that mentions jotta-cli completion and must survive.
{
  jotta-cli completion bash
  echo "# my custom jotta-cli completion tweak"
} >> "$rc"

step "Uninstall"
as_tester "$SRC/jotta-uninstall.sh" -y
hash -r  # this shell ran jotta-cli above and remembers where it was
if command -v jotta-cli; then
  echo "FAIL: jotta-cli is still installed after uninstall" >&2
  exit 1
fi
check "the completion line is removed"         test "$(count "# added by jotta-setup" "$rc")" -eq 0
check "the old generated block is removed"     test "$(count "__start_jotta-cli" "$rc")" -eq 0
check "the user's line about completion is kept" \
  test "$(count "# my custom jotta-cli completion tweak" "$rc")" -eq 1
check "the user's own line is kept"            test "$(count "# a line of the user's own" "$rc")" -eq 1
check "the rc file still belongs to the user"  test "$(owner "$rc")" = tester
check "the uninstall backup belongs to the user" test "$(owner "$rc.jotta-uninstall.bak")" = tester
if is_rpm_system; then
  check "no Jottacloud key is left in the rpm database" test -z "$(jotta_keys)"
fi

echo
echo "Lifecycle test passed."
