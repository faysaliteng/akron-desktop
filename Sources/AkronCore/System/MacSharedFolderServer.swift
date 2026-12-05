import Darwin
import Foundation

/// A single host directory exposed by `MacSharedFolderServer`.
public struct MacShareEntry: Sendable, Equatable {
    public let name: String
    public let hostURL: URL
    public let readOnly: Bool

    public init(name: String, hostURL: URL, readOnly: Bool = false) {
        self.name = name
        self.hostURL = hostURL
        self.readOnly = readOnly
    }
}

/// Pure-Swift, zero-dependency HTTP/1.1 + RFC 4918 WebDAV host file server bound strictly
/// to `127.0.0.1` (`10.0.2.2:<port>` from inside QEMU SLIRP). Compatible with Windows 11 `WebClient`
/// (`\\10.0.2.2@<port>\DavWWWRoot`), macOS Finder, and Linux `davfs2` / `curl`.
public final class MacSharedFolderServer: @unchecked Sendable {

    private let stateLock = NSLock()
    private var shares: [MacShareEntry] = []
    private var listenFD: Int32 = -1
    private var acceptQueue: DispatchQueue?
    private var isRunning = false
    public private(set) var activePort: UInt16 = 0

    private static let disallowedComponents: Set<String> = [
        ".DS_Store",
        ".localized",
        ".Spotlight-V100",
        ".Trashes",
        ".fseventsd"
    ]

    public init() {}

    deinit {
        stop()
    }

    // MARK: - Share Discovery & Configuration

    /// Standard macOS user folders exposed under `Mac Files`.
    public static func defaultMacUserShares() -> [MacShareEntry] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates: [(String, URL)] = [
            ("Home", home),
            ("Desktop", home.appendingPathComponent("Desktop", isDirectory: true)),
            ("Downloads", home.appendingPathComponent("Downloads", isDirectory: true)),
            ("Documents", home.appendingPathComponent("Documents", isDirectory: true)),
            ("Pictures", home.appendingPathComponent("Pictures", isDirectory: true)),
            ("Music", home.appendingPathComponent("Music", isDirectory: true)),
            ("Movies", home.appendingPathComponent("Movies", isDirectory: true)),
            ("iCloud", home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true))
        ]
        var out: [MacShareEntry] = []
        for (name, url) in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                out.append(MacShareEntry(name: name, hostURL: url, readOnly: false))
            }
        }
        return out
    }

    /// Rebuilds the active share table atomically without interrupting running connections.
    public func updateConfiguration(enableMacFiles: Bool, customShares: [SharedFolderConfig]) {
        let fm = FileManager.default
        var merged: [MacShareEntry] = enableMacFiles ? Self.defaultMacUserShares() : []

        for custom in customShares {
            let trimmedPath = custom.hostPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty, fm.fileExists(atPath: trimmedPath) else { continue }
            let url = URL(fileURLWithPath: trimmedPath, isDirectory: true)
            let rawName = custom.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let sanitized = (rawName.isEmpty ? url.lastPathComponent : rawName)
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: "\\", with: "-")
            guard !sanitized.isEmpty else { continue }

            let entry = MacShareEntry(name: sanitized, hostURL: url, readOnly: custom.readOnly)
            if let existingIdx = merged.firstIndex(where: { $0.name.caseInsensitiveCompare(sanitized) == .orderedSame }) {
                merged[existingIdx] = entry
            } else {
                merged.append(entry)
            }
        }

        stateLock.lock()
        self.shares = merged
        stateLock.unlock()
    }

    public func currentShares() -> [MacShareEntry] {
        stateLock.lock()
        let copy = shares
        stateLock.unlock()
        return copy
    }

    // MARK: - Server Lifecycle

    /// Starts listening on `127.0.0.1:<preferredPort>` (falling back to an ephemeral port if taken).
    @discardableResult
    public func start(
        preferredPort: UInt16 = 29545,
        enableMacFiles: Bool = true,
        customShares: [SharedFolderConfig] = []
    ) throws -> Int {
        stop()
        updateConfiguration(enableMacFiles: enableMacFiles, customShares: customShares)

        let boundPort: UInt16
        let fd: Int32
        if preferredPort > 0 {
            do {
                (fd, boundPort) = try Self.createBoundLoopbackSocket(port: preferredPort)
            } catch {
                (fd, boundPort) = try Self.createBoundLoopbackSocket(port: 0)
            }
        } else {
            (fd, boundPort) = try Self.createBoundLoopbackSocket(port: 0)
        }

        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "Failed to listen for Mac Files WebDAV server: \(String(cString: strerror(err)))"]
            )
        }

        stateLock.lock()
        self.listenFD = fd
        self.activePort = boundPort
        self.isRunning = true
        stateLock.unlock()

        let queue = DispatchQueue(label: "com.akron.webdav.accept", qos: .userInitiated)
        self.acceptQueue = queue
        queue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }

        return Int(boundPort)
    }

    public func stop() {
        stateLock.lock()
        let fd = listenFD
        listenFD = -1
        isRunning = false
        activePort = 0
        stateLock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        acceptQueue = nil
    }

    private static func createBoundLoopbackSocket(port: UInt16) throws -> (fd: Int32, port: UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [NSLocalizedDescriptionKey: "bind() failed: \(String(cString: strerror(err)))"])
        }

        var actualAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actualAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &addrLen)
            }
        }
        return (fd, UInt16(bigEndian: actualAddr.sin_port))
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            stateLock.lock()
            let running = self.isRunning && self.listenFD == listenFD
            stateLock.unlock()
            guard running else { return }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                return
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClientConnection(clientFD)
            }
        }
    }

    // MARK: - HTTP/1.1 Keep-Alive Connection Loop

    private struct HTTPRequestHead {
        let method: String
        let target: String
        let version: String
        let headers: [String: String]
        let leftoverBodyData: Data
    }

    private enum TargetResolution {
        case virtualRoot(hrefPrefix: String)
        case entry(url: URL, share: MacShareEntry, hrefPath: String, displayName: String)
        case forbidden
        case badRequest
        case notFound
    }

    private func handleClientConnection(_ fd: Int32) {
        defer { Darwin.close(fd) }

        var opt: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &opt, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var carryBuffer = Data()

        while true {
            stateLock.lock()
            let stillRunning = isRunning
            stateLock.unlock()
            guard stillRunning else { return }

            guard let req = readRequestHead(fd: fd, carryBuffer: &carryBuffer) else {
                return
            }

            let connHeader = (req.headers["connection"] ?? "").lowercased()
            let wantsClose = connHeader.contains("close") || (req.version == "HTTP/1.0" && !connHeader.contains("keep-alive"))
            let connValue = wantsClose ? "close" : "keep-alive"
            carryBuffer = req.leftoverBodyData

            let method = req.method.uppercased()
            let resolution = resolveTarget(req.target)

            if method == "PUT" {
                let status = handlePUT(req: req, resolution: resolution, fd: fd, carryBuffer: &carryBuffer)
                if !sendSimpleResponse(fd: fd, status: status, connection: connValue) { return }
                if wantsClose { return }
                continue
            }

            // Drain any request body (e.g., PROPFIND XML body, PROPPATCH, LOCK) to preserve HTTP/1.1 framing
            let drainedOK = drainRequestBody(headers: req.headers, fd: fd, carryBuffer: &carryBuffer)
            guard drainedOK else { return }

            let keepGoing: Bool
            switch method {
            case "OPTIONS":
                keepGoing = sendOPTIONS(fd: fd, connection: connValue)
            case "PROPFIND":
                keepGoing = handlePROPFIND(req: req, resolution: resolution, fd: fd, connection: connValue)
            case "GET", "HEAD":
                keepGoing = handleGETOrHEAD(req: req, resolution: resolution, headOnly: method == "HEAD", fd: fd, connection: connValue)
            case "MKCOL":
                keepGoing = handleMKCOL(resolution: resolution, fd: fd, connection: connValue)
            case "DELETE":
                keepGoing = handleDELETE(resolution: resolution, fd: fd, connection: connValue)
            case "MOVE", "COPY":
                keepGoing = handleMoveOrCopy(req: req, resolution: resolution, isMove: method == "MOVE", fd: fd, connection: connValue)
            case "LOCK":
                keepGoing = handleLOCK(req: req, resolution: resolution, fd: fd, connection: connValue)
            case "UNLOCK":
                keepGoing = sendSimpleResponse(fd: fd, status: "204 No Content", connection: connValue)
            case "PROPPATCH":
                keepGoing = handlePROPPATCH(req: req, resolution: resolution, fd: fd, connection: connValue)
            default:
                keepGoing = sendSimpleResponse(fd: fd, status: "405 Method Not Allowed", connection: connValue)
            }

            if !keepGoing || wantsClose {
                return
            }
        }
    }

    private func readRequestHead(fd: Int32, carryBuffer: inout Data) -> HTTPRequestHead? {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        var buf = carryBuffer
        var tmp = [UInt8](repeating: 0, count: 8192)

        while true {
            if let range = buf.range(of: delimiter) {
                let headerData = buf.subdata(in: 0..<range.lowerBound)
                let leftover = buf.subdata(in: range.upperBound..<buf.count)
                guard let headerText = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
                    return nil
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else { return nil }
                let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2 else { return nil }
                let method = String(parts[0])
                let target = String(parts[1])
                let version = parts.count >= 3 ? String(parts[2]) : "HTTP/1.1"

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        if !key.isEmpty {
                            headers[key] = val
                        }
                    }
                }
                return HTTPRequestHead(
                    method: method,
                    target: target,
                    version: version,
                    headers: headers,
                    leftoverBodyData: leftover
                )
            }

            if buf.count > 65_536 {
                return nil
            }
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n <= 0 {
                return nil
            }
            buf.append(tmp, count: n)
        }
    }

    private func readMoreBytes(fd: Int32, carryBuffer: inout Data, minBytes: Int = 1) -> Bool {
        var tmp = [UInt8](repeating: 0, count: 16_384)
        while carryBuffer.count < minBytes {
            let n = Darwin.recv(fd, &tmp, tmp.count, 0)
            if n <= 0 { return false }
            carryBuffer.append(tmp, count: n)
        }
        return true
    }

    private func drainRequestBody(headers: [String: String], fd: Int32, carryBuffer: inout Data) -> Bool {
        if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            return consumeChunkedBody(fd: fd, carryBuffer: &carryBuffer) { _ in true }
        }
        guard let clStr = headers["content-length"], let cl = Int64(clStr), cl > 0 else {
            return true
        }
        var remaining = cl
        while remaining > 0 {
            if carryBuffer.isEmpty {
                guard readMoreBytes(fd: fd, carryBuffer: &carryBuffer, minBytes: 1) else {
                    return false
                }
            }
            let take = Int(min(remaining, Int64(carryBuffer.count)))
            carryBuffer.removeFirst(take)
            remaining -= Int64(take)
        }
        return true
    }

    private func consumeChunkedBody(
        fd: Int32,
        carryBuffer: inout Data,
        onChunk: (Data) -> Bool
    ) -> Bool {
        let crlf = Data([0x0D, 0x0A])
        while true {
            while carryBuffer.range(of: crlf) == nil {
                var tmp = [UInt8](repeating: 0, count: 8192)
                let n = Darwin.recv(fd, &tmp, tmp.count, 0)
                if n <= 0 { return false }
                carryBuffer.append(tmp, count: n)
                if carryBuffer.count > 1_048_576 { return false }
            }
            guard let lineRange = carryBuffer.range(of: crlf) else { return false }
            let sizeData = carryBuffer.subdata(in: 0..<lineRange.lowerBound)
            carryBuffer.removeFirst(lineRange.upperBound)
            let sizeStr = String(decoding: sizeData, as: UTF8.self)
                .split(separator: ";", maxSplits: 1)
                .first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard let chunkSize = Int(sizeStr, radix: 16), chunkSize >= 0 else { return false }

            if chunkSize == 0 {
                // Consume trailing CRLF after last chunk (and optional trailers)
                while true {
                    if carryBuffer.starts(with: crlf) {
                        carryBuffer.removeFirst(2)
                        return true
                    }
                    if let trailerEnd = carryBuffer.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) {
                        carryBuffer.removeFirst(trailerEnd.upperBound)
                        return true
                    }
                    var tmp = [UInt8](repeating: 0, count: 1024)
                    let n = Darwin.recv(fd, &tmp, tmp.count, 0)
                    if n <= 0 { return true }
                    carryBuffer.append(tmp, count: n)
                }
            }

            var remaining = chunkSize
            while remaining > 0 {
                if carryBuffer.isEmpty {
                    guard readMoreBytes(fd: fd, carryBuffer: &carryBuffer, minBytes: 1) else {
                        return false
                    }
                }
                let take = min(remaining, carryBuffer.count)
                let slice = carryBuffer.subdata(in: 0..<take)
                carryBuffer.removeFirst(take)
                remaining -= take
                if !onChunk(slice) { return false }
            }

            // Consume CRLF at end of chunk payload
            if !readMoreBytes(fd: fd, carryBuffer: &carryBuffer, minBytes: 2) { return false }
            carryBuffer.removeFirst(2)
        }
    }

    // MARK: - URL Path Resolution

    private func resolveTarget(_ rawTarget: String) -> TargetResolution {
        var pathPart = rawTarget
        if let schemeRange = pathPart.range(of: "://") {
            let afterScheme = pathPart[schemeRange.upperBound...]
            if let slashIdx = afterScheme.firstIndex(of: "/") {
                pathPart = String(afterScheme[slashIdx...])
            } else {
                pathPart = "/"
            }
        }
        if let qIdx = pathPart.firstIndex(of: "?") {
            pathPart = String(pathPart[..<qIdx])
        }
        if pathPart.isEmpty { pathPart = "/" }

        let rawSegments = pathPart.split(separator: "/", omittingEmptySubsequences: true)
        var decodedSegments: [String] = []
        for rawSeg in rawSegments {
            // WebDAV paths are RFC 3986 percent-encoded; "+" is a literal plus (not a space) and the
            // listing's hrefs never encode it, so decoding it as a space broke files like "C++.txt".
            guard let decoded = String(rawSeg).removingPercentEncoding else {
                return .badRequest
            }
            if decoded.contains("\0") { return .badRequest }
            // A segment that decodes to contain a separator (e.g. "..%2F..%2Fetc") would escape
            // the share root once appended to a file URL.
            if decoded.contains("/") || decoded.contains("\\") { return .forbidden }
            if decoded == ".." { return .forbidden }
            if decoded == "." || decoded.isEmpty { continue }
            decodedSegments.append(decoded)
        }

        var hrefPrefix = ""
        if let first = decodedSegments.first, first.caseInsensitiveCompare("DavWWWRoot") == .orderedSame {
            hrefPrefix = "/\(first)"
            decodedSegments.removeFirst()
        }

        if decodedSegments.isEmpty {
            return .virtualRoot(hrefPrefix: hrefPrefix)
        }

        let shareName = decodedSegments[0]
        let activeShares = currentShares()
        guard let share = activeShares.first(where: { $0.name.caseInsensitiveCompare(shareName) == .orderedSame }) else {
            return .notFound
        }

        let subComponents = Array(decodedSegments.dropFirst())
        var resolvedURL = share.hostURL
        for comp in subComponents {
            resolvedURL = resolvedURL.appendingPathComponent(comp, isDirectory: false)
        }

        // Defence in depth: the resolved path must stay inside the share root.
        let rootPath = share.hostURL.standardizedFileURL.path
        let resolvedPath = resolvedURL.standardizedFileURL.path
        guard resolvedPath == rootPath || resolvedPath.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/") else {
            return .forbidden
        }

        let hrefComponents = [share.name] + subComponents
        let hrefPath = hrefPrefix + "/" + hrefComponents.joined(separator: "/")
        let displayName = subComponents.last ?? share.name
        return .entry(url: resolvedURL, share: share, hrefPath: hrefPath, displayName: displayName)
    }

    // MARK: - Method Handlers

    private func sendOPTIONS(fd: Int32, connection: String) -> Bool {
        let header = """
        HTTP/1.1 200 OK\r
        Server: Akron-WebDAV/1.0\r
        DAV: 1, 2\r
        MS-Author-Via: DAV\r
        Allow: OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, PROPPATCH, COPY, MOVE, MKCOL, LOCK, UNLOCK\r
        Public: OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, PROPPATCH, COPY, MOVE, MKCOL, LOCK, UNLOCK\r
        Accept-Ranges: bytes\r
        Content-Length: 0\r
        Connection: \(connection)\r
        \r\n
        """
        return writeAll(fd: fd, data: Data(header.utf8))
    }

    private func handlePROPFIND(
        req: HTTPRequestHead,
        resolution: TargetResolution,
        fd: Int32,
        connection: String
    ) -> Bool {
        let depth = (req.headers["depth"] ?? "1").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let includeChildren = depth != "0"
        let fm = FileManager.default
        let now = Date()

        var responsesXML = ""

        switch resolution {
        case .badRequest:
            return sendSimpleResponse(fd: fd, status: "400 Bad Request", connection: connection)
        case .forbidden:
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        case .notFound:
            return sendSimpleResponse(fd: fd, status: "404 Not Found", connection: connection)
        case .virtualRoot(let hrefPrefix):
            let rootHref = hrefPrefix.isEmpty ? "/" : "\(hrefPrefix)/"
            responsesXML += makePropResponseXML(
                href: encodeHref(rootHref),
                displayName: "Mac Files",
                isDirectory: true,
                size: 0,
                modified: now,
                created: now,
                readOnly: false
            )
            if includeChildren {
                for share in currentShares() {
                    let attrs = try? fm.attributesOfItem(atPath: share.hostURL.path)
                    let modDate = (attrs?[.modificationDate] as? Date) ?? now
                    let creDate = (attrs?[.creationDate] as? Date) ?? modDate
                    let shareHref = "\(hrefPrefix)/\(share.name)/"
                    responsesXML += makePropResponseXML(
                        href: encodeHref(shareHref),
                        displayName: share.name,
                        isDirectory: true,
                        size: 0,
                        modified: modDate,
                        created: creDate,
                        readOnly: share.readOnly
                    )
                }
            }
        case .entry(let url, let share, let hrefPath, let displayName):
            var isDirObj: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirObj) else {
                return sendSimpleResponse(fd: fd, status: "404 Not Found", connection: connection)
            }
            let isDir = isDirObj.boolValue
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? UInt64) ?? 0
            let modDate = (attrs?[.modificationDate] as? Date) ?? now
            let creDate = (attrs?[.creationDate] as? Date) ?? modDate
            let isImmutable = (attrs?[.immutable] as? Bool) ?? false

            let selfHref = isDir ? (hrefPath.hasSuffix("/") ? hrefPath : "\(hrefPath)/") : hrefPath
            responsesXML += makePropResponseXML(
                href: encodeHref(selfHref),
                displayName: displayName,
                isDirectory: isDir,
                size: size,
                modified: modDate,
                created: creDate,
                readOnly: share.readOnly || isImmutable
            )

            if isDir && includeChildren {
                let items = (try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .isWritableKey],
                    options: []
                )) ?? []
                for itemURL in items {
                    let childName = itemURL.lastPathComponent
                    if Self.disallowedComponents.contains(childName) { continue }
                    let rvals = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey, .isWritableKey])
                    let childIsDir = rvals?.isDirectory ?? false
                    let childSize = UInt64(max(0, rvals?.fileSize ?? 0))
                    let childMod = rvals?.contentModificationDate ?? now
                    let childCre = rvals?.creationDate ?? childMod
                    let childReadOnly = share.readOnly || (rvals?.isWritable == false)
                    let baseHref = hrefPath.hasSuffix("/") ? hrefPath : "\(hrefPath)/"
                    let childHref = baseHref + childName + (childIsDir ? "/" : "")
                    responsesXML += makePropResponseXML(
                        href: encodeHref(childHref),
                        displayName: childName,
                        isDirectory: childIsDir,
                        size: childSize,
                        modified: childMod,
                        created: childCre,
                        readOnly: childReadOnly
                    )
                }
            }
        }

        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:" xmlns:Z="urn:schemas-microsoft-com:">
        \(responsesXML)</D:multistatus>
        """
        let body = Data(xml.utf8)
        let header = """
        HTTP/1.1 207 Multi-Status\r
        Server: Akron-WebDAV/1.0\r
        Content-Type: text/xml; charset="utf-8"\r
        Content-Length: \(body.count)\r
        Connection: \(connection)\r
        \r\n
        """
        return writeAll(fd: fd, data: Data(header.utf8)) && writeAll(fd: fd, data: body)
    }

    private func handleGETOrHEAD(
        req: HTTPRequestHead,
        resolution: TargetResolution,
        headOnly: Bool,
        fd: Int32,
        connection: String
    ) -> Bool {
        let fm = FileManager.default
        switch resolution {
        case .badRequest:
            return sendSimpleResponse(fd: fd, status: "400 Bad Request", connection: connection)
        case .forbidden:
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        case .notFound:
            return sendSimpleResponse(fd: fd, status: "404 Not Found", connection: connection)
        case .virtualRoot(let hrefPrefix):
            var html = "<html><head><meta charset=\"utf-8\"><title>Mac Files</title></head><body><h2>Mac Files</h2><ul>"
            for share in currentShares() {
                let link = encodeHref("\(hrefPrefix)/\(share.name)/")
                html += "<li><a href=\"\(link)\">\(escapeXML(share.name))/</a></li>"
            }
            html += "</ul></body></html>"
            let body = Data(html.utf8)
            return sendDataResponse(fd: fd, status: "200 OK", contentType: "text/html; charset=utf-8", body: body, headOnly: headOnly, connection: connection)
        case .entry(let url, _, let hrefPath, let displayName):
            var isDirObj: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirObj) else {
                return sendSimpleResponse(fd: fd, status: "404 Not Found", connection: connection)
            }
            if isDirObj.boolValue {
                let items = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
                var html = "<html><head><meta charset=\"utf-8\"><title>\(escapeXML(displayName))</title></head><body><h2>\(escapeXML(displayName))</h2><ul>"
                let baseHref = hrefPath.hasSuffix("/") ? hrefPath : "\(hrefPath)/"
                for item in items where !Self.disallowedComponents.contains(item.lastPathComponent) {
                    let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    let link = encodeHref(baseHref + item.lastPathComponent + (isDir ? "/" : ""))
                    html += "<li><a href=\"\(link)\">\(escapeXML(item.lastPathComponent))\(isDir ? "/" : "")</a></li>"
                }
                html += "</ul></body></html>"
                let body = Data(html.utf8)
                return sendDataResponse(fd: fd, status: "200 OK", contentType: "text/html; charset=utf-8", body: body, headOnly: headOnly, connection: connection)
            }

            guard let fileAttrs = try? fm.attributesOfItem(atPath: url.path),
                  let fileSize = fileAttrs[.size] as? UInt64 else {
                return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
            }
            let modDate = (fileAttrs[.modificationDate] as? Date) ?? Date()

            var startOffset: UInt64 = 0
            var endOffset: UInt64 = fileSize > 0 ? (fileSize - 1) : 0
            var isPartial = false

            if let rangeHeader = req.headers["range"]?.lowercased(),
               rangeHeader.hasPrefix("bytes="),
               fileSize > 0 {
                let spec = String(rangeHeader.dropFirst("bytes=".count))
                let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
                if bounds.count == 2 {
                    let sStr = String(bounds[0]).trimmingCharacters(in: .whitespaces)
                    let eStr = String(bounds[1]).trimmingCharacters(in: .whitespaces)
                    if let s = UInt64(sStr) {
                        if s >= fileSize {
                            let h = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(fileSize)\r\nContent-Length: 0\r\nConnection: \(connection)\r\n\r\n"
                            return writeAll(fd: fd, data: Data(h.utf8))
                        }
                        startOffset = s
                        if let e = UInt64(eStr), e < fileSize, e >= s {
                            endOffset = e
                        }
                        isPartial = true
                    } else if sStr.isEmpty, let suffixLen = UInt64(eStr), suffixLen > 0 {
                        startOffset = fileSize > suffixLen ? (fileSize - suffixLen) : 0
                        endOffset = fileSize - 1
                        isPartial = true
                    }
                }
            }

            let contentLength: UInt64 = fileSize == 0 ? 0 : (endOffset - startOffset + 1)
            let mime = mimeType(for: url)
            let lastModStr = Self.formatRFC1123(modDate)

            guard let handle = try? FileHandle(forReadingFrom: url) else {
                return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
            }
            defer { try? handle.close() }

            var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            header += "Server: Akron-WebDAV/1.0\r\n"
            header += "Accept-Ranges: bytes\r\n"
            header += "Content-Type: \(mime)\r\n"
            header += "Last-Modified: \(lastModStr)\r\n"
            if isPartial {
                header += "Content-Range: bytes \(startOffset)-\(endOffset)/\(fileSize)\r\n"
            }
            header += "Content-Length: \(contentLength)\r\n"
            header += "Connection: \(connection)\r\n\r\n"

            guard writeAll(fd: fd, data: Data(header.utf8)) else { return false }
            if headOnly || contentLength == 0 {
                return true
            }

            do {
                try handle.seek(toOffset: startOffset)
                var remaining = contentLength
                while remaining > 0 {
                    let chunkLen = Int(min(remaining, 65_536))
                    guard let chunk = try handle.read(upToCount: chunkLen), !chunk.isEmpty else {
                        return false
                    }
                    guard writeAll(fd: fd, data: chunk) else { return false }
                    remaining -= UInt64(chunk.count)
                }
            } catch {
                return false
            }
            return true
        }
    }

    private func handlePUT(
        req: HTTPRequestHead,
        resolution: TargetResolution,
        fd: Int32,
        carryBuffer: inout Data
    ) -> String {
        switch resolution {
        case .badRequest:
            _ = drainRequestBody(headers: req.headers, fd: fd, carryBuffer: &carryBuffer)
            return "400 Bad Request"
        case .forbidden, .virtualRoot:
            _ = drainRequestBody(headers: req.headers, fd: fd, carryBuffer: &carryBuffer)
            return "403 Forbidden"
        case .notFound:
            _ = drainRequestBody(headers: req.headers, fd: fd, carryBuffer: &carryBuffer)
            return "404 Not Found"
        case .entry(let url, let share, _, _):
            if share.readOnly {
                _ = drainRequestBody(headers: req.headers, fd: fd, carryBuffer: &carryBuffer)
                return "403 Forbidden"
            }

            let fm = FileManager.default
            let parent = url.deletingLastPathComponent()
            var isParentDir: ObjCBool = false
            guard fm.fileExists(atPath: parent.path, isDirectory: &isParentDir), isParentDir.boolValue else {
                _ = drainRequestBody(headers: req.headers, fd: fd, carryBuffer: &carryBuffer)
                return "409 Conflict"
            }

            var targetIsDir: ObjCBool = false
            let existed = fm.fileExists(atPath: url.path, isDirectory: &targetIsDir)
            if existed && targetIsDir.boolValue {
                // PUT must never replace a whole folder (it used to removeItem() the directory tree).
                _ = drainRequestBody(headers: req.headers, fd: fd, carryBuffer: &carryBuffer)
                return "405 Method Not Allowed"
            }
            let tmpURL = parent.appendingPathComponent(".akron-put-\(UUID().uuidString).tmp")
            fm.createFile(atPath: tmpURL.path, contents: nil)
            guard let outHandle = try? FileHandle(forWritingTo: tmpURL) else {
                try? fm.removeItem(at: tmpURL)
                _ = drainRequestBody(headers: req.headers, fd: fd, carryBuffer: &carryBuffer)
                return "403 Forbidden"
            }

            var writeFailed = false
            var ok = true
            if let te = req.headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
                ok = consumeChunkedBody(fd: fd, carryBuffer: &carryBuffer) { slice in
                    do {
                        try outHandle.write(contentsOf: slice)
                        return true
                    } catch {
                        writeFailed = true
                        return false
                    }
                }
            } else if let clStr = req.headers["content-length"], let cl = Int64(clStr), cl > 0 {
                var remaining = cl
                while remaining > 0 {
                    if carryBuffer.isEmpty {
                        if !readMoreBytes(fd: fd, carryBuffer: &carryBuffer, minBytes: 1) {
                            ok = false
                            break
                        }
                    }
                    let take = Int(min(remaining, Int64(carryBuffer.count)))
                    let slice = carryBuffer.subdata(in: 0..<take)
                    carryBuffer.removeFirst(take)
                    remaining -= Int64(take)
                    do {
                        try outHandle.write(contentsOf: slice)
                    } catch {
                        writeFailed = true
                        ok = false
                        break
                    }
                }
            }
            try? outHandle.close()

            guard ok && !writeFailed else {
                try? fm.removeItem(at: tmpURL)
                return writeFailed ? "500 Internal Server Error" : "400 Bad Request"
            }

            do {
                if existed {
                    try fm.removeItem(at: url)
                }
                try fm.moveItem(at: tmpURL, to: url)
                return existed ? "204 No Content" : "201 Created"
            } catch {
                try? fm.removeItem(at: tmpURL)
                return "403 Forbidden"
            }
        }
    }

    private func handleMKCOL(resolution: TargetResolution, fd: Int32, connection: String) -> Bool {
        switch resolution {
        case .badRequest:
            return sendSimpleResponse(fd: fd, status: "400 Bad Request", connection: connection)
        case .forbidden, .virtualRoot:
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        case .notFound:
            return sendSimpleResponse(fd: fd, status: "404 Not Found", connection: connection)
        case .entry(let url, let share, _, _):
            if share.readOnly {
                return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
            }
            let fm = FileManager.default
            if fm.fileExists(atPath: url.path) {
                return sendSimpleResponse(fd: fd, status: "405 Method Not Allowed", connection: connection)
            }
            let parent = url.deletingLastPathComponent()
            guard fm.fileExists(atPath: parent.path) else {
                return sendSimpleResponse(fd: fd, status: "409 Conflict", connection: connection)
            }
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
                return sendSimpleResponse(fd: fd, status: "201 Created", connection: connection)
            } catch {
                return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
            }
        }
    }

    private func handleDELETE(resolution: TargetResolution, fd: Int32, connection: String) -> Bool {
        switch resolution {
        case .badRequest:
            return sendSimpleResponse(fd: fd, status: "400 Bad Request", connection: connection)
        case .forbidden, .virtualRoot:
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        case .notFound:
            return sendSimpleResponse(fd: fd, status: "404 Not Found", connection: connection)
        case .entry(let url, let share, _, _):
            if share.readOnly || url.standardizedFileURL == share.hostURL.standardizedFileURL {
                return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
            }
            let fm = FileManager.default
            guard fm.fileExists(atPath: url.path) else {
                return sendSimpleResponse(fd: fd, status: "404 Not Found", connection: connection)
            }
            do {
                try fm.removeItem(at: url)
                return sendSimpleResponse(fd: fd, status: "204 No Content", connection: connection)
            } catch {
                return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
            }
        }
    }

    private func handleMoveOrCopy(
        req: HTTPRequestHead,
        resolution: TargetResolution,
        isMove: Bool,
        fd: Int32,
        connection: String
    ) -> Bool {
        guard let destHeader = req.headers["destination"] else {
            return sendSimpleResponse(fd: fd, status: "400 Bad Request", connection: connection)
        }
        let overwrite = (req.headers["overwrite"] ?? "T").trimmingCharacters(in: .whitespaces).uppercased() != "F"
        let destResolution = resolveTarget(destHeader)

        guard case .entry(let srcURL, let srcShare, _, _) = resolution else {
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        }
        guard case .entry(let dstURL, let dstShare, _, _) = destResolution else {
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        }

        if dstShare.readOnly || (isMove && srcShare.readOnly) {
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: srcURL.path) else {
            return sendSimpleResponse(fd: fd, status: "404 Not Found", connection: connection)
        }
        if srcURL.standardizedFileURL == dstURL.standardizedFileURL {
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        }

        let dstExisted = fm.fileExists(atPath: dstURL.path)
        if dstExisted && !overwrite {
            return sendSimpleResponse(fd: fd, status: "412 Precondition Failed", connection: connection)
        }

        do {
            if dstExisted {
                try fm.removeItem(at: dstURL)
            }
            if isMove {
                try fm.moveItem(at: srcURL, to: dstURL)
            } else {
                try fm.copyItem(at: srcURL, to: dstURL)
            }
            return sendSimpleResponse(fd: fd, status: dstExisted ? "204 No Content" : "201 Created", connection: connection)
        } catch {
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        }
    }

    private func handleLOCK(
        req: HTTPRequestHead,
        resolution: TargetResolution,
        fd: Int32,
        connection: String
    ) -> Bool {
        let href: String
        switch resolution {
        case .virtualRoot(let p):
            href = p.isEmpty ? "/" : "\(p)/"
        case .entry(_, let share, let h, _):
            if share.readOnly {
                return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
            }
            href = h
        case .notFound:
            // WebClient sometimes sends LOCK on newly created target; reflect target path cleanly
            href = req.target
        case .forbidden:
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        case .badRequest:
            return sendSimpleResponse(fd: fd, status: "400 Bad Request", connection: connection)
        }

        let token = "opaquelocktoken:\(UUID().uuidString.lowercased())"
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:prop xmlns:D="DAV:">
          <D:lockdiscovery>
            <D:activelock>
              <D:locktype><D:write/></D:locktype>
              <D:lockscope><D:exclusive/></D:lockscope>
              <D:depth>0</D:depth>
              <D:owner><D:href>akron</D:href></D:owner>
              <D:timeout>Second-3600</D:timeout>
              <D:locktoken><D:href>\(escapeXML(token))</D:href></D:locktoken>
              <D:lockroot><D:href>\(escapeXML(encodeHref(href)))</D:href></D:lockroot>
            </D:activelock>
          </D:lockdiscovery>
        </D:prop>
        """
        let body = Data(xml.utf8)
        let header = """
        HTTP/1.1 200 OK\r
        Server: Akron-WebDAV/1.0\r
        Lock-Token: <\(token)>\r
        Content-Type: text/xml; charset="utf-8"\r
        Content-Length: \(body.count)\r
        Connection: \(connection)\r
        \r\n
        """
        return writeAll(fd: fd, data: Data(header.utf8)) && writeAll(fd: fd, data: body)
    }

    private func handlePROPPATCH(
        req: HTTPRequestHead,
        resolution: TargetResolution,
        fd: Int32,
        connection: String
    ) -> Bool {
        let href: String
        switch resolution {
        case .virtualRoot(let p):
            href = p.isEmpty ? "/" : "\(p)/"
        case .entry(let url, let share, let h, _):
            if share.readOnly {
                return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                return sendSimpleResponse(fd: fd, status: "404 Not Found", connection: connection)
            }
            href = h
        case .notFound:
            return sendSimpleResponse(fd: fd, status: "404 Not Found", connection: connection)
        case .forbidden:
            return sendSimpleResponse(fd: fd, status: "403 Forbidden", connection: connection)
        case .badRequest:
            return sendSimpleResponse(fd: fd, status: "400 Bad Request", connection: connection)
        }

        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>\(escapeXML(encodeHref(href)))</D:href>
            <D:propstat>
              <D:prop/>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """
        let body = Data(xml.utf8)
        let header = """
        HTTP/1.1 207 Multi-Status\r
        Server: Akron-WebDAV/1.0\r
        Content-Type: text/xml; charset="utf-8"\r
        Content-Length: \(body.count)\r
        Connection: \(connection)\r
        \r\n
        """
        return writeAll(fd: fd, data: Data(header.utf8)) && writeAll(fd: fd, data: body)
    }

    // MARK: - XML & HTTP Formatting Helpers

    private func makePropResponseXML(
        href: String,
        displayName: String,
        isDirectory: Bool,
        size: UInt64,
        modified: Date,
        created: Date,
        readOnly: Bool
    ) -> String {
        let lastMod = Self.formatRFC1123(modified)
        let createdISO = Self.formatISO8601(created)
        let createdRFC = Self.formatRFC1123(created)
        let attrsHex = isDirectory ? "00000010" : (readOnly ? "00000021" : "00000020")
        let resourceTypeXML = isDirectory ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/>"
        let sizeXML = isDirectory ? "" : "\n        <D:getcontentlength>\(size)</D:getcontentlength>\n        <D:getcontenttype>application/octet-stream</D:getcontenttype>"

        return """
          <D:response>
            <D:href>\(escapeXML(href))</D:href>
            <D:propstat>
              <D:prop>
                <D:displayname>\(escapeXML(displayName))</D:displayname>
                \(resourceTypeXML)\(sizeXML)
                <D:getlastmodified>\(lastMod)</D:getlastmodified>
                <D:creationdate>\(createdISO)</D:creationdate>
                <Z:Win32CreationTime>\(createdRFC)</Z:Win32CreationTime>
                <Z:Win32LastModifiedTime>\(lastMod)</Z:Win32LastModifiedTime>
                <Z:Win32LastAccessTime>\(lastMod)</Z:Win32LastAccessTime>
                <Z:Win32FileAttributes>\(attrsHex)</Z:Win32FileAttributes>
                <D:supportedlock>
                  <D:lockentry>
                    <D:lockscope><D:exclusive/></D:lockscope>
                    <D:locktype><D:write/></D:locktype>
                  </D:lockentry>
                </D:supportedlock>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>

        """
    }

    private func sendSimpleResponse(fd: Int32, status: String, connection: String) -> Bool {
        let header = "HTTP/1.1 \(status)\r\nServer: Akron-WebDAV/1.0\r\nContent-Length: 0\r\nConnection: \(connection)\r\n\r\n"
        return writeAll(fd: fd, data: Data(header.utf8))
    }

    private func sendDataResponse(
        fd: Int32,
        status: String,
        contentType: String,
        body: Data,
        headOnly: Bool,
        connection: String
    ) -> Bool {
        let header = "HTTP/1.1 \(status)\r\nServer: Akron-WebDAV/1.0\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: \(connection)\r\n\r\n"
        guard writeAll(fd: fd, data: Data(header.utf8)) else { return false }
        if headOnly || body.isEmpty { return true }
        return writeAll(fd: fd, data: body)
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private func escapeXML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private func encodeHref(_ path: String) -> String {
        let trailingSlash = path.hasSuffix("/")
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map { seg -> String in
            let s = String(seg)
            return s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? s
        }
        if parts.isEmpty { return "/" }
        return "/" + parts.joined(separator: "/") + (trailingSlash ? "/" : "")
    }

    private func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "txt", "log", "md": return "text/plain; charset=utf-8"
        case "html", "htm": return "text/html; charset=utf-8"
        case "json": return "application/json"
        case "xml": return "text/xml; charset=utf-8"
        case "pdf": return "application/pdf"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }

    private static let rfc1123Lock = NSLock()
    private static let rfc1123Formatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return df
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func formatRFC1123(_ date: Date) -> String {
        rfc1123Lock.lock()
        let str = rfc1123Formatter.string(from: date)
        rfc1123Lock.unlock()
        return str
    }

    private static func formatISO8601(_ date: Date) -> String {
        rfc1123Lock.lock()
        let str = isoFormatter.string(from: date)
        rfc1123Lock.unlock()
        return str
    }
}
