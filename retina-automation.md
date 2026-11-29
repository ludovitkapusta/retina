# LG refresh restoration

Project directory: `~/dev/retina`. Sources, tools, configuration and diagnostic
captures are kept here. The installed LaunchAgent and runtime log stay in their
standard `~/Library` locations.

Installed per-user LaunchAgent: `sk.ludovit.retina-refresh`.

After login, display addition/removal, wake and session activation, the agent
waits 3 seconds for enumeration, finds the configured LG by vendor/model/serial,
and checks physical timing using CADisplay. IDs are resolved after each event.
If needed it invokes the tested `retina-ca-refresh set-hdr144` helper, which
uses an advertised 12-bit full-range HDR10 mode and arms a separate rollback
process. It verifies the result and unchanged desktop/backing dimensions.

The watcher respects the current logical resolution. It only operates on a
4K HiDPI display with HDR already enabled. It does not enable HDR against a
manual SDR choice, affect other monitors, or force a refresh on every poll. A fallback reads the CADisplay connection
generation and activation/mirroring state every 3 seconds and schedules recovery
when the display reappears, its generation changes, or activation/mirroring changes. Ordinary mode
changes are ignored, so manual refresh choices remain until a later reconnect,
wake or login event. Pending restoration has three bounded retries at 5-second
intervals if the connection is not ready. Mirrored displays are skipped.

## Control

```sh
~/dev/retina/retina-auto apply   # Restore once; finds the LG automatically, even after its ID changes
~/dev/retina/retina-auto off
~/dev/retina/retina-auto on
~/dev/retina/retina-auto status
```

Disabling is persistent across login; it leaves current display settings alone.

## Files

- `~/dev/retina/retina-watch.swift` and compiled `retina-watch`: event watcher.
- `~/dev/retina/retina-watch.json`: target identifiers and helper path.
- `~/dev/retina/retina-ca-refresh.m` and compiled `retina-ca-refresh`: display helper.
- `~/Library/LaunchAgents/sk.ludovit.retina-refresh.plist`: login service.
- `~/Library/Logs/retina-watch.log`: concise event/verification log.

Keep the compiled tools and config at their configured paths. This uses private
macOS 27 APIs; the watcher refuses other major OS versions.

## Validation

Compiled the Objective-C helper with warnings enabled and the Swift watcher.
Validated the launch plist and loaded the service into the graphical user session.
Read-only `--once` recognized the working mode without changing it.
For an end-to-end recovery test, reverted the link to ordinary 60Hz HDR and
restarted the service. It detected 60Hz, restored 144.05Hz/12-bit HDR, and verified
3360×1890 HiDPI with a6720×3780 backing surface unchanged. An actual cable
reconnect and wake test with the user remain to be observed.


## Reconnect correction

The first callback-only version did not observe its expected add/remove event
after the user's TB4 reconnect. The service remained running and the monitor
returned to60Hz. Added a3-second CADisplay.connectionSeed fallback. It handles
reconnects that retain the same CG display ID and does not treat the ordinary
nominal60Hz CoreGraphics value as an error. On startup it restored and verified
144.05Hz/12-bit HDR. Its own physical-mode switch did not change connectionSeed
(observed seed9 before and after), so it does not cause a reapply loop.
A fresh physical-reconnect confirmation is pending from the user.

## Restart/readiness correction — 2026-11-14

The LaunchAgent was running after restart, but its long-lived CoreGraphics state
reported the LG as inactive or mirrored. A fresh process reported the same display
active and unmirrored at 3360×1890 HiDPI / 60Hz HDR. Discovery, identity matching,
activation and mirroring checks now run in the fresh helper process using
`status-target VENDOR MODEL SERIAL`. The setter independently rechecks that the
selected display is active and unmirrored before making changes.

The connection signature now includes activation and mirroring. If activation
finishes after the bounded retries, polling schedules recovery even if the
connection seed stays unchanged. Physical refresh is excluded from this signature,
so a manual refresh change alone still does not trigger restoration.

Rebuilt both tools and restarted the registered LaunchAgent. It restored the real
display from 60Hz HDR to 144.05Hz / 12-bit HDR while preserving 3360×1890 and its
6720×3780 backing surface. `retina-auto apply` also recognized the restored mode.
The read-only IOAV probe independently confirmed 3840×2160 at 144.05034Hz,
12-bit output, colorimetry 9 and EOTF 2, matching the earlier normal HDR color setup.
A temporary helper simulation also passed: an inactive target stayed unchanged,
activation after all startup retries triggered one restoration with the same seed,
and a subsequent manual 60Hz choice did not trigger another restoration.
An actual reboot with this version has not yet been tested.
