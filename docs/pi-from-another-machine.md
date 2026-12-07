# Pi from another Machine

This document is a plan. Nothing in it is shipped. It extends [Machines](machines.md).

## Goal

Use Pi on a Machine that has no Pi and no provider logins. Pi runs on another Machine, such as the main PC, with all of its extensions, tools and logins. Its device tools read files and run commands on the Project's Machine, such as a laptop. Anvil on each PC shows the same session.

Example: the laptop opens `C:\notes` as a local Project. The user starts **New Pi on Main PC**. Pi runs on the main PC and edits files and runs commands on the laptop.

## Model

- **Pi stays complete.** It starts as a normal Pi, with all of the owner's extensions, custom tools, skills and settings. Its normal tools act on the Machine that runs it.
- **Anvil adds device tools.** Anvil's Pi extension (`data/tools/agent-sessions/pi-control.cjs`) adds `device_read`, `device_write`, `device_edit`, `device_bash` and `device_search` to a session that has a device target. These tools act on the Project's Machine.
- **New names, not replacements.** The owner's custom tools already replace `read`, `edit`, `write` and `bash`. New names prevent two extensions from claiming one tool.
- **Pi knows that it uses two computers.** Its instructions get one paragraph that names the Project's Machine and folder, tells it to use the device tools for them, and says that its normal tools act on the Machine that runs it.
- **Pi's working folder is empty.** Pi starts in a private, empty folder on the Machine that runs it. A normal tool with a relative path then fails with "file not found", and does not read a file on the wrong Machine.
- **The Project folder's `AGENTS.md` comes from the Project's Machine.** The extension reads it through the device link and adds it to Pi's instructions as text. It never loads extensions or skills from the Project's Machine.

A vanilla Pi gets the same device tools. The owner's extensions need no change. Later, an extension can call the device link itself, for example to run Everything search on the laptop.

## User interface

### Commands

- **New Pi** keeps its meaning: Pi runs on the Machine that owns the Project.
- **New Pi on X** is one command for each other Machine that can run Pi for this Project: it is paired, connected and has the reverse permission. Pi runs on X with device tools for this Project.
- Without such a Machine, the menu and the Command Palette show no **New Pi on** command.
- Anvil remembers no default and detects no Pi or login. If Pi on X fails to start, the Pane shows Pi's own error.
- Each **New Pi on X** is a separate command, so the user can bind a key to it.

### On the laptop

The Project is a normal local Project. Terminals in it run on the laptop. The Pi Pane looks like any Pi Pane. Its tab shows a badge with the Machine that runs Pi, such as **⇄ Main PC**. A file that Pi edits reloads in its open Buffer as usual.

### On the main PC

The Sidebar shows **notes @ Laptop**, as for any Project on another Machine. The File Tree, search and Buffers use the laptop's files. Terminals in this Project run on the laptop. The same Pi session shows as a Pane with the badge **⇄ Laptop**.

### On the phone

The session shows under the main PC like any other Pi session, with the name of the Project's Machine and the folder.

### When the Project's Machine goes offline

The session keeps running on the Machine that runs Pi. The badge shows that the Project's Machine is offline. A device tool fails with an offline error. It never falls back to the Machine that runs Pi. When the link returns, the session continues.

## Reverse dial

Each desktop Anvil already runs `anvil serve`, so the laptop already serves its Projects. The main PC needs a Client connection to that server.

- The laptop opens a second connection to the main PC, on the existing pinned TLS pairing.
- After `hello`, the roles change: the main PC becomes a normal Client of the laptop's server through that socket. On the laptop, Anvil connects the socket to its own server on loopback.
- The laptop needs no Tailscale Serve and no open port.
- The frame protocol does not change. All Machine services work in the reverse direction.

### Reverse permission

- On the laptop, the user turns on **Let Main PC work on this PC** one time. **Share this PC** shows the permission with the paired devices. The user can revoke it there.
- The permission covers the whole Machine, as a pairing does. It gives Full control: device tools can write files and run commands with the rights of the laptop's user account.
- Records paired without a TLS pin cannot get the permission.

### Security checks

- The reversed connection arrives on the laptop's loopback. Its `hello` carries the token of the reverse permission. It never gets local-owner trust. A test must prove this.
- Audit each check that treats "same PC" as special, such as the Terminal Controller rule for a Client on the host's own PC. No check may use a loopback address as proof of the same PC.

## Device tools

| Tool | Machine API |
|---|---|
| `device_read` | `files.read` |
| `device_write` | `files.write` |
| `device_edit` | `files.read`, then a conditional `files.write` with the read version |
| `device_bash` | New `exec` operation: runs a command in a folder, streams its output and returns its exit code. Needs Full control. |
| `device_search` | `search.start` and `search.read`, with the bundled `rg` of the Project's Machine |

Rules:

- Paths stay in the form of the Project's Machine. The Project's Machine resolves them with its own rules.
- After a lost reply, the result is "outcome unknown". Anvil never sends a write or a command again.
- A failed device tool never runs on the Machine that runs Pi.

## Session ownership

Decide this in a design note before the device tools. The starting rule:

- The session record lives on the Machine that runs Pi. It holds the device target: the Project's Machine ID and the folder.
- A Pane that shows a Terminal of another Machine is local to each PC. It is not part of the Project's shared layout, as Untitled, Snoozed and tool Panes are not. The laptop and the main PC each hold a Pane for the same session. A move of the Pane on one PC does not move it on the other.
- Revival must keep the device target. Today, revival rebuilds only the program, the script and `--session` (`data/plugins/terminal.lua`). A session that loses its target must not start as a normal Pi in the empty folder.

## Limits

- Editor operations, such as `pane` and `open_file`, do not reach the laptop's Anvil yet. Today only agent operations go to other Machines.
- Two Machines can both have the same path, such as `C:\Projects\x`. A normal tool with that absolute path acts on the Machine that runs Pi. The instructions and the badge make this rare.
- Android can follow sessions. The phone as a Project's Machine needs the Companion to serve its files through the reverse dial.

## Order of work

1. **Reverse dial.** The main PC opens **notes @ Laptop** as a Project on another Machine. Include the token test and the "same PC" audit. This step is useful without Pi.
2. **Design note** for session ownership, the Pane on each PC, revival and the **New Pi on X** commands.
3. **Device tools**, with the `exec` operation. Test with two Windows PCs that hold different files at the same path. Each device tool must act on the laptop, and the main PC's file must not change.
4. **New Pi on X** on the laptop, with the badge.
5. **Editor operations** routed to the laptop's Anvil, so Pi can split Panes there.
6. **The phone as a Project's Machine**, with basic file tools and the basic Android shell. No bundled programs.

## Open questions

- Is step 6 part of this plan, or is it enough for now that the phone can follow sessions?
- A glossary term for "the Machine that runs Pi" and "the Project's Machine". Record agreed terms in `CONTEXT.md`.
