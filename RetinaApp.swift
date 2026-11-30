import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct RetinaApp: App {
    @StateObject private var model = RetinaModel()

    var body: some Scene {
        Window("Retina", id: "retina") {
            RetinaWindow(model: model)
                .frame(minWidth: 760, minHeight: 520)
        }
        .defaultSize(width: 840, height: 565)
        .windowResizability(.contentMinSize)
    }
}

@MainActor
final class RetinaModel: ObservableObject {
    @Published private(set) var displays: [SetupDisplay] = []
    @Published private(set) var displayID: UInt32?
    @Published private(set) var catalog: ModeCatalog?
    @Published private(set) var draft: ProfileMode?
    @Published private(set) var profileName: String?
    @Published private(set) var loading = false
    @Published private(set) var previewing = false
    @Published private(set) var remaining: Int?
    @Published private(set) var decisionPending = false
    @Published private(set) var notice: String?
    @Published private(set) var failed = false
    @Published private(set) var autoRestore: AutoRestoreStatus?
    @Published private(set) var changingAutoRestore = false

    private let helper = Bundle.main.url(forAuxiliaryExecutable: "retina-ca-refresh")?.path
    private let watcher = Bundle.main.url(forAuxiliaryExecutable: "retina-watch")?.path
    private let restoreAgent = AutoRestoreAgent()
    private var loadID = UUID()
    private var previewDirectory: URL?
    private var previewTimer: Timer?
    private var profileURL: URL?

    private var display: SetupDisplay? { displays.first { $0.id == displayID } }

    func refreshDisplays() {
        refresh(detectCurrent: true)
        Task { await readAutoRestoreStatus() }
    }

    func refresh(detectCurrent: Bool = false) {
        guard !previewing else { return }
        guard ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 else {
            show("Retina's display helper requires macOS 27.", failed: true)
            return
        }
        do {
            displays = try availableDisplays()
            if let selection = display ?? displays.first {
                let keepDraft = !detectCurrent && selection.id == displayID
                if detectCurrent { show(nil) }
                load(selection, preferred: keepDraft ? draft : nil,
                     savedAt: keepDraft ? profileURL : nil, reportDetection: detectCurrent)
            } else {
                loadID = UUID()
                loading = false
                displayID = nil
                catalog = nil
                draft = nil
                profileURL = nil
                profileName = nil
                show("Connect an active, unmirrored external display.")
            }
        } catch { show(error.localizedDescription, failed: true) }
    }

    func selectDisplay(_ id: UInt32?) {
        guard !previewing, let id, id != displayID,
              let selected = displays.first(where: { $0.id == id }) else { return }
        load(selected)
    }

    private func load(_ display: SetupDisplay, preferred: ProfileMode? = nil, savedAt: URL? = nil,
                      reportDetection: Bool = false) {
        guard let helper else { show("The display helper is missing from Retina.app.", failed: true); return }
        let request = UUID()
        loadID = request
        displayID = display.id
        catalog = nil
        draft = nil
        profileURL = savedAt
        profileName = savedAt?.deletingPathExtension().lastPathComponent
        loading = true
        let id = display.id
        Task {
            defer { if loadID == request { loading = false } }
            do {
                let modes = try await Task.detached(priority: .userInitiated) {
                    try loadModeCatalog(helper: helper, displayID: id)
                }.value
                guard loadID == request else { return }
                catalog = modes
                if let preferred,
                   modes.desktopModes.contains(preferred.desktop),
                   let output = modes.outputs.first(where: { outputMatches($0, preferred.output) }) {
                    draft = ProfileMode(desktop: preferred.desktop, output: output)
                    return
                }
                let current = modes.outputs.first(where: { outputMatches($0, modes.currentOutput) })
                guard let output = current ?? modes.outputs.first else {
                    show("This display has no supported output modes.", failed: true)
                    return
                }
                draft = ProfileMode(desktop: modes.currentDesktop, output: output)
                if preferred != nil {
                    show("Some settings in the profile are no longer advertised. Choose a mode to continue.", failed: true)
                } else if reportDetection {
                    if current != nil {
                        show("Current display settings detected.")
                    } else {
                        show("The active output cannot be saved as a profile. A supported output is selected for editing.",
                             failed: true)
                    }
                }
            } catch {
                if loadID == request { show(error.localizedDescription, failed: true) }
            }
        }
    }

    private func outputMatches(_ lhs: OutputMode, _ rhs: OutputMode) -> Bool {
        lhs.signal == rhs.signal && lhs.adaptive == rhs.adaptive && abs(lhs.refreshRate - rhs.refreshRate) < 0.005
            && lhs.hdrMode == rhs.hdrMode && lhs.colorMode == rhs.colorMode && lhs.bitDepth == rhs.bitDepth
    }

    func openProfile() {
        guard !previewing else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: url))
            displays = try availableDisplays()
            guard let device = displays.first(where: {
                $0.vendor == config.vendor && $0.model == config.model && $0.serial == config.serial
            }) else {
                show("The monitor for this profile isn't connected.", failed: true)
                return
            }
            show(config.mode == nil ? "Legacy profile opened. Choose settings to save a display mode." : "Profile opened.")
            load(device, preferred: config.mode, savedAt: url)
        } catch { show("Could not open the profile. \(error.localizedDescription)", failed: true) }
    }

    func saveProfile() {
        guard !previewing, let config = configForDraft() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = profileURL?.lastPathComponent ?? "Retina Profile.json"
        panel.directoryURL = profileURL?.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try config.save(to: url)
            profileURL = url
            profileName = url.deletingPathExtension().lastPathComponent
            show("Profile saved.")
        } catch { show("Could not save the profile. \(error.localizedDescription)", failed: true) }
    }

    private func configForDraft() -> Config? {
        guard let display, let draft, let helper else { return nil }
        return Config(vendor: display.vendor, model: display.model, serial: display.serial, helper: helper, mode: draft)
    }

    var draftIsRestoreProfile: Bool {
        guard autoRestore?.managed == true, let selected = configForDraft(),
              let saved = autoRestore?.profile else { return false }
        return selected.identity == saved.identity && selected.mode == saved.mode
    }

    func readAutoRestoreStatus() async {
        guard !changingAutoRestore else { return }
        let agent = restoreAgent
        do {
            let status = try await Task.detached { try agent.status() }.value
            if !changingAutoRestore { autoRestore = status }
        } catch { show("Could not read Auto-Restore status. \(error.localizedDescription)", failed: true) }
    }

    func setAutoRestore(enabled: Bool) {
        guard !changingAutoRestore, !previewing else { return }
        let command: @Sendable () throws -> Void
        let agent = restoreAgent
        if enabled {
            guard let config = configForDraft(), let watcher else {
                show("Choose a display mode before enabling Auto-Restore.", failed: true)
                return
            }
            command = { try agent.enable(profile: config, watcher: watcher) }
        } else {
            command = { try agent.disable() }
        }
        changingAutoRestore = true
        Task {
            let failure = await Task.detached { () -> String? in
                do {
                    try command()
                    return nil
                } catch { return error.localizedDescription }
            }.value
            autoRestore = try? await Task.detached { try agent.status() }.value
            changingAutoRestore = false
            if let failure {
                show("Could not update Auto-Restore. \(failure)", failed: true)
            } else {
                show(enabled ? "Auto-Restore enabled for this profile." : "Auto-Restore disabled.")
            }
        }
    }

    func chooseDesktop(_ desktop: DesktopMode) {
        guard let draft else { return }
        self.draft = ProfileMode(desktop: desktop, output: draft.output)
        show(nil)
    }

    func chooseSignal(_ signal: SignalSize) {
        guard let draft else { return }
        let desktop = catalog?.desktopModes.first {
            ($0.width, $0.height, $0.pixelWidth, $0.pixelHeight) ==
                (signal.width, signal.height, signal.width, signal.height)
        } ?? draft.desktop
        choosePreferred(from: outputs(for: signal), desktop: desktop)
    }

    func outputs(for signal: SignalSize) -> [OutputMode] {
        (catalog?.outputs ?? []).filter { $0.signal == signal }
    }

    func choosePreferred(from candidates: [OutputMode], desktop: DesktopMode? = nil) {
        guard let draft else { return }
        let active = draft.output
        func preference(_ mode: OutputMode) -> (Int, Int, Double, Int, Int, String) {
            (mode.adaptive == active.adaptive ? 0 : 1,
             mode.hdr == active.hdr ? 0 : 1,
             abs(mode.refreshRate - active.refreshRate),
             mode.colorMode == active.colorMode ? 0 : 1,
             abs(mode.bitDepth - active.bitDepth), mode.colorMode)
        }
        guard let output = candidates.min(by: { preference($0) < preference($1) }) else { return }
        self.draft = ProfileMode(desktop: desktop ?? draft.desktop, output: output)
        show(nil)
    }

    func preview() {
        guard !previewing, let config = configForDraft(), let mode = config.mode else { return }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetinaPreview-\(UUID().uuidString)", isDirectory: true)
        do {
            let payload = String(decoding: try JSONEncoder().encode(mode), as: UTF8.self)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            previewDirectory = directory
            previewing = true
            show("Preparing the preview…")
            previewTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.updateCountdown() }
            }
            Task {
                do {
                    let helper = config.helper
                    let arguments = ["confirm-profile"] + config.identity + [payload, directory.path]
                    let (code, data) = try await Task.detached(priority: .userInitiated) {
                        try invoke(helper, arguments, timeout: 36)
                    }.value
                    let result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    endPreview(directory)
                    guard code == 0 else {
                        show(result.isEmpty ? "Could not use this display mode." : result, failed: true)
                        return
                    }
                    switch result {
                    case "kept": show("Display mode kept."); refresh()
                    case "restored": show("Previous display mode restored.")
                    default: show("This display mode is already active.")
                    }
                } catch {
                    endPreview(directory)
                    show(error.localizedDescription, failed: true)
                }
            }
        } catch { show("Could not start the preview. \(error.localizedDescription)", failed: true) }
    }

    private func endPreview(_ directory: URL) {
        previewTimer?.invalidate()
        previewTimer = nil
        previewDirectory = nil
        remaining = nil
        decisionPending = false
        previewing = false
        try? FileManager.default.removeItem(at: directory)
    }

    private func updateCountdown() {
        guard let directory = previewDirectory,
              let value = try? String(contentsOf: directory.appendingPathComponent("deadline"), encoding: .utf8),
              let deadline = Double(value), deadline.isFinite else { return }
        remaining = Int(ceil(min(15, max(0, deadline - ProcessInfo.processInfo.systemUptime))))
    }

    func finishPreview(keep: Bool) {
        guard let directory = previewDirectory, !decisionPending else { return }
        if keep { guard let remaining, remaining > 0 else { return } }
        do {
            try (keep ? "keep" : "revert").write(to: directory.appendingPathComponent("decision"),
                                                 atomically: true, encoding: .utf8)
            decisionPending = true
            show(keep ? "Confirming the display mode…" : "Restoring the previous mode…")
        } catch { show("Retina will restore the previous mode when the preview ends.", failed: true) }
    }

    private func show(_ text: String?, failed: Bool = false) {
        notice = text
        self.failed = failed
    }
}

struct RetinaWindow: View {
    @ObservedObject var model: RetinaModel

    var body: some View {
        VStack(spacing: 0) {
            header.padding(20)
            Divider()
            if let catalog = model.catalog, let mode = model.draft {
                ScrollView {
                    HStack(alignment: .top, spacing: 16) {
                        signalPanel(catalog: catalog, output: mode.output)
                        desktopPanel(catalog: catalog, mode: mode)
                    }
                    .padding(20)
                }
                .disabled(model.previewing)
            } else {
                Spacer()
                if model.loading { ProgressView("Reading display modes…") }
                else {
                    ContentUnavailableView("No display mode selected", systemImage: "display",
                                           description: Text("Connect an external monitor and select Refresh Displays."))
                }
                Spacer()
            }
            Divider()
            autoRestoreControls.padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            footer.padding(20)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Open Profile", systemImage: "folder", action: model.openProfile)
                    .keyboardShortcut("o")
                    .disabled(model.previewing)
                Button("Save Profile", systemImage: "square.and.arrow.down", action: model.saveProfile)
                    .keyboardShortcut("s")
                    .disabled(model.draft == nil || model.previewing)
            }
        }
        .task {
            model.refresh()
            await model.readAutoRestoreStatus()
        }
        .onDisappear { model.finishPreview(keep: false) }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "display").font(.system(size: 25, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 46, height: 46)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                if !model.displays.isEmpty {
                    Picker("Display", selection: Binding(get: { model.displayID }, set: model.selectDisplay)) {
                        ForEach(model.displays, id: \.id) { display in
                            Text(display.name).tag(Optional(display.id))
                        }
                    }
                    .frame(maxWidth: 310, alignment: .leading)
                    .disabled(model.previewing)
                }
                if let active = model.catalog?.currentOutput {
                    Text("Active · \(active.description)")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let name = model.profileName {
                Label(name, systemImage: "doc").font(.callout).foregroundStyle(.secondary)
            }
            Button("Refresh Displays", systemImage: "arrow.clockwise", action: model.refreshDisplays)
                .buttonStyle(.bordered)
                .disabled(model.loading || model.previewing)
                .help("Find connected displays and load the selected display’s active settings")
        }
    }

    private var autoRestoreControls: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label("Restore on reconnect", systemImage: "arrow.trianglehead.clockwise")
                    .font(.callout.weight(.semibold))
                if let mode = model.autoRestore?.profile?.mode, model.autoRestore?.running == true {
                    Text("Restoring \(mode.output.description)")
                        .font(.caption).foregroundStyle(.secondary)
                } else if model.autoRestore?.running == true {
                    Text("Using the existing Retina watcher.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Reapply this profile when the display reconnects or wakes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.changingAutoRestore {
                ProgressView().controlSize(.small)
            }
            if model.autoRestore?.running == true && !model.draftIsRestoreProfile && model.draft != nil {
                Button("Use This Profile") { model.setAutoRestore(enabled: true) }
                    .help("Replace the settings the watcher reapplies")
            }
            Toggle("Restore on reconnect", isOn: Binding(
                get: { model.autoRestore?.running == true },
                set: { model.setAutoRestore(enabled: $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(model.autoRestore?.running != true && model.draft == nil)
        }
        .disabled(model.changingAutoRestore || model.previewing || model.autoRestore == nil)
    }

    private func signalPanel(catalog: ModeCatalog, output: OutputMode) -> some View {
        let signals = model.outputs(for: output.signal)
        let fixedOrAdaptive = signals.filter { $0.adaptive == output.adaptive }
        let rates = Set(fixedOrAdaptive.map(\.refreshRate)).sorted(by: >)
        let atRate = fixedOrAdaptive.filter { $0.refreshRate == output.refreshRate }
        let ranges = Set(atRate.map(\.hdrMode)).sorted()
        let formats = Set(atRate.filter { $0.hdrMode == output.hdrMode }).sorted {
            if $0.bitDepth != $1.bitDepth { return $0.bitDepth > $1.bitDepth }
            return $0.colorMode < $1.colorMode
        }
        return panel("Physical signal", icon: "cable.connector") {
            VStack(alignment: .leading, spacing: 16) {
                menu("Signal resolution", values: catalog.signals, selected: output.signal,
                     label: \.description, select: model.chooseSignal)
                menu("Refresh behavior", values: Set(signals.map(\.adaptive)).sorted { !$0 && $1 },
                     selected: output.adaptive, label: { $0 ? "Adaptive (VRR)" : "Fixed" }) { value in
                    model.choosePreferred(from: signals.filter { $0.adaptive == value })
                }
                menu(output.adaptive ? "Nominal refresh rate" : "Refresh rate", values: rates,
                     selected: output.refreshRate, label: OutputMode.rateLabel) { rate in
                    model.choosePreferred(from: fixedOrAdaptive.filter { $0.refreshRate == rate })
                }
                menu("Dynamic range", values: ranges, selected: output.hdrMode, label: { $0 }) { range in
                    model.choosePreferred(from: atRate.filter { $0.hdrMode == range })
                }
                menu("Color format", values: formats, selected: output, label: \.format) { format in
                    model.choosePreferred(from: [format])
                }
            }
        }
    }

    private func desktopPanel(catalog: ModeCatalog, mode: ProfileMode) -> some View {
        panel("Desktop", icon: "macwindow") {
            VStack(alignment: .leading, spacing: 16) {
                menu("Resolution and scaling", values: catalog.desktopModes, selected: mode.desktop,
                     label: \.description, select: model.chooseDesktop)
                VStack(alignment: .leading, spacing: 10) {
                    measurement("Interface", width: mode.desktop.width, height: mode.desktop.height)
                    measurement("Rendered pixels", width: mode.desktop.pixelWidth, height: mode.desktop.pixelHeight)
                    measurement("Cable signal", width: mode.output.physicalWidth, height: mode.output.physicalHeight)
                }
                .padding(12)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                if mode.desktop.width * mode.output.physicalHeight != mode.desktop.height * mode.output.physicalWidth {
                    Label("Different aspect ratios. Preview to check how the image fits.",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                }
            }
        }
    }

    private func measurement(_ title: String, width: Int, height: Int) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text("\(width) × \(height)").monospacedDigit()
        }
        .font(.callout)
    }

    private func panel<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        GroupBox {
            content().padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        } label: {
            Label(title, systemImage: icon).font(.headline).foregroundStyle(.primary)
        }
    }

    private func menu<Value: Hashable>(_ title: String, values: [Value], selected: Value,
                                       label: @escaping (Value) -> String, select: @escaping (Value) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.medium))
            Picker(title, selection: Binding(get: { selected }, set: select)) {
                ForEach(values, id: \.self) { value in Text(label(value)).tag(value) }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(title)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let seconds = model.remaining, !model.decisionPending {
                Label(seconds > 0 ? "Restoring in \(seconds)s" : "Restoring…", systemImage: "timer")
                    .monospacedDigit()
            } else if let notice = model.notice {
                if model.failed {
                    Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else { Text(notice).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 12)
            if model.previewing {
                Button("Restore") { model.finishPreview(keep: false) }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.decisionPending)
                Button("Keep") { model.finishPreview(keep: true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.decisionPending || (model.remaining ?? 0) == 0)
            } else {
                Button("Preview", action: model.preview)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.draft == nil || model.loading)
            }
        }
        .font(.callout)
    }
}
