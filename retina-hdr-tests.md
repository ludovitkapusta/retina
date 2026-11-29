# HDR tests — 2026-11-01

Setup: M1 Max, macOS 27, LG ULTRAGEAR+ (user reports 32GX870B-B), CalDigit TS4.

No test configuration was saved permanently. Original state restored and verified:
3200×1800 LowDPI, 144 Hz, HDR on, 12-bit output reported by SkyLight.

| Logical desktop | Backing pixels | Hz | Test result |
|---|---|---:|---|
| 2560×1440 HiDPI | 5120×2880 | 144 | 10-bit and 12-bit PQ donor formats normalize to SDR; atomic and separate output transactions both fail to retain HDR |
| 2560×1440 HiDPI | 5120×2880 | 95 | 10-bit PQ remains active; SkyLight HDR state reads true; automatic rollback verified |
| 3200×1800 HiDPI | 6400×3600 | 95 | Prior trial normalizes PQ to SDR |

Read-only enumeration (`retina-hdr-modes.txt`) offers HDR at 144 Hz through
2048×1152 HiDPI, but not 2304×1296 or 2560×1440 HiDPI. At 95 Hz, 2560×1440
HiDPI offers HDR while 3008×1692 and 3200×1800 HiDPI do not.

These observations are consistent with an internal rendering/display pipeline
restriction; they do not establish whether it is hardware, driver policy, or a
dock/connection interaction. DSC-capable color elements are present on the
external DCP interface; this alone does not establish the live DSC state.

Next useful experiment: connect the monitor directly to the Mac using a suitable
USB-C video cable or USB-C to DisplayPort connection, enumerate display IDs and
modes again, then repeat the trials. Do not assume mode IDs survive reconnection.

## Direct connection follow-up

User reports bypassing TS4. Built-in Retina display is now online as well.
The complete HiDPI HDR mode enumeration is byte-for-byte identical to the TS4
enumeration (`retina-hdr-modes-direct.txt` versus `retina-hdr-modes.txt`).

- Mode 96, 2560×1440 HiDPI / 144 Hz: both 10-bit and 12-bit PQ overrides normalize
  to SDR, including the second output-only transaction.
- Alternate mode 97, same size and rate: 10-bit PQ also normalizes to SDR.
- Every trial restored its starting configuration. Final read-back confirms
  2560×1440 HiDPI / 95 Hz, HDR enabled, 12-bit PQ.

Bypassing the dock did not remove the restriction in this test. This strongly
points toward the Mac/macOS display pipeline, but does not distinguish a driver
policy from a hardware limit. The script has not successfully overridden this
restriction. Further attempts require a different mechanism, not repeated calls
to SLSConfigureDisplayOutputMode with the same formats.

Commands:

```sh
swift ~/dev/retina/retina-modes.swift list
swift ~/dev/retina/retina-modes.swift hdr-modes DISPLAY_ID
swift ~/dev/retina/retina-modes.swift force-hdr DISPLAY_ID MODE_ID 10
swift ~/dev/retina/retina-modes.swift force-hdr DISPLAY_ID MODE_ID 12
```


## Separate physical refresh trial — macOS 27.2 (26B123)

Starting state: 3360×1890 HiDPI (6720×3780 backing), 95Hz, SDR8.
Matched external AppleCLCD2 reports digital-out color78/timing75. Live advertised
physical timing74 is 3840×2160@144.05034 and supports the same SDR color78.
Created `retina-refresh.m` and compiled `retina-refresh` with warnings enabled.
The tool preserves the current logical mode, selects an advertised matching
physical timing, and launches a separate 15-second restoration process first.

Non-root IOMobileFramebufferSetDigitalOutMode(78,74) returns0xe00002c1
(kIOReturnNotPrivileged). Read-back remains color78/timing75 and unchanged
3360×1890 HiDPI95. `sudo -n` cannot run because a local password is required.
No root mutation has been tested. Root may still be insufficient if the driver
requires an entitlement. User can run `sudo ~/dev/retina/retina-refresh 2 try144` locally;
this is a temporary experiment and does not persist a mode.


## SUCCESS: CADisplay connection-mode override (macOS 27.2)

The user correctly challenged the assumption that root or special entitlements
were necessary. Official BetterDisplay binary declares no private framebuffer
entitlement, and imports CADisplay/CADisplayMode. A separately implemented
private Core Animation API path succeeds where IOMobileFramebuffer direct
selection returned kIOReturnNotPrivileged.

Created retina-ca-refresh.m and compiled retina-ca-refresh. It selects an
existing nonvirtual, fixed-rate CADisplayMode with identical physical dimensions,
bit depth, HDR state and color mode; only the rate differs. Calls
CADisplay.setCurrentMode: as the ordinary user, without sudo or SIP changes.

- Initial desktop: 3360×1890 HiDPI, backing6720×3780, nominal95Hz, SDR8.
- Initial physical mode: 3840×2160 at95.03Hz.
- Trial physical mode: 3840×2160 at144.05Hz, same SDR8 RGB format.
- Logical and backing dimensions remain unchanged.
- Independent IOAV GetLinkData read reports144.050338745Hz.
- CVDisplayLink callback cadence measured144.051Hz over288 callbacks. This
  corroborates display-link timing, not a guarantee every app draws unique frames.
- Separate-process15-second trial rollback succeeded.
- Subsequently set144 again and left it active at the user's request.
- User confirmed image is fine.
- CoreGraphics/System Settings may continue reporting nominal95Hz.
- No HDR experiment was performed on this new API path.

Use:

```sh
~/dev/retina/retina-ca-refresh list 2
~/dev/retina/retina-ca-refresh try144 2
~/dev/retina/retina-ca-refresh set144 2
~/dev/retina/retina-ca-refresh set95 2
```

Override is not a launch agent and has not been tested across sleep/reconnection.
Display IDs must be checked again after changing connections.

This successful144Hz SDR result supersedes earlier suggestions that the absence
of an ordinary3360HiDPI144 mode established a hardware limit. HDR still needs
its own test; GPBandwidth units and8-byte surface hypothesis remain unverified.


## SUCCESS: 3360×1890 HiDPI +144Hz + HDR10

First directly selecting an HDR CADisplayMode produced PQ on the wire but left
SLSDisplayIsHDRModeEnabled false. Do not treat physical HDR signaling alone as
confirmation that the compositor has HDR enabled. That trial rolled back.

Successful sequence implemented by try-hdr144 / set-hdr144:

1. Preserve logical3360×1890 and backing6720×3780.
2. Select same-size60Hz HiDPI CoreGraphics mode120.
3. Enable HDR with SLSDisplaySetHDRModeEnabled and verify SLS state true.
4. Select advertised CADisplay fixed3840×2160/144.05Hz HDR10 RGB full-range10-bit.
5. Verify physical-mode identity and unchanged logical/backing dimensions.

Evidence:
- CADisplay current mode:3840×2160/144.05Hz HDR10 RGB10-bit.
- Independent IOAV link data:144.050338745Hz,10bit, EOTF2(PQ).
- SLSDisplayIsHDRModeEnabled:true.
- Monitor HDR status confirmed by user during trial.
- CVDisplayLink callback cadence144.051Hz(288 callbacks).
- Separate-process trial rollback succeeded, restoring previousSDR144.
- Subsequently set-hdr144 succeeded and was left active at user's request.
- CoreGraphics nominal mode remains3360×1890 HiDPI60Hz; this is not the actual
  connection/callback rate. No SIP change, root or third-party app installation.

Command (current display ID2):

```sh
~/dev/retina/retina-ca-refresh set-hdr144 2
```

Sleep/wake and reconnect persistence remain untested. No automatic protection
daemon or login item is installed. The earlier hypothesized hardware ceiling
is not established by the failed standard-mode selections; this success
supersedes the inference that this combination cannot run on M1 Max.


## Color fidelity correction: default HDR must preserve 12-bit output

User A/B comparison reports lighter/less saturated orange with our original
10-bit144Hz override than normal60Hz HDR. This was not merely an HDR-versus-SDR
preference and earlier reassurance about normal HDR appearance was insufficient.

After ordinary HDR off/on at the same60Hz logical mode, IOAV wire data shows:
12-bit, RGB encoding0, full dynamic range0, colorimetry9, EOTF2(PQ).
Our former10-bit144Hz output shows:10-bit, RGB0, range0, colorimetry16, EOTF2.
CADisplay.colorGamut reports gamut_P3 for all these modes and is not a sufficient
check of actual wire colorimetry. Read live IOAV data to compare.

A12-bit144Hz CADisplay selection succeeds and retains colorimetry9. Changed
set-hdr144 and try-hdr144 to select12-bit advertised full-range HDR10 mode.
The existing command remains unchanged. No saturation/contrast compensation
was applied and no brightness/gamma settings were changed.

Final read-back compares identical depth/encoding/range/colorimetry/EOTF fields
against normal60Hz HDR, with only refresh rate changed from59.99663 to144.05034Hz.
Logical desktop remains3360×1890 HiDPI, backing6720×3780. SLSHDR state confirmed
true. Left corrected12-bit144Hz HDR active for user visual comparison.
Artifacts: retina-color-regular-hdr60.json, retina-color-hdr144-12-final.json.

Do not attribute the saturation difference simply to10-versus12-bit quantization:
the actual colorimetry field also changed in the old selection. User visual
confirmation is still needed to establish that the reported symptom is fixed.
