//
//  WindowFronting.swift
//  Aerial Companion
//
//  From the Magic Window Air fork (MWAWindowFronting), 2026-11.
//

import AppKit

/// Brings a window the user just asked for to the front and activates the app, once the window exists.
///
/// Activating right after the scene request is not enough:
/// - Activating right after `openWindow(id:)` can run before the window exists, or be consumed by the
///   status-item popover closing. Activate again once there is a window to bring forward.
/// - Activating never makes a particular window key. Settings opened from the Video Library is
///   requested while the app is already active, so only ordering Settings front puts it above the Library.
/// - macOS refuses activation for accessory (menu bar) apps often enough (rdar://102329227) that
///   `makeKeyAndOrderFront` plus `activate` is not reliable. `orderFrontRegardless` keeps the requested
///   window above other apps' windows when the activation does not land.
///
/// Call `request(_:)` right after the scene request. Scene windows register through `WindowContentGate`;
/// a request made before the window exists is honored when it registers.
@MainActor
final class WindowFronting {
    enum Key: String, CaseIterable {
        case library
        case settings
    }

    static let shared = WindowFronting()

    /// A request is honored on registration only within this time. It guards against fronting a window
    /// long after the user asked (a request that never produced a window); it is not a delay.
    let pendingLifetime: Duration

    init(pendingLifetime: Duration = .seconds(5)) {
        self.pendingLifetime = pendingLifetime
    }

    private struct WeakWindow { weak var window: NSWindow? }

    private var windows: [Key: WeakWindow] = [:]
    private var pendingSince: [Key: ContinuousClock.Instant] = [:]
    private var closeObservers: [Key: NSObjectProtocol] = [:]

    /// Counts requests. A queued or delayed fronting pass runs only while its request is still the
    /// latest one, so it never pulls a window above something the user asked for afterwards.
    private var generation = 0
    /// The value of `generation` when the window for a key last closed.
    private var closedDuring: [Key: Int] = [:]

    /// The registered window for `key`, on screen or not.
    func window(for key: Key) -> NSWindow? { windows[key]?.window }

    /// Call after requesting the window's scene. SwiftUI keeps a `Window` scene's NSWindow alive after the
    /// user closes it, so a registered window is fronted now whether or not it is on screen yet, and once
    /// more on the next turn of the main queue, after SwiftUI's own ordering and any popover close have run.
    func request(_ key: Key) {
        generation += 1
        debugLog("🪟 front request \(key.rawValue) \(Self.stateDescription)")
        if let window = windows[key]?.window {
            pendingSince[key] = nil
            Self.front(window)
            frontOnNextTurn(window, confirming: true)
        } else {
            pendingSince[key] = ContinuousClock.now
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Called when the window hosting `key` exists. This can be during the window's construction, so a
    /// pending request is honored on the next turn of the main queue.
    func register(_ window: NSWindow, as key: Key) {
        guard windows[key]?.window !== window else { return }
        windows[key] = WeakWindow(window: window)
        closeObservers[key].map(NotificationCenter.default.removeObserver)
        closeObservers[key] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.closedDuring[key] = self?.generation }
        }
        guard let requestedAt = pendingSince.removeValue(forKey: key),
              ContinuousClock.now - requestedAt <= pendingLifetime else { return }
        debugLog("🪟 front \(key.rawValue) on registration \(Self.stateDescription)")
        frontOnNextTurn(window, confirming: false)
    }

    /// Forget the window for `key` (tests, or a window that is being replaced).
    func unregister(_ key: Key) {
        windows[key] = nil
        pendingSince[key] = nil
        closedDuring[key] = nil
        closeObservers.removeValue(forKey: key).map(NotificationCenter.default.removeObserver)
    }

    /// For a caller that must hand activation to another app first (the Dock presentation's activation
    /// bounce) and front the window afterwards. Shows the window now without activating, and returns a
    /// token for `completeDeferredRequest`.
    func prepareDeferredRequest(_ key: Key) -> Int {
        generation += 1
        // A request still waiting for its window would front it, and take activation back, as soon as
        // the window registers. The deferred request replaces it.
        pendingSince[key] = nil
        windows[key]?.window?.makeKeyAndOrderFront(nil)
        return generation
    }

    /// Fronts `key` unless the user moved on while the request was deferred: asked for another window,
    /// or closed this one.
    func completeDeferredRequest(_ key: Key, token: Int) {
        guard generation == token, closedDuring[key] != token else {
            debugLog("🪟 deferred front of \(key.rawValue) dropped: superseded or closed")
            return
        }
        request(key)
    }

    /// `confirming` is the second pass after a window was already fronted in `request`.
    private func frontOnNextTurn(_ window: NSWindow, confirming: Bool) {
        let requested = generation
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.generation == requested else { return }
            // A modal alert or panel shown since the request owns the screen; leave it alone.
            guard NSApp.modalWindow == nil else { return }
            // The first pass put this window above the app's other windows. If another one is above
            // it now, that window was presented after the request: leave the order alone and only
            // ask for activation again. Window order holds whether or not the app is active, unlike
            // the key window, which is nil while activation is refused or in flight.
            if confirming, let top = NSApp.orderedWindows.first(where: { $0.isVisible && $0.level == .normal }), top !== window {
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            Self.front(window)
        }
    }

    /// Fronts a window that already exists (AppKit-owned windows such as About and the overlay editor).
    /// Use this instead of pairing `makeKeyAndOrderFront` and `NSApp.activate` by hand.
    static func front(_ window: NSWindow) {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // If activation is refused or still in flight, keep the window the user asked for above other
        // apps' windows instead of leaving it behind them.
        window.orderFrontRegardless()
    }

    /// `runModal` does not activate the app, and nothing can front an alert once its modal loop starts,
    /// so front the alert's window first. Otherwise an alert shown while another app is active opens
    /// behind that app and blocks Aerial until the user finds it.
    @discardableResult
    static func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        alert.layout()
        // `runModal` places the alert itself; place it first so it does not appear somewhere else
        // and then jump.
        alert.window.center()
        front(alert.window)
        return alert.runModal()
    }

    /// `runModal(_:)` for call sites that are not main-actor isolated (the alert helpers). On the main
    /// thread the alert is fronted first; anywhere else it runs as it always did.
    @discardableResult
    nonisolated static func runModalFronted(_ alert: NSAlert) -> NSApplication.ModalResponse {
        guard Thread.isMainThread else { return alert.runModal() }
        return MainActor.assumeIsolated { runModal(alert) }
    }

    /// Evidence for the log if a window still opens behind: who is frontmost and which window is key.
    private static var stateDescription: String {
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
        let key = NSApp.keyWindow?.title ?? "none"
        return "(active: \(NSApp.isActive), policy: \(NSApp.activationPolicy().rawValue), frontmost: \(frontmost), key: \(key))"
    }
}
