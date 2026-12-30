# Machine server and Companion implementation

See [Machines](../machines.md) for the design and remaining work. These notes describe the implemented behavior and focused checks.

## Machine server

### Linux desktop on Tailscale

Install `anvil-linux-amd64.deb` on Ubuntu 24.04 x86-64. With both computers signed into the same tailnet, launch **Anvil** from Applications. No Pi, Node, Tailscale Serve, login service or elevated runtime permissions are needed. Do not run a separate `anvil serve` or Tailscale forward on the same port.

Click **Pair a Device** for a one-time Full control code. On Windows choose **Machines → Pair a Machine**, select the Linux peer (or type the address shown), and enter the six digits. Only give the code to a trusted device: Full control can run any command as the Linux user. The Linux window distinguishes connected devices from saved pairings. **Revoke** removes a pairing and closes its connections. **Stop Sharing** or closing the window ends the server, not the pairing or detached shells. Reopen Anvil to allow access again. This is not a sandbox: ending sharing does not undo changes or stop programs already started on Linux.

Use **Browse Projects** on Windows. Select a Project or enter an absolute Linux folder path. If it is missing, choose **Create Folder and Open**. Opened Projects stay in the Windows Sidebar. Terminals run on Linux. In a Full control Linux Project, **New Pi** runs on Windows with the user's own tools and logins; Remote Tools work on Linux through the pairing. The phone's `pi.new` still launches on Linux and requires Linux Pi.

`scripts/anvil-share.py` is a GTK 3 window. It takes the running peer's Tailscale IPv4 address from `tailscale status --json` and starts the server with `--owner`, `--port 7690` and `--share-address <ip>`. The TLS listener binds to that IP only, ignores saved LAN sharing and never changes it. Loopback remains available for `anvil machine` commands. The server refuses to share if the address or port is unavailable. Tailnet ACLs and host firewall rules must permit TCP 7690. The package check runs `tests/fixtures/linux_sharing.py` on a private X display using a second loopback address, not the real tailnet.

### Linux without a desktop

Use the Linux-only target for `anvil serve` and `anvil machine`. It uses the same Machine protocol, authentication, TLS implementation, Lua services, and worker threads as the desktop. It does not initialize video or require a display. The default build still targets the editor.

#### Install a release

Download `anvil-machine-linux-x86_64.tar.gz` from [GitHub Releases](https://github.com/dcostap/anvil-editor/releases) on an x86-64 Ubuntu 24.04 host. Extract the whole archive: `bin/anvil` needs the adjacent `lib` and `share` trees. Node and Pi are separate installs.

```sh
sudo apt install liblua5.4-0 libpcre2-8-0 libuchardet0 ripgrep
mkdir -p "$HOME/.local"
tar -xzf anvil-machine-linux-x86_64.tar.gz -C "$HOME/.local"
```

#### Build from source

The host launcher needs glibc 2.34 or later for `posix_spawn_file_actions_addclosefrom_np`. On Ubuntu 24.04, install `build-essential`, `cmake`, `curl`, `git`, `meson`, `ninja-build`, `pkg-config`, `liblua5.4-dev`, `libpcre2-dev`, `libuchardet-dev`, `xz-utils`, `ripgrep`, `python3-gi`, `gir1.2-gtk-3.0`, `xvfb` and `xauth`. From the checkout, `bash scripts/build-machine-linux.sh` fetches the pinned Zig toolchain, builds the server and tests the archive and desktop package before putting them in `dist/`. The release job sets `ANVIL_TEST_PI=1` with Node 24 and Pi on `PATH`.

For an incremental development build, use Zig 0.17.0 for the patched Ghostty subproject and separate Linux build directories. Keep credentials and session state on the Linux filesystem, not a Windows mount.

```sh
meson subprojects download ghostty
zig build --build-file subprojects/ghostty/build.zig --prefix "$PWD/build-linux-vt" -Demit-lib-vt=true -Dsimd=false -Doptimize=ReleaseFast -Dcpu=baseline
meson setup build-linux-machine --prefix="$HOME/.local" --buildtype=release -Dmachine_only=true -Duse_system_lua=true -Dghostty_prefix="$PWD/build-linux-vt"
meson test -C build-linux-machine linux-machine --print-errorlogs
meson install -C build-linux-machine
```

Use the shared Ghostty library. With SIMD off, the static library can replace the server's `calloc` and `free` with weak stubs. The install copies the shared library into `lib/anvil`.

#### Start and pair

Start the server as the Linux user who owns the Projects. Install Node and Pi on that user's `PATH`. Run `pi` once to sign in on Linux. To serve a fixed Project list, name each Project folder. Anvil listens on loopback. Keep the listener private. Full control lets the paired device run commands as that Linux user, even outside the listed Projects.

```sh
~/.local/bin/anvil serve --port 7690 "$HOME/projects/example"
```

In a second terminal, forward TCP on the tailnet and generate a one-time code. Use the Linux host's tailnet address and the code in **Pair a Machine**. Make a separate code for each Client. Do not use Funnel or publish the port on the internet.

```sh
tailscale serve --bg --tcp 7690 tcp://localhost:7690
~/.local/bin/anvil machine code full
```

#### Let another person's Pi work here

This needs no Pi, Node or Tailscale on the Linux host. Start the server without a Project, so that the helper can open any folder. Then accept the invite that the helper sends:

```sh
~/.local/bin/anvil serve
~/.local/bin/anvil machine accept anvil:...
```

The access ends with `anvil machine revoke <device>`, when either server stops, or after 10 minutes without a connection. See [Guests](#guests).

Each Linux Terminal Session has its own process, PTY and Ghostty screen. Disconnecting all Clients or restarting `anvil serve` leaves the host and shell running. The server rediscovers them through private records in `USERDIR/terminal-sessions`. It checks the boot ID, process start time and local socket peer. Choose Detach to keep work running. **End and Close are permanent on Linux.** Rebooting Linux, stopping WSL, or killing the host also ends the session. There is no revival from disk. `terminal.close` refuses while a Client is attached.

Linux `pi.new` starts `pi` directly in the Project without a Window. The control connection supplies live status and time-stamped outcomes for `terminal.list` and `projects.list`, including Android Follow. Linux does not offer desktop operations, Snooze, `clipboard.set` or `pi.start` for another Machine's Project. `terminal.start` accepts an executable name or path, not a command line. An empty name uses `$SHELL` or `/bin/bash`. The Windows Client uses this default instead of its local shell preference. Linux does not have a Recycle Bin service: the File Tree says Delete and the server refuses a request for Trash.

In a Linux Project, the Windows Client keeps absolute paths case-sensitive and uses `/` for the Machine. Drive and UNC paths still use Windows rules. Linux filenames containing a literal backslash are unsupported on the Windows Client. Project and folder listings omit them because the Client would treat the backslash as a separator.

#### Run as a systemd user service

Stop the foreground server first. Save this as `~/.config/systemd/user/anvil-machine.service`. Adjust the Project paths and `PATH` for the installed `node` and `pi`. The service does not read interactive shell startup files.

```ini
[Unit]
Description=Anvil Machine

[Service]
Environment=PATH=%h/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=%h/.local/bin/anvil serve --port 7690 %h/projects/example
Restart=on-failure
KillMode=process

[Install]
WantedBy=default.target
```

`KillMode=process` is deliberate. The default kills all Terminal hosts in the service's control group, even though each has its own POSIX session. With this setting, stopping the service stops access but does **not** end shells or agents. Close those first if needed.

```sh
systemctl --user daemon-reload
systemctl --user enable --now anvil-machine
systemctl --user status anvil-machine
```

For startup at boot and operation after logout, enable lingering for the Linux account with `loginctl enable-linger "$USER"` if permitted. This does not start WSL at Windows boot or keep a stopped distribution running.

#### Checks

`linux-machine` pairs temporary devices, exercises file permissions and reconnects to a live Bash. Set `ANVIL_TEST_PI=1` with `node` and `pi` on `PATH` to also start a real Pi, restart the server, authenticate the saved device and check the same conversation and transcript. It uses a temporary home without credentials. Test the installed package and a temporary systemd unit with `ANVIL_TEST_PI=1 python3 tests/fixtures/linux_machine.py "$HOME/.local/bin/anvil" --systemd`.

To run the Windows client against an installed build in WSL Ubuntu, set `ANVIL_TEST_WSL_MACHINE` to the Linux executable, `ANVIL_TEST_WSL_TOOLS` to the Linux folder containing `pi` and `node`, and `ANVIL_TEST_NODE` to the Windows node executable. In Git Bash export `MSYS2_ENV_CONV_EXCL='ANVIL_TEST_WSL_MACHINE;ANVIL_TEST_WSL_TOOLS'` and run `runtime/machine_linux.lua`. If WSL does not forward loopback, set `ANVIL_TEST_WSL_ADDRESS` to its private NAT IPv4 address to test the TLS listener there. This exercises the local Pi extension's Remote Tools, opens case-distinct Buffers, expands and edits a nested File Tree, runs commands through the native Terminal, replaces the server process group, checks the restored screen and shell state, and starts and closes Pi.

### Shared behavior

`anvil serve [<project>...]` is the Machine server from [Machines](../machines.md). It runs Anvil's Lua (`core.serve`) without a window. It does not forward its launch to a running editor.

The shell starts `anvil serve --owner <shell pid>` at startup. That server ends within 1 second after its shell ends. One server runs for each user folder: a server keeps `USERDIR/machine/server.lock` open (`machine.claim`).

A second `anvil serve` fails. A server with `--owner` waits until the other server ends, then takes over. A dev update needs this, because the old server ends after the new shell starts.

Without Projects, the server serves the Sidebar's Projects: `USERDIR/scratch` and the `recents` of `USERDIR/appstate.lua`. It reads the file again when its time or size changes. `projects.list` gives `{path, scratch, loaded, activity}` for each Project. With `sessions: true`, each Project also has `sessions`, as `terminal.list` gives them. The server reads each session record once for all Projects, not once for each Project. `loaded` marks a Project that an open desktop Window shows, and `activity` is its last activity in Unix seconds. Both come from the shell's saved Windows, `USERDIR/shell-windows.state`, which the server reads again when it changes. `ping` answers at once, so a Client can check a quiet connection. `projects.add {path}` adds a folder to the top of `recents` and gives its `path`. It needs Full control, which can already start a Terminal in any folder. It refuses a path that is not a folder (`not_a_folder`) or that is in the server's credential folders (`private`). A server with a Project list refuses it (`fixed_projects`). It does not replace an `appstate.lua` that it cannot read. Each Anvil process merges only its own changes into that file when it saves, so a running desktop keeps the new Project. Its Sidebar shows the Project after its next restart.

With `projects.add.create`, **Browse Projects** can send `projects.add {path, create = true}` to make missing directories after explicit confirmation. Full control, the fixed list restriction and the credential checks still apply.

The server listens on port 7690 when it can, and takes another port when that port is in use. `--port 0` takes any free port. Tests use it.

On Windows, `net.create_server` binds without `SO_REUSEADDR`. With it, a second server got the same port, and the two servers shared the clients. Do not use `SO_EXCLUSIVEADDRUSE` either: it refuses the port while old connections are in TIME_WAIT, so a restarted server would lose 7690.

Run `runtime/net_server.lua` after changes. The server has a small headless runtime: `package.loaded.core` is the server's `core`, with `add_thread`, `try` and quiet logs. Each step runs the due threads and drains the worker pools.

So shared modules, such as `core.project_files`, run in the server unchanged. Each service is a module that returns its methods, such as `core.serve_files`. The JSON part of a frame is limited to 1 MiB, so large answers put JSON or NUL-separated text in the bytes.

`files.list {root}` gives the Project's scan from `core.project_files`: files, then folders, relative to the root and separated by NUL bytes. `files` counts the files. Ignore rules apply as in a local Project.

The first list of a root starts its folder watcher. `files.changes {root, since}` waits until a change after the sequence `since`, then gives the changed relative paths. `reset = true` means: list again.

The server keeps the last 64 change batches. `files.stat {paths}` gives `{type, size, modified}` or false for each path. `files.list_dir {path}` gives the entries of one folder. `files.locate {root, text}` finds the paths that a text names, with the rule of desktop Terminal text (`core.text_poi_locations` with plain paths). A relative path is in `root`. It gives `{text, path, type, size, modified, line}` for each path that exists in a Project, where `text` is the path as written. With `outside = true`, a Client with Full control also gets files outside the Projects, each marked `outside`. Folders there do not link. Run `runtime/machine_serve.lua` after changes.

Both send JSON in the bytes. `search.start {args, cwd}` runs the server's own ripgrep, not `args[1]`. `core.serve_search` accepts only the options on its list, and each path must be in `cwd`, which must be in a Project.

Add an option there only when it cannot run programs or write files. The server sets `--max-columns` to at most 64 KiB, also when the Client gives none or 0. ripgrep then omits a longer line, so one line cannot fill the server's memory. A path argument is absolute or relative to `cwd`.

The server refuses `\x` and `C:x`, because Windows reads them from another folder. The folders `USERDIR/machine` and `USERDIR/machines` hold credentials. The token in `server.json` gives Full control.

A Project can hold the user folder, so each path check refuses these folders (`private`), and each search excludes them with a ripgrep `--glob`. The glob names a path from `cwd`, so it holds only for paths in `cwd`. Each `[ ] { } * ?` in the path goes in a character class, because a backslash does not escape on Windows.

Each request runs protected: an error replies `internal_error` and does not stop the server. Above 64 MiB of unsent replies, the server reads no more requests from that Client. It closes the Client after 30 seconds without progress.

After the stall, the requests that it already received run before it reads again. `core.json` encodes text after `json.number_flag` as a raw number only when the text is a complete JSON number. `+1`, `01` and `1.` stay text.

Machine replies carry untrusted names and paths. `json.decode` stops at the first error. The server decodes a request before its login, so incomplete JSON must not stop the server.

`search.read {id}` waits for output and gives up to 1 MiB of records in the bytes. `done = true` gives ripgrep's exit `code`. A search ends after `search.cancel`, when its Client disconnects, or after 30 seconds without a read.

The server keeps at most 16 searches. A new search ends the oldest. A read that waits for an ended search gets `not_found`.

`core.serve_external` keeps the threads of External Agents, one file for each Project in `USERDIR/machine/external`. `external.register {project}` creates a thread with an unused name and returns it as `agent`. A Project keeps up to 16 threads. It does not remove them when their conversations end.

`external.read {project, agent, after, wait, listen, reply_to, timeout_ms}` gives the messages after `after`, the `cursor`, the thread's last `seq`, `listening` and `read`. It does not create threads. `listen` is the agent's own read: it skips the agent's own messages and marks the agent as listening. The messages that it returns count as read, so `read` becomes its cursor. `reply_to` gives the messages that answer one request. With `wait`, an empty read waits 25 seconds for a message, or `timeout_ms` up to 3 minutes. A change of `listening` or `read` also answers the waits of other readers, so a View shows it at once.

`external.post {project, agent, text, from, reply_to}` adds a message and answers the waits. A message from anyone but the agent gets a `request` ID. `external.list {project}` gives the agents. Posting, registering, and listening need Full control. Run `runtime/machine_external.lua`, `ui/control_transport.lua`, and `ui/external_agent_view.lua` after changes.

Run `runtime/machine_serve.lua` and the `launch-machine-server` shell probe after changes. It listens on loopback only. At start it writes `USERDIR/machine/server.json` with its port, token, process ID, Machine ID and epoch.

The folder is private. The Machine ID is in `USERDIR/machine/id` and stays across restarts. Each start gets a new epoch and a new token.

### Protocol and pairing

`src/machine_frame.c` is the frame codec. It has no Lua or SDL headers, because the Companion uses it too. `src/api/machine.c` exposes it to Lua as `machine`.

A frame has a 13-byte header: the type (1 request, 2 reply), then the request ID, the JSON length and the byte length, each 4 bytes big-endian. The JSON body follows, then the raw bytes. The first request must be `hello` with `protocol` and credentials.

The server checks the version first. A wrong version or wrong credentials get an error reply, then the server closes the connection. There are three kinds of credentials.

The local owner sends `token` from the discovery file. A paired device sends `device` and its own `token`. A new device sends `pair`, a pairing code, and `name`.

The `hello` reply gives the `level`: `view` or `full`. A View device only reads. `files.write`, `pairing.start`, `devices.list` and `devices.revoke` need Full control and give `forbidden` otherwise.

`pairing.start {level}` makes a 6-digit code. It works one time, for 5 minutes, and ends after 5 wrong attempts. A new code replaces the old one.

A `pair` without an active code gets `pairing_ended`, so the user knows to make a new code. A wrong code gets `unauthorized`. A pairing `hello` reply also carries `device = {id, token}`.

`USERDIR/machine/devices.json` keeps the paired devices with the SHA-256 of each token, not the token. `devices.revoke {device}` deletes the device and closes its connections at once. `--port <number>` before the Projects makes the server listen on that port.

Tailscale Serve and other forwarders need a port that stays the same. `anvil machine code full|view`, `anvil machine devices`, `anvil machine revoke <device>`, `anvil machine accept <invite>` and `anvil machine lan on|off` manage the server that runs with the same user folder.

`sharing.set {lan}` (Full control) opens or closes a second listener on `0.0.0.0` with the server's port, and saves the choice in `USERDIR/machine/sharing.json`. `sharing.get` gives `{lan, port, error}`. Windows lets that listener share the port with the loopback listener, and loopback connections go to the loopback listener. Turning sharing off closes the connections from the network. Tests pass `--test-lan-address 127.0.0.2`, so they open no port to the network and Windows shows no firewall prompt.

The server reads the first bytes of each connection. A TLS handshake starts with `0x16`, and a Machine frame starts with its type, 1 or 2. On TLS, `connection:start_tls(identity, bytes)` gives the bytes that the server already read to the handshake. A connection from the network without TLS closes. The certificate is a self-signed P-256 key in `USERDIR/machine/tls-key.der` and `tls-cert.der` (`src/machine_tls.c`). `MachineClient.pair` connects with `net.open_tcp(address, port, true, "")`, saves `socket:get_peer_fingerprint()` as the record's `pin`, and later connections pass that pin. A pin mismatch fails the handshake in C before Lua can send the token. A record without a pin connects without TLS. Run `runtime/machine_serve.lua` and `runtime/machine_client.lua` after changes to TLS.

`core.machine_cli` runs them without a window, like `anvil serve`, and exits. The Machines Dialog (`core.machine_dialog`, `machine:manage`) opens at Connect to a Machine. Without a paired Machine it shows the pairing form. Otherwise it shows the paired list. `machine:pair` always opens the form. Share this PC shows network access, permissions and devices with access. Create Pairing Code grants Full control or View only to the device that uses the code. Copy Code copies the active code without spaces. Revoke removes a paired device.

The Dialog connects as the local owner through `server.json`. A code hides when it expires or a device uses it. The Address row runs the Tailscale CLI through `core.machine_access`, in a worker. The Local network row uses `sharing.get` and `sharing.set`, and shows `COMPUTERNAME:port` while sharing is on.

Share this PC shows one card. The pairing QR code is on the left. On the right are a Tailnet switch, a Local network switch, the active code, the access level and Create Pairing Code. The Tailnet switch runs `tailscale serve --bg --tcp <port> tcp://localhost:<port>` when you turn it on, and turns that port off when you turn it off. Copy Address copies the displayed `host:port` while sharing is on. Sharing lets the other device reach this PC. The code grants access to Anvil. Pair Machine takes `host` or `host:port` (default 7690) and the six-digit code.

On a new PC, install Tailscale if you need tailnet access. Its [QR login](https://tailscale.com/docs/features/access-control/device-management/how-to/set-up-qr-code) lets you authorize the PC from your phone. On the same LAN, the Local network switch does not require Tailscale. Connect to a Machine lists online IPv4 tailnet peers when the local Tailscale CLI reports them. Select a name to fill the address. A listed peer still needs an Anvil server and a pairing code. Enter the port manually if the server does not use 7690.

For the Companion, turn sharing on, then create a pairing code. Scan the displayed QR code in **Pair a Machine** and tap **Pair**. The QR code contains the shared address, port, certificate fingerprint and one-time code. If both addresses are active, it includes both. It contains no device token. The Companion checks the certificate before sending the code. Without a camera, enter the address and code manually.

Browse Projects lists the selected Machine's Projects inside the Dialog. With Full control, an absolute path in the filter field opens that folder of the Machine and adds it to its Projects (`projects.add`). Back returns to the Machine list. Open Project opens the Machine-qualified Project and closes the Dialog. `machine:open_project` uses the same Dialog. Forget deletes the record (`MachineClient.forget`). With Full control, Forget also revokes this PC on the Machine.

Tests replace `machine_access.run`, so they never change the tailnet. Run `ui/machine_dialog.lua` and `runtime/machine_client.lua` after changes. Check the `machines-dialog` and `machines-dialog-others` render scenarios after visual changes.

### File versions and path security

`files.read` takes an absolute `path` in one of the server's Projects. Its reply has `size` and `version` in the JSON and the file's bytes after it. The version is the SHA-256 of the bytes. With `offset` and `length` (up to 4 MiB), it gives only that part and the file's `size`, without the 16 MiB limit. The feature name `files.read.range` tells a Client that it can do this.

With `outside = true`, a Client with Full control can read a file outside the Projects. It can already run any command, so this gives no new access. The credential folders stay refused, and a View Client stays in the Projects. No other method takes a path outside the Projects this way. The Companion uses it for the files that Pi's messages name. The desktop does not use it.

`files.write` takes `path`, `base` and the new bytes. It replaces the whole file only while the file has the version `base`. Without `base`, it only creates a file.

Otherwise it sends a `conflict` error with the current `version` and bytes. Request bodies can hold bytes only after `hello`. Both limits are 16 MiB.

A write can carry a `save` ID. `files.save_result {save}` gives the version that the save wrote. The server keeps the last 1024 results in memory, so a restarted server answers `unknown_save`.

`files.put_temp {name}` writes the request's bytes to a new file `name` in a new folder under `TEMP/anvil-pastes` on Windows or the private `USERDIR/machine/anvil-pastes` on Linux, and gives its `path`. It needs Full control. Each call removes folders older than seven days. A remote Terminal uses it for pasted images and dropped files. Run `ui/machine_terminal.lua` and `node --test tests/pi-control.test.cjs` after changes.

An error reply is `{"error": {"code": ..., "message": ...}}`. The server ignores unknown fields. The server polls its sockets.

Path checks use the resolved disk names of Project roots, files and credential folders. A link cannot grant access outside its Project. For a new file, the server checks the nearest existing parent.

`--test-root <folder>` before the Projects maps each Machine path into that folder: `C:\a\b` is `<folder>\C\a\b`. Only tests use it, so one PC can hold a Client copy and a different Machine copy at the same path. `--test-lose-reply <method>` does the first request of that method, then closes the connection without its reply.

Only tests use it.

### Client connections

`core.machine_client` is the Client. A scheduler thread connects through a Machine file and sends `hello`. `request` holds other requests until `hello` succeeds, and it never blocks the UI thread.

The connect and the `hello` reply must finish in 10 seconds. Then the Client fails the connection and tries again, because a forwarder can accept a connection that no server answers. A Machine file is the local discovery file or the record of a paired Machine.

After a disconnect, the Client connects again with a growing delay, up to 5 seconds. It reads the Machine file each time, because a restarted local server has a new port and token. `MachineClient.pair(host, port, code, name, on_done)` sends a pairing code one time and saves the record in `USERDIR/machines/<machine id>.json`.

The folder is private. A wrong code saves nothing and does not try again, because each attempt counts. The record keeps the host, the port, the device ID and the token, protected with `machine.protect`.

On Windows that is DPAPI for the current user. Other platforms keep the token as it is and rely on the private folder. A request that was not sent fails with `offline`.

A request whose reply did not arrive fails with `disconnected`: the Machine can have done it.

### Reverse Dial

`core.serve_reverse` lets a Pi Machine reach the server of a Project's Machine that it did not pair with. See [Pi from another Machine](../pi-from-another-machine.md).

On the Project's Machine, `work.set {machine, on}`, with a Boolean `on`, gives or removes a Work Permission for a paired Machine, by Machine ID or host. Only the local owner can call it. `anvil machine work <machine> on|off` calls it. The Machine's record must have a TLS pin.

A Work Permission is a device in `devices.json` with Full control and `work = {machine, pin, token}`. The token is protected with `machine.protect`. Each Reverse Dial checks the certificate pin saved by **Allow**. If the certificate changes, or an older grant has no saved pin, revoke the grant and allow the Machine again. Forget removes the local grant before removing the paired Machine. `devices.list` reports the Machine as `work`.

In the Machines Dialog, select a pinned paired Machine and use **Work Permission** to grant or revoke access. This choice does not change ordinary pairing. On the Pi Machine, `anvil machine devices` shows the Machine ID beside each bound device. Revoking that device reserves its Machine ID across server restarts. To re-pair, the Pi Machine's owner must issue `anvil machine code full <revoked-machine-id>`. Enter the replacement code on the intended Project Machine. A normal code does not transfer the identity or its sessions.

For each Work Permission, the server keeps one spare connection at the Machine. It dials through the Machine's record with `core.machine_client`, refuses a record without a valid TLS pin at each connect (`MachineClient.new(path, on_connect, {pinned = true})`), checks the Machine ID in the `hello` reply and that the permission still exists, and sends `reverse.offer {device, token}`. After the reply, `MachineClient:detach` gives the socket and its decoder to the server's request loop. The other Machine's first request must be `hello` with that device and its token. Owner tokens and pairing codes are refused on this connection. When the spare carries its first request, the server dials the next spare. One Work Permission has at most 8 connections, and the server keeps 4 Client slots for other Clients. A spare that does not complete its offer in 20 seconds closes. After a spare ends, the server dials again after 2 seconds. A refused offer waits 60 seconds.

On the Pi Machine, `reverse.offer` needs a paired device. The server replies, then sends `hello` with the offered credentials on the same connection, which becomes a link. A link that does not log in within 10 seconds closes. A device has at most 8 links, and all devices together 16. A Machine ID must be 8 to 64 lowercase hex digits, because it names a file. The first offer binds the device to the Machine ID of that `hello`. A later offer of another Machine, or an offer of a Machine that another device offers, is refused.

While a Machine has links, the server keeps `USERDIR/machine/reverse/<Machine ID>.json` with its port, its owner token, `relay` and the device's name. A local process connects through this file like through a paired record. Its `hello` carries the owner token and `relay`. The server answers with the other Machine's `hello` result and gives the process one idle link of its own. Then it passes the frames through unchanged: requests to the link and replies back. So the other Machine sees one connection for each local process, with its own close. A second `hello` closes the connection, because it would carry the owner token. A request with ID 0 also closes it. The server sends one `ping` with request ID 0 on a new pair, so the other Machine dials its next spare, and drops its reply. Passing stops while the receiving side has too many unsent bytes. When either side of a pair closes, the server closes the other side. When the last link of a Machine ends, the server deletes the file. A server start and a server stop delete the files.

`MachineClient.records()` lists a Machine that has only a Reverse Dial file, with `reverse` and without a port. `machine_project.machine_file` uses the paired record first and the Reverse Dial file otherwise. The Machines Dialog cannot forget such a Machine; its Work Permission ends on that Machine.

Run `runtime/machine_reverse.lua` after changes.

### Guests

`core.serve_guest` lets the owner (the helper) work on another person's PC. The other PC gets no access to the helper's PC. Both servers keep the grant in memory, so it never outlives them. The **Invites** page of the Machines Dialog uses it. `machine:control_another_pc` opens the page, makes an invite and copies it. `machine:paste_invite` opens the page with an invite from the clipboard. On a PC without a desktop, `anvil machine accept <invite>` asks the same question in the terminal and needs a running `anvil serve`. A headless PC cannot make an invite. Only **Allow** accepts it. When Anvil opens or gets focus in Scratch, `machine_invite.offer` reads a short clipboard text in a worker. For an invite from another PC it opens the same question, one time for each invite. Other Projects do not read the clipboard.

While a helper has access, the Sidebar of the helped PC shows "<PC> controls this PC". A click opens the **Invites** page (`machine:invites`), where **End** stops the access.

- `guest.invite {}` on the helper's server makes an invite and gives `{host, port, pin, secret, expires_in}`. As text (`core.machine_invite`) it is `anvil:<host>/<32 characters>`, with `:<port>` after the host when the port is not 443. The characters hold the first 96 bits of the certificate's fingerprint and a 96-bit secret. The secret is random, works one time and lasts one hour. A new invite replaces an unused one. `guest.cancel {}` ends an unused invite.
- The first invite opens the **guest door**, a second loopback listener on a free port. Tailscale Funnel makes this port public (`machine_access.open_funnel`), never the normal port. The door needs TLS and accepts only an invite secret or a guest's token. The normal port refuses guests. The door holds at most 12 connections, 4 of them before login. It closes when no guest and no invite remain.
- Funnel uses the first free port of 443, 8443 and 10000. The helper needs Tailscale with Funnel allowed; the other PC needs neither. Without the permission, the error has the `url` of the Tailscale page. `tailscale serve --tcp <port> off` alone keeps the port's Funnel permission, so Anvil first makes the port private, then removes it. The server ends Funnel when the door closes and when it stops. `USERDIR/machine/funnel` names the forwarded port, so the next server ends a forward that a crash left. Until then, the public address leads to a closed port.
- `guest.accept {host, port, pin, secret}` on the other PC connects, checks that the certificate's fingerprint starts with `pin`, sends the secret, and saves a record in `USERDIR/machine/guest`. Then it gives the helper a Work Permission in `server.temporary` and dials as in [Reverse Dial](#reverse-dial). The server deletes these records when it starts and stops.
- A guest can call only `ping` and `reverse.offer`. It cannot offer the Machine ID of a paired Machine. A PC that comes back with a new invite replaces its old guest only when that guest has no connection.
- `devices.list` shows grants with `temporary = true`, on both PCs, and `invite_expires_in` for an unused invite. `devices.revoke` ends one at once. Each server also ends a grant after 10 minutes without a connection.

All three methods accept only the local owner. Tests start servers with `--test-guest-address`, so they never change the tailnet. Run `runtime/machine_invite.lua`, `runtime/machine_guest.lua`, `runtime/machine_reverse.lua` and `ui/machine_dialog.lua` after changes. Check the `machines-dialog-invites` render scenario after visual changes.

### Commands and Remote Tools

`core.serve_exec` runs a command for a Pi on another Machine. All three methods need Full control:

- `exec.start {cwd, command}` needs an absolute `cwd` that exists. It can be any folder of the Machine. Standard error goes into the output. The method starts Git Bash. Windows finds it only under the Program Files folders, never on the PATH, because Windows' own `bash.exe` starts WSL. Without Git Bash, the method runs Windows PowerShell with the command in a script file under `USERDIR/machine/commands`, and removes the file when the command ends. The last command decides the exit code, as in bash. The `hello` reply names the `shell`, `bash` or `powershell`, and the Remote Tools tell Pi when it is PowerShell. The method gives an `id`. The command has the rights of this PC's user, like a Terminal, so a limit on its folder would protect nothing.
- `exec.read {id}` waits for output. The reply carries at most 1 MiB in its bytes. The last reply has `done = true`, the exit `code` and an `error`. A second waiting read gets `busy`.
- `exec.cancel {id}` stops the command.

At most 8 commands run at the same time, on their own worker pool, so they never stop a search. A new command gets `busy` when 8 run. A command stops when its Client closes, or when the Client sends no read for 60 seconds after the last reply. A finished command keeps its last output until a read takes it. Commands start with `process.start {kill_tree = true}`. On Windows the command and its children are in a Job Object, so a stop also ends a child that keeps the output open after the shell ended. On POSIX the process group does this.

`data/tools/agent-sessions/pi-device.cjs` gives a hosted Pi the Remote Tools `remote_read`, `remote_write`, `remote_edit`, `remote_bash`, `remote_search` and `remote_copy`. `pi.cjs` loads them when `ANVIL_TERMINAL_PROJECT` identifies a Project on another Machine. `ANVIL_PI_DEVICE=0` turns them off. `remote_copy` uses a separate Full connection for each transfer. Each request carries at most 1 MiB of file data. The receiver publishes the temporary file only after verification.

- For a paired Linux Project, Remote Tools connect to this PC's server with the owner token and `hello.paired` set to the Machine ID. Only the owner can request this route. The server opens a dedicated pinned TLS connection, checks the Machine ID, Linux OS and Full control, then relays frames. Pi does not unwrap the device credential. For Guests and Windows Work Permissions the tools use only `hello.relay` through the Reverse Dial file, so ending that grant stops them. In either case the reply must name the Project's Machine.
- Paths use the form of the other Machine, from its `hello`. A relative path starts at the Project's folder. On Windows a drive-relative or root-relative path is refused.
- Writes send the version of the last read as `base`. A lost answer fails the tool with a message that the other Machine can have done the request. The tools never send a write or a command again.
- `remote_edit` refuses a file that is not UTF-8. It keeps the BOM, and it gives old and new text the line ends of the file.
- Reads give at most 2000 lines and 50 KiB. Commands give their last 2000 lines.
- Before each turn, the extension adds the Project, the rule for the tools and the Project folder's `AGENTS.md` to the system prompt.

The Pi Machine serves the Terminal Sessions of a Project key of another Machine, such as a Pi for the laptop's Project. `terminal.list`, `terminal.attach`, `terminal.revive`, `terminal.snooze`, `terminal.close`, `projects.fold`, `chat.send`, the agent operations and the `pi.*` controls accept such a key for the owner and for each paired device with Full control (`session_key` in the service context). Such a device can already run any program on this PC. View devices, guests and Work Permissions never get this access. `terminal.snooze` and `terminal.close` need a session of the key on this PC, because the desktop also shows the other Machine's own Terminals there. `terminal.revive` does what the desktop does: without a conversation to resume, it starts Pi again in that session. A connection sends `hello` one time, so its identity never changes under its Terminal links and waiting lists. With `machines` and `sessions`, `projects.list` adds these Projects for the same Clients, with the key as `path` and the other Machine's name as `machine_name`. Other Clients never get a key where they expect a folder. The key must be canonical: a lowercase Machine ID and an absolute path with no `.` or `..` part and no nested key. Path comparison normalizes the whole key, so another form could name another Machine's Project. `pi.start {project, shell, scrollback_lines, cols, rows, cell_width, cell_height}` has a stricter rule (`machine_key`): only the owner, and the device whose Reverse Dial binding names the key's Machine, can call it. It starts the shell in `machine_project.work_folder(key)` and refuses a Machine without a live link with `not_dialed`. The Client types `pi`. An unread shell ends with its link, so a lost reply leaves no Pi.

Run `runtime/machine_reverse.lua`, `runtime/process_stream.lua` and `node --test tests/pi-device.test.cjs` after changes.

On Windows, `editor.call` accepts `workspace_state`, `pane`, and `open_file` through an authenticated Full Work Permission connection. The request names a served Project with a loaded editor endpoint. Pane moves cannot name another Project. Open File accepts only files under the Project root. The host identifies the caller's Pane from the returned Terminal Session ID. It does not send caller credentials or close privileges to the editor. Run `ui/control_transport.lua` and `runtime/machine_reverse.lua` after routing changes.

### File access and the Machine guard

`core.fs` holds the Project content of a Project process. `fs.use_machine(discovery, roots)` makes the process use a Machine. `roots` lists the Project's paths.

`core.machine_project` uses it when opening a Project on a Machine. It also turns on the Machine guard (`core.machine_guard`). The raw file functions then refuse relative paths and paths inside the roots.

Other absolute paths are local state, because a Machine serves only paths inside its Projects. A root can hold this PC's own folders: `USERDIR`, `DATADIR`, `EXEDIR` and the temp folder. An example is a Project at `C:\` or at the home folder.

The guard does not refuse paths in those folders, so the Client keeps its state and credentials there. `fs.on_machine` still names them Machine files. `fs.machine_file(path)` tells if a Buffer of the path reads and saves through the Machine.

A file in this PC's own folders and outside the guarded Project paths, such as the User Module, stays on this PC. Other paths go to the Machine, which refuses paths outside its Projects. The guard checks worker jobs before submission.

For `storage_save` and `storage_load`, the guard checks `userdir`, the only disk location those workers use. Storage encodes `module` and `key` as filename components. The saved `value` is data, not a file operation. These fields can contain Machine paths, so background Workspace saves can remember remote files. Relative and guarded Project paths remain invalid storage destinations.

For other jobs, the guard refuses payloads that name a Project path. The `bytes` and `text` fields hold file text, and `command_text` holds a command line that a worker finds in output without running it. So the guard does not check them. Do not send a path that the worker does not read. A new raw function that takes a path needs a wrapper in the guard.

A Project at a drive root, such as `D:\`, owns all paths on that drive.

### File lists, search and File Tree

On a Machine, `core.project_files` fills its normal entry from `files.list`, `files.stat` and a `files.changes` loop. Its subscribers see the same change batches as for a local Project. After an error, the loop scans the Project again.

A scan that fails, for example while the Machine is away, runs again each second, because only a scan gives the loop its sequence. `fs.on_machine(path)` tells if a path names a Machine file. `project_files.info(path)` is `system.get_file_info` for local paths.

For a Machine file it gives only `{type}` from the file list, without a wait. The file list leaves out ignored files, so `info` then reads the folder listings of `core.machine_folders`. `core.text_search.start` starts ripgrep like `core.process_stream.start`.

In a Project on a Machine, it gives a stream with the same methods that reads from `search.read`. Text Search uses it for each ripgrep run. The Machine stream stops asking for output while 2 MiB waits unread.

`read_until` reports the bytes that it takes through the stream's `ack`, as for a local process. The stream then asks again. The server ends a search after 30 seconds without a read.

A stream that fails, such as while the Machine is away, makes Text Search show "Text Search failed", not "No matches". The next query searches again. File Search uses `project_files.info` for its path checks.

On a Machine, it skips the local probe before a preview, and its create row makes the file through `core.file_ops`. `core.open_file` opens a Machine file as text. A line number in a File Search query does not filter a Machine's files, because their lines are not counted here.

With Include Ignored Files, a path query searches the Machine's file list, not this PC's folders or Everything. An absolute path outside the Project's paths and outside this PC's own folders gives no rows and no create row, only the status "This path is not in a Project of this Machine" (`path_search.off_machine`). This PC's file at that path is not the Machine's file, and the Machine refuses the path. With Full control and a Machine that has `projects.add`, the picker shows one row: Open as Project. The row sends `projects.add`, then opens the folder's Machine key, as `machine:open_project` does. Ctrl+Enter opens it in a new Window. A Machine that refuses the folder shows its reason. Other Project rows show no preview when this Project or the row's Project is on a Machine. Their Machine and this process's Machine can differ.

Opening a row goes to its own Project. `core.machine_folders` keeps folder listings from `files.list_dir` for code that lists folders without a wait. `list(path)` gives nil while a listing loads.

Its `watch()` has the methods of `core.dirwatch` and reports a folder when its listing arrives or changes. The File Tree uses it on a Machine, so it shows each folder after its listing arrives. Folder counts use the same listings.

`core.file_ops` creates, moves, copies and deletes files and folders, also to the Recycle Bin. For a Machine path each call is a request (`files.mkdir`, `files.move`, `files.copy`, `files.delete`, or `files.write` to create), and the calling coroutine waits. `file_ops.run(path, fn)` runs `fn` in a thread for a Machine path.

The server uses the same functions on its own disk. These methods need Full control. Their paths must be in a Project.

Editor file references use a local worker to parse text, but the Client resolves their paths against the Machine's file and folder lists. A same-named file on this PC is not a match. Live Terminal file links use the same lookup. Terminal Text and Quick Command output use `core.command_locations`: on a Machine its worker only parses the text, and the Client resolves the paths in a thread.

A Project root, or a folder that holds a Project root, cannot move or be deleted. A move or copy fails when its target exists. A Client waits on `files.changes` once for each Project.

A new wait ends the earlier wait with `replaced`. On a Machine the File Tree applies its changes in a thread. It then lists the changed folders again (`machine_folders.reload`), without a wait for the change notices.

While the changes run, the tree takes no edits and no second apply, because the new list replaces its text. A restored File Tree on a Machine waits for the listings of its saved folders, then restores them. No metadata tells that a saved folder is gone, so a gone root shows an empty tree.

The tree takes no edits until the restore ends. Up Directory and other folder changes stay in the Machine's Project. The folder above it is a folder of this PC.

`sync_path` does not resolve a Machine path on this PC. Rename (`editor:rename`) moves a Machine file with `file_ops.move`, then saves the Buffer's unsaved text. Delete and New Directory also use `core.file_ops`.

New Directory starts a relative name at the Project. Save As of a new Buffer checks the target with `file_ops.info`, so it asks before it writes over a Machine file. A File Tree delete that cannot reach the Machine shows an error and keeps the edit.

`file_ops.info` returns nil without an error for a missing local file. `system.get_file_info` marks this case with `not_found` in its third return value, so other path errors still stop Save As. Run `ui/buffer_save_as.lua` and `runtime/system.lua` after changes.

`common.path_suggest` lists Machine folders through `common.machine_listing`, which `fs.use_machine` sets. The listings arrive later, so the first suggestions can be empty.

### Downloads

`core.machine_download` copies a Machine's file to this PC's Downloads folder, then shows it in File Explorer or opens it with its default app. The command is `machine:download_file`. The File Tree, File Search, Terminal link menus and the [Binary File dialog](editing.md#binary-files) offer it. **Reveal in Explorer** is only for files of this PC.

It reads parts of 1 MiB with `files.read.range`, so the 16 MiB limit does not apply. An older Machine sends the whole file, up to that limit. The `download_part` worker writes a `.part` file next to the target. A name that exists gets a number.

The download fails if the size or time of the file changes before the end. A failed download removes its partial file and does not continue later. Run `ui/machine_filetree.lua` after changes.

### Markdown and images

A Markdown attachment on a Machine uploads the file from this PC into the note's attachment folder. The Obsidian attachment setting comes from the Machine. A file URI link to this PC is refused.

The link goes at the selection of the paste. An edit, a close or a new note name during the upload inserts no link, and a warning names the uploaded file. Live Preview binds no vault index on a Machine, and link completion offers no note names.

Both wait for the Index service. The vault index also ignores the load and rename of a Machine Buffer. An Image View of a Machine file reads its bytes through `core.fs` and loads them with `canvas.load_image_data`.

A restored Image View loads the same way, then applies its saved pan. Autoreload does not watch Machine files, and focus does not change the process's folder to a Machine Project. An image in a Machine note loads in a thread (`markdown/images.lua`).

It finds the path with Machine stats, in the same order as locally, then reads the bytes. Its subscribers hear when it is ready. A Machine file has no local file ID, so the Git changes baseline keeps none.

A Machine image has no local file to check, and a Machine note has no vault index. So `markdown/images.lua` subscribes to the Project's file changes. A change loads each failed Machine image again, and each image whose file changed.

A reconnect loads all Machine images again. Their subscribers hear the result. Run `runtime/machine_files.lua`, `ui/machine_file_search.lua` and `ui/machine_filetree.lua` after changes.

### Project identity

A Project on another Machine has a key: `anvil-machine://<Machine ID>/<path on the Machine>` (`core.machine_project`). The Sidebar, Shell App State, recent Projects and Workspaces use the key as the Project's path. Windows file functions reject it.

The shell uses the key as the Project's identity and passes it to the Project process with `--project`. That process connects with `fs.use_machine`: to this PC's own server when the ID is its own, or else to the paired Machine's record in `USERDIR/machines`. Inside the process, paths are native paths.

Project labels use `folder @ host` for a Machine Project and `folder` for a local Project. A Machine badge shows `@` even when the name does not fit. Until the paired address is available, the label uses a short Machine ID. Path Search matches the displayed address but opens the original key. Pairing grants access; it does not add all the Machine's Projects to Path Search. Use Machines → Browse Projects for the first open. After that, the Sidebar and Path Search list the Project on this PC.

Code that names this Project to the Sidebar or to other Projects uses `machine_project.root_key(path)`: Workspaces, Untitled recovery, recent Projects, Numbered Panes, Sidebar Tab drags, Pane transfers and Other Project search. Pane requests accept a key in their Project fields. Path normalization would change a key's separators, so Path Search and other code do not normalize a key.

`core.open_project_in_same_window` and `core.open_project_in_new_window` give a folder of this process's Machine its key (`machine_project.folder_key`). A Pane moves only between Projects of the same Machine, or between Projects of this PC. On a Machine, the target Project must hold each file of the Pane: each Buffer's file, each Image View's image and each File Tree's folder.

`machine:open_project` lists the paired Machines, then the chosen Machine's Projects (`projects.list`). On connection and reconnection, `projects.paths {project}` reads the Project Paths from the Machine's saved Workspace. The Client uses their labels, roles and read-only settings. File Search lists each external root through the Machine, not the Client's disk. External roots do not become Sidebar Projects or Terminal roots.

Change Project Paths on the Machine. Reopen the remote Project to load the new configuration. A Client cannot add a Project Path by sending a folder name. Only a Full control Client can add a whole Project, with `projects.add`. The server protects its Workspace storage from remote file operations. Servers without `projects.paths` retain the Client's Workspace behavior.

A Project on a Machine skips its Project module, Git, Git file changes and the symbol index until their services exist. The guard would show an error for each. Run the `launch-machine-project` shell probe after changes.

It opens this PC's own Scratch through its server and opens a file. It checks that the background Workspace save records that file before shutdown, without a guard refusal. The test server's owner is the test process, so a crashed test does not leave a server. [The file seam](../machines.md#the-file-seam-corefs) lists the Project content sites by feature. Run `runtime/machine_guard.lua` and `runtime/machine_buffer.lua` after changes.

The Buffer tests run with the guard on. Test helpers that stand for the Machine keep the raw functions from load time.

### Buffer loads, saves and recovery

On a Machine, `core.open_buffer` loads each file in the background. The Machine sends the bytes, and the `buffer_read` worker decodes them from its payload. A missing file opens as a new file.

When a file opens at a line or range, the Root Panel waits for the Buffer to load before it sets the selection. Only the last destination for each Editor applies. A failed or cancelled load discards the destination.

`Buffer:save` sends the whole file with the version that the Buffer loaded or saved last. The Buffer stays dirty until the Machine confirms. A save during another save waits, with its file, and sends after the reply.

A waiting plain Save saves the Buffer's file at its turn, which a Save As before it can change. It sends also when the text looks saved, because an encoding or line ending change does not change the text. A closed Buffer sends nothing more.

`MachineClient:request` refuses more than 16 MiB of bytes with `too_large`, because the server closes the connection of a larger request. A larger Buffer shows an error and sends nothing. A Save As over an existing file sends again with that file's version, as a local Save As replaces the file.

A file that changes again stops the Save As with an error, not the conflict choice, because that choice acts on the Buffer's own file. A refused save records the Machine's version in `buffer.machine_conflict` and calls `Buffer:on_machine_conflict`. Autosave shows its normal conflict choice there, without Save Copy.

Overwrite and Save as New File first call `Buffer:accept_machine_version`. Each save has a save ID. When its reply is lost, the Buffer stays dirty.

After the reconnect it asks `files.save_result`. On `unknown_save` the file's version decides: the sent bytes mean saved, the base means not saved, other bytes mean a conflict. The Buffer never sends the old bytes again.

A save that did not happen sends the current text to its file, also for a Save As of a clean Buffer, and the saves that wait behind it run after it. After each reconnect, each open Buffer reads its file again. A clean Buffer whose file changed reloads through edits.

A dirty Buffer keeps its text and gets a conflict. A save that went `offline` runs again, to the file that it named. So an offline Save As writes the new file, not the old one.

A save result that the Client finds after a reconnect also gets this check, because another program can have changed the file after the save. A successful Save As drops the old file's conflict. A reply marks only the sent text as saved.

After an edit or undo during the save, the Buffer is clean only when its text is the sent text, because the history can hold other text at the sent undo position. A reload from the Machine is ignored when the user typed during the read. The next save then meets any change on the Machine as a conflict.

Autosave keeps no local disk state for Machine files. Its disk state is the last conflict. Each dirty Machine Buffer has a recovery record in `core.storage` (`machine_recovery`, one key for each Machine and path).

It holds the text, encoding, line endings, base version and the sent version of the open save. An edit writes it after 0.5 seconds. A save writes it before the request leaves.

A clean Buffer deletes it, except while a save is unresolved: the Machine can have its bytes. For the same reason, the Buffer registry keeps a Buffer with an unresolved save after its last View closes. Records are written on the UI thread, as Untitled recovery is.

When a Machine file loads and has a record, the Buffer takes the record's text as one edit. The Machine's version decides: the same bytes mean clean, the base or the sent version mean dirty, other bytes mean a conflict. A Buffer that the user closes without a save deletes its record, and no due write or later reply writes it again.

A rename moves the record to the new name.

### Remote Terminals

Windows and headless Linux share the Terminal service (`core.serve_terminal`). `terminal.list {project, known, wait}` gives the running Terminal Sessions of a Project, newest first, with the record fields that the Sidebar shows, and the list's `revision`. A session with a `.closed` marker is not listed. Each session also has its `agent_name`, and `snoozed_until` while the Sidebar's saved Snooze time is in the future.

With the `terminal.revive` feature, `projects.list {sessions: true, deferred: true}` also lists saved sessions whose hosts ended. These have `deferred: true`, their title, activity, Agent Name, available Pi identity and any current Snooze, but no stale command or Agent Status. Listing never starts a host. Closed Panes stay excluded. `terminal.list` and the default Project list still report only live sessions.

`terminal.revive {project, terminal}` needs Full control. It checks the saved session belongs to that Project and is not closed. Like New Pi, it can load a Project without selecting it. The Project revives the existing View or opens the saved ID in a new Pane without taking focus. It uses normal desktop recovery, not a fresh `pi` command. The reply gives `terminal` and `pi` once the shell is ready. Pi connects separately. Anvil must be running on the desktop.

With `wait` and the current revision as `known`, the reply waits until the Project's list changes. A directory watch on `terminal-sessions` and `storage/sidebar` wakes the waits, so a waiting Client costs no traffic. A host that ends without a record write shows only at the next change in that folder, as in the shell's scan. The `terminal.list.wait` feature tells the Client that the server waits.

`terminal.attach {id, cols, rows, cell_width, cell_height}` connects the server to the session's host as one more Client (`terminal_link.connect`). The reply gives the `link`, the `session_id`, the `shell_pid` and the host's size. `terminal.start {project, cwd, shell, scrollback_lines, cols, rows, cell_width, cell_height}` starts a new host and attaches the device as its Controller (`terminal_link.launch`). The session belongs to `project`, but `cwd` can be any existing folder of the Machine, such as a Git worktree outside the Project. A shell can go anywhere, so a limit on its start folder would protect nothing.

Only Full control devices can start a shell. Its reply is the reply of `terminal.attach`. A new shell ends when its link ends before the device reads it, for example after a lost reply.

Nothing else knows its ID. `terminal.read {link}` waits for the host's framed records and gives up to 1 MiB of whole records in the bytes. `terminal.write {link}` sends records to the host.

`terminal.detach {link}` ends the link. The host keeps the session. The link checks each record that a Client writes, in C.

A Full control device can send input, resize, take control, clear, detach, close and end. A View device attaches view-only and can only detach. Its other writes get `forbidden`.

The host shows the paired device's name as the Controller's name. A full write buffer gives `busy`, and the Client sends again. The server closes a Client's links when the Client disconnects.

Each Client has at most 32 links. On a Client, `terminal_native.new {remote = true}` makes a session without a host. `core.machine_terminal.connect(client, session, id, start)` attaches it through `terminal.attach`, then `session:attach_remote(result)` connects it.

With a nil `id`, it starts a shell through `terminal.start`. A first attach that gets `not_found` also starts a shell, with the same `start` options. `attach_remote` gives the session one end of an in-process pipe pair (`terminal_link.c`).

The session's reader and writer use it as a host pipe. Lua carries the other end's records through `terminal.read` and `terminal.write`. After a disconnect, `core.machine_terminal` closes the pipe pair.

The session then waits in the reconnecting state, with no time limit, and attaches again with a new snapshot when the Machine returns. The session drops input while it waits. So after one second, the View dims its last screen and shows "Reconnecting to <Machine>" in its middle (`TerminalView:connection_notice()`). Its Sidebar row shows the same text in place of the agent status that the Machine last listed. A local Terminal that waits for its host shows "Reconnecting" by the same rule. A closed session sends its last record, such as CLOSE or DETACH, through the link after its pipe closes. The Client then sends `terminal.detach`.

A later `not_found` attach means the session ended on the Machine. The attach ROLE comes before the snapshot. The Client applies it with the snapshot, so a key that the user types when the screen shows goes out with its role.

In a Project on a Machine (`fs.machine`), each Terminal View runs its shell on the Machine. The View keeps no session record on this PC and uses no prepared shell. Workspace restore attaches the saved session ID.

When the View has no layout yet, `terminal.attach` requests `preserve_grid`. The host sends the live screen at its current size. A placeholder size does not resize the running program.

When the Machine no longer has it, a new shell starts in the saved folder, as a local restore does. Reopen Closed Pane does the same, because the Machine keeps no closed sessions. A shell that ended while this PC was away closes its View, as after an exit.

A failed start shows its error in the View. With Full control, a running Terminal can move between Projects of this Machine. The destination attaches and calls `terminal.move` before confirming the transfer. Without a loaded editor on the Machine, Pi can reach its attached desktop for explicit Project opens and Pane moves (see [Agent control](../agent-control.md)).

The shell's scan reads only this PC's records. So the Project process lists its Machine's sessions (`machine_terminal.sessions`), and its Pane report sends them as `terminals`. Each list waits on the Machine until a change, and the Client sends at most one list each 2 seconds. A server without `terminal.list.wait` answers at once, so it gets a list each 2 seconds. The Sidebar model adds them to the Project's Terminal Sessions, so they show agent status, age groups and attention as local sessions do.

A Dormant Project on a Machine lists none. A visible Terminal Tab takes the place of its session row. As in a local Project, a session in Pane history has a row only while it needs the user. A Sidebar click restores the existing View or attaches to the listed session.

Shared layout leaves carry a Pane ID as well as the file path or Terminal Session ID. Workspace save and Reopen Closed Pane keep this ID. Two Panes that show the same file keep their own Views when their order changes. Applying a layout detaches removed Terminal copies. It does not issue another user Close.

The Machine's layout can be older than the host's saved Workspace. So when the host opens a Project, a Pane closes only if another PC removed it. The server lists the IDs of those Panes in `removed`, until the next write from the host. A layout without `removed` has nothing new for the host, which keeps its Panes and publishes them.

A layout change matches the Pane ID before the file or Terminal Session. Navigation changes its current View and keeps its previous View in history. For a legacy write without IDs, the Machine reuses IDs for matching leaves and assigns the missing ones. Clients that read an ID-free layout from an older Machine wait for an authoritative ID.

A remote reopen reuses the matching Snoozed Pane. If the Sidebar still has a future deadline, the Project asks it to remove the Snooze. The Project waits for the saved deadline to clear before applying the layout.

An unfocused window runs only background threads, starting 5 seconds after its last redraw. A remote Terminal on another monitor must still show its output. So `core.machine_terminal` and the Machine Client run their loops in background threads. Output then wakes the window, as local Terminal output does. The `launch-machine-unfocused` shell probe checks this on a private desktop, where the window has no focus.

Three methods act on the desktop's Panes. They need Full control and a Project that is open on the desktop. The server sends each one to that Project's editor tools through the control hub (`hub:editor_call`). Another Project gets `not_loaded` or `failed`.

- `projects.fold {project, collapsed}` calls the `project` tool with `fold` or `unfold` in the Project's process. That process sends the fold to the Sidebar with `system.pane_request("sidebar", ...)`, as a Snooze does. A Project that no desktop Window shows fails with `not_loaded`.
- `pi.new {project}` returns the new `terminal`. On Linux it starts Pi in a PTY without a desktop. On Windows it opens Pi in the Project folder with `terminal_start` and the executable `pi`, and waits for its shell with `operation_read`. The desktop shows it as any new Pi (see [Pi launch](terminal.md#pi-launch)) and can use the prepared Pi. When no desktop Window shows the Project, the Windows server asks the first open Window to load it without focus, with the `project` tool, and waits up to 20 seconds. Without an open Window, it fails with `not_loaded` and "Open Anvil on the desktop first".
- `terminal.snooze {project, terminal, seconds}` snoozes the Terminal's Pane with the `snooze` tool, as the Sidebar does. Without `seconds`, it removes the Snooze.
- `terminal.close {project, terminal}` closes the Terminal's View with the `terminal` tool. A busy session keeps the desktop's confirmation, and the reply's `status` is `confirmation_required`.

Run `runtime/machine_terminal.lua`, `ui/machine_terminal.lua` and `ui/project_sidebar.lua` after changes. The runtime test uses a real host and a real server that shares the test's user folder. The UI test gives the server its own user folder.

Run `runtime/machine_serve.lua`, `runtime/machine_client.lua`, `runtime/machine_buffer.lua`, `anvil:machine-frame` and `anvil:launch-mode` after changes. Tests that need a fixed port must try ports until one opens: Windows reserves whole port ranges, and `get_port()` returns the requested port. Pass one file to each `--test-args`: the runner reads only the first path.

### Port forwards

In a Project on a Machine, `localhost` in a link names the Machine. `core.system_link` sends each `http` or `https` link to `localhost`, `127.0.0.1`, `[::1]`, `0.0.0.0` or `[::]` through `core.machine_ports`. Terminal links, Terminal captures and Markdown links all use `core.system_link`. On this PC's own Machine the link opens unchanged, because there a forward would connect to itself.

`machine_ports.forward(client, port)` listens on this PC's `127.0.0.1`, and also on `::1` when this PC has IPv6. It keeps the Machine's port number when that port is free here. Otherwise it takes another free port, and the opened link names that port. `0.0.0.0` and `[::]` become `localhost`. The forward ends when its Machine Client closes.

Windows lets a socket bind `127.0.0.1` while another program listens on `0.0.0.0` or `::1` with the same port. The browser can then reach the wrong program. So the forward first asks `net.port_listening(port)` (`src/tcp_listeners.c`), which reads the TCP listener tables of Windows. On other systems the bind itself refuses such a port.

Each connection to the forward opens a link with `ports.open {port}`. The Machine connects to `127.0.0.1` and `::1` at once and keeps the first connection that succeeds, because Windows takes about two seconds to refuse a loopback connection. `ports.read {link}` waits for bytes. `ports.write {link}` sends bytes and waits while the program reads slowly. `ports.close {link}` ends the link after the program gets the bytes that wait. A reply with `done = true` means that the connection ended.

Each direction has at most one request in flight. Each side stops reading while more than 1 MiB waits unsent. A Client has at most 64 links. The four methods need Full control. When nothing listens on the Machine's port, the browser sees a closed connection, and Anvil warns at most each 10 seconds.

An unfocused window runs only background threads, and the browser has the focus while you use the page. So the forward and the Machine Client run in background threads. Run `runtime/machine_ports.lua` and `ui/machine_terminal.lua` after changes.

## Project chat

`pi.models {project, terminal, instance}` returns Pi's conversation `instance`, its `model` and `thinking` level, and `models`: the models of Pi's `/model`, each as `{provider, id, name, levels, level}`. `level` is the thinking level that the model starts with. Pi's extension sends that list to the Machine when it changes; an older extension sends none, and the method fails with `not_supported`. `pi.configure {project, terminal, instance, provider, model, thinking}` switches the model, the thinking level, or both, and replies when Pi accepts the change. A level that the new model does not support falls to the nearest lower one. `agent_transcript` from a device takes `images`: Pi then saves each image of the page to `USERDIR/machine/images` and names it in the entry's `images`. `pi.image {project, terminal, name}` sends one. The server removes images from more than a week ago when it starts. The MCP tool does not offer `images`. All three methods require Full control.

`pi.models` also returns `commands`, the slash commands that Pi runs for a device (`{name, description}`), `compact_with_model`, and the Agent Name as `name`. The list has Pi's `/compact`, then the prompt templates and skills of `pi.getCommands()`. These only expand text. A message through `chat.send` whose first word names one of these commands runs it, as typed text in Pi's editor does, but only while Pi is idle; otherwise the send fails with the reason. Pi cannot tell beforehand whether a command opens a picker: an extension command is only a handler. A picker would open in Pi's Terminal, where the sender cannot see it. So all other commands, such as an extension's or Pi's `/tree`, fail with "Pi runs /tree only in its Terminal". Other text that starts with `/`, such as a path, goes to the model.

The Companion uses the model selector for model and thinking changes. It uses the context meter for compaction. Neither the command menu nor slash suggestions add shortcuts for these controls. They omit Pi's `/compact` when the context meter and `pi.compact` are available. You can still type `/compact` with optional instructions.

`pi.compact {project, terminal, instance, provider, model, instructions}` compacts Pi's context, and replies when Pi starts. Pi's compaction stops a running turn, so Pi refuses it while it works. Without a model, Pi compacts with its current model. With a model, Pi asks its extensions on Pi's event bus: it emits `compaction:with-model` with `{provider, model, instructions, accepted: false, done}`. An extension that compacts sets `accepted` to true at once, and calls `done(error)` when the compaction ends. Each report sends a probe, `{probe: true, accepted: false}`; `compact_with_model` is true when an extension accepts it. A Pi without such an extension does not offer the choice. The transcript's `context` (see [Agent control](../agent-control.md#read-another-pi)) reports the progress and the last error.

`pi.dequeue {project, terminal, instance}` takes the messages that wait for Pi back into its editor, as Pi's `app.message.dequeue` key does. It fails when no message waits. Pi gives extensions no function for its queues, so Anvil's Pi extension runs that action of Pi's editor. Images of a waiting message are lost; the sender attaches them again.

`pi.draft {project, terminal, instance, text, base}` changes the draft in Pi's editor, and `agent_transcript` with `format=json` and `draft` reads it as `draft`. So Anvil's Conversation and Pi's Terminal share one draft, and an extension that saves Pi's draft saves this one too. `base` is the draft that the sender saw last. Text that Pi's editor got before or after it since then stays; another change there makes the request fail. After any failure, read the draft again before the next change. An open Pi with an older extension refuses `pi.draft`, `pi.dequeue`, `pi.rewind` with `text`, and `chat.send` with `queue`, until it reloads. The transcript's `context` has `turn_since`, the Unix milliseconds when Pi started its current work.

`pi.rewind {project, terminal, instance, entry, text}` goes back to before the user's message `entry`, and stops a running turn. With `text`, Pi then gets that message in place of the old one, with the old one's images. `entry` can then also name an answer of Pi, and `part` counts its texts, which tool calls divide. Pi adds a copy of that answer with the new text on a branch of its own, without its tool calls and its thinking, and gets the message "Continue". Pi navigates its session tree only for a command, so Anvil's Pi extension registers `/anvil-rewind` and runs it. The request succeeds when Pi went back; after a failure, the sender still has the new text. The left branch stays in Pi's tree, and Pi's own editor keeps its text. The transcript's `context` also has `usage`: the session's tokens and cost as Pi's footer counts them, and `cache_hit`, the cached part of the last prompt in percent. An `agent_transcript` overview with `format=json` lists Pi's `commands`, each with its `source`; a prompt template of one line has its `text`.

`chat.read {project, after, wait}` returns a page of Project messages. It takes the same cursor as `external.read`. `chat.recipients {project}` lists registered External Agents and connected Pi conversations for the Project. `chat.send {project, recipient, text}` sends to an External Agent by `recipient.external`, or to Pi by `recipient.terminal` and `recipient.instance`. A message to a busy Pi steers it. With `queue` set to true, it waits until Pi finishes. A line with the path of an uploaded image becomes that image; with `literal` set to true, it stays a path. `chat.reply {project, parent, text}` uses the selected message's `request` as its parent and derives the destination from that message. All four methods require Full control.

The Machine accepts settled Pi text from the Terminal's authenticated loopback endpoint. It acknowledges result IDs to prevent duplicates on retry. A reply to Pi succeeds when the same conversation accepts the user message. A lost receipt leaves delivery uncertain. Check the conversation before retrying. External Agent replies use the agent's existing post and wait protocol.

During compaction, Anvil's Pi extension accepts messages into a queue for that conversation. Pi's Terminal queues typed input itself, but its extension API rejects prompts during manual compaction. The extension sends the messages in order after compaction ends, fails or stops. The first message starts a turn if Pi is idle. Messages that reach a running turn steer it. Pi looks idle while it prepares a user message's turn, so later messages wait until that turn starts, at most 10 seconds; they never start a second turn first. The queue lives in the Pi process and does not transfer to a replacement conversation. Slash commands keep their idle checks.

Run `tests/pi-control.test.cjs`, `runtime/machine_terminal.lua`, `runtime/machine_external.lua`, and `ui/external_agent_view.lua` after changes. Use the `project-chat` render scenario for a selected reply target and a draft.

### Pi subagents

An optional Pi extension can run subagents. Anvil's Pi extension (`pi-subagents.cjs`) asks for them on Pi's event bus. `subagents:read` with `{id}` gets `agents` synchronously: a row for each subagent with its title, status, model, times, cost, context and `session_file`. The row of `id` also has its live `text` and running `tools`. `subagents:act` with `{id, action, text, accepted: false, done}` sends `text` to a subagent or stops it. The extension sets `accepted` for a subagent that it runs, and calls `done(error)` once.

A JSON `agent_transcript` takes two more options from a device; the MCP tool does not have them. `subagents` is the `revision` of the last answer, or 0. The reply then has `subagents` with the rows that changed since, `revision`, and `more` when another read has the rest. `subagent` names one: the reply is that subagent's own conversation from its session file, with its row in `subagent`. A reply without `subagent` comes from an older extension and holds Pi's own conversation. Session file paths stay on the Machine. Tool results and notices about subagents have the IDs in `subagents`.

`pi.subagent {project, terminal, instance, agent, operation, text}` sends `text` to a subagent (`send`) or stops it (`stop`). A finished subagent goes on with the message. It fails for a subagent of another subagent.

## Companion (Android)

`android/` is the Companion's Gradle project (`io.github.dcostap.anvil`). It is a Client of the Machine server. See [Machines](../machines.md).

Home lists the Projects of each Machine. The title names the Machine that home shows, with the dot of its link. A tap on it opens a menu with each paired Machine and, last, Pair a Machine. Before the first pairing, the title is "Anvil", and home shows a centered Pair a Machine button. Home shows one Machine at a time. Projects that a desktop Window shows, or that run Terminal Sessions, come first. Projects and sessions sort by the time that a session last started to work, not by each step, so sessions that work at the same time keep their places. A session moves up when it starts a new turn. A session that the phone never saw start uses its last activity. The ID breaks ties, so the Machine's order does not move rows. The others fold into Last week, Last month and Older by their last activity, as in the desktop Sidebar. Tap a Project to fold its Terminal Sessions. A Project shows the desktop Sidebar's fold (`collapsed` in `projects.list`). For a Project that the desktop shows, a tap sends `projects.fold`, and the Sidebar folds the row in each Window and saves it; the phone keeps the new fold until the next list shows it. Another Project, a Machine without `projects.fold`, or a phone with View access folds on the phone only. A tap on an empty Project opens its menu, as a long press does. Pi rows show the model provider's mark, the Terminal title, its current step or status, and a time. A working Pi's title starts with a spinner glyph. The list gives only the frame of its last read, so the phone turns the glyph itself. The open session's row has a fill that fades in and out. The top screen and the screen behind it come from one keyed loop, so home keeps its state, and this fade, while it goes behind a screen and comes back. Older sessions fold beneath their Project after a week or a month.

The search button opens a field above the list. It matches letters in order against Project names and session titles. It also matches text in Project paths. A matching Project shows all its sessions. Search opens every group. Switching Machines or leaving the list closes the field and clears its text. Home keeps its Machine and each Machine’s scroll position.

When a Machine with no loaded Projects cannot connect, home shows "Can’t reach" with the Machine's short name, and the link tries again by itself. A Machine that refuses this phone shows its reason. Snoozed sessions fold at the end of their Project. A lost connection keeps the last list and shows "Reconnecting" beside the Machine's name, not an error. The last list is also saved in `projects-<machine>.json` in the app's files, so home shows it at once after a restart and while offline. Before it connects, the link checks the phone's network. Without a network, it fails at once with "This phone has no network connection". A Tailscale name (`.ts.net`) or address (100.64.0.0/10) without a VPN fails with "Tailscale is off on this phone". A change of network makes each link try again at once. A connection attempt waits at most 5 seconds. The Machine protocol does not report desktop Window ownership, Pane numbers or unread marks.

Home also lists a Project on another Machine when it has sessions on this one, such as a Pi that works on another person's PC. Its name is `Downloads @ ANN-PC`, as in the desktop Sidebar. Its `path` is a Machine key, not a folder here (`Project.elsewhere`). So it has no New Pi, New Terminal or Files, and the paths and image files in Pi's messages stay text: the same path on this Machine would name another file.

A long press opens a menu, as a right click does in the desktop Sidebar. A Project's menu has New Pi, Files and Copy Path. A session's menu has Open, Stop, Snooze or Remove Snooze, Close and Copy Agent Address. A running shell has Copy Terminal Address instead. Stop interrupts Pi with `agent_interrupt`. New Pi, Snooze and Close need Full control and the matching `hello` feature. New Pi opens the new conversation, which shows "Connecting to Pi" for up to 45 seconds. While Pi starts, you can write, attach files and send. A sent message shows "Waiting for Pi" and goes when Pi reports its conversation, also after you leave the conversation; the draft moves to that conversation. Actions for desktop Windows and Panes, such as Move to Window, do not show.

In **Pair a Machine**, scan the PC's QR code or enter its address, port and six-digit code. To add an address to a paired Machine, leave the code empty. The phone checks the certificate before sending its existing device credential. It also checks the Machine ID before saving the address. If you enter a fresh code, the server applies its access level. The phone proves ownership of its existing grant before the server updates it. Device names never identify grants. A change in access level closes old sessions.

The phone stores one record per Machine ID in `machines.json`. It keeps the host and port it last paired with, alternate routes, and one device credential and certificate pin. On connection failure it tries the next route with the same pin. Existing records keep working. To remove an unused grant from an older pairing, use **Revoke** on the PC. Anvil cannot identify old grants by name alone.

As on the desktop, the pairing uses TLS and saves the SHA-256 fingerprint of the Machine's certificate as `pin`. Later connections use TLS and accept only that certificate (`Pinning` in `MachineConnection.kt`), so a wrong certificate fails the handshake before the phone sends its token. The error is "The Machine at <host> has another certificate. Pair it again." A record without a pin, from before TLS pairing, connects without TLS until the user pairs again. `close` closes the plain socket under TLS, because the TLS close message is network work that Android refuses on the main thread; the reader thread then frees the TLS socket. The test "pairs and shows a waiting agent in its Project" in `companion/machines.lua` checks that the phone pins the server's certificate and refuses another one.

The device token is encrypted with an AES/GCM key in Android Keystore. Backups and device transfers leave out `machines.json`, because the key does not go with them. A record that the phone cannot read is left out, and the user pairs that Machine again. Pairing the same Machine again replaces its record, and its open notes use the new connection. The home screen uses the desktop Sidebar's Agent Status, such as "Needs you: Approve the edit". As on the desktop, a Pi with a step counts as working, also after its turn: Pi can wait for its subagents (see [Pi status](terminal.md#pi-status-and-model-icons)).

Toolbars, recording and playback controls sit at the bottom, above the keyboard and Android navigation. Search opens on the content side of the toolbar. Set `BOTTOM_BARS` in `Motion.kt` to `false` to put the bars back at the top. On a short window, such as a phone in landscape, toolbars are shorter. A new screen comes in from the right. Back, and Android's predictive back swipe, move it out to the right, and the screen before it shows behind it during the swipe.

With Full control, tap a Pi session to open its conversation. With View access, the tap tells you to pair again with Full control, because the Machine refuses agent methods from View devices. A tap on another Terminal Session opens its Terminal (see [Companion Terminals](#companion-terminals)). Wide screens keep the session list beside the conversation. The Companion reads the current branch with `agent_transcript`, including tool calls, older pages, and long entries. A message that the Machine cuts loads its next parts by itself, so Pi's text never folds behind a button. A cut tool row has Read more.

Home marks saved sessions without a host **Offloaded**. Tap one or long-press and choose **Resume** to revive that session. The row shows **Resuming…** until the desktop answers. The phone opens the resumed Pi conversation or the Terminal; choosing **Terminal** from a Pi row opens its TUI instead. A Snooze still hides the Pane on the desktop. Browsing, searching and notifications do not revive sessions. Older Machines show only live sessions.

Pi's Markdown shows rendered, with bullets, hanging indents, rules and tables. Inline code and highlights have translucent backgrounds, because Compose draws a span's background over the selection. A table column takes the width of its widest cell, and the columns give up width to fit the screen before the table scrolls sideways. A code block shows its language and a copy button, and long lines scroll sideways. Earlier messages load when you scroll to the top. Your messages and the text that ends each Pi entry show their time and a copy button. A finished answer keeps its controls even if steering starts more work without another message from you. Streaming text and introductions to tool calls have no controls.

Each tool call is one compact row, as in Pi's terminal: a check, a cross for an error, or a small spinner while it runs, then the tool's name and its first text argument. A path in the Project shows from the Project's folder. Rows of one run sit close together. A tap shows all arguments, the result and its time; diffs show in colour. A row or card that you open or close keeps its top in place, so you see the start of what opened. Each frame sets the open part's height and scrolls the list by the same amount, and the other rows do not slide while it moves. Results pair with their calls through `tool_call_ids` and `tool_call_id`. A Pi from before `tool_call_ids` sends no call IDs, so its results show on their own rows in Pi's order. Tools from Pi extensions show the same way. One tailored exception: the owner's Antigravity bridge reports each of agy's own actions as `agy_action`, and the row shows the Pi tool that does the same job, as the desktop's `tool-rows` extension does: `run` with the command, `read`, `edit` or `write` with the path, `grep` with the pattern. agy's status checks of its own tasks show only when they fail. Messages from other senders, such as tasks, show as folded cards. A summary card shows the summary's first goal; open, it shows the summary without its tags, with the files that it read and changed as lists. A reply that paid for a cache miss has Pi's notice above it, such as "Cache miss after 12m idle: 85k tokens re-billed (~$0.42)".

Send uses `chat.send` with the Terminal ID and the original conversation instance. The messages of one conversation go out one at a time, in order, so a message with files does not let a later one reach Pi first. The message shows at the bottom at once, with its delivery under it: Waiting for the connection, Sending, Sent (or Queued for Pi while Pi works), or a problem with Edit and Retry. A message that waits goes out by itself when the Machine connects, because no request left the phone. After a disconnect during a send, the message says "Delivery not confirmed" and does not retry by itself. Pi's transcript removes the message when it shows the same text, but only after `chat.send` started for it. A message that is older than the first page, for example after Pi wrote many entries while you were away, is found with a transcript search. When Pi starts a new conversation in the Terminal, the screen shows the new one. The draft and its attachments belong to the Terminal Session, so they stay. Sent messages belong to the conversation instance; those that the old conversation did not accept go back in the composer, before the draft. While Pi works and the draft is empty, the send button stops Pi.

With `pi.background`, the Companion asks for running commands on live `agent_transcript` reads. `background` is an empty string for the list or the ID of the command you tapped. Pi emits `background-processes:read` with `{id}`; the optional extension fills `processes` synchronously. Only the selected command sends its command line, working directory and recent output to the phone. Commands stay above the composer until they finish or the connection closes. Without the extension or running commands, nothing shows. A yellow dash marks a wait interrupted by steering or timeout, a stopped command, or a foreground command moved to the background. A failed command gets a red cross even if the wait itself succeeded.

An empty draft offers the next prompt that a Pi extension predicts, in a row above the text field. A tap puts it in the draft and does not send it. The row hides while Pi works, while a sent message waits for the transcript, and when the draft has text or files. On each live transcript read, an idle Pi emits `prompt-suggestion:read` with an empty request, and the extension sets `text` synchronously. The owner's `selection-editor` extension gives the ghost text that Pi's own editor shows, so text typed in that editor also hides the row on the phone. Without such an extension, nothing shows.

During compaction, the transcript says **Compacting** instead of **Working**. The composer keeps showing context use. A queued message says **Queued until compaction finishes**. The transcript marks each completed compaction with **Context compacted** and the time. Tap the card to read the summary and the token count before compaction, if Pi recorded it. A branch summary has its own label.

The phone saves each Terminal Session's draft while you type and when the app goes into the background. A sudden stop can lose edits since the last save. Before `chat.send`, the phone saves the message and marks delivery as uncertain. If this save fails, the phone does not send. On restart, messages that never started delivery return to the composer. An uncertain message waits for the transcript instead of sending again. Recovery loads attachment names first and reads file contents only when needed. Drafts for closed sessions expire after 30 days without a change. Backups and device transfers exclude the `drafts` folder.

The conversation's toolbar has a folder button, which opens the Project's files, and a More button, which opens the session menu of home without Open. The folder and More buttons, the model and the context use first close the keyboard, then open their screen or sheet, so the two do not slide at the same time.

A draft that starts with `/` lists Pi's commands that match it; a tap puts the command in the draft. Commands in the plus button's menu lists all the commands, with their descriptions. A pick puts the command before the draft's text. A draft that only types a command, such as `/he`, gives way to the pick. A command that Pi runs leaves no message, so its row goes when Pi accepts it.

The plus button opens a menu with Camera, Photos, Files, Recordings and Commands. The menu does not take focus, so the keyboard stays open; a tap outside it or Back closes it. It adds photos from the camera or the photo picker, and files from the system file picker. A photo from the camera opens an editor that crops, turns and draws on it; a tap on a staged photo edits it again. Photos shrink to 2048 pixels on the long side, as JPEG, or PNG for a PNG. Some phones save screenshots without their last bytes; the decoder keeps such a partial image, so the new encoding is complete. An image that Android cannot decode goes as it is. Ordinary files go to the Machine with `files.put_temp` before the message, once, and the message names each path on its own line, as a paste in a desktop Terminal on a Machine does. In the transcript, those paths show as file chips. An image can also come from the keyboard or the clipboard. Pi's extension sends a pasted image from the phone inline, as an image of the message, when the model reads images; a model without image input gets the path. A PNG or JPEG without its end marker also stays a path, because Pi drops an image that it cannot decode. Other apps can share text, photos and files with Anvil, as `content:` URIs; the app refuses a file path. Home then asks for the Pi session, and the conversation takes them into its draft.

Images show in the conversation: the images of your messages, images in tool results such as a `read` of a PNG, and image files that Pi's text names, such as `out/chart.png`. A path without a drive is in the Project, and `files.read` reads only Project files, so other paths show nothing. An image that did not load tries again when the Machine connects. The phone checks a missing image again after a minute, and reads an image file again after a minute, because Pi can make it again. A tap opens an image over the whole screen; pinch or double tap to zoom.

File and folder paths in Pi's messages show as links when the Machine has `files.locate`. Absolute and relative paths link, also with a line suffix such as `src/main.c:42`, but only when they exist in a Project. With Full control, a file outside the Projects also links, such as one in a Git worktree that is not a Project. A note there opens as read-only text. A tap opens the file menu of the Files screen: Open for a folder, note, image or text file, then Open With, Share, Download and the copy actions. The label of a Markdown link, such as `[Rain](C:/out/day%20rain.jpg)`, links to the file of its target by the same rule. The phone sends these targets to `files.locate` as quoted lines before the text. `http`, `https` and `mailto` links open in the phone's browser or mail app. A label that a tap cannot open, such as of a missing file, shows as plain text. Without `files.locate`, no path links. The phone keeps the links of the last 256 texts. Run `./gradlew testDebugUnitTest` for `FileLinksTest`.

The composer floats over the end of the conversation as a raised pill, and the list scrolls under it. Around and under the pill, the list shows blurred on Android 12 and later, and behind a more opaque strip on older phones. The composer shows Pi's model and thinking level. A tap opens a picker with the thinking levels of the model and the models of Pi's `/model`, with a search for long lists. A choice applies at once, as `/model` in Pi does, and the session keeps it.

Beside the model, the composer shows the context use as Pi's footer does, such as `14.1%/400k`, in the warning colour above 70% and the error colour above 90%. A tap shows the tokens, automatic compaction, the session's tokens and cost as in Pi's footer, and Compact. Compact with model shows when a Pi extension offers it (`compact_with_model`), and lists the models of Pi's `/model`. Both buttons work only while Pi is idle. With `limits` in the context, the sheet also shows the account's 5-hour and weekly use, each with its reset, and the age of the data when it is 10 minutes or more. When a limit that has not reset is above 80%, the meter shows the fullest one first, such as `7d 84%`, in the warning colour, or the error colour from 95%. A compaction that fails shows its reason above the composer.

The list follows the newest message while it shows the bottom. A scroll up stops that until you return to the bottom. The activity handles rotation and theme changes itself, so they keep the open screen and drafts.

It sends `projects.list {sessions: true}` again every 2 seconds while a screen shows the list. Home lists only the Machine that it shows. Home and the conversation share one loop for each Machine. An older Machine gives no `sessions`, so the app sends `terminal.list` for each Project. The link keeps the last list, so home shows it at once after a conversation. Connections run only while the app shows. A lost connection retries with a growing delay, up to 5 seconds. A network can drop a connection without a close, for example while Android freezes the app. So a connection with no answer for 4 seconds gets a `ping`, and no answer to it closes the connection. When the app returns, each link pings at once.

Files lists a folder of the Project (`files.list_dir`) with each entry's size and time. A folder shows its last listing at once, also offline. Folders come first; the menu sorts by name, date or size and shows or hides dot entries. The search button filters the folder by name. A tap opens a folder, a note, an image over the whole screen, or a text file with line numbers. Another file up to 512 KiB opens as text unless it holds NUL bytes; a larger one opens its menu. A long press opens the menu of the entry: Open With, Share and Download for a file, then Copy Path, Copy Relative Path and Copy Name. With Full control, it also has Rename (`files.move`) and Delete (`files.delete` with `trash`). The folder's menu has New Folder (`files.mkdir`), Upload from the phone (`files.write` without `base`, which refuses a name that is there) and the copy actions.

Open With streams the file from a Machine with `files.read.range`: the other app gets a content URI from `MachineFiles` at once, and each read gets the 1 MiB part that it needs. The provider keeps the last 8 parts of each open file. While another app has the file open, the Machine's link stays connected, also with Anvil in the background. A read waits up to 20 seconds for a link that connects again. Share and Download, and Open With on an older Machine, copy the file to the app's cache, which keeps files for a day, and give it through the FileProvider. With `files.read.range`, they read the file in 1 MiB parts, so a file of any size loads. While a file loads, a bar beside the toolbar shows its name and progress. The screen stays usable; Back or the cross stops the load. Download saves it in Downloads/Anvil. Files move whole, so the Machine's limit of 16 MiB applies. A request over the Machine's limits, 64 KiB of JSON or 16 MiB of bytes, does not go out, and the phone shows the limit. A note opens in a text field with Live Preview.

`markdown_styles.c` parses the note with the desktop's `markdown_parser.c` and `markdown_extensions.c` and returns styled ranges in UTF-16 units. Kotlin applies them as styles only, so the keyboard sees the real text. Syntax markers hide unless the focused field's selection is in their element.

The Companion keeps the note's CRLF and BOM, and refuses text that is not UTF-8. A note saves 1 second after the last edit, with `files.write` and the version that it read as `base`. A conflict asks the user: Keep mine or Use theirs.

A save whose answer was lost compares the file's version with the SHA-256 of the sent text after the reconnect. Each unsaved note has a recovery record in `files/recovery`. A recovered note saves when its Machine connects.

A clean open note checks `files.stat` every 2 seconds and reads the file again when it changed. Without Full access, notes are read only. Wikilinks do not open notes yet.

The frames use the desktop's codec, `src/machine_frame.c`, through the JNI binding `machine_frames.c`. CMake compiles it from `src/` and copies no files. Kotlin owns the socket, the JSON and the screens.

### Read aloud

With Full control, tap the speaker next to Copy under a completed Pi reply. The Companion sends the text of that reply to the Machine. It removes Markdown markers, keeps link labels and skips code blocks longer than three lines or 160 characters. It does not send the conversation, tool results or a new message to Pi.

The Machine sends the text to Google. Check the [Gemini API data terms](https://aistudio.google.com/docs/terms) before you use this with private replies. `audio.speak` accepts up to 64 KiB of UTF-8 bytes and makes one `gemini-3.8-flash-lite-tts` request with the Winchester English voice `en-gb-assistant-1`. The model has its own token limits. The Machine rejects incomplete audio instead of reading only part of the reply. FFmpeg converts the complete WAV to MP3 for the return trip. Stop cancels a pending job with `audio.cancel`. Google can still count a cancelled request against the project's quota.

The player stays visible across screens. Use it or Android media controls to pause, resume, seek or stop. Tap the speed in the player to select 0.5× to 2×. The phone remembers the speed for later replies. A speed change does not resume paused audio or request new audio. Recording stops playback. The phone reuses audio from its private cache for up to a day. Android can remove cached files sooner.

Each Windows Machine needs Node.js 18 or later and FFmpeg with `libmp3lame` on `PATH`. No Pi extension is necessary. To enable the speaker, save a Gemini API key under `USERDIR/machine` and restart Anvil. Run this in PowerShell as the user who runs Anvil. Replace `USERDIR` with the actual folder. Do not copy the encrypted file to another PC. Windows protects it for this user on this PC.

```powershell
$key = Read-Host 'Gemini API key' -AsSecureString
$key | ConvertFrom-SecureString | Set-Content -Encoding ASCII -LiteralPath 'USERDIR\machine\gemini-tts.key'
```

Without the credential or the required programs the Machine omits `audio.speak`. Run `runtime/machine_serve.lua` and the emulator tests `MachinesTest#readsOnlyTheReplyAndReplaysItFromCache` and `MachinesTest#hidesSpeechOnMachinesWithoutIt`. These tests do not contact Google.

### Recordings

Tap the microphone on home or in the composer. `RecordingService` starts only from the visible app. It needs no Machine or Pi session. The service requests temporary exclusive audio focus so other players can pause until the take ends, including during recording pauses. Players decide whether to resume. The microphone service continues across screens, in the background and with the screen locked. The bar shows microphone peaks and elapsed time. The bar and notification have Pause, Resume and Stop. Allow notifications to use those controls outside Anvil.

Each new take is a private Ogg file with mono Opus at 48 kHz and a target of 24 kbps. Recording stops at one hour or just below 15 MiB, whichever comes first. The library hides the file until capture ends and still supports older M4A takes. On an error, Anvil keeps nonempty files, but playback may fail if Android did not finish the file. The `recordings` folder also holds the duration and peak samples. Backups and device transfers exclude it. A take from the composer's microphone goes into that conversation's draft when it stops, as a copy, and that conversation opens, or opens when you return to Anvil. A take from home goes into no draft. Stop does not upload, transcribe or send anything. If you stop outside Anvil, the notification offers Play, and Attach for a take from home.

Open Recordings on home or under **+**. The newest recording comes first. Play previews it. Tap a row to attach a copy, or hold the row to share or delete it. From home, choose the Pi session after the recording. Use Files for other recordings. Removing a draft attachment keeps the original. Deleting the original keeps draft copies.

A sent recording shows a player in the conversation while the phone keeps the original. The player also finds the original after the Machine converts `voice-N.ogg` or `voice-N.m4a` to `voice-N.mp3`. Other audio files, and recordings that the phone deleted, show as file chips.

Only Full control permits the optional audio methods. With the Pi `audio-input` extension, the Machine lists `audio.input` in `hello`. The Companion quotes each audio path as `@"path"`. With FFmpeg, Send uses `audio.attach` to convert Ogg or M4A to MP3. The MP3 from Ogg uses 32 kbps so an hour fits in 15 MiB. If the converter is busy, fails or is missing, Send uses the original file. Originals go through `files.put_temp`. Pi can give the model audio or use a local transcript. The Machine can remove temporary files after seven days. Later native playback by Pi needs the Machine copy. Without the extension, Send uses ordinary file paths.

**Audio actions → Transcribe** sends only the selected attachment to the connected Machine. `audio.transcribe` runs the Pi Whisper worker with Node.js, FFmpeg, `transcribe-cpp` and Whisper Large v3 Q4_K_M. The Machine returns UTF-8 text. The Companion keeps the connection open while the app is in the background. It appends the text to the latest draft and removes that attachment. No model request or `chat.send` occurs. Cancel uses `audio.cancel`. A failure or cancellation keeps the attachment. The Machine runs one audio job at a time and cancels work on disconnect or after an hour.

Run `./gradlew testDebugUnitTest` for `ComparableTest`. On the emulator, run the seven `MachinesTest` recording, transcription and audio attachment tests. They start at `keepsRecordedAudioWhenTheServiceStopsUnexpectedly` and end at `sendsAudioAsAnOrdinaryFileWithoutThePiExtension`. Set `ANVIL_TEST_FFMPEG` to the absolute path of the FFmpeg executable when running `runtime/machine_serve.lua` to test both conversions.

### Followed Sessions

Notify me in a Pi session's menu makes it a Followed Session; Stop notifying ends it. Its home row shows a bell. `Swarm` belongs to the app process (`Swarm.of`), not to the Activity. A Machine stays connected while the app shows or while it has a Followed Session. While the app does not show, home stops its list and a quiet connection pings once a minute. `Swarm` sends Compose state changes itself, because `snapshotFlow` gets none without a window.

`FollowService` is a `specialUse` foreground service. It runs while any session is followed, and the app starts it while it shows, because Android refuses a start from the background. For each Project with a Followed Session, it lists the sessions with `terminal.list`, then waits for each change with `known` and `wait`. A Machine without `terminal.list.wait` gets a list every 5 seconds. Each Followed Session has one ongoing notification with home's title, step or status, and time. It is silent until Pi has an outcome. While Pi works, Android counts the time itself. The Project shows below, or "Reconnecting". The first session's notification is the service's own. A tap opens the conversation, and a swipe stops following the session. Notifications change at most once a second.

When Pi finishes, fails or asks (done, error or blocked), the session's notification moves to the high-importance channel and alerts once. It shows Pi's last answer from `agent_transcript`, with Full control, or the error or question. There is no second notification. An outcome is the state and its `agent_since`, so each turn tells once, also when the phone did not see it work. It tells only after the outcome held for 10 seconds (`Settle`), so a gap between two runs, such as a session move, tells nothing. A partial wake lock keeps the phone awake for that time. The open conversation is seen: its outcome is no news. Opening the conversation or a new run turns the alert back into the silent notification. `follows.json` keeps each session with its last told outcome. A session that ends, or a Project that the Machine no longer serves, stops being followed.

A foreground service keeps its network and wake locks in Doze (`NetworkPolicyManager.FOREGROUND_THRESHOLD_STATE`, `PowerManagerService.setWakeLockDisabledStateLocked`). Some phone makers stop it anyway; the user can then turn off battery optimization for Anvil. After the user stops the app in Android's Task Manager, or after a reboot, following continues when the app opens. Run `./gradlew testDebugUnitTest` for `SettleTest`, and `MachinesTest#notifiesWhenAFollowedPiFinishes` on the emulator.

### Companion Terminals

A tap on a Terminal Session that is not Pi opens its Terminal. A session's menu has Terminal, which also shows Pi's TUI, and a Project's menu has New Terminal (`terminal.start` in the Project folder with the default shell). Both need `terminal.attach` or `terminal.start` in the Machine's features.

The screen is a Client of the session's host, as a desktop remote Terminal is (see [Remote Terminals](#remote-terminals)). `RemoteTerminal` in `TerminalNative.kt` attaches with the screen's size, then loops on `terminal.read` and sends queued records with `terminal.write`, in order. A lost connection or link detaches the old link and attaches again with a new snapshot. Leaving the screen sends `terminal.detach`. A session that ends, an attach that gets `not_found`, or records that the client cannot read show the reason over the screen. A refused write drops its records; a TAKE in it is asked again at the next key.

`cpp/terminal_client.c` is the client. It reads the host's records into a Ghostty model as `src/api/terminal_native.c` does: the ROLE and the snapshot (REPLAY to REPLAY_END), then OUTPUT. It sets the host's model options, the desktop's terminal colours and a dark colour scheme. Only the Controller answers terminal queries. It encodes keys with Ghostty's key encoder, so they follow the program's modes, and pastes with bracketed paste when the program asks. It gives Kotlin a frame of the visible cells.

The phone attaches as a Viewer when another Client controls the session, and shows the Controller's grid scaled to its width, with the bottom in view. A tap, Take Control or a key sends TAKE with the phone's size, so the program redraws for the phone. A session without a Controller makes the phone its Controller at once. With View access, the phone only watches.

`TerminalView.kt` draws the cells with the desktop's JetBrains Mono, which Gradle copies from `data/fonts` into the APK's generated assets. A drag or fling scrolls the scrollback; two fingers change the font size and the grid; a long press selects a word, with handles, Copy, Paste and Select All. A hidden text field takes the keyboard's input without suggestions, so each key goes to the program at once. Keyboards that delete through the input connection send one Backspace for each deleted code point (`TerminalInputConnection`). While the keyboard shows, a key bar gives Esc, Tab, sticky Ctrl and Alt, arrows, Home, End, Page Up, Page Down and Paste.

The view, the input connection and the frame code come from t3code's Android terminal (MIT). A program's clipboard write (OSC 52) does not reach the phone yet.

CMake builds `libghostty-vt.a` with Zig from `subprojects/ghostty`, the desktop's revision and patches, for each ABI, and links it into `libanvil_companion.so`. Zig's allocator uses ELF thread-local storage, which Android supports from API 29, so `minSdk` is 29.

Tools: the Android SDK in `%LOCALAPPDATA%\Android\Sdk`, NDK 30.0.16248370, CMake 4.1.2, platform 37, JDK 17 or later in `JAVA_HOME`, and the desktop's Zig 0.17.0 from `scripts/ensure-zig.sh` (or `ANVIL_ZIG`). Configure the desktop build first, so the Meson subprojects and Zig's package cache exist. Set `ANDROID_HOME`, or `sdk.dir` in the ignored `android/local.properties`, when you call Gradle directly. The Gradle wrapper checks the distribution's SHA-256.

Build with `./gradlew assembleDebug` in `android/`. Test on an emulator, never on the user's phone. Run instrumented tests with `scripts/android-test.sh`, for example `scripts/android-test.sh -e class io.github.dcostap.anvil.TranscriptTest`. The script needs no setup on a new computer. It finds the SDK in `ANDROID_HOME` or the default folder, and uses a running emulator. Without one, it starts the AVD `anvil-test` and stops it at the end. It creates that AVD from the newest installed x86_64 system image with API 29 or later. Its other arguments go to `am instrument`.

Run `scripts/android-test.sh --keep` to install the app and its test APK and keep the emulator running. Then run `anvil:lua-runtime --test-args tests/lua/companion/machines.lua`. The suite starts a real server and a Terminal with a waiting agent. It checks pairing, certificate pins, route fallback, notes, Pi and Terminal control.

Run `MarkdownStylesTest`, `TranscriptTest`, `TerminalInputTest` and the `MachinesTest` methods that use `fakeMachine` or no Machine with `am instrument` on the emulator. These include the loading test, `showsAnUnreachableMachineCalmly` and the menu tests. None needs a desktop server. The loading test holds the first Project list reply and checks the placeholder on home. The default suites do not run these checks.

It skips when no emulator has both APKs. Run it after changes to the app or to `hello`, `projects.list`, the `terminal` methods or the `files` methods. The connection logs with the tag `AnvilMachine`.

Read them with `adb logcat -s AnvilMachine`.
