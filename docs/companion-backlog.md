# Companion backlog

Features for the Android Companion that are out of scope now. Remove an item when it ships.

- **Notifications for a Pi session.** A long press on a session turns on a notification when Pi finishes or needs the user. The app must watch while it is in the background, so it needs a foreground service or a push from the Machine.
- **Hands-free voice.** Speak to Pi, for example in a car, and hear Pi's replies through a good text-to-speech voice. Android's keyboard dictation often hears "Pi" wrong. Study the Android app of T3 Code, which has a similar design, for its speech input and output.
- **Two-way fold sync.** The phone reads the desktop Sidebar's Project folds now. A fold on the phone does not reach the desktop, because the Machine server has no channel to the shell process that owns the folds.
- **Grouped tool rows.** Merge a run of the same tool into one row, as the desktop `tool-rows` extension does.
- **More file browser actions.** Select many entries, show image thumbnails, download a folder, and move files over 16 MiB, which is the Machine's limit for one request.
- **Stale session records.** `user/terminal-sessions` keeps hundreds of old "running" records. Remove the records of Terminals that ended.
