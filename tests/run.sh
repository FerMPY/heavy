#!/usr/bin/env bash
unset "${!HEAVY_@}"
unset BASH_ENV ENV CDPATH PYTHONPATH PYTHONHOME
# Bash exposes these option variables as readonly; env removes them for children.
export -n SHELLOPTS BASHOPTS
export PYTHONNOUSERSITE=1
set -euo pipefail
root=$(dirname "$(dirname "$(realpath -- "$0")")")
TEST_SANDBOX=$(mktemp -d)
export TEST_SANDBOX
trap 'rm -rf "$TEST_SANDBOX"' EXIT
mkdir -p "$TEST_SANDBOX/bin" "$TEST_SANDBOX/home" "$TEST_SANDBOX/config" "$TEST_SANDBOX/state"
# Only tools required by the fixtures and wrapper can be reached.
for tool in bash jq git grep python3 awk flock basename cat chmod cp date dirname env id kill ln mkdir mkfifo mktemp mv nproc numfmt realpath rm rmdir sleep timeout sha256sum sort stat tail tac touch tr true uname wc yes; do
  path=$(type -P "$tool") || { echo "missing test requirement: $tool" >&2; exit 1; }
  ln -s "$path" "$TEST_SANDBOX/bin/$tool"
done
export HOME=$TEST_SANDBOX/home XDG_CONFIG_HOME=$TEST_SANDBOX/config XDG_STATE_HOME=$TEST_SANDBOX/state
export XDG_DATA_HOME=$TEST_SANDBOX/data XDG_CACHE_HOME=$TEST_SANDBOX/cache XDG_RUNTIME_DIR=$TEST_SANDBOX/runtime
export PATH=$TEST_SANDBOX/bin
export HEAVY_MIN_AVAIL_MB=0 HEAVY_SKIP_SYSTEMD=1
for file in "$root"/tests/*.sh; do
  case "${file##*/}" in lib.sh|run.sh) continue ;; esac
  if [ $# -gt 0 ]; then selected=0; for suite in "$@"; do [ "$suite" != "${file##*/}" ] || selected=1; done; [ "$selected" = 1 ] || continue; fi
  env -u SHELLOPTS -u BASHOPTS bash "$file"
done
