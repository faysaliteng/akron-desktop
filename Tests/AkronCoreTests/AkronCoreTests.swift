import Foundation
import Testing
import Virtualization
@testable import AkronCore

@Suite("AkronCore Tests")
struct AkronCoreTests {
    private func makeTempStore() throws -> (URL, VMBundleStore) {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AkronTests-\(UUID().uuidString)", isDirectory: true)
        let store = VMBundleStore(rootDirectory: tempRoot)
        try store.ensureDirectoriesExist()
        return (tempRoot, store)
    }

    @Test("OSCatalog contains Windows 11, Ubuntu, Kali Linux, and Custom profiles")
    func osCatalogCompleteness() {
        let families = Set(OSCatalog.entries.map(\.osFamily))
        #expect(families.contains(.windows11))
        #expect(families.contains(.ubuntu))
        #expect(families.contains(.kaliLinux))
        #expect(families.contains(.debian))
        #expect(families.contains(.fedora))
        #expect(families.contains(.alpine))
        #expect(families.contains(.customLinux))
        #expect(families.contains(.customOther))

        #expect(OSFamily.windows11.defaultStorageBus == .nvme)
        #expect(OSFamily.kaliLinux.defaultStorageBus == .virtio)
        #expect(OSFamily.kaliLinux.supportsRosetta)
        #expect(!OSFamily.windows11.supportsRosetta)
    }

    @Test("VMBundleStore handles create, snapshot, resize, restore, and delete")
    func bundleLifecycleSnapshotsAndResize() throws {
        let (tempRoot, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let config = VMConfig(name: "Kali Lab", osFamily: .kaliLinux, cpuCount: 2, memoryGB: 4, diskSizeGB: 8)
        let created = try store.createVM(config: config)

        #expect(FileManager.default.fileExists(atPath: VMBundleStore.configURL(in: created.bundleURL).path))
        #expect(FileManager.default.fileExists(atPath: VMBundleStore.diskURL(in: created.bundleURL).path))

        let listed = try store.listVMs()
        #expect(listed.count == 1)
        #expect(listed.first?.config.name == "Kali Lab")

        // Create snapshot
        let afterSnap = try store.createSnapshot(bundleURL: created.bundleURL, name: "Clean", notes: "Base")
        #expect(afterSnap.config.snapshots.count == 1)
        let snapID = try #require(afterSnap.config.snapshots.first?.id)

        // Grow disk
        let resized = try store.resizeDisk(bundleURL: created.bundleURL, newSizeGB: 16)
        #expect(resized.config.diskSizeGB == 16)
        let attrs = try FileManager.default.attributesOfItem(atPath: VMBundleStore.diskURL(in: created.bundleURL).path)
        let fileSize = try #require(attrs[.size] as? UInt64)
        #expect(fileSize == 16 * 1024 * 1024 * 1024)

        // Restore snapshot (rolls disk size back to 8 GB)
        let restored = try store.restoreSnapshot(bundleURL: created.bundleURL, snapshotID: snapID)
        #expect(restored.config.diskSizeGB == 8)

        // Delete snapshot
        let deletedSnap = try store.deleteSnapshot(bundleURL: created.bundleURL, snapshotID: snapID)
        #expect(deletedSnap.config.snapshots.isEmpty)

        // Refuse shrink
        #expect(throws: Error.self) {
            try store.resizeDisk(bundleURL: created.bundleURL, newSizeGB: 4)
        }

        // Delete VM
        try store.deleteVM(at: created.bundleURL)
        #expect(try store.listVMs().isEmpty)
    }

    @Test("VMConfigurationBuilder produces valid VZVirtualMachineConfigurations for Win11, Ubuntu, and Kali")
    func virtualizationConfigValidationForWindows11UbuntuAndKali() throws {
        let (tempRoot, store) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dummyISO = tempRoot.appendingPathComponent("dummy.iso")
        try Data(repeating: 0, count: 4096).write(to: dummyISO)
        let sharedDir = tempRoot.appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)

        let winConfig = VMConfig(
            name: "Win11 Test",
            osFamily: .windows11,
            cpuCount: 4,
            memoryGB: 4,
            diskSizeGB: 32,
            storageBus: .nvme,
            isoPath: dummyISO.path,
            enableClipboardSharing: true,
            enableAudio: true
        )
        let winRecord = try store.createVM(config: winConfig)
        let winVZ = try VMConfigurationBuilder.build(config: winRecord.config, bundleURL: winRecord.bundleURL, validate: false)
        #expect(winVZ.cpuCount >= 1)
        #expect(winVZ.memorySize >= 1024 * 1024 * 1024)
        #expect(winVZ.bootLoader is VZEFIBootLoader)
        #expect(winVZ.platform is VZGenericPlatformConfiguration)
        #expect(winVZ.storageDevices.count >= 2)
        if #available(macOS 15.0, *) {
            #expect(winVZ.usbControllers.count == 1)
        }
        #expect(winVZ.consoleDevices.count == 1)
        #expect(winVZ.audioDevices.count == 1)

        let ubuntuConfig = VMConfig(
            name: "Ubuntu Test",
            osFamily: .ubuntu,
            cpuCount: 2,
            memoryGB: 2,
            diskSizeGB: 16,
            storageBus: .virtio,
            sharedFolders: [SharedFolderConfig(hostPath: sharedDir.path, name: "HostShare", readOnly: false)],
            enableClipboardSharing: true,
            enableAudio: true,
            enableRosetta: true
        )
        let ubuntuRecord = try store.createVM(config: ubuntuConfig)
        let ubuntuVZ = try VMConfigurationBuilder.build(config: ubuntuRecord.config, bundleURL: ubuntuRecord.bundleURL, validate: false)
        #expect(!ubuntuVZ.directorySharingDevices.isEmpty)

        let kaliConfig = VMConfig(
            name: "Kali Test",
            osFamily: .kaliLinux,
            cpuCount: 2,
            memoryGB: 2,
            diskSizeGB: 20,
            storageBus: .virtio,
            isoPath: dummyISO.path
        )
        let kaliRecord = try store.createVM(config: kaliConfig)
        let kaliVZ = try VMConfigurationBuilder.build(config: kaliRecord.config, bundleURL: kaliRecord.bundleURL, validate: false)
        #expect(kaliVZ.networkDevices.count == 1)
    }
}
