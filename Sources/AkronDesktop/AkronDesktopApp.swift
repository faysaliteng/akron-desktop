import AppKit
import SwiftUI
import AkronCore

@MainActor
final class AkronAppDelegate: NSObject, NSApplicationDelegate {
    weak var appState: AppState?
    let menuBarController = MenuBarStatusController()
    private var sigtermSource: DispatchSourceSignal?

    override init() {
        super.init()
        // A guest/client dropping a TCP connection mid-send() must never kill the whole app
        // (and every VM session with it) via SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icon = AkronBrand.appIconNSImage() {
            NSApp.applicationIconImage = icon
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let appState {
            menuBarController.attach(appState: appState)
        }
        installSIGTERMHandler()
    }

    private func installSIGTERMHandler() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleTerminationSignal()
            }
        }
        source.resume()
        sigtermSource = source
    }

    private func handleTerminationSignal() {
        appState?.coherenceManager.exitAllCoherence()
        if let active = appState?.controllers.values.filter({ $0.runtimeState.isActive }) {
            for controller in active {
                controller.qemuBackend?.forceStop()
            }
        }
        SleepAssertionManager.shared.setPreventSleep(false)
        Foundation.exit(0)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let appState else { return .terminateNow }
        let active = appState.controllers.values.filter { $0.runtimeState.isActive }
        guard !active.isEmpty else {
            return .terminateNow
        }

        // Quitting used to hard power-off every running VM after 6 s (stopAndWait -> forceStop),
        // which can corrupt guest disks. Ask first, then shut the guests down properly.
        let names = active.map { $0.record.config.name }.joined(separator: ", ")
        let alert = NSAlert()
        alert.messageText = active.count == 1 ? "A virtual machine is still running" : "\(active.count) virtual machines are still running"
        alert.informativeText = "\(names) will be shut down before Akron Desktop quits. Unsaved work inside the guest may be lost."
        alert.addButton(withTitle: "Shut Down and Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            return .terminateCancel
        }

        Task { @MainActor in
            appState.coherenceManager.exitAllCoherence()
            for controller in active {
                controller.requestGracefulStop()
            }
            // requestGracefulStop escalates to a force-off after 90 s on its own.
            let deadline = Date().addingTimeInterval(100)
            while active.contains(where: { $0.runtimeState.isActive }) && Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            for controller in active where controller.runtimeState.isActive {
                await controller.stopAndWait(timeoutSeconds: 6.0)
            }
            SleepAssertionManager.shared.setPreventSleep(false)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        SleepAssertionManager.shared.setPreventSleep(false)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        NSApp.activate(ignoringOtherApps: true)
        appState?.handleOpenedURLs(urls)
    }
}

@main
struct AkronDesktopApp: App {
    @NSApplicationDelegateAdaptor(AkronAppDelegate.self) private var appDelegate
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup("Akron Desktop", id: "control-center") {
            ControlCenterView()
                .environmentObject(appState)
                .frame(minWidth: 960, minHeight: 620)
                .onAppear {
                    appDelegate.appState = appState
                    appDelegate.menuBarController.attach(appState: appState)
                }
                .onChange(of: appState.preferences.keepInMenuBar) { _, keep in
                    appDelegate.menuBarController.setVisible(keep)
                }
        }
        .defaultSize(width: 1260, height: 760)
        .commands {
            AkronFileAppCommands(appState: appState)
            AkronViewCommands(appState: appState)
            AkronActionsCommands(appState: appState)
            AkronDevicesCommands(appState: appState)
            AkronGuestAppsCommands(appState: appState)
        }

        WindowGroup("VM Console", id: "vm-console", for: UUID.self) { $vmID in
            if let vmID {
                VMConsoleWindowRoot(vmID: vmID)
                    .environmentObject(appState)
                    .frame(minWidth: 720, minHeight: 480)
            } else {
                EmptyConsoleAutoCloseView()
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1380, height: 860)
    }
}

private struct AkronFileAppCommands: Commands {
    let appState: AppState

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Akron Desktop") {
                appState.showAboutSheet = true
            }
            Button("Check for Updates...") {
                appState.showUpdateSheet = true
                Task { await appState.autoUpdater.checkForUpdates(repo: appState.preferences.githubReleaseRepo) }
            }
        }

        CommandGroup(replacing: .appSettings) {
            Button("Settings...") {
                appState.openAppSettings(tab: .general)
            }
            .keyboardShortcut(",", modifiers: .command)
        }

        CommandGroup(replacing: .newItem) {
            Button("New Virtual Machine...") {
                appState.showCreateWizard = true
            }
            .keyboardShortcut("n", modifiers: .command)

            Button("Import VM / Disk...") {
                appState.showImportSheet = true
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])

            Button("OS Image Library") {
                appState.selectedSidebarItem = .imageLibrary
            }
            .keyboardShortcut("l", modifiers: .command)

            Divider()

            let screenshotSC = ShortcutParser.parse(appState.preferences.shortcutOverrides["screenshot"], fallbackKey: "s", fallbackModifiers: [.command, .shift])
            Button("Take Guest Screenshot to Desktop") {
                if let targetID = appState.activeConsoleVMID ?? appState.selectedVMID {
                    appState.sendConsoleCommand("screenshotDesktop", to: targetID)
                }
            }
            .keyboardShortcut(screenshotSC.key, modifiers: screenshotSC.modifiers)
        }

        CommandGroup(replacing: .help) {
            Button("Coherence Guide") {
                appState.coherenceManager.presentOnboardingGuide(appState: appState)
            }
        }
    }
}

private struct AkronViewCommands: Commands {
    let appState: AppState

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            let clipSC = ShortcutParser.parse(appState.preferences.shortcutOverrides["typeClipboard"], fallbackKey: "v", fallbackModifiers: [.command, .shift])
            Button("Type Host Clipboard into Guest") {
                if let targetID = appState.activeConsoleVMID {
                    appState.sendConsoleCommand("typeClipboard", to: targetID)
                }
            }
            .keyboardShortcut(clipSC.key, modifiers: clipSC.modifiers)

            Button("Copy Guest Screen to Clipboard") {
                if let targetID = appState.activeConsoleVMID {
                    appState.sendConsoleCommand("copyScreen", to: targetID)
                }
            }
        }

        CommandGroup(after: .toolbar) {
            Divider()
            let cohSC = ShortcutParser.parse(appState.preferences.shortcutOverrides["coherence"], fallbackKey: "c", fallbackModifiers: [.command, .control])
            Button("Enter / Exit Coherence") {
                if let targetID = appState.activeConsoleVMID ?? appState.selectedVMID {
                    appState.toggleCoherence(for: targetID)
                }
            }
            .keyboardShortcut(cohSC.key, modifiers: cohSC.modifiers)

            let snapSC = ShortcutParser.parse(appState.preferences.shortcutOverrides["snapWindow"], fallbackKey: "0", fallbackModifiers: .command)
            Button("Snap Window to Guest (Zero Black Bars)") {
                if let targetID = appState.activeConsoleVMID {
                    appState.sendConsoleCommand("snapWindow", to: targetID)
                }
            }
            .keyboardShortcut(snapSC.key, modifiers: snapSC.modifiers)

            let hudSC = ShortcutParser.parse(appState.preferences.shortcutOverrides["telemetryHUD"], fallbackKey: "t", fallbackModifiers: [.command, .shift])
            Button("Toggle Pro Telemetry HUD") {
                if let targetID = appState.activeConsoleVMID {
                    appState.sendConsoleCommand("toggleHUD", to: targetID)
                }
            }
            .keyboardShortcut(hudSC.key, modifiers: hudSC.modifiers)

            Button("Toggle Serial UART Console") {
                if let targetID = appState.activeConsoleVMID {
                    appState.sendConsoleCommand("toggleSerial", to: targetID)
                }
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])
        }
    }
}

private struct AkronActionsCommands: Commands {
    let appState: AppState

    var body: some Commands {
        CommandMenu("Actions") {
            ActionsMenuBody(appState: appState)
        }
    }
}

private struct ActionsMenuBody: View {
    @ObservedObject var appState: AppState

    var body: some View {
        if let targetID = appState.activeConsoleVMID ?? appState.selectedVMID,
           let ctrl = appState.controller(for: targetID) {
            Button(ctrl.runtimeState == .paused ? "Resume" : (ctrl.runtimeState == .suspended ? "Resume from Saved State" : "Start")) {
                if ctrl.runtimeState == .paused {
                    ctrl.resume()
                } else {
                    ctrl.start()
                }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(ctrl.runtimeState.isActive && ctrl.runtimeState != .paused)

            Button("Pause") { ctrl.pause() }
                .disabled(ctrl.runtimeState != .running)

            Button("Suspend State to Disk") { ctrl.suspend() }
                .disabled(ctrl.runtimeState != .running && ctrl.runtimeState != .paused)

            Button("Restart Guest") { ctrl.restartGuest() }
                .disabled(ctrl.runtimeState != .running)

            Button(ctrl.runtimeState == .stopping ? "Shut Down Now (Escalate)" : "Shut Down") { ctrl.requestGracefulStop() }
                .disabled(!ctrl.runtimeState.isActive)

            Button("Force Power Off") { ctrl.forceStop() }
                .disabled(!ctrl.runtimeState.isActive)

            Divider()

            Button("Send Ctrl + Alt + Del") { ctrl.sendCtrlAltDel() }
                .disabled(ctrl.qemuBackend == nil || ctrl.runtimeState != .running)

            Button("Send Win + R (Run)") { ctrl.sendWinCombo("r") }
                .disabled(ctrl.qemuBackend == nil || ctrl.runtimeState != .running)

            Button("Send Task Manager (Ctrl+Shift+Esc)") { ctrl.sendTaskManager() }
                .disabled(ctrl.qemuBackend == nil || ctrl.runtimeState != .running)

            Divider()

            let liveSnapSC = ShortcutParser.parse(appState.preferences.shortcutOverrides["liveSnapshot"], fallbackKey: "s", fallbackModifiers: [.command, .option])
            Button("Take Instant Live Snapshot") {
                appState.sendConsoleCommand("liveSnapshot", to: targetID)
            }
            .keyboardShortcut(liveSnapSC.key, modifiers: liveSnapSC.modifiers)

            Button("Manage Snapshots...") {
                appState.openSettings(for: targetID, tab: .snapshots)
            }
        } else {
            Text("No Virtual Machine Selected")
        }
    }
}

private struct AkronDevicesCommands: Commands {
    let appState: AppState

    var body: some Commands {
        CommandMenu("Devices") {
            DevicesMenuBody(appState: appState)
        }
    }
}

private struct DevicesMenuBody: View {
    @ObservedObject var appState: AppState

    var body: some View {
        if let targetID = appState.activeConsoleVMID ?? appState.selectedVMID,
           let ctrl = appState.controller(for: targetID) {
            Menu("Optical CD/DVD") {
                Button("Install Akron Guest Tools (VirtIO HiDPI & Coherence)") {
                    Task {
                        do {
                            _ = try await ctrl.prepareAndMountGuestTools(downloadManager: appState.downloadManager)
                        } catch {
                            appState.bannerError = error.localizedDescription
                        }
                    }
                }
                Button("Mount ISO Image...") {
                    if let url = AppState.pickFile(title: "Mount ISO to VM", allowedExtensions: ["iso", "img"]) {
                        ctrl.attachUSBISO(url: url)
                    }
                }
                .disabled(ctrl.runtimeState != .running)

                Button("Eject Optical Disc") {
                    if let first = ctrl.attachedRuntimeISOs.first {
                        ctrl.detachUSBISO(url: first)
                    } else {
                        try? ctrl.qemuBackend?.ejectISO()
                    }
                }
                .disabled(ctrl.qemuBackend == nil || ctrl.runtimeState != .running)
            }

            Menu("Network") {
                Button("Configure Network & Port Forwards...") {
                    appState.openSettings(for: targetID, tab: .networkSharing)
                }
                Button("Add RDP Port Forward (33890 → 3389)") {
                    var updated = ctrl.record.config
                    if !updated.portForwards.contains(where: { $0.hostPort == 33890 }) {
                        updated.portForwards.append(PortForwardRule(name: "RDP", proto: "tcp", hostPort: 33890, guestPort: 3389))
                        appState.updateConfig(updated, for: ctrl.record.bundleURL)
                    }
                }
                Button("Add SSH Port Forward (2222 → 22)") {
                    var updated = ctrl.record.config
                    if !updated.portForwards.contains(where: { $0.hostPort == 2222 }) {
                        updated.portForwards.append(PortForwardRule(name: "SSH", proto: "tcp", hostPort: 2222, guestPort: 22))
                        appState.updateConfig(updated, for: ctrl.record.bundleURL)
                    }
                }
            }

            Menu("Shared Folders") {
                Button("Share Mac Downloads") {
                    appState.sendConsoleCommand("shareDownloads", to: targetID)
                }
                Button("Share Mac Desktop") {
                    appState.sendConsoleCommand("shareDesktop", to: targetID)
                }
                Button("Copy Guest Share Path") {
                    appState.sendConsoleCommand("copySharePath", to: targetID)
                }
                Divider()
                Button("Sharing Settings...") {
                    appState.openSettings(for: targetID, tab: .networkSharing)
                }
            }

            Divider()

            Button("Configure VM Hardware...") {
                appState.openSettings(for: targetID, tab: .general)
            }
            .keyboardShortcut(",", modifiers: [.command, .option])
        } else {
            Text("No Virtual Machine Selected")
        }
    }
}

private struct AkronGuestAppsCommands: Commands {
    let appState: AppState

    var body: some Commands {
        CommandMenu("Guest Apps") {
            GuestAppsMenuBody(appState: appState)
        }
    }
}

private struct GuestAppsMenuBody: View {
    @ObservedObject var appState: AppState

    var body: some View {
        if let targetID = appState.activeConsoleVMID ?? appState.selectedVMID,
           let ctrl = appState.controller(for: targetID),
           ctrl.runtimeState == .running {
            ForEach(GuestAppPreset.allCases) { preset in
                Button(preset.title) {
                    appState.coherenceManager.launchGuestApp(preset, on: ctrl)
                }
            }
            Divider()
            Button(appState.coherenceManager.isCoherenceActive(for: targetID) ? "Exit Coherence Mode" : "Enter Coherence Mode") {
                appState.toggleCoherence(for: targetID)
            }
        } else {
            Text("Start a VM to launch Guest Apps")
        }
    }
}

private struct EmptyConsoleAutoCloseView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            view.window?.orderOut(nil)
            view.window?.close()
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
