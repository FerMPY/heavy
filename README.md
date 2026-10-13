# heavy

Several agents or builds sharing a Linux machine can exhaust its memory together.
`heavy` runs their commands one at a time, waits for enough available memory, and
uses a systemd user scope to cap memory. It records a small JSON line after each run.
Version 0.1.0 is a single Bash file you can copy or vendor independently.

## Requirements

Linux, Bash 4 or newer, util-linux `flock`, coreutils (including `numfmt`), and
`awk`. Install jq 1.6 or newer for the run log. The memory cap needs a systemd user
session and cgroup v2 with memory delegation; without an available scope, commands
still run under the lock. Sampling `peak_mb` needs Linux 5.19 or newer.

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
how much memory it is waiting for. It returns the command's status, 75 for a lock
or memory timeout or no RAM after the reserve, and 64 for usage or invalid settings.
TERM and INT exit 143 and 130 after cleanup.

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
| Free memory to start, MB | `HEAVY_MIN_AVAIL_MB` | `min_avail_mb` | `min(6144, MemTotal/4)` |
| Reserve kept free, MB | `HEAVY_RESERVE_MB` | `reserve_mb` | `min(1536, MemTotal/16)` |
| Wait limit, seconds | `HEAVY_WAIT_MAX_S` | `wait_max_s` | `1800` for each wait |
| Log command text | `HEAVY_LOG_COMMANDS` | `log_commands` | `false` |
| Skip user-bus probe and scope | `HEAVY_SKIP_SYSTEMD` | — | `0` |

The defaults use MemTotal in whole MB. With MemTotal of 24576 MB or more, for
example a 32 GB machine, they are 10G, 6144 MB and 1536 MB. An 8 GB laptop gets
approximately half its RAM as the cap, a quarter as the start threshold, and a
sixteenth as the reserve. The actual cap is the smaller of the configured cap and
available memory minus the reserve.
`HEAVY_MEMINFO` selects a meminfo-format input for tests; normally it is `/proc/meminfo`.

An example config at `~/.config/heavy/config`:

```ini
# key = value; the last occurrence wins
mem_max = 4G
min_avail_mb = 2048
reserve_mb = 512
wait_max_s = 1800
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
`ts`, `cwd`, `prog`, `rc`, `secs`, `peak_mb`, `avail_mb_at_start`, `cap`, and
`effective_cap_mb`. `prog` is the first command word's basename; uncapped runs
have `cap: "none"`. Runs without a peak sample have `peak_mb: null`. Enable
`HEAVY_LOG_COMMANDS=1` to also include `cmd`, which can expose secrets in command
arguments. Log failures warn without replacing the command's exit status.

`<lock>.holder` contains the wrapper PID, UTC start time, directory, and program.
Command logging also puts the full command there. The owner removes it on exit;
a timed-out waiter leaves the owner's record alone. Children do not inherit fd 9.

## Sandboxes and shared machines

Without the systemd user bus, the wrapper reports that it runs uncapped and keeps
the lock. `HEAVY_SKIP_SYSTEMD=1` explicitly selects that behavior. Capped runs use
`MemoryMax` and `MemorySwapMax=1G`. Exit 137 prints the cap and sampled peak, or
"peak unknown" when no sample is available.
Inside containers, only the client process is capped, not a separate container's
processes.

Every tool wrapping builds on the same machine must use the **same lock path**.
The default lock is per user. Serializing several accounts is not supported in
0.1.0.

An agent sandbox must be able to write the state directory, including wherever
`HEAVY_LOCK` and `HEAVY_STATE_DIR` point. For Codex, add this to
`~/.codex/config.toml`, substituting the absolute state directory:

```toml
[sandbox_workspace_write]
writable_roots = ["/absolute/path/to/state/dir"]
```

Keep one lock path shared by all workspaces. Pointing it into each workspace
gives each sandbox its own lock and allows builds to overlap.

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

Linux only. A nested `heavy` waits for its own parent's lock until the timeout.
It inherits the parent's `HEAVY_*` variables. Avoid wrapping a command that
already wraps its builds in `heavy`. A scope does not cap an external service or
container daemon. The lock is advisory: commands that omit `heavy` can still run.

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
