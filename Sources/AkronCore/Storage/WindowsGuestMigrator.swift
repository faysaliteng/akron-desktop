import Foundation

public enum WindowsMigratorError: LocalizedError {
    case invalidGPT(String)
    case hiveNotFound(String)
    case invalidRegistryHive(String)
    case diskWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidGPT(let msg): return msg
        case .hiveNotFound(let msg): return msg
        case .invalidRegistryHive(let msg): return msg
        case .diskWriteFailed(let msg): return msg
        }
    }
}

/// Offline pure-Swift NTFS + Windows Registry (`regf`) migrator that enables inbox `stornvme.sys`
/// and disables Parallels `prl_strg` disk filter so imported Parallels Windows 11 disks boot cleanly under NVMe.
public enum WindowsGuestMigrator {

    private static let msBasicDataGUIDBytes: [UInt8] = [
        0xA2, 0xA0, 0xD0, 0xEB, 0xE5, 0xB9, 0x33, 0x44,
        0x87, 0xC0, 0x68, 0xB6, 0xB7, 0x26, 0x99, 0xC7
    ]

    /// Fast read-only check whether a Windows service (e.g. `viogpudo`, `stornvme`, `vioscsi`) exists in `ControlSet001\Services`.
    public static func isServiceInstalled(_ serviceName: String, in rawDiskURL: URL) -> Bool {
        let fd = open(rawDiskURL.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        guard let gptHeader = try? readAt(fd: fd, offset: 512, count: 512),
              gptHeader.count >= 92,
              String(decoding: gptHeader[0..<8], as: UTF8.self) == "EFI PART" else {
            return false
        }
        let partEntryLBA = gptHeader.winReadUInt64LE(at: 72)
        let numEntries = Int(gptHeader.winReadUInt32LE(at: 80))
        let entrySize = Int(gptHeader.winReadUInt32LE(at: 84))
        guard entrySize >= 128, numEntries > 0, numEntries <= 1024,
              let entriesData = try? readAt(fd: fd, offset: partEntryLBA * 512, count: numEntries * entrySize) else {
            return false
        }

        for idx in 0..<numEntries {
            let base = idx * entrySize
            guard base + 128 <= entriesData.count else { break }
            let typeGUID = Array(entriesData[base..<(base + 16)])
            let startLBA = entriesData.winReadUInt64LE(at: base + 32)
            let endLBA = entriesData.winReadUInt64LE(at: base + 40)
            guard startLBA > 0, endLBA > startLBA, typeGUID == msBasicDataGUIDBytes else { continue }
            let partOffset = startLBA * 512
            guard let bpb = try? readAt(fd: fd, offset: partOffset, count: 512),
                  bpb.count == 512,
                  String(decoding: bpb[3..<11], as: UTF8.self) == "NTFS    ",
                  let reader = try? NTFSPartitionReader(fd: fd, partOffset: partOffset, bpb: bpb),
                  let systemMFT = try? reader.resolvePath(["Windows", "System32", "config", "SYSTEM"]),
                  let (hive, _) = try? reader.readFileAndExtents(mftIndex: systemMFT) else {
                continue
            }
            if hiveHasService(serviceName, in: hive) {
                return true
            }
        }
        return false
    }

    public static func hiveHasService(_ serviceName: String, in hive: Data) -> Bool {
        guard hive.count >= 8192, String(decoding: hive[0..<4], as: UTF8.self) == "regf" else { return false }
        let hbinBase = 4096
        let rootCell = Int(hive.winReadUInt32LE(at: 36))

        func cellSlice(_ off: Int) -> Range<Int>? {
            let absOff = hbinBase + off
            guard absOff + 4 <= hive.count else { return nil }
            let raw = Int32(bitPattern: hive.winReadUInt32LE(at: absOff))
            let len = Int(raw < 0 ? -raw : raw)
            guard len > 4, absOff + len <= hive.count else { return nil }
            return (absOff + 4)..<(absOff + len)
        }
        func nkName(_ off: Int) -> String {
            guard let r = cellSlice(off), r.count >= 76 else { return "" }
            let b = r.lowerBound
            let flags = hive.winReadUInt16LE(at: b + 2)
            let nLen = Int(hive.winReadUInt16LE(at: b + 72))
            guard b + 76 + nLen <= r.upperBound else { return "" }
            let slice = hive[(b + 76)..<(b + 76 + nLen)]
            return (flags & 0x20) != 0
                ? String(decoding: slice, as: UTF8.self)
                : (String(bytes: slice, encoding: .utf16LittleEndian) ?? "")
        }
        func collect(_ listOff: Int) -> [Int] {
            guard let r = cellSlice(listOff), r.count >= 4 else { return [] }
            let b = r.lowerBound
            let sig = String(decoding: hive[b..<(b + 2)], as: UTF8.self)
            let cnt = Int(hive.winReadUInt16LE(at: b + 2))
            var res: [Int] = []
            switch sig {
            case "lf", "lh":
                for i in 0..<cnt where b + 8 + i * 8 <= r.upperBound { res.append(Int(hive.winReadUInt32LE(at: b + 4 + i * 8))) }
            case "li":
                for i in 0..<cnt where b + 8 + i * 4 <= r.upperBound { res.append(Int(hive.winReadUInt32LE(at: b + 4 + i * 4))) }
            case "ri":
                for i in 0..<cnt where b + 8 + i * 4 <= r.upperBound { res.append(contentsOf: collect(Int(hive.winReadUInt32LE(at: b + 4 + i * 4)))) }
            default: break
            }
            return res
        }
        func subkeys(_ nk: Int) -> [Int] {
            guard let r = cellSlice(nk), r.count >= 44 else { return [] }
            let sc = hive.winReadUInt32LE(at: r.lowerBound + 20)
            let lo = hive.winReadUInt32LE(at: r.lowerBound + 28)
            guard sc > 0, lo != 0xFFFFFFFF else { return [] }
            return collect(Int(lo))
        }
        func find(_ nk: Int, _ name: String) -> Int? {
            let t = name.lowercased()
            return subkeys(nk).first { nkName($0).lowercased() == t }
        }
        for csName in ["ControlSet001", "ControlSet002"] {
            if let cs = find(rootCell, csName),
               let svcs = find(cs, "Services"),
               find(svcs, serviceName) != nil {
                return true
            }
        }
        return false
    }

    /// Inspects a raw disk image for a Windows NTFS partition, locates `Windows\System32\config\SYSTEM`,
    /// patches `stornvme` + removes `prl_strg` filter in-place, and updates the `regf` XOR checksum.
    /// Returns `true` if changes were written to disk, or `false` if no changes were needed.
    @discardableResult
    public static func prepareImportedWindowsDiskForNVMe(rawDiskURL: URL) throws -> Bool {
        let fd = open(rawDiskURL.path, O_RDWR)
        guard fd >= 0 else {
            throw WindowsMigratorError.diskWriteFailed("Unable to open disk '\(rawDiskURL.path)': \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }

        let gptHeader = try readAt(fd: fd, offset: 512, count: 512)
        guard gptHeader.count >= 92, String(decoding: gptHeader[0..<8], as: UTF8.self) == "EFI PART" else {
            throw WindowsMigratorError.invalidGPT("Valid GPT header not found on '\(rawDiskURL.lastPathComponent)'.")
        }

        let partEntryLBA = gptHeader.winReadUInt64LE(at: 72)
        let numEntries = Int(gptHeader.winReadUInt32LE(at: 80))
        let entrySize = Int(gptHeader.winReadUInt32LE(at: 84))
        guard entrySize >= 128, numEntries > 0, numEntries <= 1024 else {
            throw WindowsMigratorError.invalidGPT("Unsupported GPT entry table geometry.")
        }

        let entriesData = try readAt(fd: fd, offset: partEntryLBA * 512, count: numEntries * entrySize)
        var ntfsOffsets: [UInt64] = []
        for idx in 0..<numEntries {
            let base = idx * entrySize
            guard base + 128 <= entriesData.count else { break }
            let typeGUID = Array(entriesData[base..<(base + 16)])
            let startLBA = entriesData.winReadUInt64LE(at: base + 32)
            let endLBA = entriesData.winReadUInt64LE(at: base + 40)
            guard startLBA > 0 && endLBA > startLBA else { continue }
            if typeGUID == msBasicDataGUIDBytes {
                ntfsOffsets.append(startLBA * 512)
            }
        }

        guard !ntfsOffsets.isEmpty else {
            throw WindowsMigratorError.hiveNotFound("No Microsoft Basic Data partition found in GPT.")
        }

        for partOffset in ntfsOffsets {
            let bpb = try readAt(fd: fd, offset: partOffset, count: 512)
            guard bpb.count == 512, String(decoding: bpb[3..<11], as: UTF8.self) == "NTFS    " else {
                continue
            }

            let reader = try NTFSPartitionReader(fd: fd, partOffset: partOffset, bpb: bpb)
            guard let systemMFT = try reader.resolvePath(["Windows", "System32", "config", "SYSTEM"]) else {
                continue
            }

            let (originalHive, extents) = try reader.readFileAndExtents(mftIndex: systemMFT)
            var patchedHive = originalHive
            let changed = try patchSYSTEMHiveData(&patchedHive)
            guard changed else { return false }

            // Write ONLY modified 4 KiB pages back to their physical NTFS disk offsets
            let pageSize = 4096
            for pageStart in stride(from: 0, to: min(originalHive.count, patchedHive.count), by: pageSize) {
                let pageEnd = min(pageStart + pageSize, patchedHive.count)
                if originalHive[pageStart..<pageEnd] != patchedHive[pageStart..<pageEnd] {
                    try writeLogicalRange(
                        fd: fd,
                        extents: extents,
                        logicalOffset: pageStart,
                        bytes: patchedHive[pageStart..<pageEnd]
                    )
                }
            }
            fsync(fd)
            return true
        }

        throw WindowsMigratorError.hiveNotFound("Windows\\System32\\config\\SYSTEM hive was not found on any NTFS partition.")
    }

    /// Patches an in-memory Windows `SYSTEM` registry hive (`regf`) in place so `stornvme.sys`
    /// is boot-started (`Start=0`, `StartOverride\0=0`) and Parallels `prl_strg` / `prl_tg` filters are disabled.
    /// Recomputes header `Sequence1`/`Sequence2` and 127-word XOR checksum.
    @discardableResult
    public static func patchSYSTEMHiveData(_ hive: inout Data) throws -> Bool {
        guard hive.count >= 8192, String(decoding: hive[0..<4], as: UTF8.self) == "regf" else {
            throw WindowsMigratorError.invalidRegistryHive("Invalid regf signature on SYSTEM hive.")
        }

        let storedChecksum = hive.winReadUInt32LE(at: 508)
        let computedChecksum = computeRegfHeaderChecksum(hive)
        guard storedChecksum == computedChecksum else {
            throw WindowsMigratorError.invalidRegistryHive(
                String(format: "SYSTEM hive header checksum mismatch (stored 0x%08x vs computed 0x%08x).", storedChecksum, computedChecksum)
            )
        }

        let hbinBase = 4096
        let rootCell = Int(hive.winReadUInt32LE(at: 36))
        var modified = false

        func cellLength(at cellOffset: Int) -> Int {
            let absOff = hbinBase + cellOffset
            guard absOff + 4 <= hive.count else { return 0 }
            let raw = Int32(bitPattern: hive.winReadUInt32LE(at: absOff))
            return Int(raw < 0 ? -raw : raw)
        }

        func cellSlice(at cellOffset: Int) -> Range<Int>? {
            let absOff = hbinBase + cellOffset
            let len = cellLength(at: cellOffset)
            guard len > 4, absOff + len <= hive.count else { return nil }
            return (absOff + 4)..<(absOff + len)
        }

        func nkName(at nkOffset: Int) -> String {
            guard let range = cellSlice(at: nkOffset), range.count >= 76 else { return "" }
            let base = range.lowerBound
            let flags = hive.winReadUInt16LE(at: base + 2)
            let nameLen = Int(hive.winReadUInt16LE(at: base + 72))
            guard base + 76 + nameLen <= range.upperBound else { return "" }
            let slice = hive[(base + 76)..<(base + 76 + nameLen)]
            if (flags & 0x20) != 0 {
                return String(decoding: slice, as: UTF8.self)
            } else {
                return String(bytes: slice, encoding: .utf16LittleEndian) ?? ""
            }
        }

        func subkeyOffsets(of nkOffset: Int) -> [Int] {
            guard let range = cellSlice(at: nkOffset), range.count >= 44 else { return [] }
            let base = range.lowerBound
            let subCount = hive.winReadUInt32LE(at: base + 20)
            let listOff = hive.winReadUInt32LE(at: base + 28)
            guard subCount > 0, listOff != 0xFFFFFFFF else { return [] }
            return collectSubkeyList(at: Int(listOff))
        }

        func collectSubkeyList(at listOffset: Int) -> [Int] {
            guard let range = cellSlice(at: listOffset), range.count >= 4 else { return [] }
            let base = range.lowerBound
            let sig = String(decoding: hive[base..<(base + 2)], as: UTF8.self)
            let count = Int(hive.winReadUInt16LE(at: base + 2))
            var result: [Int] = []
            switch sig {
            case "lf", "lh":
                for i in 0..<count {
                    let pos = base + 4 + i * 8
                    guard pos + 4 <= range.upperBound else { break }
                    result.append(Int(hive.winReadUInt32LE(at: pos)))
                }
            case "li":
                for i in 0..<count {
                    let pos = base + 4 + i * 4
                    guard pos + 4 <= range.upperBound else { break }
                    result.append(Int(hive.winReadUInt32LE(at: pos)))
                }
            case "ri":
                for i in 0..<count {
                    let pos = base + 4 + i * 4
                    guard pos + 4 <= range.upperBound else { break }
                    let childList = Int(hive.winReadUInt32LE(at: pos))
                    result.append(contentsOf: collectSubkeyList(at: childList))
                }
            default:
                break
            }
            return result
        }

        func findSubkey(of nkOffset: Int, named target: String) -> Int? {
            let lower = target.lowercased()
            return subkeyOffsets(of: nkOffset).first { nkName(at: $0).lowercased() == lower }
        }

        func valueKeyOffsets(of nkOffset: Int) -> [Int] {
            guard let range = cellSlice(at: nkOffset), range.count >= 44 else { return [] }
            let base = range.lowerBound
            let valCount = Int(hive.winReadUInt32LE(at: base + 36))
            let valListOff = hive.winReadUInt32LE(at: base + 40)
            guard valCount > 0, valListOff != 0xFFFFFFFF,
                  let listRange = cellSlice(at: Int(valListOff)) else { return [] }
            var out: [Int] = []
            for i in 0..<valCount {
                let pos = listRange.lowerBound + i * 4
                guard pos + 4 <= listRange.upperBound else { break }
                out.append(Int(hive.winReadUInt32LE(at: pos)))
            }
            return out
        }

        func findValueKey(in nkOffset: Int, named name: String) -> Int? {
            let target = name.lowercased()
            for vkOff in valueKeyOffsets(of: nkOffset) {
                guard let range = cellSlice(at: vkOff), range.count >= 20 else { continue }
                let b = range.lowerBound
                let nLen = Int(hive.winReadUInt16LE(at: b + 2))
                let flags = hive.winReadUInt16LE(at: b + 16)
                guard b + 20 + nLen <= range.upperBound else { continue }
                let nSlice = hive[(b + 20)..<(b + 20 + nLen)]
                let nm = (flags & 1) != 0
                    ? String(decoding: nSlice, as: UTF8.self)
                    : (String(bytes: nSlice, encoding: .utf16LittleEndian) ?? "")
                if nm.lowercased() == target {
                    return vkOff
                }
            }
            return nil
        }

        func readDWORD(vkOffset: Int) -> UInt32? {
            guard let range = cellSlice(at: vkOffset), range.count >= 20 else { return nil }
            let b = range.lowerBound
            let dataLen = hive.winReadUInt32LE(at: b + 4)
            let dataOff = hive.winReadUInt32LE(at: b + 8)
            if (dataLen & 0x8000_0000) != 0 {
                return dataOff
            }
            guard let dRange = cellSlice(at: Int(dataOff)), dRange.count >= 4 else { return nil }
            return hive.winReadUInt32LE(at: dRange.lowerBound)
        }

        func setDWORD(in nkOffset: Int, valueName: String, to newVal: UInt32) {
            guard let vkOff = findValueKey(in: nkOffset, named: valueName),
                  let range = cellSlice(at: vkOff), range.count >= 20 else { return }
            let b = range.lowerBound
            let dataLen = hive.winReadUInt32LE(at: b + 4)
            let dataOff = hive.winReadUInt32LE(at: b + 8)
            if (dataLen & 0x8000_0000) != 0 {
                if dataOff != newVal {
                    hive.winWriteUInt32LE(newVal, at: b + 8)
                    modified = true
                }
            } else if let dRange = cellSlice(at: Int(dataOff)), dRange.count >= 4 {
                if hive.winReadUInt32LE(at: dRange.lowerBound) != newVal {
                    hive.winWriteUInt32LE(newVal, at: dRange.lowerBound)
                    modified = true
                }
            }
        }

        func removeMatchingTokensFromMultiSZ(in nkOffset: Int, valueName: String, prefixes: [String]) {
            guard let vkOff = findValueKey(in: nkOffset, named: valueName),
                  let range = cellSlice(at: vkOff), range.count >= 20 else { return }
            let b = range.lowerBound
            let rawDataLen = hive.winReadUInt32LE(at: b + 4)
            guard (rawDataLen & 0x8000_0000) == 0 else { return }
            let byteLen = Int(rawDataLen)
            let dataOff = Int(hive.winReadUInt32LE(at: b + 8))
            guard let dRange = cellSlice(at: dataOff), byteLen >= 2, byteLen <= dRange.count else { return }

            let origSlice = hive[dRange.lowerBound..<(dRange.lowerBound + byteLen)]
            guard let decoded = String(bytes: origSlice, encoding: .utf16LittleEndian) else { return }
            let items = decoded.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
            let lowerPrefixes = prefixes.map { $0.lowercased() }
            let filtered = items.filter { item in
                let low = item.lowercased()
                return !lowerPrefixes.contains(where: { low.hasPrefix($0) })
            }
            guard filtered.count < items.count else { return }

            var newBytes = Data()
            for item in filtered {
                if let u16 = (item + "\0").data(using: .utf16LittleEndian) {
                    newBytes.append(u16)
                }
            }
            newBytes.append(contentsOf: [0, 0]) // terminating UTF-16 NUL

            guard newBytes.count <= dRange.count else { return }
            hive.replaceSubrange(dRange.lowerBound..<(dRange.lowerBound + newBytes.count), with: newBytes)
            if byteLen > newBytes.count {
                hive.replaceSubrange((dRange.lowerBound + newBytes.count)..<(dRange.lowerBound + byteLen), with: Data(repeating: 0, count: byteLen - newBytes.count))
            }
            hive.winWriteUInt32LE(UInt32(newBytes.count), at: b + 4)
            modified = true
        }

        let inboxStorageDrivers = ["stornvme", "storahci", "uaspstor", "pciide", "intelide", "atapi"]
        let foreignGuestServicePrefixes = ["prl_", "parallels", "vmhgfs", "vmmemctl", "vmrawdsk", "vboxguest", "vboxsf", "vboxmouse"]
        let deviceClassGUIDs = [
            "{4d36e967-e325-11ce-bfc1-08002be10318}", // DiskDrive
            "{4d36e96b-e325-11ce-bfc1-08002be10318}", // Keyboard
            "{4d36e96f-e325-11ce-bfc1-08002be10318}"  // Mouse
        ]

        for csName in ["ControlSet001", "ControlSet002"] {
            guard let cs = findSubkey(of: rootCell, named: csName) else { continue }
            if let services = findSubkey(of: cs, named: "Services") {
                for drv in inboxStorageDrivers {
                    if let key = findSubkey(of: services, named: drv) {
                        setDWORD(in: key, valueName: "Start", to: 0)
                        if let startOverride = findSubkey(of: key, named: "StartOverride") {
                            setDWORD(in: startOverride, valueName: "0", to: 0)
                        }
                    }
                }
                for svcOffset in subkeyOffsets(of: services) {
                    let svcName = nkName(at: svcOffset).lowercased()
                    if foreignGuestServicePrefixes.contains(where: { svcName.hasPrefix($0) }) {
                        if let vkOff = findValueKey(in: svcOffset, named: "Start"),
                           let currentStart = readDWORD(vkOffset: vkOff),
                           currentStart != 4 {
                            setDWORD(in: svcOffset, valueName: "Start", to: 4)
                        }
                    }
                }
            }

            if let control = findSubkey(of: cs, named: "Control"),
               let classes = findSubkey(of: control, named: "Class") {
                for guid in deviceClassGUIDs {
                    if let classKey = findSubkey(of: classes, named: guid) {
                        removeMatchingTokensFromMultiSZ(in: classKey, valueName: "LowerFilters", prefixes: ["prl_", "vbox", "vmhgfs", "vmmem"])
                        removeMatchingTokensFromMultiSZ(in: classKey, valueName: "UpperFilters", prefixes: ["prl_", "vbox", "vmhgfs", "vmmem"])
                    }
                }
            }
        }

        guard modified else { return false }

        let nextSeq = hive.winReadUInt32LE(at: 4) &+ 1
        hive.winWriteUInt32LE(nextSeq, at: 4)
        hive.winWriteUInt32LE(nextSeq, at: 8)
        let newChecksum = computeRegfHeaderChecksum(hive)
        hive.winWriteUInt32LE(newChecksum, at: 508)
        return true
    }

    public static func computeRegfHeaderChecksum(_ hive: Data) -> UInt32 {
        var sum: UInt32 = 0
        for i in 0..<127 {
            sum ^= hive.winReadUInt32LE(at: i * 4)
        }
        if sum == 0xFFFF_FFFF { return 0xFFFF_FFFE }
        if sum == 0 { return 1 }
        return sum
    }

    // MARK: - Low-Level Disk I/O

    private static func readAt(fd: Int32, offset: UInt64, count: Int) throws -> Data {
        var buf = Data(count: count)
        let n = buf.withUnsafeMutableBytes { raw -> Int in
            pread(fd, raw.baseAddress!, count, off_t(offset))
        }
        guard n == count else {
            throw WindowsMigratorError.diskWriteFailed("Short read at offset \(offset): read \(n) of \(count) bytes.")
        }
        return buf
    }

    private struct DiskExtent {
        let logicalOffset: Int
        let physicalOffset: UInt64
        let length: Int
    }

    private static func writeLogicalRange(
        fd: Int32,
        extents: [DiskExtent],
        logicalOffset: Int,
        bytes: Data.SubSequence
    ) throws {
        var remaining = bytes.count
        var curLogical = logicalOffset
        var srcIdx = bytes.startIndex

        while remaining > 0 {
            guard let ext = extents.first(where: { curLogical >= $0.logicalOffset && curLogical < $0.logicalOffset + $0.length }) else {
                throw WindowsMigratorError.diskWriteFailed("Unmapped logical offset \(curLogical) during SYSTEM hive writeback.")
            }
            let delta = curLogical - ext.logicalOffset
            let chunk = min(remaining, ext.length - delta)
            let slice = Data(bytes[srcIdx..<(srcIdx + chunk)])
            let phys = ext.physicalOffset + UInt64(delta)
            let written = slice.withUnsafeBytes { raw in
                pwrite(fd, raw.baseAddress!, chunk, off_t(phys))
            }
            guard written == chunk else {
                throw WindowsMigratorError.diskWriteFailed("Failed writing \(chunk) bytes at disk offset \(phys): \(String(cString: strerror(errno)))")
            }
            remaining -= chunk
            curLogical += chunk
            srcIdx += chunk
        }
    }

    // MARK: - Minimal Read-Only NTFS Path & Runlist Reader

    private struct NTFSPartitionReader {
        let fd: Int32
        let partOffset: UInt64
        let clusterSize: Int
        let mftRuns: [(lcn: Int64, length: Int64)]

        init(fd: Int32, partOffset: UInt64, bpb: Data) throws {
            self.fd = fd
            self.partOffset = partOffset
            let bps = Int(bpb.winReadUInt16LE(at: 11))
            let spc = Int(bpb[13])
            guard bps > 0, spc > 0 else {
                throw WindowsMigratorError.invalidGPT("Invalid NTFS geometry.")
            }
            self.clusterSize = bps * spc
            let mftLCN = bpb.winReadUInt64LE(at: 48)
            let mftRec0 = Self.applyUSAFixup(try readAt(fd: fd, offset: partOffset + mftLCN * UInt64(clusterSize), count: 1024), magic: "FILE")
            var runs: [(Int64, Int64)] = []
            Self.iterateAttributes(in: mftRec0) { atype, _, nonRes, nameLen, slice in
                if atype == 0x80 && nameLen == 0 && nonRes != 0 {
                    let runOff = Int(mftRec0.winReadUInt16LE(at: slice.lowerBound + 32))
                    runs = Self.parseRunlist(mftRec0[(slice.lowerBound + runOff)..<slice.upperBound])
                        .compactMap { r in r.allocated ? (r.lcn, r.length) : nil }
                }
            }
            guard !runs.isEmpty else {
                throw WindowsMigratorError.invalidGPT("Unable to locate $MFT runs on NTFS volume.")
            }
            self.mftRuns = runs
        }

        func resolvePath(_ components: [String]) throws -> UInt64? {
            var current: UInt64 = 5 // NTFS root directory
            for comp in components {
                guard let next = try findChild(dirIndex: current, named: comp) else {
                    return nil
                }
                current = next
            }
            return current
        }

        func readFileAndExtents(mftIndex: UInt64) throws -> (Data, [DiskExtent]) {
            let records = try allRecords(for: mftIndex)
            var out = Data()
            var extents: [DiskExtent] = []

            for rec in records {
                Self.iterateAttributes(in: rec) { atype, _, nonRes, nameLen, slice in
                    guard atype == 0x80 && nameLen == 0 else { return }
                    if nonRes == 0 {
                        let dLen = Int(rec.winReadUInt32LE(at: slice.lowerBound + 16))
                        let dOff = Int(rec.winReadUInt16LE(at: slice.lowerBound + 20))
                        let d = rec[(slice.lowerBound + dOff)..<(slice.lowerBound + dOff + dLen)]
                        out.append(d)
                    } else {
                        let runOff = Int(rec.winReadUInt16LE(at: slice.lowerBound + 32))
                        for run in Self.parseRunlist(rec[(slice.lowerBound + runOff)..<slice.upperBound]) {
                            let byteLen = Int(run.length) * clusterSize
                            if run.allocated {
                                let phys = partOffset + UInt64(run.lcn) * UInt64(clusterSize)
                                extents.append(DiskExtent(logicalOffset: out.count, physicalOffset: phys, length: byteLen))
                                if let chunk = try? readAt(fd: fd, offset: phys, count: byteLen) {
                                    out.append(chunk)
                                }
                            } else {
                                out.append(Data(count: byteLen))
                            }
                        }
                    }
                }
            }
            return (out, extents)
        }

        private func readMFTRecord(_ idx: UInt64) throws -> Data {
            var byteOffset = Int64(idx) * 1024
            for (lcn, runClusters) in mftRuns {
                let span = runClusters * Int64(clusterSize)
                if byteOffset < span {
                    let phys = partOffset + UInt64(lcn) * UInt64(clusterSize) + UInt64(byteOffset)
                    return Self.applyUSAFixup(try readAt(fd: fd, offset: phys, count: 1024), magic: "FILE")
                }
                byteOffset -= span
            }
            throw WindowsMigratorError.hiveNotFound("MFT record \(idx) out of range.")
        }

        private func allRecords(for mftIndex: UInt64) throws -> [Data] {
            let baseRec = try readMFTRecord(mftIndex)
            var records = [baseRec]
            var seen: Set<UInt64> = [mftIndex]

            Self.iterateAttributes(in: baseRec) { atype, _, nonRes, _, slice in
                guard atype == 0x20 else { return } // $ATTRIBUTE_LIST
                var attrListData = Data()
                if nonRes == 0 {
                    let dLen = Int(baseRec.winReadUInt32LE(at: slice.lowerBound + 16))
                    let dOff = Int(baseRec.winReadUInt16LE(at: slice.lowerBound + 20))
                    attrListData = Data(baseRec[(slice.lowerBound + dOff)..<(slice.lowerBound + dOff + dLen)])
                } else {
                    let runOff = Int(baseRec.winReadUInt16LE(at: slice.lowerBound + 32))
                    let realSize = Int(baseRec.winReadUInt64LE(at: slice.lowerBound + 48))
                    for run in Self.parseRunlist(baseRec[(slice.lowerBound + runOff)..<slice.upperBound]) where run.allocated {
                        let phys = partOffset + UInt64(run.lcn) * UInt64(clusterSize)
                        let need = min(Int(run.length) * clusterSize, realSize - attrListData.count)
                        if need > 0, let d = try? readAt(fd: fd, offset: phys, count: need) {
                            attrListData.append(d)
                        }
                    }
                }

                var pos = 0
                while pos + 26 <= attrListData.count {
                    let entryLen = Int(attrListData.winReadUInt16LE(at: pos + 4))
                    guard entryLen >= 26 else { break }
                    let mref = attrListData.winReadUInt64LE(at: pos + 16) & 0xFFFF_FFFF_FFFF
                    if !seen.contains(mref), let child = try? readMFTRecord(mref) {
                        seen.insert(mref)
                        records.append(child)
                    }
                    pos += entryLen
                }
            }
            return records
        }

        private func findChild(dirIndex: UInt64, named targetName: String) throws -> UInt64? {
            let lower = targetName.lowercased()
            let records = try allRecords(for: dirIndex)

            for rec in records {
                var foundMFT: UInt64?
                Self.iterateAttributes(in: rec) { atype, _, nonRes, _, slice in
                    if foundMFT != nil { return }
                    if atype == 0x90 { // $INDEX_ROOT
                        let dLen = Int(rec.winReadUInt32LE(at: slice.lowerBound + 16))
                        let dOff = Int(rec.winReadUInt16LE(at: slice.lowerBound + 20))
                        let ir = rec[(slice.lowerBound + dOff)..<(slice.lowerBound + dOff + dLen)]
                        foundMFT = Self.scanIndexEntries(in: Data(ir), headerOffset: 16, targetLower: lower)
                    } else if atype == 0xA0 && nonRes != 0 { // $INDEX_ALLOCATION
                        let runOff = Int(rec.winReadUInt16LE(at: slice.lowerBound + 32))
                        for run in Self.parseRunlist(rec[(slice.lowerBound + runOff)..<slice.upperBound]) where run.allocated {
                            let byteLen = Int(run.length) * clusterSize
                            let phys = partOffset + UInt64(run.lcn) * UInt64(clusterSize)
                            guard let raw = try? readAt(fd: fd, offset: phys, count: byteLen) else { continue }
                            for blkOff in stride(from: 0, to: raw.count, by: 4096) {
                                let end = min(blkOff + 4096, raw.count)
                                let blk = Self.applyUSAFixup(Data(raw[blkOff..<end]), magic: "INDX")
                                if let match = Self.scanIndexEntries(in: blk, headerOffset: 24, targetLower: lower) {
                                    foundMFT = match
                                    return
                                }
                            }
                        }
                    }
                }
                if let foundMFT { return foundMFT }
            }
            return nil
        }

        private static func scanIndexEntries(in data: Data, headerOffset: Int, targetLower: String) -> UInt64? {
            guard data.count >= headerOffset + 12 else { return nil }
            var off = headerOffset + Int(data.winReadUInt32LE(at: headerOffset))
            let end = headerOffset + Int(data.winReadUInt32LE(at: headerOffset + 4))
            while off + 16 <= min(end, data.count) {
                let mref = data.winReadUInt64LE(at: off) & 0xFFFF_FFFF_FFFF
                let entryLen = Int(data.winReadUInt16LE(at: off + 8))
                let flags = data[off + 12]
                if (flags & 2) != 0 || entryLen < 16 { break }
                if off + 82 <= data.count {
                    let nameLen = Int(data[off + 80])
                    if off + 82 + nameLen * 2 <= data.count {
                        let nm = String(bytes: data[(off + 82)..<(off + 82 + nameLen * 2)], encoding: .utf16LittleEndian) ?? ""
                        if nm.lowercased() == targetLower {
                            return mref
                        }
                    }
                }
                off += entryLen
            }
            return nil
        }

        private static func applyUSAFixup(_ raw: Data, magic: String) -> Data {
            guard raw.count >= 512, String(decoding: raw[0..<4], as: UTF8.self) == magic else {
                return raw
            }
            var fixed = raw
            let usaOff = Int(raw.winReadUInt16LE(at: 4))
            let usaCount = Int(raw.winReadUInt16LE(at: 6))
            guard usaOff > 0, usaCount > 1, usaOff + usaCount * 2 <= raw.count else {
                return raw
            }
            for i in 1..<usaCount {
                let sectorEnd = i * 512
                guard sectorEnd <= fixed.count else { break }
                fixed[sectorEnd - 2] = raw[usaOff + i * 2]
                fixed[sectorEnd - 1] = raw[usaOff + i * 2 + 1]
            }
            return fixed
        }

        private static func iterateAttributes(
            in mftRecord: Data,
            body: (_ type: UInt32, _ len: Int, _ nonRes: UInt8, _ nameLen: UInt8, _ slice: Range<Int>) -> Void
        ) {
            guard mftRecord.count >= 48 else { return }
            var off = Int(mftRecord.winReadUInt16LE(at: 20))
            while off + 16 <= mftRecord.count {
                let atype = mftRecord.winReadUInt32LE(at: off)
                if atype == 0xFFFF_FFFF { break }
                let alen = Int(mftRecord.winReadUInt32LE(at: off + 4))
                guard alen >= 16, off + alen <= mftRecord.count else { break }
                body(atype, alen, mftRecord[off + 8], mftRecord[off + 9], off..<(off + alen))
                off += alen
            }
        }

        private static func parseRunlist(_ bytes: Data.SubSequence) -> [(lcn: Int64, length: Int64, allocated: Bool)] {
            var runs: [(Int64, Int64, Bool)] = []
            var idx = bytes.startIndex
            var curLCN: Int64 = 0
            while idx < bytes.endIndex {
                let hdr = bytes[idx]
                idx = bytes.index(after: idx)
                if hdr == 0 { break }
                let lenBytes = Int(hdr & 0x0F)
                let offBytes = Int((hdr >> 4) & 0x0F)
                guard idx + lenBytes + offBytes <= bytes.endIndex else { break }

                var rlen: Int64 = 0
                for i in 0..<lenBytes {
                    rlen |= Int64(bytes[bytes.index(idx, offsetBy: i)]) << (8 * i)
                }
                idx = bytes.index(idx, offsetBy: lenBytes)

                var roff: Int64 = 0
                if offBytes > 0 {
                    for i in 0..<offBytes {
                        roff |= Int64(bytes[bytes.index(idx, offsetBy: i)]) << (8 * i)
                    }
                    let signBit = Int64(1) << (offBytes * 8 - 1)
                    if (roff & signBit) != 0 {
                        roff -= Int64(1) << (offBytes * 8)
                    }
                    idx = bytes.index(idx, offsetBy: offBytes)
                }
                curLCN += roff
                runs.append((curLCN, rlen, offBytes > 0))
            }
            return runs
        }
    }
}

private extension Data {
    func winReadUInt16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func winReadUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) |
        (UInt32(self[offset + 1]) << 8) |
        (UInt32(self[offset + 2]) << 16) |
        (UInt32(self[offset + 3]) << 24)
    }

    func winReadUInt64LE(at offset: Int) -> UInt64 {
        UInt64(winReadUInt32LE(at: offset)) | (UInt64(winReadUInt32LE(at: offset + 4)) << 32)
    }

    mutating func winWriteUInt32LE(_ value: UInt32, at offset: Int) {
        self[offset] = UInt8(value & 0xFF)
        self[offset + 1] = UInt8((value >> 8) & 0xFF)
        self[offset + 2] = UInt8((value >> 16) & 0xFF)
        self[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
}
