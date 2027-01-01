"""Exercise the standalone wrapper with real flock and private fake cgroups."""

import fcntl
import hashlib
import json
import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

ROOT = Path(os.environ['TEST_ROOT'])
HEAVY = ROOT / 'heavy'

SYSTEMD = r'''#!/usr/bin/env python3
import os, pathlib, re, subprocess, sys, time
for fd in (7,8,9):
    assert not pathlib.Path('/proc/self/fd/'+str(fd)).exists(), 'coordination fd leaked'
a=sys.argv[1:]; cmd=[]
if '--' in a: cmd=a[a.index('--')+1:]; a=a[:a.index('--')]
literal='--expand-environment=no' in a
# Before version 254 the option is unknown and a scope never expands arguments.
old=os.environ.get('TEST_OLD_SYSTEMD')
if old and literal: sys.exit(1)
if '--version' in a:
    if os.environ.get('TEST_VERSION_HANG'):
        print('systemd 25',end='',flush=True); subprocess.call(['sleep','19'])
    print('systemd '+('252 (252.1)' if old else '262 (262.2)')); sys.exit(0)
unit=next(x.split('=',1)[1] for x in a if x.startswith('--unit='))
if unit.endswith('-probe'):
    with open(os.environ['SYSTEMD_CALLS']+'.probes','a') as f: f.write(' '.join(a)+'\n')
    if os.environ.get('TEST_PROBE_HANG'): subprocess.call(['sleep','19'])
    if os.environ.get('TEST_PROBE_FAIL_ONCE') and not os.path.exists('probe-failed'):
        open('probe-failed','w').close(); sys.exit(1)
    sys.exit(subprocess.call(cmd))
if not old and not literal:
    words=[]
    for word in cmd:
        if re.fullmatch(r'\$[A-Za-z_]\w*',word): words+=os.environ.get(word[1:],'').split()
        else: words.append(re.sub(r'\$\$|\$\{(\w+)\}',lambda m: os.environ.get(m[1],'') if m[1] else '$',word))
    cmd=words
base=pathlib.Path(os.environ['TEST_USER_CG'])
sl=next((x.split('=',1)[1] for x in a if x.startswith('--slice=')), 'app.slice')
prefix=[]
for part in sl[:-6].split('-'):
    prefix.append(part); base=base/('-'.join(prefix)+'.slice')
cg=base/(unit+'.scope'); cg.mkdir(parents=True)
(cg/'cgroup.events').write_text('populated 1\n')
(cg/'memory.stat').write_text('anon '+os.environ.get('TEST_ANON_BYTES','0')+'\n')
if sl!='app.slice':
    anon=sum(int(stat.read_text().split()[1]) for stat in base.glob('*.scope/memory.stat')
             if stat.is_file() and (stat.parent/'cgroup.events').read_text().strip()=='populated 1')
    (base/'memory.stat').write_text('anon '+str(anon)+'\n')
(cg/'memory.peak').write_text('5242880\n')
(cg/'memory.max').write_text(os.environ.get('TEST_SCOPE_MAX','104857600')+'\n')
with open(os.environ['SYSTEMD_CALLS'],'a') as f: f.write(' '.join([*a,'--',*cmd])+'\n')
rc=subprocess.call(cmd)
if os.environ.get('TEST_LINGER') != '1':
    (cg/'cgroup.events').write_text('populated 0\n')
sys.exit(rc if rc>=0 else 128-rc)
'''
SYSTEMCTL = r'''#!/usr/bin/env python3
import os, sys
with open(os.environ['SYSTEMCTL_CALLS'],'a') as f: f.write(' '.join(sys.argv[1:])+'\n')
if os.environ.get('TEST_SLICE_FAIL'): sys.exit(1)
if os.environ.get('TEST_SLOW_ACTION') in sys.argv:
    import time
    time.sleep(6)
if os.environ.get('TEST_HOLD_PREP') and 'set-property' in sys.argv:
    import time
    open('preparing','w').close()
    while not os.path.exists('prepared'): time.sleep(.02)
if 'set-property' in sys.argv:
    import pathlib
    base=pathlib.Path(os.environ['TEST_USER_CG'])
    mode=os.environ.get('TEST_BAD_SLICE')
    prefix=[]
    for part in sys.argv[-2][:-6].split('-'):
        prefix.append(part); base=base/('-'.join(prefix)+'.slice')
        base.mkdir(exist_ok=True)
        (base/'memory.max').write_text(('33554432' if mode=='ancestor' else 'max')+'\n')
        (base/'cgroup.controllers').write_text(('cpu' if mode=='disabled' else 'cpu memory')+'\n')
    if mode!='max':
        (base/'memory.max').write_text(str(int(sys.argv[-1].split('=')[1][:-1])*1048576)+'\n')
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
        for ancestor in (self.user, self.user.parent, self.user.parent.parent):
            (ancestor / 'memory.max').write_text('max\n')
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

    def last_run(self):
        return json.loads((self.p / 'log').read_text().splitlines()[-1])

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

    def test_scope_passes_arguments_unchanged(self):
        args = ['a$$b', '${VALUE}', '$VALUE', '$UNSET', 'x${UNSET}y', '', 'two words', '%n']
        code = 'import json,sys; print(json.dumps(sys.argv[1:]))'
        for extra in ({}, {'TEST_OLD_SYSTEMD': '1'}, self.learned()):
            with self.subTest(extra=extra):
                result = self.run_heavy('python3', '-c', code, *args, VALUE='outer value', **extra)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout), args)
                self.assertNotEqual(self.last_run()['cap'], 'none')

    def test_failed_probe_never_drops_literal_arguments(self):
        for extra in ({}, {'TEST_VERSION_HANG': '1'}):
            with self.subTest(extra=extra):
                (self.p / 'probe-failed').unlink(missing_ok=True)
                start = time.monotonic()
                result = self.run_heavy('printf', '%s', 'a$$b', TEST_PROBE_FAIL_ONCE='1', **extra)
                self.assertEqual((result.returncode, result.stdout), (0, 'a$$b'), result.stderr)
                self.assertLess(time.monotonic() - start, 10)
                self.assertEqual(self.last_run()['cap'], 'none')

    def test_stalled_probe_releases_input(self):
        producer = subprocess.Popen(['yes'], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.addCleanup(producer.kill)
        start = time.monotonic()
        subprocess.run(
            [str(HEAVY), 'true'],
            env=self.env | {'TEST_PROBE_HANG': '1'},
            cwd=self.p,
            stdin=producer.stdout,
            capture_output=True,
            timeout=20,
            check=True,
        )
        producer.stdout.close()
        producer.wait(timeout=5)
        self.assertLess(time.monotonic() - start, 15)

    def test_stalled_probe_runs_uncapped(self):
        start = time.monotonic()
        result = self.run_heavy('printf', 'ran', TEST_PROBE_HANG='1')
        self.assertEqual((result.returncode, result.stdout), (0, 'ran'), result.stderr)
        self.assertLess(time.monotonic() - start, 15)
        self.assertIn('did not answer within 10 s; running uncapped', result.stderr)
        self.assertEqual(self.last_run()['cap'], 'none')
        # A timeout says nothing about the option, so there is no second wait.
        self.assertEqual(len((self.p / 'systemd.calls.probes').read_text().splitlines()), 1)

    def test_require_cap_refuses_uncapped_runs(self):
        need = {'HEAVY_REQUIRE_CAP': 'true'}
        for extra in (
            {'HEAVY_SKIP_SYSTEMD': '1'},
            {'TEST_PROBE_HANG': '1'},
            {'TEST_PROBE_FAIL_ONCE': '1'},
        ):
            with self.subTest(extra=extra):
                result = self.run_heavy('touch', 'ran', **need, **extra)
                self.assertEqual(result.returncode, 69, result.stderr)
                self.assertIn('require_cap is set', result.stderr)
                self.assertFalse((self.p / 'ran').exists())
                self.assertEqual(self.entries(), [])
        # A capped run, and a run nested in it, start as usual.
        result = self.run_heavy(str(HEAVY), 'touch', 'ran', **need)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.p / 'ran').exists())
        # A nested run cannot be capped when the outer run is not.
        nested = ['env', 'HEAVY_REQUIRE_CAP=1', str(HEAVY), 'touch', 'nested']
        result = self.run_heavy(*nested, HEAVY_SKIP_SYSTEMD='1')
        self.assertEqual(result.returncode, 69, result.stderr)
        self.assertFalse((self.p / 'nested').exists())
        # Nor when the outer scope has no limit of its own.
        result = self.run_heavy(*nested, TEST_SCOPE_MAX='max')
        self.assertEqual(result.returncode, 69, result.stderr)
        self.assertFalse((self.p / 'nested').exists())
        # Delegation can disappear while a run waits in line.
        self.memory(200)
        first = self.start('first')
        second = self.launch('second', **need)
        self.waiting('second', second, 'waiting for memory')
        (self.app / 'cgroup.controllers').write_text('cpu io\n')
        self.release('first', first)
        self.assertEqual(second.wait(timeout=15), 69)
        self.assertFalse(self.started('second'))
        self.assertEqual(self.entries(), [])
        # A scope without the memory controller has no cap either.
        (self.app / 'cgroup.controllers').write_text('cpu io\n')
        result = self.run_heavy('touch', 'nested', **need)
        self.assertEqual(result.returncode, 69, result.stderr)
        self.assertFalse((self.p / 'nested').exists())
        self.assertEqual(self.run_heavy('touch', 'nested').returncode, 0)

    def test_commands_that_cannot_start(self):
        for name, text, mode in [
            ('no-interpreter', '#!/no/such/interpreter\n', 0o755),
            ('not-executable', '', 0o644),
        ]:
            (self.p / name).write_text(text)
            (self.p / name).chmod(mode)
        (self.p / 'directory').mkdir()
        # The lookup only explains a failed launch. It never prevents one.
        result = self.run_heavy('python3', '-c', 'print(7)', EXECIGNORE='*/python3')
        self.assertEqual((result.returncode, result.stdout), (0, '7\n'), result.stderr)
        for skip in '01':
            for command, rc in [
                ('no-such-command', 127),
                (str(self.p / 'missing'), 127),
                ('NAME=value', 127),
                ('directory', 126),
                (str(self.p / 'not-executable'), 126),
            ]:
                with self.subTest(skip=skip, command=command):
                    result = self.run_heavy(command, HEAVY_SKIP_SYSTEMD=skip)
                    self.assertEqual(result.returncode, rc, result.stderr)
                    self.assertEqual(self.last_run()['rc'], rc)
            # Only systemd-run sees this failure, after the lookup succeeded.
            result = self.run_heavy(str(self.p / 'no-interpreter'), HEAVY_SKIP_SYSTEMD=skip)
            # Bash 5.3 reports 126 here and older versions 127.
            self.assertIn(result.returncode, (1,) if skip == '0' else (126, 127), result.stderr)
            self.assertEqual(self.last_run()['cap'] == 'none', skip == '1')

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
        self.assertIn('MemoryMax=71M', (self.p / 'systemd.calls').read_text())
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
        self.assertNotIn('--slice=', (self.p / 'systemd.calls').read_text())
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
        q = self.launch('head', HEAVY_MEM_MAX='300M', **self.pass_options(limit=60))
        self.waiting('head', q, 'waiting for memory')
        return p, q

    def test_head_size_controls_passing(self):
        self.start('a')
        q = self.launch('head', HEAVY_MEM_MAX='300M', **self.pass_options(limit=10))
        self.waiting('head', q, 'waiting for memory')
        r = self.run_heavy('true', HEAVY_WAIT_MAX_S='0', HEAVY_MEM_MAX='20M', **self.pass_options())
        self.assertEqual(r.returncode, 75, r.stderr)

    def test_dead_head_cannot_lend_its_window(self):
        p, q = self.blocked_head()
        nxt = self.launch('next', HEAVY_MEM_MAX='300M', **self.pass_options())
        self.waiting('next', nxt, 'waiting in line')
        nxt.send_signal(signal.SIGSTOP)
        q.kill()
        q.wait()
        try:
            r = self.run_heavy('true', HEAVY_WAIT_MAX_S='0', HEAVY_MEM_MAX='20M', **self.pass_options())
            self.assertEqual(r.returncode, 75, r.stderr)
        finally:
            nxt.send_signal(signal.SIGCONT)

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

    def test_head_can_disable_passing(self):
        self.start('owner')
        q = self.launch('head', HEAVY_MEM_MAX='300M', **self.pass_options(wait=0))
        self.waiting('head', q, 'waiting for memory')
        r = self.run_heavy('true', HEAVY_MEM_MAX='30M', HEAVY_WAIT_MAX_S='0', **self.pass_options())
        self.assertEqual(r.returncode, 75, r.stderr)
        self.assertIn('waiting in line', r.stderr)

    def test_passing_deadline_expires_from_head_first_memory_wait(self):
        p = self.start('owner')
        q = self.launch('head', HEAVY_MEM_MAX='300M', **self.pass_options(wait=1))
        self.waiting('head', q, 'waiting for memory')
        time.sleep(1.2)
        r = self.launch('small', HEAVY_MEM_MAX='30M', **self.pass_options(wait=300))
        self.waiting('small', r, 'waiting in line')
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
        first = self.launch(names[0], HEAVY_MEM_MAX=f'{cap}M', **self.pass_options(limit=cap))
        self.waiting(names[0], first, 'waiting in line')
        first.send_signal(signal.SIGSTOP)
        self.memory(190 if cap == 60 else 240)
        contenders = [first] + [
            self.launch(name, HEAVY_MEM_MAX=f'{cap}M', **self.pass_options(limit=cap))
            for name in names[1:]
        ]
        try:
            for name, proc in zip(names[1:], contenders[1:]):
                self.waiting(name, proc, 'waiting in line')
        finally:
            first.send_signal(signal.SIGCONT)
        self.await_(lambda: self.started(names[0]))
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
        time.sleep(2.5)
        self.assertEqual([n for n in names if self.started(n)], [names[0]])
        self.assertTrue(all(proc.poll() is None for proc in contenders))

    def test_passers_racing_one_slot(self):
        self.memory(125)
        self.blocked_head(HEAVY_MAX_RUNS='2')
        self.race_passers(30)

    def test_passers_racing_same_memory(self):
        self.memory(125)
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
        self.env['HEAVY_WATCH_CALLER'] = '1'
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
        env = dict(self.env, HEAVY_SKIP_SYSTEMD='1', HEAVY_WATCH_CALLER='1')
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
        p = self.start('a', HEAVY_LOG_HEAT='1', HEAVY_SYSFS_ROOT=str(self.p / 'sys'))
        self.memory(120)
        (thermal / 'temp').write_text('55500\n')
        (throttle / 'core_throttle_total_time_ms').write_text('125\n')
        # The memory sample updates every second. Heat stays at its initial
        # reading until the tenth tick.
        self.await_(
            lambda: any(x.read_text().startswith('120 ') for x in (self.p / 'state').rglob('*.metrics')),
            timeout=4,
        )
        self.assertTrue(
            any(x.read_text().startswith('120 40000 0') for x in (self.p / 'state').rglob('*.metrics'))
        )
        self.await_(
            lambda: any(
                x.read_text().startswith('120 55500 25') for x in (self.p / 'state').rglob('*.metrics')
            ),
            timeout=13,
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

    def test_note_pipe_and_oversized_note_are_ignored(self):
        r = self.run_heavy('bash', '-c', 'rm -f "$HEAVY_NOTE_FILE"; mkfifo "$HEAVY_NOTE_FILE"; exit 23')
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
        self.assertNotIn('note', self.logs()[-1])
        self.assertIn('16 KB', r.stderr)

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
            r = self.run_heavy('true', _cwd=cwd, HEAVY_LOG_TREE='1')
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
        broken = self.run_heavy('bash', '-c', 'exit 23', HEAVY_RUNLOG=str(self.p))
        self.assertEqual(broken.returncode, 23)
        self.assertIn('could not write run log', broken.stderr)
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
            [
                {
                    'repo': 'one',
                    'kind': 'build',
                    'tree': 'abc123',
                    'prog': None,
                    'successful_runs': 4,
                    'repeats': 3,
                }
            ],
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
            ('require_cap', 'yes'),
            ('feedback_to', 'github'),
            ('log_tree', 'yes'),
            ('log_heat', 'yes'),
            ('watch_caller', 'yes'),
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
            'LOG_TREE',
            'LOG_HEAT',
            'WATCH_CALLER',
            'RUN_RESERVE_MB',
            'NOTE_FILE',
        ]:
            self.assertIn('HEAVY_' + name, r.stdout)
        self.assertIn('--status', r.stdout)
        self.assertIn('--summary', r.stdout)

    def test_signals_preserve_running_claims(self):
        for sig in ('HUP', 'QUIT', 'PIPE', 'USR1', 'USR2', 'TERM', 'INT'):
            with self.subTest(sig=sig):
                p = self.start(sig, **self.policy(['key=db']))
                entry = self.entry(p)
                p.send_signal(getattr(signal, 'SIG' + sig))
                time.sleep(0.15)
                self.assertTrue(entry.exists())
                r = self.run_heavy('true', HEAVY_WAIT_MAX_S='0', **self.policy(['key=db']))
                self.assertEqual(r.returncode, 75, r.stderr)
                (self.p / (sig + '.release')).touch()
                p.wait(timeout=4)

    def test_signal_cleanup_cannot_see_child_environment(self):
        sentinel = self.p / 'keep-me'
        sentinel.touch()
        r = self.run_heavy(
            'bash', '-c', 'kill -TERM "$PPID"', HEAVY_SKIP_SYSTEMD='1', entry=str(sentinel)
        )
        self.assertEqual(r.returncode, 143, r.stderr)
        self.assertTrue(sentinel.exists())
        self.assertEqual(self.entries(), [])
        self.assertFalse((self.p / 'lock.holder').exists())

    def test_wrapper_signal_does_not_reap(self):
        p = self.start('a', HEAVY_REAP_ON_SIGNAL='1', TEST_LINGER='1')
        p.terminate()
        self.release('a', p, 143)
        self.assertFalse((self.p / 'systemctl.calls').exists())

    def test_closed_log_pipe(self):
        with subprocess.Popen(
            [HEAVY, 'bash', '-c', 'while ! test -e go; do sleep .02; done; exit 23'],
            env=self.env | {'HEAVY_RUNLOG': '/dev/stderr'},
            cwd=self.p,
            stderr=subprocess.PIPE,
        ) as p:
            self.assertIn(b'effective cap', p.stderr.readline())
            p.stderr.close()
            (self.p / 'go').touch()
            self.assertEqual(p.wait(timeout=5), 23)

    def script(self, name, body):
        script = self.bin / name
        script.write_text('#!/usr/bin/env bash\n' + body + '\n')
        script.chmod(0o755)
        return str(script)

    def test_history_failure(self):
        import shutil

        jq = shutil.which('jq')
        for code in ['exit 1', 'exit 0']:
            self.script('jq', f'if [[ "$1" == -Rn* ]]; then {code}; fi\nexec "{jq}" "$@"')
            r = self.run_heavy('true', **self.learned())
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(self.logs()[-1]['reserve_mb'], 100)

    def test_history_is_bounded(self):
        self.history([(3000, 2)] * 6)
        with (self.p / 'log').open('a') as log:
            log.write(('x' * 1024 + '\n') * 2048)
        r = self.run_heavy('true', **self.learned(HEAVY_MEM_MAX='12000M'))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.logs()[-1]['reserve_mb'], 8192)

    def test_available_brackets_anon(self):
        import threading

        self.memory(40)
        opts = self.learned(HEAVY_MEM_MAX='64M', HEAVY_RUN_RESERVE_MB='64')
        p = self.start('a', **opts)
        stat = next((self.user / 'heavy.slice').glob('*.scope/memory.stat'))
        (stat.parent.parent / 'memory.stat').write_text('anon 67108864\n')
        stat.unlink()
        os.mkfifo(stat)

        def release_memory():
            with stat.open('w') as out:
                self.memory(104)
                out.write('anon 67108864\n')

        threading.Thread(target=release_memory, daemon=True).start()
        r = self.run_heavy('true', **opts, HEAVY_WAIT_MAX_S='0')
        self.assertEqual(r.returncode, 75, r.stderr)
        self.release('a', p)

    def test_slice_limit_stable_while_busy(self):
        opts = self.learned(HEAVY_TOTAL_MAX='200M', HEAVY_RUN_RESERVE_MB='40')
        p = self.start('a', **opts)
        calls = self.p / 'systemctl.calls'
        original = calls.read_text()
        for slots, status in [('1', 75), ('2', 0)]:
            with self.subTest(slots=slots):
                r = self.run_heavy(
                    'true',
                    **(opts | {'HEAVY_TOTAL_MAX': '16M'}),
                    HEAVY_MAX_RUNS=slots,
                    HEAVY_WAIT_MAX_S='0',
                )
                self.assertEqual(r.returncode, status, r.stderr)
                self.assertEqual(calls.read_text(), original)
                if status == 0:
                    self.assertIn('200 MB', r.stderr)
        self.release('a', p)

    def test_slice_enforcement_and_ancestors(self):
        for sl, mode in [
            ('bad.slice', 'max'),
            ('small-child.slice', 'ancestor'),
            ('disabled.slice', 'disabled'),
        ]:
            with self.subTest(sl=sl):
                r = self.run_heavy('true', **self.learned(HEAVY_SLICE=sl), TEST_BAD_SLICE=mode)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn('falling back to full', r.stderr)
                self.assertNotIn('--slice=', (self.p / 'systemd.calls').read_text().splitlines()[-1])

    def test_slice_ancestor_changes_while_waiting(self):
        p = self.start('owner', HEAVY_MAX_RUNS='1')
        q = self.launch('next', **self.learned(HEAVY_RUN_RESERVE_MB='25'))
        self.waiting('next', q, 'waiting for a run slot')
        (self.user / 'memory.max').write_text('33554432\n')
        self.release('owner', p)
        self.await_(lambda: self.started('next'))
        self.assertIn('falling back to full', (self.p / 'next.err').read_text())
        self.assertNotIn('--slice=', (self.p / 'systemd.calls').read_text().splitlines()[-1])
        self.release('next', q)

    def test_reserved_slices(self):
        for sl in ('app', 'session', 'user', 'system', 'background'):
            with self.subTest(sl=sl):
                self.assertEqual(
                    self.run_heavy('true', **self.learned(HEAVY_SLICE=sl + '.slice')).returncode, 64
                )

    def test_slice_budget_includes_anon_and_reserve(self):
        opts = self.learned(HEAVY_RUN_RESERVE_MB='40', HEAVY_TOTAL_MAX='96M')
        p = self.start('a', **opts, TEST_ANON_BYTES=str(64 * 1048576))
        for amount, rc in [(33, 75), (32, 0)]:
            with self.subTest(amount=amount):
                r = self.run_heavy(
                    'true', **(opts | {'HEAVY_RUN_RESERVE_MB': str(amount)}), HEAVY_WAIT_MAX_S='0'
                )
                self.assertEqual(r.returncode, rc, r.stderr)
        self.release('a', p)

    def test_nested_policy_requires_outer_keys(self):
        opts = self.policy(['key=outer'])
        p = self.start('a', **opts)
        for key, rc, message in [('new', 65, 'outside'), ('outer', 0, 'alone')]:
            with self.subTest(key=key):
                r = self.run_heavy(
                    'true',
                    HEAVY_RUN=str(self.entry(p)),
                    **opts,
                    POLICY_NESTED_RECORDS=json.dumps(['key=' + key, 'alone=1']),
                )
                self.assertEqual(r.returncode, rc, r.stderr)
                self.assertIn(message, r.stderr)
        self.release('a', p)

    def test_inherited_variables(self):
        import re

        src = HEAVY.read_text()
        names = set(re.findall(r'(?m)(?:^|[\s;({])([a-zA-Z_]\w*)(?:\[.*?\])?\+?=', src))
        names.update(re.findall(r'\bfor ([a-zA-Z_]\w*) in ', src))
        for line in src.splitlines():
            if 'read -r ' in line:
                names.update(re.findall(r'\b[a-z_]\w*\b', line.split('read -r ', 1)[1].split('<')[0]))
        env = {
            n: 'inherited-' + n
            for n in names
            if n != '_'
            and not n.startswith('HEAVY_')
            and n
            not in (
                'PATH',
                'IFS',
                'LC_ALL',
                'TZ',
                'GIT_OPTIONAL_LOCKS',
                'NODE_OPTIONS',
                'HOME',
                'SECONDS',
            )
        }
        env.update(repo='same-db', kind='mine', admission='my-rule')
        policy = self.script('vars', 'env > policy.env')
        r = self.run_heavy('bash', '-c', 'env > command.env', HEAVY_POLICY=policy, **env)
        self.assertEqual(r.returncode, 0, r.stderr)
        for path in ('policy.env', 'command.env'):
            actual = (self.p / path).read_text().splitlines()
            self.assertEqual([n for n, v in env.items() if f'{n}={v}' not in actual], [])

    def test_policy_eof_and_stdin(self):
        pol = self.script(
            'late',
            r"""cat >/dev/null
(sleep .25; printf 'arg=cat\0') &""",
        )
        r = subprocess.run(
            [HEAVY, 'false'],
            input='payload',
            env=self.env | {'HEAVY_POLICY': pol},
            cwd=self.p,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual((r.returncode, r.stdout), (0, 'payload'), r.stderr)

    def test_policy_silent_refusal(self):
        r = self.run_heavy('true', HEAVY_POLICY=self.script('no', 'exit 65'))
        self.assertEqual(r.returncode, 65)
        self.assertEqual(len(r.stderr.splitlines()), 1)

    def test_policy_timeout(self):
        pol = self.script('stuck', 'sleep 13 &')
        start = time.monotonic()
        r = self.run_heavy('true', HEAVY_POLICY=pol)
        self.assertEqual(r.returncode, 64, r.stderr)
        self.assertLess(time.monotonic() - start, 12)

    def test_policy_cancel(self):
        pol = self.script('stuck', r"""printf 'arg=private\0'; echo $$ > policy.pid; exec sleep 20""")
        p = self.launch('a', HEAVY_POLICY=pol)
        self.await_(lambda: (self.p / 'policy.pid').exists())
        p.terminate()
        self.assertEqual(p.wait(timeout=2), 143)
        self.assertFalse(list((self.p / 'state').glob('heavy-policy.*')))
        self.await_(
            lambda: not Path('/proc/' + (self.p / 'policy.pid').read_text().strip()).exists(), timeout=2
        )

    def test_detached_default(self):
        owner = self.start('owner', HEAVY_MAX_RUNS='1')
        parent = self.launch(
            'parent',
            heavy=None,
            cmd=[
                'bash',
                '-c',
                '"$1" touch detached & while ! test -e bye;do sleep .02;done',
                '_',
                str(HEAVY),
            ],
        )
        self.await_(lambda: 'waiting for a run slot' in (self.p / 'parent.err').read_text())
        (self.p / 'bye').touch()
        parent.wait(timeout=3)
        self.release('owner', owner)
        self.await_(lambda: (self.p / 'detached').exists(), timeout=4)

    def test_mutex_grace(self):
        ledger = self.p / 'lock.runs'
        ledger.mkdir()
        with (ledger / 'lock').open('w') as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            p = self.launch('a', cmd=['true'], HEAVY_WAIT_MAX_S='1')
            time.sleep(1.5)
        self.assertEqual(p.wait(timeout=5), 0)

    def test_feedback_records_locally_without_private_paths(self):
        listing = self.run_heavy('--feedback')
        self.assertEqual((listing.returncode, listing.stdout), (0, ''), listing.stderr)
        for bad in (['--expected', 'a'], ['--actual', 'b'], ['--expected'], ['--expected', 'a', '--expected', 'b'],
                    ['--other', 'x'], ['--json', '--json'], ['--expected', 'x' * 2001, '--actual', 'b']):
            with self.subTest(bad=bad[:3]):
                self.assertEqual(self.run_heavy('--feedback', *bad).returncode, 64)
        text = '--expected "two"\nlines $(x) ü'
        saved = self.run_heavy('--feedback', '--expected', text, '--actual', '--args', HEAVY_MAX_RUNS='3')
        self.assertEqual(saved.returncode, 0, saved.stderr)
        more = self.run_heavy('--feedback', '--expected', 'a', '--actual', 'b', '--workaround', 'c')
        self.assertEqual(more.returncode, 0, more.stderr)
        rows = [json.loads(x) for x in self.run_heavy('--feedback', '--json').stdout.splitlines()]
        self.assertEqual([(r['expected'], r['actual'], r['workaround']) for r in rows], [(text, '--args', None), ('a', 'b', 'c')])
        self.assertEqual(rows[0]['settings']['max_runs'], '3')
        self.assertEqual(rows[0]['version'], '0.3.2')
        self.assertFalse({'state_dir', 'lock', 'runlog', 'slice'} & set(rows[0]['settings']))
        self.assertNotIn(str(self.p), json.dumps(rows))
        self.assertIn('workaround: c', self.run_heavy('--feedback').stdout)
        self.assertEqual(len(self.run_heavy('--feedback').stdout.splitlines()), 7)

    def test_feedback_offers_a_public_issue_unless_local(self):
        args = ['--feedback', '--expected', 'two & "three"\nruns #1', '--actual', '100% ü']
        result = self.run_heavy(*args, HEAVY_MAX_RUNS='3', HEAVY_POLICY='/private/policy')
        self.assertEqual(result.returncode, 0, result.stderr)
        link = urlsplit(result.stdout.splitlines()[-1])
        self.assertEqual((link.netloc, link.path), ('github.com', '/FerMPY/heavy/issues/new'))
        query = parse_qs(link.query)
        self.assertEqual(query['title'], ['Feedback: two & "three" runs #1'])
        for text in ('two & "three"\nruns #1', '100% ü', '"max_runs":"3"'):
            self.assertIn(text, query['body'][0])
        for private in (str(self.p), '/private'):
            self.assertNotIn(private, query['body'][0])
        long = self.run_heavy('--feedback', '--expected', 'ü' * 2000, '--actual', 'b\x1b[2J\nc')
        self.assertIn('b [2J\nc', long.stdout)
        # The text to paste holds this report only, not earlier ones.
        self.assertIn('ü' * 2000, long.stdout)
        self.assertNotIn('three', long.stdout)
        self.assertNotIn('body=', long.stdout)
        odd = self.run_heavy('--feedback', '--expected', '1) a (b)', '--actual', 'b',
                             HEAVY_SKIP_SYSTEMD='/private/acme', HEAVY_RUN_RESERVE_MB='--version')
        self.assertEqual(odd.returncode, 0, odd.stderr)
        self.assertNotRegex(odd.stdout.splitlines()[-1], r'[()]')
        self.assertIn('"HEAVY_RUN_RESERVE_MB":"invalid","HEAVY_SKIP_SYSTEMD":"invalid"', parse_qs(odd.stdout)['body'][0])
        # Both ways to keep reports inside leave no link, and the report is still saved.
        config = self.p / 'config'
        config.write_text('feedback_to = local\n')
        for extra in ({'HEAVY_FEEDBACK_TO': 'local'}, {'HEAVY_CONFIG': str(config)}):
            result = self.run_heavy(*args, **extra)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn('github', result.stdout)
        # A marker beside the installed file wins over every setting, also through a link.
        installed = self.p / 'installed'
        installed.mkdir()
        shutil.copy(HEAVY, installed / 'heavy')
        (self.p / 'link').symlink_to(installed / 'heavy')
        for marked in (False, True):
            if marked:
                (installed / 'feedback-local').touch()
            result = subprocess.run([str(self.p / 'link'), *args], env=self.env | {'HEAVY_FEEDBACK_TO': 'issue'},
                                    text=True, capture_output=True, timeout=20)
            self.assertEqual((result.returncode, 'github' in result.stdout), (0, not marked), result.stderr)
        # heavy closes descriptor 7, so a copy started through it cannot find its folder.
        with open(installed / 'heavy') as script:
            result = subprocess.run(['bash', '-c', 'exec 7<&0 </dev/null; exec /dev/fd/7 "$@"', 'x', *args], stdin=script,
                                    env=self.env, text=True, capture_output=True, timeout=20)
        self.assertEqual((result.returncode, 'github' in result.stdout), (0, False), result.stderr)
        self.assertIn('feedback saved', result.stdout)
        self.assertEqual(len((self.p / 'state/heavy-feedback.jsonl').read_text().splitlines()), 8)

    def test_feedback_is_saved_when_the_link_fails(self):
        real = shutil.which('jq')
        fake = self.bin / 'jq'
        fake.write_text(f'#!/bin/sh\ncase "$*" in *issues/new*) exit 42 ;; esac\nexec {real} "$@"\n')
        fake.chmod(0o755)
        result = self.run_heavy('--feedback', '--expected', 'a', '--actual', 'b')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('cannot show the issue link', result.stderr)
        self.assertEqual(len((self.p / 'state/heavy-feedback.jsonl').read_text().splitlines()), 1)
        fake.write_text(f'#!/bin/sh\ncase "$*" in *issues/new*) kill -PIPE $PPID ;; esac\nexec {real} "$@"\n')
        result = self.run_heavy('--feedback', '--expected', 'a', '--actual', 'b')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_status_mutex_timeout(self):
        ledger = self.p / 'lock.runs'
        ledger.mkdir()
        with (ledger / 'lock').open('w') as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            p = self.launch('a', cmd=['--status'])
            self.assertEqual(p.wait(timeout=6), 75)

    def test_status_formats_outside_mutex(self):
        import shutil

        p = self.start('a')
        self.script(
            'jq',
            f'''if [[ "$*" == *ticket* ]]; then
flock -n "$HEAVY_LOCK.runs/lock" true || touch busy
fi
exec "{shutil.which('jq')}" "$@"''',
        )
        r = self.run_heavy('--status', '--json')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse((self.p / 'busy').exists())
        self.release('a', p)

    def test_read_only_samples(self):
        r = self.run_heavy('bash', '-c', 'exit 23', HEAVY_STATE_DIR='/proc', HEAVY_SKIP_SYSTEMD='1')
        self.assertEqual(r.returncode, 23, r.stderr)

    def test_private_note_and_zombie_cleanup(self):
        p = self.start(
            'a',
            cmd=[
                'bash',
                '-c',
                'echo hi > "$HEAVY_NOTE_FILE"; echo "$HEAVY_NOTE_FILE" > note.path; touch a.start; exec sleep 12',
            ],
        )
        note = Path((self.p / 'note.path').read_text().strip())
        mode = note.stat().st_mode & 0o777
        self.await_(lambda: any((self.p / "state").rglob("*.metrics")))
        p.kill()
        time.sleep(1.4)
        metrics = list((self.p / 'state').rglob('*.metrics'))
        stamps = [f.stat().st_mtime_ns for f in metrics]
        time.sleep(1.2)
        with self.subTest(check='sampler'):
            self.assertEqual(stamps, [f.stat().st_mtime_ns for f in metrics if f.exists()])
        with self.subTest(check='privacy'):
            self.assertEqual(mode, 0o600)
        p.wait()
        self.run_heavy('true')
        self.assertFalse(list((self.p / 'state').glob('heavy-peak.*')))
        self.assertFalse(note.exists())

    def test_logging_off_by_default(self):
        import shutil

        sysdir = self.p / 'sys/class/thermal/thermal_zone0'
        sysdir.mkdir(parents=True)
        (sysdir / 'temp').write_text('50000\n')
        self.script(
            'git',
            f'''if [[ "$1" == diff ]]; then touch tree-read; fi
exec "{shutil.which('git')}" "$@"''',
        )
        subprocess.check_call(['git', 'init', '-q'], cwd=self.p, env=self.env)
        subprocess.check_call(
            ['git', 'commit', '-qm', 'empty', '--allow-empty'], cwd=self.p, env=self.env
        )
        r = self.run_heavy('true')
        self.assertEqual(r.returncode, 0, r.stderr)
        row = self.logs()[-1]
        self.assertEqual((row['tree'], row['max_temp_c'], row['throttled_ms']), (None, None, None))
        self.assertFalse((self.p / 'tree-read').exists())

    def test_slow_tree_does_not_delay_command_or_hold_descriptors(self):
        import shutil

        self.script(
            'git',
            f'''if [[ "$1" == diff ]]; then
echo "$GIT_OPTIONAL_LOCKS" > locked
sleep 8
fi
exec "{shutil.which('git')}" "$@"''',
        )
        for args in [('init', '-q'), ('commit', '--allow-empty', '-qm', 'init')]:
            subprocess.check_call(['git', *args], env=self.env, cwd=self.p)
        p = self.launch('a', cmd=['touch', 'a.start'], HEAVY_LOG_TREE='1')
        self.await_(lambda: (self.p / 'locked').exists())
        time.sleep(0.3)
        with self.subTest(check='delay'):
            self.assertTrue(self.started('a'))
        with self.subTest(check='locks'):
            self.assertEqual((self.p / 'locked').read_text().strip(), '0')
        leaks = []
        for proc in Path('/proc').glob('[0-9]*'):
            if proc.name == str(p.pid):
                continue
            for fd in (proc / 'fd').glob('[789]'):
                try:
                    if os.readlink(fd).startswith(self.env['HEAVY_LOCK']):
                        leaks.append(str(fd))
                except OSError:
                    pass
        with self.subTest(check='fds'):
            self.assertEqual(leaks, [])
        self.assertEqual(p.wait(timeout=6), 0)
        self.assertIsNone(self.logs()[-1]['tree'])

    def test_summary_discards_large_unrelated_fields(self):
        import resource

        with (self.p / 'log').open('w') as out:
            row = (
                json.dumps(dict(ts='2000-01-01T00:00:00Z', kind='build', rc=0, secs=3, cmd='a' * 65536))
                + '\n'
            )
            for _ in range(600):
                out.write(row)

        def limit_address_space():
            resource.setrlimit(resource.RLIMIT_AS, (32 * 1024**2, 32 * 1024**2))

        r = subprocess.run(
            [HEAVY, '--summary', '0', '--json'],
            env=self.env,
            cwd=self.p,
            capture_output=True,
            text=True,
            preexec_fn=limit_address_space,
            timeout=15,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(json.loads(r.stdout)['kinds'][0]['runs'], 600)

    def test_classifier_and_summary_identity(self):
        for script, kind in [('integration-utils', 'build'), ('test:integration', 'integration')]:
            with self.subTest(script=script):
                self.run_heavy('true', '--filter', script, 'build')
                self.assertEqual(self.logs()[-1]['kind'], kind)
        with (self.p / 'log').open('w') as out:
            for prog in ['a', 'a', 'b']:
                out.write(
                    json.dumps(dict(kind='build', repo='demo', tree='abc', rc=0, secs=3, prog=prog))
                    + '\n'
                )
        data = json.loads(self.run_heavy('--summary', '0', '--json').stdout)
        self.assertEqual(data['kinds'][0]['runs'], 3)
        self.assertEqual([(row['prog'], row['repeats']) for row in data['repeats']], [('a', 1)])

    def test_legacy_head_and_unknown_reserve(self):
        self.start('owner')
        old = self.launch('old', heavy=ROOT / 'tests/fixtures/heavy-0.2.1', HEAVY_MEM_MAX='300M')
        self.waiting('old', old, 'waiting for memory')
        r = self.run_heavy('true', HEAVY_WAIT_MAX_S='0', HEAVY_MEM_MAX='20M', **self.pass_options())
        self.assertEqual(r.returncode, 75, r.stderr)
        data = json.loads(self.run_heavy('--status', '--json').stdout)
        self.assertIsNone(data['waiting'][0]['reserve_mb'])

    def test_orphan_anon_credit_and_key_diagnostic(self):
        opts = self.learned(HEAVY_RUN_RESERVE_MB='100', TEST_ANON_BYTES=str(50 * 1048576))
        p = self.start('a', **opts, **self.policy(['key=db']))
        unit = self.entry(p).read_text().splitlines()[0].split()[8]
        for orphan in (False, True):
            with self.subTest(orphan=orphan):
                if orphan:
                    p.kill()
                    p.wait()
                r = self.run_heavy('true', HEAVY_WAIT_MAX_S='0', **self.policy(['key=db']))
                self.assertEqual(r.returncode, 75)
                self.assertIn(unit + '.scope' if orphan else str(p.pid), r.stderr)
        r = self.run_heavy('true', HEAVY_WAIT_MAX_S='0')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.logs()[-1]['held_mb_at_start'], 50)

    def test_unreadable_live_entry(self):
        opts = self.policy(['key=db'])
        p = self.start('owner', HEAVY_MAX_RUNS='1', **opts)
        entry = self.entry(p)
        entry.chmod(0o200)
        try:
            if os.access(entry, os.R_OK):
                self.skipTest('can read write-only files')
            r = self.run_heavy('true', HEAVY_WAIT_MAX_S='0', **opts)
            self.assertEqual(r.returncode, 75, r.stderr)
            self.assertTrue(entry.exists())
        finally:
            entry.chmod(0o600)
        self.release('owner', p)

    def test_exported_shell_options(self):
        p = self.start('owner', HEAVY_MAX_RUNS='1')
        r = self.run_heavy('true', SHELLOPTS='noglob', HEAVY_WAIT_MAX_S='0')
        self.release('owner', p)
        with self.subTest(option='noglob'):
            self.assertEqual(r.returncode, 75, r.stderr)
        pol = self.script(
            'silent',
            r"""env > policy.env
printf 'key=db\0'""",
        )
        for options in [
            {'SHELLOPTS': ''},
            {'SHELLOPTS': 'noexec'},
            {'BASHOPTS': 'nullglob'},
            {'SHELLOPTS': 'noglob', 'BASHOPTS': ''},
        ]:
            with self.subTest(options=options):
                (self.p / 'policy.env').unlink(missing_ok=True)
                r = self.run_heavy('env', HEAVY_POLICY=pol, **options)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn('HEAVY_RUN=', r.stdout)
                for output in (r.stdout, (self.p / 'policy.env').read_text()):
                    self.assertNotRegex(output, r'(?m)^(SHELLOPTS|BASHOPTS)=')

    def test_transfer_between_learned_peers(self):
        import threading

        opts = self.learned(HEAVY_MEM_MAX='64M', HEAVY_RUN_RESERVE_MB='64')
        p = self.start('a', **opts, TEST_ANON_BYTES='67108864')
        q = self.start('b', **opts)
        sl = self.user / 'heavy.slice'
        (sl / 'memory.stat').write_text('anon 67108864\n')

        def stat(proc):
            unit = self.entry(proc).read_text().splitlines()[0].split()[8]
            return sl / (unit + '.scope') / 'memory.stat'

        a, b = stat(p), stat(q)
        self.memory(104)

        def try_start():
            return self.run_heavy('true', **opts, HEAVY_WAIT_MAX_S='0')

        self.assertEqual(try_start().returncode, 75)
        # Opening B's FIFO tells the writer that A has already been sampled.
        b.unlink()
        os.mkfifo(b)

        def transfer():
            with b.open('w') as out:
                a.write_text('anon 0\n')
                out.write('anon 67108864\n')

        writer = threading.Thread(target=transfer, daemon=True)
        writer.start()
        r = try_start()
        writer.join(timeout=2)
        self.assertFalse(writer.is_alive())
        b.unlink()
        b.write_text('anon 67108864\n')
        with self.subTest(snapshot='transfer'):
            self.assertEqual(r.returncode, 75, r.stderr)
        self.memory(168)
        self.assertEqual(try_start().returncode, 0)
        (sl / 'memory.stat').unlink()
        with self.subTest(snapshot='aggregate unavailable'):
            self.assertEqual(try_start().returncode, 75)
        self.release('a', p)
        self.release('b', q)

    def test_transfer_above_the_reservation(self):
        # The readings of both peers describe different moments; only the slice total is right.
        opts = self.learned(HEAVY_MEM_MAX='96M', HEAVY_RUN_RESERVE_MB='48')
        p = self.start('a', **opts)
        q = self.start('b', **opts)
        sl = self.user / 'heavy.slice'
        (sl / 'memory.stat').write_text(f'anon {96 * 1048576}\n')
        stats = list(sl.glob('*.scope/memory.stat'))
        self.assertEqual(len(stats), 2)
        for seen, avail, limit in ((96, 104, None), (0, 4096, 160)):
            with self.subTest(seen=seen):
                for stat in stats:
                    stat.write_text(f'anon {seen * 1048576}\n')
                if limit:
                    (sl / 'memory.max').write_text(f'{limit * 1048576}\n')
                self.memory(avail)
                r = self.run_heavy('true', **(opts | dict(HEAVY_RUN_RESERVE_MB='64')), HEAVY_WAIT_MAX_S='0')
                self.assertEqual(r.returncode, 75, r.stderr)
        self.release('a', p)
        self.release('b', q)

    def test_memory_drops_during_slice_setup(self):
        opts = self.learned(HEAVY_MEM_MAX='96M', HEAVY_RUN_RESERVE_MB='64', HEAVY_MIN_AVAIL_MB='80')
        self.memory(128)
        p = self.launch('late', cmd=['touch', 'ran'], **opts, TEST_HOLD_PREP='1', HEAVY_WAIT_MAX_S='2')
        self.await_(lambda: (self.p / 'preparing').exists())
        self.memory(30)
        (self.p / 'prepared').touch()
        self.assertEqual(p.wait(timeout=15), 75)
        self.assertFalse((self.p / 'ran').exists())

    def test_globbing_disabled_by_bash_env(self):
        env = self.p / 'noglob'
        env.write_text('set -f\n')
        p = self.start('owner', HEAVY_MAX_RUNS='1')
        r = self.run_heavy('true', BASH_ENV=str(env), HEAVY_WAIT_MAX_S='0')
        self.assertEqual(r.returncode, 75, r.stderr)
        self.release('owner', p)

    def test_ignored_term_cannot_block_finish(self):
        for skip in ('0', '1'):
            with self.subTest(skip=skip):
                proc = self.launch(
                    'ignored',
                    heavy=None,
                    cmd=[
                        'bash',
                        '-c',
                        """trap '' TERM; exec "$@" """,
                        '_',
                        str(HEAVY),
                        'bash',
                        '-c',
                        'exit 23',
                    ],
                    HEAVY_SKIP_SYSTEMD=skip,
                )
                try:
                    self.assertEqual(proc.wait(timeout=3), 23)
                    self.assertEqual(self.entries(), [])
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
                    self.fail('wrapper waited indefinitely after command exit')

    def test_fallback_is_exclusive_after_limit_change(self):
        p = self.start('owner', HEAVY_MAX_RUNS='1')
        opts = self.learned(HEAVY_RUN_RESERVE_MB='25', HEAVY_MEM_MAX='64M')
        q = self.launch('first', **opts)
        self.waiting('first', q, 'waiting for a run slot')
        r = self.launch('second', **opts)
        self.waiting('second', r, 'waiting in line')
        (self.user / 'memory.max').write_text('100663296\n')
        self.release('owner', p)
        self.await_(lambda: self.started('first'))
        self.assertIn(' running exclusive 64 ', self.entry(q).read_text())
        self.waiting('second', r, 'waiting for the lock')
        self.release('first', q)
        self.await_(lambda: self.started('second'))
        self.release('second', r)

    def test_group_term_reaps_populated_scope(self):
        p = self.start('both', HEAVY_REAP_ON_SIGNAL='1', TEST_LINGER='1')
        unit = self.entry(p).read_text().splitlines()[0].split()[8]
        os.killpg(p.pid, signal.SIGTERM)
        self.assertEqual(p.wait(timeout=4), 143)
        calls = self.p / 'systemctl.calls'
        self.assertIn('stop ' + unit + '.scope', calls.read_text() if calls.exists() else '')
        self.assertEqual(self.entries(), [])

    def test_signal_after_the_command_keeps_its_status(self):
        date = self.bin / 'date'
        date.write_text('#!/bin/bash\nif [ -e both.release ]; then touch dating; while ! [ -e dated ]; do sleep .02; done; fi\n'
                        'exec /usr/bin/date "$@"\n')
        date.chmod(0o755)
        p = self.start('both', HEAVY_REAP_ON_SIGNAL='1', TEST_LINGER='1', TEST_SIGNAL='15')
        unit = self.entry(p).read_text().splitlines()[0].split()[8]
        (self.p / 'both.release').touch()
        self.await_(lambda: (self.p / 'dating').exists())
        p.send_signal(signal.SIGTERM)
        (self.p / 'dated').touch()
        self.assertEqual(p.wait(timeout=6), 143)
        self.assertIn('stop ' + unit + '.scope', (self.p / 'systemctl.calls').read_text())

    def test_signal_skips_empty_scope(self):
        p = self.start('clean', HEAVY_REAP_ON_SIGNAL='1', TEST_SIGNAL='15', TEST_SLICE_FAIL='1')
        self.release('clean', p, 143)
        self.assertNotIn('cannot stop', (self.p / 'clean.err').read_text())
        self.assertFalse((self.p / 'systemctl.calls').exists())

    def test_uncapped_command_survives_wrapper_timeout(self):
        opts = self.policy(['key=db']) | {'HEAVY_SKIP_SYSTEMD': '1'}
        p = self.start('owner', **opts)
        entry = self.entry(p)
        initial = entry.read_bytes()
        p.kill()
        p.wait()
        r = self.run_heavy('true', HEAVY_WAIT_MAX_S='0', **opts)
        self.assertEqual(r.returncode, 75, r.stderr)
        self.assertEqual(entry.read_bytes(), initial)
        status = json.loads(self.run_heavy('--status', '--json').stdout)
        self.assertTrue(status['running'][0]['orphan'])
        self.assertIsNone(status['running'][0]['unit'])
        self.assertNotIn('none.scope', r.stderr)
        (self.p / 'owner.release').touch()
        self.await_(lambda: not json.loads(self.run_heavy('--status', '--json').stdout)['running'])
        self.assertEqual(self.run_heavy('true', HEAVY_WAIT_MAX_S='0', **opts).returncode, 0)
        self.assertEqual(list(entry.parent.glob('*.pid')), [])

    def test_executables_named_like_helpers(self):
        self.script('check_caller', 'echo from-path; exit 23')
        p = self.start('owner', HEAVY_SKIP_SYSTEMD='1')
        with self.subTest(nested=True):
            r = self.run_heavy('check_caller', HEAVY_RUN=str(self.entry(p)))
            self.assertEqual((r.returncode, r.stdout), (23, 'from-path\n'), r.stderr)
        self.release('owner', p)
        r = self.run_heavy('check_caller', HEAVY_SKIP_SYSTEMD='1')
        self.assertEqual((r.returncode, r.stdout), (23, 'from-path\n'), r.stderr)
        self.assertEqual(self.run_heavy('printf', 'builtin', HEAVY_SKIP_SYSTEMD='1').stdout, 'builtin')

    def test_manager_timeout_falls_back(self):
        for action in ['set-property', 'start']:
            with self.subTest(action=action):
                start = time.monotonic()
                r = self.run_heavy('true', **self.learned(), TEST_SLOW_ACTION=action)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertLess(time.monotonic() - start, 5)
                self.assertIn('falling back to full', r.stderr)
                self.assertNotIn('--slice=', (self.p / 'systemd.calls').read_text().splitlines()[-1])

    def test_caller_dies_during_preparation(self):
        parent = self.launch(
            'parent',
            heavy=None,
            cmd=[
                'bash',
                '-c',
                '"$1" touch forbidden & while ! test -e preparing; do sleep .02; done',
                '_',
                str(HEAVY),
            ],
            HEAVY_WATCH_CALLER='1',
            TEST_HOLD_PREP='1',
            **self.learned(),
        )
        self.assertEqual(parent.wait(timeout=4), 0)
        (self.p / 'prepared').touch()
        self.await_(
            lambda: (
                (self.p / 'forbidden').exists() or 'caller exited' in (self.p / 'parent.err').read_text()
            )
        )
        self.assertFalse((self.p / 'forbidden').exists())

    def test_odd_mutex_wait_budget(self):
        ledger = self.p / 'lock.runs'
        ledger.mkdir()
        with (ledger / 'lock').open('w') as mutex:
            fcntl.flock(mutex, fcntl.LOCK_EX)
            p = self.launch('waiter', cmd=['touch', 'forbidden'], HEAVY_WAIT_MAX_S='3')
            time.sleep(3.65)
        self.assertEqual(p.wait(timeout=3), 75)
        self.assertFalse((self.p / 'forbidden').exists())


if __name__ == '__main__':
    unittest.main(verbosity=2)
