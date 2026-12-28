# Native failure diagnostics

Anvil writes native logs before Lua starts. No setting is needed.

The dev app writes them under `../anvil-portable/user/logs`:

- `anvil-<date>-<time>-p<pid>-native.log`: current native log.
- `anvil-<date>-<time>-p<pid>-native-part02.log`: previous part, if the log rotated.
- `anvil-<date>-<time>-p<pid>.log`: Lua session log.
- `anvil-<date>-<time>-p<pid>-shutdown.log`: accepted shutdown phases.

Keep the shell log and the affected Project or Sidebar log. The newest log alone can belong to another process.

Each native record has local time, process role, process ID, and thread ID. Default logs also include priority and process-relative elapsed time. Compare local times across processes, not their elapsed times.

`Native process` records the executable path, application version, protocol version, SDL version, and diagnostics compilation time. The compilation time identifies the diagnostics module, not a Git revision. An explicit `ANVIL_SURFACE_LOG` path keeps the shared format used by isolated probes.

`Memory process`, `Memory native`, `Memory graphics` and `Memory Lua` record memory changes and periodic samples. See [memory diagnostics](MEMORY_DIAGNOSTICS.md) for coverage, sample age and limits.

## Find the first failure

1. Find `Shell connection failed` or `Anvil shell surface process exited` near the reported time.
2. Read earlier records for the same `connection` and `pid`.
3. Find the matching Project or Sidebar log by process ID.
4. Compare both sides before their cancellation and recovery records.
5. Check the Lua and shutdown logs for saves and cleanup.

The shell assigns a new connection ID on each start. `Shell Project start`, `Shell started Project`, and handshake records connect that ID to a process and pipe. Pipe handles are local to one process and can be reused. Use the connection records, not a handle alone.

`Shell failure context` records the state before recovery changes it. It includes process status, readiness, exit intent, pending Close, inbound and outbound queue sizes, rendering configuration, and transport thread completion.

`Shell transport failure` identifies allocation failure, event notification failure, invalid packets, and queue overflow. It records the stage and message size. `Shell outbound queue overflow` includes the queued size and limit.

## Diagnose a frozen Window

For a frozen Window, compare `Shell input state: reason=click` records for that Window. On clicks, the shell samples display state at most once per second. `dxgi_submitted` counts presents on the current swapchain. `dxgi_shown` is the last present count from Windows frame statistics. A value of `-1` means unavailable. Compare counts across clicks that should change the display, not while the Window is idle. An advancing count does not prove that the frame contains new content. `present_pending`, `wait_armed`, the two surface busy flags, and `held` describe the shell at the click. Compare these with the Sidebar click and Project Pane request records.

## Diagnose lost keyboard input

The shell's native log records `Shell input state` on focus changes, Sidebar focus changes, and clicks. It also records the first key and first text event after a focus change, click, or text-input state change. These records do not identify the key or the text. Other keys and text events only increase counters. There is no polling timer for these records.

Each snapshot names the Window, selected Project, connection, Project state, Sidebar focus, and Sidebar popup state. It gives Windows foreground and keyboard focus, SDL focus, the Project's requested text-input state, and SDL's actual state. Modifier fields show the Windows thread state, SDL state, and the event's state.

The counters are cumulative for each Window. `native_keys` counts `WM_KEYDOWN` and `WM_SYSKEYDOWN`; `native_chars` counts `WM_CHAR` and `WM_SYSCHAR`. `sdl_keys` counts SDL key-down events; `sdl_texts` counts SDL text-input events. Compare successive snapshots, not the absolute counts. One native character message does not necessarily equal one SDL text event. Alt Navigation can also replace an SDL key with several forwarded events.

`Shell focus send` records an attempted focus notification to a Project or Sidebar. Receipt still needs the Project's focus event. `Shell text input` records a changed state or failed start/stop, with its reason, requested state, actual state, and result. `Project rejected hosted input` records an input packet whose configuration differs from the Project's current configuration, with its event type and byte count. Input with no ready or connected destination gets a `drop-` reason.

The snapshots show where input counts stop, but they cannot identify each missing key. Anvil installs no global keyboard hook, so it cannot identify another program that blocks a key.

## Read pipe failures

`IPC pipe failure` records:

- Read or write, header or payload, and the failed operation stage.
- Windows error and wait result.
- Bytes requested and completed before the failed operation.
- Cancellation state and timeout.
- Peer process IDs, when Windows can still supply them.
- Message type, size, protocol version, and payload limit when the header is known.

An operation that fails while partially pending can transfer more bytes than the last confirmed completion. The completed count does not claim those bytes.

`IPC pipe waits for system resources` means that Windows refused to start a transfer because memory or kernel buffers ran out, such as with error 1450. Nothing was sent, so the pipe retries until it succeeds, times out or is cancelled. `IPC pipe got system resources` records the wait. This alone is not a connection loss.

`IPC invalid-header` distinguishes protocol and size rejection from pipe closure. `IPC outbound-size rejected` reports a local size error before any write.

A cancellation record can be a consequence, not the cause. Search earlier records before treating `ERROR_OPERATION_ABORTED` as the first failure. A broken pipe only proves connection loss. It does not prove that the peer crashed.

`Project shell loss cause` distinguishes packet validation, pipe read failure, pipe write failure, process exit, and local failures. A failed read has `message=0 bytes=0`; its low-level pipe record owns any partial header. It does not report the previous successful message as the failed message.

Windows errors come from the failed operation before logging or cleanup changes the thread's last error. Logic failures have no implied Windows error. `error=0` on those records does not mean success. `SDL_last_error` is supporting context, not a confirmed Windows failure.

Common Windows errors:

| Value | Meaning |
| --- | --- |
| 8 | Not enough memory |
| 13 | Invalid data |
| 109 | Broken pipe |
| 233 | Pipe has no process |
| 995 | Operation aborted |
| 1450 | Not enough system resources |
| 1455 | Page file too small |
| 1460 | Timeout |
| 1816 | Not enough quota |

Message type numbers come from `src/surface_protocol.h`. No diagnostic added here includes message payloads, document text, terminal input, or environment values. Project and executable paths can appear. Keep logs private.

## Startup, exit, and recovery

Startup records distinguish process creation, pipe creation, connection wait, peer identity, handshake, event setup, and thread setup. Connection waits report timeout, cancellation, or process exit separately. A first-frame failure also records whether Lua runtime readiness arrived and rendering was enabled.

Process exit records include decimal and hexadecimal exit codes for both Projects and the Sidebar. They also record exit intent, pending Close, and replacement state. Code zero can still be unexpected when the shell did not request an exit. A hexadecimal exception code can identify a native crash, but does not supply its stack.

`Project exit notification requested` and `Project pipe write result` distinguish an attempted exit notification from a successful write. The latter does not prove that the shell handled it. `Project exit accepted by shell` confirms receipt.

Connection recovery records report discarded outbound bytes and the adoption decision. They distinguish a live shell, an ended shell, failed rendering, and a disposable Sidebar. Save completion, adoption expiry, and watchdog deadlines have separate records.

`Project shell exit` records the ended shell's exit code, its uptime, and whether Anvil treats the exit as a crash. After a crash, each surviving Project starts a shell with `--shell --recover`. The first one takes ownership and adopts the Projects, with their unsaved text and Terminal Sessions. The others report `Shell launch result=forwarded` and end. A failed start repeats every five seconds during the adoption period, because Windows can still be out of memory. Task Manager and other ordinary exits do not start a shell. Neither does a crash in the first ten seconds, so a shell that cannot start does not repeat. Run the `adopt-return`, `adopt-crash`, `adopt-crash-loop` and `adopt-timeout` shell probes after changes.

These logs do not guarantee recovery of unsaved file text. Check actual save records. See [shutdown diagnostics](SHUTDOWN_DIAGNOSTICS.md) for cleanup phases and pending Close recovery.

## Windows sign-out and Terminal recovery

Read `recovery_agent` in the Terminal's session record first. It holds the validated report with its matching process ID. Older records without that field use the separate `.agent` report. The report names Pi's conversation file. Do not assume that a missing Pi Tab means the conversation file is gone.

Each host logs `Windows session end: protect recovery record` when shutdown starts. It saves the screen and keeps its recovery command, process ID and submitted input. Live status can still become idle. A canceled sign-out logs `canceled; resume writes`. If its command ended during shutdown, the recovery copy stays until a live or new command replaces it. That release has its own log entry.

If the shell ended during a canceled sign-out, the host keeps its record and exits without an ordinary EXITED record. The editor can then revive the same Terminal View. An ordinary shell exit still removes its View. Compare those records with the Project's Pane and Workspace logs.

The notification thread counts shutdown attempts and checks the shell at query and cancellation. It remembers an interrupted shell while the monitor stalls, also during a record save. This path logs `Windows session end interrupted the shell`. A shell that exits after cancellation keeps its normal exit. A Project permits one automatic host revival per shutdown attempt.

A revived host keeps the saved recovery copy while Pi starts. A new preload can replace `.agent` before the host accepts its identity. The record's embedded report still names the saved conversation during that gap. Same-process conversation changes update this report at the process probe. A failed record replacement logs its Windows error and retries while the host runs.

Older hosts have no shutdown guard. A dev update leaves those hosts running. Check the host's start time before assuming that it contains a new native fix.

A saved process ID can belong to another program after its host ends. Compare its creation time, not only its ID. Attachment probes identity before requesting termination rights. The system process list can identify a reused ID even when the process denies access. Unknown identity stays blocked. Attachment errors say `Could not attach to Terminal Session`; they are not process-creation failures.

`ui/terminal_signout.lua` tests shutdown and cancellation with private hosts and synthetic Windows messages. It does not test the OS's actual shutdown ordering or force a real sign-out.

## Window placement after restart

`Shell saved Window placement` records each Window's normal and last visible rectangles before shutdown. `max` records its maximized state. The normal rectangle uses Windows workspace coordinates. The visible rectangle uses screen coordinates. These rectangles can differ when the user snaps a Window.

`Shell restored Window placement` records the saved and initial restored rectangles. `Shell Window shown` records the actual screen rectangle, mode, and monitor after the content becomes ready. Compare both startup records with the previous shell's save record. An initial restore record alone does not prove the final visible placement.

App State keeps the visible rectangle while a Window is minimized. Restart restores snapped positions and sizes as normal Windows, not Windows Snap group membership. Maximized Windows use the monitor nearest their saved visible rectangle and retain their normal size when it fits. An unavailable screen causes placement on the nearest available monitor.

Run the isolated `restore-placement`, `restore-crash`, and `restore-offscreen` shell probes, plus `anvil:shell-state`, after placement changes. The placement probe checks distinct visible and normal rectangles, maximization, and a second restart after minimization. It checks another monitor when one is available.

## Focused checks

Run the native logging and connection tests:

```sh
meson test -C build-windows-x86_64 anvil:surface-log anvil:ipc-pipe anvil:hosted-loss-invalid anvil:hosted-loss-disconnect anvil:hosted-routing --print-errorlogs
```

Use isolated shell probes for lifecycle checks:

```sh
python tools/run_surface_latency_probe.py --no-build --mode shell --project-case fault-write --project-case fault-malformed --project-case startup-reader --project-case sidebar-recovery --project-case windows-close-update-disconnect --project-case shell-loss --keep
```

Use `--no-build` only after compiling current sources. Inspect each case's `surface.log` in the printed work directory. The runner uses a private desktop and private user state. Remove its retained directory after inspection.
