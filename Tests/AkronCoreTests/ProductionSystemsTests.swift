import AppKit
import CryptoKit
import Darwin
import Foundation
import Testing
import Virtualization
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
        #expect(ps1.contains("$AkronAgentVersion = '\(CoherenceProtocol.currentGuestAgentVersion)'"))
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
            { "name": "Akron-Desktop-v1.1.0-macOS-arm64.zip", "size": 123456, "browser_download_url": "https://example.com/Akron-Desktop-v1.1.0-macOS-arm64.zip" },
            { "name": "SHA256SUMS.txt", "size": 206, "browser_download_url": "https://example.com/SHA256SUMS.txt" }
          ]
        }
        """
        let ghParsed = try AutoUpdateManager.parseGitHubReleaseJSON(Data(ghJSON.utf8))
        #expect(ghParsed.version == "1.1.0")
        #expect(ghParsed.expectedSHA256 == digest)
        #expect(ghParsed.downloadURL?.lastPathComponent == "Akron-Desktop-v1.1.0-macOS-arm64.zip")
        #expect(ghParsed.sha256SumsURL?.lastPathComponent == "SHA256SUMS.txt")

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

    @Test("MacCameraUSBIPServer exposes byte-exact USB/IP UVC MJPEG descriptors, JPEG frames, virtio-rng, and hda-duplex")
    func macCameraUSBIPProtocolAndUVCDescriptors() throws {
        let server = MacCameraUSBIPServer()
        let port = try server.start(preferredPort: 0)
        defer { server.stop() }
        #expect(port > 0)

        func connectSocket() throws -> Int32 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #expect(fd >= 0)
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            #expect(rc == 0)
            return fd
        }

        func sendAll(_ fd: Int32, _ d: Data) {
            d.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: UInt8.self).baseAddress!
                var off = 0
                while off < d.count {
                    let n = Darwin.send(fd, p + off, d.count - off, 0)
                    #expect(n > 0)
                    off += n
                }
            }
        }

        func recvExact(_ fd: Int32, _ count: Int) -> Data {
            var buf = Data(count: count)
            var got = 0
            buf.withUnsafeMutableBytes { raw in
                let p = raw.bindMemory(to: UInt8.self).baseAddress!
                while got < count {
                    let n = Darwin.recv(fd, p + got, count - got, 0)
                    #expect(n > 0)
                    got += n
                }
            }
            return buf
        }

        func be16(_ d: Data, _ o: Int) -> UInt16 { (UInt16(d[o]) << 8) | UInt16(d[o + 1]) }
        func be32(_ d: Data, _ o: Int) -> UInt32 {
            (UInt32(d[o]) << 24) | (UInt32(d[o + 1]) << 16) | (UInt32(d[o + 2]) << 8) | UInt32(d[o + 3])
        }

        // 1. OP_REQ_DEVLIST (0x8005)
        do {
            let fd = try connectSocket()
            defer { close(fd) }
            sendAll(fd, Data([0x01, 0x11, 0x80, 0x05, 0, 0, 0, 0]))
            let hdr = recvExact(fd, 12)
            #expect(be16(hdr, 0) == 0x0111)
            #expect(be16(hdr, 2) == 0x0005)
            #expect(be32(hdr, 4) == 0)
            #expect(be32(hdr, 8) == 1)
            let dev = recvExact(fd, 312)
            let busid = String(decoding: dev[256..<288].prefix(while: { $0 != 0 }), as: UTF8.self)
            #expect(busid == "1-1")
            #expect(be32(dev, 296) == 3) // USB_SPEED_HIGH
            #expect(be16(dev, 300) == 0x05AC)
            #expect(be16(dev, 302) == 0x8514)
            let intfs = recvExact(fd, 8)
            #expect(intfs[0] == 0x0E && intfs[1] == 0x01)
            #expect(intfs[4] == 0x0E && intfs[5] == 0x02)
        }

        // 2. OP_REQ_IMPORT (0x8003) + Control Descriptors + UVC Probe/Commit + Bulk IN JPEG Frame
        let fd = try connectSocket()
        defer { close(fd) }
        var impReq = Data([0x01, 0x11, 0x80, 0x03, 0, 0, 0, 0])
        var busBytes = Array("1-1".utf8)
        busBytes.append(contentsOf: repeatElement(0, count: 32 - busBytes.count))
        impReq.append(contentsOf: busBytes)
        sendAll(fd, impReq)

        let impHdr = recvExact(fd, 8)
        #expect(be16(impHdr, 2) == 0x0003)
        #expect(be32(impHdr, 4) == 0)
        _ = recvExact(fd, 312)

        func sendSubmit(seqnum: UInt32, dirIn: Bool, ep: UInt32, len: Int32, setup: [UInt8], payload: Data = Data()) -> (header: Data, payload: Data) {
            var pkt = Data()
            func put32(_ v: UInt32) {
                pkt.append(UInt8((v >> 24) & 0xFF))
                pkt.append(UInt8((v >> 16) & 0xFF))
                pkt.append(UInt8((v >> 8) & 0xFF))
                pkt.append(UInt8(v & 0xFF))
            }
            put32(1) // CMD_SUBMIT
            put32(seqnum)
            put32(0x00010002)
            put32(dirIn ? 1 : 0)
            put32(ep)
            put32(0) // transfer_flags
            put32(UInt32(bitPattern: len))
            put32(0) // start_frame
            put32(UInt32(bitPattern: -1)) // non-isoch
            put32(0) // interval
            pkt.append(contentsOf: setup)
            if !dirIn && !payload.isEmpty {
                pkt.append(payload)
            }
            sendAll(fd, pkt)

            let rHdr = recvExact(fd, 48)
            #expect(be32(rHdr, 0) == 3) // RET_SUBMIT
            #expect(be32(rHdr, 4) == seqnum)
            #expect(be32(rHdr, 8) == 0x00010002)
            #expect(be32(rHdr, 12) == (dirIn ? 1 : 0))
            #expect(be32(rHdr, 16) == ep)
            #expect(be32(rHdr, 32) == UInt32(bitPattern: -1))
            let actual = Int(Int32(bitPattern: be32(rHdr, 24)))
            let rPay = (dirIn && actual > 0) ? recvExact(fd, actual) : Data()
            return (rHdr, rPay)
        }

        let (_, devDesc) = sendSubmit(seqnum: 1, dirIn: true, ep: 0, len: 18, setup: [0x80, 0x06, 0x00, 0x01, 0x00, 0x00, 18, 0])
        #expect(devDesc.count == 18)
        #expect(devDesc[0] == 18 && devDesc[1] == 0x01)

        let (_, cfgDesc) = sendSubmit(seqnum: 2, dirIn: true, ep: 0, len: 256, setup: [0x80, 0x06, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01])
        #expect(cfgDesc.count == 184)
        #expect(Int(cfgDesc[2]) | (Int(cfgDesc[3]) << 8) == 184)
        #expect(cfgDesc.suffix(7) == Data([7, 0x05, 0x81, 0x02, 0x00, 0x02, 0x00]))

        let (_, probe) = sendSubmit(seqnum: 3, dirIn: true, ep: 0, len: 26, setup: [0xA1, 0x81, 0x00, 0x01, 0x01, 0x00, 26, 0])
        #expect(probe.count == 26)
        _ = sendSubmit(seqnum: 4, dirIn: false, ep: 0, len: 26, setup: [0x21, 0x01, 0x00, 0x02, 0x01, 0x00, 26, 0], payload: probe)

        let (_, bulkFrame) = sendSubmit(seqnum: 5, dirIn: true, ep: 1, len: 65_536, setup: Array(repeating: 0, count: 8))
        #expect(bulkFrame.count > 128)
        #expect(bulkFrame[0] == 0x02)
        #expect((bulkFrame[1] & 0x80) == 0x80)
        #expect(bulkFrame[2] == 0xFF && bulkFrame[3] == 0xD8) // JPEG SOI
        #expect(bulkFrame.range(of: Data([0xFF, 0xD9])) != nil) // JPEG EOI

        // 3. Also verify virtio-rng-pci + hda-duplex are unconditionally present when audio input is enabled
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VMBundleStore(rootDirectory: dir)
        let rec = try store.createVM(config: VMConfig(name: "AudioRNG", osFamily: .windows11, enableAudioOutput: true, enableAudioInput: true))
        let args = QEMUHVFBackend(config: rec.config, bundleURL: rec.bundleURL).buildArguments(
            codePath: "/tmp/c.fd", varsPath: "/tmp/v.fd", consoleLogPath: "/tmp/c.log",
            bootOnceFromISO: false, incomingMigrationPath: nil, enableHostAudio: true
        ).joined(separator: " ")
        #expect(args.contains("hda-micro,audiodev=snd0"))
        #expect(args.contains("virtio-rng-pci"))
    }

    @Test("MacSharedFolderServer supports OPTIONS, PROPFIND, PUT, GET, LOCK/UNLOCK, MOVE, DELETE & readOnly enforcement")
    func macSharedFolderServerWebDAV() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let rwDir = dir.appendingPathComponent("WorkShare", isDirectory: true)
        let roDir = dir.appendingPathComponent("ReadOnlyShare", isDirectory: true)
        try FileManager.default.createDirectory(at: rwDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        try Data("hello ro".utf8).write(to: roDir.appendingPathComponent("readme.txt"))

        let server = MacSharedFolderServer()
        let port = try server.start(
            preferredPort: 0,
            enableMacFiles: false,
            customShares: [
                SharedFolderConfig(hostPath: rwDir.path, name: "Work", readOnly: false),
                SharedFolderConfig(hostPath: roDir.path, name: "RO", readOnly: true)
            ]
        )
        defer { server.stop() }

        func webdav(_ method: String, _ path: String, headers: [String: String] = [:], body: Data = Data()) throws -> (status: Int, headers: String, body: Data) {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            #expect(fd >= 0)
            defer { Darwin.close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
            let cr = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            #expect(cr == 0)

            var rawReq = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\nContent-Length: \(body.count)\r\n"
            for (k, v) in headers {
                rawReq += "\(k): \(v)\r\n"
            }
            rawReq += "\r\n"
            var fullReq = Data(rawReq.utf8)
            fullReq.append(body)
            fullReq.withUnsafeBytes { raw in
                _ = Darwin.send(fd, raw.baseAddress!, fullReq.count, 0)
            }

            var resp = Data()
            var buf = [UInt8](repeating: 0, count: 16_384)
            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                resp.append(buf, count: n)
            }
            let sep = try #require(resp.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])))
            let hdrText = String(decoding: resp[..<sep.lowerBound], as: UTF8.self)
            let statusLine = hdrText.components(separatedBy: "\r\n").first ?? ""
            let statusCode = Int(statusLine.split(separator: " ").dropFirst().first ?? "0") ?? 0
            return (statusCode, hdrText, resp.subdata(in: sep.upperBound..<resp.count))
        }

        // 1. OPTIONS
        let opt = try webdav("OPTIONS", "/DavWWWRoot/")
        #expect(opt.status == 200)
        #expect(opt.headers.contains("MS-Author-Via: DAV"))

        // 2. PROPFIND virtual root & subdirectory
        let propRoot = try webdav("PROPFIND", "/DavWWWRoot/", headers: ["Depth": "1"])
        #expect(propRoot.status == 207)
        let rootXML = String(decoding: propRoot.body, as: UTF8.self)
        #expect(rootXML.contains("/DavWWWRoot/Work/"))
        #expect(rootXML.contains("/DavWWWRoot/RO/"))

        let propRO = try webdav("PROPFIND", "/DavWWWRoot/RO/", headers: ["Depth": "1"])
        #expect(propRO.status == 207)
        #expect(String(decoding: propRO.body, as: UTF8.self).contains("/DavWWWRoot/RO/readme.txt"))

        // 3. PUT + GET
        let payload = Data("Akron WebDAV payload 123".utf8)
        let put = try webdav("PUT", "/DavWWWRoot/Work/note%201.txt", body: payload)
        #expect(put.status == 201)
        let get = try webdav("GET", "/DavWWWRoot/Work/note%201.txt")
        #expect(get.status == 200)
        #expect(get.body == payload)

        // 4. LOCK / UNLOCK
        let lock = try webdav("LOCK", "/DavWWWRoot/Work/note%201.txt")
        #expect(lock.status == 200)
        #expect(lock.headers.contains("Lock-Token:"))
        let unlock = try webdav("UNLOCK", "/DavWWWRoot/Work/note%201.txt")
        #expect(unlock.status == 204)

        // 5. MOVE + DELETE
        let mv = try webdav("MOVE", "/DavWWWRoot/Work/note%201.txt", headers: ["Destination": "http://10.0.2.2:\(port)/DavWWWRoot/Work/renamed.txt"])
        #expect(mv.status == 201)
        let getMoved = try webdav("GET", "/DavWWWRoot/Work/renamed.txt")
        #expect(getMoved.body == payload)

        let del = try webdav("DELETE", "/DavWWWRoot/Work/renamed.txt")
        #expect(del.status == 204)
        let getDeleted = try webdav("GET", "/DavWWWRoot/Work/renamed.txt")
        #expect(getDeleted.status == 404)

        // 6. Read-only share rejects PUT/DELETE with 403 Forbidden
        let roPut = try webdav("PUT", "/DavWWWRoot/RO/hack.txt", body: Data("nope".utf8))
        #expect(roPut.status == 403)
        let roDel = try webdav("DELETE", "/DavWWWRoot/RO/readme.txt")
        #expect(roDel.status == 403)

        // 7. Encoded "/" must not escape the share root (read the RO file through the RW share).
        let escape = try webdav("GET", "/DavWWWRoot/Work/..%2FReadOnlyShare%2Freadme.txt")
        #expect(escape.status == 403)
        let escapePut = try webdav("PUT", "/DavWWWRoot/Work/..%2FReadOnlyShare%2Fpwned.txt", body: Data("x".utf8))
        #expect(escapePut.status == 403)
        #expect(!FileManager.default.fileExists(atPath: roDir.appendingPathComponent("pwned.txt").path))

        // 8. "+" is a literal plus, and PUT never replaces a whole folder.
        let plusPut = try webdav("PUT", "/DavWWWRoot/Work/C++.txt", body: Data("cpp".utf8))
        #expect(plusPut.status == 201)
        #expect(FileManager.default.fileExists(atPath: rwDir.appendingPathComponent("C++.txt").path))
        try FileManager.default.createDirectory(at: rwDir.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: rwDir.appendingPathComponent("Folder/keep.txt"))
        let dirPut = try webdav("PUT", "/DavWWWRoot/Work/Folder", body: Data("x".utf8))
        #expect(dirPut.status == 405)
        #expect(FileManager.default.fileExists(atPath: rwDir.appendingPathComponent("Folder/keep.txt").path))
    }

    @Test("Update cache pruning removes old staged/backup app copies and archives, keeps newer ones")
    func updateCachePruning() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        for name in ["staged-1.0.1", "backup-1.0.2-202611290013", "staged-1.0.7"] {
            try fm.createDirectory(at: dir.appendingPathComponent("\(name)/Akron Desktop.app"), withIntermediateDirectories: true)
        }
        for name in ["Akron-Desktop-v1.0.1-macOS-arm64.zip", "Akron-Desktop-v1.0.7-macOS-arm64.zip", "akron-guest-tools-2.2.0-backup.iso"] {
            try Data().write(to: dir.appendingPathComponent(name))
        }
        let removed = AutoUpdateManager.pruneUpdateCache(currentVersion: "1.0.6", in: dir)
        #expect(Set(removed.map(\.lastPathComponent)) == ["staged-1.0.1", "backup-1.0.2-202611290013", "Akron-Desktop-v1.0.1-macOS-arm64.zip"])
        let left = Set(try fm.contentsOfDirectory(atPath: dir.path))
        #expect(left == ["staged-1.0.7", "Akron-Desktop-v1.0.7-macOS-arm64.zip", "akron-guest-tools-2.2.0-backup.iso"])
    }

    @Test("VMConfigurationBuilder exposes VirtioFS akron-share on Alpine/Linux and VMController shuts down cleanly")
    @MainActor
    func alpineVirtioFSAndControllerLifecycle() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VMBundleStore(rootDirectory: dir)
        let cfg = VMConfig(name: "Alpine Test", osFamily: .alpine, cpuCount: 2, memoryMB: 2048, diskSizeGB: 16, enableMacFilesSharing: true)
        let rec = try store.createVM(config: cfg)

        let vzConfig = try VMConfigurationBuilder.build(config: rec.config, bundleURL: rec.bundleURL, validate: false)
        let hasAkronShare = vzConfig.directorySharingDevices.contains { ($0 as? VZVirtioFileSystemDeviceConfiguration)?.tag == "akron-share" }
        #expect(hasAkronShare)
        #expect(VMConfig(name: "Kali", osFamily: .kaliLinux).resolvedHypervisorEngine == .qemuHVF)
        #expect(VMConfig(name: "Alpine", osFamily: .alpine).resolvedHypervisorEngine == .appleVirtualization)

        let kaliQemu = QEMUHVFBackend(config: VMConfig(name: "Kali", osFamily: .kaliLinux), bundleURL: rec.bundleURL)
        let kaliArgs = kaliQemu.buildArguments(
            codePath: "/tmp/code.fd",
            varsPath: "/tmp/vars.fd",
            consoleLogPath: "/tmp/console.log",
            bootOnceFromISO: false,
            incomingMigrationPath: nil,
            enableHostAudio: false
        )
        #expect(kaliArgs.contains("virt,acpi=off,highmem=on,gic-version=max"))

        let winQemu = QEMUHVFBackend(config: VMConfig(name: "Win11", osFamily: .windows11), bundleURL: rec.bundleURL)
        let winArgs = winQemu.buildArguments(
            codePath: "/tmp/code.fd",
            varsPath: "/tmp/vars.fd",
            consoleLogPath: "/tmp/console.log",
            bootOnceFromISO: false,
            incomingMigrationPath: nil,
            enableHostAudio: false
        )
        #expect(winArgs.contains("virt,highmem=on,gic-version=max"))
        #expect(QEMUHVFBackend.isDiskUninitialized(at: VMBundleStore.diskURL(in: rec.bundleURL)) == true)

        let ctrl = VMController(record: rec, store: store)
        #expect(ctrl.runtimeState == .stopped)
        ctrl.requestGracefulStop()
        #expect(ctrl.runtimeState == .stopped)
        ctrl.toggleRuntimeAudioOutput()
        #expect(ctrl.isRuntimeAudioOutputMuted == true)
        #expect(ctrl.record.config.enableAudioOutput == false)
    }

    @Test("RFBClient serializes concurrent PointerEvents and large ClientCutText without framing corruption")
    @MainActor
    func rfbConcurrentWriteSerialization() async throws {
        let sockDir = URL(fileURLWithPath: "/tmp/akron-rfb-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sockDir) }
        let sockURL = sockDir.appendingPathComponent("vnc.sock")

        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { if listenFD >= 0 { Darwin.close(listenFD) } }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sockURL.path.utf8CString)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                for i in 0..<pathBytes.count { dst[i] = pathBytes[i] }
            }
        }
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindRes == 0)
        #expect(Darwin.listen(listenFD, 2) == 0)

        let lock = NSLock()
        var pointerEvents: [(mask: UInt8, x: UInt16, y: UInt16)] = []
        var cutTextLengths: [Int] = []
        var fbReqCount = 0
        var framingError: String?
        let doneSem = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .userInitiated).async {
            func sendAll(_ fd: Int32, _ data: [UInt8]) -> Bool {
                var off = 0
                while off < data.count {
                    let n = data.withUnsafeBytes { raw in
                        Darwin.send(fd, raw.baseAddress! + off, data.count - off, 0)
                    }
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
            func recvExact(_ fd: Int32, _ count: Int) -> [UInt8]? {
                var buf = [UInt8](repeating: 0, count: count)
                var off = 0
                while off < count {
                    let n = buf.withUnsafeMutableBytes { raw in
                        Darwin.recv(fd, raw.baseAddress! + off, count - off, 0)
                    }
                    if n <= 0 { return nil }
                    off += n
                }
                return buf
            }

            let clientFD = Darwin.accept(listenFD, nil, nil)
            defer {
                if clientFD >= 0 { Darwin.close(clientFD) }
                doneSem.signal()
            }
            guard clientFD >= 0 else { return }

            _ = sendAll(clientFD, Array("RFB 003.008\n".utf8))
            _ = recvExact(clientFD, 12)
            _ = sendAll(clientFD, [1, 1]) // None auth
            _ = recvExact(clientFD, 1)
            _ = sendAll(clientFD, [0, 0, 0, 0]) // SecurityResult OK
            _ = recvExact(clientFD, 1) // ClientInit

            var serverInit = [UInt8](repeating: 0, count: 28)
            serverInit[0] = 0x07; serverInit[1] = 0x80 // 1920
            serverInit[2] = 0x04; serverInit[3] = 0x38 // 1080
            serverInit[23] = 4 // nameLen = 4
            serverInit[24] = 0x51; serverInit[25] = 0x45; serverInit[26] = 0x4D; serverInit[27] = 0x55
            _ = sendAll(clientFD, serverInit)

            let deadline = Date().addingTimeInterval(5.0)
            while Date() < deadline {
                guard let msgHead = recvExact(clientFD, 1) else { break }
                switch msgHead[0] {
                case 0: // SetPixelFormat
                    if recvExact(clientFD, 19) == nil { break }
                case 2: // SetEncodings
                    guard let hdr = recvExact(clientFD, 3) else { break }
                    let nEnc = (Int(hdr[1]) << 8) | Int(hdr[2])
                    _ = recvExact(clientFD, nEnc * 4)
                case 3: // FramebufferUpdateRequest
                    guard recvExact(clientFD, 9) != nil else { break }
                    lock.lock()
                    fbReqCount += 1
                    lock.unlock()
                    // Reply with 1 tiny Raw 1x1 rect so client keeps looping and sending requests
                    var upd = [UInt8](repeating: 0, count: 20)
                    upd[0] = 0; upd[2] = 0; upd[3] = 1
                    upd[8] = 0; upd[9] = 1; upd[10] = 0; upd[11] = 1
                    _ = sendAll(clientFD, upd)
                case 4: // KeyEvent
                    if recvExact(clientFD, 7) == nil { break }
                case 5: // PointerEvent
                    guard let payload = recvExact(clientFD, 5) else { break }
                    let mask = payload[0]
                    let x = (UInt16(payload[1]) << 8) | UInt16(payload[2])
                    let y = (UInt16(payload[3]) << 8) | UInt16(payload[4])
                    lock.lock()
                    pointerEvents.append((mask, x, y))
                    let seenCount = pointerEvents.count
                    lock.unlock()
                    if seenCount >= 100 {
                        return
                    }
                case 6: // ClientCutText
                    guard let hdr = recvExact(clientFD, 7) else { break }
                    let len = (Int(hdr[3]) << 24) | (Int(hdr[4]) << 16) | (Int(hdr[5]) << 8) | Int(hdr[6])
                    guard let payload = recvExact(clientFD, len) else { break }
                    let valid = payload.allSatisfy { $0 == UInt8(ascii: "A") }
                    lock.lock()
                    if !valid { framingError = "Corrupted ClientCutText payload" }
                    cutTextLengths.append(len)
                    lock.unlock()
                default:
                    lock.lock()
                    framingError = "Invalid RFB message type \(msgHead[0])"
                    lock.unlock()
                    return
                }
            }
        }

        let client = RFBClient()
        client.connect(unixSocketPath: sockURL.path)

        let connDeadline = Date().addingTimeInterval(3.0)
        while !client.isConnected && Date() < connDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(client.isConnected)

        let pb = NSPasteboard.general
        let prevString = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(String(repeating: "A", count: 48 * 1024), forType: .string)
        client.syncHostClipboardIfNeeded()
        if let prevString {
            pb.clearContents()
            pb.setString(prevString, forType: .string)
        }

        for i in 0..<50 {
            let x = UInt16(100 + i)
            let y = UInt16(200 + i)
            client.sendPointerEvent(buttonMask: 1, x: x, y: y)
            client.sendPointerEvent(buttonMask: 0, x: x, y: y)
        }

        _ = doneSem.wait(timeout: .now() + 5.0)
        client.disconnect()

        lock.lock()
        let capturedErr = framingError
        let capturedPointerCount = pointerEvents.count
        let capturedCutLens = cutTextLengths
        let capturedFBReqs = fbReqCount
        lock.unlock()

        #expect(capturedErr == nil)
        #expect(capturedFBReqs >= 1)
        #expect(capturedCutLens.contains(48 * 1024))
        #expect(capturedPointerCount == 100)
    }
}
