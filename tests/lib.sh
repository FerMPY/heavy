# Shared hermetic checks; each suite gets its own state and fixtures.
set -euo pipefail
TEST_NAME=$1
TEST_ROOT=$(dirname "$(dirname "$(realpath -- "${BASH_SOURCE[0]}")")")
TEST_TMP=$(mktemp -d "${TEST_SANDBOX:?run tests/run.sh}/suite.XXXXXX")
TEST_PASS=0 TEST_FAIL=0
finish_tests() {
  local rc=$?
  trap - EXIT
  if [ "$rc" != 0 ]; then TEST_FAIL=$((TEST_FAIL + 1)); fi
  if [ "$TEST_FAIL" = 0 ]; then printf '%s: PASS (%s checks)\n' "$TEST_NAME" "$TEST_PASS"
  else printf '%s: FAIL (%s passed, %s failed)\n' "$TEST_NAME" "$TEST_PASS" "$TEST_FAIL"; rc=1; fi
  rm -rf "$TEST_TMP"
  exit "$rc"
}
trap finish_tests EXIT
check() {
  local label=$1; shift
  if "$@"; then TEST_PASS=$((TEST_PASS + 1)); printf 'ok: %s\n' "$label"
  else TEST_FAIL=$((TEST_FAIL + 1)); printf 'FAIL: %s\n' "$label" >&2; fi
}
expect_rc() {
  local want=$1 rc=0; shift
  "$@" > "$TEST_TMP/out" 2> "$TEST_TMP/err" || rc=$?
  if [ "$rc" != "$want" ]; then
    printf 'expected exit %s, got %s\n' "$want" "$rc" >&2
    cat "$TEST_TMP/out" "$TEST_TMP/err" >&2
    return 1
  fi
}
unset "${!HEAVY_@}"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG_COUNT
export HOME=$TEST_TMP/home XDG_CONFIG_HOME=$TEST_TMP/config XDG_STATE_HOME=$TEST_TMP/state
export XDG_DATA_HOME=$TEST_TMP/data XDG_CACHE_HOME=$TEST_TMP/cache XDG_RUNTIME_DIR=$TEST_TMP/runtime
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
# Fixture identities are local to temporary repositories.
export GIT_AUTHOR_NAME=Tests GIT_COMMITTER_NAME=Tests
export GIT_AUTHOR_EMAIL=tests GIT_COMMITTER_EMAIL=tests
export HEAVY_MIN_AVAIL_MB=0 HEAVY_SKIP_SYSTEMD=1
export HEAVY_MEMINFO=$TEST_TMP/meminfo
printf 'MemTotal: 67108864 kB\nMemAvailable: 33554432 kB\n' > "$HEAVY_MEMINFO"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$TEST_TMP/bin" "$XDG_RUNTIME_DIR"
export PATH=$TEST_TMP/bin:$PATH
# Never reach the real systemd user bus, even in a test that forgets to skip it.
cat > "$TEST_TMP/bin/systemd-run" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "$TEST_TMP/bin/systemd-run"
# Supply the cgroup peak from a fixture; no test reads a real scope.
export REAL_CAT=$TEST_SANDBOX/bin/cat SYSTEMD_UNIT_FILE=$TEST_TMP/scope-unit
cat > "$TEST_TMP/bin/cat" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  /sys/fs/cgroup/*)
    unit=$("$REAL_CAT" "$SYSTEMD_UNIT_FILE" 2>/dev/null) || exit 0
    uid=$(id -u)
    expected="/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service/app.slice/$unit.scope/memory.peak"
    if [ "$1" = "$expected" ] && [ "${TEST_PEAK_EMPTY:-0}" != 1 ]; then printf '5242880\n'; fi
    ;;
  *) exec "$REAL_CAT" "$@" ;;
esac
STUB
chmod +x "$TEST_TMP/bin/cat"
repo_init() {
  git init -q -b main "$1"
  printf 'fixture\n' > "$1/README.md"
  git -C "$1" add README.md
  git -C "$1" commit -qm initial
}
