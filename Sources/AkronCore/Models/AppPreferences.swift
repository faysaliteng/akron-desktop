import Foundation

/// Logical workspace project grouping virtual machines and optional bundle directories.
public struct VMProject: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var folderPath: String?
    public var colorHex: String
    public var isPinned: Bool
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        folderPath: String? = nil,
        colorHex: String = "#10B981",
        isPinned: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.folderPath = folderPath
        self.colorHex = colorHex
        self.isPinned = isPinned
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = ((try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? nil) ?? UUID()
        self.name = ((try? c.decodeIfPresent(String.self, forKey: .name)) ?? nil) ?? "Workspace"
        self.folderPath = ((try? c.decodeIfPresent(String.self, forKey: .folderPath)) ?? nil)
        self.colorHex = ((try? c.decodeIfPresent(String.self, forKey: .colorHex)) ?? nil) ?? "#10B981"
        self.isPinned = ((try? c.decodeIfPresent(Bool.self, forKey: .isPinned)) ?? nil) ?? false
        self.createdAt = ((try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? nil) ?? Date()
    }
}

public enum CarbonGlossPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case subtle
    case balanced
    case ultra

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .subtle: return "Matte Carbon"
        case .balanced: return "Emerald Carbon (Balanced)"
        case .ultra: return "High-Gloss Clearcoat"
        }
    }

    public var glossMultiplier: Double {
        switch self {
        case .subtle: return 0.55
        case .balanced: return 1.0
        case .ultra: return 1.45
        }
    }
}

public enum CardDensityPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case compact
    case comfortable
    case spacious

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .compact: return "Compact"
        case .comfortable: return "Comfortable"
        case .spacious: return "Spacious"
        }
    }

    public var verticalPadding: Double {
        switch self {
        case .compact: return 10
        case .comfortable: return 14
        case .spacious: return 18
        }
    }
}

public enum FeedbackCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case bugReport = "Bug Report"
    case featureRequest = "Feature Request"
    case coherenceDisplay = "Coherence / Display Issue"
    case hypervisorIssue = "Hypervisor Issue"
    case generalFeedback = "General Feedback"

    public var id: String { rawValue }
}

/// Persistent application-wide settings stored at `~/Akron Desktop/preferences.json`.
public struct AppPreferences: Codable, Equatable, Sendable {
    public var defaultVMDirectory: String
    public var confirmBeforeForceOff: Bool
    public var autoSnapshotBeforeChanges: Bool
    public var coherenceHideTaskbar: Bool
    public var coherenceAutoEnterOnBoot: Bool
    public var showCoherenceOnboarding: Bool
    public var preventMacSleep: Bool
    public var keepInMenuBar: Bool
    public var enableCLIRemoteControl: Bool
    public var carbonGlossPreset: CarbonGlossPreset
    public var accentThemeHex: UInt32
    public var cardDensity: CardDensityPreset
    public var shortcutOverrides: [String: String]
    public var cpuGuardrailCores: Int
    public var ramGuardrailMB: Int
    public var diskGuardrailGB: Int
    public var useBuiltInBrowser: Bool
    public var isoDownloadDirectory: String
    public var urlMirrorRules: [String: String]
    public var projects: [VMProject]
    public var autoCheckForUpdates: Bool
    public var lastUpdateCheckAt: Date?
    public var githubReleaseRepo: String
    public var autoUpdateGuestTools: Bool

    public static var defaultShortcutOverrides: [String: String] {
        [
            "coherence": "⌃⌘C",
            "snapWindow": "⌘0",
            "screenshot": "⌘⇧S",
            "liveSnapshot": "⌘⌥S",
            "typeClipboard": "⌘⇧V",
            "telemetryHUD": "⌘⇧T"
        ]
    }

    public init(
        defaultVMDirectory: String = VMBundleStore.defaultRootDirectory.appendingPathComponent("VMs").path,
        confirmBeforeForceOff: Bool = true,
        autoSnapshotBeforeChanges: Bool = false,
        coherenceHideTaskbar: Bool = true,
        coherenceAutoEnterOnBoot: Bool = false,
        showCoherenceOnboarding: Bool = true,
        preventMacSleep: Bool = false,
        keepInMenuBar: Bool = true,
        enableCLIRemoteControl: Bool = true,
        carbonGlossPreset: CarbonGlossPreset = .balanced,
        accentThemeHex: UInt32 = 0x10B981,
        cardDensity: CardDensityPreset = .comfortable,
        shortcutOverrides: [String: String] = AppPreferences.defaultShortcutOverrides,
        cpuGuardrailCores: Int = max(4, ProcessInfo.processInfo.activeProcessorCount - 2),
        ramGuardrailMB: Int = max(4096, Int((ProcessInfo.processInfo.physicalMemory / (1024 * 1024)) * 75 / 100)),
        diskGuardrailGB: Int = 256,
        useBuiltInBrowser: Bool = false,
        isoDownloadDirectory: String = VMBundleStore.defaultRootDirectory.appendingPathComponent("Images").path,
        urlMirrorRules: [String: String] = [:],
        projects: [VMProject] = [
            VMProject(name: "Apple Silicon Lab", colorHex: "#10B981", isPinned: true)
        ],
        autoCheckForUpdates: Bool = true,
        lastUpdateCheckAt: Date? = nil,
        githubReleaseRepo: String = "faysaliteng/akron-desktop",
        autoUpdateGuestTools: Bool = true
    ) {
        self.defaultVMDirectory = defaultVMDirectory
        self.confirmBeforeForceOff = confirmBeforeForceOff
        self.autoSnapshotBeforeChanges = autoSnapshotBeforeChanges
        self.coherenceHideTaskbar = coherenceHideTaskbar
        self.coherenceAutoEnterOnBoot = coherenceAutoEnterOnBoot
        self.showCoherenceOnboarding = showCoherenceOnboarding
        self.preventMacSleep = preventMacSleep
        self.keepInMenuBar = keepInMenuBar
        self.enableCLIRemoteControl = enableCLIRemoteControl
        self.carbonGlossPreset = carbonGlossPreset
        self.accentThemeHex = accentThemeHex
        self.cardDensity = cardDensity
        self.shortcutOverrides = shortcutOverrides
        self.cpuGuardrailCores = cpuGuardrailCores
        self.ramGuardrailMB = ramGuardrailMB
        self.diskGuardrailGB = diskGuardrailGB
        self.useBuiltInBrowser = useBuiltInBrowser
        self.isoDownloadDirectory = isoDownloadDirectory
        self.urlMirrorRules = urlMirrorRules
        self.projects = projects
        self.autoCheckForUpdates = autoCheckForUpdates
        self.lastUpdateCheckAt = lastUpdateCheckAt
        self.githubReleaseRepo = githubReleaseRepo
        self.autoUpdateGuestTools = autoUpdateGuestTools
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = AppPreferences()
        self.defaultVMDirectory = ((try? c.decodeIfPresent(String.self, forKey: .defaultVMDirectory)) ?? nil) ?? def.defaultVMDirectory
        self.confirmBeforeForceOff = ((try? c.decodeIfPresent(Bool.self, forKey: .confirmBeforeForceOff)) ?? nil) ?? def.confirmBeforeForceOff
        self.autoSnapshotBeforeChanges = ((try? c.decodeIfPresent(Bool.self, forKey: .autoSnapshotBeforeChanges)) ?? nil) ?? def.autoSnapshotBeforeChanges
        self.coherenceHideTaskbar = ((try? c.decodeIfPresent(Bool.self, forKey: .coherenceHideTaskbar)) ?? nil) ?? def.coherenceHideTaskbar
        self.coherenceAutoEnterOnBoot = ((try? c.decodeIfPresent(Bool.self, forKey: .coherenceAutoEnterOnBoot)) ?? nil) ?? def.coherenceAutoEnterOnBoot
        self.showCoherenceOnboarding = ((try? c.decodeIfPresent(Bool.self, forKey: .showCoherenceOnboarding)) ?? nil) ?? def.showCoherenceOnboarding
        self.preventMacSleep = ((try? c.decodeIfPresent(Bool.self, forKey: .preventMacSleep)) ?? nil) ?? def.preventMacSleep
        self.keepInMenuBar = ((try? c.decodeIfPresent(Bool.self, forKey: .keepInMenuBar)) ?? nil) ?? def.keepInMenuBar
        self.enableCLIRemoteControl = ((try? c.decodeIfPresent(Bool.self, forKey: .enableCLIRemoteControl)) ?? nil) ?? def.enableCLIRemoteControl
        self.carbonGlossPreset = ((try? c.decodeIfPresent(CarbonGlossPreset.self, forKey: .carbonGlossPreset)) ?? nil) ?? def.carbonGlossPreset
        self.accentThemeHex = ((try? c.decodeIfPresent(UInt32.self, forKey: .accentThemeHex)) ?? nil) ?? def.accentThemeHex
        self.cardDensity = ((try? c.decodeIfPresent(CardDensityPreset.self, forKey: .cardDensity)) ?? nil) ?? def.cardDensity
        self.shortcutOverrides = ((try? c.decodeIfPresent([String: String].self, forKey: .shortcutOverrides)) ?? nil) ?? def.shortcutOverrides
        self.cpuGuardrailCores = ((try? c.decodeIfPresent(Int.self, forKey: .cpuGuardrailCores)) ?? nil) ?? def.cpuGuardrailCores
        self.ramGuardrailMB = ((try? c.decodeIfPresent(Int.self, forKey: .ramGuardrailMB)) ?? nil) ?? def.ramGuardrailMB
        self.diskGuardrailGB = ((try? c.decodeIfPresent(Int.self, forKey: .diskGuardrailGB)) ?? nil) ?? def.diskGuardrailGB
        self.useBuiltInBrowser = ((try? c.decodeIfPresent(Bool.self, forKey: .useBuiltInBrowser)) ?? nil) ?? def.useBuiltInBrowser
        self.isoDownloadDirectory = ((try? c.decodeIfPresent(String.self, forKey: .isoDownloadDirectory)) ?? nil) ?? def.isoDownloadDirectory
        self.urlMirrorRules = ((try? c.decodeIfPresent([String: String].self, forKey: .urlMirrorRules)) ?? nil) ?? def.urlMirrorRules
        self.projects = ((try? c.decodeIfPresent([VMProject].self, forKey: .projects)) ?? nil) ?? def.projects
        self.autoCheckForUpdates = ((try? c.decodeIfPresent(Bool.self, forKey: .autoCheckForUpdates)) ?? nil) ?? def.autoCheckForUpdates
        self.lastUpdateCheckAt = ((try? c.decodeIfPresent(Date.self, forKey: .lastUpdateCheckAt)) ?? nil)
        let decodedRepo = ((try? c.decodeIfPresent(String.self, forKey: .githubReleaseRepo)) ?? nil) ?? def.githubReleaseRepo
        self.githubReleaseRepo = (decodedRepo == "akronlogic/akron-desktop") ? "faysaliteng/akron-desktop" : decodedRepo
        self.autoUpdateGuestTools = ((try? c.decodeIfPresent(Bool.self, forKey: .autoUpdateGuestTools)) ?? nil) ?? def.autoUpdateGuestTools
    }

    public static func formatDuration(_ seconds: Double) -> String {
        let total = max(1, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        if mins > 0 {
            return "\(mins)m \(secs)s"
        }
        return "\(secs)s"
    }
}
