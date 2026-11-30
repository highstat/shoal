import AppKit
import Observation
import UserNotifications

@MainActor @Observable
final class DownloadNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = DownloadNotifications()
    private static let preference = "notifyCompletedDownloads"
    var enabled = UserDefaults.standard.object(forKey: preference) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.preference)
            if enabled { prepared = false; prepare() }
        }
    }
    private(set) var denied = false
    private(set) var deliveryError: String?
    @ObservationIgnored private var permission: Task<Void, Never>?
    @ObservationIgnored private var prepared = false

    func prepare() {
        guard enabled, !prepared else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["SHOAL_TEST_ROOT"] != nil { return }
        #endif
        prepared = true
        permission = Task {
            do {
                let center = UNUserNotificationCenter.current()
                let status = await center.notificationSettings().authorizationStatus
                if status == .notDetermined {
                    let allowed = try await center.requestAuthorization(options: [.alert, .sound])
                    denied = !allowed
                    return
                }
                denied = status == .denied
            } catch {
                deliveryError = error.localizedDescription
            }
        }
    }

    func refreshSettings() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        denied = status == .denied
        if status == .authorized || status == .provisional { deliveryError = nil }
    }

    func finished(_ transfer: TransferSnapshot) {
        guard enabled else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["SHOAL_TEST_ROOT"] != nil { return }
        #endif
        prepare()
        Task {
            await permission?.value
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            denied = status == .denied
            guard enabled, status == .authorized || status == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Download complete")
            content.body = transfer.name
            content.sound = .default
            content.threadIdentifier = "downloads"
            do {
                try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            } catch {
                deliveryError = error.localizedDescription
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
