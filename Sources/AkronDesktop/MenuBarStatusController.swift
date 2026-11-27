import AppKit
import SwiftUI
import AkronCore

/// AppKit menu bar status controller replacing SwiftUI `MenuBarExtra` to avoid
/// macOS 26 `AppGraph.sceneList` layout recursion while providing full live VM controls.
@MainActor
final class MenuBarStatusController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private weak var appState: AppState?
    private var actionClosures: [Int: () -> Void] = [:]
    private var nextTag = 100

    func attach(appState: AppState) {
        self.appState = appState
        setVisible(appState.preferences.keepInMenuBar)
    }

    func setVisible(_ visible: Bool) {
        if visible {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                if let button = item.button {
                    button.image = NSImage(
                        systemSymbolName: "bolt.shield.fill",
                        accessibilityDescription: "Akron Desktop"
                    )
                    button.image?.isTemplate = true
                }
                let menu = NSMenu()
                menu.delegate = self
                item.menu = menu
                statusItem = item
            }
        } else if let existing = statusItem {
            NSStatusBar.system.removeStatusItem(existing)
            statusItem = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        actionClosures.removeAll()
        nextTag = 100

        guard let appState else { return }

        let header = NSMenuItem(title: "Akron Desktop", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        for record in appState.vms {
            let ctrl = appState.controller(for: record)
            let isCoherence = appState.coherenceManager.isCoherenceActive(for: record.id)
            let statusText = isCoherence ? "Coherence" : ctrl.runtimeState.label

            let vmItem = NSMenuItem(title: "\(record.config.name) — \(statusText)", action: nil, keyEquivalent: "")
            let sub = NSMenu()

            if ctrl.runtimeState == .running {
                sub.addItem(makeActionItem(isCoherence ? "Exit Coherence (⌃⌘C)" : "Enter Coherence (⌃⌘C)") {
                    appState.toggleCoherence(for: record.id)
                })

                if record.config.osFamily == .windows11 {
                    let appsItem = NSMenuItem(title: "Launch Windows App", action: nil, keyEquivalent: "")
                    let appsSub = NSMenu()
                    for preset in GuestAppPreset.allCases {
                        appsSub.addItem(makeActionItem(preset.title) {
                            appState.coherenceManager.launchGuestApp(preset, on: ctrl)
                        })
                    }
                    appsItem.submenu = appsSub
                    sub.addItem(appsItem)
                }

                sub.addItem(.separator())
                sub.addItem(makeActionItem("Pause") {
                    ctrl.pause()
                })
                sub.addItem(makeActionItem("Suspend State to Disk") {
                    ctrl.suspend()
                })
                sub.addItem(makeActionItem("Restart Guest") {
                    ctrl.restartGuest()
                })
                sub.addItem(makeActionItem("Shut Down") {
                    ctrl.requestGracefulStop()
                })
                sub.addItem(makeActionItem("Force Power Off") {
                    ctrl.forceStop()
                })
            } else if ctrl.runtimeState.isActive {
                if ctrl.runtimeState == .paused {
                    sub.addItem(makeActionItem("Resume") {
                        ctrl.resume()
                    })
                    sub.addItem(makeActionItem("Shut Down") {
                        ctrl.requestGracefulStop()
                    })
                }
                sub.addItem(makeActionItem("Force Power Off") {
                    ctrl.forceStop()
                })
            } else {
                let startTitle = (ctrl.runtimeState == .suspended || ctrl.runtimeState == .paused) ? "Resume" : "Start"
                sub.addItem(makeActionItem(startTitle) {
                    if ctrl.runtimeState == .paused {
                        ctrl.resume()
                    } else {
                        ctrl.start()
                    }
                })
            }

            vmItem.submenu = sub
            menu.addItem(vmItem)
        }

        menu.addItem(.separator())
        menu.addItem(makeActionItem("Check for Updates...") {
            NSApp.activate(ignoringOtherApps: true)
            appState.showUpdateSheet = true
            Task { await appState.autoUpdater.checkForUpdates(repo: appState.preferences.githubReleaseRepo) }
        })
        menu.addItem(makeActionItem("Coherence Guide...") {
            appState.coherenceManager.presentOnboardingGuide(appState: appState)
        })
        menu.addItem(makeActionItem("Settings... (⌘,)") {
            NSApp.activate(ignoringOtherApps: true)
            appState.openAppSettings(tab: .general)
        })
        menu.addItem(.separator())
        menu.addItem(makeActionItem("Quit Akron Desktop") {
            NSApp.terminate(nil)
        })
    }

    private func makeActionItem(_ title: String, action: @escaping () -> Void) -> NSMenuItem {
        let tag = nextTag
        nextTag += 1
        actionClosures[tag] = action
        let item = NSMenuItem(title: title, action: #selector(handleMenuAction(_:)), keyEquivalent: "")
        item.target = self
        item.tag = tag
        return item
    }

    @objc private func handleMenuAction(_ sender: NSMenuItem) {
        actionClosures[sender.tag]?()
    }
}
