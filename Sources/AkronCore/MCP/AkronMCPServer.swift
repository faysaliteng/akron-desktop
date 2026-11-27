import AppKit
import Foundation

/// Spec-compliant Model Context Protocol (MCP) JSON-RPC 2.0 server over stdio
/// enabling AI agents (Antigravity, Claude Desktop, Cursor, Akron Code) to inspect,
/// provision, boot, screenshot, automate GUI input, and execute guest commands across all VMs.
@MainActor
public final class AkronMCPServer {
    public static let protocolVersion = "2024-11-05"
    private let store: VMBundleStore
    private var liveBackends: [UUID: QEMUHVFBackend] = [:]

    public init(store: VMBundleStore = VMBundleStore()) {
        self.store = store
    }

    // MARK: - Stdio Transport

    public func serveStdio() async {
        let stdinHandle = FileHandle.standardInput
        let stream = AsyncStream<Data> { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var buffer = Data()
                while true {
                    let chunk = stdinHandle.availableData
                    if chunk.isEmpty {
                        if !buffer.isEmpty {
                            continuation.yield(buffer)
                        }
                        continuation.finish()
                        return
                    }
                    buffer.append(chunk)

                    // Drain Content-Length framed messages or newline-delimited JSON messages
                    while true {
                        if let headerStr = String(data: buffer.prefix(64), encoding: .utf8),
                           headerStr.lowercased().hasPrefix("content-length:") {
                            let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
                            let altSep = Data([0x0A, 0x0A])
                            let range = buffer.range(of: sep) ?? buffer.range(of: altSep)
                            guard let sepRange = range else { break }
                            let hdrData = buffer.subdata(in: 0..<sepRange.lowerBound)
                            let hdrText = String(decoding: hdrData, as: UTF8.self)
                            var contentLen = 0
                            for line in hdrText.components(separatedBy: .newlines) {
                                let parts = line.split(separator: ":", maxSplits: 1)
                                if parts.count == 2 && parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                                    contentLen = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
                                }
                            }
                            let bodyStart = sepRange.upperBound
                            guard buffer.count >= bodyStart + contentLen else { break }
                            let payload = buffer.subdata(in: bodyStart..<(bodyStart + contentLen))
                            buffer.removeSubrange(0..<(bodyStart + contentLen))
                            continuation.yield(payload)
                        } else if let nl = buffer.firstIndex(of: 0x0A) {
                            let lineData = buffer.subdata(in: buffer.startIndex..<nl)
                            buffer.removeSubrange(buffer.startIndex...nl)
                            let trimmed = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty, let d = trimmed.data(using: .utf8) {
                                continuation.yield(d)
                            }
                        } else {
                            break
                        }
                    }
                }
            }
        }

        for await messageData in stream {
            if let responseData = await processMessage(messageData) {
                var out = responseData
                out.append(0x0A)
                FileHandle.standardOutput.write(out)
                fflush(stdout)
            }
        }
    }

    // MARK: - JSON-RPC 2.0 Dispatcher

    public func processMessage(_ data: Data) async -> Data? {
        guard let req = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return encodeJSONRPCError(id: NSNull(), code: -32700, message: "Parse error: invalid JSON")
        }

        let id = req["id"]
        guard let method = req["method"] as? String else {
            return encodeJSONRPCError(id: id ?? NSNull(), code: -32600, message: "Invalid Request: missing method")
        }
        let params = (req["params"] as? [String: Any]) ?? [:]

        // Notifications omit `id` and expect no reply
        if id == nil {
            return nil
        }

        let reqID = id!
        do {
            let result: Any
            switch method {
            case "initialize":
                result = [
                    "protocolVersion": Self.protocolVersion,
                    "capabilities": [
                        "tools": ["listChanged": false],
                        "resources": ["subscribe": false, "listChanged": false]
                    ],
                    "serverInfo": [
                        "name": "akron-desktop",
                        "version": AutoUpdateManager.defaultCurrentVersion
                    ]
                ] as [String: Any]

            case "ping":
                result = [String: Any]()

            case "tools/list":
                result = ["tools": Self.toolSchemas()]

            case "tools/call":
                guard let name = params["name"] as? String else {
                    return encodeJSONRPCError(id: reqID, code: -32602, message: "Missing tool name")
                }
                let args = (params["arguments"] as? [String: Any]) ?? [:]
                result = try await callTool(name: name, arguments: args)

            case "resources/list":
                result = try listResourcesPayload()

            case "resources/read":
                guard let uri = params["uri"] as? String else {
                    return encodeJSONRPCError(id: reqID, code: -32602, message: "Missing resource uri")
                }
                result = try readResourcePayload(uri: uri)

            default:
                return encodeJSONRPCError(id: reqID, code: -32601, message: "Method not found: \(method)")
            }

            return encodeJSONRPCResult(id: reqID, result: result)
        } catch {
            return encodeJSONRPCError(id: reqID, code: -32000, message: error.localizedDescription)
        }
    }

    // MARK: - MCP Resources

    private func listResourcesPayload() throws -> [String: Any] {
        var resources: [[String: Any]] = [
            ["uri": "akron://vms", "name": "Virtual Machines", "mimeType": "application/json"],
            ["uri": "akron://catalog", "name": "OS Catalog (14+ ARM64 Profiles)", "mimeType": "application/json"],
            ["uri": "akron://host", "name": "Apple Silicon Host Capabilities", "mimeType": "application/json"]
        ]
        let vms = (try? store.listVMs()) ?? []
        for vm in vms {
            resources.append([
                "uri": "akron://vm/\(vm.id.uuidString)/config",
                "name": "\(vm.config.name) Config",
                "mimeType": "application/json"
            ])
            resources.append([
                "uri": "akron://vm/\(vm.id.uuidString)/console",
                "name": "\(vm.config.name) Serial Console Log",
                "mimeType": "text/plain"
            ])
        }
        return ["resources": resources]
    }

    private func readResourcePayload(uri: String) throws -> [String: Any] {
        if uri == "akron://vms" {
            let list = try vmListItems()
            return ["contents": [["uri": uri, "mimeType": "application/json", "text": jsonString(list)]]]
        }
        if uri == "akron://catalog" {
            let entries: [[String: Any]] = OSCatalog.entries.map { e in
                [
                    "id": e.id,
                    "title": e.title,
                    "category": e.category.rawValue,
                    "version": e.versionLabel,
                    "directDownload": e.isDirectDownload,
                    "recommendedCPU": e.osFamily.recommendedCPU,
                    "recommendedMemoryMB": e.osFamily.recommendedMemoryMB,
                    "recommendedDiskGB": e.osFamily.recommendedDiskGB
                ]
            }
            return ["contents": [["uri": uri, "mimeType": "application/json", "text": jsonString(entries)]]]
        }
        if uri == "akron://host" {
            let host = HostCapabilities.current()
            let caps = QEMUHVFBackend.probeCapabilities()
            let dict: [String: Any] = [
                "cpuCount": host.cpuCount,
                "memoryGB": host.memoryGB,
                "rosettaInstalled": host.rosettaInstalled,
                "swtpmInstalled": caps.hasSwtpm,
                "virtioGPUGL": caps.hasVirtioGPUGL,
                "usbDevices": USBDeviceManager.listConnectedDevices().map { ["name": $0.displayTitle, "vidPid": $0.vidPidHex] }
            ]
            return ["contents": [["uri": uri, "mimeType": "application/json", "text": jsonString(dict)]]]
        }
        if uri.hasPrefix("akron://vm/") {
            let tail = String(uri.dropFirst("akron://vm/".count))
            let parts = tail.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw VMBundleError.invalidBundle("Invalid VM resource URI: \(uri)") }
            let record = try store.findVM(identifier: parts[0])
            if parts[1] == "console" {
                let logData = (try? Data(contentsOf: VMBundleStore.consoleLogURL(in: record.bundleURL)).suffix(64 * 1024)) ?? Data()
                let text = String(decoding: logData, as: UTF8.self)
                return ["contents": [["uri": uri, "mimeType": "text/plain", "text": text]]]
            } else {
                let cfgData = (try? Data(contentsOf: VMBundleStore.configURL(in: record.bundleURL))) ?? Data()
                let text = String(decoding: cfgData, as: UTF8.self)
                return ["contents": [["uri": uri, "mimeType": "application/json", "text": text]]]
            }
        }
        throw VMBundleError.invalidBundle("Unknown resource URI: \(uri)")
    }

    // MARK: - MCP Tool Implementations

    private func callTool(name: String, arguments: [String: Any]) async throws -> [String: Any] {
        switch name {
        case "vm_list":
            return textToolResult(jsonString(["vms": try vmListItems()]))

        case "vm_inspect":
            let id = try requireString("vm", in: arguments)
            let record = try store.findVM(identifier: id)
            let endpoints = QEMUHVFBackend.loadEndpoints(for: record.id)
            let isLive = QEMUHVFBackend.isQMPAlive(for: record.id)
            let logData = (try? Data(contentsOf: VMBundleStore.consoleLogURL(in: record.bundleURL)).suffix(8192)) ?? Data()
            let dict: [String: Any] = [
                "id": record.id.uuidString,
                "name": record.config.name,
                "os": record.config.osFamily.rawValue,
                "state": isLive ? "running" : (record.hasSavedState ? "suspended" : "stopped"),
                "engine": record.config.resolvedHypervisorEngine.shortLabel,
                "cpus": record.config.cpuCount,
                "memoryMB": record.config.memoryMB,
                "diskSizeGB": record.config.diskSizeGB,
                "actualDiskBytes": record.actualDiskBytes,
                "storageBus": record.config.storageBus.rawValue,
                "enableTPM2": record.config.enableTPM2,
                "gpuMode": record.config.gpuAccelerationMode.rawValue,
                "display": "\(record.config.display.width)x\(record.config.display.height)",
                "portForwards": record.config.portForwards.map { ["name": $0.name, "proto": $0.proto, "hostPort": $0.hostPort, "guestPort": $0.guestPort] },
                "snapshots": record.config.snapshots.map { ["id": $0.id.uuidString, "name": $0.name, "sizeBytes": $0.sizeBytes] },
                "coherenceTCPPort": endpoints?.coherenceTCPPort ?? 0,
                "agentExecTCPPort": endpoints?.agentExecTCPPort ?? 0,
                "consoleTail": String(decoding: logData, as: UTF8.self)
            ]
            return textToolResult(jsonString(dict))

        case "vm_lifecycle":
            let id = try requireString("vm", in: arguments)
            let action = try requireString("action", in: arguments).lowercased()
            let record = try store.findVM(identifier: id)
            return try await handleLifecycle(record: record, action: action)

        case "vm_provision_oneclick":
            let osRaw = (arguments["os"] as? String) ?? "ubuntu"
            guard let os = OSFamily(rawValue: osRaw) else {
                throw VMBundleError.invalidBundle("Unknown OS '\(osRaw)'")
            }
            let name = (arguments["name"] as? String) ?? os.shortName
            let cpus = (arguments["cpus"] as? Int) ?? os.recommendedCPU
            let memMB = (arguments["memory_mb"] as? Int) ?? os.recommendedMemoryMB
            let diskGB = (arguments["disk_gb"] as? Int) ?? os.recommendedDiskGB
            let isoPath = arguments["iso_path"] as? String
            let diskPath = arguments["disk_path"] as? String

            var cfg = VMConfig(
                name: name,
                osFamily: os,
                cpuCount: cpus,
                memoryMB: memMB,
                diskSizeGB: diskGB,
                storageBus: os.defaultStorageBus,
                isoPath: isoPath,
                unattended: UnattendedConfig(enabled: os.isWindows || os == .ubuntuCloud)
            )
            let record = try store.createVM(config: cfg, importDiskURL: diskPath.map { URL(fileURLWithPath: $0) })
            if cfg.unattended.enabled {
                let seedURL = VMBundleStore.unattendedISOURL(in: record.bundleURL)
                if os.isWindows {
                    try? UnattendedProvisioner.generateWindows11UnattendedISO(config: cfg.unattended, destinationISO: seedURL)
                } else {
                    try? UnattendedProvisioner.generateCloudInitSeedISO(config: cfg.unattended, instanceID: record.id.uuidString, destinationISO: seedURL)
                }
                cfg = record.config
                cfg.unattendedISOPath = seedURL.path
                try? store.saveConfig(cfg, in: record.bundleURL)
            }
            return textToolResult(jsonString(["created": true, "id": record.id.uuidString, "name": record.config.name, "bundle": record.bundleURL.path]))

        case "vm_import":
            let src = try requireString("source_path", in: arguments)
            let name = arguments["name"] as? String
            let os = (arguments["os"] as? String).flatMap { OSFamily(rawValue: $0) }
            let record = try VMImportEngine.importVM(
                from: URL(fileURLWithPath: src),
                customName: name,
                customOS: os,
                store: store
            )
            return textToolResult(jsonString(["imported": true, "id": record.id.uuidString, "name": record.config.name, "provider": record.config.importedFromProvider ?? "Imported"]))

        case "vm_configure_hardware":
            let id = try requireString("vm", in: arguments)
            let record = try store.findVM(identifier: id)
            var cfg = record.config
            if let cpus = arguments["cpus"] as? Int { cfg.cpuCount = cpus }
            if let mem = arguments["memory_mb"] as? Int { cfg.memoryMB = mem }
            if let w = arguments["width"] as? Int { cfg.display.width = w }
            if let h = arguments["height"] as? Int { cfg.display.height = h }
            if let tpm = arguments["enable_tpm2"] as? Bool { cfg.enableTPM2 = tpm }
            if let gpuRaw = arguments["gpu_mode"] as? String, let gpu = GPUAccelerationMode(rawValue: gpuRaw) {
                cfg.gpuAccelerationMode = gpu
            }
            if let iso = arguments["iso_path"] as? String {
                cfg.isoPath = iso.isEmpty ? nil : iso
            }
            if let pf = arguments["add_port_forward"] as? [String: Any],
               let hp = pf["host_port"] as? Int,
               let gp = pf["guest_port"] as? Int {
                let pname = (pf["name"] as? String) ?? "Port \(hp)"
                let proto = (pf["proto"] as? String) ?? "tcp"
                cfg.portForwards.append(PortForwardRule(name: pname, proto: proto, hostPort: hp, guestPort: gp))
            }
            if let sf = arguments["add_shared_folder"] as? [String: Any],
               let path = sf["host_path"] as? String {
                let sname = (sf["name"] as? String) ?? URL(fileURLWithPath: path).lastPathComponent
                let ro = (sf["read_only"] as? Bool) ?? false
                cfg.sharedFolders.append(SharedFolderConfig(hostPath: path, name: sname, readOnly: ro))
            }
            try store.saveConfig(cfg, in: record.bundleURL)
            return textToolResult(jsonString(["updated": true, "id": record.id.uuidString, "cpus": cfg.cpuCount, "memoryMB": cfg.memoryMB, "enableTPM2": cfg.enableTPM2, "gpuMode": cfg.gpuAccelerationMode.rawValue]))

        case "vm_snapshot":
            let id = try requireString("vm", in: arguments)
            let action = try requireString("action", in: arguments).lowercased()
            let record = try store.findVM(identifier: id)
            switch action {
            case "list":
                let list = record.config.snapshots.map { ["id": $0.id.uuidString, "name": $0.name, "sizeBytes": $0.sizeBytes, "notes": $0.notes] }
                return textToolResult(jsonString(["snapshots": list]))
            case "create":
                let snapName = (arguments["snapshot_name"] as? String) ?? "MCP Snapshot \(record.config.snapshots.count + 1)"
                let notes = (arguments["notes"] as? String) ?? ""
                let updated = try store.createSnapshot(bundleURL: record.bundleURL, name: snapName, notes: notes)
                return textToolResult(jsonString(["created": true, "count": updated.config.snapshots.count, "snapshotID": updated.config.snapshots.first?.id.uuidString ?? ""]))
            case "restore":
                let snapRef = try requireString("snapshot_name", in: arguments)
                guard let snap = record.config.snapshots.first(where: { $0.id.uuidString.caseInsensitiveCompare(snapRef) == .orderedSame || $0.name.caseInsensitiveCompare(snapRef) == .orderedSame }) else {
                    throw VMBundleError.snapshotNotFound(snapRef)
                }
                _ = try store.restoreSnapshot(bundleURL: record.bundleURL, snapshotID: snap.id)
                return textToolResult(jsonString(["restored": true, "snapshotID": snap.id.uuidString]))
            case "delete":
                let snapRef = try requireString("snapshot_name", in: arguments)
                guard let snap = record.config.snapshots.first(where: { $0.id.uuidString.caseInsensitiveCompare(snapRef) == .orderedSame || $0.name.caseInsensitiveCompare(snapRef) == .orderedSame }) else {
                    throw VMBundleError.snapshotNotFound(snapRef)
                }
                _ = try store.deleteSnapshot(bundleURL: record.bundleURL, snapshotID: snap.id)
                return textToolResult(jsonString(["deleted": true, "snapshotID": snap.id.uuidString]))
            default:
                throw VMBundleError.invalidBundle("Unsupported snapshot action '\(action)'")
            }

        case "vm_exec":
            let id = try requireString("vm", in: arguments)
            let command = try requireString("command", in: arguments)
            let shell = (arguments["shell"] as? String) ?? "powershell"
            let record = try store.findVM(identifier: id)
            guard let endpoints = QEMUHVFBackend.loadEndpoints(for: record.id) else {
                throw QEMUHVFError.socketTimeout("VM '\(record.config.name)' is not running with active agent endpoints.")
            }
            let rpc = CoherenceHostCommand.exec(id: UUID().uuidString, shell: shell, command: command)
            let reply = try sendAgentRPC(command: rpc, endpoints: endpoints, timeoutSeconds: 20.0)
            return textToolResult(jsonString([
                "exitCode": reply.exitCode ?? 0,
                "stdout": reply.stdout ?? "",
                "stderr": reply.stderr ?? "",
                "durationMs": reply.durationMs ?? 0,
                "agentVersion": reply.agentVersion ?? CoherenceProtocol.currentGuestAgentVersion
            ]))

        case "vm_screenshot":
            let id = try requireString("vm", in: arguments)
            let record = try store.findVM(identifier: id)
            let shortID = String(record.id.uuidString.prefix(8)).lowercased()
            let sock = "/tmp/akron-vm-\(shortID)/qmp.sock"
            guard FileManager.default.fileExists(atPath: sock) else {
                throw QEMUHVFError.socketTimeout("VM '\(record.config.name)' QMP socket is not running.")
            }
            let outPath = (arguments["output_path"] as? String) ?? "/tmp/akron-mcp-screen-\(shortID).png"
            let outURL = URL(fileURLWithPath: outPath)
            let pngData = try QEMUHVFBackend.captureStandaloneScreenshot(socketPath: sock, to: outURL)
            let meta = jsonString([
                "path": outURL.path,
                "bytes": pngData.count,
                "width": record.config.display.width,
                "height": record.config.display.height
            ])
            return [
                "content": [
                    ["type": "text", "text": meta],
                    ["type": "image", "data": pngData.base64EncodedString(), "mimeType": "image/png"]
                ]
            ]

        case "vm_gui_input":
            let id = try requireString("vm", in: arguments)
            let action = try requireString("action", in: arguments).lowercased()
            let record = try store.findVM(identifier: id)
            let shortID = String(record.id.uuidString.prefix(8)).lowercased()
            let sock = "/tmp/akron-vm-\(shortID)/qmp.sock"
            let endpoints = QEMUHVFBackend.loadEndpoints(for: record.id)
            let dw = endpoints?.displayWidth ?? record.config.display.width
            let dh = endpoints?.displayHeight ?? record.config.display.height

            switch action {
            case "type_text":
                let text = try requireString("text", in: arguments)
                try QEMUHVFBackend.typeTextQMP(socketPath: sock, text: text)
            case "key_combo":
                let combo = try requireString("keys", in: arguments)
                try QEMUHVFBackend.sendKeyComboQMP(socketPath: sock, combo: combo)
            default:
                let x = (arguments["x"] as? Double) ?? Double((arguments["x"] as? Int) ?? dw / 2)
                let y = (arguments["y"] as? Double) ?? Double((arguments["y"] as? Int) ?? dh / 2)
                let endX = arguments["end_x"] as? Double
                let endY = arguments["end_y"] as? Double
                let delta = (arguments["scroll_delta"] as? Int) ?? 0
                try QEMUHVFBackend.sendPointerAction(
                    socketPath: sock,
                    action: action,
                    x: x,
                    y: y,
                    displayWidth: dw,
                    displayHeight: dh,
                    endX: endX,
                    endY: endY,
                    scrollDelta: delta
                )
            }
            return textToolResult(jsonString(["ok": true, "action": action]))

        case "vm_windows":
            let id = try requireString("vm", in: arguments)
            let action = ((arguments["action"] as? String) ?? "list").lowercased()
            let record = try store.findVM(identifier: id)
            guard let endpoints = QEMUHVFBackend.loadEndpoints(for: record.id) else {
                throw QEMUHVFError.socketTimeout("VM '\(record.config.name)' is not running.")
            }
            switch action {
            case "focus":
                let hwnd = Int64((arguments["hwnd"] as? Int) ?? Int(arguments["hwnd"] as? Int64 ?? 0))
                _ = try? sendAgentCommandFireAndForget(.focusWindow(hwnd: hwnd), endpoints: endpoints)
                return textToolResult(jsonString(["focused": hwnd]))
            case "close":
                let hwnd = Int64((arguments["hwnd"] as? Int) ?? Int(arguments["hwnd"] as? Int64 ?? 0))
                _ = try? sendAgentCommandFireAndForget(.closeWindow(hwnd: hwnd), endpoints: endpoints)
                return textToolResult(jsonString(["closed": hwnd]))
            case "move_resize":
                let hwnd = Int64((arguments["hwnd"] as? Int) ?? Int(arguments["hwnd"] as? Int64 ?? 0))
                let x = (arguments["x"] as? Int) ?? 100
                let y = (arguments["y"] as? Int) ?? 100
                let w = (arguments["width"] as? Int) ?? 900
                let h = (arguments["height"] as? Int) ?? 650
                _ = try? sendAgentCommandFireAndForget(.moveResizeWindow(hwnd: hwnd, x: x, y: y, width: w, height: h), endpoints: endpoints)
                return textToolResult(jsonString(["moved": hwnd, "x": x, "y": y, "width": w, "height": h]))
            default:
                let windows = readGuestWindowsSnapshot(endpoints: endpoints)
                let mapped = windows.map {
                    ["hwnd": $0.hwnd, "title": $0.title, "appName": $0.appName, "x": $0.x, "y": $0.y, "width": $0.width, "height": $0.height, "isMinimized": $0.isMinimized] as [String: Any]
                }
                return textToolResult(jsonString(["windows": mapped]))
            }

        case "vm_launch_app":
            let id = try requireString("vm", in: arguments)
            let app = try requireString("command", in: arguments)
            let record = try store.findVM(identifier: id)
            guard let endpoints = QEMUHVFBackend.loadEndpoints(for: record.id) else {
                throw QEMUHVFError.socketTimeout("VM '\(record.config.name)' is not running.")
            }
            if (try? sendAgentCommandFireAndForget(.launchApp(command: app), endpoints: endpoints)) != true {
                if record.config.osFamily.isWindows {
                    try QEMUHVFBackend.sendKeyComboQMP(socketPath: endpoints.qmpSocketPath, combo: "win+r")
                    try await Task.sleep(nanoseconds: 350_000_000)
                    try QEMUHVFBackend.typeTextQMP(socketPath: endpoints.qmpSocketPath, text: app + "\n")
                }
            }
            return textToolResult(jsonString(["launched": app]))

        case "vm_file_transfer":
            let id = try requireString("vm", in: arguments)
            let direction = try requireString("direction", in: arguments).lowercased()
            let hostPath = try requireString("host_path", in: arguments)
            let guestPath = try requireString("guest_path", in: arguments)
            let record = try store.findVM(identifier: id)
            guard let endpoints = QEMUHVFBackend.loadEndpoints(for: record.id) else {
                throw QEMUHVFError.socketTimeout("VM '\(record.config.name)' is not running.")
            }
            if direction == "push" {
                let data = try Data(contentsOf: URL(fileURLWithPath: hostPath))
                let cmd = CoherenceHostCommand.writeFile(id: UUID().uuidString, guestPath: guestPath, dataBase64: data.base64EncodedString())
                let reply = try sendAgentRPC(command: cmd, endpoints: endpoints, timeoutSeconds: 15.0)
                return textToolResult(jsonString(["pushed": true, "bytes": data.count, "exitCode": reply.exitCode ?? 0]))
            } else {
                let cmd = CoherenceHostCommand.readFile(id: UUID().uuidString, guestPath: guestPath)
                let reply = try sendAgentRPC(command: cmd, endpoints: endpoints, timeoutSeconds: 15.0)
                guard let b64 = reply.dataBase64, let data = Data(base64Encoded: b64) else {
                    throw VMBundleError.invalidBundle("Agent did not return base64 file data.")
                }
                try data.write(to: URL(fileURLWithPath: hostPath), options: .atomic)
                return textToolResult(jsonString(["pulled": true, "bytes": data.count, "hostPath": hostPath]))
            }

        default:
            throw VMBundleError.invalidBundle("Unknown MCP tool: \(name)")
        }
    }

    // MARK: - Helpers

    private func handleLifecycle(record: VMRecord, action: String) async throws -> [String: Any] {
        let shortID = String(record.id.uuidString.prefix(8)).lowercased()
        let qmpSock = "/tmp/akron-vm-\(shortID)/qmp.sock"
        switch action {
        case "start":
            if QEMUHVFBackend.isQMPAlive(for: record.id) {
                return textToolResult(jsonString(["state": "running", "alreadyRunning": true]))
            }
            if record.config.resolvedHypervisorEngine == .qemuHVF {
                let backend = QEMUHVFBackend(config: record.config, bundleURL: record.bundleURL)
                liveBackends[record.id] = backend
                try backend.start()
                for _ in 0..<80 {
                    if QEMUHVFBackend.isQMPAlive(for: record.id) { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                return textToolResult(jsonString(["state": "running", "engine": "qemu-hvf"]))
            } else {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-a", "Akron Desktop", "--args", "--open-vm", record.id.uuidString]
                try? proc.run()
                return textToolResult(jsonString(["state": "starting", "engine": "avf-gui"]))
            }
        case "stop":
            _ = try QEMUHVFBackend.sendStandaloneQMP(socketPath: qmpSock, commandJSON: #"{"execute":"system_powerdown"}"#)
            return textToolResult(jsonString(["action": "system_powerdown"]))
        case "force_stop":
            if let live = liveBackends[record.id] {
                live.forceStop()
                liveBackends.removeValue(forKey: record.id)
            } else {
                _ = try? QEMUHVFBackend.sendStandaloneQMP(socketPath: qmpSock, commandJSON: #"{"execute":"quit"}"#)
            }
            return textToolResult(jsonString(["action": "quit"]))
        case "pause":
            _ = try QEMUHVFBackend.sendStandaloneQMP(socketPath: qmpSock, commandJSON: #"{"execute":"stop"}"#)
            return textToolResult(jsonString(["state": "paused"]))
        case "resume":
            _ = try QEMUHVFBackend.sendStandaloneQMP(socketPath: qmpSock, commandJSON: #"{"execute":"cont"}"#)
            return textToolResult(jsonString(["state": "running"]))
        case "restart":
            _ = try QEMUHVFBackend.sendStandaloneQMP(socketPath: qmpSock, commandJSON: #"{"execute":"system_reset"}"#)
            return textToolResult(jsonString(["action": "system_reset"]))
        case "suspend":
            if let live = liveBackends[record.id] {
                try live.suspend(to: VMBundleStore.qemuSavedStateURL(in: record.bundleURL))
                return textToolResult(jsonString(["state": "suspended"]))
            }
            throw QEMUHVFError.qmpError("Suspend via MCP requires a backend owned by the active session.")
        default:
            throw VMBundleError.invalidBundle("Unknown lifecycle action '\(action)'")
        }
    }

    private func vmListItems() throws -> [[String: Any]] {
        try store.listVMs().map { rec in
            let isLive = QEMUHVFBackend.isQMPAlive(for: rec.id)
            let endpoints = QEMUHVFBackend.loadEndpoints(for: rec.id)
            return [
                "id": rec.id.uuidString,
                "name": rec.config.name,
                "os": rec.config.osFamily.rawValue,
                "state": isLive ? "running" : (rec.hasSavedState ? "suspended" : "stopped"),
                "engine": rec.config.resolvedHypervisorEngine.shortLabel,
                "cpus": rec.config.cpuCount,
                "memoryMB": rec.config.memoryMB,
                "diskSizeGB": rec.config.diskSizeGB,
                "enableTPM2": rec.config.enableTPM2,
                "gpuMode": rec.config.gpuAccelerationMode.rawValue,
                "agentExecTCPPort": endpoints?.agentExecTCPPort ?? 0
            ]
        }
    }

    private func sendAgentRPC(command: CoherenceHostCommand, endpoints: QEMURuntimeEndpoints, timeoutSeconds: Double) throws -> CoherenceAgentEnvelope {
        let port = endpoints.agentExecTCPPort > 0 ? endpoints.agentExecTCPPort : endpoints.coherenceTCPPort
        guard port > 0, let fd = connectTCP(port: port, timeoutSec: Int(timeoutSeconds)) else {
            throw QEMUHVFError.socketTimeout("Akron Guest Agent RPC port is unavailable. Install/start Akron Guest Tools v2.0.0 inside the guest.")
        }
        defer { close(fd) }
        let lineData = try command.encodedJSONLine()
        let sent = lineData.withUnsafeBytes { raw in
            Darwin.send(fd, raw.baseAddress!, lineData.count, 0)
        }
        guard sent == lineData.count else {
            throw QEMUHVFError.qmpError("Failed sending command to guest agent.")
        }
        var framer = CoherenceLineFramer()
        var buf = [UInt8](repeating: 0, count: 16384)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            let msgs = framer.append(Data(buf[0..<n]))
            if let hit = msgs.first(where: { $0.id == command.id || $0.type == "execResult" || $0.type == "fileData" || $0.type == "fileWritten" || $0.type == "error" }) {
                return hit
            }
        }
        throw QEMUHVFError.socketTimeout("Timed out waiting for Guest Agent RPC response.")
    }

    @discardableResult
    private func sendAgentCommandFireAndForget(_ command: CoherenceHostCommand, endpoints: QEMURuntimeEndpoints) throws -> Bool {
        let port = endpoints.agentExecTCPPort > 0 ? endpoints.agentExecTCPPort : endpoints.coherenceTCPPort
        guard port > 0, let fd = connectTCP(port: port, timeoutSec: 3) else { return false }
        defer { close(fd) }
        let data = try command.encodedJSONLine()
        let sent = data.withUnsafeBytes { raw in Darwin.send(fd, raw.baseAddress!, data.count, 0) }
        return sent == data.count
    }

    private func readGuestWindowsSnapshot(endpoints: QEMURuntimeEndpoints) -> [CoherenceGuestWindow] {
        guard endpoints.coherenceTCPPort > 0, let fd = connectTCP(port: endpoints.coherenceTCPPort, timeoutSec: 2) else {
            return []
        }
        defer { close(fd) }
        var framer = CoherenceLineFramer()
        var buf = [UInt8](repeating: 0, count: 16384)
        for _ in 0..<4 {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            let msgs = framer.append(Data(buf[0..<n]))
            if let winMsg = msgs.last(where: { $0.type == "windows" }), let wins = winMsg.windows {
                return wins
            }
        }
        return []
    }

    private func connectTCP(port: Int, timeoutSec: Int) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard res == 0 else { close(fd); return nil }
        return fd
    }

    private func requireString(_ key: String, in dict: [String: Any]) throws -> String {
        guard let v = dict[key] as? String, !v.isEmpty else {
            throw VMBundleError.invalidBundle("Missing required argument '\(key)'.")
        }
        return v
    }

    private func textToolResult(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]]]
    }

    private func jsonString(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private func encodeJSONRPCResult(id: Any, result: Any) -> Data {
        let payload: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    private func encodeJSONRPCError(id: Any, code: Int, message: String) -> Data {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": code, "message": message]
        ]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    // MARK: - Tool Schema Definitions (13 Tools)

    public static func toolSchemas() -> [[String: Any]] {
        func schema(_ props: [String: [String: Any]], required: [String] = []) -> [String: Any] {
            var s: [String: Any] = ["type": "object", "properties": props]
            if !required.isEmpty { s["required"] = required }
            return s
        }
        return [
            ["name": "vm_list", "description": "List all virtual machines, live state, specs, TPM 2.0, GPU mode, and guest agent RPC ports.", "inputSchema": schema([:])],
            ["name": "vm_inspect", "description": "Inspect full VM config, snapshots, ports, disk usage, and serial console tail.", "inputSchema": schema(["vm": ["type": "string"]], required: ["vm"])],
            ["name": "vm_lifecycle", "description": "Control VM power state (start, stop, force_stop, pause, resume, suspend, restart).", "inputSchema": schema(["vm": ["type": "string"], "action": ["type": "string", "enum": ["start", "stop", "force_stop", "pause", "resume", "suspend", "restart"]]], required: ["vm", "action"])],
            ["name": "vm_provision_oneclick", "description": "Create and provision a new ARM64 VM (Windows 11, Kali, Ubuntu, Fedora, etc.) with unattended seed.", "inputSchema": schema(["os": ["type": "string"], "name": ["type": "string"], "cpus": ["type": "integer"], "memory_mb": ["type": "integer"], "disk_gb": ["type": "integer"], "iso_path": ["type": "string"], "disk_path": ["type": "string"]], required: ["os"])],
            ["name": "vm_import", "description": "Import Parallels (.pvm), UTM (.utm), VMware (.vmdk), VirtualBox (.ova/.vbox/.vdi), Hyper-V (.vhdx), or QCOW2 VM.", "inputSchema": schema(["source_path": ["type": "string"], "name": ["type": "string"], "os": ["type": "string"]], required: ["source_path"])],
            ["name": "vm_configure_hardware", "description": "Configure CPU cores, RAM MB, resolution, TPM 2.0, 3D GPU mode, ISO, port forwards, and shared folders.", "inputSchema": schema(["vm": ["type": "string"], "cpus": ["type": "integer"], "memory_mb": ["type": "integer"], "width": ["type": "integer"], "height": ["type": "integer"], "enable_tpm2": ["type": "boolean"], "gpu_mode": ["type": "string"], "iso_path": ["type": "string"]], required: ["vm"])],
            ["name": "vm_snapshot", "description": "List, create, restore, or delete instant APFS Copy-on-Write VM snapshots.", "inputSchema": schema(["vm": ["type": "string"], "action": ["type": "string", "enum": ["list", "create", "restore", "delete"]], "snapshot_name": ["type": "string"], "notes": ["type": "string"]], required: ["vm", "action"])],
            ["name": "vm_exec", "description": "Execute PowerShell/CMD (Windows) or Bash (Linux) directly inside a running VM over Akron Guest Agent RPC without SSH.", "inputSchema": schema(["vm": ["type": "string"], "command": ["type": "string"], "shell": ["type": "string"]], required: ["vm", "command"])],
            ["name": "vm_screenshot", "description": "Capture a live PNG screenshot of a running VM via QMP and return both file path and base64 image.", "inputSchema": schema(["vm": ["type": "string"], "output_path": ["type": "string"]], required: ["vm"])],
            ["name": "vm_gui_input", "description": "Send mouse clicks, drags, scroll events, key combos (e.g. win+r, ctrl+shift+esc), or typed text headlessly via QMP.", "inputSchema": schema(["vm": ["type": "string"], "action": ["type": "string", "enum": ["click", "double_click", "right_click", "move", "drag", "scroll", "type_text", "key_combo"]], "x": ["type": "number"], "y": ["type": "number"], "end_x": ["type": "number"], "end_y": ["type": "number"], "scroll_delta": ["type": "integer"], "text": ["type": "string"], "keys": ["type": "string"]], required: ["vm", "action"])],
            ["name": "vm_windows", "description": "List open guest GUI windows or focus, move/resize, or close a guest HWND window.", "inputSchema": schema(["vm": ["type": "string"], "action": ["type": "string", "enum": ["list", "focus", "move_resize", "close"]], "hwnd": ["type": "integer"], "x": ["type": "integer"], "y": ["type": "integer"], "width": ["type": "integer"], "height": ["type": "integer"]], required: ["vm"])],
            ["name": "vm_launch_app", "description": "Launch a GUI application or binary inside the running guest VM.", "inputSchema": schema(["vm": ["type": "string"], "command": ["type": "string"]], required: ["vm", "command"])],
            ["name": "vm_file_transfer", "description": "Push or pull files directly between macOS and the running guest VM over the Akron Guest Agent channel.", "inputSchema": schema(["vm": ["type": "string"], "direction": ["type": "string", "enum": ["push", "pull"]], "host_path": ["type": "string"], "guest_path": ["type": "string"]], required: ["vm", "direction", "host_path", "guest_path"])]
        ]
    }
}
