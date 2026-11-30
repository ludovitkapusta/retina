# Retina

Retina is a macOS console app for saving and restoring an external display profile. Choose a monitor, physical signal resolution, desktop resolution and scaling, fixed or adaptive refresh, SDR or HDR10, and an available color format and depth. Retina saves those choices in a local JSON file and can reapply them after a wake or reconnect.

## Requirements

- macOS 27 and Xcode Command Line Tools.
- An active, unmirrored external monitor with a unique serial number. Retina uses the serial number with the vendor and model to find the same monitor after a reconnect.

Retina runs in the logged-in user session without `sudo`. It uses private macOS APIs to read and set the physical output mode.

## Native app

```sh
./build-retina-app
open build/Retina.app
```

Choose a monitor and adjust **Physical signal** and **Desktop** side by side. **Preview** switches to the selected mode and starts a countdown. Choose **Keep** to use it or **Restore** to go back immediately. If the countdown expires, the display helper restores the previous mode.

**Refresh Displays** rescans connected displays and loads the selected display's active settings into a fresh draft.

**Open Profile** and **Save Profile** use the same JSON format as the console commands. Profiles saved by the app refer to the helper bundled inside `Retina.app`. If you move the app, open the profile and save it again to update that path.

### Restore on reconnect

Choose the settings you want to restore and turn on **Restore on reconnect**. Retina saves a copy of the selected settings and starts a background watcher for that monitor. The watcher applies the profile when it starts and after a reconnect, wake, or login, even with the app closed.

To change the profile the watcher uses, select new settings or open a saved profile and click **Use This Profile**. Switch **Restore on reconnect** off to stop the watcher. If you move `Retina.app`, turn the switch off and on from its new location so the watcher uses the correct path.

## Build the console tools

Build both executables from the repository root.

```sh
xcrun clang -Wall -Wextra -fobjc-arc -fmodules \
  -framework Foundation -framework QuartzCore -framework CoreGraphics \
  retina-ca-refresh.m -o retina-ca-refresh
xcrun swiftc retina-watch.swift -o retina-watch
```

## Configure a display

```sh
./retina-auto configure
./retina-auto try
./retina-auto apply
```

`configure` reads the connected monitors and their modes. Choose the physical signal sent over the cable, such as 3840 × 2160 or 1920 × 1080. Choosing a different signal size defaults to the matching desktop mode when one is available. You can also choose desktop scaling or type a desktop size such as `2560x1440` if macOS advertises it.

The refresh and color menus depend on the modes advertised for that signal. If the monitor exposes variable refresh rate (VRR), Retina offers it alongside fixed refresh. In VRR mode the listed refresh rate describes the advertised mode and the actual rate can vary. Options for panel image placement, aspect scaling, and hardware Dual Mode depend on what the monitor exposes in its own menu. Changes there can affect which modes Retina sees.

Setup writes `retina-watch.json` only after confirmation and leaves the display settings unchanged. `try` previews the saved profile and restores the previous display mode after about 15 seconds. This lets you check how the image fills the panel when the desktop and signal differ. `apply` uses the saved profile once. Retina attempts to restore the previous mode if macOS rejects the switch. Pass a path after any of these commands to work with a separate profile, such as `./retina-auto configure "$HOME/retina-office.json"`.

## Restore from the console

```sh
./retina-auto watch
```

The watcher applies the profile when it starts and rechecks it on wake, reconnect, or session activation. Restart the watcher after editing the profile so it reloads the file. `watch` accepts the same optional JSON path as `apply`.

For automatic start at login, a per-user LaunchAgent can run `retina-watch` with the configuration path. The [automation notes](retina-automation.md) describe the original LaunchAgent setup and its controls. Older configurations with the monitor identity and helper path still use the original 144 Hz HDR restoration behavior.

## Project notes

On an M1 Max running macOS 27.2 with an LG UltraGear+, Retina verified a 3840 × 2160 signal at 144.05 Hz with 12-bit, full-range RGB HDR10 while keeping a 3360 × 1890 HiDPI desktop. macOS Displays may show the nominal 60 Hz desktop mode. To inspect the physical rate, get the display ID with `xcrun swift retina-modes.swift list` and run `./retina-ca-refresh status DISPLAY_ID`.

- [HDR test results](retina-hdr-tests.md) cover mode trials, rollback, and signal verification.
- [Display API research](retina-lower-api-research.md) covers the lower-level diagnostics and experiments.
