# Conversation

A Terminal View with Pi can show Pi's Conversation instead of its Terminal. `terminal:toggle_conversation` switches between the two. Pi keeps running in the Terminal Session, so its Pane, Tab, Snooze and agent tools do not change.

Settings → Terminal → Open Pi in Conversation View (`config.plugins.terminal.open_pi_as_conversation`) is off by default. `terminal:toggle_conversation_by_default` changes the same setting from the Command Palette. When on, the View switches once Pi identifies itself. A manual switch or a saved Workspace choice takes precedence. A new Pi in the same shell gets the default again.

| File | Purpose |
| --- | --- |
| `data/plugins/pi_conversation/init.lua` | Connects the Conversation to its Terminal View: place, focus, input, Workspace state and commands |
| `data/plugins/pi_conversation/view.lua` | Requests, layout and input |
| `data/plugins/pi_conversation/drawing.lua` | Drawing |
| `data/plugins/pi_conversation/message_box.lua` | The editable form of a message: the message box, and a message that the user edits in its place |
| `data/plugins/pi_conversation/selection.lua` | One selection across messages |
| `data/plugins/pi_conversation/transcript.lua` | Turns transcript entries into blocks, without a View |
| `data/plugins/pi_conversation/subagents.lua` | What the rows of subagents say, without a View |
| `data/plugins/pi_conversation/aside.lua` | Draws the subagents, and shows the session of one in the aside |
| `data/core/markdown/message_text.lua` | One Markdown message, shared with External Agent Views |

The View takes a `session` table, not a Terminal View, so another owner can show a Conversation.

## Data

The View reads through the Machine server, as the Companion does, so it also works for Pi on another Machine. While its Pane shows, it reads new `agent_transcript` entries and `agent_read` at the same time, five times each second while Pi works, and once each second while Pi is idle. A hidden Conversation reads nothing. The status line's dots redraw a few times each second instead of on each frame.

Pi cuts long entries to fit a page. The View loads the rest of a message before it shows, and the rest of a tool call when the user opens it. A page also waits until its last screen is formatted. Both waits have a limit, so a slow link or a very long message shows late instead of never. Do not show a page earlier in parts: each part that follows moves the text.

Older entries load when the user scrolls near the top, or when the messages do not fill the View. The View anchors the first visible item, so a height change above it does not move what the user reads, also during a scroll. A run of steps keeps its key while older steps join it, so it stays open.

The View goes straight to the end when it opens, shows again or changes its size. Only live messages move it smoothly, by at most one screen.

A live answer and the entry that it becomes share one text, so the selection and the parse stay. A table row of a live answer waits until it is whole, because an incomplete one turns the table back into its Markdown source.

When Pi goes back in its session tree, the last entry is no longer on the branch, and the View loads the branch again. After its own `pi.rewind`, the View ignores the messages that the user left until Pi has gone back.

## Text

The message box, a sent message and a message that the user edits all show Markdown as Live Preview does. A sent text moves from the box into the conversation and stays the same View, so its look does not change.

A `MessageBox` is a full Editor. It is the active View, so each text command works in it. The commands of the Conversation come first where they apply: `handle_selection_command` gives the Conversation the moves that leave the text, and the key bindings have predicates.

A file goes into a message as its absolute path at the caret. A View with `markdown_path_links(path)` shows each path that the function accepts as a link with the file's name; the caret in the path shows its text, and a click calls `markdown_open_path(path, x, y)`. `chat.send` with `literal` keeps the paths in the text for Pi. For Pi on another Machine, the View first copies the file there.

## Draft

Pi's own editor holds the one draft, and the box mirrors it. The View sends a change after a short pause, and at once when the user switches to the Terminal or runs something that needs the text there. `pi_draft` is the last text that both sides had. When both change at once, both texts stay. After a failed request, the View reads Pi's draft before it sends again.

Alt+Up takes the messages that wait back into the box. Pi puts them in its editor, and the shared draft brings them here. Stop does the same, because Pi then returns its queue.

## Editing messages

F2 turns the messages into boxes, and the caret moves between them past the tool calls. Nothing of this is saved, and Escape drops it. A sent message replaces the old one on a new branch of Pi's session. A changed answer needs Ctrl+Enter or its button, because Enter types a new line there; Pi then goes on from the new text.

Moving or clicking back into the prompt ends message navigation. Up stays in the prompt. F2 resumes an unsent edit, or starts again at the last visible message.

A failed `pi.rewind` leaves the box open with its text.

## Commands

The Conversation runs `/model`, `/thinking`, `/undo`, `/tree`, `/copy`, `/copy-all`, `/compact` and `/usage` itself. It also runs `/compact-with-model` when a Pi extension compacts with a chosen model (`compact_with_model` in `pi.models`); its usage popup then has a button for it. Pi runs its prompts and skills. Built-in and extension commands need Pi's own screen, so the View switches to the Terminal and types them there.

A saved prompt of one line completes while the user types its start, anywhere in the message. Tab accepts it. In an empty box, Tab accepts the next prompt that an optional extension predicts. Without that extension, nothing shows.

## Subagents

An optional Pi extension runs subagents, each a Pi of its own. Without it, nothing about subagents shows. The View learns of them through [`subagents` of `agent_transcript`](machines.md#pi-subagents). They show where Pi started them, and above the message box while they run and for a minute after. At most six rows show there; `conversation:show_subagents` or the count in the status line lists all of them.

A click opens the subagent's session in the aside: beside the messages, or over them in a View narrower than two sides of 440 pixels. The aside is a second Conversation whose `session` has `subagent` and `owner`. It reads the subagent's transcript in place of Pi's, sends messages and stops to the subagent, and keeps an unsent message until it opens again. It has no commands that change Pi, no shared draft and no message editing. Pi reaches only the subagents that it started itself, so the session of a deeper one has no message box. The Workspace does not save the aside.

The Conversation in the Terminal View owns the aside, gives it its place and passes it the pointer. `focus_box()` is the box that has the keys, on either side.

## Cold cache

Providers keep a prompt cache for up to an hour. When Pi is idle and its last answer is 50 minutes old, the status line says that the cache is probably cold. The time comes from the entries, so it needs no extension.

## Checks

Run `runtime/pi_transcript.lua`, `runtime/pi_subagents.lua`, `ui/pi_conversation.lua` and `tests/pi-control.test.cjs`. Use the `pi-conversation`, `pi-conversation-working`, `pi-conversation-commands`, `pi-conversation-usage`, `pi-conversation-edit`, `pi-conversation-agents` and `pi-conversation-agents-aside` render scenarios, each also with `-light`, and `pi-conversation-agents-aside-narrow`. For path links, also run `runtime/path_links.lua`.
