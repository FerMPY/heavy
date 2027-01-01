#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$(realpath -- "$0")")/lib.sh" parallel
heavy=$TEST_ROOT/heavy
if [ -z "${PARALLEL_CASE:-}" ]; then
  cases=${PARALLEL_CASES:-'1 2 3 4 4b 5a 5b 5c 5d 5e 6a 6b 7a 7b 7c 7d 7e 7f 7g 7h 7i 7j 7k 7l 7m 7n 7o 8a 8b 8c 9a 9b 9c 9d 9e 9f 10 11a 11b 11c 11d 12a 12b 12c 13a 13b 13c 14 14b 14c 14d 15 16 16b 16c 17 17b 18 18b 19'}
  for case_id in $cases; do
    number=${case_id%%[[:alpha:]]*}; variant=${case_id#"$number"}
    check "P$number ${variant:+$variant }$(case "$case_id" in
      1) echo overlap;; 2) echo wait-for-room;; 3) echo full-cap-debit-and-flags;; 4*) echo FIFO;;
      5*) echo exclusive-and-version-interop;; 6*) echo count-limits;; 7*) echo dead-owners-and-scopes;;
      8*) echo leave-queue;; 9*) echo mutex;; 10) echo descriptor-closure;; 11*) echo holder;;
      12*) echo corrupt-entry;; 13*) echo exclusive-modes;; 14*) echo nested-passthrough;;
      15) echo stress-overlap;; 16*) echo serialized-log-appends;; 17*) echo settings;; 18*) echo run-log;; 19) echo stderr-regressions;; esac)" \
      env PARALLEL_CASE="$case_id" bash "$0"
  done
  exit
fi
# Case subprocesses use their own fixtures, and kill their process groups on failure.
pids=()
cleanup_case() {
  local rc=$?
  trap - EXIT
  for pid in "${pids[@]}"; do kill -TERM -- "-$pid" 2>/dev/null || true; done
  for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
  rm -rf "$TEST_TMP"
  exit "$rc"
}
trap cleanup_case EXIT
export HEAVY_SKIP_SYSTEMD=0 HEAVY_MEM_MAX=100M HEAVY_RESERVE_MB=20 HEAVY_MIN_AVAIL_MB=0 HEAVY_MAX_RUNS=0 HEAVY_WAIT_MAX_S=18
export HEAVY_LOCK=$TEST_TMP/shared.lock HEAVY_STATE_DIR=$TEST_TMP/run-state HEAVY_RUNLOG=$TEST_TMP/runs.jsonl
export SYSTEMD_CALLS=$TEST_TMP/systemd.calls SYSTEMD_PROBES=$TEST_TMP/probes
export FD_LEAK=$TEST_TMP/fd-leak SAMPLER_SEEN=$TEST_TMP/sampler-seen
mkdir -p "$HEAVY_STATE_DIR"
mem() { printf 'MemTotal: 1048576 kB\nMemAvailable: %s kB\n' "$(($1 * 1024))" > "$HEAVY_MEMINFO"; }
mem 240
cat > "$TEST_TMP/bin/systemd-run" <<'STUB'
#!/usr/bin/env bash
set -u
# Bash can open this script on closed fd 2; model systemd-run's forwarding.
if [ "$0" -ef /dev/stderr ]; then exec 2>&-; fi
for fd in 7 8 9; do [ ! -e /proc/$$/fd/$fd ] || { touch "$FD_LEAK"; exit 90; }; done
printf '%s\n' "$*" >> "$SYSTEMD_CALLS"
while [ "$1" != -- ]; do
  case "$1" in --unit=*) unit=${1#--unit=};; esac
  shift
done
shift
if [[ "$unit" == *-probe ]]; then
  printf '%s\n' "$$" >> "$SYSTEMD_PROBES"
  exec "$@"
fi
cg=$TEST_APP_CG/$unit.scope
printf '%s\n' "$unit" > "$SYSTEMD_UNIT_FILE"
mkdir -p "$cg"
printf 'populated 1\nfrozen 0\n' > "$cg/cgroup.events"
printf '%s\n' "$$" > "$cg/cgroup.procs"
printf '5242880\n' > "$cg/memory.peak"
"$@" &
child=$!
printf '%s\n' "$child" > "$cg/cgroup.procs"
wait "$child"; rc=$?
if [ "${TEST_LINGER:-0}" != 1 ]; then
  printf 'populated 0\nfrozen 0\n' > "$cg/cgroup.events"
  : > "$cg/cgroup.procs"
  # Model systemd's delayed directory removal. Checks can hold it at a barrier.
  (
    if [ "${TEST_CLEANUP_HOLD:-0}" = 1 ]; then
      timeout 20 bash -c 'until test -f "$1"; do sleep .02; done' _ "$TEST_TMP/cleanup.release"
    else sleep .1; fi
    rm -rf "$cg"
  ) > /dev/null 2>&1 &
else
  python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1],sys.argv[1:])' bash -c \
    'timeout 20 bash -c '\''until test -f "$1"; do sleep .02; done'\'' _ "$2"; printf "populated 0\nfrozen 0\n" > "$1/cgroup.events"; rm -rf "$1"' _ "$cg" "$TEST_TMP/linger.release" &
  printf '%s\n' "$!" > "$cg/cgroup.procs"
  printf '%s\n' "$!" > "$TEST_TMP/linger.pid"
fi
exit "$rc"
STUB
cat > "$TEST_TMP/bin/sleep" <<'STUB'
#!/usr/bin/env bash
for fd in 7 8 9; do [ ! -e /proc/$$/fd/$fd ] || { touch "$FD_LEAK"; exit 90; }; done
if [ "$1" = 1 ]; then
  printf '%s\n' "$$" > "$SAMPLER_SEEN"
  for link in /proc/$$/fd/*; do
    target=$(realpath "$link" 2>/dev/null) || continue
    case "$target" in "$HEAVY_LOCK"|"$HEAVY_LOCK.runs/"*) touch "$FD_LEAK"; exit 90;; esac
  done
fi
exec "$TEST_SANDBOX/bin/sleep" "$@"
STUB
cat > "$TEST_TMP/bin/flock" <<'STUB'
#!/usr/bin/env bash
# At publication, the admission mutex must still be owned. A separate open
# must conflict; inherited flock descriptors themselves are intentionally allowed.
if [ "${TEST_MUTEX_AUDIT:-0}" = 1 ] && [ "${1:-}" = -u ] && [ "${2:-}" = 8 ]; then
  target=$(realpath "/proc/$$/fd/8" 7>&- 8>&- 9>&-) || exit 90
  if "$TEST_SANDBOX/bin/flock" -n "$target" true 7>&- 8>&- 9>&-; then
    touch "$TEST_TMP/mutex-unheld" 7>&- 8>&- 9>&-
  fi
fi
if [ "${TEST_NESTED_AUDIT:-0}" = 1 ] && [ "${1:-}" = -w ] && [ "${3:-}" = 8 ]; then
  touch "$TEST_TMP/nested-mutex-attempt" 7>&- 8>&- 9>&-
fi
if [ "${TEST_LOG_AUDIT:-0}" = 1 ] && [ "${1:-}" = -w ] && [ "${3:-}" = 6 ]; then
  touch "$TEST_TMP/log-attempt-$PPID" 7>&- 8>&- 9>&-
fi
exec "$TEST_SANDBOX/bin/flock" "$@"
STUB
cat > "$TEST_TMP/command" <<'COMMAND'
#!/usr/bin/env bash
set -euo pipefail
name=$1
printf '%s\n' "$$" > "$TEST_TMP/$name.pid"
date +%s%N > "$TEST_TMP/$name.start"
case "${COMMAND_MODE:-release}" in
  overlap) other=${2:-r2}; [ "$name" != r2 ] || other=r1; timeout 20 bash -c 'until test -f "$1"; do sleep .02; done' _ "$TEST_TMP/$other.start";;
  stress) sleep .5;;
  quick) :;;
  nested)
    timeout 20 bash -c 'until test -f "$1"; do sleep .02; done' _ "$TEST_TMP/nest-go"
    "$HEAVY_UNDER_TEST" bash -c 'touch "$1"; exit 17' _ "$TEST_TMP/nested.start" && exit 91 || rc=$?
    [ "$rc" = 17 ]
    test "$(wc -l < "$HEAVY_LOCK.holder")" = 1
    test "$(grep -l '^heavy-run ' "$HEAVY_LOCK.runs/"*.run | wc -l)" = 2
    ;;
  nested_busy)
    exec 4>"$HEAVY_LOCK.runs/lock"; flock -x 4
    touch "$TEST_TMP/nested-mutex-held"
    env TEST_NESTED_AUDIT=1 HEAVY_WAIT_MAX_S="${NESTED_WAIT:-18}" "$HEAVY_UNDER_TEST" \
      bash -c 'touch "$1"; exit 17' _ "$TEST_TMP/nested.start" 4>&- &
    nested_pid=$!
    if [ "${NESTED_WAIT:-18}" = 0 ]; then
      rc=0; wait "$nested_pid" || rc=$?; test "$rc" = 75
      touch "$TEST_TMP/nested.refused"
    fi
    timeout 20 bash -c 'until test -f "$1"; do sleep .02; done' _ "$TEST_TMP/nested-mutex-release"
    exec 4>&-
    if [ "${NESTED_WAIT:-18}" != 0 ]; then
      rc=0; wait "$nested_pid" || rc=$?; test "$rc" = 17
    fi
    ;;
  fifo)
    ! grep -q ' waiting ' "$TEST_TMP/r2-entry" || exit 1
    ;;
  *) timeout 20 bash -c 'until test -f "$1"; do sleep .02; done' _ "$TEST_TMP/$name.release";;
esac
date +%s%N > "$TEST_TMP/$name.end"
exit "${COMMAND_RC:-0}"
COMMAND
chmod +x "$TEST_TMP/bin/systemd-run" "$TEST_TMP/bin/sleep" "$TEST_TMP/bin/flock" "$TEST_TMP/command"
export TEST_TMP HEAVY_UNDER_TEST=$heavy
launch() {
  local name=$1; shift
  rm -f "$TEST_TMP/$name.start" "$TEST_TMP/$name.end" "$TEST_TMP/$name.release"
  # Reset SIGINT, create a group to reap stub/sampler children too, then exec.
  python3 -c 'import os,signal,sys; os.setsid(); signal.signal(signal.SIGINT,signal.SIG_DFL); os.execvp(sys.argv[1],sys.argv[1:])' \
    env "$@" "$heavy" bash "$TEST_TMP/command" "$name" 5>&- > "$TEST_TMP/$name.out" 2> "$TEST_TMP/$name.err" &
  launched=$!; pids+=("$launched")
}
await() {
  local end=$((SECONDS + 20))
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || { echo "timed out: $*" >&2; cat "$TEST_TMP/"*.err >&2; return 1; }
    sleep .02
  done
}
started() { test -f "$TEST_TMP/$1.start"; }
entry_for() {
  local path
  shopt -s nullglob
  for path in "$HEAVY_LOCK.runs/"*.run; do
    if grep -q "^heavy-run 1 [0123456789]* $1 " "$path"; then printf '%s\n' "$path"; return 0; fi
  done
  return 1
}
waiting() {
  local path
  path=$(entry_for "$1") || return 1
  grep -q ' waiting ' "$path" && grep -q "$2" "$TEST_TMP/$3.err"
}
joined_waiting() {
  local end=$((SECONDS + 20))
  until waiting "$1" "$2" "$3"; do
    if started "$3"; then
      echo "command $3 started while it should be waiting for $2" >&2
      return 1
    fi
    [ "$SECONDS" -lt "$end" ] || { echo "timed out waiting for $3: $2" >&2; cat "$TEST_TMP/"*.err >&2; return 1; }
    sleep .02
  done
  test ! -f "$TEST_TMP/$3.start"
}
release() { touch "$TEST_TMP/$1.release"; }
ended_ok() { local rc=0; wait "$1" || rc=$?; test "$rc" = "${2:-0}"; }
empty_ledger() { shopt -s nullglob; local files=("$HEAVY_LOCK.runs/"*.run); test "${#files[@]}" = 0; }
start_holder() { launch r1 "$@"; r1=$launched; await started r1; }
blocked_pair() {
  local reason=$1; shift
  launch r2 "$@"; r2=$launched
  joined_waiting "$r2" "$reason" r2
  release r1; ended_ok "$r1"
  await started r2; release r2; ended_ok "$r2"
}
fixture_entry() {
  local state=$1 mode=$2 cap=$3 limit=$4 unit=$5
  mkdir -p "$HEAVY_LOCK.runs"
  fixture=$HEAVY_LOCK.runs/1-999999-1-1.run
  printf 'heavy-run 1 1 999999 %s %s %s %s %s\npid 999999 since fixture in fixture: fixture\n' "$state" "$mode" "$cap" "$limit" "$unit" > "$fixture"
}
case "$PARALLEL_CASE" in
1)
  launch r1 COMMAND_MODE=overlap; r1=$launched
  launch r2 COMMAND_MODE=overlap; r2=$launched
  ended_ok "$r1"; ended_ok "$r2"
  test -f "$TEST_TMP/r1.start"; test -f "$TEST_TMP/r2.start"
  python3 - "$TEST_TMP" <<'PY'
import pathlib,sys
p=pathlib.Path(sys.argv[1]); t=lambda n:int((p/n).read_text())
assert max(t('r1.start'),t('r2.start')) < min(t('r1.end'),t('r2.end'))
PY
  ;;
2)
  mem 219; start_holder
  blocked_pair 'waiting for memory'
  ;;
3)
  mem 220; start_holder
  launch r2; r2=$launched; await started r2
  grep -q 'effective cap 100 MB (220 MB available, 100 MB held by 1 other run(s), 20 MB reserved)' "$TEST_TMP/r2.err"
  for pid in "$r1" "$r2"; do
    admitted=$(entry_for "$pid")
    read -r _ _ _ _ _ _ own_cap _ own_unit < "$admitted"
    grep -Eq -- "--unit=$own_unit -p MemoryMax=${own_cap}M -p MemorySwapMax=0 --" "$SYSTEMD_CALLS"
  done
  release r2; ended_ok "$r2"
  jq -se 'last.effective_cap_mb == 100 and last.held_mb_at_start == 100 and last.runs_at_start == 1' "$HEAVY_RUNLOG"
  launch r3 HEAVY_MEM_MAX=101M; r3=$launched
  joined_waiting "$r3" 'waiting for memory' r3
  release r1; ended_ok "$r1"; await started r3; release r3; ended_ok "$r3"
  ;;
4)
  start_holder
  launch r2 HEAVY_MIN_AVAIL_MB=150; r2=$launched
  joined_waiting "$r2" 'waiting for memory' r2
  r2entry=$(entry_for "$r2"); ln -s "$r2entry" "$TEST_TMP/r2-entry"
  launch r3 COMMAND_MODE=fifo; r3=$launched
  joined_waiting "$r3" 'waiting in line' r3
  release r1; ended_ok "$r1"; await started r2; ended_ok "$r3"; release r2; ended_ok "$r2"
  ;;
5a)
  start_holder; blocked_pair 'waiting for the lock' HEAVY_SKIP_SYSTEMD=1
  ;;
5b)
  start_holder HEAVY_SKIP_SYSTEMD=1; blocked_pair 'waiting for the lock'
  ;;
5c)
  exec 5>"$HEAVY_LOCK"; flock -x 5
  printf 'fixture holder\n' > "$HEAVY_LOCK.holder"
  expect_rc 75 env HEAVY_WAIT_MAX_S=0 "$heavy" touch "$TEST_TMP/refused"
  grep -q 'waiting for the lock' "$TEST_TMP/err"; grep -qx 'fixture holder' "$HEAVY_LOCK.holder"
  test ! -e "$TEST_TMP/refused"; exec 5>&-
  start_holder
  ! flock -x -n "$HEAVY_LOCK" true || exit 1
  release r1; ended_ok "$r1"
  ;;
5d)
  if ! git -C "$TEST_ROOT" show 8b77ad7:heavy > "$TEST_TMP/old-heavy"; then echo 'skip: v0.1 history unavailable'; exit 0; fi
  chmod +x "$TEST_TMP/old-heavy"
  saved=$heavy; heavy=$TEST_TMP/old-heavy
  start_holder HEAVY_SKIP_SYSTEMD=1
  heavy=$saved; blocked_pair 'waiting for the lock'
  start_holder; heavy=$TEST_TMP/old-heavy
  # v0.1 has no ledger entry, so observe its message and absence of its marker.
  launch r2 HEAVY_SKIP_SYSTEMD=1; r2=$launched
  await grep -q 'waiting for the lock' "$TEST_TMP/r2.err"; test ! -e "$TEST_TMP/r2.start"
  release r1; ended_ok "$r1"; await started r2; release r2; ended_ok "$r2"
  ;;
6a)
  mem 1000; start_holder HEAVY_MAX_RUNS=2
  launch r2 HEAVY_MAX_RUNS=2; r2=$launched; await started r2
  launch r3 HEAVY_MAX_RUNS=2; r3=$launched; joined_waiting "$r3" 'waiting for a run slot: 2 running, max_runs 2' r3
  release r1; ended_ok "$r1"; await started r3; release r2; release r3; ended_ok "$r2"; ended_ok "$r3"
  ;;
6b)
  mem 1000; start_holder HEAVY_MAX_RUNS=1
  blocked_pair 'waiting for a run slot: 1 running, max_runs 1' HEAVY_MAX_RUNS=0
  ;;
7a|7b)
  mem 219; start_holder
  old=$(entry_for "$r1"); unit=$(awk '{if(NR==1) print $9}' "$old")
  cp "$old" "$TEST_TMP/entry-before"
  kill -KILL "$r1"; wait "$r1" 2>/dev/null || true
  if [ "$PARALLEL_CASE" = 7a ]; then
    launch r2; r2=$launched
    joined_waiting "$r2" 'waiting for memory' r2
    grep -q ' running ' "$old"; grep -q '100 MB held by 1' "$TEST_TMP/r2.err"
    grep -Fq "; orphaned: $unit.scope" "$TEST_TMP/r2.err"
    python3 - "$old" "$TEST_TMP/entry-before" <<'PYTHON'
import pathlib,sys
assert pathlib.Path(sys.argv[1]).read_bytes() == pathlib.Path(sys.argv[2]).read_bytes()
PYTHON
    release r1; await test -f "$TEST_TMP/r1.end"; await test ! -d "$TEST_APP_CG/$unit.scope"
    await started r2; release r2; ended_ok "$r2"
    jq -se 'last.effective_cap_mb == 100 and last.held_mb_at_start == 0' "$HEAVY_RUNLOG"
  else
    # Model a dead owner whose command has already left its scope.
    rm -rf "$TEST_APP_CG/$unit.scope"; release r1; await test -f "$TEST_TMP/r1.end"
  fi
  expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  test ! -e "$old"; empty_ledger
  ;;
7c)
  fixture_entry waiting budget 0 0 none
  expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  test ! -e "$fixture"; empty_ledger
  ;;
7d)
  mem 219
  expect_rc 0 env TEST_LINGER=1 "$heavy" true
  pids+=("$(cat "$TEST_TMP/linger.pid")")
  unit=$(cat "$SYSTEMD_UNIT_FILE")
  grep -Fxq "heavy: processes from this run are still running in $unit.scope; they keep its 100 MB cap but no longer reserve memory" "$TEST_TMP/err"
  empty_ledger
  test -d "$TEST_APP_CG/$unit.scope"
  expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  jq -se 'last.effective_cap_mb == 100 and last.held_mb_at_start == 0' "$HEAVY_RUNLOG"
  touch "$TEST_TMP/linger.release"
  await test ! -d "$TEST_APP_CG/$unit.scope"
  ;;
7e)
  start_holder; old=$(entry_for "$r1")
  expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  test -e "$old"; grep -q ' running ' "$old"
  release r1; ended_ok "$r1"
  ;;
7f|7g|7l)
  mem 1000
  if [ "$PARALLEL_CASE" = 7l ]; then
    printf 'cpu io pids\n' > "$TEST_APP_CG/cgroup.controllers"
  fi
  start_holder
  old=$(entry_for "$r1"); unit=$(awk 'NR==1 {print $9}' "$old")
  kill -KILL "$r1"; wait "$r1" 2>/dev/null || true
  case "$PARALLEL_CASE" in
    7f) args=(HEAVY_MAX_RUNS=1); reason='waiting for a run slot';;
    7g) args=(HEAVY_SKIP_SYSTEMD=1); reason='waiting for the lock';;
    7l) args=(); reason='waiting for the lock';;
  esac
  launch r2 "${args[@]}"; r2=$launched
  joined_waiting "$r2" "$reason" r2
  grep -Fq "; orphaned: $unit.scope" "$TEST_TMP/r2.err"
  grep -q ' running ' "$old"
  expect_rc 75 env "${args[@]}" HEAVY_WAIT_MAX_S=0 HEAVY_RUN= "$heavy" true
  # This refused run queues behind r2; independently test the orphan timeout below.
  release r1; await test -f "$TEST_TMP/r1.end"
  await started r2; release r2; ended_ok "$r2"
  test ! -e "$old"
  # A real scope with sub-cgroups remains an orphan even with empty cgroup.procs.
  fixture_entry running budget 100 0 heavy-999999-1
  cg=$TEST_APP_CG/heavy-999999-1.scope; mkdir -p "$cg/child"
  printf 'populated 1\n' > "$cg/cgroup.events"
  : > "$cg/cgroup.procs"; printf '999999\n' > "$cg/child/cgroup.procs"
  if [ "$PARALLEL_CASE" = 7l ]; then
    fixture_entry running exclusive 100 0 heavy-999999-1
  fi
  expect_rc 75 env "${args[@]}" HEAVY_WAIT_MAX_S=0 "$heavy" true
  grep -Fq "$reason" "$TEST_TMP/err"
  test "$(grep -Fc '; orphaned: heavy-999999-1.scope' "$TEST_TMP/err")" = 2
  ;;
7h)
  mem 219
  expect_rc 0 env TEST_CLEANUP_HOLD=1 "$heavy" true
  cg=$TEST_APP_CG/$(cat "$SYSTEMD_UNIT_FILE").scope
  test -d "$cg"; grep -qx 'populated 0' "$cg/cgroup.events"
  ! grep -q 'processes from this run are still running' "$TEST_TMP/err" || exit 1
  empty_ledger
  expect_rc 0 env TEST_CLEANUP_HOLD=1 HEAVY_WAIT_MAX_S=0 "$heavy" true
  grep -Fq 'effective cap 100 MB (219 MB available, 20 MB reserved)' "$TEST_TMP/err"
  empty_ledger
  touch "$TEST_TMP/cleanup.release"
  ;;
7i)
  mem 219
  for state in running waiting; do
    fixture_entry "$state" budget "$([ "$state" = running ] && echo 100 || echo 0)" 0 heavy-999999-1
    cg=$TEST_APP_CG/heavy-999999-1.scope; mkdir -p "$cg"
    printf 'populated 0\nfrozen 0\n' > "$cg/cgroup.events"
    expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
    test -d "$cg"; test ! -e "$fixture"; empty_ledger
    grep -Fq 'effective cap 100 MB (219 MB available, 20 MB reserved)' "$TEST_TMP/err"
  done
  ;;
7j)
  mem 219
  for events in missing unreadable malformed; do
    fixture_entry running budget 100 0 heavy-999999-1
    cg=$TEST_APP_CG/heavy-999999-1.scope; mkdir -p "$cg"
    rm -f "$cg/cgroup.events"
    case "$events" in
      unreadable) printf 'populated 1\n' > "$cg/cgroup.events"; chmod 000 "$cg/cgroup.events";;
      malformed) printf 'populated 10\nfrozen 1\n' > "$cg/cgroup.events";;
    esac
    if [ "$events" = unreadable ] && [ -r "$cg/cgroup.events" ]; then
      printf 'skip: unreadable cgroup.events (running with elevated privileges)\n'
      continue
    fi
    expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
    test ! -e "$fixture"; empty_ledger
  done
  ;;
8a|8b|8c)
  start_holder HEAVY_MAX_RUNS=1
  launch r2 HEAVY_WAIT_MAX_S=2; r2=$launched
  joined_waiting "$r2" 'waiting for a run slot' r2
  old=$(entry_for "$r2")
  case "$PARALLEL_CASE" in
    8a) ended_ok "$r2" 75;; 8b) kill -TERM "$r2"; ended_ok "$r2" 143;; 8c) kill -INT "$r2"; ended_ok "$r2" 130;; esac
  test ! -e "$old"; test ! -e "$TEST_TMP/r2.start"
  release r1; ended_ok "$r1"; empty_ledger
  ;;
9a)
  start_holder
  flock -n "$HEAVY_LOCK.runs/lock" true
  release r1; ended_ok "$r1"
  ;;
9b)
  mkdir -p "$HEAVY_LOCK.runs"; exec 5>"$HEAVY_LOCK.runs/lock"; flock -x 5
  before=$SECONDS
  expect_rc 75 env HEAVY_WAIT_MAX_S=0 "$heavy" touch "$TEST_TMP/refused"
  test "$((SECONDS - before))" -ge 2
  test "$((SECONDS - before))" -le 3
  grep -q 'the run ledger is busy' "$TEST_TMP/err"; test ! -e "$TEST_TMP/refused"
  exec 5>&-
  ;;
9c)
  start_holder COMMAND_RC=23
  exec 5>"$HEAVY_LOCK.runs/lock"; flock -x 5
  release r1; ended_ok "$r1" 23
  exec 5>&-
  expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true; empty_ledger
  ;;
10)
  start_holder
  command_pid=$(cat "$TEST_TMP/r1.pid")
  await test -f "$SAMPLER_SEEN"
  python3 - "$command_pid" "$HEAVY_LOCK" <<'PY'
import os,pathlib,sys
for p in pathlib.Path('/proc/'+sys.argv[1]+'/fd').iterdir():
    try: target=os.readlink(p)
    except FileNotFoundError: continue
    assert target != sys.argv[2] and not target.startswith(sys.argv[2]+'.runs/'), target
PY
  test ! -e "$FD_LEAK"
  test "$(wc -l < "$SYSTEMD_PROBES")" = 1
  release r1; ended_ok "$r1"
  test ! -e "$FD_LEAK"
  ;;
11a)
  start_holder
  launch r2; r2=$launched; await started r2
  test "$(wc -l < "$HEAVY_LOCK.holder")" = 2
  grep -Eq "^pid $r1 since .*: bash$" "$HEAVY_LOCK.holder"
  grep -Eq "^pid $r2 since .*: bash$" "$HEAVY_LOCK.holder"
  ! grep -q 'command\|release' "$HEAVY_LOCK.holder" || exit 1
  release r1; ended_ok "$r1"; test "$(wc -l < "$HEAVY_LOCK.holder")" = 1
  release r2; ended_ok "$r2"; test ! -e "$HEAVY_LOCK.holder"
  start_holder HEAVY_LOG_COMMANDS=1
  launch r2 HEAVY_LOG_COMMANDS=1; r2=$launched; await started r2
  test "$(wc -l < "$HEAVY_LOCK.holder")" = 2
  grep -q "$TEST_TMP/command r1" "$HEAVY_LOCK.holder"; grep -q "$TEST_TMP/command r2" "$HEAVY_LOCK.holder"
  release r1; release r2; ended_ok "$r1"; ended_ok "$r2"
  ;;
11b)
  exec 5>"$HEAVY_LOCK"; flock -x 5
  printf 'fixture holder\n' > "$HEAVY_LOCK.holder"
  expect_rc 75 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  grep -qx 'fixture holder' "$HEAVY_LOCK.holder"
  expect_rc 75 env HEAVY_WAIT_MAX_S=2 "$heavy" true
  grep -qx 'fixture holder' "$HEAVY_LOCK.holder"; exec 5>&-
  ;;
11c)
  for kind in readonly symlink; do
    rm -f "$HEAVY_LOCK.holder"
    if [ "$kind" = readonly ]; then printf 'stale\n' > "$HEAVY_LOCK.holder"; chmod 0444 "$HEAVY_LOCK.holder"
    else ln -s /dev/null "$HEAVY_LOCK.holder"; fi
    start_holder
    grep -q "^pid $r1 " "$HEAVY_LOCK.holder"; test ! -L "$HEAVY_LOCK.holder"
    ! grep -q 'warning: cannot write holder' "$TEST_TMP/r1.err" || exit 1
    release r1; ended_ok "$r1"; test ! -e "$HEAVY_LOCK.holder"
    rm -f "$TEST_TMP/r1.start" "$TEST_TMP/r1.release"
  done
  ;;
12a|12b)
  fixture_entry running budget 100 0 none
  printf 'corrupt\n' > "$fixture"
  if [ "$PARALLEL_CASE" = 12a ]; then
    exec 5<"$fixture"; flock -x 5
    expect_rc 75 env HEAVY_WAIT_MAX_S=0 "$heavy" true
    grep -q 'waiting for the lock' "$TEST_TMP/err"; test -e "$fixture"; exec 5>&-
  else expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true; test ! -e "$fixture"; fi
  ;;
12c)
  mem 10
  launch r1 HEAVY_MIN_AVAIL_MB=100; r1=$launched
  joined_waiting "$r1" 'MB available, waiting for' r1
  old=$(entry_for "$r1")
  flock "$HEAVY_LOCK.runs/lock" bash -c 'printf "corrupt\n" > "$1"' _ "$old"
  ended_ok "$r1" 75; grep -q 'own run entry is corrupt' "$TEST_TMP/r1.err"; test ! -e "$old"
  ;;
13a)
  printf 'cpu io pids\n' > "$TEST_APP_CG/cgroup.controllers"
  start_holder
  grep -q 'memory controller not available for user scopes; running alone' "$TEST_TMP/r1.err"
  blocked_pair 'waiting for the lock'
  ;;
13b)
  printf '104857600\n' > "${TEST_APP_CG%/*}/memory.max"
  start_holder
  grep -q 'memory limit on .* (100 MB); running alone' "$TEST_TMP/r1.err"
  blocked_pair 'waiting for the lock'
  ;;
14)
  start_holder COMMAND_MODE=nested
  launch r2 HEAVY_SKIP_SYSTEMD=1; r2=$launched; joined_waiting "$r2" 'waiting for the lock' r2
  touch "$TEST_TMP/nest-go"
  ended_ok "$r1"; test -e "$TEST_TMP/nested.start"
  grep -q 'already inside a heavy run on this lock' "$TEST_TMP/r1.err"
  await started r2; release r2; ended_ok "$r2"
  jq -se 'length == 2' "$HEAVY_RUNLOG"
  expect_rc 0 env HEAVY_RUN="$HEAVY_LOCK.runs/stale.run" "$heavy" true
  ! grep -q 'already inside' "$TEST_TMP/err" || exit 1
  ;;
15)
  mem 220
  for i in 1 2 3 4 5 6; do launch "s$i" COMMAND_MODE=stress TEST_MUTEX_AUDIT=1; done
  for pid in "${pids[@]}"; do ended_ok "$pid"; done
  python3 - "$TEST_TMP" <<'PY'
import pathlib,sys
p=pathlib.Path(sys.argv[1]); events=[]
for i in range(1,7):
    start=int((p/f's{i}.start').read_text()); end=int((p/f's{i}.end').read_text()); assert end>start
    events.extend([(start,1),(end,-1)])
n=maximum=0
for _,delta in sorted(events): n+=delta; maximum=max(maximum,n)
assert maximum==2, maximum
PY
  test ! -e "$TEST_TMP/mutex-unheld"
  empty_ledger
  ;;
16)
  mem 1000
  big=$(python3 -c 'print("x"*100000)')
  for i in 1 2 3 4 5 6 7 8; do
    python3 -c 'import os,signal,sys; os.setsid(); signal.signal(signal.SIGINT,signal.SIG_DFL); os.execvp(sys.argv[1],sys.argv[1:])' \
      env HEAVY_LOG_COMMANDS=1 "$heavy" bash -c 'exit 0' _ "$big" > "$TEST_TMP/l$i.out" 2> "$TEST_TMP/l$i.err" &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do ended_ok "$pid"; done
  jq -se 'length == 8 and all(.[]; (.cmd|length)>100000 and (keys|length)==21)' "$HEAVY_RUNLOG"
  ;;
17)
  for value in 08 -1 abc 10000000000; do
    expect_rc 64 env HEAVY_MAX_RUNS="$value" "$heavy" true; grep -q HEAVY_MAX_RUNS "$TEST_TMP/err"
    printf 'max_runs=%s\n' "$value" > "$TEST_TMP/config-file"
    expect_rc 64 env -u HEAVY_MAX_RUNS HEAVY_CONFIG="$TEST_TMP/config-file" "$heavy" true
    grep -q "$TEST_TMP/config-file:1" "$TEST_TMP/err"
  done
  expect_rc 0 "$heavy" --help
  cores=$(nproc); limit=$((cores/4)); [ "$limit" -ge 1 ] || limit=1
  grep -Eq "HEAVY_MAX_RUNS +max_runs +$limit$" "$TEST_TMP/out"
  grep -q 'HEAVY_CGROUP_ROOT' "$TEST_TMP/out"
  python3 - "$TEST_TMP/out" <<'PY'
import sys
rows=[s for s in open(sys.argv[1]) if s.startswith('HEAVY_')]
assert len({s.index(s.split()[1]) for s in rows})==1
PY
  printf '#!/usr/bin/env bash\nexit 1\n' > "$TEST_TMP/bin/nproc"
  chmod +x "$TEST_TMP/bin/nproc"
  expect_rc 0 "$heavy" --help
  grep -Eq 'HEAVY_MAX_RUNS +max_runs +1$' "$TEST_TMP/out"
  ;;
18)
  expect_rc 0 "$heavy" true
  jq -se 'last.wait_secs == 0 and last.runs_at_start == 0 and last.held_mb_at_start == 0 and (last|keys|length)==20' "$HEAVY_RUNLOG"
  start_holder HEAVY_MAX_RUNS=1
  blocked_pair 'waiting for a run slot'
  jq -se 'last.wait_secs >= 2 and last.runs_at_start == 0 and last.held_mb_at_start == 0' "$HEAVY_RUNLOG"
  start_holder
  launch r2; r2=$launched; await started r2; release r2; ended_ok "$r2"
  jq -se 'last.wait_secs == 0 and last.runs_at_start == 1 and last.held_mb_at_start == 100' "$HEAVY_RUNLOG"
  release r1; ended_ok "$r1"
  ;;
4b)
  start_holder
  launch r2 HEAVY_SKIP_SYSTEMD=1; r2=$launched
  joined_waiting "$r2" 'waiting for the lock' r2
  r2entry=$(entry_for "$r2"); ln -s "$r2entry" "$TEST_TMP/r2-entry"
  launch r3 COMMAND_MODE=fifo; r3=$launched
  joined_waiting "$r3" 'waiting in line' r3
  release r1; ended_ok "$r1"
  await started r2
  # r3 now waits for the exclusive owner; its state still precedes its command.
  joined_waiting "$r3" 'waiting for the lock' r3
  release r2; ended_ok "$r2"; ended_ok "$r3"
  ;;
5e)
  start_holder HEAVY_SKIP_SYSTEMD=1
  ! flock -s -n "$HEAVY_LOCK" true || exit 1
  if git -C "$TEST_ROOT" show 8b77ad7:heavy > "$TEST_TMP/old-heavy"; then
    chmod +x "$TEST_TMP/old-heavy"
    saved=$heavy; heavy=$TEST_TMP/old-heavy
    launch r2 HEAVY_SKIP_SYSTEMD=1; r2=$launched
    await grep -q 'waiting for the lock' "$TEST_TMP/r2.err"; test ! -e "$TEST_TMP/r2.start"
    release r1; ended_ok "$r1"; await started r2; release r2; ended_ok "$r2"
    heavy=$saved
  else
    echo 'skip: v0.1 history unavailable'; release r1; ended_ok "$r1"
  fi
  ;;
7k)
  python3 - "$heavy" <<'PYTHON'
import pathlib,re,sys
s=pathlib.Path(sys.argv[1]).read_text()
assert 'lingering' not in s
sweep=s.split('sweep() {',1)[1].split('\nrewrite_holder() {',1)[0]
assert not re.search(r'(?<![<&])>(?!&).*\$(?:path|entry)', sweep)
assert 'write_entry' not in sweep
assert re.findall(r'^\s*write_entry (\w+)',s,re.M) == ['running']
assert 'write_entry waiting 0' in s
finish=s.split('finish_entry() {',1)[1].split('\ncleanup() {',1)[0]
assert finish.index('exec 9>&-') < finish.index('flock -u 8')
after=s.split('rc=$? in_command=0\nend=$(ext date +%s)',1)[1]
assert after.index('\nfinish_entry\n') < after.index('peak_json=null')
PYTHON
  ;;
9d)
  start_holder COMMAND_RC=23
  exec 5>"$HEAVY_LOCK.runs/lock"; flock -x 5
  release r1
  await test -f "$TEST_TMP/r1.end"
  # The mutex stays held until finish times out; execution time excludes cleanup.
  ended_ok "$r1" 23
  jq -se 'last.rc == 23 and (last.secs == 0 or last.secs == 1)' "$HEAVY_RUNLOG"
  exec 5>&-
  expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  empty_ledger
  ;;
11d)
  start_holder HEAVY_MAX_RUNS=1
  launch r2 HEAVY_SKIP_SYSTEMD=1; r2=$launched
  joined_waiting "$r2" 'waiting for the lock' r2
  # A time requirement is measured after the state barrier, not used as ordering.
  python3 -c 'import time; deadline=time.monotonic()+2.1
while time.monotonic()<deadline: time.sleep(.02)'
  admitted_after=$(date +%s)
  release r1; ended_ok "$r1"; await started r2
  ! grep -q 'held by: unknown' "$TEST_TMP/r2.err" || exit 1
  python3 - "$HEAVY_LOCK.holder" "$r2" "$admitted_after" <<'PYTHON'
import datetime,pathlib,sys
line=pathlib.Path(sys.argv[1]).read_text().split()
assert line[:2] == ['pid', sys.argv[2]]
assert datetime.datetime.fromisoformat(line[3].replace('Z','+00:00')).timestamp() >= int(sys.argv[3])
PYTHON
  release r2; ended_ok "$r2"
  ;;
13c)
  rm -rf "$TEST_APP_CG"
  expect_rc 0 "$heavy" true
  ! grep -q 'No such file' "$TEST_TMP/err" || exit 1
  test "$(awk 'NR==1 {print $0}' "$TEST_TMP/err")" = 'heavy: effective cap 100 MB (240 MB available, 20 MB reserved)'
  test "$(awk 'NR==2 {print $0}' "$TEST_TMP/err")" = 'heavy: memory controller not available for user scopes; running alone'
  ;;
14b|14c)
  if [ "$PARALLEL_CASE" = 14c ]; then args=(NESTED_WAIT=0); else args=(); fi
  start_holder COMMAND_MODE=nested_busy "${args[@]}"
  await test -f "$TEST_TMP/nested-mutex-held"
  await test -f "$TEST_TMP/nested-mutex-attempt"
  before=$SECONDS
  if [ "$PARALLEL_CASE" = 14b ]; then
    python3 -c 'import time; deadline=time.monotonic()+2.2
while time.monotonic()<deadline: time.sleep(.02)'
    test ! -e "$TEST_TMP/nested.start"
    test "$(grep -l '^heavy-run ' "$HEAVY_LOCK.runs/"*.run | wc -l)" = 1
    touch "$TEST_TMP/nested-mutex-release"
    ended_ok "$r1"
    test -e "$TEST_TMP/nested.start"
    grep -q 'already inside a heavy run on this lock' "$TEST_TMP/r1.err"
  else
    await test -f "$TEST_TMP/nested.refused"
    test "$((SECONDS - before))" -le 3
    test ! -e "$TEST_TMP/nested.start"
    grep -q 'the run ledger is busy' "$TEST_TMP/r1.err"
    touch "$TEST_TMP/nested-mutex-release"; ended_ok "$r1"
  fi
  test "$(wc -l < "$SYSTEMD_PROBES")" = 1
  jq -se 'length == 1' "$HEAVY_RUNLOG"
  empty_ledger
  ;;
14d)
  start_holder
  old=$(entry_for "$r1"); unit=$(awk 'NR==1 {print $9}' "$old")
  kill -KILL "$r1"; wait "$r1" 2>/dev/null || true
  expect_rc 17 env HEAVY_RUN="$old" "$heavy" bash -c 'exit 17'
  grep -q 'already inside a heavy run on this lock' "$TEST_TMP/err"
  test "$(wc -l < "$SYSTEMD_PROBES")" = 1
  test ! -e "$HEAVY_RUNLOG"
  release r1; await test -f "$TEST_TMP/r1.end"; await test ! -d "$TEST_APP_CG/$unit.scope"
  expect_rc 0 env HEAVY_RUN="$old" HEAVY_WAIT_MAX_S=0 "$heavy" true
  ! grep -q 'already inside' "$TEST_TMP/err" || exit 1
  test ! -e "$old"
  ;;
16b)
  exec 5>>"$HEAVY_RUNLOG"; flock -x 5
  launch r1 COMMAND_MODE=quick TEST_LOG_AUDIT=1; r1=$launched
  launch r2 COMMAND_MODE=quick TEST_LOG_AUDIT=1; r2=$launched
  await test -f "$TEST_TMP/log-attempt-$r1"
  await test -f "$TEST_TMP/log-attempt-$r2"
  test ! -s "$HEAVY_RUNLOG"
  # Both runs have finished their commands and reached the append barrier.
  test -f "$TEST_TMP/r1.end"; test -f "$TEST_TMP/r2.end"
  exec 5>&-
  ended_ok "$r1"; ended_ok "$r2"
  jq -se 'length == 2 and all(.[]; .rc == 0 and (keys|length)==20)' "$HEAVY_RUNLOG"
  ;;
16c)
  exec 5>>"$HEAVY_RUNLOG"; flock -x 5
  launch r1 COMMAND_MODE=quick COMMAND_RC=23 TEST_LOG_AUDIT=1; r1=$launched
  await test -f "$TEST_TMP/log-attempt-$r1"
  ended_ok "$r1" 23
  grep -q 'heavy: warning: could not write run log' "$TEST_TMP/r1.err"
  test ! -s "$HEAVY_RUNLOG"
  exec 5>&-
  ;;
17b)
  newline_lock=$TEST_TMP/$'lock\n'
  exec 5>"$newline_lock"; flock -x 5
  expect_rc 75 env HEAVY_LOCK="$newline_lock" HEAVY_WAIT_MAX_S=0 "$heavy" true
  grep -q 'waiting for the lock' "$TEST_TMP/err"
  exec 5>&-
  cat > "$TEST_TMP/bin/realpath" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
  chmod +x "$TEST_TMP/bin/realpath"
  expect_rc 64 "$heavy" true
  grep -q 'cannot resolve lock.*HEAVY_LOCK' "$TEST_TMP/err"
  rm "$TEST_TMP/bin/realpath"
  ;;
18b)
  fixture_entry running budget 100 0 heavy-999999-1
  mkdir -p "$TEST_APP_CG/heavy-999999-1.scope"
  printf 'populated 1\n' > "$TEST_APP_CG/heavy-999999-1.scope/cgroup.events"
  # An admitted peer publishes the orphan in the holder and counts it in its log.
  start_holder
  test "$(wc -l < "$HEAVY_LOCK.holder")" = 2
  grep -q '^pid 999999 ' "$HEAVY_LOCK.holder"
  release r1; ended_ok "$r1"
  jq -se 'last.runs_at_start == 1 and last.held_mb_at_start == 100' "$HEAVY_RUNLOG"
  # Multiple orphans are named on the wait and timeout lines.
  second=$HEAVY_LOCK.runs/2-999998-1-1.run
  printf 'heavy-run 1 2 999998 running budget 100 0 heavy-999998-1\npid 999998 since fixture in fixture: fixture\n' > "$second"
  mkdir -p "$TEST_APP_CG/heavy-999998-1.scope"
  printf 'populated 1\n' > "$TEST_APP_CG/heavy-999998-1.scope/cgroup.events"
  expect_rc 75 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  test "$(grep -Fc '; orphaned: heavy-999999-1.scope, heavy-999998-1.scope' "$TEST_TMP/err")" = 2
  ;;
7m)
  fixture_entry running exclusive 100 1 none
  expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  test ! -e "$fixture"; empty_ledger
  ;;
9e)
  start_holder HEAVY_MAX_RUNS=1
  launch r2 HEAVY_WAIT_MAX_S=2; r2=$launched
  joined_waiting "$r2" 'waiting for a run slot' r2
  old=$(entry_for "$r2")
  exec 5>"$HEAVY_LOCK.runs/lock"; flock -x 5
  before=$SECONDS
  ended_ok "$r2" 75
  test "$((SECONDS - before))" -le 5
  grep -q 'the run ledger is busy' "$TEST_TMP/r2.err"
  test ! -e "$TEST_TMP/r2.start"
  test ! -e "$old"
  exec 5>&-
  release r1; ended_ok "$r1"
  expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  test ! -e "$old"; empty_ledger
  ;;
7n|7o)
  mem 219; start_holder TEST_LINGER=1
  old=$(entry_for "$r1"); unit=$(awk 'NR==1 {print $9}' "$old")
  if [ "$PARALLEL_CASE" = 7n ]; then signal=TERM; status=143
  else signal=INT; status=130; fi
  # launch resets SIGINT; send only to the wrapper while its command is blocked.
  kill -"$signal" "$r1"
  test ! -f "$TEST_TMP/r1.end"; test -e "$old"
  release r1; ended_ok "$r1" "$status"
  test -f "$TEST_TMP/r1.end"
  pids+=("$(cat "$TEST_TMP/linger.pid")")
  grep -Fxq "heavy: processes from this run are still running in $unit.scope; they keep its 100 MB cap but no longer reserve memory" "$TEST_TMP/r1.err"
  grep -qx 'populated 1' "$TEST_APP_CG/$unit.scope/cgroup.events"
  test ! -e "$old"; empty_ledger
  expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  jq -se 'last.effective_cap_mb == 100 and last.held_mb_at_start == 0 and last.wait_secs == 0' "$HEAVY_RUNLOG"
  touch "$TEST_TMP/linger.release"
  await test ! -d "$TEST_APP_CG/$unit.scope"
  ;;
9f)
  mem 219; start_holder TEST_LINGER=1 COMMAND_RC=23
  old=$(entry_for "$r1"); unit=$(awk 'NR==1 {print $9}' "$old")
  exec 5>"$HEAVY_LOCK.runs/lock"; flock -x 5
  release r1; await test -f "$TEST_TMP/r1.end"
  ended_ok "$r1" 23
  pids+=("$(cat "$TEST_TMP/linger.pid")")
  grep -Fxq "heavy: processes from this run are still running in $unit.scope; they keep its 100 MB cap but no longer reserve memory" "$TEST_TMP/r1.err"
  grep -qx 'populated 1' "$TEST_APP_CG/$unit.scope/cgroup.events"
  # Finish has timed out, but this test still holds the mutex.
  ! flock -n "$HEAVY_LOCK.runs/lock" true || exit 1
  test ! -e "$old"; empty_ledger
  jq -se 'last.rc == 23' "$HEAVY_RUNLOG"
  grep -q "^pid $r1 " "$HEAVY_LOCK.holder"
  exec 5>&-
  expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
  jq -se 'last.effective_cap_mb == 100 and last.held_mb_at_start == 0 and last.wait_secs == 0' "$HEAVY_RUNLOG"
  test ! -e "$HEAVY_LOCK.holder"; empty_ledger
  touch "$TEST_TMP/linger.release"
  await test ! -d "$TEST_APP_CG/$unit.scope"
  ;;
19)
  stderr_checks
  test "$TEST_FAIL" = 0
  ;;
*) echo "unknown parallel case $PARALLEL_CASE" >&2; exit 1;;
esac
