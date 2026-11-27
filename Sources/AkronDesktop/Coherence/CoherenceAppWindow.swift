import AppKit
import CoreGraphics
import Metal
import SwiftUI
import Virtualization
import AkronCore

/// Hosts either a live per-HWND native macOS Metal Coherence window, an AVF chromeless Coherence window,
/// or the Smart Fallback Coherence window.
@MainActor
final class CoherenceAppWindowController: NSWindowController, NSWindowDelegate {
    let vmID: UUID
    let guestHWND: Int64?
    private let rfbClient: RFBClient?
    private weak var controller: VMController?
    private let onFocus: (Int64) -> Void
    private let onMoveResize: (Int64, Int, Int, Int, Int) -> Void
    private let onCloseGuest: (Int64) -> Void
    private let onExitCoherence: () -> Void
    private let canvasView: MetalRFBCanvasNSView
    private var avfHostView: VZVirtualMachineView?
    private var isProgrammaticFrameUpdate = false
    private let coordinateScale: CGFloat

    init(
        vmID: UUID,
        vmName: String,
        guestWindow: CoherenceGuestWindow?,
        rfbClient: RFBClient?,
        controller: VMController?,
        onFocus: @escaping (Int64) -> Void,
        onMoveResize: @escaping (Int64, Int, Int, Int, Int) -> Void,
        onCloseGuest: @escaping (Int64) -> Void,
        onExitCoherence: @escaping () -> Void
    ) {
        self.vmID = vmID
        self.guestHWND = guestWindow?.hwnd
        self.rfbClient = rfbClient
        self.controller = controller
        self.onFocus = onFocus
        self.onMoveResize = onMoveResize
        self.onCloseGuest = onCloseGuest
        self.onExitCoherence = onExitCoherence
        self.canvasView = MetalRFBCanvasNSView(
            rfbClient: rfbClient,
            controller: controller,
            clearColor: MTLClearColor(red: 0.035, green: 0.058, blue: 0.047, alpha: 1.0)
        )

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1280, height: 800)
        let guestScreenW = (rfbClient?.framebufferWidth ?? 0) > 0
            ? (rfbClient?.framebufferWidth ?? 1920)
            : (controller?.record.config.display.width ?? 1920)
        let unifiedScale = CoherenceCoordinateTransform.defaultScale(
            guestScreenWidth: guestScreenW,
            hostVisibleFrame: screenFrame
        )
        self.coordinateScale = unifiedScale

        let initialRect: NSRect
        let mask: NSWindow.StyleMask
        if let gw = guestWindow {
            initialRect = CoherenceCoordinateTransform.guestToHostContentRect(
                guestX: gw.x,
                guestY: gw.y,
                guestWidth: gw.width,
                guestHeight: gw.height,
                hostVisibleFrame: screenFrame,
                scale: unifiedScale
            )
            mask = [.titled, .closable, .miniaturizable, .resizable]
        } else {
            let w = min(1160, screenFrame.width * 0.78)
            let h = w * (1152.0 / 1920.0)
            initialRect = NSRect(
                x: screenFrame.midX - w * 0.5,
                y: screenFrame.midY - h * 0.5 + 24,
                width: w,
                height: h
            )
            mask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        }

        let win = NSWindow(contentRect: initialRect, styleMask: mask, backing: .buffered, defer: false)
        win.backgroundColor = NSColor(calibratedRed: 0.035, green: 0.058, blue: 0.047, alpha: 1.0)
        if let gw = guestWindow {
            win.title = "\(gw.title) — \(vmName)"
        } else {
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.isMovableByWindowBackground = false
        }

        // For AVF Linux/macOS VMs, embed live VZVirtualMachineView directly in chromeless Coherence
        if let vzVM = controller?.virtualMachine, controller?.qemuBackend == nil {
            let avf = VZVirtualMachineView()
            avf.virtualMachine = vzVM
            avf.capturesSystemKeys = true
            avf.automaticallyReconfiguresDisplay = controller?.record.config.display.autoResize ?? true
            self.avfHostView = avf
            win.contentView = avf
            controller?.attachedAVFView = avf
        } else {
            win.contentView = canvasView
        }

        super.init(window: win)
        win.delegate = self
    }

    required init?(coder: NSCoder) {
        nil
    }

    func updateFrame(guestWindow: CoherenceGuestWindow?, hideTaskbar: Bool) {
        if avfHostView != nil {
            return
        }
        guard let client = rfbClient else { return }
        let fbW = client.framebufferWidth > 0 ? client.framebufferWidth : (client.currentImage?.width ?? 1920)
        let fbH = client.framebufferHeight > 0 ? client.framebufferHeight : (client.currentImage?.height ?? 1200)

        let cropRect: CGRect?
        if let gw = guestWindow {
            cropRect = CoherenceCropMath.clampedCropRect(window: gw, framebufferWidth: fbW, framebufferHeight: fbH)
            if let window, window.title != "\(gw.title) — \(controller?.record.config.name ?? "VM")" {
                window.title = "\(gw.title) — \(controller?.record.config.name ?? "VM")"
            }
        } else if hideTaskbar && fbH > 400 {
            cropRect = CGRect(x: 0, y: 0, width: fbW, height: fbH - 46)
        } else {
            cropRect = CGRect(x: 0, y: 0, width: fbW, height: fbH)
        }

        canvasView.update(
            frameBuffer: client.latestFrameBuffer,
            image: client.currentImage,
            fbWidth: fbW,
            fbHeight: fbH,
            scaleMode: .fit,
            cropRectPixels: cropRect,
            guestCursor: client.guestCursor
        )
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let hwnd = guestHWND {
            onFocus(hwnd)
        }
        if let avf = avfHostView {
            window?.makeFirstResponder(avf)
        } else {
            window?.makeFirstResponder(canvasView)
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        syncGeometryToGuest()
    }

    func windowDidMove(_ notification: Notification) {
        if !isProgrammaticFrameUpdate {
            syncGeometryToGuest()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let hwnd = guestHWND {
            onCloseGuest(hwnd)
        } else {
            onExitCoherence()
        }
        return false
    }

    private func syncGeometryToGuest() {
        guard let hwnd = guestHWND, let window,
              let screen = window.screen ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let content = window.contentRect(forFrameRect: window.frame)
        let mapped = CoherenceCoordinateTransform.hostToGuestRect(
            hostContentRect: content,
            hostVisibleFrame: vf,
            scale: coordinateScale
        )
        onMoveResize(hwnd, mapped.x, mapped.y, mapped.width, mapped.height)
    }
}

/// Floating Glossy Emerald-Green Carbon-Fiber Mac App Dock shown during Coherence Mode.
struct CoherenceDockPillView: View {
    let vmName: String
    let isAgentConnected: Bool
    let isWindowsGuest: Bool
    let windowCount: Int
    let onLaunchPreset: (GuestAppPreset) -> Void
    let onRunPrompt: (String) -> Void
    let onInstallAgent: () -> Void
    let onShowOnboarding: () -> Void
    let onExitCoherence: () -> Void

    @State private var showRunSheet = false
    @State private var runCommand = "notepad.exe"

    var body: some View {
        CarbonFiberSurface(cornerRadius: 18, glossPreset: .balanced) {
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(AkronBrand.emeraldBright)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(vmName) • Coherence")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(isAgentConnected ? "Multi-Window Agent Live (\(windowCount) app\(windowCount == 1 ? "" : "s"))" : "Smart Coherence Workspace Active")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(AkronBrand.emeraldBright)
                            .lineLimit(1)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)

                Divider()
                    .frame(height: 26)
                    .overlay(Color.white.opacity(0.14))

                if isWindowsGuest || vmName.localizedCaseInsensitiveContains("Windows") {
                    dockButton("Explorer", icon: "folder.fill") { onLaunchPreset(.explorer) }
                    dockButton("Edge", icon: "globe") { onLaunchPreset(.edge) }
                    dockButton("Notepad", icon: "doc.text.fill") { onLaunchPreset(.notepad) }
                    dockButton("PowerShell", icon: "terminal.fill") { onLaunchPreset(.terminal) }
                    dockButton("Tasks", icon: "waveform.path.ecg") { onLaunchPreset(.taskManager) }
                    dockButton("Win+R", icon: "play.rectangle.fill") { showRunSheet.toggle() }
                        .popover(isPresented: $showRunSheet, arrowEdge: .top) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Run Command in \(vmName)")
                                    .font(.caption.weight(.bold))
                                HStack {
                                    TextField("e.g. notepad.exe, cmd, explorer", text: $runCommand)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 220)
                                    Button("Launch") {
                                        let trimmed = runCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                                        if !trimmed.isEmpty {
                                            onRunPrompt(trimmed)
                                        }
                                        showRunSheet = false
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(AkronBrand.emerald)
                                }
                            }
                            .padding(12)
                        }

                    if !isAgentConnected {
                        Button {
                            onInstallAgent()
                        } label: {
                            Label("Install Multi-Window Agent", systemImage: "arrow.down.circle.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .tint(AkronBrand.emeraldBright)
                        .controlSize(.small)
                    }
                } else {
                    dockButton("Terminal", icon: "terminal.fill") { onLaunchPreset(.terminal) }
                    dockButton("Files", icon: "folder.fill") { onLaunchPreset(.explorer) }
                }

                Divider()
                    .frame(height: 26)
                    .overlay(Color.white.opacity(0.14))

                Button {
                    onShowOnboarding()
                } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
                .help("Coherence Mode Guide")

                Button {
                    onExitCoherence()
                } label: {
                    Label("Exit Coherence  ⌃⌘C", systemImage: "rectangle.inset.filled.and.person.filled")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(AkronBrand.emerald)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .preferredColorScheme(.dark)
    }

    private func dockButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AkronBrand.emeraldBright)
                Text(title)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

enum GuestAppPreset: String, CaseIterable, Identifiable {
    case explorer
    case edge
    case notepad
    case terminal
    case taskManager
    case paint

    var id: String { rawValue }

    var title: String {
        switch self {
        case .explorer: return "File Explorer"
        case .edge: return "Microsoft Edge"
        case .notepad: return "Notepad"
        case .terminal: return "PowerShell / Terminal"
        case .taskManager: return "Task Manager"
        case .paint: return "Paint"
        }
    }

    func command(for os: OSFamily) -> String {
        if os == .windows11 {
            switch self {
            case .explorer: return "explorer.exe"
            case .edge: return "msedge.exe"
            case .notepad: return "notepad.exe"
            case .terminal: return "powershell.exe"
            case .taskManager: return "taskmgr.exe"
            case .paint: return "mspaint.exe"
            }
        }
        switch self {
        case .explorer: return "xdg-open ~"
        case .terminal: return "x-terminal-emulator"
        default: return "xdg-open ~"
        }
    }
}
