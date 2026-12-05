import AppKit
import Darwin
import Foundation
@preconcurrency import Virtualization

private struct UnsafeSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Manages the lifecycle of a live `VZVirtualMachine` or `QEMUHVFBackend` instance,
/// including suspend/resume, ISO hot-swap, thumbnail capture, and live CPU/RAM telemetry.
@MainActor
public final class VMController: NSObject, ObservableObject {
    @Published public private(set) var record: VMRecord
    @Published public private(set) var runtimeState: VMRuntimeState
    @Published public private(set) var virtualMachine: VZVirtualMachine?
    @Published public private(set) var qemuBackend: QEMUHVFBackend?
    @Published public private(set) var attachedRuntimeISOs: [URL] = []
    @Published public private(set) var runtimeAttachedUSB: [USBPassthroughFilter] = []
    @Published public var detectedGuestToolsVersion: String?
    /// Mirrors the "Automatically update Guest Tools" preference.
    public var autoUpdateGuestAgent = true
    private var guestAgentWatchTask: Task<Void, Never>?
    private var guestAgentUpdateAttemptedFor: String?
    @Published public private(set) var cpuUsagePercent: Double = 0
    @Published public private(set) var cpuHistory: [Double] = Array(repeating: 0, count: 30)
    @Published public private(set) var memoryResidentMB: Int = 0
    @Published public private(set) var thumbnailImage: NSImage?
    @Published public var isRuntimeAudioOutputMuted: Bool = false
    @Published public var isRuntimeAudioInputMuted: Bool = false
    @Published public var lastErrorMessage: String?

    public weak var attachedAVFView: NSView?
    public var onDidBecomeInactive: (@MainActor (UUID) -> Void)?

    private let store: VMBundleStore
    private let vmQueue: DispatchQueue
    private let inputFallbackQueue = DispatchQueue(label: "com.akron.vm.inputfallback", qos: .userInteractive)
    private var hotpluggedDevices: [URL: AnyObject] = [:]
    private var telemetryTask: Task<Void, Never>?
    private var gracefulStopWatchdogTask: Task<Void, Never>?
    private var avfForceStopFallbackTask: Task<Void, Never>?
    private var prevCPUTimeNS: UInt64 = 0
    private var prevCPUSampleDate: Date?

    public init(record: VMRecord, store: VMBundleStore) {
        self.record = record
        self.store = store
        self.runtimeState = record.hasSavedState ? .suspended : .stopped
        self.vmQueue = DispatchQueue(label: "com.akron.vm.\(record.id.uuidString)", qos: .userInteractive)
        self.thumbnailImage = Self.loadThumbnail(in: record.bundleURL)
        super.init()
        reattachIfRunning()
    }

    private func reattachIfRunning() {
        guard record.config.resolvedHypervisorEngine == .qemuHVF,
              let endpoints = QEMUHVFBackend.loadEndpoints(for: record.id) else {
            return
        }
        let backend = QEMUHVFBackend(config: record.config, bundleURL: record.bundleURL)
        backend.onTerminated = { [weak self] status, stderrText in
            Task { @MainActor in
                guard let self, self.qemuBackend === backend else { return }
                self.finalizeQEMUTermination(status: status, stderrText: stderrText)
            }
        }
        if backend.attachToExistingRuntime(endpoints) {
            self.qemuBackend = backend
            self.virtualMachine = nil
            self.runtimeAttachedUSB = record.config.usbPassthroughDevices
            self.runtimeState = .running
            self.startTelemetryLoop()
        }
    }

    private func finalizeQEMUTermination(status: Int32, stderrText: String) {
        gracefulStopWatchdogTask?.cancel()
        gracefulStopWatchdogTask = nil
        stopTelemetryLoop()
        qemuBackend = nil
        attachedRuntimeISOs = []
        hotpluggedDevices = [:]
        if let reloaded = try? store.reloadRecord(at: record.bundleURL) {
            record = reloaded
        }
        if runtimeState == .saving {
            return
        }
        let wasRestoring = (runtimeState == .restoring)
        // QEMU exited outside of a save: any state.qemumig left behind is stale (the guest ran
        // and changed its disk since) or failed to load. Restoring it later would corrupt the
        // guest filesystem, so drop it and cold boot next time.
        if record.hasSavedState {
            store.clearSavedState(in: record.bundleURL)
            if let reloaded = try? store.reloadRecord(at: record.bundleURL) {
                record = reloaded
            }
        }
        if status != 0 {
            var msg = stderrText.isEmpty ? "QEMU HVF exited with status \(status)." : stderrText
            if wasRestoring {
                msg = "Could not restore the suspended state, so it was discarded; the VM will cold boot next time. " + msg
            }
            lastErrorMessage = msg
            runtimeState = .error(msg)
        } else {
            runtimeState = .stopped
        }
        onDidBecomeInactive?(record.id)
    }

    public func refreshRecord(_ updated: VMRecord) {
        self.record = updated
        self.thumbnailImage = Self.loadThumbnail(in: updated.bundleURL)
        if !runtimeState.isActive {
            self.runtimeState = updated.hasSavedState ? .suspended : .stopped
        }
    }

    // MARK: - Lifecycle

    public func start(bootOnceFromISO: Bool = false, enableHostAudio: Bool = true) {
        guard !runtimeState.isActive else { return }
        lastErrorMessage = nil

        do {
            let latest = try store.reloadRecord(at: record.bundleURL)
            record = latest
        } catch {
            lastErrorMessage = error.localizedDescription
            runtimeState = .error(error.localizedDescription)
            return
        }

        if record.config.enableCamera {
            Task.detached { _ = await MacCameraUSBIPServer.requestCameraPermissionIfNeeded() }
        }
        if record.config.enableAudioInput {
            Task.detached { _ = await MacCameraUSBIPServer.requestMicrophonePermissionIfNeeded() }
        }

        if record.config.resolvedHypervisorEngine == .qemuHVF {
            startQEMUHVF(bootOnceFromISO: bootOnceFromISO, enableHostAudio: enableHostAudio)
            return
        }

        let stateURL = VMBundleStore.savedStateURL(in: record.bundleURL)
        let shouldRestore = FileManager.default.fileExists(atPath: stateURL.path)

        do {
            let vzConfig = try VMConfigurationBuilder.build(config: record.config, bundleURL: record.bundleURL)
            let vm = VZVirtualMachine(configuration: vzConfig, queue: vmQueue)
            vm.delegate = self
            self.virtualMachine = vm
            self.attachedRuntimeISOs = []
            self.hotpluggedDevices = [:]

            if shouldRestore {
                do {
                    try vzConfig.validateSaveRestoreSupport()
                    runtimeState = .restoring
                    restoreSavedVM(vm, from: stateURL)
                    return
                } catch {
                    store.clearSavedState(in: record.bundleURL)
                }
            }

            runtimeState = .starting
            let vmBox = UnsafeSendableBox(value: vm)
            vmQueue.async { [weak self] in
                vmBox.value.start { result in
                    Task { @MainActor in
                        guard let self else { return }
                        switch result {
                        case .success:
                            self.runtimeState = .running
                            self.markStartedTimestamp()
                            self.startTelemetryLoop()
                        case .failure(let error):
                            self.lastErrorMessage = error.localizedDescription
                            self.runtimeState = .error(error.localizedDescription)
                            self.virtualMachine = nil
                        }
                    }
                }
            }
        } catch {
            lastErrorMessage = error.localizedDescription
            runtimeState = .error(error.localizedDescription)
            virtualMachine = nil
        }
    }

    public func bootOnceFromISO() {
        start(bootOnceFromISO: true, enableHostAudio: true)
    }

    private func startQEMUHVF(bootOnceFromISO: Bool, enableHostAudio: Bool) {
        let tpmDir = VMBundleStore.tpmDirectoryURL(in: record.bundleURL)
        if record.config.enableTPM2 && QEMUHVFBackend.isSwtpmInstalled && !FileManager.default.fileExists(atPath: tpmDir.path) {
            // Clear legacy pre-TPM suspend state so TPM 2.0 activates cleanly on boot
            try? FileManager.default.removeItem(at: VMBundleStore.qemuSavedStateURL(in: record.bundleURL))
        }
        let qemuMigURL = VMBundleStore.qemuSavedStateURL(in: record.bundleURL)
        let hasSavedMig = !bootOnceFromISO && FileManager.default.fileExists(atPath: qemuMigURL.path)
        if !hasSavedMig {
            store.clearSavedState(in: record.bundleURL)
        } else {
            try? FileManager.default.removeItem(at: VMBundleStore.savedStateURL(in: record.bundleURL))
        }

        let backend = QEMUHVFBackend(config: record.config, bundleURL: record.bundleURL)
        backend.onRunning = { [weak self] in
            Task { @MainActor in
                guard let self, self.qemuBackend === backend else { return }
                // A Shut Down clicked while booting/resuming must not be overwritten with .running
                // (that also defeated the force-off watchdog, which only fires in .stopping).
                guard self.runtimeState == .starting || self.runtimeState == .restoring else { return }
                self.runtimeState = .running
                self.markStartedTimestamp()
                if let reloaded = try? self.store.reloadRecord(at: self.record.bundleURL) {
                    self.record = reloaded
                }
                self.startTelemetryLoop()
            }
        }
        backend.onTerminated = { [weak self] status, stderrText in
            Task { @MainActor in
                guard let self, self.qemuBackend === backend else { return }
                self.finalizeQEMUTermination(status: status, stderrText: stderrText)
            }
        }

        do {
            self.qemuBackend = backend
            self.virtualMachine = nil
            self.attachedRuntimeISOs = []
            self.runtimeAttachedUSB = record.config.usbPassthroughDevices
            self.hotpluggedDevices = [:]
            self.runtimeState = hasSavedMig ? .restoring : .starting
            try backend.start(
                bootOnceFromISO: bootOnceFromISO,
                incomingMigrationURL: hasSavedMig ? qemuMigURL : nil,
                enableHostAudio: enableHostAudio
            )
        } catch {
            self.qemuBackend = nil
            self.lastErrorMessage = error.localizedDescription
            self.runtimeState = .error(error.localizedDescription)
        }
    }

    private func restoreSavedVM(_ vm: VZVirtualMachine, from stateURL: URL) {
        let vmBox = UnsafeSendableBox(value: vm)
        vmQueue.async { [weak self] in
            vmBox.value.restoreMachineStateFrom(url: stateURL) { error in
                if let error {
                    Task { @MainActor in
                        guard let self else { return }
                        self.lastErrorMessage = "Failed to restore suspended state: \(error.localizedDescription)"
                        self.store.clearSavedState(in: self.record.bundleURL)
                        self.runtimeState = .stopped
                        self.virtualMachine = nil
                    }
                    return
                }

                vmBox.value.resume { resumeResult in
                    Task { @MainActor in
                        guard let self else { return }
                        switch resumeResult {
                        case .success:
                            self.store.clearSavedState(in: self.record.bundleURL)
                            self.runtimeState = .running
                            self.markStartedTimestamp()
                            self.startTelemetryLoop()
                        case .failure(let resumeError):
                            self.lastErrorMessage = resumeError.localizedDescription
                            self.runtimeState = .error(resumeError.localizedDescription)
                            self.virtualMachine = nil
                        }
                    }
                }
            }
        }
    }

    public func pause() {
        if let backend = qemuBackend, runtimeState == .running {
            try? captureThumbnailFromQEMU()
            do {
                try backend.pause()
                runtimeState = .paused
            } catch {
                lastErrorMessage = error.localizedDescription
            }
            return
        }
        guard let vm = virtualMachine, runtimeState == .running else { return }
        saveAVFThumbnailIfAvailable()
        runtimeState = .pausing
        let vmBox = UnsafeSendableBox(value: vm)
        vmQueue.async { [weak self] in
            vmBox.value.pause { result in
                Task { @MainActor in
                    guard let self else { return }
                    switch result {
                    case .success:
                        self.runtimeState = .paused
                    case .failure(let error):
                        self.lastErrorMessage = error.localizedDescription
                        self.runtimeState = .running
                    }
                }
            }
        }
    }

    public func resume() {
        if let backend = qemuBackend, runtimeState == .paused {
            do {
                try backend.resume()
                runtimeState = .running
            } catch {
                lastErrorMessage = error.localizedDescription
            }
            return
        }
        guard let vm = virtualMachine, runtimeState == .paused else { return }
        runtimeState = .restoring
        let vmBox = UnsafeSendableBox(value: vm)
        vmQueue.async { [weak self] in
            vmBox.value.resume { result in
                Task { @MainActor in
                    guard let self else { return }
                    switch result {
                    case .success:
                        self.runtimeState = .running
                    case .failure(let error):
                        self.lastErrorMessage = error.localizedDescription
                        self.runtimeState = .paused
                    }
                }
            }
        }
    }

    /// Pauses the VM, saves memory + device state (`state.qemumig` or `state.vzsave`), and stops the process.
    public func suspend() {
        if let backend = qemuBackend, runtimeState == .running || runtimeState == .paused {
            let previousState = runtimeState
            try? captureThumbnailFromQEMU()
            runtimeState = .saving
            stopTelemetryLoop()
            let stateURL = VMBundleStore.qemuSavedStateURL(in: record.bundleURL)
            let bundleURL = record.bundleURL
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    try backend.suspend(to: stateURL, resumeOnFailure: previousState == .running)
                    Task { @MainActor in
                        guard let self else { return }
                        self.qemuBackend = nil
                        self.attachedRuntimeISOs = []
                        self.hotpluggedDevices = [:]
                        if let reloaded = try? self.store.reloadRecord(at: bundleURL) {
                            self.record = reloaded
                        }
                        self.runtimeState = .suspended
                    }
                } catch {
                    Task { @MainActor in
                        guard let self else { return }
                        self.lastErrorMessage = error.localizedDescription
                        if self.qemuBackend === backend {
                            // Save failed but QEMU is alive and was resumed (or left paused).
                            self.runtimeState = previousState
                            if previousState == .running { self.startTelemetryLoop() }
                        } else if self.runtimeState == .saving {
                            // QEMU died during the save.
                            self.runtimeState = .error(error.localizedDescription)
                        }
                    }
                }
            }
            return
        }

        guard let vm = virtualMachine, runtimeState == .running || runtimeState == .paused else { return }
        lastErrorMessage = nil
        saveAVFThumbnailIfAvailable()

        do {
            let vzConfig = try VMConfigurationBuilder.build(config: record.config, bundleURL: record.bundleURL)
            try vzConfig.validateSaveRestoreSupport()
        } catch {
            // Virtualization.framework disallows saving state when VirtioFS/audio/serial are attached;
            // fall back cleanly to in-memory Pause so Suspend never appears broken on Linux/macOS VMs.
            lastErrorMessage = nil
            pause()
            return
        }

        let wasRunning = (runtimeState == .running)
        runtimeState = .saving
        stopTelemetryLoop()
        let stateURL = VMBundleStore.savedStateURL(in: record.bundleURL)
        let vmBox = UnsafeSendableBox(value: vm)

        let performSave: @Sendable () -> Void = { [weak self] in
            vmBox.value.saveMachineStateTo(url: stateURL) { saveError in
                if let saveError {
                    Task { @MainActor in
                        guard let self else { return }
                        self.lastErrorMessage = "Failed to save VM state: \(saveError.localizedDescription)"
                        self.runtimeState = .paused
                    }
                    return
                }

                vmBox.value.stop { _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.virtualMachine = nil
                        self.attachedRuntimeISOs = []
                        self.hotpluggedDevices = [:]
                        if let reloaded = try? self.store.reloadRecord(at: self.record.bundleURL) {
                            self.record = reloaded
                        }
                        self.runtimeState = .suspended
                    }
                }
            }
        }

        vmQueue.async { [weak self] in
            if wasRunning {
                vmBox.value.pause { result in
                    switch result {
                    case .success:
                        performSave()
                    case .failure(let err):
                        Task { @MainActor in
                            self?.lastErrorMessage = err.localizedDescription
                            self?.runtimeState = .running
                        }
                    }
                }
            } else {
                performSave()
            }
        }
    }

    public func requestGracefulStop(gracefulTimeoutSeconds: Double = 90) {
        if runtimeState == .stopping {
            forceStop()
            return
        }
        guard runtimeState.isActive else { return }

        let wasPaused = (runtimeState == .paused)
        gracefulStopWatchdogTask?.cancel()
        gracefulStopWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.5, gracefulTimeoutSeconds) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.runtimeState == .stopping else { return }
            self.forceStop()
        }

        if let backend = qemuBackend {
            if wasPaused {
                try? backend.resume()
            }
            try? captureThumbnailFromQEMU()
            runtimeState = .stopping
            let osFamily = record.config.osFamily
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                if osFamily.isWindows {
                    backend.notifyGuestAgent(
                        CoherenceHostCommand(cmd: "exec", id: "shutdown", command: "shutdown.exe /s /t 0", shell: "cmd")
                    )
                } else if osFamily.isLinux {
                    backend.notifyGuestAgent(
                        CoherenceHostCommand(cmd: "exec", id: "shutdown", command: "sudo -n poweroff || poweroff", shell: "sh")
                    )
                }
                do {
                    try backend.requestGracefulStop()
                } catch {
                    Task { @MainActor in
                        self?.forceStop()
                    }
                }
            }
            return
        }

        guard let vm = virtualMachine else {
            gracefulStopWatchdogTask?.cancel()
            gracefulStopWatchdogTask = nil
            runtimeState = .stopped
            onDidBecomeInactive?(record.id)
            return
        }

        saveAVFThumbnailIfAvailable()
        runtimeState = .stopping
        let vmBox = UnsafeSendableBox(value: vm)
        vmQueue.async { [weak self] in
            let attemptStop: () -> Void = {
                guard vmBox.value.canRequestStop else {
                    Task { @MainActor in
                        self?.forceStop()
                    }
                    return
                }
                do {
                    try vmBox.value.requestStop()
                } catch {
                    Task { @MainActor in
                        self?.forceStop()
                    }
                }
            }
            if wasPaused {
                vmBox.value.resume { _ in
                    attemptStop()
                }
            } else {
                attemptStop()
            }
        }
    }

    public func forceStop() {
        gracefulStopWatchdogTask?.cancel()
        gracefulStopWatchdogTask = nil
        avfForceStopFallbackTask?.cancel()
        avfForceStopFallbackTask = nil
        stopTelemetryLoop()

        if let backend = qemuBackend {
            try? captureThumbnailFromQEMU()
            runtimeState = .stopping
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                backend.forceStop()
                Task { @MainActor in
                    guard let self else { return }
                    self.qemuBackend = nil
                    self.attachedRuntimeISOs = []
                    self.hotpluggedDevices = [:]
                    self.store.clearSavedState(in: self.record.bundleURL)
                    if let reloaded = try? self.store.reloadRecord(at: self.record.bundleURL) {
                        self.record = reloaded
                    }
                    self.runtimeState = .stopped
                    self.onDidBecomeInactive?(self.record.id)
                }
            }
            return
        }

        guard let vm = virtualMachine else {
            store.clearSavedState(in: record.bundleURL)
            if let reloaded = try? store.reloadRecord(at: record.bundleURL) {
                record = reloaded
            }
            runtimeState = .stopped
            onDidBecomeInactive?(record.id)
            return
        }

        saveAVFThumbnailIfAvailable()
        runtimeState = .stopping
        let vmBox = UnsafeSendableBox(value: vm)
        avfForceStopFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.finalizeAVFStopped(error: nil)
        }

        vmQueue.async { [weak self] in
            guard vmBox.value.canStop else {
                Task { @MainActor in
                    self?.finalizeAVFStopped(error: nil)
                }
                return
            }
            vmBox.value.stop { error in
                Task { @MainActor in
                    self?.finalizeAVFStopped(error: error)
                }
            }
        }
    }

    private func finalizeAVFStopped(error: Error?) {
        gracefulStopWatchdogTask?.cancel()
        gracefulStopWatchdogTask = nil
        avfForceStopFallbackTask?.cancel()
        avfForceStopFallbackTask = nil
        guard virtualMachine != nil || runtimeState.isActive else { return }
        if let error {
            lastErrorMessage = error.localizedDescription
        }
        virtualMachine = nil
        attachedRuntimeISOs = []
        hotpluggedDevices = [:]
        store.clearSavedState(in: record.bundleURL)
        if let reloaded = try? store.reloadRecord(at: record.bundleURL) {
            record = reloaded
        }
        runtimeState = .stopped
        onDidBecomeInactive?(record.id)
    }

    public func resetEFINVRAM() throws {
        guard !runtimeState.isActive else {
            throw VMBundleError.invalidBundle("Stop the virtual machine before resetting UEFI NVRAM.")
        }
        store.clearEFINVRAM(in: record.bundleURL)
        store.clearSavedState(in: record.bundleURL)
        record = try store.reloadRecord(at: record.bundleURL)
    }

    public func stopAndWait(timeoutSeconds: Double = 6.0) async {
        guard runtimeState.isActive else { return }
        forceStop()
        let deadline = Date().addingTimeInterval(max(1.0, timeoutSeconds))
        while runtimeState.isActive && Date() < deadline {
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
    }

    public func toggleRuntimeAudioOutput() {
        isRuntimeAudioOutputMuted.toggle()
        qemuBackend?.sendAudioMuteKey()
        var cfg = record.config
        cfg.enableAudioOutput = !isRuntimeAudioOutputMuted
        try? store.saveConfig(cfg, in: record.bundleURL)
        if let reloaded = try? store.reloadRecord(at: record.bundleURL) {
            record = reloaded
        }
    }

    public func toggleRuntimeAudioInput() {
        isRuntimeAudioInputMuted.toggle()
        var cfg = record.config
        cfg.enableAudioInput = !isRuntimeAudioInputMuted
        try? store.saveConfig(cfg, in: record.bundleURL)
        if let reloaded = try? store.reloadRecord(at: record.bundleURL) {
            record = reloaded
        }
    }

    // MARK: - Display Screenshots, Thumbnails & Guest Keys

    public func captureScreenshot(to url: URL) throws {
        if let backend = qemuBackend {
            try backend.captureScreenshot(to: url)
            return
        }
        if virtualMachine != nil, let pngData = captureAVFViewPNGData() {
            try pngData.write(to: url, options: .atomic)
            saveAVFThumbnailIfAvailable()
            return
        }
        throw QEMUHVFError.qmpError("Screenshots require an active VM console session.")
    }

    public func captureAVFViewPNGData() -> Data? {
        guard let view = attachedAVFView else { return nil }
        let bounds = view.bounds
        guard bounds.width > 16, bounds.height > 16,
              let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            return nil
        }
        view.cacheDisplay(in: bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    public func saveAVFThumbnailIfAvailable() {
        guard let pngData = captureAVFViewPNGData() else { return }
        let thumbURL = VMBundleStore.thumbnailURL(in: record.bundleURL)
        try? pngData.write(to: thumbURL, options: .atomic)
        thumbnailImage = NSImage(data: pngData)
    }

    public func captureThumbnailFromQEMU() throws {
        guard let backend = qemuBackend else { return }
        let thumbURL = VMBundleStore.thumbnailURL(in: record.bundleURL)
        try backend.captureScreenshot(to: thumbURL)
        thumbnailImage = NSImage(contentsOf: thumbURL)
    }

    public func saveThumbnail(from cgImage: CGImage) {
        let thumbURL = VMBundleStore.thumbnailURL(in: record.bundleURL)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: thumbURL, options: .atomic)
        thumbnailImage = NSImage(data: png)
    }

    public func sendSpaceKeyToGuest() { try? qemuBackend?.sendKeyCombo(["spc"]) }
    public func sendCtrlAltDel() { try? qemuBackend?.sendKeyCombo(["ctrl", "alt", "delete"]) }
    public func sendWindowsKey() { try? qemuBackend?.sendKeyCombo(["meta_l"]) }
    public func sendWinCombo(_ key: String) { try? qemuBackend?.sendKeyCombo(["meta_l", key]) }
    public func sendAltTab() { try? qemuBackend?.sendKeyCombo(["alt", "tab"]) }
    public func sendAltF4() { try? qemuBackend?.sendKeyCombo(["alt", "f4"]) }
    public func sendTaskManager() { try? qemuBackend?.sendKeyCombo(["ctrl", "shift", "esc"]) }

    public func sendFallbackPointerClick(
        x: Int,
        y: Int,
        screenWidth: Int,
        screenHeight: Int,
        button: String = "left",
        down: Bool
    ) {
        guard runtimeState == .running, let backend = qemuBackend else { return }
        inputFallbackQueue.async {
            try? backend.sendPointerClickEvent(
                x: x,
                y: y,
                screenWidth: screenWidth,
                screenHeight: screenHeight,
                button: button,
                down: down
            )
        }
    }

    public func restartGuest() {
        if let backend = qemuBackend, runtimeState == .running {
            try? backend.resetSystem()
        } else if virtualMachine != nil {
            Task { @MainActor in
                await self.stopAndWait(timeoutSeconds: 6.0)
                self.start()
            }
        }
    }

    @discardableResult
    public func takeLiveSnapshot(name: String, notes: String = "") throws -> VMRecord {
        if let backend = qemuBackend, runtimeState == .running {
            try? backend.pause()
            defer { try? backend.resume() }
            let updated = try store.createSnapshot(bundleURL: record.bundleURL, name: name, notes: notes)
            record = updated
            return updated
        }
        let updated = try store.createSnapshot(bundleURL: record.bundleURL, name: name, notes: notes)
        record = updated
        return updated
    }

    // MARK: - Live Guest Tools, High-FPS RDP & USB 3.0 Passthrough

    public func toggleRuntimeUSBDevice(_ device: HostUSBDevice) {
        let filter = device.asFilter()
        guard let backend = qemuBackend, runtimeState == .running else {
            lastErrorMessage = "Start the QEMU HVF VM to hot-attach/detach physical USB devices."
            return
        }
        do {
            if let existing = runtimeAttachedUSB.first(where: { $0.vendorID == filter.vendorID && $0.productID == filter.productID }) {
                try backend.detachUSBHostDevice(existing)
                runtimeAttachedUSB.removeAll { $0.vendorID == filter.vendorID && $0.productID == filter.productID }
            } else {
                try backend.attachUSBHostDevice(filter)
                runtimeAttachedUSB.append(filter)
            }
        } catch {
            lastErrorMessage = "USB passthrough error: \(error.localizedDescription)"
        }
    }

    public func switchHostCamera(uniqueID: String?) {
        var cfg = record.config
        cfg.preferredCameraUniqueID = uniqueID
        cfg.enableCamera = true
        try? store.saveConfig(cfg, in: record.bundleURL)
        if let reloaded = try? store.reloadRecord(at: record.bundleURL) {
            record = reloaded
        }
        qemuBackend?.switchHostCamera(uniqueID: uniqueID)
    }

    public func updateSharedFolders(enableMacFiles: Bool, customShares: [SharedFolderConfig]) {
        var cfg = record.config
        cfg.enableMacFilesSharing = enableMacFiles
        cfg.sharedFolders = customShares
        try? store.saveConfig(cfg, in: record.bundleURL)
        if let reloaded = try? store.reloadRecord(at: record.bundleURL) {
            record = reloaded
        }
        if let backend = qemuBackend {
            backend.updateSharedFolders(enableMacFiles: enableMacFiles, customShares: customShares)
            let port = backend.macFilesWebDAVPort
            if port > 0 {
                backend.notifyGuestAgent(CoherenceHostCommand(cmd: "syncMacFiles", port: port))
            }
        }
    }

    @discardableResult
    public func prepareAndMountGuestTools(downloadManager: ImageDownloadManager) async throws -> URL {
        if record.config.osFamily.isLinux {
            return try await prepareAndMountLinuxGuestTools()
        }
        do {
            let imagesDir = store.effectiveImagesDirectory
            let guestToolsISO = imagesDir.appendingPathComponent("akron-guest-tools.iso")
            _ = try await Task.detached(priority: .userInitiated) {
                try UnattendedProvisioner.ensureCurrentWindowsGuestToolsISO(at: guestToolsISO)
            }.value

            if runtimeState == .running && qemuBackend != nil {
                attachUSBISO(url: guestToolsISO)
            } else {
                var cfg = record.config
                cfg.additionalISOPath = guestToolsISO.path
                try store.saveConfig(cfg, in: record.bundleURL)
                record = try store.reloadRecord(at: record.bundleURL)
            }
            return guestToolsISO
        } catch {
            let msg = "Failed preparing Guest Tools: \(error.localizedDescription)"
            lastErrorMessage = msg
            throw error
        }
    }

    @discardableResult
    public func prepareAndMountLinuxGuestTools() async throws -> URL {
        let imagesDir = store.effectiveImagesDirectory
        let linuxISO = imagesDir.appendingPathComponent("akron-linux-guest-tools.iso")
        if !FileManager.default.fileExists(atPath: linuxISO.path) {
            _ = try UnattendedProvisioner.generateLinuxGuestToolsISO(destinationISO: linuxISO)
        }
        if runtimeState == .running {
            attachUSBISO(url: linuxISO)
        } else {
            var cfg = record.config
            cfg.additionalISOPath = linuxISO.path
            try store.saveConfig(cfg, in: record.bundleURL)
            record = try store.reloadRecord(at: record.bundleURL)
        }
        return linuxISO
    }

    @discardableResult
    public func launchHighFPSRDPSession() throws -> URL {
        let rdpRule = record.config.portForwards.first(where: { $0.guestPort == 3389 })
        let hostPort = rdpRule?.hostPort ?? 33890
        let rdpURL = record.bundleURL.appendingPathComponent("AkronHighFPS.rdp")
        let username = record.config.unattended.username.isEmpty ? "akron" : record.config.unattended.username
        try UnattendedProvisioner.generateHighFPSRDPFile(host: "127.0.0.1", port: hostPort, username: username, destinationURL: rdpURL)
        return rdpURL
    }

    // MARK: - macOS Guest IPSW Installer

    #if arch(arm64)
    public func installMacOS(ipswURL: URL) async throws {
        guard !runtimeState.isActive else { return }
        lastErrorMessage = nil
        runtimeState = .installing(0.02, "Loading macOS restore image...")

        let restoreImage = try await VZMacOSRestoreImage.image(from: ipswURL)
        guard let requirements = restoreImage.mostFeaturefulSupportedConfiguration else {
            let msg = "The downloaded macOS IPSW is not supported on this Mac."
            runtimeState = .error(msg)
            lastErrorMessage = msg
            throw VMBuilderError.macOSGuestNotProvisioned(msg)
        }

        let bundleURL = record.bundleURL
        let hwURL = VMBundleStore.macHardwareModelURL(in: bundleURL)
        let idURL = VMBundleStore.macMachineIDURL(in: bundleURL)
        let auxURL = VMBundleStore.macAuxiliaryStorageURL(in: bundleURL)

        try requirements.hardwareModel.dataRepresentation.write(to: hwURL, options: .atomic)
        let machineID = VZMacMachineIdentifier()
        try machineID.dataRepresentation.write(to: idURL, options: .atomic)
        if FileManager.default.fileExists(atPath: auxURL.path) {
            try FileManager.default.removeItem(at: auxURL)
        }
        _ = try VZMacAuxiliaryStorage(
            creatingStorageAt: auxURL,
            hardwareModel: requirements.hardwareModel,
            options: [.allowOverwrite]
        )

        var updatedConfig = record.config
        updatedConfig.cpuCount = max(updatedConfig.cpuCount, requirements.minimumSupportedCPUCount)
        let minMB = max(4096, Int(requirements.minimumSupportedMemorySize / (1024 * 1024)))
        if updatedConfig.memoryMB < minMB {
            updatedConfig.memoryMB = minMB
        }
        try store.saveConfig(updatedConfig, in: bundleURL)
        record = try store.reloadRecord(at: bundleURL)

        let vzConfig = try VMConfigurationBuilder.build(config: record.config, bundleURL: bundleURL)
        let vm = VZVirtualMachine(configuration: vzConfig, queue: vmQueue)
        vm.delegate = self
        self.virtualMachine = vm

        let vmBox = UnsafeSendableBox(value: vm)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            vmQueue.async { [weak self] in
                let installer = VZMacOSInstaller(virtualMachine: vmBox.value, restoringFromImageAt: ipswURL)
                let obs = installer.progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
                    let frac = progress.fractionCompleted
                    Task { @MainActor [weak self] in
                        self?.runtimeState = .installing(frac, String(format: "Installing macOS (%.0f%%)...", frac * 100))
                    }
                }
                installer.install { result in
                    obs.invalidate()
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        switch result {
                        case .success:
                            self.runtimeState = .running
                            self.markStartedTimestamp()
                            self.startTelemetryLoop()
                            continuation.resume()
                        case .failure(let err):
                            self.lastErrorMessage = err.localizedDescription
                            self.runtimeState = .error(err.localizedDescription)
                            self.virtualMachine = nil
                            continuation.resume(throwing: err)
                        }
                    }
                }
            }
        }
    }
    #endif

    // MARK: - Live CD/USB ISO Hot-Plug (QEMU & AVF)

    public func attachUSBISO(url: URL) {
        if let backend = qemuBackend {
            do {
                try backend.mountISO(url: url)
                if !attachedRuntimeISOs.contains(url) {
                    attachedRuntimeISOs.append(url)
                }
            } catch {
                lastErrorMessage = "CD mount failed: \(error.localizedDescription)"
            }
            return
        }

        guard #available(macOS 15.0, *) else {
            lastErrorMessage = "Live USB ISO hot-plugging requires macOS 15 or newer. Attach the ISO in Settings while stopped."
            return
        }
        guard let vm = virtualMachine else { return }
        do {
            let attachment = try VZDiskImageStorageDeviceAttachment(url: url, readOnly: true)
            let devConfig = VZUSBMassStorageDeviceConfiguration(attachment: attachment)
            let usbDevice = VZUSBMassStorageDevice(configuration: devConfig)

            let vmBox = UnsafeSendableBox(value: vm)
            let devBox = UnsafeSendableBox(value: usbDevice)
            vmQueue.async { [weak self] in
                guard let controller = vmBox.value.usbControllers.first else {
                    Task { @MainActor in
                        self?.lastErrorMessage = "No USB XHCI controller is present on this VM."
                    }
                    return
                }
                controller.attach(device: devBox.value) { error in
                    Task { @MainActor in
                        guard let self else { return }
                        if let error {
                            self.lastErrorMessage = "USB attach failed: \(error.localizedDescription)"
                        } else {
                            self.hotpluggedDevices[url] = devBox.value
                            if !self.attachedRuntimeISOs.contains(url) {
                                self.attachedRuntimeISOs.append(url)
                            }
                        }
                    }
                }
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func detachUSBISO(url: URL) {
        if let backend = qemuBackend {
            do {
                try backend.ejectISO()
                attachedRuntimeISOs.removeAll { $0 == url }
            } catch {
                lastErrorMessage = "CD eject failed: \(error.localizedDescription)"
            }
            return
        }

        guard #available(macOS 15.0, *) else { return }
        guard let vm = virtualMachine,
              let usbDevice = hotpluggedDevices[url] as? VZUSBMassStorageDevice else { return }
        let vmBox = UnsafeSendableBox(value: vm)
        let devBox = UnsafeSendableBox(value: usbDevice)
        vmQueue.async { [weak self] in
            guard let controller = vmBox.value.usbControllers.first else { return }
            controller.detach(device: devBox.value) { error in
                Task { @MainActor in
                    guard let self else { return }
                    if let error {
                        self.lastErrorMessage = "USB detach failed: \(error.localizedDescription)"
                    } else {
                        self.hotpluggedDevices.removeValue(forKey: url)
                        self.attachedRuntimeISOs.removeAll { $0 == url }
                    }
                }
            }
        }
    }

    // MARK: - Telemetry & Helpers

    private func startTelemetryLoop() {
        stopTelemetryLoop()
        prevCPUTimeNS = 0
        prevCPUSampleDate = nil

        telemetryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.runtimeState == .running || self.runtimeState == .paused else {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                self.sampleProcessTelemetry()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        startGuestAgentWatch()
    }

    /// For running Windows QEMU guests: reads the Akron agent version and, when it is older than the
    /// agent this build ships, updates it in place (see `updateGuestAgent()`). Checks every 30 s for
    /// about 15 minutes so it also catches the agent starting after a guest boot or sign-in.
    private func startGuestAgentWatch() {
        guestAgentWatchTask?.cancel()
        guard record.config.osFamily.isWindows, qemuBackend != nil else { return }
        guestAgentWatchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            for _ in 0..<30 {
                guard !Task.isCancelled, let self, self.runtimeState == .running,
                      let backend = self.qemuBackend else { return }
                let rpc = backend.agentExecTCPPort
                let coherence = backend.coherenceTCPPort
                let version = await Task.detached(priority: .utility) {
                    GuestAgentUpdater.agentVersion(rpcPort: rpc, coherencePort: coherence)
                }.value
                if let version {
                    self.detectedGuestToolsVersion = version
                    guard GuestAgentUpdater.isOutdated(version) else { return }
                    if self.autoUpdateGuestAgent && self.guestAgentUpdateAttemptedFor != version {
                        await self.updateGuestAgent()
                    }
                }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    /// Updates the Akron agent inside a running Windows guest without a reboot: makes sure the
    /// Guest Tools ISO has this build's agent, inserts it into the guest's spare CD drive, and asks
    /// the running agent to start `Install-AkronGuestTools.cmd` from it. Runs at most once per
    /// detected agent version per app session.
    public func updateGuestAgent() async {
        guard record.config.osFamily.isWindows, runtimeState == .running, let backend = qemuBackend else { return }
        guestAgentUpdateAttemptedFor = detectedGuestToolsVersion ?? "unknown"
        let iso = store.effectiveImagesDirectory.appendingPathComponent("akron-guest-tools.iso")
        do {
            _ = try await Task.detached(priority: .utility) {
                try UnattendedProvisioner.ensureCurrentWindowsGuestToolsISO(at: iso)
            }.value
        } catch {
            lastErrorMessage = "Guest Tools update failed: \(error.localizedDescription)"
            return
        }
        // Drives that already hold akron-guest-tools.iso are still reading the old image; reopen
        // them so no stale installer is left on any drive. Otherwise use the spare CD drive.
        let isoPath = iso.path
        let refreshed = await Task.detached(priority: .utility) { backend.refreshMedia(holding: isoPath) }.value
        if !refreshed {
            attachUSBISO(url: iso)
        }
        // Give Windows a moment to see the new disc before starting the installer from it.
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        let rpc = backend.agentExecTCPPort
        let coherence = backend.coherenceTCPPort
        let started = await Task.detached(priority: .utility) {
            GuestAgentUpdater.launchAgentInstaller(rpcPort: rpc, coherencePort: coherence)
        }.value
        if !started {
            lastErrorMessage = "Guest Tools v\(CoherenceProtocol.currentGuestAgentVersion) is on the guest's CD drive; run Install-AkronGuestTools.cmd from it to update the agent."
        }
    }

    private func stopTelemetryLoop() {
        telemetryTask?.cancel()
        telemetryTask = nil
        guestAgentWatchTask?.cancel()
        guestAgentWatchTask = nil
        cpuUsagePercent = 0
        cpuHistory = Array(repeating: 0, count: 30)
        memoryResidentMB = 0
        prevCPUTimeNS = 0
        prevCPUSampleDate = nil
    }

    private func sampleProcessTelemetry() {
        let targetPID: Int32
        if let pid = qemuBackend?.qemuProcessID {
            targetPID = pid
        } else if virtualMachine != nil {
            targetPID = getpid()
        } else {
            memoryResidentMB = record.config.memoryMB
            return
        }
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let ret = proc_pidinfo(targetPID, PROC_PIDTASKINFO, 0, &info, size)
        guard ret == size else { return }

        memoryResidentMB = qemuBackend != nil
            ? Int(info.pti_resident_size / (1024 * 1024))
            : min(record.config.memoryMB, max(256, Int(info.pti_resident_size / (1024 * 1024))))
        // proc_taskinfo CPU times are Mach absolute-time ticks (125/3 ns each on Apple Silicon),
        // not nanoseconds; without the conversion CPU% read ~41x too low.
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = info.pti_total_user &+ info.pti_total_system
        let totalNS = timebase.denom == 0 ? ticks : ticks / UInt64(timebase.denom) &* UInt64(timebase.numer)
        let now = Date()
        if let prevDate = prevCPUSampleDate, totalNS >= prevCPUTimeNS {
            let wallNS = now.timeIntervalSince(prevDate) * 1_000_000_000.0
            if wallNS > 0 {
                let pct = (Double(totalNS - prevCPUTimeNS) / wallNS) * 100.0
                cpuUsagePercent = min(Double(record.config.cpuCount * 100), max(0, pct))
                cpuHistory.append(cpuUsagePercent)
                if cpuHistory.count > 30 {
                    cpuHistory.removeFirst(cpuHistory.count - 30)
                }
            }
        }
        prevCPUTimeNS = totalNS
        prevCPUSampleDate = now
    }

    private static func loadThumbnail(in bundleURL: URL) -> NSImage? {
        let url = VMBundleStore.thumbnailURL(in: bundleURL)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return NSImage(contentsOf: url)
    }

    private func markStartedTimestamp() {
        record.config.lastStartedAt = Date()
        try? store.saveConfig(record.config, in: record.bundleURL)
    }
}

extension VMController: VZVirtualMachineDelegate {
    nonisolated public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        Task { @MainActor in
            self.gracefulStopWatchdogTask?.cancel()
            self.gracefulStopWatchdogTask = nil
            self.avfForceStopFallbackTask?.cancel()
            self.avfForceStopFallbackTask = nil
            self.stopTelemetryLoop()
            self.virtualMachine = nil
            self.attachedRuntimeISOs = []
            self.hotpluggedDevices = [:]
            self.store.clearSavedState(in: self.record.bundleURL)
            if let reloaded = try? self.store.reloadRecord(at: self.record.bundleURL) {
                self.record = reloaded
            }
            self.runtimeState = .stopped
            self.onDidBecomeInactive?(self.record.id)
        }
    }

    nonisolated public func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        Task { @MainActor in
            self.gracefulStopWatchdogTask?.cancel()
            self.gracefulStopWatchdogTask = nil
            self.avfForceStopFallbackTask?.cancel()
            self.avfForceStopFallbackTask = nil
            self.stopTelemetryLoop()
            self.virtualMachine = nil
            self.attachedRuntimeISOs = []
            self.hotpluggedDevices = [:]
            self.lastErrorMessage = error.localizedDescription
            self.runtimeState = .error(error.localizedDescription)
            self.onDidBecomeInactive?(self.record.id)
        }
    }
}
