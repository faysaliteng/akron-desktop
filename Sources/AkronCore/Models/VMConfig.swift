import Foundation

/// Supported guest operating system profiles in Akron Desktop.
public enum OSFamily: String, Codable, CaseIterable, Identifiable, Sendable {
    case windows11 = "win11"
    case windowsServer2025 = "win-server-2025"
    case ubuntuCloud = "ubuntu-cloud"
    case ubuntuDesktop = "ubuntu-desktop"
    case ubuntu = "ubuntu"
    case kaliLinux = "kali"
    case debian = "debian"
    case fedora = "fedora"
    case archLinux = "arch"
    case rockyLinux = "rocky"
    case almaLinux = "almalinux"
    case openSUSE = "opensuse"
    case freeBSD = "freebsd"
    case alpine = "alpine"
    case macOS = "macos"
    case customLinux = "custom-linux"
    case customOther = "custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .windows11: return "Windows 11 (ARM64)"
        case .windowsServer2025: return "Windows Server 2025 (ARM64)"
        case .ubuntuCloud: return "Ubuntu 24.04 Instant (ARM64)"
        case .ubuntuDesktop: return "Ubuntu Desktop (ARM64)"
        case .ubuntu: return "Ubuntu Server (ARM64)"
        case .kaliLinux: return "Kali Linux (ARM64)"
        case .debian: return "Debian Linux (ARM64)"
        case .fedora: return "Fedora Workstation (ARM64)"
        case .archLinux: return "Arch Linux ARM (aarch64)"
        case .rockyLinux: return "Rocky Linux (ARM64)"
        case .almaLinux: return "AlmaLinux (ARM64)"
        case .openSUSE: return "openSUSE Tumbleweed (ARM64)"
        case .freeBSD: return "FreeBSD (ARM64)"
        case .alpine: return "Alpine Linux (ARM64)"
        case .macOS: return "macOS (Apple Silicon)"
        case .customLinux: return "Custom Linux (ARM64)"
        case .customOther: return "Custom OS (ARM64)"
        }
    }

    public var shortName: String {
        switch self {
        case .windows11: return "Windows 11"
        case .windowsServer2025: return "Win Server 2025"
        case .ubuntuCloud: return "Ubuntu Instant"
        case .ubuntuDesktop: return "Ubuntu Desktop"
        case .ubuntu: return "Ubuntu"
        case .kaliLinux: return "Kali Linux"
        case .debian: return "Debian"
        case .fedora: return "Fedora"
        case .archLinux: return "Arch Linux"
        case .rockyLinux: return "Rocky Linux"
        case .almaLinux: return "AlmaLinux"
        case .openSUSE: return "openSUSE"
        case .freeBSD: return "FreeBSD"
        case .alpine: return "Alpine"
        case .macOS: return "macOS"
        case .customLinux: return "Linux"
        case .customOther: return "Custom"
        }
    }

    public var iconName: String {
        switch self {
        case .windows11: return "desktopcomputer"
        case .windowsServer2025: return "server.rack"
        case .ubuntuCloud: return "bolt.horizontal.circle.fill"
        case .ubuntuDesktop: return "display"
        case .ubuntu: return "terminal.fill"
        case .kaliLinux: return "shield.lefthalf.filled"
        case .debian: return "cylinder.split.1x2.fill"
        case .fedora: return "cube.box.fill"
        case .archLinux: return "triangle.fill"
        case .rockyLinux: return "mountain.2.fill"
        case .almaLinux: return "circle.hexagongrid.fill"
        case .openSUSE: return "leaf.fill"
        case .freeBSD: return "flame.fill"
        case .alpine: return "hexagon.fill"
        case .macOS: return "macwindow"
        case .customLinux: return "cpu"
        case .customOther: return "externaldrive.fill"
        }
    }

    public var accentHex: String {
        switch self {
        case .windows11: return "#0078D4"
        case .windowsServer2025: return "#0EA5E9"
        case .ubuntuCloud: return "#DD4814"
        case .ubuntuDesktop: return "#E95420"
        case .ubuntu: return "#C2410C"
        case .kaliLinux: return "#2563EB"
        case .debian: return "#A80030"
        case .fedora: return "#3C6EB4"
        case .archLinux: return "#1793D1"
        case .rockyLinux: return "#10B981"
        case .almaLinux: return "#0F766E"
        case .openSUSE: return "#73BA25"
        case .freeBSD: return "#AB2B28"
        case .alpine: return "#0D597F"
        case .macOS: return "#1D1D1F"
        case .customLinux: return "#10B981"
        case .customOther: return "#6B7280"
        }
    }

    public var recommendedCPU: Int {
        switch self {
        case .windows11, .windowsServer2025, .macOS: return 4
        case .ubuntuCloud, .ubuntuDesktop, .ubuntu, .kaliLinux, .fedora, .openSUSE: return 4
        case .debian, .archLinux, .rockyLinux, .almaLinux, .freeBSD, .customLinux, .customOther: return 2
        case .alpine: return 2
        }
    }

    public var recommendedMemoryGB: Int {
        switch self {
        case .windows11, .windowsServer2025, .macOS: return 8
        case .ubuntuCloud, .ubuntuDesktop, .ubuntu, .kaliLinux, .fedora, .openSUSE: return 4
        case .debian, .archLinux, .rockyLinux, .almaLinux, .freeBSD, .customLinux, .customOther: return 4
        case .alpine: return 2
        }
    }

    public var recommendedMemoryMB: Int {
        recommendedMemoryGB * 1024
    }

    public var recommendedDiskGB: Int {
        switch self {
        case .windows11, .windowsServer2025, .macOS: return 64
        case .kaliLinux, .ubuntuDesktop, .fedora, .openSUSE: return 40
        case .ubuntuCloud, .ubuntu, .debian, .archLinux, .rockyLinux, .almaLinux, .freeBSD, .customLinux, .customOther: return 32
        case .alpine: return 16
        }
    }

    /// Windows 11/Server ARM64 and FreeBSD ship inbox NVMe drivers (`stornvme.sys` / `nvme`),
    /// whereas Linux boots out-of-the-box on VirtIO block.
    public var defaultStorageBus: StorageBus {
        switch self {
        case .windows11, .windowsServer2025, .freeBSD: return .nvme
        default: return .virtio
        }
    }

    public var isWindows: Bool {
        self == .windows11 || self == .windowsServer2025
    }

    public var isBSD: Bool {
        self == .freeBSD
    }

    public var isLinux: Bool {
        switch self {
        case .ubuntuCloud, .ubuntuDesktop, .ubuntu, .kaliLinux, .debian, .fedora, .archLinux, .rockyLinux, .almaLinux, .openSUSE, .alpine, .customLinux:
            return true
        case .windows11, .windowsServer2025, .freeBSD, .macOS, .customOther:
            return false
        }
    }

    public var isMacOS: Bool {
        self == .macOS
    }

    public var supportsRosetta: Bool {
        isLinux
    }
}

/// Virtual GPU & 3D acceleration mode across QEMU HVF and Apple Virtualization.
public enum GPUAccelerationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case autoMetal3D = "auto-3d"
    case virtioGPU3D = "virtio-3d"
    case virtioGPUHighVRAM = "virtio-2d"
    case nativeAppleMetal = "apple-metal"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .autoMetal3D: return "Auto Metal / 3D Accelerated"
        case .virtioGPU3D: return "VirtIO-GPU 3D (VirGL / Venus)"
        case .virtioGPUHighVRAM: return "VirtIO-GPU High-VRAM (512 MB)"
        case .nativeAppleMetal: return "Native Apple Metal (macOS AVF)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .autoMetal3D: return "Metal 3D"
        case .virtioGPU3D: return "VirtIO 3D"
        case .virtioGPUHighVRAM: return "512M GPU"
        case .nativeAppleMetal: return "Apple Metal"
        }
    }
}

/// Persistent physical USB device filter for automatic QEMU `usb-host` passthrough.
public struct USBPassthroughFilter: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var vendorID: UInt16
    public var productID: UInt16
    public var productName: String
    public var vendorName: String
    public var serialNumber: String?

    public var qmpDeviceID: String {
        String(format: "usb_%04x_%04x", vendorID, productID)
    }

    public var vidPidHex: String {
        String(format: "%04x:%04x", vendorID, productID)
    }

    public init(
        id: UUID = UUID(),
        vendorID: UInt16,
        productID: UInt16,
        productName: String,
        vendorName: String = "",
        serialNumber: String? = nil
    ) {
        self.id = id
        self.vendorID = vendorID
        self.productID = productID
        self.productName = productName
        self.vendorName = vendorName
        self.serialNumber = serialNumber
    }
}

/// Virtual storage controller bus presented to the guest OS.
public enum StorageBus: String, Codable, CaseIterable, Identifiable, Sendable {
    case nvme = "nvme"
    case virtio = "virtio"
    case sata = "sata"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .nvme: return "NVMe Controller (Recommended for Windows 11)"
        case .virtio: return "VirtIO Block (Recommended for Linux)"
        case .sata: return "AHCI SATA (Parallels / Legacy Windows Compatibility)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .nvme: return "NVMe"
        case .virtio: return "VirtIO"
        case .sata: return "SATA"
        }
    }
}

/// Hypervisor execution engine for running guest VMs on Apple Silicon.
public enum HypervisorEngine: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic = "auto"
    case appleVirtualization = "avf"
    case qemuHVF = "qemu"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic:
            return "Automatic (AVF for Linux/macOS • HVF/QEMU for Windows 11)"
        case .appleVirtualization:
            return "Apple Virtualization.framework"
        case .qemuHVF:
            return "QEMU + Apple Hypervisor.framework (HVF)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .automatic: return "Auto"
        case .appleVirtualization: return "AVF"
        case .qemuHVF: return "HVF"
        }
    }
}

/// Boot priority order presented to UEFI firmware.
public enum BootOrderPriority: String, Codable, CaseIterable, Identifiable, Sendable {
    case diskFirst = "disk"
    case cdFirst = "cd"
    case uefiSetup = "uefi"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .diskFirst: return "Primary Disk First (Auto-Fallback to CD/ISO)"
        case .cdFirst: return "CD / Installer ISO First"
        case .uefiSetup: return "UEFI Firmware Setup"
        }
    }

    public var shortLabel: String {
        switch self {
        case .diskFirst: return "Disk First"
        case .cdFirst: return "CD First"
        case .uefiSetup: return "UEFI Setup"
        }
    }
}

/// Scaling mode for the live VM Console framebuffer.
public enum ConsoleScaleMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case fit = "fit"
    case fill = "fill"
    case pixel1x = "1x"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fit: return "Fit (Preserve Aspect)"
        case .fill: return "Fill Window"
        case .pixel1x: return "1:1 Pixels"
        }
    }
}

/// NAT TCP/UDP port forwarding rule mapping host port to guest port.
public struct PortForwardRule: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var proto: String // "tcp" or "udp"
    public var hostPort: Int
    public var guestPort: Int

    public init(id: UUID = UUID(), name: String, proto: String = "tcp", hostPort: Int, guestPort: Int) {
        self.id = id
        self.name = name
        self.proto = (proto.lowercased() == "udp") ? "udp" : "tcp"
        self.hostPort = max(1, min(65535, hostPort))
        self.guestPort = max(1, min(65535, guestPort))
    }
}

/// Host disk caching strategy for `VZDiskImageStorageDeviceAttachment`.
public enum DiskCacheMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic = "auto"
    case cached = "cached"
    case uncached = "uncached"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: return "Automatic"
        case .cached: return "Cached (Host Page Cache)"
        case .uncached: return "Uncached (Direct I/O)"
        }
    }
}

/// Disk flush synchronization mode for `VZDiskImageStorageDeviceAttachment`.
public enum DiskSyncMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case full = "full"
    case fsync = "fsync"
    case none = "none"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .full: return "Full (Strict Data Integrity)"
        case .fsync: return "Fsync (Balanced Speed & Safety)"
        case .none: return "None (Fastest / Ephemeral)"
        }
    }
}

/// Additional virtual disk attached to a VM bundle.
public struct ExtraDiskConfig: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var relativeFilename: String
    public var externalPath: String?
    public var sizeGB: Int
    public var storageBus: StorageBus
    public var readOnly: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        relativeFilename: String? = nil,
        externalPath: String? = nil,
        sizeGB: Int,
        storageBus: StorageBus = .virtio,
        readOnly: Bool = false
    ) {
        self.id = id
        self.name = name
        let short = String(id.uuidString.prefix(8)).lowercased()
        self.relativeFilename = relativeFilename ?? "disk-extra-\(short).img"
        self.externalPath = externalPath
        self.sizeGB = max(1, sizeGB)
        self.storageBus = storageBus
        self.readOnly = readOnly
    }
}

/// Unattended OS installation settings (Windows 11 Autounattend / Linux cloud-init).
public struct UnattendedConfig: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    public var username: String
    public var password: String
    public var hostname: String
    public var autoLogon: Bool
    public var bypassWindows11Checks: Bool

    public init(
        enabled: Bool = false,
        username: String = "akron",
        password: String = "akron",
        hostname: String = "akron-vm",
        autoLogon: Bool = true,
        bypassWindows11Checks: Bool = true
    ) {
        self.enabled = enabled
        self.username = username
        self.password = password
        self.hostname = hostname
        self.autoLogon = autoLogon
        self.bypassWindows11Checks = bypassWindows11Checks
    }
}

/// Virtual network attachment mode.
public enum NetworkMode: Codable, Equatable, Hashable, Sendable {
    case nat
    case bridged(interfaceIdentifier: String?)
    case none

    private enum CodingKeys: String, CodingKey {
        case type
        case interfaceIdentifier
    }

    private enum ModeType: String, Codable {
        case nat
        case bridged
        case none
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(ModeType.self, forKey: .type)
        switch type {
        case .nat:
            self = .nat
        case .bridged:
            let identifier = try container.decodeIfPresent(String.self, forKey: .interfaceIdentifier)
            self = .bridged(interfaceIdentifier: identifier)
        case .none:
            self = .none
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .nat:
            try container.encode(ModeType.nat, forKey: .type)
        case .bridged(let identifier):
            try container.encode(ModeType.bridged, forKey: .type)
            try container.encodeIfPresent(identifier, forKey: .interfaceIdentifier)
        case .none:
            try container.encode(ModeType.none, forKey: .type)
        }
    }

    public var displayName: String {
        switch self {
        case .nat: return "Shared Network (NAT)"
        case .bridged(let id):
            if let id, !id.isEmpty {
                return "Bridged (\(id))"
            }
            return "Bridged (Auto)"
        case .none: return "Disconnected"
        }
    }
}

/// Host directory exposed to the guest via VirtioFS under tag `akron-share`.
public struct SharedFolderConfig: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var hostPath: String
    public var name: String
    public var readOnly: Bool

    public init(id: UUID = UUID(), hostPath: String, name: String, readOnly: Bool = false) {
        self.id = id
        self.hostPath = hostPath
        self.name = name
        self.readOnly = readOnly
    }
}

/// Virtual display scanout settings.
public struct DisplayConfig: Codable, Equatable, Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var autoResize: Bool
    public var pixelsPerInch: Int

    public static let presets: [(label: String, width: Int, height: Int)] = [
        ("1280×800 (WXGA)", 1280, 800),
        ("1440×900 (WXGA+)", 1440, 900),
        ("1920×1080 (Full HD)", 1920, 1080),
        ("1920×1200 (WUXGA)", 1920, 1200),
        ("2560×1440 (QHD)", 2560, 1440),
        ("2560×1600 (Retina)", 2560, 1600),
        ("3024×1964 (MacBook Pro 14\")", 3024, 1964),
        ("3840×2160 (4K UHD)", 3840, 2160)
    ]

    public init(width: Int = 1920, height: Int = 1200, autoResize: Bool = true, pixelsPerInch: Int = 144) {
        self.width = width
        self.height = height
        self.autoResize = autoResize
        self.pixelsPerInch = pixelsPerInch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 1920
        self.height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 1200
        self.autoResize = try c.decodeIfPresent(Bool.self, forKey: .autoResize) ?? true
        self.pixelsPerInch = try c.decodeIfPresent(Int.self, forKey: .pixelsPerInch) ?? 144
    }
}

/// Snapshot metadata stored inside `<vm>.akronvm/snapshots/<id>/`.
public struct VMSnapshot: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var notes: String
    public var sizeBytes: UInt64

    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(), notes: String = "", sizeBytes: UInt64 = 0) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.notes = notes
        self.sizeBytes = sizeBytes
    }
}

/// Complete persistent configuration for an Akron Desktop virtual machine.
public struct VMConfig: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var osFamily: OSFamily
    public var createdAt: Date
    public var lastStartedAt: Date?
    public var cpuCount: Int
    public var memoryMB: Int {
        didSet {
            let clamped = max(512, memoryMB)
            if memoryMB != clamped {
                memoryMB = clamped
            }
            let syncedGB = max(1, (clamped + 512) / 1024)
            if memoryGB != syncedGB {
                memoryGB = syncedGB
            }
        }
    }
    public var memoryGB: Int {
        didSet {
            let clamped = max(1, memoryGB)
            if memoryGB != clamped {
                memoryGB = clamped
            }
            let expectedMB = clamped * 1024
            if max(1, (memoryMB + 512) / 1024) != clamped {
                memoryMB = expectedMB
            }
        }
    }
    public var diskSizeGB: Int
    public var storageBus: StorageBus
    public var hypervisorEngine: HypervisorEngine
    public var bootOrder: BootOrderPriority
    public var diskCacheMode: DiskCacheMode
    public var diskSyncMode: DiskSyncMode
    public var additionalDisks: [ExtraDiskConfig]
    public var isoPath: String?
    public var additionalISOPath: String?
    public var unattendedISOPath: String?
    public var unattended: UnattendedConfig
    public var networkMode: NetworkMode
    public var portForwards: [PortForwardRule]
    public var macAddress: String
    public var sharedFolders: [SharedFolderConfig]
    public var enableClipboardSharing: Bool
    public var enableAudio: Bool {
        didSet {
            if enableAudio != (enableAudioOutput || enableAudioInput) {
                enableAudioOutput = enableAudio
                enableAudioInput = enableAudio
            }
        }
    }
    public var enableAudioOutput: Bool {
        didSet {
            let anyAudio = enableAudioOutput || enableAudioInput
            if enableAudio != anyAudio {
                enableAudio = anyAudio
            }
        }
    }
    public var enableAudioInput: Bool {
        didSet {
            let anyAudio = enableAudioOutput || enableAudioInput
            if enableAudio != anyAudio {
                enableAudio = anyAudio
            }
        }
    }
    public var enableUSBController: Bool
    public var enableMemoryBalloon: Bool
    public var enableSerialConsole: Bool
    public var enableRosetta: Bool
    public var enableNestedVirtualization: Bool
    public var display: DisplayConfig
    public var consoleScaleMode: ConsoleScaleMode
    public var snapshots: [VMSnapshot]
    public var notes: String
    public var importedFromProvider: String?
    public var projectID: UUID?
    public var isPinned: Bool
    public var updatedAt: Date
    public var lastTaskSummary: String?
    public var lastTaskDurationSeconds: Double?
    public var gpuAccelerationMode: GPUAccelerationMode
    public var enableTPM2: Bool
    public var usbPassthroughDevices: [USBPassthroughFilter]
    public var guestToolsVersion: String?
    public var enableCamera: Bool
    public var preferredCameraUniqueID: String?
    public var enableMacFilesSharing: Bool

    public var resolvedHypervisorEngine: HypervisorEngine {
        if hypervisorEngine != .automatic {
            return hypervisorEngine
        }
        switch osFamily {
        case .macOS, .ubuntuCloud, .alpine:
            return storageBus == .sata ? .qemuHVF : .appleVirtualization
        case .customLinux:
            let hasISO = !(isoPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return (hasISO || storageBus == .sata) ? .qemuHVF : .appleVirtualization
        default:
            // Windows 11/Server, Kali, Debian, Ubuntu Desktop/Server, Fedora, Arch, Rocky, Alma, openSUSE, FreeBSD
            // use El Torito / isohybrid MBR installers and/or USB 3.0 / TPM 2.0 hardware best served by QEMU HVF.
            return .qemuHVF
        }
    }

    public var formattedMemory: String {
        if memoryMB % 1024 == 0 {
            return "\(memoryMB / 1024) GB"
        }
        return String(format: "%.1f GB (%d MB)", Double(memoryMB) / 1024.0, memoryMB)
    }

    public init(
        id: UUID = UUID(),
        name: String,
        osFamily: OSFamily,
        createdAt: Date = Date(),
        lastStartedAt: Date? = nil,
        cpuCount: Int? = nil,
        memoryMB: Int? = nil,
        memoryGB: Int? = nil,
        diskSizeGB: Int? = nil,
        storageBus: StorageBus? = nil,
        hypervisorEngine: HypervisorEngine = .automatic,
        bootOrder: BootOrderPriority = .diskFirst,
        diskCacheMode: DiskCacheMode = .automatic,
        diskSyncMode: DiskSyncMode = .fsync,
        additionalDisks: [ExtraDiskConfig] = [],
        isoPath: String? = nil,
        additionalISOPath: String? = nil,
        unattendedISOPath: String? = nil,
        unattended: UnattendedConfig = UnattendedConfig(),
        networkMode: NetworkMode = .nat,
        portForwards: [PortForwardRule] = [],
        macAddress: String = VMConfig.generateLocallyAdministeredMAC(),
        sharedFolders: [SharedFolderConfig] = [],
        enableClipboardSharing: Bool = true,
        enableAudio: Bool = true,
        enableAudioOutput: Bool? = nil,
        enableAudioInput: Bool? = nil,
        enableUSBController: Bool = true,
        enableMemoryBalloon: Bool = true,
        enableSerialConsole: Bool = true,
        enableRosetta: Bool? = nil,
        enableNestedVirtualization: Bool = false,
        display: DisplayConfig = DisplayConfig(),
        consoleScaleMode: ConsoleScaleMode = .fit,
        snapshots: [VMSnapshot] = [],
        notes: String = "",
        importedFromProvider: String? = nil,
        projectID: UUID? = nil,
        isPinned: Bool = false,
        updatedAt: Date = Date(),
        lastTaskSummary: String? = nil,
        lastTaskDurationSeconds: Double? = nil,
        gpuAccelerationMode: GPUAccelerationMode = .autoMetal3D,
        enableTPM2: Bool? = nil,
        usbPassthroughDevices: [USBPassthroughFilter] = [],
        guestToolsVersion: String? = nil,
        enableCamera: Bool = true,
        preferredCameraUniqueID: String? = nil,
        enableMacFilesSharing: Bool = true
    ) {
        self.id = id
        self.name = name
        self.osFamily = osFamily
        self.createdAt = createdAt
        self.lastStartedAt = lastStartedAt
        self.cpuCount = max(1, cpuCount ?? osFamily.recommendedCPU)

        let resolvedMB: Int
        if let memoryMB {
            resolvedMB = max(512, memoryMB)
        } else if let memoryGB {
            resolvedMB = max(1, memoryGB) * 1024
        } else {
            resolvedMB = osFamily.recommendedMemoryMB
        }
        self.memoryMB = resolvedMB
        self.memoryGB = max(1, (resolvedMB + 512) / 1024)

        self.diskSizeGB = max(1, diskSizeGB ?? osFamily.recommendedDiskGB)
        self.storageBus = storageBus ?? osFamily.defaultStorageBus
        self.hypervisorEngine = hypervisorEngine
        self.bootOrder = bootOrder
        self.diskCacheMode = diskCacheMode
        self.diskSyncMode = diskSyncMode
        self.additionalDisks = additionalDisks
        self.isoPath = isoPath
        self.additionalISOPath = additionalISOPath
        self.unattendedISOPath = unattendedISOPath
        self.unattended = unattended
        self.networkMode = networkMode
        self.portForwards = portForwards
        self.macAddress = macAddress
        self.sharedFolders = sharedFolders
        self.enableClipboardSharing = enableClipboardSharing

        let outAudio = enableAudioOutput ?? enableAudio
        let inAudio = enableAudioInput ?? enableAudio
        self.enableAudioOutput = outAudio
        self.enableAudioInput = inAudio
        self.enableAudio = outAudio || inAudio

        self.enableUSBController = enableUSBController
        self.enableMemoryBalloon = enableMemoryBalloon
        self.enableSerialConsole = enableSerialConsole
        self.enableRosetta = enableRosetta ?? osFamily.supportsRosetta
        self.enableNestedVirtualization = enableNestedVirtualization
        self.display = display
        self.consoleScaleMode = consoleScaleMode
        self.snapshots = snapshots
        self.notes = notes
        self.importedFromProvider = importedFromProvider
        self.projectID = projectID
        self.isPinned = isPinned
        self.updatedAt = updatedAt
        self.lastTaskSummary = lastTaskSummary
        self.lastTaskDurationSeconds = lastTaskDurationSeconds
        self.gpuAccelerationMode = gpuAccelerationMode
        self.enableTPM2 = enableTPM2 ?? osFamily.isWindows
        self.usbPassthroughDevices = usbPassthroughDevices
        self.guestToolsVersion = guestToolsVersion
        self.enableCamera = enableCamera
        self.preferredCameraUniqueID = preferredCameraUniqueID
        self.enableMacFilesSharing = enableMacFilesSharing
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.osFamily = try c.decode(OSFamily.self, forKey: .osFamily)
        let decodedCreatedAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        let decodedLastStarted = try c.decodeIfPresent(Date.self, forKey: .lastStartedAt)
        self.createdAt = decodedCreatedAt
        self.lastStartedAt = decodedLastStarted
        self.cpuCount = max(1, try c.decodeIfPresent(Int.self, forKey: .cpuCount) ?? osFamily.recommendedCPU)

        let decodedGB = try c.decodeIfPresent(Int.self, forKey: .memoryGB)
        let decodedMB = try c.decodeIfPresent(Int.self, forKey: .memoryMB)
        let resolvedMB: Int
        if let decodedMB {
            resolvedMB = max(512, decodedMB)
        } else if let decodedGB {
            resolvedMB = max(1, decodedGB) * 1024
        } else {
            resolvedMB = osFamily.recommendedMemoryMB
        }
        self.memoryMB = resolvedMB
        self.memoryGB = max(1, (resolvedMB + 512) / 1024)

        self.diskSizeGB = max(1, try c.decodeIfPresent(Int.self, forKey: .diskSizeGB) ?? osFamily.recommendedDiskGB)
        self.storageBus = try c.decodeIfPresent(StorageBus.self, forKey: .storageBus) ?? osFamily.defaultStorageBus
        self.hypervisorEngine = try c.decodeIfPresent(HypervisorEngine.self, forKey: .hypervisorEngine) ?? .automatic
        self.bootOrder = try c.decodeIfPresent(BootOrderPriority.self, forKey: .bootOrder) ?? .diskFirst
        self.diskCacheMode = try c.decodeIfPresent(DiskCacheMode.self, forKey: .diskCacheMode) ?? .automatic
        self.diskSyncMode = try c.decodeIfPresent(DiskSyncMode.self, forKey: .diskSyncMode) ?? .fsync
        self.additionalDisks = try c.decodeIfPresent([ExtraDiskConfig].self, forKey: .additionalDisks) ?? []
        self.isoPath = try c.decodeIfPresent(String.self, forKey: .isoPath)
        self.additionalISOPath = try c.decodeIfPresent(String.self, forKey: .additionalISOPath)
        self.unattendedISOPath = try c.decodeIfPresent(String.self, forKey: .unattendedISOPath)
        self.unattended = try c.decodeIfPresent(UnattendedConfig.self, forKey: .unattended) ?? UnattendedConfig()
        self.networkMode = try c.decodeIfPresent(NetworkMode.self, forKey: .networkMode) ?? .nat
        self.portForwards = try c.decodeIfPresent([PortForwardRule].self, forKey: .portForwards) ?? []
        self.macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress) ?? VMConfig.generateLocallyAdministeredMAC()
        self.sharedFolders = try c.decodeIfPresent([SharedFolderConfig].self, forKey: .sharedFolders) ?? []
        self.enableClipboardSharing = try c.decodeIfPresent(Bool.self, forKey: .enableClipboardSharing) ?? true

        let legacyAudio = try c.decodeIfPresent(Bool.self, forKey: .enableAudio) ?? true
        let outAudio = try c.decodeIfPresent(Bool.self, forKey: .enableAudioOutput) ?? legacyAudio
        let inAudio = try c.decodeIfPresent(Bool.self, forKey: .enableAudioInput) ?? legacyAudio
        self.enableAudioOutput = outAudio
        self.enableAudioInput = inAudio
        self.enableAudio = outAudio || inAudio

        self.enableUSBController = try c.decodeIfPresent(Bool.self, forKey: .enableUSBController) ?? true
        self.enableMemoryBalloon = try c.decodeIfPresent(Bool.self, forKey: .enableMemoryBalloon) ?? true
        self.enableSerialConsole = try c.decodeIfPresent(Bool.self, forKey: .enableSerialConsole) ?? true
        self.enableRosetta = try c.decodeIfPresent(Bool.self, forKey: .enableRosetta) ?? osFamily.supportsRosetta
        self.enableNestedVirtualization = try c.decodeIfPresent(Bool.self, forKey: .enableNestedVirtualization) ?? false
        self.display = try c.decodeIfPresent(DisplayConfig.self, forKey: .display) ?? DisplayConfig()
        self.consoleScaleMode = try c.decodeIfPresent(ConsoleScaleMode.self, forKey: .consoleScaleMode) ?? .fit
        self.snapshots = try c.decodeIfPresent([VMSnapshot].self, forKey: .snapshots) ?? []
        self.notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        self.importedFromProvider = try c.decodeIfPresent(String.self, forKey: .importedFromProvider)
        self.projectID = try c.decodeIfPresent(UUID.self, forKey: .projectID)
        self.isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? decodedLastStarted ?? decodedCreatedAt
        self.lastTaskSummary = try c.decodeIfPresent(String.self, forKey: .lastTaskSummary)
        self.lastTaskDurationSeconds = try c.decodeIfPresent(Double.self, forKey: .lastTaskDurationSeconds)
        self.gpuAccelerationMode = try c.decodeIfPresent(GPUAccelerationMode.self, forKey: .gpuAccelerationMode) ?? .autoMetal3D
        self.enableTPM2 = try c.decodeIfPresent(Bool.self, forKey: .enableTPM2) ?? osFamily.isWindows
        self.usbPassthroughDevices = try c.decodeIfPresent([USBPassthroughFilter].self, forKey: .usbPassthroughDevices) ?? []
        self.guestToolsVersion = try c.decodeIfPresent(String.self, forKey: .guestToolsVersion)
        self.enableCamera = try c.decodeIfPresent(Bool.self, forKey: .enableCamera) ?? true
        self.preferredCameraUniqueID = try c.decodeIfPresent(String.self, forKey: .preferredCameraUniqueID)
        self.enableMacFilesSharing = try c.decodeIfPresent(Bool.self, forKey: .enableMacFilesSharing) ?? true
    }

    /// Returns true if hardware topology changed in a way that invalidates saved `state.vzsave`.
    public func requiresColdBootWhenChanged(from previous: VMConfig) -> Bool {
        return cpuCount != previous.cpuCount ||
            memoryMB != previous.memoryMB ||
            storageBus != previous.storageBus ||
            hypervisorEngine != previous.hypervisorEngine ||
            bootOrder != previous.bootOrder ||
            diskSizeGB != previous.diskSizeGB ||
            additionalDisks != previous.additionalDisks ||
            networkMode != previous.networkMode ||
            portForwards != previous.portForwards ||
            macAddress != previous.macAddress ||
            enableAudioOutput != previous.enableAudioOutput ||
            enableAudioInput != previous.enableAudioInput ||
            enableUSBController != previous.enableUSBController ||
            enableMemoryBalloon != previous.enableMemoryBalloon ||
            enableRosetta != previous.enableRosetta ||
            enableNestedVirtualization != previous.enableNestedVirtualization ||
            enableClipboardSharing != previous.enableClipboardSharing ||
            enableSerialConsole != previous.enableSerialConsole ||
            gpuAccelerationMode != previous.gpuAccelerationMode ||
            enableTPM2 != previous.enableTPM2 ||
            usbPassthroughDevices != previous.usbPassthroughDevices ||
            osFamily != previous.osFamily ||
            isoPath != previous.isoPath ||
            additionalISOPath != previous.additionalISOPath ||
            unattendedISOPath != previous.unattendedISOPath
    }

    /// Generates a random unicast locally-administered MAC address.
    public static func generateLocallyAdministeredMAC() -> String {
        var bytes = (0..<6).map { _ in UInt8.random(in: 0...255) }
        bytes[0] = (bytes[0] & 0xFC) | 0x02 // locally administered, unicast
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }
}
