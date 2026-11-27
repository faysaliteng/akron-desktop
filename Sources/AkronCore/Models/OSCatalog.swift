import Foundation

public enum OSGalleryCategory: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case windows = "Windows"
    case securityPentest = "Security & Pentest"
    case linuxDesktop = "Linux Desktop"
    case enterpriseCloud = "Enterprise & Cloud"
    case macOSAndBSD = "macOS & BSD"

    public var id: String { rawValue }
}

/// Curated catalog entry describing an official ARM64 operating system image.
public struct OSCatalogEntry: Identifiable, Equatable, Sendable {
    public var id: String { osFamily.rawValue }
    public var osFamily: OSFamily
    public var category: OSGalleryCategory
    public var title: String
    public var subtitle: String
    public var versionLabel: String
    public var architectureLabel: String
    public var downloadURL: URL?
    public var mirrorDirectoryURL: URL?
    public var filenamePattern: String?
    public var portalURL: URL?
    public var isDirectDownload: Bool
    public var isPreinstalledDisk: Bool
    public var supportsUnattendedInstall: Bool
    public var suggestedFilename: String?
    public var companionDriversURL: URL?
    public var companionDriversFilename: String?
    public var installNotes: [String]

    public init(
        osFamily: OSFamily,
        category: OSGalleryCategory = .enterpriseCloud,
        title: String,
        subtitle: String,
        versionLabel: String,
        architectureLabel: String = "ARM64 (aarch64)",
        downloadURL: URL? = nil,
        mirrorDirectoryURL: URL? = nil,
        filenamePattern: String? = nil,
        portalURL: URL? = nil,
        isDirectDownload: Bool,
        isPreinstalledDisk: Bool = false,
        supportsUnattendedInstall: Bool = false,
        suggestedFilename: String? = nil,
        companionDriversURL: URL? = nil,
        companionDriversFilename: String? = nil,
        installNotes: [String]
    ) {
        self.osFamily = osFamily
        self.category = category
        self.title = title
        self.subtitle = subtitle
        self.versionLabel = versionLabel
        self.architectureLabel = architectureLabel
        self.downloadURL = downloadURL
        self.mirrorDirectoryURL = mirrorDirectoryURL
        self.filenamePattern = filenamePattern
        self.portalURL = portalURL
        self.isDirectDownload = isDirectDownload
        self.isPreinstalledDisk = isPreinstalledDisk
        self.supportsUnattendedInstall = supportsUnattendedInstall
        self.suggestedFilename = suggestedFilename
        self.companionDriversURL = companionDriversURL
        self.companionDriversFilename = companionDriversFilename
        self.installNotes = installNotes
    }
}

/// Official ARM64 OS profiles and verified download metadata supported by Akron Desktop.
public enum OSCatalog {
    public static let entries: [OSCatalogEntry] = [
        OSCatalogEntry(
            osFamily: .windows11,
            category: .windows,
            title: "Windows 11 Pro/Home 24H2",
            subtitle: "1-Click Unattended + swtpm TPM 2.0 + VirtIO Drivers + Coherence + MCP Agent",
            versionLabel: "24H2 ARM64",
            downloadURL: URL(string: "https://go.microsoft.com/fwlink/?linkid=2289032"),
            portalURL: URL(string: "https://www.microsoft.com/en-us/software-download/windows11arm64"),
            isDirectDownload: true,
            isPreinstalledDisk: false,
            supportsUnattendedInstall: true,
            suggestedFilename: "Win11_ARM64.iso",
            companionDriversURL: URL(string: "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-guest-tools.exe"),
            companionDriversFilename: "virtio-win-guest-tools.exe",
            installNotes: [
                "1-Click Install downloads Microsoft's official Windows 11 24H2 ARM64 ISO, clones a no-prompt EFI bootable copy via APFS CoW, and attaches Autounattend.xml.",
                "Includes hardware TPM 2.0 (`swtpm socket --tpm2`) alongside LabConfig bypasses, offline OOBE local account ('akron' / 'akron'), and signed ARM64 VirtIO drivers.",
                "Akron Guest Tools v2.0.0 enables VirtIO-GPU Metal acceleration, Coherence multi-window streaming, RemoteFX H.264 60fps RDP, and MCP command execution."
            ]
        ),
        OSCatalogEntry(
            osFamily: .windowsServer2025,
            category: .windows,
            title: "Windows Server 2025",
            subtitle: "Enterprise ARM64 server with NVMe, swtpm TPM 2.0, VirtIO & RemoteFX RDP",
            versionLabel: "2025 ARM64",
            downloadURL: URL(string: "https://go.microsoft.com/fwlink/?linkid=2293312"),
            portalURL: URL(string: "https://www.microsoft.com/en-us/evalcenter/evaluate-windows-server-2025"),
            isDirectDownload: true,
            isPreinstalledDisk: false,
            supportsUnattendedInstall: true,
            suggestedFilename: "WinServer2025_ARM64.iso",
            companionDriversURL: URL(string: "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-guest-tools.exe"),
            companionDriversFilename: "virtio-win-guest-tools.exe",
            installNotes: [
                "Configured with NVMe primary storage, swtpm TPM 2.0, and signed ARM64 VirtIO networking/display drivers.",
                "Attach Akron Guest Tools (`AKRONTOOLS`) for Coherence Mode and High-FPS Native RDP."
            ]
        ),
        OSCatalogEntry(
            osFamily: .kaliLinux,
            category: .securityPentest,
            title: "Kali Linux 2026 ARM64",
            subtitle: "Offensive Security workstation with Rosetta 2 x86_64 & USB Wi-Fi/SDR passthrough",
            versionLabel: "2026.3 ARM64",
            downloadURL: URL(string: "https://cdimage.kali.org/kali-images/current/kali-linux-2026.3-installer-arm64.iso"),
            mirrorDirectoryURL: URL(string: "https://cdimage.kali.org/kali-images/current/"),
            filenamePattern: #"kali-linux-[0-9.a-z]+-installer-arm64\.iso"#,
            portalURL: URL(string: "https://www.kali.org/get-kali/#kali-installer-images"),
            isDirectDownload: true,
            suggestedFilename: "kali-linux-arm64-installer.iso",
            installNotes: [
                "Supports full XFCE/GNOME desktop installation on Apple Silicon via VirtIO-GPU and 3D Mesa drivers.",
                "Use USB 3.0 passthrough (`usb-host`) in Console or Settings to attach real Wi-Fi adapters, SDRs, or YubiKeys directly to Kali.",
                "1-Click 'Install Linux Guest Tools, 3D Mesa & Rosetta 2' enables native-speed x86_64 pentest binaries."
            ]
        ),
        OSCatalogEntry(
            osFamily: .ubuntuCloud,
            category: .enterpriseCloud,
            title: "Ubuntu 24.04 LTS Instant",
            subtitle: "Pre-installed ARM64 QCOW2 cloud disk + cloud-init (boots directly in <10s)",
            versionLabel: "24.04 Noble",
            downloadURL: URL(string: "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img"),
            portalURL: URL(string: "https://cloud-images.ubuntu.com/noble/current/"),
            isDirectDownload: true,
            isPreinstalledDisk: true,
            supportsUnattendedInstall: true,
            suggestedFilename: "ubuntu-24.04-cloudimg-arm64.img",
            installNotes: [
                "Fastest Linux experience: downloads Ubuntu's pre-installed QCOW2 disk, converts it natively in Swift to a 32 GB sparse RAW disk, and attaches a cidata cloud-init ISO.",
                "Default credentials: user `akron`, password `akron` (passwordless sudo enabled)."
            ]
        ),
        OSCatalogEntry(
            osFamily: .ubuntuDesktop,
            category: .linuxDesktop,
            title: "Ubuntu Desktop 24.04 / 25.04",
            subtitle: "Full ARM64 GNOME Desktop Live ISO with VirtIO-GPU & Wayland/X11",
            versionLabel: "Desktop ARM64",
            downloadURL: URL(string: "https://cdimage.ubuntu.com/noble/daily-live/current/noble-desktop-arm64.iso"),
            mirrorDirectoryURL: URL(string: "https://cdimage.ubuntu.com/noble/daily-live/current/"),
            filenamePattern: #"noble-desktop-arm64\.iso"#,
            portalURL: URL(string: "https://ubuntu.com/download/desktop"),
            isDirectDownload: true,
            suggestedFilename: "ubuntu-desktop-arm64.iso",
            installNotes: [
                "Full Ubuntu Desktop graphical environment for Apple Silicon.",
                "Run Akron Linux Guest Tools after installation for SPICE clipboard sync, Mesa 3D, VirtioFS shares, and Coherence/MCP support."
            ]
        ),
        OSCatalogEntry(
            osFamily: .ubuntu,
            category: .enterpriseCloud,
            title: "Ubuntu Server 24.04.5 LTS",
            subtitle: "Official Ubuntu ARM64 Live Server ISO with Rosetta 2 x86_64 support",
            versionLabel: "24.04.5 LTS",
            downloadURL: URL(string: "https://cdimage.ubuntu.com/releases/24.04/release/ubuntu-24.04.5-live-server-arm64.iso"),
            mirrorDirectoryURL: URL(string: "https://cdimage.ubuntu.com/releases/24.04/release/"),
            filenamePattern: #"ubuntu-24\.04\.[0-9]+-live-server-arm64\.iso"#,
            portalURL: URL(string: "https://ubuntu.com/download/server/arm"),
            isDirectDownload: true,
            suggestedFilename: "ubuntu-24.04.5-live-server-arm64.iso",
            installNotes: [
                "Boots cleanly via EFI + VirtIO block, VirtIO-GPU display, and NAT networking.",
                "Mount host shared folders inside Linux with: `sudo mount -t virtiofs akron-share /mnt/shared`."
            ]
        ),
        OSCatalogEntry(
            osFamily: .debian,
            category: .enterpriseCloud,
            title: "Debian 13 \"Trixie\"",
            subtitle: "Universal ARM64 Linux distribution with minimal netinst installer",
            versionLabel: "13 Trixie",
            downloadURL: URL(string: "https://cdimage.debian.org/debian-cd/current/arm64/iso-cd/debian-13.8.0-arm64-netinst.iso"),
            mirrorDirectoryURL: URL(string: "https://cdimage.debian.org/debian-cd/current/arm64/iso-cd/"),
            filenamePattern: #"debian-[0-9.]+-arm64-netinst\.iso"#,
            portalURL: URL(string: "https://cdimage.debian.org/debian-cd/current/arm64/iso-cd/"),
            isDirectDownload: true,
            suggestedFilename: "debian-arm64-netinst.iso",
            installNotes: [
                "Official Debian ARM64 network installer ISO.",
                "Mount Akron Linux Guest Tools to auto-install `qemu-guest-agent`, `spice-vdagent`, and Rosetta `binfmt_misc`."
            ]
        ),
        OSCatalogEntry(
            osFamily: .fedora,
            category: .linuxDesktop,
            title: "Fedora Workstation 45",
            subtitle: "Cutting-edge GNOME 48 Linux desktop for aarch64 with Wayland & PipeWire",
            versionLabel: "Fedora 45",
            downloadURL: URL(string: "https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Workstation/aarch64/iso/Fedora-Workstation-Live-45-1.4.aarch64.iso"),
            mirrorDirectoryURL: URL(string: "https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Workstation/aarch64/iso/"),
            filenamePattern: #"Fedora-Workstation-Live-[0-9.-]+\.aarch64\.iso"#,
            portalURL: URL(string: "https://fedoraproject.org/workstation/download"),
            isDirectDownload: true,
            suggestedFilename: "Fedora-Workstation-Live-aarch64.iso",
            installNotes: [
                "Full GNOME desktop live environment with built-in VirtIO-GPU, VirtioFS, and SPICE vdagent support."
            ]
        ),
        OSCatalogEntry(
            osFamily: .archLinux,
            category: .linuxDesktop,
            title: "Arch Linux ARM (aarch64)",
            subtitle: "Official Archboot ARM64 rolling-release installer ISO",
            versionLabel: "Rolling aarch64",
            downloadURL: URL(string: "https://release.archboot.com/aarch64/latest/iso/archboot-2026.03-01-aarch64.iso"),
            mirrorDirectoryURL: URL(string: "https://release.archboot.com/aarch64/latest/iso/"),
            filenamePattern: #"archboot-[0-9.-]+-aarch64.*\.iso"#,
            portalURL: URL(string: "https://archlinuxarm.org"),
            isDirectDownload: true,
            suggestedFilename: "archlinux-arm64.iso",
            installNotes: [
                "Boots into the official Archboot UEFI aarch64 environment for guided or scripted Arch Linux ARM installation."
            ]
        ),
        OSCatalogEntry(
            osFamily: .rockyLinux,
            category: .enterpriseCloud,
            title: "Rocky Linux 9.5 (ARM64)",
            subtitle: "RHEL-compatible enterprise Linux server & container workstation",
            versionLabel: "9.5 aarch64",
            downloadURL: URL(string: "https://download.rockylinux.org/pub/rocky/9/isos/aarch64/Rocky-9-latest-aarch64-minimal.iso"),
            mirrorDirectoryURL: URL(string: "https://download.rockylinux.org/pub/rocky/9/isos/aarch64/"),
            filenamePattern: #"Rocky-[0-9.]+-aarch64-minimal\.iso"#,
            portalURL: URL(string: "https://rockylinux.org/download"),
            isDirectDownload: true,
            suggestedFilename: "Rocky-9-aarch64-minimal.iso",
            installNotes: [
                "Binary-compatible RHEL 9 enterprise OS with VirtIO block, NVMe, and VirtIO-GPU kernel support."
            ]
        ),
        OSCatalogEntry(
            osFamily: .almaLinux,
            category: .enterpriseCloud,
            title: "AlmaLinux 9.5 (ARM64)",
            subtitle: "1:1 RHEL-compatible community-owned enterprise Linux",
            versionLabel: "9.5 aarch64",
            downloadURL: URL(string: "https://repo.almalinux.org/almalinux/9/isos/aarch64/AlmaLinux-9-latest-aarch64-minimal.iso"),
            mirrorDirectoryURL: URL(string: "https://repo.almalinux.org/almalinux/9/isos/aarch64/"),
            filenamePattern: #"AlmaLinux-[0-9.]+-aarch64-minimal\.iso"#,
            portalURL: URL(string: "https://almalinux.org/get-almalinux/"),
            isDirectDownload: true,
            suggestedFilename: "AlmaLinux-9-aarch64-minimal.iso",
            installNotes: [
                "Official AlmaLinux 9 ARM64 minimal installer with `dnf` support in Akron Linux Guest Tools."
            ]
        ),
        OSCatalogEntry(
            osFamily: .openSUSE,
            category: .linuxDesktop,
            title: "openSUSE Tumbleweed",
            subtitle: "Rolling-release ARM64 desktop & workstation with YaST & Btrfs snapshots",
            versionLabel: "Tumbleweed aarch64",
            downloadURL: URL(string: "https://download.opensuse.org/ports/aarch64/tumbleweed/iso/openSUSE-Tumbleweed-DVD-aarch64-Current.iso"),
            mirrorDirectoryURL: URL(string: "https://download.opensuse.org/ports/aarch64/tumbleweed/iso/"),
            filenamePattern: #"openSUSE-Tumbleweed-(DVD|NET)-aarch64-.*\.iso"#,
            portalURL: URL(string: "https://get.opensuse.org/tumbleweed/"),
            isDirectDownload: true,
            suggestedFilename: "openSUSE-Tumbleweed-aarch64.iso",
            installNotes: [
                "Full KDE/GNOME/XFCE desktop selector during UEFI installation."
            ]
        ),
        OSCatalogEntry(
            osFamily: .freeBSD,
            category: .macOSAndBSD,
            title: "FreeBSD 14.2-RELEASE",
            subtitle: "Production ARM64 Unix operating system with ZFS & DTrace on UEFI/NVMe",
            versionLabel: "14.2-RELEASE",
            downloadURL: URL(string: "https://download.freebsd.org/releases/arm64/aarch64/ISO-IMAGES/14.2/FreeBSD-14.2-RELEASE-arm64-aarch64-disc1.iso"),
            mirrorDirectoryURL: URL(string: "https://download.freebsd.org/releases/arm64/aarch64/ISO-IMAGES/14.2/"),
            filenamePattern: #"FreeBSD-[0-9.]+-RELEASE-arm64-aarch64-disc1\.iso"#,
            portalURL: URL(string: "https://www.freebsd.org/where/"),
            isDirectDownload: true,
            suggestedFilename: "FreeBSD-14.2-RELEASE-arm64-disc1.iso",
            installNotes: [
                "Boots natively via QEMU HVF UEFI firmware with NVMe storage and VirtIO networking."
            ]
        ),
        OSCatalogEntry(
            osFamily: .alpine,
            category: .enterpriseCloud,
            title: "Alpine Linux 3.21",
            subtitle: "Ultra-light ~75 MB ARM64 Linux ISO ideal for containers & rapid dev",
            versionLabel: "3.21.3 aarch64",
            downloadURL: URL(string: "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/alpine-virt-3.21.3-aarch64.iso"),
            mirrorDirectoryURL: URL(string: "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/"),
            filenamePattern: #"alpine-virt-[0-9.]+-aarch64\.iso"#,
            portalURL: URL(string: "https://alpinelinux.org/downloads/"),
            isDirectDownload: true,
            suggestedFilename: "alpine-virt-3.21.3-aarch64.iso",
            installNotes: [
                "Downloads in seconds and boots directly to a live root shell (`root`, no password).",
                "Run `setup-alpine` inside the console to install to the VirtIO virtual disk."
            ]
        ),
        OSCatalogEntry(
            osFamily: .macOS,
            category: .macOSAndBSD,
            title: "macOS Sequoia / Tahoe",
            subtitle: "Native Apple Silicon macOS guest via Apple Virtualization & Metal IPSW",
            versionLabel: "Latest IPSW",
            architectureLabel: "ARM64 (Apple Silicon)",
            downloadURL: nil,
            portalURL: nil,
            isDirectDownload: true,
            suggestedFilename: "UniversalMac_Restore.ipsw",
            installNotes: [
                "1-Click Install queries Apple's servers via `VZMacOSRestoreImage.fetchLatestSupported`, downloads the signed IPSW, and provisions the VM with `VZMacOSInstaller`."
            ]
        ),
        OSCatalogEntry(
            osFamily: .customLinux,
            category: .linuxDesktop,
            title: "Custom Linux ARM64",
            subtitle: "Bring your own aarch64 Linux ISO or multi-provider disk image",
            versionLabel: "Custom ISO/Disk",
            downloadURL: nil,
            portalURL: nil,
            isDirectDownload: false,
            suggestedFilename: nil,
            installNotes: [
                "Attach any UEFI-bootable ARM64 Linux `.iso` or import `.img`/`.raw`/`.qcow2`/`.vmdk`/`.vdi`/`.vhdx`."
            ]
        ),
        OSCatalogEntry(
            osFamily: .customOther,
            category: .macOSAndBSD,
            title: "Custom ARM64 OS",
            subtitle: "Generic UEFI ARM64 machine (BSD, Windows, or custom disk)",
            versionLabel: "Custom",
            downloadURL: nil,
            portalURL: nil,
            isDirectDownload: false,
            suggestedFilename: nil,
            installNotes: [
                "Uses generic UEFI platform configuration with selectable NVMe, VirtIO, or SATA storage bus."
            ]
        )
    ]

    public static func entry(for family: OSFamily) -> OSCatalogEntry {
        entries.first(where: { $0.osFamily == family }) ?? entries.last!
    }
}
