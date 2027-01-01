# heavy

Several agents or builds sharing a Linux machine can exhaust its memory together.
`heavy` runs their commands side by side when memory allows, waits for room, and
uses a systemd user scope to cap memory. It records a small JSON line after each run.
Version 0.3.2 is a single Bash file you can copy or vendor independently.

## Requirements

Linux, Bash 4 or newer, util-linux `flock`, coreutils with `env -S` and `awk`. Install jq 1.6
or newer for the run log, learned admission, policies, status and summary. Plain
runs still work without jq and print a log warning. Git enables worktree grouping
and tree fingerprints.

Run the executable directly. It removes `SHELLOPTS` and `BASHOPTS` before
starting Bash, so neither reaches the policy or command.

Memory caps need a systemd user session and cgroup v2 with memory delegation.
Without an available scope, commands run alone under the lock. Sampling
`peak_mb` needs Linux 5.19 or newer.

## Install

Clone and install:

```bash
git clone https://github.com/FerMPY/heavy.git && cd heavy && ./install.sh
export PATH="$HOME/.local/bin:$PATH"
heavy --version
```

The installer checks requirements and creates a symlink in `${PREFIX:-~/.local/bin}`.
Keep the checkout where it is, or rerun the installer after moving it. To choose a
location, use `PREFIX=/absolute/bin ./install.sh` with your own absolute directory.
For a manual install from a checkout:

```bash
mkdir -p "$HOME/.local/bin"
ln -sf "$PWD/heavy" "$HOME/.local/bin/heavy"
```

You can also copy just `heavy` into a directory on `PATH` and make it executable.

## Usage

```bash
heavy npm test
heavy -- cargo build
heavy --help
heavy --version
heavy --status --json
heavy --summary 7 --json
```

These build examples require the corresponding tool and project. Options are
recognized only in the first position; subsequent arguments belong to the command.
No arguments prints `usage: heavy <command...>` and exits 64.

The wrapper prints the effective cap and, when necessary, who holds the lock or
how much memory it is waiting for. It returns the command's status. A wait
timeout or no RAM left after the reserve returns 75. Invalid usage, settings or
policy output return 64. A policy refusal returns 65. With `require_cap`, a run
that cannot be capped returns 69.
Signals sent to the wrapper alone (HUP, QUIT, PIPE, USR1, USR2, TERM and INT)
leave the claim in place until the foreground command finishes. TERM and INT
then exit 143 and 130. A busy admission mutex gets at least two seconds in
total, even with a shorter wait limit. Each retry fits the remaining budget.

## How runs share memory

By default (`admission=full`), each capped run reserves its full effective cap.
When all runs use this rule, heavy reads MemAvailable once and subtracts the caps of running scopes, including
orphans. These reservations deliberately count current usage twice, which can make
runs wait longer but avoids relying on racy cgroup usage readings. At admission,
the admitted caps plus `reserve_mb` fit within that reading. Memory growth by
other processes after admission is outside this guarantee.

A run with no other reservation requires `min_avail_mb` free and gets the
smaller of `mem_max` and free memory minus `reserve_mb`. With any running
reservation, including an orphan, it gets exactly `mem_max`, or waits for enough
room for that full cap. This rule also applies to exclusive and uncapped newcomers.
Arrivals queue in FIFO order. Passing and key-only exceptions are opt-in.
Newcomers must respect their own `max_runs` limit and the limits of every
running job. Zero disables only that job's limit.

Uncapped runs, scopes without the memory controller, and scopes below a numeric
user ancestor memory limit run exclusively. Capped exclusive runs still get a
MemoryMax. The shared/exclusive run lock lasts for the entire command; the
bookkeeping mutex is released before commands start.

Size `mem_max` for one command to make room for parallel work, for example
`HEAVY_MEM_MAX=2G heavy npm test`. Choose a count limit for CPU contention as well.
`HEAVY_MAX_RUNS=1` restores serial runs. If a wrapper is killed while its scoped command
runs, its running entry becomes an orphan: it keeps its reservation, count limit
and exclusivity until its scope empties. Wait and timeout messages name blocking
orphans with `; orphaned: <unit>.scope`. End one with
`systemctl --user stop <unit>.scope`. The kernel's `cgroup.events` populated flag
includes processes in sub-cgroups.

Processes left behind after the command returns, including TERM or INT cleanup,
keep their scope's cap but no longer reserve memory. The owner removes its entry and prints
`heavy: processes from this run are still running in <unit>.scope; they keep its <C> MB cap but no longer reserve memory`.
Later runs can start without waiting for those daemons or watchers.

### Learned admission

To enable learned admission, add these settings to your config after upgrading
the wrappers sharing your lock. This example lets two runs overlap and keeps a
4 GB margin.

```ini
admission = learned
margin_mb = 4096
max_runs = 2
```

Heavy reads the last 2 MiB of the log. It estimates `R` from the nearest-rank
80th percentile of `peak_mb` for the latest 60 matching `repo` and `kind` runs lasting
at least 2 seconds, plus 10% rounded up to a whole MB. It is clamped to
`min(mem_max, max(2048, estimate))`. With fewer than 5 samples or a failed read, heavy uses
`min(8192, mem_max)`. Bad JSON lines and invalid or missing peaks are skipped.
`HEAVY_RUN_RESERVE_MB` overrides the estimate for one run. A policy can also supply
it. Explicit reserves bypass the history clamp. Full admission always reserves
its full effective cap.

Beside another capped run, a learned run starts when
`MemAvailable - sum(unused reservations) - R >= margin_mb`. Heavy subtracts
`min(reserve_mb, anon_mb)` from each learned peer's reservation, using the
scope's `memory.stat`. It compares their sum with the slice's own `anon` reading, so
memory that moves between scopes during the readings is neither credited twice nor missed.
A missing or unreadable reading counts as zero. A full or 0.2.1 peer
reserves its whole cap. Both admission modes account for these same reservations.
Heavy reads MemAvailable before and after reading peer usage and uses the
lower value. Alone, a learned run needs `min_avail_mb` free and gets the smaller
of `mem_max` and available memory minus `reserve_mb`. Beside peers, its cap
is `mem_max`.

The first learned run sets its dedicated user slice's runtime `MemoryMax` at
admission under the ledger mutex. The defaults are `heavy.slice` and MemTotal
minus `margin_mb`. New arrivals use the live slice and its kernel limit, with a
warning if their settings differ. A run must fit both budgets. In the slice,
its reservation plus the larger of reservation or anonymous usage for each
learned peer must fit under `memory.max`. Choose a limit large enough for a
single reservation or that run will wait.

Heavy checks the memory controller, slice limit and parent slices. If it cannot
establish the limit, it warns and retries full admission in `app.slice`.
It rechecks that destination and runs exclusively if it lacks the memory
controller or has a limited ancestor. Each slice setup call gets three seconds
plus one second for forced termination. Only runtime properties change.
If several commands exceed their reservations together, the kernel can kill
work. With mixed settings, full runs remain outside the learned slice.

### Passing and exclusive keys

`pass_max_mb=0` disables passing. Otherwise, while the first eligible waiter is
short of memory and a slot is available, a later fitting run with
`R` at or below both runs' `pass_max_mb` may start. The head's `pass_wait_s`
window opens at its first memory shortage. The window stays closed after expiry until
the head starts or dies. A contender rechecks the head against the current memory, slots and keys under the
same ledger mutex. If the head now fits, it goes first. Eligible passers keep
ticket order, and runs that cannot pass keep their FIFO order. Legacy 0.2.1
waiters cannot grant passing because their entries lack the required metadata.

A policy can attach any number of exclusive keys. A conflict message names
the holder's PID or the orphan's unit. Only one run can hold a given key.
A waiter blocked solely by a key does not hold up later work.
Waiting claims disappear when their owner dies. A running orphan keeps its keys
until its scope empties. Normal owner exit releases keys, including when a
command leaves background processes behind, as with reservations.

Without a scope, heavy records the direct command's PID and start time beside
the entry. If the wrapper dies, the command keeps its exclusivity and keys until
it exits. Children that outlive the command are outside this protection, and so
is a contender in another PID namespace, which can't see the command.

Detached waiters continue by default. With `watch_caller=true`, waiting
wrappers check their caller's process identity, including zombie state
and process start time. If the caller dies, the waiter leaves within a polling
interval (about two seconds) while queued or waiting on the ledger mutex.
During slice setup, heavy checks again before publishing the running entry.
A caller that can't be seen at the start, such as one outside a container's PID
namespace, isn't watched.
Commands already running keep their normal lifetime.

## Settings

A non-empty environment variable wins over the optional config file, which wins
over the default. Only winning values are validated. Empty environment values do
not override config values. `heavy --help` prints this machine's derived defaults.

| Setting | Environment | Config key | Default |
| --- | --- | --- | --- |
| Config file | `HEAVY_CONFIG` | — | `${XDG_CONFIG_HOME:-~/.config}/heavy/config` |
| State directory | `HEAVY_STATE_DIR` | `state_dir` | `${XDG_STATE_HOME:-~/.local/state}/heavy` |
| Lock | `HEAVY_LOCK` | `lock` | `<state dir>/heavy.lock` |
| Run log | `HEAVY_RUNLOG` | `runlog` | `<state dir>/heavy-runs.jsonl` |
| Memory cap | `HEAVY_MEM_MAX` | `mem_max` | `min(10G, MemTotal/2)` |
| Free memory needed in full mode or alone, MB | `HEAVY_MIN_AVAIL_MB` | `min_avail_mb` | `min(6144, MemTotal/4)` |
| Reserve kept free in full mode or alone, MB | `HEAVY_RESERVE_MB` | `reserve_mb` | `min(1536, MemTotal/16)` |
| Wait limit, seconds | `HEAVY_WAIT_MAX_S` | `wait_max_s` | `1800` for the whole admission wait |
| Runs at once, 0 = unlimited | `HEAVY_MAX_RUNS` | `max_runs` | `max(1, nproc / 4)`; 1 below 8 CPUs or if nproc fails |
| Cgroup root (test hook) | `HEAVY_CGROUP_ROOT` | — | `/sys/fs/cgroup` |
| Log command text | `HEAVY_LOG_COMMANDS` | `log_commands` | `false` |
| Log a worktree fingerprint | `HEAVY_LOG_TREE` | `log_tree` | `false` |
| Sample thermal sensors | `HEAVY_LOG_HEAT` | `log_heat` | `false` |
| Leave the queue when the caller dies | `HEAVY_WATCH_CALLER` | `watch_caller` | `false` |
| Refuse a run that cannot be capped | `HEAVY_REQUIRE_CAP` | `require_cap` | `false` |
| Offer a public issue for feedback | `HEAVY_FEEDBACK_TO` | `feedback_to` | `issue` (`local` does not) |
| Skip user-bus probe and scope | `HEAVY_SKIP_SYSTEMD` | — | `0` |
| Admission rule | `HEAVY_ADMISSION` | `admission` | `full` (opt in with `learned`) |
| Learned reserve override, MB | `HEAVY_RUN_RESERVE_MB` | — | history estimate, or policy reserve |
| Learned free margin, MB | `HEAVY_MARGIN_MB` | `margin_mb` | `4096` |
| Shared slice memory limit | `HEAVY_TOTAL_MAX` | `total_max` | MemTotal minus `margin_mb` |
| Learned user slice | `HEAVY_SLICE` | `slice` | `heavy.slice` |
| Largest passing reserve, MB | `HEAVY_PASS_MAX_MB` | `pass_max_mb` | `0` (off) |
| Passing window, seconds | `HEAVY_PASS_WAIT_S` | `pass_wait_s` | `300` |
| Policy executable | `HEAVY_POLICY` | `policy` | none |
| Per-scope swap limit | `HEAVY_SWAP_MAX` | `swap_max` | `0` |
| One-minute load ceiling beside peers | `HEAVY_MAX_LOAD` | `max_load` | `0` (off) |
| Stop scope after signal status | `HEAVY_REAP_ON_SIGNAL` | `reap_on_signal` | `false` |

The defaults use MemTotal in whole MB. With MemTotal of 24576 MB or more, for
example a 32 GB machine, they are 10G, 6144 MB and 1536 MB. An 8 GB laptop gets
approximately half its RAM as the cap, a quarter as the start threshold, and a
sixteenth as the reserve. With no peers, the actual cap is the smaller
of the configured cap and free memory minus the reserve. With any running
reservation, including an orphan, the cap is exactly the configured cap.
`nproc` honours CPU affinity and `OMP_NUM_THREADS`.
`HEAVY_MEMINFO` selects a meminfo-format input for tests; normally it is `/proc/meminfo`.

An example config at `~/.config/heavy/config`:

```ini
# key = value; the last occurrence wins
mem_max = 4G
min_avail_mb = 2048
reserve_mb = 512
wait_max_s = 1800
max_runs = 2
log_commands = false
state_dir = "~/.local/state/heavy"
```

The file is parsed as data. Blank lines, comments and CRLF work. A quoted value
ends at the next double quote, followed only by whitespace or a comment. Unquoted
values end at the first space or tab followed by `#`. Unknown keys and lines
without `=` warn with the file and line and are ignored; malformed quoted lines
also warn and are ignored. Only leading `~/` expands in paths: dollar variables, substitutions
and backticks stay literal. Paths must be absolute after that expansion.
Only readable regular config files are read. A missing default file is silent;
a missing explicit file, or any unreadable or non-regular source at either path,
warns once and is ignored. `/dev/null`, including a config symlink to it, selects
an empty config. An existing config parent directory that cannot be searched also
warns once. Relative XDG base directories are ignored. A default path or leading
`~/` that needs HOME requires HOME to be non-empty; explicit absolute paths work
without it.

`mem_max` is a positive integer with an optional uppercase K, M, G, T or P IEC
suffix. **A bare number is bytes**, and caps smaller than 1 MB are rejected. Other
numeric limits are 0 or up to ten ASCII decimal digits without leading zeros.
`total_max` and nonzero `swap_max` use the same IEC-size syntax. Zero disables swap.
`mem_max` and `total_max` round down to whole MB. `max_load` accepts a nonnegative
number with up to three decimal places. Use a dedicated `slice` name ending in
`.slice` with ASCII letters, digits or underscores and optional hyphen-separated
components. The system slices `app.slice`, `session.slice`, `user.slice`,
`system.slice` and `background.slice` are reserved.
`reap_on_signal`, `watch_caller`, `log_tree` and `log_heat` accept the same
boolean forms as `log_commands`. A nonzero
`max_load` prevents starting beside a running entry at or above that one-minute
load. An otherwise eligible solo run can still start.
Converted memory caps longer than 18 decimal digits are rejected as too large.
`log_commands` accepts `true`, `false`, `1`, or `0`. A start threshold equal to or above
MemTotal exits 64 immediately. `NODE_OPTIONS` defaults to
`--max-old-space-size=8192` only when unset, preserving an explicitly empty value.

## Project policy

Keep machine and project rules in an executable outside this repository. Set
`policy=/absolute/path/to/policy` or `HEAVY_POLICY`. Heavy calls it once before
joining the queue, in the run's cwd, with the original command arguments. The
policy receives the caller's environment with the documented overrides, no
coordination descriptors and `/dev/null` as stdin. Heavy reads its output through
a pipe until EOF. The policy and all output writers have 10 seconds to finish
or heavy exits 64. Sending TERM to the wrapper cancels the policy.
Stdout must be empty or contain NUL-terminated `name=value` records.

| Record | Meaning |
| --- | --- |
| `kind=label` | Nonempty label overriding classification |
| `repo=label` | Nonempty history group overriding the default repo name |
| `reserve_mb=N` | Positive whole MB for learned admission |
| `mem_max=SIZE` | Override the configured cap (IEC size, bare numbers are bytes) |
| `key=label` | Repeatable nonempty exclusive key, preserving whitespace and newlines |
| `alone=1` | Run exclusively, retaining its scope cap |
| `arg=value` | Repeatable, replacing the entire command in order |

A scalar repeated record uses its last value. Keys accumulate. Empty arguments
are allowed except as the command name. Policy caps override config/environment
caps. `HEAVY_RUN_RESERVE_MB` overrides the policy reserve. Exit 0 proceeds and
forwards stderr notices. Exit 65 refuses without joining the queue, returns 65,
and forwards stderr or prints a one-line reason if the policy was silent.
Every other exit, unknown record, bad value,
or missing final NUL returns 64. Invalid output is never partially applied.

Nested calls run the policy too, with `HEAVY_NESTED=1` (top-level calls receive
`0`). They honor `arg=` and refusal. If a nested policy requests a key the
outer run does not hold, heavy exits 65. Start that command outside the outer
run. A nested `alone=1` prints a warning. The parent's cap, keys, reservation
and log stay in effect. Policy argument replacement does not
reclassify the original command. Set `kind=` to change that label.

[`examples/policy.sh`](examples/policy.sh) serializes local database migrations,
sizes integration tests, and demonstrates an argument alias. Copy it outside the
checkout and adapt it for your machine.

Without a policy, the repo name is the basename of the git common directory's
parent, so worktrees share history. Outside git it is the cwd's basename. The
generic word classifier uses `integration`, `test`, `lint`, `typecheck`,
`install`, `build`, or `other`, with integration taking precedence. A script word like
`test:integration` matches, while a package name like `integration-utils` does not.

## Logs and holder

The state directory holds `heavy-runs.jsonl`.
The log must be a regular file or a pipe with a reader.
Each completed run retains
`ts`, `cwd`, `prog`, `rc`, `secs`, `peak_mb`, `avail_mb_at_start`, `cap`,
`effective_cap_mb`, `wait_secs`, `runs_at_start`, and `held_mb_at_start`. New fields
include `kind`, `repo`, `reserve_mb`, `passed`, `min_avail_mb`, `max_temp_c`,
`throttled_ms`, and `tree`.

`wait_secs` counts the admission wait in whole seconds. `runs_at_start` counts
other running jobs. `held_mb_at_start` sums reservations after applying the
slice limit on anonymous memory credit.
`reserve_mb` is the run reservation (distinct from the free-memory setting of
the same name). `passed` means this run bypassed a memory-blocked queue head.
`prog` is the first command word's basename; uncapped runs
have `cap: "none"`. Runs without a peak sample have `peak_mb: null`. Enable
`HEAVY_LOG_COMMANDS=1` to also include `cmd`, which can expose secrets in command
arguments. Heavy exports `HEAVY_NOTE_FILE` pointing to a private file (mode 0600)
or `/dev/null` if storage is unavailable. Write one JSON object of at most
16 KiB there to include it as `note`. Heavy warns and drops larger notes.
Other content, pipes and symlinks are ignored. Nested commands
share the parent's note path. Both command logging and notes can expose secrets.
Log, note and sensor failures never replace the command's exit status.

Heavy samples memory at the ends and once per second during a run.
`min_avail_mb` is the lowest observed MemAvailable. Sample storage is best
effort. The sampler exits when its owner dies and later runs clean up stale files.
By default both heat fields are null and heavy skips sensor reads.
`log_heat=true` enables readings at the ends and every ten seconds.
`max_temp_c` is the highest readable thermal-zone or hwmon temperature in Celsius.
`throttled_ms` is the largest increase of any readable per-CPU core/package
`*_throttle_total_time_ms` counter during the run, avoiding double-counting the
same package across CPUs. Unavailable temperature or thermal counters yield
null. These are machine-wide thermal readings. Parallel runs can observe the
same heat. A disappearing cgroup can also leave the last sampled peak.

By default `tree` is null. With `log_tree=true`, fingerprinting runs alongside
the command with `GIT_OPTIONAL_LOCKS=0` and a five-second timeout. It can
observe edits made by the command. Heavy releases admission claims before
waiting for the sampler or fingerprint result. `tree` is a 12-character git hash of HEAD,
the binary diff against HEAD (staged
and unstaged), and untracked names, sizes and modification times. It is null
outside git or if fingerprinting fails. Fingerprinting covers the entire worktree
even when invoked in a subdirectory. It skips untracked file contents, so matching
hashes can only suggest repeated work.

`<lock>.holder` contains the wrapper PID, UTC start time, directory, and program.
It has one line per running run in ticket order; waiters are absent. Command
logging also puts the full command there. The last running owner removes it on
exit; a timed-out waiter leaves the owner's record alone. Children inherit none of
fds 7, 8 or 9. The adjacent `<lock>.runs/` directory holds FIFO tickets, admission
metadata and a bookkeeping mutex. Run-log appends are serialized with flock.
Only an owner may unlink its own entry outside the mutex, and only when the mutex
cannot be taken at finish; it then skips rewriting the holder.
The holder and ledger sit next to the resolved lock path, so aliases of the same
physical lock share them. With a symlinked lock, the holder moves to the target's
path; a v0.1 waiter using the symlink path reports "unknown". The holder's `since`
is the admission time. Orphans remain running entries and appear in the holder.
The holder can list an ended run after a sweep removes an empty orphan or finish
cannot take the mutex, until the next admitted run or finish rewrites it; waiters
never rewrite it.
Log-lock contention waits up to 10 seconds; a timeout skips that append and warns.

## Status and summary

`heavy --status [--json]` snapshots the shared ledger under its mutex and sweeps
dead entries. It lists running and waiting runs with repo, kind, reserve, age
since queue arrival, and the last waiting reason (up to one poll old). It neither
runs a policy nor probes systemd. Missing or empty state gives an empty snapshot. Bad
unlocked entries are swept. An entry that cannot be opened or a live entry
that cannot be parsed blocks admission as an exclusive run.
Status waits up to five seconds for the mutex, returning 75 if busy, and
formats the snapshot after unlocking. Metadata absent from 0.2.1 entries
is null or `unknown`. A legacy waiter's reservation is null.

The JSON format has its own version. This example uses version 1.

```json
{
  "version": 1,
  "running": [
    {
      "ticket": 1,
      "pid": 123,
      "state": "running",
      "repo": "demo",
      "kind": "test",
      "admission": "learned",
      "reserve_mb": 2048,
      "age_s": 12,
      "unit": "heavy-123-100.scope",
      "orphan": false,
      "reason": null
    }
  ],
  "waiting": []
}
```

Both arrays contain the same fields and are sorted by ticket. `unit` is null for
uncapped work. Missing ages, repo names and kinds are null. Waiting `reason` is
`line`, `lock`, `slot`, `memory`, `solo_memory`, `key`, `load`, `none` (before its
first attempt), or `unknown` for legacy entries. A corrupt live entry has null
metadata, `admission: "exclusive"`, and `reason: "corrupt"`.

`heavy --summary [days] [--json]` reads the run log, defaulting to the last 7 days.
Use `0` to include all history, even rows without a timestamp. It skips
bad lines, accepts `wait_secs`, `wait_s` and
`waited_s` (in that order), and groups old entries without a kind under `other`.
Percentiles use nearest rank. Missing peaks yield null percentiles. This example
uses version 1.

```json
{
  "version": 1,
  "days": 7,
  "kinds": [
    {
      "kind": "test",
      "runs": 2,
      "wait_s": {
        "p50": 0,
        "p95": 4,
        "total": 4
      },
      "duration_s": {
        "p50": 3
      },
      "peak_mb": {
        "p95": 100
      },
      "over_reserve": 1,
      "rc137": 0
    }
  ],
  "heat": {
    "max_temp_c": 72,
    "throttled_ms": 0
  },
  "repeats": [
    {
      "repo": "demo",
      "kind": "test",
      "prog": "npm",
      "tree": "012345abcdef",
      "successful_runs": 2,
      "repeats": 1
    }
  ]
}
```

`over_reserve` counts known peaks strictly above a known reservation. Heat has
the maximum recorded temperature and sum of known thermal deltas. Both are null
when absent. `repeats` counts successful (`rc=0`) runs after the first success for
the same repo/kind/prog/tree (`prog` is null when missing), independent of
queue passing (`passed`). Empty
history has empty `kinds` and `repeats` arrays and null heat fields. Neither report
includes command text or policy keys. Clients should check `version` and accept
additional object fields.

## Feedback

When heavy gets in the way, record it instead of working around it silently:

```sh
heavy --feedback --expected 'two 2G runs start together' \
  --actual 'the second waited 20 minutes with 15 GB free' --workaround 'HEAVY_RESERVE_MB=2048'
```

This appends one JSON line to `heavy-feedback.jsonl` in the state directory, with the
time, the version and the settings that differ from the defaults. Paths and the slice name are left
out. Describe the behavior, without commands, folders or project names, so an entry can
be shared. Each text holds up to 2000 characters.
`heavy --feedback` lists the entries; `--json` prints them as JSON Lines. If a bad setting
stops the command, run it with that setting removed.

Heavy sends nothing itself. It prints a link to an issue form on GitHub with the report
filled in. The issue is public, so a person should check the text for private details before
submitting it. An agent should show the link and not submit it.

Set `feedback_to = local` where reports are collected another way or must stay private.
Heavy then prints no link. To enforce that for every caller of an installed copy, put a file
named `feedback-local` beside the `heavy` executable. No setting overrides it.

To fix a report: reproduce it in a test, fix it here, release it, then update the copies.

## Sandboxes and shared machines

Without the systemd user bus, the wrapper reports that it runs uncapped and keeps
the lock alone. It does the same when the user manager does not answer within 10
seconds. `HEAVY_SKIP_SYSTEMD=1` explicitly selects that behavior.
With `require_cap=true`, a run that cannot have a memory cap exits 69 before its
command starts, including when memory delegation is missing or the outer run is
uncapped. Capped
runs use `MemoryMax` and `MemorySwapMax=swap_max`, default zero. Nonzero swap is
opt-in and is not included in reservations.
With `reap_on_signal=true`, a command status 129..192 stops its scope if it
still contains processes, even if the wrapper received the signal too.
Explicit exits in that range are indistinguishable from signal statuses
and receive the same treatment.
A signal to the wrapper alone does not trigger reaping.
The default leaves leftovers running as before. A stop failure warns and preserves
the command status. Exit 137 prints the cap and sampled peak, or
"peak unknown" when no sample is available. Possible causes include the run
cap, the shared slice limit and another kill signal.
Inside containers, only the client process is capped, not a separate container's
processes.

Every tool wrapping builds on the same machine must use the **same lock path**.
The default lock is per user. Serializing several accounts is not supported in
0.3.2.

An agent sandbox must be able to write the state directory, including wherever
`HEAVY_LOCK` and `HEAVY_STATE_DIR` point. For Codex, add this to
`~/.codex/config.toml`, substituting the absolute state directory:

```toml
[sandbox_workspace_write]
writable_roots = ["/absolute/path/to/state/dir"]
```

Keep one lock path shared by all workspaces. Pointing it into each workspace
gives each sandbox its own ledger and allows their caps to exceed a shared budget.

## Optional agent hooks

`examples/agent-hook.sh` reads Claude Code and Codex PreToolUse payloads from
stdin at `.tool_input.command`. It exits 2 with a message naming `heavy` for bare
build or test commands, and 0 for wrapped commands and light commands.

Claude Code: add this to `~/.claude/settings.json`, replacing `/path/to/heavy`
with the checkout path:

```json
{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/path/to/heavy/examples/agent-hook.sh"}]}]}}
```

Codex: add this to `~/.codex/hooks.json`:

```json
{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/path/to/heavy/examples/agent-hook.sh"}]}]}}
```

Enable hooks in `~/.codex/config.toml`, and trust the hook once in Codex’s
`/hooks` view:

```toml
[features]
hooks = true
```

Cursor: add this to `~/.cursor/hooks.json`:

```json
{"version":1,"hooks":{"beforeShellExecution":[{"command":"/path/to/heavy/examples/agent-hook.sh cursor"}]}}
```

Cursor mode reads the top-level `.command` in a payload such as
`{"command":"npm test","cwd":"/project","workspace_roots":["/project"]}`.
It always exits 0 and prints `{"permission":"allow"}` or a deny verdict with
`permission`, `user_message`, and `agent_message`.

The hook matches `tsc`, `jest`, and `vitest` with or without `npx`; `pytest`;
`cargo build`, `cargo test`, `go test`, `make`; and `npm`, `pnpm`, or `yarn`
followed by `test` or `build`, with or without `run`. Probe words are recognized
only before a standalone `--` in that segment: `--version` and `--help` allow
any matched tool; `-n` allows only `make` and `go test`. Try it locally:

```bash
printf '%s\n' '{"tool_input":{"command":"heavy npm test"}}' | ./examples/agent-hook.sh
```

The example requires Python 3. It is a word match, not a parser; aliases,
quoting, substitutions and more complex pipelines can evade it. It is a reminder,
not a security boundary.

## Limits

Linux only. Every `heavy` started inside a heavy run on the same lock passes
through, running its command directly in the parent's scope without another entry
or log line. An agent session started as `heavy <agent>` runs all its builds inside
that one run's cap and reservation. It inherits the parent's `HEAVY_*` variables.
The nesting marker identifies a running owner or live orphan; stale markers are
ignored. Deliberately escaping the scope while inheriting `HEAVY_RUN` still passes
through, so the marker must be cleared in that case.
A scope does not cap an external service or container daemon. The lock is advisory:
commands that omit `heavy` can still run, and non-heavy memory growth after
admission can consume the reserve.

A v0.1 process on the same lock excludes v0.2 runs and is excluded by them. During
a mixed-version transition, a v0.1 waiter can starve behind budget runs because
flock has no writer preference. Numeric memory limits on user ancestor cgroups
force exclusive mode. The cap is still sized from machine-wide MemAvailable under
an ancestor limit, as in v0.1; `memory.high` is not used to size it. If the user
scope layout is not visible at the expected path, every run is exclusive and
orphans cannot be tracked, as in v0.1.

"waiting for the lock" repeats every 60 seconds. `HEAVY_WAIT_MAX_S=0` can wait up
to 2 seconds for a busy ledger before returning 75. The holder and ledger use the
resolved lock path, so a v0.1 waiter using a symlink reports "unknown" when the
holder is at its target.

Never delete the ledger by hand while runs are active:
doing so loses their reservations and can admit too many runs. A wrapper killed
between launching a scope and its directory appearing can also lose its reservation.
The scope probe is not refreshed during a long admission wait.

## Changes in 0.3.2

1. `--feedback` prints a link to a filled-in GitHub issue. `feedback_to = local` or a
   `feedback-local` file beside the executable turns it off.

## Changes in 0.3.1

1. A scoped command receives its arguments unchanged. systemd 258 and newer
   replaced `$$`, `${NAME}` and `$NAME` in them before the command started.
2. The scope probe gives up after 10 seconds and the run continues uncapped and
   alone. Before, a stalled user manager held every new run.
3. A scoped command that does not exist exits 127, and a file without execute
   permission exits 126, as uncapped commands do. Both exited 1. A script whose
   interpreter is missing still exits 1 in a scope.
4. `require_cap` refuses a run that cannot be capped. It is off by default.

## Changes in 0.3

1. Learned admission, aggregate slice caps, bounded passing, policy programs,
   exclusive keys, load gating, configurable swap and signal reaping are opt-in.
   With no new settings, admission and command behavior follow 0.2.1.
2. Caller watching, worktree hashes and heat sampling are opt-in. Log records
   add eight fields and optional notes add `note`. Status and summary offer versioned JSON.
   Only the reports, policy, learned admission and logging need jq.
   A run killed for memory no longer leaves a failed user unit behind.
   `--feedback` keeps a local list of what went wrong.
   Heavy strips inherited Bash option variables before startup and keeps the
   claim of a surviving uncapped command until that command exits.
3. **Mixed 0.2.1/0.3 machines share one lock and FIFO tickets.** The first ledger
   line remains exactly version 1 with the full effective cap. 0.2.1 conservatively
   reserves that full cap even for a learned run. 0.3 counts 0.2.1 as full. Live
   owner locks protect entries against either sweeper. 0.2.1 also copies later
   metadata lines into its holder file, including repo, kind and key digests.
   Heavy stores keys as SHA-256 digests to keep raw names out of that file.
   0.3 filters metadata when rewriting the holder. Old waiters keep their FIFO
   position and cannot grant passing or key-only bypass. Upgrade all wrappers
   before relying on uniform queue behavior or applying policies to all commands.
4. **Mixed-version orphan limit.** 0.2.1 looks only in `app.slice`. If a learned
   wrapper is killed with SIGKILL, a 0.2.1 sweeper can delete its still-populated
   entry in another slice. That loses its reservation, keys, count limit and
   exclusivity from the ledger, while the scope and slice kernel caps remain.
   0.2.1 also ignores uncapped command PIDs and can sweep their entries,
   losing exclusivity and keys. Upgrade all wrappers before relying on this
   protection. During an update, avoid killing learned wrappers, stop their
   scopes before invoking old wrappers, or keep `admission=full` until all
   wrappers are upgraded. No cgroup aliases or extra compatibility scopes
   are created.

## Changes in 0.2.1

1. A run log on stderr works again, as in 0.1, and now also when stderr is a socket.
2. A closed stderr no longer stops the command. Heavy's messages are dropped;
   the command still sees a closed stderr.

## Changes in 0.2

1. Runs overlap when memory and the count limit allow; `HEAVY_MAX_RUNS=1` restores
   one at a time. The default is 1 below 8 CPUs; `nproc` honours affinity and
   `OMP_NUM_THREADS`.
2. `MemorySwapMax=0` replaces the former 1 GB swap allowance.
3. One wait budget covers the entire admission wait.
4. Polling uses 2 seconds, so a run starts up to 2 seconds after room appears.
   Lock wait messages repeat every 60 seconds.
5. The holder lists running runs, one line each; memory waiters are absent.
6. The new `<lock>.runs/` ledger and holder live beside the resolved lock; failure
   to create the ledger exits 64. A v0.1 waiter using a symlinked lock reports
   "unknown" for the holder at its target.
7. A busy ledger at the wait limit or a corrupt own entry exits 75.
   `HEAVY_WAIT_MAX_S=0` allows a 2-second ledger grace.
8. Run logs have twelve keys, or thirteen with command logging.
9. Leftovers after command return or TERM/INT cleanup keep their cap but no
   reservation; heavy prints a notice. A wrapper killed with SIGKILL leaves a
   running orphan that reserves until its scope empties;
   stop it with `systemctl --user stop <unit>.scope`.
10. Every nested run on the same lock passes through inside the parent's
    reservation. `heavy <agent>` keeps the session's builds inside one cap and
    reservation.
11. Every non-nested arrival that clears the initial mutex check probes for a
    scope, including runs that later time out.
12. Missing memory delegation, numeric user ancestor limits or an unseen user
    scope layout force exclusive mode. Caps still use machine-wide MemAvailable;
    unseen orphans cannot be tracked, as in v0.1.

## Contributing

The tests require Bash, jq 1.6 or newer, coreutils, util-linux, awk, git, grep,
and Python 3.9 or newer.
They use temporary homes, state and fake systemd calls, never the real user bus.
The suite verifies the fixture against the SHA-256 of `git show v0.2.1:heavy`
and compares bytes when the tag is available. It runs both versions on one lock
in each order, including in shallow clones.

```bash
./heavy bash tests/run.sh
```

Run real-systemd acceptance separately with Python 3 and a user bus.

```bash
bash tests/manual/systemd.sh
```

It uses a unique private slice, config, state and lock. Two 64 MB scopes share a
256 MB slice. The test first verifies that a second reservation exceeding the
remaining slice budget waits. It checks the kernel OOM and slice counters to confirm that
one command exceeded its own cap while its peer stayed alive. It cleans
up only its private slice and reports exit 77 if no user bus is available.
`HEAVY_LOADAVG` and `HEAVY_SYSFS_ROOT` redirect load and sensor reads in tests;
normal values are `/proc/loadavg` and `/sys`.

Enable the repository's denylist hooks. They read your own private list of literal
names from `~/.config/private-names`, one per line (comments start with `#`).
`PRIVATE_NAMES` can name another file.

```bash
git config core.hooksPath githooks
githooks/denylist-check tree
```

Without a list, the scanner warns and checks the generic repository patterns.
The hooks scan staged paths and content and commit messages, masking literal
matches in their output. Do not commit your private list.

## License

MIT; see [LICENSE](LICENSE).
