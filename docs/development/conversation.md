# Conversation

A Terminal View with Pi can show Pi's Conversation instead of its Terminal. `terminal:toggle_conversation` switches between the two. Pi keeps running in the Terminal Session, so its Pane, Tab, Snooze and agent tools do not change.

| File | Purpose |
| --- | --- |
| `data/plugins/pi_conversation/init.lua` | Connects the Conversation to its Terminal View: place, focus, input, Workspace state and commands |
| `data/plugins/pi_conversation/view.lua` | Requests, layout, input and drawing |
| `data/plugins/pi_conversation/transcript.lua` | Turns transcript entries into blocks, without a View |
| `data/core/markdown/message_text.lua` | One Markdown message, shared with External Agent Views |

The View takes a `session` table, not a Terminal View, so another owner can show a Conversation.

## Data

The View reads through the Machine server, as the Companion does, so it also works for Pi on another Machine. While its Pane shows, it reads new `agent_transcript` entries and `agent_read` five times each second while Pi works, and once each second while Pi is idle. A hidden Conversation reads nothing. The status line's dots redraw a few times each second instead of on each frame.

Pi cuts long entries to fit a page. The View loads the rest of a message at once, and the rest of a tool call when the user opens it. Older entries load when the top comes into view. The View anchors the first visible item, so a height change above it does not move what the user reads.

A live answer and the entry that it becomes share one text, so the selection and the parse stay.

When Pi goes back in its session tree, the last entry is no longer on the branch, and the View loads the branch again. After its own `pi.rewind`, the View ignores the messages that the user left until Pi has gone back.

## Commands

The Conversation runs `/model`, `/thinking`, `/undo`, `/tree`, `/copy`, `/copy-all` and `/compact` itself. Pi runs its prompts and skills. Built-in and extension commands need Pi's own screen, so the View switches to the Terminal and types them there.

A saved prompt of one line completes while the user types its start, anywhere in the message. Tab accepts it. In an empty box, Tab accepts the next prompt that an optional extension predicts. Without that extension, nothing shows.

## Checks

Run `runtime/pi_transcript.lua`, `ui/pi_conversation.lua` and `tests/pi-control.test.cjs`. Use the `pi-conversation`, `pi-conversation-working` and `pi-conversation-commands` render scenarios, each also with `-light`.
