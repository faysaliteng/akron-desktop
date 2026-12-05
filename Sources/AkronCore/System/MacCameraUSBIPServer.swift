import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Darwin
import Foundation

/// Host video capture device discovered via `AVFoundation` on any Apple Silicon Mac.
public struct HostCameraDevice: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let uniqueID: String
    public let localizedName: String
    public let manufacturer: String
    public let isBuiltIn: Bool
    public let isContinuityOrExternal: Bool

    public init(
        uniqueID: String,
        localizedName: String,
        manufacturer: String = "Apple Inc.",
        isBuiltIn: Bool,
        isContinuityOrExternal: Bool
    ) {
        self.id = uniqueID
        self.uniqueID = uniqueID
        self.localizedName = localizedName
        self.manufacturer = manufacturer
        self.isBuiltIn = isBuiltIn
        self.isContinuityOrExternal = isContinuityOrExternal
    }
}

/// Captures frames on-demand from any Apple Silicon Mac built-in camera, Continuity iPhone Camera,
/// or external webcam via `AVFoundation`, and exposes a byte-exact USB/IP v1.1.1 (`0x0111`)
/// High-Speed UVC 1.0/1.1 Bulk MJPEG device over localhost TCP (`10.0.2.2:<port>` inside QEMU SLIRP).
public final class MacCameraUSBIPServer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {

    // MARK: - Host Camera Discovery

    public static func availableCameras() -> [HostCameraDevice] {
        var deviceTypes: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if #available(macOS 14.0, *) {
            deviceTypes.append(.continuityCamera)
            deviceTypes.append(.deskViewCamera)
        }
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        let mapped = session.devices.map { dev in
            let isBuiltIn = dev.deviceType == .builtInWideAngleCamera || dev.deviceType == .deskViewCamera
            return HostCameraDevice(
                uniqueID: dev.uniqueID,
                localizedName: dev.localizedName,
                manufacturer: dev.manufacturer.isEmpty ? "Apple Inc." : dev.manufacturer,
                isBuiltIn: isBuiltIn,
                isContinuityOrExternal: !isBuiltIn
            )
        }
        return mapped.sorted { lhs, rhs in
            if lhs.isBuiltIn != rhs.isBuiltIn { return lhs.isBuiltIn }
            return lhs.localizedName.localizedCaseInsensitiveCompare(rhs.localizedName) == .orderedAscending
        }
    }

    public static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .video)
    }

    public static func microphoneAuthorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func requestCameraPermissionIfNeeded() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .authorized { return true }
        if status == .notDetermined {
            return await AVCaptureDevice.requestAccess(for: .video)
        }
        return false
    }

    public static func requestMicrophonePermissionIfNeeded() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized { return true }
        if status == .notDetermined {
            return await AVCaptureDevice.requestAccess(for: .audio)
        }
        return false
    }

    // MARK: - Server State

    public private(set) var boundPort: Int = 0
    public private(set) var isRunning: Bool = false

    private let stateLock = NSLock()
    private var preferredDeviceID: String?
    private var listenFD: Int32 = -1
    private var clientFDs: Set<Int32> = []
    private var acceptQueue = DispatchQueue(label: "com.akron.camera.usbip.accept", qos: .userInitiated)
    private let streamQueue = DispatchQueue(label: "com.akron.camera.usbip.stream", qos: .userInteractive)
    private let captureQueue = DispatchQueue(label: "com.akron.camera.avfoundation", qos: .userInteractive)

    // AVFoundation capture
    private var captureSession: AVCaptureSession?
    private var activeVideoOutput: AVCaptureVideoDataOutput?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let frameLock = NSLock()
    private var latestJPEGFrame: Data?
    private var latestFrameTimestamp: TimeInterval = 0
    private var frameCounter: UInt64 = 0

    // UVC streaming state
    private var selectedFrameIndex: UInt8 = 1 // 1 = 1280x720, 2 = 640x480
    private var frameIDBit: UInt8 = 0
    private var currentTxFrame: Data?
    private var currentTxOffset: Int = 0
    private var lastFrameSendTime: UInt64 = 0

    // Pending Bulk IN URBs if async or queued
    private var activeStreamFD: Int32 = -1
    private var activeCameraUsers: Int = 0

    public override init() {
        super.init()
    }

    deinit {
        stopFromDeinit()
    }

    // MARK: - Lifecycle

    @discardableResult
    public func start(preferredPort: Int = 3240, preferredDeviceID: String? = nil) throws -> Int {
        stop()

        stateLock.lock()
        self.preferredDeviceID = preferredDeviceID
        self.selectedFrameIndex = 1
        self.frameIDBit = 0
        self.currentTxFrame = nil
        self.currentTxOffset = 0
        stateLock.unlock()

        let fd = try bindListeningSocket(preferredPort: preferredPort)
        let actualPort = Self.sockaddrPort(fd: fd)

        stateLock.lock()
        self.listenFD = fd
        self.boundPort = actualPort
        self.isRunning = true
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        return actualPort
    }

    public func switchCamera(deviceUniqueID: String?) {
        stateLock.lock()
        self.preferredDeviceID = deviceUniqueID
        let shouldRestartCapture = (captureSession != nil)
        stateLock.unlock()

        if shouldRestartCapture {
            captureQueue.async { [weak self] in
                self?.restartCaptureSessionLocked()
            }
        }
    }

    public func stop() {
        let oldSession = teardownSocketsLocked()
        if let oldSession {
            captureQueue.async {
                if oldSession.isRunning { oldSession.stopRunning() }
                for input in oldSession.inputs { oldSession.removeInput(input) }
                for output in oldSession.outputs { oldSession.removeOutput(output) }
            }
        }
    }

    private func stopFromDeinit() {
        let oldSession = teardownSocketsLocked()
        if let oldSession, oldSession.isRunning {
            oldSession.stopRunning()
        }
    }

    private func teardownSocketsLocked() -> AVCaptureSession? {
        stateLock.lock()
        isRunning = false
        let lfd = listenFD
        listenFD = -1
        boundPort = 0
        let fds = clientFDs
        clientFDs.removeAll()
        activeCameraUsers = 0
        let oldSession = captureSession
        captureSession = nil
        activeVideoOutput = nil
        stateLock.unlock()

        frameLock.lock()
        latestJPEGFrame = nil
        frameLock.unlock()

        if lfd >= 0 {
            Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        for cfd in fds {
            // handleClient's defer owns close(); closing here as well double-closed the fd.
            Darwin.shutdown(cfd, SHUT_RDWR)
        }
        return oldSession
    }

    // MARK: - On-Demand AVFoundation Capture

    private func ensureCaptureStarted() {
        stateLock.lock()
        activeCameraUsers += 1
        let alreadyRunning = (captureSession != nil)
        stateLock.unlock()
        if !alreadyRunning {
            captureQueue.async { [weak self] in
                self?.startCaptureSessionLocked()
            }
        }
    }

    private func releaseCaptureUsage() {
        stateLock.lock()
        activeCameraUsers = max(0, activeCameraUsers - 1)
        let idle = (activeCameraUsers == 0)
        stateLock.unlock()
        if idle {
            captureQueue.async { [weak self] in
                self?.stopCaptureSessionLocked()
            }
        }
    }

    private func startCaptureSessionLocked() {
        guard captureSession == nil else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            return
        }

        stateLock.lock()
        let prefID = preferredDeviceID
        stateLock.unlock()

        guard let device = resolveAVCaptureDevice(preferredUniqueID: prefID) else {
            return
        }

        let session = AVCaptureSession()
        session.beginConfiguration()
        if session.canSetSessionPreset(.hd1280x720) {
            session.sessionPreset = .hd1280x720
        } else if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        }

        guard let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            return
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: captureQueue)

        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            return
        }
        session.addOutput(output)
        session.commitConfiguration()
        session.startRunning()

        self.captureSession = session
        self.activeVideoOutput = output
    }

    private func stopCaptureSessionLocked() {
        if let session = captureSession {
            if session.isRunning {
                session.stopRunning()
            }
            for input in session.inputs { session.removeInput(input) }
            for output in session.outputs { session.removeOutput(output) }
        }
        captureSession = nil
        activeVideoOutput = nil
        frameLock.lock()
        latestJPEGFrame = nil
        frameLock.unlock()
    }

    private func restartCaptureSessionLocked() {
        stopCaptureSessionLocked()
        stateLock.lock()
        let needed = (activeCameraUsers > 0)
        stateLock.unlock()
        if needed {
            startCaptureSessionLocked()
        }
    }

    private func resolveAVCaptureDevice(preferredUniqueID: String?) -> AVCaptureDevice? {
        let cameras = Self.availableCameras()
        if let preferredUniqueID, !preferredUniqueID.isEmpty,
           let exact = AVCaptureDevice(uniqueID: preferredUniqueID) {
            return exact
        }
        if let firstBuiltIn = cameras.first(where: \.isBuiltIn),
           let dev = AVCaptureDevice(uniqueID: firstBuiltIn.uniqueID) {
            return dev
        }
        if let firstAny = cameras.first,
           let dev = AVCaptureDevice(uniqueID: firstAny.uniqueID) {
            return dev
        }
        return AVCaptureDevice.default(for: .video)
    }

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        stateLock.lock()
        let fIdx = selectedFrameIndex
        stateLock.unlock()

        let targetWidth: CGFloat = (fIdx == 2) ? 640 : 1280
        let targetHeight: CGFloat = (fIdx == 2) ? 480 : 720

        var image = CIImage(cvPixelBuffer: pixelBuffer)
        let ext = image.extent
        if ext.width > 0 && ext.height > 0 && (abs(ext.width - targetWidth) > 2 || abs(ext.height - targetHeight) > 2) {
            let sx = targetWidth / ext.width
            let sy = targetHeight / ext.height
            image = image.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }

        let cs = CGColorSpaceCreateDeviceRGB()
        let opts: [CIImageRepresentationOption: Any] = [
            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.78
        ]
        guard let jpeg = ciContext.jpegRepresentation(of: image, colorSpace: cs, options: opts),
              jpeg.count > 128 else {
            return
        }

        frameLock.lock()
        latestJPEGFrame = jpeg
        latestFrameTimestamp = Date().timeIntervalSince1970
        frameCounter &+= 1
        frameLock.unlock()
    }

    /// Returns either the newest live camera JPEG frame or a valid baseline JFIF standby frame.
    private func fetchCurrentMJPEGFrame() -> Data {
        frameLock.lock()
        let cached = latestJPEGFrame
        let ts = latestFrameTimestamp
        let fNum = frameCounter
        frameLock.unlock()

        if let cached, (Date().timeIntervalSince1970 - ts) < 1.5 {
            return cached
        }
        let dim = (selectedFrameIndex == 2) ? (w: 640, h: 480) : (w: 1280, h: 720)
        return Self.renderStandbyJPEG(width: dim.w, height: dim.h, tick: Int(fNum))
    }

    public static func renderStandbyJPEG(width: Int, height: Int, tick: Int = 0) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return Data()
        }

        // Rich dark emerald-carbon backdrop matching Akron Desktop aesthetic
        ctx.setFillColor(CGColor(red: 0.04, green: 0.07, blue: 0.06, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Animated emerald pulse stripe
        let phase = CGFloat((tick * 17) % max(1, width))
        ctx.setFillColor(CGColor(red: 0.06, green: 0.72, blue: 0.50, alpha: 0.25))
        ctx.fill(CGRect(x: 0, y: CGFloat(height) * 0.45, width: CGFloat(width), height: 3))
        ctx.setFillColor(CGColor(red: 0.20, green: 0.83, blue: 0.60, alpha: 0.85))
        ctx.fill(CGRect(x: phase, y: CGFloat(height) * 0.44, width: 120, height: 6))

        // Subtle center reticle badge
        let boxW = CGFloat(width) * 0.52
        let boxH = CGFloat(height) * 0.28
        let rect = CGRect(x: (CGFloat(width) - boxW) * 0.5, y: (CGFloat(height) - boxH) * 0.5, width: boxW, height: boxH)
        ctx.setFillColor(CGColor(red: 0.07, green: 0.13, blue: 0.10, alpha: 0.92))
        ctx.fill(rect)
        ctx.setStrokeColor(CGColor(red: 0.06, green: 0.72, blue: 0.50, alpha: 0.9))
        ctx.setLineWidth(2)
        ctx.stroke(rect)

        guard let cgImg = ctx.makeImage() else { return Data() }
        let rep = NSBitmapImageRep(cgImage: cgImg)
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.80]) ?? Data()
    }

    // MARK: - Socket Listener & Client Loop

    private func bindListeningSocket(preferredPort: Int) throws -> Int32 {
        let candidates = preferredPort > 0 ? [preferredPort, 0] : [0]
        for port in candidates {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindRes == 0 && Darwin.listen(fd, 8) == 0 {
                return fd
            }
            Darwin.close(fd)
        }
        throw POSIXError(.EADDRINUSE)
    }

    private static func sockaddrPort(fd: Int32) -> Int {
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let res = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard res == 0 else { return 0 }
        return Int(UInt16(bigEndian: bound.sin_port))
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            stateLock.lock()
            let active = isRunning
            stateLock.unlock()
            guard active else { break }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if cfd < 0 {
                if errno == EINTR { continue }
                break
            }

            var noDelay: Int32 = 1
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
            var noSigPipe: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            stateLock.lock()
            clientFDs.insert(cfd)
            stateLock.unlock()

            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                self?.handleClient(fd: cfd)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer {
            stateLock.lock()
            clientFDs.remove(fd)
            let wasStreamingFD = (activeStreamFD == fd)
            if wasStreamingFD { activeStreamFD = -1 }
            stateLock.unlock()
            if wasStreamingFD {
                releaseCaptureUsage()
            }
            Darwin.close(fd)
        }

        // Read op_common (8 bytes: version BE16, code BE16, status BE32)
        guard let opHeader = readExact(fd: fd, count: 8) else { return }
        let version = readUInt16BE(opHeader, at: 0)
        let code = readUInt16BE(opHeader, at: 2)
        guard version == 0x0111 || version == 0x0110 else { return }

        switch code {
        case 0x8005: // OP_REQ_DEVLIST
            trySendAll(fd: fd, data: buildDevListReply())
            return

        case 0x8003: // OP_REQ_IMPORT
            guard let busidRaw = readExact(fd: fd, count: 32) else { return }
            let busid = String(decoding: busidRaw.prefix(while: { $0 != 0 }), as: UTF8.self)
            guard busid == "1-1" else {
                trySendAll(fd: fd, data: buildCommonHeader(version: version, code: 0x0003, status: 4 /* ST_NODEV */))
                return
            }
            var reply = buildCommonHeader(version: version, code: 0x0003, status: 0)
            reply.append(buildUSBIPUSBDevice())
            guard trySendAll(fd: fd, data: reply) else { return }

            stateLock.lock()
            let prev = activeStreamFD
            activeStreamFD = fd
            currentTxFrame = nil
            currentTxOffset = 0
            stateLock.unlock()
            if prev == -1 {
                ensureCaptureStarted()
            }

            runURBTransferLoop(fd: fd)

        default:
            return
        }
    }

    // MARK: - USB/IP Descriptors & Handshake Payloads

    private func buildCommonHeader(version: UInt16 = 0x0111, code: UInt16, status: UInt32) -> Data {
        var d = Data()
        appendBE16(&d, version)
        appendBE16(&d, code)
        appendBE32(&d, status)
        return d
    }

    private func buildUSBIPUSBDevice() -> Data {
        var d = Data(capacity: 312)
        var pathBytes = Array("/sys/devices/platform/akron_uvc/usb1/1-1".utf8.prefix(255))
        pathBytes.append(contentsOf: repeatElement(0, count: 256 - pathBytes.count))
        d.append(contentsOf: pathBytes)

        var busBytes = Array("1-1".utf8.prefix(31))
        busBytes.append(contentsOf: repeatElement(0, count: 32 - busBytes.count))
        d.append(contentsOf: busBytes)

        appendBE32(&d, 1)      // busnum
        appendBE32(&d, 2)      // devnum
        appendBE32(&d, 3)      // USB_SPEED_HIGH
        appendBE16(&d, 0x05AC) // idVendor (Apple Inc.)
        appendBE16(&d, 0x8514) // idProduct (Virtual FaceTime HD Camera)
        appendBE16(&d, 0x0100) // bcdDevice
        d.append(0xEF)         // bDeviceClass (Miscellaneous)
        d.append(0x02)         // bDeviceSubClass (Common Class)
        d.append(0x01)         // bDeviceProtocol (IAD)
        d.append(1)            // bConfigurationValue
        d.append(1)            // bNumConfigurations
        d.append(2)            // bNumInterfaces
        return d
    }

    private func buildDevListReply() -> Data {
        var d = buildCommonHeader(version: 0x0111, code: 0x0005, status: 0)
        appendBE32(&d, 1) // ndev = 1
        d.append(buildUSBIPUSBDevice())
        // 2 interfaces: VC (0x0E/0x01/0x00) and VS (0x0E/0x02/0x00)
        d.append(contentsOf: [0x0E, 0x01, 0x00, 0x00])
        d.append(contentsOf: [0x0E, 0x02, 0x00, 0x00])
        return d
    }

    // MARK: - URB Transfer Loop (`CMD_SUBMIT` / `CMD_UNLINK`)

    private func runURBTransferLoop(fd: Int32) {
        let sendLock = NSLock()
        let unlinkedLock = NSLock()
        var unlinkedSeqnums = Set<UInt32>()

        while true {
            guard let hdr = readExact(fd: fd, count: 48) else { break }
            let command = readUInt32BE(hdr, at: 0)
            let seqnum = readUInt32BE(hdr, at: 4)
            let devid = readUInt32BE(hdr, at: 8)
            let direction = readUInt32BE(hdr, at: 12)
            let ep = readUInt32BE(hdr, at: 16)

            if command == 2 { // CMD_UNLINK
                let unlinkTarget = readUInt32BE(hdr, at: 20)
                unlinkedLock.lock()
                unlinkedSeqnums.insert(unlinkTarget)
                unlinkedLock.unlock()

                let reply = buildRetUnlink(seqnum: seqnum, devid: devid, direction: direction, ep: ep, status: 0)
                sendLock.lock()
                let ok = trySendAll(fd: fd, data: reply)
                sendLock.unlock()
                if !ok { break }
                continue
            }

            guard command == 1 else { break } // CMD_SUBMIT

            let transferLength = Int(readInt32BE(hdr, at: 24))
            let setup = Data(hdr[40..<48])

            var outData = Data()
            if direction == 0 && transferLength > 0 {
                guard let payload = readExact(fd: fd, count: transferLength) else { break }
                outData = payload
            }

            if ep == 0 {
                let (status, inData) = handleControlURB(direction: direction, setup: setup, outData: outData)
                let actual = (direction == 1) ? inData.count : transferLength
                let reply = buildRetSubmit(
                    seqnum: seqnum,
                    devid: devid,
                    direction: direction,
                    ep: ep,
                    status: status,
                    actualLength: Int32(actual),
                    payload: (direction == 1) ? inData : Data()
                )
                sendLock.lock()
                let ok = trySendAll(fd: fd, data: reply)
                sendLock.unlock()
                if !ok { break }
            } else if ep == 1 && direction == 1 {
                streamQueue.async { [weak self] in
                    guard let self else { return }
                    unlinkedLock.lock()
                    let wasCancelled = unlinkedSeqnums.remove(seqnum) != nil
                    unlinkedLock.unlock()
                    if wasCancelled { return }

                    let maxLen = max(2, transferLength)
                    let payload = self.nextUVCBulkChunk(maxPayloadBytes: maxLen)
                    let reply = self.buildRetSubmit(
                        seqnum: seqnum,
                        devid: devid,
                        direction: direction,
                        ep: ep,
                        status: 0,
                        actualLength: Int32(payload.count),
                        payload: payload
                    )
                    sendLock.lock()
                    _ = self.trySendAll(fd: fd, data: reply)
                    sendLock.unlock()
                }
            } else {
                let reply = buildRetSubmit(
                    seqnum: seqnum,
                    devid: devid,
                    direction: direction,
                    ep: ep,
                    status: -32, // -EPIPE
                    actualLength: 0,
                    payload: Data()
                )
                sendLock.lock()
                let ok = trySendAll(fd: fd, data: reply)
                sendLock.unlock()
                if !ok { break }
            }
        }
    }

    private func buildRetSubmit(
        seqnum: UInt32,
        devid: UInt32,
        direction: UInt32,
        ep: UInt32,
        status: Int32,
        actualLength: Int32,
        payload: Data
    ) -> Data {
        var d = Data(capacity: 48 + payload.count)
        appendBE32(&d, 3) // RET_SUBMIT
        appendBE32(&d, seqnum)
        appendBE32(&d, devid)
        appendBE32(&d, direction)
        appendBE32(&d, ep)
        appendBE32(&d, UInt32(bitPattern: status))
        appendBE32(&d, UInt32(bitPattern: actualLength))
        appendBE32(&d, 0) // start_frame
        appendBE32(&d, UInt32(bitPattern: -1)) // number_of_packets (-1 for non-isoch)
        appendBE32(&d, 0) // error_count
        d.append(contentsOf: repeatElement(0, count: 8))
        if !payload.isEmpty {
            d.append(payload)
        }
        return d
    }

    private func buildRetUnlink(seqnum: UInt32, devid: UInt32, direction: UInt32, ep: UInt32, status: Int32) -> Data {
        var d = Data(capacity: 48)
        appendBE32(&d, 4) // RET_UNLINK
        appendBE32(&d, seqnum)
        appendBE32(&d, devid)
        appendBE32(&d, direction)
        appendBE32(&d, ep)
        appendBE32(&d, UInt32(bitPattern: status))
        d.append(contentsOf: repeatElement(0, count: 24))
        return d
    }

    // MARK: - USB Standard & UVC Control Handler

    private func handleControlURB(direction: UInt32, setup: Data, outData: Data) -> (status: Int32, response: Data) {
        guard setup.count == 8 else { return (-22, Data()) }
        let bmRequestType = setup[0]
        let bRequest = setup[1]
        let wValue = UInt16(setup[2]) | (UInt16(setup[3]) << 8)
        let wIndex = UInt16(setup[4]) | (UInt16(setup[5]) << 8)
        let wLength = Int(UInt16(setup[6]) | (UInt16(setup[7]) << 8))

        let reqTypeClass = (bmRequestType & 0x60)

        // Standard Device / Interface / Endpoint Requests (0x00)
        if reqTypeClass == 0x00 {
            switch bRequest {
            case 0x06: // GET_DESCRIPTOR
                let descType = UInt8((wValue >> 8) & 0xFF)
                let descIndex = UInt8(wValue & 0xFF)
                switch descType {
                case 0x01: // DEVICE
                    return (0, Data(buildDeviceDescriptor().prefix(wLength)))
                case 0x02: // CONFIGURATION
                    return (0, Data(buildConfigDescriptor().prefix(wLength)))
                case 0x03: // STRING
                    if let s = buildStringDescriptor(index: descIndex) {
                        return (0, Data(s.prefix(wLength)))
                    }
                    return (-32, Data())
                case 0x06: // DEVICE_QUALIFIER
                    let qual = Data([10, 0x06, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 1, 0])
                    return (0, Data(qual.prefix(wLength)))
                default:
                    return (-32, Data())
                }

            case 0x00: // GET_STATUS
                return (0, Data([0x00, 0x00].prefix(wLength)))

            case 0x08: // GET_CONFIGURATION
                return (0, Data([0x01].prefix(wLength)))

            case 0x0A: // GET_INTERFACE
                return (0, Data([0x00].prefix(wLength)))

            case 0x09, // SET_CONFIGURATION
                 0x0B: // SET_INTERFACE
                return (0, Data())

            case 0x01: // CLEAR_FEATURE (e.g. ENDPOINT_HALT)
                stateLock.lock()
                currentTxFrame = nil
                currentTxOffset = 0
                stateLock.unlock()
                return (0, Data())

            default:
                return (0, Data())
            }
        }

        // UVC Class-Specific Requests (0x20: 0x21 OUT / 0xA1 IN)
        if reqTypeClass == 0x20 {
            let interfaceNum = UInt8(wIndex & 0xFF)
            let cs = UInt8((wValue >> 8) & 0xFF)

            if interfaceNum == 1 && (cs == 0x01 || cs == 0x02) { // VS_PROBE_CONTROL / VS_COMMIT_CONTROL
                if bRequest == 0x01 && direction == 0 { // SET_CUR
                    if outData.count >= 4 {
                        let requestedFrame = outData[3]
                        stateLock.lock()
                        selectedFrameIndex = (requestedFrame == 2) ? 2 : 1
                        stateLock.unlock()
                    }
                    if cs == 0x02 { // VS_COMMIT_CONTROL
                        ensureCaptureStarted()
                    }
                    return (0, Data())
                } else if bRequest == 0x81 || bRequest == 0x82 || bRequest == 0x83 || bRequest == 0x87 {
                    return (0, Data(buildProbeCommitControl(frameIndex: selectedFrameIndex).prefix(wLength)))
                } else if bRequest == 0x86 { // GET_INFO
                    return (0, Data([0x03].prefix(wLength)))
                } else if bRequest == 0x85 { // GET_LEN
                    return (0, Data([26, 0x00].prefix(wLength)))
                }
            }

            if interfaceNum == 0 {
                if cs == 0x02 && (bRequest == 0x81 || bRequest == 0x87) { // VC_REQUEST_ERROR_CODE_CONTROL
                    return (0, Data([0x00].prefix(wLength)))
                }
                if bRequest == 0x86 {
                    return (0, Data([0x03].prefix(wLength)))
                }
            }

            if bRequest == 0x86 {
                return (0, Data([0x01].prefix(wLength)))
            }
            return (-32, Data())
        }

        return (-32, Data())
    }

    // MARK: - UVC 1.0/1.1 High-Speed Bulk Descriptors

    public func buildDeviceDescriptor() -> Data {
        return Data([
            18,          // bLength
            0x01,        // bDescriptorType = DEVICE
            0x00, 0x02,  // bcdUSB = 2.00
            0xEF,        // bDeviceClass = Misc
            0x02,        // bDeviceSubClass = Common
            0x01,        // bDeviceProtocol = IAD
            64,          // bMaxPacketSize0
            0xAC, 0x05,  // idVendor = 0x05AC
            0x14, 0x85,  // idProduct = 0x8514
            0x00, 0x01,  // bcdDevice = 1.00
            1,           // iManufacturer
            2,           // iProduct
            3,           // iSerialNumber
            1            // bNumConfigurations
        ])
    }

    public func buildConfigDescriptor() -> Data {
        // Class-specific VideoControl sub-tree
        let inputTerminal = Data([
            18, 0x24, 0x02,       // CS_INTERFACE, VC_INPUT_TERMINAL
            1,                    // bTerminalID
            0x01, 0x02,           // wTerminalType = ITT_CAMERA (0x0201)
            0,                    // bAssocTerminal
            0,                    // iTerminal
            0x00, 0x00,           // wObjectiveFocalLengthMin
            0x00, 0x00,           // wObjectiveFocalLengthMax
            0x00, 0x00,           // wOcularFocalLength
            3,                    // bControlSize
            0x00, 0x00, 0x00      // bmControls
        ])
        let processingUnit = Data([
            11, 0x24, 0x05,       // CS_INTERFACE, VC_PROCESSING_UNIT
            2,                    // bUnitID
            1,                    // bSourceID = Input Terminal 1
            0x00, 0x00,           // wMaxMultiplier
            2,                    // bControlSize
            0x00, 0x00,           // bmControls
            0                     // iProcessing
        ])
        let outputTerminal = Data([
            9, 0x24, 0x03,        // CS_INTERFACE, VC_OUTPUT_TERMINAL
            3,                    // bTerminalID
            0x01, 0x01,           // wTerminalType = TT_STREAMING (0x0101)
            0,                    // bAssocTerminal
            2,                    // bSourceID = Processing Unit 2
            0                     // iTerminal
        ])
        let vcTotal = 13 + inputTerminal.count + processingUnit.count + outputTerminal.count // 51
        let vcHeader = Data([
            13, 0x24, 0x01,       // CS_INTERFACE, VC_HEADER
            0x00, 0x01,           // bcdUVC = 1.00
            UInt8(vcTotal & 0xFF), UInt8((vcTotal >> 8) & 0xFF),
            0x80, 0xC3, 0xC9, 0x01, // dwClockFrequency = 30,000,000 Hz
            1,                    // bInCollection = 1 VS interface
            1                     // baInterfaceNr(1) = Interface 1
        ])

        // Class-specific VideoStreaming sub-tree (MJPEG 1280x720 + 640x480 @ 30fps)
        let mjpegFormat = Data([
            11, 0x24, 0x06,       // CS_INTERFACE, VS_FORMAT_MJPEG
            1,                    // bFormatIndex
            2,                    // bNumFrameDescriptors
            1,                    // bmFlags (fixed size samples)
            1,                    // bDefaultFrameIndex
            16, 9,                // bAspectRatioX, bAspectRatioY
            0,                    // bmInterlaceFlags
            0                     // bCopyProtect
        ])
        let frame720p = buildMJPEGFrameDescriptor(frameIndex: 1, width: 1280, height: 720, maxFrameBytes: 1_843_200, minBitRate: 147_456_000, maxBitRate: 221_184_000)
        let frame480p = buildMJPEGFrameDescriptor(frameIndex: 2, width: 640, height: 480, maxFrameBytes: 614_400, minBitRate: 36_864_000, maxBitRate: 73_728_000)
        let colorMatching = Data([
            6, 0x24, 0x0D,        // CS_INTERFACE, VS_COLORFORMAT
            1,                    // bColorPrimaries (BT.709 sRGB)
            1,                    // bTransferCharacteristics (BT.709)
            4                     // bMatrixCoefficients (SMPTE 170M)
        ])
        let vsTotal = 14 + mjpegFormat.count + frame720p.count + frame480p.count + colorMatching.count // 91
        let vsInputHeader = Data([
            14, 0x24, 0x01,       // CS_INTERFACE, VS_INPUT_HEADER
            1,                    // bNumFormats
            UInt8(vsTotal & 0xFF), UInt8((vsTotal >> 8) & 0xFF),
            0x81,                 // bEndpointAddress = Bulk IN EP1
            0,                    // bmInfo
            3,                    // bTerminalLink = Output Terminal 3
            0,                    // bStillCaptureMethod
            0,                    // bTriggerSupport
            0,                    // bTriggerUsage
            1,                    // bControlSize
            0x00                  // bmaControls
        ])

        var body = Data()
        // Interface Association Descriptor
        body.append(contentsOf: [8, 0x0B, 0, 2, 0x0E, 0x03, 0x00, 2])
        // Interface 0: VideoControl (Alt 0)
        body.append(contentsOf: [9, 0x04, 0, 0, 0, 0x0E, 0x01, 0x00, 2])
        body.append(vcHeader)
        body.append(inputTerminal)
        body.append(processingUnit)
        body.append(outputTerminal)
        // Interface 1: VideoStreaming (Alt 0 ONLY for Bulk endpoints per UVC spec §2.4.3)
        body.append(contentsOf: [9, 0x04, 1, 0, 1, 0x0E, 0x02, 0x00, 2])
        body.append(vsInputHeader)
        body.append(mjpegFormat)
        body.append(frame720p)
        body.append(frame480p)
        body.append(colorMatching)
        // High-Speed Bulk IN Endpoint 0x81 (wMaxPacketSize = 512)
        body.append(contentsOf: [7, 0x05, 0x81, 0x02, 0x00, 0x02, 0x00])

        let grandTotal = 9 + body.count
        var cfg = Data([
            9, 0x02,
            UInt8(grandTotal & 0xFF), UInt8((grandTotal >> 8) & 0xFF),
            2,                    // bNumInterfaces
            1,                    // bConfigurationValue
            0,                    // iConfiguration
            0x80,                 // bmAttributes (bus-powered)
            250                   // bMaxPower (500 mA)
        ])
        cfg.append(body)
        return cfg
    }

    private func buildMJPEGFrameDescriptor(
        frameIndex: UInt8,
        width: UInt16,
        height: UInt16,
        maxFrameBytes: UInt32,
        minBitRate: UInt32,
        maxBitRate: UInt32
    ) -> Data {
        var d = Data([
            30, 0x24, 0x07,       // CS_INTERFACE, VS_FRAME_MJPEG
            frameIndex,           // bFrameIndex
            0x00                  // bmCapabilities
        ])
        appendLE16(&d, width)
        appendLE16(&d, height)
        appendLE32(&d, minBitRate)
        appendLE32(&d, maxBitRate)
        appendLE32(&d, maxFrameBytes)
        appendLE32(&d, 333_333)   // dwDefaultFrameInterval (30 fps = 333,333 * 100ns)
        d.append(1)               // bFrameIntervalType = 1 discrete
        appendLE32(&d, 333_333)   // dwFrameInterval[1]
        return d
    }

    private func buildStringDescriptor(index: UInt8) -> Data? {
        if index == 0 {
            return Data([4, 0x03, 0x09, 0x04])
        }
        let text: String
        switch index {
        case 1: text = "Apple Inc."
        case 2:
            stateLock.lock()
            let prefID = preferredDeviceID
            stateLock.unlock()
            if let dev = resolveAVCaptureDevice(preferredUniqueID: prefID) {
                text = String(dev.localizedName.prefix(48))
            } else {
                text = "Mac FaceTime HD Camera"
            }
        case 3: text = "AKRONCAM0001" // 12 chars (< 16 SERIAL_BUFSZ)
        default: return nil
        }
        let utf16 = Array(text.utf16)
        let totalLen = min(254, 2 + utf16.count * 2)
        var d = Data(capacity: totalLen)
        d.append(UInt8(totalLen))
        d.append(0x03)
        for cu in utf16.prefix((totalLen - 2) / 2) {
            appendLE16(&d, cu)
        }
        return d
    }

    private func buildProbeCommitControl(frameIndex: UInt8) -> Data {
        let maxFrameSize: UInt32 = (frameIndex == 2) ? 614_400 : 1_843_200
        var d = Data(capacity: 34)
        appendLE16(&d, 0x0001)       // bmHint
        d.append(1)                  // bFormatIndex
        d.append(frameIndex)         // bFrameIndex
        appendLE32(&d, 333_333)      // dwFrameInterval (30 fps)
        appendLE16(&d, 0)            // wKeyFrameRate
        appendLE16(&d, 0)            // wPFrameRate
        appendLE16(&d, 0)            // wCompQuality
        appendLE16(&d, 0)            // wCompWindowSize
        appendLE16(&d, 0)            // wDelay
        appendLE32(&d, maxFrameSize) // dwMaxVideoFrameSize
        appendLE32(&d, 65_536)       // dwMaxPayloadTransferSize (64 KB)
        appendLE32(&d, 15_000_000)   // dwClockFrequency
        d.append(0x03)               // bmFramingInfo (FID + EOF)
        d.append(1)                  // bPreferedVersion
        d.append(1)                  // bMinVersion
        d.append(1)                  // bMaxVersion
        return d
    }

    // MARK: - UVC Bulk MJPEG Packetizer (~30fps + USB 2.0 Short-Packet Rule)

    private func nextUVCBulkChunk(maxPayloadBytes: Int) -> Data {
        stateLock.lock()
        let startingNewFrame = (currentTxFrame == nil || currentTxOffset >= (currentTxFrame?.count ?? 0))
        if startingNewFrame {
            let now = DispatchTime.now().uptimeNanoseconds
            let targetSpacingNS: UInt64 = 33_333_333
            if lastFrameSendTime > 0 && now > lastFrameSendTime && (now - lastFrameSendTime) < targetSpacingNS {
                let waitNS = targetSpacingNS - (now - lastFrameSendTime)
                stateLock.unlock()
                Thread.sleep(forTimeInterval: Double(waitNS) / 1_000_000_000.0)
                stateLock.lock()
            }
            lastFrameSendTime = DispatchTime.now().uptimeNanoseconds
            currentTxFrame = fetchCurrentMJPEGFrame()
            currentTxOffset = 0
        }

        let frameData = currentTxFrame ?? Self.renderStandbyJPEG(width: 1280, height: 720)
        let offset = currentTxOffset
        let fid = frameIDBit

        let maxDataPerChunk = max(1, maxPayloadBytes - 2)
        let remaining = max(0, frameData.count - offset)
        let chunkLen = min(maxDataPerChunk, remaining)
        let isEOF = (offset + chunkLen >= frameData.count)

        currentTxOffset = offset + chunkLen
        if isEOF {
            currentTxFrame = nil
            currentTxOffset = 0
            frameIDBit ^= 1
        }
        stateLock.unlock()

        let bfHeader: UInt8 = 0x80 | (fid & 0x01) | (isEOF ? 0x02 : 0x00)
        var packet = Data(capacity: chunkLen + 3)
        packet.append(0x02)      // bHeaderLength
        packet.append(bfHeader)  // bmHeaderInfo
        if chunkLen > 0 {
            packet.append(frameData[offset..<(offset + chunkLen)])
        }

        // Prevent exact 512-byte multiple on final short EOF packet so USBHUB3 completes Bulk URB immediately
        if isEOF && packet.count < maxPayloadBytes && (packet.count % 512) == 0 {
            packet.append(0x00)
        }
        return packet
    }

    // MARK: - Socket & Endianness Helpers

    private func readExact(fd: Int32, count: Int) -> Data? {
        guard count >= 0 else { return nil }
        if count == 0 { return Data() }
        var buffer = Data(count: count)
        var received = 0
        let ok = buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return false }
            while received < count {
                let n = Darwin.recv(fd, base + received, count - received, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                received += n
            }
            return true
        }
        return ok ? buffer : nil
    }

    @discardableResult
    private func trySendAll(fd: Int32, data: Data) -> Bool {
        if data.isEmpty { return true }
        return data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return false }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base + sent, data.count - sent, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private func readUInt16BE(_ d: Data, at off: Int) -> UInt16 {
        (UInt16(d[off]) << 8) | UInt16(d[off + 1])
    }

    private func readUInt32BE(_ d: Data, at off: Int) -> UInt32 {
        (UInt32(d[off]) << 24) | (UInt32(d[off + 1]) << 16) | (UInt32(d[off + 2]) << 8) | UInt32(d[off + 3])
    }

    private func readInt32BE(_ d: Data, at off: Int) -> Int32 {
        Int32(bitPattern: readUInt32BE(d, at: off))
    }

    private func appendBE16(_ d: inout Data, _ val: UInt16) {
        d.append(UInt8((val >> 8) & 0xFF))
        d.append(UInt8(val & 0xFF))
    }

    private func appendBE32(_ d: inout Data, _ val: UInt32) {
        d.append(UInt8((val >> 24) & 0xFF))
        d.append(UInt8((val >> 16) & 0xFF))
        d.append(UInt8((val >> 8) & 0xFF))
        d.append(UInt8(val & 0xFF))
    }

    private func appendLE16(_ d: inout Data, _ val: UInt16) {
        d.append(UInt8(val & 0xFF))
        d.append(UInt8((val >> 8) & 0xFF))
    }

    private func appendLE32(_ d: inout Data, _ val: UInt32) {
        d.append(UInt8(val & 0xFF))
        d.append(UInt8((val >> 8) & 0xFF))
        d.append(UInt8((val >> 16) & 0xFF))
        d.append(UInt8((val >> 24) & 0xFF))
    }
}
