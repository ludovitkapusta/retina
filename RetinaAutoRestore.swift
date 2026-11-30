import Darwin
import Foundation

struct AutoRestoreStatus: Sendable {
    let running: Bool
    let profile: Config?
    let managed: Bool
}

struct AutoRestoreAgent: Sendable {
    private static let currentLabel = "dev.retina.display-profile.restore"
    private static let legacyLabel = "sk.ludovit.retina-refresh"

    let home: URL
    let launchctl: String
    let userID: uid_t

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         launchctl: String = "/bin/launchctl", userID: uid_t = getuid()) {
        self.home = home
        self.launchctl = launchctl
        self.userID = userID
    }

    private var domain: String { "gui/\(userID)" }
    private var launchAgents: URL { home.appendingPathComponent("Library/LaunchAgents", isDirectory: true) }
    private var support: URL { home.appendingPathComponent("Library/Application Support/Retina", isDirectory: true) }
    private var profileURL: URL { support.appendingPathComponent("auto-restore.json") }

    private func plistURL(_ label: String) -> URL {
        launchAgents.appendingPathComponent(label + ".plist")
    }

    private func label() throws -> String {
        let files = FileManager.default
        if files.fileExists(atPath: plistURL(Self.currentLabel).path) { return Self.currentLabel }
        // Keep the label of an existing Retina service so two watchers cannot compete.
        if try files.fileExists(atPath: plistURL(Self.legacyLabel).path) || running(Self.legacyLabel) {
            return Self.legacyLabel
        }
        return Self.currentLabel
    }

    private func running(_ label: String) throws -> Bool {
        let (code, _) = try invoke(launchctl, ["print", "\(domain)/\(label)"])
        return code == 0
    }

    private func run(_ arguments: [String]) throws {
        let (code, data) = try invoke(launchctl, arguments)
        guard code == 0 else {
            let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw SetupError.message(message.isEmpty ? "macOS could not update Auto-Restore." : message)
        }
    }

    func status() throws -> AutoRestoreStatus {
        let label = try label()
        let running = try running(label)
        var profile: Config?
        var managed = false
        if running,
           let data = try? Data(contentsOf: plistURL(label)),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let arguments = plist["ProgramArguments"] as? [String], arguments.count >= 2 {
            managed = arguments[1] == profileURL.path
            if managed, let saved = try? Data(contentsOf: profileURL) {
                profile = try? JSONDecoder().decode(Config.self, from: saved)
            }
        }
        return AutoRestoreStatus(running: running, profile: profile, managed: managed)
    }

    func enable(profile: Config, watcher: String) throws {
        let files = FileManager.default
        guard profile.mode != nil, files.isExecutableFile(atPath: watcher),
              files.isExecutableFile(atPath: profile.helper) else {
            throw SetupError.message("Choose a display profile and open Retina from its app bundle.")
        }
        let label = try label()
        let service = "\(domain)/\(label)"
        let plist = plistURL(label)
        let previousPlist = try contents(of: plist)
        let previousProfile = try contents(of: profileURL)
        let wasRunning = try running(label)
        guard !wasRunning || previousPlist != nil else {
            throw SetupError.message("The existing Retina service has no LaunchAgent file to update safely.")
        }
        let logDirectory = home.appendingPathComponent("Library/Logs", isDirectory: true)
        let log = logDirectory.appendingPathComponent("Retina Auto-Restore.log").path
        let definition: [String: Any] = [
            "Label": label,
            "ProgramArguments": [watcher, profileURL.path],
            "RunAtLoad": true,
            "KeepAlive": true,
            "LimitLoadToSessionType": "Aqua",
            "ThrottleInterval": 15,
            "StandardOutPath": log,
            "StandardErrorPath": log
        ]
        let encoded = try PropertyListSerialization.data(fromPropertyList: definition, format: .xml, options: 0)
        try files.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        try files.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.createDirectory(at: logDirectory, withIntermediateDirectories: true)

        if wasRunning { try run(["bootout", service]) }
        do {
            try profile.save(to: profileURL)
            try encoded.write(to: plist, options: .atomic)
            try run(["enable", service])
            try run(["bootstrap", domain, plist.path])
            guard try running(label) else { throw SetupError.message("Auto-Restore did not start.") }
        } catch {
            let startError = error
            do {
                if try running(label) { try run(["bootout", service]) }
                try restore(previousProfile, at: profileURL)
                try restore(previousPlist, at: plist)
                if wasRunning {
                    try run(["enable", service])
                    try run(["bootstrap", domain, plist.path])
                } else {
                    try run(["disable", service])
                }
            } catch {
                throw SetupError.message("Auto-Restore could not start or recover its previous state. \(error.localizedDescription)")
            }
            throw startError
        }
    }

    func disable() throws {
        let label = try label()
        let service = "\(domain)/\(label)"
        let wasRunning = try running(label)
        try run(["disable", service])
        if wasRunning {
            do { try run(["bootout", service]) }
            catch {
                try? run(["enable", service])
                throw error
            }
        }
    }

    private func contents(of url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    private func restore(_ data: Data?, at url: URL) throws {
        if let data { try data.write(to: url, options: .atomic) }
        else if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}
