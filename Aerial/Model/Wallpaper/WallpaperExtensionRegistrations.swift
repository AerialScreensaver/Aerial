//
//  WallpaperExtensionRegistrations.swift
//  Aerial Companion
//
//  Stale Launch Services registrations of the wallpaper extension, and the
//  screen-saver / lock state the agent-restart checks hold off for.
//
//  WallpaperAgent finds the extension through Launch Services, which keeps
//  every copy of the app it has seen. When it picks a copy whose files are
//  gone, the extension never launches ("Unable to find this application
//  extension record", -10814) and macOS shows its own screen saver in ours
//  (the copy `xcodebuild archive` registers, then deletes, is one such).
//  Nothing public lists those copies, so `lsregister -dump` is read. It
//  takes about 4 s, so only when something has gone wrong, at most every
//  ten minutes. (From the Magic Window Air fork, 2026-11-28; only copies
//  whose files are GONE are unregistered — a copy that still exists is
//  never touched.)
//
//  The same read finds the opposite fault: Launch Services has the app and
//  no plug-in for it (seen by the fork with a bundle unpacked in place
//  over an older version, 2026-12-14). No WallpaperAgent restart can start
//  an extension nothing knows of, so the app is registered again.
//

import AppKit
import CoreGraphics
import Foundation
import PaperSaverKit

extension WallpaperExtensionHealth {

    static let lsregisterPath =
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    /// Copies of the app or extension registered with Launch Services for
    /// the extension: `stale`, whose files are gone (unregistered), and
    /// `others`, outside this app and still on disk (only logged: a Debug
    /// or second install may be there on purpose).
    struct RegisteredCopies: Equatable {
        var stale: [String] = []
        var others: [String] = []
        /// This app's own copy is registered with the extension: its
        /// record names the plug-in, or the extension inside it has a
        /// record. False with a readable dump means Launch Services has
        /// no plug-in for this app.
        var ownRegistered = false
    }

    /// The copies in an `lsregister -dump`: records are separated by lines
    /// of dashes; an app names the extension in `plugin Identifiers:`, the
    /// extension itself in `identifier:`. Pure, unit tested.
    ///
    /// Our own bundle is set aside BEFORE its files are looked for: while
    /// an update is replacing it, it can be momentarily absent, and it must
    /// never be listed as stale.
    static func registeredCopies(inDump dump: String, extensionID: String, ownBundlePath: String,
                                 exists: (String) -> Bool) -> RegisteredCopies {
        var copies = RegisteredCopies()
        var path: String?
        var matches = false
        func finishRecord() {
            defer { path = nil; matches = false }
            guard matches, let path else { return }
            if samePath(path, ownBundlePath) || isInside(path: path, bundlePath: ownBundlePath) {
                copies.ownRegistered = true
                return
            }
            if !exists(path) {
                if !copies.stale.contains(path) { copies.stale.append(path) }
            } else if !copies.others.contains(path) {
                copies.others.append(path)
            }
        }
        func value(_ line: Substring, after key: String) -> String? {
            guard line.hasPrefix(key) else { return nil }
            return line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
        }
        for line in dump.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("----") { finishRecord(); continue }
            if let raw = value(line, after: "path:") {
                // "/Applications/X.app (0x26f4)": the record number follows the path.
                path = raw.replacingOccurrences(of: #" \(0x[0-9a-fA-F]+\)$"#, with: "", options: .regularExpression)
            } else if let id = value(line, after: "identifier:"), id == extensionID {
                matches = true
            } else if let ids = value(line, after: "plugin Identifiers:"),
                      ids.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == extensionID }) {
                matches = true
            }
        }
        finishRecord()
        return copies
    }

    /// Whether the files of a registered copy are there. A copy on a volume
    /// that is not mounted (an ejected drive) counts as there: it is not
    /// "gone", and unregistering it is not ours to decide.
    static func registeredCopyExists(_ path: String, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        if fileExists(path) { return true }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0] == "Volumes" {
            return !fileExists("/Volumes/\(parts[1])")
        }
        return false
    }

    /// Whether an `lsregister -u` did its job: it exited 0, or the copy was
    /// not registered any more (-10814; unregistering an app also drops the
    /// extension nested in it, which the dump still listed).
    static func unregisterSucceeded(exit: Int32, output: String) -> Bool {
        exit == 0 || output.contains("-10814")
    }

    private static func runLSRegister(_ arguments: [String]) -> (exit: Int32, output: String)? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: lsregisterPath)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// When the registrations were last read (system uptime); nil before
    /// the first read and after one that settled nothing.
    private static var registrationCleanupAt: TimeInterval?
    /// The read takes about 4 s, so not at every look. It was once a
    /// launch, and the app runs for weeks: a plug-in lost later in the
    /// launch was never looked for.
    static let registrationCleanupInterval: TimeInterval = 600
    static func registrationCleanupDue(last: TimeInterval?, now: TimeInterval) -> Bool {
        guard let last else { return true }
        return now - last >= registrationCleanupInterval
    }
    /// What the clean-up found, for the diagnostics bundle.
    private(set) static var lastRegistrationNote = "not run this launch"

    /// What to do about this app's own registration, after a read of the
    /// registrations.
    enum OwnRegistrationStep: Equatable {
        /// Launch Services has the plug-in.
        case none
        /// The dump held no record at all: nothing can be told from it.
        case unreadable
        /// Not a copy under an Applications folder (a build folder, the
        /// Trash, a quarantined download running translocated). Registered
        /// by force it would be one more competing copy of the plug-in.
        case notInstalled
        /// The bundle is being written. Half a bundle registered is the
        /// likely cause of the missing plug-in in the first place: read
        /// again at a later look.
        case notWhole
        case register
    }

    /// `bundleWhole` is asked last and only when everything else says
    /// register: it validates the signature.
    static func ownRegistrationStep(_ copies: RegisteredCopies, dumpEmpty: Bool, installed: Bool,
                                    bundleWhole: () -> Bool) -> OwnRegistrationStep {
        if copies.ownRegistered { return .none }
        if dumpEmpty { return .unreadable }
        guard installed else { return .notInstalled }
        return bundleWhole() ? .register : .notWhole
    }

    /// Whether `pluginkit` lists `extensionID` from inside `bundlePath`.
    private static func plugInListed(_ extensionID: String, under bundlePath: String) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        task.arguments = ["-m", "-A", "-D", "-v", "-i", extensionID]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return plugInListing(String(decoding: data, as: UTF8.self), names: bundlePath)
    }

    /// A `pluginkit -m -v` listing names the plug-in's path at the end of
    /// its line (identifier, UUID, date, path; measured on macOS 27).
    static func plugInListing(_ listing: String, names bundlePath: String) -> Bool {
        listing.split(separator: "\n").contains { line in
            guard let slash = line.firstIndex(of: "/") else { return false }
            return isInside(path: String(line[slash...]).trimmingCharacters(in: .whitespaces), bundlePath: bundlePath)
        }
    }

    /// Unregisters copies whose files are gone, logs the others, and
    /// registers this copy again when Launch Services does not have its
    /// plug-in (`ownRegistrationStep`). WallpaperAgent notices a copy
    /// unregistered by itself (its extension list refreshes); after a
    /// registration it is restarted once (`ownPlugInRegisteredAgain`). At
    /// most every `registrationCleanupInterval`.
    @MainActor
    static func cleanUpStaleRegistrations(why: String) {
        guard !isTestHost,
              registrationCleanupDue(last: registrationCleanupAt, now: ProcessInfo.processInfo.systemUptime) else { return }
        registrationCleanupAt = ProcessInfo.processInfo.systemUptime
        let extensionID = Bundle(url: extensionBundleURL)?.bundleIdentifier ?? WallpaperControl.aerial4BundleID
        let ownBundlePath = Bundle.main.bundleURL.path
        let installed = isInstalled(path: ownBundlePath, roots: installedRoots)
        // A read that settled nothing does not use up the interval.
        let readAgainSoon = { DispatchQueue.main.async { registrationCleanupAt = nil } }
        DispatchQueue.global(qos: .utility).async {
            guard let dump = runLSRegister(["-dump"]), dump.exit == 0 else {
                warnLog("🔁 [ExtensionVersion] could not read the Launch Services registrations (\(why))")
                DispatchQueue.main.async { lastRegistrationNote = "could not read the registrations" }
                readAgainSoon()
                return
            }
            let copies = registeredCopies(inDump: dump.output, extensionID: extensionID, ownBundlePath: ownBundlePath,
                                          exists: { registeredCopyExists($0) })
            // Shortest first: unregistering an app drops the extension
            // nested in it.
            var removed = 0
            for path in copies.stale.sorted(by: { $0.count < $1.count }) {
                let result = runLSRegister(["-u", path])
                let done = result.map { unregisterSucceeded(exit: $0.exit, output: $0.output) } ?? false
                if done { removed += 1 }
                warnLog("🔁 [ExtensionVersion] \(done ? "unregistered" : "could not unregister") a copy whose files are gone: \(path) (\(why))")
            }
            if !copies.others.isEmpty {
                warnLog("🔁 [ExtensionVersion] other registered copies of the extension, which WallpaperAgent may use instead of this one: \(copies.others.joined(separator: ", "))")
            }
            var own = "registered"
            switch ownRegistrationStep(copies, dumpEmpty: !dump.output.contains("path:"), installed: installed, bundleWhole: bundleIsWhole) {
            case .none:
                if copies.stale.isEmpty, copies.others.isEmpty {
                    debugLog("🔁 [ExtensionVersion] Launch Services knows only this copy of the extension (\(why))")
                }
            case .unreadable:
                own = "the registrations read as empty"
                warnLog("🔁 [ExtensionVersion] the Launch Services registrations read as empty — nothing registered (\(why))")
                readAgainSoon()
            case .notInstalled:
                own = "no plug-in registered, left that way (not under an Applications folder)"
                debugLog("🔁 [ExtensionVersion] Launch Services does not have this copy's wallpaper plug-in; it is not under an Applications folder, so it is left that way: \(ownBundlePath) (\(why))")
            case .notWhole:
                own = "no plug-in registered, bundle still being written"
                warnLog("🔁 [ExtensionVersion] Launch Services does not have this app's wallpaper plug-in, and the app's bundle is still being written — not registered yet (\(why))")
                readAgainSoon()
            case .register:
                // -f: registered again although the bundle's date has not
                // changed, which is why opening the app did not do it.
                // -R: the extension inside it too.
                let ran = runLSRegister(["-f", "-R", ownBundlePath]).map { $0.exit == 0 } ?? false
                // lsregister's exit says only that it ran: pluginkit says
                // whether it worked.
                let listed = ran && plugInListed(extensionID, under: ownBundlePath)
                own = listed ? "plug-in was missing, registered again" : ran ? "plug-in was missing, registered again but still not listed" : "plug-in was missing, could not register"
                warnLog("🔁 [ExtensionVersion] Launch Services did not have this app's wallpaper plug-in — \(listed ? "registered the app again, and the plug-in is listed" : ran ? "registered the app again, but the plug-in is still not listed" : "could not register the app again"): \(ownBundlePath) (\(why))")
                if listed { DispatchQueue.main.async { ownPlugInRegisteredAgain() } } else { readAgainSoon() }
            }
            let note = "\(removed) of \(copies.stale.count) gone-file copies unregistered; other copies: \(copies.others.isEmpty ? "none" : copies.others.joined(separator: ", ")); this app: \(own)"
            DispatchQueue.main.async { lastRegistrationNote = note }
        }
    }

    // MARK: - Screen saver and lock state

    /// Seconds after a screen saver starts before a missing extension means
    /// it fell back to macOS's own (the agent starts ours in well under
    /// that).
    static let saverExtensionGrace: TimeInterval = 4

    /// Whether a screen saver that has just started is macOS's own instead
    /// of ours: Aerial is the screen saver (and not the wallpaper on the
    /// Spaces in front, where the extension would be running anyway), and
    /// no extension process exists.
    static func saverFellBack(ownership: MissingExtensionOwnership, extensionRunning: Bool) -> Bool {
        ownership.saver && !ownership.wallpaper && !extensionRunning
    }

    /// The screen saver is showing, per its start / stop notifications.
    private static var saverShowing = false

    /// Whether a WallpaperAgent restart would be seen by the user as their
    /// screen saver ending, or would run under the lock screen.
    @MainActor
    static var systemSessionBusyNow: Bool {
        if saverShowing { return true }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    private static var sessionObserversRegistered = false

    /// Called once at launch. Watches the screen saver's start (a start
    /// with no extension is a fall-back to macOS's own: clean up stale
    /// registrations) and the ends of the saver / lock session (a look the
    /// missing-extension check held for it is made then).
    @MainActor
    static func registerSaverFallbackCheck() {
        guard !isTestHost, !sessionObserversRegistered else { return }
        sessionObserversRegistered = true
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(forName: Notification.Name("com.apple.screensaver.didstart"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                saverShowing = true
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + saverExtensionGrace) {
                    let running = runningExtensionPID() != nil
                    guard !running else { return }
                    let ownership = missingExtensionOwnership(
                        store: try? PaperSaverKit.PaperSaver().readStore(),
                        onScreen: WallpaperControl.desktopTargetsNow(scope: .currentSpaces))
                    guard saverFellBack(ownership: ownership, extensionRunning: running) else { return }
                    DispatchQueue.main.async {
                        warnLog("🔁 [ExtensionVersion] the screen saver started and no extension process exists \(Int(saverExtensionGrace)) s later — macOS is showing its own; checking the registrations")
                        cleanUpStaleRegistrations(why: "the screen saver fell back to macOS's own")
                    }
                }
            }
        }
        for name in ["com.apple.screensaver.didstop", "com.apple.screenIsUnlocked"] {
            distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    if name == "com.apple.screensaver.didstop" { saverShowing = false }
                    sessionMayBeFree()
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { sessionMayBeFree() }
        }
    }
}
