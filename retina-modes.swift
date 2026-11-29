#!/usr/bin/env swift
// macOS display-mode inspector and experimental HDR override. No dependencies, no sudo.
// Tested 2026-11-01: M1 Max / macOS 27 / LG ULTRAGEAR+ via TS4.
// SkyLight accepts a donor PQ format for mode 112 but normalizes it back to SDR.
// This override therefore DOES NOT currently solve 3200x1800 HiDPI HDR on that setup.
// Sources: github.com/joevt/AllRez (AppleMisc.h), local SkyLight disassembly.
// Undocumented output-format ABI can change with macOS updates.
// Run: swift ~/dev/retina/retina-modes.swift help
import AppKit
import CoreGraphics
import Darwin

func fail(_ message: String) -> Never {
    fputs("Error: \(message)\n", stderr)
    exit(1)
}

func modes(_ display: CGDirectDisplayID) -> [CGDisplayMode] {
    let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
    return (CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode] ?? []).sorted {
        if $0.width != $1.width { return $0.width < $1.width }
        if $0.height != $1.height { return $0.height < $1.height }
        if $0.pixelWidth != $1.pixelWidth { return $0.pixelWidth < $1.pixelWidth }
        if $0.refreshRate != $1.refreshRate { return $0.refreshRate < $1.refreshRate }
        return $0.ioDisplayModeID < $1.ioDisplayModeID
    }
}

func describe(_ mode: CGDisplayMode) -> String {
    let scale = Double(mode.pixelWidth) / Double(max(mode.width, 1))
    let kind = scale > 1.01 ? "HiDPI" : "LowDPI"
    let hz = mode.refreshRate > 0 ? String(format: "%.3f Hz", mode.refreshRate) : "Hz unknown/variable"
    return "\(mode.width)x\(mode.height)  backing=\(mode.pixelWidth)x\(mode.pixelHeight)  \(kind)  \(hz)  mode=\(mode.ioDisplayModeID)"
}

func displays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success else { fail("Cannot count displays") }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    let error = ids.withUnsafeMutableBufferPointer { CGGetOnlineDisplayList(count, $0.baseAddress, &count) }
    guard error == .success else { fail("Cannot enumerate displays: \(error.rawValue)") }
    return Array(ids.prefix(Int(count)))
}

func name(_ id: CGDirectDisplayID) -> String {
    NSScreen.screens.first {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
    }?.localizedName ?? "Display"
}

// Private SkyLight ABI verified against the local macOS 27 ARM64 framework.
// Link descriptions contain four UInt32 values: depth, encoding, EOTF, range.
// PQ HDR uses EOTF=2. We reuse an actual advertised HDR description; no invented formats.
struct OutputFormat: Equatable {
    let first: UInt64
    let second: UInt64
    var depth: UInt32 { UInt32(truncatingIfNeeded: first) }
    var hdr: Bool { UInt32(truncatingIfNeeded: second) == 2 }
    var text: String { "depth=\(depth), raw=\(String(first, radix: 16)):\(String(second, radix: 16))" }
}
final class HDRControl {
    typealias GetCurrent = @convention(c) (UInt32, UnsafeMutablePointer<Int32>) -> Int32
    typealias GetLinks = @convention(c) (UInt32, Int32, UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32
    typealias Configure = @convention(c) (OpaquePointer, UInt32, UInt64, UInt64) -> Int32
    typealias Enabled = @convention(c) (UInt32) -> Bool
    let current: GetCurrent
    let links: GetLinks
    let configure: Configure
    let enabled: Enabled
    init() {
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 else {
            fail("Experimental HDR ABI is currently restricted to macOS 27.")
        }
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else {
            fail("Cannot load SkyLight")
        }
        func load<T>(_ name: String, _ type: T.Type) -> T {
            guard let symbol = dlsym(handle, name) else { fail("Missing private API: \(name)") }
            return unsafeBitCast(symbol, to: type)
        }
        current = load("SLSGetCurrentDisplayMode", GetCurrent.self)
        links = load("SLSGetDisplayOutputModeLinkDescriptions", GetLinks.self)
        configure = load("SLSConfigureDisplayOutputMode", Configure.self)
        enabled = load("SLSDisplayIsHDRModeEnabled", Enabled.self)
    }
    func formats(_ id: UInt32, _ index: Int32) -> ([OutputFormat], Int) {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 16)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
        var count: Int32 = 256
        var active: Int32 = -1
        let error = links(id, index, buffer, &count, &active)
        guard error == 0, count >= 0, count <= 256 else { fail("Cannot read output formats: \(error)") }
        return ((0..<Int(count)).map { offset in
            let p = buffer.advanced(by: offset * 16)
            return OutputFormat(first: p.load(as: UInt64.self), second: p.load(fromByteOffset: 8, as: UInt64.self))
        }, Int(active))
    }
    func active(_ id: UInt32) -> OutputFormat {
        var index: Int32 = 0
        guard current(id, &index) == 0 else { fail("Cannot read current private display mode") }
        let (values, active) = formats(id, index)
        guard values.indices.contains(active) else { fail("Current output format is unavailable") }
        return values[active]
    }
}

func configure(_ id: CGDirectDisplayID, _ mode: CGDisplayMode, permanent: Bool, hdr: HDRControl? = nil, output: OutputFormat? = nil, outputOnly: Bool = false) -> CGError {
    var config: CGDisplayConfigRef?
    let begin = CGBeginDisplayConfiguration(&config)
    guard begin == .success, let config else { return begin }
    if !outputOnly {
        let set = CGConfigureDisplayWithDisplayMode(config, id, mode, nil)
        guard set == .success else { CGCancelDisplayConfiguration(config); return set }
    }
    if let hdr, let output {
        let error = hdr.configure(config, id, output.first, output.second)
        guard error == 0 else {
            CGCancelDisplayConfiguration(config)
            return CGError(rawValue: error) ?? .failure
        }
    }
    return CGCompleteDisplayConfiguration(config, permanent ? .permanently : .forSession)
}

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "list"
if command == "help" || command == "--help" {
    print("""
    Retina Modes — inspect native macOS display modes

      swift ~/dev/retina/retina-modes.swift list
      swift ~/dev/retina/retina-modes.swift modes DISPLAY_ID [WIDTH HEIGHT]
      swift ~/dev/retina/retina-modes.swift try DISPLAY_ID MODE_ID
      swift ~/dev/retina/retina-modes.swift hdr-status DISPLAY_ID
      swift ~/dev/retina/retina-modes.swift hdr-modes DISPLAY_ID
      swift ~/dev/retina/retina-modes.swift force-hdr DISPLAY_ID [MODE_ID [10|12]]

    'list' and 'modes' are read-only. Use IDs from the current listing.
    'try' temporarily switches an existing mode. Type KEEP + Return within
    15 seconds to save it permanently; otherwise the previous mode is restored.
    Ctrl-C is ignored during the trial so the rollback can finish.
    Mirrored displays are refused. Do not disconnect the display during a trial.

    backing = rendered pixels, not necessarily the cable signal resolution.
    force-hdr experimentally applies a real PQ HDR output format directly using
    private SkyLight API, even if the target mode does not advertise HDR.
    It uses the same 15-second KEEP confirmation and restores the original
    mode AND output format on timeout. It may produce a blank/green image.
    It cannot create a missing HiDPI/144 Hz mode or guarantee HDR compatibility.
    hdr-status reads the private HDR state and current output format.
    HDR override ABI is currently restricted to macOS 27.
    This tool does not create modes or force refresh rates.
    Public CoreGraphics mode enumeration does not report HDR compatibility.
    Verify HDR in macOS Displays and the monitor OSD after switching.
    """)
    exit(0)
}

let ids = displays()
if command == "list" {
    guard args.count <= 1 else { fail("Usage: list") }
    for id in ids {
        print("\(name(id))  display=\(id)  \(CGDisplayIsBuiltin(id) != 0 ? "built-in" : "external")")
        if let mode = CGDisplayCopyDisplayMode(id) { print("  current: \(describe(mode))") }
    }
    if ids.isEmpty { print("No online displays visible to this process.") }
    exit(0)
}
guard ["modes", "try", "force-hdr", "hdr-status", "hdr-modes"].contains(command) else { fail("Unknown command. Run with help.") }
guard args.count >= 2, let id = UInt32(args[1]), ids.contains(id) else { fail("Use an online display ID from 'list'.") }
let available = modes(id)
if command == "hdr-status" {
    guard args.count == 2 else { fail("Usage: hdr-status DISPLAY_ID") }
    let control = HDRControl()
    print("HDR enabled: \(control.enabled(id))")
    print("Active output: \(control.active(id).text)")
    if let mode = CGDisplayCopyDisplayMode(id) { print(describe(mode)) }
    exit(0)
}
if command == "hdr-modes" {
    guard args.count == 2 else { fail("Usage: hdr-modes DISPLAY_ID") }
    let control = HDRControl()
    for mode in available where mode.pixelWidth > mode.width {
        let formats = control.formats(id, mode.ioDisplayModeID).0
        print("\(describe(mode))  HDR-offered=\(formats.contains { $0.hdr })")
    }
    exit(0)
}
if command == "modes" {
    guard args.count == 2 || args.count == 4 else { fail("Usage: modes DISPLAY_ID [WIDTH HEIGHT]") }
    var selected = available
    if args.count == 4 {
        guard let w = Int(args[2]), let h = Int(args[3]), w > 0, h > 0 else { fail("Invalid dimensions") }
        selected = available.filter { $0.width == w && $0.height == h }
    }
    let current = CGDisplayCopyDisplayMode(id)?.ioDisplayModeID
    print("\(name(id))  display=\(id)")
    for mode in selected { print("\(mode.ioDisplayModeID == current ? "*" : " ") \(describe(mode))") }
    print("\(selected.count) modes. HDR capability is not exposed by this API.")
    exit(0)
}
let forcingHDR = command == "force-hdr"
guard args.count == 3 || (forcingHDR && (args.count == 2 || args.count == 4)) else {
    fail("Usage: try DISPLAY_ID MODE_ID | force-hdr DISPLAY_ID [MODE_ID [10|12]]")
}
guard isatty(STDIN_FILENO) == 1 else { fail("Run trials in an interactive terminal for confirmation.") }
guard CGDisplayIsInMirrorSet(id) == 0 else { fail("Disable display mirroring before a trial.") }
guard let original = CGDisplayCopyDisplayMode(id) else { fail("Cannot capture original mode") }
let requestedID = args.count >= 3 ? Int32(args[2]) : original.ioDisplayModeID
guard let modeID = requestedID, let target = available.first(where: { $0.ioDisplayModeID == modeID }) else {
    fail("Use a mode ID from the current 'modes' listing")
}
if !forcingHDR && original.ioDisplayModeID == target.ioDisplayModeID {
    print("Already using that mode."); exit(0)
}
let control: HDRControl? = forcingHDR ? HDRControl() : nil
let originalOutput = control?.active(id)
var forcedOutput: OutputFormat? = nil
if let control {
    // On this OS the private mode index matches the advertised IODisplayModeID.
    // Prefer a format explicitly offered for the target, then a donor mode.
    let targetFormats = control.formats(id, target.ioDisplayModeID).0
    var candidates = targetFormats.filter { $0.hdr && $0.depth >= 10 }
    if candidates.isEmpty {
        for mode in available where mode.width == target.width && mode.height == target.height {
            candidates += control.formats(id, mode.ioDisplayModeID).0.filter { $0.hdr && $0.depth >= 10 }
        }
    }
    if args.count == 4 {
        guard let depth = UInt32(args[3]), [10, 12].contains(depth) else { fail("HDR depth must be 10 or 12") }
        candidates = candidates.filter { $0.depth == depth }
    }
    guard let chosen = candidates.sorted(by: { $0.depth < $1.depth }).first else {
        fail("No real HDR output format found at this logical size; nothing changed.")
    }
    forcedOutput = chosen
    print("Experimental HDR override: \(chosen.text)")
}
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
signal(SIGHUP, SIG_IGN)
print("Trying: \(describe(target))")
fflush(stdout)
let result = configure(id, target, permanent: false, hdr: control, output: forcedOutput)
guard result == .success else {
    let rollback = configure(id, original, permanent: false, hdr: control, output: originalOutput)
    fail("Mode switch failed: \(result.rawValue); restore result: \(rollback.rawValue)")
}
if let control, let forcedOutput, !control.enabled(id) {
    // A mode transition can normalize its color format. Try the connection format
    // alone after the resolution transition has completed.
    let retry = configure(id, target, permanent: false, hdr: control, output: forcedOutput, outputOnly: true)
    print("Separate output-format override result: \(retry.rawValue)")
}
if let control {
    print("Read-back HDR enabled: \(control.enabled(id))")
    print("Read-back output: \(control.active(id).text)")
    if !control.enabled(id) || !control.active(id).hdr {
        let restored = configure(id, original, permanent: false, hdr: control, output: originalOutput)
        fail("macOS rejected/normalized HDR back to SDR. Original mode restore result: \(restored.rawValue). HDR was NOT forced.")
    }
}
print("Type KEEP and press Return within 15 seconds to save; otherwise reverting.")
fflush(stdout)
// Read byte-by-byte with a monotonic deadline: partial input cannot block rollback.
let deadline = ProcessInfo.processInfo.systemUptime + 15
var input = ""
var keep = false
while ProcessInfo.processInfo.systemUptime < deadline {
    var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    let remaining = max(1, Int32((deadline - ProcessInfo.processInfo.systemUptime) * 1000))
    let ready = poll(&descriptor, 1, remaining)
    if ready < 0 { if errno == EINTR { continue }; break }
    if ready == 0 { break }
    if descriptor.revents & Int16(POLLIN) == 0 { break }
    var byte: UInt8 = 0
    guard read(STDIN_FILENO, &byte, 1) == 1 else { break }
    if byte == 10 { keep = input == "KEEP"; break }
    if input.utf8.count < 100 { input.append(Character(UnicodeScalar(byte))) }
}
if keep, let control {
    let actual = CGDisplayCopyDisplayMode(id)
    if !control.enabled(id) || !control.active(id).hdr || actual?.ioDisplayModeID != target.ioDisplayModeID {
        print("HDR or target mode did not remain active; refusing to save and restoring.")
        keep = false
    }
}
if keep {
    let saved = configure(id, target, permanent: true, hdr: control, output: forcedOutput)
    if saved == .success {
        print("Saved. Check HDR in macOS Displays and the monitor OSD.")
        if let actual = CGDisplayCopyDisplayMode(id) { print("Current: \(describe(actual))") }
        exit(0)
    }
    fputs("Could not save mode (\(saved.rawValue)); restoring original.\n", stderr)
}
let restored = configure(id, original, permanent: false, hdr: control, output: originalOutput)
guard restored == .success else { fail("Rollback failed (\(restored.rawValue)). Restore the mode in macOS Displays.") }
print("Original mode restored.")
