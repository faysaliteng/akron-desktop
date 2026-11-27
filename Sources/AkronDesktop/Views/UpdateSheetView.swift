import AppKit
import SwiftUI
import AkronCore

/// Native OTA Software Update sheet rendered in Glossy Emerald-Green Carbon-Fiber.
struct UpdateSheetView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    private var accent: Color {
        AkronBrand.accentColor(hex: appState.preferences.accentThemeHex)
    }

    var body: some View {
        let updater = appState.autoUpdater
        return CarbonFiberSurface(
            cornerRadius: 16,
            glossPreset: appState.preferences.carbonGlossPreset,
            accent: accent
        ) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    AkronBrandMarkView(size: 52, withTile: true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Akron Desktop Software Update")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                        Text("Current Version: v\(updater.currentVersionString) (Apple Silicon arm64)")
                            .font(.caption)
                            .foregroundStyle(AkronBrand.emeraldBright)
                    }
                    Spacer()
                }

                Divider().overlay(Color.white.opacity(0.08))

                updateBody(updater: updater)

                HStack {
                    Text("Release Channel: github.com/\(appState.preferences.githubReleaseRepo)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(AkronBrand.subtitleSlate)
                    Spacer()
                }

                Divider().overlay(Color.white.opacity(0.08))

                footerButtons(updater: updater)
            }
            .padding(24)
        }
        .frame(width: 560)
        .preferredColorScheme(.dark)
        .onAppear {
            if case .idle = appState.autoUpdater.state {
                Task {
                    await appState.autoUpdater.checkForUpdates(repo: appState.preferences.githubReleaseRepo)
                    appState.preferences.lastUpdateCheckAt = Date()
                }
            }
        }
    }

    @ViewBuilder
    private func updateBody(updater: AutoUpdateManager) -> some View {
        switch updater.state {
        case .idle, .checking:
            HStack(spacing: 12) {
                ProgressView()
                    .tint(AkronBrand.emeraldBright)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Checking GitHub Releases & Appcast for updates...")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    Text("Verifying semantic version tags, SHA-256 digests, and macOS code signatures.")
                        .font(.caption)
                        .foregroundStyle(AkronBrand.subtitleSlate)
                }
            }
            .padding(.vertical, 12)

        case .upToDate(let current):
            CarbonSectionCard("Up to Date") {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title2)
                        .foregroundStyle(AkronBrand.emeraldBright)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Akron Desktop v\(current) is the latest version.")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("Checked GitHub Releases & local codesign integrity cleanly.")
                            .font(.caption)
                            .foregroundStyle(AkronBrand.subtitleSlate)
                    }
                }
            }

        case .updateAvailable(let info):
            CarbonSectionCard("New Release Available: \(info.tagName)") {
                Text(info.title)
                    .font(.headline)
                    .foregroundStyle(.white)
                ScrollView {
                    Text(info.notes.isEmpty ? "Performance, Metal GPU, Coherence Mode, and Guest Tools improvements." : info.notes)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                if let sha = info.expectedSHA256 {
                    Text("SHA-256: \(sha)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(AkronBrand.emeraldBright)
                        .lineLimit(1)
                }
            }

        case .downloading(let progress, let status):
            CarbonSectionCard("Downloading Update") {
                ProgressView(value: progress)
                    .tint(AkronBrand.emeraldBright)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(AkronBrand.subtitleSlate)
            }

        case .verifying:
            HStack(spacing: 12) {
                ProgressView()
                    .tint(AkronBrand.emeraldBright)
                Text("Verifying SHA-256 digest and Apple code signature...")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
            }
            .padding(.vertical, 12)

        case .readyToInstall(let stagedURL, let info):
            CarbonSectionCard("Verified & Ready to Install") {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.title2)
                        .foregroundStyle(AkronBrand.emeraldBright)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(info.title) verified (SHA-256 + codesign)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Text(stagedURL.lastPathComponent)
                            .font(.caption.monospaced())
                            .foregroundStyle(AkronBrand.subtitleSlate)
                    }
                }
            }

        case .error(let msg):
            CarbonSectionCard("Update Check Notice", accent: .orange) {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private func footerButtons(updater: AutoUpdateManager) -> some View {
        HStack {
            Button("Check Now") {
                Task {
                    await updater.checkForUpdates(repo: appState.preferences.githubReleaseRepo)
                    appState.preferences.lastUpdateCheckAt = Date()
                }
            }
            .controlSize(.regular)

            Spacer()

            Button("Close") {
                dismiss()
            }

            if case .updateAvailable(let info) = updater.state {
                Button("Download & Verify") {
                    Task { await updater.downloadAndStageUpdate(info) }
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
            } else if case .readyToInstall(let stagedURL, _) = updater.state {
                Button("Install & Relaunch") {
                    do {
                        try updater.installAndRelaunch(stagedAppURL: stagedURL)
                        NSApp.terminate(nil)
                    } catch {
                        updater.state = .error(error.localizedDescription)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(accent)
            }
        }
    }
}
