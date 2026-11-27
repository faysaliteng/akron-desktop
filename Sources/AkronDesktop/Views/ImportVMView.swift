import AppKit
import SwiftUI
import AkronCore

struct ImportVMView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSourceURL: URL?
    @State private var discoveredSources: [URL] = []
    @State private var inspectedSpec: ImportedVMSpec?
    @State private var customName: String = ""
    @State private var selectedOS: OSFamily = .windows11
    @State private var selectedCPUs: Int = 4
    @State private var selectedMemoryMB: Int = 4096
    @State private var selectedBus: StorageBus = .nvme
    @State private var selectedEngine: HypervisorEngine = .automatic
    @State private var displayWidth: Int = 1920
    @State private var displayHeight: Int = 1200
    @State private var isImporting: Bool = false
    @State private var progressFraction: Double = 0
    @State private var progressMessage: String = ""
    @State private var errorMessage: String?

    var body: some View {
        let accent = AkronBrand.accentColor(hex: appState.preferences.accentThemeHex)
        CarbonFiberSurface(cornerRadius: 16, glossPreset: appState.preferences.carbonGlossPreset, accent: accent) {
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Import Existing VM or Disk Image")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                        Text("Supports Parallels (.pvm/.hdd/.hds), UTM (.utm), VMware (.vmwarevm/.vmdk), VirtualBox (.ova/.ovf/.vbox/.vdi), Hyper-V (.vhdx/.vhd), QEMU (.qcow2), DMG, RAW/IMG.")
                            .font(.caption)
                            .foregroundStyle(AkronBrand.subtitleSlate)
                            .lineLimit(2)
                    }
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)

                Divider().overlay(Color.white.opacity(0.08))

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        Button {
                            if let url = AppState.pickImportSource(title: "Choose VM Bundle or Disk Image") {
                                loadSource(url)
                            }
                        } label: {
                            Label("Choose File or VM Bundle...", systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AkronBrand.emerald)

                        if let url = selectedSourceURL {
                            Text(url.path)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    if !discoveredSources.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Detected Local Virtual Machines on This Mac")
                                .font(.subheadline.weight(.medium))
                            ForEach(discoveredSources, id: \.self) { url in
                                Button {
                                    loadSource(url)
                                } label: {
                                    HStack {
                                        Image(systemName: "shippingbox.fill")
                                            .foregroundStyle(AkronBrand.emerald)
                                        VStack(alignment: .leading) {
                                            Text(url.lastPathComponent)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                            Text(url.path)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if selectedSourceURL == url {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(AkronBrand.emerald)
                                        }
                                    }
                                    .padding(10)
                                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if let spec = inspectedSpec {
                        VStack(alignment: .leading, spacing: 12) {
                            Divider()

                            HStack(spacing: 12) {
                                OSBadgeView(osFamily: selectedOS, size: 36)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Detected: \(spec.providerName)")
                                        .font(.headline)
                                    Text("\(spec.detectedFormat) • Estimated Disk: \(formatByteCount(spec.estimatedVirtualBytes))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text("VM Name:")
                                        .frame(width: 135, alignment: .leading)
                                    TextField("VM Name", text: $customName)
                                        .textFieldStyle(.roundedBorder)
                                }

                                HStack {
                                    Text("Operating System:")
                                        .frame(width: 135, alignment: .leading)
                                    Picker("OS", selection: $selectedOS) {
                                        ForEach(OSFamily.allCases) { os in
                                            Text(os.displayName).tag(os)
                                        }
                                    }
                                    .labelsHidden()
                                }

                                HStack {
                                    Text("Hypervisor Engine:")
                                        .frame(width: 135, alignment: .leading)
                                    Picker("Engine", selection: $selectedEngine) {
                                        ForEach(HypervisorEngine.allCases) { engine in
                                            Text(engine.displayName).tag(engine)
                                        }
                                    }
                                    .labelsHidden()
                                }

                                HStack {
                                    Text("Display Resolution:")
                                        .frame(width: 135, alignment: .leading)
                                    Menu("\(String(displayWidth))×\(String(displayHeight))") {
                                        ForEach(DisplayConfig.presets, id: \.label) { preset in
                                            Button(preset.label) {
                                                displayWidth = preset.width
                                                displayHeight = preset.height
                                            }
                                        }
                                    }
                                    Spacer()
                                }

                                HStack {
                                    Text("CPU & Memory:")
                                        .frame(width: 135, alignment: .leading)
                                    Stepper("\(selectedCPUs) vCPU", value: $selectedCPUs, in: 1...max(1, appState.hostCapabilities.maxVMCPU))
                                    Spacer().frame(width: 18)
                                    Stepper("\(selectedMemoryMB) MB RAM", value: $selectedMemoryMB, in: 512...max(512, appState.hostCapabilities.maxVMMemoryMB), step: 512)
                                }

                                HStack {
                                    Text("Storage Bus:")
                                        .frame(width: 135, alignment: .leading)
                                    Picker("Bus", selection: $selectedBus) {
                                        ForEach(StorageBus.allCases) { bus in
                                            Text(bus.displayName).tag(bus)
                                        }
                                    }
                                    .labelsHidden()
                                }
                            }
                            .padding(14)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    if isImporting {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: progressFraction)
                            Text(progressMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(24)
            }

            Divider().overlay(Color.white.opacity(0.08))

            HStack {
                Button("Cancel") { dismiss() }
                    .disabled(isImporting)
                Spacer()
                Button("Import & Convert into Akron Bundle") {
                    startImport()
                }
                .buttonStyle(.borderedProminent)
                .tint(AkronBrand.emerald)
                .disabled(selectedSourceURL == nil || inspectedSpec == nil || isImporting)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        }
        .frame(minWidth: 740, idealWidth: 760, minHeight: 560, idealHeight: 600)
        .preferredColorScheme(.dark)
        .tint(AkronBrand.accentColor(hex: appState.preferences.accentThemeHex))
        .onAppear {
            discoveredSources = VMImportEngine.discoverLocalProviderVMs()
        }
        .onReceive(NotificationCenter.default.publisher(for: .akronImportExternalURL)) { note in
            if let url = note.object as? URL {
                loadSource(url)
            }
        }
    }

    private func loadSource(_ url: URL) {
        errorMessage = nil
        selectedSourceURL = url
        do {
            let spec = try VMImportEngine.inspect(url: url)
            inspectedSpec = spec
            customName = spec.suggestedName
            selectedOS = spec.osFamily
            selectedCPUs = min(spec.cpuCount, appState.hostCapabilities.maxVMCPU)
            selectedMemoryMB = min(spec.memoryMB, appState.hostCapabilities.maxVMMemoryMB)
            selectedBus = spec.storageBus
            selectedEngine = spec.osFamily == .windows11 ? .qemuHVF : .automatic
        } catch {
            inspectedSpec = nil
            errorMessage = error.localizedDescription
        }
    }

    private func startImport() {
        guard let sourceURL = selectedSourceURL else { return }
        isImporting = true
        errorMessage = nil
        progressFraction = 0.02
        progressMessage = "Starting pure-Swift conversion..."

        let storeRef = appState.store
        let chosenName = customName
        let chosenOS = selectedOS
        let chosenCPUs = selectedCPUs
        let chosenMem = selectedMemoryMB
        let chosenBus = selectedBus
        let chosenEngine = selectedEngine
        let chosenDisplay = DisplayConfig(width: displayWidth, height: displayHeight)

        Task {
            do {
                let record = try await Task.detached(priority: .userInitiated) {
                    try VMImportEngine.importVM(
                        from: sourceURL,
                        customName: chosenName,
                        customOS: chosenOS,
                        customCPUs: chosenCPUs,
                        customMemoryMB: chosenMem,
                        customBus: chosenBus,
                        customEngine: chosenEngine,
                        customDisplay: chosenDisplay,
                        store: storeRef
                    ) { frac, msg in
                        Task { @MainActor in
                            progressFraction = frac
                            progressMessage = msg
                        }
                    }
                }.value

                appState.reloadAll()
                appState.selectedVMID = record.id
                isImporting = false
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isImporting = false
            }
        }
    }
}
