import Foundation
import Testing
import Virtualization
import zlib
@testable import AkronCore

@Suite("Provider Import, Hardware Controls & Unattended Provisioning Tests")
struct ProviderImportAndControlsTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AkronImportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private let magic0 = Data("AKRON_SECTOR_0_BOOT_MAGIC_PAYLOAD".utf8)
    private let magicHighOffset: UInt64 = 4 * 1024 * 1024 // 4 MiB
    private let magic4M = Data("AKRON_HIGH_OFFSET_4MB_SENTINEL".utf8)

    private func verifyConvertedRaw(_ rawURL: URL, expectedMinSize: UInt64) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: rawURL.path)
        let size = try #require(attrs[.size] as? UInt64)
        #expect(size >= expectedMinSize)

        let fh = try FileHandle(forReadingFrom: rawURL)
        defer { try? fh.close() }

        let head = try fh.read(upToCount: magic0.count)
        #expect(head == magic0)

        try fh.seek(toOffset: 512 * 1024)
        let mid = try fh.read(upToCount: 64)
        #expect(mid == Data(repeating: 0, count: 64))

        try fh.seek(toOffset: magicHighOffset)
        let high = try fh.read(upToCount: magic4M.count)
        #expect(high == magic4M)
    }

    // MARK: - Granular RAM, CPU, Display & Legacy Decoding

    @Test("VMConfig supports granular MB RAM, backward-compatible legacy JSON, extra disks, and cold-boot detection")
    func granularHardwareControlsAndLegacyCompatibility() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy VM",
          "osFamily": "ubuntu",
          "createdAt": "2026-01-01T00:00:00Z",
          "cpuCount": 4,
          "memoryGB": 6,
          "diskSizeGB": 32,
          "storageBus": "virtio",
          "networkMode": { "type": "nat" },
          "macAddress": "02:aa:bb:cc:dd:ee",
          "sharedFolders": [],
          "enableClipboardSharing": true,
          "enableAudio": true,
          "enableRosetta": true,
          "enableNestedVirtualization": false,
          "display": { "width": 1920, "height": 1200, "autoResize": true },
          "snapshots": [],
          "notes": ""
        }
        """.data(using: .utf8)!

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var decoded = try dec.decode(VMConfig.self, from: legacyJSON)
        #expect(decoded.memoryMB == 6144)
        #expect(decoded.memoryGB == 6)
        #expect(decoded.display.pixelsPerInch == 144)
        #expect(decoded.enableUSBController == true)
        #expect(decoded.enableSerialConsole == true)

        let before = decoded
        decoded.memoryMB = 2560
        #expect(decoded.memoryMB == 2560)
        #expect(decoded.memoryGB == 3)
        #expect(decoded.requiresColdBootWhenChanged(from: before))
        decoded.memoryMB = 3072
        #expect(decoded.memoryGB == 3)

        decoded.additionalDisks.append(ExtraDiskConfig(name: "Scratch", sizeGB: 4, storageBus: .nvme))
        let store = VMBundleStore(rootDirectory: dir)
        let record = try store.createVM(config: decoded)
        let vz = try VMConfigurationBuilder.build(config: record.config, bundleURL: record.bundleURL, validate: false)
        #expect(vz.memorySize == 3072 * 1024 * 1024)
        #expect(vz.storageDevices.count == 2)
        #expect(vz.serialPorts.count == 1)
    }

    // MARK: - Binary Multi-Provider Disk Format Converters

    @Test("QCOW2 v3 converter decodes uncompressed and deflate-compressed clusters")
    func qcow2V3UncompressedAndCompressed() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let qcowURL = dir.appendingPathComponent("test.qcow2")
        let rawURL = dir.appendingPathComponent("out.raw")

        // Cluster size 64 KB (clusterBits = 16), virtual size 8 MB
        let clusterBits: UInt32 = 16
        let clusterSize = 1 << Int(clusterBits) // 65536
        let virtualSize: UInt64 = 8 * 1024 * 1024
        let l1Offset: UInt64 = UInt64(clusterSize)
        let l2Offset: UInt64 = UInt64(clusterSize * 2)
        let data0Offset: UInt64 = UInt64(clusterSize * 3)
        let compOffset: UInt64 = UInt64(clusterSize * 4)

        var cluster64 = Data(count: clusterSize)
        cluster64.replaceSubrange(0..<magic4M.count, with: magic4M)
        let compressedCluster = try rawDeflate(cluster64)

        var img = Data(count: Int(compOffset) + ((compressedCluster.count + 511) / 512) * 512)
        // Header
        img.replaceSubrange(0..<4, with: Data([0x51, 0x46, 0x49, 0xFB]))
        img.writeUInt32BE(3, at: 4) // version 3
        img.writeUInt32BE(clusterBits, at: 20)
        img.writeUInt64BE(virtualSize, at: 24)
        img.writeUInt32BE(1, at: 36) // l1_size
        img.writeUInt64BE(l1Offset, at: 40)
        img.writeUInt32BE(104, at: 96) // header_length

        // L1[0] -> l2Offset (with COPIED bit 63)
        img.writeUInt64BE(l2Offset | (1 << 63), at: Int(l1Offset))

        // L2[0] -> data0Offset (standard cluster)
        img.writeUInt64BE(data0Offset | (1 << 63), at: Int(l2Offset))
        img.replaceSubrange(Int(data0Offset)..<(Int(data0Offset) + magic0.count), with: magic0)

        // L2[64] (64 * 64KB = 4MB) -> compressed cluster
        let xShift = 62 - (Int(clusterBits) - 8) // 54
        let nbSectors = (compressedCluster.count + 511) / 512
        let compEntry = (UInt64(1) << 62) | (UInt64(nbSectors - 1) << xShift) | compOffset
        img.writeUInt64BE(compEntry, at: Int(l2Offset) + 64 * 8)
        img.replaceSubrange(Int(compOffset)..<(Int(compOffset) + compressedCluster.count), with: compressedCluster)

        try img.write(to: qcowURL)
        #expect(try DiskFormatConverter.detectFormat(at: qcowURL) == .qcow2)
        _ = try DiskFormatConverter.convertToRaw(sourceURL: qcowURL, destinationURL: rawURL)
        try verifyConvertedRaw(rawURL, expectedMinSize: virtualSize)
    }

    @Test("VMDK monolithicSparse, streamOptimized (footer GD + zlib), and text descriptor convert cleanly")
    func vmdkAllVariants() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. StreamOptimized VMDK with compressed grains and GD_AT_END footer
        let streamVMDK = dir.appendingPathComponent("stream.vmdk")
        let outStream = dir.appendingPathComponent("stream.raw")
        let grainSectors: UInt64 = 128 // 64 KB
        let grainBytes = Int(grainSectors) * 512
        let capacitySectors: UInt64 = 16384 // 8 MB
        let numGTEsPerGT: UInt32 = 512

        var grain0 = Data(count: grainBytes)
        grain0.replaceSubrange(0..<magic0.count, with: magic0)
        var grain64 = Data(count: grainBytes)
        grain64.replaceSubrange(0..<magic4M.count, with: magic4M)

        let z0 = try zlibCompress(grain0)
        let z64 = try zlibCompress(grain64)

        var file = Data(count: 512) // primary header @ sector 0
        func appendMarkerGrain(lba: UInt64, comp: Data) -> UInt32 {
            let startSector = UInt32(file.count / 512)
            var marker = Data(count: 12)
            marker.writeUInt64LE(lba, at: 0)
            marker.writeUInt32LE(UInt32(comp.count), at: 8)
            file.append(marker)
            file.append(comp)
            let rem = file.count % 512
            if rem != 0 { file.append(Data(count: 512 - rem)) }
            return startSector
        }

        let g0Sec = appendMarkerGrain(lba: 0, comp: z0)
        let g64Sec = appendMarkerGrain(lba: 64 * grainSectors, comp: z64)

        let gtSector = UInt32(file.count / 512)
        var gt = Data(count: Int(numGTEsPerGT) * 4)
        gt.writeUInt32LE(g0Sec, at: 0)
        gt.writeUInt32LE(g64Sec, at: 64 * 4)
        file.append(gt)

        let gdSector = UInt64(file.count / 512)
        var gd = Data(count: 512)
        gd.writeUInt32LE(gtSector, at: 0)
        file.append(gd)

        func makeVMDKHeader(gdOff: UInt64) -> Data {
            var h = Data(count: 512)
            h.writeUInt32LE(0x564D444B, at: 0)
            h.writeUInt32LE(3, at: 4)
            h.writeUInt32LE(0x30001, at: 8) // compressed + markers
            h.writeUInt64LE(capacitySectors, at: 12)
            h.writeUInt64LE(grainSectors, at: 20)
            h.writeUInt32LE(numGTEsPerGT, at: 44)
            h.writeUInt64LE(gdOff, at: 56)
            h.writeUInt16LE(1, at: 77) // deflate
            return h
        }

        file.replaceSubrange(0..<512, with: makeVMDKHeader(gdOff: UInt64.max))
        file.append(makeVMDKHeader(gdOff: gdSector)) // Footer header
        file.append(Data(count: 512)) // EOS marker

        try file.write(to: streamVMDK)
        #expect(try DiskFormatConverter.detectFormat(at: streamVMDK) == .vmdkSparse)
        _ = try DiskFormatConverter.convertToRaw(sourceURL: streamVMDK, destinationURL: outStream)
        try verifyConvertedRaw(outStream, expectedMinSize: capacitySectors * 512)

        // 2. VMDK Text Descriptor + FLAT extent
        let flatURL = dir.appendingPathComponent("disk-flat.vmdk")
        let descURL = dir.appendingPathComponent("disk.vmdk")
        let outFlat = dir.appendingPathComponent("flat.raw")
        var flat = Data(count: 8 * 1024 * 1024)
        flat.replaceSubrange(0..<magic0.count, with: magic0)
        flat.replaceSubrange(Int(magicHighOffset)..<(Int(magicHighOffset) + magic4M.count), with: magic4M)
        try flat.write(to: flatURL)

        let desc = """
        # Disk DescriptorFile
        version=1
        CID=fffffffe
        parentCID=ffffffff
        createType="monolithicFlat"
        RW \(capacitySectors) FLAT "disk-flat.vmdk" 0
        """
        try desc.write(to: descURL, atomically: true, encoding: .utf8)
        #expect(try DiskFormatConverter.detectFormat(at: descURL) == .vmdkDescriptor)
        _ = try DiskFormatConverter.convertToRaw(sourceURL: descURL, destinationURL: outFlat)
        try verifyConvertedRaw(outFlat, expectedMinSize: capacitySectors * 512)
    }

    @Test("VirtualBox VDI, Hyper-V VHDX, VHD, and Parallels .pvm/.hdd/.hds all convert cleanly")
    func vdiVhdxVhdAndParallelsPVM() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let virtualSize: UInt64 = 8 * 1024 * 1024
        let blockSize: Int = 1024 * 1024 // 1 MiB

        // 1. VDI Dynamic
        let vdiURL = dir.appendingPathComponent("box.vdi")
        let outVDI = dir.appendingPathComponent("box.raw")
        var vdi = Data(count: 0x200 + 512 + 2 * blockSize)
        vdi.writeUInt32LE(0xBEDA107F, at: 0x40)
        vdi.writeUInt32LE(1, at: 0x4C) // Dynamic
        vdi.writeUInt32LE(0x200, at: 0x154) // offsetBlocks
        vdi.writeUInt32LE(0x400, at: 0x158) // offsetData
        vdi.writeUInt64LE(virtualSize, at: 0x170)
        vdi.writeUInt32LE(UInt32(blockSize), at: 0x178)
        vdi.writeUInt32LE(8, at: 0x180)
        for i in 0..<8 { vdi.writeUInt32LE(0xFFFFFFFF, at: 0x200 + i * 4) }
        vdi.writeUInt32LE(0, at: 0x200 + 0 * 4)
        vdi.writeUInt32LE(1, at: 0x200 + 4 * 4)
        vdi.replaceSubrange(0x400..<(0x400 + magic0.count), with: magic0)
        vdi.replaceSubrange((0x400 + blockSize)..<(0x400 + blockSize + magic4M.count), with: magic4M)
        try vdi.write(to: vdiURL)
        #expect(try DiskFormatConverter.detectFormat(at: vdiURL) == .vdi)
        _ = try DiskFormatConverter.convertToRaw(sourceURL: vdiURL, destinationURL: outVDI)
        try verifyConvertedRaw(outVDI, expectedMinSize: virtualSize)

        // 2. VHDX Dynamic (with BAT interleaving check)
        let vhdxURL = dir.appendingPathComponent("hyperv.vhdx")
        let outVHDX = dir.appendingPathComponent("hyperv.raw")
        let metaOff: UInt64 = 0x100000
        let batOff: UInt64 = 0x200000
        let pay0Off: UInt64 = 0x300000
        let pay1Off: UInt64 = 0x400000
        var vhdx = Data(count: Int(pay1Off) + blockSize)
        vhdx.replaceSubrange(0..<8, with: Data("vhdxfile".utf8))

        let batGUID = Data([0x66, 0x77, 0xC2, 0x2D, 0x23, 0xF6, 0x00, 0x42, 0x9D, 0x64, 0x11, 0x5E, 0x9B, 0xFD, 0x4A, 0x08])
        let metaGUID = Data([0x06, 0xA2, 0x7C, 0x8B, 0x90, 0x47, 0x9A, 0x4B, 0xB8, 0xFE, 0x57, 0x5F, 0x05, 0x0F, 0x88, 0x6E])
        let fileParamsGUID = Data([0x37, 0x67, 0xA1, 0xCA, 0x36, 0xFA, 0x43, 0x4D, 0xB3, 0xB6, 0x33, 0xF0, 0xAA, 0x44, 0xE7, 0x6B])
        let virtSizeGUID = Data([0x24, 0x42, 0xA5, 0x2F, 0x1B, 0xCD, 0x76, 0x48, 0xB2, 0x11, 0x5D, 0xBE, 0xD8, 0x3B, 0xF4, 0xB8])
        let logSectorGUID = Data([0x1D, 0xBF, 0x41, 0x81, 0x6F, 0xA9, 0x09, 0x47, 0xBA, 0x47, 0xF2, 0x33, 0xA8, 0xFA, 0xAB, 0x5F])

        // Region table @ 0x30000
        vhdx.replaceSubrange(0x30000..<0x30004, with: Data("regi".utf8))
        vhdx.writeUInt32LE(2, at: 0x30008)
        vhdx.replaceSubrange(0x30010..<0x30020, with: batGUID)
        vhdx.writeUInt64LE(batOff, at: 0x30020)
        vhdx.writeUInt32LE(0x100000, at: 0x30028)
        vhdx.replaceSubrange(0x30030..<0x30040, with: metaGUID)
        vhdx.writeUInt64LE(metaOff, at: 0x30040)
        vhdx.writeUInt32LE(0x100000, at: 0x30048)

        // Metadata @ 0x100000
        let m = Int(metaOff)
        vhdx.replaceSubrange(m..<(m + 8), with: Data("metadata".utf8))
        vhdx.writeUInt16LE(3, at: m + 10)
        vhdx.replaceSubrange((m + 32)..<(m + 48), with: fileParamsGUID)
        vhdx.writeUInt32LE(0x1000, at: m + 48); vhdx.writeUInt32LE(8, at: m + 52)
        vhdx.writeUInt32LE(UInt32(blockSize), at: m + 0x1000)

        vhdx.replaceSubrange((m + 64)..<(m + 80), with: virtSizeGUID)
        vhdx.writeUInt32LE(0x1020, at: m + 80); vhdx.writeUInt32LE(8, at: m + 84)
        vhdx.writeUInt64LE(virtualSize, at: m + 0x1020)

        vhdx.replaceSubrange((m + 96)..<(m + 112), with: logSectorGUID)
        vhdx.writeUInt32LE(0x1040, at: m + 112); vhdx.writeUInt32LE(4, at: m + 116)
        vhdx.writeUInt32LE(512, at: m + 0x1040)

        // BAT entries (state=6, MB offset >> 20)
        vhdx.writeUInt64LE(((pay0Off / (1024 * 1024)) << 20) | 6, at: Int(batOff) + 0 * 8)
        vhdx.writeUInt64LE(((pay1Off / (1024 * 1024)) << 20) | 6, at: Int(batOff) + 4 * 8)
        vhdx.replaceSubrange(Int(pay0Off)..<(Int(pay0Off) + magic0.count), with: magic0)
        vhdx.replaceSubrange(Int(pay1Off)..<(Int(pay1Off) + magic4M.count), with: magic4M)
        try vhdx.write(to: vhdxURL)
        #expect(try DiskFormatConverter.detectFormat(at: vhdxURL) == .vhdx)
        _ = try DiskFormatConverter.convertToRaw(sourceURL: vhdxURL, destinationURL: outVHDX)
        try verifyConvertedRaw(outVHDX, expectedMinSize: virtualSize)

        // 3. VHD Dynamic
        let vhdURL = dir.appendingPathComponent("legacy.vhd")
        let outVHD = dir.appendingPathComponent("legacy.raw")
        let vhdBlockSize = 2 * 1024 * 1024
        let bitmapSize = 512 // 4096 sectors -> 512 bytes
        let b0Sec: UInt32 = 5
        let b2Sec: UInt32 = UInt32(5 + (bitmapSize + vhdBlockSize) / 512)
        let footerOff = Int(b2Sec) * 512 + bitmapSize + vhdBlockSize
        var vhd = Data(count: footerOff + 512)
        func writeVHDFooter(at off: Int) {
            vhd.replaceSubrange(off..<(off + 8), with: Data("conectix".utf8))
            vhd.writeUInt64BE(512, at: off + 16)
            vhd.writeUInt64BE(virtualSize, at: off + 48)
            vhd.writeUInt32BE(3, at: off + 60) // Dynamic
        }
        writeVHDFooter(at: 0)
        vhd.replaceSubrange(512..<520, with: Data("cxsparse".utf8))
        vhd.writeUInt64BE(1536, at: 512 + 16) // BAT @ sector 3
        vhd.writeUInt32BE(4, at: 512 + 28)
        vhd.writeUInt32BE(UInt32(vhdBlockSize), at: 512 + 32)
        vhd.writeUInt32BE(b0Sec, at: 1536 + 0 * 4)
        vhd.writeUInt32BE(0xFFFFFFFF, at: 1536 + 1 * 4)
        vhd.writeUInt32BE(b2Sec, at: 1536 + 2 * 4) // block 2 starts at 4 MB
        vhd.writeUInt32BE(0xFFFFFFFF, at: 1536 + 3 * 4)
        vhd.replaceSubrange((Int(b0Sec) * 512 + bitmapSize)..<(Int(b0Sec) * 512 + bitmapSize + magic0.count), with: magic0)
        vhd.replaceSubrange((Int(b2Sec) * 512 + bitmapSize)..<(Int(b2Sec) * 512 + bitmapSize + magic4M.count), with: magic4M)
        writeVHDFooter(at: footerOff)
        try vhd.write(to: vhdURL)
        #expect(try DiskFormatConverter.detectFormat(at: vhdURL) == .vhd)
        _ = try DiskFormatConverter.convertToRaw(sourceURL: vhdURL, destinationURL: outVHD)
        try verifyConvertedRaw(outVHD, expectedMinSize: virtualSize)

        // 4. Full Parallels .pvm bundle with config.pvs + .hdd + Expanding .hds
        let pvmURL = dir.appendingPathComponent("Windows 11 Imported.pvm", isDirectory: true)
        let hddURL = pvmURL.appendingPathComponent("harddisk.hdd", isDirectory: true)
        try FileManager.default.createDirectory(at: hddURL, withIntermediateDirectories: true)

        let pvs = """
        <ParallelsVirtualMachine>
          <Identification><VmName>Win11 From Parallels</VmName></Identification>
          <Settings><General><OsType>8</OsType><OsNumber>2067</OsNumber></General></Settings>
          <Hardware><Cpu><Number>6</Number></Cpu><Memory><RAM>6144</RAM></Memory><NetworkAdapter><MAC>001C4200CB87</MAC></NetworkAdapter></Hardware>
        </ParallelsVirtualMachine>
        """
        try pvs.write(to: pvmURL.appendingPathComponent("config.pvs"), atomically: true, encoding: .utf8)

        let descXML = """
        <Parallels_disk_image>
          <Disk_Parameters><Disk_size>16384</Disk_size></Disk_Parameters>
          <StorageData><Storage><Image><Type>Compressed</Type><File>harddisk.0.hds</File></Image></Storage></StorageData>
        </Parallels_disk_image>
        """
        try descXML.write(to: hddURL.appendingPathComponent("DiskDescriptor.xml"), atomically: true, encoding: .utf8)

        let tracksSectors: UInt32 = 2048 // 1 MiB clusters
        let clusterBytes = Int(tracksSectors) * 512
        let dataOffSectors: UInt32 = 4
        let c0Sec = dataOffSectors
        let c1Sec = dataOffSectors + tracksSectors
        var hds = Data(count: Int(c1Sec) * 512 + clusterBytes)
        hds.replaceSubrange(0..<16, with: Data("WithoutFreeSpace".utf8))
        hds.writeUInt32LE(2, at: 16)
        hds.writeUInt32LE(tracksSectors, at: 28)
        hds.writeUInt32LE(8, at: 32)
        hds.writeUInt64LE(16384, at: 36)
        hds.writeUInt32LE(dataOffSectors, at: 48)
        hds.writeUInt32LE(c0Sec, at: 64 + 0 * 4)
        hds.writeUInt32LE(c1Sec, at: 64 + 4 * 4) // 4 MB offset
        hds.replaceSubrange(Int(c0Sec) * 512..<(Int(c0Sec) * 512 + magic0.count), with: magic0)
        hds.replaceSubrange(Int(c1Sec) * 512..<(Int(c1Sec) * 512 + magic4M.count), with: magic4M)
        try hds.write(to: hddURL.appendingPathComponent("harddisk.0.hds"))

        let store = VMBundleStore(rootDirectory: dir.appendingPathComponent("AkronStore"))
        let importedPVM = try VMImportEngine.importVM(from: pvmURL, store: store)
        #expect(importedPVM.config.name == "Win11 From Parallels")
        #expect(importedPVM.config.osFamily == .windows11)
        #expect(importedPVM.config.cpuCount == 6)
        #expect(importedPVM.config.memoryMB == 6144)
        #expect(importedPVM.config.storageBus == .nvme)
        #expect(importedPVM.config.macAddress == "00:1c:42:00:cb:87")
        #expect(importedPVM.config.importedFromProvider == "Parallels Desktop (.pvm)")
        try verifyConvertedRaw(VMBundleStore.diskURL(in: importedPVM.bundleURL), expectedMinSize: virtualSize)

        // 5. Parallels .pvm with InterfaceType=2 (SATA) resolves to .sata and .qemuHVF,
        // and unallocated sparse disk reports 0 allocated bytes + PPM->PNG conversion works
        let sataPvs = """
        <ParallelsVirtualMachine>
          <Identification><VmName>Win11 SATA</VmName></Identification>
          <Settings><General><OsType>8</OsType><OsNumber>2067</OsNumber></General></Settings>
          <Hardware>
            <Cpu><Number>4</Number></Cpu>
            <Memory><RAM>4096</RAM></Memory>
            <Hdd id="0"><InterfaceType>2</InterfaceType><SystemName>harddisk.hdd</SystemName></Hdd>
          </Hardware>
        </ParallelsVirtualMachine>
        """
        try sataPvs.write(to: pvmURL.appendingPathComponent("config.pvs"), atomically: true, encoding: .utf8)
        let sataSpec = try VMImportEngine.inspect(url: pvmURL)
        #expect(sataSpec.storageBus == .nvme)

        let emptyCfg = VMConfig(name: "Empty Sparse", osFamily: .windows11, storageBus: .sata)
        let emptyRec = try store.createVM(config: emptyCfg)
        #expect(emptyRec.actualDiskBytes == 0)
        #expect(emptyRec.config.resolvedHypervisorEngine == .qemuHVF)

        var ppm = Data("P6\n2 2\n255\n".utf8)
        ppm.append(contentsOf: [
            255, 0, 0,
            0, 255, 0,
            0, 0, 255,
            255, 255, 255
        ])
        let png = try QEMUHVFBackend.convertPPMToPNG(ppmData: ppm)
        #expect(png.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))

        // 6. Windows SYSTEM regf hive migrator patches stornvme StartOverride + removes prl_strg cleanly
        var hive = Data(count: 8192)
        hive.replaceSubrange(0..<4, with: Data("regf".utf8))
        hive.writeUInt32LE(10, at: 4)
        hive.writeUInt32LE(10, at: 8)
        hive.writeUInt32LE(0x20, at: 36) // root_cell

        func writeCell(_ cellOff: Int, payload: Data) {
            let total = ((payload.count + 4 + 7) / 8) * 8
            let negSize = UInt32(bitPattern: Int32(-total))
            hive.writeUInt32LE(negSize, at: 4096 + cellOff)
            hive.replaceSubrange((4096 + cellOff + 4)..<(4096 + cellOff + 4 + payload.count), with: payload)
        }
        func makeNK(name: String, subkeysListOff: UInt32 = 0xFFFFFFFF, subCount: UInt32 = 0, valListOff: UInt32 = 0xFFFFFFFF, valCount: UInt32 = 0) -> Data {
            var nk = Data(count: 76 + name.count)
            nk.writeUInt16LE(0x6B6E, at: 0) // "nk"
            nk.writeUInt16LE(0x0020, at: 2) // compressed ASCII
            nk.writeUInt32LE(subCount, at: 20)
            nk.writeUInt32LE(subkeysListOff, at: 28)
            nk.writeUInt32LE(valCount, at: 36)
            nk.writeUInt32LE(valListOff, at: 40)
            nk.writeUInt16LE(UInt16(name.count), at: 72)
            nk.replaceSubrange(76..<(76 + name.count), with: Data(name.utf8))
            return nk
        }
        func makeLF(_ children: [UInt32]) -> Data {
            var lf = Data(count: 4 + children.count * 8)
            lf.replaceSubrange(0..<2, with: Data("lf".utf8))
            lf.writeUInt16LE(UInt16(children.count), at: 2)
            for (i, c) in children.enumerated() { lf.writeUInt32LE(c, at: 4 + i * 8) }
            return lf
        }
        func makeVK(name: String, inlineDWORD: UInt32? = nil, dataCellOff: UInt32 = 0, dataLen: UInt32 = 0) -> Data {
            var vk = Data(count: 20 + name.count)
            vk.writeUInt16LE(0x6B76, at: 0) // "vk"
            vk.writeUInt16LE(UInt16(name.count), at: 2)
            if let dw = inlineDWORD {
                vk.writeUInt32LE(0x8000_0004, at: 4)
                vk.writeUInt32LE(dw, at: 8)
                vk.writeUInt32LE(4, at: 12)
            } else {
                vk.writeUInt32LE(dataLen, at: 4)
                vk.writeUInt32LE(dataCellOff, at: 8)
                vk.writeUInt32LE(7, at: 12)
            }
            vk.writeUInt16LE(1, at: 16)
            vk.replaceSubrange(20..<(20 + name.count), with: Data(name.utf8))
            return vk
        }
        func makeVL(_ vkOffs: [UInt32]) -> Data {
            var vl = Data(count: vkOffs.count * 4)
            for (i, o) in vkOffs.enumerated() { vl.writeUInt32LE(o, at: i * 4) }
            return vl
        }

        // Layout: Root(0x20)->LF(0xA0)->CS1(0xC0)->LF(0x140)->[Services(0x160), Control(0x1E0)]
        writeCell(0x20, payload: makeNK(name: "Root", subkeysListOff: 0xA0, subCount: 1))
        writeCell(0xA0, payload: makeLF([0xC0]))
        writeCell(0xC0, payload: makeNK(name: "ControlSet001", subkeysListOff: 0x140, subCount: 2))
        writeCell(0x140, payload: makeLF([0x160, 0x1E0]))
        // Services(0x160)->LF(0x260)->[stornvme(0x280), prl_strg(0x300)]
        writeCell(0x160, payload: makeNK(name: "Services", subkeysListOff: 0x260, subCount: 2))
        writeCell(0x260, payload: makeLF([0x280, 0x300]))
        writeCell(0x280, payload: makeNK(name: "stornvme", subkeysListOff: 0x380, subCount: 1))
        writeCell(0x380, payload: makeLF([0x3A0]))
        writeCell(0x3A0, payload: makeNK(name: "StartOverride", valListOff: 0x420, valCount: 1))
        writeCell(0x420, payload: makeVL([0x440]))
        writeCell(0x440, payload: makeVK(name: "0", inlineDWORD: 3))

        writeCell(0x300, payload: makeNK(name: "prl_strg", valListOff: 0x480, valCount: 1))
        writeCell(0x480, payload: makeVL([0x4A0]))
        writeCell(0x4A0, payload: makeVK(name: "Start", inlineDWORD: 0))

        // Control(0x1E0)->LF(0x500)->Class(0x520)->LF(0x5A0)->DiskClass(0x5C0)
        writeCell(0x1E0, payload: makeNK(name: "Control", subkeysListOff: 0x500, subCount: 1))
        writeCell(0x500, payload: makeLF([0x520]))
        writeCell(0x520, payload: makeNK(name: "Class", subkeysListOff: 0x5A0, subCount: 1))
        writeCell(0x5A0, payload: makeLF([0x5C0]))
        writeCell(0x5C0, payload: makeNK(name: "{4d36e967-e325-11ce-bfc1-08002be10318}", valListOff: 0x660, valCount: 1))
        writeCell(0x660, payload: makeVL([0x680]))
        let multiSZ = "prl_strg\0EhStorClass\0\0".data(using: .utf16LittleEndian)!
        writeCell(0x680, payload: makeVK(name: "LowerFilters", dataCellOff: 0x6D0, dataLen: UInt32(multiSZ.count)))
        writeCell(0x6D0, payload: multiSZ)

        hive.writeUInt32LE(WindowsGuestMigrator.computeRegfHeaderChecksum(hive), at: 508)
        let didPatch = try WindowsGuestMigrator.patchSYSTEMHiveData(&hive)
        #expect(didPatch == true)
        #expect(hive.readUInt32LE(at: 4) == 11)
        #expect(hive.readUInt32LE(at: 8) == 11)
        #expect(hive.readUInt32LE(at: 508) == WindowsGuestMigrator.computeRegfHeaderChecksum(hive))
        #expect(hive.readUInt32LE(at: 4096 + 0x440 + 4 + 8) == 0) // stornvme StartOverride[0] == 0
        #expect(hive.readUInt32LE(at: 4096 + 0x4A0 + 4 + 8) == 4) // prl_strg Start == 4
        let patchedLen = Int(hive.readUInt32LE(at: 4096 + 0x680 + 4 + 4))
        let patchedStr = String(bytes: hive[(4096 + 0x6D0 + 4)..<(4096 + 0x6D0 + 4 + patchedLen)], encoding: .utf16LittleEndian)
        #expect(patchedStr == "EhStorClass\0\0")
        #expect(WindowsGuestMigrator.hiveHasService("stornvme", in: hive) == true)
        #expect(WindowsGuestMigrator.hiveHasService("viogpudo", in: hive) == false)

        // 7. BootOrderPriority, ConsoleScaleMode, and PortForwardRule backward-compatible Codable defaults
        var modernCfg = VMConfig(
            name: "Enterprise Win11",
            osFamily: .windows11,
            bootOrder: .diskFirst,
            portForwards: [PortForwardRule(name: "RDP", proto: "tcp", hostPort: 33890, guestPort: 3389)],
            consoleScaleMode: .pixel1x
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let json = try enc.encode(modernCfg)
        let decodedModern = try dec.decode(VMConfig.self, from: json)
        #expect(decodedModern.bootOrder == .diskFirst)
        #expect(decodedModern.consoleScaleMode == .pixel1x)
        #expect(decodedModern.portForwards.count == 1)
        #expect(decodedModern.portForwards.first?.hostPort == 33890)
        modernCfg.bootOrder = .cdFirst
        #expect(modernCfg.requiresColdBootWhenChanged(from: decodedModern))

        // 8. Guest Tools ISO generator builds valid AKRONTOOLS ISO containing executable & Install-Guest-Tools.cmd
        let fakeExe = dir.appendingPathComponent("virtio-win-guest-tools.exe")
        try Data("MZ-AKRON-GUEST-TOOLS".utf8).write(to: fakeExe)
        let guestISO = dir.appendingPathComponent("akron-guest-tools.iso")
        let builtISO = try UnattendedProvisioner.prepareWindowsGuestToolsISO(executableURL: fakeExe, destinationISO: guestISO)
        let isoBytes = try Data(contentsOf: builtISO)
        #expect(isoBytes.count > 2048)
        #expect(isoBytes.range(of: Data("AKRONTOOLS".utf8)) != nil)
    }

    @Test("UTM, VMware, VirtualBox .vbox, and OVF/OVA bundles import with metadata")
    func utmVmwareVboxAndOvaImport() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VMBundleStore(rootDirectory: dir.appendingPathComponent("AkronStore"))

        var rawData = Data(count: 8 * 1024 * 1024)
        rawData.replaceSubrange(0..<magic0.count, with: magic0)
        rawData.replaceSubrange(Int(magicHighOffset)..<(Int(magicHighOffset) + magic4M.count), with: magic4M)

        // 1. UTM bundle
        let utmURL = dir.appendingPathComponent("Kali.utm", isDirectory: true)
        try FileManager.default.createDirectory(at: utmURL.appendingPathComponent("Data"), withIntermediateDirectories: true)
        try rawData.write(to: utmURL.appendingPathComponent("Data/kali.img"))
        let utmPlist: [String: Any] = [
            "Information": ["Name": "Kali UTM"],
            "System": ["CPUCount": 4, "MemorySize": 4096],
            "Drive": [["ImageName": "kali.img", "ImageType": "Disk"]]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: utmPlist, format: .xml, options: 0)
        try plistData.write(to: utmURL.appendingPathComponent("config.plist"))

        let utmRec = try VMImportEngine.importVM(from: utmURL, store: store)
        #expect(utmRec.config.name == "Kali UTM")
        #expect(utmRec.config.osFamily == .kaliLinux)
        #expect(utmRec.config.cpuCount == 4)
        #expect(utmRec.config.memoryMB == 4096)
        try verifyConvertedRaw(VMBundleStore.diskURL(in: utmRec.bundleURL), expectedMinSize: 8 * 1024 * 1024)

        // 2. VMware .vmwarevm bundle
        let vmwareURL = dir.appendingPathComponent("Ubuntu.vmwarevm", isDirectory: true)
        try FileManager.default.createDirectory(at: vmwareURL, withIntermediateDirectories: true)
        try rawData.write(to: vmwareURL.appendingPathComponent("ubuntu-flat.vmdk"))
        try """
        # Disk DescriptorFile
        version=1
        RW 16384 FLAT "ubuntu-flat.vmdk" 0
        """.write(to: vmwareURL.appendingPathComponent("ubuntu.vmdk"), atomically: true, encoding: .utf8)
        try """
        displayName = "Ubuntu Fusion"
        numvcpus = "4"
        memsize = "6144"
        guestOS = "ubuntu-64"
        scsi0:0.fileName = "ubuntu.vmdk"
        """.write(to: vmwareURL.appendingPathComponent("Ubuntu.vmx"), atomically: true, encoding: .utf8)

        let vmwareRec = try VMImportEngine.importVM(from: vmwareURL, store: store)
        #expect(vmwareRec.config.name == "Ubuntu Fusion")
        #expect(vmwareRec.config.osFamily == .ubuntu)
        #expect(vmwareRec.config.memoryMB == 6144)
        try verifyConvertedRaw(VMBundleStore.diskURL(in: vmwareRec.bundleURL), expectedMinSize: 8 * 1024 * 1024)

        // 3. VirtualBox .vbox + .ova tar archive
        let vboxDir = dir.appendingPathComponent("VBox", isDirectory: true)
        try FileManager.default.createDirectory(at: vboxDir, withIntermediateDirectories: true)
        try rawData.write(to: vboxDir.appendingPathComponent("debian.raw"))
        let vboxURL = vboxDir.appendingPathComponent("Debian.vbox")
        try """
        <VirtualBox><Machine name="Debian Box" OSType="Debian_arm64">
          <Hardware><CPU count="2"/><Memory RAMSize="2048"/></Hardware>
          <MediaRegistry><HardDisks><HardDisk location="debian.raw"/></HardDisks></MediaRegistry>
        </Machine></VirtualBox>
        """.write(to: vboxURL, atomically: true, encoding: .utf8)
        let vboxRec = try VMImportEngine.importVM(from: vboxURL, store: store)
        #expect(vboxRec.config.name == "Debian Box")
        #expect(vboxRec.config.osFamily == .debian)
        #expect(vboxRec.config.memoryMB == 2048)

        let ovfDir = dir.appendingPathComponent("OVFStaging", isDirectory: true)
        try FileManager.default.createDirectory(at: ovfDir, withIntermediateDirectories: true)
        try rawData.write(to: ovfDir.appendingPathComponent("app.img"))
        try """
        <Envelope><References><File ovf:id="file1" ovf:href="app.img"/></References>
        <VirtualSystem ovf:id="UbuntuAppliance"><Name>OVF Ubuntu</Name>
        <VirtualHardwareSection>
          <Item><rasd:ResourceType>3</rasd:ResourceType><rasd:VirtualQuantity>3</rasd:VirtualQuantity></Item>
          <Item><rasd:ResourceType>4</rasd:ResourceType><rasd:VirtualQuantity>3072</rasd:VirtualQuantity></Item>
        </VirtualHardwareSection></VirtualSystem></Envelope>
        """.write(to: ovfDir.appendingPathComponent("appliance.ovf"), atomically: true, encoding: .utf8)
        let ovaURL = dir.appendingPathComponent("appliance.ova")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", ovaURL.path, "-C", ovfDir.path, "appliance.ovf", "app.img"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)

        let ovaRec = try VMImportEngine.importVM(from: ovaURL, store: store)
        #expect(ovaRec.config.name == "OVF Ubuntu")
        #expect(ovaRec.config.cpuCount == 3)
        #expect(ovaRec.config.memoryMB == 3072)
        try verifyConvertedRaw(VMBundleStore.diskURL(in: ovaRec.bundleURL), expectedMinSize: 8 * 1024 * 1024)
    }

    // MARK: - Unattended Provisioning & Win11 No-Prompt Patcher

    @Test("UnattendedProvisioner generates Win11 Autounattend ISO, cloud-init ISO, and patches El Torito prompt ISO")
    func unattendedAndNoPromptISO() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let winSeed = dir.appendingPathComponent("autounattend.iso")
        try UnattendedProvisioner.generateWindows11UnattendedISO(
            config: UnattendedConfig(enabled: true, username: "akron", password: "secret", bypassWindows11Checks: true),
            destinationISO: winSeed
        )
        let seedBytes = try Data(contentsOf: winSeed)
        let seedText = String(decoding: seedBytes, as: UTF8.self)
        #expect(seedBytes.count > 1024)
        #expect(seedText.contains("BypassTPMCheck"))
        #expect(seedText.contains("DiskConfiguration"))
        #expect(seedText.contains("WillWipeDisk"))

        let ciSeed = dir.appendingPathComponent("cidata.iso")
        try UnattendedProvisioner.generateCloudInitSeedISO(
            config: UnattendedConfig(enabled: true, username: "akron", password: "secret", hostname: "akron-node"),
            destinationISO: ciSeed
        )
        #expect(try FileManager.default.attributesOfItem(atPath: ciSeed.path)[.size] as? Int ?? 0 > 1024)

        // Synthetic El Torito ISO with efisys.bin (with prompt) and efisys_noprompt.bin
        let isoSrc = dir.appendingPathComponent("win11-prompt.iso")
        let isoDst = dir.appendingPathComponent("win11-noprompt.iso")
        let efiSize = 1_474_560
        let catalogSector = 18
        let efiSector = 20
        let nopromptSector = efiSector + (efiSize / 2048) + 2
        var iso = Data(count: (nopromptSector + (efiSize / 2048) + 4) * 2048)

        // Sector 17: El Torito BRVD
        let s17 = 17 * 2048
        iso[s17] = 0x00
        iso.replaceSubrange((s17 + 1)..<(s17 + 6), with: Data("CD001".utf8))
        iso.replaceSubrange((s17 + 7)..<(s17 + 30), with: Data("EL TORITO SPECIFICATION".utf8))
        iso.writeUInt32LE(UInt32(catalogSector), at: s17 + 0x47)

        // Sector 18: Boot Catalog (Validation + Section Header 0xEF + Bootable 0x88)
        let s18 = catalogSector * 2048
        iso[s18] = 0x01; iso[s18 + 1] = 0x00
        iso[s18 + 32] = 0x91; iso[s18 + 33] = 0xEF
        iso[s18 + 64] = 0x88
        iso.writeUInt16LE(1, at: s18 + 64 + 6)
        iso.writeUInt32LE(UInt32(efiSector), at: s18 + 64 + 8)

        func makeFAT(marker: Data) -> Data {
            var d = Data(count: efiSize)
            d[0] = 0xEB; d[1] = 0x3C; d[2] = 0x90
            d.replaceSubrange(3..<11, with: Data("MSDOS5.0".utf8))
            d.writeUInt16LE(UInt16(efiSize / 512), at: 19)
            d.replaceSubrange(43..<50, with: Data("NO NAME".utf8))
            d[510] = 0x55; d[511] = 0xAA
            d.replaceSubrange(1024..<(1024 + marker.count), with: marker)
            d.replaceSubrange(2048..<(2048 + 8), with: Data("BOOTAA64".utf8))
            return d
        }

        var promptUTF16 = Data()
        for u in "Press any key to boot from CD or DVD".utf16 {
            var le = u.littleEndian
            promptUTF16.append(Data(bytes: &le, count: 2))
        }
        iso.replaceSubrange((efiSector * 2048)..<(efiSector * 2048 + efiSize), with: makeFAT(marker: promptUTF16))
        iso.replaceSubrange((nopromptSector * 2048)..<(nopromptSector * 2048 + efiSize), with: makeFAT(marker: Data("AKRON_NOPROMPT".utf8)))
        try iso.write(to: isoSrc)

        let patchedURL = try UnattendedProvisioner.prepareNoPromptWindows11ISO(sourceISO: isoSrc, outputISO: isoDst)
        #expect(patchedURL == isoDst)

        let outFH = try FileHandle(forReadingFrom: isoDst)
        defer { try? outFH.close() }
        try outFH.seek(toOffset: UInt64(efiSector * 2048))
        let patchedBoot = try outFH.read(upToCount: efiSize)!
        #expect(patchedBoot.range(of: promptUTF16) == nil)
        #expect(patchedBoot.range(of: Data("AKRON_NOPROMPT".utf8)) != nil)

        // Single-entry Microsoft ARM64 El Torito layout (catalog[1] == 0x00, catalog[32] == 0x88,
        // both images contain "Press any key" UTF-16LE, distinguished by cdboot.pdb vs cdboot_noprompt.pdb)
        let msSrc = dir.appendingPathComponent("ms-arm64-prompt.iso")
        let msDst = dir.appendingPathComponent("ms-arm64-noprompt.iso")
        var msISO = Data(count: (nopromptSector + (efiSize / 2048) + 4) * 2048)
        msISO.replaceSubrange(s17..<(s17 + 2048), with: iso[s17..<(s17 + 2048)])
        msISO[s18] = 0x01; msISO[s18 + 1] = 0x00
        msISO[s18 + 32] = 0x88; msISO[s18 + 33] = 0x04 // Hard disk media / single entry at offset 32
        msISO.writeUInt16LE(UInt16(efiSize / 512), at: s18 + 32 + 6)
        msISO.writeUInt32LE(UInt32(efiSector), at: s18 + 32 + 8)

        var promptFAT = makeFAT(marker: promptUTF16)
        promptFAT.replaceSubrange(4096..<(4096 + 10), with: Data("cdboot.pdb".utf8))
        var nopromptFAT = makeFAT(marker: promptUTF16) // real MS noprompt still contains prompt string in PE resources
        nopromptFAT.replaceSubrange(4096..<(4096 + 19), with: Data("cdboot_noprompt.pdb".utf8))

        msISO.replaceSubrange((efiSector * 2048)..<(efiSector * 2048 + efiSize), with: promptFAT)
        msISO.replaceSubrange((nopromptSector * 2048)..<(nopromptSector * 2048 + efiSize), with: nopromptFAT)
        try msISO.write(to: msSrc)

        let msPatched = try UnattendedProvisioner.prepareNoPromptWindows11ISO(sourceISO: msSrc, outputISO: msDst)
        #expect(msPatched == msDst)
        let msOutFH = try FileHandle(forReadingFrom: msDst)
        defer { try? msOutFH.close() }
        try msOutFH.seek(toOffset: UInt64(efiSector * 2048))
        let msPatchedBoot = try msOutFH.read(upToCount: efiSize)!
        #expect(msPatchedBoot.range(of: Data("cdboot_noprompt.pdb".utf8)) != nil)
    }

    // MARK: - Coherence Protocol, Key Release Tracker, Sleep Assertion & AppPreferences

    @Test("Coherence line framer, command encoding, crop clamping, and Windows agent ISO bundling work cleanly")
    func coherenceProtocolAndAgentBundling() throws {
        var framer = CoherenceLineFramer()
        let line1 = #"{"type":"windows","screenW":1920,"screenH":1200,"windows":[{"hwnd":101,"title":"Notepad","appName":"notepad","x":-10,"y":40,"width":640,"height":480,"zOrder":0,"isMinimized":false}]}"#
        let partial1 = Data(line1.utf8.prefix(40))
        let partial2 = Data(line1.utf8.dropFirst(40)) + Data([0x0A])

        #expect(framer.append(partial1).isEmpty)
        let parsed = framer.append(partial2)
        #expect(parsed.count == 1)
        let win = parsed[0].windows?.first
        #expect(win?.hwnd == 101)
        #expect(win?.title == "Notepad")

        let cropped = try #require(CoherenceCropMath.clampedCropRect(window: win!, framebufferWidth: 1920, framebufferHeight: 1200))
        #expect(cropped.origin.x == 0)
        #expect(cropped.origin.y == 40)
        #expect(cropped.width == 630)
        #expect(cropped.height == 480)

        let minimizedWin = CoherenceGuestWindow(hwnd: 202, title: "Min", appName: "cmd", x: 100, y: 100, width: 300, height: 200, isMinimized: true)
        #expect(CoherenceCropMath.clampedCropRect(window: minimizedWin, framebufferWidth: 1920, framebufferHeight: 1200) == nil)

        let cmdData = try CoherenceHostCommand.launchApp(command: "notepad.exe").encodedJSONLine()
        let cmdStr = String(decoding: cmdData, as: UTF8.self)
        #expect(cmdStr.contains("\"launchApp\""))
        #expect(cmdStr.contains("notepad.exe"))
        #expect(cmdStr.hasSuffix("\n"))

        // Verify prepareWindowsGuestToolsISO bundles AkronCoherenceAgent.ps1 and Install-AkronGuestTools.cmd
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeExe = dir.appendingPathComponent("virtio-win-guest-tools.exe")
        try Data("MZ".utf8).write(to: fakeExe)
        let toolsISO = dir.appendingPathComponent("tools.iso")
        _ = try UnattendedProvisioner.prepareWindowsGuestToolsISO(executableURL: fakeExe, destinationISO: toolsISO)
        let isoBytes = try Data(contentsOf: toolsISO)
        #expect(isoBytes.range(of: Data("AkronCoherenceAgent.ps1".utf8)) != nil)
        #expect(isoBytes.range(of: Data("Install-AkronGuestTools.cmd".utf8)) != nil)
    }

    @Test("KeysymReleaseTracker prevents stuck shifted keys when Shift is released first")
    func keysymReleaseTrackerNoStuckShift() {
        var tracker = KeysymReleaseTracker()
        // User holds Shift and presses 'A' (keyCode 0 -> uppercase keysym 0x41)
        let downRes = tracker.keyDown(keyCode: 0, keysym: 0x41, isRepeat: false)
        #expect(downRes.releasePrevious == nil)
        #expect(downRes.press == 0x41)

        // User releases Shift first, then releases 'A' key (NSEvent now reports lowercase 'a' keysym 0x61 on same keyCode 0)
        let releasedSym = tracker.keyUp(keyCode: 0, fallbackKeysym: 0x61)
        #expect(releasedSym == 0x41)
        #expect(tracker.pressedByKeyCode.isEmpty)

        // Releasing focus drains all currently pressed keysyms
        _ = tracker.keyDown(keyCode: 1, keysym: 0x0040, isRepeat: false)
        let drained = tracker.releaseAll()
        #expect(drained == [0x0040])
        #expect(tracker.pressedByKeyCode.isEmpty)
    }

    @Test("SleepAssertionManager toggles IOKit idle sleep prevention assertion cleanly")
    func sleepAssertionLifecycle() {
        let mgr = SleepAssertionManager()
        #expect(!mgr.isPreventingSleep)
        let okEnable = mgr.setPreventSleep(true, reason: "AkronCore Unit Test")
        #expect(okEnable == true)
        #expect(mgr.isPreventingSleep == true)
        let okDisable = mgr.setPreventSleep(false)
        #expect(okDisable == true)
        #expect(mgr.isPreventingSleep == false)
    }

    @Test("AppPreferences, VMProject, isPinned, lastTaskSummary, and Alpine hexagon icon persist cleanly")
    func appPreferencesAndProjectPinPersistence() throws {
        #expect(OSFamily.alpine.iconName == "hexagon.fill")

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = VMBundleStore(rootDirectory: dir)

        var prefs = store.loadPreferences()
        let project = VMProject(name: "Enterprise Security Lab", colorHex: "#10B981", isPinned: true)
        prefs.projects.append(project)
        prefs.preventMacSleep = false
        prefs.useBuiltInBrowser = true
        prefs.carbonGlossPreset = .ultra
        try store.savePreferences(prefs)

        let reloadedPrefs = store.loadPreferences()
        #expect(reloadedPrefs.projects.contains(where: { $0.id == project.id && $0.isPinned }))
        #expect(reloadedPrefs.useBuiltInBrowser == true)
        #expect(reloadedPrefs.carbonGlossPreset == .ultra)

        let cfg = VMConfig(
            name: "Pinned Kali",
            osFamily: .kaliLinux,
            projectID: project.id,
            isPinned: true,
            lastTaskSummary: "Provisioned in 2m 15s",
            lastTaskDurationSeconds: 135
        )
        let rec = try store.createVM(config: cfg)
        let reloaded = try store.reloadRecord(at: rec.bundleURL)
        #expect(reloaded.config.projectID == project.id)
        #expect(reloaded.config.isPinned == true)
        #expect(reloaded.config.lastTaskSummary == "Provisioned in 2m 15s")
        #expect(reloaded.config.lastTaskDurationSeconds == 135)
    }

    // MARK: - Compression & Endian Fixture Writers

    private func rawDeflate(_ input: Data) throws -> Data {
        try zlibDeflate(input, windowBits: -MAX_WBITS)
    }

    private func zlibCompress(_ input: Data) throws -> Data {
        try zlibDeflate(input, windowBits: MAX_WBITS)
    }

    private func zlibDeflate(_ input: Data, windowBits: Int32) throws -> Data {
        var out = Data(count: input.count + 1024)
        var strm = z_stream()
        let rc = deflateInit2_(&strm, Z_DEFAULT_COMPRESSION, Z_DEFLATED, windowBits, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else { throw DiskFormatError.decompressionFailed("deflateInit2 failed") }
        defer { deflateEnd(&strm) }

        var produced = 0
        let status: Int32 = input.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                strm.next_in = UnsafeMutablePointer<Bytef>(mutating: src.bindMemory(to: Bytef.self).baseAddress)
                strm.avail_in = uInt(src.count)
                strm.next_out = dst.bindMemory(to: Bytef.self).baseAddress
                strm.avail_out = uInt(dst.count)
                let res = deflate(&strm, Z_FINISH)
                produced = dst.count - Int(strm.avail_out)
                return res
            }
        }
        guard status == Z_STREAM_END else { throw DiskFormatError.decompressionFailed("deflate failed \(status)") }
        return out.prefix(produced)
    }
}

private extension Data {
    func readUInt32LE(at off: Int) -> UInt32 {
        UInt32(self[off]) | (UInt32(self[off + 1]) << 8) | (UInt32(self[off + 2]) << 16) | (UInt32(self[off + 3]) << 24)
    }

    mutating func writeUInt16LE(_ v: UInt16, at off: Int) {
        self[off] = UInt8(v & 0xFF)
        self[off + 1] = UInt8((v >> 8) & 0xFF)
    }

    mutating func writeUInt32LE(_ v: UInt32, at off: Int) {
        self[off] = UInt8(v & 0xFF)
        self[off + 1] = UInt8((v >> 8) & 0xFF)
        self[off + 2] = UInt8((v >> 16) & 0xFF)
        self[off + 3] = UInt8((v >> 24) & 0xFF)
    }

    mutating func writeUInt64LE(_ v: UInt64, at off: Int) {
        writeUInt32LE(UInt32(v & 0xFFFFFFFF), at: off)
        writeUInt32LE(UInt32((v >> 32) & 0xFFFFFFFF), at: off + 4)
    }

    mutating func writeUInt32BE(_ v: UInt32, at off: Int) {
        self[off] = UInt8((v >> 24) & 0xFF)
        self[off + 1] = UInt8((v >> 16) & 0xFF)
        self[off + 2] = UInt8((v >> 8) & 0xFF)
        self[off + 3] = UInt8(v & 0xFF)
    }

    mutating func writeUInt64BE(_ v: UInt64, at off: Int) {
        writeUInt32BE(UInt32((v >> 32) & 0xFFFFFFFF), at: off)
        writeUInt32BE(UInt32(v & 0xFFFFFFFF), at: off + 4)
    }
}
