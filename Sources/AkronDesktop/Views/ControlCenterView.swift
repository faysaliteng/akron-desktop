import AppKit
import SwiftUI
import UniformTypeIdentifiers
import AkronCore

struct AutoUpdateBannerBar: View {
    @ObservedObject var updater: AutoUpdateManager
    let accent: Color
    let onOpenSheet: () -> Void
    let onHotRelaunch: (URL) -> Void

    var body: some View {
        switch updater.state {
        case .updateAvailable(let info):
            bannerContainer {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(AkronBrand.emeraldBright)
                Text("Update Available: \(info.title) (\(info.tagName))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button("Release Notes") { onOpenSheet() }
                    .controlSize(.mini)
                Button("Download & Verify") {
                    Task { await updater.downloadAndStageUpdate(info) }
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .controlSize(.mini)
            }
        case .downloading(_, let status):
            bannerContainer {
                ProgressView().controlSize(.small).tint(AkronBrand.emeraldBright)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.9))
                Spacer()
            }
        case .verifying:
            bannerContainer {
                ProgressView().controlSize(.small).tint(AkronBrand.emeraldBright)
                Text("Verifying GitHub Release SHA-256 & macOS code signature...")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.9))
                Spacer()
            }
        case .readyToInstall(let stagedURL, let info):
            bannerContainer {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(AkronBrand.emeraldBright)
                Text("Akron Desktop v\(info.version) downloaded & verified — ready to install")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button("Details") { onOpenSheet() }
                    .controlSize(.mini)
                Button("Install & Relaunch") { onHotRelaunch(stagedURL) }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                    .controlSize(.mini)
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func bannerContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) {
            content()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(accent.opacity(0.14))
        .overlay(alignment: .bottom) {
            Rectangle().fill(accent.opacity(0.32)).frame(height: 1)
        }
    }
}

struct ControlCenterView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var vmPendingDelete: VMRecord?
    @State private var vmPendingForceOff: VMRecord?
    @MainActor private static var didProcessLaunchCLI = false
    @State private var didHandleLaunchTarget: Bool = false
    @State private var hoveredProjectID: UUID?
    @State private var showNewProjectPopover: Bool = false
    @State private var quickProjectName: String = ""
    @State private var isDropTargeted: Bool = false

    private var accent: Color {
        AkronBrand.accentColor(hex: appState.preferences.accentThemeHex)
    }

    var body: some View {
        splitScaffold
            .toolbar { toolbarItems }
            .sheet(isPresented: $appState.showCreateWizard) {
                CreateVMWizardView(
                    initialOS: appState.preselectedOSForWizard,
                    initialISOPath: appState.preselectedISOForWizard
                )
                .environmentObject(appState)
            }
            .sheet(isPresented: $appState.showImportSheet) {
                ImportVMView()
                    .environmentObject(appState)
            }
            .sheet(isPresented: $appState.showAboutSheet) {
                AboutAkronSheet(glossPreset: appState.preferences.carbonGlossPreset, accent: accent)
            }
            .sheet(isPresented: $appState.showAppSettings) {
                AppSettingsView()
                    .environmentObject(appState)
            }
            .sheet(isPresented: $appState.showUpdateSheet) {
                UpdateSheetView()
                    .environmentObject(appState)
            }
            .sheet(item: browserSheetBinding) { wrapper in
                BuiltInWebBrowserSheet(url: wrapper.url)
            }
            .sheet(item: settingsVMBinding) { record in
                VMSettingsView(record: record)
                    .environmentObject(appState)
            }
            .onChange(of: appState.openConsoleTriggerVMID) { _, vmID in
                guard let vmID else { return }
                openWindow(id: "vm-console", value: vmID)
                appState.openConsoleTriggerVMID = nil
            }
            .onAppear {
                guard !didHandleLaunchTarget else { return }
                didHandleLaunchTarget = true
                handleLaunchArguments()
            }
    }

    private var splitScaffold: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detailContent
        }
        .preferredColorScheme(.dark)
        .tint(accent)
        .alert("Action Failed", isPresented: Binding(
            get: { appState.bannerError != nil },
            set: { if !$0 { appState.bannerError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(appState.bannerError ?? "")
        }
        .alert("Host Resource Guardrail", isPresented: Binding(
            get: { appState.guardrailWarningMessage != nil },
            set: { if !$0 { appState.guardrailWarningMessage = nil } }
        )) {
            Button("Start Anyway", role: .destructive) {
                if let pending = appState.vmPendingStartAfterGuardrail {
                    appState.vmPendingStartAfterGuardrail = nil
                    let ctrl = appState.controller(for: pending)
                    appState.startControllerWithCoherenceCheck(ctrl)
                    openWindow(id: "vm-console", value: pending.id)
                }
            }
            Button("Cancel", role: .cancel) {
                appState.vmPendingStartAfterGuardrail = nil
            }
        } message: {
            Text(appState.guardrailWarningMessage ?? "")
        }
        .confirmationDialog(
            "Force Power Off Virtual Machine?",
            isPresented: Binding(
                get: { vmPendingForceOff != nil },
                set: { if !$0 { vmPendingForceOff = nil } }
            ),
            presenting: vmPendingForceOff
        ) { record in
            Button("Force Power Off \"\(record.config.name)\"", role: .destructive) {
                appState.controller(for: record).forceStop()
                vmPendingForceOff = nil
            }
            Button("Cancel", role: .cancel) {
                vmPendingForceOff = nil
            }
        } message: { _ in
            Text("Unsaved data inside the guest OS may be lost.")
        }
        .confirmationDialog(
            "Delete Virtual Machine?",
            isPresented: Binding(
                get: { vmPendingDelete != nil },
                set: { if !$0 { vmPendingDelete = nil } }
            ),
            presenting: vmPendingDelete
        ) { record in
            Button("Delete \"\(record.config.name)\"", role: .destructive) {
                appState.deleteVM(record)
                vmPendingDelete = nil
            }
            Button("Cancel", role: .cancel) {
                vmPendingDelete = nil
            }
        } message: { record in
            Text("This permanently deletes \(record.bundleURL.lastPathComponent) and all snapshots from disk.")
        }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                ForEach(OSCatalog.entries.filter { $0.isDirectDownload }) { entry in
                    Button {
                        appState.oneClickInstall(entry: entry) { vmID in
                            openWindow(id: "vm-console", value: vmID)
                        }
                    } label: {
                        Label(entry.title, systemImage: entry.osFamily.iconName)
                    }
                }
            } label: {
                Label("1-Click Install OS", systemImage: "bolt.fill")
            }

            Button {
                appState.preselectedOSForWizard = nil
                appState.preselectedISOForWizard = nil
                appState.showCreateWizard = true
            } label: {
                Label("New VM", systemImage: "plus")
            }

            Button {
                appState.showImportSheet = true
            } label: {
                Label("Import VM / Disk", systemImage: "square.and.arrow.down")
            }

            Button {
                appState.reloadAll()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        }
    }

    private var browserSheetBinding: Binding<URLSheetWrapper?> {
        Binding(
            get: { appState.builtInBrowserURL.map { URLSheetWrapper(url: $0) } },
            set: { appState.builtInBrowserURL = $0?.url }
        )
    }

    private var settingsVMBinding: Binding<VMRecord?> {
        Binding(
            get: { appState.settingsVMID.flatMap { id in appState.vms.first(where: { $0.id == id }) } },
            set: { appState.settingsVMID = $0?.id }
        )
    }

    private func handleLaunchArguments() {
        guard !Self.didProcessLaunchCLI else { return }
        Self.didProcessLaunchCLI = true
        let args = CommandLine.arguments
        if let rIdx = args.firstIndex(of: "--resize-control-center"), rIdx + 2 < args.count,
           let rw = Double(args[rIdx + 1]), let rh = Double(args[rIdx + 2]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if let win = NSApp.windows.first(where: { $0.title == "Akron Desktop" }) ?? NSApp.windows.first {
                    win.setContentSize(NSSize(width: rw, height: rh))
                }
            }
        }

        if args.contains("--open-os-gallery") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                NSApp.activate(ignoringOtherApps: true)
                appState.selectedSidebarItem = .imageLibrary
                NSApp.windows.first?.makeKeyAndOrderFront(nil)
            }
            return
        }

        if let sIdx = args.firstIndex(of: "--open-vm-settings"), sIdx + 1 < args.count {
            let vmRef = args[sIdx + 1]
            let tabRaw = (sIdx + 2 < args.count) ? args[sIdx + 2] : "displayIO"
            let tab = VMSettingsTab(rawValue: tabRaw) ?? .displayIO
            if let rec = try? appState.store.findVM(identifier: vmRef) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.windows.first?.makeKeyAndOrderFront(nil)
                    appState.openSettings(for: rec.id, tab: tab)
                }
                return
            }
        }

        if args.contains("--open-updater") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first?.makeKeyAndOrderFront(nil)
                appState.showUpdateSheet = true
            }
            return
        }

        if let idx = args.firstIndex(of: "--open-app-settings") {
            let tabName = (idx + 1 < args.count) ? args[idx + 1] : "application"
            let tab = AppSettingsTab(rawValue: tabName) ?? .application
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first?.makeKeyAndOrderFront(nil)
                appState.openAppSettings(tab: tab)
            }
        }

        var target: String? = ProcessInfo.processInfo.environment["AKRON_OPEN_VM"]
        if let idx = args.firstIndex(of: "--open-vm"), idx + 1 < args.count {
            target = args[idx + 1]
        }
        if let target, !target.isEmpty, let record = try? appState.store.findVM(identifier: target) {
            appState.selectedVMID = record.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "vm-console", value: record.id)
                if args.contains("--enter-coherence") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        appState.toggleCoherence(for: record.id)
                    }
                }
            }
        } else if args.contains("--show-coherence-tour") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                NSApp.activate(ignoringOtherApps: true)
                appState.coherenceManager.presentOnboardingGuide(appState: appState)
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first?.makeKeyAndOrderFront(nil)
            }
        }
    }

    // MARK: - Sidebar (Unique List Tags for Pinned vs Projects)

    private var sidebar: some View {
        List(selection: $appState.selectedSidebarItem) {
            Section {
                Button {
                    appState.showAboutSheet = true
                } label: {
                    AkronWordmarkLockupView(markSize: 34, titleSize: 14, subtitle: "AKRON LOGIC")
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }

            Section("Control Center") {
                Label("All Virtual Machines (\(appState.vms.count))", systemImage: "square.stack.3d.up.fill")
                    .tag(SidebarSection.allVMs)

                let runningCount = appState.controllers.values.filter { $0.runtimeState.isActive }.count
                Label("Running (\(runningCount))", systemImage: "play.circle.fill")
                    .tag(SidebarSection.runningVMs)

                let coherenceCount = appState.coherenceManager.activeSessions.count
                if coherenceCount > 0 {
                    Label("Coherence (\(coherenceCount))", systemImage: "squares.leading.rectangle")
                        .foregroundStyle(AkronBrand.emeraldBright)
                        .tag(SidebarSection.coherenceVMs)
                }

                Label("OS Image Library", systemImage: "opticaldisc.fill")
                    .tag(SidebarSection.imageLibrary)
            }

            let pinnedVMs = appState.vms.filter { $0.config.isPinned }
            let pinnedProjects = appState.preferences.projects.filter { $0.isPinned }
            if !pinnedVMs.isEmpty || !pinnedProjects.isEmpty {
                Section("Pinned") {
                    if !pinnedVMs.isEmpty {
                        Label("Pinned VMs (\(pinnedVMs.count))", systemImage: "pin.fill")
                            .tag(SidebarSection.pinnedVMs)
                    }
                    ForEach(pinnedProjects) { proj in
                        projectRow(proj, isPinnedSection: true)
                    }
                }
            }

            Section {
                ForEach(appState.preferences.projects.filter { !$0.isPinned }) { proj in
                    projectRow(proj, isPinnedSection: false)
                }
            } header: {
                HStack {
                    Text("Projects")
                    Spacer()
                    Button {
                        quickProjectName = ""
                        showNewProjectPopover = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(AkronBrand.emeraldBright)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showNewProjectPopover) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Create Project")
                                .font(.caption.weight(.bold))
                            HStack {
                                TextField("Project name...", text: $quickProjectName)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 170)
                                Button("Add") {
                                    appState.createProject(name: quickProjectName)
                                    showNewProjectPopover = false
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(accent)
                            }
                        }
                        .padding(12)
                    }
                }
            }

            Section("Host Hardware") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "cpu")
                            .foregroundStyle(AkronBrand.emeraldBright)
                        Text("\(appState.hostCapabilities.cpuCount) Apple Silicon Cores")
                            .font(.caption)
                    }
                    HStack {
                        Image(systemName: "memorychip")
                            .foregroundStyle(AkronBrand.emeraldBright)
                        Text("\(appState.hostCapabilities.memoryGB) GB Unified RAM")
                            .font(.caption)
                    }
                    HStack {
                        Image(systemName: "cube.transparent.fill")
                            .foregroundStyle(QEMUHVFBackend.isSwtpmInstalled ? AkronBrand.emeraldBright : .secondary)
                        Text(QEMUHVFBackend.isSwtpmInstalled ? "TPM 2.0 + Apple Metal Ready" : "Apple Metal Ready")
                            .font(.caption)
                    }
                    HStack {
                        Image(systemName: appState.hostCapabilities.rosettaInstalled ? "checkmark.seal.fill" : "info.circle")
                            .foregroundStyle(appState.hostCapabilities.rosettaInstalled ? AkronBrand.emeraldBright : .secondary)
                        Text(appState.hostCapabilities.rosettaInstalled ? "Rosetta 2 Linux Ready" : "Rosetta 2 Optional")
                            .font(.caption)
                    }
                    Button("Open Storage Folder") {
                        NSWorkspace.shared.open(appState.store.rootDirectory)
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(AkronBrand.emeraldBright)
                    .font(.caption)
                }
                .padding(.vertical, 4)
            }

            if !appState.oneClickStatus.isEmpty {
                Section("1-Click Provisioning") {
                    ForEach(Array(appState.oneClickStatus.keys.sorted()), id: \.self) { key in
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small).tint(AkronBrand.emeraldBright)
                            Text(appState.oneClickStatus[key] ?? "")
                                .font(.caption2)
                                .lineLimit(2)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                Divider().overlay(Color.white.opacity(0.08))
                HStack(spacing: 8) {
                    Button {
                        appState.openAppSettings(tab: .general)
                    } label: {
                        Label("Settings", systemImage: "gearshape.fill")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(AkronBrand.emeraldBright)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text("⌘,")
                        .font(.caption2.monospaced())
                        .foregroundStyle(AkronBrand.subtitleSlate)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(AkronBrand.carbonDark)
            }
        }
        .navigationSplitViewColumnWidth(min: 235, ideal: 256)
    }

    private func projectRow(_ proj: VMProject, isPinnedSection: Bool) -> some View {
        let count = appState.vms.filter { $0.config.projectID == proj.id }.count
        return HStack(spacing: 8) {
            Circle()
                .fill(Color(hex: proj.colorHex))
                .frame(width: 8, height: 8)
            Text(proj.name)
                .lineLimit(1)
            Spacer()
            if hoveredProjectID == proj.id || proj.isPinned {
                Button {
                    appState.toggleProjectPin(proj.id)
                } label: {
                    Image(systemName: proj.isPinned ? "pin.fill" : "pin")
                        .font(.caption2)
                        .foregroundStyle(proj.isPinned ? AkronBrand.emeraldBright : .secondary)
                }
                .buttonStyle(.plain)
            }
            Text("\(count)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .onHover { hoveredProjectID = $0 ? proj.id : nil }
        .tag(isPinnedSection ? SidebarSection.pinnedProject(proj.id) : SidebarSection.project(proj.id))
    }

    @ViewBuilder
    private var detailContent: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: "#0A130F"), Color(hex: "#060B09")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            switch appState.selectedSidebarItem {
            case .imageLibrary:
                OSGalleryView()
                    .environmentObject(appState)
            default:
                vmListView
            }
        }
    }

    private var vmListView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(AkronBrand.emeraldBright)
                    TextField("Filter virtual machines or projects...", text: $appState.searchQuery)
                        .textFieldStyle(.plain)
                }
                .padding(9)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(accent.opacity(0.22)))

                Spacer()

                Text("\(appState.filteredVMs.count) VM\(appState.filteredVMs.count == 1 ? "" : "s")")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AkronBrand.subtitleSlate)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider().overlay(Color.white.opacity(0.08))

            AutoUpdateBannerBar(
                updater: appState.autoUpdater,
                accent: accent,
                onOpenSheet: { appState.showUpdateSheet = true },
                onHotRelaunch: { stagedURL in
                    do {
                        try appState.performHotUpdateRelaunch(stagedAppURL: stagedURL)
                    } catch {
                        appState.bannerError = error.localizedDescription
                    }
                }
            )

            if appState.filteredVMs.isEmpty {
                emptyStateView
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(appState.filteredVMs) { record in
                            VMCardRow(
                                record: record,
                                controller: appState.controller(for: record),
                                hostCapabilities: appState.hostCapabilities,
                                projectName: appState.projectName(for: record),
                                isCoherenceActive: appState.coherenceManager.isCoherenceActive(for: record.id),
                                cardVerticalPadding: appState.preferences.cardDensity.verticalPadding,
                                glossPreset: appState.preferences.carbonGlossPreset,
                                accent: accent,
                                projects: appState.preferences.projects,
                                onStartOrOpenConsole: {
                                    appState.checkGuardrailsAndStart(record) { vmID in
                                        openWindow(id: "vm-console", value: vmID)
                                    }
                                },
                                onForceOff: {
                                    if appState.preferences.confirmBeforeForceOff {
                                        vmPendingForceOff = record
                                    } else {
                                        appState.controller(for: record).forceStop()
                                    }
                                },
                                onToggleCoherence: {
                                    appState.toggleCoherence(for: record.id)
                                },
                                onTogglePin: {
                                    appState.toggleVMPin(record)
                                },
                                onAssignProject: { pid in
                                    appState.assignVM(record, toProject: pid)
                                },
                                onOpenSettings: {
                                    appState.openSettings(for: record.id)
                                },
                                onQuickUpdateHardware: { newCPUs, newMemMB, newW, newH, newBoot in
                                    appState.mutateConfig(of: record) { updated in
                                        updated.cpuCount = newCPUs
                                        updated.memoryMB = newMemMB
                                        updated.display.width = newW
                                        updated.display.height = newH
                                        updated.bootOrder = newBoot
                                    }
                                },
                                onClone: {
                                    appState.cloneVM(record)
                                },
                                onDelete: {
                                    vmPendingDelete = record
                                }
                            )
                        }
                    }
                    .padding(20)
                }
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(AkronBrand.emeraldBright, style: StrokeStyle(lineWidth: 2.5, dash: [8]))
                    .background(AkronBrand.emerald.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                    .overlay {
                        Label("Drop .akronvm, .pvm, .utm, .ova, .vmdk, .vhdx, .qcow2, or .iso", systemImage: "arrow.down.doc.fill")
                            .font(.headline)
                            .foregroundStyle(.white)
                    }
                    .padding(16)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        appState.handleOpenedURLs([url])
                    }
                }
            }
            return !providers.isEmpty
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Spacer()
            AkronWordmarkLockupView(markSize: 68, titleSize: 28, subtitle: "APPLE SILICON HYPERVISOR • AKRON LOGIC")
            Text("Create, 1-click install, or import Windows 11, Ubuntu, Kali Linux, macOS, and Parallels/UTM/VMware/VirtualBox/Hyper-V VMs on Apple Silicon.")
                .font(.callout)
                .foregroundStyle(AkronBrand.subtitleSlate)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)

            HStack(spacing: 12) {
                Button {
                    appState.oneClickInstall(entry: OSCatalog.entry(for: .windows11)) { vmID in
                        openWindow(id: "vm-console", value: vmID)
                    }
                } label: {
                    Label("1-Click Windows 11", systemImage: "bolt.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .controlSize(.large)

                Button {
                    appState.showImportSheet = true
                } label: {
                    Label("Import VM / Disk", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    appState.selectedSidebarItem = .imageLibrary
                } label: {
                    Label("OS Library", systemImage: "opticaldisc")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            Spacer()
        }
        .padding()
    }
}

private struct URLSheetWrapper: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - Unified Carbon-Fiber VM Card Row (Zero Horizontal Overflow at 960pt+)

private struct VMCardRow: View {
    let record: VMRecord
    @ObservedObject var controller: VMController
    let hostCapabilities: HostCapabilities
    let projectName: String
    let isCoherenceActive: Bool
    let cardVerticalPadding: Double
    let glossPreset: CarbonGlossPreset
    let accent: Color
    let projects: [VMProject]
    let onStartOrOpenConsole: () -> Void
    let onForceOff: () -> Void
    let onToggleCoherence: () -> Void
    let onTogglePin: () -> Void
    let onAssignProject: (UUID?) -> Void
    let onOpenSettings: () -> Void
    let onQuickUpdateHardware: (Int, Int, Int, Int, BootOrderPriority) -> Void
    let onClone: () -> Void
    let onDelete: () -> Void

    @State private var showQuickTune = false
    @State private var isHovered = false
    @State private var showHoverPreview = false
    @State private var showCompletionDetail = false
    @State private var draftCPUs: Int = 2
    @State private var draftMemoryMB: Int = 4096
    @State private var draftWidth: Int = 1920
    @State private var draftHeight: Int = 1200
    @State private var draftBootOrder: BootOrderPriority = .diskFirst

    var body: some View {
        CarbonFiberSurface(
            cornerRadius: 14,
            glossPreset: glossPreset,
            accent: isCoherenceActive ? AkronBrand.emeraldBright : accent
        ) {
            // Pick the widest layout that really fits. The previous single HStack wrapped the action
            // cluster in fixedSize(), which made its ViewThatFits always choose the full button row;
            // on a running VM (more buttons + live telemetry) the row overflowed the window and the
            // card (and its background) spilled off both edges.
            ViewThatFits(in: .horizontal) {
                cardRow(compactActions: false)
                cardRow(compactActions: true)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 14) {
                        thumbnailTile
                        metadataColumn
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        actionButtonsRow(compact: false)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, cardVerticalPadding)
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .overlay(alignment: .topLeading) {
            if showHoverPreview {
                floatingHoverPreviewCard
                    .offset(x: 172, y: 42)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .zIndex(showHoverPreview ? 30 : 0)
    }

    private var thumbnailTile: some View {
        Button {
            onStartOrOpenConsole()
        } label: {
            ZStack {
                if let thumb = controller.thumbnailImage {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 140, height: 88)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    controller.runtimeState == .running ? AkronBrand.emeraldBright.opacity(0.85) : Color.white.opacity(0.18),
                                    lineWidth: controller.runtimeState == .running ? 2 : 1
                                )
                        )
                } else {
                    CarbonFiberSurface(cornerRadius: 10, glossPreset: glossPreset, accent: accent) {
                        OSBadgeView(osFamily: record.config.osFamily, size: 42)
                    }
                    .frame(width: 140, height: 88)
                }
            }
            .frame(width: 140, height: 88)
            .clipped()
            .overlay(alignment: .topLeading) {
                Image(systemName: isCoherenceActive ? "squares.leading.rectangle" : (controller.runtimeState == .running ? "macwindow" : "play.circle.fill"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(Color.black.opacity(0.55), in: Circle())
                    .padding(6)
            }
            .overlay(alignment: .bottomTrailing) {
                if controller.thumbnailImage != nil {
                    OSBadgeView(osFamily: record.config.osFamily, size: 22)
                        .padding(5)
                }
            }
        }
        .frame(width: 140, height: 88)
        .fixedSize()
        .buttonStyle(.plain)
        .help("Open VM Console")
    }

    private var metadataColumn: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    vmTitleAndPinRow(fixedTitle: true)
                    vmBadgesRow
                }
                VStack(alignment: .leading, spacing: 5) {
                    vmTitleAndPinRow(fixedTitle: false)
                    vmBadgesRow
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    specLabel("\(record.config.cpuCount) vCPU", systemImage: "square.grid.2x2")
                    specLabel(record.config.formattedMemory, systemImage: "memorychip")
                    specLabel("\(String(record.config.display.width))×\(String(record.config.display.height))", systemImage: "display")
                    specLabel(projectName, systemImage: "folder")
                }
                HStack(spacing: 10) {
                    specLabel("\(record.config.cpuCount)C", systemImage: "square.grid.2x2")
                    specLabel(record.config.formattedMemory, systemImage: "memorychip")
                    specLabel("\(String(record.config.display.width))×\(String(record.config.display.height))", systemImage: "display")
                }
            }
            .font(.caption.monospacedDigit()) // live CPU/RSS digits must not change the row width
            .foregroundStyle(AkronBrand.subtitleSlate)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    storageAndTelemetryItems
                }
                HStack(spacing: 10) {
                    specLabel("\(record.config.diskSizeGB) GB \(record.config.storageBus.shortLabel)", systemImage: "internaldrive")
                    if controller.runtimeState == .running {
                        specLabel(String(format: "CPU %.0f%%", controller.cpuUsagePercent), systemImage: "waveform.path.ecg")
                            .foregroundStyle(AkronBrand.emeraldBright)
                        specLabel("RSS \(String(controller.memoryResidentMB)) MB", systemImage: "memorychip.fill")
                            .foregroundStyle(AkronBrand.cyan)
                    }
                }
            }
            .font(.caption.monospacedDigit()) // live CPU/RSS digits must not change the row width
            .foregroundStyle(AkronBrand.subtitleSlate)

            if showCompletionDetail {
                Text("Bundle ID: \(record.id.uuidString) • Updated \(record.config.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2.monospaced())
                    .foregroundStyle(AkronBrand.subtitleSlate)
                    .lineLimit(1)
            }

            if let iso = record.config.isoPath, !iso.isEmpty {
                Label("ISO: \(URL(fileURLWithPath: iso).lastPathComponent) (\(record.config.bootOrder.shortLabel))", systemImage: "opticaldisc")
                    .font(.caption2)
                    .foregroundStyle(AkronBrand.emeraldBright)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let err = controller.lastErrorMessage {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
    }

    private func vmTitleAndPinRow(fixedTitle: Bool) -> some View {
        HStack(spacing: 6) {
            Text(record.config.name)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize(horizontal: fixedTitle, vertical: false)
                .onHover { hovering in
                    showHoverPreview = hovering
                }

            if isHovered || record.config.isPinned {
                Button {
                    onTogglePin()
                } label: {
                    Image(systemName: record.config.isPinned ? "pin.fill" : "pin")
                        .font(.caption)
                        .foregroundStyle(record.config.isPinned ? AkronBrand.emeraldBright : AkronBrand.subtitleSlate)
                }
                .buttonStyle(.plain)
                .help(record.config.isPinned ? "Unpin VM" : "Pin VM")
            }
        }
    }

    private var vmBadgesRow: some View {
        HStack(spacing: 6) {
            StatusPillView(state: controller.runtimeState, isCoherence: isCoherenceActive)

            Text(record.config.resolvedHypervisorEngine.shortLabel)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(accent.opacity(0.18), in: Capsule())
                .foregroundStyle(AkronBrand.emeraldBright)

            if record.config.enableTPM2 && record.config.resolvedHypervisorEngine == .qemuHVF {
                Text("TPM 2.0")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .foregroundStyle(.white.opacity(0.85))
            }

            if let provider = record.config.importedFromProvider {
                let shortProvider = provider.replacingOccurrences(of: "Parallels Desktop (.pvm)", with: "Parallels (.pvm)")
                Text(shortProvider)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.purple.opacity(0.18), in: Capsule())
                    .foregroundStyle(Color(hex: "#C084FC"))
            }
        }
    }

    @ViewBuilder
    private var storageAndTelemetryItems: some View {
        specLabel("\(record.config.diskSizeGB) GB \(record.config.storageBus.shortLabel) (\(formatByteCount(record.actualDiskBytes)) used)", systemImage: "internaldrive")

        if controller.runtimeState == .running {
            specLabel(String(format: "CPU %.0f%%", controller.cpuUsagePercent), systemImage: "waveform.path.ecg")
                .foregroundStyle(AkronBrand.emeraldBright)
            specLabel("RSS \(String(controller.memoryResidentMB)) MB", systemImage: "memorychip.fill")
                .foregroundStyle(AkronBrand.cyan)
        } else if let taskSummary = record.config.lastTaskSummary ?? record.config.importedFromProvider.map({ "Imported from \($0)" }) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showCompletionDetail.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "clock.badge.checkmark")
                    Text(taskSummary)
                        .lineLimit(1)
                    Image(systemName: showCompletionDetail ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(AkronBrand.emeraldBright)
            }
            .buttonStyle(.plain)
        }
    }

    private func specLabel(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }

    private func cardRow(compactActions: Bool) -> some View {
        HStack(spacing: 14) {
            thumbnailTile
            metadataColumn
                .frame(maxWidth: .infinity, alignment: .leading)
            actionButtonsRow(compact: compactActions)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
        }
    }

    @ViewBuilder
    private func actionButtonsRow(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            if !compact {
                Button {
                    draftCPUs = record.config.cpuCount
                    draftMemoryMB = record.config.memoryMB
                    draftWidth = record.config.display.width
                    draftHeight = record.config.display.height
                    draftBootOrder = record.config.bootOrder
                    showQuickTune = true
                } label: {
                    Label("Configure", systemImage: "gauge.with.dots.needle.67percent")
                        .lineLimit(1)
                }
                .controlSize(.small)
                .disabled(controller.runtimeState.isActive)
                .help(controller.runtimeState.isActive ? "Stop VM to tune CPU, RAM & Display" : "Quick-adjust CPU, RAM, Resolution & Boot Order")
                .popover(isPresented: $showQuickTune, arrowEdge: .bottom) {
                    quickHardwarePopover
                }
            }

            switch controller.runtimeState {
            case .stopped, .suspended, .error:
                Button {
                    onStartOrOpenConsole()
                } label: {
                    Label(controller.runtimeState == .suspended ? "Resume" : "Start", systemImage: "play.fill")
                        .lineLimit(1)
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .controlSize(compact ? .small : .regular)

            case .running:
                Button {
                    onToggleCoherence()
                } label: {
                    if compact {
                        Image(systemName: "squares.leading.rectangle")
                    } else {
                        Label(isCoherenceActive ? "Exit Coherence" : "Coherence", systemImage: "squares.leading.rectangle")
                            .lineLimit(1)
                    }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(AkronBrand.emeraldBright)
                .help("Toggle Akron Coherence Mode (⌃⌘C)")

                Button {
                    onStartOrOpenConsole()
                } label: {
                    Label("Console", systemImage: "macwindow")
                        .lineLimit(1)
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .controlSize(compact ? .small : .regular)

                if !compact {
                    Button { controller.pause() } label: { Image(systemName: "pause.fill") }
                        .help("Pause VM")
                    Button { controller.suspend() } label: { Image(systemName: "moon.zzz.fill") }
                        .help("Suspend VM State to Disk")
                    Button { controller.requestGracefulStop() } label: { Image(systemName: "power") }
                        .help("Request Graceful Shut Down")
                }

            case .paused:
                Button { controller.resume() } label: {
                    Label("Resume", systemImage: "play.fill")
                        .lineLimit(1)
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .controlSize(compact ? .small : .regular)

                Button { controller.suspend() } label: { Image(systemName: "moon.zzz.fill") }
                    .help("Suspend VM State to Disk")

                Button { onForceOff() } label: { Image(systemName: "stop.fill") }
                    .help("Force Stop")

            case .installing, .starting, .pausing, .saving, .restoring, .stopping:
                ProgressView()
                    .controlSize(.small)
                    .tint(AkronBrand.emeraldBright)
                if controller.runtimeState == .stopping || controller.runtimeState == .starting {
                    Button {
                        controller.forceStop()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .foregroundStyle(.red)
                    }
                    .help("Force Power Off Immediately")
                }
            }

            Button {
                onOpenSettings()
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .help("Configure Hardware, 3D GPU, TPM 2.0 & USB")

            Menu {
                if controller.runtimeState == .running {
                    Button("Pause VM") { controller.pause() }
                    Button("Suspend State to Disk") { controller.suspend() }
                    Button("Restart Guest") { controller.restartGuest() }
                } else if controller.runtimeState == .paused {
                    Button("Resume VM") { controller.resume() }
                    Button("Suspend State to Disk") { controller.suspend() }
                }
                if controller.runtimeState.isActive {
                    if controller.runtimeState != .stopping {
                        Button("Shut Down Gracefully") { controller.requestGracefulStop() }
                    }
                    Button("Force Power Off", role: .destructive) { onForceOff() }
                    Divider()
                }
                Button(record.config.isPinned ? "Unpin VM" : "Pin VM") {
                    onTogglePin()
                }
                Menu("Assign to Project") {
                    Button("Outside of Project") { onAssignProject(nil) }
                    ForEach(projects) { proj in
                        Button(proj.name) { onAssignProject(proj.id) }
                    }
                }
                if controller.runtimeState == .running {
                    Button(isCoherenceActive ? "Exit Coherence Mode (⌃⌘C)" : "Enter Coherence Mode (⌃⌘C)") {
                        onToggleCoherence()
                    }
                }
                Divider()
                Button("Clone Virtual Machine") { onClone() }
                    .disabled(controller.runtimeState.isActive)
                Button("Reveal .akronvm Bundle") {
                    NSWorkspace.shared.activateFileViewerSelecting([record.bundleURL])
                }
                Divider()
                Button("Delete VM...", role: .destructive) { onDelete() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden) // the default indicator drew a stray chevron beside the icon
            .frame(width: 24)
        }
    }

    private var floatingHoverPreviewCard: some View {
        CarbonFiberSurface(cornerRadius: 12, glossPreset: glossPreset, accent: accent) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    OSBadgeView(osFamily: record.config.osFamily, size: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(record.config.name)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                        Text(projectName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(AkronBrand.emeraldBright)
                    }
                    Spacer()
                    StatusPillView(state: controller.runtimeState, isCoherence: isCoherenceActive)
                }

                Divider().overlay(Color.white.opacity(0.08))

                Text("Updated \(record.config.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(AkronBrand.subtitleSlate)

                Text("\(record.config.cpuCount) vCPU • \(record.config.formattedMemory) • \(record.config.diskSizeGB) GB \(record.config.storageBus.shortLabel) • \(record.config.gpuAccelerationMode.shortLabel)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(0.85))
            }
            .padding(14)
        }
        .frame(width: 340)
        .shadow(color: .black.opacity(0.45), radius: 12, y: 6)
        .preferredColorScheme(.dark)
    }

    private var quickHardwarePopover: some View {
        CarbonFiberSurface(cornerRadius: 12, glossPreset: glossPreset, accent: accent) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Quick Hardware Tune — \(record.config.name)")
                    .font(.headline)
                    .foregroundStyle(.white)

                VStack(alignment: .leading, spacing: 6) {
                    Text("CPU Cores: \(draftCPUs) / \(hostCapabilities.maxVMCPU)")
                        .font(.subheadline.weight(.medium))
                    Slider(
                        value: Binding(get: { Double(draftCPUs) }, set: { draftCPUs = Int($0.rounded()) }),
                        in: Double(hostCapabilities.minVMCPU)...Double(max(hostCapabilities.minVMCPU, hostCapabilities.maxVMCPU)),
                        step: 1
                    )
                    HStack(spacing: 6) {
                        ForEach([2, 4, 6, 8, 10].filter { $0 <= hostCapabilities.maxVMCPU }, id: \.self) { c in
                            Button("\(c)C") { draftCPUs = c }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }
                }

                Divider().overlay(Color.white.opacity(0.08))

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(verbatim: "Memory (RAM): \(draftMemoryMB) MB")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(String(format: "%.1f GB", Double(draftMemoryMB) / 1024.0))
                            .font(.caption)
                            .foregroundStyle(AkronBrand.emeraldBright)
                    }
                    Slider(
                        value: Binding(get: { Double(draftMemoryMB) }, set: { draftMemoryMB = (Int($0) / 512) * 512 }),
                        in: Double(hostCapabilities.minVMMemoryMB)...Double(max(hostCapabilities.minVMMemoryMB, hostCapabilities.maxVMMemoryMB)),
                        step: 512
                    )
                    HStack(spacing: 6) {
                        ForEach([2048, 4096, 6144, 8192, 12288, 16384].filter { $0 <= hostCapabilities.maxVMMemoryMB }, id: \.self) { mb in
                            Button("\(mb / 1024)G") { draftMemoryMB = mb }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }
                }

                Divider().overlay(Color.white.opacity(0.08))

                HStack {
                    Text("Display:")
                        .font(.caption)
                    Menu("\(String(draftWidth))×\(String(draftHeight))") {
                        ForEach(DisplayConfig.presets, id: \.label) { p in
                            Button(p.label) {
                                draftWidth = p.width
                                draftHeight = p.height
                            }
                        }
                    }
                    .controlSize(.small)

                    Spacer()

                    Picker("Boot", selection: $draftBootOrder) {
                        ForEach(BootOrderPriority.allCases) { b in
                            Text(b.shortLabel).tag(b)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 115)
                }

                if record.hasSavedState {
                    Text("Applying CPU/RAM changes discards saved suspend state for a clean boot.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                HStack {
                    Button("Full Settings...") {
                        showQuickTune = false
                        onOpenSettings()
                    }
                    Spacer()
                    Button("Cancel") { showQuickTune = false }
                    Button("Apply") {
                        onQuickUpdateHardware(draftCPUs, draftMemoryMB, draftWidth, draftHeight, draftBootOrder)
                        showQuickTune = false
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                }
            }
            .padding(16)
        }
        .frame(width: 350)
        .preferredColorScheme(.dark)
    }
}

private struct AboutAkronSheet: View {
    @Environment(\.dismiss) private var dismiss
    let glossPreset: CarbonGlossPreset
    let accent: Color

    var body: some View {
        CarbonFiberSurface(cornerRadius: 16, glossPreset: glossPreset, accent: accent) {
            VStack(spacing: 16) {
                AkronBrandMarkView(size: 96, withTile: true)

                VStack(spacing: 4) {
                    HStack(spacing: 0) {
                        Text("AKRON")
                            .foregroundStyle(.white)
                        Text("DESKTOP")
                            .foregroundStyle(AkronBrand.emeraldBright)
                    }
                    .font(.system(size: 26, weight: .heavy, design: .rounded))
                    .tracking(1.2)

                    Text("VERSION 1.0.0 • METAL + HVF VIRTUALIZATION")
                        .font(.caption.weight(.semibold))
                        .tracking(2.0)
                        .foregroundStyle(AkronBrand.subtitleSlate)
                }

                Text("Native Apple Silicon hypervisor with 120 Hz Metal display, TPM 2.0, USB 3.0 passthrough, Coherence Mode (⌃⌘C), built-in MCP server, and OTA updates.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)

                Divider().overlay(Color.white.opacity(0.08))

                Text("Engineered by Akron Logic — Global Tech & Infrastructure")
                    .font(.caption)
                    .foregroundStyle(AkronBrand.subtitleSlate)

                Button("Close") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(28)
        }
        .frame(width: 440)
        .preferredColorScheme(.dark)
    }
}
