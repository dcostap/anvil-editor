# Pi from another Machine

This document describes the implementation and its limits. Automated tests use isolated Machine servers. A live test with two PCs and a vanilla Pi is still pending. See [Machines](machines.md).

## Goal

Use Pi on a Machine that has no Pi and no provider logins. Pi runs on another Machine, such as the main PC, with all of its extensions, tools and logins. Its Remote Tools read files and run commands on the Project's Machine, such as a laptop. Anvil on each PC shows the same session.

Example: the laptop opens `C:\notes` as a local Project. The user starts **New Pi on Main PC**. Pi runs on the main PC and edits files and runs commands on the laptop.

## Model

- **Pi stays complete.** It starts as a normal Pi, with all of the owner's extensions, custom tools, skills and settings. Its normal tools act on its Pi Machine.
- **Anvil adds Remote Tools.** `data/tools/agent-sessions/pi-device.cjs` adds file, command, search and copy tools to a hosted Pi.
- **New names, not replacements.** The owner's custom tools already replace `read`, `edit`, `write` and `bash`. New names prevent two extensions from claiming one tool.
- **Pi knows that it uses two computers.** Its instructions get one paragraph that names the Project's Machine and folder, tells it to use the Remote Tools for them, and says that its normal tools act on its Pi Machine.
- **Pi works in a work folder.** Pi starts in a work folder on its Pi Machine, not in a Project folder. A normal tool with a relative path acts on that folder, never on a Project file on the wrong Machine.
- **The Project folder's `AGENTS.md` comes from the Project's Machine.** The extension reads it through the Reverse Dial and adds it to Pi's instructions as text. It never loads extensions or skills from the Project's Machine.

A vanilla Pi gets the same Remote Tools. The owner's extensions need no change. Later, an extension can call the Reverse Dial itself, for example to run Everything search on the laptop.

## User interface

### Commands

- **New Pi** runs Pi on the Project's Machine except for a Guest or a Full control Linux pairing, where it runs on this PC. See [Guests](development/machines.md#guests) and [Linux desktop](development/machines.md#linux-desktop-on-tailscale).
- **New Pi on X** runs Pi on the selected Machine with Remote Tools for this Project. See [Commands](#commands-1) for availability.
- Without such a Machine, the menu and the Command Palette show no **New Pi on** command.
- Anvil remembers no default and detects no Pi or login. If Pi on X fails to start, the Pane shows Pi's own error.
- On the laptop, run `terminal:open_pi_on_machine` from the Command Palette or a key binding to choose the Pi Machine. The picker opens even for one Machine. Cancel it to start nothing. The Sidebar also offers **New Pi on X** for each eligible Machine. Selecting a named item starts Pi there without a second prompt.

### On the laptop

The Project is a normal local Project. Terminals in it run on the laptop. The Pi Pane looks like any Pi Pane. Its tab shows **Runs on Main PC**. A file that Pi edits reloads in its open Buffer as usual.

### On the main PC

The Sidebar shows **notes @ Laptop**, as for any Project on another Machine. The File Tree, search and Buffers use the laptop's files. Terminals in this Project run on the laptop, except the Pi. The same Pi session shows as a Pane with **My PC → Laptop**.

### When the Project's Machine goes offline

The session keeps running on the Pi Machine. A Remote Tool fails with an offline error. It never falls back to the Pi Machine. When the link returns, the session continues.

## Reverse Dial

Each desktop Anvil already runs `anvil serve`, so the laptop already serves its Projects. The main PC needs a Client connection to that server.

- The laptop opens a second connection to the main PC, on the existing pinned TLS pairing.
- After `hello`, the roles change: the main PC becomes a normal Client of the laptop's server through that socket. On the laptop, Anvil connects the socket to its own server on loopback.
- The laptop needs no Tailscale Serve and no open port.
- The frame protocol does not change. All Machine services work in the reverse direction.

### Work Permission

- On the laptop, select the paired main PC in the Machines Dialog. Choose **Allow** under **Work Permission**. Choose **Revoke** to remove the permission without removing the pairing.
- The permission covers the whole Machine, as a pairing does. It gives Full control: Remote Tools can write files and run commands with the rights of the laptop's user account.
- Records paired without a TLS pin cannot get a Work Permission.

### Security checks

- The reversed connection arrives on the laptop's loopback. Its `hello` carries the token of the Work Permission. It never gets local-owner trust. A test must prove this.
- Audit each check that treats "same PC" as special, such as the Terminal Controller rule for a Client on the host's own PC. No check may use a loopback address as proof of the same PC.

## Remote Tools

| Tool | Machine API |
|---|---|
| `remote_read` | `files.read` |
| `remote_write` | `files.write` |
| `remote_edit` | `files.read`, then a conditional `files.write` with the read version |
| `remote_bash` | New `exec` operation: runs a command in a folder, streams its output and returns its exit code. Needs Full control. |
| `remote_search` | `search.start` and `search.read`, with the bundled `rg` of the Project's Machine |
| `remote_copy` | Copies one file between the Pi Machine and the Project's Machine, in either direction. It verifies each binary chunk and never replaces an existing destination. File contents stay out of the conversation. |

Rules:

- Paths stay in the form of the Project's Machine. The Project's Machine resolves them with its own rules.
- After a lost reply, the result is "outcome unknown". Anvil never sends a write or a command again.
- A failed Remote Tool never runs on the Pi Machine.

## Sessions and Panes

Two identities decide the design. **The Project key says where the work is:** `anvil-machine://<Project's Machine>/<folder>` (`core.machine_project`). **The host says where the shell runs.** The examples use the laptop as the Project's Machine and the main PC as the Pi Machine.

### The session record

- The Terminal Session and its record live on the Pi Machine, as for any Pi. The record's `project_path` is the Project key, such as `anvil-machine://<laptop>/C:\notes`. The host writes its launch Project to the record and to `ANVIL_TERMINAL_PROJECT` (`src/terminal_host.c`), so the record needs no new field.
- The shell starts in a **work folder** on the Pi Machine: `USERDIR/machine/work/<hash of the key>`. Anvil makes it at launch and uses it again at revival. The host records the shell's last folder, not its starting folder, so Anvil derives the work folder from the key each time. The sessions of one Project share it.
- The shell names the Machine key as the canonical identity of a Project on a Machine (`src/anvil_shell.c`), and the Sidebar scan matches a record to an existing row by that text (`src/project_sidebar_scan.c`). So the main PC lists the session under **notes @ Laptop** while that row exists. The scan does not create a row.

### The Project key in every Terminal path

`project_path("project")` returns the Project's native path, not its key (`data/plugins/terminal.lua`). Launch, attach, claim, replacement, Reopen and Snooze wake use it. A claim can write that path over a correct record.

Rule: **a View whose host is not the Project's Machine names its Project by the key in every path.** It never claims the session by the native path. Other Views keep the native path, also when their Project is on a Machine.

### How Pi finds its target

Pi's extension reads `ANVIL_TERMINAL_PROJECT`. When the key names a Machine that is not its own Machine (`USERDIR/machine/id`), Pi gets Remote Tools for the key's Machine and folder. Pi needs no other variable and no entry in its session file.

- **Revival.** A revival with a snapshot uses the record's `project_path` again and resumes Pi with `--session`, so the revived Pi has the same target. A revival without a snapshot, or with a rejected Pi report, starts a new Pi in the work folder with the same key. Step 3 tests both.
- **A resumed conversation follows its Project.** A laptop conversation that the user resumes in a main-PC Project acts on the main PC.
- **Moves.** Pi reads its environment once, so a move cannot change its target. Anvil refuses a cross-Project transfer of such a Pane before it detaches the session, also for a Terminal in Pane History.

### The Terminal View's host

Today a Terminal View runs its session on the Project's Machine. It chooses by `fs.machine` (`TerminalView:create_session`). A Terminal View gets an optional **host**: the Machine ID where its session runs. Without a host, the View uses the Project's Machine, as today.

| Host | Session |
|---|---|
| None | The Project's Machine, as today |
| This PC | A local session, also in a Project on another Machine |
| Another Machine | `machine_terminal.connect` with a Client for that Machine's file (`machine_project.machine_file`), not `fs.machine` |

The host applies to each shell operation, not only to the session:

- The Workspace saves the host with the session ID. Duplicate and Snooze wake keep it. Snooze stays local.
- File drops, image paste and clipboard forwarding go to the host. Today they choose `fs.machine`, which would send a main-PC shell's paste to the laptop.
- These Views take no prepared Terminal or Pi spare.
- A Sidebar Terminal row carries its host. A local record's host is this PC. Opening a row uses its host, not only the Project's Machine list (`terminal.lua`).

The work folder is outside the Project's roots, so the Machine guard allows it. The guard stays unchanged. If the guard refuses the work folder, the start fails; it never uses the Project's folder.

### Layout

These Panes stay local to each PC. The laptop owns the layout of **notes @ Laptop**, and it refuses a whole layout update with a Terminal that it does not host (`core.serve_layout`). So the client publisher (`core.shared_layout`) leaves out a View whose host is not the Project's Machine, in its common rule for Pane contents, before it binds a shared Pane ID. It already leaves out unnamed editors, tool Views and Snoozed groups. Capture and apply both use the rule, so an applied layout never detaches or closes such a Pane. Each PC keeps a separate Pane identity for its Pane.

### Remote Tools and the laptop

- For Windows Projects and Guests, Remote Tools use the Reverse Dial route, the file in `USERDIR/machine/reverse`. Removing the Work Permission stops them. For paired Linux Projects, the local server relays to the pinned Linux device directly. Closing sharing or revoking the pairing stops those connections.
- The laptop gets a new `exec` operation with Full control. It runs a command in a folder of one of its Projects and streams its output. The server lists it in its features. A Remote Tool fails with a clear error when the feature or the permission is missing.

### Agent operations

The host also decides where agent operations go.

- **Step 3: local routing.** The Pi Machine already gives the session a control credential and publishes it (`core.serve_agents`, `core.control_runtime`). But a local agent call without `project` takes the caller's key and routes to the laptop, which refuses it. Agent operations for such a Terminal go to the Machine that hosts it.
- **Step 4: addresses.** The Agent Address of such a Terminal names its host and the Project key there as one nested key: `anvil-machine://<host>/anvil-machine://<laptop>/C:\notes`. The normal routing sends a request to the host with the inner key, so agents pass the address unchanged and need no new parameter. On the host, agent operations accept a key for the owner and for each paired device with Full control.
- For a hosted Pi, `workspace_state`, `pane` and `open_file` use the laptop's loaded Project endpoint through the Reverse Dial. The main PC need not load **notes @ Laptop**. Agent calls still go to the Pi Machine.

### The Pi Machine's Terminal service (step 4)

The main PC serves the Terminals of its own Projects (`project_root`) and its sessions for Machine keys (`session_key` in `core.serve`). For a Machine key:

- The owner and each paired device with Full control can list and attach the key's sessions, because such a device can already run any program on the main PC. A View device cannot. Only the owner and the bound device can start Pi for the key. Revoking the pairing reserves the Machine ID. To authorize a replacement, run `anvil machine code full <revoked-machine-id>` on the Pi Machine and pair with that code. An ordinary pairing cannot inherit the old route.
- A new `pi.start {project, shell, scrollback_lines, cols, rows, cell_width, cell_height}` needs Full control. It starts the shell in the work folder with the key as its Project and attaches the caller as Controller. The Client then types `pi`, as for a local New Pi. A shell whose Client never read it ends with its link, as for `terminal.start`. So after a lost reply, no Pi runs, and the Client can start again. It never falls back to `terminal.start`. `pi.new` stays unchanged: it loads a desktop Project and opens a Pane.
- `pi.start` refuses a key whose Machine has no live Reverse Dial with `not_dialed`, "The Project's Machine has not dialed this PC".
- A laptop View whose session is gone on the main PC does not start a new shell there, because that shell would have no Pi. The user starts a new Pi.

### Commands

| Project | Command | Shown when | Start |
|---|---|---|---|
| **notes @ Laptop**, on the main PC | **New Pi** (step 3) | The laptop is a Guest or a Linux Machine paired with Full control | A local start with the key. The View's host is this PC. |
| Local, on the laptop | **New Pi on Main PC** (step 4), one Sidebar item for each such Machine, with its name | The laptop has a Full record for the main PC and gave it a Work Permission | `pi.start` on the main PC. The View's host is the main PC. |

Ordinary Terminals still run on the Project's Machine. A Project on one Machine with Pi on a third Machine is out of scope.

### Badge, close and end

- A Terminal View whose host is not the Project's Machine shows **Runs on X**, with the host's name. On the host itself it shows **My PC → X**, with the name of the Project's Machine. The Project row already names the Project's Machine. Step 3 adds it, because a shell on the main PC can stay in the Pane after Pi exits.
- Close and end follow the normal Terminal rules. A close detaches while other Clients show the session, and the last close ends the shell.
- When Pi exits, its shell on the Pi Machine stays in the Pane. In this plan Pi keeps all its tools on the Pi Machine, so that shell gives no new access.

### Deferred

- The main PC shows the session only while **notes @ Laptop** is in its Sidebar. A start from the laptop does not add the row.
- The laptop shows the session while its Pane is open, through the Pane report. After a detach, the laptop does not list the session.
- The Companion shows these sessions and their conversations, but not the Project's files, and it cannot start a new Pi there. See [Companion](development/machines.md#companion-android).

### Checks

- Start on the main PC (step 3) and from the laptop (step 4).
- Launch, attach, claim, replacement, Reopen and Snooze wake keep the key in the record.
- A session that no main-PC Pane shows: select it in the Sidebar, also after a Dormant Project loads.
- Revival with and without a snapshot, with the same target.
- The Pane on both PCs at once, with the normal Controller and Viewer rules.
- The laptop offline: the main PC's Pane stays, and Remote Tools fail with an offline error.
- The main PC offline: the laptop's Pane reconnects.
- A layout capture and apply leave such a Pane alone.
- Drops and pastes go to the host.
- A cross-Project transfer is refused before the detach.
- A phone with Full control lists the laptop's sessions on the main PC and writes to their Pi. A View device cannot.

## Limits

- The editor route accepts only Workspace State, Pane operations within the Project, and Open File within its root. Other editor tools do not fall back to the Pi Machine for this Project.
- Two Machines can both have the same path, such as `C:\Projects\x`. A normal tool with that absolute path acts on the Pi Machine. The instructions and the badge make this rare.
- The phone as a Project's Machine is out of scope for this plan.

## Order of work

1. **Reverse Dial.** The main PC opens **notes @ Laptop** as a Project on another Machine. Include the token test and the "same PC" audit. This step is useful without Pi.
2. **Design note:** [Sessions and Panes](#sessions-and-panes).
3. **Pi on the main PC for notes @ Laptop.** **New Pi** for a Guest, the Terminal View's host and its shell operations, the key in every Terminal path, the work folder, the layout rule, the move rule, local agent routing, the badge, the laptop's `exec` operation and the Remote Tools. Test with two Windows PCs that hold different files at the same path. Each Remote Tool must act on the laptop, and the main PC's file must not change.
4. **New Pi on Main PC on the laptop.** `pi.start`, the Terminal service rules for Machine keys, a laptop View whose host is the main PC, and Agent Addresses with their host.
5. **Editor operations** routed to the laptop's Anvil, so Pi can split Panes there.
