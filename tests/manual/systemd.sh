#!/usr/bin/env bash
# Run separately from tests/run.sh. All scopes, limits and files are private.
set -euo pipefail
if ! systemctl --user show-environment >/dev/null 2>&1; then
  echo 'NOT RUN: no systemd user bus (systemctl --user show-environment failed)'
  exit 77
fi
root=$(dirname "$(dirname "$(dirname "$(realpath -- "$0")")")")
unset "${!HEAVY_@}"
check_tmp=$(mktemp -d "${TMPDIR:-/tmp}/heavy-systemd.XXXXXX")
export HEAVY_SLICE=heavycheck${BASHPID}${RANDOM}.slice
cleanup() {
  systemctl --user stop "$HEAVY_SLICE" >/dev/null 2>&1 || true
  systemctl --user revert "$HEAVY_SLICE" >/dev/null 2>&1 || true
  systemctl --user reset-failed "$HEAVY_SLICE" >/dev/null 2>&1 || true
  rm -rf "$check_tmp"
}
trap cleanup EXIT
export HEAVY_CONFIG=$check_tmp/config HEAVY_STATE_DIR=$check_tmp/state HEAVY_LOCK=$check_tmp/lock
export HEAVY_RUNLOG=$check_tmp/runs.jsonl HEAVY_ADMISSION=learned HEAVY_TOTAL_MAX=256M
export HEAVY_MEM_MAX=64M HEAVY_RUN_RESERVE_MB=16 HEAVY_MARGIN_MB=32 HEAVY_MIN_AVAIL_MB=0
export HEAVY_MAX_RUNS=2 HEAVY_WAIT_MAX_S=15 HEAVY_SWAP_MAX=0
printf '# Private acceptance configuration.\n' > "$HEAVY_CONFIG"
literal=$("$root/heavy" bash -c 'NAME=inner; printf "%s|" "${NAME}" "$@"' _ 'a$$b' '$HOME' '${HOME}' 2>/dev/null)
[ "$literal" = 'inner|a$$b|$HOME|${HOME}|' ] || { echo "arguments changed: $literal"; exit 1; }
rc=0; "$root/heavy" "$check_tmp/missing" 2>/dev/null || rc=$?
[ "$rc" = 127 ] || { echo "missing command exited $rc"; exit 1; }
rc=0; "$root/heavy" "$HEAVY_CONFIG" 2>/dev/null || rc=$?
[ "$rc" = 126 ] || { echo "non-executable command exited $rc"; exit 1; }
grep -q '"cap":"none"' "$HEAVY_RUNLOG" && { echo 'a check ran without a scope'; exit 1; }
rm -f "$HEAVY_RUNLOG"
echo 'scope: arguments literal, missing command rc=127, non-executable rc=126'
python3 - "$root/heavy" "$check_tmp" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import time

heavy, tmp = sys.argv[1], Path(sys.argv[2])
jobs = []
handles = []

def await_(condition, label, seconds=20):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if condition():
            return
        time.sleep(.05)
    raise AssertionError('timed out: ' + label)

def show(unit, prop):
    return subprocess.check_output(['systemctl', '--user', 'show', unit, '--property='+prop, '--value'], text=True).strip()

def launch(name, source):
    err = (tmp/(name+'.err')).open('w')
    handles.append(err)
    proc = subprocess.Popen([heavy, 'python3', '-c', source, str(tmp/name)], stderr=err)
    jobs.append(proc)
    ready = tmp/(name+'.ready')
    await_(lambda: ready.exists() or proc.poll() is not None, name+' ready')
    assert ready.exists(), (name, proc.returncode, (tmp/(name+'.err')).read_text())
    # The wrapper publishes its cap before starting this command.
    entry = next(p for p in (tmp/'lock.runs').glob('*.run') if p.read_text().splitlines()[0].split()[3] == str(proc.pid))
    unit = entry.read_text().splitlines()[0].split()[8]+'.scope'
    return proc, unit

survivor_source = '''import pathlib, sys, time
p=pathlib.Path(sys.argv[1]); memory=bytearray(8*1024*1024)
p.with_suffix('.ready').touch()
while not p.with_suffix('.release').exists(): time.sleep(.05)
'''
victim_source = '''import pathlib, sys, time
p=pathlib.Path(sys.argv[1]); p.with_suffix('.ready').touch()
while not p.with_suffix('.allocate').exists():
    if p.with_suffix('.release').exists(): sys.exit(1)
    time.sleep(.05)
memory=bytearray(256*1024*1024)
raise SystemExit('allocation unexpectedly survived')
'''
try:
    print('user bus: available', flush=True)
    survivor, survivor_unit = launch('survivor', survivor_source)
    blocked = subprocess.run([heavy, 'touch', str(tmp/'over-budget')],
        env=dict(os.environ, HEAVY_RUN_RESERVE_MB='250', HEAVY_WAIT_MAX_S='0'),
        text=True, capture_output=True, timeout=10)
    assert blocked.returncode == 75 and 'slice' in blocked.stderr, blocked
    assert not (tmp/'over-budget').exists()
    print('slice: 16 + 250 MiB exceeds 256 MiB, second run waited (rc=75)', flush=True)
    victim, victim_unit = launch('victim', victim_source)
    sl = os.environ['HEAVY_SLICE']
    print(f'private slice: {sl}', flush=True)
    for label, unit in [('survivor', survivor_unit), ('victim', victim_unit)]:
        assert show(unit, 'Slice') == sl
        assert show(unit, 'MemoryMax') == str(64*1048576)
        cg = Path('/sys/fs/cgroup'+show(unit, 'ControlGroup'))
        assert (cg/'memory.max').read_text().strip() == str(64*1048576)
        assert (cg/'memory.swap.max').read_text().strip() == '0'
        assert 'populated 1' in (cg/'cgroup.events').read_text()
        print(f'{label}: {unit} MemoryMax=67108864 MemorySwapMax=0 populated=1', flush=True)
    assert show(sl, 'MemoryMax') == str(256*1048576)
    cg = Path('/sys/fs/cgroup'+show(sl, 'ControlGroup'))
    assert (cg/'memory.max').read_text().strip() == str(256*1048576)
    print('slice: runtime MemoryMax=268435456, two learned scopes overlap', flush=True)
    (tmp/'victim.allocate').touch()
    rc = victim.wait(timeout=20)
    assert rc == 137, (rc, (tmp/'victim.err').read_text())
    assert survivor.poll() is None
    assert 'populated 1' in Path('/sys/fs/cgroup'+show(survivor_unit, 'ControlGroup')+'/cgroup.events').read_text()
    # The slice's hierarchical counters see the child's OOM. Its own limit never fired.
    events = dict(line.split() for line in (cg/'memory.events').read_text().splitlines())
    local = dict(line.split() for line in (cg/'memory.events.local').read_text().splitlines())
    assert int(events['oom_kill']) >= 1 and local['max'] == '0', (events, local)
    print(f"victim: rc=137, subtree oom_kill={events['oom_kill']}, slice local max=0, survivor alive", flush=True)
    (tmp/'survivor.release').touch()
    assert survivor.wait(timeout=15) == 0
    rows = [json.loads(line) for line in (tmp/'runs.jsonl').read_text().splitlines()]
    assert sorted(row['rc'] for row in rows) == [0, 137]
    assert all(row['reserve_mb'] == 16 and row['effective_cap_mb'] == 64 for row in rows)
    units = subprocess.run(['systemctl', '--user', 'list-units', '--no-legend', '--plain', '--state=failed', f'heavy-{jobs[-1].pid}-*'],
                           capture_output=True, text=True, check=True).stdout
    assert not units.strip(), 'the killed run left a failed unit: ' + units
    print('survivor: rc=0, both log records verified, PASS', flush=True)
finally:
    for name in ('survivor', 'victim'):
        (tmp/(name+'.release')).touch()
    if any(proc.poll() is None for proc in jobs):
        subprocess.run(['systemctl', '--user', 'stop', os.environ['HEAVY_SLICE']], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for proc in jobs:
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.terminate()
            proc.wait(timeout=5)
    for handle in handles:
        handle.close()
PY
