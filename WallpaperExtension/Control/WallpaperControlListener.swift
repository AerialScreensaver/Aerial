//
//  WallpaperControlListener.swift
//  Extension-side subscriber for the Companion → wallpaper control
//  channel.
//
//  Companion mutates `wallpaper-control.json` and posts the
//  `com.glouel.aerial.wallpaper-control` Darwin notification. We
//  wake, re-read, diff against the last state we applied, and
//  dispatch deltas:
//
//    - speed change            → setNominalRate on all SharedRenderers
//    - per-screen advanceCounter→ advanceNow on that SharedRenderer
//    - per-screen regressCounter→ regressNow on that SharedRenderer
//    - playlistGeneration      → ExtensionVideoLoader.reload + advanceNow
//    - timeSettingsGeneration  → settings reload + slice rule re-evaluation
//
//  Reconciliation is idempotent (last-applied version check), so
//  process respawns and duplicate notifications are no-op.
//

import Foundation

final class WallpaperControlListener: @unchecked Sendable {
    static let shared = WallpaperControlListener()

    private let lock = NSLock()
    private var lastApplied: WallpaperControlState
    /// The Companion's `systemAsleep` flag, masked by a host full wake
    /// (`hostDidWake`) so a late (or missing: Companion killed mid-sleep)
    /// didWake write can't hold the wallpaper paused. Updated in the SAME
    /// `lock` section that adopts a control state, so the mask and
    /// `lastApplied` never disagree. Guarded by `lock`.
    private var sleepState: SystemSleepPauseState
    /// Orders every "read the Companion pause state, push it to the
    /// renderers" pair: the control deltas (Darwin notification thread),
    /// the host wake (XPC thread) and a fresh renderer's seed (handler
    /// queue). Without it a wake landing between a reconcile's adoption
    /// and its push ended paused on `.systemSleep` with nobody left to
    /// lift it, and a seed could enqueue a stale set behind a delta. Held
    /// only around renderer calls, which all hop to the renderer's queue
    /// (never blocks). Order: `pausePushLock` → `lock`, never the reverse.
    private let pausePushLock = NSLock()

    private init() {
        // Read whatever Companion wrote during a prior session. Counts
        // as our baseline — we don't replay actions on cold start.
        let initial = JSONPreferencesStore.shared.read(
            WallpaperControlState.self,
            from: WallpaperControlState.fileURL
        ) ?? WallpaperControlState()
        self.lastApplied = initial
        self.sleepState = SystemSleepPauseState(companionAsleep: initial.systemAsleep)

        registerDarwinObserver()
        debugLog("[WallpaperControl] init — baseline version=\(initial.version), speed=\(initial.speed)")
    }

    // MARK: - Public: queried by the handler on each fresh SharedRenderer

    /// Current speed Companion wants. Cold-start acquires use this to
    /// init the renderer at the right rate (otherwise a respawn would
    /// reset to the 0.125 default until the next notification).
    var currentSpeed: Double {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.speed
    }

    /// Current pause flag Companion wants. Cold-start acquires use
    /// this to spin up a fresh renderer in the right play/pause state
    /// (a respawn would otherwise start playing until the next
    /// notification arrived).
    var currentPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.paused
    }

    /// Whether Aerial is the system desktop wallpaper (Companion reads
    /// the wallpaper store). Screensaver-only installs report false —
    /// every idle acquire is then the saver, and the desktop-side pause
    /// flags are ignored.
    var currentDesktopWallpaperActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.desktopWallpaperActive
    }

    /// The user/coverage pause inputs a renderer should honour right now
    /// (`WallpaperControlState.effectivePauseInputs`), one lock take.
    func effectivePauseInputs(rendererKey: String) -> (user: Bool, coverage: Bool) {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.effectivePauseInputs(rendererKey: rendererKey, isBroadcast: rendererKey == broadcastRendererKey)
    }

    /// Battery-pause flag Companion wants. Cold-start acquires seed the
    /// renderer's `.battery` reason from this.
    var currentBatteryPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.batteryPaused
    }

    /// Thermal/Low Power Mode pause flag Companion wants. Cold-start
    /// acquires seed the renderer's `.thermal` reason from this.
    var currentThermalPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.thermalPaused
    }

    /// Camera-in-use pause flag Companion wants. Cold-start acquires
    /// seed the renderer's `.camera` reason from this.
    var currentCameraPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.cameraPaused
    }

    /// Whether the system is in its sleep span (Companion willSleep →
    /// didWake), masked by a host full-wake. Acquires during a dark wake
    /// seed the renderer's FORCE `.systemSleep` reason from this (💤).
    var currentSystemAsleep: Bool {
        lock.lock(); defer { lock.unlock() }
        return sleepState.isAsleep
    }

    /// Run a "read the pause state, push it to a renderer" pair in order
    /// with the control deltas and the host wake (see `pausePushLock`).
    /// For a fresh renderer's seed.
    func withPausePushOrdering<T>(_ body: () -> T) -> T {
        pausePushLock.lock(); defer { pausePushLock.unlock() }
        return body()
    }

    /// The host reported a full wake (`hostDidWake`). Lift the sleep
    /// pause now instead of waiting for the Companion's didWake write.
    func noteHostDidWake() {
        pausePushLock.lock(); defer { pausePushLock.unlock() }
        let wasAsleep: Bool = lock.withLock {
            let was = sleepState.isAsleep
            sleepState.noteHostDidWake()
            return was
        }
        guard wasAsleep else { return }
        debugLog("💤 [WallpaperControl] hostDidWake — lifting system-sleep pause ahead of Companion")
        forEachRenderer { $0.renderer.resume(reason: .systemSleep) }
    }

    /// Version of the last-applied control state — echoed into the
    /// status file so the Companion can detect a deaf extension and
    /// re-post the control notification.
    var lastAppliedVersion: Int {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.version
    }

    /// Whether motion smoothing for videos under 240 FPS is switched on
    /// (Settings › Advanced). Any thread.
    var currentMotionSmoothing: Bool {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.motionSmoothingEnabled
    }

    /// How a Slowdown landing is shaped, from the method chosen in
    /// Settings; everything else is `SlowdownCrossfade.Tuning`'s own.
    var currentSmoothingTuning: SlowdownCrossfade.Tuning {
        lock.lock(); defer { lock.unlock() }
        return SlowdownCrossfade.Tuning(method: lastApplied.motionSmoothingMethodValue)
    }

    /// "Slow down at transitions". Any thread.
    var currentSlowdownAtTransitions: Bool {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.slowdownAtTransitionsEnabled
    }

    /// "Keep full-quality smoothing on battery". Any thread.
    var currentSmoothingOnBattery: Bool {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.motionSmoothingOnBatteryEnabled
    }

    /// Transition config Companion wants. Cold-start acquires seed
    /// fresh renderers with this (a respawn would otherwise run the
    /// defaults until the next notification).
    var currentTransitionConfig: TransitionConfig {
        lock.lock(); defer { lock.unlock() }
        return TransitionConfig(
            style: lastApplied.transitionStyleValue,
            duration: lastApplied.transitionDuration
        )
    }

    /// "Play audio from videos" flag Companion wants. Cold-start
    /// acquires seed fresh renderers from this (combined with the
    /// audio-owner policy in the handler).
    var currentAudioEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.audioEnabled
    }

    /// Audio volume (0...1) Companion wants.
    var currentAudioVolume: Double {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.audioVolume
    }

    /// Per-screen dock/menubar insets relayed by Companion (screen UUID
    /// → [top, leading, bottom, trailing]). Preferred over local
    /// NSScreen measurement, which is frozen at first access in an
    /// appex. Read by overlay drivers at creation and on refresh.
    var currentDockInsets: [String: [Double]] {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.dockInsets
    }

    /// "Menu bar background" style Companion wants.
    var currentMenuBarBackground: MenuBarBackgroundStyle {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.menuBarBackgroundValue
    }

    /// Tint strength Companion wants for the blur styles (nil = default).
    var currentMenuBarBlurStrength: Double? {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.menuBarBlurStrength
    }

    /// Blur amount Companion wants for the blur styles (nil = default).
    var currentMenuBarBlurAmount: Double? {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.menuBarBlurAmount
    }

    /// Per-screen menu bar geometry relayed by Companion (screen UUID →
    /// height incl. notch; 0 = no permanent menu bar on that screen).
    var currentMenuBarGeometry: [String: MenuBarGeometry] {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.menuBarGeometry
    }

    /// Screen UUIDs auto-paused (window coverage) per the last-applied
    /// control state. Read by the status reporter for the dashboard echo.
    func autoPausedScreens() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return lastApplied.screens.filter { $0.value.autoPaused }.map { $0.key }
    }

    /// Whether the auto-pause signal applies to a renderer scope. For a
    /// per-screen renderer the key IS the screen UUID; the broadcast
    /// renderer is auto-paused while ANY screen is covered.
    func isAutoPausedScope(_ rendererKey: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if rendererKey == broadcastRendererKey {
            return lastApplied.screens.values.contains { $0.autoPaused }
        }
        return lastApplied.screens[rendererKey]?.autoPaused ?? false
    }

    // MARK: - Darwin notification

    private func registerDarwinObserver() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center, observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let listener = Unmanaged<WallpaperControlListener>.fromOpaque(observer).takeUnretainedValue()
                listener.reconcile()
            },
            WallpaperControlState.darwinNotificationName as CFString,
            nil, .deliverImmediately
        )
    }

    // MARK: - Reconcile

    private func reconcile() {
        let fresh: WallpaperControlState
        if let loaded = JSONPreferencesStore.shared.read(
            WallpaperControlState.self,
            from: WallpaperControlState.fileURL
        ) {
            fresh = loaded
        } else {
            debugLog("[WallpaperControl] reconcile: file missing/unreadable; skipping")
            return
        }

        let previous: WallpaperControlState = lock.withLock {
            let prev = lastApplied
            if fresh.version != prev.version {
                // Same section as the adoption: a Companion sleep CHANGE
                // drops the host-wake mask, on the lineage-reset path too.
                sleepState.update(companionAsleep: fresh.systemAsleep)
                lastApplied = fresh
            }
            return prev
        }

        if fresh.version == previous.version {
            // Re-delivered notification for a state we already applied.
            return
        }

        if fresh.version < previous.version {
            // The writer's version lineage went BACKWARDS (a new
            // Companion instance, an external edit, a restored file).
            // The old strict gate went silently deaf here until the
            // counter caught back up. Instead: adopt the fresh state as
            // the new baseline (done above), skip counter/generation
            // actions (they would spuriously re-fire on adoption), and
            // push the ABSOLUTE state to the live renderers.
            debugLog("⚠️ [WallpaperControl] lineage reset v\(previous.version) → v\(fresh.version) — re-baselined")
            resyncAbsoluteState()
            writeWallpaperStatus(reason: "rebaseline")
            return
        }

        debugLog("[WallpaperControl] reconcile v\(previous.version) → v\(fresh.version)")
        // Any accepted control change (resume, speed, jump…) may set
        // frames moving — restore idle presenters to vsync first so the
        // mirror doesn't show the first second at the 1 Hz poll rate.
        wakeContentsSwapPresenters()
        applyDeltas(from: previous, to: fresh)
        dumpTopology(reason: "control-reconcile v\(fresh.version)")
        writeWallpaperStatus(reason: "reconcile")
    }

    /// Push the last-applied ABSOLUTE state (speed, transition, pause
    /// reasons) to every live renderer — used after a lineage
    /// re-baseline so renderers don't run stale values until the next
    /// legit write. Counters/generations are deliberately NOT replayed.
    private func resyncAbsoluteState() {
        wakeContentsSwapPresenters()
        pausePushLock.lock(); defer { pausePushLock.unlock() }
        let (state, systemAsleep) = lock.withLock { (lastApplied, sleepState.isAsleep) }
        let config = TransitionConfig(
            style: state.transitionStyleValue,
            duration: state.transitionDuration
        )
        forEachRenderer { shared in
            shared.renderer.setNominalRate(state.speed)
            shared.renderer.setTransitionConfig(config)
            let inputs = state.effectivePauseInputs(
                rendererKey: shared.rendererKey, isBroadcast: shared.rendererKey == broadcastRendererKey
            )
            shared.renderer.syncCompanionPauseReasons(
                user: inputs.user,
                battery: state.batteryPaused,
                coverage: inputs.coverage,
                thermal: state.thermalPaused,
                camera: state.cameraPaused,
                systemSleep: systemAsleep
            )
        }
        reassertAudioOwnership(context: "rebaseline")
        MenuBarBackgroundController.applyAll(reason: "rebaseline")
    }

    private func applyDeltas(from prev: WallpaperControlState, to next: WallpaperControlState) {
        // 1. Global speed change.
        if next.speed != prev.speed {
            debugLog("[WallpaperControl] speed \(prev.speed) → \(next.speed)")
            forEachRenderer { $0.renderer.setNominalRate(next.speed) }
        }

        // 1a-bis. Transition style/duration change — takes effect at
        //         each renderer's next video boundary.
        if next.transitionStyle != prev.transitionStyle
            || next.transitionDuration != prev.transitionDuration {
            debugLog("[WallpaperControl] transition \(prev.transitionStyle)/\(prev.transitionDuration)s → \(next.transitionStyle)/\(next.transitionDuration)s")
            let config = TransitionConfig(
                style: next.transitionStyleValue,
                duration: next.transitionDuration
            )
            forEachRenderer { $0.renderer.setTransitionConfig(config) }
        }

        // 1a-ter. Motion smoothing switched, or its method changed: each
        //         renderer lets go of what it had got ready for the old
        //         choice; the next pause reads the new one.
        if next.motionSmoothingEnabled != prev.motionSmoothingEnabled
            || next.motionSmoothingMethodValue != prev.motionSmoothingMethodValue
            || next.motionSmoothingOnBatteryEnabled != prev.motionSmoothingOnBatteryEnabled
            || next.slowdownAtTransitionsEnabled != prev.slowdownAtTransitionsEnabled {
            debugLog("[WallpaperControl] motion smoothing \(prev.motionSmoothingEnabled ? prev.motionSmoothingMethodValue.rawValue : "off") → \(next.motionSmoothingEnabled ? next.motionSmoothingMethodValue.rawValue : "off")\(next.motionSmoothingOnBatteryEnabled ? ", full quality on battery" : "")\(next.slowdownAtTransitionsEnabled ? ", slower at transitions" : "")")
            forEachRenderer { $0.renderer.motionSmoothingSettingsDidChange() }
        }

        // 1b. Global pause flags. Each source lands as its OWN reason on
        //     every renderer; the reason set inside the renderer IS the
        //     arbitration — a battery clear can't un-pause a user pause,
        //     a user resume can't override coverage, and the saver/lock
        //     inhibition defers and re-lands reasons automatically. The
        //     old ad-hoc gates (saver-skip, covered-resume-hold) fell
        //     out of exactly those rules and are gone.
        // 1b-pre. Desktop wallpaper active ↔ screensaver-only. User and
        //         coverage flags only apply to an ACTIVE desktop wallpaper
        //         (a saver-only session must never inherit a stale pause
        //         — the 2026-09-17 frozen-first-start report); on a flip,
        //         drop or re-land both reasons everywhere.
        pausePushLock.lock()
        if next.desktopWallpaperActive != prev.desktopWallpaperActive {
            debugLog("[WallpaperControl] desktop wallpaper active \(prev.desktopWallpaperActive) → \(next.desktopWallpaperActive)\(next.desktopWallpaperActive ? "" : " — user/coverage pause flags ignored")")
            forEachRenderer { shared in
                let inputs = next.effectivePauseInputs(
                    rendererKey: shared.rendererKey, isBroadcast: shared.rendererKey == broadcastRendererKey
                )
                inputs.user ? shared.renderer.pause(reason: .user) : shared.renderer.resume(reason: .user)
                inputs.coverage ? shared.renderer.pause(reason: .coverage) : shared.renderer.resume(reason: .coverage)
            }
        }
        if next.paused != prev.paused {
            debugLog("[WallpaperControl] user pause \(prev.paused) → \(next.paused)\(next.desktopWallpaperActive ? "" : " (desktop wallpaper inactive — ignored)")")
            if next.desktopWallpaperActive {
                forEachRenderer { shared in
                    next.paused
                        ? shared.renderer.pause(reason: .user)
                        : shared.renderer.resume(reason: .user)
                }
            }
        }
        if next.batteryPaused != prev.batteryPaused {
            debugLog("[WallpaperControl] battery pause \(prev.batteryPaused) → \(next.batteryPaused)")
            forEachRenderer { shared in
                next.batteryPaused
                    ? shared.renderer.pause(reason: .battery)
                    : shared.renderer.resume(reason: .battery)
            }
        }
        if next.thermalPaused != prev.thermalPaused {
            debugLog("[WallpaperControl] thermal pause \(prev.thermalPaused) → \(next.thermalPaused)")
            forEachRenderer { shared in
                next.thermalPaused
                    ? shared.renderer.pause(reason: .thermal)
                    : shared.renderer.resume(reason: .thermal)
            }
        }
        if next.cameraPaused != prev.cameraPaused {
            debugLog("[WallpaperControl] camera pause \(prev.cameraPaused) → \(next.cameraPaused)")
            forEachRenderer { shared in
                next.cameraPaused
                    ? shared.renderer.pause(reason: .camera)
                    : shared.renderer.resume(reason: .camera)
            }
        }
        if next.systemAsleep != prev.systemAsleep {
            // Push what holds NOW, not this delta's value: the mask was
            // dropped when the state was adopted, and a hostDidWake that
            // landed since then has already lifted the pause — re-pausing
            // from `next` here is what stranded the wallpaper.
            let asleep = lock.withLock { sleepState.isAsleep }
            debugLog("💤 [WallpaperControl] system sleep pause \(prev.systemAsleep) → \(next.systemAsleep)\(asleep == next.systemAsleep ? "" : " (host already woke — staying resumed)")")
            forEachRenderer { shared in
                asleep
                    ? shared.renderer.pause(reason: .systemSleep)
                    : shared.renderer.resume(reason: .systemSleep)
            }
            // Awake again without a host wake having said so first: the
            // time slice may have changed during the sleep.
            if !asleep { handlerQueue.async { checkSliceClock(reason: "system wake") } }
        }
        pausePushLock.unlock()

        // 1b-bis. Audio enable/volume — converge every renderer through
        //     the owner policy (exactly one renderer sounds).
        if next.audioEnabled != prev.audioEnabled || next.audioVolume != prev.audioVolume {
            debugLog("[WallpaperControl] audio \(prev.audioEnabled)/\(prev.audioVolume) → \(next.audioEnabled)/\(next.audioVolume)")
            reassertAudioOwnership(context: "control-delta")
        }

        // 1c. Dock/menubar insets relayed by Companion (the appex can't
        //     measure them itself — NSScreen geometry is frozen at first
        //     access without an NSApplication run loop). Refresh every
        //     overlay driver so wallpaper overlays follow dock moves live.
        if next.dockInsets != prev.dockInsets {
            debugLog("[WallpaperControl] dock insets changed — refreshing overlay drivers")
            let wallpapers = sharedHandlerState.allWallpapers()
            Task { @MainActor in
                for (_, w) in wallpapers {
                    w.overlayDriver?.refreshDockInset()
                }
            }
            // Companion re-publishes insets on every screen-parameter
            // change — the same event that moves the "main display"
            // crown — so this is also the audio-owner re-check for a
            // main-display change that re-keys nothing.
            reassertAudioOwnership(context: "screen-params")
            // The same event also means the display set/arrangement
            // may have changed — re-slice spanned windows if it did.
            handlerQueue.async { refreshTopologyAndResliceIfChanged(reason: "screen-params") }
        }

        // 1d. Menu bar background style or geometry (auto-hide toggled,
        //     display added, notch screen resized) — re-apply the band on
        //     every window.
        if next.menuBarBackground != prev.menuBarBackground || next.menuBarGeometry != prev.menuBarGeometry
            || next.menuBarBlurStrength != prev.menuBarBlurStrength
            || next.menuBarBlurAmount != prev.menuBarBlurAmount {
            MenuBarBackgroundController.applyAll(reason: "control-delta")
        }

        // 2. Per-screen counters. We iterate the UNION so a screen
        //    that's brand-new (didn't exist in prev) gets its counter
        //    values recorded as baseline without firing actions.
        let allKeys = Set(prev.screens.keys).union(next.screens.keys)
        // The shared (broadcast) renderer is reachable via any screen key;
        // jump it only once per reconcile so a global jump doesn't overshoot.
        var broadcastJumped = false
        // Playlist-changed bookkeeping: act on each renderer once —
        // Companion's playlistDidChange(nil) bumps EVERY screen key
        // (including stale ones), which used to hit the broadcast
        // renderer with one cut per key.
        var playlistHandledRendererKeys = Set<String>()
        // Renderers that executed an explicit jump in THIS reconcile.
        // Companion's "Play this view" sends regenerate + jump
        // back-to-back and the two mutations usually collapse into one
        // reconcile; the playlist branch must not re-cut (or arm a
        // deferred cut off the pre-swap asset) after the jump already
        // landed the renderer on the new playlist.
        var jumpedRendererKeys = Set<String>()
        // Explicit-navigation coalescing: Companion's advance(all) /
        // regress(all) bumps EVERY screens-dict entry — including stale
        // UUIDs left by retired display numbering — and each delta used
        // to land its own advanceNow() on the shared broadcast renderer
        // (2026-08-29 field bundle: SIX advances per hourly auto-advance
        // on four displays, every hour, for weeks). One explicit skip
        // per renderer per reconcile.
        var advancedRendererKeys = Set<String>()
        var regressedRendererKeys = Set<String>()

        // Companion rewrites screensaver.json (the new filter) together
        // with playlists.json. Refresh the load-once caches BEFORE the
        // per-screen branches: the jump branch runs ahead of the
        // playlist branch, and seeking against a stale settings cache
        // made tryPersistedPlaylist reject the fresh shared playlist
        // ("filter mismatch") and fall back to a random rotation video.
        let anyPlaylistChanged = allKeys.contains { key in
            (next.screens[key] ?? WallpaperScreenControl()).playlistGeneration
                != (prev.screens[key] ?? WallpaperScreenControl()).playlistGeneration
        }
        if anyPlaylistChanged {
            ScreensaverSettingsManager.shared.reloadFromDisk()
            // Companion regenerates playlists exactly when the catalog
            // changed (My Videos add/remove, downloads, first-launch
            // source creation) — re-read it so the fresh playlist's ids
            // resolve. SourceList/VideoList are otherwise load-once here:
            // a source created after this process started (My Videos on
            // first launch) never appeared until a respawn, and every
            // "My Videos" entry fell back to a random rotation video.
            VideoList.instance.refreshCatalogFromDisk(reason: "playlist-changed")
            // Drop cached playlist state so the next getNextVideo
            // re-reads playlists.json from disk.
            // The reset reloads the playlists for EVERY scope, and makes
            // each one's next pop a "first" pop that resumes the saved
            // entry: for a renderer still playing, that replayed a scene.
            // Every live renderer is marked, under the reset's own lock, to
            // go on from the video it was last handed.
            ExtensionVideoLoader.shared.resetPlaylistCache(continuing: Self.playlistScopes(of: sharedHandlerState.allRenderers()))
            // Windows showing the no-video fallback: Companion bumps the
            // playlist after every finished download, so this is the
            // moment a fresh install's first video becomes playable.
            // (The reloads above ran on this thread first, so the retry
            // sees the fresh catalog by program order.)
            handlerQueue.async { retryAttachForUnfedWindows(reason: "playlist-changed") }
        }
        for uuid in allKeys {
            let prevS = prev.screens[uuid] ?? WallpaperScreenControl()
            let nextS = next.screens[uuid] ?? WallpaperScreenControl()

            // Only react to *changes*; equal values mean no command.
            if nextS.advanceCounter != prevS.advanceCounter {
                debugLog("[WallpaperControl] advance screen=\(uuid.prefix(8))…")
                applyToScreen(uuid: uuid) { shared in
                    guard advancedRendererKeys.insert(shared.rendererKey).inserted else {
                        debugLog("[WallpaperControl] advance coalesced — renderer \(shared.rendererKey.prefix(8)) already advanced this reconcile")
                        return
                    }
                    // A queued live↔file engine switch wins over a plain
                    // advance — the user is skipping INTO that entry.
                    if let pending = sharedHandlerState.takePendingSwitch(key: shared.rendererKey) {
                        let scope: String? = shared.rendererKey == broadcastRendererKey ? nil : shared.rendererKey
                        switchSharedRenderer(key: shared.rendererKey, to: pending, playlistScreenUUID: scope)
                    } else {
                        let scope: String? = shared.rendererKey == broadcastRendererKey ? nil : shared.rendererKey
                        if ExtensionVideoLoader.shared.cycleMode(for: scope) == .repeatOne {
                            // Repeat-one pins the pre-buffered reader to the
                            // current asset — advanceNow() would just restart
                            // the clip. jumpNow() re-invokes the provider for
                            // a real pop; the next video then loops.
                            shared.renderer.jumpNow()
                        } else {
                            shared.renderer.advanceNow()
                        }
                    }
                }
            }
            if nextS.regressCounter != prevS.regressCounter {
                debugLog("[WallpaperControl] regress screen=\(uuid.prefix(8))…")
                applyToScreen(uuid: uuid) { shared in
                    guard regressedRendererKeys.insert(shared.rendererKey).inserted else {
                        debugLog("[WallpaperControl] regress coalesced — renderer \(shared.rendererKey.prefix(8)) already regressed this reconcile")
                        return
                    }
                    shared.renderer.regressNow()
                }
            }
            if nextS.jumpToken != prevS.jumpToken {
                let targetIndex = nextS.jumpIndex
                debugLog("[WallpaperControl] jump screen=\(uuid.prefix(8))… → index \(targetIndex)")
                applyToScreen(uuid: uuid) { shared in
                    if shared.rendererKey == broadcastRendererKey {
                        if broadcastJumped { return }
                        broadcastJumped = true
                    }
                    jumpedRendererKeys.insert(shared.rendererKey)
                    // Seek scope matches the renderer: broadcast → shared
                    // playlist (nil); per-screen → its UUID. seekPlaylist
                    // sets currentIndex + resume; jumpNow() rebuilds the
                    // buffered reader from the provider so the target lands
                    // on the FIRST jump (advanceNow would swap the stale
                    // pre-buffered next, taking two jumps).
                    let scope: String? = shared.rendererKey == broadcastRendererKey ? nil : shared.rendererKey
                    // The jump supersedes any queued engine switch.
                    sharedHandlerState.clearPendingSwitch(key: shared.rendererKey)
                    // The seek reloads the playlists for every scope. The
                    // other renderers keep their videos: their next pop
                    // goes on from there instead of resuming a saved entry
                    // (a scope waiting for its own jump or cut is left alone).
                    let others = sharedHandlerState.allRenderers().filter { $0.rendererKey != shared.rendererKey }
                    ExtensionVideoLoader.shared.seekPlaylist(to: targetIndex, screenUUID: scope,
                                                             continuing: Self.playlistScopes(of: others))
                    // The user picked this entry: a benched live feed is
                    // tried anyway instead of being skipped like in rotation.
                    allowBenchedFeedOnNextSelection(screenUUID: scope)
                    shared.renderer.jumpNow()
                }
            }
            if nextS.autoPaused != prevS.autoPaused {
                debugLog("[WallpaperControl] autoPause \(prevS.autoPaused) → \(nextS.autoPaused) screen=\(uuid.prefix(8))…")
                applyToScreen(uuid: uuid) { shared in
                    // The broadcast renderer serves every display, so its
                    // coverage reason is "ANY screen covered"; per-screen
                    // renderers map 1:1. All other arbitration (user
                    // pause, saver deferral) lives in the reason set.
                    let covered = next.desktopWallpaperActive && (shared.rendererKey == broadcastRendererKey
                        ? next.screens.values.contains { $0.autoPaused }
                        : nextS.autoPaused)
                    self.pausePushLock.withLock {
                        covered
                            ? shared.renderer.pause(reason: .coverage)
                            : shared.renderer.resume(reason: .coverage)
                    }
                }
            }
            if nextS.playlistGeneration != prevS.playlistGeneration {
                debugLog("[WallpaperControl] playlist-changed screen=\(uuid.prefix(8))…")
                // Only cut the current video if it didn't survive the
                // regeneration — Companion signals on real content
                // changes, but a broadened filter (or new download)
                // usually keeps the playing video valid, and cutting it
                // is needlessly jarring.
                applyToScreen(uuid: uuid) { shared in
                    guard playlistHandledRendererKeys.insert(shared.rendererKey).inserted else { return }
                    let scope: String? = shared.rendererKey == broadcastRendererKey ? nil : shared.rendererKey
                    // A queued engine switch (a stashed live entry) belongs
                    // to the OLD playlist — unless the new one still lists
                    // it and the video on screen stays (decided below).
                    let stashedLive: String? = {
                        if case .live(_, let videoId, _, _)? = sharedHandlerState.pendingSwitch(key: shared.rendererKey) { return videoId }
                        return nil
                    }()
                    // Push the (possibly changed) cycle mode: repeat-one is
                    // enforced by the renderer, and the setter re-primes the
                    // pre-buffered reader so a mid-video flip applies at the
                    // very next boundary.
                    let repeatOne = ExtensionVideoLoader.shared.cycleMode(for: scope) == .repeatOne
                    (shared.renderer as? VideoRenderer)?.setLoopCurrentVideo(repeatOne)
                    if jumpedRendererKeys.contains(shared.rendererKey) {
                        // An explicit jump in this same reconcile already
                        // landed this renderer on the new playlist. The
                        // verdict below would read the pre-swap asset
                        // (rebuildAndSwap loads tracks asynchronously),
                        // see .removed, and arm a deferred cut that fires
                        // an unwanted swap at the next resume.
                        debugLog("[WallpaperControl] jump already applied this reconcile — skipping playlist verdict (screen=\(uuid.prefix(8)))")
                        sharedHandlerState.clearPendingSwitch(key: shared.rendererKey)
                        (shared.renderer as? VideoRenderer)?.cancelDeferredJump()
                        return
                    }
                    let currentPath = shared.renderer.currentAssetURL.path
                    // The video on screen stays: a stashed live entry the
                    // new playlist still lists stays too (it is the video
                    // handed out next, like a buffered file). One it no
                    // longer lists is dropped, and the scope goes on from
                    // the video on screen instead of from the dropped one.
                    let keepOrDropStash = {
                        guard let stashedLive else { return }
                        if ExtensionVideoLoader.shared.lists(videoId: stashedLive, screenUUID: scope) { return }
                        sharedHandlerState.clearPendingSwitch(key: shared.rendererKey)
                        ExtensionVideoLoader.shared.handOutDropped(screenUUID: scope, presentingLocalPath: currentPath)
                        debugLog("[WallpaperControl] stashed live entry is no longer in the playlist — dropped (screen=\(uuid.prefix(8)))")
                    }
                    switch ExtensionVideoLoader.shared.playlistVerdict(forLocalPath: currentPath, screenUUID: scope) {
                    case .survives:
                        debugLog("[WallpaperControl] current video survives new playlist — not cutting (screen=\(uuid.prefix(8)))")
                        // A cut deferred by an earlier (paused) reconcile is
                        // moot now — drop it so resume doesn't jump.
                        (shared.renderer as? VideoRenderer)?.cancelDeferredJump()
                        // Its next pop goes on from here, not back to the
                        // saved entry.
                        ExtensionVideoLoader.shared.continueAfterReload(screenUUID: scope)
                        keepOrDropStash()
                    case .unavailable:
                        // Empty or unloadable playlist — no evidence the
                        // current video was removed, so keep it. Cutting
                        // here is what turned a transient empty regeneration
                        // into a visible swap on paused wallpapers.
                        debugLog("[WallpaperControl] playlist empty/unloadable — keeping current video (screen=\(uuid.prefix(8)))")
                        keepOrDropStash()
                    case .removed:
                        // jumpNow(), not advanceNow(): the pre-buffered next
                        // was popped from the OLD playlist before this bump —
                        // re-invoke the provider for a fresh pop of the new
                        // one (post-reset it resumes at the new playlist's
                        // current entry). advanceNow() would swap the stale
                        // pick and play one more old video.
                        // The cut waits for its own pop, by this scope's
                        // record: another display's pop cannot take it.
                        sharedHandlerState.clearPendingSwitch(key: shared.rendererKey)
                        ExtensionVideoLoader.shared.cancelContinueAfterReload(screenUUID: scope)
                        if let renderer = shared.renderer as? VideoRenderer {
                            // Paused screens must not visibly change — defer
                            // the cut to the next resume.
                            renderer.jumpWhenResumed()
                        } else {
                            shared.renderer.jumpNow()
                        }
                    }
                }
            }
        }

        // 3. Displays settings changed (viewing mode / display mode /
        //    aspect / margins). The settings cache is load-once per
        //    process, so re-read it, refresh display topology, and
        //    reshape every active wallpaper in place — WallpaperAgent
        //    never re-acquires on our behalf.
        if next.settingsGeneration != prev.settingsGeneration {
            debugLog("[WallpaperControl] settings-changed (gen \(prev.settingsGeneration) → \(next.settingsGeneration)) — reload + reconfigure")
            ScreensaverSettingsManager.shared.reloadFromDisk()
            // Location settings may have changed with them — drop the
            // memoized cache/Expansions roots and re-scan sources so
            // packs on a newly-configured external root become playable
            // without waiting for the extension to respawn.
            Cache.invalidateCachePath()
            Cache.invalidateSourcesRoots()
            SourceList.rescan()
            VideoList.instance.reloadSources()
            // Topology + reconfigure on the handler queue, which owns every
            // window operation (X4); `detectDisplays()` rides along so the
            // extension only ever writes DisplayDetection from that queue.
            handlerQueue.async {
                DisplayDetection.sharedInstance.detectDisplays()
                reconfigureAllWallpapers()
            }
        }

        // 3a. Screensaver display selection changed ("Screensaver plays
        //     videos on"). Re-read the file so the NEXT saver acquire
        //     evaluates the new selection. Deliberately no reconfigure:
        //     the wallpaper never depends on it, a running saver keeps
        //     its windows (the change applies at the next start), and
        //     re-keying every desktop window for a saver knob showed as
        //     a visible re-attach on the wallpaper.
        if next.saverSettingsGeneration != prev.saverSettingsGeneration {
            debugLog("[WallpaperControl] saver-displays-changed (gen \(prev.saverSettingsGeneration) → \(next.saverSettingsGeneration)) — reload only, applies at the next saver start")
            ScreensaverSettingsManager.shared.reloadFromDisk()
            handlerQueue.async { DisplayDetection.sharedInstance.detectDisplays() }
        }

        // 3c. Time adaptation prefs changed (time mode, Dark Mode
        //     override, sun window, placement, solar mode, manual
        //     times). Re-read the file (the settings cache is load-once,
        //     so the pops kept filtering with the OLD mode until a
        //     respawn), recompute the solar state for the new mode, then
        //     re-evaluate what each renderer shows: cut only a video
        //     that no longer fits, otherwise re-pick the pre-buffered
        //     next. Deliberately no reconfigure.
        if next.timeSettingsGeneration != prev.timeSettingsGeneration {
            debugLog("[WallpaperControl] time-settings-changed (gen \(prev.timeSettingsGeneration) → \(next.timeSettingsGeneration)) — reload + re-evaluate slice rule")
            ScreensaverSettingsManager.shared.reloadFromDisk()
            TimeManagement.sharedInstance.refreshAfterSettingsChange()
            applySliceRuleChange(reason: "time-settings")
        }

        // 3b. Display layout changed: Companion's didChangeScreenParameters
        //     saw a different NSScreen id/frame set (monitor added,
        //     removed, or dragged in System Settings). Insets may be
        //     identical, so this rides its own counter.
        if next.screenLayoutGeneration != prev.screenLayoutGeneration {
            let generation = next.screenLayoutGeneration
            handlerQueue.async { refreshTopologyAndResliceIfChanged(reason: "screen-layout gen \(generation)") }
        }

        // 4. Overlay config changed (separate-desktop toggle, editor
        //    saves). Re-read and rebuild the per-acquire overlay
        //    drivers; the desktop gate applies inside
        //    OverlayRenderingDriver.create.
        if next.overlayGeneration != prev.overlayGeneration {
            debugLog("[WallpaperControl] overlay-config-changed (gen \(prev.overlayGeneration) → \(next.overlayGeneration)) — reload + rebuild drivers")
            OverlayConfigManager.shared.reloadFromDisk()
            rebuildAllOverlayDrivers()
        }
    }

    // MARK: - Helpers

    /// Iterate all currently-active SharedRenderers on the renderer's
    /// own queue (the renderer's API methods dispatch internally).
    private func forEachRenderer(_ body: (SharedRenderer) -> Void) {
        for shared in sharedHandlerState.allRenderers() {
            body(shared)
        }
    }

    /// Find the SharedRenderer for this screenUUID and invoke the
    /// callback if found. Renderer keys ARE screen UUIDs now (stable
    /// across display-ID re-enumeration), so this is a direct compare.
    ///
    /// In shared (cloned/spanned) mode there's only one broadcast
    /// SharedRenderer (keyed by `broadcastRendererKey`); per-screen
    /// commands collapse to "act on the single broadcast renderer."
    /// The playlist scope of each renderer (nil = the shared playlist).
    private static func playlistScopes(of renderers: [SharedRenderer]) -> [String?] {
        renderers.map { $0.rendererKey == broadcastRendererKey ? nil : $0.rendererKey }
    }

    private func applyToScreen(uuid: String, _ body: (SharedRenderer) -> Void) {
        for shared in sharedHandlerState.allRenderers() {
            if shared.rendererKey == broadcastRendererKey || shared.rendererKey == uuid {
                body(shared)
                return
            }
        }
    }
}
