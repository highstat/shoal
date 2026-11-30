import AppKit
import SwiftUI

@main
struct ShoalApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store = Store.shared

    var body: some Scene {
        Window("Shoal", id: "main") {
            ContentView()
                .environment(store)
                .frame(minWidth: 940, minHeight: 540)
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
            }
            CommandMenu("Transfers") {
                Button(store.allPaused ? "Resume All" : "Pause All") {
                    store.allPaused ? store.resumeAll() : store.pauseAll()
                }
                .keyboardShortcut("p", modifiers: [.command, .option])
            }
        }

        Settings {
            SettingsView().environment(store)
        }

        MenuBarExtra {
            MenuBarView().environment(store)
        } label: {
            MenuBarLabel().environment(store)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { Store.shared.open(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        Store.shared.shutdown()
    }
}
