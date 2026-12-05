import AppKit
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import AkronCore

enum SidebarSection: Hashable {
    case allVMs
    case runningVMs
    case coherenceVMs
    case pinnedVMs
    case pinnedProject(UUID)
    case project(UUID)
    case imageLibrary
}

enum VMSettingsTab: String, Hashable {
    case general
    case cpuMemory
    case displayIO
    case storage
    case networkSharing
    case snapshots
}

enum AppSettingsTab: String, CaseIterable, Identifiable, Hashable {
    case general
    case application
    case appearance
    case shortcuts
    case permissionsResources
    case browserDownloads
    case projects
    case feedback

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .application: return "Application"
        case .appearance: return "Appearance"
        case .shortcuts: return "Shortcuts"
        case .permissionsResources: return "Permissions & Limits"
        case .browserDownloads: return "Browser & Downloads"
        case .projects: return "Projects"
        case .feedback: return "Give Feedback"
        }
    }

    var icon: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .application: return "app.badge.checkmark"
        case .appearance: return "sparkles"
        case .shortcuts: return "command"
        case .permissionsResources: return "shield.lefthalf.filled"
        case .browserDownloads: return "arrow.down.circle"
        case .projects: return "folder.badge.gearshape"
        case .feedback: return "bubble.left.and.exclamationmark.bubble.right"
        }
    }
}

struct ConsoleCommandSignal: Equatable {
    let vmID: UUID
    let action: String
    let nonce: UUID
}

@MainActor
final class AppState: ObservableObject {
    @Published var vms: [VMRecord] = []
    @Published var controllers: [UUID: VMController] = [:]
    @Published var localImages: [LocalImageFile] = []
    @Published var selectedSidebarItem: SidebarSection = .allVMs
    @Published var selectedVMID: UUID?
    @Published var activeConsoleVMID: UUID?
    @Published var showCreateWizard: Bool = false
    @Published var showImportSheet: Bool = false
    @Published var showAboutSheet: Bool = false
    @Published var showAppSettings: Bool = false
    @Published var appSettingsTab: AppSettingsTab = .general
    @Published var preselectedOSForWizard: OSFamily?
    @Published var preselectedISOForWizard: String?
    @Published var settingsVMID: UUID?
    @Published var settingsInitialTab: VMSettingsTab = .general
    @Published var consoleCommandSignal: ConsoleCommandSignal?
    @Published var bannerError: String?
    @Published var oneClickStatus: [String: String] = [:]
    @Published var hostCapabilities: HostCapabilities
    @Published var searchQuery: String = ""
    @Published var builtInBrowserURL: URL?
    @Published var showUpdateSheet: Bool = false
    @Published var guardrailWarningMessage: String?
    @Published var vmPendingStartAfterGuardrail: VMRecord?
    @Published var openConsoleTriggerVMID: UUID?

    @Published var preferences: AppPreferences {
        didSet {
            guard !isBootstrappingPreferences else { return }
            persistPreferences()
            for controller in controllers.values {
                controller.autoUpdateGuestAgent = preferences.autoUpdateGuestTools
            }
        }
    }

    let store: VMBundleStore
    let downloadManager = ImageDownloadManager()
    let coherenceManager = CoherenceManager()
    let autoUpdater = AutoUpdateManager()
    private var isBootstrappingPreferences = true
    private var autoUpdateLoopTask: Task<Void, Never>?
    /// Forwards per-VM runtime state and Coherence session changes so the sidebar counts, the
    /// Running/Coherence filters and the app menus re-render when a VM starts, stops or pauses.
    private var stateForwarders: [UUID: AnyCancellable] = [:]
    private var coherenceForwarder: AnyCancellable?

    init(store: VMBundleStore = VMBundleStore()) {
        self.store = store
        self.hostCapabilities = HostCapabilities.current()
        self.preferences = store.loadPreferences()
        self.isBootstrappingPreferences = false
        try? store.savePreferences(self.preferences)
        self.coherenceManager.bind(appState: self)
        self.coherenceForwarder = self.coherenceManager.$activeSessions
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
        SleepAssertionManager.shared.setPreventSleep(self.preferences.preventMacSleep)
        self.downloadManager.urlMirrorRules = self.preferences.urlMirrorRules
        reloadAll()
        startAutoUpdateLoopIfEnabled()
    }

    private func startAutoUpdateLoopIfEnabled() {
        autoUpdateLoopTask?.cancel()
        // Always clear out stale staged/backup app copies and old archives, even with auto-check off.
        let currentVersion = autoUpdater.currentVersionString
        Task.detached(priority: .utility) {
            AutoUpdateManager.pruneUpdateCache(currentVersion: currentVersion)
        }
        guard preferences.autoCheckForUpdates else { return }
        autoUpdateLoopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            while let self, !Task.isCancelled {
                // An update that is already downloaded and staged is not fetched again every 4 hours.
                if case .readyToInstall = self.autoUpdater.state {
                    try? await Task.sleep(nanoseconds: 4 * 3600 * 1_000_000_000)
                    continue
                }
                if self.preferences.autoCheckForUpdates {
                    await self.autoUpdater.checkForUpdates(repo: self.preferences.githubReleaseRepo)
                    self.preferences.lastUpdateCheckAt = Date()
                    if case .updateAvailable(let info) = self.autoUpdater.state {
                        await self.autoUpdater.downloadAndStageUpdate(info)
                    }
                }
                try? await Task.sleep(nanoseconds: 4 * 3600 * 1_000_000_000)
            }
        }
    }

    /// Atomically replaces the app bundle with a verified update and relaunches with zero downtime for running QEMU VMs.
    func performHotUpdateRelaunch(stagedAppURL: URL) throws {
        try autoUpdater.installAndRelaunch(stagedAppURL: stagedAppURL)
        coherenceManager.exitAllCoherence()
        SleepAssertionManager.shared.setPreventSleep(false)
        Foundation.exit(0)
    }

    private func persistPreferences() {
        try? store.savePreferences(preferences)
        SleepAssertionManager.shared.setPreventSleep(preferences.preventMacSleep)
        downloadManager.urlMirrorRules = preferences.urlMirrorRules
    }

    func reloadAll() {
        do {
            try store.ensureDirectoriesExist()
            let loadedVMs = try store.listVMs()
            self.vms = loadedVMs
            self.localImages = (try? store.listLocalImages()) ?? []

            var updatedControllers: [UUID: VMController] = [:]
            for record in loadedVMs {
                if let existing = controllers[record.id] {
                    existing.refreshRecord(record)
                    updatedControllers[record.id] = existing
                } else {
                    updatedControllers[record.id] = makeController(for: record)
                }
            }
            self.controllers = updatedControllers

            if let sel = selectedVMID, !loadedVMs.contains(where: { $0.id == sel }) {
                selectedVMID = loadedVMs.first?.id
            } else if selectedVMID == nil {
                selectedVMID = loadedVMs.first?.id
            }
        } catch {
            bannerError = error.localizedDescription
        }
    }

    private func makeController(for record: VMRecord) -> VMController {
        let ctrl = VMController(record: record, store: store)
        ctrl.autoUpdateGuestAgent = preferences.autoUpdateGuestTools
        ctrl.onDidBecomeInactive = { [weak self] vmID in
            self?.coherenceManager.exitCoherence(for: vmID)
        }
        // dropFirst: @Published replays its current value on subscribe, and controllers are often
        // created lazily from a view body, where publishing a change is not allowed.
        stateForwarders[record.id] = ctrl.$runtimeState
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
        return ctrl
    }

    func controller(for record: VMRecord) -> VMController {
        if let existing = controllers[record.id] {
            return existing
        }
        let fresh = makeController(for: record)
        controllers[record.id] = fresh
        return fresh
    }

    func controller(for id: UUID) -> VMController? {
        if let existing = controllers[id] {
            return existing
        }
        guard let record = vms.first(where: { $0.id == id }) else { return nil }
        let fresh = makeController(for: record)
        controllers[id] = fresh
        return fresh
    }

    @discardableResult
    func createVM(config: VMConfig, importDiskURL: URL? = nil) throws -> VMRecord {
        let record = try store.createVM(config: config, importDiskURL: importDiskURL)
        reloadAll()
        selectedVMID = record.id
        selectedSidebarItem = .allVMs
        return record
    }

    func updateConfig(_ config: VMConfig, for bundleURL: URL) {
        do {
            if let existing = try? store.reloadRecord(at: bundleURL) {
                if preferences.autoSnapshotBeforeChanges && existing.config.requiresColdBootWhenChanged(from: config) {
                    let df = DateFormatter()
                    df.dateFormat = "yyyy-MM-dd HH:mm"
                    _ = try? store.createSnapshot(
                        bundleURL: bundleURL,
                        name: "Auto-Snapshot \(df.string(from: Date()))",
                        notes: "Created automatically before hardware configuration change"
                    )
                }
                if existing.hasSavedState && config.requiresColdBootWhenChanged(from: existing.config) {
                    store.clearSavedState(in: bundleURL)
                }
            }
            // The snapshot list is owned by the store (create/delete/auto-snapshot write it directly).
            // Callers hold a config copy that may predate those writes; saving it as-is used to
            // wipe new snapshots (leaving orphaned disk images) or resurrect deleted ones.
            var toSave = config
            if let latest = try? store.reloadRecord(at: bundleURL) {
                toSave.snapshots = latest.config.snapshots
            }
            try store.saveConfig(toSave, in: bundleURL)
            reloadAll()
        } catch {
            bannerError = error.localizedDescription
        }
    }

    func checkGuardrailsAndStart(_ record: VMRecord, openConsole: (UUID) -> Void) {
        let ctrl = controller(for: record)
        if ctrl.runtimeState.isActive {
            openConsole(record.id)
            return
        }
        let activeVMs = vms.filter { controllers[$0.id]?.runtimeState.isActive == true }
        let nextCores = activeVMs.reduce(0) { $0 + $1.config.cpuCount } + record.config.cpuCount
        let nextRAM = activeVMs.reduce(0) { $0 + $1.config.memoryMB } + record.config.memoryMB
        var warnings: [String] = []
        if nextCores > preferences.cpuGuardrailCores {
            warnings.append("CPU allocation would reach \(nextCores) cores (guardrail ceiling: \(preferences.cpuGuardrailCores) cores)")
        }
        if nextRAM > preferences.ramGuardrailMB {
            warnings.append("RAM allocation would reach \(nextRAM) MB (guardrail ceiling: \(preferences.ramGuardrailMB) MB)")
        }
        if !warnings.isEmpty {
            vmPendingStartAfterGuardrail = record
            guardrailWarningMessage = warnings.joined(separator: " and ") + ". Start '\(record.config.name)' anyway?"
            return
        }
        startControllerWithCoherenceCheck(ctrl)
        openConsole(record.id)
    }

    func startControllerWithCoherenceCheck(_ ctrl: VMController) {
        ctrl.start()
        if preferences.coherenceAutoEnterOnBoot && ctrl.record.config.osFamily.isWindows {
            let id = ctrl.record.id
            Task { @MainActor [weak self] in
                for _ in 0..<25 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    guard let self, let liveCtrl = self.controller(for: id) else { return }
                    if liveCtrl.runtimeState == .running {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        if !self.coherenceManager.isCoherenceActive(for: id) {
                            self.coherenceManager.enterCoherence(for: liveCtrl, appState: self)
                        }
                        return
                    }
                }
            }
        }
    }

    func handleOpenedURLs(_ urls: [URL]) {
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ext == "akronvm" {
                do {
                    let record = try store.registerBundleIfExternal(url)
                    reloadAll()
                    selectedVMID = record.id
                    openConsoleTriggerVMID = record.id
                } catch {
                    bannerError = "Failed opening bundle \(url.lastPathComponent): \(error.localizedDescription)"
                }
            } else if ext == "iso" {
                preselectedOSForWizard = url.lastPathComponent.localizedCaseInsensitiveContains("win") ? .windows11 : .customLinux
                preselectedISOForWizard = url.path
                showCreateWizard = true
            } else if VMImportEngine.supportedExtensions.contains(ext) {
                NotificationCenter.default.post(name: .akronImportExternalURL, object: url)
                showImportSheet = true
            }
        }
    }

    @discardableResult
    func generateMCPClientConfigJSON() -> String {
        let cliURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/akronctl")
        let fallbackCLI = URL(fileURLWithPath: "/Applications/Akron Desktop.app/Contents/MacOS/akronctl")
        let resolvedPath = FileManager.default.isExecutableFile(atPath: cliURL.path) ? cliURL.path : fallbackCLI.path
        let payload: [String: Any] = [
            "mcpServers": [
                "akron-desktop": [
                    "command": resolvedPath,
                    "args": ["mcp-serve"]
                ]
            ]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }

    @discardableResult
    func registerMCPForClients() -> String {
        let cliURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/akronctl")
        let fallbackCLI = URL(fileURLWithPath: "/Applications/Akron Desktop.app/Contents/MacOS/akronctl")
        let resolvedPath = FileManager.default.isExecutableFile(atPath: cliURL.path) ? cliURL.path : fallbackCLI.path

        let exportedConfigURL = store.rootDirectory.appendingPathComponent("akron-mcp-config.json")
        let snippet = generateMCPClientConfigJSON()
        try? snippet.write(to: exportedConfigURL, atomically: true, encoding: .utf8)

        var updatedTargets: [String] = [exportedConfigURL.path]

        // Register in Claude Desktop if config directory exists
        let claudeConfig = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        if FileManager.default.fileExists(atPath: claudeConfig.deletingLastPathComponent().path) {
            var root: [String: Any] = [:]
            if let existing = try? Data(contentsOf: claudeConfig),
               let obj = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] {
                root = obj
            }
            var servers = (root["mcpServers"] as? [String: Any]) ?? [:]
            servers["akron-desktop"] = ["command": resolvedPath, "args": ["mcp-serve"]]
            root["mcpServers"] = servers
            if let outData = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
                try? outData.write(to: claudeConfig, options: .atomic)
                updatedTargets.append("Claude Desktop")
            }
        }
        return "Saved MCP config to \(updatedTargets.joined(separator: " & "))"
    }

    func shortcut(for key: String, fallbackKey: KeyEquivalent, fallbackModifiers: EventModifiers) -> (key: KeyEquivalent, modifiers: EventModifiers) {
        ShortcutParser.parse(preferences.shortcutOverrides[key], fallbackKey: fallbackKey, fallbackModifiers: fallbackModifiers)
    }

    func openSettings(for id: UUID, tab: VMSettingsTab = .general) {
        settingsInitialTab = tab
        if activeConsoleVMID == id {
            sendConsoleCommand("openSettings", to: id)
        } else {
            settingsVMID = id
        }
    }

    func openAppSettings(tab: AppSettingsTab = .general) {
        appSettingsTab = tab
        showAppSettings = true
    }

    func sendConsoleCommand(_ action: String, to vmID: UUID) {
        consoleCommandSignal = ConsoleCommandSignal(vmID: vmID, action: action, nonce: UUID())
    }

    func toggleCoherence(for vmID: UUID) {
        guard let ctrl = controller(for: vmID) else { return }
        coherenceManager.toggleCoherence(for: ctrl, appState: self)
    }

    // MARK: - Projects & Pinning

    @discardableResult
    func createProject(name: String, folderPath: String? = nil, colorHex: String = "#10B981") -> VMProject {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = VMProject(
            name: clean.isEmpty ? "New Project" : clean,
            folderPath: folderPath,
            colorHex: colorHex,
            isPinned: false
        )
        preferences.projects.append(project)
        return project
    }

    func deleteProject(_ projectID: UUID) {
        preferences.projects.removeAll { $0.id == projectID }
        for record in vms where record.config.projectID == projectID {
            var updated = record.config
            updated.projectID = nil
            try? store.saveConfig(updated, in: record.bundleURL)
        }
        if selectedSidebarItem == .project(projectID) || selectedSidebarItem == .pinnedProject(projectID) {
            selectedSidebarItem = .allVMs
        }
        reloadAll()
    }

    func toggleProjectPin(_ projectID: UUID) {
        guard let idx = preferences.projects.firstIndex(where: { $0.id == projectID }) else { return }
        preferences.projects[idx].isPinned.toggle()
    }

    /// Applies a change to the config currently on disk, so edits made elsewhere (console audio,
    /// camera and shared-folder toggles, guest-tools ISO) are not overwritten by a stale copy.
    func mutateConfig(of record: VMRecord, _ change: (inout VMConfig) -> Void) {
        var updated = (try? store.reloadRecord(at: record.bundleURL))?.config ?? record.config
        change(&updated)
        updateConfig(updated, for: record.bundleURL)
    }

    func toggleVMPin(_ record: VMRecord) {
        mutateConfig(of: record) { $0.isPinned.toggle() }
    }

    func assignVM(_ record: VMRecord, toProject projectID: UUID?) {
        mutateConfig(of: record) { $0.projectID = projectID }
    }

    func projectName(for record: VMRecord) -> String {
        guard let pid = record.config.projectID,
              let proj = preferences.projects.first(where: { $0.id == pid }) else {
            return "Outside of Project"
        }
        return proj.name
    }

    func cloneVM(_ record: VMRecord) {
        do {
            let cloned = try store.cloneVM(from: record, newName: "\(record.config.name) Copy")
            reloadAll()
            selectedVMID = cloned.id
        } catch {
            bannerError = error.localizedDescription
        }
    }

    func deleteVM(_ record: VMRecord) {
        Task { @MainActor in
            coherenceManager.exitCoherence(for: record.id)
            if let ctrl = controllers[record.id], ctrl.runtimeState.isActive {
                await ctrl.stopAndWait(timeoutSeconds: 6.0)
            }
            do {
                try store.deleteVM(at: record.bundleURL)
                controllers.removeValue(forKey: record.id); stateForwarders.removeValue(forKey: record.id)
                reloadAll()
            } catch {
                bannerError = error.localizedDescription
            }
        }
    }

    func resizeDisk(for record: VMRecord, newSizeGB: Int) {
        do {
            _ = try store.resizeDisk(bundleURL: record.bundleURL, newSizeGB: newSizeGB)
            reloadAll()
        } catch {
            bannerError = error.localizedDescription
        }
    }

    func createSnapshot(for record: VMRecord, name: String, notes: String) {
        do {
            if let ctrl = controllers[record.id], ctrl.runtimeState == .running {
                _ = try ctrl.takeLiveSnapshot(name: name, notes: notes)
            } else {
                _ = try store.createSnapshot(bundleURL: record.bundleURL, name: name, notes: notes)
            }
            reloadAll()
        } catch {
            bannerError = error.localizedDescription
        }
    }

    func restoreSnapshot(for record: VMRecord, snapshotID: UUID) {
        do {
            _ = try store.restoreSnapshot(bundleURL: record.bundleURL, snapshotID: snapshotID)
            reloadAll()
        } catch {
            bannerError = error.localizedDescription
        }
    }

    func deleteSnapshot(for record: VMRecord, snapshotID: UUID) {
        do {
            _ = try store.deleteSnapshot(bundleURL: record.bundleURL, snapshotID: snapshotID)
            reloadAll()
        } catch {
            bannerError = error.localizedDescription
        }
    }

    func startDownload(for entry: OSCatalogEntry) {
        Task {
            do {
                _ = try await downloadManager.downloadImage(for: entry, into: store.imagesDirectory)
                reloadAll()
            } catch is CancellationError {
                // Cancelled by user
            } catch {
                bannerError = error.localizedDescription
            }
        }
    }

    func startCompanionDownload(for entry: OSCatalogEntry) {
        guard let url = entry.companionDriversURL, let filename = entry.companionDriversFilename else { return }
        let dest = store.imagesDirectory.appendingPathComponent(filename)
        downloadManager.startDownload(id: "\(entry.id)-drivers", from: url, destinationURL: dest)
    }

    func oneClickInstall(
        entry: OSCatalogEntry,
        customName: String? = nil,
        cpuCount: Int? = nil,
        memoryMB: Int? = nil,
        openConsoleWindow: @escaping (UUID) -> Void
    ) {
        guard oneClickStatus[entry.id] == nil else { return }
        oneClickStatus[entry.id] = "Preparing \(entry.title)..."
        let startTime = Date()

        Task {
            defer { oneClickStatus.removeValue(forKey: entry.id) }
            do {
                oneClickStatus[entry.id] = "Downloading \(entry.title)..."
                let downloadURL = store.effectiveImagesDirectory
                let downloadedURL = try await downloadManager.downloadImage(for: entry, into: downloadURL)

                let vmName = uniqueVMName(base: customName ?? entry.osFamily.shortName)
                let cpus = min(max(1, cpuCount ?? entry.osFamily.recommendedCPU), hostCapabilities.maxVMCPU)
                let ramMB = min(max(hostCapabilities.minVMMemoryMB, memoryMB ?? entry.osFamily.recommendedMemoryMB), hostCapabilities.recommendedMaxVMMemoryMB)

                if entry.osFamily == .macOS {
                    #if arch(arm64)
                    oneClickStatus[entry.id] = "Creating macOS VM bundle..."
                    let cfg = VMConfig(
                        name: vmName,
                        osFamily: .macOS,
                        cpuCount: cpus,
                        memoryMB: ramMB,
                        diskSizeGB: entry.osFamily.recommendedDiskGB
                    )
                    let record = try createVM(config: cfg)
                    let ctrl = controller(for: record)
                    openConsoleWindow(record.id)
                    oneClickStatus[entry.id] = "Installing macOS from IPSW..."
                    try await ctrl.installMacOS(ipswURL: downloadedURL)
                    var doneCfg = record.config
                    let elapsed = max(1.0, Date().timeIntervalSince(startTime))
                    doneCfg.lastTaskDurationSeconds = elapsed
                    doneCfg.lastTaskSummary = "Provisioned in \(AppPreferences.formatDuration(elapsed))"
                    try? store.saveConfig(doneCfg, in: record.bundleURL)
                    reloadAll()
                    return
                    #endif
                }

                if entry.osFamily == .ubuntuCloud {
                    oneClickStatus[entry.id] = "Converting cloud disk image..."
                    let cfg = VMConfig(
                        name: vmName,
                        osFamily: .ubuntuCloud,
                        cpuCount: cpus,
                        memoryMB: ramMB,
                        diskSizeGB: entry.osFamily.recommendedDiskGB,
                        storageBus: .virtio,
                        unattended: UnattendedConfig(enabled: true, hostname: "ubuntu-akron")
                    )
                    let storeRef = self.store
                    let record = try await Task.detached(priority: .userInitiated) {
                        try storeRef.createVM(config: cfg, importDiskURL: downloadedURL)
                    }.value

                    oneClickStatus[entry.id] = "Generating cloud-init cidata ISO..."
                    let seedURL = VMBundleStore.unattendedISOURL(in: record.bundleURL)
                    try UnattendedProvisioner.generateCloudInitSeedISO(
                        config: cfg.unattended,
                        instanceID: record.id.uuidString,
                        destinationISO: seedURL
                    )
                    var updated = record.config
                    updated.unattendedISOPath = seedURL.path
                    let elapsed = max(1.0, Date().timeIntervalSince(startTime))
                    updated.lastTaskDurationSeconds = elapsed
                    updated.lastTaskSummary = "Provisioned in \(AppPreferences.formatDuration(elapsed))"
                    try store.saveConfig(updated, in: record.bundleURL)
                    reloadAll()

                    let ctrl = controller(for: record.id)!
                    ctrl.start()
                    openConsoleWindow(record.id)
                    return
                }

                if entry.osFamily.isWindows {
                    oneClickStatus[entry.id] = "Preparing no-prompt Windows ISO..."
                    let noPromptISO = store.effectiveImagesDirectory.appendingPathComponent("\(entry.osFamily.rawValue)-noprompt.iso")
                    let bootISO = try await Task.detached(priority: .userInitiated) {
                        try UnattendedProvisioner.prepareNoPromptWindows11ISO(sourceISO: downloadedURL, outputISO: noPromptISO)
                    }.value

                    var cfg = VMConfig(
                        name: vmName,
                        osFamily: entry.osFamily,
                        cpuCount: cpus,
                        memoryMB: ramMB,
                        diskSizeGB: entry.osFamily.recommendedDiskGB,
                        storageBus: .nvme,
                        isoPath: bootISO.path,
                        unattended: UnattendedConfig(enabled: true, hostname: "win-akron", bypassWindows11Checks: true),
                        enableTPM2: true
                    )

                    let guestToolsISO = store.effectiveImagesDirectory.appendingPathComponent("akron-guest-tools.iso")
                    if !FileManager.default.fileExists(atPath: guestToolsISO.path) {
                        // Runs several blocking curl downloads; keep it off the main actor so the UI doesn't freeze.
                        await Task.detached(priority: .userInitiated) {
                            _ = try? UnattendedProvisioner.fetchAndBuildWindows11ARM64GuestToolsISO(destinationISO: guestToolsISO)
                        }.value
                    }
                    if FileManager.default.fileExists(atPath: guestToolsISO.path) {
                        cfg.additionalISOPath = guestToolsISO.path
                    }

                    let record = try createVM(config: cfg)
                    oneClickStatus[entry.id] = "Generating Autounattend.xml seed ISO..."
                    let seedURL = VMBundleStore.unattendedISOURL(in: record.bundleURL)
                    try UnattendedProvisioner.generateWindows11UnattendedISO(config: cfg.unattended, destinationISO: seedURL)

                    var updated = record.config
                    updated.unattendedISOPath = seedURL.path
                    let elapsed = max(1.0, Date().timeIntervalSince(startTime))
                    updated.lastTaskDurationSeconds = elapsed
                    updated.lastTaskSummary = "Provisioned in \(AppPreferences.formatDuration(elapsed))"
                    try store.saveConfig(updated, in: record.bundleURL)
                    reloadAll()

                    let ctrl = controller(for: record.id)!
                    ctrl.start()
                    openConsoleWindow(record.id)
                    return
                }

                oneClickStatus[entry.id] = "Creating \(entry.title) VM..."
                let elapsed = max(1.0, Date().timeIntervalSince(startTime))
                let cfg = VMConfig(
                    name: vmName,
                    osFamily: entry.osFamily,
                    cpuCount: cpus,
                    memoryMB: ramMB,
                    diskSizeGB: entry.osFamily.recommendedDiskGB,
                    storageBus: entry.osFamily.defaultStorageBus,
                    isoPath: downloadedURL.path,
                    lastTaskSummary: "Provisioned in \(AppPreferences.formatDuration(elapsed))",
                    lastTaskDurationSeconds: elapsed
                )
                let record = try createVM(config: cfg)
                let ctrl = controller(for: record)
                ctrl.start()
                openConsoleWindow(record.id)
            } catch is CancellationError {
                // Cancelled
            } catch {
                bannerError = error.localizedDescription
            }
        }
    }

    private func uniqueVMName(base: String) -> String {
        let existing = Set(vms.map { $0.config.name.lowercased() })
        if !existing.contains(base.lowercased()) {
            return base
        }
        var idx = 2
        while existing.contains("\(base) \(idx)".lowercased()) {
            idx += 1
        }
        return "\(base) \(idx)"
    }

    func openQuickCreate(osFamily: OSFamily, isoPath: String? = nil) {
        preselectedOSForWizard = osFamily
        preselectedISOForWizard = isoPath
        showCreateWizard = true
    }

    var filteredVMs: [VMRecord] {
        let base: [VMRecord]
        switch selectedSidebarItem {
        case .allVMs, .imageLibrary:
            base = vms
        case .runningVMs:
            base = vms.filter { controllers[$0.id]?.runtimeState.isActive == true }
        case .coherenceVMs:
            base = vms.filter { coherenceManager.isCoherenceActive(for: $0.id) }
        case .pinnedVMs:
            base = vms.filter { $0.config.isPinned }
        case .pinnedProject(let pid), .project(let pid):
            base = vms.filter { $0.config.projectID == pid }
        }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.config.name.localizedCaseInsensitiveContains(q) ||
            $0.config.osFamily.displayName.localizedCaseInsensitiveContains(q) ||
            // Only real project names: the "Outside of Project" placeholder used to make every
            // unassigned VM match searches like "pro", "out" or "of".
            ($0.config.projectID != nil && projectName(for: $0).localizedCaseInsensitiveContains(q))
        }
    }

    func openExternalOrBuiltInURL(_ url: URL) {
        if preferences.useBuiltInBrowser {
            builtInBrowserURL = url
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    static func pickFile(title: String, allowedExtensions: [String]) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if !allowedExtensions.isEmpty {
            panel.allowedContentTypes = allowedExtensions.compactMap { UTType(filenameExtension: $0) }
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func pickImportSource(title: String = "Select VM Bundle or Disk Image") -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func pickDirectory(title: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}

extension Notification.Name {
    static let akronImportExternalURL = Notification.Name("com.akron.desktop.importExternalURL")
}
