import AppKit
import SwiftUI
import AkronCore

enum AkronBrand {
    static let emerald = Color(hex: "#10B981")
    static let emeraldBright = Color(hex: "#34D399")
    static let emeraldDeep = Color(hex: "#059669")
    static let obsidian = Color(hex: "#090F0C")
    static let carbonDark = Color(hex: "#0E1713")
    static let carbonSurface = Color(hex: "#13201B")

    // Semantic primary accent aliases backed by Emerald Green
    static let cyan = emeraldBright
    static let slateDark = obsidian
    static let slateMid = carbonSurface
    static let subtitleSlate = Color(hex: "#86A698")

    static func accentColor(hex: UInt32) -> Color {
        Color(hex: String(format: "#%06X", hex & 0xFFFFFF))
    }

    static func markNSImage() -> NSImage? {
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent("akron-mark-3d.png"),
           let img = NSImage(contentsOf: resURL) {
            return img
        }
        return nil
    }

    static func appIconNSImage() -> NSImage? {
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent("akron-desktop-icon-1024.png"),
           let img = NSImage(contentsOf: resURL) {
            return img
        }
        if let icnsURL = Bundle.main.resourceURL?.appendingPathComponent("AppIcon.icns"),
           let img = NSImage(contentsOf: icnsURL) {
            return img
        }
        return nil
    }
}

/// Reusable Glossy Emerald-Green Carbon-Fiber surface with diagonal micro-carbon weave,
/// top specular clearcoat highlight, and subtle emerald rim border.
struct CarbonFiberSurface<Content: View>: View {
    var cornerRadius: CGFloat = 14
    var glossPreset: CarbonGlossPreset = .balanced
    var accent: Color = AkronBrand.emerald
    var showEmeraldRim: Bool = true
    @ViewBuilder let content: () -> Content

    init(
        cornerRadius: CGFloat = 14,
        glossPreset: CarbonGlossPreset = .balanced,
        accent: Color = AkronBrand.emerald,
        showEmeraldRim: Bool = true,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.cornerRadius = cornerRadius
        self.glossPreset = glossPreset
        self.accent = accent
        self.showEmeraldRim = showEmeraldRim
        self.content = content
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let gm = glossPreset.glossMultiplier

        content()
            .background {
                ZStack {
                    LinearGradient(
                        colors: [
                            Color(hex: "#0D1612"),
                            AkronBrand.obsidian,
                            Color(hex: "#060B09")
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    // Diagonal micro-carbon weave
                    Canvas { ctx, size in
                        let step: CGFloat = 7
                        var x: CGFloat = 0
                        while x < size.width {
                            var y: CGFloat = 0
                            while y < size.height {
                                let odd = (Int(x / step) + Int(y / step)) % 2 == 0
                                let rect1 = CGRect(x: x, y: y, width: step * 0.5, height: step * 0.5)
                                let rect2 = CGRect(x: x + step * 0.5, y: y + step * 0.5, width: step * 0.5, height: step * 0.5)
                                ctx.fill(
                                    Path(rect1),
                                    with: .color(Color.white.opacity(odd ? 0.032 * gm : 0.014 * gm))
                                )
                                ctx.fill(
                                    Path(rect2),
                                    with: .color(accent.opacity(odd ? 0.022 * gm : 0.008))
                                )
                                y += step
                            }
                            x += step
                        }
                    }
                    .allowsHitTesting(false)

                    // Top clearcoat specular gloss sheen
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.09 * gm),
                            accent.opacity(0.05 * gm),
                            Color.clear
                        ],
                        startPoint: .top,
                        endPoint: UnitPoint(x: 0.5, y: 0.55)
                    )
                    .allowsHitTesting(false)
                }
                .clipShape(shape)
            }
            .overlay {
                if showEmeraldRim {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                AkronBrand.emeraldBright.opacity(0.45 * min(1.2, gm)),
                                accent.opacity(0.22),
                                Color.white.opacity(0.07)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
                }
            }
    }
}

struct CarbonFiberCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 14
    var glossPreset: CarbonGlossPreset = .balanced
    var accent: Color = AkronBrand.emerald

    func body(content: Content) -> some View {
        CarbonFiberSurface(cornerRadius: cornerRadius, glossPreset: glossPreset, accent: accent) {
            content
        }
    }
}

extension View {
    func carbonFiberCard(
        cornerRadius: CGFloat = 14,
        glossPreset: CarbonGlossPreset = .balanced,
        accent: Color = AkronBrand.emerald
    ) -> some View {
        modifier(CarbonFiberCardModifier(cornerRadius: cornerRadius, glossPreset: glossPreset, accent: accent))
    }
}

struct CircularRemainingRingView: View {
    let title: String
    let subtitle: String
    let remainingFraction: Double
    let valueLabel: String
    var accent: Color = AkronBrand.emeraldBright

    var body: some View {
        let clamped = min(1.0, max(0.0, remainingFraction))
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.09), lineWidth: 7)
                Circle()
                    .trim(from: 0, to: clamped)
                    .stroke(
                        AngularGradient(
                            colors: [AkronBrand.emeraldDeep, accent, AkronBrand.emeraldBright],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 7, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 1) {
                    Text("\(Int((clamped * 100).rounded()))%")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Free")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AkronBrand.subtitleSlate)
                }
            }
            .frame(width: 68, height: 68)

            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(valueLabel)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(accent)
                .lineLimit(1)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(AkronBrand.subtitleSlate)
                .lineLimit(1)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .carbonFiberCard(cornerRadius: 12)
    }
}

struct AkronBrandMarkView: View {
    var size: CGFloat = 38
    var withTile: Bool = true

    var body: some View {
        ZStack {
            if withTile {
                RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: "#14261E"), AkronBrand.obsidian, Color(hex: "#040806")],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RadialGradient(
                            colors: [AkronBrand.emerald.opacity(0.38), .clear],
                            center: UnitPoint(x: 0.54, y: 0.50),
                            startRadius: 0,
                            endRadius: size * 0.56
                        )
                        .clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                            .strokeBorder(AkronBrand.emeraldBright.opacity(0.42), lineWidth: max(1, size * 0.025))
                    )
                    .shadow(color: .black.opacity(0.32), radius: size * 0.08, y: size * 0.04)
            }

            if let nsImg = AkronBrand.markNSImage() {
                Image(nsImage: nsImg)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: withTile ? size * 0.74 : size, height: withTile ? size * 0.74 : size)
                    .shadow(color: .black.opacity(0.45), radius: size * 0.05, y: size * 0.02)
            } else {
                Image(systemName: "bolt.shield.fill")
                    .font(.system(size: size * 0.48, weight: .bold))
                    .foregroundStyle(AkronBrand.emeraldBright)
            }
        }
        .frame(width: size, height: size)
    }
}

struct AkronWordmarkLockupView: View {
    var markSize: CGFloat = 36
    var titleSize: CGFloat = 15
    var subtitle: String = "AKRON LOGIC"

    var body: some View {
        HStack(spacing: max(8, markSize * 0.26)) {
            AkronBrandMarkView(size: markSize, withTile: true)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 0) {
                    Text("AKRON")
                        .foregroundStyle(.primary)
                    Text("DESKTOP")
                        .foregroundStyle(AkronBrand.emeraldBright)
                }
                .font(.system(size: titleSize, weight: .heavy, design: .rounded))
                .tracking(0.8)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: max(8.5, titleSize * 0.42), weight: .semibold))
                        .tracking(max(1.2, titleSize * 0.14))
                        .foregroundStyle(AkronBrand.subtitleSlate)
                        .lineLimit(1)
                }
            }
        }
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: UInt64
        switch cleaned.count {
        case 6:
            (r, g, b) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b) = (16, 185, 129)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: 1.0
        )
    }
}

struct OSBadgeView: View {
    let osFamily: OSFamily
    var size: CGFloat = 42

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(Color(hex: osFamily.accentHex).gradient)
                .frame(width: size, height: size)
            Image(systemName: osFamily.iconName)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}

struct StatusPillView: View {
    let state: VMRuntimeState
    var isCoherence: Bool = false

    private var labelText: String {
        isCoherence ? "Coherence" : state.label
    }

    private var color: Color {
        if isCoherence { return AkronBrand.emeraldBright }
        switch state {
        case .running: return AkronBrand.emeraldBright
        case .paused, .suspended: return .orange
        case .installing, .starting, .pausing, .saving, .restoring, .stopping: return AkronBrand.emerald
        case .stopped: return .secondary
        case .error: return .red
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            if isCoherence {
                Image(systemName: "squares.leading.rectangle")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(color)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
            }
            Text(labelText)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color == .secondary ? .secondary : color)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(color.opacity(0.14), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(isCoherence ? AkronBrand.emeraldBright.opacity(0.4) : Color.clear, lineWidth: 0.75)
        )
    }
}

func formatByteCount(_ bytes: UInt64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: Int64(bytes))
}

struct CarbonSectionCard<Content: View>: View {
    let title: String?
    var accent: Color = AkronBrand.emeraldBright
    @ViewBuilder let content: () -> Content

    init(_ title: String? = nil, accent: Color = AkronBrand.emeraldBright, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.accent = accent
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(accent)
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(accent.opacity(0.20), lineWidth: 1)
        )
    }
}

enum ShortcutParser {
    static func parse(
        _ raw: String?,
        fallbackKey: KeyEquivalent,
        fallbackModifiers: EventModifiers
    ) -> (key: KeyEquivalent, modifiers: EventModifiers) {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return (fallbackKey, fallbackModifiers)
        }
        var mods: EventModifiers = []
        var remainder = ""
        for ch in raw {
            switch ch {
            case "⌘": mods.insert(.command)
            case "⌃": mods.insert(.control)
            case "⌥": mods.insert(.option)
            case "⇧": mods.insert(.shift)
            default: remainder.append(ch)
            }
        }
        let cleanKey = remainder.trimmingCharacters(in: .whitespaces).lowercased()
        guard let firstChar = cleanKey.first, !mods.isEmpty else {
            return (fallbackKey, fallbackModifiers)
        }
        return (KeyEquivalent(firstChar), mods)
    }
}
