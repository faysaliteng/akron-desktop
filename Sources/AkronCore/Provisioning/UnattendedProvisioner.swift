import Darwin
import Foundation

public enum ProvisioningError: LocalizedError {
    case toolFailed(String)
    case isoPatchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .toolFailed(let msg): return "Provisioning tool failed: \(msg)"
        case .isoPatchFailed(let msg): return "ISO preparation failed: \(msg)"
        }
    }
}

/// Generates unattended installation ISOs (`Autounattend.xml` for Windows 11, `cidata` for cloud-init Linux)
/// and patches Windows 11 ISOs non-destructively via APFS copy-on-write to boot without the CD prompt timeout.
public enum UnattendedProvisioner {

    // MARK: - Windows 11 Autounattend.xml ISO

    public static func buildWindows11AutounattendXML(
        config: UnattendedConfig,
        autoPartitionNVMe: Bool = true
    ) -> String {
        let user = xmlEscape(config.username.isEmpty ? "akron" : config.username)
        let pass = xmlEscape(config.password)

        let labConfigBlock: String
        var nextOrder = 1
        var runCommands: [String] = []
        if config.bypassWindows11Checks {
            let regCmds = [
                "reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassTPMCheck /t REG_DWORD /d 1 /f",
                "reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassSecureBootCheck /t REG_DWORD /d 1 /f",
                "reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassRAMCheck /t REG_DWORD /d 1 /f",
                "reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassStorageCheck /t REG_DWORD /d 1 /f",
                "reg add HKLM\\SYSTEM\\Setup\\LabConfig /v BypassCPUCheck /t REG_DWORD /d 1 /f",
                "reg add HKLM\\SYSTEM\\Setup\\MoSetup /v AllowUpgradesWithUnsupportedTPMOrCPU /t REG_DWORD /d 1 /f"
            ]
            for cmd in regCmds {
                runCommands.append("""
                            <RunSynchronousCommand wcm:action="add">
                                <Order>\(nextOrder)</Order>
                                <Path>\(cmd)</Path>
                                <WillReboot>Never</WillReboot>
                            </RunSynchronousCommand>
                """)
                nextOrder += 1
            }
        }
        labConfigBlock = runCommands.isEmpty ? "" : """
                    <RunSynchronous>
        \(runCommands.joined(separator: "\n"))
                    </RunSynchronous>
        """

        let diskAndImageBlock: String
        if autoPartitionNVMe {
            diskAndImageBlock = """
                    <DiskConfiguration>
                        <Disk wcm:action="add">
                            <DiskID>0</DiskID>
                            <WillWipeDisk>true</WillWipeDisk>
                            <CreatePartitions>
                                <CreatePartition wcm:action="add">
                                    <Order>1</Order>
                                    <Type>EFI</Type>
                                    <Size>260</Size>
                                </CreatePartition>
                                <CreatePartition wcm:action="add">
                                    <Order>2</Order>
                                    <Type>MSR</Type>
                                    <Size>16</Size>
                                </CreatePartition>
                                <CreatePartition wcm:action="add">
                                    <Order>3</Order>
                                    <Type>Primary</Type>
                                    <Extend>true</Extend>
                                </CreatePartition>
                            </CreatePartitions>
                            <ModifyPartitions>
                                <ModifyPartition wcm:action="add">
                                    <Order>1</Order>
                                    <PartitionID>1</PartitionID>
                                    <Format>FAT32</Format>
                                    <Label>System</Label>
                                </ModifyPartition>
                                <ModifyPartition wcm:action="add">
                                    <Order>2</Order>
                                    <PartitionID>3</PartitionID>
                                    <Format>NTFS</Format>
                                    <Label>Windows</Label>
                                    <Letter>C</Letter>
                                </ModifyPartition>
                            </ModifyPartitions>
                        </Disk>
                        <WillShowUI>OnError</WillShowUI>
                    </DiskConfiguration>
                    <ImageInstall>
                        <OSImage>
                            <InstallFrom>
                                <MetaData wcm:action="add">
                                    <Key>/IMAGE/INDEX</Key>
                                    <Value>1</Value>
                                </MetaData>
                            </InstallFrom>
                            <InstallTo>
                                <DiskID>0</DiskID>
                                <PartitionID>3</PartitionID>
                            </InstallTo>
                            <WillShowUI>OnError</WillShowUI>
                            <InstallToAvailablePartition>false</InstallToAvailablePartition>
                        </OSImage>
                    </ImageInstall>
            """
        } else {
            diskAndImageBlock = ""
        }

        let autoLogonBlock: String
        if config.autoLogon {
            autoLogonBlock = """
                    <AutoLogon>
                        <Password>
                            <Value>\(pass)</Value>
                            <PlainText>true</PlainText>
                        </Password>
                        <Enabled>true</Enabled>
                        <LogonCount>999</LogonCount>
                        <Username>\(user)</Username>
                    </AutoLogon>
            """
        } else {
            autoLogonBlock = ""
        }

        return """
        <?xml version="1.0" encoding="utf-8"?>
        <unattend xmlns="urn:schemas-microsoft-com:unattend">
            <settings pass="windowsPE">
                <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
                    <SetupUILanguage>
                        <UILanguage>en-US</UILanguage>
                    </SetupUILanguage>
                    <InputLocale>en-US</InputLocale>
                    <SystemLocale>en-US</SystemLocale>
                    <UILanguage>en-US</UILanguage>
                    <UserLocale>en-US</UserLocale>
                </component>
                <component name="Microsoft-Windows-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
        \(labConfigBlock)
        \(diskAndImageBlock)
                    <UserData>
                        <ProductKey>
                            <Key></Key>
                            <WillShowUI>OnError</WillShowUI>
                        </ProductKey>
                        <AcceptEula>true</AcceptEula>
                    </UserData>
                </component>
                <component name="Microsoft-Windows-PnpCustomizationsWinPE" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
                    <DriverPaths>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="1"><Path>D:\\NetKVM\\w11\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="2"><Path>E:\\NetKVM\\w11\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="3"><Path>F:\\NetKVM\\w11\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="4"><Path>D:\\viogpudo\\w11\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="5"><Path>E:\\viogpudo\\w11\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="6"><Path>D:\\vioscsi\\w11\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="7"><Path>E:\\vioscsi\\w11\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="8"><Path>F:\\vioscsi\\w11\\ARM64</Path></PathAndCredentials>
                        <PathAndCredentials wcm:action="add" wcm:keyValue="9"><Path>F:\\viogpudo\\w11\\ARM64</Path></PathAndCredentials>
                    </DriverPaths>
                </component>
            </settings>
            <settings pass="specialize">
                <component name="Microsoft-Windows-Deployment" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
                    <RunSynchronous>
                        <RunSynchronousCommand wcm:action="add">
                            <Order>1</Order>
                            <Path>reg add HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\OOBE /v BypassNRO /t REG_DWORD /d 1 /f</Path>
                            <WillReboot>Never</WillReboot>
                        </RunSynchronousCommand>
                        <RunSynchronousCommand wcm:action="add">
                            <Order>2</Order>
                            <Path>reg add HKLM\\SYSTEM\\CurrentControlSet\\Control\\BitLocker /v PreventDeviceEncryption /t REG_DWORD /d 1 /f</Path>
                            <WillReboot>Never</WillReboot>
                        </RunSynchronousCommand>
                        <RunSynchronousCommand wcm:action="add">
                            <Order>3</Order>
                            <Path>cmd.exe /c "(for %d in (D E F G H) do if exist %d:\\Install-Guest-Tools.cmd call %d:\\Install-Guest-Tools.cmd) &amp; exit /b 0"</Path>
                            <WillReboot>Never</WillReboot>
                        </RunSynchronousCommand>
                        <RunSynchronousCommand wcm:action="add">
                            <Order>4</Order>
                            <Path>bcdedit /set {default} bootstatuspolicy ignoreallfailures</Path>
                            <WillReboot>Never</WillReboot>
                        </RunSynchronousCommand>
                    </RunSynchronous>
                </component>
            </settings>
            <settings pass="oobeSystem">
                <component name="Microsoft-Windows-International-Core" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
                    <InputLocale>en-US</InputLocale>
                    <SystemLocale>en-US</SystemLocale>
                    <UILanguage>en-US</UILanguage>
                    <UserLocale>en-US</UserLocale>
                </component>
                <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="arm64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
                    <OOBE>
                        <HideEULAPage>true</HideEULAPage>
                        <HideLocalAccountScreen>true</HideLocalAccountScreen>
                        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
                        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
                        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                        <ProtectYourPC>3</ProtectYourPC>
                    </OOBE>
                    <UserAccounts>
                        <LocalAccounts>
                            <LocalAccount wcm:action="add">
                                <Password>
                                    <Value>\(pass)</Value>
                                    <PlainText>true</PlainText>
                                </Password>
                                <DisplayName>\(user)</DisplayName>
                                <Group>Administrators</Group>
                                <Name>\(user)</Name>
                            </LocalAccount>
                        </LocalAccounts>
                    </UserAccounts>
        \(autoLogonBlock)
                    <FirstLogonCommands>
                        <SynchronousCommand wcm:action="add">
                            <Order>1</Order>
                            <Description>Install Akron VirtIO Guest Tools</Description>
                            <CommandLine>cmd.exe /c "(for %d in (D E F G H) do if exist %d:\\Install-Guest-Tools.cmd call %d:\\Install-Guest-Tools.cmd) &amp; exit /b 0"</CommandLine>
                        </SynchronousCommand>
                    </FirstLogonCommands>
                </component>
            </settings>
        </unattend>
        """
    }

    public static func buildWindows11SetupCmd() -> String {
        return """
        @echo off
        setlocal enabledelayedexpansion
        for %%D in (0 1 2 3 4) do (
          (echo select disk %%D& echo detail disk) | diskpart > %TEMP%\\dp_%%D.txt 2>nul
          findstr /i /r "Read-only.*: No" %TEMP%\\dp_%%D.txt >nul
          if !errorlevel! equ 0 (
            findstr /i "Windows" %TEMP%\\dp_%%D.txt >nul
            if !errorlevel! neq 0 (
              (
                echo select disk %%D
                echo clean
                echo convert gpt
                echo create partition efi size=260
                echo format quick fs=fat32 label="System"
                echo create partition msr size=16
                echo create partition primary
                echo format quick fs=ntfs label="Windows"
                echo exit
              ) | diskpart
              goto :done
            )
          )
        )
        :done
        """
    }

    public static func generateWindows11UnattendedISO(
        config: UnattendedConfig,
        destinationISO: URL,
        autoPartitionNVMe: Bool = true
    ) throws {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("akron_win11_seed_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let xml = buildWindows11AutounattendXML(config: config, autoPartitionNVMe: autoPartitionNVMe)
        let xmlURL = stagingDir.appendingPathComponent("Autounattend.xml")
        try xml.write(to: xmlURL, atomically: true, encoding: .utf8)

        if autoPartitionNVMe {
            let cmdURL = stagingDir.appendingPathComponent("akron-setup.cmd")
            let crlfScript = buildWindows11SetupCmd().replacingOccurrences(of: "\n", with: "\r\n")
            try crlfScript.write(to: cmdURL, atomically: true, encoding: .utf8)
        }

        try makeHybridISO(from: stagingDir, volumeName: "OEMDRV", outputISO: destinationISO)
    }

    /// Packages `virtio-win-guest-tools.exe` + `Install-Guest-Tools.cmd` into an optical ISO (`AKRONTOOLS`).
    @discardableResult
    public static func prepareWindowsGuestToolsISO(
        executableURL: URL,
        destinationISO: URL
    ) throws -> URL {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("akron_guest_tools_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let dstExe = stagingDir.appendingPathComponent("virtio-win-guest-tools.exe")
        if clonefile(executableURL.path, dstExe.path, 0) != 0 {
            try fm.copyItem(at: executableURL, to: dstExe)
        }

        let installCmd = """
        @echo off
        echo Installing Akron VirtIO Guest Tools (Display, Network, Clipboard, Coherence)...
        "%~dp0virtio-win-guest-tools.exe" /install /quiet /norestart
        call "%~dp0Install-AkronGuestTools.cmd"
        """.replacingOccurrences(of: "\n", with: "\r\n")
        try installCmd.write(to: stagingDir.appendingPathComponent("Install-Guest-Tools.cmd"), atomically: true, encoding: .utf8)
        try writeCoherenceAgentFiles(into: stagingDir)

        let autorun = "[AutoRun]\r\nopen=Install-Guest-Tools.cmd\r\nlabel=Akron Guest Tools\r\n"
        try autorun.write(to: stagingDir.appendingPathComponent("Autorun.inf"), atomically: true, encoding: .utf8)

        try makeHybridISO(from: stagingDir, volumeName: "AKRONTOOLS", outputISO: destinationISO)
        return destinationISO
    }

    /// True when the Guest Tools ISO at `url` already carries this build's Windows agent.
    public static func windowsGuestToolsISOIsCurrent(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        let marker = "$AkronAgentVersion = '\(CoherenceProtocol.currentGuestAgentVersion)'"
        return data.range(of: Data(marker.utf8)) != nil
    }

    /// Makes sure `akron-guest-tools.iso` at `destinationISO` carries this build's Windows agent,
    /// rebuilding it when needed. The new image is built next to it and renamed into place, so a VM
    /// that still has the old file open keeps reading a consistent image. Returns true if rebuilt.
    @discardableResult
    public static func ensureCurrentWindowsGuestToolsISO(at destinationISO: URL, forceRebuild: Bool = false) throws -> Bool {
        if !forceRebuild && windowsGuestToolsISOIsCurrent(at: destinationISO) {
            return false
        }
        let dir = destinationISO.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(destinationISO.lastPathComponent).\(UUID().uuidString).tmp.iso")
        defer { try? FileManager.default.removeItem(at: tmp) }
        _ = try fetchAndBuildWindows11ARM64GuestToolsISO(destinationISO: tmp)
        guard Darwin.rename(tmp.path, destinationISO.path) == 0 else {
            throw NSError(domain: "AkronGuestTools", code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "Could not move the new Guest Tools ISO into place at \(destinationISO.path)"
            ])
        }
        return true
    }

    /// Streams only the signed Windows 11 ARM64 VirtIO drivers (`viogpudo`, `NetKVM`, `vioscsi`, `vioserial`,
    /// `Balloon`, `vioinput`, `viostor`) and Red Hat CA certificate (~3.2 MB total, excluding `.pdb` symbols)
    /// directly from Fedora's `virtio-win.iso` via HTTP `Range` requests and packages them with an automatic
    /// `Install-Guest-Tools.cmd` (`pnputil /add-driver ... /subdirs /install`) into `AKRONTOOLS` ISO.
    @discardableResult
    public static func fetchAndBuildWindows11ARM64GuestToolsISO(
        destinationISO: URL,
        remoteISOURL: String = "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso"
    ) throws -> URL {
        func fetchRange(offset: UInt64, length: UInt64) throws -> Data {
            guard length > 0 else { return Data() }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            proc.arguments = [
                "-sfL",
                "--connect-timeout", "15",
                "-r", "\(offset)-\(offset + length - 1)",
                remoteISOURL
            ]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "curl exit \(proc.terminationStatus)"
                throw ProvisioningError.toolFailed("Failed fetching VirtIO ISO slice: \(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            return data
        }

        func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
            UInt32(data[offset])
                | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16)
                | (UInt32(data[offset + 3]) << 24)
        }

        struct ISODirEntry {
            let name: String
            let isDir: Bool
            let lba: UInt64
            let size: UInt64
        }

        let vds = try fetchRange(offset: 16 * 2048, length: 8 * 2048)
        var rootLBA: UInt64 = 0
        var rootLen: UInt64 = 0
        var useUTF16 = false

        for i in 0..<8 {
            let start = i * 2048
            guard start + 190 <= vds.count else { break }
            let sec = vds.subdata(in: start..<(start + 2048))
            if String(decoding: sec[1..<6], as: UTF8.self) != "CD001" { break }
            let vtype = sec[0]
            if vtype == 255 { break }
            if vtype == 2 {
                let escapeSeq = Array(sec[88..<91])
                let isJoliet = (escapeSeq == [0x25, 0x2F, 0x40] || escapeSeq == [0x25, 0x2F, 0x43] || escapeSeq == [0x25, 0x2F, 0x45])
                rootLBA = UInt64(readUInt32LE(sec, at: 156 + 2))
                rootLen = UInt64(readUInt32LE(sec, at: 156 + 10))
                useUTF16 = isJoliet
                break
            } else if vtype == 1 && rootLen == 0 {
                rootLBA = UInt64(readUInt32LE(sec, at: 156 + 2))
                rootLen = UInt64(readUInt32LE(sec, at: 156 + 10))
                useUTF16 = false
            }
        }
        guard rootLen > 0 else {
            throw ProvisioningError.isoPatchFailed("Could not locate ISO-9660 directory root in remote virtio-win ISO.")
        }

        func listDir(lba: UInt64, size: UInt64) throws -> [ISODirEntry] {
            let data = try fetchRange(offset: lba * 2048, length: size)
            var entries: [ISODirEntry] = []
            var pos = 0
            while pos < data.count {
                let rlen = Int(data[pos])
                if rlen == 0 {
                    let nextSector = ((pos / 2048) + 1) * 2048
                    if nextSector >= data.count { break }
                    pos = nextSector
                    continue
                }
                guard pos + rlen <= data.count, rlen >= 34 else { break }
                let eLBA = UInt64(readUInt32LE(data, at: pos + 2))
                let eLen = UInt64(readUInt32LE(data, at: pos + 10))
                let flags = data[pos + 25]
                let nLen = Int(data[pos + 32])
                guard pos + 33 + nLen <= pos + rlen else { break }
                let rawName = data.subdata(in: (pos + 33)..<(pos + 33 + nLen))
                if rawName != Data([0x00]) && rawName != Data([0x01]) {
                    let decoded = useUTF16
                        ? (String(data: rawName, encoding: .utf16BigEndian) ?? "")
                        : String(decoding: rawName, as: UTF8.self)
                    let cleanName = decoded.split(separator: ";").first.map(String.init) ?? decoded
                    entries.append(ISODirEntry(name: cleanName, isDir: (flags & 0x02) != 0, lba: eLBA, size: eLen))
                }
                pos += rlen
            }
            return entries
        }

        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("akron_arm64_tools_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let rootEntries = try listDir(lba: rootLBA, size: rootLen)
        if let certDir = rootEntries.first(where: { $0.isDir && $0.name.lowercased() == "cert" }) {
            let certFiles = try listDir(lba: certDir.lba, size: certDir.size)
            let localCertDir = stagingDir.appendingPathComponent("cert", isDirectory: true)
            try fm.createDirectory(at: localCertDir, withIntermediateDirectories: true)
            for cf in certFiles where !cf.isDir {
                let bytes = try fetchRange(offset: cf.lba * 2048, length: cf.size)
                try bytes.write(to: localCertDir.appendingPathComponent(cf.name))
            }
        }

        let driverFamilies = ["viogpudo", "NetKVM", "vioscsi", "vioserial", "Balloon", "vioinput", "viostor", "viofs", "viorng", "pvpanic", "fwcfg"]
        for fam in driverFamilies {
            guard let famEntry = rootEntries.first(where: { $0.isDir && $0.name.lowercased() == fam.lowercased() }) else { continue }
            let subEntries = try listDir(lba: famEntry.lba, size: famEntry.size)
            guard let w11Entry = subEntries.first(where: { $0.isDir && $0.name.lowercased() == "w11" }) else { continue }
            let archEntries = try listDir(lba: w11Entry.lba, size: w11Entry.size)
            guard let armEntry = archEntries.first(where: { $0.isDir && $0.name.lowercased() == "arm64" }) else { continue }
            let driverFiles = try listDir(lba: armEntry.lba, size: armEntry.size)

            let dstDir = stagingDir
                .appendingPathComponent(fam, isDirectory: true)
                .appendingPathComponent("w11", isDirectory: true)
                .appendingPathComponent("ARM64", isDirectory: true)
            try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)

            for file in driverFiles where !file.isDir && !file.name.lowercased().hasSuffix(".pdb") {
                let bytes = try fetchRange(offset: file.lba * 2048, length: file.size)
                try bytes.write(to: dstDir.appendingPathComponent(file.name))
            }
        }

        // Bundle WHLK-signed Windows 11 ARM64 USB/IP VHCI driver (Mac FaceTime / Continuity Camera bridge)
        let cachedUSBip = destinationISO.deletingLastPathComponent().appendingPathComponent("USBip-0.9.8.1-arm64.exe")
        if !fm.fileExists(atPath: cachedUSBip.path) {
            let dlProc = Process()
            dlProc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            dlProc.arguments = ["-fsSL", "--retry", "3", "-o", cachedUSBip.path, "https://github.com/vadimgrn/usbip-win2/releases/download/v.0.9.8.1/USBip-0.9.8.1-arm64.exe"]
            dlProc.standardOutput = FileHandle.nullDevice
            dlProc.standardError = FileHandle.nullDevice
            try? dlProc.run()
            dlProc.waitUntilExit()
        }
        if fm.fileExists(atPath: cachedUSBip.path) {
            try? fm.copyItem(at: cachedUSBip, to: stagingDir.appendingPathComponent("USBip-arm64.exe"))
        }

        let installCmd = """
        @echo off
        echo Installing Akron Windows 11 ARM64 VirtIO Drivers, Mac Camera Driver, and Coherence Agent...
        if exist "%~dp0cert\\Virtio_Win_Red_Hat_CA.cer" (
            certutil -addstore -f "Root" "%~dp0cert\\Virtio_Win_Red_Hat_CA.cer" >nul 2>&1
            certutil -addstore -f "TrustedPublisher" "%~dp0cert\\Virtio_Win_Red_Hat_CA.cer" >nul 2>&1
        )
        pnputil /add-driver "%~dp0*.inf" /subdirs /install
        if not exist "%ProgramFiles%\\USBip\\usbip.exe" (
            if exist "%~dp0USBip-arm64.exe" (
                echo Installing Akron Mac Camera USB/IP VHCI Driver...
                "%~dp0USBip-arm64.exe" /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /NOCLOSEAPPLICATIONS /MERGETASKS="!desktopicon"
            )
        )
        del /F /Q "%PUBLIC%\\Desktop\\USBip.lnk" >nul 2>&1
        if exist "%ProgramFiles%\\USBip\\usbip.exe" (
            "%ProgramFiles%\\USBip\\usbip.exe" attach -r 10.0.2.2 -b 1-1 --once >nul 2>&1
        )
        call "%~dp0Install-AkronGuestTools.cmd"
        bcdedit /set {current} bootstatuspolicy ignoreallfailures >nul 2>&1
        bcdedit /set {default} bootstatuspolicy ignoreallfailures >nul 2>&1
        exit /b 0
        """.replacingOccurrences(of: "\n", with: "\r\n")
        try installCmd.write(to: stagingDir.appendingPathComponent("Install-Guest-Tools.cmd"), atomically: true, encoding: .utf8)
        try writeCoherenceAgentFiles(into: stagingDir)

        let autorun = "[AutoRun]\r\nopen=Install-Guest-Tools.cmd\r\nlabel=Akron ARM64 VirtIO Drivers\r\n"
        try autorun.write(to: stagingDir.appendingPathComponent("Autorun.inf"), atomically: true, encoding: .utf8)

        try makeHybridISO(from: stagingDir, volumeName: "AKRONTOOLS", outputISO: destinationISO)
        return destinationISO
    }

    // MARK: - Akron Coherence & MCP Guest Agent Bundle (v2.3.0)

    public static func buildWindowsCoherenceAgentPS1() -> String {
        return #"""
$ErrorActionPreference = 'SilentlyContinue'
$AkronAgentVersion = '2.3.0'
$script:AkronCameraPort = 3240
$script:LastCameraCheck = [DateTime]::MinValue
$script:AkronMacFilesPort = 29545
$script:LastMacFilesCheck = [DateTime]::MinValue
$script:MacFilesConfiguredPort = 0
try {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'AkronCoherenceAgent' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Start-Sleep -Milliseconds 150
} catch {}
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class AkronWin32 {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr hWnd, int X, int Y, int nWidth, int nHeight, bool bRepaint);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string lpClassName, string lpWindowName);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out int pvAttribute, int cbAttribute);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out RECT pvAttribute, int cbAttribute);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    public static bool GetVisibleBounds(IntPtr hWnd, out RECT bounds) {
        // DWMWA_EXTENDED_FRAME_BOUNDS = 9 excludes invisible DWM drop-shadow borders
        if (DwmGetWindowAttribute(hWnd, 9, out bounds, Marshal.SizeOf(typeof(RECT))) == 0) {
            if ((bounds.Right - bounds.Left) > 0 && (bounds.Bottom - bounds.Top) > 0) {
                return true;
            }
        }
        return GetWindowRect(hWnd, out bounds);
    }

    public static List<object> SnapshotWindows() {
        var list = new List<object>();
        int z = 0;
        EnumWindows((hWnd, lParam) => {
            if (!IsWindowVisible(hWnd)) return true;
            int cloaked = 0;
            if (DwmGetWindowAttribute(hWnd, 14, out cloaked, 4) == 0 && cloaked != 0) return true;

            var sbClass = new StringBuilder(128);
            GetClassName(hWnd, sbClass, sbClass.Capacity);
            string cls = sbClass.ToString();
            if (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd" || cls == "Shell_SecondaryTrayWnd" || cls == "Windows.UI.Core.CoreWindow") return true;

            int exStyle = GetWindowLong(hWnd, -20);
            if ((exStyle & 0x00000080) != 0) return true; // WS_EX_TOOLWINDOW

            var sbTitle = new StringBuilder(256);
            GetWindowText(hWnd, sbTitle, sbTitle.Capacity);
            string title = sbTitle.ToString().Trim();
            if (string.IsNullOrEmpty(title)) return true;

            RECT r;
            if (!GetVisibleBounds(hWnd, out r)) return true;
            int w = r.Right - r.Left;
            int h = r.Bottom - r.Top;
            if (w < 40 || h < 30) return true;

            uint pid = 0;
            GetWindowThreadProcessId(hWnd, out pid);
            string appName = "Windows App";
            try { appName = Process.GetProcessById((int)pid).ProcessName; } catch {}

            list.Add(new {
                hwnd = hWnd.ToInt64(),
                title = title,
                appName = appName,
                x = r.Left,
                y = r.Top,
                width = w,
                height = h,
                zOrder = z++,
                isMinimized = IsIconic(hWnd)
            });
            return true;
        }, IntPtr.Zero);
        return list;
    }

    public static void SetTaskbarVisible(bool visible) {
        IntPtr tray = FindWindow("Shell_TrayWnd", null);
        if (tray != IntPtr.Zero) ShowWindow(tray, visible ? 5 : 0);
    }

    [DllImport("shell32.dll")] public static extern void SHChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);
    [DllImport("advapi32.dll")] public static extern uint EventRegister(ref Guid ProviderId, IntPtr EnableCallback, IntPtr CallbackContext, out long RegHandle);
    [DllImport("advapi32.dll")] public static extern uint EventWriteTransfer(long RegHandle, ref EVENT_DESCRIPTOR EventDescriptor, IntPtr ActivityId, IntPtr RelatedActivityId, uint UserDataCount, IntPtr UserData);
    [DllImport("advapi32.dll")] public static extern uint EventUnregister(long RegHandle);

    [StructLayout(LayoutKind.Sequential)]
    public struct EVENT_DESCRIPTOR {
        public ushort Id;
        public byte Version;
        public byte Channel;
        public byte Level;
        public byte Opcode;
        public ushort Task;
        public ulong Keyword;
    }

    public static void TriggerWebClientService() {
        Guid g = new Guid("22b6d684-fa63-4578-87c9-effcbe6643c7");
        long handle = 0;
        if (EventRegister(ref g, IntPtr.Zero, IntPtr.Zero, out handle) == 0 && handle != 0) {
            EVENT_DESCRIPTOR desc = new EVENT_DESCRIPTOR();
            EventWriteTransfer(handle, ref desc, IntPtr.Zero, IntPtr.Zero, 0, IntPtr.Zero);
            EventUnregister(handle);
        }
    }
}
"@

# Clipboard bridge for guests without a SPICE agent (Windows 11 ARM64 has none): the host reads and
# writes the guest clipboard over the agent channel. Plain Win32 calls, so no STA thread is needed.
Add-Type @"
using System;
using System.Runtime.InteropServices;

public static class AkronClipboard {
    [DllImport("user32.dll", SetLastError = true)] static extern bool OpenClipboard(IntPtr hWndNewOwner);
    [DllImport("user32.dll")] static extern bool CloseClipboard();
    [DllImport("user32.dll")] static extern bool EmptyClipboard();
    [DllImport("user32.dll")] static extern IntPtr GetClipboardData(uint uFormat);
    [DllImport("user32.dll")] static extern IntPtr SetClipboardData(uint uFormat, IntPtr hMem);
    [DllImport("user32.dll")] static extern bool IsClipboardFormatAvailable(uint format);
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    [DllImport("kernel32.dll")] static extern IntPtr GlobalAlloc(uint uFlags, UIntPtr dwBytes);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalLock(IntPtr hMem);
    [DllImport("kernel32.dll")] static extern bool GlobalUnlock(IntPtr hMem);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalFree(IntPtr hMem);
    const uint CF_UNICODETEXT = 13;
    const uint GMEM_MOVEABLE = 0x0002;

    static bool Open() {
        for (int i = 0; i < 25; i++) {
            if (OpenClipboard(IntPtr.Zero)) return true;
            System.Threading.Thread.Sleep(20);
        }
        return false;
    }

    public static string GetText() {
        if (!IsClipboardFormatAvailable(CF_UNICODETEXT) || !Open()) return null;
        try {
            IntPtr h = GetClipboardData(CF_UNICODETEXT);
            if (h == IntPtr.Zero) return null;
            IntPtr p = GlobalLock(h);
            if (p == IntPtr.Zero) return null;
            try { return Marshal.PtrToStringUni(p); } finally { GlobalUnlock(h); }
        } finally {
            CloseClipboard();
        }
    }

    public static bool SetText(string text) {
        if (text == null) text = "";
        if (!Open()) return false;
        try {
            EmptyClipboard();
            IntPtr h = GlobalAlloc(GMEM_MOVEABLE, (UIntPtr)((text.Length + 1) * 2));
            if (h == IntPtr.Zero) return false;
            IntPtr p = GlobalLock(h);
            if (p == IntPtr.Zero) { GlobalFree(h); return false; }
            Marshal.Copy(text.ToCharArray(), 0, p, text.Length);
            Marshal.WriteInt16(p, text.Length * 2, 0);
            GlobalUnlock(h);
            if (SetClipboardData(CF_UNICODETEXT, h) == IntPtr.Zero) { GlobalFree(h); return false; }
            return true;
        } finally {
            CloseClipboard();
        }
    }
}
"@

function Execute-GuestShell([string]$shell, [string]$commandText) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    if ($shell -eq "cmd") {
        $psi.FileName = "cmd.exe"
        $psi.Arguments = "/c $commandText"
    } else {
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($commandText))
        $psi.FileName = "powershell.exe"
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    # Read both pipes asynchronously and bound every wait: a command that never exits (or leaves a
    # child holding the pipe) must not freeze the agent's RPC loop for good.
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit(30000)) {
        try { $proc.Kill() } catch {}
    }
    $stdout = ""
    $stderr = ""
    if ($outTask.Wait(2000)) { $stdout = $outTask.Result }
    if ($errTask.Wait(2000)) { $stderr = $errTask.Result }
    $exitCode = -1
    if ($proc.HasExited) { $exitCode = $proc.ExitCode }
    $sw.Stop()
    return @{
        exitCode = $exitCode
        stdout = $stdout
        stderr = $stderr
        durationMs = [int]$sw.ElapsedMilliseconds
    }
}

function Invoke-HostCommand([string]$line, [System.IO.StreamWriter]$writer) {
    if ([string]::IsNullOrWhiteSpace($line)) { return }
    try {
        $obj = $line | ConvertFrom-Json
        switch ($obj.cmd) {
            "ping" {
                $resp = @{ type = "pong"; id = $obj.id; agentVersion = $AkronAgentVersion; osType = "windows" } | ConvertTo-Json -Compress
                $writer.WriteLine($resp)
            }
            "setCoherenceChrome" {
                [AkronWin32]::SetTaskbarVisible((-not [bool]$obj.hideTaskbar))
            }
            "focusWindow" {
                $h = [IntPtr][Int64]$obj.hwnd
                [AkronWin32]::ShowWindow($h, 9) | Out-Null
                [AkronWin32]::SetForegroundWindow($h) | Out-Null
            }
            "moveResizeWindow" {
                $h = [IntPtr][Int64]$obj.hwnd
                [AkronWin32]::MoveWindow($h, [int]$obj.x, [int]$obj.y, [int]$obj.width, [int]$obj.height, $true) | Out-Null
            }
            "closeWindow" {
                $h = [IntPtr][Int64]$obj.hwnd
                [AkronWin32]::PostMessage($h, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
            }
            "launchApp" {
                $cmd = [string]$obj.command
                if (-not [string]::IsNullOrWhiteSpace($cmd)) {
                    Start-Process -FilePath $cmd
                }
            }
            "exec" {
                $res = Execute-GuestShell ([string]$obj.shell) ([string]$obj.command)
                $resp = @{
                    type = "execResult"
                    id = [string]$obj.id
                    agentVersion = $AkronAgentVersion
                    exitCode = $res.exitCode
                    stdout = $res.stdout
                    stderr = $res.stderr
                    durationMs = $res.durationMs
                } | ConvertTo-Json -Compress
                $writer.WriteLine($resp)
            }
            "setClipboard" {
                $ok = [AkronClipboard]::SetText([string]$obj.text)
                $resp = @{ type = "clipboardSet"; id = [string]$obj.id; ok = $ok; seq = [AkronClipboard]::GetClipboardSequenceNumber() } | ConvertTo-Json -Compress
                $writer.WriteLine($resp)
            }
            "getClipboard" {
                $seq = [AkronClipboard]::GetClipboardSequenceNumber()
                $resp = @{ type = "clipboard"; id = [string]$obj.id; seq = $seq }
                if ([string]$obj.sinceSeq -ne [string]$seq) {
                    $text = [AkronClipboard]::GetText()
                    if ($text -ne $null) { $resp.text = $text }
                }
                $writer.WriteLine(($resp | ConvertTo-Json -Compress))
            }
            "readFile" {
                $bytes = [System.IO.File]::ReadAllBytes([string]$obj.guestPath)
                $b64 = [Convert]::ToBase64String($bytes)
                $resp = @{ type = "fileData"; id = [string]$obj.id; dataBase64 = $b64; exitCode = 0 } | ConvertTo-Json -Compress
                $writer.WriteLine($resp)
            }
            "writeFile" {
                $bytes = [Convert]::FromBase64String([string]$obj.dataBase64)
                $dir = [System.IO.Path]::GetDirectoryName([string]$obj.guestPath)
                if (-not [string]::IsNullOrEmpty($dir) -and -not [System.IO.Directory]::Exists($dir)) {
                    [System.IO.Directory]::CreateDirectory($dir) | Out-Null
                }
                [System.IO.File]::WriteAllBytes([string]$obj.guestPath, $bytes)
                $resp = @{ type = "fileWritten"; id = [string]$obj.id; exitCode = 0 } | ConvertTo-Json -Compress
                $writer.WriteLine($resp)
            }
            "updateGuestTools" {
                foreach ($drv in @("D","E","F","G","H")) {
                    $installer = "$($drv):\Install-Guest-Tools.cmd"
                    if ([System.IO.File]::Exists($installer)) {
                        Start-Process -FilePath "cmd.exe" -ArgumentList "/c `"$installer`"" -WindowStyle Hidden
                        break
                    }
                }
            }
            "attachCamera" {
                if ($obj.port -and [int]$obj.port -gt 0) {
                    $script:AkronCameraPort = [int]$obj.port
                }
                $script:LastCameraCheck = [DateTime]::MinValue
                Sync-AkronCamera
            }
            "syncMacFiles" {
                if ($obj.port -and [int]$obj.port -gt 0) {
                    $script:AkronMacFilesPort = [int]$obj.port
                }
                $script:LastMacFilesCheck = [DateTime]::MinValue
                Sync-AkronMacFiles
            }
        }
    } catch {
        try {
            $errResp = @{ type = "error"; error = $_.Exception.Message; agentVersion = $AkronAgentVersion } | ConvertTo-Json -Compress
            $writer.WriteLine($errResp)
        } catch {}
    }
}

function Sync-AkronCamera {
    $now = [DateTime]::UtcNow
    if (($now - $script:LastCameraCheck).TotalSeconds -lt 6) { return }
    $script:LastCameraCheck = $now
    $usbipExe = "$env:ProgramFiles\USBip\usbip.exe"
    if (-not [System.IO.File]::Exists($usbipExe)) { return }
    try {
        $cams = @(Get-PnpDevice -Class Camera -Status OK -ErrorAction SilentlyContinue)
        if ($cams.Count -gt 0) { return }
    } catch {}
    $probe = $null
    try {
        $probe = [System.Net.Sockets.TcpClient]::new()
        $iar = $probe.BeginConnect("10.0.2.2", $script:AkronCameraPort, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(180, $false)) { return }
        $probe.EndConnect($iar)
    } catch {
        return
    } finally {
        if ($probe -ne $null) { try { $probe.Close() } catch {} }
    }
    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $usbipExe
        $psi.Arguments = "-t $($script:AkronCameraPort) attach -r 10.0.2.2 -b 1-1 --once"
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        if ($p -ne $null) { $p.WaitForExit(3000) | Out-Null }
    } catch {}
}

function Sync-AkronMacFiles {
    $now = [DateTime]::UtcNow
    if (($now - $script:LastMacFilesCheck).TotalSeconds -lt 10) { return }
    $script:LastMacFilesCheck = $now

    $probe = $null
    try {
        $probe = [System.Net.Sockets.TcpClient]::new()
        $iar = $probe.BeginConnect("10.0.2.2", $script:AkronMacFilesPort, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(180, $false)) { return }
        $probe.EndConnect($iar)
    } catch {
        return
    } finally {
        if ($probe -ne $null) { try { $probe.Close() } catch {} }
    }

    try {
        $wc = Get-Service -Name WebClient -ErrorAction SilentlyContinue
        if ($wc -ne $null -and $wc.Status -ne 'Running') {
            [AkronWin32]::TriggerWebClientService()
            for ($i = 0; $i -lt 15; $i++) {
                Start-Sleep -Milliseconds 100
                $wc = Get-Service -Name WebClient -ErrorAction SilentlyContinue
                if ($wc -ne $null -and $wc.Status -eq 'Running') { break }
            }
        }
    } catch {}

    $davRoot = "\\10.0.2.2@$($script:AkronMacFilesPort)\DavWWWRoot"
    try {
        $macClsid = "HKCU:\Software\Classes\CLSID\{dede6ed1-7013-4991-b269-775ec466900f}"
        $iconPath = "$env:SystemRoot\System32\imageres.dll,-185"
        if ([System.IO.File]::Exists("C:\Program Files\Parallels\Parallels Tools\Plugins\DesktopUtilities.dll")) {
            $iconPath = "C:\Program Files\Parallels\Parallels Tools\Plugins\DesktopUtilities.dll,-133"
        }
        New-Item -Path "$macClsid\DefaultIcon" -Force | Out-Null
        Set-ItemProperty -Path $macClsid -Name "(default)" -Value "Mac Files" -Force
        Set-ItemProperty -Path "$macClsid\DefaultIcon" -Name "(default)" -Value $iconPath -Force
        New-Item -Path "$macClsid\InProcServer32" -Force | Out-Null
        Set-ItemProperty -Path "$macClsid\InProcServer32" -Name "(default)" -Value "$env:SystemRoot\system32\shdocvw.dll" -Force
        Set-ItemProperty -Path "$macClsid\InProcServer32" -Name "ThreadingModel" -Value "Apartment" -Force
        New-Item -Path "$macClsid\Instance\InitPropertyBag" -Force | Out-Null
        Set-ItemProperty -Path "$macClsid\Instance" -Name "CLSID" -Value "{0E5AAE11-A475-4c5b-AB00-C66DE400274E}" -Force
        Set-ItemProperty -Path "$macClsid\Instance\InitPropertyBag" -Name "Attributes" -Type DWord -Value 0x11 -Force
        Set-ItemProperty -Path "$macClsid\Instance\InitPropertyBag" -Name "TargetFolderPath" -Value $davRoot -Force
        Set-ItemProperty -Path "$macClsid\Instance\InitPropertyBag" -Name "Target" -Value $davRoot -Force
        New-Item -Path "$macClsid\ShellFolder" -Force | Out-Null
        Set-ItemProperty -Path "$macClsid\ShellFolder" -Name "Attributes" -Type DWord -Value 0xf080004d -Force
        Set-ItemProperty -Path "$macClsid\ShellFolder" -Name "WantsFORPARSING" -Value "" -Force
        New-Item -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{dede6ed1-7013-4991-b269-775ec466900f}" -Force | Out-Null
        Set-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{dede6ed1-7013-4991-b269-775ec466900f}" -Name "(default)" -Value "Mac Files" -Force

        $icloudNS = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\{64154b60-aee1-46f6-8eeb-42098cfd3429}"
        if (Test-Path $icloudNS) {
            $icloudClsid = "HKCU:\Software\Classes\CLSID\{64154b60-aee1-46f6-8eeb-42098cfd3429}"
            $icloudIcon = "$env:SystemRoot\System32\imageres.dll,-1043"
            if ([System.IO.File]::Exists("C:\Program Files\Parallels\Parallels Tools\Plugins\DesktopUtilities.dll")) {
                $icloudIcon = "C:\Program Files\Parallels\Parallels Tools\Plugins\DesktopUtilities.dll,-128"
            }
            New-Item -Path "$icloudClsid\DefaultIcon" -Force | Out-Null
            Set-ItemProperty -Path $icloudClsid -Name "(default)" -Value "iCloud Drive (Mac)" -Force
            Set-ItemProperty -Path "$icloudClsid\DefaultIcon" -Name "(default)" -Value $icloudIcon -Force
            New-Item -Path "$icloudClsid\InProcServer32" -Force | Out-Null
            Set-ItemProperty -Path "$icloudClsid\InProcServer32" -Name "(default)" -Value "$env:SystemRoot\system32\shdocvw.dll" -Force
            Set-ItemProperty -Path "$icloudClsid\InProcServer32" -Name "ThreadingModel" -Value "Apartment" -Force
            New-Item -Path "$icloudClsid\Instance\InitPropertyBag" -Force | Out-Null
            Set-ItemProperty -Path "$icloudClsid\Instance" -Name "CLSID" -Value "{0E5AAE11-A475-4c5b-AB00-C66DE400274E}" -Force
            Set-ItemProperty -Path "$icloudClsid\Instance\InitPropertyBag" -Name "Attributes" -Type DWord -Value 0x11 -Force
            Set-ItemProperty -Path "$icloudClsid\Instance\InitPropertyBag" -Name "TargetFolderPath" -Value "$davRoot\iCloud" -Force
            New-Item -Path "$icloudClsid\ShellFolder" -Force | Out-Null
            Set-ItemProperty -Path "$icloudClsid\ShellFolder" -Name "Attributes" -Type DWord -Value 0xf080004d -Force
        }
    } catch {}

    try {
        $existingZ = Get-PSDrive -Name Z -ErrorAction SilentlyContinue
        if ($null -eq $existingZ -or ($existingZ.DisplayRoot -ne $davRoot)) {
            if ($null -ne $existingZ) {
                net.exe use Z: /delete /y 2>$null | Out-Null
            }
            net.exe use Z: $davRoot /persistent:yes 2>$null | Out-Null
        }
        $mpRoot = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\MountPoints2"
        $mpKey = Join-Path $mpRoot ("##10.0.2.2@$($script:AkronMacFilesPort)#DavWWWRoot")
        New-Item -Path $mpKey -Force | Out-Null
        Set-ItemProperty -Path $mpKey -Name "_LabelFromReg" -Value "Mac Files" -Force
    } catch {}

    if ($script:MacFilesConfiguredPort -ne $script:AkronMacFilesPort) {
        $script:MacFilesConfiguredPort = $script:AkronMacFilesPort
        try { [AkronWin32]::SHChangeNotify(0x08000000, 0, [IntPtr]::Zero, [IntPtr]::Zero) } catch {}
    }
}

$coherenceWorkerScript = @'
$ErrorActionPreference = 'SilentlyContinue'
$AkronAgentVersion = '2.3.0'
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class AkronWin32Stream {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr hWnd, int X, int Y, int nWidth, int nHeight, bool bRepaint);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string lpClassName, string lpWindowName);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out int pvAttribute, int cbAttribute);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out RECT pvAttribute, int cbAttribute);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    public static bool GetVisibleBounds(IntPtr hWnd, out RECT bounds) {
        if (DwmGetWindowAttribute(hWnd, 9, out bounds, Marshal.SizeOf(typeof(RECT))) == 0) {
            if ((bounds.Right - bounds.Left) > 0 && (bounds.Bottom - bounds.Top) > 0) return true;
        }
        return GetWindowRect(hWnd, out bounds);
    }

    public static List<object> SnapshotWindows() {
        var list = new List<object>();
        int z = 0;
        EnumWindows((hWnd, lParam) => {
            if (!IsWindowVisible(hWnd)) return true;
            int cloaked = 0;
            if (DwmGetWindowAttribute(hWnd, 14, out cloaked, 4) == 0 && cloaked != 0) return true;
            var sbClass = new StringBuilder(128);
            GetClassName(hWnd, sbClass, sbClass.Capacity);
            string cls = sbClass.ToString();
            if (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd" || cls == "Shell_SecondaryTrayWnd" || cls == "Windows.UI.Core.CoreWindow") return true;
            int exStyle = GetWindowLong(hWnd, -20);
            if ((exStyle & 0x00000080) != 0) return true;
            var sbTitle = new StringBuilder(256);
            GetWindowText(hWnd, sbTitle, sbTitle.Capacity);
            string title = sbTitle.ToString().Trim();
            if (string.IsNullOrEmpty(title)) return true;
            RECT r;
            if (!GetVisibleBounds(hWnd, out r)) return true;
            int w = r.Right - r.Left, h = r.Bottom - r.Top;
            if (w < 80 || h < 60) return true;
            uint pid = 0;
            GetWindowThreadProcessId(hWnd, out pid);
            string app = "Windows";
            try { app = Process.GetProcessById((int)pid).ProcessName; } catch {}
            list.Add(new { hwnd = hWnd.ToInt64(), title = title, appName = app, x = r.Left, y = r.Top, width = w, height = h, zOrder = z++, isMinimized = IsIconic(hWnd) });
            return true;
        }, IntPtr.Zero);
        return list;
    }

    public static void SetTaskbarVisible(bool visible) {
        IntPtr tray = FindWindow("Shell_TrayWnd", null);
        if (tray != IntPtr.Zero) ShowWindow(tray, visible ? 5 : 0);
    }
}
"@

$tcpListener = $null
try {
    $tcpListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, 29541)
    $tcpListener.Start()
} catch {}
$pipePath = "\\.\Global\org.akron.coherence.0"

while ($true) {
    $stream = $null
    $tcpClient = $null
    try {
        if ($tcpListener -ne $null -and $tcpListener.Pending()) {
            $tcpClient = $tcpListener.AcceptTcpClient()
            $stream = $tcpClient.GetStream()
        } elseif ([System.IO.File]::Exists($pipePath)) {
            $stream = [System.IO.File]::Open($pipePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
        } else {
            Start-Sleep -Milliseconds 250
            continue
        }

        $writer = [System.IO.StreamWriter]::new($stream, [System.Text.UTF8Encoding]::new($false))
        $writer.AutoFlush = $true
        $reader = [System.IO.StreamReader]::new($stream, [System.Text.UTF8Encoding]::new($false))
        $writer.WriteLine((@{ type = "hello"; agentVersion = $AkronAgentVersion; osType = "windows" } | ConvertTo-Json -Compress))
        $readTask = $reader.ReadLineAsync()

        while ($true) {
            if ($readTask.IsCompleted) {
                $cmdLine = $readTask.Result
                if ($cmdLine -ne $null) {
                    try {
                        $obj = $cmdLine | ConvertFrom-Json
                        switch ($obj.cmd) {
                            "setCoherenceChrome" { [AkronWin32Stream]::SetTaskbarVisible((-not [bool]$obj.hideTaskbar)) }
                            "focusWindow" { $h = [IntPtr][Int64]$obj.hwnd; [AkronWin32Stream]::ShowWindow($h, 9) | Out-Null; [AkronWin32Stream]::SetForegroundWindow($h) | Out-Null }
                            "moveResizeWindow" { $h = [IntPtr][Int64]$obj.hwnd; [AkronWin32Stream]::MoveWindow($h, [int]$obj.x, [int]$obj.y, [int]$obj.width, [int]$obj.height, $true) | Out-Null }
                            "closeWindow" { $h = [IntPtr][Int64]$obj.hwnd; [AkronWin32Stream]::PostMessage($h, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null }
                            "launchApp" { if (-not [string]::IsNullOrWhiteSpace([string]$obj.command)) { Start-Process -FilePath ([string]$obj.command) } }
                            "setClipboard" { [AkronClipboard]::SetText([string]$obj.text) | Out-Null }
                            "updateGuestTools" {
                                foreach ($drv in @("D","E","F","G","H")) {
                                    $installer = "$($drv):\Install-AkronGuestTools.cmd"
                                    if ([System.IO.File]::Exists($installer)) {
                                        Start-Process -FilePath "cmd.exe" -ArgumentList "/c `"$installer`"" -WindowStyle Hidden
                                        break
                                    }
                                }
                            }
                        }
                    } catch {}
                    $readTask = $reader.ReadLineAsync()
                }
            }
            $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
            $wins = [AkronWin32Stream]::SnapshotWindows()
            $payload = @{ type = "windows"; agentVersion = $AkronAgentVersion; osType = "windows"; screenW = $bounds.Width; screenH = $bounds.Height; windows = $wins } | ConvertTo-Json -Compress -Depth 4
            $writer.WriteLine($payload)
            Start-Sleep -Milliseconds 35
        }
    } catch {
        [AkronWin32Stream]::SetTaskbarVisible($true)
        if ($stream -ne $null) { try { $stream.Dispose() } catch {} }
        if ($tcpClient -ne $null) { try { $tcpClient.Close() } catch {} }
        Start-Sleep -Milliseconds 400
    }
}
'@

$psWorker = [powershell]::Create()
$psWorker.AddScript($coherenceWorkerScript) | Out-Null
$null = $psWorker.BeginInvoke()

$rpcListener = $null
try {
    $rpcListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, 29542)
    $rpcListener.Start()
} catch {}

function Service-PendingRPC {
    if ($rpcListener -ne $null -and $rpcListener.Pending()) {
        $rpcClient = $null
        try {
            $rpcClient = $rpcListener.AcceptTcpClient()
            $rpcClient.ReceiveTimeout = 5000
            $ns = $rpcClient.GetStream()
            $r = [System.IO.StreamReader]::new($ns, [System.Text.UTF8Encoding]::new($false))
            $w = [System.IO.StreamWriter]::new($ns, [System.Text.UTF8Encoding]::new($false))
            $w.AutoFlush = $true
            $line = $r.ReadLine()
            if ($line -ne $null) {
                Invoke-HostCommand $line $w
            }
        } catch {} finally {
            if ($rpcClient -ne $null) { try { $rpcClient.Close() } catch {} }
        }
    }
}

# Main loop: strictly dedicated to low-latency RPC (port 29542) + Mac Camera/Files watchdogs (never blocks on vioserial!)
while ($true) {
    Service-PendingRPC
    Sync-AkronCamera
    Sync-AkronMacFiles
    Start-Sleep -Milliseconds 25
}
"""#
    }

    public static func buildWindowsCoherenceLauncherVBS() -> String {
        return """
        Set objShell = CreateObject("WScript.Shell")
        objShell.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File " & Chr(34) & "C:\\ProgramData\\Akron\\AkronCoherenceAgent.ps1" & Chr(34), 0, False
        """.replacingOccurrences(of: "\n", with: "\r\n")
    }

    public static func buildInstallAkronGuestToolsCmd() -> String {
        return """
        @echo off
        set "AKRON_DIR=C:\\ProgramData\\Akron"
        if not exist "%AKRON_DIR%" mkdir "%AKRON_DIR%" >nul 2>&1
        icacls "%AKRON_DIR%" /grant *S-1-5-32-545:(OI)(CI)M >nul 2>&1
        reg delete "HKCU\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Run" /v AkronCoherenceAgentUser /f >nul 2>&1
        copy /Y "%~dp0AkronCoherenceAgent.ps1" "%AKRON_DIR%\\AkronCoherenceAgent.ps1" >nul 2>&1
        copy /Y "%~dp0Start-AkronCoherenceAgent.vbs" "%AKRON_DIR%\\Start-AkronCoherenceAgent.vbs" >nul 2>&1
        echo \(CoherenceProtocol.currentGuestAgentVersion)> "%AKRON_DIR%\\version.txt"
        reg add "HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Run" /v AkronCoherenceAgent /t REG_SZ /d "wscript.exe \\"C:\\ProgramData\\Akron\\Start-AkronCoherenceAgent.vbs\\"" /f >nul 2>&1
        rem Enable Remote Desktop + RemoteFX AVC444 60fps 3D acceleration for High-FPS Native RDP
        reg add "HKLM\\SYSTEM\\CurrentControlSet\\Control\\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f >nul 2>&1
        reg add "HKLM\\SOFTWARE\\Policies\\Microsoft\\Windows NT\\Terminal Services" /v AVC444ModePreferred /t REG_DWORD /d 1 /f >nul 2>&1
        reg add "HKLM\\SOFTWARE\\Policies\\Microsoft\\Windows NT\\Terminal Services" /v AVCHardwareEncodePreferred /t REG_DWORD /d 1 /f >nul 2>&1
        reg add "HKLM\\SOFTWARE\\Policies\\Microsoft\\Windows NT\\Terminal Services" /v fEnableVirtualizedGraphics /t REG_DWORD /d 1 /f >nul 2>&1
        reg add "HKLM\\SOFTWARE\\Policies\\Microsoft\\Windows NT\\Terminal Services" /v MaxCompressionLevel /t REG_DWORD /d 0 /f >nul 2>&1
        netsh advfirewall firewall set rule group="remote desktop" new enable=Yes >nul 2>&1
        netsh advfirewall firewall add rule name="Akron Coherence RPC" dir=in action=allow protocol=TCP localport=29541-29542 >nul 2>&1
        rem Enable automatic Mac Files WebDAV access & 4 GB transfer limit
        reg add "HKLM\\SYSTEM\\CurrentControlSet\\Services\\WebClient\\Parameters" /v BasicAuthLevel /t REG_DWORD /d 2 /f >nul 2>&1
        reg add "HKLM\\SYSTEM\\CurrentControlSet\\Services\\WebClient\\Parameters" /v FileSizeLimitInBytes /t REG_DWORD /d 0xffffffff /f >nul 2>&1
        sc config WebClient start= auto >nul 2>&1
        net start WebClient >nul 2>&1
        powershell -NoProfile -Command "$hf = \\"$env:SystemRoot\\System32\\drivers\\etc\\hosts\\"; if (Test-Path $hf) { $c = Get-Content $hf | Where-Object { $_ -notmatch '^0\\.0\\.0\\.0\\s+(\\.psf|psf|Mac)\\b' }; Set-Content -Path $hf -Value $c -Encoding ASCII }" >nul 2>&1
        taskkill /F /IM wscript.exe >nul 2>&1
        powershell -NoProfile -Command "Get-CimInstance Win32_Process -Filter \\"Name='powershell.exe'\\" | Where-Object { $_.CommandLine -match 'AkronCoherenceAgent' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }" >nul 2>&1
        start "" wscript.exe "%AKRON_DIR%\\Start-AkronCoherenceAgent.vbs"
        exit /b 0
        """.replacingOccurrences(of: "\n", with: "\r\n")
    }

    @discardableResult
    public static func generateHighFPSRDPFile(
        host: String = "127.0.0.1",
        port: Int = 33890,
        username: String = "akron",
        destinationURL: URL
    ) throws -> URL {
        let content = """
        full address:s:\(host):\(port)
        username:s:\(username)
        prompt for credentials:i:1
        screen mode id:i:2
        use multimon:i:1
        desktopwidth:i:1920
        desktopheight:i:1200
        session bpp:i:32
        compression:i:1
        keyboardhook:i:2
        audiocapturemode:i:1
        videoplaybackmode:i:1
        connection type:i:6
        networkautodetect:i:1
        bandwidthautodetect:i:1
        enableworkspaceremotedata:i:0
        displayconnectionbar:i:1
        disable wallpaper:i:0
        allow font smoothing:i:1
        allow desktop composition:i:1
        disable full window drag:i:0
        disable menu anims:i:0
        disable themes:i:0
        bitmapcachepersistenable:i:1
        audiomode:i:0
        redirectprinters:i:1
        redirectclipboard:i:1
        autoreconnection enabled:i:1
        authentication level:i:0
        negotiate security layer:i:1
        remoteapplicationmode:i:0
        """.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: destinationURL, atomically: true, encoding: .utf8)
        return destinationURL
    }

    // MARK: - Linux Guest Tools, 3D Mesa & Rosetta 2 ISO

    @discardableResult
    public static func generateLinuxGuestToolsISO(destinationISO: URL) throws -> URL {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("akron_linux_tools_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let linuxAgentPy = #"""
#!/usr/bin/env python3
import base64, json, os, socket, subprocess, sys, threading, time

VERSION = "2.0.0"

def handle_cmd(line, write_fn):
    try:
        obj = json.loads(line)
        cmd = obj.get("cmd", "")
        cid = obj.get("id", "")
        if cmd == "ping":
            write_fn(json.dumps({"type": "pong", "id": cid, "agentVersion": VERSION, "osType": "linux"}))
        elif cmd == "exec":
            t0 = time.monotonic()
            p = subprocess.run(["/bin/bash", "-lc", obj.get("command", "")], capture_output=True, text=True, timeout=30)
            ms = int((time.monotonic() - t0) * 1000)
            write_fn(json.dumps({"type": "execResult", "id": cid, "agentVersion": VERSION, "exitCode": p.returncode, "stdout": p.stdout, "stderr": p.stderr, "durationMs": ms}))
        elif cmd == "readFile":
            with open(obj.get("guestPath", ""), "rb") as f:
                b64 = base64.b64encode(f.read()).decode("ascii")
            write_fn(json.dumps({"type": "fileData", "id": cid, "dataBase64": b64, "exitCode": 0}))
        elif cmd == "writeFile":
            path = obj.get("guestPath", "")
            os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
            with open(path, "wb") as f:
                f.write(base64.b64decode(obj.get("dataBase64", "")))
            write_fn(json.dumps({"type": "fileWritten", "id": cid, "exitCode": 0}))
        elif cmd == "launchApp":
            subprocess.Popen(obj.get("command", ""), shell=True, start_new_session=True)
    except Exception as exc:
        write_fn(json.dumps({"type": "error", "error": str(exc), "agentVersion": VERSION}))

def rpc_server():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", 29542))
    srv.listen(8)
    while True:
        conn, _ = srv.accept()
        try:
            data = conn.makefile("r", encoding="utf-8", errors="ignore").readline()
            if data:
                handle_cmd(data, lambda out: conn.sendall((out + "\n").encode("utf-8")))
        except Exception:
            pass
        finally:
            conn.close()

threading.Thread(target=rpc_server, daemon=True).start()

while True:
    time.sleep(1.0)
"""#

        let installSh = """
#!/usr/bin/env bash
set -euo pipefail
echo "==> Installing Akron Linux Guest Tools, 3D Mesa & Rosetta 2 (v\(CoherenceProtocol.currentGuestAgentVersion))..."

if command -v apt-get >/dev/null 2>&1; then
    sudo apt-get update
    sudo apt-get install -y qemu-guest-agent spice-vdagent mesa-utils vulkan-tools cifs-utils python3 linux-tools-generic usbip hwdata usbutils || true
elif command -v dnf >/dev/null 2>&1; then
    sudo dnf install -y qemu-guest-agent spice-vdagent mesa-dri-drivers mesa-vulkan-drivers cifs-utils python3 usbip usbutils || true
elif command -v pacman >/dev/null 2>&1; then
    sudo pacman -Sy --noconfirm qemu-guest-agent spice-vdagent mesa vulkan-icd-loader cifs-utils python usbip usbutils || true
elif command -v zypper >/dev/null 2>&1; then
    sudo zypper --non-interactive install qemu-guest-agent spice-vdagent Mesa-demo-x cifs-utils python3 usbip || true
elif command -v apk >/dev/null 2>&1; then
    sudo apk add --no-cache qemu-guest-agent spice-vdagent mesa-dri-gallium cifs-utils python3 usbip || true
fi

sudo modprobe vhci-hcd 2>/dev/null || true
sudo systemctl enable --now qemu-guest-agent spice-vdagentd 2>/dev/null || true

sudo mkdir -p /usr/local/bin
sudo tee /usr/local/bin/akron-attach-camera.sh >/dev/null <<'CAMEOF'
#!/usr/bin/env bash
PORT="${1:-3240}"
sudo modprobe vhci-hcd 2>/dev/null || true
sudo usbip --tcp-port "$PORT" attach -r 10.0.2.2 -b 1-1
CAMEOF
sudo chmod +x /usr/local/bin/akron-attach-camera.sh

# Mount VirtioFS Mac Shared Folders (`akron-share`)
sudo mkdir -p /mnt/shared /media/rosetta /opt/akron
sudo mount -t virtiofs akron-share /mnt/shared 2>/dev/null || true

# Register Apple Silicon Rosetta 2 for x86_64 Linux ELF binaries when exposed
if sudo mount -t virtiofs rosetta /media/rosetta 2>/dev/null; then
    if [ -x /media/rosetta/rosetta ] && [ -d /proc/sys/fs/binfmt_misc ]; then
        sudo /usr/sbin/update-binfmts --install rosetta /media/rosetta/rosetta \
            --magic '\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00' \
            --mask '\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff' \
            --credentials yes --preserve no --fix-binary yes 2>/dev/null || true
    fi
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
sudo cp "$SCRIPT_DIR/akron-linux-agent.py" /opt/akron/akron-linux-agent.py
sudo chmod +x /opt/akron/akron-linux-agent.py
if command -v systemctl >/dev/null 2>&1; then
    sudo tee /etc/systemd/system/akron-guest-agent.service >/dev/null <<'UNIT'
[Unit]
Description=Akron Desktop Guest & MCP Agent
After=network.target

[Service]
ExecStart=/usr/bin/python3 /opt/akron/akron-linux-agent.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
    sudo systemctl daemon-reload
    sudo systemctl enable --now akron-guest-agent 2>/dev/null || true
fi
echo "Akron Linux Guest Tools installed!"
"""

        try linuxAgentPy.write(to: stagingDir.appendingPathComponent("akron-linux-agent.py"), atomically: true, encoding: .utf8)
        let shURL = stagingDir.appendingPathComponent("install-akron-linux-tools.sh")
        try installSh.write(to: shURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shURL.path)
        try makeHybridISO(from: stagingDir, volumeName: "AKRONLINUX", outputISO: destinationISO)
        return destinationISO
    }

    private static func writeCoherenceAgentFiles(into stagingDir: URL) throws {
        let ps1 = buildWindowsCoherenceAgentPS1().replacingOccurrences(of: "\n", with: "\r\n")
        try ps1.write(to: stagingDir.appendingPathComponent("AkronCoherenceAgent.ps1"), atomically: true, encoding: .utf8)
        try buildWindowsCoherenceLauncherVBS().write(to: stagingDir.appendingPathComponent("Start-AkronCoherenceAgent.vbs"), atomically: true, encoding: .utf8)
        try buildInstallAkronGuestToolsCmd().write(to: stagingDir.appendingPathComponent("Install-AkronGuestTools.cmd"), atomically: true, encoding: .utf8)
    }

    // MARK: - Linux Cloud-Init (cidata) Seed ISO

    public static func generateCloudInitSeedISO(
        config: UnattendedConfig,
        instanceID: String = UUID().uuidString,
        destinationISO: URL
    ) throws {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("akron_cidata_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let user = config.username.isEmpty ? "akron" : config.username
        let pass = config.password.isEmpty ? "akron" : config.password
        let host = config.hostname.isEmpty ? "akron-vm" : config.hostname

        let metaData = """
        instance-id: akron-\(instanceID)
        local-hostname: \(host)
        """
        let userData = """
        #cloud-config
        hostname: \(host)
        manage_etc_hosts: true
        users:
          - name: \(user)
            groups: [adm, sudo]
            shell: /bin/bash
            sudo: ALL=(ALL) NOPASSWD:ALL
            lock_passwd: false
            plain_text_passwd: \(pass)
        ssh_pwauth: true
        chpasswd:
          expire: false
        """

        try metaData.write(to: stagingDir.appendingPathComponent("meta-data"), atomically: true, encoding: .utf8)
        try userData.write(to: stagingDir.appendingPathComponent("user-data"), atomically: true, encoding: .utf8)

        try makeHybridISO(from: stagingDir, volumeName: "cidata", outputISO: destinationISO)
    }

    // MARK: - Pure-Swift El Torito No-Prompt Windows 11 ISO Patcher (APFS CoW)

    /// Clones `sourceISO` via APFS CoW to `outputISO` and replaces the El Torito `efisys.bin`
    /// prompt boot image with the adjacent `efisys_noprompt.bin` if present inside the ISO.
    /// Returns `outputISO` if patched, or `sourceISO` if already no-prompt or non-applicable.
    @discardableResult
    public static func prepareNoPromptWindows11ISO(sourceISO: URL, outputISO: URL) throws -> URL {
        let fm = FileManager.default
        let fh = try FileHandle(forReadingFrom: sourceISO)
        defer { try? fh.close() }

        let fileSize = try fh.seekToEnd()
        guard fileSize > 36 * 2048 else { return sourceISO }

        // Sector 17 (0x8800): El Torito Boot Record Volume Descriptor
        try fh.seek(toOffset: 17 * 2048)
        guard let brvd = try fh.read(upToCount: 2048), brvd.count >= 0x4B,
              brvd[0] == 0x00,
              String(data: brvd[1..<6], encoding: .ascii) == "CD001",
              String(data: brvd[7..<30], encoding: .ascii) == "EL TORITO SPECIFICATION" else {
            return sourceISO
        }

        let bootCatalogSector = brvd.readUInt32LE(at: 0x47)
        let catalogOffset = UInt64(bootCatalogSector) * 2048
        guard catalogOffset + 2048 <= fileSize else { return sourceISO }

        try fh.seek(toOffset: catalogOffset)
        guard let catalog = try fh.read(upToCount: 2048), catalog.count >= 64 else {
            return sourceISO
        }

        // Locate EFI boot image LBA (Platform ID 0xEF in Initial Entry or Section Header + Bootable 0x88 Entry,
        // or single-entry Initial/Default Bootable Entry at offset 32 as used by Microsoft ARM64 Win11 ISOs).
        var currentPlatform: UInt8 = catalog[1] // Validation entry platform ID (byte 1)
        var efiLoadRBA: UInt32?
        var efiSectorCount: UInt16 = 0

        for idx in stride(from: 32, to: catalog.count - 31, by: 32) {
            let indicator = catalog[idx]
            if indicator == 0x90 || indicator == 0x91 { // Section Header
                currentPlatform = catalog[idx + 1]
                continue
            }
            if indicator == 0x88 && currentPlatform == 0xEF {
                efiSectorCount = catalog.readUInt16LE(at: idx + 6)
                efiLoadRBA = catalog.readUInt32LE(at: idx + 8)
                break
            }
        }

        if efiLoadRBA == nil && catalog[32] == 0x88 {
            efiSectorCount = catalog.readUInt16LE(at: 32 + 6)
            efiLoadRBA = catalog.readUInt32LE(at: 32 + 8)
        }

        guard let loadRBA = efiLoadRBA else { return sourceISO }
        let efiOffset = UInt64(loadRBA) * 2048
        // Standard FAT12 efisys.bin is 1.44 MB (2880 * 512) or 2.88 MB (5760 * 512)
        let candidateLength: Int
        if efiSectorCount > 1 {
            candidateLength = Int(efiSectorCount) * 512
        } else {
            // Read FAT12 BPB total sectors (offset 19, UInt16 LE * 512)
            try fh.seek(toOffset: efiOffset)
            let bpb = try fh.read(upToCount: 64) ?? Data()
            if bpb.count >= 21 {
                let totalSectors = Int(bpb.readUInt16LE(at: 19))
                candidateLength = totalSectors > 0 ? totalSectors * 512 : 1_474_560
            } else {
                candidateLength = 1_474_560
            }
        }

        guard efiOffset + UInt64(candidateLength) <= fileSize else { return sourceISO }
        try fh.seek(toOffset: efiOffset)
        let efiData = try fh.read(upToCount: candidateLength) ?? Data()

        // Check if El Torito EFI boot image is already no-prompt (binary-safe scan)
        let promptMarker = utf16LE("Press any key")
        let alreadyNoPrompt = containsNoPromptMarker(efiData) || (efiData.range(of: promptMarker) == nil)
        guard !alreadyNoPrompt else {
            return sourceISO
        }

        // Locate efisys_noprompt.bin: Microsoft UDF places \efi\microsoft\boot\ near the end of the ISO,
        // while ISO9660-ordered images place it adjacent to `efiOffset`. Check tail 128 MB first, then +/-16 MB.
        let tailStart = fileSize > 128 * 1024 * 1024 ? ((fileSize - 128 * 1024 * 1024) / 2048) * 2048 : 0
        let nearStart = efiOffset > 16 * 1024 * 1024 ? ((efiOffset - 16 * 1024 * 1024) / 2048) * 2048 : 0
        let nearEnd = min(fileSize - UInt64(candidateLength), efiOffset + 16 * 1024 * 1024)

        var rangesToScan: [(UInt64, UInt64)] = []
        if fileSize > UInt64(candidateLength) {
            rangesToScan.append((tailStart, fileSize - UInt64(candidateLength)))
            rangesToScan.append((nearStart, nearEnd))
        }

        var nopromptOffset: UInt64?
        let chunkScanSize = 4 * 1024 * 1024
        for (rangeStart, rangeEnd) in rangesToScan where nopromptOffset == nil && rangeStart <= rangeEnd {
            var cursor = rangeStart
            while cursor <= rangeEnd && nopromptOffset == nil {
                let readLen = Int(min(UInt64(chunkScanSize), rangeEnd - cursor + 2048))
                try fh.seek(toOffset: cursor)
                guard let buf = try fh.read(upToCount: readLen) else { break }
                var local = 0
                while local + 512 <= buf.count {
                    let absOff = cursor + UInt64(local)
                    if absOff != efiOffset {
                        let b0 = buf[local], b2 = buf[local + 2]
                        if b0 == 0xEB && b2 == 0x90 && buf[local + 510] == 0x55 && buf[local + 511] == 0xAA {
                            let headerSlice = buf[local..<(local + 64)]
                            if headerSlice.range(of: Data("EFISECTOR".utf8)) != nil ||
                               headerSlice.range(of: Data("NO NAME".utf8)) != nil ||
                               headerSlice.range(of: Data("MSDMF".utf8)) != nil ||
                               headerSlice.range(of: Data("FAT12".utf8)) != nil {
                                try fh.seek(toOffset: absOff)
                                if let candidate = try fh.read(upToCount: candidateLength),
                                   candidate.count == candidateLength,
                                   candidate != efiData,
                                   (candidate.range(of: Data("BOOTAA64".utf8)) != nil || candidate.range(of: utf16LE("cdboot")) != nil),
                                   (containsNoPromptMarker(candidate) || candidate.range(of: promptMarker) == nil) {
                                    nopromptOffset = absOff
                                    break
                                }
                            }
                        }
                    }
                    local += 2048
                }
                cursor += UInt64(max(2048, buf.count - 2048))
            }
        }

        guard let npOffset = nopromptOffset else {
            return sourceISO
        }

        try fh.seek(toOffset: npOffset)
        guard let npData = try fh.read(upToCount: candidateLength), npData.count == candidateLength else {
            return sourceISO
        }

        if fm.fileExists(atPath: outputISO.path) {
            try fm.removeItem(at: outputISO)
        }
        try fm.createDirectory(at: outputISO.deletingLastPathComponent(), withIntermediateDirectories: true)
        if clonefile(sourceISO.path, outputISO.path, 0) != 0 {
            try fm.copyItem(at: sourceISO, to: outputISO)
        }

        let outFH = try FileHandle(forUpdating: outputISO)
        defer { try? outFH.close() }
        try outFH.seek(toOffset: efiOffset)
        try outFH.write(contentsOf: npData)

        return outputISO
    }

    // MARK: - Helpers

    private static func makeHybridISO(from dir: URL, volumeName: String, outputISO: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: outputISO.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: outputISO.path) {
            try fm.removeItem(at: outputISO)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        proc.arguments = [
            "makehybrid",
            "-iso",
            "-joliet",
            "-default-volume-name", volumeName,
            "-o", outputISO.path,
            dir.path
        ]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8) ?? "Exit code \(proc.terminationStatus)"
            throw ProvisioningError.toolFailed(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func containsNoPromptMarker(_ data: Data) -> Bool {
        data.range(of: Data("noprompt".utf8)) != nil ||
        data.range(of: Data("NOPROMPT".utf8)) != nil
    }

    private static func utf16LE(_ string: String) -> Data {
        var data = Data()
        for unit in string.utf16 {
            var le = unit.littleEndian
            data.append(Data(bytes: &le, count: 2))
        }
        return data
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
