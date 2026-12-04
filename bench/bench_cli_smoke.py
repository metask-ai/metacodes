#!/usr/bin/env python3
"""Exercise the installed metacodes-bench command against a metacodes release
bundle, outside any metacodes checkout."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path
from urllib.parse import urlsplit
from urllib.request import Request, urlopen

REPO = Path(__file__).resolve().parents[1]
RELEASE_PIN = REPO / 'bench/tests/fixtures/metacodes-release.json'
sys.path.insert(0, str(REPO))
from bench.harbor.bench.runner import RunManager, atomic_json  # noqa: E402
from bench.harbor.bench.share import manager_identity, peer_key  # noqa: E402
from bench.tests.test_bench_workbench import RotatingGateway, fixture, wait_run, wait_status  # noqa: E402

# A service from before the login was dropped, in a separate process: the
# base revision's headers, a capability every POST must carry, and a
# receipt holding that capability (what such a service wrote).
LEGACY_TOKEN = 'legacy-capability'
LEGACY_SERVER = """
import sys
from bench.harbor.viewer import server
TOKEN = 'legacy-capability'
base_handler, base_json = server.make_handler, server.atomic_json


def legacy_handler(*args, **kwargs):
    base = base_handler(*args, **kwargs)

    class Legacy(base):
        def authorized(self):
            return self.headers.get('Authorization', '') == 'Bearer ' + TOKEN

        def do_POST(self):
            if not self.authorized():
                self.send_json({'error': 'login link required'}, 403)
                return
            super().do_POST()
    return Legacy


def receipt(path, value):
    if 'pid' in value:
        value = {**{k: v for k, v in value.items() if k != 'bind'}, 'token': TOKEN}
    base_json(path, value)


server.make_handler, server.atomic_json = legacy_handler, receipt
server.SECURITY_HEADERS = (
    ("Cache-Control", "no-store"),
    ("X-Content-Type-Options", "nosniff"),
    (
        "Content-Security-Policy",
        "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; "
        "object-src 'none'; base-uri 'none'; frame-ancestors 'none'",
    ),
    ("Referrer-Policy", "no-referrer"),
)
sys.exit(server.main())
"""


def host_target():
    arch = {'arm64': 'aarch64', 'amd64': 'x86_64'}.get(platform.machine().lower(), platform.machine().lower())
    return f"{arch}-{'macos' if sys.platform == 'darwin' else 'linux-gnu'}"


def pinned_bundle(cache):
    pin = json.loads(RELEASE_PIN.read_text())
    target = host_target()
    digest = pin['sha256'][target]
    bundle = cache / digest
    if (bundle / 'bin/metacodes').is_file():
        return bundle
    url = pin['url'].format(version=pin['version'], target=target)
    archive = cache / (digest + '.tar.gz')
    cache.mkdir(parents=True, exist_ok=True)
    with urlopen(url, timeout=300) as response, archive.open('wb') as out:
        shutil.copyfileobj(response, out)
    actual = hashlib.sha256(archive.read_bytes()).hexdigest()
    assert actual == digest, f'{url}: SHA-256 {actual}, pinned {digest}'
    staging = Path(tempfile.mkdtemp(dir=cache))
    with tarfile.open(archive) as tar:
        tar.extractall(staging)
    top, = staging.iterdir()
    top.rename(bundle)
    shutil.rmtree(staging)
    archive.unlink()
    return bundle


def install_package(root):
    source = root / 'source'
    shutil.copytree(REPO / 'bench', source, ignore=shutil.ignore_patterns('__pycache__', 'build', '*.egg-info'))
    target = root / 'site'
    subprocess.run([sys.executable, '-m', 'pip', 'install', '--quiet', '--no-deps', '--target', str(target),
                    str(source)], check=True, timeout=600)
    command = target / 'bin/metacodes-bench'
    assert command.is_file() and (target / 'bench/harbor/cli.py').is_file(), 'pip >= 21.3 is required'
    return target, command


def check_shared_models(bench, binary, root, config, binary_dir, site):
    peer = root / 'peer'
    peer.mkdir()
    mapping = root / 'ssh-forward'
    ssh = binary_dir / 'ssh'
    ssh.write_text(f'#!{sys.executable}\nimport pathlib, sys\n'
                   f'pathlib.Path({str(mapping)!r}).write_text(sys.argv[sys.argv.index("-R") + 1])\n'
                   'sys.stdin.buffer.read()\n')
    ssh.chmod(0o755)
    gateway = RotatingGateway(root, lifetime=3600)
    env = {'PATH': str(binary_dir) + os.pathsep + os.environ['PATH'], 'HOME': str(root),
           'PYTHONPATH': str(site), 'FAKE_RELAY_REQUESTS': '1', 'FAKE_RELAY_INTERVAL': '0'}
    pairing = root / 'node-b.env'
    atomic_json(gateway.state / 'bench/workbench.json', {
        'executors': [{'name': 'B', 'kind': 'ssh', 'host': 'node-b'}]})
    command = [str(bench), '--state-dir', str(gateway.state), '--metacodes', str(binary), 'share',
               '--executor', 'B', '--peer-env', str(pairing)]
    def on_peer(*args, success=True, program=binary):
        p = subprocess.run([str(program), '--state-dir', str(peer), *args], cwd=root, env=env,
                           capture_output=True, text=True, timeout=40)
        assert (p.returncode == 0) == success, (args, p.returncode)
        return p.stdout + p.stderr

    def bench_on_peer(*args):
        return on_peer('--metacodes', str(binary), *args, program=bench)

    session_env = {**env, 'METASK_SITE_URL': gateway.url, 'METASK_GATEWAY_URL': gateway.url,
                   'METACODES_OAUTH_DIR': str(gateway.state / 'oauth')}

    def on_manager(prompt):
        args = [str(binary), '--state-dir', str(gateway.state), '--provider', 'metask', '--model', 'session-model',
                '-p', prompt]
        return subprocess.run(args, cwd=root, env=session_env, capture_output=True, text=True, timeout=40)

    try:
        with subprocess.Popen(command, cwd=root, env={**env, 'METASK_SITE_URL': gateway.url},
                              start_new_session=True) as manager:
            try:
                deadline = time.monotonic() + 10
                while not mapping.exists() or not mapping.read_text():
                    assert manager.poll() is None and time.monotonic() < deadline, 'missing SSH forward'
                    time.sleep(.05)
                remote_host, remote_port, local_host, port = mapping.read_text().split(':')
                assert (remote_host, remote_port, local_host) == ('127.0.0.1', '18767', '127.0.0.1')
                shutil.copy2(pairing, peer / '.env')
                on_peer('providers', 'add', 'manager', '--base-url', f'https://127.0.0.1:{port}',
                        '--protocol', 'anthropic_messages', '--auth', 'bearer',
                        '--key-env', 'MODEL_MANAGER_KEY', '--model', 'session-model')
                assert 'manager' in on_peer('login', 'status')
                assert 'session-model' in on_peer('providers', 'probe', 'manager')
                assert 'ok' in on_peer('-p', 'reply ok') and gateway.requests[-1][1]
                other = root / 'other.env'
                peer_key(other, manager_identity(other)[1])
                shutil.copy2(other, peer / '.env')
                before = len(gateway.requests)
                assert 'tls' in on_peer('-p', 'reply ok', success=False).lower()
                assert len(gateway.requests) == before
                shutil.copy2(pairing, peer / '.env')
                cfg = {k: v for k, v in config.items() if k not in ('key_env', 'provider_config')}
                atomic_json(peer / 'bench/workbench.json', {**cfg, 'metrics_enabled': True})
                try:
                    bench_on_peer('--no-open', '--auth', 'provider', '--model', 'manager/session-model')
                    first = on_manager('first')
                    assert first.returncode == 0, first.stderr
                    assert len(gateway.requests) > before and gateway.requests[-1][1], 'first manager turn'
                    old = gateway.current_access
                    gateway.revoke(old)
                    bench_on_peer('run', '--task', 'fix-git', '--wait')
                    assert gateway.current_access != old, 'node must rotate the manager session'
                    before_second = len(gateway.requests)
                    second = on_manager('second')
                    assert second.returncode == 0, second.stderr
                    assert any(token == gateway.current_access and ok for token, ok, _ in
                               gateway.requests[before_second:]), 'the manager must use the rotated session'
                    status, = (peer / 'bench/jobs').glob('*/relay-statuses.json')
                    assert json.loads(status.read_bytes()) == [200] and len(gateway.refreshes) == 1
                    assert not gateway.rejected
                    assert not (peer / 'oauth/metask.json').exists()
                finally:
                    bench_on_peer('stop')
                target = RotatingGateway(gateway.state, lifetime=3600)
                try:
                    gateway.next_gateway = target
                    gateway.revoke(gateway.current_access)
                    args = [str(binary), '--state-dir', str(gateway.state), '--provider', 'metask',
                            '--model', 'session-model', '-p', 'reply ok']
                    manager_env = {**env, 'METASK_SITE_URL': gateway.url}
                    stopped = subprocess.run(args, cwd=root, env=manager_env, capture_output=True, timeout=40)
                    assert stopped.returncode != 0
                    stored = json.loads((gateway.state / 'oauth/metask.json').read_bytes())
                    assert (stored['gateway_url'], stored['access_token'], stored['refresh_token']) == (
                        target.url, gateway.current_access, gateway.refresh_token)
                    assert all(token != gateway.current_access for token, _, _ in gateway.requests)
                    resumed = subprocess.run(args, cwd=root, env=manager_env, capture_output=True, timeout=40)
                    assert resumed.returncode == 0 and b'ok' in resumed.stdout
                    assert target.requests[-1][:2] == (gateway.current_access, True)
                    assert len(gateway.refreshes) == 2 and not gateway.rejected
                finally:
                    target.close()
            finally:
                if manager.poll() is None:
                    os.killpg(manager.pid, signal.SIGTERM)
    finally:
        gateway.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--bundle', type=Path,
                        help='metacodes release bundle for this host (default: the pinned release, downloaded)')
    args = parser.parse_args()
    if os.name == 'nt':
        print('bench CLI worker smoke: POSIX executable fixture only')
        return 0
    bundle = (args.bundle or pinned_bundle(Path.home() / '.cache/metacodes-bench/bundles')).resolve()
    native = bundle / 'bin/metacodes'
    with tempfile.TemporaryDirectory(prefix='bench-cli-') as temp:
        root = Path(temp).resolve()
        site, bench = install_package(root)
        cfg, binary_dir = fixture(root)
        config = json.loads(cfg.read_text())
        state = root / 'state'
        env = {**os.environ, 'PATH': str(binary_dir) + os.pathsep + os.environ.get('PATH', ''),
               'TOKENJOY_API_KEY': 'private-cli-fixture', 'HOME': str(root),
               'METACODES_BENCH_URL': '', 'PYTHONPATH': str(site)}
        command = [str(bench), '--state-dir', str(state), '--metacodes', str(native)]
        def invoke(extra, expected=0):
            p = subprocess.run(command + extra, env=env, cwd=root, capture_output=True, text=True, timeout=40)
            assert p.returncode == expected, (p.returncode, p.stdout, p.stderr)
            return p.stdout
        ready = state / 'bench/service.json'
        release = root / 'release-harbor'
        legacy = None
        try:
            assert '暂无' in invoke(['list'])
            initial = json.loads(invoke(['info', '--json']))
            assert initial['service'] == 'metacodes-bench'
            invoke(['--not-an-option'], expected=2)
            jobs_dir = ready.parent / 'jobs'
            config_path = ready.with_name('workbench.json')
            atomic_json(config_path, {**config, 'jobs_dir': str(jobs_dir)})
            manager = RunManager(jobs_dir, config_path)
            def start_legacy(port='0'):
                ready.unlink(missing_ok=True)
                process = subprocess.Popen(
                    [sys.executable, '-c', LEGACY_SERVER, '--config', str(config_path),
                     '--jobs-dir', str(jobs_dir), '--port', port, '--ready-file', str(ready)],
                    env={**env, 'FAKE_BENCH_RELEASE_FILE': str(release)}, cwd=REPO,
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                )
                deadline = time.monotonic() + 10
                while not ready.exists():
                    assert process.poll() is None, 'legacy workbench exited before ready'
                    assert time.monotonic() < deadline, 'legacy workbench did not become ready'
                    time.sleep(.05)
                return process

            legacy = start_legacy()
            old_url = json.loads(ready.read_text())['url']
            port = str(urlsplit(old_url).port)
            with urlopen(old_url, timeout=5) as response:
                assert 'Content-Security-Policy' in response.headers
            # The old service really requires its capability: a run is
            # started on it with the capability, as its page did.
            launch = Request(old_url + 'api/runs', data=json.dumps(
                {'model': config['model'], 'tasks': ['fix-git'], 'attempts': 1, 'concurrency': 1}).encode(),
                headers={'Content-Type': 'application/json', 'Authorization': 'Bearer ' + LEGACY_TOKEN})
            with urlopen(launch, timeout=10) as response:
                active = json.load(response)
            assert wait_status(manager, active['name'], 'running') == 'running', active
            # `bench stop` stops it with the capability from the local receipt.
            assert json.loads(invoke(['stop', '--json']))['stopped']
            assert legacy.wait(timeout=10) == 0
            # Opening the workbench while an old service runs replaces it on
            # the same entry. Its receipt cannot tell 127.0.0.1 from 0.0.0.0,
            # so it is kept until the bind is given.
            legacy = start_legacy(port)
            assert json.loads(ready.read_text())['token'] == LEGACY_TOKEN
            invoke(['--no-open', '--json'], expected=1)
            assert legacy.poll() is None, 'an old service whose entry is unknown must keep running'
            started = json.loads(invoke(['--no-open', '--json', '--bind', '127.0.0.1',
                                        '--bundle', config['bundle'], '--provider-config', config['provider_config'],
                                        '--model', config['model'], '--harbor', config['harbor']]))
            assert started['url'] == old_url, started
            assert legacy.wait(timeout=10) == 0, 'the old service must be replaced'
            assert 'token' not in json.loads(ready.read_text()), 'the new receipt carries no capability'
            for path in ('', 'index.html'):
                with urlopen(old_url + path, timeout=5) as response:
                    assert 'Content-Security-Policy' not in response.headers, path
                    assert response.headers['X-Frame-Options'] == 'DENY', path
                    assert response.headers['X-Content-Type-Options'] == 'nosniff', path
            with urlopen(old_url + 'api/run?name=' + active['name'], timeout=5) as response:
                assert json.load(response)['status'] == 'running', active
            release.touch()
            upgraded_run = wait_run(manager, active['name'])
            assert upgraded_run['status'] == 'finished', upgraded_run

            second = json.loads(invoke(['--no-open', '--json']))
            assert started['url'] == second['url'], 'must reuse ready service'
            completed = json.loads(invoke(['run', '--task', 'fix-git', '--wait', '--json']))
            assert completed['status'] == 'finished', completed
            assert '#/run/' in completed['url']
            jobs = json.loads(invoke(['list', '--json']))['jobs']
            assert len(jobs) == 2 and all(job['summary']['counts']['pass'] == 1 for job in jobs), jobs
            assert 'private-cli-fixture' not in json.dumps(jobs)
            info = json.loads(invoke(['info', '--json']))
            assert [e['name'] for e in info['executors']] == ['local'] and info['default_executor'] == 'local', info
            suites = {s['id']: s for s in info['suites']}
            assert suites['aime-2025']['executors']['local']['ready'], suites['aime-2025']
            assert suites['aime-2025']['ready'] and suites['aime-2025']['task_count'] == 30, suites['aime-2025']
            aime = json.loads(invoke(['run', '--suite', 'aime-2025', '--task', 'aime_ii-3', '--wait', '--json']))
            assert aime['status'] == 'finished' and aime['suite'] == 'aime-2025', aime
            argv = json.loads((state / 'bench/jobs' / aime['name'] / 'argv.json').read_text())
            assert argv[argv.index('-d') + 1] == 'aime@1.0' and argv[argv.index('-i') + 1] == 'aime_ii-3', argv
            with_config = [str(bench), '--state-dir', str(root / 'remote'), 'info', '--json', '--url', started['url']]
            remote = subprocess.run(with_config, env=env, cwd=root, capture_output=True, text=True, timeout=15)
            assert remote.returncode == 0, remote.stderr
            assert json.loads(remote.stdout)['can_run']
            assert json.loads(invoke(['stop', '--json']))['stopped']
            status = json.loads(invoke(['db', 'status', '--json']))
            assert status['format'] == 'SQLite' and status['counts']['trials'] == 3, status  # fix-git, aime and the upgrade run
            assert status['location'] == str((state / 'bench/bench.sqlite3').resolve()), status
            copy = root / 'copy.sqlite3'
            moved = json.loads(invoke(['db', 'migrate', '--to', str(copy), '--switch', '--json']))
            assert moved['switched'] and moved['tables']['trials']['verified'] == 3, moved
            assert json.loads(invoke(['db', 'status', '--json']))['location'] == str(copy.resolve())
            invoke(['db', 'status', '--store-postgres', 'postgresql://u:secret@db/bench'], expected=1)
            print('bench CLI smoke: installed package, info/list, suites, executors, service reuse, upgrade with active worker, remote client, run/wait, result link '
                  'and evaluation database status/migrate passed (paid=0)')
        finally:
            release.touch()
            if legacy is not None and legacy.poll() is None:
                legacy.kill()
                legacy.wait(timeout=5)
            if ready.exists():
                record = json.loads(ready.read_text())
                if legacy is None or record['pid'] != legacy.pid:
                    try:
                        os.kill(record['pid'], signal.SIGTERM)
                    except ProcessLookupError:
                        pass
        check_shared_models(bench, native, root, config, binary_dir, site)
    return 0


if __name__ == '__main__':
    sys.exit(main())
