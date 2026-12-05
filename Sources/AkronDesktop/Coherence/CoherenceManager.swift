import AppKit
import Combine
import Foundation
import SwiftUI
import AkronCore

final class CoherenceAgentTransport: @unchecked Sendable {
    private let lock = NSLock()
    private let sendQueue = DispatchQueue(label: "com.akron.coherence.send", qos: .userInteractive)
    private var shouldRun = false
    private var activeFD: Int32 = -1

    var onConnectionChanged: (@Sendable (Bool) -> Void)?
    var onAgentVersion: (@Sendable (String) -> Void)?
    var onWindowsUpdate: (@Sendable ([CoherenceGuestWindow]) -> Void)?

    func start(unixSocketPath: String, fallbackTCPPort: Int) {
        stop()
        lock.lock()
        shouldRun = true
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var framer = CoherenceLineFramer()
            while let self, self.isRunning() {
                guard let fd = Self.connectUnixOrTCP(unixPath: unixSocketPath, tcpPort: fallbackTCPPort) else {
                    Thread.sleep(forTimeInterval: 1.0)
                    continue
                }
                self.lock.lock()
                self.activeFD = fd
                self.lock.unlock()
                self.onConnectionChanged?(true)

                var buf = [UInt8](repeating: 0, count: 16384)
                while self.isRunning() {
                    let n = Darwin.recv(fd, &buf, buf.count, 0)
                    if n <= 0 { break }
                    let envelopes = framer.append(Data(buf[0..<n]))
                    for env in envelopes {
                        if let ver = env.agentVersion, !ver.isEmpty {
                            self.onAgentVersion?(ver)
                        }
                    }
                    if let latest = envelopes.last(where: { $0.type == "windows" }), let wins = latest.windows {
                        self.onWindowsUpdate?(wins)
                    }
                }

                self.lock.lock()
                if self.activeFD == fd { self.activeFD = -1 }
                self.lock.unlock()
                Darwin.close(fd)
                self.onConnectionChanged?(false)
                Thread.sleep(forTimeInterval: 0.6)
            }
        }
    }

    func stop() {
        lock.lock()
        shouldRun = false
        let fd = activeFD
        activeFD = -1
        lock.unlock()
        if fd >= 0 {
            // The reader loop closes the descriptor; closing it here as well was a double close.
            Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    func send(_ data: Data) {
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let fd = self.activeFD
            self.lock.unlock()
            guard fd >= 0 else { return }
            _ = data.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress!, data.count, 0)
            }
        }
    }

    private func isRunning() -> Bool {
        lock.lock()
        let v = shouldRun
        lock.unlock()
        return v
    }

    private static func connectUnixOrTCP(unixPath: String, tcpPort: Int) -> Int32? {
        if FileManager.default.fileExists(atPath: unixPath),
           let unixFD = openUnixSocket(path: unixPath) {
            return unixFD
        }
        if tcpPort > 0, let tcpFD = openTCPClient(port: tcpPort) {
            return tcpFD
        }
        return nil
    }

    private static func openUnixSocket(path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd); return nil
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: bytes.count) { dst in
                for i in 0..<bytes.count { dst[i] = bytes[i] }
            }
        }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            close(fd); return nil
        }
        return fd
    }

    private static func openTCPClient(port: Int) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard res == 0 else {
            close(fd); return nil
        }
        return fd
    }
}

/// Runtime Coherence connection + window state for a single running VM.
@MainActor
final class CoherenceSessionState: ObservableObject {
    let vmID: UUID
    let vmName: String
    let osFamily: OSFamily
    @Published var isAgentConnected: Bool = false
    @Published var guestWindows: [CoherenceGuestWindow] = []
    @Published var lastError: String?

    let rfbClient = RFBClient()
    let agentTransport = CoherenceAgentTransport()
    var appWindowsByHWND: [Int64: CoherenceAppWindowController] = [:]
    var smartFallbackWindow: CoherenceAppWindowController?
    var dockWindow: NSPanel?
    weak var hiddenConsoleWindow: NSWindow?
    var frameCancellable: AnyCancellable?
    var hideTaskbar: Bool

    init(vmID: UUID, vmName: String, osFamily: OSFamily, hideTaskbar: Bool) {
        self.vmID = vmID
        self.vmName = vmName
        self.osFamily = osFamily
        self.hideTaskbar = hideTaskbar
    }
}

/// Manages Akron Coherence Mode (`⌃⌘C`) sessions across VMs, bridging `org.akron.coherence.0`
/// VirtIO-Serial / SLIRP TCP agent messages with cropped `RFBClient` macOS app windows
/// and seamless Zero-Agent fallback.
@MainActor
final class CoherenceManager: ObservableObject {
    @Published var activeSessions: [UUID: CoherenceSessionState] = [:]

    private var onboardingWindow: NSWindow?
    private weak var appStateRef: AppState?

    func bind(appState: AppState) {
        self.appStateRef = appState
    }

    func isCoherenceActive(for vmID: UUID) -> Bool {
        activeSessions[vmID] != nil
    }

    func toggleCoherence(for controller: VMController, appState: AppState) {
        if isCoherenceActive(for: controller.record.id) {
            exitCoherence(for: controller.record.id)
        } else {
            enterCoherence(for: controller, appState: appState)
        }
    }

    func enterCoherence(for controller: VMController, appState: AppState) {
        self.appStateRef = appState
        let vmID = controller.record.id
        if isCoherenceActive(for: vmID) {
            return
        }

        if !controller.runtimeState.isActive {
            controller.start()
        }

        let session = CoherenceSessionState(
            vmID: vmID,
            vmName: controller.record.config.name,
            osFamily: controller.record.config.osFamily,
            hideTaskbar: appState.preferences.coherenceHideTaskbar
        )
        activeSessions[vmID] = session

        // Hide exact Console window while Coherence is active (identifier-first lookup)
        let consoleIdentifier = "vm-console-\(vmID.uuidString)"
        if let consoleWin = NSApp.windows.first(where: { win in
            win.identifier?.rawValue == consoleIdentifier ||
            (win.title == controller.record.config.name
                && !win.title.contains("Akron Desktop")
                && win.identifier?.rawValue != "coherence-dock-\(vmID.uuidString)")
        }) {
            session.hiddenConsoleWindow = consoleWin
            consoleWin.orderOut(nil)
        }

        if let backend = controller.qemuBackend {
            session.rfbClient.clipboardSyncEnabled = controller.record.config.enableClipboardSharing
            session.rfbClient.guestAgentRPCPort = backend.agentExecTCPPort
            session.rfbClient.guestAgentCoherencePort = backend.coherenceTCPPort
            session.rfbClient.spiceClipboardProbe = { [weak backend] in backend?.isSpiceClipboardChannelOpen() }
            session.rfbClient.connect(unixSocketPath: backend.vncSocketURL.path)
            startAgentSocketLoop(
                session: session,
                controller: controller,
                appState: appState,
                unixSocketPath: backend.coherenceSocketURL.path,
                fallbackTCPPort: backend.coherenceTCPPort
            )
        }

        // Open Smart Fallback (or chromeless AVF live window for Linux/macOS AVF VMs)
        let smart = makeFallbackWindow(session: session, controller: controller)
        session.smartFallbackWindow = smart
        smart.showWindow(nil)
        smart.window?.makeKeyAndOrderFront(nil)

        // Open Floating Glossy Emerald Carbon-Fiber Coherence Dock
        showFloatingDock(for: session, controller: controller, appState: appState)

        // Subscribe to Metal/RFB framebuffer updates for QEMU VMs (AVF embeds live VZVirtualMachineView directly)
        if controller.qemuBackend != nil {
            session.frameCancellable = session.rfbClient.$frameCount
                .receive(on: RunLoop.main)
                .sink { [weak self, weak session, weak controller] _ in
                    guard let self, let session, let controller else { return }
                    self.refreshWindows(session: session, controller: controller)
                }
        }

        if appState.preferences.showCoherenceOnboarding {
            presentOnboardingGuide(appState: appState)
        }
    }

    func exitCoherence(for vmID: UUID) {
        guard let session = activeSessions.removeValue(forKey: vmID) else { return }
        if session.isAgentConnected {
            sendCommand(.setCoherenceChrome(hideTaskbar: false), on: session)
        }
        session.agentTransport.stop()

        session.frameCancellable?.cancel()
        session.rfbClient.disconnect()

        for winCtrl in session.appWindowsByHWND.values {
            winCtrl.window?.orderOut(nil)
            winCtrl.close()
        }
        session.appWindowsByHWND.removeAll()

        session.smartFallbackWindow?.window?.orderOut(nil)
        session.smartFallbackWindow?.close()
        session.smartFallbackWindow = nil

        session.dockWindow?.orderOut(nil)
        session.dockWindow?.close()
        session.dockWindow = nil

        if let consoleWin = session.hiddenConsoleWindow {
            consoleWin.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func exitAllCoherence() {
        for vmID in Array(activeSessions.keys) {
            exitCoherence(for: vmID)
        }
    }

    func launchGuestApp(_ preset: GuestAppPreset, on controller: VMController) {
        let cmd = preset.command(for: controller.record.config.osFamily)
        launchGuestCommand(cmd, on: controller)
    }

    func launchGuestCommand(_ command: String, on controller: VMController) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let vmID = controller.record.id
        if let session = activeSessions[vmID], session.isAgentConnected {
            sendCommand(.launchApp(command: trimmed), on: session)
            return
        }

        // Instant fallback via QMP Win+R + keystrokes (works without agent!)
        guard controller.runtimeState == .running else { return }
        if controller.record.config.osFamily == .windows11 {
            controller.sendWinCombo("r")
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 420_000_000)
                if let rfb = self?.activeSessions[vmID]?.rfbClient, rfb.isConnected {
                    rfb.typeTextAsKeystrokes(trimmed + "\n")
                }
            }
        }
    }

    func presentOnboardingGuide(appState: AppState) {
        self.appStateRef = appState
        if let existing = onboardingWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = CoherenceOnboardingSheet(
            appState: appState,
            glossPreset: appState.preferences.carbonGlossPreset,
            accent: AkronBrand.accentColor(hex: appState.preferences.accentThemeHex)
        ) { [weak self] in
            self?.dismissOnboardingGuide()
        }

        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 396)

        let panel = KeyableOnboardingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 396),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.level = .floating
        panel.contentView = host
        panel.center()
        panel.isReleasedWhenClosed = false
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.onboardingWindow = panel
    }

    func dismissOnboardingGuide() {
        onboardingWindow?.orderOut(nil)
        onboardingWindow?.close()
        onboardingWindow = nil
    }

    // MARK: - Private Compositor Helpers

    private func makeFallbackWindow(session: CoherenceSessionState, controller: VMController) -> CoherenceAppWindowController {
        CoherenceAppWindowController(
            vmID: session.vmID,
            vmName: session.vmName,
            guestWindow: nil,
            rfbClient: session.rfbClient,
            controller: controller,
            onFocus: { _ in },
            onMoveResize: { _, _, _, _, _ in },
            onCloseGuest: { _ in },
            onExitCoherence: { [weak self] in
                self?.exitCoherence(for: session.vmID)
            }
        )
    }

    private func showFloatingDock(for session: CoherenceSessionState, controller: VMController, appState: AppState) {
        let dockView = CoherenceDockHostView(
            session: session,
            controller: controller,
            onLaunchPreset: { [weak self] preset in
                self?.launchGuestApp(preset, on: controller)
            },
            onRunPrompt: { [weak self] cmd in
                self?.launchGuestCommand(cmd, on: controller)
            },
            onInstallAgent: { [weak appState, weak controller] in
                guard let appState, let controller else { return }
                Task {
                    do {
                        _ = try await controller.prepareAndMountGuestTools(downloadManager: appState.downloadManager)
                    } catch {
                        appState.bannerError = error.localizedDescription
                    }
                }
            },
            onShowOnboarding: { [weak self, weak appState] in
                guard let appState else { return }
                self?.presentOnboardingGuide(appState: appState)
            },
            onExitCoherence: { [weak self] in
                self?.exitCoherence(for: session.vmID)
            }
        )

        let hosting = NSHostingView(rootView: dockView)
        let size = hosting.fittingSize
        let panelWidth = max(640, size.width)
        let panelHeight = max(62, size.height)
        let vf = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(x: vf.midX - panelWidth * 0.5, y: vf.minY + 18)

        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: panelWidth, height: panelHeight)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.identifier = NSUserInterfaceItemIdentifier("coherence-dock-\(session.vmID.uuidString)")
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hosting
        panel.orderFrontRegardless()
        session.dockWindow = panel
    }

    private func refreshWindows(session: CoherenceSessionState, controller: VMController) {
        if session.isAgentConnected && !session.guestWindows.isEmpty {
            session.smartFallbackWindow?.window?.orderOut(nil)

            let visible = session.guestWindows.filter { !$0.isMinimized }
            let visibleIDs = Set(visible.map(\.hwnd))

            // Close stale Mac windows no longer open in guest
            for (hwnd, ctrl) in session.appWindowsByHWND where !visibleIDs.contains(hwnd) {
                ctrl.window?.orderOut(nil)
                ctrl.close()
                session.appWindowsByHWND.removeValue(forKey: hwnd)
            }

            // Spawn / update live native macOS windows per guest HWND
            for gw in visible {
                if let existing = session.appWindowsByHWND[gw.hwnd] {
                    existing.updateFrame(guestWindow: gw, hideTaskbar: session.hideTaskbar)
                } else {
                    let ctrl = CoherenceAppWindowController(
                        vmID: session.vmID,
                        vmName: session.vmName,
                        guestWindow: gw,
                        rfbClient: session.rfbClient,
                        controller: controller,
                        onFocus: { [weak self, weak session] hwnd in
                            guard let self, let session else { return }
                            self.sendCommand(.focusWindow(hwnd: hwnd), on: session)
                        },
                        onMoveResize: { [weak self, weak session] hwnd, x, y, w, h in
                            guard let self, let session else { return }
                            self.sendCommand(.moveResizeWindow(hwnd: hwnd, x: x, y: y, width: w, height: h), on: session)
                        },
                        onCloseGuest: { [weak self, weak session] hwnd in
                            guard let self, let session else { return }
                            self.sendCommand(.closeWindow(hwnd: hwnd), on: session)
                        },
                        onExitCoherence: { [weak self] in
                            self?.exitCoherence(for: session.vmID)
                        }
                    )
                    session.appWindowsByHWND[gw.hwnd] = ctrl
                    ctrl.updateFrame(guestWindow: gw, hideTaskbar: session.hideTaskbar)
                    ctrl.showWindow(nil)
                }
            }
        } else {
            session.smartFallbackWindow?.updateFrame(guestWindow: nil, hideTaskbar: session.hideTaskbar)
            if session.smartFallbackWindow?.window?.isVisible == false {
                session.smartFallbackWindow?.showWindow(nil)
            }
        }
    }

    // MARK: - Coherence Socket Client (VirtIO-Serial + SLIRP TCP Fallback)

    private func startAgentSocketLoop(
        session: CoherenceSessionState,
        controller: VMController,
        appState: AppState,
        unixSocketPath: String,
        fallbackTCPPort: Int
    ) {
        session.agentTransport.onConnectionChanged = { [weak self, weak session] connected in
            Task { @MainActor [weak self, weak session] in
                guard let self, let session else { return }
                session.isAgentConnected = connected
                if connected {
                    self.sendCommand(.setCoherenceChrome(hideTaskbar: session.hideTaskbar), on: session)
                    if controller.record.config.enableCamera,
                       let camPort = controller.qemuBackend?.cameraUSBIPPort, camPort > 0 {
                        self.sendCommand(.attachCamera(port: camPort), on: session)
                    }
                }
            }
        }
        session.agentTransport.onAgentVersion = { [weak controller, weak appState] version in
            Task { @MainActor [weak controller, weak appState] in
                guard let controller, let appState else { return }
                let previous = controller.detectedGuestToolsVersion
                controller.detectedGuestToolsVersion = version
                if previous != version,
                   let currentVer = SemanticVersion(string: version),
                   let targetVer = SemanticVersion(string: CoherenceProtocol.currentGuestAgentVersion),
                   currentVer < targetVer,
                   appState.preferences.autoUpdateGuestTools {
                    // 2.2.0 agents ignore updateGuestTools on this channel; updateGuestAgent()
                    // mounts the new disc and starts the installer in a way every version accepts.
                    await controller.updateGuestAgent()
                }
            }
        }
        session.agentTransport.onWindowsUpdate = { [weak session] wins in
            Task { @MainActor [weak session] in
                session?.guestWindows = wins
            }
        }
        session.agentTransport.start(unixSocketPath: unixSocketPath, fallbackTCPPort: fallbackTCPPort)
    }

    private func sendCommand(_ command: CoherenceHostCommand, on session: CoherenceSessionState) {
        guard let data = try? command.encodedJSONLine() else { return }
        session.agentTransport.send(data)
    }
}

private struct CoherenceDockHostView: View {
    @ObservedObject var session: CoherenceSessionState
    let controller: VMController
    let onLaunchPreset: (GuestAppPreset) -> Void
    let onRunPrompt: (String) -> Void
    let onInstallAgent: () -> Void
    let onShowOnboarding: () -> Void
    let onExitCoherence: () -> Void

    var body: some View {
        CoherenceDockPillView(
            vmName: session.vmName,
            isAgentConnected: session.isAgentConnected,
            isWindowsGuest: session.osFamily.isWindows,
            windowCount: session.guestWindows.count,
            onLaunchPreset: onLaunchPreset,
            onRunPrompt: onRunPrompt,
            onInstallAgent: onInstallAgent,
            onShowOnboarding: onShowOnboarding,
            onExitCoherence: onExitCoherence
        )
    }
}

private final class KeyableOnboardingWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
