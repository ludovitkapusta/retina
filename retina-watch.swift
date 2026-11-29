// Event-driven user-session agent for one explicitly identified external display.
// Build: xcrun swiftc ~/dev/retina/retina-watch.swift -o ~/dev/retina/retina-watch
import AppKit
import CoreGraphics
import Foundation
import Darwin

struct Config: Codable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    let helper: String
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
    var desired: Bool {
        abs(refreshRate - 144) < 0.2 && bitDepth == 12 && hdrMode == "HDR10"
            && colorMode == "HDR10_RGBFullRange" && framebufferHDR
    }
}
func log(_ text: String) {
    print("\(ISO8601DateFormatter().string(from: Date())) \(text)")
    fflush(stdout)
}
func invoke(_ helper: String, _ args: [String]) throws -> (Int32, Data) {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: helper)
    process.arguments = args
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let end = ProcessInfo.processInfo.systemUptime + 10
    while process.isRunning && ProcessInfo.processInfo.systemUptime < end {
        Thread.sleep(forTimeInterval: 0.05)
    }
    if process.isRunning {
        process.terminate()
        throw NSError(domain: "RetinaWatch", code: 1, userInfo: [NSLocalizedDescriptionKey: "helper timed out; its rollback remains armed"])
    }
    process.waitUntilExit()
    return (process.terminationStatus, output.fileHandleForReading.readDataToEndOfFile())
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
        let (code, data) = try invoke(config.helper, ["status-target", String(config.vendor), String(config.model), String(config.serial)])
        guard code == 0 else { throw NSError(domain: "RetinaWatch", code: Int(code), userInfo: [NSLocalizedDescriptionKey: "display not ready for status"]) }
        return try JSONDecoder().decode(Status.self, from: data)
    }
    @discardableResult func reconcile(_ reason: String) -> Bool {
        do {
            let before = try status()
            guard before.active && !before.mirrored else {
                log("\(reason): inactive or mirrored display; no changes")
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
        log("Watching configured LG: events plus 3-second connection-seed fallback; no periodic forcing")
    }
}
let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 1 || (args.count == 2 && args[1] == "--once") else {
    fputs("Usage: retina-watch CONFIG.json [--once]\n", stderr); exit(1)
}
do {
    guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 else {
        log("Private display API restricted to macOS 27"); exit(1)
    }
    let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: args[0])))
    guard config.serial != 0, FileManager.default.isExecutableFile(atPath: config.helper) else {
        log("Require a stable monitor serial and executable helper"); exit(1)
    }
    let watcher = Watcher(config)
    if args.count == 2 { exit(watcher.reconcile("manual check") ? 0 : 1) }
    watcher.start()
    withExtendedLifetime(watcher) { RunLoop.main.run() }
} catch { log("Configuration error: \(error.localizedDescription)"); exit(1) }
