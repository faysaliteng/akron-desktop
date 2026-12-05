import AppKit
import Combine
import CoreGraphics
import SwiftUI
import Virtualization
import AkronCore

struct VMConsoleWindowRoot: View {
    @EnvironmentObject private var appState: AppState
    let vmID: UUID

    var body: some View {
        if let controller = appState.controller(for: vmID) {
            VMConsoleView(controller: controller)
                .environmentObject(appState)
                .navigationTitle(controller.record.config.name)
        } else {
            ContentUnavailableView(
                "Virtual Machine Not Found",
                systemImage: "exclamationmark.triangle",
                description: Text("This VM may have been deleted.")
            )
        }
    }
}

// MARK: - Window Chrome & Zero-Black-Bar Aspect Coordinator

@MainActor
private final class ConsoleWindowCoordinator: NSObject, ObservableObject, NSWindowDelegate {
    weak var window: NSWindow?
    @Published var isFullScreen: Bool = false
    @Published var lockAspectRatio: Bool = true
    @Published var dynamicResizeOnDrag: Bool = false

    var headerHeight: CGFloat { isFullScreen ? 0 : 32 }
    var guestWidth: Int = 0
    var guestHeight: Int = 0
    private var lastAutoSnappedResolution: String = ""
    private var liveResizeHandler: ((_ width: Int, _ height: Int) -> Void)?

    func attach(
        to window: NSWindow,
        vmID: UUID,
        vmTitle: String,
        onLiveResizeEnd: @escaping (_ width: Int, _ height: Int) -> Void
    ) {
        self.liveResizeHandler = onLiveResizeEnd
        window.identifier = NSUserInterfaceItemIdentifier("vm-console-\(vmID.uuidString)")
        window.title = vmTitle
        guard self.window !== window else { return }
        self.window = window
        window.delegate = self
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.toolbar = nil
        window.isMovableByWindowBackground = false
        window.backgroundColor = NSColor(calibratedRed: 0.035, green: 0.058, blue: 0.047, alpha: 1.0)
        isFullScreen = window.styleMask.contains(.fullScreen)
    }

    func updateGuestResolution(width: Int, height: Int, autoSnapIfFirstTime: Bool) {
        guard width >= 640, height >= 480 else { return }
        let resKey = "\(width)x\(height)"
        guestWidth = width
        guestHeight = height
        if autoSnapIfFirstTime && resKey != lastAutoSnappedResolution && lockAspectRatio && !dynamicResizeOnDrag && !isFullScreen {
            let isVeryFirst = lastAutoSnappedResolution.isEmpty
            lastAutoSnappedResolution = resKey
            snapToGuestAspectRatio(centerWindow: isVeryFirst)
        }
    }

    func snapToGuestAspectRatio(centerWindow: Bool = false) {
        guard let window, !isFullScreen else { return }
        let gw = guestWidth > 0 ? guestWidth : 1920
        let gh = guestHeight > 0 ? guestHeight : 1200
        let aspect = CGFloat(gw) / CGFloat(gh)
        let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let headH = headerHeight
        let maxW = max(760, visible.width * 0.86)
        let maxCanvasH = max(460, visible.height * 0.86 - headH)

        var canvasH = floor(maxCanvasH)
        var canvasW = floor(canvasH * aspect)
        if canvasW > maxW {
            canvasW = floor(maxW)
            canvasH = floor(canvasW / aspect)
        }
        let targetContent = NSSize(width: canvasW, height: canvasH + headH)
        window.setContentSize(targetContent)
        if centerWindow {
            let newFrame = window.frame
            let x = visible.midX - newFrame.width * 0.5
            let y = visible.midY - newFrame.height * 0.5
            window.setFrameOrigin(NSPoint(x: x, y: y))
        }
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard lockAspectRatio && !dynamicResizeOnDrag && !isFullScreen && guestWidth > 0 && guestHeight > 0 else {
            return frameSize
        }
        let chromeW = sender.frame.width - sender.contentRect(forFrameRect: sender.frame).width
        let chromeH = sender.frame.height - sender.contentRect(forFrameRect: sender.frame).height
        let contentW = max(720, frameSize.width - chromeW)
        let targetCanvasH = (contentW * CGFloat(guestHeight) / CGFloat(guestWidth)).rounded()
        let contentH = targetCanvasH + headerHeight
        return NSSize(width: contentW + chromeW, height: contentH + chromeH)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard dynamicResizeOnDrag, !isFullScreen, let window else { return }
        let contentSize = window.contentRect(forFrameRect: window.frame).size
        let backing = window.backingScaleFactor
        let targetW = Int((contentSize.width * backing).rounded())
        let targetH = Int((max(400, contentSize.height - headerHeight) * backing).rounded())
        liveResizeHandler?(targetW, targetH)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        isFullScreen = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        isFullScreen = false
    }
}

private struct ConsoleWindowConfigurator: NSViewRepresentable {
    let coordinator: ConsoleWindowCoordinator
    let vmID: UUID
    let vmTitle: String
    let onLiveResizeEnd: (_ width: Int, _ height: Int) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            if let window = view?.window {
                coordinator.attach(to: window, vmID: vmID, vmTitle: vmTitle, onLiveResizeEnd: onLiveResizeEnd)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            if let window = nsView?.window {
                coordinator.attach(to: window, vmID: vmID, vmTitle: vmTitle, onLiveResizeEnd: onLiveResizeEnd)
            }
        }
    }
}

private struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragNSView {
        DragNSView()
    }
    func updateNSView(_ nsView: DragNSView, context: Context) {}

    final class DragNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
    }
}

// MARK: - Main Console View

struct VMConsoleView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var controller: VMController
    @StateObject private var rfbClient = RFBClient()
    @StateObject private var windowCoord = ConsoleWindowCoordinator()

    @State private var capturesSystemKeys: Bool = true
    @State private var showBootHint: Bool = true
    @State private var showSerialPane: Bool = false
    @State private var showProHUD: Bool = false
    @State private var showTelemetryPopover: Bool = false
    @State private var showLocalSettings: Bool = false
    @State private var fullScreenHeaderHovered: Bool = false
    @State private var serialLogText: String = ""
    @State private var hostVMView: VZVirtualMachineView?
    @State private var scaleMode: ConsoleScaleMode = .fit
    @State private var confirmForceOffAlert: Bool = false
    @State private var connectedUSBDevices: [HostUSBDevice] = []
    @State private var hostCameras: [HostCameraDevice] = []
    @State private var toastMessage: String?
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var tickCount: Int = 0

    private let refreshTimer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            if !windowCoord.isFullScreen {
                integratedHeaderBar
            }

            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    ZStack {
                        Color.black

                        if let backend = controller.qemuBackend, controller.runtimeState.isActive {
                            RFBDisplayViewRepresentable(
                                rfbClient: rfbClient,
                                controller: controller,
                                scaleMode: scaleMode
                            )
                            .onAppear {
                                rfbClient.clipboardSyncEnabled = controller.record.config.enableClipboardSharing
                                rfbClient.guestAgentRPCPort = backend.agentExecTCPPort
                                rfbClient.guestAgentCoherencePort = backend.coherenceTCPPort
                                rfbClient.spiceClipboardProbe = { backend.isSpiceClipboardChannelOpen() }
                                rfbClient.connect(unixSocketPath: backend.vncSocketURL.path)
                            }
                            .onChange(of: controller.runtimeState) { _, newState in
                                if newState == .running && !rfbClient.isConnected {
                                    rfbClient.clipboardSyncEnabled = controller.record.config.enableClipboardSharing
                                    rfbClient.connect(unixSocketPath: backend.vncSocketURL.path)
                                }
                            }
                            .onChange(of: "\(rfbClient.framebufferWidth)x\(rfbClient.framebufferHeight)") { _, _ in
                                windowCoord.updateGuestResolution(
                                    width: rfbClient.framebufferWidth,
                                    height: rfbClient.framebufferHeight,
                                    autoSnapIfFirstTime: true
                                )
                            }
                            .onDisappear {
                                if let img = rfbClient.currentImage {
                                    controller.saveThumbnail(from: img)
                                }
                                rfbClient.disconnect()
                            }

                            if rfbClient.currentImage == nil {
                                VStack(spacing: 14) {
                                    ProgressView()
                                        .controlSize(.large)
                                        .tint(AkronBrand.emeraldBright)
                                    Text("Starting Apple Silicon Metal + HVF Display...")
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(.white.opacity(0.85))
                                }
                                .allowsHitTesting(false)
                            }
                        } else if let vm = controller.virtualMachine, controller.runtimeState.isActive {
                            VZVirtualMachineViewRepresentable(
                                virtualMachine: vm,
                                capturesSystemKeys: capturesSystemKeys,
                                autoResizeDisplay: controller.record.config.display.autoResize,
                                onViewReady: { view in
                                    hostVMView = view
                                    controller.attachedAVFView = view
                                }
                            )
                        } else {
                            stoppedOverlay
                        }
                    }
                    .frame(minHeight: 360)
                    .overlay(alignment: .topTrailing) {
                        // Optional Floating Corner Pro Telemetry HUD Pill (off by default)
                        if showProHUD && controller.runtimeState == .running {
                            floatingProHUD
                                .padding(12)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .top) {
                        // Boot CD banner (only shown when explicitly booting CD First)
                        if showBootHint && controller.record.config.isoPath != nil && controller.runtimeState == .running && controller.record.config.bootOrder == .cdFirst {
                            HStack(spacing: 10) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundStyle(AkronBrand.emeraldBright)
                                Text("Boot Order is CD First. Switch to 'Primary Disk First' once OS setup finishes.")
                                    .font(.caption)
                                if controller.record.config.osFamily == .windows11 {
                                    Button("Space") { sendSpaceKeyToVMView() }
                                        .controlSize(.mini)
                                }
                                Button("Dismiss") { showBootHint = false }
                                    .buttonStyle(.link)
                                    .font(.caption)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.top, 10)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        // Auto-dismissing Floating Toast Banner
                        if let toastMessage {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(AkronBrand.cyan)
                                Text(toastMessage)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color.black.opacity(0.78), in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.75))
                            .shadow(radius: 8)
                            .padding(.bottom, 16)
                            .allowsHitTesting(false)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }

                    if showSerialPane {
                        Divider()
                        serialConsoleDrawer
                            .frame(height: 190)
                    }
                }

                // Auto-hiding top hover zone & reveal bar when in Full Screen (strictly top edge, never spans screen height)
                if windowCoord.isFullScreen {
                    Group {
                        if fullScreenHeaderHovered {
                            integratedHeaderBar
                                .transition(.move(edge: .top).combined(with: .opacity))
                        } else {
                            Color.clear
                                .frame(maxWidth: .infinity)
                                .frame(height: 6)
                                .contentShape(Rectangle())
                        }
                    }
                    .onHover { hovering in
                        withAnimation(.easeInOut(duration: 0.16)) {
                            fullScreenHeaderHovered = hovering
                        }
                    }
                }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(
            ConsoleWindowConfigurator(
                coordinator: windowCoord,
                vmID: controller.record.id,
                vmTitle: controller.record.config.name
            ) { w, h in
                rfbClient.requestGuestResolution(width: w, height: h)
            }
        )
        .sheet(isPresented: $showLocalSettings) {
            VMSettingsView(record: controller.record)
                .environmentObject(appState)
        }
        .confirmationDialog("Force Power Off \"\(controller.record.config.name)\"?", isPresented: $confirmForceOffAlert) {
            Button("Force Power Off", role: .destructive) {
                controller.forceStop()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Unsaved data inside the guest OS may be lost.")
        }
        .onAppear {
            refreshHostDevices()
            appState.activeConsoleVMID = controller.record.id
            scaleMode = controller.record.config.consoleScaleMode
            windowCoord.updateGuestResolution(
                width: controller.record.config.display.width,
                height: controller.record.config.display.height,
                autoSnapIfFirstTime: true
            )
            if !controller.runtimeState.isActive {
                controller.start()
            }
            refreshSerialLog()
        }
        .onDisappear {
            if appState.activeConsoleVMID == controller.record.id {
                appState.activeConsoleVMID = nil
            }
            if let img = rfbClient.currentImage {
                controller.saveThumbnail(from: img)
            }
            rfbClient.disconnect()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            // Menu commands (Pause, Force Power Off, screenshot, type clipboard...) target
            // activeConsoleVMID; it must follow the focused console, not the last one opened.
            if let win = note.object as? NSWindow, win === windowCoord.window {
                appState.activeConsoleVMID = controller.record.id
            }
        }
        .onChange(of: appState.consoleCommandSignal) { _, sig in
            guard let sig, sig.vmID == controller.record.id else { return }
            handleConsoleCommand(sig.action)
        }
        .onReceive(refreshTimer) { _ in
            tickCount += 1
            if showSerialPane {
                refreshSerialLog()
            }
            if controller.qemuBackend != nil && controller.runtimeState == .running {
                rfbClient.syncHostClipboardIfNeeded()
                rfbClient.tickGuestClipboard()
                if tickCount % 15 == 0, let img = rfbClient.currentImage {
                    controller.saveThumbnail(from: img)
                }
            }
        }
    }

    // MARK: - Unified Sleek 32pt Dark-Chrome Header Bar

    private var integratedHeaderBar: some View {
        let isCoherence = appState.coherenceManager.isCoherenceActive(for: controller.record.id)
        return ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.13, blue: 0.11),
                    Color(red: 0.05, green: 0.08, blue: 0.07)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .overlay(WindowDragArea())

            HStack(spacing: 8) {
                // Zone 1 (Leading): clears macOS traffic lights + Home + Coherence toggle
                HStack(spacing: 4) {
                    HeaderIconButton(
                        systemImage: "square.grid.2x2",
                        help: "Open Akron Control Center"
                    ) {
                        // WindowGroup opens a new window on every openWindow call; reuse the one that is
                        // already open so global sheets don't appear in several Control Centers at once.
                        if let existing = NSApp.windows.first(where: {
                            ($0.identifier?.rawValue ?? "").hasPrefix("control-center") && $0.canBecomeMain
                        }) {
                            if existing.isMiniaturized { existing.deminiaturize(nil) }
                            existing.makeKeyAndOrderFront(nil)
                        } else {
                            openWindow(id: "control-center")
                        }
                    }

                    HeaderIconButton(
                        systemImage: "squares.leading.rectangle",
                        dotColor: isCoherence ? AkronBrand.emeraldBright : nil,
                        help: isCoherence ? "Exit Coherence Mode (⌃⌘C)" : "Enter Coherence Mode (⌃⌘C)"
                    ) {
                        appState.toggleCoherence(for: controller.record.id)
                    }
                }
                .padding(.leading, windowCoord.isFullScreen ? 12 : 76)
                .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 6)

                // Zone 2 (Center): status dot + single-line VM title (never collides!)
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)
                    Text(controller.record.config.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .allowsHitTesting(false)
                .layoutPriority(1)

                Spacer(minLength: 6)

                // Zone 3 (Trailing): adaptive hardware/device strip
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 1) {
                        keyboardMenu
                        usbMenu
                        opticalMenu
                        storageMenu
                        networkMenu
                        sharedFolderMenu
                        audioOutButton
                        audioInButton
                        cameraMenu
                        displayMenu
                        snapshotAndCaptureMenu
                        telemetryPopoverButton
                        powerActionsMenu
                        HeaderIconButton(
                            systemImage: "gearshape",
                            help: "Configure VM Settings (⌥⌘,)"
                        ) {
                            appState.settingsInitialTab = .general
                            showLocalSettings = true
                        }
                    }

                    HStack(spacing: 2) {
                        keyboardMenu
                        usbMenu
                        opticalMenu
                        displayMenu
                        telemetryPopoverButton
                        powerActionsMenu
                        Menu {
                            Button("Storage Settings...") {
                                appState.settingsInitialTab = .storage
                                showLocalSettings = true
                            }
                            Button("Network & Sharing...") {
                                appState.settingsInitialTab = .networkSharing
                                showLocalSettings = true
                            }
                            Button("Snapshots...") {
                                appState.settingsInitialTab = .snapshots
                                showLocalSettings = true
                            }
                            Button("VM Settings (⌥⌘,)...") {
                                appState.settingsInitialTab = .general
                                showLocalSettings = true
                            }
                        } label: {
                            HeaderStripIconLabel(systemImage: "ellipsis.circle", dotColor: nil)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .frame(width: 26, height: 22)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 8)
            }
        }
        .frame(height: 32)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AkronBrand.emeraldBright.opacity(0.18))
                .frame(height: 0.5)
        }
    }

    private var statusDotColor: Color {
        switch controller.runtimeState {
        case .running: return Color(red: 0.18, green: 0.80, blue: 0.44)
        case .paused, .pausing, .saving, .restoring, .starting, .stopping, .installing: return .orange
        case .suspended: return AkronBrand.cyan
        case .stopped: return .gray
        case .error: return .red
        }
    }

    // MARK: - Monochrome Header Bar Items

    private var keyboardMenu: some View {
        Menu {
            Button("Send Ctrl + Alt + Del") { controller.sendCtrlAltDel() }
            Button("Send Windows / Super Key") { controller.sendWindowsKey() }
            Button("Send Win + R (Run)") { controller.sendWinCombo("r") }
            Button("Send Win + E (Explorer)") { controller.sendWinCombo("e") }
            Button("Send Win + L (Lock)") { controller.sendWinCombo("l") }
            Button("Send Task Manager (Ctrl+Shift+Esc)") { controller.sendTaskManager() }
            Button("Send Alt + Tab") { controller.sendAltTab() }
            Button("Send Alt + F4") { controller.sendAltF4() }
            Divider()
            Button("Type Host Clipboard as Keystrokes (⌘⇧V)") {
                typeHostClipboardIntoGuest()
            }
            .disabled(!rfbClient.isConnected)
            if controller.virtualMachine != nil {
                Divider()
                Toggle("Capture macOS System Keys", isOn: $capturesSystemKeys)
            }
        } label: {
            HeaderStripIconLabel(systemImage: "keyboard", dotColor: nil)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 22)
        .help("Keyboard Shortcuts & Clipboard Typing")
    }

    private var opticalMenu: some View {
        let hasISO = controller.record.config.isoPath != nil
            || controller.record.config.additionalISOPath != nil
            || !controller.attachedRuntimeISOs.isEmpty
        return Menu {
            if controller.record.config.osFamily.isLinux {
                Button("Install Linux Guest Tools, 3D Mesa & Rosetta 2") {
                    Task {
                        do {
                            _ = try await controller.prepareAndMountLinuxGuestTools()
                            showToast("Mounted akron-linux-guest-tools.iso (`AKRONLINUX`). Run install-akron-linux-tools.sh inside Linux.")
                        } catch {
                            appState.bannerError = error.localizedDescription
                        }
                    }
                }
            } else {
                Button("Install Akron Guest Tools v\(CoherenceProtocol.currentGuestAgentVersion) (VirtIO, 3D & Coherence)") {
                    Task {
                        do {
                            _ = try await controller.prepareAndMountGuestTools(downloadManager: appState.downloadManager)
                            showToast("Mounted akron-guest-tools.iso in guest Optical Drive.")
                        } catch {
                            appState.bannerError = error.localizedDescription
                            showToast("Guest Tools failed: \(error.localizedDescription)")
                        }
                    }
                }
                Button("Launch High-FPS Native RDP Session (.rdp)") {
                    do {
                        let rdpURL = try controller.launchHighFPSRDPSession()
                        NSWorkspace.shared.open(rdpURL)
                        showToast("Opened AkronHighFPS.rdp (RemoteFX AVC444 60fps)")
                    } catch {
                        showToast("RDP export failed: \(error.localizedDescription)")
                    }
                }
            }
            Divider()
            Button("Mount ISO Image...") {
                if let url = AppState.pickFile(title: "Mount ISO to VM", allowedExtensions: ["iso", "img"]) {
                    controller.attachUSBISO(url: url)
                    showToast("Mounted \(url.lastPathComponent)")
                }
            }
            .disabled(controller.runtimeState != .running)

            if controller.record.config.isoPath != nil && !controller.runtimeState.isActive {
                Button("Boot from Attached ISO Once") {
                    controller.bootOnceFromISO()
                }
            }

            if controller.qemuBackend != nil && controller.runtimeState == .running {
                Divider()
                Button("Eject Optical Disc") {
                    if let first = controller.attachedRuntimeISOs.first {
                        controller.detachUSBISO(url: first)
                    } else {
                        try? controller.qemuBackend?.ejectISO()
                    }
                    showToast("Ejected Optical Drive.")
                }
            } else if !controller.attachedRuntimeISOs.isEmpty {
                Divider()
                ForEach(controller.attachedRuntimeISOs, id: \.self) { url in
                    Button("Eject \(url.lastPathComponent)") {
                        controller.detachUSBISO(url: url)
                    }
                }
            }
        } label: {
            HeaderStripIconLabel(systemImage: "opticaldisc", dotColor: hasISO ? AkronBrand.cyan : nil)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 22)
        .help("Optical CD/DVD & Guest Tools")
    }

    private func refreshHostDevices() {
        Task {
            let (usb, cams) = await Task.detached(priority: .utility) {
                (USBDeviceManager.listConnectedDevices(), MacCameraUSBIPServer.availableCameras())
            }.value
            connectedUSBDevices = usb
            hostCameras = cams
        }
    }

    private var usbMenu: some View {
        let hasUSB = !controller.runtimeAttachedUSB.isEmpty
        return Menu {
            Button("Refresh Physical USB Devices") {
                refreshHostDevices()
            }
            Divider()
            // Never enumerate devices from body: with nothing plugged in this used to run
            // `system_profiler` synchronously on every re-render (about once a second).
            let list = connectedUSBDevices
            if list.isEmpty {
                Text("No External USB 3.0 Devices Connected")
            } else {
                ForEach(list) { dev in
                    let attached = controller.runtimeAttachedUSB.contains(where: { $0.vendorID == dev.vendorID && $0.productID == dev.productID })
                    Button {
                        controller.toggleRuntimeUSBDevice(dev)
                        showToast(attached ? "Detached \(dev.displayTitle)" : "Attached \(dev.displayTitle) to guest USB 3.0")
                    } label: {
                        HStack {
                            if attached { Image(systemName: "checkmark") }
                            Text("\(dev.displayTitle) (\(dev.vidPidHex))")
                        }
                    }
                    .disabled(controller.qemuBackend == nil || controller.runtimeState != .running)
                }
            }
            Divider()
            Button("USB & Display Settings...") {
                appState.settingsInitialTab = .displayIO
                showLocalSettings = true
            }
        } label: {
            HeaderStripIconLabel(systemImage: "cable.connector", dotColor: hasUSB ? AkronBrand.emeraldBright : nil)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 22)
        .help("Live USB 3.0 Hardware Passthrough (Wi-Fi, SDR, YubiKey, Flash)")
    }

    private var storageMenu: some View {
        Menu {
            Text("\(controller.record.config.diskSizeGB) GB \(controller.record.config.storageBus.shortLabel) (\(formatByteCount(controller.record.actualDiskBytes)) used)")
            if !controller.record.config.additionalDisks.isEmpty {
                Text("Extra Disks: \(controller.record.config.additionalDisks.count)")
            }
            Text("USB 3.0 XHCI: \(controller.record.config.enableUSBController ? "Active" : "Disabled")")
            Divider()
            Button("Storage & Disk Settings...") {
                appState.settingsInitialTab = .storage
                showLocalSettings = true
            }
        } label: {
            HeaderStripIconLabel(systemImage: "externaldrive", dotColor: controller.record.config.enableUSBController ? .green.opacity(0.85) : nil)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 22)
        .help("Virtual Disk & USB 3.0 Controller")
    }

    private var networkMenu: some View {
        let isConnectedNet: Bool = {
            if case .none = controller.record.config.networkMode { return false }
            return true
        }()
        return Menu {
            Text("Mode: \(controller.record.config.networkMode.displayName)")
            Button("Copy MAC Address (\(controller.record.config.macAddress))") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(controller.record.config.macAddress, forType: .string)
                showToast("Copied MAC \(controller.record.config.macAddress)")
            }
            if !controller.record.config.portForwards.isEmpty {
                Divider()
                ForEach(controller.record.config.portForwards) { rule in
                    Text(verbatim: "\(rule.name): \(rule.proto.uppercased()) \(rule.hostPort) → \(rule.guestPort)")
                }
            }
            Divider()
            Button("Add RDP Rule (33890 → 3389)") {
                addPortRuleIfMissing(PortForwardRule(name: "RDP", proto: "tcp", hostPort: 33890, guestPort: 3389))
            }
            Button("Add SSH Rule (2222 → 22)") {
                addPortRuleIfMissing(PortForwardRule(name: "SSH", proto: "tcp", hostPort: 2222, guestPort: 22))
            }
            Button("Network & Sharing Settings...") {
                appState.settingsInitialTab = .networkSharing
                showLocalSettings = true
            }
        } label: {
            HeaderStripIconLabel(
                systemImage: isConnectedNet ? "network" : "network.slash",
                dotColor: isConnectedNet ? .green : nil
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 22)
        .help(isConnectedNet ? "Network Connected (\(controller.record.config.networkMode.displayName))" : "Network Disconnected")
    }

    private var sharedFolderMenu: some View {
        let macFilesOn = controller.record.config.enableMacFilesSharing
        let hasShares = macFilesOn || !controller.record.config.sharedFolders.isEmpty
        return Menu {
            Button {
                let updated = !macFilesOn
                controller.updateSharedFolders(enableMacFiles: updated, customShares: controller.record.config.sharedFolders)
                showToast(updated ? "Mac Files enabled (Desktop 'Mac Files' & Z: drive)." : "Mac Files sharing paused.")
            } label: {
                Label(
                    macFilesOn ? "Mac Files Sharing: Enabled (Desktop & Z:)" : "Enable Mac Files Sharing (Desktop & Z:)",
                    systemImage: macFilesOn ? "checkmark.circle.fill" : "macbook.and.iphone"
                )
            }
            if !controller.record.config.sharedFolders.isEmpty {
                Divider()
                ForEach(controller.record.config.sharedFolders) { share in
                    Button("Open '\(share.name)' in Finder") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: share.hostPath))
                    }
                }
            }
            Divider()
            Button("Share Custom Mac Folder...") {
                if let dir = AppState.pickDirectory(title: "Choose Mac Folder to Share with Guest") {
                    shareHostFolder(dir, name: dir.lastPathComponent)
                }
            }
            Button("Copy Guest Share Path") {
                copyShareMountPath()
            }
            Divider()
            Button("Configure Shared Folders...") {
                appState.settingsInitialTab = .networkSharing
                showLocalSettings = true
            }
        } label: {
            HeaderStripIconLabel(systemImage: "folder", dotColor: hasShares ? AkronBrand.emeraldBright : nil)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 22)
        .help("Mac ↔ Guest Shared Folders ('Mac Files' & Z: Drive)")
    }

    private var audioOutButton: some View {
        let isMuted = controller.runtimeState.isActive
            ? controller.isRuntimeAudioOutputMuted
            : !controller.record.config.enableAudioOutput
        return HeaderIconButton(
            systemImage: isMuted ? "speaker.slash" : "speaker.wave.2",
            dotColor: isMuted ? nil : .green.opacity(0.85),
            help: isMuted ? "Speaker Output Muted (Click to Toggle)" : "Speaker Output Enabled (CoreAudio)"
        ) {
            if controller.runtimeState.isActive {
                controller.toggleRuntimeAudioOutput()
                showToast(controller.isRuntimeAudioOutputMuted ? "Console audio output muted." : "Console audio output unmuted.")
            } else {
                var updated = controller.record.config
                updated.enableAudioOutput.toggle()
                appState.updateConfig(updated, for: controller.record.bundleURL)
                showToast(updated.enableAudioOutput ? "Speaker output enabled." : "Speaker output disabled.")
            }
        }
    }

    private var audioInButton: some View {
        let isMuted = controller.runtimeState.isActive
            ? controller.isRuntimeAudioInputMuted
            : !controller.record.config.enableAudioInput
        return HeaderIconButton(
            systemImage: isMuted ? "mic.slash" : "mic",
            dotColor: isMuted ? nil : .green.opacity(0.85),
            help: isMuted ? "Microphone Input Muted" : "Microphone Input Enabled"
        ) {
            if controller.runtimeState.isActive {
                controller.toggleRuntimeAudioInput()
                showToast(controller.isRuntimeAudioInputMuted ? "Microphone input muted." : "Microphone input unmuted.")
            } else {
                var updated = controller.record.config
                updated.enableAudioInput.toggle()
                appState.updateConfig(updated, for: controller.record.bundleURL)
                showToast(updated.enableAudioInput ? "Microphone input enabled." : "Microphone input disabled.")
            }
        }
    }

    private var cameraMenu: some View {
        let cameras = hostCameras
        let enabled = controller.record.config.enableCamera
        return Menu {
            Text(enabled ? "Mac Camera Passthrough: Active" : "Mac Camera Passthrough: Off")
            Divider()
            Button {
                controller.switchHostCamera(uniqueID: nil)
                showToast("Camera switched to Auto (Built-in Mac Camera).")
            } label: {
                HStack {
                    Text("Auto (Built-in Mac Camera)")
                    if enabled && controller.record.config.preferredCameraUniqueID == nil {
                        Image(systemName: "checkmark")
                    }
                }
            }
            ForEach(cameras) { cam in
                Button {
                    controller.switchHostCamera(uniqueID: cam.uniqueID)
                    showToast("Camera switched to \(cam.localizedName).")
                } label: {
                    HStack {
                        Text(cam.localizedName)
                        if enabled && controller.record.config.preferredCameraUniqueID == cam.uniqueID {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            Divider()
            Button("Request macOS Camera Permission") {
                Task {
                    let ok = await MacCameraUSBIPServer.requestCameraPermissionIfNeeded()
                    showToast(ok ? "macOS Camera permission granted." : "Grant Camera permission in System Settings > Privacy.")
                }
            }
            Button(enabled ? "Disable Camera (Next Boot)" : "Enable Camera (Next Boot)") {
                var updated = controller.record.config
                updated.enableCamera.toggle()
                appState.updateConfig(updated, for: controller.record.bundleURL)
                showToast(updated.enableCamera ? "Mac Camera sharing enabled." : "Mac Camera sharing disabled.")
            }
        } label: {
            HeaderStripIconLabel(
                systemImage: enabled ? "video.fill" : "video.slash",
                dotColor: enabled ? AkronBrand.emeraldBright : nil
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 22)
        .help("Mac FaceTime & Continuity Camera Passthrough")
    }

    private var displayMenu: some View {
        Menu {
            Button("Snap Window to Guest (Zero Black Bars)  ⌘0") {
                windowCoord.snapToGuestAspectRatio()
            }
            Toggle("Lock Window Aspect Ratio", isOn: $windowCoord.lockAspectRatio)
            if rfbClient.supportsDynamicResize {
                Toggle("Dynamic Guest Resize on Window Drag", isOn: $windowCoord.dynamicResizeOnDrag)
            }
            Divider()
            Picker("Display Scaling", selection: $scaleMode) {
                Text("Fit (Proportional)").tag(ConsoleScaleMode.fit)
                Text("Fill Window").tag(ConsoleScaleMode.fill)
                Text("1:1 Native Pixels").tag(ConsoleScaleMode.pixel1x)
            }
            .onChange(of: scaleMode) { _, mode in
                var updated = controller.record.config
                updated.consoleScaleMode = mode
                appState.updateConfig(updated, for: controller.record.bundleURL)
            }
            Divider()
            Section("Guest Resolution") {
                ForEach(DisplayConfig.presets, id: \.label) { preset in
                    Button {
                        applyResolutionPreset(width: preset.width, height: preset.height)
                    } label: {
                        HStack {
                            Text(preset.label)
                            if (rfbClient.framebufferWidth > 0 ? rfbClient.framebufferWidth : controller.record.config.display.width) == preset.width &&
                               (rfbClient.framebufferHeight > 0 ? rfbClient.framebufferHeight : controller.record.config.display.height) == preset.height {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            Divider()
            Button(windowCoord.isFullScreen ? "Exit Full Screen" : "Enter Full Screen") {
                (windowCoord.window ?? NSApp.keyWindow)?.toggleFullScreen(nil)
            }
        } label: {
            HeaderStripIconLabel(systemImage: "display", dotColor: nil)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 22)
        .help("Display Scaling, Aspect Lock & Retina Resolution")
    }

    private var snapshotAndCaptureMenu: some View {
        Menu {
            Button("Save Screenshot to Desktop  ⌘⇧S") {
                captureScreenshotToDesktop()
            }
            .disabled(!controller.runtimeState.isActive)

            Button("Copy Guest Screen to Clipboard") {
                copyGuestScreenToClipboard()
            }
            .disabled(rfbClient.currentImage == nil && controller.virtualMachine == nil)

            Divider()

            Button("Take Instant Live Snapshot  ⌘⌥S") {
                takeInstantLiveSnapshot()
            }

            if !controller.record.config.snapshots.isEmpty {
                Divider()
                ForEach(controller.record.config.snapshots.prefix(5)) { snap in
                    Text("• \(snap.name) (\(formatByteCount(snap.sizeBytes)))")
                }
            }
            Button("Manage APFS Snapshots...") {
                appState.settingsInitialTab = .snapshots
                showLocalSettings = true
            }
        } label: {
            HeaderStripIconLabel(systemImage: "camera.viewfinder", dotColor: nil)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 22)
        .help("Screenshots & Instant APFS CoW Snapshots")
    }

    private var telemetryPopoverButton: some View {
        HeaderIconButton(
            systemImage: "waveform.path.ecg",
            dotColor: (showProHUD || showSerialPane) ? AkronBrand.cyan : nil,
            help: "Live Hypervisor Telemetry, Sparkline & Serial Console"
        ) {
            showTelemetryPopover.toggle()
        }
        .popover(isPresented: $showTelemetryPopover, arrowEdge: .bottom) {
            proTelemetryPopoverContent
        }
    }

    private var powerActionsMenu: some View {
        let isRunning = controller.runtimeState == .running
        let isActive = controller.runtimeState.isActive
        return Menu {
            if controller.runtimeState == .paused {
                Button("Resume VM") { controller.resume() }
            } else if !isActive {
                Button(controller.runtimeState == .suspended ? "Resume from Saved State" : "Start VM") {
                    controller.start()
                }
            }
            if isRunning {
                Button("Pause") { controller.pause() }
            }
            if isRunning || controller.runtimeState == .paused {
                Button("Suspend State to Disk") { controller.suspend() }
                Button("Restart Guest") { controller.restartGuest() }
                Divider()
                Button("Shut Down Gracefully") { controller.requestGracefulStop() }
            } else if isActive {
                Text("Shutting Down / Transitioning...")
            }
            if isActive {
                Button("Force Power Off", role: .destructive) {
                    if controller.runtimeState == .stopping || !appState.preferences.confirmBeforeForceOff {
                        controller.forceStop()
                    } else {
                        confirmForceOffAlert = true
                    }
                }
            }
        } label: {
            HeaderStripIconLabel(
                systemImage: isActive ? "power" : "play.fill",
                dotColor: isRunning ? .green : (isActive ? .orange : nil)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 22)
        .help("VM Power Controls (Pause, Suspend, Restart, Shut Down)")
    }

    // MARK: - Pro Telemetry Popover & Optional Corner HUD

    private var proTelemetryPopoverContent: some View {
        let fbW = rfbClient.framebufferWidth > 0 ? rfbClient.framebufferWidth : controller.record.config.display.width
        let fbH = rfbClient.framebufferHeight > 0 ? rfbClient.framebufferHeight : controller.record.config.display.height
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(
                    controller.record.config.resolvedHypervisorEngine == .qemuHVF ? "Apple HVF + QEMU Engine" : "Apple Virtualization.framework",
                    systemImage: "bolt.shield.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(AkronBrand.cyan)
                Spacer()
                StatusPillView(state: controller.runtimeState)
            }

            // 30-sample Live CPU Sparkline
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: String(format: "Guest CPU Load: %.0f%% (%d vCPU)", controller.cpuUsagePercent, controller.record.config.cpuCount))
                        .font(.caption.weight(.medium))
                    Spacer()
                    Text(verbatim: "\(fbW)×\(fbH) @ \(rfbClient.estimatedFPS) fps")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                CPUSparklineView(samples: controller.cpuHistory, maxCPU: Double(max(1, controller.record.config.cpuCount) * 100))
                    .frame(height: 36)
            }

            // RAM & Disk Metrics
            VStack(alignment: .leading, spacing: 4) {
                let ramMB = controller.qemuBackend != nil ? controller.memoryResidentMB : controller.record.config.memoryMB
                HStack {
                    Text(verbatim: "Host RSS / Guest RAM: \(ramMB) / \(controller.record.config.memoryMB) MB")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                HStack {
                    Text(verbatim: "Disk: \(controller.record.config.diskSizeGB) GB \(controller.record.config.storageBus.shortLabel) (\(formatByteCount(controller.record.actualDiskBytes)) allocated)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                if !controller.record.config.portForwards.isEmpty {
                    let summary = controller.record.config.portForwards.map { "\($0.hostPort)→\($0.guestPort)" }.joined(separator: ", ")
                    Text(verbatim: "NAT Port Forwards: \(summary)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            Toggle("Floating Telemetry HUD in Corner (⌘⇧T)", isOn: $showProHUD)
                .font(.caption)
            Toggle("Serial UART Console Drawer (⌘⇧U)", isOn: $showSerialPane)
                .font(.caption)
            Toggle("Clipboard Sync (SPICE / VNC)", isOn: Binding(
                get: { rfbClient.clipboardSyncEnabled },
                set: { val in
                    rfbClient.clipboardSyncEnabled = val
                    var updated = controller.record.config
                    updated.enableClipboardSharing = val
                    appState.updateConfig(updated, for: controller.record.bundleURL)
                }
            ))
            .font(.caption)
        }
        .padding(14)
        .frame(width: 310)
    }

    private var floatingProHUD: some View {
        let fbW = rfbClient.framebufferWidth > 0 ? rfbClient.framebufferWidth : controller.record.config.display.width
        let fbH = rfbClient.framebufferHeight > 0 ? rfbClient.framebufferHeight : controller.record.config.display.height
        let rssMB = controller.qemuBackend != nil ? controller.memoryResidentMB : controller.record.config.memoryMB
        return HStack(spacing: 8) {
            Circle()
                .fill(Color.green)
                .frame(width: 6, height: 6)
            Text(verbatim: String(format: "%dC • %.0f%% CPU • %d MB • %d×%d @ %d fps", controller.record.config.cpuCount, controller.cpuUsagePercent, rssMB, fbW, fbH, rfbClient.estimatedFPS))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.65), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.75))
    }

    // MARK: - Serial Drawer & Stopped Overlay

    private var serialConsoleDrawer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("Serial Console Log (console.log)", systemImage: "terminal")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button("Clear") {
                    let url = VMBundleStore.consoleLogURL(in: controller.record.bundleURL)
                    try? Data().write(to: url)
                    serialLogText = ""
                }
                .controlSize(.mini)
                Button("Close") {
                    showSerialPane = false
                }
                .controlSize(.mini)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            ScrollView {
                Text(serialLogText.isEmpty ? "(Waiting for UEFI / guest serial output...)" : serialLogText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minHeight: 130, idealHeight: 170)
    }

    private var stoppedOverlay: some View {
        VStack(spacing: 14) {
            if let thumb = controller.thumbnailImage {
                Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 360, maxHeight: 225)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.2), lineWidth: 1)
                    )
                    .opacity(0.8)
            } else {
                OSBadgeView(osFamily: controller.record.config.osFamily, size: 64)
            }
            Text(controller.record.config.name)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
            Text(controller.runtimeState == .suspended ? "Virtual Machine is Suspended" : "Virtual Machine is Powered Off")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.7))

            if let err = controller.lastErrorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(10)
                    .background(.red.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                    .frame(maxWidth: 520)
            }

            HStack(spacing: 12) {
                Button {
                    controller.start()
                } label: {
                    Label(controller.runtimeState == .suspended ? "Resume Virtual Machine" : "Start Virtual Machine", systemImage: "play.fill")
                        .padding(.horizontal, 12)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                if controller.record.config.isoPath != nil && controller.runtimeState != .suspended {
                    Button {
                        controller.bootOnceFromISO()
                    } label: {
                        Label("Boot ISO Once", systemImage: "opticaldisc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
        }
        .padding()
    }

    // MARK: - Actions & Helpers

    private func handleConsoleCommand(_ action: String) {
        switch action {
        case "snapWindow":
            windowCoord.snapToGuestAspectRatio()
        case "toggleHUD":
            showProHUD.toggle()
        case "toggleSerial":
            showSerialPane.toggle()
        case "screenshotDesktop":
            captureScreenshotToDesktop()
        case "copyScreen":
            copyGuestScreenToClipboard()
        case "typeClipboard":
            typeHostClipboardIntoGuest()
        case "liveSnapshot":
            takeInstantLiveSnapshot()
        case "openSettings":
            if let win = windowCoord.window, win.isVisible {
                win.makeKeyAndOrderFront(nil)
                showLocalSettings = true
            } else {
                // Console is hidden (e.g. Coherence ordered it out): a sheet on it would be invisible
                // and undismissable, so open the regular VM Settings sheet instead.
                appState.settingsVMID = controller.record.id
            }
        case "shareDownloads":
            shareHostFolder(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"), name: "Downloads")
        case "shareDesktop":
            shareHostFolder(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop"), name: "Desktop")
        case "copySharePath":
            copyShareMountPath()
        default:
            break
        }
    }

    private func applyResolutionPreset(width: Int, height: Int) {
        var updated = controller.record.config
        updated.display.width = width
        updated.display.height = height
        appState.updateConfig(updated, for: controller.record.bundleURL)
        if rfbClient.isConnected && rfbClient.supportsDynamicResize {
            rfbClient.requestGuestResolution(width: width, height: height)
            windowCoord.updateGuestResolution(width: width, height: height, autoSnapIfFirstTime: false)
            windowCoord.snapToGuestAspectRatio()
            showToast("Requested live guest resolution \(width)×\(height).")
        } else {
            windowCoord.updateGuestResolution(width: width, height: height, autoSnapIfFirstTime: false)
            windowCoord.snapToGuestAspectRatio()
            showToast("Saved display preset \(width)×\(height).")
        }
    }

    private func typeHostClipboardIntoGuest() {
        guard let str = NSPasteboard.general.string(forType: .string), !str.isEmpty else {
            showToast("Host clipboard has no plain text.")
            return
        }
        rfbClient.typeTextAsKeystrokes(str)
        showToast("Typing \(min(4096, str.count)) clipboard characters into guest...")
    }

    private func copyGuestScreenToClipboard() {
        let nsImg: NSImage?
        if let img = rfbClient.currentImage {
            nsImg = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
        } else if let png = controller.captureAVFViewPNGData() {
            nsImg = NSImage(data: png)
        } else {
            nsImg = nil
        }
        guard let nsImg else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([nsImg])
        showToast("Copied guest screen (\(Int(nsImg.size.width))×\(Int(nsImg.size.height))) to clipboard.")
    }

    private func takeInstantLiveSnapshot() {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let snapName = "Live \(df.string(from: Date()))"
        do {
            _ = try controller.takeLiveSnapshot(name: snapName)
            appState.reloadAll()
            showToast("Created APFS snapshot '\(snapName)'.")
        } catch {
            showToast("Snapshot failed: \(error.localizedDescription)")
        }
    }

    private func shareHostFolder(_ url: URL, name: String) {
        var updated = controller.record.config
        if !updated.sharedFolders.contains(where: { $0.hostPath == url.path }) {
            updated.sharedFolders.append(SharedFolderConfig(hostPath: url.path, name: name, readOnly: false))
        }
        controller.updateSharedFolders(enableMacFiles: updated.enableMacFilesSharing, customShares: updated.sharedFolders)
        copyShareMountPath()
    }

    private func copyShareMountPath() {
        let cfg = controller.record.config
        let davPort = controller.qemuBackend?.macFilesWebDAVPort ?? 0
        let activeDavPort = davPort > 0 ? davPort : 29545
        let path: String
        if cfg.osFamily.isWindows {
            if cfg.enableMacFilesSharing || !cfg.sharedFolders.isEmpty {
                path = #"\\10.0.2.2@\#(activeDavPort)\DavWWWRoot"#
            } else {
                path = "Enable Mac Files in Shared Folders menu"
            }
        } else if cfg.resolvedHypervisorEngine == .qemuHVF {
            if cfg.enableMacFilesSharing || !cfg.sharedFolders.isEmpty {
                path = "http://10.0.2.2:\(activeDavPort)/"
            } else {
                path = "sudo mount /dev/disk/by-label/QEMU_VVFAT /mnt/shared"
            }
        } else {
            path = "sudo mount -t virtiofs akron-share /mnt/shared"
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        showToast("Copied guest share path '\(path)'")
    }

    private func addPortRuleIfMissing(_ rule: PortForwardRule) {
        var updated = controller.record.config
        if !updated.portForwards.contains(where: { $0.hostPort == rule.hostPort }) {
            updated.portForwards.append(rule)
            appState.updateConfig(updated, for: controller.record.bundleURL)
            showToast("Added \(rule.name) port forward \(rule.hostPort)→\(rule.guestPort)")
        } else {
            showToast("Port \(rule.hostPort) is already forwarded.")
        }
    }

    private func showToast(_ message: String) {
        toastDismissTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            toastMessage = message
        }
        toastDismissTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) {
                toastMessage = nil
            }
        }
    }

    private func sendSpaceKeyToVMView() {
        if controller.qemuBackend != nil {
            controller.sendSpaceKeyToGuest()
            return
        }
        guard let view = hostVMView, let window = view.window else { return }
        window.makeFirstResponder(view)
        if let down = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ) { view.keyDown(with: down) }
        if let up = NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
        ) { view.keyUp(with: up) }
    }

    private func refreshSerialLog() {
        let logURL = VMBundleStore.consoleLogURL(in: controller.record.bundleURL)
        guard let data = try? Data(contentsOf: logURL) else { return }
        let tail = data.suffix(32 * 1024)
        serialLogText = String(decoding: tail, as: UTF8.self)
    }

    private func captureScreenshotToDesktop() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let ts = formatter.string(from: Date())
        let filename = "\(controller.record.config.name)-\(ts).png"
            .replacingOccurrences(of: "/", with: "-")
        let destURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
            .appendingPathComponent(filename)
        do {
            try controller.captureScreenshot(to: destURL)
            if let img = rfbClient.currentImage {
                controller.saveThumbnail(from: img)
            }
            showToast("Saved screenshot to Desktop/\(filename)")
        } catch {
            showToast("Screenshot failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Monochrome Header Icon Helpers & CPU Sparkline

private struct HeaderStripIconLabel: View {
    let systemImage: String
    let dotColor: Color?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(Color(red: 0.78, green: 0.81, blue: 0.86))
                .frame(width: 24, height: 22)
            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 4.5, height: 4.5)
                    .offset(x: -2, y: 3)
            }
        }
    }
}

private struct HeaderIconButton: View {
    let systemImage: String
    var dotColor: Color? = nil
    let help: String
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HeaderStripIconLabel(systemImage: systemImage, dotColor: dotColor)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isHovered ? Color.white.opacity(0.11) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

private struct CPUSparklineView: View {
    let samples: [Double]
    let maxCPU: Double

    var body: some View {
        GeometryReader { geo in
            let safeMax = max(100, maxCPU)
            let count = max(2, samples.count)
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                Path { path in
                    for (idx, val) in samples.enumerated() {
                        let x = geo.size.width * CGFloat(idx) / CGFloat(count - 1)
                        let ratio = min(1.0, max(0.0, val / safeMax))
                        let y = geo.size.height * (1.0 - CGFloat(ratio))
                        if idx == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                }
                .stroke(AkronBrand.cyan, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

// MARK: - Apple Metal RFB Canvas & AVF Representables

private struct RFBDisplayViewRepresentable: NSViewRepresentable {
    @ObservedObject var rfbClient: RFBClient
    let controller: VMController
    let scaleMode: ConsoleScaleMode

    func makeNSView(context: Context) -> MetalRFBCanvasNSView {
        let view = MetalRFBCanvasNSView(rfbClient: rfbClient, controller: controller)
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
        }
        return view
    }

    func updateNSView(_ nsView: MetalRFBCanvasNSView, context: Context) {
        nsView.controller = controller
        nsView.update(
            frameBuffer: rfbClient.latestFrameBuffer,
            image: rfbClient.currentImage,
            fbWidth: rfbClient.framebufferWidth,
            fbHeight: rfbClient.framebufferHeight,
            scaleMode: scaleMode,
            cropRectPixels: nil,
            guestCursor: rfbClient.guestCursor
        )
    }
}

private struct VZVirtualMachineViewRepresentable: NSViewRepresentable {
    let virtualMachine: VZVirtualMachine
    let capturesSystemKeys: Bool
    let autoResizeDisplay: Bool
    let onViewReady: (VZVirtualMachineView) -> Void

    func makeNSView(context: Context) -> VZVirtualMachineView {
        let view = VZVirtualMachineView()
        view.virtualMachine = virtualMachine
        view.capturesSystemKeys = capturesSystemKeys
        view.automaticallyReconfiguresDisplay = autoResizeDisplay
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
            onViewReady(view)
        }
        return view
    }

    func updateNSView(_ nsView: VZVirtualMachineView, context: Context) {
        if nsView.virtualMachine !== virtualMachine {
            nsView.virtualMachine = virtualMachine
        }
        nsView.capturesSystemKeys = capturesSystemKeys
        nsView.automaticallyReconfiguresDisplay = autoResizeDisplay
    }
}
