import Foundation
import Virtualization

/// Live execution state of a virtual machine in Akron Desktop.
public enum VMRuntimeState: Equatable, Sendable {
    case stopped
    case installing(Double, String)
    case starting
    case running
    case pausing
    case paused
    case saving
    case suspended
    case restoring
    case stopping
    case error(String)

    public var label: String {
        switch self {
        case .stopped: return "Stopped"
        case .installing(_, let status): return status
        case .starting: return "Starting"
        case .running: return "Running"
        case .pausing: return "Pausing"
        case .paused: return "Paused"
        case .saving: return "Suspending"
        case .suspended: return "Suspended"
        case .restoring: return "Resuming"
        case .stopping: return "Stopping"
        case .error: return "Error"
        }
    }

    public var isActive: Bool {
        switch self {
        case .installing, .starting, .running, .pausing, .paused, .saving, .restoring, .stopping:
            return true
        case .stopped, .suspended, .error:
            return false
        }
    }
}

/// Persisted VM config paired with its on-disk `.akronvm` bundle location.
public struct VMRecord: Identifiable, Equatable, Sendable {
    public var id: UUID { config.id }
    public var config: VMConfig
    public var bundleURL: URL
    public var hasSavedState: Bool
    public var actualDiskBytes: UInt64

    public init(config: VMConfig, bundleURL: URL, hasSavedState: Bool, actualDiskBytes: UInt64) {
        self.config = config
        self.bundleURL = bundleURL
        self.hasSavedState = hasSavedState
        self.actualDiskBytes = actualDiskBytes
    }
}

/// Host hardware and Virtualization.framework capability summary.
public struct HostCapabilities: Sendable {
    public var cpuCount: Int
    public var memoryGB: Int
    public var memoryMB: Int
    public var minVMCPU: Int
    public var maxVMCPU: Int
    public var recommendedMaxVMCPU: Int
    public var minVMMemoryGB: Int
    public var maxVMMemoryGB: Int
    public var minVMMemoryMB: Int
    public var maxVMMemoryMB: Int
    public var recommendedMaxVMMemoryMB: Int
    public var rosettaAvailable: Bool
    public var rosettaInstalled: Bool
    public var nestedVirtualizationSupported: Bool
    public var bridgedInterfaceIDs: [String]

    public static func current() -> HostCapabilities {
        let processInfo = ProcessInfo.processInfo
        let hostCPUs = processInfo.processorCount
        let hostMemBytes = processInfo.physicalMemory
        let hostMemGB = max(1, Int(hostMemBytes / (1024 * 1024 * 1024)))
        let hostMemMB = max(512, Int(hostMemBytes / (1024 * 1024)))

        let minCPU = Int(VZVirtualMachineConfiguration.minimumAllowedCPUCount)
        let maxCPU = min(hostCPUs, Int(VZVirtualMachineConfiguration.maximumAllowedCPUCount))
        let recommendedCPU = max(minCPU, hostCPUs - 2)

        let fwMinMemMB = max(512, Int(VZVirtualMachineConfiguration.minimumAllowedMemorySize / (1024 * 1024)))
        let fwMaxMemMB = Int(min(UInt64(hostMemMB), VZVirtualMachineConfiguration.maximumAllowedMemorySize / (1024 * 1024)))
        let minMemMB = fwMinMemMB
        let maxMemMB = max(minMemMB, fwMaxMemMB)
        let recommendedMemMB = min(maxMemMB, max(1024, hostMemMB - 4096))

        let minMemGB = max(1, minMemMB / 1024)
        let maxMemGB = max(minMemGB, maxMemMB / 1024)

        var rosettaAvail = false
        var rosettaInst = false
        #if arch(arm64)
        switch VZLinuxRosettaDirectoryShare.availability {
        case .installed:
            rosettaAvail = true
            rosettaInst = true
        case .notInstalled:
            rosettaAvail = true
            rosettaInst = false
        case .notSupported:
            rosettaAvail = false
            rosettaInst = false
        @unknown default:
            break
        }
        #endif

        var nestedSupported = false
        if #available(macOS 15.0, *) {
            nestedSupported = VZGenericPlatformConfiguration.isNestedVirtualizationSupported
        }

        let bridgedIDs = VZBridgedNetworkInterface.networkInterfaces.map { $0.identifier }

        return HostCapabilities(
            cpuCount: hostCPUs,
            memoryGB: hostMemGB,
            memoryMB: hostMemMB,
            minVMCPU: minCPU,
            maxVMCPU: maxCPU,
            recommendedMaxVMCPU: recommendedCPU,
            minVMMemoryGB: minMemGB,
            maxVMMemoryGB: maxMemGB,
            minVMMemoryMB: minMemMB,
            maxVMMemoryMB: maxMemMB,
            recommendedMaxVMMemoryMB: recommendedMemMB,
            rosettaAvailable: rosettaAvail,
            rosettaInstalled: rosettaInst,
            nestedVirtualizationSupported: nestedSupported,
            bridgedInterfaceIDs: bridgedIDs
        )
    }
}
