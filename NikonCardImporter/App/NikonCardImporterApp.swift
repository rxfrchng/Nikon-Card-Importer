import AppKit
import SwiftUI
import UserNotifications

protocol NikonVolumeNotificationSending: Sendable {
    func requestAuthorization() async
    func notifyMounted(volumes: [MountedVolume]) async
}

struct NoopNikonVolumeNotificationSender: NikonVolumeNotificationSending {
    func requestAuthorization() async {}
    func notifyMounted(volumes: [MountedVolume]) async {}
}

actor SystemNikonVolumeNotificationSender: NikonVolumeNotificationSending {
    func requestAuthorization() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func notifyMounted(volumes: [MountedVolume]) async {
        guard !volumes.isEmpty else { return }
        let content = UNMutableNotificationContent()
        if volumes.count == 1, let volume = volumes.first {
            content.title = "Nikon card mounted"
            content.body = "\(volume.name) is ready for review."
        } else {
            content.title = "Multiple Nikon cards mounted"
            content.body = "Remove all but one card before reviewing an import plan."
        }
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "nikon-volume-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        try? await UNUserNotificationCenter.current().add(request)
    }
}

final class NikonCardImporterAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
}

@main
struct NikonCardImporterApp: App {
    @NSApplicationDelegateAdaptor(NikonCardImporterAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            MainWindowView()
        }
        .windowResizability(.contentMinSize)
    }
}
