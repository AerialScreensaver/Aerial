//
//  WindowFrontingTests.swift
//  AerialTests
//
//  The ordering rules of `WindowFronting`, checked on window order and
//  visibility only. Whether macOS grants activation is timing-dependent
//  inside a hosted test run, so nothing here asserts on `NSApp.isActive`
//  or the key window.
//

import AppKit
import Testing
@testable import Aerial

@Suite("Window fronting", .serialized)
@MainActor
struct WindowFrontingTests {
    /// Its own instance: windows registered on `WindowFronting.shared` are
    /// the app's real Library and Settings windows.
    private let fronting = WindowFronting()

    private func makeWindow(_ title: String) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 240, y: 240, width: 360, height: 220),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Window fronting test — \(title)"
        return window
    }

    /// Lets the queued main-queue passes run.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(80))
    }

    /// Whether `upper` is above `lower` in the app's window order.
    private func isAbove(_ upper: NSWindow, _ lower: NSWindow) -> Bool {
        let order = NSApp.orderedWindows
        guard let u = order.firstIndex(where: { $0 === upper }),
              let l = order.firstIndex(where: { $0 === lower }) else { return false }
        return u < l
    }

    private func cleanUp(_ windows: NSWindow...) {
        fronting.unregister(.library)
        fronting.unregister(.settings)
        windows.forEach { $0.orderOut(nil); $0.close() }
    }

    @Test("A request made before the window exists is honoured when it registers")
    func requestBeforeRegistration() async throws {
        let other = makeWindow("other"), settings = makeWindow("settings")
        defer { cleanUp(other, settings) }
        other.orderFrontRegardless()

        fronting.request(.settings)
        #expect(!settings.isVisible)
        fronting.register(settings, as: .settings)
        try await settle()

        #expect(settings.isVisible)
        #expect(isAbove(settings, other))
    }

    @Test("A requested window comes above the app's other registered window")
    func requestedWindowComesOnTop() async throws {
        let library = makeWindow("library"), settings = makeWindow("settings")
        defer { cleanUp(library, settings) }
        fronting.register(library, as: .library)
        fronting.register(settings, as: .settings)
        fronting.request(.library)
        try await settle()
        #expect(isAbove(library, settings) || !settings.isVisible)

        fronting.request(.settings)
        try await settle()

        #expect(isAbove(settings, library))
    }

    @Test("A closed, still registered window reopens on a request")
    func closedWindowReopens() async throws {
        let settings = makeWindow("settings")
        defer { cleanUp(settings) }
        fronting.register(settings, as: .settings)
        fronting.request(.settings)
        try await settle()
        settings.close()
        #expect(!settings.isVisible)

        fronting.request(.settings)
        try await settle()

        #expect(settings.isVisible)
    }

    @Test("A deferred request is dropped when the user asked for another window meanwhile")
    func deferredRequestSuperseded() async throws {
        let library = makeWindow("library"), settings = makeWindow("settings")
        defer { cleanUp(library, settings) }
        fronting.register(library, as: .library)
        fronting.register(settings, as: .settings)

        let token = fronting.prepareDeferredRequest(.settings)
        fronting.request(.library)
        try await settle()
        fronting.completeDeferredRequest(.settings, token: token)
        try await settle()

        #expect(isAbove(library, settings))
    }

    @Test("A deferred request is dropped when its window was closed meanwhile")
    func deferredRequestClosed() async throws {
        let settings = makeWindow("settings")
        defer { cleanUp(settings) }
        fronting.register(settings, as: .settings)

        let token = fronting.prepareDeferredRequest(.settings)
        #expect(settings.isVisible)
        settings.close()
        fronting.completeDeferredRequest(.settings, token: token)
        try await settle()

        #expect(!settings.isVisible)
    }

    @Test("A deferred request that is still current fronts its window")
    func deferredRequestCompletes() async throws {
        let library = makeWindow("library"), settings = makeWindow("settings")
        defer { cleanUp(library, settings) }
        fronting.register(library, as: .library)
        fronting.register(settings, as: .settings)
        fronting.request(.library)
        try await settle()

        let token = fronting.prepareDeferredRequest(.settings)
        fronting.completeDeferredRequest(.settings, token: token)
        try await settle()

        #expect(isAbove(settings, library))
    }

    @Test("A request older than its lifetime does not front a window that registers late")
    func expiredRequestIsIgnored() async throws {
        let expiring = WindowFronting(pendingLifetime: .zero)
        let settings = makeWindow("settings")
        defer { expiring.unregister(.settings); settings.close() }

        expiring.request(.settings)
        try await Task.sleep(for: .milliseconds(20))
        expiring.register(settings, as: .settings)
        try await settle()

        #expect(!settings.isVisible)
    }
}
