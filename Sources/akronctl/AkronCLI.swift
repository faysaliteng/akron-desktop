import Foundation
import Virtualization
import AkronCore

@main
struct AkronCLI {
    static func main() async {
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let (storeURL, args) = extractStoreOption(from: rawArgs)
        let store = storeURL.map { VMBundleStore(rootDirectory: $0) } ?? VMBundleStore()

        guard let command = args.first else {
            printUsage()
            return
        }

        do {
            switch command {
            case "catalog":
                runCatalog()
            case "list", "ls":
                try runList(store: store)
            case "create":
                try runCreate(args: Array(args.dropFirst()), store: store)
            case "set":
                try runSet(args: Array(args.dropFirst()), store: store)
            case "import":
                try runImport(args: Array(args.dropFirst()), store: store)
            case "install":
                try await runInstall(args: Array(args.dropFirst()), store: store)
            case "clone":
                try runClone(args: Array(args.dropFirst()), store: store)
            case "boot":
                try await runBoot(args: Array(args.dropFirst()), store: store)
            case "info":
                try runInfo(args: Array(args.dropFirst()), store: store)
            case "validate":
                try runValidate(args: Array(args.dropFirst()), store: store)
            case "prepare-win11-boot":
                try runPrepareWin11Boot(args: Array(args.dropFirst()), store: store)
            case "snapshot":
                try runSnapshot(args: Array(args.dropFirst()), store: store)
            case "resize":
                try runResize(args: Array(args.dropFirst()), store: store)
            case "delete", "rm":
                try runDelete(args: Array(args.dropFirst()), store: store)
            case "mcp-serve":
                let server = AkronMCPServer(store: store)
                await server.serveStdio()
            case "update":
                try await runUpdate(args: Array(args.dropFirst()), store: store)
            case "usb-list":
                runUSBList()
            case "serve-mac-files":
                try runServeMacFiles(args: Array(args.dropFirst()), store: store)
            case "guest-tools":
                try runGuestTools(args: Array(args.dropFirst()), store: store)
            case "help", "-h", "--help":
                printUsage()
            default:
                fputs("Unknown command: \(command)\n", stderr)
                printUsage()
                exit(1)
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func extractStoreOption(from args: [String]) -> (URL?, [String]) {
        var remaining: [String] = []
        var storeURL: URL?
        var i = 0
        while i < args.count {
            if args[i] == "--store", i + 1 < args.count {
                storeURL = URL(fileURLWithPath: args[i + 1], isDirectory: true)
                i += 2
            } else {
                remaining.append(args[i])
                i += 1
            }
        }
        return (storeURL, remaining)
    }

    private static func runCatalog() {
        print("Akron Desktop — Official ARM64 OS Catalog\n")
        for entry in OSCatalog.entries {
            let bus = entry.osFamily.defaultStorageBus.rawValue.uppercased()
            let specs = "\(entry.osFamily.recommendedCPU) vCPU / \(entry.osFamily.recommendedMemoryMB) MB RAM / \(entry.osFamily.recommendedDiskGB) GB \(bus)"
            print("[\(entry.osFamily.rawValue)] \(entry.title) (\(entry.versionLabel))")
            print("  Recommended: \(specs)")
            if let direct = entry.downloadURL {
                print("  Direct URL : \(direct.absoluteString)")
            } else if let portal = entry.portalURL {
                print("  Portal     : \(portal.absoluteString)")
            }
            print("")
        }
    }

    private static func runList(store: VMBundleStore) throws {
        let vms = try store.listVMs()
        if vms.isEmpty {
            print("No virtual machines found in \(store.vmsDirectory.path)")
            return
        }
        let header = "\(pad("UUID", 36))  \(pad("NAME", 20))  \(pad("OS", 12))  \(pad("vCPU", 5))  \(pad("RAM", 10))  \(pad("DISK", 6))  BUS"
        print(header)
        for record in vms {
            let c = record.config
            let line = "\(pad(c.id.uuidString, 36))  \(pad(c.name, 20))  \(pad(c.osFamily.rawValue, 12))  \(pad("\(c.cpuCount)", 5))  \(pad("\(c.memoryMB)M", 10))  \(pad("\(c.diskSizeGB)G", 6))  \(c.storageBus.rawValue)"
            print(line)
        }
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        if text.count >= width {
            return String(text.prefix(width))
        }
        return text + String(repeating: " ", count: width - text.count)
    }

    private static func runCreate(args: [String], store: VMBundleStore) throws {
        var name: String?
        var osRaw = "ubuntu"
        var cpus: Int?
        var ramGB: Int?
        var ramMB: Int?
        var disk: Int?
        var busRaw: String?
        var engineRaw: String?
        var isoPath: String?
        var importDisk: String?

        var i = 0
        while i < args.count {
            let flag = args[i]
            switch flag {
            case "--name":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                name = args[i + 1]; i += 2
            case "--os":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                osRaw = args[i + 1]; i += 2
            case "--cpus":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                cpus = Int(args[i + 1]); i += 2
            case "--ram":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                ramGB = Int(args[i + 1]); i += 2
            case "--ram-mb":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                ramMB = Int(args[i + 1]); i += 2
            case "--disk":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                disk = Int(args[i + 1]); i += 2
            case "--bus":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                busRaw = args[i + 1]; i += 2
            case "--engine":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                engineRaw = args[i + 1]; i += 2
            case "--iso":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                isoPath = args[i + 1]; i += 2
            case "--import-disk":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                importDisk = args[i + 1]; i += 2
            default:
                throw CLIError.invalidArgument("Unknown option: \(flag)")
            }
        }

        guard let vmName = name, !vmName.isEmpty else {
            throw CLIError.missingArgument("--name")
        }
        guard let osFamily = OSFamily(rawValue: osRaw) else {
            throw CLIError.invalidArgument("Invalid --os '\(osRaw)'. Valid: \(OSFamily.allCases.map(\.rawValue).joined(separator: ", "))")
        }

        let bus: StorageBus? = try busRaw.map { raw in
            guard let parsed = StorageBus(rawValue: raw.lowercased()) else {
                throw CLIError.invalidArgument("Invalid --bus '\(raw)'. Valid: nvme, virtio, sata")
            }
            return parsed
        }
        let engine: HypervisorEngine = try engineRaw.map { raw in
            guard let parsed = HypervisorEngine(rawValue: raw.lowercased()) else {
                throw CLIError.invalidArgument("Invalid --engine '\(raw)'. Valid: auto, avf, qemu")
            }
            return parsed
        } ?? .automatic

        let config = VMConfig(
            name: vmName,
            osFamily: osFamily,
            cpuCount: cpus,
            memoryMB: ramMB,
            memoryGB: ramGB,
            diskSizeGB: disk,
            storageBus: bus,
            hypervisorEngine: engine,
            isoPath: isoPath
        )

        let importURL = importDisk.map { URL(fileURLWithPath: $0) }
        let record = try store.createVM(config: config, importDiskURL: importURL)
        print("Created VM '\(record.config.name)' (\(record.id.uuidString))")
        print("  Bundle: \(record.bundleURL.path)")
        print("  Specs : \(record.config.cpuCount) vCPU, \(record.config.memoryMB) MB RAM, \(record.config.diskSizeGB) GB (\(record.config.storageBus.rawValue.uppercased()))")
    }

    private static func runSet(args: [String], store: VMBundleStore) throws {
        guard let target = args.first else {
            throw CLIError.missingArgument("<vm-name-or-id>")
        }
        let record = try store.findVM(identifier: target)
        var config = record.config
        let previous = config

        var i = 1
        while i < args.count {
            let flag = args[i]
            func nextVal() throws -> String {
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                i += 2
                return args[i - 1]
            }

            switch flag {
            case "--name":
                config.name = try nextVal()
            case "--os":
                let raw = try nextVal()
                guard let parsed = OSFamily(rawValue: raw) else {
                    throw CLIError.invalidArgument("Invalid --os '\(raw)'")
                }
                config.osFamily = parsed
            case "--cpus":
                guard let v = Int(try nextVal()), v >= 1 else { throw CLIError.invalidArgument("Invalid --cpus value") }
                config.cpuCount = v
            case "--ram":
                guard let gb = Int(try nextVal()), gb >= 1 else { throw CLIError.invalidArgument("Invalid --ram value") }
                config.memoryMB = gb * 1024
            case "--ram-mb":
                guard let mb = Int(try nextVal()), mb >= 512 else { throw CLIError.invalidArgument("Invalid --ram-mb value (min 512)") }
                config.memoryMB = mb
            case "--bus":
                let raw = try nextVal().lowercased()
                guard let bus = StorageBus(rawValue: raw) else { throw CLIError.invalidArgument("Invalid --bus '\(raw)'") }
                config.storageBus = bus
            case "--engine":
                let raw = try nextVal().lowercased()
                guard let engine = HypervisorEngine(rawValue: raw) else { throw CLIError.invalidArgument("Invalid --engine '\(raw)' (auto|avf|qemu)") }
                config.hypervisorEngine = engine
            case "--boot-order":
                let raw = try nextVal().lowercased()
                guard let order = BootOrderPriority(rawValue: raw) else { throw CLIError.invalidArgument("Invalid --boot-order '\(raw)' (disk|cd|uefi)") }
                config.bootOrder = order
            case "--add-port":
                let raw = try nextVal()
                let rule = try parsePortForward(raw)
                config.portForwards.append(rule)
            case "--clear-ports":
                config.portForwards.removeAll()
                i += 1
            case "--cache":
                let raw = try nextVal().lowercased()
                guard let cache = DiskCacheMode(rawValue: raw) else { throw CLIError.invalidArgument("Invalid --cache '\(raw)'") }
                config.diskCacheMode = cache
            case "--sync":
                let raw = try nextVal().lowercased()
                guard let sync = DiskSyncMode(rawValue: raw) else { throw CLIError.invalidArgument("Invalid --sync '\(raw)'") }
                config.diskSyncMode = sync
            case "--iso":
                let val = try nextVal()
                config.isoPath = (val == "none" || val.isEmpty) ? nil : val
            case "--drivers-iso":
                let val = try nextVal()
                config.additionalISOPath = (val == "none" || val.isEmpty) ? nil : val
            case "--unattended-iso":
                let val = try nextVal()
                config.unattendedISOPath = (val == "none" || val.isEmpty) ? nil : val
            case "--net":
                let val = try nextVal()
                if val == "nat" {
                    config.networkMode = .nat
                } else if val == "none" {
                    config.networkMode = .none
                } else if val.hasPrefix("bridged") {
                    let parts = val.split(separator: ":", maxSplits: 1)
                    config.networkMode = .bridged(interfaceIdentifier: parts.count > 1 ? String(parts[1]) : nil)
                } else {
                    throw CLIError.invalidArgument("Invalid --net '\(val)'")
                }
            case "--mac":
                let val = try nextVal()
                config.macAddress = (val == "random") ? VMConfig.generateLocallyAdministeredMAC() : val
            case "--display":
                let val = try nextVal()
                let parts = val.lowercased().split(separator: "x")
                guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else {
                    throw CLIError.invalidArgument("Invalid --display '\(val)'. Expected WxH (e.g. 2560x1600)")
                }
                config.display.width = w
                config.display.height = h
            case "--ppi":
                guard let ppi = Int(try nextVal()) else { throw CLIError.invalidArgument("Invalid --ppi") }
                config.display.pixelsPerInch = ppi
            case "--auto-resize":
                config.display.autoResize = try parseBool(try nextVal(), flag: flag)
            case "--audio-out":
                config.enableAudioOutput = try parseBool(try nextVal(), flag: flag)
            case "--audio-in":
                config.enableAudioInput = try parseBool(try nextVal(), flag: flag)
            case "--usb":
                config.enableUSBController = try parseBool(try nextVal(), flag: flag)
            case "--balloon":
                config.enableMemoryBalloon = try parseBool(try nextVal(), flag: flag)
            case "--clipboard":
                config.enableClipboardSharing = try parseBool(try nextVal(), flag: flag)
            case "--rosetta":
                config.enableRosetta = try parseBool(try nextVal(), flag: flag)
            case "--nested":
                config.enableNestedVirtualization = try parseBool(try nextVal(), flag: flag)
            case "--serial":
                config.enableSerialConsole = try parseBool(try nextVal(), flag: flag)
            case "--tpm":
                config.enableTPM2 = try parseBool(try nextVal(), flag: flag)
            case "--gpu":
                let raw = try nextVal().lowercased()
                guard let gpu = GPUAccelerationMode(rawValue: raw) else {
                    throw CLIError.invalidArgument("Invalid --gpu '\(raw)' (auto-3d|virtio-3d|virtio-2d|apple-metal)")
                }
                config.gpuAccelerationMode = gpu
            case "--add-disk":
                let val = try nextVal()
                let parts = val.split(separator: ":", maxSplits: 1)
                guard let gb = Int(parts[0]), gb >= 1 else {
                    throw CLIError.invalidArgument("Invalid --add-disk '\(val)'. Use <sizeGB>[:nvme|virtio]")
                }
                let bus: StorageBus = parts.count > 1 ? (StorageBus(rawValue: String(parts[1]).lowercased()) ?? .virtio) : .virtio
                config.additionalDisks.append(ExtraDiskConfig(name: "Data Disk \(config.additionalDisks.count + 1)", sizeGB: gb, storageBus: bus))
            case "--reset-nvram":
                store.clearEFINVRAM(in: record.bundleURL)
                i += 1
            case "--pin":
                config.isPinned = try parseBool(try nextVal(), flag: flag)
            case "--project":
                let val = try nextVal()
                if val.lowercased() == "none" || val.isEmpty {
                    config.projectID = nil
                } else {
                    let prefs = store.loadPreferences()
                    if let uid = UUID(uuidString: val) {
                        config.projectID = uid
                    } else if let match = prefs.projects.first(where: { $0.name.caseInsensitiveCompare(val) == .orderedSame }) {
                        config.projectID = match.id
                    } else {
                        throw CLIError.invalidArgument("Project '\(val)' not found in preferences.json")
                    }
                }
            default:
                throw CLIError.invalidArgument("Unknown option: \(flag)")
            }
        }

        if record.hasSavedState && config.requiresColdBootWhenChanged(from: previous) {
            store.clearSavedState(in: record.bundleURL)
        }
        try store.saveConfig(config, in: record.bundleURL)
        let updated = try store.reloadRecord(at: record.bundleURL)
        print("Updated '\(updated.config.name)': \(updated.config.cpuCount) vCPU, \(updated.config.memoryMB) MB RAM, \(updated.config.display.width)x\(updated.config.display.height), bus=\(updated.config.storageBus.rawValue), extraDisks=\(updated.config.additionalDisks.count)")
    }

    private static func runImport(args: [String], store: VMBundleStore) throws {
        guard let sourcePath = args.first else {
            throw CLIError.missingArgument("<source-path>")
        }
        var name: String?
        var osFamily: OSFamily?
        var cpus: Int?
        var ramMB: Int?
        var bus: StorageBus?
        var engine: HypervisorEngine?
        var display: DisplayConfig?

        var i = 1
        while i < args.count {
            let flag = args[i]
            switch flag {
            case "--name":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                name = args[i + 1]; i += 2
            case "--os":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                osFamily = OSFamily(rawValue: args[i + 1]); i += 2
            case "--cpus":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                cpus = Int(args[i + 1]); i += 2
            case "--ram-mb":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                ramMB = Int(args[i + 1]); i += 2
            case "--bus":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                bus = StorageBus(rawValue: args[i + 1].lowercased()); i += 2
            case "--engine":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                engine = HypervisorEngine(rawValue: args[i + 1].lowercased()); i += 2
            case "--display":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                let parts = args[i + 1].lowercased().split(separator: "x")
                guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else {
                    throw CLIError.invalidArgument("Invalid --display '\(args[i + 1])'")
                }
                display = DisplayConfig(width: w, height: h)
                i += 2
            default:
                throw CLIError.invalidArgument("Unknown option: \(flag)")
            }
        }

        let record = try VMImportEngine.importVM(
            from: URL(fileURLWithPath: sourcePath),
            customName: name,
            customOS: osFamily,
            customCPUs: cpus,
            customMemoryMB: ramMB,
            customBus: bus,
            customEngine: engine,
            customDisplay: display,
            store: store
        ) { _, msg in
            print("  \(msg)")
        }
        print("Imported '\(record.config.name)' (\(record.id.uuidString)) from \(record.config.importedFromProvider ?? "Unknown")")
        print("  Bundle: \(record.bundleURL.path)")
        print("  Specs : \(record.config.cpuCount) vCPU, \(record.config.memoryMB) MB RAM, \(record.config.diskSizeGB) GB \(record.config.storageBus.rawValue.uppercased())")
    }

    @MainActor
    private static func runInstall(args: [String], store: VMBundleStore) async throws {
        guard let osRaw = args.first else {
            throw CLIError.missingArgument("<os>")
        }
        guard let osFamily = OSFamily(rawValue: osRaw) else {
            throw CLIError.invalidArgument("Invalid OS '\(osRaw)'")
        }
        let entry = OSCatalog.entry(for: osFamily)

        var name: String = osFamily.shortName
        var cpus: Int = osFamily.recommendedCPU
        var ramMB: Int = osFamily.recommendedMemoryMB
        var diskGB: Int = osFamily.recommendedDiskGB
        var localISOOverride: String?
        var unattendedEnabled = (osFamily == .windows11 || osFamily == .ubuntuCloud)

        var i = 1
        while i < args.count {
            let flag = args[i]
            switch flag {
            case "--name":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                name = args[i + 1]; i += 2
            case "--cpus":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                cpus = Int(args[i + 1]) ?? cpus; i += 2
            case "--ram-mb":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                ramMB = Int(args[i + 1]) ?? ramMB; i += 2
            case "--disk":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                diskGB = Int(args[i + 1]) ?? diskGB; i += 2
            case "--iso":
                guard i + 1 < args.count else { throw CLIError.missingArgument(flag) }
                localISOOverride = args[i + 1]; i += 2
            case "--unattended":
                unattendedEnabled = true; i += 1
            case "--no-unattended":
                unattendedEnabled = false; i += 1
            default:
                throw CLIError.invalidArgument("Unknown option: \(flag)")
            }
        }

        let mediaURL: URL
        if let override = localISOOverride {
            mediaURL = URL(fileURLWithPath: override)
            guard FileManager.default.fileExists(atPath: mediaURL.path) else {
                throw CLIError.invalidArgument("Local media not found: \(override)")
            }
        } else {
            print("Downloading \(entry.title) into \(store.imagesDirectory.path)...")
            let mgr = ImageDownloadManager()
            mediaURL = try await mgr.downloadImage(for: entry, into: store.imagesDirectory)
        }

        let record: VMRecord
        if osFamily == .ubuntuCloud {
            let cfg = VMConfig(
                name: name,
                osFamily: .ubuntuCloud,
                cpuCount: cpus,
                memoryMB: ramMB,
                diskSizeGB: diskGB,
                storageBus: .virtio,
                unattended: UnattendedConfig(enabled: unattendedEnabled, hostname: "ubuntu-akron")
            )
            record = try store.createVM(config: cfg, importDiskURL: mediaURL)
            if unattendedEnabled {
                let seedURL = VMBundleStore.unattendedISOURL(in: record.bundleURL)
                try UnattendedProvisioner.generateCloudInitSeedISO(config: cfg.unattended, instanceID: record.id.uuidString, destinationISO: seedURL)
                var updated = record.config
                updated.unattendedISOPath = seedURL.path
                try store.saveConfig(updated, in: record.bundleURL)
            }
        } else if osFamily == .windows11 {
            var bootISO = mediaURL
            if unattendedEnabled {
                let npURL = store.imagesDirectory.appendingPathComponent("Win11_ARM64-noprompt.iso")
                print("Preparing APFS CoW no-prompt Windows 11 ISO...")
                bootISO = try UnattendedProvisioner.prepareNoPromptWindows11ISO(sourceISO: mediaURL, outputISO: npURL)
            }
            let cfg = VMConfig(
                name: name,
                osFamily: .windows11,
                cpuCount: cpus,
                memoryMB: ramMB,
                diskSizeGB: diskGB,
                storageBus: .nvme,
                isoPath: bootISO.path,
                unattended: UnattendedConfig(enabled: unattendedEnabled, hostname: "win11-akron", bypassWindows11Checks: true)
            )
            let created = try store.createVM(config: cfg)
            var updated = created.config
            if unattendedEnabled {
                let seedURL = VMBundleStore.unattendedISOURL(in: created.bundleURL)
                try UnattendedProvisioner.generateWindows11UnattendedISO(config: cfg.unattended, destinationISO: seedURL)
                updated.unattendedISOPath = seedURL.path
            }
            let toolsISO = store.imagesDirectory.appendingPathComponent("akron-guest-tools.iso")
            let existingSize = (try? FileManager.default.attributesOfItem(atPath: toolsISO.path)[.size] as? Int64) ?? 0
            if !FileManager.default.fileExists(atPath: toolsISO.path) || existingSize > 15_000_000 {
                print("Downloading Windows 11 ARM64 VirtIO drivers (~3.2 MB) -> \(toolsISO.lastPathComponent)...")
                _ = try UnattendedProvisioner.fetchAndBuildWindows11ARM64GuestToolsISO(destinationISO: toolsISO)
            }
            updated.additionalISOPath = toolsISO.path
            if updated != created.config {
                try store.saveConfig(updated, in: created.bundleURL)
            }
            record = try store.reloadRecord(at: created.bundleURL)
        } else {
            let cfg = VMConfig(
                name: name,
                osFamily: osFamily,
                cpuCount: cpus,
                memoryMB: ramMB,
                diskSizeGB: diskGB,
                storageBus: osFamily.defaultStorageBus,
                isoPath: mediaURL.path
            )
            record = try store.createVM(config: cfg)
        }

        _ = try VMConfigurationBuilder.build(config: record.config, bundleURL: record.bundleURL, validate: true)
        print("INSTALLED & VALIDATED: '\(record.config.name)' (\(record.id.uuidString))")
        print("  Bundle: \(record.bundleURL.path)")
        print("  ISO   : \(record.config.isoPath ?? "Preinstalled Disk")")
        print("  Seed  : \(record.config.unattendedISOPath ?? "None")")
    }

    private static func runClone(args: [String], store: VMBundleStore) throws {
        guard args.count >= 2 else {
            throw CLIError.invalidArgument("Usage: akronctl clone <source-vm> <new-name>")
        }
        let src = try store.findVM(identifier: args[0])
        let cloned = try store.cloneVM(from: src, newName: args[1])
        print("Cloned '\(src.config.name)' -> '\(cloned.config.name)' (\(cloned.id.uuidString))")
    }

    @MainActor
    private static func runBoot(args: [String], store: VMBundleStore) async throws {
        guard let target = args.first else {
            throw CLIError.missingArgument("<vm-name-or-id>")
        }
        var durationSeconds = 20
        var screenshotPath: String?
        var suspendAtEnd = false
        var i = 1
        while i < args.count {
            if args[i] == "--duration", i + 1 < args.count, let d = Int(args[i + 1]) {
                durationSeconds = max(3, d)
                i += 2
            } else if args[i] == "--screenshot", i + 1 < args.count {
                screenshotPath = args[i + 1]
                i += 2
            } else if args[i] == "--suspend-at-end" {
                suspendAtEnd = true
                i += 1
            } else {
                throw CLIError.invalidArgument("Unknown option: \(args[i])")
            }
        }

        let record = try store.findVM(identifier: target)
        let controller = VMController(record: record, store: store)
        print("Booting '\(record.config.name)' (\(record.config.cpuCount) vCPU, \(record.config.memoryMB) MB RAM, \(record.config.storageBus.rawValue.uppercased()), engine=\(record.config.resolvedHypervisorEngine.shortLabel)) for \(durationSeconds)s...")
        controller.start()

        let logURL = VMBundleStore.consoleLogURL(in: record.bundleURL)
        var lastLogOffset = 0
        var reachedRunning = false
        let startTime = Date()

        bootLoop: while Date().timeIntervalSince(startTime) < Double(durationSeconds) {
            try await Task.sleep(nanoseconds: 250_000_000)

            switch controller.runtimeState {
            case .running:
                if !reachedRunning {
                    reachedRunning = true
                    print("STATE: Running")
                }
            case .error(let msg):
                fputs("VM stopped with error: \(msg)\n", stderr)
                exit(1)
            case .stopped:
                if Date().timeIntervalSince(startTime) > 1.0 && reachedRunning {
                    print("STATE: Guest halted cleanly")
                    break bootLoop
                }
            default:
                break
            }

            if let data = try? Data(contentsOf: logURL), data.count > lastLogOffset {
                let slice = data.subdata(in: lastLogOffset..<data.count)
                lastLogOffset = data.count
                let text = String(decoding: slice, as: UTF8.self)
                if !text.isEmpty {
                    print(text, terminator: "")
                    fflush(stdout)
                }
            }
        }

        if let screenshotPath, controller.runtimeState.isActive {
            do {
                try controller.captureScreenshot(to: URL(fileURLWithPath: screenshotPath))
                print("SCREENSHOT: \(screenshotPath)")
            } catch {
                fputs("Warning: Failed to capture screenshot: \(error.localizedDescription)\n", stderr)
            }
        }

        if suspendAtEnd && controller.runtimeState.isActive {
            controller.suspend()
            for _ in 0..<720 {
                if controller.runtimeState == .suspended {
                    print("STATE: Suspended")
                    break
                }
                if let err = controller.lastErrorMessage {
                    fputs("VM suspend failed: \(err)\n", stderr)
                    exit(1)
                }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            if controller.runtimeState != .suspended {
                fputs("VM suspend timed out.\n", stderr)
                exit(1)
            }
        } else if controller.runtimeState.isActive {
            controller.requestGracefulStop()
            for _ in 0..<40 {
                if !controller.runtimeState.isActive { break }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            if controller.runtimeState.isActive {
                controller.forceStop()
                for _ in 0..<40 {
                    if !controller.runtimeState.isActive { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        }

        let efiSize = (try? FileManager.default.attributesOfItem(atPath: VMBundleStore.efiNVRAMURL(in: record.bundleURL).path)[.size] as? UInt64) ?? 0
        let qemuEFISize = (try? FileManager.default.attributesOfItem(atPath: VMBundleStore.qemuEFIVarsURL(in: record.bundleURL).path)[.size] as? UInt64) ?? 0
        let refreshed = try store.reloadRecord(at: record.bundleURL)
        print("\nBOOT SUMMARY: reachedRunning=\(reachedRunning), efiNVRAMBytes=\(efiSize), qemuEFIVarsBytes=\(qemuEFISize), allocatedDiskBytes=\(refreshed.actualDiskBytes), consoleLogBytes=\(lastLogOffset)")
        if !reachedRunning {
            exit(1)
        }
    }

    private static func runInfo(args: [String], store: VMBundleStore) throws {
        guard let target = args.first else { throw CLIError.missingArgument("<vm-name-or-id>") }
        let record = try store.findVM(identifier: target)
        let c = record.config
        print("Name        : \(c.name)")
        print("UUID        : \(c.id.uuidString)")
        print("OS Family   : \(c.osFamily.displayName)")
        print("Bundle      : \(record.bundleURL.path)")
        print("CPUs / RAM  : \(c.cpuCount) vCPU / \(c.memoryMB) MB (\(c.formattedMemory))")
        print("Disk        : \(c.diskSizeGB) GB (\(c.storageBus.rawValue.uppercased()), cache=\(c.diskCacheMode.rawValue), sync=\(c.diskSyncMode.rawValue), \(record.actualDiskBytes) bytes allocated)")
        print("Engine      : \(c.hypervisorEngine.displayName) -> \(c.resolvedHypervisorEngine.shortLabel)")
        print("Boot Order  : \(c.bootOrder.displayName)")
        print("Port Rules  : \(c.portForwards.isEmpty ? "None" : c.portForwards.map { "\($0.name)(\($0.proto):\($0.hostPort)->\($0.guestPort))" }.joined(separator: ", "))")
        print("Extra Disks : \(c.additionalDisks.count)")
        print("Display     : \(c.display.width)x\(c.display.height) @ \(c.display.pixelsPerInch) PPI (autoResize=\(c.display.autoResize))")
        print("Network     : \(c.networkMode.displayName) (MAC \(c.macAddress))")
        print("ISO         : \(c.isoPath ?? "None")")
        print("Seed ISO    : \(c.unattendedISOPath ?? "None")")
        print("Drivers ISO : \(c.additionalISOPath ?? "None")")
        print("Audio       : out=\(c.enableAudioOutput), in=\(c.enableAudioInput)")
        print("Clipboard   : \(c.enableClipboardSharing ? "Enabled" : "Disabled")")
        print("Rosetta 2   : \(c.enableRosetta ? "Enabled" : "Disabled")")
        print("TPM 2.0     : \(c.enableTPM2 ? "Enabled (swtpm)" : "Disabled")")
        print("3D GPU Mode : \(c.gpuAccelerationMode.displayName)")
        print("USB / Serial: usb=\(c.enableUSBController) (passthrough=\(c.usbPassthroughDevices.count)), serial=\(c.enableSerialConsole), balloon=\(c.enableMemoryBalloon)")
        print("Provider    : \(c.importedFromProvider ?? "Native Akron")")
        print("Saved State : \(record.hasSavedState ? "Present" : "None")")
        print("Snapshots   : \(c.snapshots.count)")
    }

    private static func runValidate(args: [String], store: VMBundleStore) throws {
        guard let target = args.first else { throw CLIError.missingArgument("<vm-name-or-id>") }
        let record = try store.findVM(identifier: target)
        if record.config.resolvedHypervisorEngine == .qemuHVF {
            try QEMUHVFBackend.validateConfiguration(config: record.config, bundleURL: record.bundleURL)
            let qemu = try QEMUHVFBackend.locateQEMUBinary()
            let fw = try QEMUHVFBackend.locateFirmware()
            print("VALIDATED: '\(record.config.name)' passed QEMU + Apple Hypervisor.framework (HVF) validation")
            print("  Engine  : \(qemu.path) (-accel hvf)")
            print("  Firmware: \(fw.code.path)")
            print("  Bus/RAM : \(record.config.storageBus.rawValue.uppercased()) / \(record.config.memoryMB) MB")
            return
        }
        let vzConfig = try VMConfigurationBuilder.build(config: record.config, bundleURL: record.bundleURL)
        var saveRestoreStatus = "Unsupported"
        do {
            try vzConfig.validateSaveRestoreSupport()
            saveRestoreStatus = "Supported"
        } catch {
            saveRestoreStatus = "Unsupported (\(error.localizedDescription))"
        }
        print("VALIDATED: '\(record.config.name)' passed VZVirtualMachineConfiguration.validate()")
        print("  CPU Count      : \(vzConfig.cpuCount)")
        print("  Memory Bytes   : \(vzConfig.memorySize)")
        print("  Storage Devices: \(vzConfig.storageDevices.count)")
        print("  Network Devices: \(vzConfig.networkDevices.count)")
        if #available(macOS 15.0, *) {
            print("  USB Controllers: \(vzConfig.usbControllers.count)")
        }
        print("  Save/Restore   : \(saveRestoreStatus)")
    }

    private static func runPrepareWin11Boot(args: [String], store: VMBundleStore) throws {
        guard let target = args.first else { throw CLIError.missingArgument("<vm-name-or-id>") }
        let record = try store.findVM(identifier: target)
        let diskURL = VMBundleStore.diskURL(in: record.bundleURL)
        let changed = try WindowsGuestMigrator.prepareImportedWindowsDiskForNVMe(rawDiskURL: diskURL)
        if changed {
            print("MIGRATED: Enabled inbox stornvme.sys (StartOverride\\0=0) and disabled prl_strg filter on '\(record.config.name)'.")
        } else {
            print("UNCHANGED: '\(record.config.name)' SYSTEM registry hive is already configured for NVMe boot.")
        }
    }

    private static func runSnapshot(args: [String], store: VMBundleStore) throws {
        guard args.count >= 2 else {
            throw CLIError.invalidArgument("Usage: akronctl snapshot <create|list|restore|delete> <vm> [snapshot-name-or-id]")
        }
        let action = args[0]
        let vmRef = args[1]
        let record = try store.findVM(identifier: vmRef)

        switch action {
        case "list":
            if record.config.snapshots.isEmpty {
                print("No snapshots for '\(record.config.name)'.")
            } else {
                for snap in record.config.snapshots {
                    print("\(snap.id.uuidString)  \(snap.name)  (\(snap.createdAt))")
                }
            }
        case "create":
            let snapName = args.count > 2 ? args[2] : "Snapshot \(record.config.snapshots.count + 1)"
            let updated = try store.createSnapshot(bundleURL: record.bundleURL, name: snapName)
            print("Created snapshot '\(snapName)' (total: \(updated.config.snapshots.count))")
        case "restore":
            guard args.count > 2 else { throw CLIError.missingArgument("<snapshot-name-or-id>") }
            let snap = try resolveSnapshot(args[2], in: record)
            _ = try store.restoreSnapshot(bundleURL: record.bundleURL, snapshotID: snap.id)
            print("Restored snapshot '\(snap.name)' (\(snap.id.uuidString))")
        case "delete":
            guard args.count > 2 else { throw CLIError.missingArgument("<snapshot-name-or-id>") }
            let snap = try resolveSnapshot(args[2], in: record)
            _ = try store.deleteSnapshot(bundleURL: record.bundleURL, snapshotID: snap.id)
            print("Deleted snapshot '\(snap.name)' (\(snap.id.uuidString))")
        default:
            throw CLIError.invalidArgument("Unknown snapshot action '\(action)'.")
        }
    }

    private static func runResize(args: [String], store: VMBundleStore) throws {
        guard args.count >= 2, let newGB = Int(args[1]) else {
            throw CLIError.invalidArgument("Usage: akronctl resize <vm> <new-size-gb>")
        }
        let record = try store.findVM(identifier: args[0])
        let updated = try store.resizeDisk(bundleURL: record.bundleURL, newSizeGB: newGB)
        print("Resized '\(updated.config.name)' virtual disk to \(updated.config.diskSizeGB) GB.")
    }

    private static func runDelete(args: [String], store: VMBundleStore) throws {
        guard let target = args.first else { throw CLIError.missingArgument("<vm-name-or-id>") }
        let record = try store.findVM(identifier: target)
        try store.deleteVM(at: record.bundleURL)
        print("Deleted '\(record.config.name)' (\(record.bundleURL.lastPathComponent)).")
    }

    private static func resolveSnapshot(_ ref: String, in record: VMRecord) throws -> VMSnapshot {
        if let uuid = UUID(uuidString: ref),
           let match = record.config.snapshots.first(where: { $0.id == uuid }) {
            return match
        }
        if let match = record.config.snapshots.first(where: { $0.name.caseInsensitiveCompare(ref) == .orderedSame }) {
            return match
        }
        throw VMBundleError.snapshotNotFound(ref)
    }

    private static func parsePortForward(_ raw: String) throws -> PortForwardRule {
        let parts = raw.split(separator: ":").map(String.init)
        if parts.count == 3, let hp = Int(parts[1]), let gp = Int(parts[2]) {
            return PortForwardRule(name: "Port \(hp)", proto: parts[0], hostPort: hp, guestPort: gp)
        }
        if parts.count == 4, let hp = Int(parts[2]), let gp = Int(parts[3]) {
            return PortForwardRule(name: parts[0], proto: parts[1], hostPort: hp, guestPort: gp)
        }
        throw CLIError.invalidArgument("Invalid --add-port '\(raw)'. Expected [name:]tcp|udp:hostPort:guestPort")
    }

    private static func parseBool(_ raw: String, flag: String) throws -> Bool {
        switch raw.lowercased() {
        case "on", "true", "yes", "1": return true
        case "off", "false", "no", "0": return false
        default: throw CLIError.invalidArgument("Invalid boolean '\(raw)' for \(flag) (use on|off)")
        }
    }

    @MainActor
    private static func runUpdate(args: [String], store: VMBundleStore) async throws {
        let shouldApply = args.contains("--apply")
        let prefs = store.loadPreferences()
        let mgr = AutoUpdateManager()
        print("Current version: v\(mgr.currentVersionString) • Checking GitHub Releases (\(prefs.githubReleaseRepo))...")
        await mgr.checkForUpdates(repo: prefs.githubReleaseRepo)
        switch mgr.state {
        case .upToDate(let current):
            print("Akron Desktop v\(current) is up to date.")
        case .updateAvailable(let info):
            print("Update available: \(info.title) (\(info.tagName))")
            if let url = info.downloadURL {
                print("Download URL: \(url.absoluteString)")
            }
            if let sha = info.expectedSHA256 {
                print("SHA-256: \(sha)")
            }
            if shouldApply {
                print("Downloading and verifying release archive...")
                await mgr.downloadAndStageUpdate(info)
                switch mgr.state {
                case .readyToInstall(let stagedURL, let readyInfo):
                    let targetApp = URL(fileURLWithPath: "/Applications/Akron Desktop.app")
                    if stagedURL.pathExtension == "app" {
                        try AutoUpdateManager.installStagedApp(stagedURL, into: targetApp)
                        print("Updated /Applications/Akron Desktop.app to v\(readyInfo.version) (SHA-256 + codesign verified).")
                    } else {
                        print("Downloaded update package to: \(stagedURL.path)")
                    }
                case .error(let errMsg):
                    throw CLIError.invalidArgument(errMsg)
                default:
                    break
                }
            }
        case .error(let msg):
            print("Update check notice: \(msg)")
        default:
            break
        }
    }

    /// Builds `akron-guest-tools.iso` with the current Windows agent. Writes to a temp file and renames
    /// it into place so a VM that has the old ISO open keeps reading a consistent image.
    private static func runGuestTools(args: [String], store: VMBundleStore) throws {
        var rebuild = false
        var outPath: String?
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--rebuild": rebuild = true
            case "--out":
                i += 1
                guard i < args.count else { throw CLIError.invalidArgument("--out needs a path") }
                outPath = args[i]
            default:
                throw CLIError.invalidArgument("Unknown guest-tools option: \(args[i])")
            }
            i += 1
        }
        let dest = outPath.map { URL(fileURLWithPath: $0) }
            ?? store.imagesDirectory.appendingPathComponent("akron-guest-tools.iso")
        let current = (try? Data(contentsOf: dest, options: .mappedIfSafe))?
            .range(of: Data("$AkronAgentVersion = '\(CoherenceProtocol.currentGuestAgentVersion)'".utf8)) != nil
        if current && !rebuild {
            print("\(dest.path) already has agent v\(CoherenceProtocol.currentGuestAgentVersion)")
            return
        }
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).\(UUID().uuidString).tmp.iso")
        print("Building Windows ARM64 Guest Tools (agent v\(CoherenceProtocol.currentGuestAgentVersion))...")
        _ = try UnattendedProvisioner.fetchAndBuildWindows11ARM64GuestToolsISO(destinationISO: tmp)
        if rename(tmp.path, dest.path) != 0 {
            try? FileManager.default.removeItem(at: tmp)
            throw CLIError.invalidArgument("Could not move the new ISO into place at \(dest.path)")
        }
        print(dest.path)
    }

    private static func runUSBList() {
        let devices = USBDeviceManager.listConnectedDevices()
        if devices.isEmpty {
            print("No external physical USB devices detected.")
            return
        }
        print("Connected Host USB Devices (\(devices.count)):")
        for d in devices {
            print("  \(d.vidPidHex)  \(d.displayTitle)\(d.speed.map { " [\($0)]" } ?? "")")
        }
    }

    private static func runServeMacFiles(args: [String], store: VMBundleStore) throws {
        var port: UInt16 = 29545
        var watchPID: Int32?
        var vmIdentifier: String?
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--port":
                if i + 1 < args.count, let parsed = UInt16(args[i + 1]) {
                    port = parsed
                    i += 2
                } else {
                    throw CLIError.invalidArgument("--port requires a TCP port (1-65535)")
                }
            case "--watch-pid":
                if i + 1 < args.count, let parsed = Int32(args[i + 1]), parsed > 0 {
                    watchPID = parsed
                    i += 2
                } else {
                    throw CLIError.invalidArgument("--watch-pid requires a positive process ID")
                }
            case "--vm":
                if i + 1 < args.count {
                    vmIdentifier = args[i + 1]
                    i += 2
                } else {
                    throw CLIError.invalidArgument("--vm requires a VM name or UUID")
                }
            default:
                i += 1
            }
        }

        var enableMacFiles = true
        var customShares: [SharedFolderConfig] = []
        if let vmIdentifier, let record = try? store.findVM(identifier: vmIdentifier) {
            enableMacFiles = record.config.enableMacFilesSharing
            customShares = record.config.sharedFolders
        }

        let server = MacSharedFolderServer()
        let boundPort = try server.start(
            preferredPort: port,
            enableMacFiles: enableMacFiles,
            customShares: customShares
        )
        print("Mac Files WebDAV server listening on 127.0.0.1:\(boundPort) (\(server.currentShares().count) shares)")
        fflush(stdout)

        while true {
            if let pid = watchPID, kill(pid, 0) != 0, errno == ESRCH {
                server.stop()
                return
            }
            Thread.sleep(forTimeInterval: 1.0)
        }
    }

    private static func printUsage() {
        print("""
        akronctl — Akron Desktop Virtualization CLI & MCP Server

        Usage:
          akronctl [--store <dir>] <command> [options]

        Commands:
          catalog                              List official ARM64 OS profiles & download URLs (14+ OSes)
          list                                 List all VMs in ~/Akron Desktop/VMs
          create --name <n> --os <os> [opts]   Create a VM
                                               Options: --cpus N --ram GB --ram-mb MB --disk GB --bus nvme|virtio --iso PATH --import-disk PATH
          set <vm> [options]                   Modify CPU, RAM, display, boot-order, port-forwards, --tpm on|off, --gpu MODE, --pin on|off, --project NAME
          import <path> [options]              Import VM/disk from Parallels (.pvm/.hdd), UTM (.utm), VMware (.vmwarevm/.vmdk), VirtualBox (.ova/.ovf/.vbox/.vdi), Hyper-V (.vhdx/.vhd), QEMU (.qcow2), DMG
          install <os> [options]               1-Click download + unattended provision + validate OS
          clone <vm> <new-name>                APFS copy-on-write clone of a VM bundle
          boot <vm> [--duration S] [--screenshot PNG]
          info <vm>                            Show full VM configuration and bundle details
          validate <vm>                        Validate VM configuration
          snapshot <create|list|restore|delete> <vm> [name|id]
          resize <vm> <new-size-gb>            Grow a VM's sparse disk image
          delete <vm>                          Delete a VM bundle
          mcp-serve                            Start built-in MCP JSON-RPC 2.0 server over stdio
          update [--check | --apply]           Check or apply GitHub Releases / Appcast OTA updates
          usb-list                             List physical host USB 3.0 devices available for passthrough
          serve-mac-files [--port P]           Start standalone Mac Files WebDAV host server (127.0.0.1:29545)
          guest-tools [--rebuild] [--out PATH] Build the Windows ARM64 Guest Tools ISO with the current agent (v\(CoherenceProtocol.currentGuestAgentVersion))
        """)
    }
}

enum CLIError: LocalizedError {
    case missingArgument(String)
    case invalidArgument(String)

    var errorDescription: String? {
        switch self {
        case .missingArgument(let arg): return "Missing required argument: \(arg)"
        case .invalidArgument(let msg): return msg
        }
    }
}
