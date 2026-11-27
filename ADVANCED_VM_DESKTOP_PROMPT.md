# Master Prompt: Build an Advanced Native Apple Silicon VM Desktop Suite

Use the prompt below in a fresh AI coding session to design, implement, and test a full Parallels/UTM-class native macOS Apple Silicon VM Desktop suite from scratch.

```text
Build a production-grade, native Apple Silicon (arm64) macOS Virtual Machine Desktop suite in Swift 5.10+ using SwiftUI, AppKit, and Apple's Virtualization.framework (no Electron/QEMU runtime wrapper required; pure-Swift native hypervisor + disk engine).

## 1. Architecture & Bundle Format
- Organize as a Swift Package with three targets:
  1. `Core` library: VM models, hardware config builder, `VZVirtualMachine` lifecycle controller, pure-Swift multi-provider disk converter & VM importer, unattended OS provisioner, async OS downloader, and APFS copy-on-write bundle store.
  2. `Desktop` SwiftUI + AppKit multi-window app:
     - `ControlCenterView` (sidebar: All VMs, Running, OS Library, Host Hardware telemetry, active provisioning tasks).
     - Dedicated `WindowGroup("VM Console", for: UUID.self)` wrapping `VZVirtualMachineView` (`capturesSystemKeys`, `automaticallyReconfiguresDisplay`, key-event injector, toggleable bottom Serial Console UART tailer reading `console.log`, live USB ISO hot-plug menu).
     - `ImportVMView` (drag-and-drop + auto-discovery of local Parallels/UTM/VMware/VirtualBox VMs + live metadata inspector).
     - `OSGalleryView` (1-Click Express Install & Run for every OS).
     - `VMSettingsView` (multi-tab full hardware & integration configurator).
  3. `ctl` CLI binary inside `<App>.app/Contents/MacOS/` with full parity (`catalog`, `list`, `create`, `set`, `import`, `install`, `clone`, `boot`, `info`, `validate`, `snapshot`, `resize`, `delete`).
- Self-contained `.vm` bundle package:
  - `config.json` (ISO-8601 JSON with backward-compatible `decodeIfPresent` defaults)
  - `disk.img` (sparse RAW disk, 512-byte aligned) + optional `disk-extra-<id>.img`
  - `efi_nvram.bin`, `machine_id.bin`, `mac_hardware_model.bin`, `mac_machine_id.bin`, `mac_aux_storage.bin`
  - `state.vzsave`, `console.log`, `unattended_seed.iso`, `snapshots/<uuid>/` (APFS CoW clones).

## 2. Full Hardware Controls (GUI Inline Popover + Settings + CLI `set`)
- **CPU**: 1 to host core limit (`VZVirtualMachineConfiguration.minimumAllowedCPUCount...maximumAllowedCPUCount`), slider + presets + nested virtualization toggle (macOS 15+ `VZGenericPlatformConfiguration.isNestedVirtualizationSupported`).
- **Granular RAM (MB & GB)**: Store `memoryMB` as source of truth (512 MB steps, exact MB input, quick GB chips, live host Unified Memory allocation bar with safe macOS headroom indicator), VirtIO memory ballooning toggle.
- **Cold-Boot Invalidation**: Automatically clear stale `state.vzsave` whenever hardware topology (`cpuCount`, `memoryMB`, `storageBus`, `additionalDisks`, `networkMode`, `macAddress`, audio/USB/Rosetta/ISOs) changes while suspended so next start cold-boots cleanly instead of failing `restoreMachineStateFrom`.
- **Display & Peripherals**: Resolution presets (1280x800 up to 4K) + custom WxH, HiDPI scale (`144` vs `72` PPI), auto-resize, independent Audio Out / Audio In toggles (`VZVirtioSoundDeviceConfiguration`), USB 3.0 XHCI toggle (`VZXHCIControllerConfiguration`), SPICE Clipboard sharing (`VZSpiceAgentPortAttachment`), Serial UART `console.log` (`VZVirtioConsoleDeviceSerialPortConfiguration` + `VZFileSerialPortAttachment`).
- **Storage**: Primary + unlimited extra disks (`NVMe` vs `VirtIO`), host cache mode (`auto`, `cached`, `uncached`), sync mode (`full`, `fsync`, `none`), live sparse disk expansion, up to 3 read-only USB ISOs (Installer, Unattended Seed, Companion Drivers), and UEFI NVRAM reset.
- **Networking & Sharing**: NAT (`VZNATNetworkDeviceAttachment`), Bridged (`VZBridgedNetworkInterface`), Disconnected, MAC randomizer, VirtioFS (`akron-share` + macOS automount tag), Rosetta 2 Linux x86_64 translation (`VZLinuxRosettaDirectoryShare` tag `rosetta`).

## 3. Zero-Dependency Pure-Swift Multi-Provider VM & Disk Importer
Implement magic-byte format detection and sparse RAW APFS conversion WITHOUT requiring `qemu-img` or external binaries:
- **Disk Formats**:
  - `QCOW2` v2 & v3 (big-endian L1/L2 tables, uncompressed clusters, zero clusters, and raw-deflate compressed clusters via `zlib` `inflateInit2_(-MAX_WBITS)`).
  - `VMDK` (`KDMV` monolithicSparse, streamOptimized with `GD_AT_END` footer & zlib `CompressedGrainMarker`, and text descriptor + `FLAT`/`SPARSE`/`ZERO` extents).
  - `VDI` v1.1 (VirtualBox Fixed & Dynamic BAM).
  - `VHDX` v1 (Hyper-V Region Table + Metadata Table GUIDs + BAT with `chunkRatio` sector-bitmap interleaving).
  - `VHD` (Connectix Fixed & Dynamic `cxsparse` + sector bitmap).
  - Parallels `.hdd` (`DiskDescriptor.xml`) + `.hds` (`WithoutFreeSpace` / `WithouFreSpacExt` v1 & v2).
  - Apple `.dmg`/`.cdr` (via `hdiutil convert -format UDTO`), `.raw`/`.img`/`.iso`, and compressed `.xz`/`.gz`/`.zst`/`.bz2`/`.zip`/`.tar`.
- **Provider Bundles**:
  - Parallels `.pvm` (`config.pvs`), `.macvm`, UTM `.utm` (`config.plist`), VMware `.vmwarevm`/`.vmx`, OVF/OVA (`.ova` tar + `.ovf` XML), VirtualBox `.vbox`, and `.akronvm`.
  - Extract VM name, OS family, CPU count, RAM MB, MAC address, storage bus, and all primary/secondary disks.

## 4. One-Click Express OS Installer & Unattended Provisioning
- Verified ARM64 catalog with automatic mirror-directory regex fallback if a static URL 404s:
  - **Windows 11 ARM64**: Direct Microsoft CDN link + `virtio-win.iso` companion + APFS CoW `efisys.bin` -> `efisys_noprompt.bin` El Torito patcher (zero-copy CoW clone scanning both tail 128 MB UDF layout and adjacent sectors so UEFI boots straight into Setup without `"Press any key..."` timeout) + generated `OEMDRV` `Autounattend.xml` ISO:
    - Include `<DiskConfiguration><Disk wcm:action="add"><DiskID>0</DiskID><WillWipeDisk>true</WillWipeDisk>` creating EFI (`260 MB` FAT32), MSR (`16 MB`), and Primary (`Extend=true`, NTFS `Windows`, `Letter=C`) + `<ImageInstall><OSImage><InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo><InstallToAvailablePartition>false</InstallToAvailablePartition></OSImage></ImageInstall>`.
    - **Critical Windows 11 24H2 Schema Rules**: Put `xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"` directly on every `<component>` element, use `<InputLocale>en-US</InputLocale>`, and include `<ProductKey><Key></Key><WillShowUI>OnError</WillShowUI></ProductKey>` (missing `<Key></Key>` causes 24H2 Setup to drop unattended partitioning). Include `LabConfig` (`BypassTPMCheck`, `BypassSecureBootCheck`, `BypassRAMCheck`, `BypassStorageCheck`, `BypassCPUCheck`), `MoSetup\AllowUpgradesWithUnsupportedTPMOrCPU=1`, `OOBE\BypassNRO=1`, `BitLocker\PreventDeviceEncryption=1`, and offline local admin account.
    - **Hypervisor Engine & Parallels Import Notes**: Include an optional `QEMU + HVF` backend (`qemu-system-aarch64 -accel hvf -cpu host -M virt,highmem=on`) alongside `Virtualization.framework` for Windows 11/AHCI SATA/multi-architecture compatibility (note: omit `tpm-tis` on Apple Silicon 16 KB pages to avoid `HV_BAD_ARGUMENT` and rely on `BypassTPMCheck=1`). When importing `.pvm` Windows 11 VMs, note that Parallels-specific kernel drivers (`prl_tg`, `prl_dd`, `prl_fs`) may trigger Windows Automatic Repair (`Diagnosing your PC`) on first boot under a different hypervisor hardware profile unless specialized/repaired.
  - **Ubuntu 24.04 Instant**: Pre-installed ARM64 QCOW2 cloud image converted to 32 GB sparse RAW + generated `cidata` cloud-init ISO.
  - **Ubuntu LTS, Kali Linux, Debian, Fedora, Alpine**: Verified direct ARM64 ISO downloads with mirror index fallback.
  - **macOS (Apple Silicon)**: Dynamic `VZMacOSRestoreImage.latestSupported` + `VZMacOSInstaller` with live progress.

## 5. Build, Signing & End-to-End Verification Requirements
- Build release app bundle with `com.apple.security.virtualization` entitlement and `NSAllowsArbitraryLoads` in `Info.plist`, verified via `codesign --verify --deep --strict`.
- Write unit tests covering granular MB RAM, legacy JSON decoding, and real programmatically generated binary fixtures (including deflate-compressed QCOW2, streamOptimized VMDK, interleaved VHDX, VDI, VHD, `.pvm`, `.utm`, `.vmwarevm`, `.vbox`, `.ova`, and synthetic El Torito no-prompt ISO patching).
- Run end-to-end CLI verification using the signed binary: `install`, `set`, `import`, `snapshot`, `clone`, `validate`, and live `boot` of both Linux and Windows 11 ARM64 verifying `VZVirtualMachine` reaches `Running`, populates `efi_nvram.bin`, and for Windows 11 unattended boot (`--duration 100`) creates a valid `EFI PART` GPT table with EFI + MSR + NTFS partitions and non-zero allocated disk blocks on `disk.img`.
```
