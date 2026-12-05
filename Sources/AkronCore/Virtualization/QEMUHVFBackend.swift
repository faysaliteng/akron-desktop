import AppKit
import AVFoundation
import Foundation

public enum QEMUHVFError: LocalizedError {
    case binaryNotFound(String)
    case firmwareNotFound(String)
    case socketTimeout(String)
    case qmpError(String)
    case invalidPPM(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let msg): return msg
        case .firmwareNotFound(let msg): return msg
        case .socketTimeout(let msg): return msg
        case .qmpError(let msg): return msg
        case .invalidPPM(let msg): return msg
        case .launchFailed(let msg): return msg
        }
    }
}

public struct QEMUCapabilities: Sendable {
    public let hasVirtioGPUGL: Bool
    public let hasVirtioGPURutabaga: Bool
    public let hasSwtpm: Bool

    public init(hasVirtioGPUGL: Bool, hasVirtioGPURutabaga: Bool, hasSwtpm: Bool) {
        self.hasVirtioGPUGL = hasVirtioGPUGL
        self.hasVirtioGPURutabaga = hasVirtioGPURutabaga
        self.hasSwtpm = hasSwtpm
    }
}

public struct QEMURuntimeEndpoints: Codable, Equatable, Sendable {
    public var vmID: UUID
    public var pid: Int32
    public var qmpSocketPath: String
    public var vncSocketPath: String
    public var coherenceSocketPath: String
    public var coherenceTCPPort: Int
    public var agentExecTCPPort: Int
    public var swtpmSocketPath: String?
    public var cameraUSBIPPort: Int?
    public var macFilesWebDAVPort: Int?
    public var displayWidth: Int
    public var displayHeight: Int

    public init(
        vmID: UUID,
        pid: Int32,
        qmpSocketPath: String,
        vncSocketPath: String,
        coherenceSocketPath: String,
        coherenceTCPPort: Int,
        agentExecTCPPort: Int,
        swtpmSocketPath: String? = nil,
        cameraUSBIPPort: Int? = nil,
        macFilesWebDAVPort: Int? = nil,
        displayWidth: Int,
        displayHeight: Int
    ) {
        self.vmID = vmID
        self.pid = pid
        self.qmpSocketPath = qmpSocketPath
        self.vncSocketPath = vncSocketPath
        self.coherenceSocketPath = coherenceSocketPath
        self.coherenceTCPPort = coherenceTCPPort
        self.agentExecTCPPort = agentExecTCPPort
        self.swtpmSocketPath = swtpmSocketPath
        self.cameraUSBIPPort = cameraUSBIPPort
        self.macFilesWebDAVPort = macFilesWebDAVPort
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
    }
}

/// Manages a headless `qemu-system-aarch64` instance accelerated by Apple Hypervisor.framework (`-accel hvf`),
/// with EDK2 UEFI firmware, adaptive `virtio-gpu-pci` + `ramfb` graphics, `swtpm` TPM 2.0, USB 3.0 passthrough,
/// NVMe/VirtIO storage, live hot-swappable USB CD-ROM (`scsicd_hot0`), bidirectional `qemu-vdagent` clipboard,
/// CoreAudio HDA sound, NAT port forwarding, SMB shared folders, QMP suspend/resume (`state.qemumig`),
/// and local VNC UNIX socket.
public final class QEMUHVFBackend: @unchecked Sendable {
    public let config: VMConfig
    public let bundleURL: URL
    public let runtimeDirURL: URL
    public let vncSocketURL: URL
    public let qmpSocketURL: URL
    public let coherenceSocketURL: URL
    public let swtpmSocketURL: URL
    public let endpointsFileURL: URL
    public private(set) var coherenceTCPPort: Int = 0
    public private(set) var agentExecTCPPort: Int = 0
    public private(set) var cameraUSBIPPort: Int = 0
    public private(set) var macFilesWebDAVPort: Int = 0

    public var onRunning: (@Sendable () -> Void)?
    public var onTerminated: (@Sendable (_ status: Int32, _ stderrText: String) -> Void)?

    public var qemuProcessID: Int32? {
        if let proc = qemuProcess, proc.isRunning {
            return proc.processIdentifier
        }
        if let pid = adoptedPID, Darwin.kill(pid, 0) == 0 {
            return pid
        }
        return nil
    }

    private var qemuProcess: Process?
    private var swtpmProcess: Process?
    private var adoptedPID: Int32?
    private var adoptedExitSource: DispatchSourceProcess?
    private let cameraServer = MacCameraUSBIPServer()
    private let macFilesServer = MacSharedFolderServer()
    private let qmpLock = NSLock()
    private var stderrBuffer = Data()
    private let stderrLock = NSLock()
    private var isStoppingIntentionally = false

    private static let cachedCapabilitiesLock = NSLock()
    private static var cachedCapabilities: QEMUCapabilities?

    public init(config: VMConfig, bundleURL: URL) {
        self.config = config
        self.bundleURL = bundleURL
        let shortID = String(config.id.uuidString.prefix(8)).lowercased()
        self.runtimeDirURL = URL(fileURLWithPath: "/tmp/akron-vm-\(shortID)", isDirectory: true)
        self.vncSocketURL = runtimeDirURL.appendingPathComponent("vnc.sock", isDirectory: false)
        self.qmpSocketURL = runtimeDirURL.appendingPathComponent("qmp.sock", isDirectory: false)
        self.coherenceSocketURL = runtimeDirURL.appendingPathComponent("coherence.sock", isDirectory: false)
        self.swtpmSocketURL = runtimeDirURL.appendingPathComponent("swtpm.sock", isDirectory: false)
        self.endpointsFileURL = runtimeDirURL.appendingPathComponent("endpoints.json", isDirectory: false)
    }

    public static func locateSwtpmBinary() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/swtpm",
            "/usr/local/bin/swtpm"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    public static var isSwtpmInstalled: Bool {
        locateSwtpmBinary() != nil
    }

    public static func probeCapabilities() -> QEMUCapabilities {
        cachedCapabilitiesLock.lock()
        if let existing = cachedCapabilities {
            cachedCapabilitiesLock.unlock()
            return existing
        }
        cachedCapabilitiesLock.unlock()

        var hasGL = false
        var hasRutabaga = false
        if let qemuURL = try? locateQEMUBinary() {
            let proc = Process()
            proc.executableURL = qemuURL
            proc.arguments = ["-device", "help"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            if (try? proc.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                let text = String(decoding: data, as: UTF8.self)
                hasGL = text.contains("virtio-gpu-gl-pci")
                hasRutabaga = text.contains("virtio-gpu-rutabaga-pci")
            }
        }
        let caps = QEMUCapabilities(
            hasVirtioGPUGL: hasGL,
            hasVirtioGPURutabaga: hasRutabaga,
            hasSwtpm: isSwtpmInstalled
        )
        cachedCapabilitiesLock.lock()
        cachedCapabilities = caps
        cachedCapabilitiesLock.unlock()
        return caps
    }

    public static var isSambaInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: "/opt/homebrew/sbin/samba-dot-org-smbd") ||
        FileManager.default.isExecutableFile(atPath: "/usr/local/sbin/smbd")
    }

    // MARK: - Tool & Firmware Discovery

    public static func locateQEMUBinary() throws -> URL {
        let candidates = [
            "/opt/homebrew/bin/qemu-system-aarch64",
            "/usr/local/bin/qemu-system-aarch64",
            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/qemu/qemu-system-aarch64").path
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        throw QEMUHVFError.binaryNotFound(
            "qemu-system-aarch64 not found. Install it via Homebrew (`brew install qemu`) to boot Windows 11 and SATA VMs with HVF acceleration."
        )
    }

    public static func locateFirmware() throws -> (code: URL, vars: URL?) {
        let fm = FileManager.default
        let searchDirs = [
            "/opt/homebrew/share/qemu",
            "/usr/local/share/qemu",
            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/qemu").path
        ]
        for dir in searchDirs {
            let code = URL(fileURLWithPath: dir).appendingPathComponent("edk2-aarch64-code.fd")
            if fm.fileExists(atPath: code.path) {
                let vars = URL(fileURLWithPath: dir).appendingPathComponent("edk2-arm-vars.fd")
                return (code, fm.fileExists(atPath: vars.path) ? vars : nil)
            }
        }
        throw QEMUHVFError.firmwareNotFound(
            "EDK2 ARM64 UEFI firmware (edk2-aarch64-code.fd) was not found in /opt/homebrew/share/qemu."
        )
    }

    public static func validateConfiguration(config: VMConfig, bundleURL: URL) throws {
        _ = try locateQEMUBinary()
        _ = try locateFirmware()
        let diskURL = VMBundleStore.diskURL(in: bundleURL)
        guard FileManager.default.fileExists(atPath: diskURL.path) else {
            throw VMBuilderError.missingDiskImage(diskURL.path)
        }
        let isoPaths = [config.isoPath, config.unattendedISOPath, config.additionalISOPath]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for path in isoPaths {
            guard FileManager.default.fileExists(atPath: path) else {
                throw VMBuilderError.missingISO(path)
            }
        }
    }

    // MARK: - Lifecycle

    public func start(
        bootOnceFromISO: Bool = false,
        incomingMigrationURL: URL? = nil,
        enableHostAudio: Bool = true
    ) throws {
        let fm = FileManager.default
        let qemuURL = try Self.locateQEMUBinary()
        let firmware = try Self.locateFirmware()
        try Self.validateConfiguration(config: config, bundleURL: bundleURL)

        cleanupStaleInstance()
        try? fm.removeItem(at: runtimeDirURL)
        try fm.createDirectory(at: runtimeDirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        self.coherenceTCPPort = Self.allocateFreeLocalhostTCPPort() ?? 0
        self.agentExecTCPPort = Self.allocateFreeLocalhostTCPPort() ?? 0

        let caps = Self.probeCapabilities()
        let tpmDirURL = VMBundleStore.tpmDirectoryURL(in: bundleURL)
        let shouldAttachTPM = config.enableTPM2 && caps.hasSwtpm && (incomingMigrationURL == nil || fm.fileExists(atPath: tpmDirURL.path))
        if shouldAttachTPM, let swtpmBin = Self.locateSwtpmBinary() {
            try startSwtpmDaemon(binary: swtpmBin, stateDir: tpmDirURL)
        }

        if config.enableCamera {
            self.cameraUSBIPPort = (try? cameraServer.start(preferredPort: 3240, preferredDeviceID: config.preferredCameraUniqueID)) ?? 0
        } else {
            cameraServer.stop()
            self.cameraUSBIPPort = 0
        }

        if config.enableMacFilesSharing || !config.sharedFolders.isEmpty {
            self.macFilesWebDAVPort = (try? macFilesServer.start(
                preferredPort: 29545,
                enableMacFiles: config.enableMacFilesSharing,
                customShares: config.sharedFolders
            )) ?? 0
        } else {
            macFilesServer.stop()
            self.macFilesWebDAVPort = 0
        }

        let pflashSize: Int64 = 67_108_864
        let codePath: URL
        let varsURL = VMBundleStore.qemuEFIVarsURL(in: bundleURL)
        do {
            codePath = try ensurePFlashCode(source: firmware.code, expectedBytes: pflashSize)
            try ensurePFlashVars(at: varsURL, template: firmware.vars, expectedBytes: pflashSize)
        } catch {
            // swtpm, the camera and the WebDAV servers are already running; don't orphan them.
            stopSwtpmDaemon()
            throw error
        }

        let consoleLogURL = VMBundleStore.consoleLogURL(in: bundleURL)
        if !fm.fileExists(atPath: consoleLogURL.path) {
            fm.createFile(atPath: consoleLogURL.path, contents: nil)
        }

        let args = buildArguments(
            codePath: codePath.path,
            varsPath: varsURL.path,
            consoleLogPath: consoleLogURL.path,
            bootOnceFromISO: bootOnceFromISO,
            incomingMigrationPath: incomingMigrationURL?.path,
            enableHostAudio: enableHostAudio,
            attachTPM2: shouldAttachTPM,
            capabilities: caps
        )

        let proc = Process()
        proc.executableURL = qemuURL
        proc.arguments = args

        let stderrURL = runtimeDirURL.appendingPathComponent("qemu-stderr.log")
        fm.createFile(atPath: stderrURL.path, contents: nil)
        let stderrHandle = try? FileHandle(forWritingTo: stderrURL)
        proc.standardError = stderrHandle ?? FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice

        adoptedExitSource?.cancel()
        adoptedExitSource = nil
        adoptedPID = nil

        isStoppingIntentionally = false
        proc.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.stopSwtpmDaemon()
            let rawErr = (try? Data(contentsOf: stderrURL).suffix(64 * 1024)) ?? Data()
            let errText = String(decoding: rawErr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let code = self.isStoppingIntentionally ? 0 : finished.terminationStatus
            self.onTerminated?(code, errText)
        }

        do {
            try proc.run()
            try? stderrHandle?.close()
        } catch {
            try? stderrHandle?.close()
            stopSwtpmDaemon()
            throw error
        }
        self.qemuProcess = proc
        writeEndpointsMetadata(pid: proc.processIdentifier, hasTPM: shouldAttachTPM)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                try self.waitForSocketAndVerifyQMP(timeoutSeconds: incomingMigrationURL != nil ? 35.0 : 8.0)
                if let migURL = incomingMigrationURL {
                    // Large RAM images on an external drive can take minutes to decompress; keep
                    // polling while QEMU is alive instead of declaring "running" after 45 s.
                    let deadline = Date().addingTimeInterval(900.0)
                    while Date() < deadline && proc.isRunning {
                        let statusResp = (try? self.sendRawQMP(#"{"execute":"query-status"}"#)) ?? ""
                        if statusResp.contains(#""inmigrate""#) {
                            Thread.sleep(forTimeInterval: 0.25)
                            continue
                        }
                        if statusResp.contains(#""paused""#) || statusResp.contains(#""finish-migrate""#) {
                            _ = try? self.sendQMPCommand(execute: "cont")
                            Thread.sleep(forTimeInterval: 0.2)
                            continue
                        }
                        if statusResp.contains(#""running""#) {
                            try? FileManager.default.removeItem(at: migURL)
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.25)
                    }
                }
                self.onRunning?()
            } catch {
                if proc.isRunning {
                    self.onRunning?()
                }
            }
        }
    }

    public func pause() throws {
        try sendQMPCommand(execute: "stop")
    }

    public func resume() throws {
        try sendQMPCommand(execute: "cont")
    }

    public func suspend(to stateURL: URL, resumeOnFailure: Bool = true) throws {
        do {
            try performSuspend(to: stateURL)
        } catch {
            // Never leave the guest frozen behind a failed save: cancel the migration and resume.
            _ = try? sendQMPCommand(execute: "migrate_cancel")
            try? FileManager.default.removeItem(at: stateURL)
            if resumeOnFailure {
                _ = try? sendQMPCommand(execute: "cont")
            }
            throw error
        }
    }

    private func performSuspend(to stateURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: stateURL.path) {
            try fm.removeItem(at: stateURL)
        }
        _ = try? sendQMPCommand(execute: "stop")
        let escapedPath = stateURL.path
            .replacingOccurrences(of: "'", with: "'\\''")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let migJSON = #"{"execute":"migrate","arguments":{"uri":"exec:gzip -1 -c > '\#(escapedPath)'"}}"#
        try sendRawQMP(migJSON)

        let deadline = Date().addingTimeInterval(180.0)
        while Date() < deadline {
            let statusResp = try sendRawQMP(#"{"execute":"query-migrate"}"#)
            if statusResp.contains(#""completed""#) {
                isStoppingIntentionally = true
                Thread.sleep(forTimeInterval: 0.25)
                _ = try? sendQMPCommand(execute: "quit")
                return
            }
            if statusResp.contains(#""failed""#) || statusResp.contains(#""cancelled""#) {
                try? fm.removeItem(at: stateURL)
                throw QEMUHVFError.qmpError("VM suspend migration failed: \(statusResp)")
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw QEMUHVFError.socketTimeout("Timed out while saving QEMU HVF VM state.")
    }

    public func requestGracefulStop() throws {
        try sendQMPCommand(execute: "system_powerdown")
    }

    public func resetSystem() throws {
        try sendQMPCommand(execute: "system_reset")
    }

    /// Reattaches this backend to an already-running QEMU HVF process from `endpoints.json`
    /// so restarting `AkronDesktop` never interrupts live VMs.
    @discardableResult
    public func attachToExistingRuntime(_ endpoints: QEMURuntimeEndpoints) -> Bool {
        let pid = endpoints.pid
        guard pid > 0, Darwin.kill(pid, 0) == 0, Self.isQMPAlive(for: config.id) else {
            return false
        }

        adoptedExitSource?.cancel()
        adoptedExitSource = nil
        self.adoptedPID = pid
        self.coherenceTCPPort = endpoints.coherenceTCPPort
        self.agentExecTCPPort = endpoints.agentExecTCPPort
        self.isStoppingIntentionally = false

        if config.enableCamera {
            self.cameraUSBIPPort = (try? cameraServer.start(preferredPort: 3240, preferredDeviceID: config.preferredCameraUniqueID)) ?? 0
        } else {
            cameraServer.stop()
            self.cameraUSBIPPort = 0
        }

        if config.enableMacFilesSharing || !config.sharedFolders.isEmpty {
            self.macFilesWebDAVPort = (try? macFilesServer.start(
                preferredPort: 29545,
                enableMacFiles: config.enableMacFilesSharing,
                customShares: config.sharedFolders
            )) ?? 0
        } else {
            macFilesServer.stop()
            self.macFilesWebDAVPort = 0
        }

        writeEndpointsMetadata(pid: pid, hasTPM: endpoints.swtpmSocketPath != nil)

        let source = DispatchSource.makeProcessSource(
            identifier: pid,
            eventMask: .exit,
            queue: .global(qos: .userInitiated)
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.adoptedExitSource?.cancel()
            self.adoptedExitSource = nil
            self.adoptedPID = nil
            self.stopSwtpmDaemon()
            self.onTerminated?(0, "")
        }
        source.resume()
        self.adoptedExitSource = source

        if Darwin.kill(pid, 0) != 0 {
            source.cancel()
            self.adoptedExitSource = nil
            self.adoptedPID = nil
            stopSwtpmDaemon()
            return false
        }
        return true
    }

    public func forceStop() {
        adoptedExitSource?.cancel()
        adoptedExitSource = nil
        isStoppingIntentionally = true
        _ = try? sendQMPCommand(execute: "quit")

        if let proc = qemuProcess, proc.isRunning {
            let deadline = Date().addingTimeInterval(2.5)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                proc.terminate()
                let termDeadline = Date().addingTimeInterval(0.6)
                while proc.isRunning && Date() < termDeadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if proc.isRunning {
                    _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                }
            }
            stopSwtpmDaemon()
        } else if let pid = adoptedPID {
            let deadline = Date().addingTimeInterval(2.0)
            while Darwin.kill(pid, 0) == 0 && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGTERM)
                let termDeadline = Date().addingTimeInterval(0.6)
                while Darwin.kill(pid, 0) == 0 && Date() < termDeadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if Darwin.kill(pid, 0) == 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
            adoptedPID = nil
            stopSwtpmDaemon()
            onTerminated?(0, "")
        } else {
            stopSwtpmDaemon()
        }
    }

    public func attachUSBHostDevice(_ device: USBPassthroughFilter) throws {
        let json = #"{"execute":"device_add","arguments":{"driver":"usb-host","bus":"xhci0.0","id":"\#(device.qmpDeviceID)","vendorid":\#(device.vendorID),"productid":\#(device.productID)}}"#
        _ = try sendRawQMP(json)
    }

    public func detachUSBHostDevice(_ device: USBPassthroughFilter) throws {
        let json = #"{"execute":"device_del","arguments":{"id":"\#(device.qmpDeviceID)"}}"#
        _ = try sendRawQMP(json)
    }

    public func mountISO(url: URL) throws {
        let escaped = url.path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let json = #"{"execute":"blockdev-change-medium","arguments":{"id":"scsicd_hot0","filename":"\#(escaped)","format":"raw"}}"#
        _ = try sendRawQMP(json)
    }

    /// Re-opens every guest CD drive that currently holds `path`, so QEMU reads the file now at
    /// that path instead of the image it opened earlier (an atomic rebuild leaves QEMU on the old
    /// inode). Returns true when at least one drive was refreshed.
    @discardableResult
    public func refreshMedia(holding path: String) -> Bool {
        guard let resp = try? sendRawQMP(#"{"execute":"query-block"}"#),
              let data = resp.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blocks = obj["return"] as? [[String: Any]] else {
            return false
        }
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        var refreshed = false
        for block in blocks {
            guard let device = block["device"] as? String, !device.isEmpty,
                  let inserted = block["inserted"] as? [String: Any],
                  let file = inserted["file"] as? String,
                  URL(fileURLWithPath: file).standardizedFileURL.path == target else { continue }
            let args: [String: Any] = [
                "device": device, "filename": target, "format": "raw", "read-only-mode": "read-only"
            ]
            guard let json = try? JSONSerialization.data(withJSONObject: ["execute": "blockdev-change-medium", "arguments": args]),
                  let line = String(data: json, encoding: .utf8) else { continue }
            if (try? sendRawQMP(line)) != nil { refreshed = true }
        }
        return refreshed
    }

    public func ejectISO() throws {
        _ = try sendRawQMP(#"{"execute":"eject","arguments":{"id":"scsicd_hot0","force":true}}"#)
    }

    public func sendSpaceKey() throws {
        try sendKeyCombo(["spc"])
    }

    public func sendAudioMuteKey() {
        try? sendKeyCombo(["audiomute"])
    }

    public func sendKeyCombo(_ qcodes: [String]) throws {
        let entries = qcodes.map { #"{"type":"qcode","data":"\#($0)"}"# }.joined(separator: ",")
        let json = #"{"execute":"send-key","arguments":{"keys":[\#(entries)]}}"#
        _ = try sendRawQMP(json)
    }

    public func sendPointerClickEvent(
        x: Int,
        y: Int,
        screenWidth: Int,
        screenHeight: Int,
        button: String = "left",
        down: Bool
    ) throws {
        let safeW = max(2, screenWidth)
        let safeH = max(2, screenHeight)
        let clampedX = min(max(0, x), safeW - 1)
        let clampedY = min(max(0, y), safeH - 1)
        let qmpX = (clampedX * 32767) / (safeW - 1)
        let qmpY = (clampedY * 32767) / (safeH - 1)
        let btnName = (button == "right" || button == "middle") ? button : "left"
        let downLit = down ? "true" : "false"
        let json = #"{"execute":"input-send-event","arguments":{"events":[{"type":"abs","data":{"axis":"x","value":\#(qmpX)}},{"type":"abs","data":{"axis":"y","value":\#(qmpY)}},{"type":"btn","data":{"down":\#(downLit),"button":"\#(btnName)"}}]}}"#
        _ = try sendRawQMP(json)
    }

    public func captureScreenshot(to pngURL: URL) throws {
        let ppmURL = runtimeDirURL.appendingPathComponent("screen-\(UUID().uuidString.prefix(8)).ppm")
        defer { try? FileManager.default.removeItem(at: ppmURL) }

        let escaped = ppmURL.path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let json = #"{"execute":"screendump","arguments":{"filename":"\#(escaped)"}}"#
        _ = try sendRawQMP(json)

        let deadline = Date().addingTimeInterval(3.0)
        while !FileManager.default.fileExists(atPath: ppmURL.path) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard FileManager.default.fileExists(atPath: ppmURL.path) else {
            throw QEMUHVFError.qmpError("QEMU screendump did not produce an image at \(ppmURL.path).")
        }

        Thread.sleep(forTimeInterval: 0.04)
        let ppmData = try Data(contentsOf: ppmURL)
        let pngData = try Self.convertPPMToPNG(ppmData: ppmData)
        try pngData.write(to: pngURL, options: .atomic)
    }

    // MARK: - PPM -> PNG Decoder

    public static func convertPPMToPNG(ppmData: Data) throws -> Data {
        var idx = 0
        let count = ppmData.count

        func skipWhitespaceAndComments() {
            while idx < count {
                let b = ppmData[idx]
                if b == 0x23 {
                    while idx < count && ppmData[idx] != 0x0A {
                        idx += 1
                    }
                } else if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    idx += 1
                } else {
                    break
                }
            }
        }

        func readToken() -> String? {
            skipWhitespaceAndComments()
            let start = idx
            while idx < count {
                let b = ppmData[idx]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x23 {
                    break
                }
                idx += 1
            }
            guard idx > start else { return nil }
            return String(decoding: ppmData[start..<idx], as: UTF8.self)
        }

        guard let magic = readToken(), magic == "P6" else {
            throw QEMUHVFError.invalidPPM("Unsupported PPM magic header (expected P6 binary RGB).")
        }
        guard let wStr = readToken(), let width = Int(wStr), width > 0,
              let hStr = readToken(), let height = Int(hStr), height > 0,
              let maxStr = readToken(), let maxVal = Int(maxStr), maxVal > 0 else {
            throw QEMUHVFError.invalidPPM("Malformed PPM dimensions or maxval header.")
        }

        guard idx < count else {
            throw QEMUHVFError.invalidPPM("Truncated PPM header before pixel data.")
        }
        idx += 1

        let bytesPerChannel = maxVal > 255 ? 2 : 1
        let expectedPixelBytes = width * height * 3 * bytesPerChannel
        guard count - idx >= expectedPixelBytes else {
            throw QEMUHVFError.invalidPPM("Truncated PPM pixel payload (expected \(expectedPixelBytes) bytes, got \(count - idx)).")
        }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 3,
            hasAlpha: false,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: width * 3,
            bitsPerPixel: 24
        ), let dst = rep.bitmapData else {
            throw QEMUHVFError.invalidPPM("Failed to allocate NSBitmapImageRep for screenshot.")
        }

        let totalPixels = width * height * 3
        ppmData.withUnsafeBytes { rawBuf in
            guard let srcBase = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            if bytesPerChannel == 1 && maxVal == 255 {
                memcpy(dst, srcBase + idx, totalPixels)
            } else {
                for i in 0..<totalPixels {
                    let val: Int
                    if bytesPerChannel == 2 {
                        let hi = Int(srcBase[idx + i * 2])
                        let lo = Int(srcBase[idx + i * 2 + 1])
                        val = (hi << 8) | lo
                    } else {
                        val = Int(srcBase[idx + i])
                    }
                    dst[i] = UInt8(min(255, (val * 255) / maxVal))
                }
            }
        }

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            throw QEMUHVFError.invalidPPM("Failed to encode PNG from bitmap.")
        }
        return pngData
    }

    // MARK: - Linux Cold-Boot Helper

    public static func isDiskUninitialized(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return true }
        defer { try? handle.close() }
        let header = handle.readData(ofLength: 4096)
        guard header.count >= 512 else { return true }
        return header.allSatisfy { $0 == 0 }
    }

    // MARK: - QEMU Argument Builder

    public func buildArguments(
        codePath: String,
        varsPath: String,
        consoleLogPath: String,
        bootOnceFromISO: Bool,
        incomingMigrationPath: String?,
        enableHostAudio: Bool,
        attachTPM2: Bool = false,
        capabilities: QEMUCapabilities? = nil
    ) -> [String] {
        let caps = capabilities ?? Self.probeCapabilities()
        let w = max(1024, config.display.width)
        let h = max(768, config.display.height)
        let primaryDiskURL = VMBundleStore.diskURL(in: bundleURL)
        let primaryDiskPath = primaryDiskURL.path

        let machineSpec = config.osFamily.isWindows
            ? "virt,highmem=on,gic-version=max"
            : "virt,acpi=off,highmem=on,gic-version=max"

        var args: [String] = [
            "-accel", "hvf",
            "-cpu", "host,pauth=off",
            "-M", machineSpec,
            "-smp", "\(max(1, config.cpuCount))",
            "-m", "\(max(512, config.memoryMB))M",
            "-rtc", (config.osFamily.isWindows ? "base=localtime" : "base=utc"),
            "-nodefaults",
            "-drive", "if=pflash,format=raw,unit=0,file=\(Self.qemuOpt(codePath)),readonly=on",
            "-drive", "if=pflash,format=raw,unit=1,file=\(Self.qemuOpt(varsPath))"
        ]

        // Display: once Windows has viogpudo.sys installed (or on non-Windows), expose pure widescreen virtio-gpu
        // as Display 1. Automatically use GL/Rutabaga 3D devices when compiled into QEMU, else expanded 512 MB VRAM.
        let gpuDeviceName: String
        if (config.gpuAccelerationMode == .autoMetal3D || config.gpuAccelerationMode == .virtioGPU3D) && caps.hasVirtioGPURutabaga {
            gpuDeviceName = "virtio-gpu-rutabaga-pci"
        } else if (config.gpuAccelerationMode == .autoMetal3D || config.gpuAccelerationMode == .virtioGPU3D) && caps.hasVirtioGPUGL {
            gpuDeviceName = "virtio-gpu-gl-pci"
        } else {
            gpuDeviceName = "virtio-gpu-pci"
        }
        let gpuSpec = "\(gpuDeviceName),id=vgpu0,xres=\(w),yres=\(h),edid=on,max_outputs=1,max_hostmem=536870912"

        let usePureVirtIOGPU = (!config.osFamily.isWindows)
            || WindowsGuestMigrator.isServiceInstalled("VioGpuDod", in: primaryDiskURL)
            || WindowsGuestMigrator.isServiceInstalled("viogpudo", in: primaryDiskURL)
        if usePureVirtIOGPU {
            args += ["-device", gpuSpec]
        } else {
            args += [
                "-device", "ramfb",
                "-device", gpuSpec
            ]
        }

        // Hardware TPM 2.0 (swtpm): ppi=off is required for Apple Silicon HVF 16KB page alignment
        if attachTPM2 {
            args += [
                "-chardev", "socket,id=chrtpm,path=\(swtpmSocketURL.path)",
                "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
                "-device", "tpm-tis-device,tpmdev=tpm0,ppi=off"
            ]
        }

        args += [
            "-device", "qemu-xhci,id=xhci0",
            "-device", "usb-kbd,bus=xhci0.0",
            "-device", "usb-tablet,bus=xhci0.0"
        ]

        for usbDev in config.usbPassthroughDevices {
            args += ["-device", "usb-host,bus=xhci0.0,id=\(usbDev.qmpDeviceID),vendorid=\(usbDev.vendorID),productid=\(usbDev.productID)"]
        }

        let trimmedPrimaryISO = config.isoPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasPrimaryISO = !trimmedPrimaryISO.isEmpty && FileManager.default.fileExists(atPath: trimmedPrimaryISO)
        let preferCDFirst = hasPrimaryISO && (config.bootOrder == .cdFirst || bootOnceFromISO || Self.isDiskUninitialized(at: primaryDiskURL))

        let cacheMode: String
        switch config.diskCacheMode {
        case .automatic, .cached: cacheMode = "writeback"
        case .uncached: cacheMode = "none"
        }

        // Primary disk: always bootindex=1 by default (an empty disk falls through to iso0;
        // once Windows Setup partitions disk0, subsequent reboots boot disk0 without wiping again).
        appendDiskArgs(
            to: &args,
            id: "disk0",
            path: primaryDiskPath,
            bus: config.storageBus,
            cacheMode: cacheMode,
            readOnly: false,
            bootIndex: (config.bootOrder == .uefiSetup) ? nil : (preferCDFirst ? 2 : 1),
            nvmeSerial: "akron-nvme-0"
        )

        for (index, extra) in config.additionalDisks.enumerated() {
            let extraPath: String
            if let extPath = extra.externalPath, !extPath.isEmpty {
                extraPath = extPath
            } else {
                extraPath = bundleURL.appendingPathComponent(extra.relativeFilename, isDirectory: false).path
            }
            guard FileManager.default.fileExists(atPath: extraPath) else { continue }
            appendDiskArgs(
                to: &args,
                id: "disk\(index + 1)",
                path: extraPath,
                bus: extra.storageBus,
                cacheMode: cacheMode,
                readOnly: extra.readOnly,
                bootIndex: nil,
                nvmeSerial: "akron-nvme-\(index + 1)"
            )
        }

        // Primary hot-swappable optical CD-ROM (`scsicd_hot0`)
        if hasPrimaryISO {
            args += ["-drive", "id=cdhot0,file=\(Self.qemuOpt(trimmedPrimaryISO)),if=none,media=cdrom,readonly=on,format=raw,file.locking=off"]
        } else {
            args += ["-drive", "id=cdhot0,if=none,media=cdrom,readonly=on"]
        }
        args += ["-device", "usb-bot,id=bot_hot0,bus=xhci0.0"]
        var hotCDDevice = "scsi-cd,id=scsicd_hot0,bus=bot_hot0.0,drive=cdhot0"
        if hasPrimaryISO && config.bootOrder != .uefiSetup {
            hotCDDevice += preferCDFirst ? ",bootindex=1" : ",bootindex=2"
        }
        args += ["-device", hotCDDevice]

        // Secondary ISOs (Autounattend seed + Guest Tools) deduplicated against primaryISO
        let extraISOs = [config.unattendedISOPath, config.additionalISOPath]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != trimmedPrimaryISO && FileManager.default.fileExists(atPath: $0) }
        for (idx, isoPath) in extraISOs.enumerated() {
            let driveID = "iso_extra\(idx)"
            let botID = "cdbot_extra\(idx)"
            args += [
                "-drive", "id=\(driveID),file=\(Self.qemuOpt(isoPath)),if=none,media=cdrom,readonly=on,format=raw,file.locking=off",
                "-device", "usb-bot,id=\(botID),bus=xhci0.0",
                "-device", "scsi-cd,bus=\(botID).0,drive=\(driveID)"
            ]
        }

        // Shared Folders: use Samba SMB share for the primary share when available, plus USB FAT drives for all remaining shares
        let validShares = config.sharedFolders.filter { FileManager.default.fileExists(atPath: $0.hostPath) }
        let hasSamba = Self.isSambaInstalled

        // Networking + Port Forwarding + SMB + Coherence TCP Fallback
        var usedSMBPrimary = false
        switch config.networkMode {
        case .nat, .bridged:
            var netdevSpec = "user,id=net0"
            for rule in config.portForwards {
                netdevSpec += ",hostfwd=\(rule.proto)::\(rule.hostPort)-:\(rule.guestPort)"
            }
            if coherenceTCPPort > 0 && !config.portForwards.contains(where: { $0.guestPort == 29541 }) {
                netdevSpec += ",hostfwd=tcp:127.0.0.1:\(coherenceTCPPort)-:29541"
            }
            if agentExecTCPPort > 0 && !config.portForwards.contains(where: { $0.guestPort == 29542 }) {
                netdevSpec += ",hostfwd=tcp:127.0.0.1:\(agentExecTCPPort)-:29542"
            }
            if let primaryShare = validShares.first, hasSamba {
                netdevSpec += ",smb=\(primaryShare.hostPath)"
                usedSMBPrimary = true
            }
            let hasVirtIONetDriver = (!config.osFamily.isWindows)
                || (config.importedFromProvider?.localizedCaseInsensitiveContains("Parallels") == true)
                || (config.additionalISOPath != nil)
                || WindowsGuestMigrator.isServiceInstalled("netkvm", in: primaryDiskURL)
            let nicDevice = hasVirtIONetDriver ? "virtio-net-pci" : "e1000e"
            args += [
                "-netdev", netdevSpec,
                "-device", "\(nicDevice),netdev=net0,mac=\(config.macAddress),romfile="
            ]
        case .none:
            break
        }

        let usbFATShares = usedSMBPrimary ? Array(validShares.dropFirst()) : validShares
        for (idx, share) in usbFATShares.enumerated() {
            let fatPrefix = share.readOnly ? "fat:" : "fat:rw:"
            let driveID = "vvfat\(idx)"
            args += [
                "-drive", "id=\(driveID),file=\(fatPrefix)\(Self.qemuOpt(share.hostPath)),format=raw,if=none",
                "-device", "usb-storage,drive=\(driveID),bus=xhci0.0"
            ]
        }

        // Audio (CoreAudio HDA)
        if enableHostAudio && (config.enableAudioOutput || config.enableAudioInput) {
            let hdaCodec = config.enableAudioInput ? "hda-micro,audiodev=snd0" : "hda-output,audiodev=snd0"
            args += [
                "-audiodev", "coreaudio,id=snd0",
                "-device", "ich9-intel-hda",
                "-device", hdaCodec
            ]
        }

        // Hardware VirtIO Entropy Generator (`viorng.sys`)
        args += ["-device", "virtio-rng-pci"]

        // Always expose VirtIO-Serial bus for Coherence (and SPICE clipboard when enabled)
        args += ["-device", "virtio-serial-pci,id=vser0,max_ports=8"]
        if config.enableClipboardSharing {
            args += [
                "-chardev", "qemu-vdagent,id=vdagent0,name=vdagent,clipboard=on,mouse=off",
                "-device", "virtserialport,bus=vser0.0,chardev=vdagent0,name=com.redhat.spice.0"
            ]
        }
        args += [
            "-chardev", "socket,id=coherence0,path=\(coherenceSocketURL.path),server=on,wait=off",
            "-device", "virtserialport,bus=vser0.0,chardev=coherence0,name=org.akron.coherence.0"
        ]

        if config.enableSerialConsole {
            args += [
                "-chardev", "file,id=charserial0,path=\(Self.qemuOpt(consoleLogPath)),append=on",
                "-serial", "chardev:charserial0"
            ]
        }

        if let incomingMigrationPath, !incomingMigrationPath.isEmpty {
            let escapedMig = incomingMigrationPath.replacingOccurrences(of: "'", with: "'\\''")
            args += ["-incoming", "exec:gzip -dc < '\(escapedMig)'"]
        }

        args += [
            "-display", "none",
            "-vnc", "unix:\(vncSocketURL.path),share=ignore",
            "-qmp", "unix:\(qmpSocketURL.path),server=on,wait=off"
        ]

        return args
    }

    private func appendDiskArgs(
        to args: inout [String],
        id: String,
        path: String,
        bus: StorageBus,
        cacheMode: String,
        readOnly: Bool,
        bootIndex: Int?,
        nvmeSerial: String
    ) {
        var driveSpec = "id=\(id),file=\(Self.qemuOpt(path)),if=none,format=raw,cache=\(cacheMode)"
        if readOnly {
            driveSpec += ",readonly=on"
        }
        args += ["-drive", driveSpec]

        let bootSuffix = bootIndex.map { ",bootindex=\($0)" } ?? ""
        switch bus {
        case .sata, .nvme:
            args += ["-device", "nvme,drive=\(id),serial=\(nvmeSerial)\(bootSuffix)"]
        case .virtio:
            args += ["-device", "virtio-blk-pci,drive=\(id)\(bootSuffix)"]
        }
    }

    // MARK: - Firmware Helpers

    /// QEMU splits option values on ","; a literal comma in a path must be doubled.
    static func qemuOpt(_ value: String) -> String {
        value.replacingOccurrences(of: ",", with: ",,")
    }

    private func ensurePFlashCode(source: URL, expectedBytes: Int64) throws -> URL {
        let attrs = try FileManager.default.attributesOfItem(atPath: source.path)
        let size = (attrs[.size] as? Int64) ?? 0
        if size == expectedBytes {
            return source
        }
        let paddedURL = URL(fileURLWithPath: "/tmp/akron-edk2-aarch64-code-64m.fd")
        if !FileManager.default.fileExists(atPath: paddedURL.path) {
            try FileManager.default.copyItem(at: source, to: paddedURL)
            let fd = open(paddedURL.path, O_RDWR)
            guard fd >= 0 else {
                throw QEMUHVFError.firmwareNotFound("Unable to pad UEFI code image.")
            }
            defer { close(fd) }
            if ftruncate(fd, expectedBytes) != 0 {
                throw QEMUHVFError.firmwareNotFound("Failed to resize padded UEFI code image.")
            }
        }
        return paddedURL
    }

    private func ensurePFlashVars(at url: URL, template: URL?, expectedBytes: Int64) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            if let template, fm.fileExists(atPath: template.path) {
                try fm.copyItem(at: template, to: url)
            } else {
                fm.createFile(atPath: url.path, contents: nil)
            }
        }
        let fd = open(url.path, O_RDWR)
        guard fd >= 0 else {
            throw QEMUHVFError.firmwareNotFound("Unable to open EFI NVRAM variables file at \(url.path).")
        }
        defer { close(fd) }
        var st = stat()
        if fstat(fd, &st) == 0 && st.st_size != expectedBytes {
            _ = ftruncate(fd, expectedBytes)
        }
    }

    // MARK: - QMP UNIX Socket Client

    private func waitForSocketAndVerifyQMP(timeoutSeconds: Double) throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !FileManager.default.fileExists(atPath: qmpSocketURL.path) && Date() < deadline {
            if qemuProcess?.isRunning == false {
                throw QEMUHVFError.launchFailed("QEMU process exited before QMP socket became available.")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard FileManager.default.fileExists(atPath: qmpSocketURL.path) else {
            throw QEMUHVFError.socketTimeout("Timed out waiting for QEMU QMP socket at \(qmpSocketURL.path).")
        }
        _ = try sendQMPCommand(execute: "query-status")
    }

    @discardableResult
    private func sendQMPCommand(execute name: String) throws -> String {
        try sendRawQMP(#"{"execute":"\#(name)"}"#)
    }

    @discardableResult
    private func sendRawQMP(_ commandJSON: String) throws -> String {
        qmpLock.lock()
        defer { qmpLock.unlock() }
        let fd = try connectUnixSocket(path: qmpSocketURL.path)
        defer { close(fd) }

        _ = try readLine(fd: fd)
        try writeAll(fd: fd, text: #"{"execute":"qmp_capabilities"}"# + "\r\n")
        let capResp = try readLineSkippingEvents(fd: fd)
        if capResp.contains(#""error""#) {
            throw QEMUHVFError.qmpError("QMP capabilities error: \(capResp)")
        }
        try writeAll(fd: fd, text: commandJSON + "\r\n")
        let cmdResp = try readLineSkippingEvents(fd: fd)
        if cmdResp.contains(#""error""#) {
            throw QEMUHVFError.qmpError("QMP command error: \(cmdResp)")
        }
        return cmdResp
    }

    private func connectUnixSocket(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw QEMUHVFError.qmpError("Failed to create AF_UNIX socket: \(String(cString: strerror(errno)))")
        }

        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw QEMUHVFError.qmpError("Socket path exceeds sun_path limit: \(path)")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if res != 0 {
            let err = String(cString: strerror(errno))
            close(fd)
            throw QEMUHVFError.qmpError("Failed to connect to QMP socket \(path): \(err)")
        }
        return fd
    }

    private func writeAll(fd: Int32, text: String) throws {
        let data = Array(text.utf8)
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress! + sent, data.count - sent, 0)
            }
            if n <= 0 {
                throw QEMUHVFError.qmpError("Failed writing to QMP socket: \(String(cString: strerror(errno)))")
            }
            sent += n
        }
    }

    private func readLine(fd: Int32) throws -> String {
        var bytes: [UInt8] = []
        var ch: UInt8 = 0
        while true {
            let n = Darwin.recv(fd, &ch, 1, 0)
            if n <= 0 {
                if bytes.isEmpty {
                    throw QEMUHVFError.qmpError("QMP socket closed unexpectedly.")
                }
                break
            }
            if ch == 0x0A { break }
            if ch != 0x0D { bytes.append(ch) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func readLineSkippingEvents(fd: Int32) throws -> String {
        for _ in 0..<24 {
            let line = try readLine(fd: fd)
            if line.contains(#""event""#) {
                continue
            }
            return line
        }
        throw QEMUHVFError.qmpError("Did not receive QMP response.")
    }

    private static func allocateFreeLocalhostTCPPort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { return nil }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard nameRes == 0 else { return nil }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    private func cleanupStaleInstance() {
        let fm = FileManager.default
        if fm.fileExists(atPath: qmpSocketURL.path) {
            _ = try? sendRawQMP(#"{"execute":"quit"}"#)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-f", runtimeDirURL.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        var pids: [pid_t] = []
        if (try? proc.run()) != nil {
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let selfPID = ProcessInfo.processInfo.processIdentifier
            if let text = String(data: data, encoding: .utf8) {
                pids = text
                    .split(whereSeparator: \.isNewline)
                    .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
                    .filter { $0 > 1 && $0 != selfPID }
            }
        }

        guard !pids.isEmpty else { return }

        for pid in pids {
            _ = kill(pid, SIGTERM)
        }

        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            let alive = pids.filter { kill($0, 0) == 0 }
            if alive.isEmpty {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        for pid in pids where kill(pid, 0) == 0 {
            _ = kill(pid, SIGKILL)
        }
        Thread.sleep(forTimeInterval: 0.1)
    }

    // MARK: - swtpm Daemon & Runtime Endpoints

    private func startSwtpmDaemon(binary: URL, stateDir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: swtpmSocketURL.path) {
            try? fm.removeItem(at: swtpmSocketURL)
        }

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = [
            "socket",
            "--tpm2",
            "--tpmstate", "dir=\(stateDir.path)",
            "--ctrl", "type=unixio,path=\(swtpmSocketURL.path),terminate"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        self.swtpmProcess = proc

        let deadline = Date().addingTimeInterval(2.5)
        while !fm.fileExists(atPath: swtpmSocketURL.path) && Date() < deadline {
            if !proc.isRunning {
                stopSwtpmDaemon()
                throw QEMUHVFError.launchFailed("swtpm TPM 2.0 emulator failed to start.")
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
        guard fm.fileExists(atPath: swtpmSocketURL.path) else {
            // Without QEMU ever connecting, swtpm's "terminate" never fires: stop it here.
            stopSwtpmDaemon()
            throw QEMUHVFError.socketTimeout("Timed out waiting for swtpm socket at \(swtpmSocketURL.path).")
        }
    }

    public func switchHostCamera(uniqueID: String?) {
        cameraServer.switchCamera(deviceUniqueID: uniqueID)
    }

    public func updateSharedFolders(enableMacFiles: Bool, customShares: [SharedFolderConfig]) {
        if enableMacFiles || !customShares.isEmpty {
            if macFilesWebDAVPort > 0 {
                macFilesServer.updateConfiguration(enableMacFiles: enableMacFiles, customShares: customShares)
            } else {
                self.macFilesWebDAVPort = (try? macFilesServer.start(
                    preferredPort: 29545,
                    enableMacFiles: enableMacFiles,
                    customShares: customShares
                )) ?? 0
            }
        } else {
            macFilesServer.stop()
            self.macFilesWebDAVPort = 0
        }
        if let pid = qemuProcessID {
            writeEndpointsMetadata(pid: pid, hasTPM: swtpmProcess != nil)
        }
    }

    /// Whether the guest opened the SPICE vdagent port (spice-vdagent is running), i.e. whether
    /// clipboard text sent over VNC reaches the guest clipboard. nil when QMP can't be queried.
    public func isSpiceClipboardChannelOpen() -> Bool? {
        guard let resp = try? sendRawQMP(#"{"execute":"query-chardev"}"#),
              let data = resp.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["return"] as? [[String: Any]] else {
            return nil
        }
        guard let vdagent = list.first(where: { $0["label"] as? String == "vdagent0" }) else {
            return false
        }
        return vdagent["frontend-open"] as? Bool ?? false
    }

    public func notifyGuestAgent(_ command: CoherenceHostCommand) {
        let port = agentExecTCPPort > 0 ? agentExecTCPPort : coherenceTCPPort
        guard port > 0, let lineData = try? command.encodedJSONLine() else { return }
        DispatchQueue.global(qos: .utility).async {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
            let conn = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard conn == 0 else { return }
            _ = lineData.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress!, lineData.count, 0)
            }
        }
    }

    private func stopSwtpmDaemon() {
        cameraServer.stop()
        cameraUSBIPPort = 0
        macFilesServer.stop()
        macFilesWebDAVPort = 0
        if let proc = swtpmProcess, proc.isRunning {
            proc.terminate()
        }
        swtpmProcess = nil
    }

    private func writeEndpointsMetadata(pid: Int32, hasTPM: Bool) {
        let info = QEMURuntimeEndpoints(
            vmID: config.id,
            pid: pid,
            qmpSocketPath: qmpSocketURL.path,
            vncSocketPath: vncSocketURL.path,
            coherenceSocketPath: coherenceSocketURL.path,
            coherenceTCPPort: coherenceTCPPort,
            agentExecTCPPort: agentExecTCPPort,
            swtpmSocketPath: hasTPM ? swtpmSocketURL.path : nil,
            cameraUSBIPPort: cameraUSBIPPort > 0 ? cameraUSBIPPort : nil,
            macFilesWebDAVPort: macFilesWebDAVPort > 0 ? macFilesWebDAVPort : nil,
            displayWidth: max(1024, config.display.width),
            displayHeight: max(768, config.display.height)
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(info) {
            try? data.write(to: endpointsFileURL, options: .atomic)
        }
    }

    // MARK: - Standalone Headless QMP Control (Used by AkronMCPServer)

    public static func loadEndpoints(for vmID: UUID) -> QEMURuntimeEndpoints? {
        let shortID = String(vmID.uuidString.prefix(8)).lowercased()
        let url = URL(fileURLWithPath: "/tmp/akron-vm-\(shortID)/endpoints.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(QEMURuntimeEndpoints.self, from: data)
    }

    public static func isQMPAlive(for vmID: UUID) -> Bool {
        let shortID = String(vmID.uuidString.prefix(8)).lowercased()
        let sock = "/tmp/akron-vm-\(shortID)/qmp.sock"
        guard FileManager.default.fileExists(atPath: sock),
              let resp = try? sendStandaloneQMP(socketPath: sock, commandJSON: #"{"execute":"query-status"}"#) else {
            return false
        }
        return resp.contains(#""return""#)
    }

    @discardableResult
    public static func sendStandaloneQMP(socketPath: String, commandJSON: String) throws -> String {
        let helper = QEMUHVFBackend(config: VMConfig(name: "qmp", osFamily: .customOther), bundleURL: URL(fileURLWithPath: "/tmp"))
        let fd = try helper.connectUnixSocket(path: socketPath)
        defer { close(fd) }
        _ = try helper.readLine(fd: fd)
        try helper.writeAll(fd: fd, text: #"{"execute":"qmp_capabilities"}"# + "\r\n")
        _ = try helper.readLineSkippingEvents(fd: fd)
        try helper.writeAll(fd: fd, text: commandJSON + "\r\n")
        let resp = try helper.readLineSkippingEvents(fd: fd)
        if resp.contains(#""error""#) {
            throw QEMUHVFError.qmpError("QMP error: \(resp)")
        }
        return resp
    }

    public static func captureStandaloneScreenshot(socketPath: String, to pngURL: URL) throws -> Data {
        let ppmURL = FileManager.default.temporaryDirectory.appendingPathComponent("akron-mcp-\(UUID().uuidString.prefix(8)).ppm")
        defer { try? FileManager.default.removeItem(at: ppmURL) }
        let escaped = ppmURL.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        _ = try sendStandaloneQMP(socketPath: socketPath, commandJSON: #"{"execute":"screendump","arguments":{"filename":"\#(escaped)"}}"#)
        let deadline = Date().addingTimeInterval(3.0)
        while !FileManager.default.fileExists(atPath: ppmURL.path) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.04)
        }
        guard FileManager.default.fileExists(atPath: ppmURL.path) else {
            throw QEMUHVFError.qmpError("Timed out waiting for QMP screendump.")
        }
        Thread.sleep(forTimeInterval: 0.04)
        let png = try convertPPMToPNG(ppmData: try Data(contentsOf: ppmURL))
        try png.write(to: pngURL, options: .atomic)
        return png
    }

    public static func sendPointerAction(
        socketPath: String,
        action: String,
        x: Double,
        y: Double,
        displayWidth: Int,
        displayHeight: Int,
        endX: Double? = nil,
        endY: Double? = nil,
        scrollDelta: Int = 0
    ) throws {
        func absCoord(_ val: Double, maxDim: Int) -> Int {
            let norm: Double
            if val <= 1.0 && val >= 0.0 {
                norm = val
            } else {
                norm = min(1.0, max(0.0, val / Double(max(1, maxDim))))
            }
            return min(32767, max(0, Int((norm * 32767.0).rounded())))
        }
        let ax = absCoord(x, maxDim: displayWidth)
        let ay = absCoord(y, maxDim: displayHeight)

        func sendAbs(px: Int, py: Int) throws {
            let json = #"{"execute":"input-send-event","arguments":{"events":[{"type":"abs","data":{"axis":"x","value":\#(px)}},{"type":"abs","data":{"axis":"y","value":\#(py)}}]}}"#
            _ = try sendStandaloneQMP(socketPath: socketPath, commandJSON: json)
        }

        func sendBtn(_ button: String, down: Bool) throws {
            let json = #"{"execute":"input-send-event","arguments":{"events":[{"type":"btn","data":{"down":\#(down ? "true" : "false"),"button":"\#(button)"}}]}}"#
            _ = try sendStandaloneQMP(socketPath: socketPath, commandJSON: json)
        }

        switch action {
        case "move":
            try sendAbs(px: ax, py: ay)
        case "click":
            try sendAbs(px: ax, py: ay)
            try sendBtn("left", down: true)
            Thread.sleep(forTimeInterval: 0.03)
            try sendBtn("left", down: false)
        case "double_click":
            try sendAbs(px: ax, py: ay)
            for _ in 0..<2 {
                try sendBtn("left", down: true)
                Thread.sleep(forTimeInterval: 0.025)
                try sendBtn("left", down: false)
                Thread.sleep(forTimeInterval: 0.04)
            }
        case "right_click":
            try sendAbs(px: ax, py: ay)
            try sendBtn("right", down: true)
            Thread.sleep(forTimeInterval: 0.03)
            try sendBtn("right", down: false)
        case "drag":
            let ex = absCoord(endX ?? x, maxDim: displayWidth)
            let ey = absCoord(endY ?? y, maxDim: displayHeight)
            try sendAbs(px: ax, py: ay)
            try sendBtn("left", down: true)
            Thread.sleep(forTimeInterval: 0.04)
            try sendAbs(px: ex, py: ey)
            Thread.sleep(forTimeInterval: 0.04)
            try sendBtn("left", down: false)
        case "scroll":
            try sendAbs(px: ax, py: ay)
            let btn = scrollDelta >= 0 ? "wheel-up" : "wheel-down"
            let ticks = max(1, min(10, abs(scrollDelta)))
            for _ in 0..<ticks {
                try sendBtn(btn, down: true)
                try sendBtn(btn, down: false)
            }
        default:
            try sendAbs(px: ax, py: ay)
        }
    }

    public static func sendKeyComboQMP(socketPath: String, combo: String) throws {
        let qcodes = parseKeyComboToQCodes(combo)
        guard !qcodes.isEmpty else { return }
        let entries = qcodes.map { #"{"type":"qcode","data":"\#($0)"}"# }.joined(separator: ",")
        let json = #"{"execute":"send-key","arguments":{"keys":[\#(entries)]}}"#
        _ = try sendStandaloneQMP(socketPath: socketPath, commandJSON: json)
    }

    public static func typeTextQMP(socketPath: String, text: String) throws {
        for scalar in text.prefix(2048).unicodeScalars {
            guard let (qcode, shift) = qcodeForASCII(scalar) else { continue }
            let keys = shift ? ["shift", qcode] : [qcode]
            let entries = keys.map { #"{"type":"qcode","data":"\#($0)"}"# }.joined(separator: ",")
            _ = try sendStandaloneQMP(socketPath: socketPath, commandJSON: #"{"execute":"send-key","arguments":{"keys":[\#(entries)]}}"#)
            Thread.sleep(forTimeInterval: 0.008)
        }
    }

    public static func parseKeyComboToQCodes(_ combo: String) -> [String] {
        combo.split(separator: "+").map { part in
            switch part.trimmingCharacters(in: .whitespaces).lowercased() {
            case "win", "super", "meta", "cmd", "command": return "meta_l"
            case "ctrl", "control": return "ctrl"
            case "alt", "option": return "alt"
            case "shift": return "shift"
            case "esc", "escape": return "esc"
            case "enter", "return": return "ret"
            case "space", "spc": return "spc"
            case "tab": return "tab"
            case "backspace": return "backspace"
            case "del", "delete": return "delete"
            case "up": return "up"
            case "down": return "down"
            case "left": return "left"
            case "right": return "right"
            default: return part.trimmingCharacters(in: .whitespaces).lowercased()
            }
        }
    }

    private static func qcodeForASCII(_ scalar: UnicodeScalar) -> (String, Bool)? {
        let v = scalar.value
        if v >= 0x61 && v <= 0x7A { return (String(scalar), false) }
        if v >= 0x41 && v <= 0x5A { return (String(scalar).lowercased(), true) }
        if v >= 0x30 && v <= 0x39 { return (String(scalar), false) }
        switch Character(scalar) {
        case " ": return ("spc", false)
        case "\n", "\r": return ("ret", false)
        case "\t": return ("tab", false)
        case "-": return ("minus", false)
        case "_": return ("minus", true)
        case "=": return ("equal", false)
        case "+": return ("equal", true)
        case ".": return ("dot", false)
        case ">": return ("dot", true)
        case ",": return ("comma", false)
        case "<": return ("comma", true)
        case "/": return ("slash", false)
        case "?": return ("slash", true)
        case "\\": return ("backslash", false)
        case "|": return ("backslash", true)
        case ":": return ("semicolon", true)
        case ";": return ("semicolon", false)
        case "'": return ("apostrophe", false)
        case "\"": return ("apostrophe", true)
        case "!": return ("1", true)
        case "@": return ("2", true)
        case "#": return ("3", true)
        case "$": return ("4", true)
        case "%": return ("5", true)
        case "^": return ("6", true)
        case "&": return ("7", true)
        case "*": return ("8", true)
        case "(": return ("9", true)
        case ")": return ("0", true)
        default: return nil
        }
    }
}
