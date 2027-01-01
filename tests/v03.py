"""Exercise the standalone wrapper with real flock and private fake cgroups."""

import fcntl
import hashlib
import json
import os
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(os.environ['TEST_ROOT'])
HEAVY = ROOT / 'heavy'

SYSTEMD = r'''#!/usr/bin/env python3
import os, pathlib, subprocess, sys, time
for fd in (7,8,9):
    assert not pathlib.Path('/proc/self/fd/'+str(fd)).exists(), 'coordination fd leaked'
a=sys.argv[1:]; unit=next(x.split('=',1)[1] for x in a if x.startswith('--unit='))
cmd=a[a.index('--')+1:]
if unit.endswith('-probe'): sys.exit(subprocess.call(cmd))
base=pathlib.Path(os.environ['TEST_USER_CG'])
sl=next((x.split('=',1)[1] for x in a if x.startswith('--slice=')), 'app.slice')
prefix=[]
for part in sl[:-6].split('-'):
    prefix.append(part); base=base/('-'.join(prefix)+'.slice')
cg=base/(unit+'.scope'); cg.mkdir(parents=True)
(cg/'cgroup.events').write_text('populated 1\n')
(cg/'memory.stat').write_text('anon '+os.environ.get('TEST_ANON_BYTES','0')+'\n')
(cg/'memory.peak').write_text('5242880\n')
with open(os.environ['SYSTEMD_CALLS'],'a') as f: f.write(' '.join(a)+'\n')
rc=subprocess.call(cmd)
if os.environ.get('TEST_LINGER') != '1':
    (cg/'cgroup.events').write_text('populated 0\n')
sys.exit(rc if rc>=0 else 128-rc)
'''
SYSTEMCTL = r'''#!/usr/bin/env python3
import os, sys
with open(os.environ['SYSTEMCTL_CALLS'],'a') as f: f.write(' '.join(sys.argv[1:])+'\n')
sys.exit(int(os.environ.get('TEST_SLICE_FAIL','0')))
'''
COMMAND = r'''import os, pathlib, sys, time
p=pathlib.Path(sys.argv[1]); p.with_suffix('.start').touch()
while not p.with_suffix('.release').exists(): time.sleep(.02)
if os.environ.get('TEST_SIGNAL'): os.kill(os.getpid(),int(os.environ['TEST_SIGNAL']))
sys.exit(int(os.environ.get('TEST_RC','0')))
'''


class Scheduler(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=os.environ['TEST_TMP'])
        self.p = Path(self.tmp.name)
        self.env = dict(os.environ)
        self.env.update(
            HEAVY_SYSFS_ROOT=str(self.p / 'sys'),
            HEAVY_SKIP_SYSTEMD='0',
            HEAVY_MEM_MAX='100M',
            HEAVY_RESERVE_MB='20',
            HEAVY_MIN_AVAIL_MB='0',
            HEAVY_MAX_RUNS='0',
            HEAVY_WAIT_MAX_S='12',
            HEAVY_LOCK=str(self.p / 'lock'),
            HEAVY_STATE_DIR=str(self.p / 'state'),
            HEAVY_RUNLOG=str(self.p / 'log'),
            HEAVY_MEMINFO=str(self.p / 'meminfo'),
            HEAVY_CONFIG='/dev/null',
            HEAVY_CGROUP_ROOT=str(self.p / 'cg'),
            SYSTEMD_CALLS=str(self.p / 'systemd.calls'),
            SYSTEMCTL_CALLS=str(self.p / 'systemctl.calls'),
        )
        self.user = (
            self.p / 'cg/user.slice' / f'user-{os.getuid()}.slice' / f'user@{os.getuid()}.service'
        )
        self.app = self.user / 'app.slice'
        self.app.mkdir(parents=True)
        (self.app / 'cgroup.controllers').write_text('cpu memory io\n')
        self.env['TEST_USER_CG'] = str(self.user)
        self.bin = self.p / 'bin'
        self.bin.mkdir()
        for name, src in [('systemd-run', SYSTEMD), ('systemctl', SYSTEMCTL)]:
            path = self.bin / name
            path.write_text(src)
            path.chmod(0o755)
        self.env['PATH'] = str(self.bin) + ':' + self.env['PATH']
        self.jobs = []
        self.memory(240)

    def tearDown(self):
        for proc in self.jobs:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        for proc in self.jobs:
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
        self.tmp.cleanup()

    def memory(self, avail, total=65536):
        # Rename prevents a reader seeing an empty/truncated fixture during a race.
        p = self.p / 'meminfo.new'
        p.write_text(f'MemTotal: {total * 1024} kB\nMemAvailable: {avail * 1024} kB\n')
        p.replace(self.p / 'meminfo')

    def run_heavy(self, *cmd, _cwd=None, **extra):
        env = self.env | extra
        return subprocess.run(
            [str(HEAVY), *cmd],
            env=env,
            cwd=_cwd or self.p,
            text=True,
            capture_output=True,
            timeout=20,
            check=False,
        )

    def launch(self, name, *, heavy=HEAVY, cmd=None, **extra):
        with (self.p / (name + '.err')).open('w') as err:
            proc = subprocess.Popen(
                [
                    *([str(heavy)] if heavy else []),
                    *(cmd or ['python3', '-c', COMMAND, str(self.p / name)]),
                ],
                env=self.env | extra,
                cwd=self.p,
                stdout=subprocess.DEVNULL,
                stderr=err,
                start_new_session=True,
            )
        self.jobs.append(proc)
        return proc

    def await_(self, predicate, timeout=8):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if predicate():
                return
            time.sleep(0.02)
        errors = '\n'.join(p.read_text() for p in self.p.glob('*.err'))
        self.fail('barrier timed out\n' + errors)

    def started(self, name):
        return (self.p / (name + '.start')).exists()

    def start(self, name, **extra):
        proc = self.launch(name, **extra)
        self.await_(lambda: self.started(name))
        return proc

    def release(self, name, proc, rc=0):
        (self.p / (name + '.release')).touch()
        self.assertEqual(proc.wait(timeout=15), rc)

    def entries(self):
        ledger = self.p / 'lock.runs'
        if not (ledger / 'lock').exists():
            return []
        with (ledger / 'lock').open() as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            return [(p, p.read_text()) for p in ledger.glob('*.run')]

    def entry(self, proc):
        return next(
            (p for p, text in self.entries() if text.splitlines()[0].split()[3] == str(proc.pid)), None
        )

    def waiting(self, name, proc, reason):
        self.await_(
            lambda: (
                any(
                    text.splitlines()[0].split()[3] == str(proc.pid)
                    and ' waiting ' in text.splitlines()[0]
                    for p, text in self.entries()
                )
                and reason in (self.p / (name + '.err')).read_text()
            )
        )
        self.assertFalse(self.started(name))

    def reserve(self, proc):
        status = json.loads(self.run_heavy('--status', '--json').stdout)
        return next(row['reserve_mb'] for row in status['running'] if row['pid'] == proc.pid)

    def learned(self, **extra):
        return {'HEAVY_ADMISSION': 'learned', 'HEAVY_MARGIN_MB': '40'} | extra

    def history(self, peaks):
        with (self.p / 'log').open('w') as f:
            for peak, secs in peaks:
                f.write(
                    json.dumps({'repo': self.p.name, 'kind': 'other', 'secs': secs, 'peak_mb': peak})
                    + '\n'
                )
            f.write('bad json\nnull\n')

    def test_learned_percentile_and_short_history(self):
        self.memory(50000)
        self.history([(n, 2) for n in [1000, 2000, 3000, 4000, 5000]] + [(99999, 1)] * 10)
        with (self.p / 'log').open('a') as log:
            for repo, kind in [('unrelated', 'other'), (self.p.name, 'build')]:
                for _ in range(10):
                    log.write(
                        json.dumps({'repo': repo, 'kind': kind, 'secs': 2, 'peak_mb': 9000}) + '\n'
                    )
        p = self.start('a', **self.learned(HEAVY_MEM_MAX='12000M'))
        self.assertEqual(self.reserve(p), 4400)
        calls = (self.p / 'systemd.calls').read_text()
        self.assertIn('MemoryMax=12000M', calls)
        self.assertIn('--slice=heavy.slice', calls)
        self.assertIn('--runtime heavy.slice MemoryMax=65496M', (self.p / 'systemctl.calls').read_text())
        self.release('a', p)

    def test_learned_clamps_thin_and_last_60(self):
        self.memory(50000)
        for peaks, cap, want in [
            ([(2, 2)] * 5, 12000, 2048),
            ([(20000, 2)] * 5, 3000, 3000),
            ([(100, 2)] * 4, 12000, 8192),
            ([], 100, 100),
            ([(40000, 2)] * 60 + [(3000, 2)] * 60, 12000, 3300),
        ]:
            self.history(peaks)
            p = self.start('a', **self.learned(HEAVY_MEM_MAX=f'{cap}M'))
            self.assertEqual(self.reserve(p), want)
            self.release('a', p)
            (self.p / 'a.start').unlink()
            (self.p / 'a.release').unlink()

    def test_unused_reserve_and_missing_anon(self):
        self.memory(240)
        p = self.start(
            'a', **self.learned(HEAVY_RUN_RESERVE_MB='100'), TEST_ANON_BYTES=str(50 * 1048576)
        )
        q = self.start('b', **self.learned(HEAVY_RUN_RESERVE_MB='150'))
        self.release('b', q)
        # No usage credit when stat cannot be read.
        unit = self.entry(p).read_text().splitlines()[0].split()[8]
        (self.user / 'heavy.slice' / (unit + '.scope') / 'memory.stat').unlink()
        q = self.launch('c', **self.learned(HEAVY_RUN_RESERVE_MB='150'))
        self.waiting('c', q, 'waiting for memory')
        self.release('a', p)
        self.await_(lambda: self.started('c'))
        self.release('c', q)

    def test_learned_solo_threshold_and_peer_margin(self):
        self.memory(90)
        opts = self.learned(
            HEAVY_MEM_MAX='300M',
            HEAVY_RUN_RESERVE_MB='30',
            HEAVY_MIN_AVAIL_MB='91',
            HEAVY_WAIT_MAX_S='0',
        )
        self.assertEqual(self.run_heavy('true', **opts).returncode, 75)
        self.memory(91)
        p = self.start('a', **opts)
        self.assertIn('MemoryMax=300M', (self.p / 'systemd.calls').read_text())
        # The same minimum applies only when alone. Here exactly 40 MB remains.
        b = opts | {'HEAVY_RUN_RESERVE_MB': '21'}
        result = self.run_heavy('true', **b)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.logs()[-1]['held_mb_at_start'], 30)
        self.memory(90)
        self.assertEqual(self.run_heavy('true', **b).returncode, 75)
        self.release('a', p)

    def test_mixed_reservations_both_orders(self):
        for first, second in [
            (self.learned(HEAVY_RUN_RESERVE_MB='200'), {}),
            ({}, self.learned(HEAVY_RUN_RESERVE_MB='110')),
        ]:
            p = self.start('a', **first)
            q = self.launch('b', **second)
            self.waiting('b', q, 'waiting for memory')
            self.release('a', p)
            self.await_(lambda: self.started('b'))
            self.release('b', q)
            for f in self.p.glob('*.start'):
                f.unlink()
            for f in self.p.glob('*.release'):
                f.unlink()

    def test_slice_failure_uses_full_cap(self):
        self.memory(219)
        p = self.start('a', **self.learned(HEAVY_RUN_RESERVE_MB='1'), TEST_SLICE_FAIL='1')
        self.assertIn('falling back to full', (self.p / 'a.err').read_text())
        self.assertEqual(self.reserve(p), 100)
        q = self.launch('b')
        self.waiting('b', q, 'waiting for memory')
        self.release('a', p)
        self.await_(lambda: self.started('b'))
        self.release('b', q)

    def policy(self, records, **extra):
        policy = self.bin / 'policy'
        policy.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
for fd in (7,8,9): assert not pathlib.Path('/proc/self/fd/'+str(fd)).exists()
pathlib.Path(os.environ['POLICY_SEEN']).write_text(json.dumps([os.getcwd(), sys.argv[1:], os.environ['HEAVY_NESTED']]))
print('policy notice',file=sys.stderr)
if os.environ.get('POLICY_CRASH'): os.kill(os.getpid(),9)
records=os.environ.get('POLICY_NESTED_RECORDS' if os.environ['HEAVY_NESTED']=='1' else 'POLICY_RECORDS','[]')
for s in json.loads(records): sys.stdout.buffer.write(s.encode()+b'\\0')
if os.environ.get('POLICY_TRAILING'): sys.stdout.buffer.write(b'bad')
sys.exit(int(os.environ.get('POLICY_RC','0')))
''')
        policy.chmod(0o755)
        return dict(
            HEAVY_POLICY=str(policy),
            POLICY_RECORDS=json.dumps(records),
            POLICY_SEEN=str(self.p / 'policy.seen'),
            **extra,
        )

    def test_policy_records_notices_and_arguments(self):
        options = self.learned(HEAVY_RUN_RESERVE_MB='70') | self.policy(
            [
                'kind=custom',
                'repo=shared',
                'reserve_mb=80',
                'mem_max=90M',
                'key=db',
                'key=port',
                'alone=1',
                'arg=python3',
                'arg=-c',
                'arg=import os; assert not os.path.exists("/proc/self/fd/8")',
            ]
        )
        r = self.run_heavy('original', 'argument with spaces', **options)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stderr.count('policy notice'), 1)
        self.assertEqual(
            json.loads((self.p / 'policy.seen').read_text()),
            [str(self.p), ['original', 'argument with spaces'], '0'],
        )
        self.assertIn('MemoryMax=90M', (self.p / 'systemd.calls').read_text())
        self.assertEqual(self.logs()[-1]['reserve_mb'], 70)
        # An alone policy remains capped and blocks disjoint work too.
        p = self.start('a', **self.policy(['alone=1', 'mem_max=90M']))
        text = self.entry(p).read_text()
        self.assertIn(' exclusive 90 ', text)
        q = self.launch('b')
        self.waiting('b', q, 'waiting for the lock')
        self.release('a', p)
        self.await_(lambda: self.started('b'))
        self.release('b', q)

    def test_policy_refusal_crash_unknown_and_bad_values(self):
        for records, extra, rc in [
            ([], {'POLICY_RC': '65'}, 65),
            ([], {'POLICY_RC': '7'}, 64),
            (['key=db'], {'POLICY_CRASH': '1'}, 64),
            (['mystery=x'], {}, 64),
            (['kind='], {}, 64),
            (['repo='], {}, 64),
            (['reserve_mb=08'], {}, 64),
            (['mem_max=1024'], {}, 64),
            (['mem_max=8200P'], {}, 64),
            (['key='], {}, 64),
            (['alone=0'], {}, 64),
            (['arg='], {}, 64),
            ([], {'POLICY_TRAILING': '1'}, 64),
        ]:
            with self.subTest(records=records, extra=extra):
                r = self.run_heavy('touch', str(self.p / 'forbidden'), **self.policy(records, **extra))
                self.assertEqual(r.returncode, rc, r.stderr)
                self.assertIn('policy notice', r.stderr)
                self.assertFalse((self.p / 'forbidden').exists())
                self.assertEqual(self.entries(), [])

    def test_policy_nested_rewrite_refusal_and_ignored_reservations(self):
        options = self.policy(
            ['kind=parent', 'key=parent'],
            POLICY_NESTED_RECORDS=json.dumps(
                [
                    'kind=child',
                    'repo=ignored',
                    'reserve_mb=1',
                    'mem_max=1M',
                    'key=parent',
                    'alone=1',
                    'arg=bash',
                    'arg=-c',
                    'arg=exit 17',
                ]
            ),
        )
        p = self.start('a', **options)
        r = self.run_heavy('original', HEAVY_RUN=str(self.entry(p)), **options)
        self.assertEqual(r.returncode, 17, r.stderr)
        self.assertIn('already inside', r.stderr)
        self.assertEqual(json.loads((self.p / 'policy.seen').read_text())[2], '1')
        self.assertEqual(len(self.entries()), 1)
        self.assertNotIn('MemoryMax=1M', (self.p / 'systemd.calls').read_text())
        r = self.run_heavy('true', HEAVY_RUN=str(self.entry(p)), **(options | {'POLICY_RC': '65'}))
        self.assertEqual(r.returncode, 65, r.stderr)
        self.release('a', p)

    def test_keys_conflict_disjoint_and_killed_waiter(self):
        # Embedded whitespace and newlines must survive the policy and ledger.
        key = 'database with\nnewline'
        p = self.start('a', **self.policy(['key=first', 'key=' + key, 'key=last']))
        q = self.launch('b', **self.policy(['key=' + key]))
        self.waiting('b', q, 'exclusive key')
        os.kill(q.pid, signal.SIGKILL)
        self.assertEqual(q.wait(timeout=3), -signal.SIGKILL)
        r = self.start('c', **self.policy(['key=independent']))
        self.release('c', r)
        self.release('a', p)
        r = self.start('d', **self.policy(['key=' + key]))
        self.release('d', r)

    def test_key_waiter_does_not_block_disjoint_work(self):
        p = self.start('a', **self.policy(['key=db']))
        q = self.launch('b', **self.policy(['key=db']))
        self.waiting('b', q, 'exclusive key')
        r = self.start('c', **self.policy(['key=port']))
        self.release('c', r)
        self.release('a', p)
        self.await_(lambda: self.started('b'))
        self.release('b', q)

    def test_orphan_keeps_keys_until_scope_empties(self):
        p = self.start('a', **self.learned(HEAVY_SLICE='heavy-lab.slice'), **self.policy(['key=db']))
        entry = self.entry(p)
        unit = entry.read_text().splitlines()[0].split()[8]
        os.kill(p.pid, signal.SIGKILL)
        self.assertEqual(p.wait(timeout=3), -signal.SIGKILL)
        q = self.launch('b', **self.policy(['key=db']))
        self.waiting('b', q, 'exclusive key')
        self.assertTrue(entry.exists())
        (self.p / 'a.release').touch()
        self.await_(
            lambda: (
                'populated 0'
                in (
                    self.user / 'heavy.slice/heavy-lab.slice' / (unit + '.scope') / 'cgroup.events'
                ).read_text()
            )
        )
        self.await_(lambda: self.started('b'))
        self.release('b', q)

    def pass_options(self, limit=40, wait=300):
        return {'HEAVY_PASS_MAX_MB': str(limit), 'HEAVY_PASS_WAIT_S': str(wait)}

    def blocked_head(self, **extra):
        p = self.start('owner', **extra)
        q = self.launch('head', HEAVY_MEM_MAX='300M')
        self.waiting('head', q, 'waiting for memory')
        return p, q

    def test_passing_allowed_and_oversize_fifo(self):
        p, q = self.blocked_head()
        medium = self.launch('medium', HEAVY_MEM_MAX='80M', **self.pass_options())
        self.waiting('medium', medium, 'waiting in line')
        r = self.start('small', HEAVY_MEM_MAX='30M', **self.pass_options())
        self.assertFalse(self.started('medium'))
        self.release('small', r)
        self.assertTrue(self.logs()[-1]['passed'])
        self.release('owner', p)
        self.await_(lambda: self.started('head'))
        self.assertFalse(self.started('medium'))
        self.release('head', q)
        self.await_(lambda: self.started('medium'))
        self.release('medium', medium)

    def test_passing_deadline_expires_from_head_first_memory_wait(self):
        p, q = self.blocked_head()
        # Both a disabled window and a positive expired window block passers.
        r = self.launch('small', HEAVY_MEM_MAX='30M', **self.pass_options(wait=0))
        self.waiting('small', r, 'waiting in line')
        time.sleep(2.1)  # Let a full poll elapse after the head reported its shortage.
        result = self.run_heavy(
            'true', HEAVY_MEM_MAX='30M', HEAVY_WAIT_MAX_S='0', **self.pass_options(wait=2)
        )
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertIn('waiting in line', result.stderr)
        self.release('owner', p)
        self.await_(lambda: self.started('head'))
        self.assertFalse(self.started('small'))
        self.release('head', q)
        self.await_(lambda: self.started('small'))
        self.release('small', r)

    def test_passer_rechecks_head_that_now_fits(self):
        p, q = self.blocked_head()
        os.kill(q.pid, signal.SIGSTOP)
        self.memory(1000)
        r = self.launch('small', HEAVY_MEM_MAX='30M', **self.pass_options())
        self.waiting('small', r, 'waiting in line')
        os.kill(q.pid, signal.SIGCONT)
        self.await_(lambda: self.started('head'))
        self.await_(lambda: self.started('small'))
        self.release('small', r)
        self.release('head', q)
        self.release('owner', p)

    def test_dead_head_does_not_lend_permission_to_slot_waiter(self):
        p, q = self.blocked_head()
        next_ = self.launch('next', HEAVY_MAX_RUNS='1')
        self.waiting('next', next_, 'waiting in line')
        os.kill(q.pid, signal.SIGKILL)
        q.wait(timeout=3)
        r = self.launch('small', HEAVY_MEM_MAX='30M', **self.pass_options())
        self.waiting('small', r, 'waiting in line')
        self.assertFalse(self.started('next'))
        self.release('owner', p)
        self.await_(lambda: self.started('next'))
        self.assertFalse(self.started('small'))
        self.release('next', next_)
        self.await_(lambda: self.started('small'))
        self.release('small', r)

    def race_passers(self, cap):
        names = [f's{i}' for i in range(5)]
        contenders = [
            self.launch(name, HEAVY_MEM_MAX=f'{cap}M', **self.pass_options(limit=cap)) for name in names
        ]
        # Every contender must either start or report waiting. Crashes cannot count.
        self.await_(
            lambda: all(
                self.started(name) or 'waiting in line' in (self.p / (name + '.err')).read_text()
                for name in names
            )
        )
        self.assertTrue(all(proc.poll() is None for proc in contenders))
        self.assertEqual(sum(self.started(name) for name in names), 1)
        status = json.loads(self.run_heavy('--status', '--json').stdout)
        running = {row['pid'] for row in status['running']}
        self.assertEqual(sum(proc.pid in running for proc in contenders), 1)

    def test_passers_racing_one_slot(self):
        self.blocked_head(HEAVY_MAX_RUNS='2')
        self.race_passers(30)

    def test_passers_racing_same_memory(self):
        self.memory(190)
        self.blocked_head()
        self.race_passers(60)

    def test_swap_and_load_gate(self):
        self.memory(1000)
        load = self.p / 'loadavg'
        load.write_text('2.00 1.0 1.0 1/2 3\n')
        p = self.start('a', HEAVY_MAX_LOAD='2', HEAVY_LOADAVG=str(load), HEAVY_SWAP_MAX='1M')
        self.assertIn('MemorySwapMax=1M', (self.p / 'systemd.calls').read_text())
        q = self.launch('b', HEAVY_MAX_LOAD='2', HEAVY_LOADAVG=str(load))
        self.waiting('b', q, 'waiting for load')
        load.write_text('1.99 1.0 1.0 1/2 3\n')
        self.await_(lambda: self.started('b'))
        self.release('b', q)
        self.release('a', p)

    def test_signal_reaps_scope_and_preserves_status(self):
        self.memory(1000)
        p = self.start('other')
        for name, enabled in [('off', '0'), ('on', '1')]:
            q = self.start(name, HEAVY_REAP_ON_SIGNAL=enabled, TEST_LINGER='1', TEST_SIGNAL='9')
            unit = self.entry(q).read_text().splitlines()[0].split()[8]
            self.release(name, q, 137)
            calls = (
                (self.p / 'systemctl.calls').read_text() if (self.p / 'systemctl.calls').exists() else ''
            )
            self.assertEqual(('stop ' + unit + '.scope') in calls, enabled == '1')
            self.assertIsNone(p.poll())
            self.assertTrue(self.entry(p).exists())
        self.release('other', p)

    def test_waiter_leaves_when_caller_killed_even_with_busy_mutex(self):
        p = self.start('owner', HEAVY_MAX_RUNS='1')
        parent_code = '''import os, pathlib, subprocess, sys, time
child=subprocess.Popen([sys.argv[1],'touch',sys.argv[2]])
pathlib.Path(sys.argv[3]).write_text(str(child.pid))
while True: time.sleep(.1)
'''
        parent = self.launch(
            'parent',
            heavy=None,
            cmd=[
                'python3',
                '-c',
                parent_code,
                str(HEAVY),
                str(self.p / 'forbidden'),
                str(self.p / 'waiter.pid'),
            ],
        )
        self.await_(lambda: (self.p / 'waiter.pid').exists())
        pid = int((self.p / 'waiter.pid').read_text())
        self.await_(
            lambda: any(
                text.splitlines()[0].split()[3] == str(pid) and ' waiting ' in text.splitlines()[0]
                for _, text in self.entries()
            )
        )
        with (self.p / 'lock.runs/lock').open() as mutex:
            fcntl.flock(mutex, fcntl.LOCK_EX)
            os.kill(parent.pid, signal.SIGKILL)
            parent.wait(timeout=3)

            # We hold the mutex throughout: checking parent death must interrupt a long wait.
            def exited():
                stat = Path(f'/proc/{pid}/stat')
                return not stat.exists() or stat.read_text().split(') ', 1)[1].startswith('Z ')

            self.await_(exited, timeout=5)
        self.release('owner', p)
        self.assertFalse((self.p / 'forbidden').exists())
        self.assertFalse(any(text.splitlines()[0].split()[3] == str(pid) for _, text in self.entries()))

    def test_runs_when_caller_is_outside_the_pid_namespace(self):
        # A container's first process has parent pid 0 and no caller to watch.
        prefix = [os.environ['TEST_UNSHARE'], '-rpf', '--mount-proc']
        if subprocess.run(prefix + ['true'], capture_output=True).returncode:
            self.skipTest('user namespaces unavailable')
        env = dict(self.env, HEAVY_SKIP_SYSTEMD='1')
        r = subprocess.run(prefix + [str(HEAVY), 'echo', 'ran'], env=env, capture_output=True, text=True)
        self.assertEqual((r.returncode, r.stdout), (0, 'ran\n'), r.stderr)

    def test_old_holder_rewrite_does_not_expose_policy_keys(self):
        p = self.start('a', **self.policy(['key=private-db-label']))
        q = self.start('b', heavy=ROOT / 'tests/fixtures/heavy-0.2.1')
        holder = (self.p / 'lock.holder').read_text()
        self.assertIn(f'pid {p.pid} ', holder)
        self.assertIn(f'pid {q.pid} ', holder)
        self.assertNotIn('private-db-label', holder)
        self.release('b', q)
        self.release('a', p)

    def test_real_021_fixture_mixed_orders_no_overcommit_or_fifo_loss(self):
        old = ROOT / 'tests/fixtures/heavy-0.2.1'
        # Shallow clones also run the real fixture, verified against the tagged bytes.
        self.assertEqual(
            hashlib.sha256(old.read_bytes()).hexdigest(),
            'bba4fa4c90966b036928de7e58fb6408c9015b6f34dd890c084347f69c3385a2',
        )
        original = subprocess.run(
            ['git', '-C', str(ROOT), 'show', 'v0.2.1:heavy'], capture_output=True, check=False
        )
        if original.returncode == 0:
            self.assertEqual(old.read_bytes(), original.stdout)
        self.memory(219)
        for first, second in [(old, HEAVY), (HEAVY, old)]:
            p = self.start(
                'a',
                heavy=first,
                **(
                    self.learned(HEAVY_RUN_RESERVE_MB='1', HEAVY_MARGIN_MB='20')
                    if first == HEAVY
                    else {}
                ),
            )
            owned = self.entry(p)
            q = self.launch(
                'b',
                heavy=second,
                **(
                    self.learned(HEAVY_RUN_RESERVE_MB='100', HEAVY_MARGIN_MB='20')
                    if second == HEAVY
                    else {}
                ),
            )
            self.waiting('b', q, 'waiting for memory')
            self.assertTrue(owned.exists())
            r = self.launch('c', heavy=first, HEAVY_MEM_MAX='10M')
            self.waiting('c', r, 'waiting in line')
            self.assertTrue(owned.exists())
            self.release('a', p)
            self.await_(lambda: self.started('b'))
            self.await_(lambda: self.started('c'))
            self.assertIn(' running ', self.entry(q).read_text().splitlines()[0])
            self.release('c', r)
            self.release('b', q)
            for f in self.p.glob('*.start'):
                f.unlink()
            for f in self.p.glob('*.release'):
                f.unlink()

    def logs(self):
        return [
            json.loads(line)
            for line in (self.p / 'log').read_text().splitlines()
            if line.startswith('{')
        ]

    def test_log_samples_note_and_optional_kernel_fields(self):
        thermal = self.p / 'sys/class/thermal/thermal_zone0'
        thermal.mkdir(parents=True)
        (thermal / 'temp').write_text('40000\n')
        throttle = self.p / 'sys/devices/system/cpu/cpu0/thermal_throttle'
        throttle.mkdir(parents=True)
        (throttle / 'core_throttle_total_time_ms').write_text('100\n')
        p = self.start('a', HEAVY_SYSFS_ROOT=str(self.p / 'sys'))
        self.memory(120)
        (thermal / 'temp').write_text('55500\n')
        (throttle / 'core_throttle_total_time_ms').write_text('125\n')
        self.await_(
            lambda: any(
                x.read_text().startswith('120 55500 25') for x in (self.p / 'state').glob('*.metrics')
            )
        )
        self.memory(230)
        (thermal / 'temp').write_text('35000\n')
        self.release('a', p)
        row = self.logs()[-1]
        self.assertEqual((row['min_avail_mb'], row['max_temp_c'], row['throttled_ms']), (120, 55.5, 25))
        self.assertEqual(
            (row['kind'], row['repo'], row['reserve_mb'], row['passed']),
            ('other', self.p.name, 100, False),
        )
        self.assertIsNone(row['tree'])
        self.assertNotIn('cmd', row)
        self.assertNotIn('note', row)
        r = self.run_heavy(
            'bash',
            '-c',
            'printf \'{"checked":3}\\n\' > "$HEAVY_NOTE_FILE"; exit 23',
            HEAVY_SYSFS_ROOT=str(self.p / 'missing'),
        )
        self.assertEqual(r.returncode, 23, r.stderr)
        row = self.logs()[-1]
        self.assertEqual(row['note'], {'checked': 3})
        self.assertIsNone(row['max_temp_c'])
        self.assertIsNone(row['throttled_ms'])
        for note in ['bad json', '[]', '{}\n{}']:
            r = self.run_heavy('bash', '-c', 'printf "%s" "$1" > "$HEAVY_NOTE_FILE"; exit 23', '_', note)
            self.assertEqual(r.returncode, 23, r.stderr)
            self.assertNotIn('note', self.logs()[-1])

    def test_note_pipe_does_not_block_and_large_object_survives(self):
        r = self.run_heavy('bash', '-c', 'mkfifo "$HEAVY_NOTE_FILE"; exit 23')
        self.assertEqual(r.returncode, 23, r.stderr)
        self.assertNotIn('note', self.logs()[-1])
        r = self.run_heavy(
            'python3',
            '-c',
            """import os,json
with open(os.environ['HEAVY_NOTE_FILE'],'w') as f:
    json.dump({'large':'v'*150000},f)
""",
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(self.logs()[-1]['note']['large']), 150000)

    def test_tree_fingerprint_and_common_repo_for_worktrees(self):
        repo = self.p / 'project'
        repo.mkdir()

        def git(*args):
            return subprocess.check_output(
                ['git', '-C', str(repo), *args], env=self.env, stderr=subprocess.DEVNULL
            )

        git('init', '-q', '-b', 'main')
        (repo / 'tracked').write_text('base\n')
        git('add', '.')
        git('commit', '-qm', 'initial')

        def run(cwd=repo):
            r = self.run_heavy('true', _cwd=cwd)
            self.assertEqual(r.returncode, 0, r.stderr)
            return self.logs()[-1]

        first = run()
        self.assertRegex(first['tree'], r'^[a-f0-9]{12}$')
        self.assertEqual(first['repo'], 'project')
        self.assertEqual(run()['tree'], first['tree'])
        (repo / 'tracked').write_text('changed\n')
        changed = run()['tree']
        self.assertNotEqual(changed, first['tree'])
        subdir = repo / 'subdir'
        subdir.mkdir()
        self.assertEqual(run(subdir)['tree'], changed)
        (repo / 'untracked').write_text('new')
        untracked = run()['tree']
        self.assertNotEqual(untracked, changed)
        self.assertEqual(run(subdir)['tree'], untracked)
        os.utime(repo / 'untracked', ns=(1000000000, 2000000000))
        self.assertNotEqual(run()['tree'], untracked)
        git('worktree', 'add', '-q', '-b', 'branch', str(self.p / 'worktree'))
        self.assertEqual(run(self.p / 'worktree')['repo'], 'project')
        (repo / 'tracked').write_text('different head\n')
        git('add', '.')
        git('commit', '-qm', 'next')
        self.assertNotEqual(run()['tree'], first['tree'])

    def test_classifier_policy_log_and_sensor_failure_preserve_status(self):
        for kind, word in [
            ('integration', 'integration'),
            ('test', 'pytest'),
            ('lint', 'lint'),
            ('typecheck', 'tsc'),
            ('install', 'ci'),
            ('build', 'make'),
            ('other', 'arbitrary'),
        ]:
            r = self.run_heavy('true', word)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(self.logs()[-1]['kind'], kind)
        r = self.run_heavy(
            'true',
            **(
                self.learned()
                | self.policy(['kind=custom', 'repo=shared', 'reserve_mb=80', 'mem_max=90M'])
            ),
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        row = self.logs()[-1]
        self.assertEqual(
            (row['kind'], row['repo'], row['reserve_mb'], row['effective_cap_mb']),
            ('custom', 'shared', 80, 90),
        )
        # Remove the sensor input only after the command has started.
        r = self.run_heavy('bash', '-c', 'printf "broken\\n" > "$HEAVY_MEMINFO"; exit 23')
        self.assertEqual(r.returncode, 23, r.stderr)
        self.assertEqual(self.logs()[-1]['rc'], 23)

    def test_status_empty_running_waiting_and_bad_entries(self):
        empty = self.run_heavy('--status', '--json')
        self.assertEqual(empty.returncode, 0, empty.stderr)
        self.assertEqual(json.loads(empty.stdout), {'version': 1, 'running': [], 'waiting': []})
        self.assertIn('No running', self.run_heavy('--status').stdout)
        self.assertFalse((self.p / 'systemd.calls').exists())
        p = self.start('a', **self.policy(['repo=one', 'kind=build', 'key=db']))
        q = self.launch('b', **self.policy(['repo=two', 'kind=test', 'key=db']))
        self.waiting('b', q, 'exclusive key')
        bad = self.p / 'lock.runs/900-99999-bad.run'
        bad.write_text('not a run\n')
        result = self.run_heavy('--status', '--json')
        self.assertEqual(result.returncode, 0, result.stderr)
        status = json.loads(result.stdout)
        self.assertEqual(len(status['running']), 1)
        self.assertEqual(len(status['waiting']), 1)
        row = status['running'][0]
        self.assertEqual((row['repo'], row['kind'], row['reserve_mb']), ('one', 'build', 100))
        self.assertIsInstance(row['age_s'], int)
        row = status['waiting'][0]
        self.assertEqual((row['repo'], row['kind'], row['reason']), ('two', 'test', 'key'))
        self.assertFalse(bad.exists())
        text = self.run_heavy('--status')
        self.assertEqual(text.returncode, 0, text.stderr)
        self.assertIn('reserve (MB)', text.stdout)
        self.assertIn('one', text.stdout)
        self.assertIn('key', text.stdout)
        self.release('a', p)
        self.await_(lambda: self.started('b'))
        self.release('b', q)

    def test_summary_empty_bad_history_aliases_percentiles_heat_repeats(self):
        empty = self.run_heavy('--summary', '--json')
        self.assertEqual(empty.returncode, 0, empty.stderr)
        data = json.loads(empty.stdout)
        self.assertEqual(
            data,
            {
                'version': 1,
                'days': 7,
                'kinds': [],
                'heat': {'max_temp_c': None, 'throttled_ms': None},
                'repeats': [],
            },
        )
        self.assertIn('heat:', self.run_heavy('--summary').stdout)
        ts = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
        rows = [
            dict(
                ts=ts,
                kind='build',
                repo='one',
                tree='abc123',
                rc=137 if i == 4 else 0,
                secs=(i + 1) * 2,
                peak_mb=(i + 1) * 10 if i < 4 else None,
                reserve_mb=25,
                max_temp_c=60 + i * 5,
                throttled_ms=i,
                **{['wait_secs', 'wait_s', 'waited_s', 'wait_secs', 'wait_secs'][i]: i * 10},
            )
            for i in range(5)
        ]
        with (self.p / 'log').open('w') as f:
            for row in rows:
                f.write(json.dumps(row) + '\n')
            f.write('broken\nnull\n[]\n{"secs":"bad","rc":0}\n')
            f.write(json.dumps({'ts': '2000-01-01T00:00:00Z', 'secs': 1, 'rc': 0}) + '\n')
        r = self.run_heavy('--summary', '7', '--json')
        self.assertEqual(r.returncode, 0, r.stderr)
        data = json.loads(r.stdout)
        self.assertEqual(
            data['kinds'],
            [
                {
                    'kind': 'build',
                    'runs': 5,
                    'wait_s': {'p50': 20, 'p95': 40, 'total': 100},
                    'duration_s': {'p50': 6},
                    'peak_mb': {'p95': 40},
                    'over_reserve': 2,
                    'rc137': 1,
                }
            ],
        )
        self.assertEqual(data['heat'], {'max_temp_c': 80, 'throttled_ms': 10})
        self.assertEqual(
            data['repeats'],
            [{'repo': 'one', 'kind': 'build', 'tree': 'abc123', 'successful_runs': 4, 'repeats': 3}],
        )
        text = self.run_heavy('--summary', '7')
        self.assertEqual(text.returncode, 0, text.stderr)
        self.assertIn('20/40/100', text.stdout)
        self.assertIn('repeat: one build abc123: 3', text.stdout)
        r = self.run_heavy('--summary', '0', '--json')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sum(x['runs'] for x in json.loads(r.stdout)['kinds']), 6)
        (self.p / 'log').write_text('invalid\nnull\n[]\n{}\n')
        for cmd in [('--summary',), ('--summary', '--json'), ('--status',), ('--status', '--json')]:
            self.assertEqual(self.run_heavy(*cmd).returncode, 0, cmd)

    def test_new_settings_sources_validation_help_and_report_arguments(self):
        for key, bad in [
            ('admission', 'maybe'),
            ('margin_mb', '08'),
            ('total_max', '1024'),
            ('slice', '../bad.slice'),
            ('policy', 'relative'),
            ('pass_max_mb', '-1'),
            ('pass_wait_s', 'abc'),
            ('swap_max', '1m'),
            ('max_load', 'abc'),
            ('reap_on_signal', 'yes'),
        ]:
            name = 'HEAVY_' + key.upper()
            r = self.run_heavy('true', **{name: bad})
            self.assertEqual(r.returncode, 64, (key, r.stderr))
            self.assertIn(name, r.stderr)
            cfg = self.p / 'config'
            cfg.write_text(f'{key}={bad}\n')
            r = self.run_heavy('true', HEAVY_CONFIG=str(cfg))
            self.assertEqual(r.returncode, 64, (key, r.stderr))
            self.assertIn(str(cfg) + ':1', r.stderr)
        for cmd in [
            ('--status', '3'),
            ('--summary', '-1'),
            ('--summary', '08'),
            ('--summary', '1', '2'),
            ('--status', '--json', '--json'),
        ]:
            self.assertEqual(self.run_heavy(*cmd).returncode, 64, cmd)
        r = self.run_heavy('--help')
        self.assertEqual(r.returncode, 0, r.stderr)
        for name in [
            'ADMISSION',
            'MARGIN_MB',
            'TOTAL_MAX',
            'SLICE',
            'POLICY',
            'PASS_MAX_MB',
            'PASS_WAIT_S',
            'SWAP_MAX',
            'MAX_LOAD',
            'REAP_ON_SIGNAL',
            'RUN_RESERVE_MB',
            'NOTE_FILE',
        ]:
            self.assertIn('HEAVY_' + name, r.stdout)
        self.assertIn('--status', r.stdout)
        self.assertIn('--summary', r.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
