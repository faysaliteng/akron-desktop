import AppKit
import SwiftUI
import AkronCore

struct OSGalleryView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var selectedCategory: OSGalleryCategory = .all

    private var accent: Color {
        AkronBrand.accentColor(hex: appState.preferences.accentThemeHex)
    }

    private var filteredEntries: [OSCatalogEntry] {
        guard selectedCategory != .all else { return OSCatalog.entries }
        return OSCatalog.entries.filter { $0.category == selectedCategory }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("OS Image Library & 1-Click Express Install")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                    Text("Provision 14+ ARM64 operating systems cleanly into \(appState.store.effectiveImagesDirectory.path) with unattended seeds, swtpm TPM 2.0, and Akron Guest Tools.")
                        .font(.callout)
                        .foregroundStyle(AkronBrand.subtitleSlate)
                }

                // Category filter strip
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(OSGalleryCategory.allCases) { cat in
                            let selected = selectedCategory == cat
                            Button {
                                selectedCategory = cat
                            } label: {
                                Text(cat.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(selected ? .white : AkronBrand.subtitleSlate)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(
                                        selected ? accent.opacity(0.28) : Color.white.opacity(0.05),
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule().strokeBorder(selected ? AkronBrand.emeraldBright.opacity(0.65) : Color.white.opacity(0.08), lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 14)], spacing: 14) {
                    ForEach(filteredEntries) { entry in
                        catalogCard(entry)
                    }
                }

                Divider().overlay(Color.white.opacity(0.08))

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Downloaded & Local Images (\(appState.localImages.count))")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Spacer()
                        Button("Open Images Folder") {
                            NSWorkspace.shared.open(appState.store.effectiveImagesDirectory)
                        }
                        .buttonStyle(.link)
                        .foregroundStyle(AkronBrand.emeraldBright)
                        Button("Refresh") {
                            appState.reloadAll()
                        }
                    }

                    if appState.localImages.isEmpty {
                        Text("No ISO or disk images cached yet.")
                            .font(.callout)
                            .foregroundStyle(AkronBrand.subtitleSlate)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(appState.localImages) { img in
                            CarbonFiberSurface(cornerRadius: 10, glossPreset: appState.preferences.carbonGlossPreset, accent: accent) {
                                HStack {
                                    Image(systemName: "opticaldisc")
                                        .foregroundStyle(AkronBrand.emeraldBright)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(img.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.white)
                                        Text("\(formatByteCount(img.sizeBytes)) • \(img.url.path)")
                                            .font(.caption)
                                            .foregroundStyle(AkronBrand.subtitleSlate)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Menu("Create VM with Image") {
                                        ForEach(OSFamily.allCases) { family in
                                            Button(family.displayName) {
                                                appState.openQuickCreate(osFamily: family, isoPath: img.url.path)
                                            }
                                        }
                                    }
                                    Button("Reveal") {
                                        NSWorkspace.shared.activateFileViewerSelecting([img.url])
                                    }
                                }
                                .padding(12)
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
        .preferredColorScheme(.dark)
    }

    private func catalogCard(_ entry: OSCatalogEntry) -> some View {
        let localURL = entry.suggestedFilename.map { appState.store.effectiveImagesDirectory.appendingPathComponent($0) }
        let isDownloaded = localURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let activeDownload = appState.downloadManager.downloads[entry.id]
        let oneClickMsg = appState.oneClickStatus[entry.id]

        return CarbonFiberSurface(
            cornerRadius: 14,
            glossPreset: appState.preferences.carbonGlossPreset,
            accent: accent
        ) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    OSBadgeView(osFamily: entry.osFamily, size: 42)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(entry.versionLabel) • \(entry.architectureLabel)")
                            .font(.caption)
                            .foregroundStyle(AkronBrand.subtitleSlate)
                    }
                    Spacer()
                    if isDownloaded {
                        Text("Cached")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(AkronBrand.emerald.opacity(0.18), in: Capsule())
                            .foregroundStyle(AkronBrand.emeraldBright)
                    }
                }

                Text(entry.subtitle)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(2)

                if let oneClickMsg {
                    VStack(alignment: .leading, spacing: 4) {
                        if let dl = activeDownload, !dl.isFinished {
                            ProgressView(value: dl.progress).tint(AkronBrand.emeraldBright)
                            Text("\(oneClickMsg) (\(dl.statusText))")
                                .font(.caption2)
                                .foregroundStyle(AkronBrand.subtitleSlate)
                        } else {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small).tint(AkronBrand.emeraldBright)
                                Text(oneClickMsg)
                                    .font(.caption2)
                                    .foregroundStyle(AkronBrand.emeraldBright)
                            }
                        }
                    }
                } else if let dl = activeDownload, !dl.isFinished {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: dl.progress).tint(AkronBrand.emeraldBright)
                        HStack {
                            Text(dl.errorMessage ?? dl.statusText)
                                .font(.caption2)
                                .foregroundStyle(dl.errorMessage != nil ? .red : AkronBrand.subtitleSlate)
                            Spacer()
                            Button("Cancel") {
                                appState.downloadManager.cancelDownload(id: entry.id)
                            }
                            .controlSize(.mini)
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        if entry.isDirectDownload {
                            Button {
                                appState.oneClickInstall(entry: entry) { vmID in
                                    openWindow(id: "vm-console", value: vmID)
                                }
                            } label: {
                                Label("1-Click Install & Run", systemImage: "bolt.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(accent)
                            .controlSize(.small)
                        }

                        Button {
                            appState.openQuickCreate(osFamily: entry.osFamily, isoPath: isDownloaded ? localURL?.path : nil)
                        } label: {
                            Label("Customize...", systemImage: "slider.horizontal.3")
                        }
                        .controlSize(.small)

                        if let portal = entry.portalURL {
                            Button("Portal") {
                                appState.openExternalOrBuiltInURL(portal)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
            .padding(14)
        }
    }
}
