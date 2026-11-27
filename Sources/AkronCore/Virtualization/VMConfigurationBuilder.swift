import Foundation
import Virtualization

public enum VMBuilderError: LocalizedError {
    case missingDiskImage(String)
    case missingISO(String)
    case invalidMACAddress(String)
    case unsupportedBridgedInterface(String)
    case macOSGuestNotProvisioned(String)

    public var errorDescription: String? {
        switch self {
        case .missingDiskImage(let path):
            return "Virtual disk image not found at '\(path)'."
        case .missingISO(let path):
            return "Attached ISO image not found at '\(path)'."
        case .invalidMACAddress(let mac):
            return "Invalid MAC address '\(mac)'."
        case .unsupportedBridgedInterface(let msg):
            return msg
        case .macOSGuestNotProvisioned(let msg):
            return msg
        }
    }
}

/// Builds and validates a `VZVirtualMachineConfiguration` from an Akron `VMConfig` and bundle URL.
public enum VMConfigurationBuilder {

    public static func build(
        config: VMConfig,
        bundleURL: URL,
        validate: Bool = true,
        includeSerialConsole: Bool = true
    ) throws -> VZVirtualMachineConfiguration {
        let vz = VZVirtualMachineConfiguration()

        // 1. CPU & Memory (granular MB alignment clamped to Virtualization.framework bounds)
        let minCPU = Int(VZVirtualMachineConfiguration.minimumAllowedCPUCount)
        let maxCPU = Int(VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        vz.cpuCount = min(max(config.cpuCount, minCPU), maxCPU)

        let requestedMem = UInt64(max(512, config.memoryMB)) * 1024 * 1024
        let minMem = VZVirtualMachineConfiguration.minimumAllowedMemorySize
        let maxMem = VZVirtualMachineConfiguration.maximumAllowedMemorySize
        vz.memorySize = min(max(requestedMem, minMem), maxMem)

        // 2. Platform + Boot Loader + Graphics + Input
        if config.osFamily.isMacOS {
            try configureMacOSPlatform(vz: vz, config: config, bundleURL: bundleURL)
        } else {
            try configureGenericPlatform(vz: vz, config: config, bundleURL: bundleURL)
        }

        // 3. USB Controller (always available on macOS 15+ when enabled)
        if #available(macOS 15.0, *), config.enableUSBController {
            vz.usbControllers = [VZXHCIControllerConfiguration()]
        }

        // 4. Storage Devices (Primary Disk + Extra Disks + Installer/Unattended/Driver ISOs)
        var storageDevices: [VZStorageDeviceConfiguration] = []
        let diskURL = VMBundleStore.diskURL(in: bundleURL)
        guard FileManager.default.fileExists(atPath: diskURL.path) else {
            throw VMBuilderError.missingDiskImage(diskURL.path)
        }

        let vzCacheMode: VZDiskImageCachingMode
        switch config.diskCacheMode {
        case .automatic: vzCacheMode = .automatic
        case .cached: vzCacheMode = .cached
        case .uncached: vzCacheMode = .uncached
        }

        let vzSyncMode: VZDiskImageSynchronizationMode
        switch config.diskSyncMode {
        case .full: vzSyncMode = .full
        case .fsync: vzSyncMode = .fsync
        case .none: vzSyncMode = .none
        }

        let diskAttachment = try VZDiskImageStorageDeviceAttachment(
            url: diskURL,
            readOnly: false,
            cachingMode: vzCacheMode,
            synchronizationMode: vzSyncMode
        )

        storageDevices.append(makeBlockDevice(attachment: diskAttachment, bus: config.storageBus, isMacOS: config.osFamily.isMacOS))

        for extra in config.additionalDisks {
            let extraURL: URL
            if let extPath = extra.externalPath, !extPath.isEmpty {
                extraURL = URL(fileURLWithPath: extPath)
            } else {
                extraURL = bundleURL.appendingPathComponent(extra.relativeFilename, isDirectory: false)
            }
            if !FileManager.default.fileExists(atPath: extraURL.path) {
                try createSparseFile(at: extraURL, sizeGB: extra.sizeGB)
            }
            let extraAttachment = try VZDiskImageStorageDeviceAttachment(
                url: extraURL,
                readOnly: extra.readOnly,
                cachingMode: vzCacheMode,
                synchronizationMode: vzSyncMode
            )
            storageDevices.append(makeBlockDevice(attachment: extraAttachment, bus: extra.storageBus, isMacOS: config.osFamily.isMacOS))
        }

        let isoPaths = [config.isoPath, config.unattendedISOPath, config.additionalISOPath]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for path in isoPaths {
            let isoURL = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: isoURL.path) else {
                throw VMBuilderError.missingISO(path)
            }
            let isoAttachment = try VZDiskImageStorageDeviceAttachment(url: isoURL, readOnly: true)
            storageDevices.append(VZUSBMassStorageDeviceConfiguration(attachment: isoAttachment))
        }
        vz.storageDevices = storageDevices

        // 5. Networking
        switch config.networkMode {
        case .nat:
            let net = VZVirtioNetworkDeviceConfiguration()
            net.macAddress = resolveMACAddress(config.macAddress)
            net.attachment = VZNATNetworkDeviceAttachment()
            vz.networkDevices = [net]
        case .bridged(let interfaceID):
            let interfaces = VZBridgedNetworkInterface.networkInterfaces
            let targetInterface: VZBridgedNetworkInterface?
            if let interfaceID, !interfaceID.isEmpty {
                targetInterface = interfaces.first(where: { $0.identifier == interfaceID })
            } else {
                targetInterface = interfaces.first
            }
            guard let chosen = targetInterface else {
                throw VMBuilderError.unsupportedBridgedInterface(
                    "No compatible bridged network interface is available (or bridged networking requires a Developer-signed entitlement). Switch network mode to NAT."
                )
            }
            let net = VZVirtioNetworkDeviceConfiguration()
            net.macAddress = resolveMACAddress(config.macAddress)
            net.attachment = VZBridgedNetworkDeviceAttachment(interface: chosen)
            vz.networkDevices = [net]
        case .none:
            vz.networkDevices = []
        }

        // 6. Audio (independent Output & Input streams)
        if config.enableAudioOutput || config.enableAudioInput {
            let sound = VZVirtioSoundDeviceConfiguration()
            var streams: [VZVirtioSoundDeviceStreamConfiguration] = []
            if config.enableAudioOutput {
                let output = VZVirtioSoundDeviceOutputStreamConfiguration()
                output.sink = VZHostAudioOutputStreamSink()
                streams.append(output)
            }
            if config.enableAudioInput {
                let input = VZVirtioSoundDeviceInputStreamConfiguration()
                input.source = VZHostAudioInputStreamSource()
                streams.append(input)
            }
            sound.streams = streams
            vz.audioDevices = [sound]
        }

        // 7. Directory Sharing (Mac Files + Host Shared Folders + Rosetta 2 for Linux)
        var directorySharingDevices: [VZDirectorySharingDeviceConfiguration] = []
        var shareDict: [String: VZSharedDirectory] = [:]
        if config.enableMacFilesSharing {
            for entry in MacSharedFolderServer.defaultMacUserShares() {
                shareDict[entry.name] = VZSharedDirectory(url: entry.hostURL, readOnly: entry.readOnly)
            }
        }
        let validFolders = config.sharedFolders.filter {
            FileManager.default.fileExists(atPath: $0.hostPath)
        }
        for folder in validFolders {
            let key = uniqueShareKey(base: folder.name, existing: Set(shareDict.keys))
            shareDict[key] = VZSharedDirectory(
                url: URL(fileURLWithPath: folder.hostPath, isDirectory: true),
                readOnly: folder.readOnly
            )
        }
        if !shareDict.isEmpty {
            let multiShare = VZMultipleDirectoryShare(directories: shareDict)
            let tag: String
            if #available(macOS 13.0, *), config.osFamily.isMacOS {
                tag = VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag
            } else {
                tag = "akron-share"
            }
            let fsDevice = VZVirtioFileSystemDeviceConfiguration(tag: tag)
            fsDevice.share = multiShare
            directorySharingDevices.append(fsDevice)
        }

        #if arch(arm64)
        if config.enableRosetta,
           config.osFamily.supportsRosetta,
           VZLinuxRosettaDirectoryShare.availability == .installed {
            if let rosettaShare = try? VZLinuxRosettaDirectoryShare() {
                let rosettaDevice = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
                rosettaDevice.share = rosettaShare
                directorySharingDevices.append(rosettaDevice)
            }
        }
        #endif
        vz.directorySharingDevices = directorySharingDevices

        // 8. Console & Serial Ports (SPICE Clipboard + Serial Console Log)
        var consoleDevices: [VZConsoleDeviceConfiguration] = []
        if config.enableClipboardSharing && !config.osFamily.isMacOS {
            let spiceAttachment = VZSpiceAgentPortAttachment()
            spiceAttachment.sharesClipboard = true

            let portConfig = VZVirtioConsolePortConfiguration()
            portConfig.name = VZSpiceAgentPortAttachment.spiceAgentPortName
            portConfig.isConsole = false
            portConfig.attachment = spiceAttachment

            let consoleDevice = VZVirtioConsoleDeviceConfiguration()
            consoleDevice.ports[0] = portConfig
            consoleDevices.append(consoleDevice)
        }
        vz.consoleDevices = consoleDevices

        if includeSerialConsole && config.enableSerialConsole {
            let logURL = VMBundleStore.consoleLogURL(in: bundleURL)
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            if let serialAttachment = try? VZFileSerialPortAttachment(url: logURL, append: true) {
                let serialPort = VZVirtioConsoleDeviceSerialPortConfiguration()
                serialPort.attachment = serialAttachment
                vz.serialPorts = [serialPort]
            }
        }

        // 9. Memory Balloon & Entropy
        if config.enableMemoryBalloon {
            vz.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
        }
        vz.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        // 10. Validate against Virtualization.framework (requires com.apple.security.virtualization entitlement)
        if validate {
            try vz.validate()
        }
        return vz
    }

    // MARK: - Platform Builders

    private static func configureGenericPlatform(
        vz: VZVirtualMachineConfiguration,
        config: VMConfig,
        bundleURL: URL
    ) throws {
        let platform = VZGenericPlatformConfiguration()
        let machineIDURL = VMBundleStore.machineIDURL(in: bundleURL)
        platform.machineIdentifier = try loadOrCreateMachineIdentifier(at: machineIDURL)
        if #available(macOS 15.0, *),
           config.enableNestedVirtualization,
           VZGenericPlatformConfiguration.isNestedVirtualizationSupported {
            platform.isNestedVirtualizationEnabled = true
        }
        vz.platform = platform

        let efiURL = VMBundleStore.efiNVRAMURL(in: bundleURL)
        let efiStore: VZEFIVariableStore
        if FileManager.default.fileExists(atPath: efiURL.path) {
            efiStore = VZEFIVariableStore(url: efiURL)
        } else {
            efiStore = try VZEFIVariableStore(creatingVariableStoreAt: efiURL)
        }
        let bootLoader = VZEFIBootLoader()
        bootLoader.variableStore = efiStore
        vz.bootLoader = bootLoader

        let graphics = VZVirtioGraphicsDeviceConfiguration()
        let scanout = VZVirtioGraphicsScanoutConfiguration(
            widthInPixels: max(800, config.display.width),
            heightInPixels: max(600, config.display.height)
        )
        graphics.scanouts = [scanout]
        vz.graphicsDevices = [graphics]

        vz.keyboards = [VZUSBKeyboardConfiguration()]
        vz.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
    }

    private static func configureMacOSPlatform(
        vz: VZVirtualMachineConfiguration,
        config: VMConfig,
        bundleURL: URL
    ) throws {
        #if arch(arm64)
        let hwURL = VMBundleStore.macHardwareModelURL(in: bundleURL)
        let idURL = VMBundleStore.macMachineIDURL(in: bundleURL)
        let auxURL = VMBundleStore.macAuxiliaryStorageURL(in: bundleURL)

        guard FileManager.default.fileExists(atPath: hwURL.path),
              FileManager.default.fileExists(atPath: idURL.path),
              FileManager.default.fileExists(atPath: auxURL.path),
              let hwData = try? Data(contentsOf: hwURL),
              let hwModel = VZMacHardwareModel(dataRepresentation: hwData),
              let idData = try? Data(contentsOf: idURL),
              let machineID = VZMacMachineIdentifier(dataRepresentation: idData) else {
            throw VMBuilderError.macOSGuestNotProvisioned(
                "macOS guest has not been provisioned yet. Use 1-Click Install macOS to download and install the IPSW restore image."
            )
        }

        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = hwModel
        platform.machineIdentifier = machineID
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(contentsOf: auxURL)
        vz.platform = platform
        vz.bootLoader = VZMacOSBootLoader()

        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [
            VZMacGraphicsDisplayConfiguration(
                widthInPixels: max(800, config.display.width),
                heightInPixels: max(600, config.display.height),
                pixelsPerInch: max(72, config.display.pixelsPerInch)
            )
        ]
        vz.graphicsDevices = [graphics]

        vz.keyboards = [VZMacKeyboardConfiguration()]
        vz.pointingDevices = [VZMacTrackpadConfiguration()]
        #else
        throw VMBuilderError.macOSGuestNotProvisioned("macOS guests require Apple Silicon (arm64).")
        #endif
    }

    // MARK: - Helpers

    private static func makeBlockDevice(
        attachment: VZDiskImageStorageDeviceAttachment,
        bus: StorageBus,
        isMacOS: Bool
    ) -> VZStorageDeviceConfiguration {
        if isMacOS {
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
        switch bus {
        case .nvme, .sata:
            return VZNVMExpressControllerDeviceConfiguration(attachment: attachment)
        case .virtio:
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
    }

    private static func createSparseFile(at url: URL, sizeGB: Int) throws {
        let byteCount = Int64(max(1, sizeGB)) * 1024 * 1024 * 1024
        let fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR | S_IRGRP)
        guard fd >= 0 else {
            throw VMBundleError.diskCreationFailed(String(cString: strerror(errno)))
        }
        defer { close(fd) }
        if ftruncate(fd, byteCount) != 0 {
            throw VMBundleError.diskCreationFailed(String(cString: strerror(errno)))
        }
    }

    private static func loadOrCreateMachineIdentifier(at url: URL) throws -> VZGenericMachineIdentifier {
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            if let existing = VZGenericMachineIdentifier(dataRepresentation: data) {
                return existing
            }
        }
        let fresh = VZGenericMachineIdentifier()
        try fresh.dataRepresentation.write(to: url, options: .atomic)
        return fresh
    }

    private static func resolveMACAddress(_ macString: String) -> VZMACAddress {
        if let addr = VZMACAddress(string: macString) {
            return addr
        }
        return VZMACAddress.randomLocallyAdministered()
    }

    private static func uniqueShareKey(base: String, existing: Set<String>) -> String {
        let cleaned = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = cleaned.isEmpty ? "Shared" : cleaned
        if !existing.contains(candidate) { return candidate }
        var index = 2
        while existing.contains("\(candidate)-\(index)") {
            index += 1
        }
        return "\(candidate)-\(index)"
    }
}
