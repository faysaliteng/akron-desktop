import CoreGraphics
import Foundation

public enum CoherenceProtocol {
    public static let currentGuestAgentVersion = "2.1.0"
}

/// Top-level guest application window metadata streamed over VirtIO-Serial (`org.akron.coherence.0`)
/// or the local TCP fallback channel (`127.0.0.1 -> guest:29541`).
public struct CoherenceGuestWindow: Codable, Identifiable, Equatable, Sendable {
    public var hwnd: Int64
    public var title: String
    public var appName: String
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var zOrder: Int
    public var isMinimized: Bool

    public var id: Int64 { hwnd }

    public init(
        hwnd: Int64,
        title: String,
        appName: String,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        zOrder: Int = 0,
        isMinimized: Bool = false
    ) {
        self.hwnd = hwnd
        self.title = title
        self.appName = appName
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.zOrder = zOrder
        self.isMinimized = isMinimized
    }
}

/// JSON message streamed from the guest Coherence & MCP agent to macOS.
public struct CoherenceAgentEnvelope: Codable, Equatable, Sendable {
    public var type: String
    public var agentVersion: String?
    public var osType: String?
    public var screenW: Int?
    public var screenH: Int?
    public var windows: [CoherenceGuestWindow]?
    public var id: String?
    public var exitCode: Int?
    public var stdout: String?
    public var stderr: String?
    public var durationMs: Int?
    public var dataBase64: String?
    public var error: String?

    public init(
        type: String,
        agentVersion: String? = nil,
        osType: String? = nil,
        screenW: Int? = nil,
        screenH: Int? = nil,
        windows: [CoherenceGuestWindow]? = nil,
        id: String? = nil,
        exitCode: Int? = nil,
        stdout: String? = nil,
        stderr: String? = nil,
        durationMs: Int? = nil,
        dataBase64: String? = nil,
        error: String? = nil
    ) {
        self.type = type
        self.agentVersion = agentVersion
        self.osType = osType
        self.screenW = screenW
        self.screenH = screenH
        self.windows = windows
        self.id = id
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.durationMs = durationMs
        self.dataBase64 = dataBase64
        self.error = error
    }
}

/// JSON command sent from macOS Coherence host or MCP server to the guest agent.
public struct CoherenceHostCommand: Codable, Equatable, Sendable {
    public var cmd: String
    public var id: String?
    public var hideTaskbar: Bool?
    public var hwnd: Int64?
    public var x: Int?
    public var y: Int?
    public var width: Int?
    public var height: Int?
    public var command: String?
    public var shell: String?
    public var guestPath: String?
    public var dataBase64: String?
    public var port: Int?

    public init(
        cmd: String,
        id: String? = nil,
        hideTaskbar: Bool? = nil,
        hwnd: Int64? = nil,
        x: Int? = nil,
        y: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        command: String? = nil,
        shell: String? = nil,
        guestPath: String? = nil,
        dataBase64: String? = nil,
        port: Int? = nil
    ) {
        self.cmd = cmd
        self.id = id
        self.hideTaskbar = hideTaskbar
        self.hwnd = hwnd
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.command = command
        self.shell = shell
        self.guestPath = guestPath
        self.dataBase64 = dataBase64
        self.port = port
    }

    public static func setCoherenceChrome(hideTaskbar: Bool) -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "setCoherenceChrome", hideTaskbar: hideTaskbar)
    }

    public static func focusWindow(hwnd: Int64) -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "focusWindow", hwnd: hwnd)
    }

    public static func moveResizeWindow(hwnd: Int64, x: Int, y: Int, width: Int, height: Int) -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "moveResizeWindow", hwnd: hwnd, x: x, y: y, width: width, height: height)
    }

    public static func closeWindow(hwnd: Int64) -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "closeWindow", hwnd: hwnd)
    }

    public static func launchApp(command: String) -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "launchApp", command: command)
    }

    public static func exec(id: String = UUID().uuidString, shell: String = "powershell", command: String) -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "exec", id: id, command: command, shell: shell)
    }

    public static func readFile(id: String = UUID().uuidString, guestPath: String) -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "readFile", id: id, guestPath: guestPath)
    }

    public static func writeFile(id: String = UUID().uuidString, guestPath: String, dataBase64: String) -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "writeFile", id: id, guestPath: guestPath, dataBase64: dataBase64)
    }

    public static func updateGuestTools() -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "updateGuestTools")
    }

    public static func ping(id: String = UUID().uuidString) -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "ping", id: id)
    }

    public static func attachCamera(port: Int) -> CoherenceHostCommand {
        CoherenceHostCommand(cmd: "attachCamera", port: port)
    }

    public func encodedJSONLine() throws -> Data {
        let enc = JSONEncoder()
        var data = try enc.encode(self)
        data.append(0x0A)
        return data
    }
}

/// Incremental UTF-8 NDJSON line parser for VirtIO-Serial / TCP Coherence & Agent RPC streams.
public struct CoherenceLineFramer: Sendable {
    private var buffer = Data()
    private let decoder = JSONDecoder()

    public init() {}

    public mutating func append(_ chunk: Data) -> [CoherenceAgentEnvelope] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var results: [CoherenceAgentEnvelope] = []
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            guard !lineData.isEmpty else { continue }
            if let envelope = try? decoder.decode(CoherenceAgentEnvelope.self, from: lineData) {
                results.append(envelope)
            }
        }
        return results
    }
}

/// Geometry helper clamping guest window bounds into framebuffer space for cropping.
public enum CoherenceCropMath {
    public static func clampedCropRect(
        window: CoherenceGuestWindow,
        framebufferWidth: Int,
        framebufferHeight: Int
    ) -> CGRect? {
        guard !window.isMinimized, framebufferWidth > 0, framebufferHeight > 0 else { return nil }
        let x1 = max(0, min(framebufferWidth, window.x))
        let y1 = max(0, min(framebufferHeight, window.y))
        let x2 = max(0, min(framebufferWidth, window.x + window.width))
        let y2 = max(0, min(framebufferHeight, window.y + window.height))
        let w = x2 - x1
        let h = y2 - y1
        guard w >= 24, h >= 24 else { return nil }
        return CGRect(x: x1, y: y1, width: w, height: h)
    }
}

/// Exact reversible guest <-> macOS coordinate mapper eliminating move/resize scaling drift.
public enum CoherenceCoordinateTransform {
    public static func defaultScale(guestScreenWidth: Int, hostVisibleFrame: CGRect) -> CGFloat {
        guard guestScreenWidth > 0, hostVisibleFrame.width > 0 else { return 1.5 }
        let ratio = CGFloat(guestScreenWidth) / hostVisibleFrame.width
        return max(1.0, min(2.0, ratio))
    }

    public static func guestToHostContentRect(
        guestX: Int,
        guestY: Int,
        guestWidth: Int,
        guestHeight: Int,
        hostVisibleFrame: CGRect,
        scale: CGFloat
    ) -> CGRect {
        let s = max(0.5, scale)
        let w = max(320, min(hostVisibleFrame.width * 0.92, CGFloat(guestWidth) / s))
        let h = max(220, min(hostVisibleFrame.height * 0.88, CGFloat(guestHeight) / s))
        let dx = max(0, min(hostVisibleFrame.width - w, CGFloat(guestX) / s))
        let dy = max(0, min(hostVisibleFrame.height - h, CGFloat(guestY) / s))
        let originX = hostVisibleFrame.minX + dx
        let originY = hostVisibleFrame.maxY - h - dy
        return CGRect(x: originX, y: originY, width: w, height: h)
    }

    public static func hostToGuestRect(
        hostContentRect: CGRect,
        hostVisibleFrame: CGRect,
        scale: CGFloat
    ) -> (x: Int, y: Int, width: Int, height: Int) {
        let s = max(0.5, scale)
        let gx = max(0, Int(((hostContentRect.minX - hostVisibleFrame.minX) * s).rounded()))
        let gy = max(0, Int(((hostVisibleFrame.maxY - hostContentRect.maxY) * s).rounded()))
        let gw = max(320, Int((hostContentRect.width * s).rounded()))
        let gh = max(240, Int((hostContentRect.height * s).rounded()))
        return (gx, gy, gw, gh)
    }
}
