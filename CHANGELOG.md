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

## [2026-12-08] Session: 11:31

### Summary
Read the Clara HD log for Nov 30 11:07 to Dec 7 07:56: one run of 1227 refreshes, ended by a power hold. No refresh ran past its planned sleep. The Nov 30 error-screen fix held, with 83 failed refreshes drawn and recovered. The reported lock-ups were on Dec 5 and Dec 7. Wifi failed on the 06:31 wake and again on the 60s retry. The second failure then slept for the last server rate, which was the overnight 33522s (9.3h), so the error screen stayed up until a power tap. The retry is now capped at the 900s default.

Wifi fails to get an IP on about 13% of wakes (30% at 06:00, 15-20% from 15:00 to 20:00). 157 of the 168 misses never reached DHCP within the 8s wait. Successful connects take 4-5s, with a tail out to 8s. 39 of 111 first failures also failed the 60s retry. A timeout now logs `wpa_state`, to tell a slow AP from a dead connect. Both changes were deployed to the Kobo over USB, and `ConnectedGracePeriod` on the device was set to 12, for a 20s wait in total (the 15s association limit plus DHCP).

### Changes
- `src/TRMNL/trmnlloop.sh`: second and later failures retry after at most `DEFAULT_REFRESH` (900s)
- `src/TRMNL/trmnlloop.sh`: the "No IP obtained" warning now includes `wpa_state`
- Device `config.json` (not in the repo): `ConnectedGracePeriod` changed from 0 to 12

### Git Commits
- `4209457` - Cap the second-failure retry at the default refresh
- `c997542` - Log the wpa state when the wifi gives up waiting for an IP

### Next Steps
- [ ] Start TRMNL again from the Kobo menu (it was stopped on Dec 7)
- [ ] After a few days, read the log: check that no failure retry exceeds 900s, tally `wpa_state` on the "No IP obtained" lines and compare the miss rate with the 13% baseline
- [ ] If misses are DISCONNECTED/INACTIVE, look at the AP side (evening peak, band steering) rather than the wait

---
