#!/usr/bin/env bash
# Copy outside the checkout and adapt local project rules there.
set -euo pipefail
if [ $# = 0 ]; then echo 'a command is required' >&2; exit 65; fi
case "${1##*/}" in
  db-migrate)
    # Nested calls must already hold this key. Request isolation only at the top level.
    printf '%s\0' 'kind=install' 'key=local-migration-database' 'mem_max=2G'
    if [ "${HEAVY_NESTED:-0}" = 0 ]; then printf '%s\0' alone=1; fi
    ;;
  project-test)
    printf '%s\0' 'kind=test' 'arg=npm' 'arg=test'
    ;;
esac
for word in "$@"; do
  if [ "$word" = integration ]; then
    printf '%s\0' 'kind=integration' 'reserve_mb=2048' 'mem_max=4G' 'key=integration-database'
    break
  fi
done
