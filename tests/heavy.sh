#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$(realpath -- "$0")")/lib.sh" heavy
heavy=$TEST_ROOT/heavy
cd "$TEST_TMP"
repo_init "$TEST_TMP/one"
repo_init "$TEST_TMP/two"
export HEAVY_STATE_DIR=$XDG_STATE_HOME/heavy
secret=$'printf "%s" "TOKEN=secret"\ntrue'
check 'quoted multiline command runs' expect_rc 0 "$heavy" bash -c "$secret"
log=$HEAVY_STATE_DIR/heavy-runs.jsonl
check 'exact JSON contract keys' jq -e 'keys == (["ts","cwd","prog","rc","secs","peak_mb","avail_mb_at_start","cap","effective_cap_mb","wait_secs","runs_at_start","held_mb_at_start","kind","repo","reserve_mb","passed","min_avail_mb","max_temp_c","throttled_ms","tree"]|sort)' "$log"
check 'program basename and uncapped fields' jq -e '.prog == "bash" and .rc == 0 and .cap == "none" and .peak_mb == null' "$log"
check 'no secret or command text' bash -c '! grep -E "secret|TOKEN|printf" "$1"' _ "$log"
export HEAVY_LOG_COMMANDS=true
check 'command logging enabled' expect_rc 0 "$heavy" bash -c "$secret"
check 'command is valid JSON and preserved exactly' jq -se --arg cmd "bash -c $secret" 'last.cmd == $cmd and (last|keys|length) == 21' "$log"
export HEAVY_LOG_COMMANDS=false
check 'command status propagated' expect_rc 23 "$heavy" bash -c 'exit 23'
check 'nonzero status logged' jq -se 'last.rc == 23' "$log"
stderr_checks
# Two unrelated projects must still serialize through the same machine lock.
(cd "$TEST_TMP/one"; "$heavy" bash -c 'touch "$1"; timeout 20 bash -c '\''until test -f "$1"; do sleep .02; done'\'' _ "$3"; touch "$2"' _ "$TEST_TMP/started" "$TEST_TMP/ended" "$TEST_TMP/first.release") > "$TEST_TMP/first.out" 2> "$TEST_TMP/first.err" &
first=$!
timeout 20 bash -c 'until test -f "$1"; do sleep .02; done' _ "$TEST_TMP/started"
check 'first holds a private holder record' bash -c '! grep -E "touch|sleep" "$1" && grep -E "bash$" "$1"' _ "$HEAVY_STATE_DIR/heavy.lock.holder"
(cd "$TEST_TMP/two"; "$heavy" bash -c 'test -f "$1" && touch "$2"' _ "$TEST_TMP/ended" "$TEST_TMP/second") > "$TEST_TMP/second.out" 2> "$TEST_TMP/second.err" &
second=$!
legacy_waiter() {
  grep -q 'waiting for the lock' "$TEST_TMP/second.err" &&
    grep -q ' waiting ' "$HEAVY_STATE_DIR/heavy.lock.runs/"*.run &&
    test ! -f "$TEST_TMP/second"
}
for ((end=SECONDS+20; SECONDS<end;)); do legacy_waiter && break; sleep .02; done
check 'second project waited' legacy_waiter
touch "$TEST_TMP/first.release"
wait "$first"
second_rc=0
wait "$second" || second_rc=$?
check 'second project exits successfully after serialization' test "$second_rc" = 0
check 'second began after first ended' test -f "$TEST_TMP/second"
child_command='timeout 20 bash -c '\''until test -f "$1"; do sleep .02; done'\'' _ "$1"; touch "$2"'
check 'background child can outlive wrapper' expect_rc 0 "$heavy" bash -c 'bash -c "$2" _ "$3" "$4" > /dev/null 2>&1 & echo $! > "$1"' _ "$TEST_TMP/child.pid" "$child_command" "$TEST_TMP/child.release" "$TEST_TMP/child.ended"
check 'background child is still alive' kill -0 "$(cat "$TEST_TMP/child.pid")"
check 'child did not inherit lock' expect_rc 0 env HEAVY_WAIT_MAX_S=0 "$heavy" true
touch "$TEST_TMP/child.release"
timeout 20 bash -c 'until test -f "$1"; do sleep .02; done' _ "$TEST_TMP/child.ended"
check 'usage exit' expect_rc 64 "$heavy"
printf 'MemTotal: 67108864 kB\nMemAvailable: 4194304 kB\n' > "$TEST_TMP/low-meminfo"
check 'memory timeout exit' expect_rc 75 env HEAVY_MEMINFO="$TEST_TMP/low-meminfo" HEAVY_MIN_AVAIL_MB=8192 HEAVY_RESERVE_MB=0 HEAVY_WAIT_MAX_S=0 "$heavy" touch "$TEST_TMP/timeout-command"
check 'memory timeout diagnostic' grep -Fq 'memory still below' "$TEST_TMP/err"
check 'memory timeout never executes command' test ! -e "$TEST_TMP/timeout-command"
# Probe/scope coverage uses a fake systemd-run, never the real user's bus.
cat > "$TEST_TMP/bin/systemd-run" <<'STUB'
#!/usr/bin/env bash
[ ! -e /proc/$$/fd/9 ] || exit 90
printf '%s\n' "$*" >> "$SYSTEMD_CALLS"
while [ "$1" != -- ]; do
  case "$1" in --unit=*) unit=${1#--unit=}; [[ "$unit" == *-probe ]] || printf '%s\n' "$unit" > "$SYSTEMD_UNIT_FILE" ;; esac
  shift
done
shift
if [[ "$unit" == *-probe ]]; then exec "$@"; fi
cg=$TEST_APP_CG/$unit.scope
mkdir -p "$cg"
printf 'populated 1\nfrozen 0\n' > "$cg/cgroup.events"
printf '%s\n' "$$" > "$cg/cgroup.procs"
if [ "${TEST_PEAK_EMPTY:-0}" != 1 ]; then printf '5242880\n' > "$cg/memory.peak"; fi
"$@"
rc=$?
printf 'populated 0\nfrozen 0\n' > "$cg/cgroup.events"
(sleep .1; rm -rf "$cg") > /dev/null 2>&1 &
exit "$rc"
STUB
chmod +x "$TEST_TMP/bin/systemd-run"
export SYSTEMD_CALLS=$TEST_TMP/systemd.calls
check 'default path probes and executes scope' expect_rc 0 env HEAVY_SKIP_SYSTEMD=0 "$heavy" true
check 'probe and cap calls recorded' bash -c 'test "$(wc -l < "$1")" = 2 && grep -E -q -- "-p MemoryMax=" "$1"' _ "$SYSTEMD_CALLS"
check 'effective cap recorded' jq -se 'last.cap != "none" and last.effective_cap_mb > 0' "$log"
cat > "$TEST_TMP/bin/systemd-run" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
check 'failed scope probe falls back under lock' expect_rc 0 env HEAVY_SKIP_SYSTEMD=0 "$heavy" true
check 'fallback cap recorded' jq -se 'last.cap == "none"' "$log"
check 'limit environment overrides' expect_rc 0 env HEAVY_LOCK="$TEST_TMP/override/lock" HEAVY_RUNLOG="$TEST_TMP/override/runs.jsonl" HEAVY_MEM_MAX=20M "$heavy" true
check 'override cap and log path used' jq -e '.effective_cap_mb == 20' "$TEST_TMP/override/runs.jsonl"
check 'override lock path used' test -f "$TEST_TMP/override/lock"
# flock timeout uses a fixture-owned fd; no subprocess can accidentally inherit it.
exec 7>"$HEAVY_STATE_DIR/heavy.lock"
flock -n 7
printf 'fixture holder\n' > "$HEAVY_STATE_DIR/heavy.lock.holder"
check 'lock timeout returns 75' expect_rc 75 env HEAVY_WAIT_MAX_S=0 "$heavy" true
check 'waiter preserves owner holder' grep -Fq 'fixture holder' "$HEAVY_STATE_DIR/heavy.lock.holder"
exec 7>&-
rm -f "$HEAVY_STATE_DIR/heavy.lock.holder"
check 'invalid limits return usage status' expect_rc 64 env HEAVY_MEM_MAX=invalid "$heavy" true
# Installed symlinks still find the real checkout, not their shim directory.
ln -s "$heavy" "$TEST_TMP/bin/heavy-link"
check 'realpath root through symlink' expect_rc 0 "$TEST_TMP/bin/heavy-link" true
# Defaults and config parsing.
unset HEAVY_STATE_DIR HEAVY_LOG_COMMANDS
cfg=$XDG_CONFIG_HOME/heavy/config
mkdir -p "${cfg%/*}"
check 'XDG state default without warning' expect_rc 0 "$heavy" true
check 'missing default config is silent' bash -c '! grep -q warning "$1"' _ "$TEST_TMP/err"
check 'default state paths' test -f "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
check 'HOME fallback defaults' expect_rc 0 env -u XDG_STATE_HOME -u XDG_CONFIG_HOME "$heavy" true
check 'HOME state path' test -f "$HOME/.local/state/heavy/heavy-runs.jsonl"
printf 'state_dir = %s\nmem_max = 30M\nreserve_mb = 0\nmin_avail_mb = 0\nwait_max_s = 5\nlog_commands = true\n' "$TEST_TMP/file-state" > "$cfg"
check 'config file values' expect_rc 0 "$heavy" true
check 'file-derived paths and cap' jq -e '.effective_cap_mb == 30 and .cmd == "true"' "$TEST_TMP/file-state/heavy-runs.jsonl"
check 'environment beats config' expect_rc 0 env HEAVY_MEM_MAX=40M HEAVY_LOG_COMMANDS=0 "$heavy" true
check 'winning environment cap' jq -se 'last.effective_cap_mb == 40 and (last|has("cmd")|not)' "$TEST_TMP/file-state/heavy-runs.jsonl"
printf 'mem_max=invalid\nmin_avail_mb=08\nreserve_mb=oops\nwait_max_s=-1\nlog_commands=bad\nstate_dir=relative\nlock=relative\nrunlog=relative\n' > "$cfg"
check 'all bad file values overridden' expect_rc 0 env HEAVY_MEM_MAX=20M HEAVY_MIN_AVAIL_MB=0 HEAVY_RESERVE_MB=0 HEAVY_WAIT_MAX_S=0 HEAVY_LOG_COMMANDS=0 HEAVY_STATE_DIR="$TEST_TMP/winners" HEAVY_LOCK="$TEST_TMP/winners/lock" HEAVY_RUNLOG="$TEST_TMP/winners/log" "$heavy" true
printf 'mem_max = 50M\n' > "$TEST_TMP/alternate"
check 'alternate HEAVY_CONFIG' expect_rc 0 env HEAVY_CONFIG="$TEST_TMP/alternate" "$heavy" true
check 'alternate config cap' jq -se 'last.effective_cap_mb == 50' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
check 'missing explicit config ignored' expect_rc 0 env HEAVY_CONFIG="$TEST_TMP/missing" "$heavy" true
check 'explicit missing config warns once' bash -c 'test "$(grep -c warning "$1")" = 1 && grep -q HEAVY_CONFIG "$1"' _ "$TEST_TMP/err"
check 'unreadable explicit config ignored' expect_rc 0 env HEAVY_CONFIG="$TEST_TMP" "$heavy" true
check 'unreadable explicit config warns once' bash -c 'test "$(grep -c warning "$1")" = 1' _ "$TEST_TMP/err"
check 'null config is silent' expect_rc 0 env HEAVY_CONFIG=/dev/null "$heavy" true
check 'null config no warning' bash -c '! grep -q warning "$1"' _ "$TEST_TMP/err"
# Bash string parsing: spaces, CRLF, quoted comments, first equals and no final newline.
printf ' # comment\r\n\r\nmem_max=10M\r\nlock = "~/locks/with # text=ok" # comment\r\nrunlog = %s/unquoted # trailing\r\nunknown=1\r\nbroken line\r\nreserve_mb=0\r\nmem_max = "60M"' "$TEST_TMP" > "$cfg"
check 'comments quotes CRLF and final line' expect_rc 0 "$heavy" true
check 'last key wins and unquoted comment' jq -e '.effective_cap_mb == 60' "$TEST_TMP/unquoted"
check 'quoted hash equals and tilde expansion' test -f "$HOME/locks/with # text=ok"
check 'unknown key file and line' grep -Fq "$cfg:6: unknown key" "$TEST_TMP/err"
check 'missing equals file and line' grep -Fq "$cfg:7: expected key = value" "$TEST_TMP/err"
printf 'mem_max=70M\nmem_max="80M" garbage\nmem_max="90M\n' > "$cfg"
check 'bad quotes ignored' expect_rc 0 "$heavy" true
check 'quote diagnostics name lines' bash -c 'grep -Fq "$1:2: unexpected text" "$2" && grep -Fq "$1:3: missing closing quote" "$2"' _ "$cfg" "$TEST_TMP/err"
check 'ignored malformed quote keeps previous value' jq -se 'last.effective_cap_mb == 70' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
marker=$TEST_TMP/executed
printf 'lock = "$(touch %s)"\nrunlog = "`touch %s`"\n' "$marker" "$marker" > "$cfg"
check 'command-like values never execute' expect_rc 64 "$heavy" true
check 'no expansion marker' test ! -e "$marker"
# Both forms also survive successful runs as literal portions of absolute paths.
printf 'lock = "%s/$(touch marker)"\nrunlog = "%s/`touch marker`"\n' "$TEST_TMP" "$TEST_TMP" > "$cfg"
check 'absolute command-like paths stay literal' expect_rc 0 "$heavy" true
check 'substitution literal path' test -f "$TEST_TMP/\$(touch marker)"
check 'backtick literal path' test -f "$TEST_TMP/\`touch marker\`"
check 'no marker in cwd' test ! -e "$TEST_TMP/marker"
printf 'lock = "$HOME/lock"\n' > "$cfg"
check 'dollar HOME does not expand' expect_rc 64 "$heavy" true
check 'path error explains expansion' grep -Fq 'only ~/ expands' "$TEST_TMP/err"
printf '' > "$cfg"
# Every winning-value rule names its source, from both environment and config.
validation() {
  local key=$1 value=$2 env_name=$3
  expect_rc 64 env "$env_name=$value" "$heavy" true || return 1
  grep -Fq "$env_name" "$TEST_TMP/err" || return 1
  printf '%s = %s\n' "$key" "$value" > "$cfg"
  # The fixture normally overrides min_avail_mb; clear it for config validation.
  expect_rc 64 env -u "$env_name" "$heavy" true || return 1
  grep -Fq "$cfg:1" "$TEST_TMP/err" || return 1
  grep -Fq "$key" "$TEST_TMP/err" || return 1
  printf '' > "$cfg"
}
for value in 0 08 1m 1.5G -1 invalid 999999999999999999999999999P 1024; do
  check "mem_max validation $value and sources" validation mem_max "$value" HEAVY_MEM_MAX
done
for key in min_avail_mb reserve_mb wait_max_s max_runs; do
  env_name=HEAVY_${key^^}
  for value in 08 -1 abc 10000000000; do
    check "$key validation $value and sources" validation "$key" "$value" "$env_name"
  done
done
check 'log_commands validation and sources' validation log_commands yes HEAVY_LOG_COMMANDS
for key in state_dir lock runlog; do
  check "$key absolute validation and sources" validation "$key" relative "HEAVY_${key^^}"
done
check 'bare cap says bytes' expect_rc 64 env HEAVY_MEM_MAX=1024 "$heavy" true
check 'bare cap diagnostic' grep -Fq 'a bare number is bytes' "$TEST_TMP/err"
for value in 1048576 1024K 1M 1G 1T 1P; do
  check "valid cap unit $value" expect_rc 0 env HEAVY_MEM_MAX="$value" "$heavy" true
done
for value in true false 1 0; do
  check "valid command logging boolean $value" expect_rc 0 env HEAVY_LOG_COMMANDS="$value" "$heavy" true
done
for value in 0 9999999999; do
  check "ten-digit nonnegative wait accepted $value" expect_rc 0 env HEAVY_WAIT_MAX_S="$value" "$heavy" true
done
printf 'MemTotal: 8388608 kB\nMemAvailable: 8388608 kB\n' > "$TEST_TMP/eight"
printf 'MemTotal: 67108864 kB\nMemAvailable: 67108864 kB\n' > "$TEST_TMP/sixty-four"
check '8 GB derived defaults' expect_rc 0 env -u HEAVY_MIN_AVAIL_MB HEAVY_MEMINFO="$TEST_TMP/eight" "$heavy" --help
check '8 GB default values' bash -c 'grep -Eq "HEAVY_MEM_MAX +mem_max +4096M$" "$1" && grep -Eq "HEAVY_MIN_AVAIL_MB +min_avail_mb +2048$" "$1" && grep -Eq "HEAVY_RESERVE_MB +reserve_mb +512$" "$1"' _ "$TEST_TMP/out"
check '8 GB run with derived defaults' expect_rc 0 env -u HEAVY_MIN_AVAIL_MB HEAVY_MEMINFO="$TEST_TMP/eight" "$heavy" true
check '8 GB effective default cap' jq -se 'last.effective_cap_mb == 4096' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
check '64 GB derived defaults' expect_rc 0 env -u HEAVY_MIN_AVAIL_MB HEAVY_MEMINFO="$TEST_TMP/sixty-four" "$heavy" --help
check '64 GB default values' bash -c 'grep -Eq "HEAVY_MEM_MAX +mem_max +10G$" "$1" && grep -Eq "HEAVY_MIN_AVAIL_MB +min_avail_mb +6144$" "$1" && grep -Eq "HEAVY_RESERVE_MB +reserve_mb +1536$" "$1"' _ "$TEST_TMP/out"
check 'unsatisfiable memory fails immediately' expect_rc 64 env HEAVY_MEMINFO="$TEST_TMP/eight" HEAVY_MIN_AVAIL_MB=8193 HEAVY_WAIT_MAX_S=1800 "$heavy" true
check 'unsatisfiable memory names source' grep -Fq HEAVY_MIN_AVAIL_MB "$TEST_TMP/err"
printf 'min_avail_mb=8193\n' > "$cfg"
check 'unsatisfiable config source' expect_rc 64 env -u HEAVY_MIN_AVAIL_MB HEAVY_MEMINFO="$TEST_TMP/eight" "$heavy" true
check 'unsatisfiable config line' grep -Fq "$cfg:1" "$TEST_TMP/err"
printf '' > "$cfg"
check 'no RAM after reserve' expect_rc 75 env HEAVY_RESERVE_MB=9999999999 "$heavy" true
check 'cap limited by available minus reserve' expect_rc 0 env HEAVY_MEMINFO="$TEST_TMP/eight" HEAVY_RESERVE_MB=8000 "$heavy" true
check 'limited cap recorded' jq -se 'last.effective_cap_mb == 192' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
check 'numeric command logging enabled' expect_rc 0 env HEAVY_LOG_COMMANDS=1 "$heavy" bash -c "$secret"
check 'numeric logging exact command' jq -se --arg cmd "bash -c $secret" 'last.cmd == $cmd' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
check 'double dash command' expect_rc 0 "$heavy" -- "$TEST_SANDBOX/bin/true"
check 'double dash prog basename' jq -se 'last.prog == "true"' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
check 'double dash requires command' expect_rc 64 "$heavy" --
check 'version exact' bash -c 'test "$("$1" --version)" = "heavy 0.3.2"' _ "$heavy"
check 'help exits zero' expect_rc 0 "$heavy" --help
for setting in CONFIG STATE_DIR LOCK RUNLOG MEM_MAX MIN_AVAIL_MB RESERVE_MB WAIT_MAX_S LOG_COMMANDS SKIP_SYSTEMD MAX_RUNS CGROUP_ROOT; do
  check "help lists HEAVY_$setting" grep -Fq "HEAVY_$setting" "$TEST_TMP/out"
done
check 'short help' expect_rc 0 "$heavy" -h
check 'NODE_OPTIONS default when unset' expect_rc 0 env -u NODE_OPTIONS "$heavy" bash -c 'test "$NODE_OPTIONS" = --max-old-space-size=8192'
check 'NODE_OPTIONS custom preserved' expect_rc 0 env NODE_OPTIONS=custom "$heavy" bash -c 'test "$NODE_OPTIONS" = custom'
check 'NODE_OPTIONS empty preserved' expect_rc 0 env NODE_OPTIONS= "$heavy" bash -c 'test -z "$NODE_OPTIONS"'
check 'command fd 9 closed' expect_rc 0 "$heavy" bash -c 'test ! -e /proc/$$/fd/9'
# The scope stub and sampler verify descriptor closure and capped exit diagnostics.
cat > "$TEST_TMP/bin/sleep" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = 1 ]; then
  [ ! -e /proc/$$/fd/9 ] || { touch "$SAMPLER_FD_LEAK"; exit 90; }
  touch "$SAMPLER_SEEN"
fi
exec "$REAL_SLEEP" "$@"
STUB
chmod +x "$TEST_TMP/bin/sleep"
export REAL_SLEEP=$TEST_SANDBOX/bin/sleep SAMPLER_SEEN=$TEST_TMP/sampler-seen SAMPLER_FD_LEAK=$TEST_TMP/sampler-leak
cat > "$TEST_TMP/bin/systemd-run" <<'STUB'
#!/usr/bin/env bash
[ ! -e /proc/$$/fd/9 ] || exit 90
printf '%s\n' "$*" >> "$SYSTEMD_CALLS"
while [ "$1" != -- ]; do
  case "$1" in --unit=*) unit=${1#--unit=}; [[ "$unit" == *-probe ]] || printf '%s\n' "$unit" > "$SYSTEMD_UNIT_FILE" ;; esac
  shift
done
shift
if [[ "$unit" == *-probe ]]; then exec "$@"; fi
cg=$TEST_APP_CG/$unit.scope
mkdir -p "$cg"
printf 'populated 1\nfrozen 0\n' > "$cg/cgroup.events"
printf '%s\n' "$$" > "$cg/cgroup.procs"
if [ "${TEST_PEAK_EMPTY:-0}" != 1 ]; then printf '5242880\n' > "$cg/memory.peak"; fi
"$@"
rc=$?
printf 'populated 0\nfrozen 0\n' > "$cg/cgroup.events"
(sleep .1; rm -rf "$cg") > /dev/null 2>&1 &
exit "$rc"
STUB
check 'capped status 137' expect_rc 137 env HEAVY_SKIP_SYSTEMD=0 "$heavy" bash -c 'sleep 1.2; exit 137'
check 'cap kill diagnostic' grep -Eq 'exit 137.*[0-9]+ MB cap \(peak 5 MB\)' "$TEST_TMP/err"
check 'kill causes include per-run cap and slice' grep -Eq 'cap.*slice.*another kill' "$TEST_TMP/err"
check 'sampled peak logged' jq -se 'last.peak_mb == 5 and last.rc == 137' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
check 'sampler ran with fd 9 closed' bash -c 'test -f "$1" && test ! -e "$2"' _ "$SAMPLER_SEEN" "$SAMPLER_FD_LEAK"
check 'scope swap and memory flags' grep -Eq -- '-p MemoryMax=[0-9]+M -p MemorySwapMax=0 --' "$SYSTEMD_CALLS"
check 'peak temp files removed' bash -c 'shopt -s nullglob; files=("$1"/heavy-peak.*); test "${#files[@]}" = 0' _ "$XDG_STATE_HOME/heavy"
check 'TERM status and cleanup' expect_rc 143 "$heavy" bash -c 'kill -TERM "$PPID"'
check 'TERM holder cleaned' test ! -e "$XDG_STATE_HOME/heavy/heavy.lock.holder"
check 'INT status and cleanup' expect_rc 130 "$heavy" bash -c 'kill -INT "$PPID"'
check 'INT holder cleaned' test ! -e "$XDG_STATE_HOME/heavy/heavy.lock.holder"
# A directory is unwritable as a log even when tests run with elevated privileges.
mkdir -p "$TEST_TMP/log-directory"
check 'unwritable log preserves status' expect_rc 23 env HEAVY_RUNLOG="$TEST_TMP/log-directory" "$heavy" bash -c 'exit 23'
check 'unwritable log warns' grep -Fq 'warning: could not write run log' "$TEST_TMP/err"
mkdir -p "$TEST_TMP/no-jq"
for file in "$TEST_SANDBOX/bin"/*; do
  [ "${file##*/}" = jq ] || ln -s "$file" "$TEST_TMP/no-jq/${file##*/}"
done
check 'missing jq preserves status' expect_rc 23 env PATH="$TEST_TMP/no-jq" "$heavy" bash -c 'exit 23'
check 'missing jq warns' grep -Fq 'warning: could not write run log' "$TEST_TMP/err"
check 'wrapper sources nothing' bash -c '! grep -nE "^[[:space:]]*(source|\\.)[[:space:]]" "$1" && ! grep -nwE "eval" "$1"' _ "$heavy"
check 'installer symlink' expect_rc 0 env PREFIX="$TEST_TMP/install" "$TEST_ROOT/install.sh"
check 'installer target' bash -c 'test -L "$1" && test "$(realpath "$1")" = "$2"' _ "$TEST_TMP/install/heavy" "$heavy"
check 'installed command works' expect_rc 0 "$TEST_TMP/install/heavy" true

check 'help ignores invalid runtime setting' expect_rc 0 env HEAVY_MEM_MAX=invalid "$heavy" --help
printf 'mem_max=35M\n' > "$cfg"
check 'empty env uses config' expect_rc 0 env HEAVY_MEM_MAX= "$heavy" true
check 'empty env winning value' jq -se 'last.effective_cap_mb == 35' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
printf '' > "$cfg"
# Fast simulated polling retains the production two-second cadence and minute messages.
export POLL_CALLS=$TEST_TMP/poll-calls
cat > "$TEST_TMP/bin/sleep" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$POLL_CALLS"
STUB
check 'memory wait polling timeout' expect_rc 75 env HEAVY_MEMINFO="$TEST_TMP/low-meminfo" HEAVY_MIN_AVAIL_MB=8192 HEAVY_RESERVE_MB=0 HEAVY_WAIT_MAX_S=61 "$heavy" touch "$TEST_TMP/poll-command"
check 'polling timeout diagnostic' grep -Fq 'memory still below' "$TEST_TMP/err"
check 'polling timeout never executes command' test ! -e "$TEST_TMP/poll-command"
check 'ten-second poll and remaining delay' bash -c 'mapfile -t delays < "$1"; test "${delays[*]}" = "2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 2 1"' _ "$POLL_CALLS"
check 'memory message every sixty seconds' bash -c 'test "$(grep -c "MB available, waiting for" "$1")" = 2' _ "$TEST_TMP/err"
rm -f "$TEST_TMP/bin/sleep"
# Command logging applies to the holder as well as the completed log.
holder_command='touch "$1"; timeout 20 bash -c '\''until test -f "$1"; do sleep .02; done'\'' _ "$2"'
"$heavy" -- bash -c "$holder_command" _ "$TEST_TMP/logging-started" "$TEST_TMP/holder.release" > "$TEST_TMP/holder-out" 2> "$TEST_TMP/holder-err" &
holder_pid=$!
timeout 20 bash -c 'until test -f "$1"; do sleep .02; done' _ "$TEST_TMP/logging-started"
check 'holder cleaned only after owner exit' test -f "$XDG_STATE_HOME/heavy/heavy.lock.holder"
touch "$TEST_TMP/holder.release"
wait "$holder_pid"
rm -f "$TEST_TMP/holder.release"
HEAVY_LOG_COMMANDS=1 "$heavy" bash -c "$holder_command" _ "$TEST_TMP/full-holder-started" "$TEST_TMP/holder.release" > "$TEST_TMP/holder-out" 2> "$TEST_TMP/holder-err" &
holder_pid=$!
timeout 20 bash -c 'until test -f "$1"; do sleep .02; done' _ "$TEST_TMP/full-holder-started"
check 'holder full command when logging enabled' grep -Fq "bash -c $holder_command" "$XDG_STATE_HOME/heavy/heavy.lock.holder"
touch "$TEST_TMP/holder.release"
wait "$holder_pid"
check 'owner holder removed' test ! -e "$XDG_STATE_HOME/heavy/heavy.lock.holder"
# Exercise the README's install and usage commands with local command fixtures.
cat > "$TEST_TMP/bin/npm" <<'STUB'
#!/usr/bin/env bash
[ "$*" = test ]
STUB
cat > "$TEST_TMP/bin/cargo" <<'STUB'
#!/usr/bin/env bash
[ "$*" = build ]
STUB
chmod +x "$TEST_TMP/bin/npm" "$TEST_TMP/bin/cargo"
# Clone a local fixture instead of reaching the network. It contains this working copy.
repo_init "$TEST_TMP/readme-source"
cp "$TEST_ROOT/heavy" "$TEST_ROOT/install.sh" "$TEST_TMP/readme-source/"
mkdir "$TEST_TMP/readme-source/examples"
cp "$TEST_ROOT/examples/agent-hook.sh" "$TEST_TMP/readme-source/examples/"
git -C "$TEST_TMP/readme-source" add .
git -C "$TEST_TMP/readme-source" commit -qm 'add command fixtures'
mkdir "$TEST_TMP/readme-install"
readme_commands() {
  bash -euo pipefail -c '
    cd "$1/readme-install"
    # Supply the local fixture via a variable, keeping the README clone spelling.
    git() {
      if [ "$*" = "clone https://github.com/FerMPY/heavy.git" ]; then
        command git clone "$README_SOURCE" heavy
      else command git "$@"; fi
    }
    git clone https://github.com/FerMPY/heavy.git && cd heavy && ./install.sh
    test -L "$HOME/.local/bin/heavy"
    test "$(realpath "$HOME/.local/bin/heavy")" = "$PWD/heavy"
    export PATH="$HOME/.local/bin:$PATH"
    test "$(heavy --version)" = "heavy 0.3.2"
    mkdir -p "$HOME/.local/bin"
    ln -sf "$PWD/heavy" "$HOME/.local/bin/heavy"
    heavy npm test
    heavy -- cargo build
    heavy --help
    heavy --version
    printf "%s\n" "{\"tool_input\":{\"command\":\"heavy npm test\"}}" | ./examples/agent-hook.sh
  ' _ "$TEST_TMP"
}
export README_SOURCE=$TEST_TMP/readme-source
check 'README install and command examples' expect_rc 0 readme_commands
check 'unopenable lock uses usage status' expect_rc 64 env HEAVY_LOCK="$TEST_TMP/log-directory" "$heavy" true
check 'unopenable lock source' grep -Fq HEAVY_LOCK "$TEST_TMP/err"
mkdir -p "$TEST_TMP/holder-lock.holder"
check 'unwritable holder continues command' expect_rc 0 env HEAVY_LOCK="$TEST_TMP/holder-lock" "$heavy" true
check 'unwritable holder warns once' bash -c 'test "$(grep -c "warning: cannot write holder" "$1")" = 1' _ "$TEST_TMP/err"
cat > "$TEST_TMP/bin/--help" <<'STUB'
#!/usr/bin/env bash
exit 17
STUB
chmod +x "$TEST_TMP/bin/--help"
check 'double dash ends wrapper options' expect_rc 17 "$heavy" -- --help
check 'double dash option-like program basename' jq -se 'last.prog == "--help"' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
cat > "$cfg" <<'CONFIG'
# key = value; the last occurrence wins
mem_max = 4G
min_avail_mb = 2048
reserve_mb = 512
wait_max_s = 1800
max_runs = 2
log_commands = false
state_dir = "~/.local/state/heavy"
CONFIG
check 'README config example' expect_rc 0 env -u HEAVY_MIN_AVAIL_MB "$heavy" true
check 'README config values and home expansion' jq -se 'last.effective_cap_mb == 4096 and (last|has("cmd")|not)' "$HOME/.local/state/heavy/heavy-runs.jsonl"

# Review regressions: each code case also fails against the original release candidate.
printf '' > "$cfg"
export HEAVY_MIN_AVAIL_MB=0
stale=$TEST_TMP/stale.lock.holder
printf 'stale holder\n' > "$stale"
chmod 0444 "$stale"
if [ -w "$stale" ]; then
  printf 'skip: readonly stale holder (running with elevated privileges)\n'
  rm -f "$stale"
else
  check 'readonly stale holder runs on first attempt' expect_rc 0 env HEAVY_LOCK="$TEST_TMP/stale.lock" "$heavy" bash -c 'cat "$1" > "$2"; printf "pid %s " "$PPID" > "$3"' _ "$stale" "$TEST_TMP/stale-seen" "$TEST_TMP/stale-pid"
  check 'readonly stale holder replaced with current pid during command' grep -Fq "$(cat "$TEST_TMP/stale-pid")" "$TEST_TMP/stale-seen"
  check 'readonly stale holder write has no warning' bash -c '! grep -Fq "cannot write holder" "$1"' _ "$TEST_TMP/err"
  check 'readonly stale holder removed' test ! -e "$stale"
fi
# A null-device symlink pins removal even when elevated privileges allow file writes.
ln -s /dev/null "$stale"
check 'stale null-device holder runs on first attempt' expect_rc 0 env HEAVY_LOCK="$TEST_TMP/stale.lock" "$heavy" bash -c 'cat "$1" > "$2"; printf "pid %s " "$PPID" > "$3"' _ "$stale" "$TEST_TMP/stale-seen" "$TEST_TMP/stale-pid"
check 'stale null-device holder replaced with current pid during command' grep -Fq "$(cat "$TEST_TMP/stale-pid")" "$TEST_TMP/stale-seen"
check 'stale null-device holder write has no warning' bash -c '! grep -Fq "cannot write holder" "$1"' _ "$TEST_TMP/err"
check 'stale null-device holder removed' test ! -L "$stale"
check 'numeric regexes contain no locale-sensitive ranges' bash -c '! grep -nE "\\[[0-9]-[0-9]\\]" "$1"' _ "$heavy"
# Python finds installed locales without adding a locale utility to the test requirements.
digit_locale=
while IFS= read -r candidate; do
  if env LC_ALL="$candidate" bash -c '[[ ２ =~ ^[0-9]$ ]]' 2>/dev/null; then
    digit_locale=$candidate
    break
  fi
done < <(python3 -c '
import locale
aliases = list(locale.locale_alias.values())
utf8_names = [name.split(".")[0].split("@")[0] + ".UTF-8" for name in aliases]
for name in dict.fromkeys(["en_US.UTF-8", "en_US.utf8", *utf8_names, *aliases]):
    try:
        locale.setlocale(locale.LC_ALL, name)
    except locale.Error:
        continue
    print(name)
')
if [ -n "$digit_locale" ]; then
  for setting in RESERVE_MB MIN_AVAIL_MB WAIT_MAX_S; do
    check "UTF-8 non-ASCII digits rejected in $setting" expect_rc 64 env LC_ALL="$digit_locale" "HEAVY_$setting=１２" "$heavy" true
    check "UTF-8 digit error names $setting" grep -Fq "HEAVY_$setting" "$TEST_TMP/err"
  done
  check 'command locale preserved' expect_rc 0 env LC_ALL="$digit_locale" "$heavy" bash -c 'test "$LC_ALL" = "$1"' _ "$digit_locale"
else
  printf 'skip: UTF-8 non-ASCII digit checks (no installed locale with non-ASCII digit ranges)\n'
fi
printf 'lock = %s/tab.lock\t# comment\nrunlog = "%s/tab.log"\t# comment\n' "$TEST_TMP" "$TEST_TMP" > "$cfg"
check 'tabs before config comments' expect_rc 0 "$heavy" true
check 'tab comment lock path exact' test -f "$TEST_TMP/tab.lock"
check 'quoted tab comment log path exact' jq -e '.rc == 0' "$TEST_TMP/tab.log"
printf '' > "$cfg"
check 'HOME unset with explicit paths' expect_rc 0 env -u HOME -u XDG_CONFIG_HOME -u XDG_STATE_HOME HEAVY_CONFIG=/dev/null HEAVY_STATE_DIR="$TEST_TMP/no-home" HEAVY_LOCK="$TEST_TMP/no-home/lock" HEAVY_RUNLOG="$TEST_TMP/no-home/log" "$heavy" true
check 'HOME unset with absolute XDG paths' expect_rc 0 env -u HOME "$heavy" true
check 'HOME unset config default names setting' expect_rc 64 env -u HOME -u XDG_CONFIG_HOME HEAVY_STATE_DIR="$TEST_TMP/no-home" "$heavy" true
check 'HOME unset config error' grep -Fq HEAVY_CONFIG "$TEST_TMP/err"
check 'HOME unset state default names setting' expect_rc 64 env -u HOME -u XDG_STATE_HOME HEAVY_CONFIG=/dev/null "$heavy" true
check 'HOME unset state error' grep -Fq HEAVY_STATE_DIR "$TEST_TMP/err"
check 'empty HOME state default rejected' expect_rc 64 env -u XDG_STATE_HOME HOME= HEAVY_CONFIG=/dev/null "$heavy" true
check 'tilde needs HOME only when used' expect_rc 64 env -u HOME HEAVY_STATE_DIR='~/state' "$heavy" true
check 'tilde HOME error names setting' grep -Fq HEAVY_STATE_DIR "$TEST_TMP/err"
printf 'state_dir=%s/config-no-home\n' "$TEST_TMP" > "$cfg"
check 'HOME unset with config state path' expect_rc 0 env -u HOME -u XDG_STATE_HOME "$heavy" true
printf '' > "$cfg"
mkdir -p "$TEST_TMP/relative-config/heavy"
printf 'mem_max=invalid\n' > "$TEST_TMP/relative-config/heavy/config"
check 'relative XDG config ignored' expect_rc 0 env XDG_CONFIG_HOME=relative-config "$heavy" true
check 'relative XDG state ignored' expect_rc 0 env XDG_STATE_HOME=relative-state "$heavy" true
check 'relative XDG state uses HOME' jq -se 'last.rc == 0' "$HOME/.local/state/heavy/heavy-runs.jsonl"
check 'relative XDG state creates nothing in cwd' test ! -e "$TEST_TMP/relative-state"
mkfifo "$TEST_TMP/config.fifo"
check 'FIFO config ignored without hanging' expect_rc 0 timeout 3 env HEAVY_CONFIG="$TEST_TMP/config.fifo" "$heavy" true
check 'FIFO config warns once' bash -c 'test "$(grep -c "warning:" "$1")" = 1 && grep -Fq "(HEAVY_CONFIG) is not a readable regular file" "$1"' _ "$TEST_TMP/err"
check 'stdin config preserves command input' expect_rc 0 bash -c 'printf "command input\n" | HEAVY_CONFIG=/dev/stdin "$1" cat' _ "$heavy"
check 'stdin reaches command unchanged' bash -c 'test "$(cat "$1")" = "command input"' _ "$TEST_TMP/out"
check 'stdin config warns once' bash -c 'test "$(grep -c "warning:" "$1")" = 1 && grep -Fq "(HEAVY_CONFIG) is not a readable regular file" "$1"' _ "$TEST_TMP/err"
chmod 000 "$cfg"
if [ -r "$cfg" ]; then
  printf 'skip: unreadable default config (running with elevated privileges)\n'
else
  check 'unreadable default config ignored' expect_rc 0 "$heavy" true
  check 'unreadable default config warns once' bash -c 'test "$(grep -c "warning:" "$2")" = 1 && grep -Fq "config $1 (default config) is not a readable regular file" "$2"' _ "$cfg" "$TEST_TMP/err"
fi
chmod 600 "$cfg"
rm "$cfg"
mkfifo "$cfg"
check 'default FIFO ignored without hanging' expect_rc 0 timeout 3 "$heavy" true
check 'default FIFO warns once' bash -c 'test "$(grep -c "warning:" "$2")" = 1 && grep -Fq "config $1 (default config) is not a readable regular file" "$2"' _ "$cfg" "$TEST_TMP/err"
rm "$cfg"
mkdir "$cfg"
check 'default directory config ignored' expect_rc 0 "$heavy" true
check 'default directory config warns once' bash -c 'test "$(grep -c "warning:" "$2")" = 1 && grep -Fq "config $1 (default config) is not a readable regular file" "$2"' _ "$cfg" "$TEST_TMP/err"
rm -r "$cfg"
ln -s /dev/null "$cfg"
check 'default null symlink config ignored' expect_rc 0 "$heavy" true
check 'default null symlink config is silent' bash -c '! grep -q warning "$1"' _ "$TEST_TMP/err"
check 'explicit null symlink config ignored' expect_rc 0 env HEAVY_CONFIG="$cfg" "$heavy" true
check 'explicit null symlink config is silent' bash -c '! grep -q warning "$1"' _ "$TEST_TMP/err"
rm "$cfg"
printf 'mem_max=invalid\n' > "$cfg"
chmod 000 "${cfg%/*}"
if [ -x "${cfg%/*}" ]; then
  printf 'skip: unsearchable default config directory (running with elevated privileges)\n'
else
  check 'unsearchable default config directory ignored' expect_rc 0 "$heavy" true
  check 'unsearchable default config directory warns once' bash -c 'test "$(grep -c "warning:" "$2")" = 1 && grep -Fq "config $1 (default config) is not a readable regular file" "$2"' _ "$cfg" "$TEST_TMP/err"
fi
chmod 700 "${cfg%/*}"
printf '\357\273\277mem_max=45M\n' > "$cfg"
check 'UTF-8 BOM config parsed' expect_rc 0 "$heavy" true
check 'BOM first key takes effect without warning' bash -c '! grep -q "unknown key" "$1" && jq -se "last.effective_cap_mb == 45" "$2"' _ "$TEST_TMP/err" "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
printf '' > "$cfg"
check 'huge converted cap rejected' expect_rc 64 env HEAVY_MEM_MAX=8200P "$heavy" true
check 'huge converted cap says too large' grep -Fq 'too large' "$TEST_TMP/err"
mkdir "$TEST_TMP/no-numfmt"
for file in "$TEST_SANDBOX/bin"/*; do
  [ "${file##*/}" = numfmt ] || ln -s "$file" "$TEST_TMP/no-numfmt/${file##*/}"
done
check 'missing numfmt usage status' expect_rc 64 env PATH="$TEST_TMP/no-numfmt" "$heavy" true
check 'missing numfmt requirement diagnostic' grep -Fq 'numfmt (coreutils) is required' "$TEST_TMP/err"
check 'threshold equal to total rejected immediately' expect_rc 64 timeout 3 env HEAVY_MEMINFO="$TEST_TMP/eight" HEAVY_MIN_AVAIL_MB=8192 HEAVY_WAIT_MAX_S=1800 "$heavy" true
check 'equal threshold error names source' grep -Fq HEAVY_MIN_AVAIL_MB "$TEST_TMP/err"
check 'help with state environment override' expect_rc 0 env HEAVY_STATE_DIR="$TEST_TMP/help-state" "$heavy" --help
check 'help lock and log use state placeholders' bash -c 'grep -Eq "HEAVY_LOCK +lock +<state dir>/heavy.lock$" "$1" && grep -Eq "HEAVY_RUNLOG +runlog +<state dir>/heavy-runs.jsonl$" "$1"' _ "$TEST_TMP/out"
check 'help config column aligned' python3 -c 'import sys; rows=[line.split() for line in open(sys.argv[1]) if line.startswith("HEAVY_")]; lines=[line for line in open(sys.argv[1]) if line.startswith("HEAVY_")]; assert len({line.index(row[1]) for row,line in zip(rows,lines)}) == 1' "$TEST_TMP/out"
printf 'state_dir=%s/help-state\n' "$TEST_TMP" > "$cfg"
check 'help with config state override' expect_rc 0 "$heavy" --help
check 'help config state lock placeholder' grep -Fq '<state dir>/heavy.lock' "$TEST_TMP/out"
printf '' > "$cfg"
check 'missing peak capped status 137' expect_rc 137 env TEST_PEAK_EMPTY=1 HEAVY_SKIP_SYSTEMD=0 "$heavy" bash -c 'sleep 1.2; exit 137'
check 'missing peak diagnostic is unknown' grep -Fq '(peak unknown)' "$TEST_TMP/err"
check 'missing peak logged as null' jq -se 'last.peak_mb == null and last.cap != "none" and last.rc == 137' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
check 'peak read from admitted scope under fake root' jq -se 'map(select(.peak_mb == 5 and .cap != "none")) | length > 0' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
check 'missing admitted scope peak stays null' jq -se 'last.peak_mb == null' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
printf '' > "$SYSTEMD_CALLS"
check 'limited effective cap passed to systemd' expect_rc 0 env HEAVY_SKIP_SYSTEMD=0 HEAVY_MEMINFO="$TEST_TMP/eight" HEAVY_RESERVE_MB=8000 "$heavy" true
check 'limited systemd MemoryMax is 192M' grep -Fq -- '-p MemoryMax=192M -p MemorySwapMax=0 -- true' "$SYSTEMD_CALLS"
check 'limited cap stderr reports available and reserve' grep -Fq 'effective cap 192 MB (8192 MB available, 8000 MB reserved)' "$TEST_TMP/err"
printf 'MemTotal: 8388608 kB\nMemAvailable: 3072000 kB\n' > "$TEST_TMP/eight-available"
check 'derived start threshold allows 3000 MB immediately' expect_rc 0 env -u HEAVY_MIN_AVAIL_MB HEAVY_MEMINFO="$TEST_TMP/eight-available" HEAVY_WAIT_MAX_S=0 "$heavy" true
check 'derived reserve gives cap 2488 MB' jq -se 'last.effective_cap_mb == 2488 and last.avail_mb_at_start == 3000' "$XDG_STATE_HOME/heavy/heavy-runs.jsonl"
printf 'MemTotal: 8388608 kB\nMemAvailable: 2048000 kB\n' > "$TEST_TMP/eight-low"
check 'derived start threshold rejects 2000 MB immediately' expect_rc 75 env -u HEAVY_MIN_AVAIL_MB HEAVY_MEMINFO="$TEST_TMP/eight-low" HEAVY_WAIT_MAX_S=0 "$heavy" touch "$TEST_TMP/derived-timeout-command"
check 'derived start threshold timeout is 2048 MB' grep -Fq 'memory still below 2048 MB' "$TEST_TMP/err"
check 'derived start threshold timeout never executes command' test ! -e "$TEST_TMP/derived-timeout-command"
for home_mode in unset empty; do
  if [ "$home_mode" = unset ]; then home_args=(-u HOME); else home_args=(HOME=); fi
  check "help with HOME $home_mode exits zero" expect_rc 0 env -u XDG_CONFIG_HOME -u XDG_STATE_HOME "${home_args[@]}" "$heavy" --help
  check "help with HOME $home_mode explains config default" grep -Eq 'HEAVY_CONFIG +— +\(needs HOME or an absolute XDG_CONFIG_HOME\)$' "$TEST_TMP/out"
  check "help with HOME $home_mode explains state default" grep -Eq 'HEAVY_STATE_DIR +state_dir +\(needs HOME or an absolute XDG_STATE_HOME\)$' "$TEST_TMP/out"
done
check 'suite environment excludes startup and Python overrides' bash -c 'for key in BASH_ENV ENV CDPATH SHELLOPTS BASHOPTS PYTHONPATH PYTHONHOME; do ! env | grep -q "^$key=" || exit 1; done; test "$PYTHONNOUSERSITE" = 1'

# Keep solo admission stderr byte-for-byte compatible with the prior release.
if git -C "$TEST_ROOT" show 8b77ad7:heavy > "$TEST_TMP/old-heavy"; then
  chmod +x "$TEST_TMP/old-heavy"
  compare_solo_stderr() {
    local scenario=$1 want=0
    local -a settings=(HEAVY_CONFIG=/dev/null HEAVY_SKIP_SYSTEMD=1 HEAVY_MEM_MAX=100M HEAVY_RESERVE_MB=20 HEAVY_MIN_AVAIL_MB=0 HEAVY_WAIT_MAX_S=0 HEAVY_LOCK="$TEST_TMP/message.lock")
    case "$scenario" in
      memory) settings+=(HEAVY_MIN_AVAIL_MB=40000); want=75 ;;
      lock)
        exec 5>"$TEST_TMP/message.lock"; flock -x 5
        printf 'fixture holder\n' > "$TEST_TMP/message.lock.holder"; want=75
        ;;
    esac
    expect_rc "$want" env "${settings[@]}" "$TEST_TMP/old-heavy" true || return 1
    cp "$TEST_TMP/err" "$TEST_TMP/old.err"
    expect_rc "$want" env "${settings[@]}" "$heavy" true || return 1
    exec 5>&-
    python3 - "$TEST_TMP/old.err" "$TEST_TMP/err" <<'PYTHON'
import pathlib,sys
old,new=(pathlib.Path(p).read_bytes().splitlines(keepends=True) for p in sys.argv[1:])
assert old == new, (old,new)
PYTHON
  }
  check 'solo uncapped stderr matches v0.1 line by line' compare_solo_stderr uncapped
  check 'solo memory timeout stderr matches v0.1 line by line' compare_solo_stderr memory
  check 'lock timeout stderr matches v0.1 line by line' compare_solo_stderr lock
else
  echo 'skip: v0.1 stderr comparisons (history unavailable)'
fi
