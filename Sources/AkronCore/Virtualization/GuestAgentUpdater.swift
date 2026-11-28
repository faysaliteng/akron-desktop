import Darwin
import Foundation

/// Finds the Akron agent version inside a running Windows guest and starts the agent installer
/// from the Guest Tools disc. Works with older agents too: 2.2.0 can have a frozen RPC loop, so
/// the version also comes from the Coherence `hello` banner and the installer is started with
/// `launchApp`, which every agent version understands.
public enum GuestAgentUpdater {
    /// Drive letters the Guest Tools disc can appear under in Windows.
    static let installerDriveLetters = ["D", "E", "F", "G", "H"]

    /// Agent version reported by the guest, or nil when no agent answers.
    public static func agentVersion(rpcPort: Int, coherencePort: Int, timeout: TimeInterval = 2.0) -> String? {
        if rpcPort > 0,
           let pong = GuestAgentWire.exchange(["cmd": "ping", "id": UUID().uuidString], port: rpcPort, timeout: timeout),
           pong["type"] as? String == "pong",
           let version = pong["agentVersion"] as? String {
            return version
        }
        if coherencePort > 0, let hello = firstLine(port: coherencePort, timeout: timeout) {
            return hello["agentVersion"] as? String
        }
        return nil
    }

    /// True when `version` is older than the agent this build ships.
    public static func isOutdated(_ version: String, current: String = CoherenceProtocol.currentGuestAgentVersion) -> Bool {
        guard let have = SemanticVersion(string: version), let want = SemanticVersion(string: current) else {
            return false
        }
        return have < want
    }

    /// PowerShell run through the agent's `exec`: starts the installer from the one drive whose
    /// agent script is `version`, so a stale Guest Tools disc in another drive is never run.
    static func installerLaunchScript(version: String) -> String {
        #"""
        $marker = "`$AkronAgentVersion = '\#(version)'"
        foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
            if (-not $d.IsReady) { continue }
            $root = $d.RootDirectory.FullName
            $cmd = Join-Path $root 'Install-AkronGuestTools.cmd'
            $ps1 = Join-Path $root 'AkronCoherenceAgent.ps1'
            if ((Test-Path $cmd) -and (Test-Path $ps1) -and (Select-String -Path $ps1 -SimpleMatch $marker -Quiet)) {
                Start-Process -FilePath 'cmd.exe' -ArgumentList "/c `"$cmd`"" -WindowStyle Hidden
                Write-Output "launched $cmd"
                break
            }
        }
        """#
    }

    /// Asks the guest agent to run `Install-AkronGuestTools.cmd` from the mounted Guest Tools disc.
    /// That script copies the new agent into C:\ProgramData\Akron and restarts it. Uses RPC `exec`
    /// when it answers (picks the drive with the current agent), otherwise `launchApp` over the
    /// Coherence channel. Returns false when neither channel accepted it.
    @discardableResult
    public static func launchAgentInstaller(
        rpcPort: Int,
        coherencePort: Int,
        version: String = CoherenceProtocol.currentGuestAgentVersion
    ) -> Bool {
        if rpcPort > 0,
           GuestAgentWire.exchange(["cmd": "ping", "id": UUID().uuidString], port: rpcPort, timeout: 2.0) != nil {
            let request: [String: Any] = [
                "cmd": "exec", "id": UUID().uuidString, "shell": "powershell",
                "command": installerLaunchScript(version: version)
            ]
            if let reply = GuestAgentWire.exchange(request, port: rpcPort, timeout: 25.0),
               reply["type"] as? String == "execResult",
               (reply["stdout"] as? String ?? "").contains("launched ") {
                return true
            }
        }

        guard coherencePort > 0 else { return false }
        let commands = installerDriveLetters.map { ["cmd": "launchApp", "command": "\($0):\\Install-AkronGuestTools.cmd"] }
        let fd = GuestAgentWire.connectLoopback(port: coherencePort, timeout: 2.0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var sentAny = false
        for command in commands {
            if let line = GuestAgentWire.encodeLine(command), GuestAgentWire.writeAll(fd: fd, data: line) {
                sentAny = true
            }
            // The Coherence worker reads one command per loop iteration (~35 ms).
            usleep(250_000)
        }
        usleep(1_000_000)
        return sentAny
    }

    private static func firstLine(port: Int, timeout: TimeInterval) -> [String: Any]? {
        let fd = GuestAgentWire.connectLoopback(port: port, timeout: timeout)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            if let nl = buffer.firstIndex(of: 0x0A) {
                return try? JSONSerialization.jsonObject(with: buffer[buffer.startIndex..<nl]) as? [String: Any]
            }
        }
        return nil
    }
}
