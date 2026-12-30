#!/usr/bin/env bash
#
# dry-run-checks.sh — behaviour checks that need no network and change nothing.
#
# Runs both scripts in dry-run mode (or against a stub jotta-cli) and checks
# what they print and how they exit. Needs root or sudo on the machine, the
# same as jotta-setup.sh itself.
#
# Usage: tests/dry-run-checks.sh
#
set -euo pipefail

cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/sync"

# A stand-in for jotta-cli: every command succeeds except "add".
cat > "$work/bin/jotta-cli" <<'STUB'
#!/bin/sh
[ "$1" = "add" ] && exit 1
exit 0
STUB
chmod +x "$work/bin/jotta-cli"

real_path="$PATH"
stub_path="$work/bin:$PATH"
fail=0

pass()   { echo "OK:   $1"; }
failed() { echo "::error::FAIL: $1"; fail=1; }

expect_present() {  # expect_present <description> <text> <output>
  if grep -qF -- "$2" <<<"$3"; then pass "$1"; else failed "$1"; fi
}

expect_absent() {  # expect_absent <description> <text> <output>
  if grep -qF -- "$2" <<<"$3"; then failed "$1"; else pass "$1"; fi
}

# --- jotta-setup.sh --------------------------------------------------------

out="$(./jotta-setup.sh --help 2>&1)"
expect_present "--help prints the usage"                 "Usage:" "$out"
expect_absent  "--help does not run environment detection" "Detected environment" "$out"

if command -v apt-get >/dev/null 2>&1 && ! command -v jotta-cli >/dev/null 2>&1; then
  out="$(PATH="$real_path" ./jotta-setup.sh --dry-run --install -y </dev/null 2>&1)"
  expect_present "dry-run install shows the repository file it would write" \
    "write /etc/apt/sources.list.d/jotta-cli.list" "$out"
fi

rc=0
out="$(PATH="$stub_path" ./jotta-setup.sh --backup "$work/sync" </dev/null 2>&1)" || rc=$?
if [[ $rc -ne 0 ]]; then pass "--backup fails when jotta-cli add fails"
else failed "--backup fails when jotta-cli add fails"; fi
expect_absent "--backup does not report success after a failed add" "Backup folder added" "$out"

# --- jotta-uninstall.sh ----------------------------------------------------

out="$(PATH="$stub_path" ./jotta-uninstall.sh --dry-run -y </dev/null 2>&1)"
expect_absent  "-y alone does not log out"  "jotta-cli logout" "$out"

out="$(PATH="$stub_path" ./jotta-uninstall.sh --dry-run -y --logout </dev/null 2>&1)"
expect_present "-y --logout logs out"       "jotta-cli logout" "$out"

out="$(echo yes | PATH="$stub_path" ./jotta-uninstall.sh --dry-run -y --sync-root "$work/sync" 2>&1)"
expect_absent  "--sync-root alone never deletes the folder" "rm -rf" "$out"

out="$(echo yes | PATH="$stub_path" ./jotta-uninstall.sh --dry-run -y --sync-root "$work/sync" --remove-sync 2>&1)"
expect_present "--remove-sync with a typed yes deletes the folder" "rm -rf $work/sync" "$out"

out="$(echo no | PATH="$stub_path" ./jotta-uninstall.sh --dry-run -y --sync-root "$work/sync" --remove-sync 2>&1)"
expect_absent  "--remove-sync without a typed yes keeps the folder" "rm -rf" "$out"

rc=0
out="$(./jotta-uninstall.sh --sync-root 2>&1 </dev/null)" || rc=$?
if [[ $rc -ne 0 ]]; then pass "--sync-root without a value is rejected"
else failed "--sync-root without a value is rejected"; fi
expect_present "--sync-root without a value explains why" "--sync-root needs a PATH" "$out"

if [[ $fail -ne 0 ]]; then
  echo "Some checks failed."
  exit 1
fi
echo "All dry-run checks passed."
