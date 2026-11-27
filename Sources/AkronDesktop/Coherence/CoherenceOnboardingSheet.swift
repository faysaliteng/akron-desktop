import SwiftUI
import AkronCore

/// Guided 2-step Parallels-inspired Coherence Mode onboarding modal styled in
/// Glossy Emerald-Green Carbon-Fiber.
struct CoherenceOnboardingSheet: View {
    @ObservedObject var appState: AppState
    var glossPreset: CarbonGlossPreset = .balanced
    var accent: Color = AkronBrand.emerald
    let onDismiss: () -> Void

    @State private var step: Int = 1

    var body: some View {
        CarbonFiberSurface(cornerRadius: 18, glossPreset: glossPreset, accent: accent) {
            VStack(spacing: 0) {
                HStack {
                    HStack(spacing: 8) {
                        AkronBrandMarkView(size: 26, withTile: true)
                        Text("AKRON COHERENCE")
                            .font(.caption.weight(.bold))
                            .tracking(1.6)
                            .foregroundStyle(AkronBrand.emeraldBright)
                    }
                    Spacer()
                    Text("Step \(step) of 2")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AkronBrand.subtitleSlate)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.06), in: Capsule())
                }
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 14)

                Group {
                    if step == 1 {
                        stepOneContent
                    } else {
                        stepTwoContent
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 20)

                Divider()
                    .overlay(Color.white.opacity(0.08))

                HStack(spacing: 12) {
                    Button {
                        appState.preferences.showCoherenceOnboarding.toggle()
                    } label: {
                        HStack(spacing: 8) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(!appState.preferences.showCoherenceOnboarding ? AkronBrand.emerald : Color.white.opacity(0.08))
                                    .frame(width: 16, height: 16)
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(!appState.preferences.showCoherenceOnboarding ? AkronBrand.emeraldBright : Color.white.opacity(0.35), lineWidth: 1.1)
                                    .frame(width: 16, height: 16)
                                if !appState.preferences.showCoherenceOnboarding {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            Text("Don't show again")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        .padding(.vertical, 4)
                        .padding(.trailing, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("coherence-dont-show-again")

                    Spacer()

                    if step == 2 {
                        Button("Back") {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                step = 1
                            }
                        }
                        .buttonStyle(.bordered)

                        Button("Got It") {
                            onDismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AkronBrand.emerald)
                    } else {
                        Button("Got It") {
                            onDismiss()
                        }
                        .buttonStyle(.bordered)

                        Button("Next") {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                step = 2
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AkronBrand.emerald)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
        }
        .frame(width: 560)
        .preferredColorScheme(.dark)
    }

    private var stepOneContent: some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.black.opacity(0.45))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(AkronBrand.emerald.opacity(0.28), lineWidth: 1)
                    )
                    .frame(height: 175)

                HStack(spacing: 14) {
                    // Simulated Mac window
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 4) {
                            Circle().fill(Color.red.opacity(0.85)).frame(width: 6, height: 6)
                            Circle().fill(Color.yellow.opacity(0.85)).frame(width: 6, height: 6)
                            Circle().fill(Color.green.opacity(0.85)).frame(width: 6, height: 6)
                            Spacer()
                            Text("macOS")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.10)).frame(height: 14)
                        RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.07)).frame(height: 44)
                    }
                    .padding(10)
                    .frame(width: 150, height: 108)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8))

                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(AkronBrand.emeraldBright)

                    // Simulated floating Coherence Windows app window
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 5) {
                            Image(systemName: "desktopcomputer")
                                .font(.system(size: 9))
                                .foregroundStyle(AkronBrand.emeraldBright)
                            Text("Windows 11 App")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                            Spacer()
                            Image(systemName: "xmark")
                                .font(.system(size: 7.5))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        RoundedRectangle(cornerRadius: 4).fill(AkronBrand.emerald.opacity(0.25)).frame(height: 14)
                        RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.08)).frame(height: 44)
                    }
                    .padding(10)
                    .frame(width: 162, height: 108)
                    .background(Color(hex: "#10231B"), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AkronBrand.emeraldBright.opacity(0.55), lineWidth: 1.2))
                }

                // Bottom-right shortcut badge
                HStack(spacing: 4) {
                    keyCap("⌃")
                    keyCap("⌘")
                    keyCap("C")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(12)
            }

            VStack(spacing: 6) {
                Text("Windows switched to Coherence")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)

                Text("To exit Coherence, click View › Exit Coherence (⌃⌘C) or use the Akron menu bar icon.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.78))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var stepTwoContent: some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.black.opacity(0.45))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(AkronBrand.emerald.opacity(0.28), lineWidth: 1)
                    )
                    .frame(height: 175)

                VStack(spacing: 14) {
                    HStack(spacing: 12) {
                        menuPill("Guest Apps", icon: "square.grid.3x3.fill")
                        menuPill("File Explorer", icon: "folder.fill")
                        menuPill("Microsoft Edge", icon: "globe")
                    }
                    HStack(spacing: 10) {
                        dockChip(icon: "folder.fill", title: "Explorer")
                        dockChip(icon: "globe", title: "Edge")
                        dockChip(icon: "doc.text.fill", title: "Notepad")
                        dockChip(icon: "terminal.fill", title: "PowerShell")
                        dockChip(icon: "waveform.path.ecg", title: "Tasks")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(hex: "#0D1A14"), in: Capsule())
                    .overlay(Capsule().strokeBorder(AkronBrand.emeraldBright.opacity(0.42), lineWidth: 1))
                }
            }

            VStack(spacing: 6) {
                Text("Launch Windows apps directly from your Mac menu bar & Dock")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Text("Open File Explorer, Edge, Notepad, PowerShell, Task Manager, or custom Run commands straight from the macOS menu bar or floating Coherence Dock.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.78))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func keyCap(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Color(hex: "#162920"), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AkronBrand.emeraldBright.opacity(0.45), lineWidth: 0.8))
    }

    private func menuPill(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(AkronBrand.emerald.opacity(0.22), in: Capsule())
            .overlay(Capsule().strokeBorder(AkronBrand.emeraldBright.opacity(0.35), lineWidth: 0.8))
    }

    private func dockChip(icon: String, title: String) -> some View {
        VStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AkronBrand.emeraldBright)
            Text(title)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
        }
        .frame(width: 48)
    }
}
