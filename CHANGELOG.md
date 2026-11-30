# Changelog

All significant changes to this system are documented here.

---

## [2026-11-30] Session: 13:04

### Summary
Read the log from the Clara HD lock-up on 2026-11-29 (frozen on a stale dashboard with the LED on, recovered by a long power hold). Loop 178 was the only failed refresh in the surviving log: wifi never joined, curl returned 7, and `ErrorOnCurl` switched the framebuffer to landscape (`fbdepth -r 0`) and full-flashed. The screen never updated after that, and nothing more was logged from the main loop. The background wifi teardown at 07:01:41 finished normally and was not the cause. The error screen now keeps the current rotation and rotates `error.png` by `ImageRotate`, the same way the dashboard is rotated. Each error-screen draw now has a flushed log line and a time limit. Deployed to the Kobo over USB.

### Changes
- `src/TRMNL/trmnlloop.sh`: `ErrorOnCurl` no longer switches rotation. It rotates `error.png` with `convert` when `ImageRotate` is not 0.
- `src/TRMNL/trmnlloop.sh`: new `Draw` helper. It writes and syncs "drawing <what>" first, then runs the command under `busybox_kobo timeout -t 20 -s KILL` and logs when a draw is killed or fails.
- `src/TRMNL/trmnlloop.sh`: `/tmp/trmnl.json` is deleted before each request, so a failed curl logs "no response" instead of the previous response.

### Git Commits
- `a9189c2` - Draw the error screen without switching rotation, and bound each draw

### Next Steps
- [ ] When the next failed refresh happens, read the log and check for "drawing error image" → "drawing error message" → "Failure 1, suspending" → the next loop recovering
- [ ] Check on the device that busybox 1.17.1 `timeout -t` works (its help text is stripped out)
- [ ] The error message text reads sideways on a landscape-rotated setup; decide whether to keep it or drop it
- [ ] Consider logging key presses in `watch_key.lua`, so a lock-up log shows whether stop/power was pressed

---
