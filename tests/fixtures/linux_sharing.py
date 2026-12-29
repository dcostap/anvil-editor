"""Exercise the installed GTK launcher and real server under Xvfb, without touching Tailscale."""
import os
from pathlib import Path
import runpy
import socket
import ssl
import sys
import tempfile
import time

from linux_machine import call


def check(launcher, root):
    os.environ.update(HOME=str(root), ANVIL_USERDIR=str(root / 'user'))
    app = runpy.run_path(str(launcher), run_name='anvil_share')
    Gtk = app['Gtk']
    Sharing = app['Sharing']
    for data in ({'BackendState': 'Stopped'}, {'BackendState': 'Running', 'TailscaleIPs': ['192.168.1.1']}):
        try:
            app['tailnet_address'](data)
            raise AssertionError('Accepted non-tailnet address')
        except ValueError:
            pass
    assert app['tailnet_address']({'BackendState': 'Running', 'TailscaleIPs': ['100.78.1.1']}) == '100.78.1.1'

    def wait(check):
        deadline = time.monotonic() + 15
        while not check():
            while Gtk.events_pending():
                Gtk.main_iteration_do(False)
            assert time.monotonic() < deadline, window.status.get_text()
            time.sleep(.02)

    def connect():
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        tls.check_hostname = False
        tls.load_verify_locations(cadata=(root / 'user/machine/tls-cert.der').read_bytes())
        sock = socket.create_connection(('127.0.0.2', port), timeout=5)
        return tls.wrap_socket(sock)

    for attempt in range(2):
        window = Sharing(None)
        try:
            window.start('127.0.0.2', 0)
            wait(lambda: window.pair.get_sensitive())
            port = window.port
            with connect() as sock, sock.makefile('rwb') as client:
                if attempt == 0:
                    window.pair.clicked()
                    wait(lambda: window.code.get_text())
                    code = window.code.get_text().replace(' ', '')
                    assert len(code) == 6
                    device = call(client, 'hello', protocol=1, name='Desk', pair=code)[0]['result']['device']
                    wait(lambda: not window.code.get_text() and window.devices.get_children())
                    folder = str(root / 'projects/new')
                    assert call(client, 'projects.add', path=folder, create=True)[0]['result']['path'] == folder
                    assert Path(folder).is_dir()
                else:
                    assert 'result' in call(client, 'hello', protocol=1, device=device['id'], token=device['token'])[0]
                    assert folder in [p['path'] for p in call(client, 'projects.list')[0]['result']['projects']]
                    row, = window.devices.get_children()
                    row.get_children()[-1].clicked()
                    wait(lambda: not window.devices.get_children())
                    assert not client.read(1)
        finally:
            child = window.server
            window.destroy()
            wait(lambda: child.poll() is not None)
        with socket.socket() as stopped:
            assert stopped.connect_ex(('127.0.0.2', port)) != 0


with tempfile.TemporaryDirectory() as directory:
    check(Path(sys.argv[1]).resolve(), Path(directory))
