//
//  SparkleGentleDelegate.swift
//  Aerial
//
//  Implements Sparkle "gentle reminders" for background/menu-bar apps.
//  When a scheduled update is found, we surface it via dock badge,
//  status-bar icon change, and a user notification — instead of
//  popping a modal behind the active window.
//

import Cocoa
import Sparkle
import UserNotifications

/// The beta update-channel opt-in. Stored in `UserDefaults.standard`
/// (same home as `autoInstallMode`); when the user has never touched
/// the toggle, a build whose version contains "beta" auto-enrolls —
/// beta users keep receiving betas without hunting for a setting,
/// stable installs stay on the stable channel.
enum BetaChannel {
    static let defaultsKey = "betaUpdates"

    static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: defaultsKey) != nil {
                return UserDefaults.standard.bool(forKey: defaultsKey)
            }
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            return version.contains("beta")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: defaultsKey)
        }
    }
}

final class SparkleGentleDelegate: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {

    @Published var updateAvailable: Bool = false
    @Published var immediateInstallHandler: (() -> Void)?

    var supportsGentleScheduledUpdateReminders: Bool { true }

    // Return false when not in immediate focus so the delegate handles
    // showing the update via gentle reminders instead of a modal alert.
    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        return immediateFocus
    }

    // Called right before the update UI is shown. When handleShowingUpdate
    // is false (we declined above), we set up gentle reminder indicators.
    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        // Always flag that an update exists (for the popover bar)
        updateAvailable = true

        guard !handleShowingUpdate else { return }

        // Dock badge — in the menu-bar presentation this temporarily
        // shows the app in the Dock so the badge is visible; in the
        // Dock presentation the icon is already there.
        AppPresentationController.shared.setUpdateAvailable(true)

        // Change menu-bar icon to attention state
        AppPresentationController.shared.setIcon(mode: .notification)

        // Post a user notification
        requestNotification(
            title: String(localized: "Aerial Update Available"),
            body: String(localized: "A new version of Aerial is ready to install.")
        )
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        // User is looking at the Sparkle update dialog — clear intrusive
        // indicators (dock badge, notification) but keep updateAvailable
        // and the menu bar dot in case they dismiss without updating.
        AppPresentationController.shared.setUpdateAvailable(false)
        AppPresentationController.shared.setIcon(mode: .notification)
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: ["aerial-update-available"]
        )
    }

    func standardUserDriverWillFinishUpdateSession() {
        // Session ended (user dismissed or update started).
        // Keep updateAvailable and menu bar dot so the popover bar
        // persists if they chose "Remind me later".
    }

    // MARK: - SPUUpdaterDelegate

    /// Update channels this install listens to, consulted on every
    /// check. Items in the appcast tagged `<sparkle:channel>beta</…>`
    /// are only visible when "beta" is returned here; untagged (stable)
    /// items are always visible — so a beta user still receives a newer
    /// stable release (Sparkle picks the highest build number across
    /// allowed channels).
    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        BetaChannel.isEnabled ? ["beta"] : []
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let mode = UserDefaults.standard.string(forKey: "autoInstallMode") ?? AutoInstallMode.off.rawValue
        if mode == AutoInstallMode.immediately.rawValue {
            self.immediateInstallHandler = immediateInstallHandler
            updateAvailable = true
            AppPresentationController.shared.setIcon(mode: .notification)
            // Call it right away for fully automatic behavior
            immediateInstallHandler()
            return true
        }
        // Install on quit — let Sparkle handle it
        return false
    }

    // MARK: - Helpers

    private func requestNotification(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(
                identifier: "aerial-update-available",
                content: content,
                trigger: nil
            )
            center.add(request)
        }
    }
}
