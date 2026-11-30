// Event-driven user-session agent for one explicitly identified external display.
// Build: xcrun swiftc ~/dev/retina/retina-watch.swift -o ~/dev/retina/retina-watch
import AppKit
import CoreGraphics
import Foundation
import Darwin

struct Config: Codable, Sendable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    let helper: String
    // Configs created before the wizard keep the original HDR restoration behavior.
    let mode: ProfileMode?

    var identity: [String] { [vendor, model, serial].map(String.init) }

    func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var encoded = try encoder.encode(self)
        encoded.append(0x0a)
        try encoded.write(to: url, options: .atomic)
    }
}

struct DesktopMode: Codable, Hashable {
    let width, height, pixelWidth, pixelHeight: Int

    var description: String {
        let scale = pixelWidth > width || pixelHeight > height ? "HiDPI" : "standard"
        return "\(width) × \(height) \(scale) (backing \(pixelWidth) × \(pixelHeight))"
    }
}

struct SignalSize: Hashable {
    let width, height: Int
    var description: String { "\(width) × \(height)" }
}

struct OutputMode: Codable, Hashable {
    let physicalWidth, physicalHeight: Int
    let refreshRate: Double
    let bitDepth: Int
    let hdrMode, colorMode: String
    let variableRefresh: Bool?

    var hdr: Bool { hdrMode == "HDR10" }
    var adaptive: Bool { variableRefresh ?? false }
    var signal: SignalSize { SignalSize(width: physicalWidth, height: physicalHeight) }
    var format: String {
        let color: String
        switch colorMode {
        case "HDR10_RGBFullRange", "RGBFullRange": color = "RGB full range"
        default: color = colorMode
        }
        return "\(bitDepth)-bit \(color)"
    }
    var description: String {
        let rate = adaptive ? "VRR (\(Self.rateLabel(refreshRate)) nominal)" : Self.rateLabel(refreshRate)
        return "\(signal.description) signal, \(rate), \(hdrMode), \(format)"
    }

    static func rateLabel(_ rate: Double) -> String {
        String(format: "%.3f Hz", rate)
    }
}

struct ProfileMode: Codable, Equatable, Sendable {
    let desktop: DesktopMode
    let output: OutputMode

    func matches(_ status: Status) -> Bool {
        desktop == DesktopMode(width: status.width, height: status.height,
                               pixelWidth: status.pixelWidth, pixelHeight: status.pixelHeight)
            && output.physicalWidth == status.physicalWidth && output.physicalHeight == status.physicalHeight
            && abs(output.refreshRate - status.refreshRate) < 0.005
            && output.hdr == status.framebufferHDR && output.bitDepth == status.bitDepth
            && output.hdrMode == status.hdrMode && output.colorMode == status.colorMode
            && status.variableRefresh == output.adaptive
    }
}

struct ModeCatalog: Decodable, Sendable {
    let currentDesktop: DesktopMode
    let currentOutput: OutputMode
    let desktops: [DesktopMode]
    let outputs: [OutputMode]

    var signals: [SignalSize] {
        Set(outputs.map(\.signal)).sorted { ($0.width, $0.height) > ($1.width, $1.height) }
    }

    var desktopModes: [DesktopMode] {
        [currentDesktop] + Set(desktops.filter { $0 != currentDesktop }).sorted {
            ($0.width, $0.height, $0.pixelWidth, $0.pixelHeight) >
            ($1.width, $1.height, $1.pixelWidth, $1.pixelHeight)
        }
    }
}

func loadModeCatalog(helper: String, displayID: CGDirectDisplayID) throws -> ModeCatalog {
    let (code, data) = try invoke(helper, ["profile-modes", String(displayID)])
    guard code == 0 else {
        throw SetupError.message("Could not read the display modes. Check that the monitor is still connected.")
    }
    return try JSONDecoder().decode(ModeCatalog.self, from: data)
}

enum SetupError: LocalizedError {
    case message(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .message(let text): text
        case .cancelled: "Setup cancelled. The configuration was left as it was."
        }
    }
}
struct Status: Codable {
    let displayID: UInt32
    let active, mirrored: Bool
    let connectionSeed: UInt64
    let width, height, pixelWidth, pixelHeight: Int
    let physicalWidth, physicalHeight, bitDepth: Int
    let refreshRate: Double
    let hdrMode, colorMode: String
    let framebufferHDR: Bool
    let variableRefresh: Bool?
    var desired: Bool {
        abs(refreshRate - 144) < 0.2 && bitDepth == 12 && hdrMode == "HDR10"
            && colorMode == "HDR10_RGBFullRange" && framebufferHDR
    }
}
func log(_ text: String) {
    print("\(ISO8601DateFormatter().string(from: Date())) \(text)")
    fflush(stdout)
}
func invoke(_ helper: String, _ args: [String], timeout: Double = 10) throws -> (Int32, Data) {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: helper)
    process.arguments = args
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let stop = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
    defer { stop.cancel() }
    // Read while the helper is running so a large mode catalog cannot fill the pipe.
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationReason == .exit else {
        throw SetupError.message("The display helper stopped before completing. Check the display status.")
    }
    return (process.terminationStatus, data)
}

struct SetupDisplay {
    let id: CGDirectDisplayID
    let vendor, model, serial: UInt32

    init(_ id: CGDirectDisplayID) {
        self.id = id
        vendor = CGDisplayVendorNumber(id)
        model = CGDisplayModelNumber(id)
        serial = CGDisplaySerialNumber(id)
    }

    var name: String {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }?.localizedName ?? "External display"
    }
}

func availableDisplays() throws -> [SetupDisplay] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success else {
        throw SetupError.message("Could not enumerate displays.")
    }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    let result = ids.withUnsafeMutableBufferPointer {
        CGGetOnlineDisplayList(UInt32($0.count), $0.baseAddress, &count)
    }
    guard result == .success else { throw SetupError.message("Could not enumerate displays.") }
    let external = ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }.map(SetupDisplay.init)
    return external.filter { candidate in
        candidate.vendor != 0 && candidate.serial != 0 && CGDisplayIsActive(candidate.id) != 0
            && CGDisplayIsInMirrorSet(candidate.id) == 0
            && external.filter {
                $0.vendor == candidate.vendor && $0.model == candidate.model && $0.serial == candidate.serial
            }.count == 1
    }
}

func answer(_ prompt: String) throws -> String {
    print(prompt, terminator: " ")
    fflush(stdout)
    guard let line = readLine() else { throw SetupError.cancelled }
    let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.lowercased() == "q" { throw SetupError.cancelled }
    return value
}

func choose(_ title: String, labels: [String], defaultIndex: Int = 0) throws -> Int {
    print("\n\(title)")
    for (index, label) in labels.enumerated() { print("  \(index + 1). \(label)") }
    while true {
        let value = try answer("Choose a number [\(defaultIndex + 1)] or q to cancel:")
        if value.isEmpty { return defaultIndex }
        if let index = Int(value), (1...labels.count).contains(index) { return index - 1 }
        print("Enter a number from 1 to \(labels.count).")
    }
}

func chooseDesktop(_ catalog: ModeCatalog, signal: SignalSize) throws -> DesktopMode {
    let modes = catalog.desktopModes
    let native = modes.firstIndex {
        $0.width == signal.width && $0.height == signal.height
            && $0.pixelWidth == signal.width && $0.pixelHeight == signal.height
    }
    let defaultIndex = signal == catalog.currentOutput.signal ? 0 : native ?? 0
    print("\nDesktop resolution")
    for (index, mode) in modes.enumerated() {
        let note = index == 0 ? " (current)" : index == native ? " (matches signal)" : ""
        print("  \(index + 1). \(mode.description)\(note)")
    }
    while true {
        let value = try answer("Choose a number [\(defaultIndex + 1)], enter WIDTHxHEIGHT, or q to cancel:")
        if value.isEmpty { return modes[defaultIndex] }
        if let index = Int(value), (1...modes.count).contains(index) { return modes[index - 1] }
        let dimensions = value.lowercased().replacingOccurrences(of: "×", with: "x")
            .split(separator: "x", omittingEmptySubsequences: false)
        if dimensions.count == 2, let width = Int(dimensions[0].trimmingCharacters(in: .whitespaces)),
           let height = Int(dimensions[1].trimmingCharacters(in: .whitespaces)) {
            let matches = modes.filter { $0.width == width && $0.height == height }
            if matches.count == 1 { return matches[0] }
            if !matches.isEmpty {
                return matches[try choose("Scaling", labels: matches.map(\.description))]
            }
        }
        print("macOS does not advertise that desktop size. Choose a listed mode.")
    }
}

func chooseOutput(_ catalog: ModeCatalog, signal: SignalSize) throws -> OutputMode {
    let active = catalog.currentOutput
    let signalOutputs = catalog.outputs.filter { $0.signal == signal }
    let styles = Set(signalOutputs.map(\.adaptive)).sorted { !$0 && $1 }
    let adaptive = styles[try choose("Refresh behavior", labels: styles.map { $0 ? "Adaptive (VRR)" : "Fixed" },
                                     defaultIndex: styles.firstIndex(of: active.adaptive) ?? 0)]
    let rateOutputs = signalOutputs.filter { $0.adaptive == adaptive }
    let rates = Set(rateOutputs.map(\.refreshRate)).sorted(by: >)
    let rate = rates[try choose(adaptive ? "Nominal refresh rate" : "Physical refresh rate",
                                labels: rates.map(OutputMode.rateLabel),
                                defaultIndex: rates.firstIndex(of: active.refreshRate) ?? 0)]
    let outputsAtRate = Set(rateOutputs.filter { $0.refreshRate == rate })
    let availableHDR = Set(outputsAtRate.map(\.hdr)).sorted { !$0 && $1 }
    let hdr = availableHDR[try choose("Dynamic range", labels: availableHDR.map { $0 ? "HDR10" : "SDR" },
                                     defaultIndex: availableHDR.firstIndex(of: active.hdr) ?? 0)]
    let outputs = outputsAtRate.filter { $0.hdr == hdr }.sorted {
        if $0.bitDepth != $1.bitDepth { return $0.bitDepth > $1.bitDepth }
        return $0.colorMode < $1.colorMode
    }
    let preferred = outputs.firstIndex {
        $0.bitDepth == active.bitDepth && $0.colorMode == active.colorMode
    } ?? 0
    return outputs[try choose("Output format", labels: outputs.map(\.format), defaultIndex: preferred)]
}

func configureProfile(at path: String, helper: String) throws {
    let displays = try availableDisplays()
    guard !displays.isEmpty else {
        throw SetupError.message("Connect an active, unmirrored external monitor with a unique serial number.")
    }
    let display = displays[try choose("External monitor", labels: displays.map { "\($0.name) (display \($0.id))" })]
    let catalog = try loadModeCatalog(helper: helper, displayID: display.id)
    guard !catalog.outputs.isEmpty else {
        throw SetupError.message("The monitor did not advertise any supported SDR or HDR10 output modes.")
    }
    let signals = catalog.signals
    let signal = signals[try choose("Physical signal resolution", labels: signals.map(\.description),
                                     defaultIndex: signals.firstIndex(of: catalog.currentOutput.signal) ?? 0)]
    let desktop = try chooseDesktop(catalog, signal: signal)
    let output = try chooseOutput(catalog, signal: signal)
    let profile = ProfileMode(desktop: desktop, output: output)
    let config = Config(vendor: display.vendor, model: display.model, serial: display.serial, helper: helper, mode: profile)
    print("\nSelected \(display.name) · \(desktop.description) · \(output.description)")
    if desktop.width * signal.height != desktop.height * signal.width {
        print("The desktop and signal have different aspect ratios. Preview the profile to check how it fits.")
    }
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let exists = FileManager.default.fileExists(atPath: url.path)
    let prompt = exists ? "Replace \(url.path)? [y/N]" : "Save to \(url.path)? [y/N]"
    guard ["y", "yes"].contains(try answer(prompt).lowercased()) else { throw SetupError.cancelled }
    try config.save(to: url)
    print("Configuration saved. Run retina-auto try to preview it or retina-auto apply to use it.")
}
final class Watcher {
    let config: Config
    var generation = 0
    var observers: [NSObjectProtocol] = []
    var timer: Timer?
    var lastConnection: String?
    var lastMissing = false
    func inspectConnection() {
        do {
            let current = try status()
            // Activation can finish long after the bounded retries, without a new seed.
            let signature = "\(current.displayID):\(current.connectionSeed):active=\(current.active):mirrored=\(current.mirrored)"
            if signature != lastConnection || lastMissing {
                log("connection poll: detected new connection \(signature)")
                lastConnection = signature
                lastMissing = false
                schedule("connection or readiness changed")
            }
        } catch {
            if !lastMissing { log("connection poll: link temporarily unavailable"); lastMissing = true; lastConnection = nil }
        }
    }
    init(_ config: Config) { self.config = config }
    func status() throws -> Status {
        // A fresh process avoids stale CoreGraphics discovery/activation state after sleep.
        let (code, data) = try invoke(config.helper, ["status-target"] + config.identity)
        guard code == 0 else { throw NSError(domain: "RetinaWatch", code: Int(code), userInfo: [NSLocalizedDescriptionKey: "display not ready for status"]) }
        return try JSONDecoder().decode(Status.self, from: data)
    }

    func reconcileProfile(_ mode: ProfileMode, before: Status, reason: String, preview: Bool) throws -> Bool {
        if mode.matches(before) {
            log("\(reason): already \(mode.desktop.description) / \(mode.output.description)")
            return true
        }
        let payload = String(decoding: try JSONEncoder().encode(mode), as: UTF8.self)
        if preview { log("Previewing briefly. The previous mode will return automatically.") }
        let command = preview ? "try-profile" : "set-profile"
        let (code, data) = try invoke(config.helper, [command] + config.identity + [payload], timeout: 25)
        guard code == 0 else {
            log("\(reason): could not apply the saved mode: \(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))")
            return false
        }
        if preview {
            log(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            return true
        }
        let after = try status()
        guard after.active, !after.mirrored, mode.matches(after) else {
            log("\(reason): the saved mode did not remain active")
            return false
        }
        log("\(reason): verified \(mode.desktop.description) / \(mode.output.description)")
        return true
    }

    @discardableResult func reconcile(_ reason: String, preview: Bool = false) -> Bool {
        do {
            let before = try status()
            guard before.active && !before.mirrored else {
                log("\(reason): inactive or mirrored display; no changes")
                return false
            }
            if let mode = config.mode { return try reconcileProfile(mode, before: before, reason: reason, preview: preview) }
            if preview {
                log("Create a profile with retina-auto configure before previewing.")
                return false
            }
            let id = before.displayID
            guard before.pixelWidth > before.width,
                  before.physicalWidth == 3840, before.physicalHeight == 2160 else {
                log("\(reason): outside configured 4K HiDPI use; no changes")
                return true
            }
            guard before.framebufferHDR else {
                log("\(reason): HDR disabled; respecting current choice")
                return false
            }
            if before.desired {
                log("\(reason): already \(before.width)x\(before.height) HiDPI / 144Hz / 12-bit HDR")
                return true
            }
            log("\(reason): restoring 144Hz / 12-bit HDR; preserving \(before.width)x\(before.height) HiDPI")
            let (code, data) = try invoke(config.helper, ["set-hdr144", String(id)])
            guard code == 0 else {
                log("helper failed (\(code)): \(String(data: data, encoding: .utf8) ?? "no output")")
                return false
            }
            let after = try status()
            guard after.displayID == id, after.active, !after.mirrored,
                  after.desired, after.width == before.width, after.height == before.height,
                  after.pixelWidth == before.pixelWidth, after.pixelHeight == before.pixelHeight else {
                log("verification failed; no repeated forcing")
                return true
            }
            log("\(reason): verified \(after.width)x\(after.height) HiDPI / \(String(format: "%.3f", after.refreshRate))Hz / 12-bit HDR")
            return true
        } catch {
            log("\(reason): \(error.localizedDescription)")
            return false
        }
    }
    func schedule(_ reason: String, delay: Double = 3) {
        generation += 1
        let ticket = generation
        attempt(reason, ticket: ticket, remaining: 3, delay: delay)
    }
    func attempt(_ reason: String, ticket: Int, remaining: Int, delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == ticket else { return }
            if !self.reconcile(reason), remaining > 0 {
                self.attempt(reason, ticket: ticket, remaining: remaining - 1, delay: 5)
            }
        }
    }
    func start() {
        let error = CGDisplayRegisterReconfigurationCallback({ _, flags, context in
            // Ignore ordinary mode changes, including our own and the user's manual choices.
            guard flags.contains(.addFlag) || flags.contains(.removeFlag), let context else { return }
            let watcher = Unmanaged<Watcher>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { watcher.schedule("display reconnect") }
        }, Unmanaged.passUnretained(self).toOpaque())
        guard error == .success else { log("Cannot register display callback: \(error.rawValue)"); exit(1) }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.schedule("wake or session activation")
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.inspectConnection()
        }
        inspectConnection()
        schedule("startup")
        log("Watching configured display: events plus 3-second connection-seed fallback; no periodic forcing")
    }
}
#if RETINA_GUI
RetinaApp.main()
#else
let args = Array(CommandLine.arguments.dropFirst())
let setup = args.count == 3 && args[1] == "--configure"
guard setup || args.count == 1 || (args.count == 2 && ["--once", "--try"].contains(args[1])) else {
    fputs("Usage: retina-watch CONFIG.json [--once|--try] | retina-watch CONFIG.json --configure HELPER\n", stderr)
    exit(1)
}
do {
    guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 else {
        log("Private display API restricted to macOS 27"); exit(1)
    }
    if setup {
        let helper = URL(fileURLWithPath: args[2]).standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: helper) else {
            throw SetupError.message("Build retina-ca-refresh before running setup.")
        }
        try configureProfile(at: args[0], helper: helper)
        exit(0)
    }
    let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: args[0])))
    guard config.serial != 0, FileManager.default.isExecutableFile(atPath: config.helper) else {
        log("Require a stable monitor serial and executable helper"); exit(1)
    }
    let watcher = Watcher(config)
    if args.count == 2 {
        let preview = args[1] == "--try"
        exit(watcher.reconcile(preview ? "preview" : "manual check", preview: preview) ? 0 : 1)
    }
    watcher.start()
    withExtendedLifetime(watcher) { RunLoop.main.run() }
} catch SetupError.cancelled {
    fputs("Setup cancelled. The configuration was left as it was.\n", stderr)
    exit(1)
} catch { log("Configuration error: \(error.localizedDescription)"); exit(1) }
#endif
