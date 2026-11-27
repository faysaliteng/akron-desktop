import Foundation
import zlib

public enum DiskImageFormat: String, Sendable {
    case raw
    case iso
    case dmg
    case qcow2
    case vmdkSparse
    case vmdkDescriptor
    case vdi
    case vhdx
    case vhd
    case parallelsHDD
    case parallelsHDSPlain
    case parallelsHDSExpanding
    case compressed

    public var displayName: String {
        switch self {
        case .raw: return "RAW Disk Image"
        case .iso: return "ISO 9660 Optical Image"
        case .dmg: return "Apple Disk Image (.dmg/.cdr)"
        case .qcow2: return "QEMU QCOW2"
        case .vmdkSparse: return "VMware VMDK (Sparse)"
        case .vmdkDescriptor: return "VMware VMDK (Descriptor)"
        case .vdi: return "VirtualBox VDI"
        case .vhdx: return "Microsoft Hyper-V VHDX"
        case .vhd: return "Microsoft VHD"
        case .parallelsHDD: return "Parallels Virtual Disk (.hdd)"
        case .parallelsHDSPlain: return "Parallels Plain Disk (.hds)"
        case .parallelsHDSExpanding: return "Parallels Expanding Disk (.hds)"
        case .compressed: return "Compressed Disk Archive"
        }
    }
}

public enum DiskFormatError: LocalizedError {
    case unreadableSource(String)
    case corruptedHeader(String)
    case unsupportedFeature(String)
    case decompressionFailed(String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableSource(let msg): return "Cannot read disk image: \(msg)"
        case .corruptedHeader(let msg): return "Corrupted disk header: \(msg)"
        case .unsupportedFeature(let msg): return "Unsupported disk feature: \(msg)"
        case .decompressionFailed(let msg): return "Decompression failed: \(msg)"
        case .writeFailed(let msg): return "Failed writing raw disk: \(msg)"
        }
    }
}

/// Zero-dependency pure-Swift disk format detector and sparse RAW converter for Apple Virtualization.
public enum DiskFormatConverter {

    // MARK: - Detection

    public static func detectFormat(at url: URL) throws -> DiskImageFormat {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw DiskFormatError.unreadableSource(url.path)
        }

        if isDir.boolValue {
            let descURL = url.appendingPathComponent("DiskDescriptor.xml")
            if fm.fileExists(atPath: descURL.path) {
                return .parallelsHDD
            }
            throw DiskFormatError.unreadableSource("Directory '\(url.lastPathComponent)' is not a supported .hdd disk bundle.")
        }

        let ext = url.pathExtension.lowercased()
        if ["dmg", "cdr", "sparseimage"].contains(ext) {
            return .dmg
        }

        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let fileSize = try fh.seekToEnd()
        try fh.seek(toOffset: 0)
        let head = try fh.read(upToCount: 512) ?? Data()

        var tail = Data()
        if fileSize >= 512 {
            try fh.seek(toOffset: fileSize - 512)
            tail = try fh.read(upToCount: 512) ?? Data()
        }

        // Magic bytes checks take precedence over file extension (e.g. Ubuntu .img is often QCOW2).
        if head.count >= 4 {
            if head[0] == 0x51 && head[1] == 0x46 && head[2] == 0x49 && head[3] == 0xFB {
                return .qcow2
            }
            if head[0] == 0x4B && head[1] == 0x44 && head[2] == 0x4D && head[3] == 0x56 {
                return .vmdkSparse
            }
            if head[0] == 0xFD && head[1] == 0x37 && head[2] == 0x7A && head[3] == 0x58 {
                return .compressed // .xz
            }
            if head[0] == 0x28 && head[1] == 0xB5 && head[2] == 0x2F && head[3] == 0xFD {
                return .compressed // .zst
            }
            if head[0] == 0x50 && head[1] == 0x4B && head[2] == 0x03 && head[3] == 0x04 {
                return .compressed // .zip
            }
        }
        if head.count >= 2 && head[0] == 0x1F && head[1] == 0x8B {
            return .compressed // .gz
        }
        if head.count >= 3 && head[0] == 0x42 && head[1] == 0x5A && head[2] == 0x68 {
            return .compressed // .bz2
        }

        if head.count >= 8 {
            if String(data: head.prefix(8), encoding: .ascii) == "vhdxfile" {
                return .vhdx
            }
            if String(data: head.prefix(8), encoding: .ascii) == "conectix" ||
               (tail.count >= 8 && String(data: tail.prefix(8), encoding: .ascii) == "conectix") {
                return .vhd
            }
        }

        if head.count >= 16 {
            let prefix16 = String(data: head.prefix(16), encoding: .ascii)
            if prefix16 == "WithoutFreeSpace" || prefix16 == "WithouFreSpacExt" {
                return .parallelsHDSExpanding
            }
        }

        if head.count >= 0x44 && head.readUInt32LE(at: 0x40) == 0xBEDA107F {
            return .vdi
        }

        if let asciiPrefix = String(data: head.prefix(64), encoding: .utf8),
           asciiPrefix.contains("# Disk DescriptorFile") {
            return .vmdkDescriptor
        }

        if tail.count >= 4, String(data: tail.prefix(4), encoding: .ascii) == "koly" {
            return .dmg
        }

        if ["xz", "gz", "zst", "bz2", "zip", "tgz"].contains(ext) {
            return .compressed
        }

        if ext == "iso" {
            return .iso
        }

        if ext == "hds" {
            return .parallelsHDSPlain
        }

        return .raw
    }

    public static func estimateVirtualSize(at url: URL) -> UInt64? {
        guard let fmt = try? detectFormat(at: url) else { return nil }
        switch fmt {
        case .raw, .iso, .parallelsHDSPlain:
            return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64)
        case .qcow2:
            guard let fh = try? FileHandle(forReadingFrom: url),
                  let head = try? fh.read(upToCount: 48),
                  head.count >= 32 else { return nil }
            return head.readUInt64BE(at: 24)
        case .vmdkSparse:
            guard let fh = try? FileHandle(forReadingFrom: url),
                  let head = try? fh.read(upToCount: 32),
                  head.count >= 20 else { return nil }
            return head.readUInt64LE(at: 12) * 512
        case .vdi:
            guard let fh = try? FileHandle(forReadingFrom: url),
                  let head = try? fh.read(upToCount: 0x180),
                  head.count >= 0x178 else { return nil }
            return head.readUInt64LE(at: 0x170)
        case .parallelsHDSExpanding:
            guard let fh = try? FileHandle(forReadingFrom: url),
                  let head = try? fh.read(upToCount: 64),
                  head.count >= 44 else { return nil }
            return head.readUInt64LE(at: 36) * 512
        case .parallelsHDD:
            let xmlURL = url.appendingPathComponent("DiskDescriptor.xml")
            if let xml = try? String(contentsOf: xmlURL, encoding: .utf8),
               let sectors = firstRegexMatch(in: xml, pattern: #"<Disk_size>(\d+)</Disk_size>"#),
               let count = UInt64(sectors) {
                return count * 512
            }
            return nil
        default:
            return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64)
        }
    }

    // MARK: - Conversion Entry Point

    @discardableResult
    public static func convertToRaw(
        sourceURL: URL,
        destinationURL: URL,
        progress: ((Double, String) -> Void)? = nil
    ) throws -> UInt64 {
        let format = try detectFormat(at: sourceURL)
        progress?(0.02, "Detected \(format.displayName)...")

        switch format {
        case .raw, .iso, .parallelsHDSPlain:
            return try copyRaw(from: sourceURL, to: destinationURL, progress: progress)
        case .dmg:
            return try convertDMG(from: sourceURL, to: destinationURL, progress: progress)
        case .compressed:
            return try convertCompressed(from: sourceURL, to: destinationURL, progress: progress)
        case .qcow2:
            return try convertQCOW2(from: sourceURL, to: destinationURL, progress: progress)
        case .vmdkSparse:
            return try convertVMDKSparse(from: sourceURL, to: destinationURL, progress: progress)
        case .vmdkDescriptor:
            return try convertVMDKDescriptor(from: sourceURL, to: destinationURL, progress: progress)
        case .vdi:
            return try convertVDI(from: sourceURL, to: destinationURL, progress: progress)
        case .vhdx:
            return try convertVHDX(from: sourceURL, to: destinationURL, progress: progress)
        case .vhd:
            return try convertVHD(from: sourceURL, to: destinationURL, progress: progress)
        case .parallelsHDD:
            return try convertParallelsHDD(from: sourceURL, to: destinationURL, progress: progress)
        case .parallelsHDSExpanding:
            return try convertParallelsHDSExpanding(from: sourceURL, to: destinationURL, progress: progress)
        }
    }

    // MARK: - Raw / DMG / Compressed

    private static func copyRaw(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        progress?(0.25, "Copying raw disk image...")
        try fm.copyItem(at: sourceURL, to: destinationURL)

        let attrs = try fm.attributesOfItem(atPath: destinationURL.path)
        let rawSize = (attrs[.size] as? UInt64) ?? 0
        let aligned = align512(max(512, rawSize))
        if aligned != rawSize {
            let fd = open(destinationURL.path, O_RDWR)
            guard fd >= 0 else { throw DiskFormatError.writeFailed(String(cString: strerror(errno))) }
            defer { close(fd) }
            if ftruncate(fd, Int64(aligned)) != 0 {
                throw DiskFormatError.writeFailed(String(cString: strerror(errno)))
            }
        }
        progress?(1.0, "Completed")
        return aligned
    }

    private static func convertDMG(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        let fm = FileManager.default
        let tempOut = destinationURL.deletingLastPathComponent()
            .appendingPathComponent("import_tmp_\(UUID().uuidString).cdr")
        defer {
            try? fm.removeItem(at: tempOut)
            try? fm.removeItem(at: URL(fileURLWithPath: tempOut.path + ".cdr"))
        }

        progress?(0.2, "Converting Apple Disk Image via hdiutil...")
        try runTool("/usr/bin/hdiutil", arguments: ["convert", sourceURL.path, "-format", "UDTO", "-o", tempOut.path])

        let producedURL: URL
        if fm.fileExists(atPath: tempOut.path) {
            producedURL = tempOut
        } else if fm.fileExists(atPath: tempOut.path + ".cdr") {
            producedURL = URL(fileURLWithPath: tempOut.path + ".cdr")
        } else {
            throw DiskFormatError.writeFailed("hdiutil did not produce an output image.")
        }

        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: producedURL, to: destinationURL)
        let attrs = try fm.attributesOfItem(atPath: destinationURL.path)
        let size = align512((attrs[.size] as? UInt64) ?? 512)
        progress?(1.0, "Completed")
        return size
    }

    private static func convertCompressed(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        let fm = FileManager.default
        let tempDir = destinationURL.deletingLastPathComponent()
            .appendingPathComponent("import_unpack_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let ext = sourceURL.pathExtension.lowercased()
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let extractedFile = tempDir.appendingPathComponent(baseName.isEmpty ? "disk.img" : baseName)

        progress?(0.1, "Decompressing \(sourceURL.lastPathComponent)...")
        if ext == "zip" {
            try runTool("/usr/bin/ditto", arguments: ["-x", "-k", sourceURL.path, tempDir.path])
        } else if ext == "tgz" || sourceURL.lastPathComponent.lowercased().hasSuffix(".tar.gz") || sourceURL.lastPathComponent.lowercased().hasSuffix(".tar.xz") {
            try runTool("/usr/bin/tar", arguments: ["-xf", sourceURL.path, "-C", tempDir.path])
        } else if ext == "xz" {
            let xz = findTool("xz") ?? "/usr/bin/xz"
            try decompressToFile(tool: xz, args: ["-dc", sourceURL.path], outputURL: extractedFile)
        } else if ext == "zst" {
            guard let zstd = findTool("zstd") else {
                throw DiskFormatError.decompressionFailed("Decompressing .zst requires `zstd` (`brew install zstd`).")
            }
            try decompressToFile(tool: zstd, args: ["-dc", sourceURL.path], outputURL: extractedFile)
        } else if ext == "gz" {
            try decompressToFile(tool: "/usr/bin/gunzip", args: ["-dc", sourceURL.path], outputURL: extractedFile)
        } else if ext == "bz2" {
            try decompressToFile(tool: "/usr/bin/bunzip2", args: ["-dc", sourceURL.path], outputURL: extractedFile)
        } else {
            throw DiskFormatError.decompressionFailed("Unsupported archive format '.\(ext)'.")
        }

        // Find primary disk image inside tempDir
        let candidates = (try? fm.subpathsOfDirectory(atPath: tempDir.path)) ?? []
        let diskExts = Set(["img", "raw", "qcow2", "vmdk", "vdi", "vhdx", "vhd", "dmg", "iso"])
        let chosenPath = candidates
            .map { tempDir.appendingPathComponent($0) }
            .filter { url in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
            }
            .sorted { a, b in
                let aMatch = diskExts.contains(a.pathExtension.lowercased()) ? 1 : 0
                let bMatch = diskExts.contains(b.pathExtension.lowercased()) ? 1 : 0
                if aMatch != bMatch { return aMatch > bMatch }
                let aSize = (try? fm.attributesOfItem(atPath: a.path)[.size] as? UInt64) ?? 0
                let bSize = (try? fm.attributesOfItem(atPath: b.path)[.size] as? UInt64) ?? 0
                return aSize > bSize
            }
            .first

        guard let diskSource = chosenPath else {
            throw DiskFormatError.decompressionFailed("No disk image was found inside '\(sourceURL.lastPathComponent)'.")
        }
        return try convertToRaw(sourceURL: diskSource, destinationURL: destinationURL, progress: progress)
    }

    // MARK: - QCOW2 (v2 & v3, Uncompressed + Deflate Compressed)

    private static func convertQCOW2(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        let fh = try FileHandle(forReadingFrom: sourceURL)
        defer { try? fh.close() }

        let header = try readExact(fh: fh, offset: 0, count: 112)
        guard header.count >= 72,
              header[0] == 0x51, header[1] == 0x46, header[2] == 0x49, header[3] == 0xFB else {
            throw DiskFormatError.corruptedHeader("Invalid QCOW2 magic.")
        }

        let version = header.readUInt32BE(at: 4)
        let backingFileOffset = header.readUInt64BE(at: 8)
        let clusterBits = header.readUInt32BE(at: 20)
        let virtualSize = header.readUInt64BE(at: 24)
        let cryptMethod = header.readUInt32BE(at: 32)
        let l1Size = header.readUInt32BE(at: 36)
        let l1TableOffset = header.readUInt64BE(at: 40)

        guard version == 2 || version == 3 else {
            throw DiskFormatError.unsupportedFeature("Unsupported QCOW2 version \(version).")
        }
        guard backingFileOffset == 0 else {
            throw DiskFormatError.unsupportedFeature("QCOW2 images with external backing files are not supported; flatten first.")
        }
        guard cryptMethod == 0 else {
            throw DiskFormatError.unsupportedFeature("Encrypted QCOW2 images are not supported.")
        }
        guard clusterBits >= 9 && clusterBits <= 21 else {
            throw DiskFormatError.corruptedHeader("Invalid QCOW2 clusterBits \(clusterBits).")
        }
        if version >= 3 && header.count >= 105 {
            let compType = header[104]
            if compType != 0 {
                throw DiskFormatError.unsupportedFeature("QCOW2 compression type \(compType) (only deflate is supported).")
            }
        }

        let clusterSize = 1 << Int(clusterBits)
        let l2Entries = clusterSize / 8
        let writer = try SparseRawWriter(url: destinationURL, virtualSize: align512(virtualSize))
        defer { writer.closeFile() }

        if l1Size == 0 || virtualSize == 0 {
            progress?(1.0, "Completed")
            return align512(virtualSize)
        }

        let l1Data = try readExact(fh: fh, offset: l1TableOffset, count: Int(l1Size) * 8)
        let totalL1 = Int(l1Size)
        let xShift = 62 - (Int(clusterBits) - 8)
        let hostOffsetMask: UInt64 = (1 << xShift) - 1
        let nbSectorsMask: UInt64 = (1 << (62 - xShift)) - 1
        let standardOffsetMask: UInt64 = 0x00FFFFFFFFFFFE00

        for l1Idx in 0..<totalL1 {
            if l1Idx % max(1, totalL1 / 20) == 0 {
                progress?(0.05 + 0.9 * Double(l1Idx) / Double(max(1, totalL1)), "Converting QCOW2 clusters...")
            }
            let l1Entry = l1Data.readUInt64BE(at: l1Idx * 8)
            let l2Offset = l1Entry & standardOffsetMask
            guard l2Offset != 0 else { continue }

            let l2Data = try readExact(fh: fh, offset: l2Offset, count: clusterSize)
            for l2Idx in 0..<l2Entries {
                let guestOffset = (UInt64(l1Idx) * UInt64(l2Entries) + UInt64(l2Idx)) * UInt64(clusterSize)
                if guestOffset >= virtualSize { break }
                let l2Entry = l2Data.readUInt64BE(at: l2Idx * 8)
                if l2Entry == 0 { continue }

                let bytesRemaining = Int(min(UInt64(clusterSize), virtualSize - guestOffset))
                let isCompressed = (l2Entry & (1 << 62)) != 0

                if isCompressed {
                    let compOffset = l2Entry & hostOffsetMask
                    let nbSectors = Int((l2Entry >> xShift) & nbSectorsMask) + 1
                    let compBytes = nbSectors * 512
                    let compData = try readAvailable(fh: fh, offset: compOffset, maxCount: compBytes)
                    let decompressed = try inflateRawDeflate(compData, expectedLength: clusterSize)
                    let slice = decompressed.prefix(bytesRemaining)
                    try writer.write(slice, at: guestOffset)
                } else {
                    let dataOffset = l2Entry & standardOffsetMask
                    // bit 0 == 1 with dataOffset == 0 indicates explicit all-zero cluster in QCOW2 v3
                    if dataOffset == 0 { continue }
                    let rawCluster = try readAvailable(fh: fh, offset: dataOffset, maxCount: bytesRemaining)
                    try writer.write(rawCluster, at: guestOffset)
                }
            }
        }

        progress?(1.0, "Completed")
        return align512(virtualSize)
    }

    // MARK: - VMDK (Monolithic Sparse, StreamOptimized & Text Descriptor)

    private static func convertVMDKSparse(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        let fh = try FileHandle(forReadingFrom: sourceURL)
        defer { try? fh.close() }
        let fileSize = try fh.seekToEnd()

        var header = try readExact(fh: fh, offset: 0, count: 512)
        guard header.readUInt32LE(at: 0) == 0x564D444B else { // "KDMV"
            throw DiskFormatError.corruptedHeader("Invalid VMDK sparse magic.")
        }

        var flags = header.readUInt32LE(at: 8)
        var capacitySectors = header.readUInt64LE(at: 12)
        var grainSizeSectors = header.readUInt64LE(at: 20)
        var numGTEsPerGT = header.readUInt32LE(at: 44)
        var gdOffset = header.readUInt64LE(at: 56)
        var compressAlgorithm = header.readUInt16LE(at: 77)

        // StreamOptimized VMDK places GD at end and stores gdOffset = 0xFFFFFFFFFFFFFFFF in header;
        // footer header resides 1024 bytes before EOF (followed by 512-byte EOS marker).
        if gdOffset == UInt64.max {
            guard fileSize >= 1024 else {
                throw DiskFormatError.corruptedHeader("Truncated streamOptimized VMDK footer.")
            }
            let footer = try readExact(fh: fh, offset: fileSize - 1024, count: 512)
            if footer.readUInt32LE(at: 0) == 0x564D444B {
                header = footer
                flags = header.readUInt32LE(at: 8)
                capacitySectors = header.readUInt64LE(at: 12)
                grainSizeSectors = header.readUInt64LE(at: 20)
                numGTEsPerGT = header.readUInt32LE(at: 44)
                gdOffset = header.readUInt64LE(at: 56)
                compressAlgorithm = header.readUInt16LE(at: 77)
            }
        }

        guard gdOffset != UInt64.max else {
            throw DiskFormatError.corruptedHeader("VMDK Grain Directory offset not resolved.")
        }
        guard grainSizeSectors > 0 && numGTEsPerGT > 0 else {
            throw DiskFormatError.corruptedHeader("Invalid VMDK grain geometry.")
        }

        let virtualSize = capacitySectors * 512
        let writer = try SparseRawWriter(url: destinationURL, virtualSize: align512(virtualSize))
        defer { writer.closeFile() }

        let grainBytes = Int(grainSizeSectors) * 512
        let sectorsPerGT = grainSizeSectors * UInt64(numGTEsPerGT)
        let numGDEntries = Int((capacitySectors + sectorsPerGT - 1) / sectorsPerGT)
        let gdData = try readExact(fh: fh, offset: gdOffset * 512, count: numGDEntries * 4)
        let hasMarkers = (flags & 0x20000) != 0
        let isCompressed = ((flags & 0x10000) != 0) && (compressAlgorithm == 1)

        for gdIdx in 0..<numGDEntries {
            if gdIdx % max(1, numGDEntries / 20) == 0 {
                progress?(0.05 + 0.9 * Double(gdIdx) / Double(max(1, numGDEntries)), "Converting VMDK grains...")
            }
            let gtSector = gdData.readUInt32LE(at: gdIdx * 4)
            guard gtSector != 0 else { continue }

            let gtData = try readExact(fh: fh, offset: UInt64(gtSector) * 512, count: Int(numGTEsPerGT) * 4)
            for gtIdx in 0..<Int(numGTEsPerGT) {
                let gteSector = gtData.readUInt32LE(at: gtIdx * 4)
                guard gteSector != 0 else { continue }

                let guestSector = UInt64(gdIdx) * sectorsPerGT + UInt64(gtIdx) * grainSizeSectors
                if guestSector >= capacitySectors { break }
                let guestOffset = guestSector * 512
                let bytesRemaining = Int(min(UInt64(grainBytes), virtualSize - guestOffset))

                if isCompressed || hasMarkers {
                    // CompressedGrainMarker: lba (8) + size (4) + zlib data
                    let marker = try readExact(fh: fh, offset: UInt64(gteSector) * 512, count: 12)
                    let compSize = Int(marker.readUInt32LE(at: 8))
                    if isCompressed && compSize > 0 {
                        let compData = try readExact(fh: fh, offset: UInt64(gteSector) * 512 + 12, count: compSize)
                        let decompressed = try inflateZlib(compData, expectedLength: grainBytes)
                        try writer.write(decompressed.prefix(bytesRemaining), at: guestOffset)
                        continue
                    }
                }

                let grainData = try readAvailable(fh: fh, offset: UInt64(gteSector) * 512, maxCount: bytesRemaining)
                try writer.write(grainData, at: guestOffset)
            }
        }

        progress?(1.0, "Completed")
        return align512(virtualSize)
    }

    private static func convertVMDKDescriptor(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        let text = try String(contentsOf: sourceURL, encoding: .utf8)
        let baseDir = sourceURL.deletingLastPathComponent()

        struct Extent {
            let sectors: UInt64
            let kind: String
            let filename: String
            let offsetSectors: UInt64
        }

        var extents: [Extent] = []
        let pattern = #"^(?:RW|RDONLY)\s+(\d+)\s+(FLAT|SPARSE|VMFS|ZERO)\s+\"([^\"]+)\"(?:\s+(\d+))?"#
        let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])

        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        for m in matches {
            let sectors = UInt64(nsText.substring(with: m.range(at: 1))) ?? 0
            let kind = nsText.substring(with: m.range(at: 2)).uppercased()
            let filename = nsText.substring(with: m.range(at: 3))
            let offset: UInt64 = m.range(at: 4).location != NSNotFound ? (UInt64(nsText.substring(with: m.range(at: 4))) ?? 0) : 0
            extents.append(Extent(sectors: sectors, kind: kind, filename: filename, offsetSectors: offset))
        }

        guard !extents.isEmpty else {
            throw DiskFormatError.corruptedHeader("VMDK descriptor contains no readable disk extents.")
        }

        let totalSectors = extents.reduce(UInt64(0)) { $0 + $1.sectors }
        let virtualSize = align512(totalSectors * 512)
        let writer = try SparseRawWriter(url: destinationURL, virtualSize: virtualSize)
        defer { writer.closeFile() }

        var cursorOffset: UInt64 = 0
        for (idx, extent) in extents.enumerated() {
            progress?(Double(idx) / Double(extents.count), "Converting VMDK extent \(idx + 1)/\(extents.count)...")
            let extentBytes = extent.sectors * 512
            if extent.kind == "ZERO" {
                cursorOffset += extentBytes
                continue
            }

            let extentURL = baseDir.appendingPathComponent(extent.filename)
            guard FileManager.default.fileExists(atPath: extentURL.path) else {
                throw DiskFormatError.unreadableSource("Missing VMDK extent file '\(extent.filename)'.")
            }

            if extent.kind == "SPARSE" {
                let tmpSlice = destinationURL.deletingLastPathComponent().appendingPathComponent("vmdk_slice_\(UUID().uuidString).raw")
                defer { try? FileManager.default.removeItem(at: tmpSlice) }
                _ = try convertVMDKSparse(from: extentURL, to: tmpSlice, progress: nil)
                let sliceFH = try FileHandle(forReadingFrom: tmpSlice)
                defer { try? sliceFH.close() }
                try copyChunks(from: sliceFH, srcOffset: 0, byteCount: extentBytes, to: writer, dstOffset: cursorOffset)
            } else {
                let flatFH = try FileHandle(forReadingFrom: extentURL)
                defer { try? flatFH.close() }
                try copyChunks(from: flatFH, srcOffset: extent.offsetSectors * 512, byteCount: extentBytes, to: writer, dstOffset: cursorOffset)
            }
            cursorOffset += extentBytes
        }

        progress?(1.0, "Completed")
        return virtualSize
    }

    // MARK: - VirtualBox VDI (Fixed & Dynamic)

    private static func convertVDI(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        let fh = try FileHandle(forReadingFrom: sourceURL)
        defer { try? fh.close() }

        let header = try readExact(fh: fh, offset: 0, count: 512)
        guard header.readUInt32LE(at: 0x40) == 0xBEDA107F else {
            throw DiskFormatError.corruptedHeader("Invalid VDI signature.")
        }

        let imageType = header.readUInt32LE(at: 0x4C) // 1 = Dynamic, 2 = Fixed
        let offsetBlocks = UInt64(header.readUInt32LE(at: 0x154))
        let offsetData = UInt64(header.readUInt32LE(at: 0x158))
        let diskSize = header.readUInt64LE(at: 0x170)
        let blockSize = UInt64(header.readUInt32LE(at: 0x178))
        let blocksInHDD = Int(header.readUInt32LE(at: 0x180))

        let virtualSize = align512(diskSize)
        let writer = try SparseRawWriter(url: destinationURL, virtualSize: virtualSize)
        defer { writer.closeFile() }

        if imageType == 2 {
            progress?(0.2, "Copying fixed VDI image...")
            try copyChunks(from: fh, srcOffset: offsetData, byteCount: diskSize, to: writer, dstOffset: 0)
            progress?(1.0, "Completed")
            return virtualSize
        }

        guard imageType == 1, blockSize > 0 else {
            throw DiskFormatError.unsupportedFeature("Unsupported VDI image type \(imageType).")
        }

        let srcFD = open(sourceURL.path, O_RDONLY)
        guard srcFD >= 0 else {
            throw DiskFormatError.unreadableSource(String(cString: strerror(errno)))
        }
        defer { Darwin.close(srcFD) }

        let bufSize = 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
        defer { buffer.deallocate() }

        let bamData = try readExact(fh: fh, offset: offsetBlocks, count: blocksInHDD * 4)
        for i in 0..<blocksInHDD {
            if i % max(1, blocksInHDD / 20) == 0 {
                progress?(0.05 + 0.9 * Double(i) / Double(max(1, blocksInHDD)), "Converting VDI blocks...")
            }
            let bamEntry = bamData.readUInt32LE(at: i * 4)
            if bamEntry >= 0xFFFFFFFE { continue } // unallocated or zeroed

            let guestOffset = UInt64(i) * blockSize
            if guestOffset >= diskSize { break }
            let srcOffset = offsetData + UInt64(bamEntry) * blockSize
            let toCopy = min(blockSize, diskSize - guestOffset)
            try copyChunksPOSIX(srcFD: srcFD, srcOffset: srcOffset, byteCount: toCopy, to: writer, dstOffset: guestOffset, buffer: buffer, bufferSize: bufSize)
        }

        progress?(1.0, "Completed")
        return virtualSize
    }

    // MARK: - Microsoft Hyper-V VHDX (Fixed & Dynamic)

    private static func convertVHDX(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        let fh = try FileHandle(forReadingFrom: sourceURL)
        defer { try? fh.close() }

        let ident = try readExact(fh: fh, offset: 0, count: 8)
        guard String(data: ident, encoding: .ascii) == "vhdxfile" else {
            throw DiskFormatError.corruptedHeader("Invalid VHDX signature.")
        }

        // Region table sits at 192 KB (0x30000) and 256 KB (0x40000) in VHDX spec.
        var regionTable = try readExact(fh: fh, offset: 0x30000, count: 64 * 1024)
        if String(data: regionTable.prefix(4), encoding: .ascii) != "regi" {
            regionTable = try readExact(fh: fh, offset: 0x40000, count: 64 * 1024)
        }
        guard String(data: regionTable.prefix(4), encoding: .ascii) == "regi" else {
            throw DiskFormatError.corruptedHeader("VHDX Region Table not found.")
        }

        let batGUID = Data([0x66, 0x77, 0xC2, 0x2D, 0x23, 0xF6, 0x00, 0x42, 0x9D, 0x64, 0x11, 0x5E, 0x9B, 0xFD, 0x4A, 0x08])
        let metadataGUID = Data([0x06, 0xA2, 0x7C, 0x8B, 0x90, 0x47, 0x9A, 0x4B, 0xB8, 0xFE, 0x57, 0x5F, 0x05, 0x0F, 0x88, 0x6E])

        let regionCount = Int(regionTable.readUInt32LE(at: 8))
        var batOffset: UInt64?
        var batLength: UInt32 = 0
        var metaOffset: UInt64?
        var metaLength: UInt32 = 0

        for idx in 0..<min(regionCount, 2047) {
            let base = 16 + idx * 32
            let guid = regionTable.subdata(in: base..<(base + 16))
            let offset = regionTable.readUInt64LE(at: base + 16)
            let length = regionTable.readUInt32LE(at: base + 24)
            if guid == batGUID {
                batOffset = offset
                batLength = length
            } else if guid == metadataGUID {
                metaOffset = offset
                metaLength = length
            }
        }

        guard let batOff = batOffset, let metaOff = metaOffset, metaLength >= 64 else {
            throw DiskFormatError.corruptedHeader("Missing VHDX BAT or Metadata region.")
        }

        let metaData = try readExact(fh: fh, offset: metaOff, count: Int(metaLength))
        guard String(data: metaData.prefix(8), encoding: .ascii) == "metadata" else {
            throw DiskFormatError.corruptedHeader("Invalid VHDX metadata table signature.")
        }

        let fileParamsGUID = Data([0x37, 0x67, 0xA1, 0xCA, 0x36, 0xFA, 0x43, 0x4D, 0xB3, 0xB6, 0x33, 0xF0, 0xAA, 0x44, 0xE7, 0x6B])
        let virtualSizeGUID = Data([0x24, 0x42, 0xA5, 0x2F, 0x1B, 0xCD, 0x76, 0x48, 0xB2, 0x11, 0x5D, 0xBE, 0xD8, 0x3B, 0xF4, 0xB8])
        let logicalSectorGUID = Data([0x1D, 0xBF, 0x41, 0x81, 0x6F, 0xA9, 0x09, 0x47, 0xBA, 0x47, 0xF2, 0x33, 0xA8, 0xFA, 0xAB, 0x5F])

        let itemCount = Int(metaData.readUInt16LE(at: 10))
        var blockSize: UInt64 = 32 * 1024 * 1024
        var hasParent = false
        var virtualSize: UInt64 = 0
        var logicalSectorSize: UInt64 = 512

        for idx in 0..<min(itemCount, 2047) {
            let base = 32 + idx * 32
            guard base + 32 <= metaData.count else { break }
            let guid = metaData.subdata(in: base..<(base + 16))
            let valOffset = Int(metaData.readUInt32LE(at: base + 16))
            let valLen = Int(metaData.readUInt32LE(at: base + 20))
            guard valOffset + valLen <= metaData.count else { continue }

            if guid == fileParamsGUID && valLen >= 8 {
                blockSize = UInt64(metaData.readUInt32LE(at: valOffset))
                let pFlags = metaData.readUInt32LE(at: valOffset + 4)
                hasParent = (pFlags & 0x02) != 0
            } else if guid == virtualSizeGUID && valLen >= 8 {
                virtualSize = metaData.readUInt64LE(at: valOffset)
            } else if guid == logicalSectorGUID && valLen >= 4 {
                logicalSectorSize = UInt64(metaData.readUInt32LE(at: valOffset))
            }
        }

        guard !hasParent else {
            throw DiskFormatError.unsupportedFeature("Differencing VHDX images with parent chains are not supported.")
        }
        guard virtualSize > 0 && blockSize > 0 && logicalSectorSize > 0 else {
            throw DiskFormatError.corruptedHeader("Invalid VHDX size or block parameters.")
        }

        let writer = try SparseRawWriter(url: destinationURL, virtualSize: align512(virtualSize))
        defer { writer.closeFile() }

        let totalBlocks = Int((virtualSize + blockSize - 1) / blockSize)
        let chunkRatio = max(1, Int((UInt64(1) << 23) * logicalSectorSize / blockSize))
        let batData = try readExact(fh: fh, offset: batOff, count: Int(batLength))

        let srcFD = open(sourceURL.path, O_RDONLY)
        guard srcFD >= 0 else {
            throw DiskFormatError.unreadableSource(String(cString: strerror(errno)))
        }
        defer { Darwin.close(srcFD) }

        let bufSize = 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
        defer { buffer.deallocate() }

        for blockIdx in 0..<totalBlocks {
            if blockIdx % max(1, totalBlocks / 20) == 0 {
                progress?(0.05 + 0.9 * Double(blockIdx) / Double(max(1, totalBlocks)), "Converting VHDX blocks...")
            }
            // VHDX interleaves 1 sector-bitmap BAT entry after every `chunkRatio` payload entries.
            let batIndex = blockIdx + (blockIdx / chunkRatio)
            guard (batIndex + 1) * 8 <= batData.count else { break }

            let entry = batData.readUInt64LE(at: batIndex * 8)
            let state = entry & 0x7
            if state == 6 { // PAYLOAD_BLOCK_FULLY_PRESENT
                let fileOffsetMB = entry >> 20
                let srcOffset = fileOffsetMB * (1024 * 1024)
                let guestOffset = UInt64(blockIdx) * blockSize
                let bytesToCopy = min(blockSize, virtualSize - guestOffset)
                try copyChunksPOSIX(srcFD: srcFD, srcOffset: srcOffset, byteCount: bytesToCopy, to: writer, dstOffset: guestOffset, buffer: buffer, bufferSize: bufSize)
            }
        }

        progress?(1.0, "Completed")
        return align512(virtualSize)
    }

    // MARK: - Microsoft Connectix VHD (Fixed & Dynamic)

    private static func convertVHD(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        let fh = try FileHandle(forReadingFrom: sourceURL)
        defer { try? fh.close() }
        let fileSize = try fh.seekToEnd()
        guard fileSize >= 512 else {
            throw DiskFormatError.corruptedHeader("VHD file too small.")
        }

        let footer = try readExact(fh: fh, offset: fileSize - 512, count: 512)
        guard String(data: footer.prefix(8), encoding: .ascii) == "conectix" else {
            throw DiskFormatError.corruptedHeader("Invalid VHD footer signature.")
        }

        let dataOffset = footer.readUInt64BE(at: 16)
        let currentSize = footer.readUInt64BE(at: 48)
        let diskType = footer.readUInt32BE(at: 60) // 2 = Fixed, 3 = Dynamic

        let virtualSize = align512(currentSize)
        let writer = try SparseRawWriter(url: destinationURL, virtualSize: virtualSize)
        defer { writer.closeFile() }

        if diskType == 2 {
            progress?(0.2, "Copying fixed VHD image...")
            try copyChunks(from: fh, srcOffset: 0, byteCount: currentSize, to: writer, dstOffset: 0)
            progress?(1.0, "Completed")
            return virtualSize
        }

        guard diskType == 3 else {
            throw DiskFormatError.unsupportedFeature("Unsupported VHD disk type \(diskType) (only Fixed and Dynamic are supported).")
        }

        let dynHeader = try readExact(fh: fh, offset: dataOffset, count: 1024)
        guard String(data: dynHeader.prefix(8), encoding: .ascii) == "cxsparse" else {
            throw DiskFormatError.corruptedHeader("Invalid VHD dynamic header.")
        }

        let tableOffset = dynHeader.readUInt64BE(at: 16)
        let maxTableEntries = Int(dynHeader.readUInt32BE(at: 28))
        let blockSize = UInt64(dynHeader.readUInt32BE(at: 32))
        let sectorsPerBlock = Int(blockSize / 512)
        let bitmapSize = UInt64(((sectorsPerBlock + 7) / 8 + 511) & ~511)

        let batData = try readExact(fh: fh, offset: tableOffset, count: maxTableEntries * 4)
        let srcFD = open(sourceURL.path, O_RDONLY)
        guard srcFD >= 0 else {
            throw DiskFormatError.unreadableSource(String(cString: strerror(errno)))
        }
        defer { Darwin.close(srcFD) }

        let bufSize = 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
        defer { buffer.deallocate() }

        for i in 0..<maxTableEntries {
            if i % max(1, maxTableEntries / 20) == 0 {
                progress?(0.05 + 0.9 * Double(i) / Double(max(1, maxTableEntries)), "Converting VHD blocks...")
            }
            let sectorOffset = batData.readUInt32BE(at: i * 4)
            if sectorOffset == 0xFFFFFFFF { continue }

            let guestOffset = UInt64(i) * blockSize
            if guestOffset >= currentSize { break }
            let srcDataOffset = UInt64(sectorOffset) * 512 + bitmapSize
            let bytesToCopy = min(blockSize, currentSize - guestOffset)
            try copyChunksPOSIX(srcFD: srcFD, srcOffset: srcDataOffset, byteCount: bytesToCopy, to: writer, dstOffset: guestOffset, buffer: buffer, bufferSize: bufSize)
        }

        progress?(1.0, "Completed")
        return virtualSize
    }

    // MARK: - Parallels (.hdd & .hds)

    private static func convertParallelsHDD(
        from hddURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        let fm = FileManager.default
        let descURL = hddURL.appendingPathComponent("DiskDescriptor.xml")
        guard fm.fileExists(atPath: descURL.path) else {
            throw DiskFormatError.corruptedHeader("Parallels DiskDescriptor.xml missing in \(hddURL.lastPathComponent).")
        }

        let xml = try String(contentsOf: descURL, encoding: .utf8)
        let imageFiles = allRegexMatches(in: xml, pattern: #"<File>([^<]+)</File>"#)
        let imageTypes = allRegexMatches(in: xml, pattern: #"<Type>([^<]+)</Type>"#)

        // If snapshot chain has multiple images and Parallels `prl_disk_tool` is installed, merge on a temp CoW copy.
        let prlDiskTool = "/Applications/Parallels Desktop.app/Contents/MacOS/prl_disk_tool"
        if imageFiles.count > 1 && fm.isExecutableFile(atPath: prlDiskTool) {
            let tempHDD = destinationURL.deletingLastPathComponent()
                .appendingPathComponent("prl_merge_\(UUID().uuidString).hdd", isDirectory: true)
            defer { try? fm.removeItem(at: tempHDD) }
            progress?(0.1, "Merging Parallels snapshot chain...")
            try fm.copyItem(at: hddURL, to: tempHDD)
            try runTool(prlDiskTool, arguments: ["merge", "--hdd", tempHDD.path])
            return try convertParallelsHDD(from: tempHDD, to: destinationURL, progress: progress)
        }

        let primaryFilename = imageFiles.first ?? ""
        let hdsURL: URL
        if !primaryFilename.isEmpty, fm.fileExists(atPath: hddURL.appendingPathComponent(primaryFilename).path) {
            hdsURL = hddURL.appendingPathComponent(primaryFilename)
        } else if let fallback = (try? fm.contentsOfDirectory(at: hddURL, includingPropertiesForKeys: nil))?
            .first(where: { $0.pathExtension.lowercased() == "hds" }) {
            hdsURL = fallback
        } else {
            throw DiskFormatError.unreadableSource("No .hds disk data file found inside \(hddURL.lastPathComponent).")
        }

        let isPlain = imageTypes.first?.lowercased() == "plain"
        if isPlain {
            return try copyRaw(from: hdsURL, to: destinationURL, progress: progress)
        }
        return try convertToRaw(sourceURL: hdsURL, destinationURL: destinationURL, progress: progress)
    }

    private static func convertParallelsHDSExpanding(
        from sourceURL: URL,
        to destinationURL: URL,
        progress: ((Double, String) -> Void)?
    ) throws -> UInt64 {
        // Attempt an atomic APFS copy-on-write snapshot before reading so live Parallels VMs
        // produce a consistent point-in-time image without disturbing the source bundle.
        let snapURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent("hds_snap_\(UUID().uuidString).tmp")
        let usingSnap = (clonefile(sourceURL.path, snapURL.path, 0) == 0)
        defer {
            if usingSnap {
                unlink(snapURL.path)
            }
        }
        let readURL = usingSnap ? snapURL : sourceURL

        let srcFD = open(readURL.path, O_RDONLY)
        guard srcFD >= 0 else {
            throw DiskFormatError.unreadableSource(String(cString: strerror(errno)))
        }
        defer { Darwin.close(srcFD) }

        let fh = try FileHandle(forReadingFrom: readURL)
        defer { try? fh.close() }

        let header = try readExact(fh: fh, offset: 0, count: 64)
        let magic = String(data: header.prefix(16), encoding: .ascii) ?? ""
        guard magic == "WithoutFreeSpace" || magic == "WithouFreSpacExt" else {
            throw DiskFormatError.corruptedHeader("Invalid Parallels HDS header signature.")
        }

        let version = header.readUInt32LE(at: 16)
        let tracksSectors = UInt64(header.readUInt32LE(at: 28))
        let batEntries = Int(header.readUInt32LE(at: 32))
        let nbSectors = header.readUInt64LE(at: 36)
        let dataOffSectors = UInt64(header.readUInt32LE(at: 48))

        let clusterBytes = max(512, tracksSectors * 512)
        let virtualSize = align512(nbSectors * 512)
        let writer = try SparseRawWriter(url: destinationURL, virtualSize: virtualSize)
        defer { writer.closeFile() }

        let batData = try readExact(fh: fh, offset: 64, count: batEntries * 4)
        let effectiveDataOffSectors: UInt64 = dataOffSectors > 0 ? dataOffSectors : ((64 + UInt64(batEntries) * 4 + 511) / 512)

        let bufSize = max(1024 * 1024, Int(clusterBytes))
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
        defer { buffer.deallocate() }

        for i in 0..<batEntries {
            if i % max(1, batEntries / 20) == 0 {
                progress?(0.05 + 0.9 * Double(i) / Double(max(1, batEntries)), "Converting Parallels blocks...")
            }
            let entry = UInt64(batData.readUInt32LE(at: i * 4))
            guard entry != 0 else { continue }

            let guestOffset = UInt64(i) * clusterBytes
            if guestOffset >= virtualSize { break }

            let srcOffset: UInt64
            if version == 2 && dataOffSectors > 0 {
                srcOffset = entry * 512
            } else {
                srcOffset = effectiveDataOffSectors * 512 + (entry - 1) * clusterBytes
            }

            let bytesToCopy = min(clusterBytes, virtualSize - guestOffset)
            try copyChunksPOSIX(srcFD: srcFD, srcOffset: srcOffset, byteCount: bytesToCopy, to: writer, dstOffset: guestOffset, buffer: buffer, bufferSize: bufSize)
        }

        progress?(1.0, "Completed")
        return virtualSize
    }

    // MARK: - Low-Level I/O & Compression Helpers

    private static func copyChunksPOSIX(
        srcFD: Int32,
        srcOffset: UInt64,
        byteCount: UInt64,
        to writer: SparseRawWriter,
        dstOffset: UInt64,
        buffer: UnsafeMutableRawPointer,
        bufferSize: Int
    ) throws {
        var copied: UInt64 = 0
        while copied < byteCount {
            let step = Int(min(UInt64(bufferSize), byteCount - copied))
            let n = pread(srcFD, buffer, step, off_t(srcOffset + copied))
            if n < 0 {
                throw DiskFormatError.unreadableSource(String(cString: strerror(errno)))
            }
            if n == 0 { break }
            try writer.writeRaw(buffer, count: n, at: dstOffset + copied)
            copied += UInt64(n)
        }
    }

    private static func copyChunks(
        from fh: FileHandle,
        srcOffset: UInt64,
        byteCount: UInt64,
        to writer: SparseRawWriter,
        dstOffset: UInt64
    ) throws {
        let chunkSize = 1024 * 1024
        var copied: UInt64 = 0
        while copied < byteCount {
            let step = Int(min(UInt64(chunkSize), byteCount - copied))
            let data = try readAvailable(fh: fh, offset: srcOffset + copied, maxCount: step)
            if data.isEmpty { break }
            try writer.write(data, at: dstOffset + copied)
            copied += UInt64(data.count)
        }
    }

    private static func readExact(fh: FileHandle, offset: UInt64, count: Int) throws -> Data {
        try fh.seek(toOffset: offset)
        let data = try fh.read(upToCount: count) ?? Data()
        if data.count < count {
            throw DiskFormatError.corruptedHeader("Unexpected EOF reading \(count) bytes at offset \(offset).")
        }
        return data
    }

    private static func readAvailable(fh: FileHandle, offset: UInt64, maxCount: Int) throws -> Data {
        try fh.seek(toOffset: offset)
        return try fh.read(upToCount: maxCount) ?? Data()
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedLength: Int) throws -> Data {
        try inflateStream(compressed, expectedLength: expectedLength, windowBits: -MAX_WBITS)
    }

    private static func inflateZlib(_ compressed: Data, expectedLength: Int) throws -> Data {
        try inflateStream(compressed, expectedLength: expectedLength, windowBits: MAX_WBITS)
    }

    private static func inflateStream(_ compressed: Data, expectedLength: Int, windowBits: Int32) throws -> Data {
        var output = Data(count: expectedLength)
        var strm = z_stream()
        let initStatus = inflateInit2_(&strm, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw DiskFormatError.decompressionFailed("zlib inflateInit2 failed (\(initStatus)).")
        }
        defer { inflateEnd(&strm) }

        let result: Int32 = compressed.withUnsafeBytes { srcBuf in
            output.withUnsafeMutableBytes { dstBuf in
                strm.next_in = UnsafeMutablePointer<Bytef>(mutating: srcBuf.bindMemory(to: Bytef.self).baseAddress)
                strm.avail_in = uInt(srcBuf.count)
                strm.next_out = dstBuf.bindMemory(to: Bytef.self).baseAddress
                strm.avail_out = uInt(dstBuf.count)
                return inflate(&strm, Z_FINISH)
            }
        }

        if result != Z_STREAM_END && result != Z_OK && result != Z_BUF_ERROR {
            throw DiskFormatError.decompressionFailed("zlib inflate failed with code \(result).")
        }
        return output
    }

    private static func align512(_ value: UInt64) -> UInt64 {
        let block: UInt64 = 512
        return ((value + block - 1) / block) * block
    }

    private static func findTool(_ name: String) -> String? {
        for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
            let path = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    private static func runTool(_ path: String, arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let msg = String(data: data, encoding: .utf8) ?? "Exit code \(proc.terminationStatus)"
            throw DiskFormatError.decompressionFailed(msg.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func decompressToFile(tool: String, args: [String], outputURL: URL) throws {
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let outFH = try FileHandle(forWritingTo: outputURL)
        defer { try? outFH.close() }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: tool)
        proc.arguments = args
        proc.standardOutput = outFH
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let msg = String(data: data, encoding: .utf8) ?? "Exit code \(proc.terminationStatus)"
            throw DiskFormatError.decompressionFailed(msg.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func firstRegexMatch(in text: String, pattern: String) -> String? {
        allRegexMatches(in: text, pattern: pattern).first
    }

    private static func allRegexMatches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard m.numberOfRanges > 1 else { return nil }
            return ns.substring(with: m.range(at: 1))
        }
    }
}

// MARK: - SparseRawWriter & Unaligned Endian Readers

private final class SparseRawWriter {
    private let fd: Int32

    init(url: URL, virtualSize: UInt64) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let handle = open(url.path, O_RDWR | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard handle >= 0 else {
            throw DiskFormatError.writeFailed(String(cString: strerror(errno)))
        }
        if ftruncate(handle, Int64(max(512, virtualSize))) != 0 {
            Darwin.close(handle)
            throw DiskFormatError.writeFailed(String(cString: strerror(errno)))
        }
        self.fd = handle
    }

    func write(_ data: Data, at offset: UInt64) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            try writeRaw(base, count: data.count, at: offset)
        }
    }

    func writeRaw(_ base: UnsafeRawPointer, count: Int, at offset: UInt64) throws {
        guard count > 0 else { return }
        if isAllZero(ptr: base, count: count) { return }

        var written = 0
        while written < count {
            let n = pwrite(fd, base.advanced(by: written), count - written, off_t(offset) + off_t(written))
            if n < 0 {
                throw DiskFormatError.writeFailed(String(cString: strerror(errno)))
            }
            if n == 0 {
                throw DiskFormatError.writeFailed("pwrite returned 0 bytes.")
            }
            written += n
        }
    }

    func closeFile() {
        Darwin.close(fd)
    }

    private func isAllZero(ptr base: UnsafeRawPointer, count byteCount: Int) -> Bool {
        let wordCount = byteCount / 8
        let words = base.assumingMemoryBound(to: UInt64.self)
        for i in 0..<wordCount {
            if words[i] != 0 { return false }
        }
        let tailStart = wordCount * 8
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for i in tailStart..<byteCount {
            if bytes[i] != 0 { return false }
        }
        return true
    }
}

extension Data {
    func readUInt16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) |
        (UInt32(self[offset + 1]) << 8) |
        (UInt32(self[offset + 2]) << 16) |
        (UInt32(self[offset + 3]) << 24)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(at: offset)) | (UInt64(readUInt32LE(at: offset + 4)) << 32)
    }

    func readUInt32BE(at offset: Int) -> UInt32 {
        (UInt32(self[offset]) << 24) |
        (UInt32(self[offset + 1]) << 16) |
        (UInt32(self[offset + 2]) << 8) |
        UInt32(self[offset + 3])
    }

    func readUInt64BE(at offset: Int) -> UInt64 {
        (UInt64(readUInt32BE(at: offset)) << 32) | UInt64(readUInt32BE(at: offset + 4))
    }
}
