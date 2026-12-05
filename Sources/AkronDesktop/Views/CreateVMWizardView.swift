import AppKit
import SwiftUI
import AkronCore

struct CreateVMWizardView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    @State private var step: Int = 1
    @State private var selectedOS: OSFamily
    @State private var vmName: String
    @State private var cpuCount: Int
    @State private var memoryMB: Int
    @State private var diskSizeGB: Int
    @State private var storageBus: StorageBus
    @State private var hypervisorEngine: HypervisorEngine = .automatic
    @State private var displayWidth: Int = 1920
    @State private var displayHeight: Int = 1200
    @State private var isoPath: String
    @State private var additionalISOPath: String
    @State private var importDiskPath: String
    @State private var enableClipboard: Bool = true
    @State private var enableAudio: Bool = true
    @State private var enableRosetta: Bool
    @State private var enableUnattended: Bool
    @State private var unattendedUser: String = "akron"
    @State private var unattendedPassword: String = "akron"
    @State private var startImmediately: Bool = true
    @State private var errorMessage: String?
    @State private var isCreating = false

    init(initialOS: OSFamily? = nil, initialISOPath: String? = nil) {
        let os = initialOS ?? .windows11
        _selectedOS = State(initialValue: os)
        _vmName = State(initialValue: os.shortName)
        _cpuCount = State(initialValue: os.recommendedCPU)
        _memoryMB = State(initialValue: os.recommendedMemoryMB)
        _diskSizeGB = State(initialValue: os.recommendedDiskGB)
        _storageBus = State(initialValue: os.defaultStorageBus)
        _isoPath = State(initialValue: initialISOPath ?? "")
        _additionalISOPath = State(initialValue: "")
        _importDiskPath = State(initialValue: "")
        _enableRosetta = State(initialValue: os.supportsRosetta)
        _enableUnattended = State(initialValue: os == .windows11 || os == .ubuntuCloud)
    }

    private var catalogEntry: OSCatalogEntry {
        OSCatalog.entry(for: selectedOS)
    }

    var body: some View {
        let accent = AkronBrand.accentColor(hex: appState.preferences.accentThemeHex)
        CarbonFiberSurface(cornerRadius: 16, glossPreset: appState.preferences.carbonGlossPreset, accent: accent) {
            VStack(spacing: 0) {
                header
                Divider().overlay(Color.white.opacity(0.08))

                ScrollView {
                    Group {
                        switch step {
                        case 1:
                            stepChooseOS
                        case 2:
                            stepChooseMedia
                        default:
                            stepConfigureHardware
                        }
                    }
                    .padding(24)
                }

                if let errorMessage {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
                }

                Divider().overlay(Color.white.opacity(0.08))
                footer
            }
        }
        .frame(width: 780, height: 610)
        .preferredColorScheme(.dark)
        .tint(accent)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("New Virtual Machine Assistant")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Text("Step \(step) of 3 — \(stepTitle)")
                    .font(.caption)
                    .foregroundStyle(AkronBrand.subtitleSlate)
            }
            Spacer()
            HStack(spacing: 6) {
                ForEach(1...3, id: \.self) { idx in
                    Circle()
                        .fill(idx <= step ? AkronBrand.emeraldBright : Color.white.opacity(0.2))
                        .frame(width: 8, height: 8)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var stepTitle: String {
        switch step {
        case 1: return "Choose Operating System"
        case 2: return "Installation Media & Disk"
        default: return "Hardware & Integration"
        }
    }

    private var stepChooseOS: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
            ForEach(OSCatalog.entries) { entry in
                Button {
                    applyPreset(entry.osFamily)
                } label: {
                    HStack(spacing: 14) {
                        OSBadgeView(osFamily: entry.osFamily, size: 42)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(entry.title)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(entry.versionLabel)
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.quaternary, in: Capsule())
                            }
                            Text(entry.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(selectedOS == entry.osFamily ? AkronBrand.emerald.opacity(0.18) : Color.white.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(selectedOS == entry.osFamily ? AkronBrand.emeraldBright : Color.white.opacity(0.1), lineWidth: selectedOS == entry.osFamily ? 2 : 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var stepChooseMedia: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                OSBadgeView(osFamily: selectedOS, size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text(catalogEntry.title)
                        .font(.headline)
                    Text(catalogEntry.architectureLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()

                if catalogEntry.isDirectDownload {
                    let filename = catalogEntry.suggestedFilename ?? ""
                    let expectedURL = appState.store.imagesDirectory.appendingPathComponent(filename)
                    if !filename.isEmpty && FileManager.default.fileExists(atPath: expectedURL.path) {
                        Button("Use Downloaded Image") {
                            if catalogEntry.isPreinstalledDisk {
                                importDiskPath = expectedURL.path
                            } else {
                                isoPath = expectedURL.path
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    } else if let dl = appState.downloadManager.downloads[catalogEntry.id], !dl.isFinished, dl.errorMessage == nil {
                        VStack(alignment: .trailing, spacing: 4) {
                            ProgressView(value: dl.progress)
                                .frame(width: 150)
                            Text(dl.statusText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Button {
                            appState.startDownload(for: catalogEntry)
                        } label: {
                            Label("Download Official Image", systemImage: "arrow.down.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                if let portal = catalogEntry.portalURL {
                    Button {
                        appState.openExternalOrBuiltInURL(portal)
                    } label: {
                        Label("Official Page", systemImage: "safari")
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 8) {
                Text("Installer ISO Image (Optional if booting an imported disk)")
                    .font(.subheadline.weight(.medium))
                HStack {
                    TextField("Path to ARM64 .iso installer...", text: $isoPath)
                        .textFieldStyle(.roundedBorder)
                    Button("Browse...") {
                        if let url = AppState.pickFile(title: "Choose ARM64 OS Installer ISO", allowedExtensions: ["iso", "img"]) {
                            isoPath = url.path
                        }
                    }
                    if !isoPath.isEmpty {
                        Button("Clear") { isoPath = "" }
                    }
                }

                if !appState.localImages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(appState.localImages) { img in
                                Button(img.name) {
                                    isoPath = img.url.path
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }

            if selectedOS == .windows11 {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Secondary Guest Tools / Drivers ISO (Optional)")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        let drvFile = catalogEntry.companionDriversFilename ?? "virtio-win-guest-tools.exe"
                        let drvURL = appState.store.imagesDirectory.appendingPathComponent(drvFile)
                        if FileManager.default.fileExists(atPath: drvURL.path) {
                            Button("Attach Guest Tools ISO") {
                                if drvURL.pathExtension.lowercased() == "exe" {
                                    let isoOut = appState.store.imagesDirectory.appendingPathComponent("akron-guest-tools.iso")
                                    if let prepared = try? UnattendedProvisioner.prepareWindowsGuestToolsISO(executableURL: drvURL, destinationISO: isoOut) {
                                        additionalISOPath = prepared.path
                                    }
                                } else {
                                    additionalISOPath = drvURL.path
                                }
                            }
                            .controlSize(.small)
                        } else if let dl = appState.downloadManager.downloads["\(catalogEntry.id)-drivers"], !dl.isFinished {
                            Text(dl.statusText).font(.caption2)
                        } else {
                            Button("Download Guest Tools") {
                                appState.startCompanionDownload(for: catalogEntry)
                            }
                            .controlSize(.small)
                        }
                    }
                    HStack {
                        TextField("Optional secondary ISO or installer .exe (e.g. virtio-win.iso)...", text: $additionalISOPath)
                            .textFieldStyle(.roundedBorder)
                        Button("Browse...") {
                            if let url = AppState.pickFile(title: "Choose Drivers Media (.iso / .img / .exe)", allowedExtensions: ["iso", "img", "exe"]) {
                                if url.pathExtension.lowercased() == "exe" {
                                    let isoOut = appState.store.imagesDirectory.appendingPathComponent("akron-guest-tools.iso")
                                    if let prepared = try? UnattendedProvisioner.prepareWindowsGuestToolsISO(executableURL: url, destinationISO: isoOut) {
                                        additionalISOPath = prepared.path
                                    } else {
                                        additionalISOPath = url.path
                                    }
                                } else {
                                    additionalISOPath = url.path
                                }
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Or Import Pre-Installed Disk Image (QCOW2, VMDK, VDI, VHDX, VHD, HDD, IMG, DMG)")
                    .font(.subheadline.weight(.medium))
                HStack {
                    TextField("Leave blank to create a fresh sparse disk...", text: $importDiskPath)
                        .textFieldStyle(.roundedBorder)
                    Button("Browse...") {
                        if let url = AppState.pickImportSource(title: "Import Disk Image") {
                            importDiskPath = url.path
                        }
                    }
                    if !importDiskPath.isEmpty {
                        Button("Clear") { importDiskPath = "" }
                    }
                }
            }

            if !catalogEntry.installNotes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Installation Notes")
                        .font(.subheadline.weight(.medium))
                    ForEach(catalogEntry.installNotes, id: \.self) { note in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                            Text(note)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .background(AkronBrand.emerald.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AkronBrand.emeraldBright.opacity(0.25)))
            }
        }
    }

    private var stepConfigureHardware: some View {
        Form {
            TextField("Virtual Machine Name", text: $vmName)

            Section("Processor & Memory") {
                HStack {
                    Text("CPU Cores: \(cpuCount)")
                    Spacer()
                    Stepper("", value: $cpuCount, in: 1...max(1, appState.hostCapabilities.maxVMCPU))
                        .labelsHidden()
                }
                Slider(
                    value: Binding(get: { Double(cpuCount) }, set: { cpuCount = Int($0.rounded()) }),
                    in: 1...Double(max(1, appState.hostCapabilities.maxVMCPU)),
                    step: 1
                )

                HStack {
                    Text("Memory (RAM): \(memoryMB) MB (\(String(format: "%.1f GB", Double(memoryMB)/1024.0)))")
                    Spacer()
                    Stepper("", value: $memoryMB, in: appState.hostCapabilities.minVMMemoryMB...appState.hostCapabilities.maxVMMemoryMB, step: 512)
                        .labelsHidden()
                }
                Slider(
                    value: Binding(get: { Double(memoryMB) }, set: { memoryMB = (Int($0) / 512) * 512 }),
                    in: Double(appState.hostCapabilities.minVMMemoryMB)...Double(max(appState.hostCapabilities.minVMMemoryMB, appState.hostCapabilities.maxVMMemoryMB)),
                    step: 512
                )
            }

            Section("Storage & Devices") {
                if importDiskPath.isEmpty {
                    Stepper("Virtual Disk Size: \(diskSizeGB) GB (Sparse)", value: $diskSizeGB, in: 8...2048, step: 8)
                }

                Picker("Storage Bus", selection: $storageBus) {
                    ForEach(StorageBus.allCases) { bus in
                        Text(bus.displayName).tag(bus)
                    }
                }

                Picker("Hypervisor Engine", selection: $hypervisorEngine) {
                    ForEach(HypervisorEngine.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }

                HStack {
                    Text("Display Resolution")
                    Spacer()
                    Menu("\(String(displayWidth))×\(String(displayHeight))") {
                        ForEach(DisplayConfig.presets, id: \.label) { preset in
                            Button(preset.label) {
                                displayWidth = preset.width
                                displayHeight = preset.height
                            }
                        }
                    }
                }

                Toggle("Enable Clipboard Sharing (SPICE Agent)", isOn: $enableClipboard)
                Toggle("Enable Virtual Audio Device", isOn: $enableAudio)

                if selectedOS.supportsRosetta {
                    Toggle("Enable Rosetta 2 for x86_64 Linux Binaries", isOn: $enableRosetta)
                }
            }

            if selectedOS == .windows11 || selectedOS == .ubuntuCloud {
                Section("Express Unattended Setup") {
                    Toggle("Auto-provision account & bypasses (Autounattend / cloud-init)", isOn: $enableUnattended)
                    if enableUnattended {
                        TextField("Username", text: $unattendedUser)
                        TextField("Password", text: $unattendedPassword)
                    }
                }
            }

            Toggle("Launch VM Console Immediately After Creation", isOn: $startImmediately)
        }
        .formStyle(.grouped)
    }

    private var footer: some View {
        HStack {
            Button("Cancel") {
                dismiss()
            }
            Spacer()
            if step > 1 {
                Button("Back") {
                    step -= 1
                }
            }
            if step < 3 {
                Button("Continue") {
                    step += 1
                }
                .buttonStyle(.borderedProminent)
            } else {
                if isCreating {
                    ProgressView().controlSize(.small)
                }
                Button("Create Virtual Machine") {
                    createAndMaybeStart()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isCreating)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    private func applyPreset(_ os: OSFamily) {
        selectedOS = os
        vmName = os.shortName
        cpuCount = min(os.recommendedCPU, appState.hostCapabilities.cpuCount)
        memoryMB = min(os.recommendedMemoryMB, max(1024, appState.hostCapabilities.recommendedMaxVMMemoryMB))
        diskSizeGB = os.recommendedDiskGB
        storageBus = os.defaultStorageBus
        enableRosetta = os.supportsRosetta
        enableUnattended = (os == .windows11 || os == .ubuntuCloud)
    }

    private func createAndMaybeStart() {
        let trimmedName = vmName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Please enter a name for the virtual machine."
            return
        }

        let unattended = UnattendedConfig(
            enabled: enableUnattended,
            username: unattendedUser.isEmpty ? "akron" : unattendedUser,
            password: unattendedPassword.isEmpty ? "akron" : unattendedPassword,
            hostname: "akron-vm"
        )

        let startedAt = Date()
        let selectedOS = self.selectedOS
        let enableUnattended = self.enableUnattended
        let rawISO = isoPath.isEmpty ? nil : isoPath
        let rawExtra = additionalISOPath.isEmpty ? nil : additionalISOPath
        let imagesDir = appState.store.imagesDirectory
        let store = appState.store
        let importURL = importDiskPath.isEmpty ? nil : URL(fileURLWithPath: importDiskPath)
        let baseConfig = VMConfig(
            name: trimmedName,
            osFamily: selectedOS,
            cpuCount: cpuCount,
            memoryMB: memoryMB,
            diskSizeGB: diskSizeGB,
            storageBus: storageBus,
            hypervisorEngine: hypervisorEngine,
            isoPath: rawISO,
            additionalISOPath: rawExtra,
            unattended: unattended,
            enableClipboardSharing: enableClipboard,
            enableAudio: enableAudio,
            enableRosetta: enableRosetta,
            display: DisplayConfig(width: displayWidth, height: displayHeight)
        )
        let startImmediately = self.startImmediately

        errorMessage = nil
        isCreating = true
        // ISO patching (a full multi-GB copy across volumes), disk conversion and seed-ISO generation
        // used to run on the main thread and beachball the app; do them in the background.
        Task {
            defer { isCreating = false }
            do {
                let record: VMRecord = try await Task.detached(priority: .userInitiated) {
                    var config = baseConfig
                    if selectedOS == .windows11, enableUnattended, let rawISO {
                        let npURL = imagesDir.appendingPathComponent("Win11_ARM64-noprompt.iso")
                        if let patched = try? UnattendedProvisioner.prepareNoPromptWindows11ISO(sourceISO: URL(fileURLWithPath: rawISO), outputISO: npURL) {
                            config.isoPath = patched.path
                        }
                    }
                    if let rawExtra, URL(fileURLWithPath: rawExtra).pathExtension.lowercased() == "exe" {
                        let isoOut = imagesDir.appendingPathComponent("akron-guest-tools.iso")
                        if let prepared = try? UnattendedProvisioner.prepareWindowsGuestToolsISO(executableURL: URL(fileURLWithPath: rawExtra), destinationISO: isoOut) {
                            config.additionalISOPath = prepared.path
                        }
                    }
                    let record = try store.createVM(config: config, importDiskURL: importURL)
                    var updated = record.config
                    if enableUnattended && (selectedOS == .windows11 || selectedOS == .ubuntuCloud) {
                        let seedURL = VMBundleStore.unattendedISOURL(in: record.bundleURL)
                        if selectedOS == .windows11 {
                            try UnattendedProvisioner.generateWindows11UnattendedISO(config: config.unattended, destinationISO: seedURL)
                        } else {
                            try UnattendedProvisioner.generateCloudInitSeedISO(config: config.unattended, instanceID: record.id.uuidString, destinationISO: seedURL)
                        }
                        updated.unattendedISOPath = seedURL.path
                    }
                    let elapsed = max(1.0, Date().timeIntervalSince(startedAt))
                    updated.lastTaskDurationSeconds = elapsed
                    updated.lastTaskSummary = (importURL != nil ? "Imported" : "Provisioned") + " in \(AppPreferences.formatDuration(elapsed))"
                    try store.saveConfig(updated, in: record.bundleURL)
                    return record
                }.value

                appState.reloadAll()
                appState.selectedVMID = record.id
                appState.selectedSidebarItem = .allVMs
                dismiss()
                if startImmediately {
                    let ctrl = appState.controller(for: record)
                    ctrl.start()
                    openWindow(id: "vm-console", value: record.id)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
