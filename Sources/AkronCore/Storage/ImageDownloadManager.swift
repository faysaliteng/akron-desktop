import Foundation
import Virtualization

public struct ActiveImageDownload: Identifiable, Equatable {
    public let id: String
    public let filename: String
    public let destinationURL: URL
    public var bytesWritten: Int64
    public var totalBytes: Int64
    public var statusText: String
    public var errorMessage: String?
    public var isFinished: Bool

    public var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesWritten) / Double(totalBytes)))
    }
}

public enum ImageDownloadError: LocalizedError {
    case missingDownloadURL(String)
    case downloadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingDownloadURL(let msg): return msg
        case .downloadFailed(let msg): return msg
        }
    }
}

/// Asynchronous HTTP downloader for OS installation ISOs and cloud disks into `~/Akron Desktop/Images/`.
@MainActor
public final class ImageDownloadManager: NSObject, ObservableObject {
    @Published public private(set) var downloads: [String: ActiveImageDownload] = [:]
    public var urlMirrorRules: [String: String] = [:]

    private var tasks: [Int: String] = [:]
    private var urlTasks: [String: URLSessionDownloadTask] = [:]
    private var continuations: [String: CheckedContinuation<URL, Error>] = [:]
    private var session: URLSession!

    public override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    public func startDownload(id: String, from url: URL, destinationURL: URL) {
        if let existing = urlTasks[id] {
            existing.cancel()
        }
        try? FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        downloads[id] = ActiveImageDownload(
            id: id,
            filename: destinationURL.lastPathComponent,
            destinationURL: destinationURL,
            bytesWritten: 0,
            totalBytes: 0,
            statusText: "Connecting...",
            errorMessage: nil,
            isFinished: false
        )

        let task = session.downloadTask(with: url)
        tasks[task.taskIdentifier] = id
        urlTasks[id] = task
        task.resume()
    }

    public func cancelDownload(id: String) {
        urlTasks[id]?.cancel()
        urlTasks.removeValue(forKey: id)
        downloads.removeValue(forKey: id)
        if let cont = continuations.removeValue(forKey: id) {
            cont.resume(throwing: CancellationError())
        }
    }

    /// Resolves and downloads the official OS image for `entry` (reusing cached file if present,
    /// and falling back to mirror index scraping if the static URL returns HTTP 404).
    public func downloadImage(for entry: OSCatalogEntry, into imagesDirectory: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)

        #if arch(arm64)
        if entry.osFamily == .macOS {
            return try await downloadLatestMacOSIPSW(id: entry.id, into: imagesDirectory)
        }
        #endif

        let filename = entry.suggestedFilename ?? "\(entry.osFamily.rawValue).iso"
        let destination = imagesDirectory.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: destination.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: destination.path),
           let size = attrs[.size] as? UInt64,
           size > 1024 * 1024 {
            return destination
        }

        // Reuse locally cached Parallels/Downloads Windows 11 ARM64 ISO via zero-copy APFS clone if present.
        if entry.osFamily == .windows11 {
            let winPattern = #"(?i)(win11|windows.*11|a64fre|clientconsumer.*arm64|arm64.*en-us)"#
            if let regex = try? NSRegularExpression(pattern: winPattern) {
                for candidate in VMImportEngine.discoverCachedISOs() {
                    let name = candidate.lastPathComponent
                    let attrs = try? FileManager.default.attributesOfItem(atPath: candidate.path)
                    let size = (attrs?[.size] as? UInt64) ?? 0
                    if size > 2 * 1024 * 1024 * 1024,
                       regex.firstMatch(in: name, range: NSRange(location: 0, length: (name as NSString).length)) != nil {
                        if clonefile(candidate.path, destination.path, 0) != 0 {
                            try FileManager.default.copyItem(at: candidate, to: destination)
                        }
                        return destination
                    }
                }
            }
        }

        let resolvedURL = applyMirrorRules(to: try await resolveDownloadURL(for: entry))
        return try await downloadAsync(id: entry.id, from: resolvedURL, destinationURL: destination)
    }

    public func applyMirrorRules(to url: URL) -> URL {
        var raw = url.absoluteString
        for (sourcePrefix, replacementPrefix) in urlMirrorRules where !sourcePrefix.isEmpty {
            if raw.hasPrefix(sourcePrefix) {
                raw = replacementPrefix + raw.dropFirst(sourcePrefix.count)
                if let rewritten = URL(string: raw) {
                    return rewritten
                }
            }
        }
        return url
    }

    @discardableResult
    public func clearCachedDownloads(in imagesDirectory: URL) -> UInt64 {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: imagesDirectory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var freed: UInt64 = 0
        for item in items where item.pathExtension.lowercased() == "tmp" || item.lastPathComponent == "akron-guest-tools.iso" {
            let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init) ?? 0
            if (try? fm.removeItem(at: item)) != nil {
                freed += size
            }
        }
        return freed
    }

    #if arch(arm64)
    private func downloadLatestMacOSIPSW(id: String, into imagesDirectory: URL) async throws -> URL {
        downloads[id] = ActiveImageDownload(
            id: id,
            filename: "UniversalMac_Restore.ipsw",
            destinationURL: imagesDirectory.appendingPathComponent("UniversalMac_Restore.ipsw"),
            bytesWritten: 0,
            totalBytes: 0,
            statusText: "Querying Apple IPSW catalog...",
            errorMessage: nil,
            isFinished: false
        )
        let restoreImage = try await VZMacOSRestoreImage.latestSupported
        let remoteURL = restoreImage.url
        let filename = remoteURL.lastPathComponent.isEmpty ? "UniversalMac_Restore.ipsw" : remoteURL.lastPathComponent
        let destination = imagesDirectory.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: destination.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: destination.path),
           let size = attrs[.size] as? UInt64,
           size > 100 * 1024 * 1024 {
            downloads.removeValue(forKey: id)
            return destination
        }
        return try await downloadAsync(id: id, from: remoteURL, destinationURL: destination)
    }
    #endif

    public func resolveDownloadURL(for entry: OSCatalogEntry) async throws -> URL {
        if let direct = entry.downloadURL {
            var req = URLRequest(url: direct)
            req.httpMethod = "HEAD"
            req.timeoutInterval = 12
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<400).contains(http.statusCode) {
                return direct
            }
        }

        if let mirrorDir = entry.mirrorDirectoryURL, let pattern = entry.filenamePattern {
            let (data, _) = try await URLSession.shared.data(from: mirrorDir)
            if let html = String(data: data, encoding: .utf8),
               let regex = try? NSRegularExpression(pattern: pattern) {
                let ns = html as NSString
                let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
                    .map { ns.substring(with: $0.range) }
                if let latest = Array(Set(matches)).sorted().last {
                    return mirrorDir.appendingPathComponent(latest)
                }
            }
        }

        if let direct = entry.downloadURL {
            return direct
        }
        throw ImageDownloadError.missingDownloadURL("No direct download URL is available for \(entry.title).")
    }

    public func downloadAsync(id: String, from url: URL, destinationURL: URL) async throws -> URL {
        if let existing = continuations.removeValue(forKey: id) {
            existing.resume(throwing: CancellationError())
        }
        return try await withCheckedThrowingContinuation { continuation in
            continuations[id] = continuation
            startDownload(id: id, from: url, destinationURL: destinationURL)
        }
    }
}

extension ImageDownloadManager: URLSessionDownloadDelegate {
    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        Task { @MainActor in
            guard let id = self.tasks[downloadTask.taskIdentifier],
                  var item = self.downloads[id] else { return }
            item.bytesWritten = totalBytesWritten
            item.totalBytes = totalBytesExpectedToWrite
            let writtenMB = Double(totalBytesWritten) / (1024 * 1024)
            if totalBytesExpectedToWrite > 0 {
                let totalMB = Double(totalBytesExpectedToWrite) / (1024 * 1024)
                item.statusText = String(format: "%.1f / %.1f MB", writtenMB, totalMB)
            } else {
                item.statusText = String(format: "%.1f MB downloaded", writtenMB)
            }
            self.downloads[id] = item
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = downloadTask.taskIdentifier
        let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        let mimeType = downloadTask.response?.mimeType?.lowercased() ?? ""
        let fm = FileManager.default
        let stagingURL = fm.temporaryDirectory.appendingPathComponent("akron_dl_\(UUID().uuidString).tmp")
        var moveError: Error?
        if !(200..<400).contains(statusCode) {
            moveError = ImageDownloadError.downloadFailed("HTTP \(statusCode) downloading image.")
        } else if mimeType.hasPrefix("text/html") {
            moveError = ImageDownloadError.downloadFailed("Server returned an HTML page instead of a binary ISO image. Use the official portal or select a local ISO.")
        } else {
            do {
                if fm.fileExists(atPath: stagingURL.path) {
                    try fm.removeItem(at: stagingURL)
                }
                try fm.moveItem(at: location, to: stagingURL)
            } catch {
                moveError = error
            }
        }

        Task { @MainActor in
            guard let id = self.tasks.removeValue(forKey: taskID),
                  var item = self.downloads[id] else {
                try? fm.removeItem(at: stagingURL)
                return
            }
            self.urlTasks.removeValue(forKey: id)

            if let moveError {
                try? fm.removeItem(at: stagingURL)
                item.errorMessage = moveError.localizedDescription
                item.statusText = "Failed"
                self.downloads[id] = item
                self.continuations.removeValue(forKey: id)?.resume(throwing: moveError)
                return
            }

            do {
                if fm.fileExists(atPath: item.destinationURL.path) {
                    try fm.removeItem(at: item.destinationURL)
                }
                try fm.moveItem(at: stagingURL, to: item.destinationURL)
                item.isFinished = true
                item.statusText = "Completed"
                self.downloads[id] = item
                self.continuations.removeValue(forKey: id)?.resume(returning: item.destinationURL)
            } catch {
                try? fm.removeItem(at: stagingURL)
                item.errorMessage = error.localizedDescription
                item.statusText = "Failed"
                self.downloads[id] = item
                self.continuations.removeValue(forKey: id)?.resume(throwing: error)
            }
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        Task { @MainActor in
            guard let id = self.tasks.removeValue(forKey: task.taskIdentifier),
                  var item = self.downloads[id] else { return }
            self.urlTasks.removeValue(forKey: id)
            item.errorMessage = error.localizedDescription
            item.statusText = "Failed"
            self.downloads[id] = item
            self.continuations.removeValue(forKey: id)?.resume(throwing: error)
        }
    }
}
