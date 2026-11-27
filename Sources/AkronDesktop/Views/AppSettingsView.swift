import AppKit
import AVFoundation
import Metal
import SwiftUI
import WebKit
import AkronCore

/// Two-column Antigravity-style Application Settings (`⌘,`) rendered in
/// Glossy Emerald-Green Carbon-Fiber.
struct AppSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var shortcutSearch: String = ""
    @State private var editingShortcutKey: String?
    @State private var newShortcutValue: String = ""

    @State private var newProjectName: String = ""
    @State private var newProjectColor: String = "#10B981"
    @State private var newProjectFolder: String = ""
    @State private var showStorageBreakdown: Bool = true

    @State private var mirrorSourcePrefix: String = ""
    @State private var mirrorTargetPrefix: String = ""
    @State private var cacheClearedNotice: String?

    @State private var feedbackCategory: FeedbackCategory = .bugReport
    @State private var feedbackSummary: String = ""
    @State private var feedbackSteps: String = ""
    @State private var diagnosticZipURL: URL?
    @State private var feedbackNotice: String?

    @State private var cliStatusNotice: String?
    @State private var mcpStatusNotice: String?

    private var accent: Color {
        AkronBrand.accentColor(hex: appState.preferences.accentThemeHex)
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
        .frame(width: 940, height: 640)
        .preferredColorScheme(.dark)
    }

    private var leftSidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                AkronBrandMarkView(size: 32, withTile: true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Akron Settings")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                    Text("CARBON EDITION")
                        .font(.system(size: 9, weight: .bold))
                        .tracking(1.6)
                        .foregroundStyle(AkronBrand.emeraldBright)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)
            .padding(.bottom, 10)

            ForEach(AppSettingsTab.allCases) { tab in
                let selected = appState.appSettingsTab == tab
                Button {
                    appState.appSettingsTab = tab
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 18)
                            .foregroundStyle(selected ? AkronBrand.emeraldBright : AkronBrand.subtitleSlate)
                        Text(tab.title)
                            .font(.callout.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? .white : .white.opacity(0.8))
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

            VStack(alignment: .leading, spacing: 4) {
                Text("Akron Desktop v1.0.0")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.7))
                Text("\(appState.hostCapabilities.cpuCount) Cores • \(appState.hostCapabilities.memoryGB) GB RAM")
                    .font(.caption2)
                    .foregroundStyle(AkronBrand.subtitleSlate)
            }
            .padding(14)
        }
        .frame(width: 228)
        .background(Color.black.opacity(0.28))
    }

    private var rightContentPane: some View {
        VStack(spacing: 0) {
            HStack {
                Label(appState.appSettingsTab.title, systemImage: appState.appSettingsTab.icon)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)

            Divider().overlay(Color.white.opacity(0.08))

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch appState.appSettingsTab {
                    case .general: generalTab
                    case .application: applicationTab
                    case .appearance: appearanceTab
                    case .shortcuts: shortcutsTab
                    case .permissionsResources: permissionsResourcesTab
                    case .browserDownloads: browserDownloadsTab
                    case .projects: projectsTab
                    case .feedback: feedbackTab
                    }
                }
                .padding(24)
            }
        }
    }

    // MARK: - Tab 1: General

    private var generalTab: some View {
        Group {
            settingsCard("Virtual Machine Storage") {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Default VM Bundle Directory")
                            .font(.subheadline.weight(.medium))
                        Text(appState.preferences.defaultVMDirectory)
                            .font(.caption.monospaced())
                            .foregroundStyle(AkronBrand.subtitleSlate)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button("Choose...") {
                        if let dir = AppState.pickDirectory(title: "Default VM Bundle Folder") {
                            appState.preferences.defaultVMDirectory = dir.path
                        }
                    }
                    .controlSize(.small)
                }

                Toggle("Confirm before Force Power Off", isOn: $appState.preferences.confirmBeforeForceOff)
                Toggle("Auto-snapshot before risky changes", isOn: $appState.preferences.autoSnapshotBeforeChanges)
            }

            settingsCard("Akron Coherence Mode (⌃⌘C)") {
                Toggle("Hide Windows taskbar automatically during Coherence", isOn: $appState.preferences.coherenceHideTaskbar)
                Toggle("Auto-enter Coherence on Windows boot (Off by default)", isOn: $appState.preferences.coherenceAutoEnterOnBoot)
                Text("VMs always boot in normal Console mode by default. Enable Coherence manually anytime via the Coherence button or ⌃⌘C.")
                    .font(.caption2)
                    .foregroundStyle(AkronBrand.subtitleSlate)
                Toggle("Show 2-step Coherence welcome guide when entering Coherence", isOn: $appState.preferences.showCoherenceOnboarding)

                HStack {
                    Spacer()
                    Button("Preview Coherence Guide") {
                        appState.coherenceManager.presentOnboardingGuide(appState: appState)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Tab 2: Application

    private var applicationTab: some View {
        Group {
            settingsCard("Power & Menu Bar Integration") {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Prevent Mac idle sleep while active")
                            .font(.subheadline.weight(.medium))
                        Text(SleepAssertionManager.shared.isPreventingSleep ? "IOKit IOPMAssertion active (preventing idle sleep)" : "System sleep allowed normally")
                            .font(.caption)
                            .foregroundStyle(SleepAssertionManager.shared.isPreventingSleep ? AkronBrand.emeraldBright : AkronBrand.subtitleSlate)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.preferences.preventMacSleep)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Keep Akron in macOS Menu Bar")
                            .font(.subheadline.weight(.medium))
                        Text("Exposes quick VM controls, Coherence toggle, and Guest Apps launcher")
                            .font(.caption)
                            .foregroundStyle(AkronBrand.subtitleSlate)
                    }
                    Spacer()
                    Toggle("", isOn: $appState.preferences.keepInMenuBar)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Notifications")
                            .font(.subheadline.weight(.medium))
                        Text("Provisioning completion, snapshot alerts, and crash notifications")
                            .font(.caption)
                            .foregroundStyle(AkronBrand.subtitleSlate)
                    }
                    Spacer()
                    Button("Open System Notification Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
            }

            settingsCard("Remote Control & CLI (`akronctl`)") {
                Toggle("Enable external automation & `akronctl` remote control", isOn: $appState.preferences.enableCLIRemoteControl)

                let cliPath = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/akronctl").path
                HStack {
                    Text(cliPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(AkronBrand.subtitleSlate)
                        .lineLimit(1)
                    Spacer()
                    Button("Copy CLI Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cliPath, forType: .string)
                        cliStatusNotice = "Copied `akronctl` path to clipboard."
                    }
                    .controlSize(.small)
                }

                if let cliStatusNotice {
                    Text(cliStatusNotice)
                        .font(.caption)
                        .foregroundStyle(AkronBrand.emeraldBright)
                }
            }

            settingsCard("MCP Agent Control Server (`akronctl mcp-serve`)") {
                Text("Expose Windows 11, Kali Linux, and Ubuntu VMs via standard MCP JSON-RPC 2.0 (vm_exec, vm_screenshot, vm_gui_input, vm_windows, vm_snapshot).")
                    .font(.caption)
                    .foregroundStyle(AkronBrand.subtitleSlate)

                ScrollView(.horizontal, showsIndicators: false) {
                    Text(appState.generateMCPClientConfigJSON())
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(AkronBrand.emeraldBright)
                        .padding(10)
                        .textSelection(.enabled)
                }
                .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(accent.opacity(0.2)))

                HStack(spacing: 10) {
                    Button("Copy MCP Config") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(appState.generateMCPClientConfigJSON(), forType: .string)
                        mcpStatusNotice = "Copied MCP stdio server config JSON to clipboard."
                    }
                    .controlSize(.small)

                    Button("Register in Antigravity / Claude / Akron Code") {
                        mcpStatusNotice = appState.registerMCPForClients()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .controlSize(.small)
                }

                if let mcpStatusNotice {
                    Text(mcpStatusNotice)
                        .font(.caption)
                        .foregroundStyle(AkronBrand.emeraldBright)
                }
            }

            settingsCard("OTA Software Updates & Runtime") {
                Toggle("Check for updates automatically on launch (GitHub Releases / Appcast)", isOn: $appState.preferences.autoCheckForUpdates)
                Toggle("Automatically update Guest Tools when older agent detected", isOn: $appState.preferences.autoUpdateGuestTools)
                HStack {
                    Text("GitHub Repo")
                        .font(.caption)
                        .foregroundStyle(AkronBrand.subtitleSlate)
                    TextField("owner/repo", text: $appState.preferences.githubReleaseRepo)
                        .textFieldStyle(.roundedBorder)
                    Button("Check for Updates...") {
                        appState.showUpdateSheet = true
                    }
                    .buttonStyle(.bordered)
                    .tint(accent)
                    .controlSize(.small)
                }
                HStack {
                    Text("App Version")
                    Spacer()
                    Text("v\(appState.autoUpdater.currentVersionString) (Apple Silicon arm64)")
                        .foregroundStyle(AkronBrand.emeraldBright)
                }
                .font(.subheadline)
            }
        }
    }

    // MARK: - Tab 3: Appearance

    private var appearanceTab: some View {
        Group {
            settingsCard("Glossy Carbon-Fiber Surface") {
                Picker("Clearcoat & Weave Finish", selection: $appState.preferences.carbonGlossPreset) {
                    ForEach(CarbonGlossPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .pickerStyle(.radioGroup)

                Picker("VM List Card Density", selection: $appState.preferences.cardDensity) {
                    ForEach(CardDensityPreset.allCases) { d in
                        Text(d.displayName).tag(d)
                    }
                }
                .pickerStyle(.segmented)
            }

            settingsCard("Accent Glow Color") {
                let swatches: [(String, UInt32)] = [
                    ("Emerald", 0x10B981),
                    ("Mint", 0x34D399),
                    ("Teal", 0x14B8A6),
                    ("Cyan", 0x06B6D4),
                    ("Gold", 0xF59E0B)
                ]
                HStack(spacing: 14) {
                    ForEach(swatches, id: \.1) { name, hex in
                        Button {
                            appState.preferences.accentThemeHex = hex
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(AkronBrand.accentColor(hex: hex))
                                    .frame(width: 14, height: 14)
                                Text(name)
                                    .font(.caption.weight(.semibold))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(appState.preferences.accentThemeHex == hex ? 0.14 : 0.05), in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(
                                    appState.preferences.accentThemeHex == hex ? AkronBrand.accentColor(hex: hex) : Color.clear,
                                    lineWidth: 1.2
                                )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Tab 4: Shortcuts

    private var shortcutsTab: some View {
        let items: [(key: String, title: String, desc: String)] = [
            ("coherence", "Enter / Exit Coherence Mode", "Toggle seamless floating Windows/Linux app windows"),
            ("snapWindow", "Snap Console Window", "Fit macOS window cleanly to guest resolution (zero black bars)"),
            ("screenshot", "Save Guest Screenshot to Desktop", "Capture instantaneous PNG screenshot"),
            ("liveSnapshot", "Create Instant APFS Snapshot", "Snapshot running or stopped VM disk via APFS CoW"),
            ("typeClipboard", "Type Host Clipboard as Keystrokes", "Send clipboard text into login screens & prompts"),
            ("telemetryHUD", "Toggle Live Telemetry HUD", "Show/hide CPU, RAM, and FPS corner pill")
        ].filter {
            shortcutSearch.isEmpty ||
            $0.title.localizedCaseInsensitiveContains(shortcutSearch) ||
            $0.desc.localizedCaseInsensitiveContains(shortcutSearch)
        }

        return settingsCard("Keyboard Shortcuts") {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(AkronBrand.subtitleSlate)
                TextField("Search shortcuts...", text: $shortcutSearch)
                    .textFieldStyle(.plain)
                Spacer()
                Button("Reset Defaults") {
                    appState.preferences.shortcutOverrides = AppPreferences.defaultShortcutOverrides
                }
                .controlSize(.small)
            }
            .padding(8)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            ForEach(items, id: \.key) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.subheadline.weight(.medium))
                        Text(item.desc)
                            .font(.caption)
                            .foregroundStyle(AkronBrand.subtitleSlate)
                    }
                    Spacer()
                    if editingShortcutKey == item.key {
                        TextField("e.g. ⌃⌘C", text: $newShortcutValue)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                        Button("Save") {
                            let val = newShortcutValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !val.isEmpty {
                                appState.preferences.shortcutOverrides[item.key] = val
                            }
                            editingShortcutKey = nil
                        }
                        .controlSize(.small)
                    } else {
                        let current = appState.preferences.shortcutOverrides[item.key] ?? "—"
                        Button(current) {
                            editingShortcutKey = item.key
                            newShortcutValue = current
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Tab 5: Permissions & Resource Limits

    private var permissionsResourcesTab: some View {
        let activeVMs = appState.vms.filter { appState.controllers[$0.id]?.runtimeState.isActive == true }
        let usedCores = activeVMs.reduce(0) { $0 + $1.config.cpuCount }
        let usedRAM = activeVMs.reduce(0) { $0 + $1.config.memoryMB }
        let usedDiskBytes = appState.vms.reduce(UInt64(0)) { $0 + $1.actualDiskBytes }
        let usedDiskGB = Double(usedDiskBytes) / (1024 * 1024 * 1024)

        let cpuLimit = max(1, appState.preferences.cpuGuardrailCores)
        let ramLimit = max(1024, appState.preferences.ramGuardrailMB)
        let diskLimit = max(16, appState.preferences.diskGuardrailGB)

        let cpuRemainFrac = max(0, Double(cpuLimit - usedCores) / Double(cpuLimit))
        let ramRemainFrac = max(0, Double(ramLimit - usedRAM) / Double(ramLimit))
        let diskRemainFrac = max(0, (Double(diskLimit) - usedDiskGB) / Double(diskLimit))

        let hasQEMU = (try? QEMUHVFBackend.locateQEMUBinary()) != nil
        let hasFirmware = (try? QEMUHVFBackend.locateFirmware()) != nil
        let hasSwtpm = QEMUHVFBackend.isSwtpmInstalled
        let hasMetal = MTLCreateSystemDefaultDevice() != nil
        let camStatus = MacCameraUSBIPServer.authorizationStatus()
        let micStatus = MacCameraUSBIPServer.microphoneAuthorizationStatus()
        let hasSamba = QEMUHVFBackend.isSambaInstalled

        return Group {
            settingsCard("Host Guardrail Capacity (% Remaining)") {
                HStack(spacing: 14) {
                    CircularRemainingRingView(
                        title: "CPU Allocation",
                        subtitle: "\(usedCores) / \(cpuLimit) cores",
                        remainingFraction: cpuRemainFrac,
                        valueLabel: "\(max(0, cpuLimit - usedCores)) cores free",
                        accent: accent
                    )
                    CircularRemainingRingView(
                        title: "Memory Budget",
                        subtitle: "\(usedRAM) / \(ramLimit) MB",
                        remainingFraction: ramRemainFrac,
                        valueLabel: "\(max(0, ramLimit - usedRAM)) MB free",
                        accent: accent
                    )
                    CircularRemainingRingView(
                        title: "Bundle Storage",
                        subtitle: String(format: "%.1f / %d GB", usedDiskGB, diskLimit),
                        remainingFraction: diskRemainFrac,
                        valueLabel: String(format: "%.1f GB free", max(0, Double(diskLimit) - usedDiskGB)),
                        accent: accent
                    )
                }

                Stepper("CPU Guardrail Ceiling: \(appState.preferences.cpuGuardrailCores) cores", value: $appState.preferences.cpuGuardrailCores, in: 1...max(1, appState.hostCapabilities.cpuCount))
                Stepper("RAM Guardrail Ceiling: \(appState.preferences.ramGuardrailMB) MB", value: $appState.preferences.ramGuardrailMB, in: 2048...max(4096, appState.hostCapabilities.memoryMB), step: 1024)
                Stepper("Bundle Disk Alert Ceiling: \(appState.preferences.diskGuardrailGB) GB", value: $appState.preferences.diskGuardrailGB, in: 32...2048, step: 32)
            }

            settingsCard("Runtime & System Permissions") {
                permissionRow("Apple Metal 120 Hz Display Engine", ok: hasMetal, detail: hasMetal ? "MTKView + Shared Memory GPU Ready" : "CoreGraphics fallback")
                permissionRow("Apple Hypervisor.framework", ok: true, detail: "\(appState.hostCapabilities.cpuCount) Apple Silicon cores ready")
                permissionRow("QEMU Apple HVF Engine", ok: hasQEMU, detail: hasQEMU ? "qemu-system-aarch64 located" : "Install via `brew install qemu`")
                permissionRow("Hardware TPM 2.0 (swtpm)", ok: hasSwtpm, detail: hasSwtpm ? "swtpm TPM 2.0 ready for Windows 11" : "Install via `brew install swtpm`")
                permissionRow("EDK2 ARM64 UEFI Firmware", ok: hasFirmware, detail: hasFirmware ? "edk2-aarch64-code.fd ready" : "Firmware not found")
                permissionRow("Rosetta 2 Linux Translation", ok: appState.hostCapabilities.rosettaInstalled, detail: appState.hostCapabilities.rosettaInstalled ? "Ready for x86_64 binaries" : "Optional")
                HStack {
                    permissionRow("Host Camera Sharing (FaceTime / iPhone)", ok: camStatus == .authorized, detail: camStatus == .authorized ? "Authorized for UVC USB/IP bridge" : "Click Grant Access to enable live webcam")
                    if camStatus != .authorized {
                        Button("Grant Access") {
                            Task {
                                let granted = await MacCameraUSBIPServer.requestCameraPermissionIfNeeded()
                                if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                        .controlSize(.small)
                    }
                }
                HStack {
                    permissionRow("Host Microphone Input (hda-micro)", ok: micStatus == .authorized, detail: micStatus == .authorized ? "Authorized for duplex speaker & mic" : "Grant mic access for Windows audio input")
                    if micStatus != .authorized {
                        Button("Grant Access") {
                            Task {
                                let granted = await MacCameraUSBIPServer.requestMicrophonePermissionIfNeeded()
                                if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                        .controlSize(.small)
                    }
                }
                permissionRow("Samba SMB Folder Sharing", ok: hasSamba, detail: hasSamba ? "SMB share \\\\10.0.2.4\\qemu active" : "USB FAT fallback active")
            }
        }
    }

    private func permissionRow(_ name: String, ok: Bool, detail: String) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? AkronBrand.emeraldBright : .orange)
            Text(name)
                .font(.subheadline.weight(.medium))
            Spacer()
            Text(detail)
                .font(.caption)
                .foregroundStyle(AkronBrand.subtitleSlate)
        }
    }

    // MARK: - Tab 6: Browser & Downloads

    private var browserDownloadsTab: some View {
        Group {
            settingsCard("OS Portal Browser") {
                Picker("Open OS Catalog Portals In", selection: $appState.preferences.useBuiltInBrowser) {
                    Text("External Browser (Safari / Default)").tag(false)
                    Text("Built-in Akron Browser (WKWebView)").tag(true)
                }
                .pickerStyle(.radioGroup)

                HStack {
                    Spacer()
                    Button("Open Built-in Portal Browser Now") {
                        appState.builtInBrowserURL = URL(string: "https://developer.apple.com")
                    }
                    .controlSize(.small)
                }
            }

            settingsCard("ISO Downloads & Mirror Rules") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ISO Download Folder")
                            .font(.subheadline.weight(.medium))
                        Text(appState.preferences.isoDownloadDirectory)
                            .font(.caption.monospaced())
                            .foregroundStyle(AkronBrand.subtitleSlate)
                    }
                    Spacer()
                    Button("Change...") {
                        if let dir = AppState.pickDirectory(title: "Choose ISO Download Folder") {
                            appState.preferences.isoDownloadDirectory = dir.path
                        }
                    }
                    .controlSize(.small)
                    Button("Clear Temp Cache") {
                        let freed = appState.downloadManager.clearCachedDownloads(in: appState.store.imagesDirectory)
                        cacheClearedNotice = "Cleared \(formatByteCount(freed)) of temporary download files."
                    }
                    .controlSize(.small)
                }

                if let cacheClearedNotice {
                    Text(cacheClearedNotice)
                        .font(.caption)
                        .foregroundStyle(AkronBrand.emeraldBright)
                }

                Divider().overlay(Color.white.opacity(0.08))

                Text("URL Mirror Rewrite Rules")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                ForEach(Array(appState.preferences.urlMirrorRules.keys.sorted()), id: \.self) { src in
                    HStack {
                        Text("\(src) → \(appState.preferences.urlMirrorRules[src] ?? "")")
                            .font(.caption.monospaced())
                            .foregroundStyle(AkronBrand.subtitleSlate)
                        Spacer()
                        Button(role: .destructive) {
                            appState.preferences.urlMirrorRules.removeValue(forKey: src)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack(spacing: 8) {
                    TextField("Source prefix (https://...)", text: $mirrorSourcePrefix)
                        .textFieldStyle(.roundedBorder)
                    Text("→")
                    TextField("Mirror prefix (https://...)", text: $mirrorTargetPrefix)
                        .textFieldStyle(.roundedBorder)
                    Button("Add Rule") {
                        let s = mirrorSourcePrefix.trimmingCharacters(in: .whitespacesAndNewlines)
                        let t = mirrorTargetPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty && !t.isEmpty {
                            appState.preferences.urlMirrorRules[s] = t
                            mirrorSourcePrefix = ""
                            mirrorTargetPrefix = ""
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Tab 7: Projects

    private var projectsTab: some View {
        let totalAllocatedBytes = max(UInt64(1), appState.vms.reduce(UInt64(0)) { $0 + $1.actualDiskBytes })
        return Group {
            settingsCard("Storage & Memory Breakdown Bar") {
                Toggle("Show Storage & Memory Breakdown", isOn: $showStorageBreakdown)

                if showStorageBreakdown {
                    VStack(alignment: .leading, spacing: 8) {
                        GeometryReader { geo in
                            HStack(spacing: 2) {
                                ForEach(appState.vms) { rec in
                                    let frac = max(0.04, Double(rec.actualDiskBytes) / Double(totalAllocatedBytes))
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(Color(hex: rec.config.osFamily.accentHex))
                                        .frame(width: max(8, geo.size.width * frac - 2))
                                        .help("\(rec.config.name): \(formatByteCount(rec.actualDiskBytes)) • \(rec.config.formattedMemory)")
                                }
                            }
                        }
                        .frame(height: 16)
                        .clipShape(RoundedRectangle(cornerRadius: 6))

                        ForEach(appState.vms) { rec in
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(Color(hex: rec.config.osFamily.accentHex))
                                    .frame(width: 8, height: 8)
                                Text(rec.config.name)
                                    .font(.caption.weight(.medium))
                                Text("(\(appState.projectName(for: rec)))")
                                    .font(.caption2)
                                    .foregroundStyle(AkronBrand.subtitleSlate)
                                Spacer()
                                Text("\(formatByteCount(rec.actualDiskBytes)) • \(rec.config.formattedMemory)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                        }
                    }
                }
            }

            settingsCard("Workspace Projects") {
                ForEach(appState.preferences.projects) { project in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(Color(hex: project.colorHex))
                            .frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(project.name)
                                .font(.subheadline.weight(.semibold))
                            Text(project.folderPath ?? appState.preferences.defaultVMDirectory)
                                .font(.caption2.monospaced())
                                .foregroundStyle(AkronBrand.subtitleSlate)
                        }
                        Spacer()
                        Button {
                            appState.toggleProjectPin(project.id)
                        } label: {
                            Image(systemName: project.isPinned ? "pin.fill" : "pin")
                                .foregroundStyle(project.isPinned ? AkronBrand.emeraldBright : .secondary)
                        }
                        .buttonStyle(.plain)

                        Button(role: .destructive) {
                            appState.deleteProject(project.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }

                Divider().overlay(Color.white.opacity(0.08))

                HStack(spacing: 8) {
                    TextField("New project name...", text: $newProjectName)
                        .textFieldStyle(.roundedBorder)
                    TextField("Optional folder path...", text: $newProjectFolder)
                        .textFieldStyle(.roundedBorder)
                    Button("Add Project") {
                        appState.createProject(
                            name: newProjectName,
                            folderPath: newProjectFolder.isEmpty ? nil : newProjectFolder,
                            colorHex: newProjectColor
                        )
                        newProjectName = ""
                        newProjectFolder = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Tab 8: Give Feedback / Bug Report

    private var feedbackTab: some View {
        Group {
            settingsCard("Category & Reproduction Details") {
                Picker("Report Type", selection: $feedbackCategory) {
                    ForEach(FeedbackCategory.allCases) { cat in
                        Text(cat.rawValue).tag(cat)
                    }
                }
                .pickerStyle(.radioGroup)

                TextField("Summary (e.g. Coherence window sizing on Retina display)", text: $feedbackSummary)
                    .textFieldStyle(.roundedBorder)

                Text("Reproduction Steps & Expected Behavior")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                TextEditor(text: $feedbackSteps)
                    .font(.callout)
                    .frame(height: 110)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.12)))
            }

            settingsCard("Diagnostic Bundle & Submission") {
                HStack(spacing: 12) {
                    Button {
                        buildDiagnosticZip()
                    } label: {
                        Label("Attach Diagnostic Bundle (.zip)", systemImage: "doc.zipper")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)

                    if let diagnosticZipURL {
                        Text(diagnosticZipURL.lastPathComponent)
                            .font(.caption.monospaced())
                            .foregroundStyle(AkronBrand.emeraldBright)
                        Button("Reveal") {
                            NSWorkspace.shared.activateFileViewerSelecting([diagnosticZipURL])
                        }
                        .controlSize(.small)
                    }

                    Spacer()

                    Button("Copy Report Summary") {
                        let body = """
                        [\(feedbackCategory.rawValue)] \(feedbackSummary)
                        Host: \(appState.hostCapabilities.cpuCount) cores, \(appState.hostCapabilities.memoryGB) GB RAM, \(ProcessInfo.processInfo.operatingSystemVersionString)
                        VMs: \(appState.vms.count)
                        Steps:
                        \(feedbackSteps)
                        Diagnostic: \(diagnosticZipURL?.path ?? "Not generated")
                        """
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(body, forType: .string)
                        feedbackNotice = "Copied formatted report to clipboard."
                    }
                }

                if let feedbackNotice {
                    Text(feedbackNotice)
                        .font(.caption)
                        .foregroundStyle(AkronBrand.emeraldBright)
                }
            }
        }
    }

    private func buildDiagnosticZip() {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("akron_diag_\(Int(Date().timeIntervalSince1970))", isDirectory: true)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let reportText = """
        Akron Desktop Diagnostic Bundle
        Timestamp: \(Date())
        Category: \(feedbackCategory.rawValue)
        Summary: \(feedbackSummary)
        Host CPU: \(appState.hostCapabilities.cpuCount)
        Host Memory MB: \(appState.hostCapabilities.memoryMB)
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        QEMU Installed: \((try? QEMUHVFBackend.locateQEMUBinary().path) ?? "No")
        VMs (\(appState.vms.count)):
        \(appState.vms.map { "- \($0.config.name) (\($0.config.osFamily.rawValue), \($0.config.resolvedHypervisorEngine.shortLabel))" }.joined(separator: "\n"))
        Notes:
        \(feedbackSteps)
        """
        try? reportText.write(to: staging.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        for vm in appState.vms {
            let log = VMBundleStore.consoleLogURL(in: vm.bundleURL)
            if fm.fileExists(atPath: log.path) {
                try? fm.copyItem(at: log, to: staging.appendingPathComponent("\(vm.config.id.uuidString.prefix(8))-console.log"))
            }
        }

        let destZip = appState.store.rootDirectory.appendingPathComponent("akron-diagnostics-\(Int(Date().timeIntervalSince1970)).zip")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", staging.path, destZip.path]
        try? proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus == 0 {
            diagnosticZipURL = destZip
            feedbackNotice = "Created \(destZip.lastPathComponent)"
        }
    }

    private func settingsCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(AkronBrand.emeraldBright)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AkronBrand.emeraldBright.opacity(0.18), lineWidth: 1)
        )
    }
}

/// Built-in WKWebView portal browser sheet for OS downloads & documentation.
struct BuiltInWebBrowserSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CarbonFiberSurface(cornerRadius: 16) {
            VStack(spacing: 0) {
                HStack {
                    AkronBrandMarkView(size: 24, withTile: true)
                    Text(url.absoluteString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    Button("Open in Safari") {
                        NSWorkspace.shared.open(url)
                    }
                    .controlSize(.small)
                    Button("Close") {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AkronBrand.emerald)
                    .controlSize(.small)
                }
                .padding(12)

                Divider().overlay(Color.white.opacity(0.08))

                WebViewRepresentable(url: url)
            }
        }
        .frame(width: 900, height: 620)
        .preferredColorScheme(.dark)
    }
}

private struct WebViewRepresentable: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> WKWebView {
        let web = WKWebView()
        web.load(URLRequest(url: url))
        return web
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
