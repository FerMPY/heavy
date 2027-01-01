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
# Every cgroup read goes into this suite's private filesystem tree.
export HEAVY_CGROUP_ROOT=$TEST_TMP/cgroup SYSTEMD_UNIT_FILE=$TEST_TMP/scope-unit
uid=$(id -u)
export TEST_APP_CG=$HEAVY_CGROUP_ROOT/user.slice/user-$uid.slice/user@$uid.service/app.slice
mkdir -p "$TEST_APP_CG"
printf 'cpu io memory pids\n' > "$TEST_APP_CG/cgroup.controllers"
for path in "$HEAVY_CGROUP_ROOT/user.slice" "$HEAVY_CGROUP_ROOT/user.slice/user-$uid.slice" "${TEST_APP_CG%/*}" "$TEST_APP_CG"; do
  printf 'max\n' > "$path/memory.max"
done
repo_init() {
  git init -q -b main "$1"
  printf 'fixture\n' > "$1/README.md"
  git -C "$1" add README.md
  git -C "$1" commit -qm initial
}

# Run against $heavy with the calling suite's uncapped or capped fixture.
stderr_checks() {
  local path label log_keys='["ts","cwd","prog","rc","secs","peak_mb","avail_mb_at_start","cap","effective_cap_mb","wait_secs","runs_at_start","held_mb_at_start","kind","repo","reserve_mb","passed","min_avail_mb","max_temp_c","throttled_ms","tree"]'
  stderr_runlog() {
    local path=$1 transport=$2 rc=0
    if [ "$transport" = pipe ]; then
      HEAVY_RUNLOG="$path" "$heavy" bash -c 'exit 23' 2>&1 | cat > "$TEST_TMP/stderr-log" || rc=$?
    elif [ "$transport" = socket ]; then
      HEAVY_RUNLOG="$path" python3 -I - "$heavy" "$TEST_TMP/stderr-log" <<'PY' || rc=$?
import socket
import subprocess
import sys

reader, writer = socket.socketpair()
with reader, writer:
    reader.settimeout(20)
    process = subprocess.Popen([sys.argv[1], "bash", "-c", "exit 23"], stderr=writer)
    writer.close()
    with open(sys.argv[2], "wb") as log:
        for data in iter(lambda: reader.recv(65536), b""):
            log.write(data)
sys.exit(process.wait(timeout=20))
PY
    else
      HEAVY_RUNLOG="$path" "$heavy" bash -c 'exit 23' 2> "$TEST_TMP/stderr-log" || rc=$?
    fi
    [ "$rc" = 23 ] || return 1
    ! grep -Fq 'could not write run log' "$TEST_TMP/stderr-log" || return 1
    ! grep -Fq 'No such device' "$TEST_TMP/stderr-log" || return 1
    awk 'END {print}' "$TEST_TMP/stderr-log" | jq -e --argjson keys "$log_keys" \
      'type == "object" and keys == ($keys|sort) and .rc == 23' || return 1
  }
  stderr_unlock() {
    local rc=0 locked=0
    exec 5>>"$TEST_TMP/stderr-held"
    HEAVY_RUNLOG=/dev/stderr "$heavy" bash -c 'exit 23' 2>&5 5>&- || rc=$?
    flock -n "$TEST_TMP/stderr-held" true 5>&- || locked=1
    exec 5>&-
    [ "$rc" = 23 ] && [ "$locked" = 0 ]
  }
  closed_stderr_run() {
    local mode=$1 rc=0 record=$TEST_TMP/closed-$1.jsonl marker=$TEST_TMP/closed-$1.marker seen=$TEST_TMP/closed-$1.fd
    local command='touch "$1"; if [ -e /dev/fd/2 ]; then echo open; else echo closed; fi > "$2"; for fd in 6 7 8 9; do [ ! -e /dev/fd/$fd ] || exit 90; done; exit 23'
    if [ "$mode" = nested ]; then
      HEAVY_RUNLOG="$record" "$heavy" bash -c '"$1" bash -c "$2" _ "$3" "$4" 2>&-' \
        _ "$heavy" "$command" "$marker" "$seen" > "$TEST_TMP/closed.out" 2> "$TEST_TMP/closed.err" || rc=$?
    elif [ "$mode" = readonly ]; then
      HEAVY_RUNLOG="$record" "$heavy" bash -c "$command" _ "$marker" "$seen" 2</dev/null || rc=$?
    else
      HEAVY_RUNLOG="$record" "$heavy" bash -c "$command" _ "$marker" "$seen" 2>&- || rc=$?
    fi
    [ "$rc" = 23 ] && [ -f "$marker" ] || return 1
    grep -qx closed "$seen" || return 1
    jq -se --argjson keys "$log_keys" \
      'length == 1 and last.rc == 23 and (last|keys) == ($keys|sort)' "$record" || return 1
  }
  closed_stderr_timeout() {
    local rc=0
    # flock's child is a distinct process holding this fresh open during the wait.
    flock -x "$TEST_TMP/closed-timeout.lock" bash -c \
      'HEAVY_LOCK="$1" HEAVY_WAIT_MAX_S=0 "$2" touch "$3" 2>&-; exit "$?"' \
      _ "$TEST_TMP/closed-timeout.lock" "$heavy" "$TEST_TMP/closed-timeout.marker" || rc=$?
    [ "$rc" = 75 ] && [ ! -e "$TEST_TMP/closed-timeout.marker" ]
  }
  regular_runlog() {
    local rc=0 record=$TEST_TMP/regular.jsonl
    # An existing record also verifies that the next run appends rather than truncates.
    printf '{"fixture":true}\n' > "$record"
    HEAVY_RUNLOG="$record" "$heavy" bash -c 'exit 23' 2> "$TEST_TMP/regular.err" || rc=$?
    [ "$rc" = 23 ] || return 1
    ! grep -Fq 'could not write run log' "$TEST_TMP/regular.err" || return 1
    jq -se --argjson keys "$log_keys" \
      'length == 2 and first == {fixture:true} and last.rc == 23 and (last|keys) == ($keys|sort)' "$record" || return 1
  }
  unopenable_runlog() {
    local rc=0
    mkdir -p "$TEST_TMP/stderr-log-directory"
    HEAVY_RUNLOG="$TEST_TMP/stderr-log-directory" "$heavy" bash -c 'exit 23' 2> "$TEST_TMP/unopenable.err" || rc=$?
    [ "$rc" = 23 ] || return 1
    grep -Fq 'heavy: warning: could not write run log' "$TEST_TMP/unopenable.err" || return 1
    ! grep -Fq 'Is a directory' "$TEST_TMP/unopenable.err"
  }
  ln -s /dev/stderr "$TEST_TMP/stderr-alias"
  for path in /dev/stderr /dev/fd/2 /proc/self/fd/2 "$TEST_TMP/stderr-alias"; do
    label=$path; [ "$path" != "$TEST_TMP/stderr-alias" ] || label=symlink
    check "stderr A $label to file has exact JSON and status without warning" stderr_runlog "$path" file
  done
  check 'stderr A /dev/stderr to pipe has exact JSON and status without warning' stderr_runlog /dev/stderr pipe
  check 'stderr A /dev/stderr to socket has exact JSON and status without warning' stderr_runlog /dev/stderr socket
  check 'stderr B log lock released while caller keeps stderr open' stderr_unlock
  check 'stderr C closed fd 2 preserves command execution status and log' closed_stderr_run direct
  check 'stderr C nested pass-through preserves closed fd 2 and status' closed_stderr_run nested
  check 'stderr C read-only fd 2 preserves command execution status and log' closed_stderr_run readonly
  check 'stderr D closed fd 2 lock timeout returns 75' closed_stderr_timeout
  check 'stderr E regular log appends exact JSON without warning' regular_runlog
  check 'stderr F unopenable log warns without bash diagnostic and preserves status' unopenable_runlog
}
