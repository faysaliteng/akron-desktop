<p align="center">
  <img src="docs/brand/akron-desktop-hero.png" alt="Akron Desktop — Apple Silicon Virtualization by Akron Logic" width="680" />
</p>

<p align="center">
  <a href="https://www.apple.com/mac/"><img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon%20(arm64)-0f172a?style=for-the-badge&logo=apple&logoColor=10b981" alt="macOS 14+ Apple Silicon" /></a>
  <a href="https://swift.org"><img src="https://img.shields.io/badge/Swift-5.10%2B-10b981?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 5.10+" /></a>
  <img src="https://img.shields.io/badge/Metal-120Hz%203D%20GPU-059669?style=for-the-badge" alt="Metal 120Hz 3D GPU" />
  <img src="https://img.shields.io/badge/TPM%202.0-swtpm%20Win11%20Ready-059669?style=for-the-badge" alt="TPM 2.0 Ready" />
  <img src="https://img.shields.io/badge/MCP-JSON--RPC%202.0%20(13%20Tools)-10b981?style=for-the-badge" alt="MCP Server" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-334155?style=for-the-badge" alt="MIT License" /></a>
</p>

# Akron Desktop

**Akron Desktop** is a native Apple Silicon (`arm64`) macOS virtualization workstation engineered in Swift 5.10+ by **Akron Logic** — combining Apple's `Virtualization.framework` (`AVF`) and hardware-accelerated QEMU `hvf` (`HVF`), a **120 Hz Metal zero-copy renderer**, **3D GPU acceleration** (`virtio-gpu-rutabaga-pci` / `virtio-gpu-gl-pci`), **virtual TPM 2.0 (`swtpm`)**, **live USB 3.0 `usb-host` passthrough**, **Akron Coherence Mode (`⌃⌘C`)**, a **17-profile 1-Click ARM64 OS Gallery**, a **native OTA updater**, and a built-in **Model Context Protocol (MCP) server** (`akronctl mcp-serve`).

---

## Visual Tour

### 1. Carbon-Fiber Control Center (`960pt+` Responsive Layout)
Multi-VM dashboard with live thumbnails, pinned projects, hypervisor badges (`HVF`/`AVF`, `TPM 2.0`, imported `.pvm`), live CPU/RSS telemetry, drag-and-drop bundle/disk import, and zero horizontal clipping down to `960pt`.

![Control Center](docs/screenshots/01-control-center.png)

### 2. Live Windows 11 ARM64 (`1920×1200` Metal 120 Hz Console)
Full Windows 11 24H2 ARM64 running natively on Apple Silicon via `HVF` + `swtpm` TPM 2.0 + NVMe storage + zero-copy `MTKView` compositor (`MetalDisplayView`), live USB hot-plug menu, UART console drawer, and SPICE clipboard sync.

![Windows 11 Metal Console](docs/screenshots/02-windows11-metal-console.png)

### 3. Akron Coherence Mode (`⌃⌘C`) & Floating Dock
Hides the monolithic Windows VM window and bridges guest applications (`Explorer`, `Edge`, `Notepad`, `PowerShell`, `Tasks`, `Win+R`) seamlessly onto macOS with DWM extended-frame cropping (`DwmGetWindowAttribute`), reversible coordinate scaling (`CoherenceCoordinateTransform`), and an emerald Carbon-Fiber Floating Dock.

![Coherence Mode](docs/screenshots/03-coherence-mode.png)

### 4. Carbon Edition Settings & Built-In MCP Server
Unified two-column Carbon-Fiber preferences (`⌘,`): sleep prevention (`IOPMAssertion`), menu bar controller, customizable global shortcuts, host CPU/RAM/disk guardrails, one-click MCP client registration for Antigravity / Claude Desktop / Cursor, and direct `akronctl` CLI control.

![Carbon Edition Settings](docs/screenshots/04-carbon-settings-mcp-and-limits.png)

### 5. 1-Click OS Image Library (`17` ARM64 Profiles across `6` Categories)
Categorized gallery (`All`, `Windows`, `Security & Pentest`, `Linux Desktop`, `Enterprise & Cloud`, `macOS & BSD`) with unattended ISO/cloud-init seeding, Windows 11 `Autounattend.xml` unattended setup, `swtpm` TPM 2.0, and Akron Guest Tools `v2.3.0`.

![OS Gallery](docs/screenshots/05-os-gallery-14-oses.png)

### 6. Per-VM Hardware Configurator: Metal 3D GPU, TPM 2.0 & USB 3.0 Passthrough
Configure Metal 3D GPU mode (`Auto Metal / 3D Accelerated`, `Rutabaga / VirGL 3D`, `VirtIO 512 MB VRAM`), live Retina/HiDPI scaling, one-click Linux/Windows Guest Tools ISO + High-FPS RemoteFX `.rdp` launcher, and live physical USB 3.0 (`usb-host`) attach/detach.

![VM Settings Hardware](docs/screenshots/06-vm-settings-tpm-usb-3d.png)

### 7. Native OTA Auto-Updater
GitHub Releases & Appcast XML update checker with semantic version comparison, `CryptoKit` SHA-256 verification, `codesign --verify` integrity validation, and atomic app relaunch (`akronctl update --check` / UI updater sheet).

![Auto Updater](docs/screenshots/07-auto-updater.png)

### 8. Native M-Series Mac Camera, Microphone & Apple Silicon Driver Suite
Shares your M1/M2/M3/M4 built-in MacBook Camera, Continuity iPhone Camera, or external webcam into Windows 11 & Linux via an on-demand `AVFoundation` -> USB/IP UVC 1.1 High-Speed MJPEG bridge (`10.0.2.2:3240`), alongside full-duplex CoreAudio speaker + microphone (`hda-micro`), hardware entropy (`virtio-rng-pci`), native WebDAV **Mac Files** sharing (`MacSharedFolderServer`), and `akron-guest-tools.iso` (`v2.3.0` with WHLK-signed ARM64 USB/IP VHCI & all VirtIO drivers).

### 9. Kali Linux 2026 & Multi-Distro ARM64 HVF Engine
Boots `isohybrid` ARM64 Linux installers (Kali Linux, Ubuntu, Fedora, Debian, Arch) cleanly via QEMU + Apple HVF with automatic DeviceTree `virtio-gpu-pci` primary display routing, cold-boot ISO priority, and deterministic shutdown watchdogs — verified end-to-end from Graphical Installer setup through installed Kali Xfce desktop login.

![Kali Linux ARM64 Graphical Installer](docs/screenshots/08-kali-linux-arm64-installer.png)

![Kali Linux Desktop Login](docs/screenshots/09-kali-linux-desktop-login.png)

---

## Architecture & `.akronvm` Bundle Format

| Component | Target | Responsibilities |
|---|---|---|
| Core Engine | `AkronCore` | `VMConfig` / `AppPreferences`, `OSCatalog` (17 profiles), `VMBundleStore` (APFS copy-on-write clones & snapshots), `VMImportEngine` (`.pvm`/`.utm`/`.vmwarevm`/`.vbox`/`.ova`/QCOW2/VMDK/VDI/VHDX/VHD), `VMConfigurationBuilder` (`VZVirtualMachine`), `QEMUHVFBackend` (`HVF` + `swtpm` + QMP + SLIRP), `UnattendedProvisioner` (Win11 `Autounattend.xml`, `cloud-init`, Guest Tools `v2.3.0` ISO), `USBDeviceManager`, `AkronMCPServer`, `AutoUpdateManager` |
| Desktop App | `AkronDesktop` | SwiftUI + AppKit multi-window suite (`ControlCenterView`, `VMConsoleView` with `MetalDisplayView`, `CoherenceManager` + `CoherenceAppWindow`, `OSGalleryView`, `CreateVMWizardView`, `ImportVMView`, `VMSettingsView`, `AppSettingsView`, `UpdateSheetView`, `MenuBarStatusController`) |
| CLI & MCP Binary | `akronctl` | Embedded at `Akron Desktop.app/Contents/MacOS/akronctl` with full CLI parity + `mcp-serve` JSON-RPC 2.0 stdio transport |

Every virtual machine lives in a portable self-contained `.akronvm` bundle (`~/Akron Desktop/VMs/<Name>-<id>.akronvm/`):
```text
Windows 11 (Parallels)-8819d970.akronvm/
├── config.json         # ISO-8601 JSON with backward-compatible decodeIfPresent defaults
├── disk.img            # Sparse RAW / APFS CoW NVMe or VirtIO block image
├── efi_nvram.bin       # AVF UEFI NVRAM / efi_vars_qemu.fd for QEMU HVF
├── machine_id.bin      # Persistent Virtualization.framework ECID
├── console.log         # Live UART PL011 serial console log
├── tpm/                # Persistent swtpm 2.0 TPM state (Win11 BitLocker / Hello / 24H2)
├── screenshots/        # Last captured VM thumbnail PNG
└── snapshots/          # APFS instant copy-on-write snapshot bundles
```

---

## Display, 3D GPU, Mac Camera, Audio, TPM 2.0 & USB 3.0 Passthrough

- **Zero-Copy Metal `120 Hz` Renderer (`MetalDisplayView`)**: Streams raw BGRA RFB framebuffers directly into an `MTLTexture` + `MTKView` with custom MSL bilinear/nearest sharp filtering (`preferredFramesPerSecond = 120`), eliminating SwiftUI `CGImage` main-thread churn.
- **Native M-Series Mac FaceTime & Continuity Camera (`MacCameraUSBIPServer`)**: On-demand `AVFoundation` capture (`AVCaptureSession` -> Metal `CIContext` MJPEG) over a byte-exact USB/IP `v1.1.1` UVC `1.0/1.1` bridge paired with Microsoft WHLK-signed ARM64 USB/IP VHCI in `akron-guest-tools.iso` (`v2.3.0`), turning `MacBook Air Camera` / Continuity Camera into a native PnP webcam (`0` error codes) on any Apple Silicon Mac.
- **Full-Duplex CoreAudio Speakers + Microphone (`hda-micro`) & Entropy (`virtio-rng-pci`)**: Exposes duplex speaker + microphone endpoints alongside full ARM64 VirtIO drivers (`viogpudo`, `NetKVM`, `vioscsi`, `vioserial`, `viofs`, `viorng`, `pvpanic`, `vioinput`, `Balloon`).
- **Runtime 3D GPU Probe (`QEMUCapabilities`)**: Probes `/opt/homebrew/bin/qemu-system-aarch64` at startup and selects `virtio-gpu-rutabaga-pci` -> `virtio-gpu-gl-pci` -> `virtio-gpu-pci` (`max_hostmem=536870912`), or native Apple `VZVirtioGraphicsDeviceConfiguration` on AVF.
- **TPM 2.0 (`swtpm`)**: Automatically launches `swtpm socket --tpm2 --tpmstate dir=.../tpm` and attaches `-device tpm-tis-device,tpmdev=tpm0,ppi=off` for Windows 11 24H2 & Windows Server 2025 compliance.
- **Live USB 3.0 Passthrough (`USBDeviceManager`)**: Enumerates connected USB peripherals via `IOKit` / `system_profiler SPUSBDataType -json` and hot-attaches/detaches `-device usb-host,vendorid=...,productid=...` over QMP (`akronctl usb-list`).

---

## Supported ARM64 OS Profiles (`17` Entries)

| Category | Profiles | Provisioning Highlights |
|---|---|---|
| **Windows** | Windows 11 Pro/Home 24H2, Windows Server 2025 | Unattended `Autounattend.xml` ISO + `noprompt` El Torito patch + `swtpm` TPM 2.0 + VirtIO drivers + Coherence `v2.3.0` + RemoteFX `.rdp` |
| **Security & Pentest** | Kali Linux 2026 ARM64, BlackArch Linux ARM64 | Rosetta 2 `x86_64` binfmt support + USB Wi-Fi/SDR `usb-host` passthrough |
| **Linux Desktop** | Ubuntu 24.04 LTS Desktop, Fedora Workstation 45, openSUSE Tumbleweed | Direct official ISO/cloud-init provisioning + Mesa/VirtioFS/Rosetta Guest Tools ISO |
| **Enterprise & Cloud** | Ubuntu 24.04 Cloud (`qcow2`), Ubuntu 24.04 Server, Debian 13 (Trixie), Rocky Linux 9, AlmaLinux 9, Arch Linux ARM64, Alpine Linux 3.21 | `cloud-init` seed ISOs, serial console UART, VirtioFS shared folders, instant snapshots |
| **macOS & BSD** | FreeBSD 14.2 ARM64, macOS IPSW (`VZMacOSInstaller`), Custom ISO / Raw Disk | Native AVF `VZMacPlatformConfiguration` or QEMU UEFI fallback |

---

## Built-In MCP Server (`akronctl mcp-serve`)

Akron Desktop includes a native **Model Context Protocol (MCP)** JSON-RPC 2.0 server over `stdio` so AI coding agents (**Antigravity**, **Claude Desktop**, **Cursor**, **Cline**) can inspect, boot, automate, screenshot, and execute commands inside Windows 11 and Linux VMs directly.

### Client Configuration (`mcp.json` / `claude_desktop_config.json`)
```json
{
  "mcpServers": {
    "akron-desktop": {
      "command": "/Applications/Akron Desktop.app/Contents/MacOS/akronctl",
      "args": ["mcp-serve"]
    }
  }
}
```
> You can also export or install this configuration with one click inside **Akron Settings -> Application -> MCP Agent Control Server**.

### Exposed MCP Tools (`13`) & Resources

| Tool | Capabilities |
|---|---|
| `vm_list` | List all `.akronvm` bundles with live `Running`/`Stopped` state, engine (`HVF`/`AVF`), TPM 2.0, CPU/RAM/disk specs, and runtime ports |
| `vm_inspect` | Read full VM hardware configuration, live QMP runtime endpoints, snapshots, and tail `console.log` |
| `vm_lifecycle` | Start, graceful shutdown, force power-off, pause, or resume a VM (spawns headless `QEMUHVFBackend` or signals GUI) |
| `vm_provision_oneclick` | Create & provision any of the 17 `OSCatalog` profiles (`win11`, `kali`, `ubuntu-cloud`, `alpine`, etc.) |
| `vm_import` | Import external Parallels `.pvm`, UTM `.utm`, VMware `.vmwarevm`, VirtualBox `.vbox`, `.ova`/`.ovf`, QCOW2, VMDK, VDI, VHDX, or VHD disks |
| `vm_configure_hardware` | Update vCPUs, RAM MB, display resolution, 3D GPU mode, TPM 2.0, storage bus, or boot order |
| `vm_snapshot` | Create, list, or restore instant APFS copy-on-write snapshots |
| `vm_exec` | Execute commands inside live Windows/Linux guests over Akron Guest Tools `v2.3.0` RPC (`TCP 29542`) with `stdout`/`stderr`/exit code |
| `vm_screenshot` | Capture live VM framebuffer via QMP (`screendump` PPM -> PNG) returned as standard MCP `image` content |
| `vm_gui_input` | Inject QMP pointer moves/clicks (`x`, `y`, normalized `0..1920`) and keyboard keystrokes/shortcuts into live VMs |
| `vm_windows` | Query live Coherence top-level guest window HWNDs, titles, PIDs, and coordinates |
| `vm_launch_app` | Launch guest applications (`notepad.exe`, `explorer.exe`, `msedge.exe`, `powershell.exe`, etc.) via Coherence channel `29541` |
| `vm_file_transfer` | Read or write guest files securely over Akron Guest Tools RPC |

---

## `akronctl` CLI Reference

```bash
AKRONCTL="/Applications/Akron Desktop.app/Contents/MacOS/akronctl"

"$AKRONCTL" catalog
"$AKRONCTL" list
"$AKRONCTL" create --name "Windows 11 Lab" --os win11 --cpus 6 --ram 8 --disk 128 --tpm on --gpu auto3d
"$AKRONCTL" import "/Users/saimon/Parallels/Windows 11.pvm"
"$AKRONCTL" boot "Windows 11 Lab"
"$AKRONCTL" usb-list
"$AKRONCTL" snapshot create "Windows 11 Lab" "Clean Desktop"
"$AKRONCTL" resize "Windows 11 Lab" 256
"$AKRONCTL" update --check
"$AKRONCTL" guest-tools --rebuild   # rebuild akron-guest-tools.iso with the current agent
"$AKRONCTL" mcp-serve
```

---

## Build, Test & Packaging

### Requirements
- Apple Silicon Mac (`arm64`) running **macOS 14.0+**
- Xcode / CommandLineTools Swift **5.10+**
- Optional (for `QEMUHVFBackend` Windows 11, USB passthrough & TPM 2.0):
  ```bash
  brew install qemu swtpm
  ```

### Build, Test & DMG Installer
```bash
# Run all 22 unit & integration tests across 3 suites (AkronCore + MCP + Coherence + Converters + AutoUpdater)
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk swift test --disable-sandbox --enable-swift-testing

# Build & sign dist/Akron Desktop.app + akronctl
./Scripts/build_app.sh

# Build universal installer DMG + ZIP + SHA256SUMS.txt + appcast.xml & install to /Applications
./Scripts/package_dmg.sh 1.0.1

# Check or apply GitHub Releases OTA update via CLI
"/Applications/Akron Desktop.app/Contents/MacOS/akronctl" update --check
"/Applications/Akron Desktop.app/Contents/MacOS/akronctl" update --apply

# Create & publish GitHub Release (requires `gh auth login`)
./Scripts/publish_github_release.sh 1.0.1
```

---

## Comparison vs. Parallels Desktop & UTM

| Feature | Akron Desktop v1.0.1 | Parallels Desktop | UTM |
|---|---|---|---|
| **Native Apple `AVF` + QEMU `HVF` Hybrid** | Yes (1-click per-VM toggle) | Proprietary hypervisor | Separate QEMU / Apple modes |
| **Apple Metal `120 Hz` Zero-Copy Display** | Yes (`MTKView` + MSL shader) | Proprietary Metal | SPICE / Cocoa view |
| **3D GPU Acceleration (`Rutabaga` / `VirGL` / Metal)** | Yes (runtime probed) | DirectX 11 -> Metal | Limited VirGL/ANGLE |
| **TPM 2.0 (`swtpm`) for Windows 11 24H2** | Automatic per-VM daemon | Built-in virtual TPM | Manual swtpm config |
| **Native macOS Coherence Mode (`⌃⌘C`)** | Multi-HWND + DWM crop + Floating Dock | Coherence Mode | None |
| **Built-In MCP Server for AI Agents (`13` Tools)** | Native `akronctl mcp-serve` | None | None |
| **Multi-Format Importer (`.pvm`, `.vmdk`, `.vdi`, `.vhdx`, `.ova`)** | Pure-Swift streaming engine | `.pvm` + some converters | QEMU-img wrapper |
| **OTA Auto-Updater (`SHA-256` + Codesign)** | Native `AutoUpdateManager` | Built-in | Sparkle |
| **License & Source** | Open Source (MIT) | Paid Subscription | Open Source (Apache 2.0) |

---

<p align="center">
  Built with Swift, Metal, and Apple Silicon Virtualization by <strong>Akron Logic</strong>.
</p>
