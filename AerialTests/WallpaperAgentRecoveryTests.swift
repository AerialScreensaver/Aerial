//
//  WallpaperAgentRecoveryTests.swift
//  AerialTests
//
//  The pure parts of the agent-recovery checks (Magic Window Air harvest,
//  batch C): whether Aerial is the desktop on the Spaces that exist, the
//  missing-extension decision, and the Launch Services registration parser.
//

import Testing
import Foundation
import PaperSaverKit
@testable import Aerial

@Suite("Aerial as the desktop on live Spaces")
struct DesktopOnLiveSpacesTests {

    private static let aerial = ChoiceProvider(rawValue: WallpaperControl.aerial4BundleID)
    private static func section(_ provider: ChoiceProvider?, idle: ChoiceProvider? = nil) -> StoreSection {
        StoreSection(type: provider == nil ? .idle : .individual,
                     desktop: provider.map { SlotConfiguration(choice: WallpaperChoice(provider: $0)) },
                     idle: idle.map { SlotConfiguration(choice: WallpaperChoice(provider: $0)) })
    }
    private static let display = "37D8832A", desktopSpace = "782796BA", fullScreenSpace = "B177ACC8"
    /// The incident shape: Aerial left as the default from earlier use, both
    /// live Spaces on a still image from another app. Read store-wide, the
    /// default answered "Aerial".
    static let incidentStore = WallpaperStore(
        allSpacesAndDisplays: section(nil, idle: aerial),
        systemDefault: section(aerial, idle: aerial),
        spaces: [desktopSpace: SpaceEntry(displays: [display: section(.image)]),
                 fullScreenSpace: SpaceEntry(displays: [display: section(.image)])],
        displays: [display: section(aerial)])

    private struct Shown { var display: String; var spaces: [String]; var current: String?; var number = 1 }
    private static func topology(_ shown: [Shown]) -> DisplayTopologySnapshot {
        DisplayTopologySnapshot(displays: shown.map { d in
            DisplaySpaces(uuid: d.display, name: "", displayNumber: d.number,
                          spaces: d.spaces.enumerated().map { SpaceSummary(number: $0.offset + 1, id: Int64($0.offset), managedID: 0,
                                                                            uuid: $0.element, isCurrent: $0.element == d.current) },
                          currentSpaceUUID: d.current)
        })
    }
    private static func onScreen(_ store: WallpaperStore, _ shown: [Shown], connected: [String]? = nil) -> Bool {
        let targets = WallpaperControl.desktopTargets(topology: topology(shown), connectedDisplays: connected ?? shown.map(\.display),
                                                      scope: .currentSpaces)
        return WallpaperControl.aerialDesktop(in: store, targets: targets).isAerial
    }

    @Test("Aerial counts as the desktop on screen only where a display's current Space resolves to it")
    func visibleDesktop() {
        let store = Self.incidentStore, display = Self.display
        let both = [Self.desktopSpace, Self.fullScreenSpace]
        #expect(store.provider(of: .desktop, in: .everywhere) == Self.aerial)     // the old, store-wide answer
        #expect(!Self.onScreen(store, [Shown(display: display, spaces: both, current: Self.desktopSpace)]))
        #expect(!Self.onScreen(store, [Shown(display: display, spaces: both, current: Self.fullScreenSpace)]))
        // A Space with no choice of its own inherits the default, so Aerial does draw it.
        #expect(Self.onScreen(store, [Shown(display: display, spaces: ["NEWSPACE"], current: "NEWSPACE")]))
        #expect(Self.onScreen(store, [Shown(display: display, spaces: [], current: nil)]))
        // Aerial chosen for the Space in front.
        var chosen = store
        chosen.spaces[Self.desktopSpace] = SpaceEntry(displays: [display: Self.section(Self.aerial)])
        #expect(Self.onScreen(chosen, [Shown(display: display, spaces: both, current: Self.desktopSpace)]))
        // Any connected display showing Aerial counts; one no longer connected does not.
        #expect(Self.onScreen(store, [Shown(display: display, spaces: both, current: Self.desktopSpace),
                                      Shown(display: "SECOND", spaces: [], current: nil, number: 2)]))
        #expect(!Self.onScreen(store, [Shown(display: display, spaces: both, current: Self.desktopSpace),
                                       Shown(display: "GONE", spaces: [], current: nil, number: 0)], connected: [display]))
    }

    @Test("with Spaces spanning displays, every connected display is checked on the Space in front")
    func spanningSpaces() {
        var imageSpace = Self.incidentStore
        imageSpace.spaces[Self.desktopSpace]?.default = Self.section(.image)
        var store = imageSpace
        store.spaces[Self.desktopSpace]?.displays["SECOND"] = Self.section(Self.aerial)
        let shown = [Shown(display: Self.display, spaces: [Self.desktopSpace], current: Self.desktopSpace)]
        #expect(Self.onScreen(store, shown, connected: [Self.display, "SECOND"]))
        #expect(!Self.onScreen(imageSpace, shown, connected: [Self.display, "SECOND"]))
        #expect(!Self.onScreen(store, shown, connected: [Self.display]))
        let targets = WallpaperControl.desktopTargets(topology: Self.topology(shown), connectedDisplays: [Self.display, "SECOND"],
                                                      scope: .currentSpaces)
        #expect(targets == [.spaceOnDisplay(spaceUUID: Self.desktopSpace, displayUUID: Self.display),
                            .spaceOnDisplay(spaceUUID: Self.desktopSpace, displayUUID: "SECOND")])
    }

    @Test("with no display read, the store-wide answer stands and says so")
    func noDisplayFallsBackToStoreWide() {
        let lookup = WallpaperControl.aerialDesktop(in: Self.incidentStore, targets: [])
        #expect(lookup.isAerial && lookup.storeWide)
        #expect(lookup.description.contains("store-wide"))
        let image = WallpaperControl.aerialDesktop(in: WallpaperStore(systemDefault: Self.section(.image)), targets: [])
        #expect(!image.isAerial && image.storeWide)
        let shown = WallpaperControl.aerialDesktop(
            in: Self.incidentStore, targets: [.spaceOnDisplay(spaceUUID: "NEWSPACE", displayUUID: Self.display)])
        #expect(shown.isAerial && !shown.storeWide && shown.description.contains("NEWSPACE"))
    }

    @Test("Aerial is the desktop wallpaper while any live Space resolves to it, not a default-only entry")
    func liveSpacesDecideActivation() {
        func live(_ store: WallpaperStore, _ spaces: [String], current: String) -> Bool {
            let targets = WallpaperControl.desktopTargets(
                topology: Self.topology([Shown(display: Self.display, spaces: spaces, current: current)]),
                connectedDisplays: [Self.display], scope: .allSpaces)
            return WallpaperControl.aerialDesktop(in: store, targets: targets).isAerial
        }
        let both = [Self.desktopSpace, Self.fullScreenSpace]
        #expect(!live(Self.incidentStore, both, current: Self.desktopSpace))
        // Aerial on a live Space that is not in front still makes it the desktop wallpaper.
        var chosen = Self.incidentStore
        chosen.spaces[Self.fullScreenSpace] = SpaceEntry(displays: [Self.display: Self.section(Self.aerial)])
        #expect(live(chosen, both, current: Self.desktopSpace))
        // A live Space without its own entry inherits Aerial.
        #expect(live(Self.incidentStore, both + ["NEWSPACE"], current: Self.desktopSpace))
    }

    @Test("the missing-extension decision reads the desktop on screen and the screen saver store-wide")
    func ownershipFeedsTheStep() {
        let current = [StoreTarget.spaceOnDisplay(spaceUUID: Self.desktopSpace, displayUUID: Self.display)]
        // The incident: Aerial is only the leftover default and the screen saver.
        let incident = WallpaperExtensionHealth.missingExtensionOwnership(store: Self.incidentStore, onScreen: current)
        #expect(!incident.wallpaper && incident.saver)
        var look = WallpaperExtensionHealth.MissingExtensionLook()
        look.wallpaper = incident.wallpaper; look.saver = incident.saver
        #expect(WallpaperExtensionHealth.missingExtensionStep(look) == .stop(settled: true, why: "not updated"))
        // Aerial shown on the Space in front: the agent is restarted.
        var chosen = Self.incidentStore
        chosen.spaces[Self.desktopSpace] = SpaceEntry(displays: [Self.display: Self.section(Self.aerial)])
        let shown = WallpaperExtensionHealth.missingExtensionOwnership(store: chosen, onScreen: current)
        #expect(shown.wallpaper && !shown.saver)
        look.wallpaper = shown.wallpaper; look.saver = shown.saver
        #expect(WallpaperExtensionHealth.missingExtensionStep(look) == .restart)
        // An unreadable store is not ours.
        let unread = WallpaperExtensionHealth.missingExtensionOwnership(store: nil, onScreen: current)
        #expect(!unread.wallpaper && !unread.saver && unread.detail.contains("unreadable"))
    }
}

@Suite("Missing-extension decision")
struct MissingExtensionStepTests {
    typealias Health = WallpaperExtensionHealth
    typealias Look = WallpaperExtensionHealth.MissingExtensionLook

    private func wallpaper(_ change: (inout Look) -> Void = { _ in }) -> Look {
        var look = Look()
        look.wallpaper = true
        change(&look)
        return look
    }
    private func saverOnly(_ change: (inout Look) -> Void = { _ in }) -> Look {
        var look = Look()
        look.saver = true
        change(&look)
        return look
    }

    @Test("an extension that is running, or a wallpaper and screen saver that are not ours, end it")
    func nothingToDo() {
        #expect(Health.missingExtensionStep(wallpaper { $0.running = true }) == .stop(settled: true, why: "running"))
        #expect(Health.missingExtensionStep(Look()) == .stop(settled: true, why: "not ours"))
        // Running wins over everything else.
        #expect(Health.missingExtensionStep(wallpaper { $0.running = true; $0.restarts = 9; $0.agentBusy = true })
                == .stop(settled: true, why: "running"))
    }

    @Test("as the wallpaper, a missing extension is restarted")
    func wallpaperRestarts() {
        #expect(Health.missingExtensionStep(wallpaper()) == .restart)
    }

    @Test("as the screen saver only, once per update")
    func saverOnlyOncePerUpdate() {
        #expect(Health.missingExtensionStep(saverOnly()) == .stop(settled: true, why: "not updated"))
        #expect(Health.missingExtensionStep(saverOnly { $0.updated = true }) == .restart)
        #expect(Health.missingExtensionStep(saverOnly { $0.updated = true; $0.restartedForBuild = true })
                == .stop(settled: true, why: "already restarted for this build"))
        // The startup restart does not stand in for a missing wallpaper extension.
        #expect(Health.missingExtensionStep(wallpaper { $0.restartedForBuild = true }) == .restart)
    }

    @Test("a busy agent is waited for, before the limit is even looked at, and not for ever")
    func agentBusy() {
        #expect(Health.missingExtensionStep(wallpaper { $0.agentBusy = true }) == .waitForAgent)
        #expect(Health.missingExtensionStep(wallpaper { $0.agentBusy = true; $0.restarts = 3 }) == .waitForAgent)
        #expect(Health.missingExtensionStep(wallpaper { $0.agentBusy = true; $0.busyLooks = Health.agentBusyLooks })
                == .stop(settled: false, why: "agent busy"))
    }

    @Test("three restarts in the hour are the limit, before the bundle, the display and the session")
    func restartLimit() {
        #expect(Health.missingExtensionStep(wallpaper { $0.restarts = 2 }) == .restart)
        #expect(Health.missingExtensionStep(wallpaper { $0.restarts = 3 }) == .stop(settled: false, why: "restart limit"))
        #expect(Health.missingExtensionStep(wallpaper { $0.restarts = 3; $0.displayAsleep = true; $0.sessionBusy = true })
                == .stop(settled: false, why: "restart limit"))
    }

    @Test("a bundle still being written is waited for, up to a bound")
    func bundleNotWhole() {
        #expect(Health.missingExtensionStep(wallpaper { $0.bundleMayBeChanging = true; $0.bundleWhole = false }) == .lookAgain)
        #expect(Health.missingExtensionStep(wallpaper { $0.bundleMayBeChanging = true; $0.identityKnown = false }) == .lookAgain)
        #expect(Health.missingExtensionStep(wallpaper {
            $0.bundleMayBeChanging = true; $0.bundleWhole = false; $0.unsettledLooks = Health.missingExtensionUnsettledLooks
        }) == .stop(settled: false, why: "bundle never whole"))
        // At launch the bundle is the one we started from: not judged.
        #expect(Health.missingExtensionStep(wallpaper { $0.bundleWhole = false }) == .restart)
        // Screen saver only with a changing bundle is not dismissed as "not updated".
        #expect(Health.missingExtensionStep(saverOnly { $0.bundleMayBeChanging = true; $0.bundleWhole = false }) == .lookAgain)
    }

    @Test("no restart while the display sleeps, nor under a screen saver or the lock screen")
    func displayAndSession() {
        #expect(Health.missingExtensionStep(wallpaper { $0.displayAsleep = true }) == .waitForWake)
        #expect(Health.missingExtensionStep(wallpaper { $0.sessionBusy = true }) == .waitForSession)
        // The display first: nothing is drawn while it sleeps.
        #expect(Health.missingExtensionStep(wallpaper { $0.displayAsleep = true; $0.sessionBusy = true }) == .waitForWake)
    }

    @Test("restarts count for an hour, on one clock")
    func recentRestarts() {
        #expect(Health.recentRestarts([], now: 100) == 0)
        #expect(Health.recentRestarts([10, 20, 30], now: 100) == 3)
        #expect(Health.recentRestarts([10, 20, 30], now: 3615) == 2)
        #expect(Health.recentRestarts([10], now: 3610) == 0)
        // A time from the future (the clock restarted) does not count.
        #expect(Health.recentRestarts([500], now: 100) == 0)
    }

    @Test("update and startup-restart records")
    func records() {
        var bundled = WallpaperExtensionIdentity()
        bundled.version = "4.1.12"; bundled.build = "261206.1"; bundled.binaryModified = 1
        let unknown = WallpaperExtensionIdentity()
        #expect(Health.updatedSinceLastCheck(recorded: nil, bundled: bundled))
        #expect(Health.updatedSinceLastCheck(recorded: "another build", bundled: bundled))
        #expect(!Health.updatedSinceLastCheck(recorded: bundled.description, bundled: bundled))
        #expect(!Health.updatedSinceLastCheck(recorded: nil, bundled: unknown))
        #expect(Health.restartedForBuild(recorded: bundled.description, bundled: bundled))
        #expect(!Health.restartedForBuild(recorded: nil, bundled: bundled))
        #expect(!Health.restartedForBuild(recorded: unknown.description, bundled: unknown))
        // The startup check restarts once per build, and not right after our own restart.
        #expect(Health.startupRestartWanted(recordedRestart: nil, missingCheckRestartedFor: nil, expected: bundled))
        #expect(!Health.startupRestartWanted(recordedRestart: bundled.description, missingCheckRestartedFor: nil, expected: bundled))
        #expect(!Health.startupRestartWanted(recordedRestart: nil, missingCheckRestartedFor: bundled.description, expected: bundled))
    }

    @Test("a bundle is whole by its signature, or for an unsigned build by its files standing still")
    func bundleWhole() {
        #expect(Health.bundleWhole(appIsSigned: true, signatureValid: true, filesStable: false))
        #expect(!Health.bundleWhole(appIsSigned: true, signatureValid: false, filesStable: true))
        #expect(Health.bundleWhole(appIsSigned: false, signatureValid: false, filesStable: true))
        #expect(!Health.bundleWhole(appIsSigned: false, signatureValid: true, filesStable: false))
    }

    @Test("only this user's extension counts as running")
    func ourExtension() {
        let path = "/Applications/Aerial.app/Contents/Extensions/Aerial4WallpaperExtension.appex/Contents/MacOS/Aerial4WallpaperExtension"
        #expect(Health.isOurExtension(path: path, owner: 501, user: 501))
        #expect(!Health.isOurExtension(path: path, owner: 502, user: 501))
        #expect(!Health.isOurExtension(path: path, owner: nil, user: 501))
        #expect(!Health.isOurExtension(path: "/System/Library/CoreServices/WallpaperAgent.app/Contents/MacOS/WallpaperAgent", owner: 501, user: 501))
        #expect(!Health.isOurExtension(path: nil, owner: 501, user: 501))
    }

    @Test("a look does not read the wallpaper store when the extension is running")
    func lookSkipsStoreWhenRunning() {
        var storeRead = false
        let reads = Health.MissingExtensionReads(
            runningPID: { 4242 },
            ownership: { storeRead = true; return .init(wallpaper: true, saver: false, detail: "") },
            bundled: { WallpaperExtensionIdentity() },
            bundleWhole: { true },
            displayAsleep: { false })
        let result = Health.missingExtensionLookNow(recorded: nil, restarts: 0, unsettledLooks: 0, busyLooks: 0,
                                                    bundleMayBeChanging: true, reads: reads)
        #expect(result.look.running && !storeRead && result.running == 4242)
        #expect(Health.missingExtensionStep(result.look) == .stop(settled: true, why: "running"))
    }

    @Test("the bundle is only read through when a restart could follow")
    func bundleCheckOnlyWhenNeeded() {
        var bundleRead = false
        func look(running: pid_t?, wallpaper: Bool, changing: Bool) -> Look {
            bundleRead = false
            let reads = Health.MissingExtensionReads(
                runningPID: { running },
                ownership: { .init(wallpaper: wallpaper, saver: !wallpaper, detail: "") },
                bundled: { WallpaperExtensionIdentity() },
                bundleWhole: { bundleRead = true; return false },
                displayAsleep: { false })
            return Health.missingExtensionLookNow(recorded: nil, restarts: 0, unsettledLooks: 0, busyLooks: 0,
                                                  bundleMayBeChanging: changing, reads: reads).look
        }
        _ = look(running: nil, wallpaper: true, changing: true)
        #expect(bundleRead)
        _ = look(running: nil, wallpaper: true, changing: false)
        #expect(!bundleRead)
        _ = look(running: 1, wallpaper: true, changing: true)
        #expect(!bundleRead)
    }

    @Test("the agent is left alone during a store write and for a quiet period after any restart")
    func ledger() {
        var now: TimeInterval = 1000
        let ledger = AgentRestartLedger(clock: { now })
        #expect(!ledger.agentBusy(userRestartInFlight: false))
        #expect(ledger.agentBusy(userRestartInFlight: true))
        ledger.noteRestart()
        #expect(ledger.agentBusy(userRestartInFlight: false))
        #expect(ledger.quietRemaining() == Health.agentQuietPeriod)
        now += Health.agentQuietPeriod - 1
        #expect(ledger.agentBusy(userRestartInFlight: false))
        now += 1
        #expect(!ledger.agentBusy(userRestartInFlight: false))
        // A store write is busy for as long as it runs, and for the quiet period after it ends.
        ledger.beginStoreWrite()
        now += 60
        #expect(ledger.agentBusy(userRestartInFlight: false))
        ledger.endStoreWrite()
        #expect(ledger.agentBusy(userRestartInFlight: false))
        now += Health.agentQuietPeriod
        #expect(!ledger.agentBusy(userRestartInFlight: false))
    }
}

@Suite("Launch Services registrations of the extension")
struct RegisteredCopiesTests {
    typealias Health = WallpaperExtensionHealth
    private let extensionID = "com.glouel.Aerial-App.Aerial4WallpaperExtension"
    private let own = "/Applications/Aerial.app"
    private let dashes = String(repeating: "-", count: 80)

    /// Records in the shape `lsregister -dump` prints them.
    private var dump: String {
        """
        \(dashes)
        bundle id:                  Aerial (0x7f10)
        path:                       /Users/x/dev/build/DerivedData/ArchiveIntermediates/Applications/Aerial.app (0x7f10)
        identifier:                 com.glouel.Aerial-App
        plugin Identifiers:         com.glouel.Aerial-App.Aerial4WallpaperExtension
        \(dashes)
        path:                       /Users/x/dev/build/DerivedData/ArchiveIntermediates/Applications/Aerial.app/Contents/Extensions/Aerial4WallpaperExtension.appex (0x7f14)
        identifier:                 com.glouel.Aerial-App.Aerial4WallpaperExtension
        \(dashes)
        path:                       /Users/x/Downloads/Aerial.app (0x8a02)
        identifier:                 com.glouel.Aerial-App
        plugin Identifiers:         com.other.Thing, com.glouel.Aerial-App.Aerial4WallpaperExtension
        \(dashes)
        path:                       /Applications/Aerial.app (0x1b00)
        identifier:                 com.glouel.Aerial-App
        plugin Identifiers:         com.glouel.Aerial-App.Aerial4WallpaperExtension
        \(dashes)
        path:                       /Applications/Aerial.app/Contents/Extensions/Aerial4WallpaperExtension.appex (0x1b04)
        identifier:                 com.glouel.Aerial-App.Aerial4WallpaperExtension
        \(dashes)
        path:                       /Applications/Safari.app (0x0100)
        identifier:                 com.apple.Safari
        plugin Identifiers:         com.apple.Safari.Something
        \(dashes)
        """
    }

    @Test("copies whose files are gone are stale; copies that exist elsewhere are only listed")
    func classifies() {
        let existing: Set<String> = ["/Users/x/Downloads/Aerial.app", "/Applications/Aerial.app",
                                     "/Applications/Aerial.app/Contents/Extensions/Aerial4WallpaperExtension.appex",
                                     "/Applications/Safari.app"]
        let copies = Health.registeredCopies(inDump: dump, extensionID: extensionID, ownBundlePath: own,
                                             exists: { existing.contains($0) })
        #expect(copies.stale == [
            "/Users/x/dev/build/DerivedData/ArchiveIntermediates/Applications/Aerial.app",
            "/Users/x/dev/build/DerivedData/ArchiveIntermediates/Applications/Aerial.app/Contents/Extensions/Aerial4WallpaperExtension.appex"
        ])
        #expect(copies.others == ["/Users/x/Downloads/Aerial.app"])
    }

    @Test("our own bundle is never listed, even when its files are momentarily absent")
    func ownBundleNeverStale() {
        let copies = Health.registeredCopies(inDump: dump, extensionID: extensionID, ownBundlePath: own, exists: { _ in false })
        #expect(!copies.stale.contains { $0.hasPrefix("/Applications/Aerial.app") })
        #expect(copies.others.isEmpty)
        #expect(copies.stale.contains("/Users/x/Downloads/Aerial.app"))
    }

    @Test("our own copy is known as registered by the app's record or the extension's")
    func ownRegistered() {
        let copies = Health.registeredCopies(inDump: dump, extensionID: extensionID, ownBundlePath: own, exists: { _ in true })
        #expect(copies.ownRegistered)
        // The app at its new version and no plug-in: the state the repair is for.
        let noPlugIn = "\(dashes)\npath: /Applications/Aerial.app (0x1b00)\nidentifier: com.glouel.Aerial-App\n\(dashes)\n"
        #expect(!Health.registeredCopies(inDump: noPlugIn, extensionID: extensionID, ownBundlePath: own, exists: { _ in true }).ownRegistered)
        // Another copy's plug-in is not ours.
        #expect(!Health.registeredCopies(inDump: dump, extensionID: extensionID, ownBundlePath: "/Applications/Other/Aerial.app",
                                         exists: { _ in true }).ownRegistered)
    }

    @Test("the app is registered again only when installed, whole, and missing from a readable dump")
    func ownRegistrationStep() {
        var registered = Health.RegisteredCopies()
        registered.ownRegistered = true
        let missing = Health.RegisteredCopies()
        var asked = 0
        let whole: () -> Bool = { asked += 1; return true }
        #expect(Health.ownRegistrationStep(registered, dumpEmpty: false, installed: true, bundleWhole: whole) == .none)
        #expect(Health.ownRegistrationStep(missing, dumpEmpty: true, installed: true, bundleWhole: whole) == .unreadable)
        #expect(Health.ownRegistrationStep(missing, dumpEmpty: false, installed: false, bundleWhole: whole) == .notInstalled)
        #expect(asked == 0, "the signature is validated only when everything else says register")
        #expect(Health.ownRegistrationStep(missing, dumpEmpty: false, installed: true, bundleWhole: whole) == .register)
        #expect(Health.ownRegistrationStep(missing, dumpEmpty: false, installed: true, bundleWhole: { false }) == .notWhole)
        #expect(asked == 1)
    }

    @Test("installed means under an Applications folder")
    func installed() {
        let roots = ["/Applications", "/Users/x/Applications"]
        #expect(Health.isInstalled(path: "/Applications/Aerial.app", roots: roots))
        #expect(Health.isInstalled(path: "/Users/x/Applications/Aerial.app", roots: roots))
        #expect(!Health.isInstalled(path: "/Users/x/Library/Developer/Xcode/DerivedData/A/Build/Products/Debug/Aerial.app", roots: roots))
        #expect(!Health.isInstalled(path: "/Users/x/.Trash/Aerial.app", roots: roots))
    }

    /// Lines in the shape `pluginkit -m -A -D -v -i <id>` prints them (macOS 27).
    @Test("pluginkit's listing names the plug-in inside this app, not another copy's")
    func plugInListing() {
        let elsewhere = "     com.glouel.Aerial-App.Aerial4WallpaperExtension(4.2.0)\tDFE25D57-2991-499D-8AC4-87DB0DDDDC1D\t2026-12-07 18:48:57 +0000\t/Users/x/Library/Developer/Xcode/DerivedData/A/Build/Products/Debug/Aerial.app/Contents/Extensions/Aerial4WallpaperExtension.appex\n"
        let ours = "     com.glouel.Aerial-App.Aerial4WallpaperExtension(4.2.0)\t03806F9C-4523-410A-9EBC-02DB9F16FAA3\t2026-12-08 18:14:11 +0000\t/Applications/Aerial.app/Contents/Extensions/Aerial4WallpaperExtension.appex\n (2 plug-ins)\n"
        #expect(Health.plugInListing(elsewhere + ours, names: own))
        #expect(!Health.plugInListing(elsewhere + " (1 plug-in)\n", names: own))
        #expect(!Health.plugInListing(" (no matches)\n", names: own))
    }

    @Test("the registrations are read again after ten minutes, or at once after a read that settled nothing")
    func cleanupDue() {
        #expect(Health.registrationCleanupDue(last: nil, now: 5))
        #expect(!Health.registrationCleanupDue(last: 100, now: 100 + Health.registrationCleanupInterval - 1))
        #expect(Health.registrationCleanupDue(last: 100, now: 100 + Health.registrationCleanupInterval))
    }

    @Test("a look of a run that has ended is not the current one")
    func checkSequence() {
        var sequence = Health.CheckSequence()
        let look = sequence.current
        #expect(sequence.isCurrent(look))
        sequence.supersede()
        #expect(!sequence.isCurrent(look))
        #expect(sequence.isCurrent(sequence.current))
    }

    @Test("an unrelated app and an empty dump give nothing")
    func nothing() {
        #expect(Health.registeredCopies(inDump: "", extensionID: extensionID, ownBundlePath: own, exists: { _ in true })
                == Health.RegisteredCopies())
        let safari = "\(dashes)\npath: /Applications/Safari.app (0x0100)\nidentifier: com.apple.Safari\n\(dashes)\n"
        #expect(Health.registeredCopies(inDump: safari, extensionID: extensionID, ownBundlePath: own, exists: { _ in false })
                == Health.RegisteredCopies())
    }

    @Test("a copy on a volume that is not mounted is not taken as gone")
    func unmountedVolume() {
        let present: Set<String> = ["/Volumes/Mounted"]
        let exists: (String) -> Bool = { present.contains($0) }
        #expect(Health.registeredCopyExists("/Volumes/Ejected/Aerial.app", fileExists: exists))
        #expect(!Health.registeredCopyExists("/Volumes/Mounted/Aerial.app", fileExists: exists))
        #expect(!Health.registeredCopyExists("/Users/x/Gone/Aerial.app", fileExists: exists))
    }

    @Test("an unregister that finds nothing registered is done, not failed")
    func unregisterOutcome() {
        #expect(Health.unregisterSucceeded(exit: 0, output: ""))
        #expect(Health.unregisterSucceeded(exit: 1, output: "lsregister: error -10814 unregistering"))
        #expect(!Health.unregisterSucceeded(exit: 1, output: "some other failure"))
    }

    @Test("a screen saver start with no extension is a fall-back only when Aerial is the screen saver")
    func saverFellBack() {
        typealias Ownership = Health.MissingExtensionOwnership
        let saverOnly = Ownership(wallpaper: false, saver: true, detail: "")
        #expect(Health.saverFellBack(ownership: saverOnly, extensionRunning: false))
        #expect(!Health.saverFellBack(ownership: saverOnly, extensionRunning: true))
        #expect(!Health.saverFellBack(ownership: Ownership(wallpaper: false, saver: false, detail: ""), extensionRunning: false))
        #expect(!Health.saverFellBack(ownership: Ownership(wallpaper: true, saver: false, detail: ""), extensionRunning: false))
    }
}
