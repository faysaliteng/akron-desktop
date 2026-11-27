import Foundation

public struct ImportedVMSpec: Equatable, Sendable {
    public var providerName: String
    public var suggestedName: String
    public var osFamily: OSFamily
    public var cpuCount: Int
    public var memoryMB: Int
    public var storageBus: StorageBus
    public var macAddress: String?
    public var diskURLs: [URL]
    public var detectedFormat: String
    public var estimatedVirtualBytes: UInt64
    public var isOVAArchive: Bool

    public init(
        providerName: String,
        suggestedName: String,
        osFamily: OSFamily,
        cpuCount: Int,
        memoryMB: Int,
        storageBus: StorageBus,
        macAddress: String? = nil,
        diskURLs: [URL],
        detectedFormat: String,
        estimatedVirtualBytes: UInt64,
        isOVAArchive: Bool = false
    ) {
        self.providerName = providerName
        self.suggestedName = suggestedName
        self.osFamily = osFamily
        self.cpuCount = cpuCount
        self.memoryMB = memoryMB
        self.storageBus = storageBus
        self.macAddress = macAddress
        self.diskURLs = diskURLs
        self.detectedFormat = detectedFormat
        self.estimatedVirtualBytes = estimatedVirtualBytes
        self.isOVAArchive = isOVAArchive
    }
}

public enum VMImportError: LocalizedError {
    case unsupportedSource(String)
    case noDisksFound(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSource(let msg): return msg
        case .noDisksFound(let msg): return msg
        }
    }
}

/// Inspects and imports VMs and virtual disks from Parallels, UTM, VMware, VirtualBox/OVF/OVA, Hyper-V, QEMU, and macOS DMGs.
public enum VMImportEngine {

    public static let supportedExtensions: [String] = [
        "pvm", "macvm", "utm", "vmwarevm", "vmx", "ova", "ovf", "vbox", "akronvm",
        "hdd", "hds", "qcow2", "vmdk", "vdi", "vhdx", "vhd", "dmg", "cdr", "img", "raw",
        "xz", "gz", "zst", "bz2", "zip"
    ]

    public static func inspect(url: URL) throws -> ImportedVMSpec {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw VMImportError.unsupportedSource("Source path not found: \(url.path)")
        }

        let ext = url.pathExtension.lowercased()
        switch ext {
        case "pvm":
            return try inspectParallelsPVM(at: url)
        case "macvm":
            return try inspectMacVM(at: url)
        case "utm":
            return try inspectUTM(at: url)
        case "vmwarevm", "vmx":
            return try inspectVMware(at: url)
        case "ova":
            return try inspectOVA(at: url)
        case "ovf":
            return try inspectOVF(at: url)
        case "vbox":
            return try inspectVirtualBox(at: url)
        case "akronvm":
            return try inspectAkronBundle(at: url)
        default:
            return try inspectStandaloneDisk(at: url)
        }
    }

    @discardableResult
    public static func importVM(
        from sourceURL: URL,
        customName: String? = nil,
        customOS: OSFamily? = nil,
        customCPUs: Int? = nil,
        customMemoryMB: Int? = nil,
        customBus: StorageBus? = nil,
        customEngine: HypervisorEngine? = nil,
        customDisplay: DisplayConfig? = nil,
        store: VMBundleStore,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> VMRecord {
        let importStart = Date()
        let spec = try inspect(url: sourceURL)

        if spec.isOVAArchive {
            return try importOVAArchive(
                ovaURL: sourceURL,
                spec: spec,
                customName: customName,
                customOS: customOS,
                customCPUs: customCPUs,
                customMemoryMB: customMemoryMB,
                customBus: customBus,
                customEngine: customEngine,
                customDisplay: customDisplay,
                store: store,
                progress: progress
            )
        }

        guard let primaryDisk = spec.diskURLs.first else {
            throw VMImportError.noDisksFound("No virtual disk image found inside '\(sourceURL.lastPathComponent)'.")
        }

        let chosenName = (customName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? spec.suggestedName
        let chosenOS = customOS ?? spec.osFamily
        let chosenCPUs = max(1, customCPUs ?? spec.cpuCount)
        let chosenMemMB = max(512, customMemoryMB ?? spec.memoryMB)
        let chosenBus = customBus ?? (customOS?.defaultStorageBus ?? spec.storageBus)

        var config = VMConfig(
            name: chosenName,
            osFamily: chosenOS,
            cpuCount: chosenCPUs,
            memoryMB: chosenMemMB,
            diskSizeGB: max(1, Int((spec.estimatedVirtualBytes + (1024 * 1024 * 1024 - 1)) / (1024 * 1024 * 1024))),
            storageBus: chosenBus,
            hypervisorEngine: customEngine ?? .automatic,
            macAddress: spec.macAddress ?? VMConfig.generateLocallyAdministeredMAC(),
            display: customDisplay ?? DisplayConfig(),
            importedFromProvider: spec.providerName
        )

        progress?(0.05, "Importing primary disk from \(spec.providerName)...")
        var record = try store.createVM(config: config, importDiskURL: primaryDisk, progress: progress)

        if chosenOS == .windows11 {
            progress?(0.82, "Preparing Windows 11 NVMe boot drivers...")
            _ = try? WindowsGuestMigrator.prepareImportedWindowsDiskForNVMe(rawDiskURL: VMBundleStore.diskURL(in: record.bundleURL))
        }

        // Convert any secondary disks if present
        if spec.diskURLs.count > 1 {
            var extraConfigs: [ExtraDiskConfig] = []
            for (idx, extraURL) in spec.diskURLs.dropFirst().enumerated() {
                progress?(0.85, "Converting secondary disk \(idx + 2)...")
                let extra = ExtraDiskConfig(
                    name: "Imported Disk \(idx + 2)",
                    sizeGB: 1,
                    storageBus: chosenBus
                )
                let dstExtra = record.bundleURL.appendingPathComponent(extra.relativeFilename, isDirectory: false)
                let bytes = try DiskFormatConverter.convertToRaw(sourceURL: extraURL, destinationURL: dstExtra)
                var sizedExtra = extra
                sizedExtra.sizeGB = max(1, Int((bytes + (1024 * 1024 * 1024 - 1)) / (1024 * 1024 * 1024)))
                extraConfigs.append(sizedExtra)
            }
            config = record.config
            config.additionalDisks = extraConfigs
        } else {
            config = record.config
        }

        let elapsed = max(1.0, Date().timeIntervalSince(importStart))
        config.lastTaskDurationSeconds = elapsed
        config.lastTaskSummary = "Imported in \(AppPreferences.formatDuration(elapsed))"
        try store.saveConfig(config, in: record.bundleURL)
        record = try store.reloadRecord(at: record.bundleURL)

        progress?(1.0, "Import complete")
        return record
    }

    public static func discoverLocalProviderVMs() -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let searchRoots: [URL] = [
            home.appendingPathComponent("Parallels", isDirectory: true),
            home.appendingPathComponent("Virtual Machines.localized", isDirectory: true),
            home.appendingPathComponent("Documents/Virtual Machines.localized", isDirectory: true),
            home.appendingPathComponent("Library/Containers/com.utmapp.UTM/Data/Documents", isDirectory: true),
            home.appendingPathComponent("VirtualBox VMs", isDirectory: true)
        ]

        let bundleExts = Set(["pvm", "macvm", "utm", "vmwarevm", "vbox"])
        var discovered: [URL] = []
        for root in searchRoots {
            guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            for item in items {
                if bundleExts.contains(item.pathExtension.lowercased()) {
                    discovered.append(item)
                } else if item.pathExtension.isEmpty {
                    if let sub = try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        for child in sub where bundleExts.contains(child.pathExtension.lowercased()) {
                            discovered.append(child)
                        }
                    }
                }
            }
        }
        return discovered.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    public static func discoverCachedISOs() -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let roots: [URL] = [
            home.appendingPathComponent("Library/Parallels/Downloads", isDirectory: true),
            home.appendingPathComponent("Downloads", isDirectory: true)
        ]
        var found: [URL] = []
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            for item in items where item.pathExtension.lowercased() == "iso" {
                let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size > 50 * 1024 * 1024 {
                    found.append(item)
                }
            }
        }
        return found.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    // MARK: - Provider Inspectors

    private static func inspectParallelsPVM(at url: URL) throws -> ImportedVMSpec {
        let fm = FileManager.default
        let pvsURL = url.appendingPathComponent("config.pvs")
        let xml = (try? String(contentsOf: pvsURL, encoding: .utf8)) ?? ""

        let vmName = firstMatch(in: xml, pattern: #"<VmName>([^<]+)</VmName>"#) ?? url.deletingPathExtension().lastPathComponent
        let cpus = firstMatch(in: xml, pattern: #"<Cpu[^>]*>[\s\S]*?<Number>(\d+)</Number>"#).flatMap(Int.init) ?? 4
        let ramMB = firstMatch(in: xml, pattern: #"<Ram[^>]*>(\d+)</Ram>"#).flatMap(Int.init) ?? 4096
        let rawMac = firstMatch(in: xml, pattern: #"<Mac>([0-9A-Fa-f:]+)</Mac>"#)
        let osType = firstMatch(in: xml, pattern: #"<OsType>(\d+)</OsType>"#)
        let osNumber = firstMatch(in: xml, pattern: #"<OsNumber>(\d+)</OsNumber>"#)

        var osFamily = inferOSFamily(from: vmName)
        if osType == "8" || osNumber == "257" || osNumber == "263" || osNumber == "2067" {
            osFamily = .windows11
        } else if osType == "12" {
            osFamily = .macOS
        }

        let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let hdds = items.filter { $0.pathExtension.lowercased() == "hdd" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let hddInterfaceType = firstMatch(in: xml, pattern: #"<Hdd[\s\S]*?<InterfaceType>(\d+)</InterfaceType>"#)
        let detectedBus: StorageBus
        if osFamily == .windows11 {
            // Windows 11 disks are automatically migrated to boot-start NVMe (stornvme.sys) during import.
            detectedBus = .nvme
        } else if hddInterfaceType == "2" {
            detectedBus = .sata
        } else if hddInterfaceType == "4" {
            detectedBus = .nvme
        } else {
            detectedBus = osFamily.defaultStorageBus
        }

        let estSize = hdds.first.flatMap { DiskFormatConverter.estimateVirtualSize(at: $0) } ?? (64 * 1024 * 1024 * 1024)
        return ImportedVMSpec(
            providerName: "Parallels Desktop (.pvm)",
            suggestedName: vmName,
            osFamily: osFamily,
            cpuCount: cpus,
            memoryMB: ramMB,
            storageBus: detectedBus,
            macAddress: normalizeMAC(rawMac),
            diskURLs: hdds,
            detectedFormat: "Parallels Virtual Machine (.pvm / .hdd)",
            estimatedVirtualBytes: estSize
        )
    }

    private static func inspectMacVM(at url: URL) throws -> ImportedVMSpec {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        let disks = items.filter { ["img", "raw", "disk"].contains($0.pathExtension.lowercased()) || $0.lastPathComponent.lowercased().contains("disk") }
        let est = disks.first.flatMap { DiskFormatConverter.estimateVirtualSize(at: $0) } ?? (64 * 1024 * 1024 * 1024)
        return ImportedVMSpec(
            providerName: "macOS VM Bundle (.macvm)",
            suggestedName: url.deletingPathExtension().lastPathComponent,
            osFamily: .macOS,
            cpuCount: 4,
            memoryMB: 8192,
            storageBus: .virtio,
            diskURLs: disks,
            detectedFormat: "macOS Virtual Machine (.macvm)",
            estimatedVirtualBytes: est
        )
    }

    private static func inspectUTM(at url: URL) throws -> ImportedVMSpec {
        let fm = FileManager.default
        let plistURL = url.appendingPathComponent("config.plist")
        var name = url.deletingPathExtension().lastPathComponent
        var cpus = 4
        var memMB = 4096
        var diskURLs: [URL] = []

        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            if let info = plist["Information"] as? [String: Any], let n = info["Name"] as? String, !n.isEmpty {
                name = n
            }
            if let sys = plist["System"] as? [String: Any] {
                if let c = sys["CPUCount"] as? Int, c > 0 { cpus = c }
                if let m = sys["MemorySize"] as? Int, m > 0 { memMB = m }
            }
            if let drives = plist["Drive"] as? [[String: Any]] {
                let dataDir = url.appendingPathComponent("Data", isDirectory: true)
                let legacyDir = url.appendingPathComponent("Images", isDirectory: true)
                for d in drives {
                    if let imgName = d["ImageName"] as? String,
                       (d["ImageType"] as? String) != "CD" {
                        let p1 = dataDir.appendingPathComponent(imgName)
                        let p2 = legacyDir.appendingPathComponent(imgName)
                        if fm.fileExists(atPath: p1.path) { diskURLs.append(p1) }
                        else if fm.fileExists(atPath: p2.path) { diskURLs.append(p2) }
                    }
                }
            }
        }

        if diskURLs.isEmpty {
            let dataDir = url.appendingPathComponent("Data", isDirectory: true)
            let items = (try? fm.contentsOfDirectory(at: dataDir, includingPropertiesForKeys: nil)) ?? []
            diskURLs = items.filter { ["qcow2", "img", "raw"].contains($0.pathExtension.lowercased()) }
        }

        let os = inferOSFamily(from: name)
        let est = diskURLs.first.flatMap { DiskFormatConverter.estimateVirtualSize(at: $0) } ?? (32 * 1024 * 1024 * 1024)
        return ImportedVMSpec(
            providerName: "UTM (.utm)",
            suggestedName: name,
            osFamily: os,
            cpuCount: cpus,
            memoryMB: memMB,
            storageBus: os.defaultStorageBus,
            diskURLs: diskURLs,
            detectedFormat: "UTM Bundle (.utm / QCOW2)",
            estimatedVirtualBytes: est
        )
    }

    private static func inspectVMware(at url: URL) throws -> ImportedVMSpec {
        let fm = FileManager.default
        let vmxURL: URL
        let baseDir: URL
        if url.pathExtension.lowercased() == "vmx" {
            vmxURL = url
            baseDir = url.deletingLastPathComponent()
        } else {
            baseDir = url
            let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            guard let found = items.first(where: { $0.pathExtension.lowercased() == "vmx" }) else {
                throw VMImportError.unsupportedSource("No .vmx configuration file found in \(url.lastPathComponent).")
            }
            vmxURL = found
        }

        let text = try String(contentsOf: vmxURL, encoding: .utf8)
        let kv = parseVMX(text)
        let name = kv["displayname"] ?? vmxURL.deletingPathExtension().lastPathComponent
        let cpus = kv["numvcpus"].flatMap(Int.init) ?? 2
        let memMB = kv["memsize"].flatMap(Int.init) ?? 4096
        let guestOS = kv["guestos"] ?? name
        let os = inferOSFamily(from: guestOS + " " + name)
        let mac = normalizeMAC(kv["ethernet0.generatedaddress"] ?? kv["ethernet0.address"])

        var disks: [URL] = []
        for (k, v) in kv where k.hasSuffix(".filename") && v.lowercased().hasSuffix(".vmdk") {
            let candidate = baseDir.appendingPathComponent(v)
            if fm.fileExists(atPath: candidate.path) {
                disks.append(candidate)
            }
        }
        if disks.isEmpty {
            let items = (try? fm.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: nil)) ?? []
            disks = items.filter {
                $0.pathExtension.lowercased() == "vmdk" &&
                !$0.deletingPathExtension().lastPathComponent.hasSuffix("-flat") &&
                $0.lastPathComponent.range(of: #"-s\d{3}\.vmdk$"#, options: .regularExpression) == nil
            }
        }

        let est = disks.first.flatMap { DiskFormatConverter.estimateVirtualSize(at: $0) } ?? (32 * 1024 * 1024 * 1024)
        return ImportedVMSpec(
            providerName: "VMware (.vmwarevm)",
            suggestedName: name,
            osFamily: os,
            cpuCount: cpus,
            memoryMB: memMB,
            storageBus: os.defaultStorageBus,
            macAddress: mac,
            diskURLs: disks,
            detectedFormat: "VMware Machine (.vmx / .vmdk)",
            estimatedVirtualBytes: est
        )
    }

    private static func inspectOVA(at url: URL) throws -> ImportedVMSpec {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["-tf", url.path]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        try proc.run()
        proc.waitUntilExit()
        let listing = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let entries = listing.components(separatedBy: .newlines).filter { !$0.isEmpty }
        let name = url.deletingPathExtension().lastPathComponent
        let os = inferOSFamily(from: name + " " + entries.joined(separator: " "))
        let diskEntries = entries.filter { ["vmdk", "vdi", "vhdx", "img", "raw"].contains(($0 as NSString).pathExtension.lowercased()) }
        guard !diskEntries.isEmpty else {
            throw VMImportError.noDisksFound("No virtual disk found inside OVA archive '\(url.lastPathComponent)'.")
        }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? (16 * 1024 * 1024 * 1024)
        return ImportedVMSpec(
            providerName: "OVF Appliance (.ova)",
            suggestedName: name,
            osFamily: os,
            cpuCount: os.recommendedCPU,
            memoryMB: os.recommendedMemoryMB,
            storageBus: os.defaultStorageBus,
            diskURLs: [url],
            detectedFormat: "OVA Virtual Appliance (\(diskEntries.count) disk(s))",
            estimatedVirtualBytes: max(fileSize, UInt64(os.recommendedDiskGB) * 1024 * 1024 * 1024),
            isOVAArchive: true
        )
    }

    private static func inspectOVF(at url: URL) throws -> ImportedVMSpec {
        let xml = try String(contentsOf: url, encoding: .utf8)
        let baseDir = url.deletingLastPathComponent()
        let name = firstMatch(in: xml, pattern: #"<VirtualSystem[^>]*>[\s\S]*?<Name>([^<]+)</Name>"#)
            ?? firstMatch(in: xml, pattern: #"<Name>([^<]+)</Name>"#)
            ?? url.deletingPathExtension().lastPathComponent

        let cpus = firstMatch(in: xml, pattern: #"<rasd:ResourceType>3</rasd:ResourceType>[\s\S]*?<rasd:VirtualQuantity>(\d+)</rasd:VirtualQuantity>"#).flatMap(Int.init) ?? 2
        let ramMB = firstMatch(in: xml, pattern: #"<rasd:ResourceType>4</rasd:ResourceType>[\s\S]*?<rasd:VirtualQuantity>(\d+)</rasd:VirtualQuantity>"#).flatMap(Int.init) ?? 4096

        let hrefs = allMatches(in: xml, pattern: #"ovf:href=\"([^\"]+)\""#)
        let diskURLs = hrefs
            .filter { ["vmdk", "vdi", "vhdx", "vhd", "img", "raw"].contains(($0 as NSString).pathExtension.lowercased()) }
            .map { baseDir.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        let os = inferOSFamily(from: name)
        let est = diskURLs.first.flatMap { DiskFormatConverter.estimateVirtualSize(at: $0) } ?? (32 * 1024 * 1024 * 1024)
        return ImportedVMSpec(
            providerName: "OVF Descriptor (.ovf)",
            suggestedName: name,
            osFamily: os,
            cpuCount: cpus,
            memoryMB: ramMB,
            storageBus: os.defaultStorageBus,
            diskURLs: diskURLs,
            detectedFormat: "OVF Descriptor (.ovf)",
            estimatedVirtualBytes: est
        )
    }

    private static func inspectVirtualBox(at url: URL) throws -> ImportedVMSpec {
        let xml = try String(contentsOf: url, encoding: .utf8)
        let baseDir = url.deletingLastPathComponent()
        let name = firstMatch(in: xml, pattern: #"<Machine[^>]*name=\"([^\"]+)\""#) ?? url.deletingPathExtension().lastPathComponent
        let cpus = firstMatch(in: xml, pattern: #"<CPU[^>]*count=\"(\d+)\""#).flatMap(Int.init) ?? 2
        let ramMB = firstMatch(in: xml, pattern: #"<Memory[^>]*RAMSize=\"(\d+)\""#).flatMap(Int.init) ?? 4096
        let osType = firstMatch(in: xml, pattern: #"<Machine[^>]*OSType=\"([^\"]+)\""#) ?? name
        let os = inferOSFamily(from: osType + " " + name)

        let locations = allMatches(in: xml, pattern: #"<HardDisk[^>]*location=\"([^\"]+)\""#)
        let disks = locations
            .map { loc -> URL in
                loc.hasPrefix("/") ? URL(fileURLWithPath: loc) : baseDir.appendingPathComponent(loc)
            }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        let est = disks.first.flatMap { DiskFormatConverter.estimateVirtualSize(at: $0) } ?? (32 * 1024 * 1024 * 1024)
        return ImportedVMSpec(
            providerName: "Oracle VirtualBox (.vbox)",
            suggestedName: name,
            osFamily: os,
            cpuCount: cpus,
            memoryMB: ramMB,
            storageBus: os.defaultStorageBus,
            diskURLs: disks,
            detectedFormat: "VirtualBox XML (.vbox / .vdi)",
            estimatedVirtualBytes: est
        )
    }

    private static func inspectAkronBundle(at url: URL) throws -> ImportedVMSpec {
        let cfgData = try Data(contentsOf: VMBundleStore.configURL(in: url))
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let cfg = try dec.decode(VMConfig.self, from: cfgData)
        let diskURL = VMBundleStore.diskURL(in: url)
        return ImportedVMSpec(
            providerName: "Akron Bundle (.akronvm)",
            suggestedName: cfg.name,
            osFamily: cfg.osFamily,
            cpuCount: cfg.cpuCount,
            memoryMB: cfg.memoryMB,
            storageBus: cfg.storageBus,
            macAddress: cfg.macAddress,
            diskURLs: FileManager.default.fileExists(atPath: diskURL.path) ? [diskURL] : [],
            detectedFormat: "Akron Desktop Bundle",
            estimatedVirtualBytes: UInt64(cfg.diskSizeGB) * 1024 * 1024 * 1024
        )
    }

    private static func inspectStandaloneDisk(at url: URL) throws -> ImportedVMSpec {
        let format = try DiskFormatConverter.detectFormat(at: url)
        let baseName = url.deletingPathExtension().lastPathComponent
        let os = inferOSFamily(from: url.lastPathComponent)
        let est = DiskFormatConverter.estimateVirtualSize(at: url) ?? (UInt64(os.recommendedDiskGB) * 1024 * 1024 * 1024)
        return ImportedVMSpec(
            providerName: format.displayName,
            suggestedName: baseName.isEmpty ? "Imported VM" : baseName,
            osFamily: os,
            cpuCount: os.recommendedCPU,
            memoryMB: os.recommendedMemoryMB,
            storageBus: os.defaultStorageBus,
            diskURLs: [url],
            detectedFormat: format.displayName,
            estimatedVirtualBytes: est
        )
    }

    private static func importOVAArchive(
        ovaURL: URL,
        spec: ImportedVMSpec,
        customName: String?,
        customOS: OSFamily?,
        customCPUs: Int?,
        customMemoryMB: Int?,
        customBus: StorageBus?,
        customEngine: HypervisorEngine?,
        customDisplay: DisplayConfig?,
        store: VMBundleStore,
        progress: ((Double, String) -> Void)?
    ) throws -> VMRecord {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("akron_ova_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        progress?(0.1, "Extracting OVA appliance...")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["-xf", ovaURL.path, "-C", tempDir.path]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw VMImportError.unsupportedSource("Failed to extract OVA archive '\(ovaURL.lastPathComponent)'.")
        }

        let items = (try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)) ?? []
        if let ovf = items.first(where: { $0.pathExtension.lowercased() == "ovf" }) {
            return try importVM(
                from: ovf,
                customName: customName,
                customOS: customOS,
                customCPUs: customCPUs,
                customMemoryMB: customMemoryMB,
                customBus: customBus,
                customEngine: customEngine,
                customDisplay: customDisplay,
                store: store,
                progress: progress
            )
        }
        guard let disk = items.first(where: { ["vmdk", "vdi", "vhdx", "img", "raw"].contains($0.pathExtension.lowercased()) }) else {
            throw VMImportError.noDisksFound("OVA archive did not contain an OVF or virtual disk.")
        }
        return try importVM(
            from: disk,
            customName: customName ?? spec.suggestedName,
            customOS: customOS,
            customCPUs: customCPUs,
            customMemoryMB: customMemoryMB,
            customBus: customBus,
            customEngine: customEngine,
            customDisplay: customDisplay,
            store: store,
            progress: progress
        )
    }

    // MARK: - Helpers

    public static func inferOSFamily(from hint: String) -> OSFamily {
        let s = hint.lowercased()
        if s.contains("win11") || s.contains("windows 11") || s.contains("windows") || s.contains("win10") {
            return .windows11
        }
        if s.contains("ubuntu") { return .ubuntu }
        if s.contains("kali") { return .kaliLinux }
        if s.contains("debian") { return .debian }
        if s.contains("fedora") { return .fedora }
        if s.contains("alpine") { return .alpine }
        if s.contains("macos") || s.contains("darwin") { return .macOS }
        if s.contains("linux") || s.contains("arch") || s.contains("rocky") { return .customLinux }
        return .customOther
    }

    private static func normalizeMAC(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let hex = raw.filter(\.isHexDigit)
        guard hex.count == 12 else { return nil }
        var parts: [String] = []
        var idx = hex.startIndex
        for _ in 0..<6 {
            let next = hex.index(idx, offsetBy: 2)
            parts.append(String(hex[idx..<next]).lowercased())
            idx = next
        }
        return parts.joined(separator: ":")
    }

    private static func parseVMX(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var val = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            }
            result[key] = val
        }
        return result
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        allMatches(in: text, pattern: pattern).first
    }

    private static func allMatches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard m.numberOfRanges > 1 else { return nil }
            return ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
