#!/usr/bin/python3 -I
"""Anvil's Linux sharing window. The server, and only the server, owns pairing and access."""
import ipaddress
import json
import os
from pathlib import Path
import subprocess
import threading

import gi
gi.require_version('Gtk', '3.0')
from gi.repository import GLib, Gtk, Pango

ANVIL = str(Path(__file__).resolve().with_name('anvil'))


def tailnet_address(status):
    if status.get('BackendState') == 'Running':
        for value in status.get('TailscaleIPs') or []:
            address = ipaddress.ip_address(value)
            if address in ipaddress.ip_network('100.64.0.0/10'):
                return str(address)
    raise ValueError('Connect to Tailscale and try again.')


class Sharing(Gtk.ApplicationWindow):
    def __init__(self, app):
        super().__init__(application=app, title='Anvil', icon_name='anvil', default_width=440)
        self.server = self.timer = self.last_devices = None
        self.closed = self.busy = False
        self.connect('destroy', self.stop)
        body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16, margin=24)
        self.add(body)
        self.status = Gtk.Label(label='Connecting to Tailscale…', xalign=0, wrap=True, max_width_chars=46)
        self.status.get_style_context().add_class('title')
        self.address = Gtk.Label(xalign=0, selectable=True)
        self.devices = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        self.code = Gtk.Label(selectable=True)
        self.grant = Gtk.Label(label='Full control · Files and commands as your Linux user', wrap=True)
        self.pair = Gtk.Button(label='Pair a Device', sensitive=False)
        self.pair.get_style_context().add_class('suggested-action')
        self.pair.connect('clicked', lambda _: self.command('code', 'full'))
        self.retry = Gtk.Button(label='Retry', no_show_all=True)
        self.retry.connect('clicked', lambda _: self.discover())
        self.close_button = Gtk.Button(label='Stop Sharing')
        self.close_button.connect('clicked', lambda _: self.destroy())
        buttons = Gtk.Box(spacing=10)
        buttons.add(self.pair)
        buttons.add(self.retry)
        buttons.pack_end(self.close_button, False, False, 0)
        for widget in (self.status, self.address, self.devices, self.code, self.grant, buttons):
            body.add(widget)
        self.show_all()
        self.grant.hide()

    def stop(self, *_):
        self.closed = True
        if self.timer:
            GLib.source_remove(self.timer)
            self.timer = None
        if self.server and self.server.poll() is None:
            self.server.terminate()

    def error(self, message):
        self.stop()
        self.status.set_text(message)
        self.address.hide()
        self.devices.hide()
        self.code.hide()
        self.grant.hide()
        self.pair.hide()
        self.retry.show()
        self.close_button.set_label('Close')

    def run_async(self, work, done):
        def finish(result, error):
            if self.closed:
                return
            self.busy = False
            if error:
                self.error(error)
            else:
                done(result)

        def run():
            try:
                result = work()
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                GLib.idle_add(finish, None, str(error))
            else:
                GLib.idle_add(finish, result, None)

        self.busy = True
        threading.Thread(target=run, daemon=True).start()

    def discover(self):
        self.closed = False
        self.retry.hide()
        self.status.set_text('Connecting to Tailscale…')

        def address():
            try:
                data = subprocess.check_output(['tailscale', 'status', '--json'], timeout=8)
            except FileNotFoundError:
                raise ValueError('Install Tailscale and sign in first.')
            except subprocess.SubprocessError:
                raise ValueError('Cannot reach Tailscale. Check that it’s running.')
            return tailnet_address(json.loads(data))

        self.run_async(address, self.start)

    def start(self, address, port=7690):
        self.status.set_text('Starting sharing…')
        try:
            child = subprocess.Popen([ANVIL, 'serve', '--owner', str(os.getpid()), '--port', str(port),
                                      '--share-address', address], stdout=subprocess.PIPE, text=True)
        except OSError as error:
            self.error(str(error))
            return
        self.server = child
        self.host = address
        self.last_devices = None

        def ready():
            if not child.stdout.readline().startswith('Anvil Machine server on '):
                raise ValueError('Cannot start sharing. Check for another Anvil server or a port conflict.')
            return json.loads(subprocess.check_output([ANVIL, 'machine', 'status'], timeout=12))

        self.run_async(ready, self.refresh)

    def command(self, *args):
        if self.busy or self.closed:
            return True
        if args:
            self.pair.set_sensitive(False)
            self.devices.set_sensitive(False)

        def work():
            if self.server.poll() is not None:
                raise ValueError('The Anvil server stopped.')
            if args:
                subprocess.check_output([ANVIL, 'machine', *args], timeout=12)
            return json.loads(subprocess.check_output([ANVIL, 'machine', 'status'], timeout=12))

        self.run_async(work, self.refresh)
        return True

    def refresh(self, status):
        if status['pid'] != self.server.pid:
            self.error('A different Anvil server is running.')
            return
        if not self.timer:
            self.timer = GLib.timeout_add_seconds(2, self.command)
            self.port = status['port']
            self.status.set_text('Sharing on Tailscale')
            self.address.set_text(f'{self.host}:{self.port}')
            self.address.show()
            self.close_button.set_label('Stop Sharing')
            self.pair.show()
        self.pair.set_sensitive(True)
        self.devices.set_sensitive(True)
        code = status.get('pairing')
        self.code.set_visible(bool(code))
        self.grant.set_visible(bool(code))
        self.code.set_markup(f'<span size="xx-large" weight="bold">{code[:3]} {code[3:]}</span>' if code else '')
        self.pair.set_label('New Code' if code else 'Pair a Device')
        if self.last_devices == status['devices']:
            return
        self.last_devices = status['devices']
        for row in self.devices.get_children():
            row.destroy()
        for device in self.last_devices:
            row = Gtk.Box(spacing=10)
            name = Gtk.Label(label=device['name'], xalign=0, ellipsize=Pango.EllipsizeMode.END, width_chars=14)
            row.pack_start(name, True, True, 0)
            state = 'Connected' if device['connected'] else 'Paired'
            row.add(Gtk.Label(label=state + (' · View' if device['level'] == 'view' else '')))
            revoke = Gtk.Button(label='Revoke')
            revoke.connect('clicked', lambda _, key=device['id']: self.command('revoke', key))
            row.add(revoke)
            self.devices.add(row)
        self.devices.show_all()


def activate(app):
    window = app.get_active_window()
    if not window:
        window = Sharing(app)
        window.discover()
    window.present()


if __name__ == '__main__':
    app = Gtk.Application(application_id='io.github.dcostap.Anvil')
    app.connect('activate', activate)
    raise SystemExit(app.run())
