# Retina

Retina is a set of macOS command-line tools for inspecting external display modes and restoring 144 Hz HDR on a compatible 4K monitor while preserving the current HiDPI desktop resolution.

On an M1 Max running macOS 27.2 with an LG UltraGear+, Retina verified a 3840 × 2160 signal at 144.05 Hz with 12-bit, full-range RGB HDR10. The desktop stayed at 3360 × 1890 HiDPI with a 6720 × 3780 backing surface. macOS Displays may still show the nominal 60 Hz desktop mode. Use Retina’s status command to read the physical refresh rate.

## Requirements

- macOS 27 and Xcode Command Line Tools for `clang`, `swift`, and `swiftc`.
- An active, unmirrored external 4K monitor that advertises a 144 Hz, 12-bit HDR10 mode.

The refresh helper uses private macOS display APIs. The tested setup runs in the logged-in user session without `sudo` or SIP changes.

## Build and try

From the repository root, build the display helper and find the monitor’s current display ID.

```sh
xcrun clang -Wall -Wextra -fobjc-arc -fmodules \
  -framework Foundation -framework QuartzCore -framework CoreGraphics \
  retina-ca-refresh.m -o retina-ca-refresh
xcrun swift retina-modes.swift list
```

Replace `2` below with the ID from the listing. Display IDs can change after reconnecting.

```sh
display_id=2
./retina-ca-refresh status "$display_id"
./retina-ca-refresh list "$display_id"
./retina-ca-refresh try-hdr144 "$display_id"
```

`status` and `list` are read-only. `try-hdr144` starts a temporary trial and restores the previous mode after about 15 seconds. If the trial works, run `./retina-ca-refresh set-hdr144 "$display_id"` to keep the mode active until the next display mode change.

## Restore automatically

The watcher checks the configured monitor at startup and after wake or reconnect. It only restores the mode on a 4K HiDPI display with HDR already enabled. It identifies the monitor by vendor, model, and serial number each time.

Build the watcher with `xcrun swiftc retina-watch.swift -o retina-watch`. Create a local `retina-watch.json` with numeric `vendor`, `model`, and `serial` fields and a `helper` string containing the absolute path to the compiled `retina-ca-refresh`. Run `./retina-auto apply` to check and restore the mode once.

For restoration at login, a per-user LaunchAgent runs `retina-watch` with the configuration path. The LaunchAgent plist is local to the Mac. See the [automation notes](retina-automation.md) for the service, controls, and log location.

## Project notes

- [HDR test results](retina-hdr-tests.md) cover mode trials, rollback, and physical signal verification.
- [Display API research](retina-lower-api-research.md) covers the lower-level diagnostics and experiments.
