import AppKit
import SwiftUI
import UserNotifications

@main
struct ShoalApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store = Store.shared
    @AppStorage(AppUpdates.enabledKey) private var appUpdates = false

    var body: some Scene {
        Window("Shoal", id: "main") {
            ContentView()
                .environment(store)
                .tint(ShoalPalette.control)
                .frame(minWidth: 940, minHeight: 560)
        }
        .defaultSize(width: 1240, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Torrent…") { store.showAdd = true }
                    .keyboardShortcut("o")
                Button("Add Magnet Link from Clipboard") {
                    if let s = NSPasteboard.general.string(forType: .string), s.lowercased().hasPrefix("magnet:") {
                        store.add(magnet: s)
                    } else {
                        store.showAdd = true
                    }
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
                Button("Import from Transmission…") { store.showTransmissionImport = true }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("Feeds…") { Feeds.shared.showWindow = true }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                if appUpdates {
                    Button("App Updates…") { AppUpdates.shared.showWindow = true }
                        .keyboardShortcut("u", modifiers: [.command, .shift])
                }
                Button("Check a File with VirusTotal…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = false
                    panel.treatsFilePackagesAsDirectories = false
                    if panel.runModal() == .OK, let url = panel.url {
                        // For an app, check its main executable.
                        store.virusTotalFile = Bundle(url: url)?.executableURL ?? url
                    }
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            }
            CommandMenu("Transfers") {
                Button("Details") { store.showDetails.toggle() }
                    .keyboardShortcut("i")
                    .disabled(store.selection == nil && !store.showDetails)

                Button(store.allPaused ? "Resume All" : "Pause All") {
                    store.allPaused ? store.resumeAll() : store.pauseAll()
                }
                .keyboardShortcut("p", modifiers: [.command, .option])
            }
        }

        Settings {
            SettingsView().environment(store)
                .tint(ShoalPalette.control)
        }

        MenuBarExtra {
            MenuBarView().environment(store)
                .tint(ShoalPalette.control)
        } label: {
            MenuBarLabel().environment(store)
                .tint(ShoalPalette.control)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = DownloadNotifications.shared
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { Store.shared.open(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        Store.shared.shutdown()
    }
}
