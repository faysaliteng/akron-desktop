import AppKit
import CoreGraphics
import Foundation

public struct RFBFrameBufferData: Sendable {
    public let width: Int
    public let height: Int
    public let pixelData: Data
    public let generation: UInt64

    public init(width: Int, height: Int, pixelData: Data, generation: UInt64) {
        self.width = width
        self.height = height
        self.pixelData = pixelData
        self.generation = generation
    }
}

private final class RFBTransport: @unchecked Sendable {
    private var shouldRun = false
    private var activeSocketPath = ""
    private let stateLock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.akron.rfb.io", qos: .userInteractive)
    private let sendQueue = DispatchQueue(label: "com.akron.rfb.send", qos: .userInteractive)
    private var activeFD: Int32 = -1
    private let fdLock = NSLock()
    private let writeLock = NSLock()

    var onStateChange: (@Sendable (_ connected: Bool, _ width: Int, _ height: Int, _ error: String?) -> Void)?
    var onFrame: (@Sendable (_ image: CGImage, _ rawPixels: Data, _ width: Int, _ height: Int) -> Void)?
    var onCursor: (@Sendable (_ cursor: NSCursor?) -> Void)?
    var onServerCutText: (@Sendable (_ text: String) -> Void)?
    var onExtendedDesktopSupport: (@Sendable (_ supported: Bool, _ screenID: UInt32, _ flags: UInt32) -> Void)?
    /// Guest keyboard LEDs from QEMU's LED-state pseudo-encoding (bit 0 Scroll, bit 1 Num, bit 2 Caps).
    var onLEDState: (@Sendable (_ state: UInt8) -> Void)?

    func connect(unixSocketPath: String) {
        stateLock.lock()
        if shouldRun && activeSocketPath == unixSocketPath {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        disconnect()
        stateLock.lock()
        shouldRun = true
        activeSocketPath = unixSocketPath
        stateLock.unlock()

        ioQueue.async { [weak self] in
            self?.outerLoop(socketPath: unixSocketPath)
        }
    }

    func disconnect() {
        stateLock.lock()
        shouldRun = false
        activeSocketPath = ""
        stateLock.unlock()

        fdLock.lock()
        let fd = activeFD
        activeFD = -1
        fdLock.unlock()
        if fd >= 0 {
            // Only wake the reader; runLoop's defer is the single owner of close(). Closing here
            // too double-closed the descriptor, which could hit a reused fd (QMP, clipboard, ...).
            Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    @discardableResult
    private func writeSynchronized(fd: Int32, data: Data) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        return Self.writeBytes(fd: fd, data: data)
    }

    func sendPacket(_ packet: Data) {
        sendQueue.async { [weak self] in
            guard let self else { return }
            self.fdLock.lock()
            let fd = self.activeFD
            self.fdLock.unlock()
            guard fd >= 0 else { return }
            if !self.writeSynchronized(fd: fd, data: packet) {
                Darwin.shutdown(fd, SHUT_RDWR)
            }
        }
    }

    private func isRunning() -> Bool {
        stateLock.lock()
        let val = shouldRun
        stateLock.unlock()
        return val
    }

    private func outerLoop(socketPath: String) {
        while isRunning() {
            runLoop(socketPath: socketPath)
            if isRunning() {
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
    }

    private func runLoop(socketPath: String) {
        var fd: Int32 = -1
        let deadline = Date().addingTimeInterval(20.0)
        while isRunning() && Date() < deadline {
            if FileManager.default.fileExists(atPath: socketPath),
               let connected = Self.openUnixSocket(path: socketPath) {
                fd = connected
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        guard fd >= 0 else {
            onStateChange?(false, 0, 0, "Timed out connecting to display socket.")
            return
        }

        fdLock.lock()
        activeFD = fd
        fdLock.unlock()

        defer {
            fdLock.lock()
            if activeFD == fd {
                activeFD = -1
            }
            fdLock.unlock()
            Darwin.close(fd)
            onStateChange?(false, 0, 0, nil)
        }

        // 1. ProtocolVersion handshake
        guard let verData = Self.readExact(fd: fd, count: 12) else { return }
        let serverVer = String(decoding: verData, as: UTF8.self)
        let is38 = serverVer.contains("003.008")
        let is37 = serverVer.contains("003.007")
        guard writeSynchronized(fd: fd, data: Data("RFB 003.008\n".utf8)) else { return }

        // 2. Security negotiation (expect None = 1)
        if is38 || is37 {
            guard let countData = Self.readExact(fd: fd, count: 1) else { return }
            let nTypes = Int(countData[0])
            guard nTypes > 0, let types = Self.readExact(fd: fd, count: nTypes), types.contains(1) else {
                return
            }
            guard writeSynchronized(fd: fd, data: Data([1])) else { return }
            if is38 {
                guard let res = Self.readExact(fd: fd, count: 4), Self.u32BE(res, 0) == 0 else { return }
            }
        } else {
            guard let secType = Self.readExact(fd: fd, count: 4), Self.u32BE(secType, 0) == 1 else { return }
        }

        // 3. ClientInit (shared=1) & ServerInit
        guard writeSynchronized(fd: fd, data: Data([1])) else { return }
        guard let initHdr = Self.readExact(fd: fd, count: 24) else { return }
        var width = Int(Self.u16BE(initHdr, 0))
        var height = Int(Self.u16BE(initHdr, 2))
        let nameLen = Int(Self.u32BE(initHdr, 20))
        if nameLen > 0 {
            _ = Self.readExact(fd: fd, count: nameLen)
        }

        // 4. Request little-endian 32bpp BGRX matching macOS CoreGraphics native layout
        var pf = Data(count: 20)
        pf[0] = 0 // SetPixelFormat
        pf[4] = 32
        pf[5] = 24
        pf[6] = 0
        pf[7] = 1
        pf[8] = 0; pf[9] = 255
        pf[10] = 0; pf[11] = 255
        pf[12] = 0; pf[13] = 255
        pf[14] = 16
        pf[15] = 8
        pf[16] = 0
        guard writeSynchronized(fd: fd, data: pf) else { return }

        // 5. SetEncodings: CopyRect (1), Raw (0), ExtendedDesktopSize (-308), DesktopSize (-223), RichCursor (-239),
        //    LEDState (-261). Advertising LEDState turns off QEMU's own Caps Lock guessing ("lock key
        //    sync"), which drifts out of step with the guest and inverts typed case; the client then
        //    matches the guest's real Caps Lock LED to the Mac's instead.
        let encodings: [Int32] = [1, 0, -308, -223, -239, -261]
        var enc = Data(capacity: 4 + encodings.count * 4)
        enc.append(2)
        enc.append(0)
        var encCount = UInt16(encodings.count).bigEndian
        enc.append(Data(bytes: &encCount, count: 2))
        for e in encodings {
            var be = e.bigEndian
            enc.append(Data(bytes: &be, count: 4))
        }
        guard writeSynchronized(fd: fd, data: enc) else { return }

        onStateChange?(true, width, height, nil)

        var pixelBuffer = [UInt8](repeating: 0, count: max(1, width * height * 4))
        var incremental: UInt8 = 0

        while isRunning() {
            var req = Data(capacity: 10)
            req.append(3)
            req.append(incremental)
            var x0 = UInt16(0).bigEndian
            var y0 = UInt16(0).bigEndian
            var wBE = UInt16(clamping: width).bigEndian
            var hBE = UInt16(clamping: height).bigEndian
            req.append(Data(bytes: &x0, count: 2))
            req.append(Data(bytes: &y0, count: 2))
            req.append(Data(bytes: &wBE, count: 2))
            req.append(Data(bytes: &hBE, count: 2))
            guard writeSynchronized(fd: fd, data: req) else { break }

            incremental = 1

            var gotUpdate = false
            while !gotUpdate && isRunning() {
                guard let msgHead = Self.readExact(fd: fd, count: 1) else { return }
                switch msgHead[0] {
                case 0: // FramebufferUpdate
                    guard let hdr = Self.readExact(fd: fd, count: 3) else { return }
                    let numRects = Int(Self.u16BE(hdr, 1))
                    var dirty = false
                    var resized = false
                    for _ in 0..<numRects {
                        guard let rectHdr = Self.readExact(fd: fd, count: 12) else { return }
                        let rx = Int(Self.u16BE(rectHdr, 0))
                        let ry = Int(Self.u16BE(rectHdr, 2))
                        let rw = Int(Self.u16BE(rectHdr, 4))
                        let rh = Int(Self.u16BE(rectHdr, 6))
                        let encoding = Int32(bitPattern: Self.u32BE(rectHdr, 8))

                        if encoding == -308 { // ExtendedDesktopSize
                            guard let extHdr = Self.readExact(fd: fd, count: 4) else { return }
                            let numScreens = Int(extHdr[0])
                            var firstScreenID: UInt32 = 0
                            var firstScreenFlags: UInt32 = 0
                            if numScreens > 0 {
                                guard let screensData = Self.readExact(fd: fd, count: numScreens * 16) else { return }
                                firstScreenID = Self.u32BE(screensData, 0)
                                firstScreenFlags = Self.u32BE(screensData, 12)
                            }
                            onExtendedDesktopSupport?(true, firstScreenID, firstScreenFlags)
                            if rw > 0 && rh > 0 && (rw != width || rh != height) {
                                width = rw
                                height = rh
                                pixelBuffer = [UInt8](repeating: 0, count: width * height * 4)
                                incremental = 0
                                resized = true
                            }
                        } else if encoding == -261 { // LEDState
                            guard let led = Self.readExact(fd: fd, count: 1) else { return }
                            onLEDState?(led[0])
                        } else if encoding == -223 { // DesktopSize
                            if rw > 0 && rh > 0 && (rw != width || rh != height) {
                                width = rw
                                height = rh
                                pixelBuffer = [UInt8](repeating: 0, count: width * height * 4)
                                incremental = 0
                                resized = true
                            }
                        } else if encoding == -239 { // RichCursor
                            if rw > 0 && rh > 0 {
                                let pxLen = rw * rh * 4
                                let maskStride = (rw + 7) / 8
                                let maskLen = maskStride * rh
                                guard let cursorPixels = Self.readExact(fd: fd, count: pxLen),
                                      let maskData = Self.readExact(fd: fd, count: maskLen) else { return }
                                if let nsCursor = Self.makeRichCursor(
                                    pixels: cursorPixels,
                                    mask: maskData,
                                    width: rw,
                                    height: rh,
                                    hotX: rx,
                                    hotY: ry
                                ) {
                                    onCursor?(nsCursor)
                                }
                            } else {
                                onCursor?(nil)
                            }
                        } else if encoding == 1 { // CopyRect
                            guard let cr = Self.readExact(fd: fd, count: 4) else { return }
                            let srcX = Int(Self.u16BE(cr, 0))
                            let srcY = Int(Self.u16BE(cr, 2))
                            if rw > 0 && rh > 0 &&
                               srcX + rw <= width && srcY + rh <= height &&
                               rx + rw <= width && ry + rh <= height {
                                let stride = width * 4
                                let rowBytes = rw * 4
                                var scratch = [UInt8](repeating: 0, count: rh * rowBytes)
                                for row in 0..<rh {
                                    let sOff = (srcY + row) * stride + srcX * 4
                                    scratch.replaceSubrange((row * rowBytes)..<((row + 1) * rowBytes), with: pixelBuffer[sOff..<(sOff + rowBytes)])
                                }
                                for row in 0..<rh {
                                    let dOff = (ry + row) * stride + rx * 4
                                    pixelBuffer.replaceSubrange(dOff..<(dOff + rowBytes), with: scratch[(row * rowBytes)..<((row + 1) * rowBytes)])
                                }
                                dirty = true
                            }
                        } else if encoding == 0 { // Raw
                            let byteCount = rw * rh * 4
                            guard let rectPixels = Self.readExact(fd: fd, count: byteCount) else { return }
                            if rx + rw <= width && ry + rh <= height && rw > 0 && rh > 0 {
                                rectPixels.withUnsafeBytes { rawSrc in
                                    guard let src = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return }
                                    let stride = width * 4
                                    let rowBytes = rw * 4
                                    for row in 0..<rh {
                                        let dstOffset = (ry + row) * stride + rx * 4
                                        let srcOffset = row * rowBytes
                                        memcpy(&pixelBuffer[dstOffset], src + srcOffset, rowBytes)
                                    }
                                }
                                dirty = true
                            }
                        } else {
                            return
                        }
                    }

                    if resized {
                        onStateChange?(true, width, height, nil)
                    }
                    if dirty && width > 0 && height > 0,
                       let cgImage = Self.makeCGImage(buffer: pixelBuffer, width: width, height: height) {
                        onFrame?(cgImage, Data(pixelBuffer), width, height)
                    }
                    gotUpdate = true

                case 1: // SetColourMapEntries
                    guard let hdr = Self.readExact(fd: fd, count: 5) else { return }
                    let colors = Int(Self.u16BE(hdr, 3))
                    if colors > 0 {
                        _ = Self.readExact(fd: fd, count: colors * 6)
                    }

                case 2: // Bell
                    break

                case 3: // ServerCutText
                    guard let hdr = Self.readExact(fd: fd, count: 7) else { return }
                    let len = Int(Self.u32BE(hdr, 3))
                    if len > 0 {
                        guard let textData = Self.readExact(fd: fd, count: len) else { return }
                        let str = String(data: textData, encoding: .utf8)
                            ?? String(data: textData, encoding: .isoLatin1)
                            ?? ""
                        let cleaned = str.replacingOccurrences(of: "\0", with: "")
                        if !cleaned.isEmpty {
                            onServerCutText?(cleaned)
                        }
                    }

                default:
                    return
                }
            }

            Thread.sleep(forTimeInterval: 0.008)
        }
    }

    private static func makeRichCursor(
        pixels: Data,
        mask: Data,
        width: Int,
        height: Int,
        hotX: Int,
        hotY: Int
    ) -> NSCursor? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let maskStride = (width + 7) / 8
        for y in 0..<height {
            for x in 0..<width {
                let pOff = (y * width + x) * 4
                let mByte = mask[y * maskStride + (x / 8)]
                let visible = ((mByte >> (7 - (x % 8))) & 1) != 0
                rgba[pOff] = pixels[pOff]
                rgba[pOff + 1] = pixels[pOff + 1]
                rgba[pOff + 2] = pixels[pOff + 2]
                rgba[pOff + 3] = visible ? 255 : 0
            }
        }
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let cgImg = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else { return nil }
        let nsImg = NSImage(cgImage: cgImg, size: NSSize(width: width, height: height))
        let clampedHotX = CGFloat(max(0, min(width - 1, hotX)))
        let clampedHotY = CGFloat(max(0, min(height - 1, hotY)))
        return NSCursor(image: nsImg, hotSpot: NSPoint(x: clampedHotX, y: clampedHotY))
    }

    private static func makeCGImage(buffer: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(buffer)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func openUnixSocket(path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var bufSize: Int32 = 262_144
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            return nil
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: bytes.count) { dst in
                for i in 0..<bytes.count { dst[i] = bytes[i] }
            }
        }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    private static func writeBytes(fd: Int32, data: Data) -> Bool {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress! + sent, data.count - sent, 0)
            }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        guard count >= 0 else { return nil }
        if count == 0 { return Data() }
        var buf = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress! + offset, count - offset, 0)
            }
            if n <= 0 { return nil }
            offset += n
        }
        return Data(buf)
    }

    private static func u16BE(_ data: Data, _ offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func u32BE(_ data: Data, _ offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) |
        (UInt32(data[offset + 1]) << 16) |
        (UInt32(data[offset + 2]) << 8) |
        UInt32(data[offset + 3])
    }
}

/// Pure-Swift RFB 3.8 client connecting to QEMU's local UNIX-domain VNC socket (`vnc.sock`)
/// with CopyRect, RichCursor, and bidirectional host <-> guest clipboard sync.
@MainActor
public final class RFBClient: ObservableObject {
    @Published public private(set) var currentImage: CGImage?
    @Published public private(set) var latestFrameBuffer: RFBFrameBufferData?
    @Published public private(set) var framebufferWidth: Int = 0
    @Published public private(set) var framebufferHeight: Int = 0
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var frameCount: Int = 0
    @Published public private(set) var estimatedFPS: Int = 0
    @Published public private(set) var guestCursor: NSCursor?
    @Published public private(set) var supportsDynamicResize: Bool = false
    @Published public private(set) var lastError: String?

    public var clipboardSyncEnabled: Bool = true
    private let transport = RFBTransport()
    private var framesInWindow = 0
    private var windowStart = Date()
    private var lastSyncedChangeCount = NSPasteboard.general.changeCount
    /// Guest Caps Lock as last reported by its keyboard LED (nil until QEMU reports it).
    private var guestCapsLockOn: Bool?

    // Clipboard bridge through the Akron guest agent, for guests without a SPICE clipboard agent.
    /// Agent RPC port forwarded to guest:29542 (0 = none).
    public var guestAgentRPCPort: Int = 0
    /// Agent Coherence port forwarded to guest:29541 (0 = none), used only as a write fallback.
    public var guestAgentCoherencePort: Int = 0
    /// Reports whether the guest's SPICE clipboard agent is connected (QMP `query-chardev`).
    public var spiceClipboardProbe: (@Sendable () -> Bool?)?
    /// true once the agent answered a clipboard request; false after it repeatedly did not.
    public private(set) var guestAgentClipboardAvailable: Bool?
    public private(set) var spiceClipboardOpen: Bool?
    private var lastGuestClipboardSequence: String?
    private var guestClipboardPollInFlight = false
    private var guestClipboardPollFailures = 0
    private var clipboardTick = 0
    private let clipboardQueue = DispatchQueue(label: "com.akron.rfb.clipboard", qos: .userInitiated)
    private var primaryScreenID: UInt32 = 0
    private var primaryScreenFlags: UInt32 = 0
    private var generationCounter: UInt64 = 0

    public init() {
        transport.onStateChange = { [weak self] connected, width, height, err in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasConnected = self.isConnected
                self.isConnected = connected
                if connected && !wasConnected {
                    self.guestCapsLockOn = nil
                    self.requestGuestLEDStateSoon()
                }
                if !connected {
                    self.estimatedFPS = 0
                    self.guestCursor = nil
                    self.supportsDynamicResize = false
                    self.primaryScreenID = 0
                    self.primaryScreenFlags = 0
                }
                if width > 0 && height > 0 {
                    self.framebufferWidth = width
                    self.framebufferHeight = height
                }
                if let err {
                    self.lastError = err
                }
            }
        }
        transport.onExtendedDesktopSupport = { [weak self] supported, screenID, flags in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.supportsDynamicResize = supported
                self.primaryScreenID = screenID
                self.primaryScreenFlags = flags
            }
        }
        transport.onFrame = { [weak self] image, rawPixels, width, height in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.framebufferWidth = width
                self.framebufferHeight = height
                self.currentImage = image
                self.generationCounter &+= 1
                self.latestFrameBuffer = RFBFrameBufferData(
                    width: width,
                    height: height,
                    pixelData: rawPixels,
                    generation: self.generationCounter
                )
                self.frameCount &+= 1
                self.framesInWindow += 1
                let elapsed = Date().timeIntervalSince(self.windowStart)
                if elapsed >= 1.0 {
                    self.estimatedFPS = Int((Double(self.framesInWindow) / elapsed).rounded())
                    self.framesInWindow = 0
                    self.windowStart = Date()
                }
            }
        }
        transport.onLEDState = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.guestCapsLockOn = (state & 0x04) != 0
            }
        }
        transport.onCursor = { [weak self] cursor in
            Task { @MainActor [weak self] in
                self?.guestCursor = cursor
            }
        }
        transport.onServerCutText = { [weak self] text in
            Task { @MainActor [weak self] in
                guard let self, self.clipboardSyncEnabled else { return }
                let pb = NSPasteboard.general
                if pb.string(forType: .string) != text {
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                    self.lastSyncedChangeCount = pb.changeCount
                }
            }
        }
    }

    public func connect(unixSocketPath: String) {
        lastError = nil
        lastSyncedChangeCount = NSPasteboard.general.changeCount
        transport.connect(unixSocketPath: unixSocketPath)
    }

    public func disconnect() {
        transport.disconnect()
        isConnected = false
        estimatedFPS = 0
        guestCursor = nil
        supportsDynamicResize = false
        primaryScreenID = 0
        primaryScreenFlags = 0
    }

    public func requestGuestResolution(width: Int, height: Int) {
        let w = max(800, min(4096, width & ~1))
        let h = max(600, min(2560, height & ~1))
        guard isConnected, supportsDynamicResize else { return }

        var packet = Data(capacity: 24)
        packet.append(251) // SetDesktopSize
        packet.append(0)
        var wBE = UInt16(w).bigEndian
        var hBE = UInt16(h).bigEndian
        packet.append(Data(bytes: &wBE, count: 2))
        packet.append(Data(bytes: &hBE, count: 2))
        packet.append(1) // number-of-screens
        packet.append(0) // padding
        var idBE = primaryScreenID.bigEndian
        var xBE = UInt16(0).bigEndian
        var yBE = UInt16(0).bigEndian
        var flagsBE = primaryScreenFlags.bigEndian
        packet.append(Data(bytes: &idBE, count: 4))
        packet.append(Data(bytes: &xBE, count: 2))
        packet.append(Data(bytes: &yBE, count: 2))
        packet.append(Data(bytes: &wBE, count: 2))
        packet.append(Data(bytes: &hBE, count: 2))
        packet.append(Data(bytes: &flagsBE, count: 4))
        transport.sendPacket(packet)
    }

    public func typeTextAsKeystrokes(_ text: String) {
        guard isConnected, !text.isEmpty else { return }
        syncGuestCapsLock(hostCapsLockOn: false)
        let shiftedPunctuation = Set("~!@#$%^&*()_+{}|:\"<>?")
        let snapshot = String(text.prefix(4096))
        Task {
            for scalar in snapshot.unicodeScalars {
                let code = scalar.value
                let keysym: UInt32
                var needsShift = false
                switch code {
                case 0x0A, 0x0D:
                    keysym = 0xFF0D
                case 0x09:
                    keysym = 0xFF09
                case 0x20...0x7E:
                    keysym = code
                    if (code >= 0x41 && code <= 0x5A) || shiftedPunctuation.contains(Character(scalar)) {
                        needsShift = true
                    }
                default:
                    continue
                }
                if needsShift {
                    self.sendKeyEvent(down: true, keysym: 0xFFE1)
                }
                self.sendKeyEvent(down: true, keysym: keysym)
                self.sendKeyEvent(down: false, keysym: keysym)
                if needsShift {
                    self.sendKeyEvent(down: false, keysym: 0xFFE1)
                }
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
    }

    /// Toggles the guest's Caps Lock when its LED disagrees with the Mac's Caps Lock, so typed
    /// letters come out in the case the Mac shows. No-op until the guest has reported its LEDs.
    public func syncGuestCapsLock(hostCapsLockOn: Bool) {
        guard isConnected, let guestOn = guestCapsLockOn, guestOn != hostCapsLockOn else { return }
        sendKeyEvent(down: true, keysym: 0xFFE5)
        sendKeyEvent(down: false, keysym: 0xFFE5)
        guestCapsLockOn = hostCapsLockOn
    }

    /// Called when the Mac's Caps Lock key toggles. Matches the guest to the Mac when the guest LED
    /// is known; otherwise forwards the key so the guest still toggles along with the Mac.
    public func hostCapsLockToggled(on hostCapsLockOn: Bool) {
        guard isConnected else { return }
        if guestCapsLockOn == nil {
            sendKeyEvent(down: true, keysym: 0xFFE5)
            sendKeyEvent(down: false, keysym: 0xFFE5)
        } else {
            syncGuestCapsLock(hostCapsLockOn: hostCapsLockOn)
        }
    }

    /// QEMU reports LEDs only when they change, so toggle Caps Lock twice (no net change) to make the
    /// guest report its current state when none arrived on connect.
    private func requestGuestLEDStateSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.isConnected, self.guestCapsLockOn == nil else { return }
            for _ in 0..<2 {
                self.sendKeyEvent(down: true, keysym: 0xFFE5)
                self.sendKeyEvent(down: false, keysym: 0xFFE5)
            }
        }
    }

    /// True when Mac clipboard text can reach the guest clipboard (SPICE agent or Akron agent).
    /// Unknown counts as true so a paste is never turned into typing on a guess.
    public var guestCanReceiveClipboard: Bool {
        if spiceClipboardOpen == true || guestAgentClipboardAvailable == true { return true }
        if spiceClipboardOpen == false && guestAgentClipboardAvailable == false { return false }
        return guestAgentRPCPort == 0 && spiceClipboardOpen == nil
    }

    /// Called about once a second while the console is open: copies guest clipboard changes to the
    /// Mac (via the Akron agent) and refreshes which clipboard channels the guest has.
    public func tickGuestClipboard() {
        guard isConnected, clipboardSyncEnabled else { return }
        clipboardTick &+= 1
        if clipboardTick % 5 == 1, let probe = spiceClipboardProbe {
            clipboardQueue.async { [weak self] in
                let open = probe()
                Task { @MainActor [weak self] in
                    if let open { self?.spiceClipboardOpen = open }
                }
            }
        }
        // Back off to every 5 s while the agent does not answer (not installed or older than 2.3.0).
        if guestAgentClipboardAvailable == false && clipboardTick % 5 != 0 { return }
        pollGuestClipboard()
    }

    /// Reads the guest clipboard now (e.g. right after ⌘C/⌘X was sent to the guest).
    public func pollGuestClipboard() {
        let port = guestAgentRPCPort
        guard isConnected, clipboardSyncEnabled, port > 0, !guestClipboardPollInFlight else { return }
        guestClipboardPollInFlight = true
        let since = lastGuestClipboardSequence
        clipboardQueue.async { [weak self] in
            let snap = GuestAgentClipboard.snapshot(sinceSequence: since, rpcPort: port)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.guestClipboardPollInFlight = false
                guard let snap else {
                    self.guestClipboardPollFailures += 1
                    if self.guestClipboardPollFailures >= 2 { self.guestAgentClipboardAvailable = false }
                    return
                }
                self.guestClipboardPollFailures = 0
                self.guestAgentClipboardAvailable = true
                let isFirstRead = self.lastGuestClipboardSequence == nil
                self.lastGuestClipboardSequence = snap.sequence
                // The first read only records where the guest clipboard is; it never overwrites
                // what the Mac clipboard already holds when the console opens.
                guard !isFirstRead, let text = snap.text, !text.isEmpty else { return }
                let pb = NSPasteboard.general
                if pb.string(forType: .string) != text {
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                    self.lastSyncedChangeCount = pb.changeCount
                }
            }
        }
    }

    /// Sends the Mac clipboard text to the guest if it changed since the last sync.
    /// Returns true when new text was sent; `completion` runs once the guest should have it
    /// (immediately when nothing changed).
    @discardableResult
    public func syncHostClipboardIfNeeded(completion: (@MainActor () -> Void)? = nil) -> Bool {
        guard isConnected, clipboardSyncEnabled else { completion?(); return false }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastSyncedChangeCount else { completion?(); return false }
        lastSyncedChangeCount = pb.changeCount
        guard let str = pb.string(forType: .string), !str.isEmpty else { completion?(); return false }
        pushTextToGuestAgent(str, completion: completion)
        let data = Data(str.prefix(64 * 1024).utf8)
        var packet = Data(capacity: 8 + data.count)
        packet.append(6) // ClientCutText
        packet.append(contentsOf: [0, 0, 0])
        var lenBE = UInt32(data.count).bigEndian
        packet.append(Data(bytes: &lenBE, count: 4))
        packet.append(data)
        transport.sendPacket(packet)
        return true
    }

    private func pushTextToGuestAgent(_ text: String, completion: (@MainActor () -> Void)?) {
        let rpc = guestAgentRPCPort
        let coherence = guestAgentCoherencePort
        guard (rpc > 0 || coherence > 0) && guestAgentClipboardAvailable != false else {
            // Only the SPICE path: give the guest agent a moment to take the new clipboard.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { MainActor.assumeIsolated { completion?() } }
            return
        }
        let payload = String(text.prefix(4 * 1024 * 1024))
        clipboardQueue.async { [weak self] in
            let ok = GuestAgentClipboard.setText(payload, rpcPort: rpc)
            if !ok {
                GuestAgentClipboard.sendTextOverCoherence(payload, coherencePort: coherence)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                MainActor.assumeIsolated {
                    if ok { self?.guestAgentClipboardAvailable = true }
                    completion?()
                }
            }
        }
    }

    public func sendPointerEvent(buttonMask: UInt8, x: UInt16, y: UInt16) {
        var packet = Data(capacity: 6)
        packet.append(5)
        packet.append(buttonMask)
        var xBE = x.bigEndian
        var yBE = y.bigEndian
        packet.append(Data(bytes: &xBE, count: 2))
        packet.append(Data(bytes: &yBE, count: 2))
        transport.sendPacket(packet)
    }

    public func sendKeyEvent(down: Bool, keysym: UInt32) {
        var packet = Data(capacity: 8)
        packet.append(4)
        packet.append(down ? 1 : 0)
        packet.append(0)
        packet.append(0)
        var symBE = keysym.bigEndian
        packet.append(Data(bytes: &symBE, count: 4))
        transport.sendPacket(packet)
    }
}

/// Tracks active X11 keysyms by macOS virtual keyCode so releasing `Shift` before a character key
/// always sends `keyUp` for the original shifted keysym instead of leaving the key stuck repeating.
public struct KeysymReleaseTracker: Sendable {
    public private(set) var pressedByKeyCode: [UInt16: UInt32] = [:]

    public init() {}

    public mutating func keyDown(
        keyCode: UInt16,
        keysym: UInt32,
        isRepeat: Bool
    ) -> (releasePrevious: UInt32?, press: UInt32) {
        if let existing = pressedByKeyCode[keyCode] {
            if isRepeat {
                return (nil, existing)
            }
            if existing != keysym {
                pressedByKeyCode[keyCode] = keysym
                return (existing, keysym)
            }
            return (nil, existing)
        }
        pressedByKeyCode[keyCode] = keysym
        return (nil, keysym)
    }

    public mutating func keyUp(keyCode: UInt16, fallbackKeysym: UInt32?) -> UInt32? {
        pressedByKeyCode.removeValue(forKey: keyCode) ?? fallbackKeysym
    }

    public mutating func releaseAll() -> [UInt32] {
        let active = Array(pressedByKeyCode.values)
        pressedByKeyCode.removeAll()
        return active
    }
}

/// Shared macOS NSEvent -> X11 keysym mapper for both Console and Coherence canvases.
public enum RFBKeyMapper {
    public static func isLetter(_ keysym: UInt32) -> Bool {
        (keysym >= 0x41 && keysym <= 0x5A) || (keysym >= 0x61 && keysym <= 0x7A)
    }

    public static func keysym(for event: NSEvent) -> UInt32? {
        switch event.keyCode {
        case 36, 76: return 0xFF0D
        case 48: return 0xFF09
        case 51: return 0xFF08
        case 53: return 0xFF1B
        case 49: return 0x0020
        case 117: return 0xFFFF
        case 123: return 0xFF51
        case 124: return 0xFF53
        case 125: return 0xFF54
        case 126: return 0xFF52
        case 115: return 0xFF50
        case 119: return 0xFF57
        case 116: return 0xFF55
        case 121: return 0xFF56
        case 122: return 0xFFBE
        case 120: return 0xFFBF
        case 99:  return 0xFFC0
        case 118: return 0xFFC1
        case 96:  return 0xFFC2
        case 97:  return 0xFFC3
        case 98:  return 0xFFC4
        case 100: return 0xFFC5
        case 101: return 0xFFC6
        case 109: return 0xFFC7
        case 103: return 0xFFC8
        case 111: return 0xFFC9
        default:
            if let scalar = event.characters?.unicodeScalars.first {
                let v = scalar.value
                if v >= 0x20 && v <= 0x7E {
                    return v
                }
            }
            if let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first {
                let v = scalar.value
                if v >= 0x20 && v <= 0x7E {
                    return v
                }
            }
            return nil
        }
    }
}

/// ⌘ shortcuts the console turns into Ctrl shortcuts for the guest. Only plain ⌘ (or ⌘⇧ for redo)
/// with these letters; Akron Desktop's own menu shortcuts (⌘N, ⌘L, ⌘R, ⌘⇧V, ...) stay on the Mac.
public enum GuestEditingShortcut {
    public static let letters: Set<Character> = ["a", "c", "v", "x", "z", "y", "f", "s"]

    public static func letter(for event: NSEvent) -> Character? {
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard mods.contains(.command),
              let chars = event.charactersIgnoringModifiers?.lowercased(),
              chars.count == 1, let letter = chars.first, letters.contains(letter) else {
            return nil
        }
        if mods == [.command] { return letter }
        if mods == [.command, .shift] && letter == "z" { return letter }
        return nil
    }
}
