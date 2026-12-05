import Foundation

public enum VMBundleError: LocalizedError {
    case vmNotFound(String)
    case invalidDiskSize(String)
    case cannotShrinkDisk(currentGB: Int, requestedGB: Int)
    case diskCreationFailed(String)
    case snapshotNotFound(String)
    case imageImportFailed(String)
    case invalidBundle(String)

    public var errorDescription: String? {
        switch self {
        case .vmNotFound(let id):
            return "Virtual machine '\(id)' was not found."
        case .invalidDiskSize(let msg):
            return msg
        case .cannotShrinkDisk(let current, let requested):
            return "Cannot shrink virtual disk from \(current) GB to \(requested) GB; only disk expansion is supported."
        case .diskCreationFailed(let msg):
            return "Failed to create or resize virtual disk: \(msg)"
        case .snapshotNotFound(let id):
            return "Snapshot '\(id)' was not found."
        case .imageImportFailed(let msg):
            return "Failed to import disk image: \(msg)"
        case .invalidBundle(let msg):
            return "Invalid VM bundle: \(msg)"
        }
    }
}

/// Manages `.akronvm` self-contained VM bundles and local OS images on disk.
public final class VMBundleStore {
    public let rootDirectory: URL
    public let vmsDirectory: URL
    public let imagesDirectory: URL

    private let fileManager = FileManager.default
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public static var defaultRootDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["AKRON_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Akron Desktop", isDirectory: true)
    }

    public init(rootDirectory: URL = VMBundleStore.defaultRootDirectory) {
        self.rootDirectory = rootDirectory
        self.vmsDirectory = rootDirectory.appendingPathComponent("VMs", isDirectory: true)
        self.imagesDirectory = rootDirectory.appendingPathComponent("Images", isDirectory: true)

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    private func decodePreferencesIfPresent() -> AppPreferences? {
        guard fileManager.fileExists(atPath: preferencesURL.path),
              let data = try? Data(contentsOf: preferencesURL) else {
            return nil
        }
        return try? decoder.decode(AppPreferences.self, from: data)
    }

    /// Active VM bundle storage directory honoring `AppPreferences.defaultVMDirectory` when configured.
    public var effectiveVMsDirectory: URL {
        guard let prefs = decodePreferencesIfPresent() else {
            return vmsDirectory
        }
        let configured = prefs.defaultVMDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !configured.isEmpty else { return vmsDirectory }
        return URL(fileURLWithPath: configured, isDirectory: true)
    }

    /// Active OS image / ISO cache directory honoring `AppPreferences.isoDownloadDirectory` when configured.
    public var effectiveImagesDirectory: URL {
        guard let prefs = decodePreferencesIfPresent() else {
            return imagesDirectory
        }
        let configured = prefs.isoDownloadDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !configured.isEmpty else { return imagesDirectory }
        return URL(fileURLWithPath: configured, isDirectory: true)
    }

    public func ensureDirectoriesExist() throws {
        try fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: vmsDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
        let effVMs = effectiveVMsDirectory
        if effVMs.standardizedFileURL != vmsDirectory.standardizedFileURL {
            try? fileManager.createDirectory(at: effVMs, withIntermediateDirectories: true)
        }
        let effImages = effectiveImagesDirectory
        if effImages.standardizedFileURL != imagesDirectory.standardizedFileURL {
            try? fileManager.createDirectory(at: effImages, withIntermediateDirectories: true)
        }
    }

    // MARK: - Bundle Paths

    public static func configURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("config.json", isDirectory: false)
    }

    public static func diskURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("disk.img", isDirectory: false)
    }

    public static func efiNVRAMURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("efi_nvram.bin", isDirectory: false)
    }

    public static func qemuEFIVarsURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("efi_vars_qemu.fd", isDirectory: false)
    }

    public static func tpmDirectoryURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("tpm", isDirectory: true)
    }

    public static func machineIDURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("machine_id.bin", isDirectory: false)
    }

    public static func macHardwareModelURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("mac_hardware_model.bin", isDirectory: false)
    }

    public static func macMachineIDURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("mac_machine_id.bin", isDirectory: false)
    }

    public static func macAuxiliaryStorageURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("mac_aux_storage.bin", isDirectory: false)
    }

    public static func savedStateURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("state.vzsave", isDirectory: false)
    }

    public static func qemuSavedStateURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("state.qemumig", isDirectory: false)
    }

    public static func thumbnailURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("thumbnail.png", isDirectory: false)
    }

    public static func consoleLogURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("console.log", isDirectory: false)
    }

    public static func unattendedISOURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("unattended_seed.iso", isDirectory: false)
    }

    public static func snapshotsDirectoryURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent("snapshots", isDirectory: true)
    }

    public var preferencesURL: URL {
        rootDirectory.appendingPathComponent("preferences.json", isDirectory: false)
    }

    public func loadPreferences() -> AppPreferences {
        do {
            try ensureDirectoriesExist()
            guard fileManager.fileExists(atPath: preferencesURL.path) else {
                let defaults = AppPreferences(
                    defaultVMDirectory: vmsDirectory.path,
                    isoDownloadDirectory: imagesDirectory.path
                )
                try? savePreferences(defaults)
                return defaults
            }
            let data = try Data(contentsOf: preferencesURL)
            do {
                return try decoder.decode(AppPreferences.self, from: data)
            } catch {
                // Keep the unreadable file instead of letting the caller overwrite it with defaults
                // (projects, mirror rules and custom folders would otherwise be lost for good).
                let stamp = Int(Date().timeIntervalSince1970)
                let backup = preferencesURL.deletingLastPathComponent()
                    .appendingPathComponent("preferences.corrupt-\(stamp).json")
                try? fileManager.copyItem(at: preferencesURL, to: backup)
                throw error
            }
        } catch {
            return AppPreferences(
                defaultVMDirectory: vmsDirectory.path,
                isoDownloadDirectory: imagesDirectory.path
            )
        }
    }

    public func savePreferences(_ prefs: AppPreferences) throws {
        try ensureDirectoriesExist()
        let data = try encoder.encode(prefs)
        try data.write(to: preferencesURL, options: .atomic)
    }

    // MARK: - CRUD Operations

    public func listVMs() throws -> [VMRecord] {
        try ensureDirectoriesExist()
        var scanDirs: [URL] = [effectiveVMsDirectory]
        if effectiveVMsDirectory.standardizedFileURL != vmsDirectory.standardizedFileURL {
            scanDirs.append(vmsDirectory)
        }

        var seenIDs: Set<UUID> = []
        var records: [VMRecord] = []
        for dir in scanDirs {
            let contents = (try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []

            for url in contents where url.pathExtension == "akronvm" {
                let cfgURL = Self.configURL(in: url)
                guard fileManager.fileExists(atPath: cfgURL.path) else { continue }
                do {
                    let data = try Data(contentsOf: cfgURL)
                    let config = try decoder.decode(VMConfig.self, from: data)
                    guard seenIDs.insert(config.id).inserted else { continue }
                    let diskURL = Self.diskURL(in: url)
                    let diskBytes = allocatedFileSize(at: diskURL)
                    let hasSaved = fileManager.fileExists(atPath: Self.savedStateURL(in: url).path) ||
                        fileManager.fileExists(atPath: Self.qemuSavedStateURL(in: url).path)
                    records.append(VMRecord(config: config, bundleURL: url, hasSavedState: hasSaved, actualDiskBytes: diskBytes))
                } catch {
                    continue
                }
            }
        }

        return records.sorted {
            ($0.config.lastStartedAt ?? $0.config.createdAt) > ($1.config.lastStartedAt ?? $1.config.createdAt)
        }
    }

    /// Loads an `.akronvm` bundle dropped or opened from Finder, registering a symlink into
    /// `effectiveVMsDirectory` if it lives outside the managed store directory.
    @discardableResult
    public func registerBundleIfExternal(_ externalBundleURL: URL) throws -> VMRecord {
        try ensureDirectoriesExist()
        let record = try reloadRecord(at: externalBundleURL)
        let targetDir = effectiveVMsDirectory
        let stdSource = externalBundleURL.standardizedFileURL
        if stdSource.deletingLastPathComponent() == targetDir.standardizedFileURL ||
           stdSource.deletingLastPathComponent() == vmsDirectory.standardizedFileURL {
            return record
        }
        let dest = targetDir.appendingPathComponent(externalBundleURL.lastPathComponent, isDirectory: true)
        if !fileManager.fileExists(atPath: dest.path) {
            try fileManager.createSymbolicLink(at: dest, withDestinationURL: externalBundleURL)
        }
        return record
    }

    public func findVM(identifier: String) throws -> VMRecord {
        let vms = try listVMs()
        if let uuid = UUID(uuidString: identifier),
           let match = vms.first(where: { $0.id == uuid }) {
            return match
        }
        if let exact = vms.first(where: { $0.config.name.caseInsensitiveCompare(identifier) == .orderedSame }) {
            return exact
        }
        if let prefix = vms.first(where: { $0.id.uuidString.lowercased().hasPrefix(identifier.lowercased()) }) {
            return prefix
        }
        throw VMBundleError.vmNotFound(identifier)
    }

    @discardableResult
    public func createVM(
        config initialConfig: VMConfig,
        importDiskURL: URL? = nil,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> VMRecord {
        try ensureDirectoriesExist()
        var config = initialConfig
        if config.diskSizeGB < 1 {
            throw VMBundleError.invalidDiskSize("Disk size must be at least 1 GB.")
        }

        let sanitized = sanitizeFilename(config.name)
        let shortID = String(config.id.uuidString.prefix(8)).lowercased()
        let bundleName = "\(sanitized)-\(shortID).akronvm"
        let bundleURL = effectiveVMsDirectory.appendingPathComponent(bundleName, isDirectory: true)

        try fileManager.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: Self.snapshotsDirectoryURL(in: bundleURL), withIntermediateDirectories: true)

        let diskURL = Self.diskURL(in: bundleURL)
        do {
            if let sourceDisk = importDiskURL {
                try importDiskImage(from: sourceDisk, to: diskURL, progress: progress)
                let attrs = try fileManager.attributesOfItem(atPath: diskURL.path)
                if let size = attrs[.size] as? UInt64 {
                    let gb = max(1, Int((size + (1024 * 1024 * 1024 - 1)) / (1024 * 1024 * 1024)))
                    let targetGB = max(config.diskSizeGB, gb)
                    config.diskSizeGB = targetGB
                    let desiredBytes = max(alignTo512(Int64(size)), Int64(targetGB) * 1024 * 1024 * 1024)
                    if desiredBytes > Int64(size) {
                        try resizeRawDiskFile(at: diskURL, byteCount: desiredBytes)
                    } else {
                        let alignedBytes = alignTo512(Int64(size))
                        if alignedBytes != Int64(size) {
                            try resizeRawDiskFile(at: diskURL, byteCount: alignedBytes)
                        }
                    }
                }
            } else {
                let bytes = Int64(config.diskSizeGB) * 1024 * 1024 * 1024
                try createSparseRawDisk(at: diskURL, byteCount: bytes)
            }
            try saveConfig(config, in: bundleURL)
        } catch {
            try? fileManager.removeItem(at: bundleURL)
            throw error
        }

        let actualBytes = allocatedFileSize(at: diskURL)
        return VMRecord(config: config, bundleURL: bundleURL, hasSavedState: false, actualDiskBytes: actualBytes)
    }

    @discardableResult
    public func cloneVM(from sourceRecord: VMRecord, newName: String) throws -> VMRecord {
        try ensureDirectoriesExist()
        var newConfig = sourceRecord.config
        newConfig.id = UUID()
        newConfig.name = newName
        newConfig.createdAt = Date()
        newConfig.lastStartedAt = nil
        newConfig.macAddress = VMConfig.generateLocallyAdministeredMAC()
        newConfig.snapshots = []

        let sanitized = sanitizeFilename(newName)
        let shortID = String(newConfig.id.uuidString.prefix(8)).lowercased()
        let destBundle = effectiveVMsDirectory.appendingPathComponent("\(sanitized)-\(shortID).akronvm", isDirectory: true)
        try fileManager.createDirectory(at: destBundle, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: Self.snapshotsDirectoryURL(in: destBundle), withIntermediateDirectories: true)

        do {
            let srcDisk = Self.diskURL(in: sourceRecord.bundleURL)
            if fileManager.fileExists(atPath: srcDisk.path) {
                try fileManager.copyItem(at: srcDisk, to: Self.diskURL(in: destBundle))
            }
            let srcEFI = Self.efiNVRAMURL(in: sourceRecord.bundleURL)
            if fileManager.fileExists(atPath: srcEFI.path) {
                try fileManager.copyItem(at: srcEFI, to: Self.efiNVRAMURL(in: destBundle))
            }
            let srcQemuEFI = Self.qemuEFIVarsURL(in: sourceRecord.bundleURL)
            if fileManager.fileExists(atPath: srcQemuEFI.path) {
                try fileManager.copyItem(at: srcQemuEFI, to: Self.qemuEFIVarsURL(in: destBundle))
            }
            let srcTPM = Self.tpmDirectoryURL(in: sourceRecord.bundleURL)
            if fileManager.fileExists(atPath: srcTPM.path) {
                try? fileManager.copyItem(at: srcTPM, to: Self.tpmDirectoryURL(in: destBundle))
            }
            for extra in newConfig.additionalDisks where extra.externalPath == nil {
                let srcExtra = sourceRecord.bundleURL.appendingPathComponent(extra.relativeFilename)
                let dstExtra = destBundle.appendingPathComponent(extra.relativeFilename)
                if fileManager.fileExists(atPath: srcExtra.path) {
                    try fileManager.copyItem(at: srcExtra, to: dstExtra)
                }
            }
            try saveConfig(newConfig, in: destBundle)
        } catch {
            try? fileManager.removeItem(at: destBundle)
            throw error
        }

        return try reloadRecord(at: destBundle)
    }

    public func saveConfig(_ config: VMConfig, in bundleURL: URL) throws {
        var stamped = config
        stamped.updatedAt = Date()
        let data = try encoder.encode(stamped)
        let cfgURL = Self.configURL(in: bundleURL)
        try data.write(to: cfgURL, options: .atomic)
    }

    public func reloadRecord(at bundleURL: URL) throws -> VMRecord {
        let cfgURL = Self.configURL(in: bundleURL)
        guard fileManager.fileExists(atPath: cfgURL.path) else {
            throw VMBundleError.invalidBundle(bundleURL.path)
        }
        let data = try Data(contentsOf: cfgURL)
        let config = try decoder.decode(VMConfig.self, from: data)
        let diskBytes = allocatedFileSize(at: Self.diskURL(in: bundleURL))
        let hasSaved = fileManager.fileExists(atPath: Self.savedStateURL(in: bundleURL).path) ||
            fileManager.fileExists(atPath: Self.qemuSavedStateURL(in: bundleURL).path)
        return VMRecord(config: config, bundleURL: bundleURL, hasSavedState: hasSaved, actualDiskBytes: diskBytes)
    }

    public func deleteVM(at bundleURL: URL) throws {
        if fileManager.fileExists(atPath: bundleURL.path) {
            try fileManager.removeItem(at: bundleURL)
        }
    }

    public func clearSavedState(in bundleURL: URL) {
        try? fileManager.removeItem(at: Self.savedStateURL(in: bundleURL))
        try? fileManager.removeItem(at: Self.qemuSavedStateURL(in: bundleURL))
    }

    public func clearEFINVRAM(in bundleURL: URL) {
        let efiURL = Self.efiNVRAMURL(in: bundleURL)
        try? fileManager.removeItem(at: efiURL)
        let qemuEFIURL = Self.qemuEFIVarsURL(in: bundleURL)
        try? fileManager.removeItem(at: qemuEFIURL)
    }

    // MARK: - Disk Management

    public func createSparseRawDisk(at url: URL, byteCount: Int64) throws {
        let aligned = alignTo512(byteCount)
        guard aligned >= 512 else {
            throw VMBundleError.invalidDiskSize("Disk size must be at least 512 bytes.")
        }
        let fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR | S_IRGRP)
        guard fd >= 0 else {
            throw VMBundleError.diskCreationFailed(String(cString: strerror(errno)))
        }
        defer { close(fd) }
        if ftruncate(fd, aligned) != 0 {
            throw VMBundleError.diskCreationFailed(String(cString: strerror(errno)))
        }
    }

    public func resizeDisk(bundleURL: URL, newSizeGB: Int) throws -> VMRecord {
        var record = try reloadRecord(at: bundleURL)
        if newSizeGB < record.config.diskSizeGB {
            throw VMBundleError.cannotShrinkDisk(currentGB: record.config.diskSizeGB, requestedGB: newSizeGB)
        }
        if newSizeGB == record.config.diskSizeGB {
            return record
        }
        let newBytes = Int64(newSizeGB) * 1024 * 1024 * 1024
        try resizeRawDiskFile(at: Self.diskURL(in: bundleURL), byteCount: newBytes)
        record.config.diskSizeGB = newSizeGB
        clearSavedState(in: bundleURL)
        try saveConfig(record.config, in: bundleURL)
        return try reloadRecord(at: bundleURL)
    }

    private func resizeRawDiskFile(at url: URL, byteCount: Int64) throws {
        let aligned = alignTo512(byteCount)
        let fd = open(url.path, O_RDWR)
        guard fd >= 0 else {
            throw VMBundleError.diskCreationFailed(String(cString: strerror(errno)))
        }
        defer { close(fd) }
        if ftruncate(fd, aligned) != 0 {
            throw VMBundleError.diskCreationFailed(String(cString: strerror(errno)))
        }
    }

    /// Imports raw `.img`/`.raw`, `.dmg`/`.cdr`, `.qcow2`, `.vmdk`, `.vhdx`, `.vhd`, `.vdi`, `.hdd`, `.hds`, or compressed disks natively in Swift.
    public func importDiskImage(from sourceURL: URL, to destinationURL: URL, progress: ((Double, String) -> Void)? = nil) throws {
        do {
            _ = try DiskFormatConverter.convertToRaw(sourceURL: sourceURL, destinationURL: destinationURL, progress: progress)
        } catch {
            throw VMBundleError.imageImportFailed(error.localizedDescription)
        }
    }

    // MARK: - APFS Copy-on-Write Snapshots

    public func createSnapshot(bundleURL: URL, name: String, notes: String = "") throws -> VMRecord {
        var record = try reloadRecord(at: bundleURL)
        let snapshotID = UUID()
        let snapDir = Self.snapshotsDirectoryURL(in: bundleURL).appendingPathComponent(snapshotID.uuidString, isDirectory: true)
        try fileManager.createDirectory(at: snapDir, withIntermediateDirectories: true)

        let srcDisk = Self.diskURL(in: bundleURL)
        let dstDisk = snapDir.appendingPathComponent("disk.img")
        if fileManager.fileExists(atPath: srcDisk.path) {
            try fileManager.copyItem(at: srcDisk, to: dstDisk)
        }

        let srcEFI = Self.efiNVRAMURL(in: bundleURL)
        let dstEFI = snapDir.appendingPathComponent("efi_nvram.bin")
        if fileManager.fileExists(atPath: srcEFI.path) {
            try fileManager.copyItem(at: srcEFI, to: dstEFI)
        }
        let srcQemuEFI = Self.qemuEFIVarsURL(in: bundleURL)
        let dstQemuEFI = snapDir.appendingPathComponent("efi_vars_qemu.fd")
        if fileManager.fileExists(atPath: srcQemuEFI.path) {
            try fileManager.copyItem(at: srcQemuEFI, to: dstQemuEFI)
        }
        let srcTPM = Self.tpmDirectoryURL(in: bundleURL)
        let dstTPM = snapDir.appendingPathComponent("tpm")
        if fileManager.fileExists(atPath: srcTPM.path) {
            try? fileManager.copyItem(at: srcTPM, to: dstTPM)
        }

        let sizeBytes = allocatedFileSize(at: dstDisk)
        let snapshot = VMSnapshot(id: snapshotID, name: name, createdAt: Date(), notes: notes, sizeBytes: sizeBytes)
        record.config.snapshots.insert(snapshot, at: 0)
        try saveConfig(record.config, in: bundleURL)
        return try reloadRecord(at: bundleURL)
    }

    public func restoreSnapshot(bundleURL: URL, snapshotID: UUID) throws -> VMRecord {
        var record = try reloadRecord(at: bundleURL)
        guard record.config.snapshots.contains(where: { $0.id == snapshotID }) else {
            throw VMBundleError.snapshotNotFound(snapshotID.uuidString)
        }

        let snapDir = Self.snapshotsDirectoryURL(in: bundleURL).appendingPathComponent(snapshotID.uuidString, isDirectory: true)
        let snapDisk = snapDir.appendingPathComponent("disk.img")
        guard fileManager.fileExists(atPath: snapDisk.path) else {
            throw VMBundleError.snapshotNotFound(snapshotID.uuidString)
        }

        // Copy every snapshot item beside its live counterpart first, then swap them in. The old
        // code deleted the live disk before copying, so a failed copy (disk full, I/O error on the
        // external volume) left the VM with no disk at all, and TPM copy errors were ignored.
        let pairs: [(snap: URL, live: URL)] = [
            (snapDisk, Self.diskURL(in: bundleURL)),
            (snapDir.appendingPathComponent("efi_nvram.bin"), Self.efiNVRAMURL(in: bundleURL)),
            (snapDir.appendingPathComponent("efi_vars_qemu.fd"), Self.qemuEFIVarsURL(in: bundleURL)),
            (snapDir.appendingPathComponent("tpm"), Self.tpmDirectoryURL(in: bundleURL))
        ].filter { fileManager.fileExists(atPath: $0.snap.path) }

        var staged: [(tmp: URL, live: URL)] = []
        do {
            for pair in pairs {
                let tmp = pair.live.deletingLastPathComponent()
                    .appendingPathComponent(".restore-\(UUID().uuidString)-\(pair.live.lastPathComponent)")
                try fileManager.copyItem(at: pair.snap, to: tmp)
                staged.append((tmp, pair.live))
            }
        } catch {
            for item in staged { try? fileManager.removeItem(at: item.tmp) }
            throw error
        }

        clearSavedState(in: bundleURL)
        for item in staged {
            // Plain renames within one folder work on every filesystem (APFS, HFS+, exFAT).
            let old = item.live.deletingLastPathComponent()
                .appendingPathComponent(".restore-old-\(UUID().uuidString)-\(item.live.lastPathComponent)")
            let hadLive = fileManager.fileExists(atPath: item.live.path)
            if hadLive { try fileManager.moveItem(at: item.live, to: old) }
            do {
                try fileManager.moveItem(at: item.tmp, to: item.live)
            } catch {
                if hadLive { try? fileManager.moveItem(at: old, to: item.live) }
                throw error
            }
            if hadLive { try? fileManager.removeItem(at: old) }
        }
        let liveDisk = Self.diskURL(in: bundleURL)

        if let attrs = try? fileManager.attributesOfItem(atPath: liveDisk.path),
           let size = attrs[.size] as? UInt64 {
            record.config.diskSizeGB = max(1, Int(size / (1024 * 1024 * 1024)))
            try saveConfig(record.config, in: bundleURL)
        }

        return try reloadRecord(at: bundleURL)
    }

    public func deleteSnapshot(bundleURL: URL, snapshotID: UUID) throws -> VMRecord {
        var record = try reloadRecord(at: bundleURL)
        let snapDir = Self.snapshotsDirectoryURL(in: bundleURL).appendingPathComponent(snapshotID.uuidString, isDirectory: true)
        if fileManager.fileExists(atPath: snapDir.path) {
            try fileManager.removeItem(at: snapDir)
        }
        record.config.snapshots.removeAll { $0.id == snapshotID }
        try saveConfig(record.config, in: bundleURL)
        return try reloadRecord(at: bundleURL)
    }

    // MARK: - Local Images

    public func listLocalImages() throws -> [LocalImageFile] {
        try ensureDirectoriesExist()
        var urls: [URL] = []
        var seenPaths: Set<String> = []

        let allowed = Set(["iso", "img", "raw", "dmg", "cdr", "qcow2", "vmdk", "vhdx", "vhd", "vdi", "ipsw", "xz", "gz"])
        var imageDirs: [URL] = [effectiveImagesDirectory]
        if effectiveImagesDirectory.standardizedFileURL != imagesDirectory.standardizedFileURL {
            imageDirs.append(imagesDirectory)
        }
        for imgDir in imageDirs {
            let contents = (try? fileManager.contentsOfDirectory(
                at: imgDir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for url in contents where allowed.contains(url.pathExtension.lowercased()) {
                if seenPaths.insert(url.standardizedFileURL.path).inserted {
                    urls.append(url)
                }
            }
        }

        let parallelsDownloads = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Parallels/Downloads", isDirectory: true)
        if let prlItems = try? fileManager.contentsOfDirectory(
            at: parallelsDownloads,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in prlItems where url.pathExtension.lowercased() == "iso" {
                if seenPaths.insert(url.standardizedFileURL.path).inserted {
                    urls.append(url)
                }
            }
        }

        return urls
            .compactMap { url in
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                return LocalImageFile(
                    url: url,
                    name: url.lastPathComponent,
                    sizeBytes: UInt64(vals?.fileSize ?? 0),
                    modifiedAt: vals?.contentModificationDate ?? Date.distantPast
                )
            }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    // MARK: - Helpers

    private func alignTo512(_ value: Int64) -> Int64 {
        let block: Int64 = 512
        return ((value + block - 1) / block) * block
    }

    private func sanitizeFilename(_ name: String) -> String {
        // "," is also unsafe: QEMU and swtpm split their option strings on commas.
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>,")
        let parts = name.components(separatedBy: invalid).filter { !$0.isEmpty }
        let joined = parts.joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? "AkronVM" : joined
    }

    private func allocatedFileSize(at url: URL) -> UInt64 {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return 0 }
        return UInt64(max(0, st.st_blocks)) * 512
    }
}

public struct LocalImageFile: Identifiable, Equatable, Sendable {
    public var id: String { url.path }
    public var url: URL
    public var name: String
    public var sizeBytes: UInt64
    public var modifiedAt: Date
}
