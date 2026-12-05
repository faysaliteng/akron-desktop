import AppKit
import SwiftUI
import AkronCore

/// Two-column Glossy Emerald-Green Carbon-Fiber VM Hardware Configurator matching AppSettingsView.
struct VMSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    let record: VMRecord
    @State private var selectedTab: VMSettingsTab = .general
    @State private var draft: VMConfig
    @State private var newDiskSizeGB: Int
    @State private var extraDiskGB: Int = 32
    @State private var extraDiskBus: StorageBus = .virtio
    @State private var newSnapshotName: String = ""
    @State private var newSnapshotNotes: String = ""
    @State private var networkChoice: String = "nat"
    @State private var bridgedInterfaceID: String = ""
    @State private var newPFName: String = ""
    @State private var newPFHostPort: String = ""
    @State private var newPFGuestPort: String = ""
    @State private var newPFProto: String = "tcp"
    @State private var connectedUSB: [HostUSBDevice] = USBDeviceManager.listConnectedDevices()
    @State private var hostCameras: [HostCameraDevice] = MacCameraUSBIPServer.availableCameras()
    @State private var statusMessage: String?

    init(record: VMRecord) {
        self.record = record
        _draft = State(initialValue: record.config)
        _newDiskSizeGB = State(initialValue: record.config.diskSizeGB)
        switch record.config.networkMode {
        case .nat:
            _networkChoice = State(initialValue: "nat")
        case .bridged(let id):
            _networkChoice = State(initialValue: "bridged")
            _bridgedInterfaceID = State(initialValue: id ?? "")
        case .none:
            _networkChoice = State(initialValue: "none")
        }
    }

    private var accent: Color {
        AkronBrand.accentColor(hex: appState.preferences.accentThemeHex)
    }

    private var controller: VMController? {
        appState.controllers[record.id]
    }

    private var isRunning: Bool {
        controller?.runtimeState.isActive == true
    }

    private var latestRecord: VMRecord {
        appState.vms.first(where: { $0.id == record.id }) ?? record
    }

    private var tabs: [(tab: VMSettingsTab, title: String, icon: String)] {
        [
            (.general, "General", "info.circle"),
            (.cpuMemory, "CPU & Memory", "cpu"),
            (.displayIO, "Display, 3D & USB", "display"),
            (.storage, "Storage & TPM 2.0", "internaldrive"),
            (.networkSharing, "Network & Sharing", "network"),
            (.snapshots, "Snapshots", "camera.aperture")
        ]
    }

    var body: some View {
        CarbonFiberSurface(
            cornerRadius: 16,
            glossPreset: appState.preferences.carbonGlossPreset,
            accent: accent
        ) {
            HStack(spacing: 0) {
                leftSidebar
                Divider().overlay(Color.white.opacity(0.08))
                rightContentPane
            }
        }
        .frame(width: 920, height: 620)
        .preferredColorScheme(.dark)
        .tint(accent)
        .onAppear {
            selectedTab = appState.settingsInitialTab
            connectedUSB = USBDeviceManager.listConnectedDevices()
        }
    }

    private var leftSidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                OSBadgeView(osFamily: draft.osFamily, size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(draft.name)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(isRunning ? "LIVE SESSION" : "VM HARDWARE")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(1.5)
                        .foregroundStyle(isRunning ? .orange : AkronBrand.emeraldBright)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)
            .padding(.bottom, 10)

            ForEach(tabs, id: \.tab) { item in
                let selected = selectedTab == item.tab
                Button {
                    selectedTab = item.tab
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.icon)
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 18)
                            .foregroundStyle(selected ? AkronBrand.emeraldBright : AkronBrand.subtitleSlate)
                        Text(item.title)
                            .font(.callout.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? .white : .white.opacity(0.82))
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(selected ? accent.opacity(0.20) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(selected ? AkronBrand.emeraldBright.opacity(0.45) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }

            Spacer()

            VStack(alignment: .leading, spacing: 6) {
                Button("Reveal .akronvm Bundle") {
                    NSWorkspace.shared.activateFileViewerSelecting([record.bundleURL])
                }
                .buttonStyle(.link)
                .font(.caption)
                .foregroundStyle(AkronBrand.emeraldBright)

                Button("Clone VM") {
                    appState.cloneVM(latestRecord)
                    dismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRunning)
            }
            .padding(14)
        }
        .frame(width: 226)
        .background(Color.black.opacity(0.28))
    }

    private var rightContentPane: some View {
        VStack(spacing: 0) {
            HStack {
                let currentMeta = tabs.first(where: { $0.tab == selectedTab }) ?? tabs[0]
                Label(currentMeta.title, systemImage: currentMeta.icon)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)

                Spacer()

                if isRunning {
                    Label("Stop VM for cold-boot hardware edits", systemImage: "lock.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            Divider().overlay(Color.white.opacity(0.08))

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch selectedTab {
                    case .general: generalTab
                    case .cpuMemory: cpuMemoryTab
                    case .displayIO: displayPeripheralsTab
                    case .storage: storageTab
                    case .networkSharing: networkSharingTab
                    case .snapshots: snapshotsTab
                    }
                }
                .padding(24)
            }

            if let statusMessage {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(AkronBrand.emeraldBright)
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(AkronBrand.emeraldBright)
                    Spacer()
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 6)
            }

            Divider().overlay(Color.white.opacity(0.08))

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Save Changes") {
                    syncNetworkMode()
                    // Guest Tools buttons in this sheet write the ISO path straight to disk; keep that
                    // unless the user edited the field themselves.
                    if draft.additionalISOPath == record.config.additionalISOPath,
                       let latest = try? appState.store.reloadRecord(at: record.bundleURL) {
                        draft.additionalISOPath = latest.config.additionalISOPath
                    }
                    appState.updateConfig(draft, for: record.bundleURL)
                    controller?.updateSharedFolders(enableMacFiles: draft.enableMacFilesSharing, customShares: draft.sharedFolders)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
    }

    // MARK: - Tabs

    private var generalTab: some View {
        Group {
            CarbonSectionCard("Identity & Hypervisor Engine") {
                TextField("VM Name", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                Picker("OS Profile", selection: $draft.osFamily) {
                    ForEach(OSFamily.allCases) { os in
                        Text(os.displayName).tag(os)
                    }
                }
                Picker("Hypervisor Engine", selection: $draft.hypervisorEngine) {
                    ForEach(HypervisorEngine.allCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }
                Picker("Boot Order", selection: $draft.bootOrder) {
                    ForEach(BootOrderPriority.allCases) { order in
                        Text(order.displayName).tag(order)
                    }
                }
            }
            .disabled(isRunning)

            CarbonSectionCard("Project, Pinning & Notes (Always Editable)") {
                Picker("Project", selection: Binding(
                    get: { draft.projectID },
                    set: { draft.projectID = $0 }
                )) {
                    Text("Outside of Project").tag(Optional<UUID>.none)
                    ForEach(appState.preferences.projects) { proj in
                        Text(proj.name).tag(Optional(proj.id))
                    }
                }
                Toggle("Pin Virtual Machine in Sidebar & Control Center", isOn: $draft.isPinned)
                if let provider = draft.importedFromProvider {
                    HStack {
                        Text("Imported From")
                            .foregroundStyle(AkronBrand.subtitleSlate)
                        Spacer()
                        Text(provider)
                    }
                    .font(.caption)
                }
                TextField("Notes", text: $draft.notes, axis: .vertical)
                    .lineLimit(3...6)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text("Bundle ID: \(draft.id.uuidString)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(AkronBrand.subtitleSlate)
                        .lineLimit(1)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(draft.id.uuidString, forType: .string)
                        statusMessage = "Copied Bundle ID."
                    }
                    .controlSize(.small)
                }
                HStack {
                    Text("Path: \(record.bundleURL.path)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(AkronBrand.subtitleSlate)
                        .lineLimit(1)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(record.bundleURL.path, forType: .string)
                        statusMessage = "Copied Bundle Path."
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var cpuMemoryTab: some View {
        Group {
            CarbonSectionCard("Processor (Apple Silicon vCPUs)") {
                HStack {
                    Text("CPU Cores: \(draft.cpuCount)")
                        .font(.headline)
                    Spacer()
                    Text("Host: \(appState.hostCapabilities.cpuCount) cores (recommended ≤ \(appState.hostCapabilities.recommendedMaxVMCPU))")
                        .font(.caption)
                        .foregroundStyle(AkronBrand.subtitleSlate)
                }
                Slider(
                    value: Binding(get: { Double(draft.cpuCount) }, set: { draft.cpuCount = Int($0.rounded()) }),
                    in: Double(appState.hostCapabilities.minVMCPU)...Double(max(appState.hostCapabilities.minVMCPU, appState.hostCapabilities.maxVMCPU)),
                    step: 1
                )
                HStack(spacing: 8) {
                    ForEach([1, 2, 4, 6, 8, 10].filter { $0 <= appState.hostCapabilities.maxVMCPU }, id: \.self) { c in
                        Button("\(c) vCPU") { draft.cpuCount = c }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    Spacer()
                    Stepper("", value: $draft.cpuCount, in: appState.hostCapabilities.minVMCPU...max(1, appState.hostCapabilities.maxVMCPU))
                        .labelsHidden()
                }
                if appState.hostCapabilities.nestedVirtualizationSupported {
                    Toggle("Enable Nested Virtualization", isOn: $draft.enableNestedVirtualization)
                }
            }

            CarbonSectionCard("Memory (Unified RAM — Granular MB)") {
                HStack {
                    Text("Allocated RAM: \(draft.formattedMemory)")
                        .font(.headline)
                    Spacer()
                    Text("Host: \(appState.hostCapabilities.memoryGB) GB")
                        .font(.caption)
                        .foregroundStyle(AkronBrand.subtitleSlate)
                }
                Slider(
                    value: Binding(get: { Double(draft.memoryMB) }, set: { draft.memoryMB = max(appState.hostCapabilities.minVMMemoryMB, (Int($0) / 512) * 512) }),
                    in: Double(appState.hostCapabilities.minVMMemoryMB)...Double(max(appState.hostCapabilities.minVMMemoryMB, appState.hostCapabilities.maxVMMemoryMB)),
                    step: 512
                )
                GeometryReader { geo in
                    let total = Double(max(1, appState.hostCapabilities.memoryMB))
                    let guestRatio = min(1.0, Double(draft.memoryMB) / total)
                    let isOverRecommended = draft.memoryMB > appState.hostCapabilities.recommendedMaxVMMemoryMB
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.12))
                        RoundedRectangle(cornerRadius: 5)
                            .fill(isOverRecommended ? Color.orange : accent)
                            .frame(width: geo.size.width * guestRatio)
                    }
                }
                .frame(height: 10)
                HStack(spacing: 6) {
                    ForEach([1024, 2048, 4096, 6144, 8192, 12288, 16384].filter { $0 <= appState.hostCapabilities.maxVMMemoryMB }, id: \.self) { mb in
                        Button("\(mb / 1024) GB") { draft.memoryMB = mb }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                Toggle("Enable VirtIO Memory Ballooning", isOn: $draft.enableMemoryBalloon)
            }
        }
        .disabled(isRunning)
    }

    private var displayPeripheralsTab: some View {
        Group {
            CarbonSectionCard("Apple Metal Display & 3D GPU Acceleration") {
                Picker("3D / Graphics Acceleration", selection: $draft.gpuAccelerationMode) {
                    ForEach(GPUAccelerationMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .disabled(isRunning)

                Toggle("Automatically Resize Display to Window", isOn: $draft.display.autoResize)

                HStack {
                    Text("Resolution:")
                    Menu("\(String(draft.display.width))×\(String(draft.display.height))") {
                        ForEach(DisplayConfig.presets, id: \.label) { preset in
                            Button(preset.label) {
                                draft.display.width = preset.width
                                draft.display.height = preset.height
                            }
                        }
                    }
                    Spacer()
                    Picker("DPI", selection: $draft.display.pixelsPerInch) {
                        Text("Retina HiDPI (144 PPI)").tag(144)
                        Text("Standard 1x (72 PPI)").tag(72)
                    }
                    .frame(width: 220)
                }

                Divider().overlay(Color.white.opacity(0.08))

                HStack(spacing: 10) {
                    if draft.osFamily.isLinux {
                        Button("Mount Linux Guest Tools, 3D Mesa & Rosetta 2") {
                            Task {
                                if let ctrl = controller {
                                    _ = try? await ctrl.prepareAndMountLinuxGuestTools()
                                    statusMessage = "Mounted AKRONLINUX ISO (install-akron-linux-tools.sh)."
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(accent)
                        .controlSize(.small)
                    } else {
                        Button("Install / Update Guest Tools v\(CoherenceProtocol.currentGuestAgentVersion)") {
                            Task {
                                if let ctrl = controller {
                                    _ = try? await ctrl.prepareAndMountGuestTools(downloadManager: appState.downloadManager)
                                    statusMessage = "Mounted akron-guest-tools.iso v\(CoherenceProtocol.currentGuestAgentVersion)."
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(accent)
                        .controlSize(.small)

                        Button("Launch High-FPS Native RDP (.rdp)") {
                            if let ctrl = controller, let rdp = try? ctrl.launchHighFPSRDPSession() {
                                NSWorkspace.shared.open(rdp)
                                statusMessage = "Generated RemoteFX H.264 60fps session \(rdp.lastPathComponent)."
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(AkronBrand.emeraldBright)
                        .controlSize(.small)
                    }
                }
            }

            CarbonSectionCard("Live Physical USB 3.0 Passthrough (`usb-host`)") {
                HStack {
                    Text("Attach physical USB Wi-Fi adapters, SDRs, YubiKeys, or storage directly to this VM.")
                        .font(.caption)
                        .foregroundStyle(AkronBrand.subtitleSlate)
                    Spacer()
                    Button("Refresh USB") {
                        connectedUSB = USBDeviceManager.listConnectedDevices()
                    }
                    .controlSize(.small)
                }

                if connectedUSB.isEmpty {
                    Text("No external physical USB devices currently plugged in.")
                        .font(.caption)
                        .foregroundStyle(AkronBrand.subtitleSlate)
                } else {
                    ForEach(connectedUSB) { dev in
                        let isSaved = draft.usbPassthroughDevices.contains(where: { $0.vendorID == dev.vendorID && $0.productID == dev.productID })
                        HStack {
                            Image(systemName: "cable.connector")
                                .foregroundStyle(AkronBrand.emeraldBright)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dev.displayTitle)
                                    .font(.subheadline.weight(.medium))
                                Text("\(dev.vidPidHex)\(dev.speed.map { " • \($0)" } ?? "")")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(AkronBrand.subtitleSlate)
                            }
                            Spacer()
                            if isRunning {
                                Button("Hot-Toggle") {
                                    controller?.toggleRuntimeUSBDevice(dev)
                                }
                                .controlSize(.small)
                            } else {
                                Toggle("Auto-Attach", isOn: Binding(
                                    get: { isSaved },
                                    set: { on in
                                        if on {
                                            if !isSaved { draft.usbPassthroughDevices.append(dev.asFilter()) }
                                        } else {
                                            draft.usbPassthroughDevices.removeAll { $0.vendorID == dev.vendorID && $0.productID == dev.productID }
                                        }
                                    }
                                ))
                                .toggleStyle(.switch)
                            }
                        }
                    }
                }
            }

            CarbonSectionCard("Audio, Camera & Peripherals") {
                Toggle("Share Mac FaceTime / Continuity Camera with Guest", isOn: $draft.enableCamera)
                if draft.enableCamera {
                    HStack {
                        Picker("Host Camera Source", selection: Binding(
                            get: { draft.preferredCameraUniqueID ?? "" },
                            set: { draft.preferredCameraUniqueID = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("Auto (Built-in Mac Camera)").tag("")
                            ForEach(hostCameras) { cam in
                                Text(cam.localizedName).tag(cam.uniqueID)
                            }
                        }
                        Button("Refresh") {
                            hostCameras = MacCameraUSBIPServer.availableCameras()
                        }
                        .controlSize(.small)
                    }
                }
                Divider().overlay(Color.white.opacity(0.08))
                Toggle("Enable Audio Output (CoreAudio Speakers)", isOn: $draft.enableAudioOutput)
                Toggle("Enable Audio Input (Microphone)", isOn: $draft.enableAudioInput)
                Toggle("Enable USB 3.0 XHCI Controller", isOn: $draft.enableUSBController)
                Toggle("Capture Serial Console Log (console.log)", isOn: $draft.enableSerialConsole)
            }
            .disabled(isRunning)
        }
    }

    private var storageTab: some View {
        Group {
            CarbonSectionCard("Hardware TPM 2.0 Security Chip (`swtpm`)") {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle("Enable Hardware TPM 2.0 Module", isOn: $draft.enableTPM2)
                        Text(QEMUHVFBackend.isSwtpmInstalled ? "Uses live swtpm socket daemon for Windows 11 Update, BitLocker & Windows Hello." : "swtpm binary missing — install via `brew install swtpm`.")
                            .font(.caption)
                            .foregroundStyle(QEMUHVFBackend.isSwtpmInstalled ? AkronBrand.emeraldBright : .orange)
                    }
                    Spacer()
                }
            }
            .disabled(isRunning)

            CarbonSectionCard("Primary Virtual Disk & Bus") {
                HStack {
                    Text("Current Size: \(latestRecord.config.diskSizeGB) GB")
                    Spacer()
                    Text("\(formatByteCount(latestRecord.actualDiskBytes)) allocated on APFS")
                        .foregroundStyle(AkronBrand.emeraldBright)
                }
                .font(.caption)

                Picker("Controller Bus", selection: $draft.storageBus) {
                    ForEach(StorageBus.allCases) { bus in
                        Text(bus.displayName).tag(bus)
                    }
                }
                Picker("Host Cache Mode", selection: $draft.diskCacheMode) {
                    ForEach(DiskCacheMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                Picker("Sync Mode", selection: $draft.diskSyncMode) {
                    ForEach(DiskSyncMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                HStack {
                    Stepper("Expand Disk To: \(newDiskSizeGB) GB", value: $newDiskSizeGB, in: latestRecord.config.diskSizeGB...4096, step: 8)
                    Button("Apply Resize") {
                        appState.resizeDisk(for: latestRecord, newSizeGB: newDiskSizeGB)
                        draft.diskSizeGB = newDiskSizeGB
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .controlSize(.small)
                    .disabled(newDiskSizeGB <= latestRecord.config.diskSizeGB || isRunning)
                }
            }
            .disabled(isRunning)

            CarbonSectionCard("Optical Media & UEFI Firmware") {
                HStack {
                    TextField("Primary Installer ISO", text: Binding(
                        get: { draft.isoPath ?? "" },
                        set: { draft.isoPath = $0.isEmpty ? nil : $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    Button("Browse...") {
                        if let url = AppState.pickFile(title: "Choose ISO", allowedExtensions: ["iso", "img"]) {
                            draft.isoPath = url.path
                        }
                    }
                    if draft.isoPath != nil { Button("Eject") { draft.isoPath = nil } }
                }

                HStack {
                    TextField("Secondary / Guest Tools ISO", text: Binding(
                        get: { draft.additionalISOPath ?? "" },
                        set: { draft.additionalISOPath = $0.isEmpty ? nil : $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    Button("Browse...") {
                        if let url = AppState.pickFile(title: "Choose Secondary ISO", allowedExtensions: ["iso", "img"]) {
                            draft.additionalISOPath = url.path
                        }
                    }
                    if draft.additionalISOPath != nil { Button("Eject") { draft.additionalISOPath = nil } }
                }

                Button("Reset UEFI NVRAM (Re-scan Boot Media)") {
                    try? appState.controller(for: latestRecord).resetEFINVRAM()
                    statusMessage = "UEFI NVRAM reset cleanly."
                }
                .controlSize(.small)
            }
            .disabled(isRunning)
        }
    }

    private var networkSharingTab: some View {
        Group {
            CarbonSectionCard("Networking & MAC Address") {
                Picker("Network Mode", selection: $networkChoice) {
                    Text("Shared Network (NAT — Default)").tag("nat")
                    Text("Bridged").tag("bridged")
                    Text("Disconnected").tag("none")
                }
                if networkChoice == "bridged" {
                    Picker("Host Interface", selection: $bridgedInterfaceID) {
                        Text("Automatic").tag("")
                        ForEach(appState.hostCapabilities.bridgedInterfaceIDs, id: \.self) { iface in
                            Text(iface).tag(iface)
                        }
                    }
                }
                HStack {
                    TextField("MAC Address", text: $draft.macAddress)
                        .textFieldStyle(.roundedBorder)
                    Button("Randomize") {
                        draft.macAddress = VMConfig.generateLocallyAdministeredMAC()
                    }
                }
            }
            .disabled(isRunning)

            CarbonSectionCard("NAT Port Forwarding") {
                ForEach(draft.portForwards) { rule in
                    HStack {
                        Text(rule.name).font(.subheadline.weight(.medium))
                        Spacer()
                        Text(verbatim: "\(rule.proto.uppercased()) localhost:\(rule.hostPort) → guest:\(rule.guestPort)")
                            .font(.caption.monospaced())
                            .foregroundStyle(AkronBrand.emeraldBright)
                        Button(role: .destructive) {
                            draft.portForwards.removeAll { $0.id == rule.id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack(spacing: 6) {
                    TextField("Label", text: $newPFName).textFieldStyle(.roundedBorder).frame(width: 90)
                    Picker("", selection: $newPFProto) {
                        Text("TCP").tag("tcp")
                        Text("UDP").tag("udp")
                    }
                    .labelsHidden()
                    .frame(width: 70)
                    TextField("Host", text: $newPFHostPort).textFieldStyle(.roundedBorder).frame(width: 70)
                    Text("→")
                    TextField("Guest", text: $newPFGuestPort).textFieldStyle(.roundedBorder).frame(width: 70)
                    Button("Add Rule") {
                        if let hp = Int(newPFHostPort), let gp = Int(newPFGuestPort) {
                            let label = newPFName.trimmingCharacters(in: .whitespacesAndNewlines)
                            draft.portForwards.append(
                                PortForwardRule(name: label.isEmpty ? "Port \(hp)" : label, proto: newPFProto, hostPort: hp, guestPort: gp)
                            )
                            newPFName = ""; newPFHostPort = ""; newPFGuestPort = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .controlSize(.small)
                }
            }

            CarbonSectionCard("Shared Folders, Clipboard & Rosetta 2") {
                Toggle("Share Mac User Folders ('Mac Files' Desktop & Z: Drive)", isOn: $draft.enableMacFilesSharing)
                Text("Automatically exposes Home, Desktop, Downloads, Documents, Pictures, Music, Movies, and iCloud Drive inside Windows 11 & Linux without needing Samba or Parallels.")
                    .font(.caption2)
                    .foregroundStyle(AkronBrand.subtitleSlate)
                Toggle("Share Clipboard with Host (SPICE / VNC)", isOn: $draft.enableClipboardSharing)
                if draft.osFamily.supportsRosetta {
                    Toggle("Expose Rosetta 2 Directory Share (x86_64 binaries)", isOn: $draft.enableRosetta)
                }
                ForEach($draft.sharedFolders) { $folder in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(folder.name).font(.subheadline.weight(.medium))
                            Text(folder.hostPath).font(.caption2.monospaced()).foregroundStyle(AkronBrand.subtitleSlate)
                        }
                        Spacer()
                        Toggle("Read Only", isOn: $folder.readOnly)
                        Button(role: .destructive) {
                            draft.sharedFolders.removeAll { $0.id == folder.id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button("Add Shared Folder...") {
                    if let dir = AppState.pickDirectory(title: "Choose Host Folder to Share") {
                        draft.sharedFolders.append(SharedFolderConfig(hostPath: dir.path, name: dir.lastPathComponent, readOnly: false))
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private var snapshotsTab: some View {
        CarbonSectionCard("APFS Copy-on-Write Snapshots (Always Enabled)") {
            HStack {
                TextField("Snapshot name (e.g. Clean Win11)", text: $newSnapshotName)
                    .textFieldStyle(.roundedBorder)
                TextField("Optional notes", text: $newSnapshotNotes)
                    .textFieldStyle(.roundedBorder)
                Button(isRunning ? "Create Live Snapshot" : "Create Snapshot") {
                    let name = newSnapshotName.trimmingCharacters(in: .whitespacesAndNewlines)
                    appState.createSnapshot(
                        for: latestRecord,
                        name: name.isEmpty ? "Snapshot \(latestRecord.config.snapshots.count + 1)" : name,
                        notes: newSnapshotNotes
                    )
                    newSnapshotName = ""
                    newSnapshotNotes = ""
                    statusMessage = "APFS CoW snapshot saved."
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
            }

            if latestRecord.config.snapshots.isEmpty {
                Text("No snapshots yet. Snapshots clone disk.img, NVRAM, and TPM state nearly instantaneously on APFS.")
                    .font(.caption)
                    .foregroundStyle(AkronBrand.subtitleSlate)
                    .padding(.vertical, 12)
            } else {
                ForEach(latestRecord.config.snapshots) { snap in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snap.name).font(.subheadline.weight(.semibold))
                            Text("\(snap.createdAt.formatted(date: .abbreviated, time: .shortened)) • \(formatByteCount(snap.sizeBytes))")
                                .font(.caption2)
                                .foregroundStyle(AkronBrand.subtitleSlate)
                        }
                        Spacer()
                        Button("Restore") {
                            appState.restoreSnapshot(for: latestRecord, snapshotID: snap.id)
                        }
                        .disabled(isRunning)
                        .controlSize(.small)

                        Button("Delete", role: .destructive) {
                            appState.deleteSnapshot(for: latestRecord, snapshotID: snap.id)
                        }
                        .disabled(isRunning)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private func syncNetworkMode() {
        switch networkChoice {
        case "bridged":
            draft.networkMode = .bridged(interfaceIdentifier: bridgedInterfaceID.isEmpty ? nil : bridgedInterfaceID)
        case "none":
            draft.networkMode = .none
        default:
            draft.networkMode = .nat
        }
    }
}
