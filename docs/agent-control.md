# Agent control

Anvil exposes editor and agent operations through one authenticated local MCP server: Anvil's MCP server. Interactive Pi sessions connect automatically. Other MCP clients can use the same tools.

The Machine server `anvil serve` opens Anvil's MCP server, one for each user folder. It answers agent operations itself: `agent_read`, `agent_send`, `agent_wait`, `agent_transcript`, `agent_interrupt` and `external_agent`. It sends each editor operation to the Project process that has the Project loaded, because that process owns its Panes. The MCP transport does not contain editor behavior. Pi remains an interactive Terminal program, not an RPC-mode agent.

## Use from Pi

Start a new Pi in an Anvil Terminal. Its extension registers the `anvil` MCP server and adds brief instructions. Existing Pi processes must restart to load the extension.

The extension also draws the agent tools for the user. The call row shows the Agent Name and the Project. Before Pi knows the name, it shows a short Terminal ID. The result row shows a status summary, or the transcript text without IDs and file paths. Expand the row to see all of the text. The model still gets the complete result.

1. Call `workspace_state` to find the caller, Panes, Terminal Sessions, and loaded Projects.
2. Use stable IDs from that result. Pane numbers are navigation shortcuts, not identities.
3. Set `project` to a listed Project path when controlling another Project.
4. Use a new `request_id` for each mutation. Reuse it only to retry identical work.

Right-click a running Pi's Tab and choose **Copy Agent Address**. This works in the Project Sidebar and Title Bar. It copies JSON with `"type":"anvil-agent-address"` and the `project`, `pane`, `terminal`, and `name` fields. The `type` field identifies the address as Anvil data. It is not a tool argument. The address contains no navigation number or credentials. The `project` field is always a Machine key, also for a Project on this PC: Anvil adds this PC's own Machine ID. Thus a paired device sends the request to the PC that owns the Terminal. A Pi that runs on one Machine for a Project of another Machine has a nested key: `anvil-machine://<host>/anvil-machine://<Project's Machine>/<folder>`. The request goes to the host with the inner key. Paste the address into another agent's conversation to identify the target.

A running Terminal without Pi has **Copy Terminal Address** in the same menus and in the Companion. It copies `"type":"anvil-terminal-address"` with `project`, `pane`, `terminal` and `title`. The Companion leaves out `pane`. Paste it into an agent's conversation, and the agent can read that Terminal and run commands there. See [Work in a Terminal](#work-in-a-terminal).

Anvil derives each Agent Name, such as `brave-otter`, from the Terminal ID. The name stays the same across revival, Project moves, and Machines. It does not change the Terminal's title or Tab label. `workspace_state` and `agent_read` report it as `agent_name` and `name`. Pi's instructions tell Pi its own name. Two Terminal Sessions can have the same name. Tools take the Terminal ID, not the name.

If Pi supports `setFooterLabel`, Anvil shows the Agent Name at the right of Pi's first footer line. It appears after the conversation's first successful Anvil MCP tool call. Connecting or listing tools does not count. A new or forked conversation starts without the label.

Use `agent_read` with the copied `project` and `terminal`. Use the returned `instance` for `agent_send`. The address identifies the Terminal, not a fixed Pi conversation. Inspect state again after a Project move.

A Machine address names the host by ID. Anvil routes reads, transcripts, sends, waits and interrupts through that Machine's authenticated connection. The destination must grant Full control. Pairing in one direction does not grant control in the reverse direction. No editor Pane needs to remain open on the host. The Terminal Session and Pi must still be running. Machine addresses never fall back to a same-named local Project.

When Pi and its Project are on the same Machine, changing Pi's working directory does not open a Project or move its Pane. To organize the Terminal explicitly:

1. Call `workspace_state` without `project` to find `caller_pane`.
2. Call `project` with `action: "open"` and the absolute folder path on the Machine. Wait until `workspace_state` lists it. Opening a Project does not move the Pane.
3. Call `pane` with `action: "move"`, `pane: <caller_pane>` and `target_project: <listed path>`. The Terminal Session, shell, Pi conversation and working directory stay the same. The Machine confirms the new owner before the source Pane closes.

If the Machine has no loaded editor for the caller's Project, a single attached Anvil desktop with Full control can answer these three operations over the Terminal connection. Its answer exposes only the caller's Pane and loaded Projects on that Machine. Opening an existing folder also adds it to the Machine's recent Projects. A fixed Project list still applies. The desktop never accepts a local path, a different Machine, an unrelated Pane or arbitrary editor commands through this route. Update both ends to use it. A View device cannot answer or move a session.

When Pi runs on a different Machine from its Project, it can inspect the Project's Workspace, split a Pane, or open a Project file. Omit `project` to target the loaded Project on the Project's Machine. These calls use the Reverse Dial, not the Pi Machine's desktop. `workspace_state` lists only that Project. Use the returned Pane IDs with `pane`. Cross-Project moves are not supported on this route.

The default target is the caller's Project. Operations preserve focus unless `focus: true` requests a change. A focus request, also `pane` with `action: "focus"`, selects the Project in its Window, as a Sidebar row click does. Otherwise a background Project changes focus that no Window shows. A confirmation can take focus. Snooze hides its Pane through the normal Snooze behavior.

A `pane` or `terminal` close request approves the calling agent's own running Terminal Session, identified by its credential. Other Views keep their normal close checks, including unsaved files and busy Terminals in Navigation History. Reconnecting sessions still require confirmation. No `force` argument is available. Self-close can stop the agent before the tool reply arrives.

Use `tab_group` to organize a Project's Tabs. `create` takes a `name`, and optionally a `color` and members as `panes` or `terminals`; the group takes the place of its first member. `update` changes the given fields, and `color: "none"` removes the color. `add` moves members into a `group`, also from another one. `ungroup` takes members out. `delete` removes the group and leaves its Tabs. `workspace_state` lists `tab_groups` in Sidebar order, and each Pane's `tab_group`. `pi_start` and `terminal_start` take a `tab_group` for the new Pane. Groups belong to loaded Projects; open a Project first to change its groups.

“Anvil integration” means these editor operations. A request such as “snooze for 5 hours” means Anvil's Snooze, not a timer or delayed message.

Call `snooze` with `action: "set"`, `seconds: 18000`, and a new `request_id` for five hours. Omit `pane` and `terminal` to use the calling agent's own Terminal Session. To target another Terminal, supply either its `pane` or its `terminal` ID, not both. A client without a Terminal credential must name a target.

Call `snooze` with `action: "remove"` and a new `request_id` to remove it. Do not supply `seconds` for removal. A duration must be a whole number of seconds, from one second through one year. The target must belong to a loaded Project and have a Terminal View. A retained Terminal cannot set Snooze when its Pane shows another Terminal.

The result reports `accepted` when Anvil queues the request to the Project Sidebar. It includes the target IDs and `until_time` in Unix seconds for a set. The Sidebar saves the time and applies normal Snooze behavior. `workspace_state` reports each Pane's `snoozed` flag. Snooze does not stop the agent's work or send a message later. Retrying the same request does not extend its time.

`pi_start` requires `cwd`, `provider`, `model`, and `thinking`. It opens an independent Pi conversation in a visible Terminal Pane. It copies no conversation or model choice from the caller. The starting directory must exist.

The result contains an `operation` ID. Poll `operation_read` until its status becomes `ready` or `failed`. Pi readiness includes its exact selected model and thinking level. An optional initial `task` starts only after this check. It works as an `agent_send` from the caller: an explicit reply reaches the calling Pi, also from another Project.

Use `agent_send` to steer active work or start a turn when Pi is idle. Agent messages and replies release tool waits that support Anvil steering. For example, a foreground bash command can continue in the background. Other tools finish normally before Pi reads the message. Messages retain their source Terminal and appear as agent messages, not human messages.

`agent_send` needs only `terminal` and `text`. Without `instance`, the message goes to the Terminal's current conversation. A named `instance` never reaches a replacement conversation. Without `request_id`, a retry sends the message again; pass one when a retry must not repeat the work. If you need a reply, ask for it in the message. `agent_wait` also takes the task without an instance.

Use `agent_read` or `agent_wait` with the returned task ID. Completion follows Pi's `agent_settled` event, after retries and automatic recovery. Results include the final assistant text and a truncation flag when necessary.

### Read another Pi

Use `agent_read` for status and live activity. Use `agent_transcript` for conversation text. Neither read starts a model turn, changes focus, or adds session entries. Both require the Terminal ID. Without `instance`, they read the Terminal's current conversation, and the result names its instance. With `instance`, a read fails when the Terminal runs another conversation.

`workspace_state` includes a compact `agent_activity` for connected Pi sessions: `phase`, `since`, `tool_count`, and `stale`. Call `agent_read` for details:

```json
{
  "terminal": "<terminal ID>",
  "instance": "<conversation instance>"
}
```

The result includes `connected`, `activity_stale`, the Pi's supported `capabilities`, and `session_file`, the path of Pi's session file. The file holds the complete record, including all branches, and stays readable after Pi exits. `observation_age_ms` gives the observation age when available. `activity` contains its phase, phase start time, and active tools. Each tool has an ID, name, start time, and a command or path detail when available. Nested tools also name their parent. Times use Unix milliseconds. Details have explicit truncation flags. The list contains at most 32 tools; `tool_count` gives the full count and `tools_truncated` reports omitted tools.

Phases are `idle`, `waiting_model`, `thinking`, `writing`, `preparing_tool`, `running_tools`, `waiting_user`, and `compacting`. Activity updates through Pi's control exchange, normally every 500 milliseconds. After 10 seconds without an exchange, `agent_read` reports `stale`. Anvil has no current observation. The next exchange restores live status. If Anvil removes the control client, the status is `disconnected`. Neither status proves that Pi exited. Both set `connected: false` and prevent live requests. Reads for a task ID still report the task's status. Set `include_activity: false` to omit tool details.

A tool call can finish while its background command continues. Activity lists active tool calls, not a complete process registry. It does not prove that background work finished. A thinking phase reveals no thinking text.

Start with an overview of the whole branch:

```json
{
  "terminal": "<terminal ID>",
  "overview": true
}
```

The overview gives the time span, the first request and the last answer (500 characters each), counts of each entry kind and tool errors, a count for each tool, the models and thinking levels, and the tokens, cost and last context size.

Then read entries. `agent_transcript` returns compact text by default:

```text
idle · 3 entries · older: before=d838d602 · times UTC

[c399c75c 2026-11-07 16:39:32 assistant]
I'll check the workspace.
→ workspace_state {"project":"C:\\Projects\\game"}

[e760c7c2 16:39:32 tool workspace_state 36ms]
{"caller_terminal":"0405…
… 2132 more chars: entry_id=e760c7c2 offset=400
```

Each entry starts with its ID, its time and its role. Tool output is not escaped again, so JSON tool results cost no extra tokens. Set `format: "json"` to get `messages` with `id`, `timestamp`, `role`, `text` and the fields below.

User, assistant, custom messages, summaries, and model and thinking-level changes are included. Custom messages retain their type; Anvil messages also retain their source Terminal. They are not human instructions. Thinking text appears only with `include_thinking`. System prompts, credentials in extension state, and image bytes are excluded. Images appear as `[image]`. Conversation text and tool arguments can still contain sensitive user data. Apply the same trust rules as local file access.

The read uses the current branch's recorded history, including messages from before compaction. It does not reproduce the model's edited or compacted context. A recorded message can belong to a turn that is still active; `active_turn` reports this. The result also includes the leaf ID and session name when available.

A `compaction_summary` entry includes `tokens_before` when Pi recorded the context size before compaction. A `branch_summary` describes a branch change, not a compaction.

| Argument | Behavior |
| --- | --- |
| `instance` | Read only this conversation. Default: the Terminal's current conversation. |
| `overview` | Return the whole-branch overview instead of entries. Default: false. |
| `limit` | Return 1–100 eligible entries. Default: 10. Summaries count as entries. |
| `before` | Return the entries before this ID. Pass the previous `next_before` for older pages. |
| `after` | Return the entries after this ID. Pass the previous `next_after` for newer pages. |
| `from_start` | Return the first entries of the branch. Default: false. |
| `query` | Keep entries whose text contains this text, ignoring case. Characters such as `*` and `(` match themselves. A long entry shows the text near its first match. For regular expressions, search `session_file` with your own tools. |
| `include_summaries` | Include compaction and branch summaries. Default: true. |
| `include_tools` | Include assistant tool calls and tool-result messages. Default: false. In JSON, an assistant entry lists `tool_call_ids` in the order of its `→` lines, and a tool result has the `tool_call_id` of its call. |
| `tool_chars` | Cut each tool call's arguments and each tool result to 0–32000 characters in a page. Default: 400. |
| `include_thinking` | Include the assistant's thinking text. Default: false. |
| `max_chars` | Share a 256–32000 character budget across the page's text. Default: 12000. |
| `format` | `text` or `json`. Default: `text`. |
| `entry_id` | Read one entry instead of a history page. Keep the same content filters. |
| `offset` | Start within `entry_id` text. Default: 0. Offsets use UTF-16 code units. |
| `include_partial` | Add a separate streaming `partial_message` preview, up to 1000 characters. Default: false. |

A JSON page, except an overview, also has `context`: Pi's context use, as Pi's footer shows it. It has `tokens`, `window` and `percent` (`tokens` and `percent` are null while Pi does not know them), `auto` for automatic compaction, `compacting`, and `error` with the `text` and `time` (Unix milliseconds) of the last failed compaction. `limits` is the active account's usage limits, when a Pi extension reports them: it emits `subscription:usage` on Pi's event bus with `{name, session, weekly, sessionResetAt, weeklyResetAt, checkedAt, sessionWindowMinutes, weeklyWindowMinutes}`, or with nothing to remove them. The window lengths are optional. `session` and `weekly` are percentages of the 5-hour and weekly limits; the times are Unix milliseconds. A Pi without such an extension sends no `limits`. An assistant entry that paid for a cache miss has `cache_miss` with `tokens`, `cost`, `idle_ms` and `model_changed`. It uses the rule and the threshold of Pi's cache-miss notices.

With `include_partial`, a JSON page from an idle Pi can also have `prompt_suggestion`: the user's next prompt as a Pi extension predicts it. It is not a message from the user. See [Companion](development/machines.md#companion-android).

Use only one of `before`, `after`, `from_start` and `entry_id`. Long entries include `truncated`, `total_chars`, `offset`, and `next_offset`; the text format names the same cursor after the entry. To read the rest, pass their ID as `entry_id` and `next_offset` as `offset`. `tool_chars` does not apply to an `entry_id` read. An assistant entry whose tool arguments were cut has `capped` and no `next_offset`; read it again with `entry_id`. Text chunks never split a surrogate pair. Use `next_before` for older entries, not for the rest of a long entry. An absent `next_before` means no older eligible entries remain. `partial_message` is unstable and has no history cursor; it does not replace a finalized message.

Reads fail when a cursor ID is not on the current branch, the conversation instance changes, or Pi disconnects. A read times out after 10 seconds without a reply. It never interrupts work. Pending reads are bounded and are not agent tasks. `capabilities.transcript` identifies Pi sessions that support these reads. Existing Pi sessions need `/reload` after the updated extension is installed.

Each transcript reply has a 256 KiB limit, including metadata and JSON escaping. An oversized reply fails that read without blocking status reports or commands.

A wait timeout does not cancel work. A disconnect does not mean completion. A reported question ends the wait with `waiting_for_user`. Use `agent_interrupt` to stop active work without closing the Terminal.

Tasks and steering messages show the sender's Agent Name. The receiving Anvil derives it from the sender's Terminal ID, so a sender cannot choose its name. A client without a Terminal shows a short ID, and a name that another Terminal in the sender's Project also has adds a short Terminal ID. Messages from another Project add the Project name. Messages from a paired device also show its name.

Use `anvil_reply` with the incoming request ID to answer its sender. An explicit reply steers the original Pi if it is active, or starts a turn if it is idle. Its transcript shows the reply and the original request ID. A reply does not ask for another reply.

The reply is also the task result. If the original Pi is in `agent_wait` for that task, Anvil returns the result through the wait instead. A caller without a Pi can read the result with `agent_read` or `agent_wait`. A normal final answer remains a task result and does not start a turn in the sender.

A late Pi heartbeat or a failed Machine status read does not discard the reply watch immediately. Anvil allows up to five minutes for recovery. It retries the status read for the same task and conversation, not the original instruction. The Machine server log records why the watch ended.

“Reply recorded as the task result” confirms storage, not delivery to the sender. Repeating the same `anvil_reply` does not start a new watch. A Machine server restart ends its watches. If a notification is missing, use `agent_read` with the original task ID to check for the saved result.

A `move_session` that sets Pi's `pi.sessionMove` handoff keeps the conversation's instance. Sends, reads, replies and phone messages that arrive during the move wait for the moved conversation, so devices and agents see no change. A fork, reload, or ordinary session switch starts a new instance and gets none of the old work. With a move extension that lacks the handoff, use `agent_read` on the original target and task ID.

Normally, reply during the turn that received the request. If the run settles without an explicit reply (completed, delivered, failed, or interrupted), `agent_wait` reports that result immediately. Anvil continues to watch for an explicit reply for up to one more hour while both agents stay connected. A later turn can use the original request ID. A Project follows up to 64 requests at a time. Replies outside those limits are task results only. A Machine reply uses the original route and needs no reverse pairing. Reload existing Pi sessions to receive reply messages.

An active turn can answer a steering request without ending its other work. If the turn settles without an explicit reply, steering reports `delivered`, not the unrelated turn's answer. Interruption also reports `delivered` after acceptance.

## Tools

| Tool | Operation |
| --- | --- |
| `workspace_state` | Inspect Panes, retained Terminal Views, agent identities, and Projects. |
| `memory_report` | Read process counters and Terminal allocations. Explicit `collect: true` adds a collection comparison and Lua owner census. |
| `pane` | Create, split, move, focus, or close a Pane. Move it to another loaded Project. |
| `project` | Open or unload a Project in the caller's Window, or fold or unfold its Sidebar row. |
| `tab_group` | Create, change or delete a Tab Group, set its Wakeup and prompt, or put Panes in it and take them out. |
| `snooze` | Set or remove Snooze for a Terminal's Pane, for a time or until its Tab Group wakes; default to the caller's Terminal. |
| `open_file` | Open a file at a line in a new Pane or split. |
| `diff_open` | Open a Git diff in a new Pane or split, with Diff Notes on its lines. |
| `code_open` | Open a Code Tour of editable file ranges, with optional notes. |
| `terminal_start` | Open a shell, optionally with a structured executable and argument list. |
| `terminal` | Read and filter terminal text, run a command, wait for output, send literal input, revive a saved session, or close a Terminal View. |
| `pi_start` | Start an independent interactive Pi with explicit model choices. |
| `operation_read` | Read launch or diff progress and readiness. |
| `agent_send` | Steer active work or start a turn when idle. Message an External Agent. |
| `external_agent` | Register an External Agent, wait for messages, answer them, or list and read threads. |
| `agent_read` | Read agent status, live activity, a receipt, or a task result. |
| `agent_transcript` | Read paged conversation text, summaries, and optional tool messages. |
| `agent_wait` | Wait for completion, a question, a disconnect, or a timeout. |
| `agent_interrupt` | Interrupt active work. |

Tool schemas describe their required fields. Terminal launch currently requires Windows. Structured executable launch requires PowerShell. Literal Terminal input is not a Pi messaging API; Anvil rejects it for Pi.

`memory_report` keeps focus and writes no file. It returns `pid`, `collected` and a text `report`. Its default reads counters without forcing collection. `collect: true` performs full collection and a Lua owner census on the Project's UI thread, which can pause that Project. Worker states and other processes are not collected. Both memory samples precede the census walk. See [memory diagnostics](../tools/MEMORY_DIAGNOSTICS.md) for measurement limits and per-session fields. The same tool can address another loaded `project`.

`project` with `action: "open"` loads a folder in the caller's Window. The Window keeps its Selected Project unless `focus: true` selects the new Project. A Project that is already loaded stays in its Window. `action: "unload"` makes a Project Dormant through the normal close questions. The tool refuses Scratch and the Project that serves the call. Both actions return `accepted` when the shell has the request. The opened Project shows in the `projects` of `workspace_state` when its endpoint is ready.

`pane` with `action: "move"` and `target_project` moves the Pane to the end of that Project as a new Pane Group. The target must have a control endpoint. The source exports the Pane. Its Terminal Sessions keep running, and a moved Pi keeps its conversation. The source closes its copy after the target confirms, and attaches the Terminals again when the target refuses. The reply is `accepted`. Inspect the target's `workspace_state` for the new Pane ID. `focus: true` also selects the target Project.

`diff_open` opens a Commit Diff View from `base` (default `HEAD`) to `head`, or to the working tree when `head` is omitted. Revisions cannot start with `-` or hold spaces. Each note names a file `path`, absolute or relative to the Project, a `side` (`new` by default, or `old`), a `line`, an optional `end_line` and its `text`. The text is one paragraph of inline Markdown. A note on the old side of a renamed file can name the old path. The same `base` and `head` keep their View, which takes the new title and notes. Poll `operation_read` with the returned `operation`. A `ready` result gives the `pane`, the changed `files` and the `unplaced` note paths that the diff does not show. Lines past a file's end move to its last line. Notes move with edits in the comparison, and the Workspace saves them with the View.

`code_open` opens a Code Tour without a Git comparison. Give it `entries`, an optional `title`, and the usual placement and focus options. Each entry has `path`, `line`, optional `end_line`, and optional `text` in inline Markdown. Paths can be absolute or relative to the Project. Lines start at 1, and ranges include both ends. Files must exist, contain text, and contain the requested ranges. A failed load opens no Pane. Poll `operation_read` with the returned `operation`; a `ready` result gives the `pane`.

The left list follows the supplied order. Point of Interest navigation moves between entries, including repeated visits to one file. The right side shows the selected file. Ranges in that file stay visible; gaps of two or more lines fold. Expand a fold to read more code. A note appears below its range. An entry inside another range can explain only part of that range.

The Tour uses the real Buffers, including unsaved text. Edits and saves work as in an Editor. Ranges and notes follow edits while the Tour stays open. A removed range is marked and skipped, not attached to unrelated code. Workspace state keeps the paths, current line ranges, notes, and selected entry. Restore uses those line numbers in the current files; it does not track edits made while Anvil was closed. Each call opens a new Tour; a retry with the same `request_id` keeps its result. A Tour cannot move to another Project.

```json
{
  "title": "How requests reach the host",
  "entries": [
    {"path": "src/client.c", "line": 40, "end_line": 58, "text": "The client sends the **request** here."},
    {"path": "src/host.c", "line": 90, "end_line": 112}
  ],
  "request_id": "request-tour"
}
```

For `terminal_start`, readiness describes the shell, not the optional program. Read its Terminal output to check program startup. The executable `pi` without arguments opens the user's normal new Pi, with Pi's defaults and in any shell. `pi_start` also waits for Pi's control connection.

Use `terminal` with `action: "revive"`, the Terminal ID and a `request_id` to resume a saved Terminal Session without selecting it. Check `operation_read` for shell readiness. The ID stays the same. A closed Pane must be reopened on the desktop.

## Work in a Terminal

The `terminal` tool works with any Terminal of a loaded Project, also one that the user opened. The user sees all input. An agent should start its own Terminal for work that would disturb the user's.

| Action | Operation |
| --- | --- |
| `read` | Return text of the screen and its complete scrollback, newest first. |
| `run` | Type one command line at the shell's prompt. Return its output and exit code. |
| `wait` | Return when no command runs, new text contains `query`, or output is quiet for `quiet_ms`. |
| `input` | Send literal text, such as an answer, a carriage return or Ctrl+C. |

A result is one line of facts, then the text without JSON escapes:

```text
status=idle exit_code=7 older=true before=c81 after=c82
```

`before` and `after` are cursors. Pass `before` to read older text, or `after` to read only newer text. A cursor stays on its line when output removes old rows or a resize wraps the text again. A line that was the newest one repeats only if it changed. `lost=true` means that the scrollback no longer has the text at `after`. Anvil keeps the 64 newest cursors of a Terminal View; an older one fails with an error.

`query` keeps only the lines that contain its literal text and ignores ASCII case. `context` adds lines around each match, and `--` separates the groups. `matches` counts all matches, also those that did not fit. `from_start` reads the oldest text first. `max_chars` limits the text in bytes: 12,000 by default, 32,000 at most. Wrapped lines are joined. A line longer than the limit is cut and names the missing bytes.

`run` needs the PowerShell integration, which reports each command and its exit code. It refuses a prompt with unsent text, so an agent never sends the user's draft. It also refuses a running command and a shell without the integration, such as cmd.exe. There, use `input` with a carriage return, then `wait` with the returned `after`. `status=not_started` means that the shell did not run the line, for example because a bracket is open. A command enters the shell's history like any other.

`run` and `wait` hold the request for `timeout_ms`, at most and by default 30 seconds. `timed_out=true` does not stop the command. Call `wait` with the new `after` to continue. A retry of `run` with the same `request_id` returns the same command's result and types nothing.

`wait` with `query` also ends when the command ends without a match, so a failed build does not use the whole timeout.

`src/terminal_page.c` selects the lines and `core.control_terminal` owns the actions. Run `anvil:terminal-page`, `ui/control_terminal.lua` and `ui/control_transport.lua` after changes.

## Identity and limits

Targets include a Terminal Session ID and a Pi conversation `instance`. A replacement conversation has a new instance. Requests for an old instance fail instead of reaching another conversation. A request without an instance uses the current conversation.

Retry receipts belong to the process that runs the operation: the Machine server for agent operations, and the Project process for editor operations. Repeating an ID with different arguments fails. After a restart, inspect state before submitting mutations again. Do not assume an earlier mutation failed because its response was lost.

Pi persists accepted task receipts in its session. Neither the conversation nor the control server has a lifetime request quota. Reload does not replay accepted tasks. An interrupted run remains interrupted. Discovery reconnects when Anvil restarts while Terminal hosts keep running.

Only pending commands count against the command queue. If the queue is full, wait for Pi to receive the pending commands before sending more. A Pi that stayed open during an editor update may still run an older extension. If it reports a capacity error, use `/reload` in that Pi when idle, or restart Pi and resume the same session. Use `agent_read` to get its new instance before sending again. Task answers contain at most 8 KB; use `agent_transcript` to read longer answers.

Only loaded Projects accept operations. Use `project` to load one. Cross-Project calls do not load or select Projects. Discovery is limited to the same executable and user folder. A Project that ends without its normal exit, such as in a crash or a Windows shutdown, leaves its discovery file. Discovery uses a file only while a process with its `pid` and `created` time runs, because Windows reuses process IDs. It deletes the file of an ended process, and the Terminal discovery files that name its endpoint.

## Other MCP clients

Run `anvil:mcp_server` in the Command Palette to see the server status, MCP URL, and discovery file. **Ready** means the Machine server runs and published discovery. It does not mean a client is connected.

Click **Copy Agent Setup** and paste the text into a chat with an MCP client on this computer, such as Antigravity. The agent adds the MCP config entry, loads it, and checks the connection. Setup does not register an External Agent. If the agent cannot load MCP servers itself, it asks the user to refresh them. The entry starts the stdio bridge `DATADIR/tools/agent-sessions/anvil-mcp.cjs` with Node and the user folder. One entry serves all Projects. The bridge reads the discovery file at each request, so the entry stays correct after a restart with a new port and token. It contains no token. Use only a trusted client. Remove any old global rule that tells every chat to use the same External Agent name.

A client without a Terminal names the Project of each call with `project`. `workspace_state` without `project` lists the loaded Projects. Other calls without `project` fail with a clear message. The bridge's optional `--project` argument sets a default `project`. An editor operation needs a loaded Project; a call fails with a clear message until it is loaded.

A client that can read files can also connect directly. Read `USERDIR/machine/mcp.json`. It contains `url`, `token`, `pid` and `created`, the process creation time. Connect to `<url>/mcp` through Streamable HTTP. Send `Authorization: Bearer <token>`.

The server supports initialization, tool discovery, tool calls, and ping. It returns JSON responses and supports notifications. It does not provide SSE streams or an arbitrary Lua evaluation tool.

Each Pi gets a Terminal credential in `USERDIR/machine/agents/<session-id>.json`. With it, Pi registers Anvil's MCP server, and its calls use its Terminal's Project by default. Credentials follow Terminal ownership and are revoked on detach or close. They are not printed in model instructions or logs.

A move to another Project replaces the local MCP credential even if the new Project is not in the saved Sidebar list. This does not add the Project to the list served to paired devices.

Each Project process also has a private endpoint, with discovery in `USERDIR/control/<pid>.json` and `USERDIR/control/terminals/<session-id>.json`. Anvil's MCP server sends editor operations to it, and Pi reports its state to it for the Project's Panes and for `pi_start`. It answers only the editor operations of its own Project. It refuses agent operations and other Projects, and names Anvil's MCP server instead.

## External Agents

An External Agent runs outside Anvil's Terminals, such as Antigravity's agent. It talks with the user and with Pi through a thread of messages. The thread belongs to the Project's Machine: `anvil serve` keeps it in `USERDIR/machine/external`. A local Project uses this PC's own server. A Project on another Machine uses that Machine, so another PC shows the same thread.

To connect a conversation, tell the agent to connect to Anvil in the Project. It calls `external_agent` with `action: "register"` and `project`. Anvil returns `agent`, a name such as `quiet-otter-7b3f2a`. Keep this name for the conversation in that Project, including after an Anvil restart. Do not share it with another conversation. The name identifies a thread; it is not a credential. Existing threads keep their names.

Call `external_agent` with `action: "wait"` and the registered name as `agent`. An unknown name gives an error. A wait returns the messages that the user and other agents posted after `after`, or none after `timeout_ms` (25 seconds by default, at most 3 minutes). Call wait again with the returned `cursor`. A wait does not return the agent's own messages. The agent listens while a wait runs, and for 60 seconds after it. Messages that arrive while it does not listen wait in the thread.

Each message to the agent has a `request` ID. The agent answers with `action: "say"`, its `text`, and `reply_to` set to that ID. Messages carry `from`: `kind` is `user`, `agent` or `self`, with the sender's `name` and, for a Pi, its `terminal` and `project`. A message from a paired device also names that device as `machine`. `list` returns the Project's External Agents with their `listening` state. `read` returns a page of a thread without listening.

A Pi sends to an External Agent with `agent_send` and `agent` set to its name. The result has a `task`: the message's request ID. When the agent answers with `reply_to` set to it, Pi receives the answer as an Anvil reply, as from another Pi. An External Agent sends to a Pi with `agent_send`, a `terminal`, and `from_agent` set to its registered name in the Project. Pi sees that name, and its `anvil_reply` goes into the agent's thread with `reply_to` set to the task. Anvil follows such a reply for one hour.

Run `project:open_chat` to open Project Chat for the current Project. It shows four kinds of messages:

- **User Message:** text that you type in a Pi Terminal, including a steering message, or send from Project Chat.
- **Agent Output:** text that Pi writes between its tool calls.
- **Answer:** the text that ends a Pi turn, or an External Agent's message to you.
- **Agent Message:** a task, steering message or reply from one agent to another.

Project Chat does not show tool calls, tool output or thinking. An Answer folds the Agent Output of its turn. Click **Show updates** above the Answer to see that output. Agent Output that has no Answer yet stays visible, so you can follow the work. Each agent's avatar has its own color: a Pi keeps its color for its Terminal Session, and an External Agent for its name.

Each message has one author that posts it. Pi posts the messages of its own conversation: what you type, its Agent Output and Answers, the Agent Messages that it receives, and its `anvil_reply`. The External Agent service posts each message of an External Agent's thread. Project Chat posts what you send from it. So a reply to an External Agent comes from its thread, and a reply from an External Agent comes from its `say`. The Machine keeps the latest 200 messages. It does not import earlier transcripts. A remote Project needs Full control to read Project Chat and reply from it.

Use **To** next to the message box to select a recipient. From the message box, press Tab and Enter to open the selector with the keyboard. The list includes connected Pi conversations and registered External Agents, even if they have not sent a message. Press Enter in the message box to send to the selected recipient. The selection stays in effect until you change it, and the Workspace saves it with the draft.

Click an agent's avatar or name in the feed to select it without clearing the draft. The selected agent's name uses the information color. A Pi selection names one conversation. If Pi replaces that conversation, select the new one before you send. A remote device with View access cannot send or read the Project feed. Use **External Agents** in that case to read an External Agent's thread.

Choose **Reply** on an agent's message or in its context menu to send one reply to its author. The author is a Pi in this Project or an External Agent. The composer shows the reply recipient and the start of the message. Enter sends the reply. Escape cancels the reply without deleting the draft. In both cases, **To** returns to the previous selection. A message to Pi goes into the same Terminal and conversation as user input. If Pi is busy, the message steers that turn. An External Agent receives the message in its own thread. Neither action broadcasts a message to other agents.

Project Chat shows messages in time order. Replies appear under their question. A late reply starts a new card and quotes the question.

Shift+Enter starts a new line in the message box. The box grows to eight lines, then scrolls. Up and Down move between its lines, and Undo and Redo work in it. A failed post keeps the text and marks the box.

Messages use Markdown Live Preview. Drag to select text within a message, then use Copy. To copy the whole message with its Markdown, use the copy button or right-click and choose Copy Message. These actions do not change the draft.

In an agent's thread, "Queued" marks each message that the agent has not received yet. The header counts them. A message counts as received when a wait of the agent returns it.

Each View waits on the Machine for changes, so new messages show at once. Its wait runs in a background thread, so messages also show while Anvil has no focus. The `launch-machine-unfocused` shell probe checks this. It keeps its Pane, as a busy Terminal does: another View, such as a Terminal from the Sidebar, opens in a new Pane. It restores with the Workspace.

A thread keeps its last 200 messages, each at most 32 KB. A Project has at most 16 External Agents. An agent name uses letters, digits, `.`, `_` and `-`, at most 64 characters.

## Security

The server binds only to `127.0.0.1`. It rejects browser origins, incorrect Host headers, and missing credentials. Tokens use cryptographic randomness. The discovery directory grants access only to the current OS user, including in a shared portable-app folder.

This is trusted local automation, not a sandbox. A credential permits file access, program launch, and editor operations under the user's account. Treat it like a local shell credential. Do not publish discovery files or forward this port.

Set `ANVIL_CONTROL=0` before starting Anvil to disable its servers. Set `ANVIL_PI_CONTROL=0` to disable automatic Pi integration. Pi's `--no-extensions` also prevents automatic injection.

## Checks

`ui/agent_control.lua` tests editor operations and retry behavior. `ui/control_transport.lua` tests MCP authorization, Project routing through Anvil's MCP server, and messages between Pi and External Agents. `runtime/net_server.lua` tests socket lifecycle and private credential directories.

`runtime/machine_external.lua` tests External Agent threads on a real Machine server. `ui/external_agent_view.lua` tests the View against a Machine with its own user folder. `node --test tests/anvil-mcp.test.cjs` tests the stdio bridge.

`node --test tests/pi-control.test.cjs` tests delivery, steering, interruption, settlement, reload receipts, conversation pages, live activity, and agent tool rendering.

`ui/control_pi.lua` runs real Pi TUI processes inside real Terminal Sessions, with a real Machine server. A parent Pi uses Anvil's MCP server to launch a child, send work, and retrieve its answer and conversation. The test checks that the user's Pane keeps focus.

The `terminal-focus` shell probe checks agent Snooze requests through the real shell and Sidebar, including persistence and removal.

The test uses `tests/fixtures/control-model.cjs`, a local scripted model endpoint. It uses isolated Pi settings and sessions. It does not use providers, real API keys, inference, or the user's Pi data.

Meson finds Pi and Node on `PATH` before it restricts the test environment. Configure again after installing or moving either program. On Windows, the Pi UI test skips only when Meson did not find a required program.
