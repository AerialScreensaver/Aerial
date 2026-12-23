//
//  WallpaperExtensionHealth.swift
//  Aerial Companion
//
//  "Is WallpaperAgent hosting the extension we shipped?"
//
//  After an app update the agent keeps running the OLD appex process
//  until it is restarted — beta users were asked to `killall
//  WallpaperAgent` by hand. The extension echoes its launch-time
//  identity (version / build / executable mtime) in every
//  wallpaper-status.json write; at startup Companion compares that with
//  the appex bundled inside itself and, on a mismatch, restarts the
//  agent — once per installed build, so a restart that doesn't fix it
//  (the agent hosting ANOTHER copy of Aerial, e.g. one in the Trash)
//  can't loop. Settings → Wallpaper carries the manual button for those
//  cases, and the diagnostics bundle prints the same verdict.
//

import AppKit
import CoreGraphics
import Darwin
import Foundation
import PaperSaverKit
import Security

enum WallpaperExtensionHealth {

    static let appexExecutableName = "Aerial4WallpaperExtension"

    /// Identity of the appex bundled inside THIS app — what the running
    /// extension reports once the agent has reloaded it. ExtensionKit
    /// extensions live in Contents/Extensions (not PlugIns).
    static let bundledIdentity: WallpaperExtensionIdentity = {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Extensions/\(appexExecutableName).appex")
        guard let bundle = Bundle(url: url) else { return WallpaperExtensionIdentity() }
        return WallpaperExtensionIdentity.of(bundle: bundle)
    }()

    // MARK: - Process forensics

    static func isAlive(pid: Int) -> Bool {
        pid > 0 && kill(pid_t(pid), 0) == 0
    }

    /// Executable path of a running process (same uid — no entitlement
    /// needed). Reveals WHICH copy of the appex the agent is hosting.
    static func hostedExecutablePath(pid: Int) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid_t(pid), &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    static func isOurAppex(path: String) -> Bool {
        URL(fileURLWithPath: path).lastPathComponent == appexExecutableName
    }

    /// True when `path` is inside this app's bundle. False means the
    /// agent is hosting a different copy of Aerial (Trash, DerivedData,
    /// a second install) — a restart alone won't change that.
    static func isInsideThisApp(path: String) -> Bool {
        isInside(path: path, bundlePath: Bundle.main.bundleURL.path)
    }

    /// Where an installed copy lives. Only such a copy is registered again
    /// when Launch Services has lost its plug-in (`ownRegistrationStep`).
    static var installedRoots: [String] { ["/Applications", NSHomeDirectory() + "/Applications"] }
    static func isInstalled(path: String, roots: [String]) -> Bool {
        roots.contains { isInside(path: path, bundlePath: $0) }
    }
    /// The same place, whichever way it is written: Launch Services
    /// records the resolved path.
    static func samePath(_ a: String, _ b: String) -> Bool {
        URL(fileURLWithPath: a).resolvingSymlinksInPath().path == URL(fileURLWithPath: b).resolvingSymlinksInPath().path
    }

    static func isInside(path: String, bundlePath: String) -> Bool {
        let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let resolvedBundle = URL(fileURLWithPath: bundlePath).resolvingSymlinksInPath().path
        return resolvedPath.hasPrefix(resolvedBundle + "/")
    }

    // MARK: - Verdict (Settings / diagnostics)

    enum Verdict {
        case notRunning
        /// Running, but its status predates the identity fields — an
        /// older build for sure.
        case unknownOlder
        case upToDate
        case mismatch
    }

    static func verdict(status: WallpaperStatusState?, isRunning: Bool) -> Verdict {
        guard isRunning, let status else { return .notRunning }
        let running = status.identity
        guard running.isKnown else { return .unknownOlder }
        return running.matches(bundledIdentity) ? .upToDate : .mismatch
    }

    // MARK: - Restart

    /// `killall WallpaperAgent` — the agent respawns, re-reads the
    /// wallpaper store and spawns a FRESH appex from the bundle on disk;
    /// the desktop shows the agent's cached snapshot for the gap. Same
    /// call PaperSaverKit makes after rewriting Index.plist, here without
    /// the plist rewrite. Companion is not sandboxed, so this is a plain
    /// same-uid signal. `completion` runs on the main queue once killall
    /// has exited (the respawn itself takes a further ~1-3 s).
    /// `completion` receives whether `killall` ran and exited 0.
    static func restartAgent(reason: String, completion: ((Bool) -> Void)? = nil) {
        debugLog("🔁 [ExtensionVersion] restarting WallpaperAgent (\(reason))")
        // Every restart we make is known to the missing-extension check,
        // which leaves the agent alone for a few seconds after one.
        AgentRestartLedger.shared.noteRestart()
        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            task.arguments = ["WallpaperAgent"]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = pipe
            var summary: String
            var succeeded = false
            do {
                try task.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                let output = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                summary = "exit=\(task.terminationStatus)" + (output.isEmpty ? "" : " output=\(output)")
                succeeded = task.terminationStatus == 0
            } catch {
                summary = "failed to launch killall: \(error)"
            }
            debugLog("🔁 [ExtensionVersion] killall WallpaperAgent → \(summary)")
            if let completion {
                let ok = succeeded
                DispatchQueue.main.async { completion(ok) }
            }
        }
    }

    /// UI-button variant of `restartAgent`: kill the agent, wait for the
    /// respawned appex to write its identity (~1 s; 3 s covers a slow
    /// disk), then re-read the status file so "running version" lines
    /// refresh. Callers gate their button on a local flag around the
    /// await. Shared by Settings → Wallpaper, the menu bar popover and
    /// the Home dashboard.
    ///
    /// One restart at a time for the whole app: `AgentRestartActivity`
    /// carries the in-flight flag, so a button in a view that was unmounted
    /// and remounted meanwhile (the popover) cannot start a second one.
    @MainActor
    static func restartAgentAndReload(reason: String) async {
        let activity = AgentRestartActivity.shared
        guard !activity.inFlight else {
            debugLog("🔁 [ExtensionVersion] restart already in flight — ignoring (\(reason))")
            return
        }
        activity.inFlight = true
        defer { activity.inFlight = false }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            restartAgent(reason: reason) { _ in continuation.resume() }
        }
        try? await Task.sleep(for: .seconds(3))
        WallpaperStatusMonitor.shared.reload()
    }

    // MARK: - Startup check

    /// Armed for ONE evaluation per app launch. Stays armed until a live
    /// extension is observed (fresh status, pid alive, pid is our appex)
    /// outside a saver/lock session — so a login-order race (extension
    /// spawning after the app) or a stale status file from the previous
    /// boot can't produce a verdict.
    private static var startupCheckPending = true

    /// Set by a startup restart; the first matching status afterwards
    /// logs `resolved` so a field log shows the fix took.
    private static var awaitingResolution = false

    /// How many times this launch a startup restart whose `killall` failed
    /// re-armed the check. Bounded, so a `killall` that can never work does
    /// not retry on every status read for the life of the app.
    private static var failedRestartRearms = 0
    private static let maxFailedRestartRearms = 3

    /// Called from `WallpaperStatusMonitor.reload()` on every status
    /// read (init, Darwin notification, 30 s tick).
    @MainActor
    static func evaluate(status: WallpaperStatusState, isRunning: Bool) {
        let running = status.identity

        if awaitingResolution, isRunning, running.matches(bundledIdentity) {
            awaitingResolution = false
            debugLog("🔁 [ExtensionVersion] resolved — running \(running) after restart (pid \(status.pid))")
            // The extension now runs a build that reads `Sources/macOS`;
            // the pre-rename folder is no longer read by anyone.
            SourceList.removeLegacyAppleMacFoldersIfNeeded()
        }

        guard startupCheckPending else { return }
        guard isRunning, isAlive(pid: status.pid),
              let hosted = hostedExecutablePath(pid: status.pid),
              isOurAppex(path: hosted)
        else { return }  // no live extension yet — keep the check armed
        guard !status.saverActive, !status.lockedActive else { return }
        startupCheckPending = false

        let expected = bundledIdentity
        guard expected.isKnown else {
            warnLog("🔁 [ExtensionVersion] cannot read the bundled appex identity — skipping the stale-extension check")
            return
        }
        if running.matches(expected) {
            debugLog("🔁 [ExtensionVersion] running \(running) matches bundled — no restart needed (pid \(status.pid))")
            SourceList.removeLegacyAppleMacFoldersIfNeeded()
            return
        }

        let runningDesc = running.isKnown ? "\(running)" : "unknown (pre-identity build)"
        let outside = isInsideThisApp(path: hosted) ? "" : " (OUTSIDE this app bundle)"
        if !startupRestartWanted(recordedRestart: Preferences.agentRestartedForIdentity,
                                 missingCheckRestartedFor: missingExtensionRestartedFor, expected: expected) {
            warnLog("🔁 [ExtensionVersion] mismatch persists after restart — running \(runningDesc) hosted at \(hosted)\(outside), bundled \(expected) — not restarting again; use Settings → Wallpaper → Restart Wallpaper Agent")
            return
        }
        Preferences.agentRestartedForIdentity = expected.description
        awaitingResolution = true
        debugLog("🔁 [ExtensionVersion] running \(runningDesc) hosted at \(hosted)\(outside) ≠ bundled \(expected) — restarting WallpaperAgent once for this build")
        restartAgent(reason: "stale extension after update") { succeeded in
            guard !succeeded else { return }
            // The restart never happened: the build must not count as
            // "restarted for", or the stale extension is never dealt
            // with. Put the record back and look again at the next status
            // read (30 s tick at the latest).
            MainActor.assumeIsolated {
                if Preferences.agentRestartedForIdentity == expected.description {
                    Preferences.agentRestartedForIdentity = nil
                }
                awaitingResolution = false
                failedRestartRearms += 1
                if failedRestartRearms <= maxFailedRestartRearms {
                    startupCheckPending = true
                    warnLog("🔁 [ExtensionVersion] killall WallpaperAgent failed — the stale-extension check stays armed (\(failedRestartRearms)/\(maxFailedRestartRearms))")
                } else {
                    warnLog("🔁 [ExtensionVersion] killall WallpaperAgent failed \(failedRestartRearms) times — giving up until the next launch; use Settings → Wallpaper → Restart Wallpaper Agent")
                }
            }
        }
    }
}

// MARK: - No extension running (after an update)
//
// Replacing the app bundle makes macOS end the running extension, and
// WallpaperAgent keeps its dead proxy: the desktop stays grey until the agent
// is restarted. `evaluate` above waits for a LIVE extension, so it never
// fires then. In screen-saver-only installs nothing looks wrong until the
// next screen saver, which falls back to Apple's. (From the Magic Window Air
// fork, 2026-11/12, trimmed: no respawn-window state machine, one follow-up
// look; the agent-busy and session holds are ours.)

extension WallpaperExtensionHealth {

    /// Tests are app-hosted and the app's startup runs under them: no
    /// timer, observer or `Process` of this check may start there.
    static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// Seconds after launch before a missing extension is believed. At
    /// login the agent may not have started it yet, so that launch waits a
    /// minute. Any other launch waits only long enough to be out of the
    /// launch's own way: the desktop is grey the whole time.
    static func missingExtensionGrace(loginLaunch: Bool) -> TimeInterval {
        loginLaunch ? 60 : 1
    }

    /// Seconds before looking again while the bundle is still being
    /// written, and how many times in a row it is waited for.
    static let missingExtensionHoldInterval: TimeInterval = 10
    static let missingExtensionUnsettledLooks = 60

    /// Seconds after the extension's process is seen to have gone while the
    /// app runs (its bundle replaced under it) before the check: time for
    /// the new one to be registered.
    static let missingExtensionExitGrace: TimeInterval = 5

    /// Seconds after a successful restart, as the wallpaper, before the one
    /// look that checks the extension came back: a restart made before the
    /// system has registered the new extension starts nothing.
    static let missingExtensionFollowUp: TimeInterval = 15

    /// Seconds the agent is left alone after any restart we know of, and
    /// how many looks in a row may be postponed for a busy agent.
    static let agentQuietPeriod: TimeInterval = 10
    static let agentBusyLooks = 12

    /// Restarts for a missing extension in any
    /// `missingExtensionRestartWindow` seconds. More would be a loop around
    /// an agent that cannot start it, or around an extension that starts
    /// and dies again, the desktop flashing at each. By time, never reset:
    /// an extension seen running for a moment does not wipe the count.
    static let missingExtensionRestartLimit = 3
    static let missingExtensionRestartWindow: TimeInterval = 3600

    /// How many of the restarts made at `times` still count at `now`
    /// (seconds on one clock).
    static func recentRestarts(_ times: [TimeInterval], now: TimeInterval) -> Int {
        times.filter { now - $0 < missingExtensionRestartWindow && now >= $0 }.count
    }

    /// Whether the app was updated since the last check that settled: the
    /// bundled extension's identity is known and is not the one recorded
    /// then. A first launch of a build with this check counts.
    static func updatedSinceLastCheck(recorded: String?, bundled: WallpaperExtensionIdentity) -> Bool {
        bundled.isKnown && recorded != bundled.description
    }

    /// Whether the stale-extension startup check (`evaluate`) has restarted
    /// the agent for the bundled build (`recorded` is
    /// `agentRestartedForIdentity`). For the screen saver that restart is
    /// the one an update needs.
    static func restartedForBuild(recorded: String?, bundled: WallpaperExtensionIdentity) -> Bool {
        bundled.isKnown && recorded == bundled.description
    }

    /// Whether the startup check should restart for `expected`: not when it
    /// already did, and not when the missing-extension check has just
    /// restarted the agent for that build in this launch.
    static func startupRestartWanted(recordedRestart: String?, missingCheckRestartedFor: String?,
                                     expected: WallpaperExtensionIdentity) -> Bool {
        recordedRestart != expected.description && missingCheckRestartedFor != expected.description
    }

    /// What one look for the extension found.
    struct MissingExtensionLook: Equatable {
        /// A process of this user's extension exists.
        var running = false
        /// Aerial is the desktop wallpaper on a Space in front; or, when it
        /// is not, the screen saver.
        var wallpaper = false
        var saver = false
        /// The bundled extension's identity could be read, and it is not
        /// the one recorded.
        var identityKnown = true
        var updated = false
        /// The startup check has restarted the agent for this build.
        var restartedForBuild = false
        /// The bundle may be in the middle of being replaced (the extension
        /// ended under the running app), and whether it is whole.
        var bundleMayBeChanging = false
        var bundleWhole = true
        var displayAsleep = false
        /// A wallpaper-store write of ours or a user restart is in flight,
        /// or the agent was restarted moments ago: it is still respawning
        /// the extension, and a kill now would also undo a store write.
        var agentBusy = false
        /// The screen saver is showing or the screen is locked: a restart
        /// would end the running screen saver.
        var sessionBusy = false
        /// Restarts made in the last hour, looks in a row that found the
        /// bundle not whole, and looks in a row postponed for a busy agent.
        var restarts = 0
        var unsettledLooks = 0
        var busyLooks = 0
    }

    /// What to do after a look.
    enum MissingExtensionStep: Equatable {
        /// Nothing more. `settled`: the build may be recorded as dealt with.
        case stop(settled: Bool, why: String)
        /// The bundle is still being written: look again in
        /// `missingExtensionHoldInterval`.
        case lookAgain
        /// The agent is busy: look again once it has had its quiet period.
        case waitForAgent
        /// The display is asleep: look again when it wakes.
        case waitForWake
        /// The screen saver is showing or the screen is locked: look again
        /// when that ends.
        case waitForSession
        case restart
    }

    /// The whole decision, in order. Pure, unit tested.
    ///
    /// As the desktop wallpaper a missing extension is always wrong:
    /// nothing is drawing the desktop. As the screen saver only, none
    /// running is the ordinary state between screen savers, so the agent is
    /// restarted once after each update, needed or not; left alone, the
    /// next screen saver would fall back to Apple's.
    static func missingExtensionStep(_ look: MissingExtensionLook) -> MissingExtensionStep {
        if look.running { return .stop(settled: true, why: "running") }
        guard look.wallpaper || look.saver else { return .stop(settled: true, why: "not ours") }
        let unsettled = look.bundleMayBeChanging && (!look.bundleWhole || !look.identityKnown)
        // Screen saver only with the bundle as it was: the screen saver
        // ended, nothing else.
        if !look.wallpaper, !unsettled, !look.updated { return .stop(settled: true, why: "not updated") }
        // Screen saver only, updated, and the startup check has restarted
        // the agent for this build: that is the update's restart.
        if !look.wallpaper, !unsettled, look.restartedForBuild {
            return .stop(settled: true, why: "already restarted for this build")
        }
        if look.agentBusy {
            return look.busyLooks < agentBusyLooks ? .waitForAgent : .stop(settled: false, why: "agent busy")
        }
        if look.restarts >= missingExtensionRestartLimit { return .stop(settled: false, why: "restart limit") }
        // A bundle that is not whole is waited for before anything is
        // decided from it: an extension started from half a bundle is
        // worse than a grey desktop.
        if unsettled {
            return look.unsettledLooks < missingExtensionUnsettledLooks ? .lookAgain : .stop(settled: false, why: "bundle never whole")
        }
        if look.displayAsleep { return .waitForWake }
        if look.sessionBusy { return .waitForSession }
        return .restart
    }

    /// Whether Aerial is the wallpaper or the screen saver, as the
    /// missing-extension check needs it, and what decided it (for the log).
    struct MissingExtensionOwnership: Equatable {
        var wallpaper: Bool
        var saver: Bool
        var detail: String
    }

    /// The wallpaper only where a display shows Aerial NOW (`onScreen`: the
    /// Space in front on each connected display): only that desktop can be
    /// grey for want of the extension. The screen saver store-wide. An
    /// unreadable store is not ours.
    static func missingExtensionOwnership(store: WallpaperStore?, onScreen: [StoreTarget]) -> MissingExtensionOwnership {
        guard let store else { return MissingExtensionOwnership(wallpaper: false, saver: false, detail: "wallpaper store unreadable") }
        let desktop = WallpaperControl.aerialDesktop(in: store, targets: onScreen)
        let saver = !desktop.isAerial
            && store.provider(of: .screensaver, in: .everywhere) == ChoiceProvider(rawValue: WallpaperControl.aerial4BundleID)
        return MissingExtensionOwnership(wallpaper: desktop.isAerial, saver: saver, detail: desktop.description)
    }

    /// Whether the bundle needs to be read through to judge it whole: only
    /// when it may be changing, nothing is running, and a restart could
    /// follow. Screen saver only with the recorded build is the ordinary
    /// end of a screen saver, and validating the bundle for each is waste.
    static func needsBundleCheck(_ look: MissingExtensionLook) -> Bool {
        guard look.bundleMayBeChanging, !look.running, look.wallpaper || look.saver else { return false }
        return look.wallpaper || look.updated || !look.identityKnown
    }

    static var extensionBundleURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Extensions/\(appexExecutableName).appex")
    }

    /// The extension at `url` as it is on disk now, read from its files.
    /// `bundledIdentity` is read once and `Bundle` keeps the Info.plist it
    /// first read; the bundle may have been replaced under the running app.
    static func identityOnDisk(extensionAt url: URL) -> WallpaperExtensionIdentity {
        var identity = WallpaperExtensionIdentity()
        let contents = url.appendingPathComponent("Contents")
        guard let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")) as? [String: Any] else { return identity }
        identity.version = info["CFBundleShortVersionString"] as? String ?? ""
        identity.build = info["CFBundleVersion"] as? String ?? ""
        let executable = contents.appendingPathComponent("MacOS/\(info["CFBundleExecutable"] as? String ?? appexExecutableName)")
        if let date = (try? FileManager.default.attributesOfItem(atPath: executable.path))?[.modificationDate] as? Date {
            identity.binaryModified = date.timeIntervalSince1970
        }
        return identity
    }

    static func bundledIdentityNow() -> WallpaperExtensionIdentity {
        identityOnDisk(extensionAt: extensionBundleURL)
    }

    /// Whether a bundle counts as written out. A signed app's bundle is
    /// whole exactly when its signature validates. An unsigned development
    /// build has no seal to ask, and is taken as whole when its two
    /// executables exist and have stopped changing.
    static func bundleWhole(appIsSigned: Bool, signatureValid: Bool, filesStable: Bool) -> Bool {
        appIsSigned ? signatureValid : filesStable
    }

    /// Whether this running app is signed (asked of the process: cheap).
    static let appIsSigned: Bool = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], nil) == errSecSuccess
    }()

    /// Whether the bundle at `app` validates against its signature, nested
    /// code included. Reads the whole bundle: not for the main thread.
    static func signatureValidates(app: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckNestedCode | kSecCSCheckAllArchitectures), nil) == errSecSuccess
    }

    /// Size and modification time of the app's and the extension's
    /// executables, or nil when one is missing.
    static func executablesSignature(app: URL = Bundle.main.bundleURL, extensionName: String = appexExecutableName) -> [String]? {
        let appName = (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleExecutable"] as? String
        guard let appName else { return nil }
        let files = ["Contents/MacOS/\(appName)",
                     "Contents/Extensions/\(extensionName).appex/Contents/MacOS/\(extensionName)"]
        var signature: [String] = []
        for file in files {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: app.appendingPathComponent(file).path),
                  let size = attributes[.size] as? NSNumber, let date = attributes[.modificationDate] as? Date else { return nil }
            signature.append("\(file):\(size):\(date.timeIntervalSince1970)")
        }
        return signature
    }

    /// Whether the app's bundle on disk is whole. Not for the main thread.
    static func bundleIsWhole() -> Bool {
        if appIsSigned {
            return bundleWhole(appIsSigned: true, signatureValid: signatureValidates(app: Bundle.main.bundleURL), filesStable: false)
        }
        guard let first = executablesSignature() else { return false }
        Thread.sleep(forTimeInterval: 1)
        return bundleWhole(appIsSigned: false, signatureValid: false, filesStable: executablesSignature() == first)
    }

    /// The user who owns a process, or nil when it cannot be read.
    static func owner(pid: pid_t) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_uid
    }

    /// Whether a process counts as this user's extension: its executable
    /// has the extension's name, in any copy of the app, and this user owns
    /// it. Another signed-in user's extension draws nothing here.
    static func isOurExtension(path: String?, owner: uid_t?, user: uid_t = getuid()) -> Bool {
        guard let path, isOurAppex(path: path) else { return false }
        return owner == user
    }

    /// A running process of this user's extension, or nil. Asks the system
    /// for the processes rather than trusting the status file, whose pid
    /// may be the one that was just ended.
    static func runningExtensionPID() -> pid_t? {
        // The count first: a fixed buffer would cut the list short on a
        // busy Mac, and an extension past the cut would look missing.
        let expected = proc_listallpids(nil, 0)
        guard expected > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(expected) + 64)
        let listed = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard listed > 0 else { return nil }
        return pids.prefix(min(Int(listed), pids.count)).first { pid in
            pid > 0 && isOurExtension(path: hostedExecutablePath(pid: Int(pid)), owner: owner(pid: pid))
        }
    }

    /// Whether the process a status file names is alive and is the extension.
    static func isLiveExtension(pid: Int) -> Bool {
        isAlive(pid: pid) && hostedExecutablePath(pid: pid).map(isOurAppex(path:)) == true
    }

    /// Seconds on a clock that keeps counting while the Mac sleeps, unlike
    /// `systemUptime`: a restart just before the lid closed is not "just
    /// now" after it opens.
    static func secondsIncludingSleep() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    /// What one look reads from the system: the live answers, or others in
    /// a test.
    struct MissingExtensionReads {
        var runningPID: () -> pid_t?
        var ownership: () -> MissingExtensionOwnership
        var bundled: () -> WallpaperExtensionIdentity
        var bundleWhole: () -> Bool
        var displayAsleep: () -> Bool

        static var live: MissingExtensionReads {
            MissingExtensionReads(
                runningPID: runningExtensionPID,
                ownership: {
                    missingExtensionOwnership(store: try? PaperSaverKit.PaperSaver().readStore(),
                                              onScreen: WallpaperControl.desktopTargetsNow(scope: .currentSpaces))
                },
                bundled: bundledIdentityNow,
                bundleWhole: bundleIsWhole,
                displayAsleep: { CGDisplayIsAsleep(CGMainDisplayID()) != 0 })
        }
    }

    /// One look, read at the moment it is made. `restartedForBuild`,
    /// `agentBusy` and `sessionBusy` are left for the main queue, where
    /// their records are written.
    static func missingExtensionLookNow(recorded: String?, restarts: Int, unsettledLooks: Int, busyLooks: Int,
                                        bundleMayBeChanging: Bool, reads: MissingExtensionReads)
        -> (look: MissingExtensionLook, bundled: WallpaperExtensionIdentity, running: pid_t?, ownership: String) {
        var look = MissingExtensionLook(restarts: restarts, unsettledLooks: unsettledLooks, busyLooks: busyLooks)
        look.bundleMayBeChanging = bundleMayBeChanging
        let running = reads.runningPID()
        look.running = running != nil
        // The wallpaper store is read only when it matters.
        let owned = running != nil ? nil : reads.ownership()
        look.wallpaper = owned?.wallpaper ?? false
        look.saver = owned?.saver ?? false
        let bundled = reads.bundled()
        look.identityKnown = bundled.isKnown
        look.updated = updatedSinceLastCheck(recorded: recorded, bundled: bundled)
        look.bundleWhole = !needsBundleCheck(look) || reads.bundleWhole()
        look.displayAsleep = reads.displayAsleep()
        return (look, bundled, running, owned?.detail ?? "extension running")
    }

    // MARK: Runtime (main queue)

    /// When each restart for a missing extension was made (system uptime).
    private static var missingExtensionRestartTimes: [TimeInterval] = []
    static var missingExtensionRestartsThisHour: Int {
        recentRestarts(missingExtensionRestartTimes, now: ProcessInfo.processInfo.systemUptime)
    }
    private static var missingExtensionCheckRunning = false

    /// Which run of looks and restarts is the one in force. A look waits
    /// with the restart count it was given, and a restart's callback
    /// schedules the next look: when the plug-in is registered again
    /// meanwhile (`ownPlugInRegisteredAgain`), those belong to a state that
    /// is gone. Left to run, a look due just after the repair's restart
    /// restarted the agent again under the extension it was starting, or
    /// gave up on a count the repair had just cleared. `supersede` ends the
    /// run; a look or callback of an earlier one does nothing.
    struct CheckSequence: Equatable {
        private(set) var current = 0
        mutating func supersede() { current += 1 }
        func isCurrent(_ sequence: Int) -> Bool { sequence == current }
    }
    private static var missingExtensionSequence = CheckSequence()
    /// A restart is owed to a plug-in registered again while the screen
    /// saver was showing or the screen was locked.
    private static var plugInRestartOwed = false
    /// The build a missing-extension restart in this launch went through
    /// for. The startup check does not restart again for it.
    fileprivate(set) static var missingExtensionRestartedFor: String?
    private static var missingExtensionUnsettled = 0
    private static var missingExtensionBusyLooks = 0
    private static var missingExtensionHoldLogged = false
    private static var wakeObserver: NSObjectProtocol?
    /// A look is waiting for the screen saver or the lock screen to end.
    private static var sessionLookPending: (when: String, bundleMayBeChanging: Bool)?
    /// The extension's process being watched for its exit, and the watch.
    private static var watchedExtension: (pid: Int, source: DispatchSourceProcess)?
    /// Whether the last status read found the extension's process alive.
    private static var extensionWasAlive = false
    /// What the last look found, for the diagnostics bundle.
    private(set) static var lastMissingExtensionNote = "no look yet"

    /// Called once at launch. After the grace period, restarts the agent
    /// when no extension process exists and `missingExtensionStep` says so.
    @MainActor
    static func scheduleMissingExtensionCheck(loginLaunch: Bool) {
        // The app was launched from this bundle, so it is whole.
        checkForMissingExtension(after: missingExtensionGrace(loginLaunch: loginLaunch), when: "after launch", bundleMayBeChanging: false)
    }

    /// Called at every status read with the pid the status file names. The
    /// extension's process going while the app runs is ordinary in screen
    /// saver only (the screen saver ended), and otherwise means the bundle
    /// was replaced under the app: checked like a launch, once the new
    /// bundle is whole. A live process is also watched for its exit, since
    /// status reads come only every 30 s once the extension has stopped
    /// sending them.
    @MainActor
    static func noteExtensionProcess(pid: Int) {
        guard !isTestHost else { return }
        // Still the extension: a pid is reused.
        let alive = isLiveExtension(pid: pid)
        if alive { watchExtension(pid: pid) }
        extensionProcess(alive: alive)
    }

    @MainActor
    private static func extensionProcess(alive: Bool) {
        defer { extensionWasAlive = alive }
        guard extensionWasAlive, !alive else { return }
        missingExtensionUnsettled = 0
        missingExtensionBusyLooks = 0
        missingExtensionHoldLogged = false
        checkForMissingExtension(after: missingExtensionExitGrace, when: "after its process ended", bundleMayBeChanging: true)
    }

    @MainActor
    private static func watchExtension(pid: Int) {
        guard watchedExtension?.pid != pid else { return }
        watchedExtension?.source.cancel()
        let source = DispatchSource.makeProcessSource(identifier: pid_t(pid), eventMask: .exit, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                guard watchedExtension?.pid == pid else { return }
                watchedExtension?.source.cancel()
                watchedExtension = nil
                extensionProcess(alive: false)
            }
        }
        watchedExtension = (pid, source)
        source.resume()
    }

    /// The screen saver stopped, the screen was unlocked or the display
    /// woke: a look that was waiting for the session is made now.
    @MainActor
    static func sessionMayBeFree() {
        // It looks at the session itself, and stays owed if this was not
        // the end of it.
        if plugInRestartOwed { ownPlugInRegisteredAgain() }
        guard let pending = sessionLookPending else { return }
        sessionLookPending = nil
        checkForMissingExtension(after: missingExtensionGrace(loginLaunch: false), when: pending.when,
                                 bundleMayBeChanging: pending.bundleMayBeChanging)
    }

    @MainActor
    private static func checkForMissingExtension(after delay: TimeInterval, when: String, bundleMayBeChanging: Bool) {
        guard !isTestHost, !missingExtensionCheckRunning else { return }
        missingExtensionCheckRunning = true
        let sequence = missingExtensionSequence.current
        let restarts = missingExtensionRestartsThisHour
        let unsettledLooks = missingExtensionUnsettled, busyLooks = missingExtensionBusyLooks
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            // Read when the look is made, not when it was scheduled: a
            // selection confirmed just before records the build.
            let recorded = Preferences.agentCheckedForIdentity
            var (look, bundled, running, ownership) = missingExtensionLookNow(
                recorded: recorded, restarts: restarts, unsettledLooks: unsettledLooks, busyLooks: busyLooks,
                bundleMayBeChanging: bundleMayBeChanging, reads: .live)
            DispatchQueue.main.async {
                // Before anything shared is touched: the running flag may
                // be a newer look's.
                guard missingExtensionSequence.isCurrent(sequence) else { return }
                missingExtensionCheckRunning = false
                // Decided here, with the records as they are now.
                look.restartedForBuild = restartedForBuild(recorded: Preferences.agentRestartedForIdentity, bundled: bundled)
                look.agentBusy = AgentRestartLedger.shared.agentBusy(userRestartInFlight: AgentRestartActivity.shared.inFlight)
                look.sessionBusy = systemSessionBusyNow
                let step = missingExtensionStep(look)
                if step != .waitForAgent { missingExtensionBusyLooks = 0 }
                switch step {
                case .stop(let settled, let why):
                    if settled, look.updated { Preferences.agentCheckedForIdentity = bundled.description }
                    if !settled {
                        lastMissingExtensionNote = "gave up \(when): \(why)"
                        warnLog("🔁 [ExtensionVersion] still no extension process \(when) (\(why), \(missingExtensionRestartsThisHour) restart(s) this hour) — giving up for now; use Settings → Wallpaper → Restart Wallpaper Agent")
                    } else if look.running {
                        lastMissingExtensionNote = "running \(when)"
                        if missingExtensionRestartsThisHour > 0 {
                            debugLog("🔁 [ExtensionVersion] the extension is running after \(missingExtensionRestartsThisHour) restart(s) (pid \(running ?? 0))")
                        }
                    } else {
                        lastMissingExtensionNote = "nothing to restart \(when): \(why) [\(ownership)]"
                        debugLog("🔁 [ExtensionVersion] no extension process \(when) (\(why); wallpaper ours: \(look.wallpaper) [\(ownership)], screen saver ours: \(look.saver), updated: \(look.updated)) — nothing to restart")
                    }
                case .lookAgain:
                    missingExtensionUnsettled += 1
                    if !missingExtensionHoldLogged {
                        missingExtensionHoldLogged = true
                        debugLog("🔁 [ExtensionVersion] no extension process \(when); the app's bundle is still being written — looking every \(Int(missingExtensionHoldInterval)) s")
                    }
                    checkForMissingExtension(after: missingExtensionHoldInterval, when: when, bundleMayBeChanging: bundleMayBeChanging)
                case .waitForAgent:
                    missingExtensionBusyLooks += 1
                    let wait = max(2, AgentRestartLedger.shared.quietRemaining())
                    debugLog("🔁 [ExtensionVersion] no extension process \(when); WallpaperAgent was just restarted or a wallpaper change is in progress — looking again in \(Int(wait)) s")
                    checkForMissingExtension(after: wait, when: when, bundleMayBeChanging: bundleMayBeChanging)
                case .waitForWake:
                    guard wakeObserver == nil else { return }
                    debugLog("🔁 [ExtensionVersion] no extension process \(when); the display is asleep — looking again when it wakes")
                    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                        forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
                        MainActor.assumeIsolated {
                            if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
                            wakeObserver = nil
                            checkForMissingExtension(after: missingExtensionGrace(loginLaunch: false), when: "after the display woke",
                                                     bundleMayBeChanging: bundleMayBeChanging)
                        }
                    }
                case .waitForSession:
                    if sessionLookPending == nil {
                        debugLog("🔁 [ExtensionVersion] no extension process \(when); the screen saver is showing or the screen is locked — no restart until that ends")
                    }
                    sessionLookPending = ("after the screen saver or lock screen ended", bundleMayBeChanging)
                case .restart:
                    missingExtensionRestartTimes.append(ProcessInfo.processInfo.systemUptime)
                    missingExtensionUnsettled = 0
                    let number = missingExtensionRestartsThisHour
                    let why = look.wallpaper ? "while Aerial is the wallpaper" : "after an update, with Aerial as the screen saver"
                    lastMissingExtensionNote = "restart \(number) \(when) \(why) [\(ownership)]"
                    warnLog("🔁 [ExtensionVersion] no extension process \(when) \(why) (\(ownership)) — restarting WallpaperAgent (\(number) of \(missingExtensionRestartLimit) in an hour)")
                    // A copy whose files are gone may be what WallpaperAgent
                    // is failing to launch.
                    cleanUpStaleRegistrations(why: "no extension process \(when)")
                    missingExtensionCheckRunning = true
                    restartAgent(reason: look.wallpaper ? "no extension running" : "update with the screen saver selected") { succeeded in
                        MainActor.assumeIsolated {
                            // What the restart itself did is recorded
                            // whichever run it was for; the follow-up look
                            // is this run's, none when the run has ended.
                            if succeeded { missingExtensionRestartedFor = bundled.description }
                            guard missingExtensionSequence.isCurrent(sequence) else { return }
                            missingExtensionCheckRunning = false
                            // As the screen saver nothing will appear until
                            // one starts, so the restart is taken at its
                            // word. As the wallpaper the extension must now
                            // appear: one look, which records the build
                            // once it finds it running (and restarts again,
                            // within the limit, if it does not).
                            if look.updated, succeeded, !look.wallpaper {
                                Preferences.agentCheckedForIdentity = bundled.description
                            }
                            if look.wallpaper, succeeded {
                                checkForMissingExtension(after: missingExtensionFollowUp,
                                                         when: "\(Int(missingExtensionFollowUp)) s after restart \(number)",
                                                         bundleMayBeChanging: bundleMayBeChanging)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Launch Services has this app's plug-in again
    /// (`cleanUpStaleRegistrations`). Every restart made before this was
    /// for nothing (the agent had no plug-in to start), and they may have
    /// used up the hour's three: the count starts again, the agent is
    /// restarted once now, since whether it notices a new registration by
    /// itself is not established, and the usual look follows. Not while
    /// the screen saver shows or the screen is locked, where a restart ends
    /// what is showing: it is owed and made when that ends
    /// (`sessionMayBeFree`).
    @MainActor
    static func ownPlugInRegisteredAgain() {
        missingExtensionRestartTimes = []
        // The looks and restarts under way were for an app with no
        // plug-in: ended, with their count, before they can restart the
        // agent again or give up.
        missingExtensionSequence.supersede()
        missingExtensionCheckRunning = false
        guard !systemSessionBusyNow else {
            // The usual way in from the screen saver's fall-back check,
            // which runs while macOS shows its own.
            plugInRestartOwed = true
            debugLog("🔁 [ExtensionVersion] plug-in registered again; the screen saver is showing or the screen is locked — the restart waits for that to end")
            return
        }
        plugInRestartOwed = false
        // Held as the usual restart holds it, so that no other look starts
        // while killall runs.
        missingExtensionCheckRunning = true
        let sequence = missingExtensionSequence.current
        restartAgent(reason: "wallpaper plug-in registered again") { _ in
            MainActor.assumeIsolated {
                guard missingExtensionSequence.isCurrent(sequence) else { return }
                missingExtensionCheckRunning = false
                checkForMissingExtension(after: missingExtensionFollowUp,
                                         when: "\(Int(missingExtensionFollowUp)) s after the plug-in was registered again",
                                         bundleMayBeChanging: false)
            }
        }
    }

    /// A confirmed selection of ours restarted the agent with the bundled
    /// build, which is the one restart an update needs in screen saver
    /// only: record the build as checked. Without this, a first install was
    /// followed seconds later by a second restart.
    static func noteSelectionRestartedAgent() {
        guard !isTestHost else { return }
        DispatchQueue.global(qos: .utility).async {
            let bundled = bundledIdentityNow()
            guard bundled.isKnown else { return }
            DispatchQueue.main.async { Preferences.agentCheckedForIdentity = bundled.description }
        }
    }
}

/// What we know about restarts of WallpaperAgent, for the missing-extension
/// check: it must not kill an agent that was restarted moments ago (it is
/// still respawning the extension) or that PaperSaverKit is in the middle of
/// restarting and verifying for a wallpaper-store write (a kill then makes
/// the write roll back). Any thread.
final class AgentRestartLedger: @unchecked Sendable {
    static let shared = AgentRestartLedger()

    private let lock = NSLock()
    private var lastRestartAt: TimeInterval?
    private var storeWrites = 0
    private let clock: () -> TimeInterval

    init(clock: @escaping () -> TimeInterval = WallpaperExtensionHealth.secondsIncludingSleep) {
        self.clock = clock
    }

    /// A restart of the agent is being made now.
    func noteRestart() {
        lock.withLock { lastRestartAt = clock() }
    }

    /// A wallpaper-store write of ours (which restarts the agent, waits for
    /// it and verifies) begins / has ended.
    func beginStoreWrite() {
        lock.withLock { storeWrites += 1; lastRestartAt = clock() }
    }

    func endStoreWrite() {
        lock.withLock { storeWrites = max(0, storeWrites - 1); lastRestartAt = clock() }
    }

    /// Seconds left of the quiet period after the last restart we know of.
    func quietRemaining() -> TimeInterval {
        lock.withLock {
            guard let lastRestartAt else { return 0 }
            return max(0, WallpaperExtensionHealth.agentQuietPeriod - (clock() - lastRestartAt))
        }
    }

    func agentBusy(userRestartInFlight: Bool) -> Bool {
        if userRestartInFlight { return true }
        let writing = lock.withLock { storeWrites > 0 }
        return writing || quietRemaining() > 0
    }
}

/// Whether a user-requested WallpaperAgent restart is running. Process-wide
/// so every restart button (popover, Settings → Wallpaper, Home) shows the
/// same state, whatever view was mounted when it started.
@MainActor
final class AgentRestartActivity: ObservableObject {
    static let shared = AgentRestartActivity()
    @Published fileprivate(set) var inFlight = false
}
