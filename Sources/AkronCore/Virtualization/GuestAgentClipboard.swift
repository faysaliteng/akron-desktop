import Darwin
import Foundation

/// Reads and writes the guest clipboard through the Akron guest agent (`setClipboard` /
/// `getClipboard`, agent v2.3.0+). Used for guests that have no SPICE clipboard agent, such as
/// Windows 11 ARM64, so ⌘C/⌘V and right-click Copy/Paste work the same as with SPICE.
public enum GuestAgentClipboard {
    public struct Snapshot: Sendable {
        public let sequence: String
        /// nil when the guest clipboard did not change since the sequence passed in, or holds no text.
        public let text: String?
    }

    /// Writes `text` to the guest clipboard over the RPC port. Returns false when the agent did not
    /// confirm (not installed, older than 2.3.0, or busy), in which case callers can fall back.
    public static func setText(_ text: String, rpcPort: Int, timeout: TimeInterval = 1.5) -> Bool {
        guard rpcPort > 0 else { return false }
        let request: [String: Any] = ["cmd": "setClipboard", "id": UUID().uuidString, "text": text]
        guard let reply = GuestAgentWire.exchange(request, port: rpcPort, timeout: timeout) else { return false }
        return reply["type"] as? String == "clipboardSet" && (reply["ok"] as? Bool ?? false)
    }

    /// Fire-and-forget write over the Coherence channel, for agents whose RPC loop is busy.
    public static func sendTextOverCoherence(_ text: String, coherencePort: Int) {
        guard coherencePort > 0,
              let line = GuestAgentWire.encodeLine(["cmd": "setClipboard", "text": text]) else { return }
        let fd = GuestAgentWire.connectLoopback(port: coherencePort, timeout: 1.0)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        _ = GuestAgentWire.writeAll(fd: fd, data: line)
        // Give the agent a moment to read the line before the socket closes.
        usleep(150_000)
    }

    /// Reads the guest clipboard. Returns nil when the agent is unreachable or does not support it.
    public static func snapshot(sinceSequence: String?, rpcPort: Int, timeout: TimeInterval = 1.5) -> Snapshot? {
        guard rpcPort > 0 else { return nil }
        var request: [String: Any] = ["cmd": "getClipboard", "id": UUID().uuidString]
        if let sinceSequence { request["sinceSeq"] = sinceSequence }
        guard let reply = GuestAgentWire.exchange(request, port: rpcPort, timeout: timeout),
              reply["type"] as? String == "clipboard" else { return nil }
        let seq: String
        if let n = reply["seq"] as? NSNumber {
            seq = n.stringValue
        } else {
            seq = reply["seq"] as? String ?? ""
        }
        return Snapshot(sequence: seq, text: reply["text"] as? String)
    }
}

/// Line-delimited JSON over the loopback ports QEMU forwards to the guest agent.
enum GuestAgentWire {

    static func encodeLine(_ object: [String: Any]) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        data.append(0x0A)
        return data
    }

    /// Sends one JSON line and returns the first JSON reply line that is not a `hello` banner.
    static func exchange(_ request: [String: Any], port: Int, timeout: TimeInterval) -> [String: Any]? {
        guard let line = encodeLine(request) else { return nil }
        let fd = connectLoopback(port: port, timeout: timeout)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        guard writeAll(fd: fd, data: line) else { return nil }

        let deadline = Date().addingTimeInterval(timeout)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while Date() < deadline {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let obj = try? JSONSerialization.jsonObject(with: Data(lineData)) as? [String: Any] else { continue }
                if obj["type"] as? String == "hello" { continue }
                return obj
            }
        }
        return nil
    }

    static func connectLoopback(port: Int, timeout: TimeInterval) -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        let secs = Int(timeout)
        var tv = timeval(tv_sec: secs, tv_usec: Int32((timeout - Double(secs)) * 1_000_000))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var nosig: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base + sent, data.count - sent, 0)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}
