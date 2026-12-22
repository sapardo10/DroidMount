---
name: verify
description: How to check a change in this repo - targeted tests while you work, one look at the real behaviour, one full local CI run at the end. Use before you say a change is done.
---

1. While working and at the end, on the commit: `tool/ci.sh` (builds the app and runs `tests/dmtest.swift`).
2. Mount, daemon or transfer change: mount an emulator named `droidmount_<role>` with `ANDROID_SERIAL` set, copy a file both ways, then unmount.

When you will merge, make that last run with `~/.claude/team-kit/bin/ci-local-run.sh` instead: it runs the same CI and records the pass that the merge hook needs. Do not run CI twice.
If a check still fails after three fixes, stop and tell the owner what fails. Never edit a check to make your change pass.

## Repo notes
- When you finish, `mount | grep DroidMount` must print nothing.
- The owner's phone: ask first, and never install on it or drive it without the owner in chat.
