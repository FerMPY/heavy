# heavy

Several agents or builds sharing a Linux machine can exhaust its memory together.
`heavy` runs their commands side by side when memory allows, waits for room, and
uses a systemd user scope to cap memory. It records a small JSON line after each run.
Version 0.2.1 is a single Bash file you can copy or vendor independently.

## Requirements

Linux, Bash 4 or newer, util-linux `flock`, coreutils (including `numfmt`), and
`awk`. Install jq 1.6 or newer for the run log. The memory cap needs a systemd user
session and cgroup v2 with memory delegation; without an available scope, commands
still run alone under the lock. Sampling `peak_mb` needs Linux 5.19 or newer.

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
```

These build examples require the corresponding tool and project. Options are
recognized only in the first position; subsequent arguments belong to the command.
No arguments prints `usage: heavy <command...>` and exits 64.

The wrapper prints the effective cap and, when necessary, who holds the lock or
how much memory it is waiting for. It returns the command's status, 75 when a
wait times out or no RAM is left after the reserve, and 64 for usage or invalid
settings.
TERM and INT exit 143 and 130 after cleanup.

## How runs share memory

Each capped run reserves its full effective cap. Before admitting another run,
heavy reads MemAvailable once and subtracts the caps of running scopes, including
orphans. These reservations deliberately count current usage twice, which can make
runs wait longer but avoids relying on racy cgroup usage readings. At admission,
the admitted caps plus `reserve_mb` fit within that reading. Memory growth by
other processes after admission is outside this guarantee.

A run with no other reservation requires `min_avail_mb` free and gets the
smaller of `mem_max` and free memory minus `reserve_mb`. With any running
reservation, including an orphan, it gets exactly `mem_max`, or waits for enough
room for that full cap. This rule also applies to exclusive and uncapped newcomers.
Arrivals queue in strict FIFO order; a smaller newcomer cannot jump an older
waiter. Each running run's nonzero `max_runs` limit applies to newcomers, along
with their own limit. Zero disables that run's count limit, but not others' limits.

Uncapped runs, scopes without the memory controller, and scopes below a numeric
user ancestor memory limit run exclusively. Capped exclusive runs still get a
MemoryMax. The shared/exclusive run lock lasts for the entire command; the
bookkeeping mutex is released before commands start.

Size `mem_max` for one command to make room for parallel work, for example
`HEAVY_MEM_MAX=2G heavy npm test`. Choose a count limit for CPU contention as well.
`HEAVY_MAX_RUNS=1` restores serial runs. If a wrapper is killed while its command
runs, its running entry becomes an orphan: it keeps its reservation, count limit
and exclusivity until its scope empties. Wait and timeout messages name blocking
orphans with `; orphaned: <unit>.scope`. End one with
`systemctl --user stop <unit>.scope`. The kernel's `cgroup.events` populated flag
includes processes in sub-cgroups.

Processes left behind after the command returns, including TERM or INT cleanup,
keep their scope's cap but no longer reserve memory. The owner removes its entry and prints
`heavy: processes from this run are still running in <unit>.scope; they keep its <C> MB cap but no longer reserve memory`.
Later runs can start without waiting for those daemons or watchers.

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
| Free memory needed after existing caps, MB | `HEAVY_MIN_AVAIL_MB` | `min_avail_mb` | `min(6144, MemTotal/4)` |
| Reserve kept free, MB | `HEAVY_RESERVE_MB` | `reserve_mb` | `min(1536, MemTotal/16)` |
| Wait limit, seconds | `HEAVY_WAIT_MAX_S` | `wait_max_s` | `1800` for the whole admission wait |
| Runs at once, 0 = unlimited | `HEAVY_MAX_RUNS` | `max_runs` | `max(1, nproc / 4)`; 1 below 8 CPUs or if nproc fails |
| Cgroup root (test hook) | `HEAVY_CGROUP_ROOT` | — | `/sys/fs/cgroup` |
| Log command text | `HEAVY_LOG_COMMANDS` | `log_commands` | `false` |
| Skip user-bus probe and scope | `HEAVY_SKIP_SYSTEMD` | — | `0` |

The defaults use MemTotal in whole MB. With MemTotal of 24576 MB or more, for
example a 32 GB machine, they are 10G, 6144 MB and 1536 MB. An 8 GB laptop gets
approximately half its RAM as the cap, a quarter as the start threshold, and a
sixteenth as the reserve. With no other reservation, the actual cap is the smaller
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
Converted memory caps longer than 18 decimal digits are rejected as too large.
`log_commands` accepts `true`, `false`, `1`, or `0`. A start threshold equal to or above
MemTotal exits 64 immediately. `NODE_OPTIONS` defaults to
`--max-old-space-size=8192` only when unset, preserving an explicitly empty value.

## Logs and holder

The state directory holds `heavy-runs.jsonl`. Each completed run has exactly
`ts`, `cwd`, `prog`, `rc`, `secs`, `peak_mb`, `avail_mb_at_start`, `cap`,
`effective_cap_mb`, `wait_secs`, `runs_at_start`, and `held_mb_at_start`.
`wait_secs` counts the admission wait in whole seconds; the other two record the
number of other running runs and the full caps already reserved at admission.
`prog` is the first command word's basename; uncapped runs
have `cap: "none"`. Runs without a peak sample have `peak_mb: null`. Enable
`HEAVY_LOG_COMMANDS=1` to also include `cmd`, which can expose secrets in command
arguments. Log failures warn without replacing the command's exit status.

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

## Sandboxes and shared machines

Without the systemd user bus, the wrapper reports that it runs uncapped and keeps
the lock alone. `HEAVY_SKIP_SYSTEMD=1` explicitly selects that behavior. Capped
runs use `MemoryMax` and `MemorySwapMax=0`, so they cannot swap beyond their cap.
Exit 137 prints the cap and sampled peak, or
"peak unknown" when no sample is available.
Inside containers, only the client process is capped, not a separate container's
processes.

Every tool wrapping builds on the same machine must use the **same lock path**.
The default lock is per user. Serializing several accounts is not supported in
0.2.0.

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

The tests require Bash, jq 1.6 or newer, coreutils, util-linux, awk, git, grep, and Python 3.
They use temporary homes, state and fake systemd calls, never the real user bus:

```bash
./heavy bash tests/run.sh
```

Enable the repository's denylist hooks and point them at your own private list
of literal names, one per line (comments start with `#`):

```bash
git config core.hooksPath githooks
export AW_DENYLIST="$HOME/.config/private-denylist"
githooks/denylist-check tree
```

Without a list, the scanner warns and checks the generic repository patterns.
The hooks scan staged paths and content and commit messages, masking literal
matches in their output. Do not commit your private list.

## License

MIT; see [LICENSE](LICENSE).
