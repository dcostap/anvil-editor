"""Exercise the headless executable through the public Machine protocol."""
import json
import os
from pathlib import Path
import socket
import ssl
import struct
import subprocess
import sys
import tempfile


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
    env = dict(os.environ, ANVIL_USERDIR=str(root / 'user'), HOME=str(root))
    for key in ('DISPLAY', 'WAYLAND_DISPLAY', 'ANVIL_PREFIX'):
        env.pop(key, None)
    server = subprocess.Popen([exe, 'serve', '--port', '0', project], env=env, stdout=subprocess.PIPE)
    try:
        assert server.stdout.readline().startswith(b'Anvil Machine server on 127.0.0.1:')
        private = root / 'user/machine'
        assert not private.stat().st_mode & 0o077
        discovery = json.loads((private / 'server.json').read_text())
        for level in ('view', 'full'):
            code = subprocess.check_output([exe, 'machine', 'code', level], env=env, text=True, timeout=15).splitlines()[0].split()[-1]
            # Trust only the certificate of this test's server.
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            tls.check_hostname = False
            tls.load_verify_locations(cadata=(private / 'tls-cert.der').read_bytes())
            with socket.create_connection(('127.0.0.1', discovery['port']), timeout=15) as raw, \
                    tls.wrap_socket(raw) as sock, sock.makefile('rwb') as client:
                hello = call(client, 'hello', protocol=1, name='test', pair=code)[0]['result']
                assert hello['os'] == 'Linux' and hello['level'] == level
                assert call(client, 'projects.list')[0]['result']['projects'][0]['path'] == str(project)
                assert call(client, 'files.read', path=str(project / 'A.txt'))[1] == b'Hello Linux'
                assert 'error' in call(client, 'files.read', path=str(project / 'outside'))[0]
                reply, _ = call(client, 'files.write', b'new', path=str(project / 'a.txt'))
                if level == 'view':
                    assert reply['error']['code'] == 'forbidden'
                else:
                    assert 'result' in reply and (project / 'a.txt').read_bytes() == b'new'
                listing, names = call(client, 'files.list', root=str(project))
                assert b'A.txt' in names, listing.get('error')
    finally:
        server.terminate()
        server.wait(timeout=10)
    assert server.returncode == 0 and not (private / 'server.json').exists()


with tempfile.TemporaryDirectory() as directory:
    check(Path(sys.argv[1]).resolve(), Path(directory))
