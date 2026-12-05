import CryptoKit
import Foundation

/// Parsed semantic version supporting comparison (`1.0.0`, `v1.2.3-beta`).
public struct SemanticVersion: Comparable, Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public var description: String { "\(major).\(minor).\(patch)" }

    public init(major: Int, minor: Int, patch: Int) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
    }

    public init?(string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        let core = stripped.split(separator: "-", maxSplits: 1).first.map(String.init) ?? stripped
        let parts = core.split(separator: ".").compactMap { Int($0) }
        guard !parts.isEmpty else { return nil }
        self.major = parts[0]
        self.minor = parts.count > 1 ? parts[1] : 0
        self.patch = parts.count > 2 ? parts[2] : 0
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

public struct UpdateReleaseInfo: Codable, Equatable, Sendable {
    public var version: String
    public var tagName: String
    public var title: String
    public var notes: String
    public var publishedAt: String?
    public var downloadURL: URL?
    public var sha256SumsURL: URL?
    public var expectedSHA256: String?
    public var assetSizeBytes: Int64?

    public init(
        version: String,
        tagName: String,
        title: String,
        notes: String,
        publishedAt: String? = nil,
        downloadURL: URL? = nil,
        sha256SumsURL: URL? = nil,
        expectedSHA256: String? = nil,
        assetSizeBytes: Int64? = nil
    ) {
        self.version = version
        self.tagName = tagName
        self.title = title
        self.notes = notes
        self.publishedAt = publishedAt
        self.downloadURL = downloadURL
        self.sha256SumsURL = sha256SumsURL
        self.expectedSHA256 = expectedSHA256
        self.assetSizeBytes = assetSizeBytes
    }
}

public enum UpdateCheckState: Equatable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case updateAvailable(UpdateReleaseInfo)
    case downloading(Double, String)
    case verifying
    case readyToInstall(URL, UpdateReleaseInfo)
    case error(String)
}

public enum AutoUpdateError: LocalizedError {
    case invalidResponse(String)
    case sha256Mismatch(expected: String, actual: String)
    case invalidSignature(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse(let msg): return msg
        case .sha256Mismatch(let exp, let act): return "Update SHA-256 mismatch (expected \(exp), got \(act))."
        case .invalidSignature(let msg): return "Update code signature verification failed: \(msg)"
        }
    }
}

/// Native macOS OTA Auto-Updater checking GitHub Releases + `appcast.xml`, verifying SHA-256 & codesign,
/// and atomically replacing the running `.app` bundle.
@MainActor
public final class AutoUpdateManager: NSObject, ObservableObject {
    @Published public var state: UpdateCheckState = .idle
    @Published public var lastCheckedAt: Date?

    public static let defaultCurrentVersion = "1.0.1"

    public var currentVersionString: String {
        if let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !ver.isEmpty {
            return ver
        }
        if let exeURL = Bundle.main.executableURL {
            let plistURL = exeURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Info.plist")
            if let dict = NSDictionary(contentsOf: plistURL),
               let ver = dict["CFBundleShortVersionString"] as? String, !ver.isEmpty {
                return ver
            }
        }
        return Self.defaultCurrentVersion
    }

    public func checkForUpdatesIfDue(lastChecked: Date?, repo: String) {
        if let lastChecked, Date().timeIntervalSince(lastChecked) < 24 * 3600 {
            return
        }
        Task {
            await checkForUpdates(repo: repo)
        }
    }

    public func checkForUpdates(
        repo: String,
        appcastFallbackURL: URL? = nil
    ) async {
        state = .checking
        let currentStr = currentVersionString
        let cleanRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRepo.isEmpty,
              let apiURL = URL(string: "https://api.github.com/repos/\(cleanRepo)/releases/latest") else {
            state = .upToDate(currentVersion: currentStr)
            return
        }
        let effectiveAppcast = appcastFallbackURL
            ?? URL(string: "https://github.com/\(cleanRepo)/releases/latest/download/appcast.xml")

        do {
            var req = URLRequest(url: apiURL)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("AkronDesktop/\(currentStr)", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 12

            let (data, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 404 {
                    lastCheckedAt = Date()
                    state = .upToDate(currentVersion: currentStr)
                    return
                }
                guard (200...299).contains(http.statusCode) else {
                    throw AutoUpdateError.invalidResponse("GitHub Releases returned HTTP \(http.statusCode).")
                }
            }

            let info = try Self.parseGitHubReleaseJSON(data)
            lastCheckedAt = Date()
            if let remoteVer = SemanticVersion(string: info.version),
               let localVer = SemanticVersion(string: currentStr),
               remoteVer > localVer {
                state = .updateAvailable(info)
            } else {
                state = .upToDate(currentVersion: currentStr)
            }
        } catch {
            if let effectiveAppcast,
               let (xmlData, _) = try? await URLSession.shared.data(from: effectiveAppcast),
               let releases = try? Self.parseAppcastXML(xmlData),
               let latest = releases.first {
                lastCheckedAt = Date()
                if let remoteVer = SemanticVersion(string: latest.version),
                   let localVer = SemanticVersion(string: currentStr),
                   remoteVer > localVer {
                    state = .updateAvailable(latest)
                } else {
                    state = .upToDate(currentVersion: currentStr)
                }
                return
            }
            state = .error(error.localizedDescription)
        }
    }

    public func downloadAndStageUpdate(_ info: UpdateReleaseInfo) async {
        guard let url = info.downloadURL else {
            state = .error("No macOS ARM64 archive URL was attached to release \(info.tagName).")
            return
        }

        let fm = FileManager.default
        let cacheDir = VMBundleStore.defaultRootDirectory.appendingPathComponent("Updates", isDirectory: true)
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let archiveURL = cacheDir.appendingPathComponent(url.lastPathComponent)

        do {
            state = .downloading(0.1, "Downloading \(url.lastPathComponent)...")
            let (tmpURL, response) = try await URLSession.shared.download(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw AutoUpdateError.invalidResponse("Asset download failed with HTTP \(http.statusCode).")
            }
            if fm.fileExists(atPath: archiveURL.path) {
                try fm.removeItem(at: archiveURL)
            }
            try fm.moveItem(at: tmpURL, to: archiveURL)
            state = .verifying

            var resolvedSHA = info.expectedSHA256
            if resolvedSHA == nil || resolvedSHA?.isEmpty == true,
               let sumsURL = info.sha256SumsURL,
               let (sumsData, _) = try? await URLSession.shared.data(from: sumsURL) {
                let sumsText = String(decoding: sumsData, as: UTF8.self)
                resolvedSHA = Self.extractSHA256FromText(sumsText, matchingFilename: archiveURL.lastPathComponent)
            }
            if let expected = resolvedSHA, !expected.isEmpty {
                let actual = try Self.sha256Hex(of: archiveURL)
                guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                    throw AutoUpdateError.sha256Mismatch(expected: expected, actual: actual)
                }
            }

            let extractDir = cacheDir.appendingPathComponent("staged-\(info.version)", isDirectory: true)
            try? fm.removeItem(at: extractDir)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

            if archiveURL.pathExtension.lowercased() == "zip" {
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzip.arguments = ["-xk", archiveURL.path, extractDir.path]
                try unzip.run()
                unzip.waitUntilExit()
                guard unzip.terminationStatus == 0 else {
                    throw AutoUpdateError.invalidResponse("Failed extracting update archive.")
                }
            }

            let candidateApp = extractDir.appendingPathComponent("Akron Desktop.app", isDirectory: true)
            if fm.fileExists(atPath: candidateApp.path) {
                Self.stripQuarantine(at: candidateApp)
                try Self.verifyCodeSignature(of: candidateApp)
                var updatedInfo = info
                updatedInfo.expectedSHA256 = resolvedSHA
                state = .readyToInstall(candidateApp, updatedInfo)
            } else {
                state = .readyToInstall(archiveURL, info)
            }
        } catch {
            state = .error(error.localizedDescription)
        }
    }

    public nonisolated static func installStagedApp(_ stagedAppURL: URL, into targetAppURL: URL) throws {
        stripQuarantine(at: stagedAppURL)
        try verifyCodeSignature(of: stagedAppURL)
        let fm = FileManager.default
        if let staged = bundleVersion(of: stagedAppURL),
           let installed = bundleVersion(of: targetAppURL),
           staged < installed {
            throw AutoUpdateError.invalidResponse("Refusing to replace v\(installed) with older v\(staged).")
        }
        // Copy next to the target first and only swap once the copy is complete and verified, so a
        // failed or interrupted copy (e.g. the external update volume going away) never leaves the
        // Mac with no app installed. The old bundle is removed afterwards: exactly one copy remains.
        let newURL = targetAppURL.deletingLastPathComponent().appendingPathComponent(".\(targetAppURL.lastPathComponent).new")
        try? fm.removeItem(at: newURL)
        let copy = Process()
        copy.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        copy.arguments = [stagedAppURL.path, newURL.path]
        try copy.run()
        copy.waitUntilExit()
        guard copy.terminationStatus == 0 else {
            try? fm.removeItem(at: newURL)
            throw AutoUpdateError.invalidResponse("Failed copying updated app into \(targetAppURL.path).")
        }
        try verifyCodeSignature(of: newURL)
        if fm.fileExists(atPath: targetAppURL.path) {
            _ = try fm.replaceItemAt(targetAppURL, withItemAt: newURL)
        } else {
            try fm.moveItem(at: newURL, to: targetAppURL)
        }
        removeStagedUpdate(stagedAppURL)
        let lsreg = Process()
        lsreg.executableURL = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
        lsreg.arguments = ["-f", targetAppURL.path]
        lsreg.standardOutput = FileHandle.nullDevice
        lsreg.standardError = FileHandle.nullDevice
        try? lsreg.run()
        lsreg.waitUntilExit()
    }

    public func installAndRelaunch(stagedAppURL: URL) throws {
        guard stagedAppURL.pathExtension == "app" else {
            throw AutoUpdateError.invalidResponse("Downloaded update is a disk image. Open it from \(stagedAppURL.path) to drag to Applications.")
        }
        Self.stripQuarantine(at: stagedAppURL)
        try Self.verifyCodeSignature(of: stagedAppURL)
        let currentApp = Bundle.main.bundleURL
        guard currentApp.pathExtension == "app" else {
            throw AutoUpdateError.invalidResponse("In-place relaunch requires running from an .app bundle.")
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        let scriptURL = FileManager.default.temporaryDirectory.appendingPathComponent("akron_relaunch_\(pid).sh")
        if let staged = Self.bundleVersion(of: stagedAppURL),
           let installed = Self.bundleVersion(of: currentApp),
           staged < installed {
            throw AutoUpdateError.invalidResponse("Refusing to replace v\(installed) with older v\(staged).")
        }
        let stagedDir = Self.stagedDirectory(containing: stagedAppURL)
        // Swap only after the new copy is complete and verified; on any failure the existing app is
        // kept and relaunched. The staged copy is deleted afterwards so no second app stays on disk.
        let script = """
        #!/bin/bash
        APP=\(Self.shellQuote(currentApp.path))
        NEW="$(dirname "$APP")/.$(basename "$APP").new"
        OLD="$(dirname "$APP")/.$(basename "$APP").old"
        while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
        rm -rf "$NEW" "$OLD"
        if ditto \(Self.shellQuote(stagedAppURL.path)) "$NEW" && /usr/bin/codesign --verify --deep --strict "$NEW" 2>/dev/null; then
            /usr/bin/xattr -dr com.apple.quarantine "$NEW" 2>/dev/null || true
            if mv "$APP" "$OLD" && mv "$NEW" "$APP"; then
                rm -rf "$OLD"
            else
                [ -d "$APP" ] || mv "$OLD" "$APP"
                rm -rf "$NEW"
            fi
        else
            rm -rf "$NEW"
        fi
        \(stagedDir.map { "rm -rf \(Self.shellQuote($0.path))" } ?? "")
        open -a "$APP"
        rm -f "$0"
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [scriptURL.path]
        try proc.run()
    }

    /// Reads CFBundleShortVersionString from an .app bundle on disk.
    public nonisolated static func bundleVersion(of appURL: URL) -> SemanticVersion? {
        let plist = appURL.appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plist),
              let ver = dict["CFBundleShortVersionString"] as? String else { return nil }
        return SemanticVersion(string: ver)
    }

    private nonisolated static func stagedDirectory(containing stagedAppURL: URL) -> URL? {
        let dir = stagedAppURL.deletingLastPathComponent()
        return dir.lastPathComponent.hasPrefix("staged-") ? dir : nil
    }

    private nonisolated static func removeStagedUpdate(_ stagedAppURL: URL) {
        if let dir = stagedDirectory(containing: stagedAppURL) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private nonisolated static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Deletes leftover update payloads (staged-*/backup-* app copies and downloaded archives) whose
    /// version is not newer than the running app, so old full app copies never accumulate on disk.
    /// Returns the removed paths.
    @discardableResult
    public nonisolated static func pruneUpdateCache(currentVersion: String, in updatesDir: URL? = nil) -> [URL] {
        let fm = FileManager.default
        let dir = updatesDir ?? VMBundleStore.defaultRootDirectory.appendingPathComponent("Updates", isDirectory: true)
        guard let current = SemanticVersion(string: currentVersion),
              let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        var removed: [URL] = []
        for item in items {
            let name = item.lastPathComponent
            var version: SemanticVersion?
            if name.hasPrefix("staged-") || name.hasPrefix("backup-") {
                // staged-1.0.1, backup-1.0.2-202611290013
                let rest = name.split(separator: "-").dropFirst().first.map(String.init) ?? ""
                version = SemanticVersion(string: rest)
            } else if name.hasPrefix("Akron-Desktop-v"), ["zip", "dmg"].contains(item.pathExtension.lowercased()) {
                let rest = name.dropFirst("Akron-Desktop-v".count)
                version = SemanticVersion(string: String(rest.split(separator: "-").first ?? ""))
            } else {
                continue
            }
            guard let v = version, v <= current else { continue }
            if (try? fm.removeItem(at: item)) != nil { removed.append(item) }
        }
        return removed
    }

    private nonisolated static func stripQuarantine(at url: URL) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        proc.arguments = ["-dr", "com.apple.quarantine", url.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    // MARK: - Parsers & Crypto Verification (Tested)

    public nonisolated static func parseGitHubReleaseJSON(_ data: Data) throws -> UpdateReleaseInfo {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String else {
            throw AutoUpdateError.invalidResponse("Malformed GitHub Release JSON.")
        }
        let cleanVer = tag.hasPrefix("v") || tag.hasPrefix("V") ? String(tag.dropFirst()) : tag
        let name = (obj["name"] as? String) ?? "Akron Desktop \(tag)"
        let body = (obj["body"] as? String) ?? ""
        let published = obj["published_at"] as? String

        var bestURL: URL?
        var bestSize: Int64?
        var sumsURL: URL?
        if let assets = obj["assets"] as? [[String: Any]] {
            if let sumsAsset = assets.first(where: { ($0["name"] as? String ?? "").uppercased() == "SHA256SUMS.TXT" }),
               let urlStr = sumsAsset["browser_download_url"] as? String {
                sumsURL = URL(string: urlStr)
            }
            // Prefer .zip for atomic OTA replacement, then .dmg
            if let zipAsset = assets.first(where: { ($0["name"] as? String ?? "").lowercased().hasSuffix(".zip") }),
               let urlStr = zipAsset["browser_download_url"] as? String {
                bestURL = URL(string: urlStr)
                bestSize = (zipAsset["size"] as? NSNumber)?.int64Value
            } else if let dmgAsset = assets.first(where: { ($0["name"] as? String ?? "").lowercased().hasSuffix(".dmg") }),
                      let urlStr = dmgAsset["browser_download_url"] as? String {
                bestURL = URL(string: urlStr)
                bestSize = (dmgAsset["size"] as? NSNumber)?.int64Value
            }
        }

        let sha = extractSHA256FromText(body, matchingFilename: bestURL?.lastPathComponent)
        return UpdateReleaseInfo(
            version: cleanVer,
            tagName: tag,
            title: name,
            notes: body,
            publishedAt: published,
            downloadURL: bestURL,
            sha256SumsURL: sumsURL,
            expectedSHA256: sha,
            assetSizeBytes: bestSize
        )
    }

    public nonisolated static func parseAppcastXML(_ data: Data) throws -> [UpdateReleaseInfo] {
        let text = String(decoding: data, as: UTF8.self)
        var results: [UpdateReleaseInfo] = []
        let itemRegex = try NSRegularExpression(pattern: #"<item>([\s\S]*?)</item>"#)
        let matches = itemRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for m in matches {
            guard let r = Range(m.range(at: 1), in: text) else { continue }
            let block = String(text[r])
            let ver = firstMatch(in: block, pattern: #"sparkle:shortVersionString="([^"]+)""#)
                ?? firstMatch(in: block, pattern: #"<version>([^<]+)</version>"#)
                ?? "1.0.0"
            let title = firstMatch(in: block, pattern: #"<title>([^<]+)</title>"#) ?? "Akron Desktop \(ver)"
            let urlStr = firstMatch(in: block, pattern: #"url="([^"]+)""#)
            let sha = firstMatch(in: block, pattern: #"akron:sha256="([0-9a-fA-F]{64})""#)
            let notes = firstMatch(in: block, pattern: #"<description>([\s\S]*?)</description>"#) ?? ""
            results.append(
                UpdateReleaseInfo(
                    version: ver,
                    tagName: "v\(ver)",
                    title: title,
                    notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
                    downloadURL: urlStr.flatMap { URL(string: $0) },
                    expectedSHA256: sha
                )
            )
        }
        return results
    }

    public nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: fileURL)
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = try fh.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public nonisolated static func verifySHA256(of fileURL: URL, expectedHex: String) throws -> Bool {
        let actual = try sha256Hex(of: fileURL)
        return actual.caseInsensitiveCompare(expectedHex.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    public nonisolated static func verifyCodeSignature(of appURL: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["--verify", "--deep", "--strict", appURL.path]
        let err = Pipe()
        proc.standardError = err
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "codesign failed"
            throw AutoUpdateError.invalidSignature(msg.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private nonisolated static func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: text) else {
            return nil
        }
        return String(text[r])
    }

    private nonisolated static func extractSHA256FromText(_ text: String, matchingFilename: String?) -> String? {
        if let matchingFilename, !matchingFilename.isEmpty {
            let escaped = NSRegularExpression.escapedPattern(for: matchingFilename)
            if let hit = firstMatch(in: text, pattern: #"([0-9a-fA-F]{64})\s+\*?"# + escaped) {
                return hit.lowercased()
            }
        }
        return firstMatch(in: text, pattern: #"(?:sha256|SHA-256)[^0-9a-fA-F]*([0-9a-fA-F]{64})"#)?.lowercased()
    }
}
