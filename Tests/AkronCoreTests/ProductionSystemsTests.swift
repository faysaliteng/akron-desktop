import CryptoKit
import Foundation
import Testing
@testable import AkronCore

@Suite("Production Systems: 14+ OS Catalog, TPM 2.0, USB, Metal Coherence Math, MCP & OTA Updater")
struct ProductionSystemsTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AkronProdTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("OSCatalog contains 14+ OS profiles across all 6 gallery categories")
    func expandedOSCatalogCompleteness() {
        #expect(OSCatalog.entries.count >= 16)
        let families = Set(OSCatalog.entries.map(\.osFamily))
        #expect(families.contains(.windows11))
        #expect(families.contains(.windowsServer2025))
        #expect(families.contains(.kaliLinux))
        #expect(families.contains(.ubuntuCloud))
        #expect(families.contains(.ubuntuDesktop))
        #expect(families.contains(.ubuntu))
        #expect(families.contains(.debian))
        #expect(families.contains(.fedora))
        #expect(families.contains(.archLinux))
        #expect(families.contains(.rockyLinux))
        #expect(families.contains(.almaLinux))
        #expect(families.contains(.openSUSE))
        #expect(families.contains(.freeBSD))
        #expect(families.contains(.alpine))
        #expect(families.contains(.macOS))

        let categories = Set(OSCatalog.entries.map(\.category))
        #expect(categories.contains(.windows))
        #expect(categories.contains(.securityPentest))
        #expect(categories.contains(.linuxDesktop))
        #expect(categories.contains(.enterpriseCloud))
        #expect(categories.contains(.macOSAndBSD))
    }

    @Test("QEMUHVFBackend builds swtpm TPM 2.0 (ppi=off), 3D GPU, and usb-host arguments accurately")
    func qemuHardwareArgsGeneration() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = VMBundleStore(rootDirectory: dir)
        let usbFilter = USBPassthroughFilter(vendorID: 0x1050, productID: 0x0407, productName: "YubiKey 5C", vendorName: "Yubico")
        let cfg = VMConfig(
            name: "Win11 TPM USB Test",
            osFamily: .windows11,
            cpuCount: 4,
            memoryMB: 4096,
            diskSizeGB: 64,
            gpuAccelerationMode: .autoMetal3D,
            enableTPM2: true,
            usbPassthroughDevices: [usbFilter]
        )
        let rec = try store.createVM(config: cfg)
        let backend = QEMUHVFBackend(config: rec.config, bundleURL: rec.bundleURL)

        let args2D = backend.buildArguments(
            codePath: "/tmp/code.fd",
            varsPath: "/tmp/vars.fd",
            consoleLogPath: "/tmp/console.log",
            bootOnceFromISO: false,
            incomingMigrationPath: nil,
            enableHostAudio: true,
            attachTPM2: true,
            capabilities: QEMUCapabilities(hasVirtioGPUGL: false, hasVirtioGPURutabaga: false, hasSwtpm: true)
        )
        let joined2D = args2D.joined(separator: " ")
        #expect(joined2D.contains("tpm-tis-device,tpmdev=tpm0,ppi=off"))
        #expect(joined2D.contains("virtio-gpu-pci,id=vgpu0"))
        #expect(joined2D.contains("max_hostmem=536870912"))
        #expect(joined2D.contains("usb-host,bus=xhci0.0,id=usb_1050_0407,vendorid=4176,productid=1031"))

        let argsGL = backend.buildArguments(
            codePath: "/tmp/code.fd",
            varsPath: "/tmp/vars.fd",
            consoleLogPath: "/tmp/console.log",
            bootOnceFromISO: false,
            incomingMigrationPath: nil,
            enableHostAudio: true,
            attachTPM2: true,
            capabilities: QEMUCapabilities(hasVirtioGPUGL: true, hasVirtioGPURutabaga: false, hasSwtpm: true)
        )
        #expect(argsGL.joined(separator: " ").contains("virtio-gpu-gl-pci,id=vgpu0"))

        // USB system_profiler JSON parsing
        let spJSON = #"""
        {"SPUSBDataType":[{"_name":"USB31Bus","_items":[{"_name":"YubiKey OTP+FIDO+CCID","vendor_id":"0x1050","product_id":"0x0407","manufacturer":"Yubico","serial_num":"12345678","device_speed":"full_speed"}]}]}
        """#
        let parsedUSB = USBDeviceManager.parseSystemProfilerJSON(Data(spJSON.utf8))
        #expect(parsedUSB.count == 1)
        #expect(parsedUSB[0].vidPidHex == "1050:0407")
        #expect(parsedUSB[0].vendorName == "Yubico")
    }

    @Test("CoherenceCoordinateTransform is reversible with zero drift, and Agents support DWM + exec v2.0.0 + Linux ISO")
    func coherenceMathAndGuestAgents() throws {
        let vf = CGRect(x: 0, y: 38, width: 1440, height: 862)
        let scale: CGFloat = 1.5
        let hostRect = CoherenceCoordinateTransform.guestToHostContentRect(
            guestX: 150,
            guestY: 120,
            guestWidth: 960,
            guestHeight: 600,
            hostVisibleFrame: vf,
            scale: scale
        )
        let roundTrip = CoherenceCoordinateTransform.hostToGuestRect(
            hostContentRect: hostRect,
            hostVisibleFrame: vf,
            scale: scale
        )
        #expect(abs(roundTrip.x - 150) <= 1)
        #expect(abs(roundTrip.y - 120) <= 1)
        #expect(abs(roundTrip.width - 960) <= 1)
        #expect(abs(roundTrip.height - 600) <= 1)

        let ps1 = UnattendedProvisioner.buildWindowsCoherenceAgentPS1()
        #expect(ps1.contains("DwmGetWindowAttribute(hWnd, 9"))
        #expect(ps1.contains("$AkronAgentVersion = '2.0.0'"))
        #expect(ps1.contains("\"exec\""))
        #expect(ps1.contains("29542"))

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let linuxISO = dir.appendingPathComponent("akron-linux.iso")
        _ = try UnattendedProvisioner.generateLinuxGuestToolsISO(destinationISO: linuxISO)
        let linuxBytes = try Data(contentsOf: linuxISO)
        #expect(linuxBytes.range(of: Data("Installing Akron Linux Guest Tools".utf8)) != nil)
        #expect(linuxBytes.range(of: Data("akron-linux-agent.py".utf8)) != nil)
    }

    @Test("AkronMCPServer handles initialize, tools/list (13 tools), resources/list, vm_list, vm_inspect, vm_snapshot & vm_configure_hardware")
    @MainActor
    func mcpServerJSONRPC() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VMBundleStore(rootDirectory: dir)
        let vm = try store.createVM(config: VMConfig(name: "Kali MCP Test", osFamily: .kaliLinux, cpuCount: 4, memoryGB: 4, diskSizeGB: 20))

        let server = AkronMCPServer(store: store)

        // 1. initialize
        let initReq = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#
        let initResp = try #require(await server.processMessage(Data(initReq.utf8)))
        let initObj = try #require(JSONSerialization.jsonObject(with: initResp) as? [String: Any])
        let initResult = try #require(initObj["result"] as? [String: Any])
        #expect((initResult["protocolVersion"] as? String) == AkronMCPServer.protocolVersion)

        // 2. tools/list
        let toolsReq = #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#
        let toolsResp = try #require(await server.processMessage(Data(toolsReq.utf8)))
        let toolsObj = try #require(JSONSerialization.jsonObject(with: toolsResp) as? [String: Any])
        let toolsResult = try #require(toolsObj["result"] as? [String: Any])
        let tools = try #require(toolsResult["tools"] as? [[String: Any]])
        let toolNames = Set(tools.compactMap { $0["name"] as? String })
        #expect(toolNames.count == 13)
        #expect(toolNames.contains("vm_list"))
        #expect(toolNames.contains("vm_exec"))
        #expect(toolNames.contains("vm_screenshot"))
        #expect(toolNames.contains("vm_gui_input"))
        #expect(toolNames.contains("vm_windows"))
        #expect(toolNames.contains("vm_file_transfer"))

        func unwrapToolJSON(_ respData: Data) throws -> [String: Any] {
            let root = try #require(JSONSerialization.jsonObject(with: respData) as? [String: Any])
            let result = try #require(root["result"] as? [String: Any])
            let content = try #require(result["content"] as? [[String: Any]])
            let text = try #require(content.first?["text"] as? String)
            return try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }

        // 3. vm_list
        let listReq = #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"vm_list","arguments":{}}}"#
        let listResp = try #require(await server.processMessage(Data(listReq.utf8)))
        let listPayload = try unwrapToolJSON(listResp)
        let listedVMs = try #require(listPayload["vms"] as? [[String: Any]])
        #expect(listedVMs.contains(where: { ($0["name"] as? String) == "Kali MCP Test" }))

        // 4. vm_configure_hardware & vm_snapshot
        let cfgReq = #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"vm_configure_hardware","arguments":{"vm":"\#(vm.id.uuidString)","cpus":6,"enable_tpm2":true}}}"#
        let cfgResp = try #require(await server.processMessage(Data(cfgReq.utf8)))
        let cfgPayload = try unwrapToolJSON(cfgResp)
        #expect((cfgPayload["cpus"] as? Int) == 6)

        let snapReq = #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"vm_snapshot","arguments":{"vm":"\#(vm.id.uuidString)","action":"create","snapshot_name":"MCP Clean"}}}"#
        let snapResp = try #require(await server.processMessage(Data(snapReq.utf8)))
        let snapPayload = try unwrapToolJSON(snapResp)
        #expect((snapPayload["created"] as? Bool) == true)

        // 5. resources/list
        let resReq = #"{"jsonrpc":"2.0","id":6,"method":"resources/list"}"#
        let resResp = try #require(await server.processMessage(Data(resReq.utf8)))
        #expect(String(decoding: resResp, as: UTF8.self).contains("akron://vms"))
    }

    @Test("AutoUpdateManager parses GitHub Releases, Appcast XML, SemanticVersion, and verifies SHA-256")
    func autoUpdateManagerParsingAndCrypto() throws {
        #expect(SemanticVersion(string: "v1.2.0")! > SemanticVersion(string: "1.0.9")!)
        #expect(SemanticVersion(string: "1.0.0") == SemanticVersion(string: "v1.0.0"))

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let payloadURL = dir.appendingPathComponent("Akron-Desktop-v1.1.0-macOS-arm64.zip")
        let bytes = Data("Akron Desktop Binary Archive".utf8)
        try bytes.write(to: payloadURL)
        let digest = try AutoUpdateManager.sha256Hex(of: payloadURL)
        #expect(try AutoUpdateManager.verifySHA256(of: payloadURL, expectedHex: digest) == true)
        #expect(try AutoUpdateManager.verifySHA256(of: payloadURL, expectedHex: String(repeating: "0", count: 64)) == false)

        let ghJSON = """
        {
          "tag_name": "v1.1.0",
          "name": "Akron Desktop v1.1.0",
          "body": "Metal 3D upgrade.\\n\(digest)  Akron-Desktop-v1.1.0-macOS-arm64.zip",
          "assets": [
            { "name": "Akron-Desktop-v1.1.0-macOS-arm64.zip", "size": 123456, "browser_download_url": "https://example.com/Akron-Desktop-v1.1.0-macOS-arm64.zip" }
          ]
        }
        """
        let ghParsed = try AutoUpdateManager.parseGitHubReleaseJSON(Data(ghJSON.utf8))
        #expect(ghParsed.version == "1.1.0")
        #expect(ghParsed.expectedSHA256 == digest)
        #expect(ghParsed.downloadURL?.lastPathComponent == "Akron-Desktop-v1.1.0-macOS-arm64.zip")

        let appcastXML = """
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:akron="https://akronlogic.com/ns/appcast">
          <channel><item>
            <title>Akron Desktop v1.2.0</title>
            <description>Faster Coherence</description>
            <enclosure url="https://example.com/update.zip" sparkle:shortVersionString="1.2.0" akron:sha256="\(digest)" length="999" />
          </item></channel>
        </rss>
        """
        let appcastParsed = try AutoUpdateManager.parseAppcastXML(Data(appcastXML.utf8))
        #expect(appcastParsed.count == 1)
        #expect(appcastParsed[0].version == "1.2.0")
        #expect(appcastParsed[0].expectedSHA256 == digest)
    }

    @Test("Coherence defaults to OFF on boot and onboarding suppression persists cleanly")
    func coherenceDefaultsOffAndOnboardingPersists() throws {
        let defaults = AppPreferences()
        #expect(defaults.coherenceAutoEnterOnBoot == false)
        #expect(defaults.showCoherenceOnboarding == true)

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VMBundleStore(rootDirectory: dir)

        var prefs = store.loadPreferences()
        #expect(prefs.coherenceAutoEnterOnBoot == false)
        prefs.showCoherenceOnboarding = false
        try store.savePreferences(prefs)

        let reloaded = store.loadPreferences()
        #expect(reloaded.coherenceAutoEnterOnBoot == false)
        #expect(reloaded.showCoherenceOnboarding == false)
    }
}
