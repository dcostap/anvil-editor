"""Exercise the headless executable or serve a temporary Project to the Windows test."""
import json
from contextlib import ExitStack
import os
from pathlib import Path
import signal
import select
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import time
import urllib.request


def agent_status(client, project, session):
    # Stand in for the Pi extension at the authenticated local agent endpoint. Follow on Android
    # needs a stable Unix timestamp for each outcome, even when no device watched the turn.
    endpoint = json.loads((project.parent / 'user/machine/agents' / (session + '.json')).read_text())
    def report(phase, since, outcome=None):
        activity = dict(phase=phase, since=since * 1000, tool_count=0, tools=[], tools_truncated=False)
        if phase == 'waiting_user':
            activity['prompt'] = dict(kind='confirm', title='Continue?')
        body = dict(instance='test-pi', receipts=[], tasks=[], busy=phase != 'idle', activity=activity)
        if outcome:
            body['outcome'] = outcome
        request = urllib.request.Request(endpoint['url'] + '/agent', json.dumps(body).encode(),
                                         {'Authorization': 'Bearer ' + endpoint['token'], 'Content-Type': 'application/json'})
        with urllib.request.urlopen(request, timeout=5) as response:
            assert response.status == 200
        sessions = call(client, 'terminal.list', project=str(project))[0]['result']['sessions']
        item = next(s for s in sessions if s['id'] == session)
        assert item['agent_since'] == since
        return item
    item = report('waiting_user', 1700000001)
    assert item['agent_state'] == 'blocked' and item['agent_message'] == 'Continue?'
    assert report('idle', 1700000002, 'done')['agent_state'] == 'done'
    assert report('idle', 1700000003, 'error')['agent_state'] == 'error'


def terminal(client, project, level, viewer=None):
    size = dict(cols=80, rows=24, cell_width=8, cell_height=16)
    reply, _ = call(client, 'terminal.start', project=str(project), cwd=str(project), shell='/bin/bash',
                    scrollback_lines=1000, **size)
    if level == 'view':
        assert reply['error']['code'] == 'forbidden'
        return
    assert 'result' in reply, reply.get('error')
    session = reply['result']['session_id']
    link = reply['result']['link']
    host = reply['result']['host_pid']
    def send(kind, data=b''):
        assert 'result' in call(client, 'terminal.write', struct.pack('<IHH', len(data), kind, 3) + data, link=link)[0]
    def output(marker):
        received = b''
        while marker not in received:
            reply, batch = call(client, 'terminal.read', link=link)
            assert batch, reply
            received += batch
        return received
    initial = output(struct.pack('<IHH', 0, 66, 3))
    view = call(viewer, 'terminal.attach', id=session, **size)[0]['result']['link']
    reply, batch = call(viewer, 'terminal.read', link=view)
    assert struct.unpack_from('<H', batch, 4)[0] == 71 and struct.unpack_from('<I', batch, 12)[0] == 0
    generation = struct.unpack_from('<I', batch, 8)[0]
    assert generation == struct.unpack_from('<I', initial, 8)[0]
    send(6)
    clear = b'\x1b[2J\x1b[3J\x1b[H'
    send(2, b"printf 'cleared:%s\\n' yes\r")
    assert clear in output(b'cleared:yes')
    while clear not in batch:
        _, batch = call(viewer, 'terminal.read', link=view)
        assert batch
    attempt = struct.pack('<IHH', 1, 2, 3) + b'x'
    assert call(viewer, 'terminal.write', attempt, link=view)[0]['error']['code'] == 'forbidden'
    assert 'result' in call(viewer, 'terminal.detach', link=view)[0]
    send(2, b"v=retained; printf 'first:%s\\n' $v\r")
    output(b'first:retained')
    send(2, b"printf 'pi:%s:%s:%s:%s\\n' $PI_HYPERLINKS $PI_CLIPBOARD_OSC52 $PI_IMAGE_PROTOCOL $(umask)\r")
    output(b'pi:1:1:kitty:0022')
    # One Machine write can contain many more records than fit in the host socket. The
    # server must not accept only the prefix or block unrelated requests behind a stalled host.
    command = b"printf 'batch:%s\\n' $v\r"
    batch = struct.pack('<IHH', 0, 2, 3) * 125000 + struct.pack('<IHH', len(command), 2, 3) + command
    os.kill(host, signal.SIGSTOP)
    try:
        assert 'result' in call(client, 'terminal.write', batch, link=link)[0]
        assert 'result' in call(client, 'projects.list')[0]
    finally:
        os.kill(host, signal.SIGCONT)
    output(b'batch:retained')
    call(client, 'terminal.detach', link=link)
    listed = call(client, 'terminal.list', project=str(project))[0]['result']['sessions']
    assert any(item['id'] == session for item in listed)
    preserved = call(client, 'terminal.attach', id=session, preserve_grid=True,
                     **dict(size, cols=50, rows=12))[0]['result']
    assert (preserved['cols'], preserved['rows']) == (80, 24)
    call(client, 'terminal.detach', link=preserved['link'])
    link = call(client, 'terminal.attach', id=session, **size)[0]['result']['link']
    replay = output(struct.pack('<IHH', 0, 66, 3))
    assert struct.unpack_from('<H', replay, 4)[0] == 71
    assert struct.unpack_from('<I', replay, 8)[0] > generation
    send(3, struct.pack('<HHII', 115, 37, 8, 16))
    send(2, b"stty size; printf 'again:%s\\n' $v\r")
    assert b'37 115' in output(b'again:retained')
    agent_status(client, project, session)
    send(2, b'exit 17\r')
    output(struct.pack('<IHHI', 4, 68, 3, 17))


def pi_session(client, project, reconnect):
    params = dict(project=str(project))
    reply, _ = call(client, 'pi.new', **params)
    assert 'result' in reply, reply.get('error')
    params['terminal'] = reply['result']['terminal']
    def connected():
        deadline = time.monotonic() + 40
        while time.monotonic() < deadline:
            reply, data = call(client, 'agent_read', **params)
            if data and json.loads(data).get('connected'):
                return json.loads(data)['instance']
            time.sleep(.2)
        raise AssertionError('Pi did not connect: ' + str(reply.get('error')))
    instance = connected()
    assert instance
    client = reconnect()
    assert connected() == instance
    sessions = call(client, 'terminal.list', project=str(project))[0]['result']['sessions']
    pi = next(item for item in sessions if item['id'] == params['terminal'])
    assert pi['agent_app'] == 'pi' and pi['agent_state'] == 'idle'
    overview, data = call(client, 'agent_transcript', overview=True, **params)
    assert 'result' in overview and data, overview
    reply, _ = call(client, 'terminal.close', **params)
    assert 'result' in reply, reply.get('error')


def call(client, method, data=b'', **params):
    body = json.dumps(dict(method=method, params=params)).encode()
    client.write(struct.pack('>BIII', 1, 1, len(body), len(data)) + body + data)
    client.flush()
    kind, number, length, size = struct.unpack('>BIII', client.read(13))
    assert (kind, number) == (2, 1)
    return json.loads(client.read(length)), client.read(size)


def check(exe, root):
    project = root / 'Test Project'
    project.mkdir()
    (project / 'A.txt').write_bytes(b'Hello Linux')
    (project / 'outside').symlink_to(root / 'user/machine/server.json')
    tools = root / 'bin'
    tools.mkdir()
    env = dict(PATH=str(tools) + ':' + os.environ['PATH'], LANG='C.UTF-8', ANVIL_USERDIR=str(root / 'user'),
               HOME=str(root), TMPDIR=str(root), HISTFILE='/dev/null')
    private = root / 'user/machine'
    unit = 'anvil-test-' + root.name if '--systemd' in sys.argv else None
    def wait_ready():
        if unit:
            deadline = time.monotonic() + 15
            while not (private / 'server.json').exists():
                assert time.monotonic() < deadline, 'systemd service did not start'
                time.sleep(.05)
        else:
            assert server.stdout.readline().startswith(b'Anvil Machine server on 127.0.0.1:')
    def launch(port=0):
        args = [exe, 'serve', '--port', str(port)]
        if '--windows' in sys.argv and sys.argv[3] != '127.0.0.1':
            args.extend(['--share-address', sys.argv[3]])
        args.append(project)
        if unit:
            subprocess.run(['systemd-run', '--user', '--collect', '--unit', unit, '-p', 'KillMode=process',
                            '-p', 'UMask=0022', '/usr/bin/env', '-i', *(k+'='+v for k, v in env.items()), *args],
                           check=True, timeout=15)
            return
        return subprocess.Popen(args, env=env, stdout=subprocess.PIPE, start_new_session=True, umask=0o022)
    server = launch()
    def restart_server(port=0):
        nonlocal server
        if unit:
            subprocess.run(['systemctl', '--user', 'restart', unit], check=True, timeout=20)
        else:
            os.killpg(server.pid, signal.SIGTERM)
            assert server.wait(timeout=10) == 0
            server = launch(port)
        wait_ready()
    try:
        wait_ready()
        assert not private.stat().st_mode & 0o077
        discovery = json.loads((private / 'server.json').read_text())
        if '--windows' in sys.argv:
            (project / 'a.txt').write_bytes(b'lowercase')
            (project / 'sub').mkdir()
            (project / 'sub/plan.md').write_bytes(b'Plan')
            (project / 'sub\\plan.md').write_bytes(b'Not a child of sub')
            code = subprocess.check_output([exe, 'machine', 'code', 'full'], env=env, text=True, timeout=15)
            print(json.dumps(dict(address=sys.argv[3], port=discovery['port'], code=code.splitlines()[0].split()[-1])), flush=True)
            # Only the Windows test gets this one-use code through its child pipe.
            if select.select([sys.stdin], [], [], 90)[0] and sys.stdin.readline().strip() == 'restart':
                restart_server(discovery['port'])
                print('restarted', flush=True)
                select.select([sys.stdin], [], [], 90)
            return
        for level in ('view', 'full'):
            code = subprocess.check_output([exe, 'machine', 'code', level], env=env, text=True, timeout=15).splitlines()[0].split()[-1]
            # Trust only the certificate of this test's server.
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            tls.check_hostname = False
            tls.load_verify_locations(cadata=(private / 'tls-cert.der').read_bytes())
            with ExitStack() as stack:
                def connect(port):
                    raw = stack.enter_context(socket.create_connection(('127.0.0.1', port), timeout=15))
                    sock = stack.enter_context(tls.wrap_socket(raw))
                    return stack.enter_context(sock.makefile('rwb'))
                client = connect(discovery['port'])
                hello = call(client, 'hello', protocol=1, name='test', pair=code)[0]['result']
                assert hello['os'] == 'Linux' and hello['level'] == level
                status = json.loads(subprocess.check_output([exe, 'machine', 'status'], env=env, timeout=15))
                assert status['pid'] == discovery['pid'] and 'token' not in status and 'pairing' not in status
                assert any(d['id'] == hello['device']['id'] and d['connected'] for d in status['devices'])
                assert call(client, 'projects.list')[0]['result']['projects'][0]['path'] == str(project)
                assert call(client, 'files.read', path=str(project / 'A.txt'))[1] == b'Hello Linux'
                assert 'error' in call(client, 'files.read', path=str(project / 'outside'))[0]
                reply, _ = call(client, 'files.write', b'new', path=str(project / 'a.txt'))
                if level == 'view':
                    assert reply['error']['code'] == 'forbidden'
                else:
                    assert 'result' in reply and (project / 'a.txt').read_bytes() == b'new'
                    trashed, _ = call(client, 'files.delete', paths=[str(project / 'a.txt')], trash=True)
                    assert 'error' in trashed and (project / 'a.txt').exists()
                    assert (project / 'a.txt').stat().st_mode & 0o777 == 0o644
                    deleted, _ = call(client, 'files.delete', paths=[str(project / 'a.txt')], trash=False)
                    assert 'result' in deleted and not (project / 'a.txt').exists()
                listing, names = call(client, 'files.list', root=str(project))
                assert b'A.txt' in names, listing.get('error')
                assert 'terminal.start' in hello['features']
                viewer = None
                if level == 'view':
                    view_device = hello['device']
                else:
                    paste = call(client, 'files.put_temp', b'paste bytes', name='paste.txt')[0]['result']
                    pasted = Path(paste['path'])
                    try:
                        assert pasted.parent.parent == private / 'anvil-pastes' and pasted.read_bytes() == b'paste bytes'
                    finally:
                        pasted.unlink()
                        pasted.parent.rmdir()
                    viewer = connect(discovery['port'])
                    assert 'result' in call(viewer, 'hello', protocol=1, device=view_device['id'], token=view_device['token'])[0]
                terminal(client, project, level, viewer)
                if level == 'full':
                    # The executable can exist but fail immediately, e.g. a launcher without Node.
                    (tools / 'pi').write_text('#!/bin/sh\nsleep .15\nexit 127\n')
                    (tools / 'pi').chmod(0o700)
                    failure = call(client, 'pi.new', project=str(project))[0]
                    (tools / 'pi').unlink()
                    assert 'error' in failure, failure
                if level == 'full' and os.getenv('ANVIL_TEST_PI'):
                    def restart():
                        restart_server()
                        new = json.loads((private / 'server.json').read_text())
                        assert new['machine'] == discovery['machine'] and new['epoch'] != discovery['epoch']
                        peer = connect(new['port'])
                        device = hello['device']
                        assert 'result' in call(peer, 'hello', protocol=1, device=device['id'], token=device['token'])[0]
                        return peer
                    pi_session(client, project, restart)
    finally:
        try:
            if unit:
                subprocess.run(['systemctl', '--user', 'stop', unit], check=True, timeout=20)
            else:
                server.terminate()
                assert server.wait(timeout=10) == 0
        finally:
            # A failed assertion must not leave detached test hosts behind.
            for record in (root / 'user/terminal-sessions').glob('*.json'):
                try:
                    pid = json.loads(record.read_text())['host_pid']
                    args = Path(f'/proc/{pid}/cmdline').read_bytes().split(b'\0')
                    if args[1:4] == [b'--terminal-session', record.stem.encode(), os.fsencode(project)]:
                        os.kill(pid, signal.SIGTERM)
                except (FileNotFoundError, ProcessLookupError):
                    pass
    assert not (private / 'server.json').exists()


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as directory:
        check(Path(sys.argv[1]).resolve(), Path(directory))
