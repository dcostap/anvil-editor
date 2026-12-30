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
| `data/core/markdown/message_text.lua` | One Markdown message, shared with External Agent Views |

The View takes a `session` table, not a Terminal View, so another owner can show a Conversation.

## Data

The View reads through the Machine server, as the Companion does, so it also works for Pi on another Machine. While its Pane shows, it reads new `agent_transcript` entries and `agent_read` five times each second while Pi works, and once each second while Pi is idle. A hidden Conversation reads nothing. The status line's dots redraw a few times each second instead of on each frame.

Pi cuts long entries to fit a page. The View loads the rest of a message at once, and the rest of a tool call when the user opens it. Older entries load when the top comes into view. The View anchors the first visible item, so a height change above it does not move what the user reads.

A live answer and the entry that it becomes share one text, so the selection and the parse stay.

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

## Checks

Run `runtime/pi_transcript.lua`, `ui/pi_conversation.lua` and `tests/pi-control.test.cjs`. Use the `pi-conversation`, `pi-conversation-working`, `pi-conversation-commands`, `pi-conversation-usage` and `pi-conversation-edit` render scenarios, each also with `-light`. For path links, also run `runtime/path_links.lua`.
