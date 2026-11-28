import AppKit
import Darwin
import Foundation
import Testing
@testable import AkronCore

/// Minimal stand-in for the Akron guest agent: one JSON line in, one JSON line out per connection,
/// optionally preceded by a Coherence-style `hello` banner.
private final class MockGuestAgent: @unchecked Sendable {
    let port: Int
    private let listenFD: Int32
    private let lock = NSLock()
    private var clipboard = ""
    private var sequence = 0
    private(set) var receivedCommands: [[String: Any]] = []
    private let version: String
    private let sendsHello: Bool
    private let answersRequests: Bool

    init(version: String = "2.2.0", sendsHello: Bool = false, answersRequests: Bool = true) throws {
        self.version = version
        self.sendsHello = sendsHello
        self.answersRequests = answersRequests
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 8) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        listenFD = fd
        port = Int(UInt16(bigEndian: addr.sin_port))
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.start()
    }

    func stop() {
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
    }

    var commandsSnapshot: [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return receivedCommands
    }

    var clipboardText: String {
        lock.lock(); defer { lock.unlock() }
        return clipboard
    }

    private func acceptLoop() {
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 { return }
            handle(client)
            close(client)
        }
    }

    private func send(_ fd: Int32, _ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(contentsOf: [0x0D, 0x0A])
        _ = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, data.count, 0) }
    }

    private func handle(_ fd: Int32) {
        if sendsHello {
            send(fd, ["type": "hello", "agentVersion": version, "osType": "windows"])
        }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return }
            buffer.append(contentsOf: chunk[0..<n])
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
                lock.lock()
                receivedCommands.append(obj)
                lock.unlock()
                guard answersRequests else { continue }
                let id = obj["id"] as? String ?? ""
                switch obj["cmd"] as? String {
                case "ping":
                    send(fd, ["type": "pong", "id": id, "agentVersion": version, "osType": "windows"])
                case "exec":
                    send(fd, ["type": "execResult", "id": id, "exitCode": 0, "stdout": "launched E:\\Install-AkronGuestTools.cmd\r\n", "stderr": ""])
                case "setClipboard":
                    lock.lock()
                    clipboard = obj["text"] as? String ?? ""
                    sequence += 1
                    let seq = sequence
                    lock.unlock()
                    send(fd, ["type": "clipboardSet", "id": id, "ok": true, "seq": seq])
                case "getClipboard":
                    lock.lock()
                    let seq = sequence
                    let text = clipboard
                    lock.unlock()
                    var reply: [String: Any] = ["type": "clipboard", "id": id, "seq": seq]
                    if (obj["sinceSeq"] as? String) != String(seq) { reply["text"] = text }
                    send(fd, reply)
                default:
                    break
                }
            }
        }
    }
}

@Suite("Clipboard bridge, guest agent updates & keyboard mapping")
struct ClipboardAndKeyboardTests {
    private func keyEvent(_ chars: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: chars, charactersIgnoringModifiers: chars,
            isARepeat: false, keyCode: keyCode
        )!
    }

    @Test("⌘ editing shortcuts map to guest Ctrl shortcuts; app shortcuts stay on the Mac")
    func editingShortcutMapping() {
        #expect(GuestEditingShortcut.letter(for: keyEvent("v", keyCode: 9, modifiers: .command)) == "v")
        #expect(GuestEditingShortcut.letter(for: keyEvent("c", keyCode: 8, modifiers: .command)) == "c")
        #expect(GuestEditingShortcut.letter(for: keyEvent("a", keyCode: 0, modifiers: .command)) == "a")
        #expect(GuestEditingShortcut.letter(for: keyEvent("z", keyCode: 6, modifiers: [.command, .shift])) == "z")
        // ⌘⇧V is "Type Host Clipboard", ⌃⌘C is Coherence, ⌘Q/⌘N/⌘R belong to the app.
        #expect(GuestEditingShortcut.letter(for: keyEvent("v", keyCode: 9, modifiers: [.command, .shift])) == nil)
        #expect(GuestEditingShortcut.letter(for: keyEvent("c", keyCode: 8, modifiers: [.command, .control])) == nil)
        #expect(GuestEditingShortcut.letter(for: keyEvent("q", keyCode: 12, modifiers: .command)) == nil)
        #expect(GuestEditingShortcut.letter(for: keyEvent("n", keyCode: 45, modifiers: .command)) == nil)
        #expect(GuestEditingShortcut.letter(for: keyEvent("v", keyCode: 9, modifiers: [])) == nil)
        // Caps Lock on: characters arrive upper-case but still map.
        #expect(GuestEditingShortcut.letter(for: keyEvent("V", keyCode: 9, modifiers: [.command, .capsLock])) == "v")
        #expect(RFBKeyMapper.isLetter(0x41) && RFBKeyMapper.isLetter(0x7A))
        #expect(!RFBKeyMapper.isLetter(0x31) && !RFBKeyMapper.isLetter(0xFF0D))
    }

    @Test("GuestAgentClipboard writes and reads the guest clipboard over the agent RPC port")
    func agentClipboardRoundTrip() throws {
        let agent = try MockGuestAgent(version: "2.3.0")
        defer { agent.stop() }

        #expect(GuestAgentClipboard.setText("héllo ✓ from the Mac", rpcPort: agent.port))
        #expect(agent.clipboardText == "héllo ✓ from the Mac")

        let first = try #require(GuestAgentClipboard.snapshot(sinceSequence: nil, rpcPort: agent.port))
        #expect(first.sequence == "1")
        #expect(first.text == "héllo ✓ from the Mac")

        // Unchanged since sequence 1: no text is sent back.
        let unchanged = try #require(GuestAgentClipboard.snapshot(sinceSequence: "1", rpcPort: agent.port))
        #expect(unchanged.sequence == "1")
        #expect(unchanged.text == nil)

        // Nothing listening: fails fast instead of hanging.
        let closedPort = agent.port
        agent.stop()
        #expect(!GuestAgentClipboard.setText("x", rpcPort: closedPort, timeout: 0.5))
        #expect(GuestAgentClipboard.snapshot(sinceSequence: nil, rpcPort: closedPort, timeout: 0.5) == nil)
    }

    @Test("GuestAgentUpdater reads versions over RPC or the Coherence hello and launches the installer")
    func agentUpdaterVersionAndInstaller() throws {
        let rpc = try MockGuestAgent(version: "2.2.0")
        defer { rpc.stop() }
        #expect(GuestAgentUpdater.agentVersion(rpcPort: rpc.port, coherencePort: 0) == "2.2.0")

        // A frozen RPC loop (accepts, never answers) falls back to the Coherence hello banner.
        let frozenRPC = try MockGuestAgent(version: "2.2.0", answersRequests: false)
        let coherence = try MockGuestAgent(version: "2.2.0", sendsHello: true, answersRequests: false)
        defer { frozenRPC.stop(); coherence.stop() }
        #expect(GuestAgentUpdater.agentVersion(rpcPort: frozenRPC.port, coherencePort: coherence.port, timeout: 0.6) == "2.2.0")

        #expect(GuestAgentUpdater.isOutdated("2.2.0"))
        #expect(!GuestAgentUpdater.isOutdated(CoherenceProtocol.currentGuestAgentVersion))
        #expect(!GuestAgentUpdater.isOutdated("2.10.0", current: "2.3.0"))
        #expect(!GuestAgentUpdater.isOutdated("garbage"))

        // RPC answers: one exec that starts only the installer whose agent is the current version.
        #expect(GuestAgentUpdater.launchAgentInstaller(rpcPort: rpc.port, coherencePort: 0, version: "2.3.0"))
        let execs = rpc.commandsSnapshot.filter { $0["cmd"] as? String == "exec" }
        #expect(execs.count == 1)
        let script = execs.first?["command"] as? String ?? ""
        #expect(execs.first?["shell"] as? String == "powershell")
        #expect(script.contains("$AkronAgentVersion = '2.3.0'"))
        #expect(script.contains("Install-AkronGuestTools.cmd"))
        #expect(rpc.commandsSnapshot.allSatisfy { $0["cmd"] as? String != "launchApp" })

        // RPC frozen: launchApp for each candidate drive goes over the Coherence channel instead.
        #expect(GuestAgentUpdater.launchAgentInstaller(rpcPort: frozenRPC.port, coherencePort: coherence.port))
        let viaCoherence = coherence.commandsSnapshot
            .filter { $0["cmd"] as? String == "launchApp" }
            .compactMap { $0["command"] as? String }
        #expect(viaCoherence == ["D", "E", "F", "G", "H"].map { "\($0):\\Install-AkronGuestTools.cmd" })
    }

    @Test("Windows agent 2.3.0 ships clipboard commands and bounded exec waits")
    func windowsAgentScriptContents() {
        let ps1 = UnattendedProvisioner.buildWindowsCoherenceAgentPS1()
        #expect(CoherenceProtocol.currentGuestAgentVersion == "2.3.0")
        #expect(ps1.components(separatedBy: "$AkronAgentVersion = '2.3.0'").count == 3)
        #expect(ps1.contains("public static class AkronClipboard"))
        #expect(ps1.contains("\"setClipboard\" {"))
        #expect(ps1.contains("\"getClipboard\" {"))
        // The Coherence worker also takes clipboard writes and agent updates.
        #expect(ps1.contains("\"setClipboard\" { [AkronClipboard]::SetText"))
        #expect(ps1.components(separatedBy: "\"updateGuestTools\" {").count == 3)
        // exec can no longer block the RPC loop forever.
        #expect(ps1.contains("ReadToEndAsync()"))
        #expect(!ps1.contains(".ReadToEnd()"))
        #expect(ps1.contains("$proc.Kill()"))

        let missing = URL(fileURLWithPath: "/tmp/akron-no-such-\(UUID().uuidString).iso")
        #expect(!UnattendedProvisioner.windowsGuestToolsISOIsCurrent(at: missing))
    }

    @Test("RFBClient asks for guest LED state and keeps the guest Caps Lock matched to the Mac")
    @MainActor
    func capsLockFollowsHost() async throws {
        let sockDir = URL(fileURLWithPath: "/tmp/akron-led-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sockDir) }
        let sockPath = sockDir.appendingPathComponent("vnc.sock").path

        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(listenFD) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sockPath.utf8CString)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                for i in 0..<pathBytes.count { dst[i] = pathBytes[i] }
            }
        }
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(listen(listenFD, 1) == 0)

        let lock = NSLock()
        var encodings: [Int32] = []
        var capsEvents: [Bool] = []
        DispatchQueue.global().async {
            func sendAll(_ fd: Int32, _ bytes: [UInt8]) {
                _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, bytes.count, 0) }
            }
            func recvExact(_ fd: Int32, _ count: Int) -> [UInt8]? {
                var buf = [UInt8](repeating: 0, count: count)
                var off = 0
                while off < count {
                    let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress! + off, count - off, 0) }
                    if n <= 0 { return nil }
                    off += n
                }
                return buf
            }
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            defer { close(fd) }
            sendAll(fd, Array("RFB 003.008\n".utf8)); _ = recvExact(fd, 12)
            sendAll(fd, [1, 1]); _ = recvExact(fd, 1)
            sendAll(fd, [0, 0, 0, 0]); _ = recvExact(fd, 1)
            var serverInit = [UInt8](repeating: 0, count: 24)
            serverInit[0] = 0x03; serverInit[1] = 0x20; serverInit[2] = 0x02; serverInit[3] = 0x58 // 800x600
            sendAll(fd, serverInit)
            var sentLED = false
            while true {
                guard let head = recvExact(fd, 1) else { return }
                switch head[0] {
                case 0: _ = recvExact(fd, 19)
                case 2:
                    guard let hdr = recvExact(fd, 3) else { return }
                    let n = (Int(hdr[1]) << 8) | Int(hdr[2])
                    guard let body = recvExact(fd, n * 4) else { return }
                    lock.lock()
                    for i in 0..<n {
                        let v = (UInt32(body[i * 4]) << 24) | (UInt32(body[i * 4 + 1]) << 16) | (UInt32(body[i * 4 + 2]) << 8) | UInt32(body[i * 4 + 3])
                        encodings.append(Int32(bitPattern: v))
                    }
                    lock.unlock()
                case 3:
                    guard recvExact(fd, 9) != nil else { return }
                    if !sentLED {
                        sentLED = true
                        // FramebufferUpdate with one LEDState (-261) rect: Caps Lock LED on.
                        var msg: [UInt8] = [0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 1]
                        let enc = UInt32(bitPattern: -261)
                        msg += [UInt8(enc >> 24), UInt8((enc >> 16) & 0xFF), UInt8((enc >> 8) & 0xFF), UInt8(enc & 0xFF), 0x04]
                        sendAll(fd, msg)
                    }
                case 4:
                    guard let body = recvExact(fd, 7) else { return }
                    let sym = (UInt32(body[3]) << 24) | (UInt32(body[4]) << 16) | (UInt32(body[5]) << 8) | UInt32(body[6])
                    if sym == 0xFFE5 {
                        lock.lock(); capsEvents.append(body[0] == 1); lock.unlock()
                    }
                case 5: _ = recvExact(fd, 5)
                case 6:
                    guard let hdr = recvExact(fd, 7) else { return }
                    let len = (Int(hdr[3]) << 24) | (Int(hdr[4]) << 16) | (Int(hdr[5]) << 8) | Int(hdr[6])
                    _ = recvExact(fd, len)
                default: return
                }
            }
        }

        let client = RFBClient()
        client.connect(unixSocketPath: sockPath)
        let deadline = Date().addingTimeInterval(3)
        while !client.isConnected && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(client.isConnected)
        try await Task.sleep(nanoseconds: 300_000_000) // LED report arrives

        // Guest LED says Caps on, Mac says off: exactly one Caps Lock tap; a repeat call is a no-op.
        client.syncGuestCapsLock(hostCapsLockOn: false)
        client.syncGuestCapsLock(hostCapsLockOn: false)
        // Mac Caps Lock pressed: guest follows with one more tap.
        client.hostCapsLockToggled(on: true)
        try await Task.sleep(nanoseconds: 1_200_000_000) // also past the 0.8 s LED-probe window
        client.disconnect()

        lock.lock()
        let seenEncodings = encodings
        let seenCaps = capsEvents
        lock.unlock()
        #expect(seenEncodings.contains(-261))
        #expect(seenCaps == [true, false, true, false])
    }
}
