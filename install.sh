#!/usr/bin/env bash
# Install a symlink; heavy itself is safe to copy as a single file.
set -euo pipefail
for tool in bash flock numfmt awk; do
  command -v "$tool" >/dev/null || { echo "heavy: missing requirement: $tool" >&2; exit 64; }
done
[ "${BASH_VERSINFO[0]}" -ge 4 ] || { echo 'heavy: bash 4 or newer is required' >&2; exit 64; }
[ "$(uname -s)" = Linux ] || { echo 'heavy: Linux is required' >&2; exit 64; }
root=$(dirname "$(realpath -- "$0")")
prefix=${PREFIX:-$HOME/.local/bin}
mkdir -p "$prefix"
ln -sf "$root/heavy" "$prefix/heavy"
printf 'Installed %s/heavy; add this directory to PATH.\n' "$prefix"
command -v jq >/dev/null || echo 'heavy: jq 1.6 or newer is optional; install it to enable the run log' >&2
command -v systemd-run >/dev/null || echo 'heavy: systemd-run is optional; commands will run uncapped' >&2
