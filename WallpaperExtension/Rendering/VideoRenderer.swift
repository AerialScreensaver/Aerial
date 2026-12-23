// Feeds video sample buffers to one or more AVSampleBufferDisplayLayers.
//
// AVPlayerLayer doesn't work in remote CAContexts (DisplaySize stays 0x0),
// so we render frames manually — matching what Phosphene's renderer does.
//
// Two modes of use:
//
// 1. **Per-display renderer** (independent viewing mode): the handler
//    creates one VideoRenderer per `directDisplayID`, and adds one
//    subscriber per acquire on that display. Multiple Spaces on the
//    same display all share the same decoder; only the visible
//    Space's CAContext composites the frames.
//
// 2. **Broadcast renderer** (cloned/spanned viewing mode): the handler
//    creates ONE global VideoRenderer and adds one subscriber per
//    acquire across all displays. One decoder feeds N display layers.
//    All subscribers share a `CMTimebase`, so frames are wallclock-
//    aligned across displays.
//
// Looping is gapless: at each loop boundary, both DTS and PTS of new
// samples are offset to continue the timeline. Avoids flushing the
// queued buffers, which would cause a visible stutter.
//
// Pause / resume / lock-screen ramp drive the shared timebase rate;
// all subscribers respond uniformly.

import AppKit
import AVFoundation
import CoreImage
import CoreMedia
import os

/// Why playback is paused. Pause intent is the UNION of four independent
/// sources; the renderer converges the physical timebase state to the
/// intent in `reassertPlaybackState()` — the single choke point for every
/// pause/resume/rate decision. Replaces the old {isPaused-as-intent +
/// PlaybackPolicy} pair, whose desync silently dropped speed changes
/// (a control-channel resume cleared the pause bit but never restored
/// the policy enum, gating out every later CMTimebaseSetRate).
struct PauseReasons: OptionSet, Equatable {
    let rawValue: Int
    /// System presentation policy (activityState == suspended — display
    /// asleep). FORCE: pauses even while a saver/lock presents — nothing
    /// is visible and the decode is wasted power.
    static let policy = PauseReasons(rawValue: 1 << 0)
    /// The user's static/animated intent (WallpaperControlState.paused).
    static let user = PauseReasons(rawValue: 1 << 1)
    /// Battery rule (WallpaperControlState.batteryPaused).
    static let battery = PauseReasons(rawValue: 1 << 2)
    /// Window-coverage auto-pause for this renderer's scope.
    static let coverage = PauseReasons(rawValue: 1 << 3)
    /// Thermal pressure / Low Power Mode rule
    /// (WallpaperControlState.thermalPaused).
    static let thermal = PauseReasons(rawValue: 1 << 4)
    /// Camera-in-use rule (WallpaperControlState.cameraPaused) — pause
    /// during videoconferences without coverage-threshold tuning.
    static let camera = PauseReasons(rawValue: 1 << 5)
    /// System-sleep span (WallpaperControlState.systemAsleep — Companion
    /// willSleep → didWake, every dark wake in between). FORCE, like
    /// `.policy`: on macOS 27 a powered-off monitor is replaced by a
    /// headless virtual display whose activityState stays `active`, so
    /// `.policy` never fires and a locked renderer decoded 4K at 1×
    /// through dark wakes — frames nobody composites piled up as kernel
    /// compressed memory until the Mac ran out of swap (💤).
    static let systemSleep = PauseReasons(rawValue: 1 << 6)

    /// Reasons that pause even while a saver/lock presents — nothing is
    /// visible, the decode is wasted (and, asleep, harmful).
    static let forced: PauseReasons = [.policy, .systemSleep]

    var summary: String {
        var parts: [String] = []
        if contains(.policy) { parts.append("policy") }
        if contains(.user) { parts.append("user") }
        if contains(.battery) { parts.append("battery") }
        if contains(.coverage) { parts.append("coverage") }
        if contains(.thermal) { parts.append("thermal") }
        if contains(.camera) { parts.append("camera") }
        if contains(.systemSleep) { parts.append("sleep") }
        return parts.isEmpty ? "none" : parts.joined(separator: "+")
    }
}

final class VideoRenderer: @unchecked Sendable {
    /// Cinematic default playback rate. Companion can change this live
    /// via the WallpaperControl channel → `setNominalRate`. This is the
    /// rate we use for wallpaper playback; it's overridden by 1.0× while
    /// any screensaver subscriber is attached (see `effectiveRate`).
    private(set) var nominalRate: Double = 0.125

    /// Count of subscribers attached for screensaver presentation. While
    /// > 0, `effectiveRate` returns 1.0 regardless of `nominalRate` so
    /// the screensaver plays at real time independent of the wallpaper's
    /// cinematic slow rate. Mutated only on `queue`.
    private var screensaverSubscriberCount: Int = 0

    /// True between the saver's visual exit (update mode idle→default)
    /// and its INVALIDATE, which WallpaperAgent sends ~5 s later: the
    /// saver layers are off-screen but still subscribed. While set,
    /// `effectiveRate` ignores the screensaver override so the wallpaper
    /// ramps back to its cinematic rate immediately instead of running
    /// 5 s at 1.0× and snapping. Mutated only on `queue`.
    private var screensaverRateSuspended = false

    /// Independent "screensaver mode" flag driven by the FALLBACK detector
    /// (distributed notifications / update()-idle in WallpaperXPCHandler), NOT the
    /// acquire-driven `screensaverSubscriberCount`. OR-ed with the count in
    /// `effectiveRate`/`pauseInhibited` so the fallback can only ADD screensaver
    /// mode — it never decrements or overrides the working acquire path. Mutated
    /// only on `queue`.
    private var screensaverActiveFromNotification = false

    /// Count of wallpapers on this renderer currently in the system's
    /// `locked` presentation mode. The lock/login screen displays the
    /// wallpaper — it must never sit on a paused frame. Mirrors the
    /// screensaver count; driven by update()'s lock transitions.
    private var lockedScreenCount = 0

    /// Playback rate for the lock/login (wake-from-sleep) screen. Kept
    /// as its own constant — separate from the screensaver's 1.0× — so
    /// this "third mode" can diverge later without touching saver
    /// behaviour. Full speed today.
    private static let lockedScreenRate: Double = 1.0

    /// The never-pause invariant: while the screensaver is presenting
    /// (and not already in its exit window) or the lock screen is up,
    /// user/coverage/battery pauses are inhibited — the reasons stay
    /// recorded and re-land automatically at exit via
    /// `reassertPlaybackState()`. `.policy` bypasses this (see
    /// `effectivePaused`).
    private var pauseInhibited: Bool {
        ((screensaverSubscriberCount > 0 || screensaverActiveFromNotification) && !screensaverRateSuspended) || lockedScreenCount > 0
    }

    /// Pause INTENT resolved against the never-pause inhibitors:
    /// `.forced` reasons always win (display asleep / system asleep); the
    /// other Companion-driven reasons are deferred while a saver/lock
    /// presents. Read on `queue`.
    private var effectivePaused: Bool {
        !pauseReasons.isDisjoint(with: .forced) || (!pauseReasons.isEmpty && !pauseInhibited)
    }

    /// Rate the timebase should actually run at. Precedence: an active
    /// screensaver (1.0×, unless in its exit window) wins; then the
    /// lock/login screen (`lockedScreenRate`); otherwise the wallpaper's
    /// cinematic `nominalRate`. Read on `queue`.
    private var effectiveRate: Double {
        if (screensaverSubscriberCount > 0 || screensaverActiveFromNotification) && !screensaverRateSuspended { return 1.0 }
        if lockedScreenCount > 0 { return Self.lockedScreenRate }
        return nominalRate
    }

    let timebase: CMTimebase
    /// Ghost freeze-fade engine for video-change transitions. Owns the
    /// presenting-sample ring and the boundary timer; config arrives
    /// via `setTransitionConfig`.
    private let transition: VideoTransitionCoordinator
    /// Optional audio sidecar: its own audio-only AVAssetReader feeding
    /// an AVSampleBufferAudioRenderer, mirrored off this renderer's
    /// timebase at the choke points. Never touches the video readers.
    /// Created the first time audio is turned on (`setAudio`): building
    /// the renderer/synchronizer pair connects to coreaudiod, which
    /// logs a microphone + screen-capture TCC check for the appex on
    /// every launch even with audio off. Queue-confined.
    private var audio: AudioPipeline?
    /// Companion's "play audio" intent for THIS renderer — the handler
    /// folds the audio-owner policy in before calling `setAudio`, so
    /// true means "this renderer is the one that sounds". Queue-confined.
    private var audioEnabled = false
    private var audioDesiredVolume: Float = 0.5
    private var asset: AVURLAsset
    private var videoTrack: AVAssetTrack
    private let queue = DispatchQueue(label: "aerial-wallpaper-video-renderer", qos: .userInitiated)
    private var isRunning = true
    /// PHYSICAL state: the timebase is stopped (and a deep pause is
    /// scheduled). Intent lives in `pauseReasons`;
    /// `reassertPlaybackState()` converges the two. Mutated only there
    /// (and by rampDown's completion).
    private(set) var isPaused = false
    /// Pause intent from all four sources. Mutated only on `queue`.
    private var pauseReasons: PauseReasons = []
    /// A playlist-changed cut arrived while paused — executed by
    /// `reassertPlaybackState()` at the next convergence to playing, so a
    /// paused screen never visibly swaps videos. Queue-confined. Cleared
    /// by any explicit navigation (advance/regress/jump), which supersedes
    /// the deferred cut.
    private var pendingPlaylistJump = false
    /// Generation stamp for the playing-state playlist-cut grace window
    /// (see `jumpWhenResumed`). Bumped by each new window and by every
    /// explicit navigation, so a superseded window's delayed block
    /// no-ops. Deliberately NOT `pendingPlaylistJump`: that flag is
    /// executed by `reassertPlaybackState()` on ANY playing convergence,
    /// which would defeat the wait. Queue-confined.
    private var graceJumpGeneration = 0
    /// Counts the playlist cuts found over without a jump
    /// (`deferredCutIsOver`): the removed video left the screen by itself
    /// before the cut's jump ran. A cut's jump queued before that is
    /// dropped, or it would replace the listed video that followed and
    /// skip the entry after. Queue-confined.
    private var cutsEnded: UInt64 = 0
    private var rampTimer: (any DispatchSourceTimer)?
    /// What the live ramp is doing — a second pause during a rampDown
    /// must let it finish, while a pause during a rampUp/rampRate must
    /// cancel it and ease down from the current rate. `rampTimer != nil`
    /// alone can't tell those apart.
    private enum RampKind { case up, down, rate, dip }
    private var activeRampKind: RampKind?
    private var deepPauseTimer: (any DispatchSourceTimer)?

    /// Frame rate of the video currently feeding subscribers, loaded
    /// race-free at create/swap. Drives the pause-slowdown duration:
    /// high-fps aerials decelerate beautifully; low-fps content would
    /// frame-step through a long ramp, so it gets a near-instant stop
    /// (the historical DesktopLauncher rule).
    private var currentFrameRate: Float = 30
    /// Frame rate riding alongside `nextReader`/`nextOutput`, adopted
    /// at the swap.
    private var nextFrameRate: Float?

    // MARK: Bounded looping (per-entry play duration)

    /// The current entry's play-duration override, in seconds of
    /// playtime; nil = play once. Measured on the timebase, so it is
    /// speed-factored and pause-safe by construction (the AVPlayer engine
    /// had to accumulate wall-clock × rate for the same effect).
    /// Queue-confined after init.
    private var currentPlayDuration: Double?
    /// Rides with the next reader like `nextFrameRate`; adopted at the swap.
    private var nextPlayDuration: Double?
    /// Timebase time the current entry's budget window opened at: its
    /// first pass start, or the resumed position on a cold start /
    /// recreate. Untouched by same-clip re-primes so playtime accumulates
    /// across passes.
    private var budgetStartTB: CMTime = .zero
    /// Absolute timebase time at which the current pass ends early
    /// because the budget runs out mid-clip (armed by
    /// `prepareNextReaderOnQueue`, consumed by the pump). nil = play to EOF.
    private var budgetCutTB: CMTime?
    /// The pump hit `budgetCutTB` — the swap that follows is a budget
    /// cut, not a clean EOF: audio restarts anchored instead of queueing
    /// the old clip's tail behind the new base. One-shot.
    private var budgetCutFired = false
    /// The armed cut ends this entry by switching engines (a live entry
    /// follows) instead of swapping to a buffered clip.
    private var budgetCutSwitchesEngine = false
    /// Same-clip passes queued so far for the current budget (diagnostics).
    private var boundedLoopPasses = 0
    /// Where the pending next reader came from. Re-primes never consulted
    /// the provider, so an explicit advance must pop it itself instead of
    /// replaying the clip (`advanceNow`), and the budget window survives
    /// the swap (`swapToNextReader`).
    private enum NextReaderOrigin { case provider, repeatOne, boundedLoop }
    private var nextOrigin: NextReaderOrigin = .provider

    /// Wall-clock duration of every adaptive ease — pause landings,
    /// resume ramps, and saver/lock rate transitions. High-fps content
    /// glides beautifully; low-fps content would frame-step through a
    /// long ramp, so it gets a near-instant change (the historical
    /// DesktopLauncher rule).
    private var adaptiveRampDuration: TimeInterval {
        if currentFrameRate >= 60 { return 3.0 }
        // Low-fps video whose gaps are being filled (a cruise is open) can afford a real
        // ease: the pictures between its frames are made as the rate changes.
        return cruise != nil || cruiseResumes ? Self.smoothedRampDuration : 0.25
    }
    /// The ease of low-fps video while motion smoothing fills its gaps: a landing's length.
    private static let smoothedRampDuration: TimeInterval = 2.0

    /// Accessibility: when Reduce Motion is on, every ease becomes an
    /// instant change.
    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var currentReader: AVAssetReader?
    private var currentOutput: AVAssetReaderOutput?
    /// The pre-buffered next reader behind a generation gate
    /// (`VideoPreload`, unit tested): every preparation takes a token, and
    /// an asynchronous load that finishes after a newer preparation began
    /// (jump over a re-prime, two fast jumps, a rule change) is rejected
    /// instead of overwriting the newer pick. Queue-confined.
    private var nextPreload = VideoPreload<AVAssetReader>()
    private var nextReader: AVAssetReader? { nextPreload.value }
    private var nextOutput: AVAssetReaderOutput?
    /// Track riding alongside `nextReader`/`nextOutput`, adopted at the
    /// swap — the output no longer exposes it now that it may be a
    /// composition output.
    private var nextTrack: AVAssetTrack?
    /// How the current track must be rotated to appear upright: its
    /// `preferredTransform` plus the user's extra rotation. Decides
    /// between the raw track output and a composition output. Queue-
    /// confined after init; `nextPresentation` rides with the next reader.
    private var presentation: TrackPresentation
    private var nextPresentation: TrackPresentation?

    // Gapless looping state. Same semantics as Phosphene: ptsOffset
    // accumulates across loops so DTS/PTS are monotonically increasing;
    // lastEnqueuedEnd tracks the highest sample end time across all
    // enqueues (max, not last — handles B-frame reordering).
    private var ptsOffset: CMTime = .zero
    private var lastEnqueuedEnd: CMTime = .zero

    /// Most recent frame fed to subscribers (decompressed — standalone
    /// displayable). Powers instant join (`addSubscriber` shows it via a
    /// DisplayImmediately copy instead of black-until-PTS-catch-up) and
    /// the cheap `captureCurrentFrame` path. Touched only on `queue`;
    /// cleared on explicit swaps so a stale video never replays. A
    /// recreate (deep-pause wake, error/watchdog recovery) KEEPS it: it
    /// is always the same asset, and the wake recovery + snapshot reply
    /// need a frame exactly then (2026-09-20: "no frame to re-prime —
    /// deep-paused" on every wake, poster decode on a suspect decoder).
    private var lastSample: CMSampleBuffer?

    // MARK: Cross-fade landing (video below 240 fps — see SlowdownCrossfade.swift)
    //
    // The landing changes two things only: the timebase's rate (as every ramp does) and what
    // `presentingImageBuffer()` answers while it runs. Reader, pump, layers and ring are fed
    // exactly as without it; the pump only reports each frame's time (`noteSourceFrame`).

    /// The landing in progress, nil outside one. The 240 fps landing (`rampDown`) never sets it.
    private var crossfadeLanding: SlowdownCrossfade.Landing?
    /// Time, pixel format and picture of the last source frame fed: where whole frames are on
    /// the timeline, whether the frames can be cross-faded at all, and the first half of the
    /// next pair offered for anchors. The picture is one `lastSample` holds anyway.
    private var lastSourceFrame: (pts: CMTime, format: OSType, buffer: CVPixelBuffer)?
    /// Timeline times where one pass or clip ends and the next begins. A pair across one is
    /// never cross-faded: its two frames are not neighbours in the content.
    private var blendCuts: [CMTime] = []
    /// The landing's stop has been moved onto the real time of the frame it stops on
    /// (`Landing.retargeted`); done once per landing.
    private var landingStillConfirmed = false
    /// Longest wait between two of the landing's timer ticks, for its log line.
    private var landingLongestTick = 0.0
    /// When this stretch of playback's pre-load is due, and whether it went ahead
    /// (`preloadMakerIfDue`).
    private var preload = SlowdownCrossfade.Preload()
    /// When this process first made a renderer (the first is made within a second of the
    /// process starting), for `SlowdownCrossfade.landingTeaches`.
    private static let processStarted = CACurrentMediaTime()
    /// Why the last keep-warm estimate that was due was not made, for the log.
    private var keepWarmSkipped: String?
    private var makerPreloaded = false
    /// The feed's average lead over the clock in the stretch of playback before this pause,
    /// in seconds: how far ahead of a pair its frames arrive for the anchor maker.
    private var lastFeedLead: Double?
    /// Makes the cross-fades and answers the on-screen presenter during a landing. Its own
    /// lock and queue: `presentingImageBuffer()` calls it from the main thread.
    private let landingPresenter = SlowdownLandingPresenter(anchors: SlowdownAnchorMaker.shared.source,
                                                            motion: SlowdownWarpMaker.shared.source)

    // MARK: Continuous smoothing (the cruise — see `SlowdownCrossfade.Cruise`)

    /// The cruise open on the presenter, nil when none: what it was opened with, so a
    /// review that chooses the same again changes nothing. Queue-confined.
    private var cruise: SlowdownCrossfade.Cruise?
    /// When the cruise was last reviewed and last logged (`CACurrentMediaTime`).
    private var cruiseReviewedAt = 0.0
    private var cruiseLoggedAt = 0.0
    /// Why no cruise is open, as last logged: said once, not at every review.
    private var cruiseOffNote: String?
    /// Renderers whose cruise is using a maker right now, in the whole process: how many
    /// share its session. Not every display: one that is covered or paused asks for nothing
    /// (counting it doubled the time an estimate was thought to need, 2026-12-06).
    private static let helpedCruises = OSAllocatedUnfairLock(initialState: 0)
    /// Whether this renderer is counted in `helpedCruises`. Queue-confined.
    private var countedAsHelpedCruise = false

    /// Counts this renderer in or out of the cruises sharing a maker.
    private func countHelpedCruise(_ helped: Bool) {
        guard helped != countedAsHelpedCruise else { return }
        countedAsHelpedCruise = helped
        Self.helpedCruises.withLock { $0 = max(0, $0 + (helped ? 1 : -1)) }
    }

    /// How many cruises would share the maker with this renderer's, itself included.
    private var cruisesSharingMaker: Int {
        Self.helpedCruises.withLock { $0 } + (countedAsHelpedCruise ? 0 : 1)
    }

    /// The cruise was closed by a pause and opens again with the resume: the resume's ease is
    /// as long as if it were open (`adaptiveRampDuration`).
    private var cruiseResumes = false
    /// A picture could not be made for this video: no cruise until the video changes.
    private var cruiseGaveUp = false
    /// How often the pump reviews the cruise (battery, heat, Low Power Mode, a presenter
    /// still drawing), and how often a running one logs what it made.
    private static let cruiseReviewEvery = 2.0
    private static let cruiseLogEvery = 60.0

    /// Clock time from which the cruise goes by another frame rate: the next video's first
    /// frame, noted at the swap and acted on when the clock gets there (the outgoing video's
    /// last frames are still on screen until then). Queue-confined.
    private var cruiseFrameRateChangeAt: Double?

    // MARK: Slowdown at a cut (see `SlowdownCrossfade.CutDip`)

    /// The dip running now (`activeRampKind == .dip`), and when the clock crossed its cut.
    private var cutDip: SlowdownCrossfade.CutDip?
    private var cutDipCrossedAt: Double?
    /// Fires on the timebase where the next cut's dip begins; made at the first arming.
    private var cutDipTimer: DispatchSource?
    /// The cut the timer is armed for, the cut already decided on (dipped, or never to be),
    /// and the last reason one was skipped, said once.
    private var cutDipArmedFor: Double?
    private var cutDipDecidedFor: Double?
    private var cutDipSkipNote: String?

    /// The stop a landing falls back to when it cannot run or cannot go on.
    private static let quickStopDuration: TimeInterval = 0.25

    /// Whether a pause on this video lands with the Slowdown for video below 240 fps
    /// (`SlowdownCrossfade.landsWithSlowdown`).
    private var usesCrossfadeLanding: Bool {
        let control = WallpaperControlListener.shared
        return SlowdownCrossfade.landsWithSlowdown(frameRate: currentFrameRate, enabled: control.currentMotionSmoothing,
                                                   wallpaperActive: control.currentDesktopWallpaperActive)
    }

    /// How far ahead of the clock source frames were fed while playing near full speed, since
    /// the last resume. Logged when the next pause begins, whatever kind of pause, so a run
    /// with the cross-fade switched off gives the same numbers to compare. A frame fed after
    /// its time has passed is late: the screen held the one before it too long, then jumped.
    private struct FeedLead {
        var frames = 0, late = 0
        var least = Double.infinity, total = 0.0
        mutating func note(_ lead: Double) {
            frames += 1
            if lead < 0 { late += 1 }
            least = min(least, lead)
            total += lead
        }
        var summary: String {
            guard frames > 0 else { return "no frames" }
            return String(format: "%d frames, %d late, lead least %.0f ms, average %.0f ms",
                          frames, late, least * 1000, total / Double(frames) * 1000)
        }
    }
    private var feedLead = FeedLead()

    /// Feed heartbeat (touched only on `queue`): wall-clock of the last
    /// enqueue + total frames fed. The watchdog uses the former to spot a
    /// dead feed loop; both surface in `diagnosticsSnapshot()`.
    private var lastEnqueueAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var framesEnqueued: Int = 0

    // MARK: - Off-queue mirror + pump watchdog state

    /// Snapshot of the queue-confined state that off-queue readers need
    /// (status writer, snapshot XPC, diagnostics, control listener).
    /// Written from `queue` by `publish()` at every state change and at
    /// the end of every pump pass; read under the lock everywhere else.
    /// Exists so that NO cross-queue read ever waits on the renderer
    /// queue: when that queue wedged inside AVFoundation (a
    /// `copyNextSampleBuffer` that never returned after a wake — the
    /// 2026-09-20 DisplayLink bundle), the old `queue.sync` readers piled
    /// up on the main thread, the XPC handler tasks and the diagnostics
    /// queue until WallpaperAgent killed the process 30 s later.
    struct Published {
        var asset: AVURLAsset
        var ptsOffset: CMTime = .zero
        var pauseReasons: PauseReasons = []
        var isPaused = false
        var saverActive = false
        var lockedCount = 0
        var ssCount = 0
        var ssNotif = false
        var nominalRate: Double = 0.125
        var extraRotation = 0
        var subscriberIDs: [ObjectIdentifier] = []
        var stuckIDs: Set<ObjectIdentifier> = []
        var lastSample: CMSampleBuffer?
        var currentReader: AVAssetReader?
        var nextReader: AVAssetReader?
        var lastEnqueueAt: CFAbsoluteTime
        var framesEnqueued = 0
        /// Watchdog counters. `wdCancels` counts the stalls the watchdog
        /// reported (it used to cancel the reader — the name survives in
        /// the `wd=cancels:` log field); written by the watchdog thread
        /// and preserved across publishes.
        var wdCancels = 0
        var wdRecreates = 0
        var wdAttempt = 0
    }
    private let published: OSAllocatedUnfairLock<Published>

    /// The blocking AVFoundation call the pump is inside right now (nil
    /// between calls). Set/cleared on `queue` around `copyNextSampleBuffer`
    /// and `startReading`; the off-queue watchdog reads it to detect a
    /// stall and records its report in it. Times are
    /// `ProcessInfo.systemUptime` — monotonic and stopped while the Mac
    /// sleeps, so a read in flight across a sleep is not a stall (the
    /// wall clock used to report "blocked 958.3s" after a wake).
    struct PumpBlock {
        let phase: String
        /// `startReading`, or the reader's first `copyNextSampleBuffer`
        /// (decoder session + seek) — see `coldStallThreshold`.
        let cold: Bool
        let enteredAt: TimeInterval
        var stallReportedAt: TimeInterval?
    }
    private let pumpBlock = OSAllocatedUnfairLock<PumpBlock?>(uncheckedState: nil)
    /// The reader that already delivered a sample (queue-confined). Any
    /// other reader's read is a cold one.
    private weak var warmReader: AVAssetReader?
    /// Set once by `abandon()`: this renderer was replaced while its
    /// pump was (or may still be) inside a blocking read. From then on
    /// it never feeds, and never touches its former subscriber layers —
    /// they belong to the replacement. Read from any thread.
    private let abandoned = OSAllocatedUnfairLock(initialState: false)
    private var isAbandoned: Bool { abandoned.withLock { $0 } }
    /// Once-per-episode gate for the "queue unresponsive" diagnostics line.
    private let queueUnresponsiveLogged = OSAllocatedUnfairLock(initialState: false)
    /// Debug-only stall injector (see `pollStallInjector`).
    private let armedStall = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// Watchdog rebuild ladder (queue-confined): attempts since the last
    /// healthy frame, lifetime rebuilds, and the pending backoff timer.
    private var wdAttempt = 0
    private var wdRecreates = 0
    private var watchdogRecreateTimer: (any DispatchSourceTimer)?
    /// Stall hook: the pump has been inside one blocking read past the
    /// watchdog's threshold. Called OFF the renderer queue with the
    /// playing video and the in-asset position of the last frame fed (nil
    /// = start), so the handler can replace this renderer and `abandon()`
    /// it. Repeats every `replacementInterval` while the read stays
    /// blocked. Installed by the handler.
    var onPumpStalled: ((_ url: URL, _ resumeAt: Double?) -> Void)?
    /// The clock held for a rebuilt reader's first frames is about to start
    /// (`releaseFirstFramesHold`): the picture, still until now, will move.
    /// Called on the renderer queue. Installed by the handler, which wakes
    /// the presenters that went idle on the still picture.
    var onFramesExpected: (() -> Void)?

    /// Refresh-cap thinning state (touched only on `queue`). High-fps
    /// sources feed more frames than any display can present (240 fps
    /// content at ≥0.3× on a 60 Hz panel) — every excess frame pays
    /// full enqueue + fan-out + render-server cost while never becoming
    /// visible. `lastKeptPTS` is the content PTS of the last frame that
    /// passed the grid; monotonic across loops/swaps (loop offsetting
    /// keeps PTS rising), and a PTS regression (reader rebuild) resets
    /// it. `displayRefreshCap` is the max refresh among displays this
    /// renderer feeds — 60 Hz until the handler reports better.
    private var lastKeptPTS: CMTime = .invalid
    private var framesDroppedForRefresh: Int = 0
    private var displayRefreshCap: Double = 60

    /// Reader output settings: request DECOMPRESSED frames. VideoToolbox
    /// hardware-decodes ONCE in this process; with passthrough (nil)
    /// every subscribing AVSampleBufferDisplayLayer ran its own
    /// decompression session — N subscribers = N simultaneous 4K decodes,
    /// which saturated the decoder at screensaver entry (wallpaper +
    /// saver layer per display at 1.0×) and produced choppy, staggered
    /// starts. Specifying only the IOSurface key lets the decoder pick
    /// its native pixel format (preserves 8- and 10-bit sources), and
    /// IOSurface backing keeps WindowServer compositing zero-copy.
    nonisolated(unsafe) private static let decodedOutputSettings: [String: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
    ]

    // MARK: - Track orientation

    /// What the reader output needs to present a track upright: the
    /// geometry from `VideoOrientationMath` (the file's
    /// `preferredTransform` plus the user's extra rotation) and the
    /// track's colour tags, which the composition carries so HDR clips
    /// keep their transfer function. Loaded once per asset, off the
    /// queue, together with the track.
    struct TrackPresentation {
        let geometry: VideoOrientationMath.DisplayGeometry
        let preferredTransform: CGAffineTransform
        let extraRotation: Int
        /// End of the track, for the composition instruction's range.
        let trackEnd: CMTime
        let colorPrimaries: String?
        let colorTransferFunction: String?
        let colorYCbCrMatrix: String?

        var needsComposition: Bool { !geometry.isIdentity }

        var summary: String {
            let t = preferredTransform
            let matrix = String(format: "[%.0f %.0f %.0f %.0f]", t.a, t.b, t.c, t.d)
            return needsComposition
                ? "composition \(Int(geometry.renderSize.width))×\(Int(geometry.renderSize.height)) (preferredTransform=\(matrix) extra=\(extraRotation)°)"
                : "identity, track output (preferredTransform=\(matrix) extra=\(extraRotation)°)"
        }
    }

    /// Load the orientation inputs for `track` (async property loads —
    /// never on the render queue) and fold in `extraRotation`.
    static func loadPresentation(track: AVAssetTrack, extraRotation: Int) async -> TrackPresentation {
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        let size = (try? await track.load(.naturalSize)) ?? .zero
        let descriptions = (try? await track.load(.formatDescriptions)) ?? []
        let timeRange = (try? await track.load(.timeRange)) ?? .invalid
        func tag(_ key: CFString) -> String? {
            guard let description = descriptions.first else { return nil }
            return CMFormatDescriptionGetExtension(description, extensionKey: key) as? String
        }
        return TrackPresentation(
            geometry: VideoOrientationMath.displayGeometry(naturalSize: size, preferredTransform: transform,
                                                          extraRotation: extraRotation),
            preferredTransform: transform,
            extraRotation: extraRotation,
            trackEnd: timeRange.isValid ? timeRange.end : .invalid,
            colorPrimaries: tag(kCMFormatDescriptionExtension_ColorPrimaries),
            colorTransferFunction: tag(kCMFormatDescriptionExtension_TransferFunction),
            colorYCbCrMatrix: tag(kCMFormatDescriptionExtension_YCbCrMatrix)
        )
    }

    /// The reader output for `track`: the raw track output for clips that
    /// need no rotation (every Apple video — byte-for-byte the historical
    /// path), a composition output that applies the rotation otherwise,
    /// so every consumer downstream (fan-out, spanned slicing, snapshots,
    /// the contents-swap presenter) sees upright frames.
    private static func makeOutput(track: AVAssetTrack, presentation: TrackPresentation,
                                   frameRate: Float) -> AVAssetReaderOutput {
        let output: AVAssetReaderOutput
        if presentation.needsComposition {
            let composed = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: decodedOutputSettings)
            composed.videoComposition = makeComposition(track: track, presentation: presentation, frameRate: frameRate)
            output = composed
        } else {
            output = AVAssetReaderTrackOutput(track: track, outputSettings: decodedOutputSettings)
        }
        output.alwaysCopiesSampleData = false
        return output
    }

    /// One instruction over the whole track applying the display
    /// transform. Frame timing follows the source track (VFR clips keep
    /// their PTS, which the loop math and the catch-up watermark rely
    /// on); `frameDuration` is still required and set from the nominal
    /// rate. Colour tags are copied when the track carries all three so
    /// HDR sources are composed in their own colour space.
    private static func makeComposition(track: AVAssetTrack, presentation: TrackPresentation,
                                        frameRate: Float) -> AVVideoComposition {
        var layer = AVVideoCompositionLayerInstruction.Configuration(assetTrack: track)
        layer.setTransform(presentation.geometry.transform, at: .zero)
        let end = presentation.trackEnd
        var instruction = AVVideoCompositionInstruction.Configuration()
        instruction.timeRange = CMTimeRange(start: .zero, end: end.isNumeric && end > .zero ? end : .positiveInfinity)
        instruction.layerInstructions = [AVVideoCompositionLayerInstruction(configuration: layer)]
        let fps = frameRate > 1 ? frameRate : 30
        var configuration = AVVideoComposition.Configuration()
        configuration.renderSize = presentation.geometry.renderSize
        configuration.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps.rounded()))
        configuration.sourceTrackIDForFrameTiming = track.trackID
        configuration.instructions = [AVVideoCompositionInstruction(configuration: instruction)]
        if let primaries = presentation.colorPrimaries,
           let transfer = presentation.colorTransferFunction,
           let matrix = presentation.colorYCbCrMatrix {
            configuration.colorPrimaries = primaries
            configuration.colorTransferFunction = transfer
            configuration.colorYCbCrMatrix = matrix
        }
        return AVVideoComposition(configuration: configuration)
    }

    /// EXIF orientation that rotates a picture clockwise by `degrees`.
    private static func exifOrientation(clockwiseDegrees degrees: Int) -> CGImagePropertyOrientation {
        switch ((degrees % 360) + 360) % 360 {
        case 90: return .right
        case 180: return .down
        case 270: return .left
        default: return .up
        }
    }

    /// Sample-buffer display layers receiving the broadcast. Every
    /// subscriber registers its own `requestMediaDataWhenReady` feed
    /// callback (see `startFeeding`): any of them can drive the shared
    /// reader, and the fan-out keeps them all fed — there is no single
    /// "pacer" whose stall or removal can freeze the rest.
    private(set) var subscribers: [AVSampleBufferDisplayLayer] = []

    /// Variant D ghost hosts: contents-swap layers registered by the
    /// handler so transitions can freeze ghosts over them — their AVSBDL
    /// twins are off-tree orphans that fail the ghost pass's superlayer
    /// guard. Weak (the handler owns layer lifetime); mutated on `queue`.
    private let ghostHosts = NSHashTable<CALayer>.weakObjects()

    func addGhostHost(_ layer: CALayer) {
        queue.async { self.ghostHosts.add(layer) }
    }

    func removeGhostHost(_ layer: CALayer) {
        queue.async { self.ghostHosts.remove(layer) }
    }

    /// Everything a transition should freeze a ghost over: in-tree
    /// AVSBDL subscribers (orphans are filtered by the superlayer guard
    /// in the ghost pass) plus registered contents-swap layers. Call on
    /// `queue`.
    private func transitionTargets() -> [CALayer] {
        subscribers + ghostHosts.allObjects
    }

    /// Per-layer revival bookkeeping for `.failed` sampleBufferRenderers —
    /// throttles recovery attempts (once per 2 s per layer) and counts them
    /// in a rolling 60 s window so a permanently sick layer logs a loud
    /// beacon instead of spamming the pump. `lifetime` never resets and
    /// drives log suppression: an abandoned-window layer (Tahoe agent
    /// churn) revives every 2 s FOREVER — 813 spam lines in one field
    /// session — so only revivals #1-3 and every 10th log. Mutated only
    /// on `queue`.
    private var layerRevivals: [ObjectIdentifier: (count: Int, windowStart: CFAbsoluteTime, lastAttempt: CFAbsoluteTime, lifetime: Int)] = [:]

    /// Wall-clock of each subscriber's attach, surfaced as `age=` in the
    /// snapshot — an old subscriber with a runaway skip total is the
    /// abandoned-window signature at a glance. Renderer queue only.
    private var subscribedAt: [ObjectIdentifier: CFAbsoluteTime] = [:]

    /// Short within-process identity for a layer, so revival lines can
    /// be correlated across a log (there's no wid at renderer level).
    private static func layerTag(_ layer: AVSampleBufferDisplayLayer) -> String {
        let ptr = UInt(bitPattern: Unmanaged.passUnretained(layer).toOpaque())
        return String(ptr & 0xFFFFF, radix: 16)
    }

    /// Per-subscriber consecutive fan-out skips (`isReadyForMoreMediaData`
    /// false). A momentarily-full layer skips a handful and catches up;
    /// a layer stuck not-ready skips FOREVER with healthy status — the
    /// 2026-07-08 spanned split (left window frozen on an old video while
    /// the right played, same renderer) was exactly this, invisible to
    /// the `.failed`/needsFlush sweeps and the renderer-global watchdog.
    /// At `stuckSkipThreshold` the layer gets the revival treatment.
    /// Renderer queue only.
    private var consecutiveSkips: [ObjectIdentifier: Int] = [:]
    /// Lifetime skip totals (diagnostics only — `skips=` in the snapshot).
    private var totalSkips: [ObjectIdentifier: Int] = [:]
    /// ~1 s of 240 fps content, ~8 s of 30 fps — long enough that a
    /// genuine burst of back-pressure never trips it.
    private static let stuckSkipThreshold = 240

    /// Per-subscriber high-water mark of successfully enqueued PTS
    /// (loop-adjusted timeline). Drives `catchUpLaggards()`: a layer
    /// whose mark trails `lastFanoutPTS` missed frames while full and
    /// gets them re-offered from the in-flight ring. Cleared with the
    /// ring on every timeline reset. Renderer queue only.
    private var lastEnqueuedPTS: [ObjectIdentifier: CMTime] = [:]
    /// Newest PTS the fan-out has offered to subscribers.
    private var lastFanoutPTS: CMTime = .invalid
    /// Lifetime frames recovered by the catch-up pass (diagnostics —
    /// `caughtUp=` in the snapshot).
    private var framesCaughtUp: UInt64 = 0

    /// Total failed-layer revivals since this renderer started, surfaced
    /// in `diagnosticsSnapshot()` so tester logs show healing at a glance.
    private var layerRevives = 0

    /// Revival back-off (churn mitigation): after this many revivals in
    /// one episode the layer is treated as agent-abandoned — probes drop
    /// from every 2 s to every `revivalBackoffInterval`. A quiet gap of
    /// `revivalEpisodeReset` closes the episode, so a layer that healed
    /// and jams again much later starts fresh at the fast cadence.
    private static let revivalBackoffAfter = 12
    private static let revivalBackoffInterval: CFAbsoluteTime = 300
    private static let revivalEpisodeReset: CFAbsoluteTime = 600

    /// Whether `layer` is currently in a stuck skip-streak (not-ready
    /// across a whole fan-out streak — the abandoned-window signature).
    /// Sync hop onto the renderer queue; called rarely (churn-eviction
    /// checks on acquire).
    func isSubscriberStuck(_ layer: AVSampleBufferDisplayLayer) -> Bool {
        published.withLockUnchecked { $0.stuckIDs.contains(ObjectIdentifier(layer)) }
    }

    /// Pixel buffer of the newest DECODED frame — may run ≤~2 s ahead
    /// of the visible frame (decode order). Survives deep pause and
    /// recreates (only an explicit swap clears `lastSample`), which is
    /// exactly why the acquire prime and the snapshot reply use it as
    /// the fallback when the presenting ring is empty. Mirror read — never
    /// waits on the renderer queue.
    func lastDecodedImageBuffer() -> CVPixelBuffer? {
        published.withLockUnchecked { $0.lastSample }.flatMap { CMSampleBufferGetImageBuffer($0) }
    }

    /// Cheap content identity for the disk-snapshot dedupe: current
    /// asset + coarse timebase position. Identical while paused —
    /// nothing new presents, and re-encoding that unchanged frame was
    /// the bulk of the 2026-08-29 disk-write diagnostics (505 × ~4 MB).
    /// Mirror read; safe from any thread.
    func snapshotIdentity() -> String {
        let name = published.withLockUnchecked { $0.asset.url.lastPathComponent }
        let time = CMTimebaseGetTime(timebase).seconds
        // To a hundredth of a second (`SavedPictureRule.identity`): to a
        // tenth, a picture up to three frames old counted as unchanged.
        return SavedPictureRule.identity(name: name, position: time)
    }

    /// Latched true between detecting end-of-reader and the swap/rebuild
    /// re-registering the feed, so a second already-queued driver callback
    /// can't race into a double swap. Mutated only on `queue`.
    private var feedSuspended = false

    /// Set while a resume waits for its rebuilt reader's first frames, the
    /// clock stopped (`FirstFramesHold`). Queue-confined.
    private var firstFramesHold: FirstFramesHold?
    /// A window joined while paused, so no feed was registered on it
    /// (`addSubscriber`). The resume registers the feeds. Queue-confined.
    private var feedPendingResume = false
    /// A hold for a renderer that has fed nothing yet has been given once:
    /// at its first window's join, or at the resume that registers a feed
    /// skipped while paused. `framesEnqueued` counts over the renderer's
    /// life, so without this a reader that never decodes was held again at
    /// every such join or resume, keeping the feed watchdog away. Holds for
    /// a rebuilt reader are not counted. Queue-confined.
    private var neverFedHoldGiven = false

    /// An explicit swap arrived with no pre-buffered next reader (deep
    /// pause nils both readers; back-to-back advances outrun the async
    /// prepare). The swap defers until `installNextReader` lands instead
    /// of rebuilding the CURRENT asset with a passthrough reader — the
    /// old fallback's compressed samples carry no image buffer, so every
    /// variant-D window (ring → contents-swap presenter) froze while
    /// playback continued invisibly (2026-08-29 field bundle). Remembers
    /// the swap flavor so a deferred natural EOF stays gapless.
    /// Queue-confined.
    private var pendingSwapWhenPrepared = false
    private var pendingSwapFlush = false

    /// One-shot beacon: a compressed sample reached the pump. Should be
    /// impossible with every reader decoded — scream once if it returns.
    private var warnedCompressedSamples = false

    /// What the playlist hooks hand over for a loop boundary or a jump:
    /// the file to play and the entry's play-duration override (seconds
    /// of playtime; nil = play once). Carried with the pop rather than
    /// looked up by URL — the same video can sit twice in a playlist
    /// with different durations.
    struct NextVideo {
        let url: URL
        let playDuration: Double?
    }

    /// Forward-direction playlist hook. The handler installs this with
    /// `ExtensionVideoLoader.getNextVideo(...)`. The request says WHY the
    /// renderer is asking: only a pass boundary or an explicit advance
    /// may hand the slot to a stashed live entry (see `NextVideoRequest`).
    var nextVideoProvider: ((NextVideoRequest) -> NextVideo?)?
    /// The pick popped for the next reader that has not played yet. The
    /// playlist cursor is already ON it, so when the pipeline is rebuilt
    /// (a deep pause's resume, an error recovery) popping again gave the
    /// entry AFTER it: one entry skipped per pause over 30 s. Kept here and
    /// prepared again instead, while it is still what a pop would give
    /// (`unplayedPickIsCurrent`). Queue-confined.
    private var unplayedPick: NextVideo?
    /// Whether a kept pick is still current: listed in the playlist, on
    /// disk, fits the time-of-day rule. Installed by the handler.
    var unplayedPickIsCurrent: ((URL) -> Bool)?
    /// Live handoff, for the play-duration cut: is a live entry stashed
    /// for this slot (the provider answered nil because the NEXT entry
    /// needs the other engine)…
    var hasPendingEngineSwitch: (() -> Bool)?
    /// …and hand the slot over now. Returns false when nothing was
    /// stashed any more.
    var triggerPendingEngineSwitch: (() -> Bool)?
    /// Extra rotation (degrees, clockwise) the user set for the video at
    /// a URL — the Library's per-video override. Consulted whenever a
    /// reader is built for a URL the hooks handed us (next / previous /
    /// jump); the first video's value arrives through `create`. nil or 0
    /// means "the file's own metadata only".
    var rotationOverrideProvider: ((URL) -> Int)?

    /// Mirror for backward direction, called by `regressNow()`.
    var previousVideoProvider: (() -> NextVideo?)?

    /// Fired on the renderer queue whenever the playing video CHANGES
    /// (natural EOF rotation and manual swaps alike; same-URL loops
    /// don't fire), AFTER the off-queue mirror names the new asset and
    /// its ptsOffset — `currentAssetURL` / `statusSnapshot()` read from
    /// or after this hook see the new video (the Location overlay used to
    /// resolve the previous one). The handler debounces this into a
    /// status write so the Companion's now-playing follows organic
    /// rotation — do NOT do synchronous work here, and never call back
    /// into `queue.sync` readers from it.
    var onVideoChanged: (() -> Void)?

    // MARK: - Construction

    /// " playFor=Ns" for log lines; empty without an override.
    private static func playForSuffix(_ playDuration: Double?) -> String {
        playDuration.map { String(format: " playFor=%.0fs", $0) } ?? ""
    }

    /// Build a renderer for the given video. The caller must attach
    /// at least one subscriber via `addSubscriber(_:)` before — or
    /// shortly after — calling `start()`; until then the timebase
    /// stays at rate 0 and no feeding happens.
    static func create(videoURL: URL, startAt: Double? = nil, extraRotation: Int = 0,
                       playDuration: Double? = nil) async throws -> VideoRenderer {
        let asset = AVURLAsset(url: videoURL)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSLocalizedDescriptionKey: "No video track found in \(videoURL.lastPathComponent)",
            ])
        }
        let fps = (try? await track.load(.nominalFrameRate)) ?? 30
        let presentation = await loadPresentation(track: track, extraRotation: extraRotation)
        debugLog("🔄 [Renderer] \(videoURL.lastPathComponent): \(presentation.summary)\(playForSuffix(playDuration))")
        return try VideoRenderer(asset: asset, videoTrack: track, frameRate: fps, startAt: startAt,
                                 presentation: presentation, playDuration: playDuration)
    }

    /// Resume offset for the FIRST video only (cold-start resume from
    /// the playlist's persisted playbackTimestamp). Subsequent videos
    /// start at zero as before; deep-pause recreates resume via
    /// `deepPauseResumePosition`.
    private let startOffset: CMTime

    /// In-asset position captured at deep pause so `recreatePlayback()`
    /// resumes where the video stopped instead of restarting the clip
    /// (the "video rolls back at saver engage" report). One-shot:
    /// consumed by the next recreate, cleared on video switch and stop.
    private var deepPauseResumePosition: CMTime = .zero

    private init(asset: AVURLAsset, videoTrack: AVAssetTrack, frameRate: Float, startAt: Double? = nil,
                 presentation: TrackPresentation, playDuration: Double? = nil) throws {
        // Read now: a static is made at its first use, and the first landing is too late.
        _ = Self.processStarted
        self.asset = asset
        self.videoTrack = videoTrack
        self.presentation = presentation
        self.currentFrameRate = frameRate
        self.currentPlayDuration = playDuration
        self.startOffset = startAt.map { CMTime(sanitizedSeconds: $0, "start offset") } ?? .zero
        self.published = OSAllocatedUnfairLock(uncheckedState: Published(
            asset: asset, extraRotation: presentation.extraRotation, lastEnqueueAt: CFAbsoluteTimeGetCurrent()
        ))

        // Practically never fails, but a crash here takes down the
        // whole extension (black wallpaper on every display) — throw
        // instead and let the acquire path surface the error.
        var tb: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &tb,
        )
        guard status == noErr, let timebase = tb else {
            throw NSError(domain: "com.glouel.aerial.renderer", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "CMTimebaseCreateWithSourceClock failed (\(status))",
            ])
        }
        self.timebase = timebase
        CMTimebaseSetTime(timebase, time: .zero)
        // Rate stays 0 until first subscriber + start() — prevents the
        // timebase from advancing during the async gap between init
        // and start, which would cause the first batch of frames to
        // be "late" and dropped.
        CMTimebaseSetRate(timebase, rate: 0.0)
        self.transition = VideoTransitionCoordinator(timebase: timebase, queue: queue)
    }

    // MARK: - Audio (optional sidecar)

    /// Audio gate: the video's soundtrack plays only while the timebase
    /// ACTUALLY runs at 1.0× — screensaver, or wallpaper at 100% speed.
    /// Never during ramps (audio fades instead of pitch-following), and
    /// never on the lock screen (`lockedScreenRate` is also 1.0, so the
    /// physical-rate check alone can't exclude it). Read on `queue`.
    private var audioShouldPlay: Bool {
        audioEnabled && audioDesiredVolume > 0.001
            && lockedScreenCount == 0
            && activeRampKind == nil
            && !effectivePaused
            && !subscribers.isEmpty
            && abs(Double(CMTimebaseGetRate(timebase)) - 1.0) < 0.01
    }

    /// Converge the audio sidecar to the gate. Must run on `queue`.
    private func reconcileAudio(context: String) {
        guard isRunning else { return }
        audio?.reconcile(
            shouldPlay: audioShouldPlay,
            asset: asset,
            videoTime: CMTimebaseGetTime(timebase),
            ptsBase: ptsOffset,
            context: context
        )
    }

    /// Companion's audio intent (audio-owner policy already folded into
    /// `enabled` by the handler). Applies live via the reconcile.
    func setAudio(enabled: Bool, volume: Double) {
        queue.async { [weak self] in
            guard let self else { return }
            let vol = Float(max(0, min(1, volume)))
            guard audioEnabled != enabled || audioDesiredVolume != vol else { return }
            audioEnabled = enabled
            audioDesiredVolume = vol
            if enabled, audio == nil {
                let pipeline = AudioPipeline(queue: queue)
                pipeline.requestReconcile = { [weak self] context in
                    self?.reconcileAudio(context: context)
                }
                audio = pipeline
            }
            audio?.setDesiredVolume(vol)
            debugLog("  [Renderer] audio → \(enabled ? "on" : "off") vol=\(String(format: "%.2f", vol))")
            reconcileAudio(context: enabled ? "audio-on" : "audio-off")
        }
    }

    // MARK: - Subscribers

    /// Build a new display layer suitable for subscription. Caller is
    /// responsible for parenting it (`rootLayer.addSublayer(...)`).
    static func makeDisplayLayer(size: CGSize, contentsScale: CGFloat) -> AVSampleBufferDisplayLayer {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspectFill
        layer.frame = CGRect(origin: .zero, size: size).sanitized("display layer")
        layer.contentsScale = contentsScale
        return layer
    }

    /// Attach a display layer. Sets its `controlTimebase` to ours, so
    /// the renderer paces it. The first attached subscriber becomes
    /// the pacer (drives requestMediaDataWhenReady); subsequent ones
    /// are passive — they receive the same samples synchronously.
    func addSubscriber(_ layer: AVSampleBufferDisplayLayer) {
        queue.async { [weak self] in
            guard let self, isRunning else { return }
            // A layer is subscribed at most once (attachedRendererKey is
            // what guarantees it; this is the backstop): a duplicate would
            // be fed twice and leave a ghost entry behind after a single
            // removeSubscriber.
            guard !subscribers.contains(where: { $0 === layer }) else {
                debugLog("  [Renderer] subscriber already attached (layer \(Self.layerTag(layer))) — ignoring duplicate")
                return
            }
            // The layer may arrive from the other engine (live↔file switch,
            // re-key) holding that engine's queued frames. Their PTS mean
            // nothing on this timebase and the layer never asks for more
            // data behind them — the feed starved after 2 frames
            // (2026-11-16). Empty it before slaving it to our timeline.
            // It also claims the layer, so the renderer it leaves does not
            // cancel the request registered below (`DisplayLayerFeedOwners`).
            SubscriberLayerHandover.adopt(layer, timebase: self.timebase, owner: self)
            let wasEmpty = subscribers.isEmpty
            subscribers.append(layer)
            subscribedAt[ObjectIdentifier(layer)] = CFAbsoluteTimeGetCurrent()
            debugLog("  [Renderer] subscriber +1 → \(subscribers.count) total (layer \(Self.layerTag(layer)))")
            // Instant join: present the most recent decoded frame right
            // away. Without this the new layer stays black (or on its
            // snapshot prime) until the timebase reaches the PTS of the
            // first streamed sample — which ends at a different moment
            // on every display, making multi-screen saver entry look
            // staggered.
            if let sample = lastSample, let immediate = Self.displayImmediatelyCopy(of: sample) {
                layer.sampleBufferRenderer.enqueue(immediate)
            }
            // ...then replay the in-flight (not-yet-presented) samples so
            // the join keeps presenting on the shared timebase instead of
            // sitting on the prime until this layer's feed callback fires.
            // Readiness-gated and capped to the near-now PTS window —
            // see `replayInflight`.
            let replayed = replayInflight(into: layer)
            if replayed > 0 {
                debugLog("  [Renderer] instant-join replayed \(replayed) in-flight frame(s) (window-capped)")
            }
            // Watermark rides the replayed frames (raised per enqueue);
            // anything the window/readiness gate held back stays in the
            // ring for catchUpLaggards() once the layer has room.
            // First subscriber after an idle gap kicks the timebase
            // (start() leaves it at rate 0 while there's nobody to feed,
            // and reassert holds it at 0 whenever the last one leaves). A
            // paused renderer with no reader is a deep pause or a resume
            // deferred while idle — the reassert rebuilds it.
            // The first window of a renderer that has fed nothing yet (a new
            // one: `start()` runs before any window subscribes, every Screen
            // Saver start in a new process). Its reader decodes from the
            // keyframe before the start position: started now, the clock ran
            // ahead of the first frame and the picture jumped forward
            // (`FirstFramesHold`). The reassert below then leaves the clock
            // stopped.
            if wasEmpty, currentReader != nil, !isPaused, framesEnqueued == 0, firstFramesHold == nil, !neverFedHoldGiven {
                neverFedHoldGiven = true
                beginFirstFramesHold()
                debugLog("  [Renderer] starting once the reader has fed \(FirstFramesHold.framesNeeded) frames, clock held at \(String(format: "%.1f", CMTimebaseGetTime(timebase).seconds))s")
            }
            // Joined while paused: no feed is registered below. Set before the
            // reassert, which may resume a pause put off while there were no
            // windows: set after it, that resume found no skipped feed and
            // left this layer without one until the feed watchdog rebuilt
            // the reader from the video's beginning.
            if currentReader != nil, isPaused {
                feedPendingResume = true
            }
            if wasEmpty, currentReader != nil || isPaused {
                reassertPlaybackState(context: "subscriber+1")
            } else if wasEmpty, currentReader == nil, wdAttempt > 0, watchdogRecreateTimer == nil {
                // The watchdog killed the reader while nobody was
                // subscribed — rebuild now that someone is.
                scheduleWatchdogRecreate(after: 0)
            }
            // Join the driver pool — every subscriber drives its own feed,
            // so no single layer is the pacer. Skipped while paused or
            // mid-swap; `startFeeding()` registers it then.
            if currentReader != nil, !isPaused, !feedSuspended {
                registerFeed(on: layer)
            }
            publish()
        }
    }

    func removeSubscriber(_ layer: AVSampleBufferDisplayLayer) {
        queue.async { [weak self] in
            guard let self else { return }
            // An abandoned renderer gets here long after the layer moved
            // to its replacement — leave the layer's (new) feed alone.
            guard !isAbandoned else {
                subscribers.removeAll { $0 === layer }
                // Only our claim goes, if it is still ours.
                DisplayLayerFeedOwners.shared.release(layer: ObjectIdentifier(layer), owner: ObjectIdentifier(self)) {}
                return
            }
            subscribers.removeAll { $0 === layer }
            // Leave nothing of ours on the layer: in-flight frames wait on
            // this timebase, which is held at rate 0 once the last
            // subscriber leaves — the next engine's frames queued behind
            // them forever (2026-11-15: 154 GiB of live frames).
            // Not if another renderer has taken the layer already: this
            // runs on our queue, its join on its own, and a cancel or a
            // flush landing second would end its feed or drop its frames.
            let released = SubscriberLayerHandover.release(layer, from: timebase, owner: self) {
                layer.sampleBufferRenderer.stopRequestingMediaData()
            }
            if !released {
                debugLog("  [Renderer] layer \(Self.layerTag(layer)) already feeds from another renderer — its request left alone")
            }
            layerRevivals.removeValue(forKey: ObjectIdentifier(layer))
            consecutiveSkips.removeValue(forKey: ObjectIdentifier(layer))
            totalSkips.removeValue(forKey: ObjectIdentifier(layer))
            lastEnqueuedPTS.removeValue(forKey: ObjectIdentifier(layer))
            subscribedAt.removeValue(forKey: ObjectIdentifier(layer))
            // Its scene is going away — ghosts stacked over it would
            // orphan on a dead context.
            transition.removeGhosts(for: layer)
            debugLog("  [Renderer] subscriber -1 → \(subscribers.count) total")
            // No pacer handoff: every remaining layer drives its own feed,
            // so dropping one (screen disconnect / Space churn) never stalls
            // the rest and needs no re-election.
            if subscribers.isEmpty {
                // Nobody watching: hold the timebase. It used to keep
                // running at the nominal rate while the pump idled, so the
                // timeline drifted seconds ahead of the decoder, the
                // persisted position ran past short clips, and the next
                // join/cold start fast-forwarded through late frames
                // (2026-09-21 saver-only bundle). A pause landing (.down)
                // finishes on its own — it ends at rate 0 anyway.
                if activeRampKind != .down { cancelRamp() }
                reassertPlaybackState(context: "subscriber-0")
            }
            publish()
        }
    }

    func feedsLayer(_ layer: AVSampleBufferDisplayLayer) -> Bool {
        published.withLockUnchecked { $0.subscriberIDs.contains(ObjectIdentifier(layer)) }
    }

    var subscriberCount: Int {
        published.withLockUnchecked { $0.subscriberIDs.count }
    }

    // MARK: - Lifecycle

    /// Start playback. Opens the reader and starts the timebase if a
    /// subscriber is already attached. If not, waits — the first
    /// `addSubscriber` after start() will kick the feed loop.
    func start() {
        guard let reader = try? AVAssetReader(asset: asset) else { return }
        // Cold-start resume: read from the persisted position and set the
        // timebase to match — samples arrive with PTS ≥ offset, so the
        // first frame presents immediately at the resumed position. Loop
        // math is unaffected (ptsOffset stays 0; lastEnqueuedEnd tracks
        // absolute PTS). A stale position past the clip (older builds let
        // the idle timebase drift and persisted it) would seek past the
        // last sample — instant EOF and a late-frame fast-forward through
        // the next clip — so it is clamped to the clip here, the only
        // place that knows the duration synchronously.
        let clipSeconds = videoTrack.timeRange.duration.seconds
        let resumeSeconds = PlaybackMath.resumeStart(requested: startOffset.seconds, clipDuration: clipSeconds)
        let effectiveStart: CMTime = resumeSeconds > 0 ? startOffset : .zero
        if startOffset > .zero, resumeSeconds == 0 {
            debugLog("⏱ [Renderer] resume position \(String(format: "%.1f", startOffset.seconds))s beyond clip (\(String(format: "%.1f", clipSeconds))s) — starting from 0")
        }
        if effectiveStart > .zero {
            reader.timeRange = CMTimeRange(start: effectiveStart, duration: .positiveInfinity)
        }
        let output = Self.makeOutput(track: videoTrack, presentation: presentation, frameRate: currentFrameRate)
        reader.add(output)
        reader.startReading()

        // Everything below is state the render queue reads — publish it ON
        // the queue, like stop() does. makeRenderer queues setNominalRate /
        // setAudio before calling start(), and their reconcile read
        // `ptsOffset` while this thread was still writing it (three-word
        // CMTime torn write; TSan on the live extension, 2026-09-05).
        // Nothing in here re-enters `queue` synchronously: prepareNextReader
        // is queue.async, startFeeding only registers callbacks on `queue`.
        queue.sync {
            CMTimebaseSetTime(timebase, time: effectiveStart)

            currentReader = reader
            currentOutput = output
            ptsOffset = .zero
            lastEnqueuedEnd = .zero
            // Bounded loop: the entry's budget window opens where playback
            // starts (the resumed position on a cold start).
            budgetStartTB = effectiveStart
            budgetCutTB = nil
            budgetCutSwitchesEngine = false
            budgetCutFired = false
            boundedLoopPasses = 0

            // Only start the timebase if we have a subscriber to feed.
            // Otherwise it advances while we're waiting and the first
            // frame would be "late."
            if !subscribers.isEmpty {
                CMTimebaseSetRate(timebase, rate: effectiveRate)
            }

            prepareNextReader(request: .initial)
            if !subscribers.isEmpty {
                startFeeding()
            }
            publish()
        }
    }

    /// Stop playback. Tears down on the queue, serialized with the pump,
    /// with a bound so a teardown can never hang behind a wedged pump (the
    /// teardown timer thread used to block forever). If the bound lapses
    /// the renderer is marked abandoned and the teardown stays queued: it
    /// runs when the blocking read returns, and holds `self` until then.
    ///
    /// The readers are NEVER cancelled from this thread. `cancelReading()`
    /// against a read in flight tears the reader down under the waiting
    /// pump (2026-10-22 engine-switch crashes; 2026-11-12 bundle: 22
    /// EXC_BAD_ACCESS in FigSemaphoreWaitRelative right after an off-queue
    /// cancel).
    ///
    /// The three timers are the queue's own (they fire there and are set
    /// there) and are cancelled in the queued body: cancelled from here,
    /// Thread Sanitizer caught the ramp timer against a window leaving
    /// (Magic Window Air, 2026-12-11). A wedged queue fires none of them
    /// meanwhile.
    func stop() {
        // Already replaced and abandoned: its teardown is queued behind
        // the blocked read — nothing to wait for.
        guard !isAbandoned else { return }
        let finished: Void? = BoundedSync.run(on: queue, timeout: .seconds(5)) { [self] in
            teardownOnQueue()
        }
        if finished == nil {
            abandoned.withLock { $0 = true }
            debugLog("⚠️ [Renderer] stop(): queue unresponsive after 5s — renderer abandoned, teardown left queued behind the blocked read")
        }
    }

    /// Give up on this renderer without waiting for its queue: the
    /// handler replaced it because its pump is stuck inside a blocking
    /// read. Returns immediately. The teardown is queued behind that read
    /// and keeps `self` (and so the reader the read is using) alive until
    /// it returns — if it never does, this renderer, its reader and its
    /// pump thread stay parked for the life of the process. Any thread.
    func abandon(reason: String) {
        let first = abandoned.withLock { was -> Bool in
            defer { was = true }
            return !was
        }
        guard first else { return }
        let name = published.withLockUnchecked { $0.asset.url.lastPathComponent }
        debugLog("🐕 [Renderer] abandoned (\(reason), asset=\(name)) — teardown queued behind the blocked read")
        let since = ProcessInfo.processInfo.systemUptime
        queue.async { [self] in
            teardownOnQueue()
            debugLog("🐕 [Renderer] abandoned renderer's read returned after \(String(format: "%.1f", ProcessInfo.processInfo.systemUptime - since))s — torn down on its queue (asset=\(name))")
        }
    }

    /// The teardown body. On `queue` — the only place a reader is ever
    /// cancelled, so never against a read in flight.
    private func teardownOnQueue() {
        isRunning = false
        firstFramesHold = nil
        cancelDeepPauseTimer()
        // Also ends the landing.
        cancelRamp()
        cancelWatchdogRecreateTimer()
        endCruise("stopped")
        // Also what a pause had kept on record.
        noteSmoothingInUse(nil)
        if let timer = cutDipTimer {
            CMTimebaseRemoveTimerDispatchSource(timebase, timerSource: timer)
            timer.cancel()
            cutDipTimer = nil
        }
        landingPresenter.releaseMaker()
        deepPauseResumePosition = .zero
        audio?.teardown()
        transition.teardown()
        if isAbandoned {
            // The layers were migrated to the replacement renderer long
            // ago; stopping their media requests here would kill ITS feed.
            // Only our claims go, where they are still ours.
            for layer in subscribers {
                DisplayLayerFeedOwners.shared.release(layer: ObjectIdentifier(layer), owner: ObjectIdentifier(self)) {}
            }
            subscribers.removeAll()
        } else {
            stopFeedingAll()
            // The claims go with the renderer; one taken by another renderer
            // since is left to it.
            for layer in subscribers {
                DisplayLayerFeedOwners.shared.release(layer: ObjectIdentifier(layer), owner: ObjectIdentifier(self)) {}
            }
        }
        currentReader?.cancelReading()
        nextReader?.cancelReading()
        nextPreload.invalidate()
        publish()
    }

    // MARK: - Pause / Resume (reason-based)

    /// Add a pause reason. Idempotent per reason; the physical pause
    /// lands via `reassertPlaybackState()` (deferred while a saver/lock
    /// presents — except `.policy`, which always wins).
    func pause(reason: PauseReasons) {
        queue.async { [weak self] in
            guard let self, !pauseReasons.contains(reason) else { return }
            pauseReasons.insert(reason)
            reassertPlaybackState(context: "+\(reason.summary)")
        }
    }

    /// Remove a pause reason. Playback resumes only when NO reason
    /// remains — the set IS the cross-source arbitration (a battery
    /// clear can never un-pause a user pause, coverage never overrides
    /// either).
    func resume(reason: PauseReasons) {
        queue.async { [weak self] in
            guard let self, pauseReasons.contains(reason) else { return }
            pauseReasons.remove(reason)
            reassertPlaybackState(context: "-\(reason.summary)")
        }
    }

    /// Bulk-set the Companion-driven reasons (user/battery/coverage/
    /// thermal/camera), preserving `.policy`. Used to seed fresh
    /// renderers at acquire/rekey and by the control listener's lineage
    /// re-baseline.
    func syncCompanionPauseReasons(user: Bool, battery: Bool, coverage: Bool, thermal: Bool, camera: Bool, systemSleep: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            var next = pauseReasons.intersection(.policy)
            if user { next.insert(.user) }
            if battery { next.insert(.battery) }
            if coverage { next.insert(.coverage) }
            if thermal { next.insert(.thermal) }
            if camera { next.insert(.camera) }
            if systemSleep { next.insert(.systemSleep) }
            guard next != pauseReasons else { return }
            pauseReasons = next
            reassertPlaybackState(context: "seed")
        }
    }

    /// System presentation policy (activityState). `paused` (suspended —
    /// display asleep) force-pauses even while a saver/lock presents.
    /// `animated` rides the lock-transition ramps.
    func applyActivityPolicy(paused: Bool, animated: Bool) {
        queue.async { [weak self] in
            guard let self, isRunning else { return }
            guard pauseReasons.contains(.policy) != paused else { return }
            if paused {
                pauseReasons.insert(.policy)
            } else {
                pauseReasons.remove(.policy)
            }
            // `animated` is legacy (kept for the protocol signature):
            // policy pauses are instant by rule, and every resume eases
            // via the reassert now.
            reassertPlaybackState(context: paused ? "+policy" : "-policy")
        }
    }

    /// THE pause/rate choke point: converges the physical timebase state
    /// (`isPaused` + rate) to the current intent (`effectivePaused`) and
    /// the current `effectiveRate`. Called after EVERY mutation — reason
    /// changes, saver/lock transitions, nominal-rate changes, subscriber
    /// arrival, ramp completions — so nothing can strand a stale rate or
    /// a dropped pause. Must run on `queue`.
    ///
    /// Ramp discipline: a live ramp owns the rate — this never writes the
    /// rate mid-ramp, and every ramp completion calls back here so intent
    /// or rate changes made DURING a ramp land at its end. Converging
    /// INTO a pause cancels a live ramp (the old model let a rampUp keep
    /// easing the rate up over a freshly paused renderer).
    private func reassertPlaybackState(easeRate: Bool = false, context: String = "") {
        guard isRunning else { return }
        // Audio converges after every playback-state decision; the defer
        // covers every return path (ramp starts, instant pauses, direct
        // rate sets). The reconcile no-ops when nothing changed.
        defer {
            reconcileAudio(context: context)
            publish()
        }
        if effectivePaused {
            guard !isPaused else { return }
            if firstFramesHold != nil {
                // The clock never started: the landing below finds it
                // stopped and stops at once. The hold stays: dropped, a
                // resume soon after found the reader there, skipped the hold
                // and started the clock with the frames still not in. Its
                // release while paused only ends it.
                debugLog("  [Renderer] paused while waiting for the rebuilt reader's first frames — the clock never started, still waiting")
            }
            // Display-asleep pauses (and Reduce Motion) land instantly —
            // everything else eases to a stop over the fps-adjusted
            // slowdown (the historical DesktopLauncher behavior).
            if !pauseReasons.isDisjoint(with: .forced) || reduceMotion {
                cancelRamp()
                // A display asleep shows nothing; Reduce Motion's stop keeps the picture it
                // stopped on, between two frames or not.
                if !pauseReasons.isDisjoint(with: .forced) { endCruise("paused") }
                landingPresenter.releaseMaker()
                makerPreloaded = false
                isPaused = true
                CMTimebaseSetRate(timebase, rate: 0.0)
                scheduleDeepPause()
                debugLog("  [Renderer] paused [\(pauseReasons.summary)] \(context)")
                return
            }
            if activeRampKind == .down {
                // Already easing to a stop — an extra pause reason
                // doesn't restart the deceleration.
                return
            }
            // A live rampUp/rampRate loses to the pause: ease down from
            // wherever the rate is right now.
            cancelRamp()
            if usesCrossfadeLanding {
                let warm = landingPresenter.takeWarmStats()
                var kept = warm.count > 0 ? "; warp kept warm \(warm.count)×, slowest \(String(format: "%.0f", warm.slowest * 1000)) ms" : ""
                // Why not, the last time one was due: on battery or blocked.
                if let keepWarmSkipped { kept += "; warp not kept warm (\(keepWarmSkipped))" }
                keepWarmSkipped = nil
                debugLog("  [Renderer] feed while playing: \(feedLead.summary)\(kept)")
            }
            lastFeedLead = feedLead.frames > 0 ? feedLead.total / Double(feedLead.frames) : nil
            feedLead = FeedLead()
            preload.reset()
            makerPreloaded = cruise.map { $0.help != .crossfade } ?? false
            // Video below 240 fps with motion smoothing on: the cross-fade landing when it
            // can run, and otherwise the ramp it has always had.
            if usesCrossfadeLanding, beginCrossfadeLanding(context: context) {
                return
            }
            // No landing: a pre-loaded maker has nothing to wait for.
            landingPresenter.releaseMaker()
            debugLog("  [Renderer] pausing (ramp \(String(format: "%.2f", adaptiveRampDuration))s) [\(pauseReasons.summary)] \(context)")
            rampDown(duration: adaptiveRampDuration)
        } else {
            // A deferred cut's jump rebuilds the next reader itself. The
            // recreate below must not queue a preparation behind it: that
            // one began a newer generation, the jump's rebuild was dropped
            // as stale, the removed video played to its end and the new
            // playlist's current entry was skipped.
            let deferredJump = pendingPlaylistJump
            if pendingPlaylistJump {
                // A playlist cut was deferred while paused — run it now
                // that we're converging to playing. jumpNow()'s async
                // re-dispatch on `queue` lands AFTER this convergence, so
                // a deep-pause resume has already recreated its readers.
                pendingPlaylistJump = false
                debugLog("  [Renderer] executing deferred playlist jump on resume")
                jumpNow(forCut: true)
            }
            if activeRampKind == .down {
                // Resumed mid-slowdown — abort the deceleration and
                // converge back up below instead of dipping to a full
                // stop first.
                cancelRamp()
            }
            if isPaused {
                // Nobody to feed: leave the pause (and its deep-pause
                // timer) in place; the next subscriber's reassert resumes.
                // Resuming here used to rampUp an idle renderer and let the
                // timeline run away from the decoder.
                guard !subscribers.isEmpty else {
                    debugLog("  [Renderer] resume deferred — no subscribers (\(context))")
                    return
                }
                isPaused = false
                feedLead = FeedLead()
                preload.reset()
                makerPreloaded = cruise.map { $0.help != .crossfade } ?? false
                // Open before the clock moves: at the start of a resume the next frame may
                // not be fed for a second, and the ease would begin on bare frames.
                if let last = lastSourceFrame, SlowdownCrossfade.applies(frameRate: currentFrameRate) {
                    reviewCruise(sample: last.buffer, now: CACurrentMediaTime(), force: true)
                } else {
                    cruiseReviewedAt = 0
                }
                cancelDeepPauseTimer()
                if currentReader == nil {
                    recreatePlayback(preparingNext: !deferredJump)
                    if currentReader != nil { beginFirstFramesHold() }
                } else if feedPendingResume {
                    // A window joined while paused, so no feed was registered
                    // on it. Feed now, and hold the clock if nothing has been
                    // decoded yet, as a rebuilt reader does: it ran with no
                    // frames until the feed watchdog rebuilt the reader. Only
                    // for a feed skipped this way: on `framesEnqueued == 0`
                    // alone, a reader that never decodes was held again at
                    // every resume, keeping the watchdog away.
                    startFeeding()
                    if framesEnqueued == 0, firstFramesHold == nil, !neverFedHoldGiven {
                        neverFedHoldGiven = true
                        beginFirstFramesHold()
                    }
                }
                // Also a hold left from before a pause that came first: its
                // reader has still not fed its frames.
                let deferred = pauseReasons.isEmpty ? "" : " (deferred: \(pauseReasons.summary))"
                if firstFramesHold != nil {
                    // Started now, the clock ran on while the reader got
                    // going, and the picture jumped forward to it when the
                    // frames came (`FirstFramesHold`).
                    CMTimebaseSetRate(timebase, rate: 0)
                    debugLog("  [Renderer] resuming once the rebuilt reader has fed \(FirstFramesHold.framesNeeded) frames, clock held at \(String(format: "%.1f", CMTimebaseGetTime(timebase).seconds))s \(context)\(deferred)")
                    return
                }
                if !reduceMotion, rampTimer == nil {
                    // Every resume eases up (the old occlusion
                    // resumeAndRampUp behavior — symmetric with the
                    // eased pause landing).
                    debugLog("  [Renderer] resuming (ramp \(String(format: "%.2f", adaptiveRampDuration))s) \(context)\(deferred)")
                    rampUp(duration: adaptiveRampDuration)
                    return
                }
                debugLog("  [Renderer] resumed \(context)\(deferred)")
            }
            // Watchdog belt: a reader the watchdog killed while the
            // renderer was (or ended up) physically playing gets no
            // `isPaused` transition to rebuild it above — re-arm now.
            if currentReader == nil, wdAttempt > 0, watchdogRecreateTimer == nil {
                scheduleWatchdogRecreate(after: 0)
            }
            // The clock starts when the rebuilt reader's first frames are in
            // (`releaseFirstFramesHold`), not on a rate change meanwhile.
            guard firstFramesHold == nil else { return }
            if rampTimer == nil {
                if subscribers.isEmpty {
                    // Invariant: no subscribers ⇒ physical rate 0. The
                    // intent stays "playing" (no pause reason, no deep
                    // pause — readers stay warm for the teardown grace);
                    // only the timeline stops so it can't run ahead of a
                    // decoder that isn't decoding.
                    if CMTimebaseGetRate(timebase) > 0 {
                        CMTimebaseSetRate(timebase, rate: 0)
                        debugLog("⏱ [Renderer] idle — no subscribers, timebase held at \(String(format: "%.1f", CMTimebaseGetTime(timebase).seconds))s (\(context))")
                    }
                } else {
                    let target = effectiveRate
                    if easeRate, !reduceMotion, abs(Double(CMTimebaseGetRate(timebase)) - target) > 0.01 {
                        // Saver/lock mode transitions glide between rates
                        // (1.0× ↔ nominal) instead of snapping.
                        debugLog("  [Renderer] rate ease → \(target) over \(String(format: "%.2f", adaptiveRampDuration))s (\(context))")
                        rampRate(to: target, duration: adaptiveRampDuration)
                    } else {
                        CMTimebaseSetRate(timebase, rate: target)
                    }
                }
            }
            armCutDip()
        }
    }

    /// Change the live transition config (style + natural-boundary
    /// duration). Read at each video boundary — nothing to re-assert.
    func setTransitionConfig(_ config: TransitionConfig) {
        queue.async { [weak self] in
            guard let self, transition.config != config else { return }
            transition.config = config
            debugLog("  [Renderer] transition → \(config.style.rawValue) \(String(format: "%.2f", config.duration))s")
        }
    }

    /// Change the live playback rate. `reassertPlaybackState` applies it
    /// immediately when playing (unless a ramp owns the rate — then it
    /// lands at ramp completion); while paused, the new rate lands at
    /// resume.
    func setNominalRate(_ rate: Double) {
        queue.async { [weak self] in
            guard let self else { return }
            nominalRate = rate
            reassertPlaybackState(context: "rate=\(rate)")
        }
    }

    /// Note a screensaver subscriber attaching. While `count > 0`, the
    /// renderer plays at 1.0× regardless of `nominalRate`, and
    /// user/coverage/battery pauses are inhibited (never show a paused
    /// saver — a standing pause resumes here and re-lands at exit).
    func enterScreensaverMode() {
        queue.async { [weak self] in
            guard let self else { return }
            screensaverSubscriberCount += 1
            if screensaverRateSuspended {
                // Saver re-engaged before the previous exit's INVALIDATE
                // landed — cancel the exit ramp and restore full speed.
                screensaverRateSuspended = false
                cancelRamp()
            }
            debugLog("  [Renderer] screensaver +1 → \(screensaverSubscriberCount), effectiveRate=\(effectiveRate)")
            reassertPlaybackState(easeRate: true, context: "saver-enter")
        }
    }

    /// FALLBACK screensaver-mode toggle driven by distributed notifications /
    /// update()-idle (see `WallpaperXPCHandler`). Sets the independent
    /// `screensaverActiveFromNotification` flag WITHOUT touching
    /// `screensaverSubscriberCount`, so it never fights the acquire-driven path —
    /// `effectiveRate`/`pauseInhibited` OR the two together. Idempotent.
    /// On clear, any deferred pause reasons re-land via the reassert.
    func setScreensaverModeFromNotification(_ active: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            guard screensaverActiveFromNotification != active else { return }
            if active, screensaverRateSuspended {
                // Saver re-engaged during the exit window (agent reused
                // the live windows — no acquire, so enterScreensaverMode's
                // re-engage handling never runs). The suspension gates
                // both effectiveRate and pauseInhibited — without
                // clearing it here, the exit's deferred pause ramp lands
                // mid-session and freezes the saver.
                screensaverRateSuspended = false
                cancelRamp()
                debugLog("  [Renderer] screensaver re-engaged (notif) — canceling exit ramp")
            }
            screensaverActiveFromNotification = active
            debugLog("  [Renderer] screensaver(notif) → \(active), effectiveRate=\(effectiveRate)")
            reassertPlaybackState(easeRate: true, context: active ? "saver-notif-on" : "saver-notif-off")
        }
    }

    /// The lock/login screen engaged on a wallpaper of this renderer.
    /// Like the screensaver, the lock screen must never show a paused
    /// frame — a standing pause resumes here (inhibition) and re-lands
    /// at unlock via the reassert.
    func enterLockedMode() {
        queue.async { [weak self] in
            guard let self else { return }
            lockedScreenCount += 1
            debugLog("  [Renderer] locked +1 → \(lockedScreenCount), effectiveRate=\(effectiveRate)")
            reassertPlaybackState(easeRate: true, context: "lock-enter")
        }
    }

    /// Unlock. Any pause reasons deferred by the lock inhibition land
    /// via the reassert the moment the last locked wallpaper clears.
    func exitLockedMode() {
        queue.async { [weak self] in
            guard let self else { return }
            guard lockedScreenCount > 0 else { return }
            lockedScreenCount -= 1
            debugLog("  [Renderer] locked -1 → \(lockedScreenCount), effectiveRate=\(effectiveRate)")
            reassertPlaybackState(easeRate: true, context: "lock-exit")
        }
    }

    /// URL of the asset currently feeding subscribers. Read by the
    /// control listener to decide whether a playlist change requires
    /// cutting the current video.
    var currentAssetURL: URL {
        published.withLockUnchecked { $0.asset.url }
    }

    /// One coherent snapshot for the status reporter — a single queue
    /// hop instead of one per field. `position` is clamped ≥ 0: right
    /// after a gapless swap the new video's content position is briefly
    /// negative (the timebase hasn't reached the cut yet).
    struct StatusSnapshot {
        let assetURL: URL
        let position: Double
        let rate: Double
        let pauseReasons: PauseReasons
        let saverActive: Bool
        /// The renderer already names the NEXT video and its position
        /// there is not yet positive: the cut is a moment away
        /// (`SavedPictureRule.isBeforeCut`). `position` is clamped to 0.
        var beforeCut = false
    }

    /// Mirror read + thread-safe timebase reads — never waits on the
    /// renderer queue (the status writer runs on the main thread from
    /// the control-notification observer).
    func statusSnapshot() -> StatusSnapshot {
        let p = published.withLockUnchecked { $0 }
        let raw = CMTimeSubtract(CMTimebaseGetTime(timebase), p.ptsOffset).seconds
        return StatusSnapshot(
            assetURL: p.asset.url,
            position: max(0, raw),
            rate: Double(CMTimebaseGetRate(timebase)),
            pauseReasons: p.pauseReasons,
            saverActive: p.saverActive,
            beforeCut: SavedPictureRule.isBeforeCut(rawPosition: raw)
        )
    }

    /// Position within the current asset, in seconds (the timebase runs
    /// continuously across gapless boundaries; ptsOffset corrects it).
    /// Read by the progress flusher. Mirror read.
    var currentContentPosition: Double {
        let offset = published.withLockUnchecked { $0.ptsOffset }
        return CMTimeSubtract(CMTimebaseGetTime(timebase), offset).seconds
    }

    /// The saver visually exited (its wids got `update(mode: default)`)
    /// but WallpaperAgent won't invalidate them for another ~5 s. Drop
    /// the rate override now and ease back to the wallpaper's nominal
    /// rate — waiting for the invalidate meant 5 s at full speed followed
    /// by an instant snap.
    func beginScreensaverExitRamp() {
        queue.async { [weak self] in
            guard let self else { return }
            guard screensaverSubscriberCount > 0, !screensaverRateSuspended else { return }
            screensaverRateSuspended = true
            debugLog("  [Renderer] screensaver exit — easing to nominal \(nominalRate)")
            // One converge covers both outcomes: a deferred pause lands
            // as the eased slowdown at the VISUAL exit (not ~5 s later
            // at the INVALIDATE), and a playing wallpaper glides from
            // 1.0× down to its nominal rate.
            reassertPlaybackState(easeRate: true, context: "saver-exit-ramp")
        }
    }

    /// The saver re-engaged during the exit window (WallpaperAgent
    /// reused the still-live saver windows — no fresh acquire, so
    /// `enterScreensaverMode()` never runs). Undo the exit ramp: clear
    /// the suspension, cancel any in-flight slowdown/pause ramp, and
    /// reassert — saver-active inhibits the deferred pause again and
    /// the rate eases back to 1.0. Without this, a quick exit→restart
    /// froze the saver: the suspension kept `effectiveRate` at nominal
    /// and `pauseInhibited` false, so the exit's deferred user pause
    /// landed one second into the new session.
    func cancelScreensaverExitRamp() {
        queue.async { [weak self] in
            guard let self, screensaverRateSuspended else { return }
            screensaverRateSuspended = false
            cancelRamp()
            debugLog("  [Renderer] screensaver re-engaged — canceling exit ramp")
            reassertPlaybackState(easeRate: true, context: "saver-reenter")
        }
    }

    /// Note a screensaver subscriber detaching. When the count returns
    /// to zero, the renderer reverts to `nominalRate` (the user's
    /// wallpaper speed) and any deferred pause reasons re-land via the
    /// reassert. Call from `invalidate()` for screensaver wallpapers
    /// BEFORE the refCount decrement / teardown timer.
    func exitScreensaverMode() {
        queue.async { [weak self] in
            guard let self else { return }
            guard screensaverSubscriberCount > 0 else { return }
            screensaverSubscriberCount -= 1
            if screensaverSubscriberCount == 0 {
                // Bookkeeping only when the exit ramp already ran (the
                // update(default) signal precedes this INVALIDATE by ~5 s
                // and effectiveRate is already nominal).
                screensaverRateSuspended = false
            }
            debugLog("  [Renderer] screensaver -1 → \(screensaverSubscriberCount), effectiveRate=\(effectiveRate)")
            reassertPlaybackState(easeRate: true, context: "saver-exit")
        }
    }

    /// Repeat-one enforcement: while enabled, `prepareNextReader` skips
    /// the provider and re-primes the current asset, so the playlist is
    /// never popped and the on-screen video loops gaplessly. Re-primes
    /// the pre-buffered reader on change so a mid-video flip applies at
    /// the very next loop boundary (the pop is pipelined one video
    /// ahead — without the re-prime, the stale pre-buffer would play one
    /// more video before the mode landed).
    func setLoopCurrentVideo(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, loopCurrentVideo != enabled else { return }
            loopCurrentVideo = enabled
            debugLog("  [Renderer] loopCurrentVideo → \(enabled)")
            guard isRunning else { return }
            prepareNextReaderOnQueue(request: .reprime)
        }
    }

    /// Re-pick the pre-buffered next video from the provider without
    /// touching what's on screen. For rule changes that leave the
    /// current video valid (time slice / Dark Mode flipped, current
    /// video still fits): the pop is pipelined one video ahead, so the
    /// already-buffered next was chosen under the OLD rule and would
    /// play one more off-rule video. Same re-prime as a repeat-one flip.
    /// Repeat-one keeps its pin (the provider isn't consulted there), and
    /// a deep-paused renderer has nothing to re-prime: its resume
    /// recreates the pipeline and pops the next video under the rule in
    /// force then.
    func reprimeNextVideo() {
        queue.async { [weak self] in
            guard let self, isRunning else { return }
            // The rule changed: a pick kept from before it is not reused,
            // whatever state the pipeline is in (a deep-paused renderer
            // pops afresh at its resume).
            unplayedPick = nil
            guard !loopCurrentVideo, currentReader != nil else { return }
            debugLog("  [Renderer] reprimeNextVideo() — re-picking the buffered next")
            prepareNextReaderOnQueue(request: .reprime)
        }
    }

    /// Force an immediate swap to the next video, behind a manual-skip
    /// transition (ghost of the presenting frame fades over the cut;
    /// falls through to the old instant flush when transitions are off).
    func advanceNow() {
        queue.async { [weak self] in
            guard let self, isRunning else { return }
            pendingPlaylistJump = false
            graceJumpGeneration &+= 1
            debugLog("  [Renderer] advanceNow() invoked")
            // A bounded-loop re-prime is buffered: swapping to it would
            // replay the clip, but an explicit advance means the NEXT
            // entry — pop the provider now and rebuild (jumpNow's shape).
            // Repeat-one keeps its pin; the control listener routes that
            // case to jumpNow() itself.
            if nextOrigin == .boundedLoop, let pick = nextVideoProvider?(.explicit) {
                nextPlayDuration = pick.playDuration
                if pick.url != asset.url {
                    rebuildAndSwap(to: pick.url)
                    return
                }
            }
            transition.performImmediateTransition(subscribers: transitionTargets()) { [weak self] in
                guard let self, isRunning else { return }
                swapToNextReader(flushDisplayBuffer: true)
            }
        }
    }

    /// Mirror of `advanceNow()` for the previous direction. Asks
    /// `previousVideoProvider` for the previous video, installs it
    /// as the next reader, then swaps in (with flush).
    func regressNow() {
        queue.async { [weak self] in
            guard let self, isRunning else { return }
            pendingPlaylistJump = false
            graceJumpGeneration &+= 1
            debugLog("  [Renderer] regressNow() invoked")
            // Nothing to go back to (or a live entry, which switches engines
            // itself): leave the screen alone. Falling through to the
            // buffered swap showed the NEXT video for a press of Previous.
            guard let pick = previousVideoProvider?() else { return }
            nextPlayDuration = pick.playDuration
            // Same rule as a jump: the video already playing (a playlist of
            // one) restarts from the buffer only when the buffer holds it.
            let buffered = (nextReader?.asset as? AVURLAsset)?.url
            guard PlaybackMath.jumpAction(pick: pick.url, playing: asset.url, buffered: buffered) == .rebuild else {
                transition.performImmediateTransition(subscribers: transitionTargets()) { [weak self] in
                    guard let self, isRunning else { return }
                    swapToNextReader(flushDisplayBuffer: true)
                }
                return
            }
            rebuildAndSwap(to: pick.url)
        }
    }

    /// Jump straight to the provider's current selection — used after
    /// `seekPlaylist` set a new `currentIndex`. Unlike `advanceNow()` (which
    /// swaps whatever was *already* buffered), this rebuilds the buffered
    /// reader from `nextVideoProvider`, so the seeked video shows on the
    /// FIRST call instead of one jump late.
    func jumpNow() {
        jumpNow(forCut: false, cutsEndedWhenQueued: 0)
    }

    /// A cut's jump (the grace timer, a paused wallpaper's resume). Both
    /// call this on `queue`. The block below runs later, and by then the
    /// removed video may have left the screen by itself: the jump would
    /// replace the listed video that followed it and skip the entry after.
    private func jumpNow(forCut: Bool) {
        jumpNow(forCut: forCut, cutsEndedWhenQueued: cutsEnded)
    }

    private func jumpNow(forCut: Bool, cutsEndedWhenQueued: UInt64) {
        queue.async { [weak self] in
            guard let self, isRunning else { return }
            if forCut, cutsEnded != cutsEndedWhenQueued {
                debugLog("  [Renderer] playlist cut dropped — it ended before its jump ran")
                return
            }
            pendingPlaylistJump = false
            graceJumpGeneration &+= 1
            debugLog("  [Renderer] jumpNow() invoked")
            let cutsEndedBeforePop = cutsEnded
            // `.jump`: the only pop that may use the scope's waiting jump
            // entry, or end its waiting cut.
            let pick = nextVideoProvider?(.jump)
            if forCut, cutsEnded != cutsEndedBeforePop {
                // This very pop found the cut over: the screen already shows
                // a listed video. Leave it; what was popped is its next.
                debugLog("  [Renderer] playlist cut dropped — the video on screen is in the playlist; its pick is kept to follow")
                if let pick {
                    // With a next reader ready or on its way (the video
                    // that was already due), that one plays first and this
                    // follows it; with none, this is prepared as the next.
                    unplayedPick = PlaybackMath.isUnplayed(pick: pick.url, playing: asset.url) ? pick : nil
                    if nextPreload.needsPreparation { prepareNextReaderOnQueue(request: .reprime) }
                }
                return
            }
            // The picked entry's budget applies even for the same file (a
            // duplicate entry with its own duration, or a re-jump to the
            // current one, which restarts the window at the flush).
            if let pick { nextPlayDuration = pick.playDuration }
            // The entry jumped to is a live feed: the provider stashed it
            // and answered nil. Hand the slot over now; swapping to the
            // buffered file first showed a stale video until the feed
            // started.
            if pick == nil, triggerPendingEngineSwitch?() == true {
                debugLog("  [Renderer] jump lands on a live entry — switching engines now")
                return
            }
            let buffered = (nextReader?.asset as? AVURLAsset)?.url
            guard let pick, PlaybackMath.jumpAction(pick: pick.url, playing: asset.url, buffered: buffered) == .rebuild else {
                transition.performImmediateTransition(subscribers: transitionTargets()) { [weak self] in
                    guard let self, isRunning else { return }
                    swapToNextReader(flushDisplayBuffer: true)
                }
                return
            }
            if pick.url == asset.url {
                // The buffered reader holds the next entry: swapping to it
                // would play that instead of the video asked for.
                debugLog("  [Renderer] jump to the video already playing — restarting it")
            }
            rebuildAndSwap(to: pick.url)
        }
    }

    /// The playlist cut waiting on this renderer is over: the last pop
    /// found the video on screen listed in the playlist (it swapped in by
    /// itself). Drop the deferred jump and the grace window. Called on
    /// `queue`, from inside the provider.
    func deferredCutIsOver() {
        cutsEnded &+= 1
        graceJumpGeneration &+= 1
        if pendingPlaylistJump {
            pendingPlaylistJump = false
        }
        debugLog("  [Renderer] playlist cut is over — the video on screen is in the playlist")
    }

    /// Playlist-changed cut: like `jumpNow()`, but while the pause intent
    /// is active the cut is deferred until resume — a paused screen must
    /// never visibly change videos. User navigation (advance/regress/jump)
    /// never routes here and always cuts immediately. Uses
    /// `effectivePaused` so a cut during the pause ramp defers too, while
    /// the saver/lock inhibit window (visibly playing) cuts immediately.
    func jumpWhenResumed() {
        queue.async { [weak self] in
            guard let self, isRunning else { return }
            guard effectivePaused else {
                // Playing: don't cut immediately. When the playlist change
                // came from an explicit "play this" action, the user jump
                // usually lands in the NEXT reconcile a few ms later
                // (regenerate and jump are separate control mutations) —
                // cutting now races two reader rebuilds: double ghost
                // transition, stalled feeder, watchdog-recovery swap
                // seconds later. Arm the cut behind a short grace window
                // instead; an explicit navigation bumps the generation and
                // this cut evaporates. Changes with no follow-up jump
                // (download completions, popover edits) just cut ~0.3s
                // later, imperceptibly.
                graceJumpGeneration &+= 1
                let generation = graceJumpGeneration
                queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
                    guard let self, isRunning, graceJumpGeneration == generation else { return }
                    if effectivePaused {
                        // Paused during the window — hand over to the
                        // resume-time deferral instead of cutting a
                        // paused screen.
                        pendingPlaylistJump = true
                        debugLog("  [Renderer] grace-window playlist cut deferred — paused meanwhile")
                        return
                    }
                    debugLog("  [Renderer] executing playlist cut after grace window")
                    jumpNow(forCut: true)
                }
                return
            }
            pendingPlaylistJump = true
            debugLog("  [Renderer] playlist jump deferred while paused [\(pauseReasons.summary)]")
        }
    }

    /// A later reconcile found the current video survives after all —
    /// drop the deferred cut (and any pending grace-window cut) so the
    /// screen doesn't jump needlessly.
    func cancelDeferredJump() {
        queue.async { [weak self] in
            guard let self else { return }
            graceJumpGeneration &+= 1
            if pendingPlaylistJump {
                pendingPlaylistJump = false
                debugLog("  [Renderer] deferred playlist jump cancelled — current video survives")
            }
        }
    }

    /// Cancel any buffered next reader, load `url` fresh, install it as the
    /// next reader, then swap to it (flushing the display buffer). Shared by
    /// `regressNow()` and `jumpNow()` — both must show a provider-chosen URL
    /// *now*, unlike `advanceNow()` which swaps whatever was already buffered.
    /// Must be called on `queue`.
    private func rebuildAndSwap(to url: URL) {
        // An explicit navigation replaces whatever was waiting to play.
        unplayedPick = nil
        let generation = beginNextPreparation()
        let newAsset = AVURLAsset(url: url)
        let rotationFor = rotationOverrideProvider
        Task.detached { @Sendable [weak self] in
            guard let self else { return }
            guard let track = try? await newAsset.loadTracks(withMediaType: .video).first else {
                debugLog("  [Renderer] rebuildAndSwap: no video track in \(url.lastPathComponent)")
                queue.async { [weak self] in
                    guard let self, isRunning else { return }
                    // The preparation must end one way or the other: a
                    // natural EOF may be waiting on it (swapToNextReader's
                    // deferred path). Complete with the current clip; a
                    // stale failure is ignored by the generation check.
                    installNextReader(asset: asset, track: videoTrack, frameRate: currentFrameRate,
                                      presentation: presentation, generation: generation)
                }
                return
            }
            nonisolated(unsafe) let loadedTrack = track
            let fps = (try? await loadedTrack.load(.nominalFrameRate)) ?? 30
            let nextPres = await Self.loadPresentation(track: loadedTrack, extraRotation: rotationFor?(url) ?? 0)
            queue.async { [weak self] in
                guard let self, isRunning, nextPreload.isCurrent(generation) else { return }
                // A waiting natural EOF must not consume this manual jump
                // before its immediate transition gets to perform the swap.
                pendingSwapWhenPrepared = false
                guard installNextReader(asset: newAsset, track: loadedTrack, frameRate: fps,
                                        presentation: nextPres, generation: generation) else { return }
                transition.performImmediateTransition(subscribers: transitionTargets()) { [weak self] in
                    // Superseded meanwhile (a newer jump began, or EOF
                    // already swapped this reader in): that path owns the
                    // cut — swapping again would skip an entry.
                    guard let self, isRunning, nextPreload.isCurrent(generation) else { return }
                    swapToNextReader(flushDisplayBuffer: true)
                }
            }
        }
    }

    // MARK: - Ramp (Apple-like eased rate changes)

    private static let rampStepInterval: TimeInterval = 1.0 / 120.0

    private static func easeInOut(_ t: Double) -> Double {
        t < 0.5
            ? 4.0 * t * t * t
            : 1.0 - pow(-2.0 * t + 2.0, 3) / 2.0
    }

    /// Most of the deceleration in the first quarter, barely-visible
    /// tail — the "slow down to a stop" feel (matches the historical
    /// DesktopLauncher curve).
    private static func easeOutCubic(_ t: Double) -> Double {
        1.0 - pow(1.0 - t, 3)
    }

    /// Ease the PHYSICAL timebase rate down to a stop over `duration`,
    /// then land the pause (isPaused + deep-pause schedule). Starts from
    /// `CMTimebaseGetRate`, not `effectiveRate` — in the saver-exit case
    /// the suspended flag already makes effectiveRate nominal while the
    /// timebase still runs at 1.0×, and easing must start where the
    /// viewer is.
    private func rampDown(duration: TimeInterval) {
        guard !isPaused else { return }
        let from = Double(CMTimebaseGetRate(timebase))
        guard from > 0.01 else {
            // Effectively stopped already — land instantly.
            isPaused = true
            CMTimebaseSetRate(timebase, rate: 0.0)
            scheduleDeepPause()
            return
        }
        let totalSteps = max(1, Int(sanitizing: duration / Self.rampStepInterval, "ramp steps", fallback: 1))
        var step = 0

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.rampStepInterval, repeating: Self.rampStepInterval)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else {
                timer.cancel()
                return
            }
            step += 1
            let progress = Double(step) / Double(totalSteps)
            let eased = Self.easeOutCubic(progress)
            CMTimebaseSetRate(self.timebase, rate: max(from * (1.0 - eased), 0.0))

            if step >= totalSteps {
                timer.cancel()
                self.rampTimer = nil
                self.activeRampKind = nil
                self.isPaused = true
                self.scheduleDeepPause()
                // Intent may have flipped mid-ramp — converge.
                self.reassertPlaybackState(easeRate: true, context: "rampDown-complete")
            }
        }
        rampTimer = timer
        activeRampKind = .down
        timer.resume()
    }

    /// Eased 0 → effectiveRate. Bookkeeping (isPaused, deep-pause timer,
    /// reader rebuild) is done by `reassertPlaybackState` BEFORE calling.
    /// Completion re-asserts, so a rate/intent change mid-ramp lands at
    /// the end instead of dying on the captured target.
    private func rampUp(duration: TimeInterval) {
        let totalSteps = max(1, Int(sanitizing: duration / Self.rampStepInterval, "ramp steps", fallback: 1))
        var step = 0
        CMTimebaseSetRate(timebase, rate: 0.001)
        // Target the effective rate so a screensaver-during-ramp-up
        // climbs back to 1.0×, not the wallpaper's slow rate.
        let target = effectiveRate

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.rampStepInterval, repeating: Self.rampStepInterval)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else {
                timer.cancel()
                return
            }
            step += 1
            let progress = Double(step) / Double(totalSteps)
            let eased = Self.easeInOut(progress)
            let rate = min(eased * target, target)
            CMTimebaseSetRate(self.timebase, rate: rate)

            if step >= totalSteps {
                timer.cancel()
                self.rampTimer = nil
                self.activeRampKind = nil
                self.reassertPlaybackState(easeRate: true, context: "rampUp-complete")
            }
        }
        rampTimer = timer
        activeRampKind = .up
        timer.resume()
    }

    // MARK: - First frames after a rebuilt reader

    /// Holds the clock until the reader just rebuilt has fed its first
    /// frames, or for `FirstFramesHold.cap` at most. Renderer queue only.
    private func beginFirstFramesHold() {
        let hold = FirstFramesHold(began: CACurrentMediaTime())
        firstFramesHold = hold
        queue.asyncAfter(deadline: .now() + FirstFramesHold.cap) { [weak self] in
            guard let self, isRunning, let current = firstFramesHold, current.began == hold.began else { return }
            releaseFirstFramesHold(.expired(afterSeconds: CACurrentMediaTime() - current.began, frames: current.framesFed))
        }
    }

    /// A frame the pump fed while the clock is held. The clock is started
    /// outside the pump, on the queue. Returns whether that start was
    /// queued: the pump then yields (`FirstFramesHold.yieldsAfter`), or its
    /// next read, which may block, keeps the start waiting behind it.
    private func noteFirstFramesFed() -> Bool {
        guard var hold = firstFramesHold else { return false }
        let verdict = hold.frameFed(now: CACurrentMediaTime())
        firstFramesHold = hold
        startClockAfterPump(verdict, began: hold.began)
        return FirstFramesHold.yieldsAfter(verdict)
    }

    /// Before each read while the clock is held. Once a start is queued,
    /// by this pump or another layer's, the pump yields without reading
    /// (`FirstFramesHold.mayRead`). Past the cap the clock is started now:
    /// its timer (`beginFirstFramesHold`) runs on this queue, behind the
    /// pump, so a pass of slow reads kept it waiting. Returns whether the
    /// pump yields. A read still blocked inside AVFoundation cannot be cut
    /// short from here, and nothing cancels it from outside either: past
    /// `PumpWatchdogPolicy`'s threshold the handler replaces this renderer
    /// and abandons it, and the replacement resumes at the held position
    /// and takes its own hold.
    private func firstFramesDeadlinePassed() -> Bool {
        guard let hold = firstFramesHold else { return false }
        let now = CACurrentMediaTime()
        if hold.mayRead(now: now) { return false }
        if hold.startQueued == nil {
            startClockAfterPump(hold.check(now: now), began: hold.began)
        }
        return true
    }

    /// The pump left its loop with the layer full while the clock is held.
    private func noteFirstFramesQueueFull() {
        guard let hold = firstFramesHold else { return }
        startClockAfterPump(hold.queueFull(now: CACurrentMediaTime()), began: hold.began)
    }

    private func startClockAfterPump(_ verdict: FirstFramesHold.Verdict, began: Double) {
        guard verdict != .hold else { return }
        if firstFramesHold?.began == began { firstFramesHold?.noteStartQueued(verdict) }
        queue.async { [weak self] in
            guard let self, isRunning, firstFramesHold?.began == began else { return }
            releaseFirstFramesHold(verdict)
        }
    }

    /// Starts the clock the hold kept stopped, easing up as every resume
    /// does. Renderer queue only.
    private func releaseFirstFramesHold(_ verdict: FirstFramesHold.Verdict) {
        guard firstFramesHold != nil else { return }
        switch verdict {
        case .hold:
            return
        case .release(let seconds, let frames):
            debugLog("  [Renderer] first frames in: the rebuilt reader fed \(frames) in \(String(format: "%.0f", seconds * 1000)) ms — starting the clock")
        case .expired(let seconds, let frames):
            debugLog("⚠️ [Renderer] first frames late: the rebuilt reader fed \(frames) in \(String(format: "%.1f", seconds)) s — starting the clock anyway")
        }
        firstFramesHold = nil
        // The picture stood still during the hold: a presenter may have
        // gone idle on it.
        onFramesExpected?()
        if !isPaused, !effectivePaused, !subscribers.isEmpty, rampTimer == nil, !reduceMotion {
            debugLog("  [Renderer] resuming (ramp \(String(format: "%.2f", adaptiveRampDuration))s) first-frames")
            rampUp(duration: adaptiveRampDuration)
            publish()
        } else {
            // Paused since, no window, a ramp under way or Reduce Motion: the
            // usual convergence decides, so nothing is left waiting on a hold
            // that has gone.
            reassertPlaybackState(context: "first-frames")
        }
    }

    private func cancelRamp() {
        rampTimer?.cancel()
        rampTimer = nil
        activeRampKind = nil
        if cutDip != nil {
            // Cut short (a pause, the screen saver): it may be joined again before its cut.
            cutDip = nil
            cutDipCrossedAt = nil
            cutDipDecidedFor = nil
        }
        endCrossfadeLanding()
    }

    // MARK: - Cross-fade landing

    /// The Slowdown landing for video below 240 fps (ported from Magic Window Air): an
    /// ease-out to a stop on a whole source frame, and while it runs the on-screen presenter is given a cross-fade of the frame on screen
    /// and the next one (`presentingImageBuffer`). Nothing about feeding changes.
    ///
    /// Returns false when it cannot run, and the caller makes the quick stop low-fps video has
    /// always had: nothing fed yet, clock stopped or barely moving, a pixel format the blender
    /// does not know, or no presenter asking for frames (a window that shows its display layer
    /// directly would get the long ramp with nothing between the frames).
    ///
    /// The clock is steered to stop exactly on a source frame: stopping between two would
    /// leave a blend of them as the still. So the rate comes from where the clock is on each
    /// tick (`Landing.step`), not from a step count.
    private func beginCrossfadeLanding(context: String) -> Bool {
        guard !isPaused, let anchor = lastSourceFrame, anchor.pts.isNumeric, currentFrameRate > 1 else { return false }
        guard SlowdownFrameBlender.outputFormat(for: anchor.format) != nil else {
            debugLog("  [Renderer] cross-fade landing unavailable: pixel format \(String(format: "%08x", anchor.format)) — quick stop")
            return false
        }
        guard CACurrentMediaTime() - landingPresenter.lastAsked < 1.5 else {
            debugLog("  [Renderer] cross-fade landing unavailable: no presenter is drawing this video — quick stop")
            return false
        }
        let frameDuration = 1.0 / Double(currentFrameRate)
        let tuning = WallpaperControlListener.shared.currentSmoothingTuning
        let clock = CMTimebaseGetTime(timebase).seconds, rate = Double(CMTimebaseGetRate(timebase))
        func plan(power: Double) -> SlowdownCrossfade.Landing? {
            SlowdownCrossfade.Landing.plan(
                now: clock, rate: rate, nominalDuration: tuning.duration,
                anchor: anchor.pts.seconds, frameDuration: frameDuration,
                power: power, maxSteps: tuning.maxSteps, anchorPairs: tuning.anchorPairs)
        }
        // At the slowest wallpaper speeds one frame takes longer than the shaped landing may
        // (0.05× on 30 fps video: 0.67 s of clock a frame). A straight ease-out reaches the
        // next frame in two thirds of the time, so it is tried before giving up.
        guard var landing = plan(power: tuning.power) ?? plan(power: 1) else { return false }
        // Frames already fed: at the wallpaper's own speed the stop is among them.
        landingStillConfirmed = false
        let ahead = transition.inflightSamples()
        for sample in ahead where !landingStillConfirmed {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if pts.isNumeric, let moved = landing.retargeted(toFrameAt: pts.seconds, frameDuration: frameDuration) {
                landing = moved
                landingStillConfirmed = true
            }
        }
        // What fills the gaps besides cross-fading: the warp, on as much of the landing as this
        // Mac can keep up with, or the older anchor pictures on its last pairs.
        let help: (anchorPairs: Int, note: String)
        switch tuning.method {
        case .warp:
            let warp = chooseWarp(for: landing, forcedLevel: tuning.warpLevel, sample: anchor.buffer, frameDuration: frameDuration)
            landing.warpFromSeconds = warp.fromSeconds
            help = (0, warp.note)
        case .anchors:
            let anchors = chooseAnchorPairs(for: landing, cap: tuning.anchorPairs, sample: anchor.buffer,
                                            frameDuration: frameDuration)
            if anchors.pairs > 0 {
                help = (anchors.pairs, anchors.note)
            } else {
                // No pair's pictures would be ready in time (or none are allowed): the warp,
                // which is the next best, not a bare cross-fade.
                let warp = chooseWarp(for: landing, forcedLevel: tuning.warpLevel, sample: anchor.buffer, frameDuration: frameDuration)
                landing.warpFromSeconds = warp.fromSeconds
                help = (0, "\(anchors.note); \(warp.note)")
            }
        case .crossfade:
            help = (0, "cross-fade only")
        }
        landing.anchorPairs = help.anchorPairs
        crossfadeLanding = landing
        landingLongestTick = 0
        landingPresenter.begin(landing, frameDuration: frameDuration, refresh: displayRefreshCap,
                               cuts: blendCuts.map(\.seconds), sample: anchor.buffer,
                               startUpGrace: SlowdownCrossfade.startUpGrace,
                               processAge: CACurrentMediaTime() - Self.processStarted,
                               firstInProcess: SlowdownCrossfade.processFirstLanding.isFirst(now: CACurrentMediaTime()))
        // And the pairs among them: the pump only reports frames it feeds from now on.
        var earlier = transition.bracketingSamples().current
        for sample in ahead {
            if let earlier { offerLandingPair(earlier, sample) }
            earlier = sample
        }
        debugLog("  [Renderer] pausing (cross-fade landing \(String(format: "%.2f", landing.duration))s, still at tb=\(String(format: "%.3f", landing.stillFrame))s, format \(String(format: "%08x", anchor.format)), shape \(String(format: "%.2fs, power %.1f, %d positions", tuning.duration, landing.power, tuning.maxSteps)); \(help.note)) [\(pauseReasons.summary)] \(context)")

        let started = CACurrentMediaTime()
        var lastTick = started
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.rampStepInterval, repeating: Self.rampStepInterval)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning, let landing = self.crossfadeLanding else {
                timer.cancel()
                return
            }
            let tick = CACurrentMediaTime()
            self.landingLongestTick = max(self.landingLongestTick, tick - lastTick)
            lastTick = tick
            if self.landingPresenter.hasFailed {
                self.abandonCrossfadeLanding("a frame would not blend")
                return
            }
            let step = landing.step(clock: CMTimebaseGetTime(self.timebase).seconds,
                                    elapsed: tick - started,
                                    tick: Self.rampStepInterval,
                                    ceiling: Double(CMTimebaseGetRate(self.timebase)))
            switch step {
            case .run(let rate):
                CMTimebaseSetRate(self.timebase, rate: rate)
            case .land:
                CMTimebaseSetRate(self.timebase, rate: 0.0)
                timer.cancel()
                self.rampTimer = nil
                self.activeRampKind = nil
                self.isPaused = true
                let off = CMTimebaseGetTime(self.timebase).seconds - landing.stillFrame
                if off < 0 {
                    // Out of time short of the frame (the queue was held up). Put the clock on
                    // it, so the still is the frame and not a cross-fade towards it.
                    CMTimebaseSetTime(self.timebase, time: CMTime(seconds: landing.target, preferredTimescale: 90_000))
                    debugLog("⚠️ [Renderer] cross-fade landing ran out of time \(String(format: "%.1f", -off * 1000)) ms short of the still frame — clock moved onto it")
                }
                let stats = self.endCrossfadeLanding(landed: true)
                // Stopped on a whole frame: nothing is left to fill until playback resumes.
                self.endCruise("paused on a frame")
                debugLog("  [Renderer] cross-fade landing done: \(stats.blended) pictures over \(stats.asked) refreshes, \(stats.missingNext) without a next frame, average \(String(format: "%.1f", stats.average * 1000)) ms, slowest \(String(format: "%.1f", stats.slowest * 1000)) ms, \(Self.helpSummary(stats)), clock \(String(format: "%+.1f", off * 1000)) ms from the still frame, longest tick \(String(format: "%.0f", self.landingLongestTick * 1000)) ms")
                self.scheduleDeepPause()
                // Intent may have flipped mid-landing — converge.
                self.reassertPlaybackState(easeRate: true, context: "crossfadeLanding-complete")
            }
        }
        rampTimer = timer
        activeRampKind = .down
        timer.resume()
        return true
    }

    /// Ends a landing however it ended (landed, resumed, cancelled): the presenter goes back to
    /// plain frames from its next refresh. Renderer queue only; `stop()` leaves it to its
    /// queued body.
    @discardableResult
    private func endCrossfadeLanding(landed: Bool = false) -> SlowdownLandingPresenter.Stats {
        guard crossfadeLanding != nil else { return SlowdownLandingPresenter.Stats() }
        crossfadeLanding = nil
        landingStillConfirmed = false
        let stats = landingPresenter.end(landed: landed)
        if !landed {
            // A cruise carries on from here; the landing took its pictures and pairs with it.
            cruiseReviewedAt = 0
            offerInflightPairsToCruise()
            debugLog("  [Renderer] cross-fade landing cut short: \(stats.blended) pictures over \(stats.asked) refreshes, \(stats.missingNext) without a next frame, average \(String(format: "%.1f", stats.average * 1000)) ms, slowest \(String(format: "%.1f", stats.slowest * 1000)) ms, \(Self.helpSummary(stats))")
        }
        return stats
    }

    /// Why this video gets no anchors at all here, or nil (`SlowdownCrossfade.anchorsBlocked`).
    private func anchorsBlockedReason(sample: CVPixelBuffer) -> String? {
        SlowdownCrossfade.anchorsBlocked(
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalPressure: ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue,
            memory: ProcessInfo.processInfo.physicalMemory,
            pixels: CVPixelBufferGetWidth(sample) * CVPixelBufferGetHeight(sample),
            frameRateConversion: SlowdownCrossfade.frameRateConversionSupported)
    }

    /// How many displays' landings share VideoToolbox: every display when each plays a video
    /// of its own (they all leave the screen saver at the same moment), otherwise one.
    private var displaysSharingMaker: Int {
        guard PrefsDisplays.viewingMode == .independent else { return 1 }
        var displays: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displays)
        return max(1, Int(displays))
    }

    /// How many of the landing's last pairs get anchors, and a note for the log saying why.
    /// Up to `cap` (the setting); fewer when this Mac cannot have that many ready in time, from
    /// what earlier landings measured, and one fewer for each recent landing whose anchors
    /// came late; none where `anchorsBlockedReason` says so.
    private func chooseAnchorPairs(for landing: SlowdownCrossfade.Landing, cap: Int, sample: CVPixelBuffer,
                                   frameDuration: Double) -> (pairs: Int, note: String) {
        guard cap > 0 else { return (0, "anchors off") }
        if let reason = anchorsBlockedReason(sample: sample) { return (0, "no anchors: \(reason)") }
        let experience = landingPresenter.anchorExperience
        // Before the first landing: a careful guess, a little slower than an M4 Pro at 4K.
        let pairCost = experience.pairCost ?? 0.15
        let ready = landingPresenter.anchorsReady
        // The displays' pairs are made turn and turn about, so each waits for the others'.
        let sharers = displaysSharingMaker
        let fit = landing.anchorPairsThatFit(
            cap: cap, pairCost: pairCost * Double(sharers),
            // Getting VideoToolbox ready takes about two thirds of a second.
            readyAfter: ready ? 0 : 0.65,
            feedLead: min(max(lastFeedLead ?? 0.08, 0.03), 0.15),
            frameDuration: frameDuration)
        let pairs = max(0, fit - experience.heldBack)
        var note = "anchors on last \(pairs) of up to \(cap) (\(String(format: "%.0f", pairCost * 1000)) ms a pair\(experience.pairCost == nil ? ", guessed" : "")"
        if sharers > 1 { note += ", shared by \(sharers) displays" }
        if !ready { note += ", not pre-loaded" }
        if experience.heldBack > 0 { note += ", \(experience.heldBack) held back after late anchors" }
        return (pairs, note + ")")
    }

    /// Which pairs of the landing are warped, and a note for the log saying why
    /// (`SlowdownCrossfade.chooseWarp`), from this Mac's state and what earlier landings measured.
    private func chooseWarp(for landing: SlowdownCrossfade.Landing, forcedLevel: Int?, sample: CVPixelBuffer,
                            frameDuration: Double) -> (fromSeconds: Double?, note: String) {
        let experience = landingPresenter.warpExperience
        let plain = SlowdownFrameBlender.outputFormat(for: CVPixelBufferGetPixelFormatType(sample))
        return SlowdownCrossfade.chooseWarp(
            blocked: SlowdownCrossfade.warpBlocked(
                lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                thermalPressure: ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue,
                memory: ProcessInfo.processInfo.physicalMemory,
                opticalFlow: SlowdownCrossfade.opticalFlowSupported,
                memoryPressure: SlowdownMemoryPressure.shared.underPressure),
            readable: plain.map { SlowdownWarper.planeFormats(for: $0) != nil } ?? false,
            forced: forcedLevel, estimateCost: experience.estimateCost, learnedLevel: experience.level,
            sharers: displaysSharingMaker, firstPair: frameDuration / max(landing.startRate, 0.01),
            preloaded: landingPresenter.warpReady, lead: lastFeedLead,
            fastPairs: landing.fastPairs(frameDuration: frameDuration))
    }

    /// The help part of a landing's log line: for the warp, pictures warped, pairs whose
    /// motion was estimated of those offered, the estimates' time, and pictures of such a pair
    /// shown before its motion came; for anchors, the same of them.
    private static func helpSummary(_ stats: SlowdownLandingPresenter.Stats) -> String {
        if stats.helpFailed, stats.motionMade == 0, stats.anchorsMade == 0 {
            return "help unavailable (see the warning before this)"
        }
        if stats.motionWanted > 0 {
            return "warped \(stats.warped) pictures, motion for \(stats.motionMade) of \(stats.motionWanted) pairs (average \(String(format: "%.0f", stats.averageMotion * 1000)) ms, slowest \(String(format: "%.0f", stats.slowestMotion * 1000)) ms, \(stats.beforeMotion) pictures shown before it was ready)"
        }
        guard stats.anchorsWanted > 0 else { return "no help" }
        return "anchors for \(stats.anchorsMade) of \(stats.anchorsWanted) pairs (\(stats.anchorPictures) pictures, slowest \(String(format: "%.0f", stats.slowestAnchors * 1000)) ms, \(stats.beforeAnchors) pictures shown before they were ready)"
    }

    /// Offers two source frames, fed one after the other, to the landing's anchor maker.
    private func offerLandingPair(_ previous: CMSampleBuffer, _ next: CMSampleBuffer) {
        let first = CMSampleBufferGetPresentationTimeStamp(previous), second = CMSampleBufferGetPresentationTimeStamp(next)
        guard first.isNumeric, second.isNumeric,
              let earlier = CMSampleBufferGetImageBuffer(previous), let later = CMSampleBufferGetImageBuffer(next) else { return }
        landingPresenter.offer(previous: .init(time: first.seconds, buffer: earlier),
                               next: .init(time: second.seconds, buffer: later))
    }

    /// A landing that cannot go on becomes the quick stop: easing on for seconds with nothing
    /// between the frames is the look this replaces.
    private func abandonCrossfadeLanding(_ reason: String) {
        guard crossfadeLanding != nil else { return }
        debugLog("⚠️ [Renderer] cross-fade landing abandoned (\(reason)) — quick stop")
        cancelRamp()
        rampDown(duration: Self.quickStopDuration)
    }

    /// Gets VideoToolbox ready for the landing that ends this stretch of playback, when
    /// `SlowdownCrossfade.Preload` says it is due: the warp's motion session or the anchor
    /// maker, whichever a landing here would use, and neither where it is blocked.
    private func preloadMakerIfDue(sample: CVPixelBuffer) {
        guard !makerPreloaded, usesCrossfadeLanding else { return }
        let tuning = WallpaperControlListener.shared.currentSmoothingTuning
        guard tuning.preload, SlowdownFrameBlender.outputFormat(for: CVPixelBufferGetPixelFormatType(sample)) != nil else { return }
        switch tuning.method {
        case .warp:
            guard SlowdownCrossfade.warpBlocked(
                lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                thermalPressure: ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue,
                memory: ProcessInfo.processInfo.physicalMemory,
                opticalFlow: SlowdownCrossfade.opticalFlowSupported,
                memoryPressure: SlowdownMemoryPressure.shared.underPressure) == nil else { return }
            makerPreloaded = true
            debugLog("  [Renderer] cross-fade landing: pre-loading the warp")
            landingPresenter.prepareWarp(sample: sample)
        case .anchors:
            guard tuning.anchorPairs > 0, anchorsBlockedReason(sample: sample) == nil else { return }
            makerPreloaded = true
            debugLog("  [Renderer] cross-fade landing: pre-loading VideoToolbox for the anchors")
            landingPresenter.prepareAnchors(sample: sample)
        case .crossfade:
            return
        }
    }

    /// Keeps the pre-loaded warp fast for the landing to come (`Preload.keepWarmDue`), with
    /// the two frames just fed. Not where a landing now would not be warped anyway.
    private func keepWarpWarm(previous: (pts: CMTime, format: OSType, buffer: CVPixelBuffer)?, next: CVPixelBuffer) {
        let control = WallpaperControlListener.shared
        guard makerPreloaded, landingPresenter.warpReady, let previous,
              previous.format == CVPixelBufferGetPixelFormatType(next),
              CVPixelBufferGetWidth(previous.buffer) == CVPixelBufferGetWidth(next),
              CVPixelBufferGetHeight(previous.buffer) == CVPixelBufferGetHeight(next) else { return }
        keepWarmSkipped = SlowdownCrossfade.keepWarmSkipped(
            blocked: SlowdownCrossfade.warpBlocked(
                lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                thermalPressure: ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue,
                memory: ProcessInfo.processInfo.physicalMemory,
                opticalFlow: SlowdownCrossfade.opticalFlowSupported,
                memoryPressure: SlowdownMemoryPressure.shared.underPressure),
            onBattery: Battery.onBatteryPower,
            fullQualityOnBattery: control.currentSmoothingOnBattery)
        if cruise == nil, SlowdownMemoryPressure.shared.underPressure {
            // Not only left to cool: the session is closed and gives all its memory back.
            // The landing that ends this stretch cross-fades, or opens it again if the
            // pressure has passed by then. (A cruise holds the session itself, and its next
            // review moves it to the cross-fade and lets the session go.)
            debugLog("  [Renderer] cross-fade landing: memory pressure — letting the pre-loaded warp go")
            landingPresenter.releaseMaker()
            makerPreloaded = false
            return
        }
        guard keepWarmSkipped == nil else { return }
        landingPresenter.keepWarm(previous: previous.buffer, next: next)
    }

    /// The pump reports every source frame it feeds, in order. Nothing here changes what is
    /// fed: it records where frames are, measures the feed's lead, and during a landing moves
    /// the stop onto the real time of the frame it stops on.
    private func noteSourceFrame(_ sample: CMSampleBuffer, pts: CMTime) {
        if let change = cruiseFrameRateChangeAt, CMTimebaseGetTime(timebase).seconds >= change {
            cruiseFrameRateChangeAt = nil
            if !SlowdownCrossfade.applies(frameRate: currentFrameRate) {
                endCruise("240 fps video")
            } else if cruise != nil {
                // Opened again with the next frame, for this video's frame rate.
                cruise = nil
                cruiseReviewedAt = 0
            }
        }
        // Nothing at all for video the cross-fade landing is not for (240 fps).
        guard SlowdownCrossfade.applies(frameRate: currentFrameRate), pts.isNumeric,
              let image = CMSampleBufferGetImageBuffer(sample) else { return }
        let before = lastSourceFrame
        lastSourceFrame = (pts, CVPixelBufferGetPixelFormatType(image), image)
        guard let landing = crossfadeLanding else {
            let rate = CMTimebaseGetRate(timebase)
            if rate > 0.5 { feedLead.note(pts.seconds - CMTimebaseGetTime(timebase).seconds) }
            let now = CACurrentMediaTime()
            reviewCruise(sample: image, now: now)
            // The pair this frame completes, for the cruise: its help is made while the
            // clock is still on the pairs before it.
            if cruise != nil, let before {
                landingPresenter.offer(previous: .init(time: before.pts.seconds, buffer: before.buffer),
                                       next: .init(time: pts.seconds, buffer: image), rate: Double(rate))
            }
            if preload.due(now: now, rate: Double(rate)) {
                preloadMakerIfDue(sample: image)
            } else if preload.keepWarmDue(now: now, rate: Double(rate)) {
                // A cruise that is estimating every pair keeps the session warm by itself.
                let estimating = cruise.map { $0.help == .warp && Double(rate) * Double(currentFrameRate) * $0.helpFromSeconds <= 1 } ?? false
                if !estimating { keepWarpWarm(previous: before, next: image) }
            }
            return
        }
        if !landingStillConfirmed, currentFrameRate > 1,
           let moved = landing.retargeted(toFrameAt: pts.seconds, frameDuration: 1.0 / Double(currentFrameRate)) {
            landingStillConfirmed = true
            if abs(moved.stillFrame - landing.stillFrame) > 0.0005 {
                debugLog("  [Renderer] cross-fade landing: still frame is at tb=\(String(format: "%.3f", moved.stillFrame))s, \(String(format: "%+.1f", (moved.stillFrame - landing.stillFrame) * 1000)) ms from the plan")
            }
            crossfadeLanding = moved
            landingPresenter.update(moved, cuts: blendCuts.map(\.seconds))
        }
        // The pair this frame completes, in case it is one of the landing's last.
        if let before {
            landingPresenter.offer(previous: .init(time: before.pts.seconds, buffer: before.buffer),
                                   next: .init(time: pts.seconds, buffer: image))
        }
    }

    // MARK: - Continuous smoothing

    /// Opens, changes or closes the cruise from what this Mac can do right now. Called by the
    /// pump with each source frame, and acts every `cruiseReviewEvery` seconds (or at once
    /// with `force`): the battery, heat and Low Power Mode change while a video plays.
    private func reviewCruise(sample: CVPixelBuffer, now: Double, force: Bool = false) {
        guard force || now - cruiseReviewedAt >= Self.cruiseReviewEvery else { return }
        cruiseReviewedAt = now
        let control = WallpaperControlListener.shared
        let format = CVPixelBufferGetPixelFormatType(sample)
        let plain = SlowdownFrameBlender.outputFormat(for: format)
        var choice: (cruise: SlowdownCrossfade.Cruise?, note: String)
        if !control.currentMotionSmoothing {
            choice = (nil, "switched off")
        } else if isPaused, !pauseReasons.isDisjoint(with: .forced) {
            choice = (nil, "paused")
        } else if cruiseGaveUp || (cruise != nil && landingPresenter.hasFailed) {
            if !cruiseGaveUp { debugLog("⚠️ [Slowdown] cruise: a picture could not be made — this video plays as it is") }
            cruiseGaveUp = true
            choice = (nil, "a picture could not be made")
        } else if now - landingPresenter.lastAsked >= 1.5 {
            // A window that shows its display layer directly (HDR) has nobody to give
            // in-between pictures to.
            choice = (nil, "no presenter is drawing this video")
        } else {
            let process = ProcessInfo.processInfo
            let heat = process.thermalState
            let pressure = heat.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            let tuning = control.currentSmoothingTuning
            let warp = landingPresenter.warpExperience, anchors = landingPresenter.anchorExperience
            choice = SlowdownCrossfade.chooseCruise(
                method: tuning.method,
                readable: plain != nil,
                warpReadable: plain.map { SlowdownWarper.planeFormats(for: $0) != nil } ?? false,
                criticalHeat: heat == .critical,
                warpBlocked: SlowdownCrossfade.warpBlocked(
                    lowPower: process.isLowPowerModeEnabled, thermalPressure: pressure,
                    memory: process.physicalMemory, opticalFlow: SlowdownCrossfade.opticalFlowSupported,
                    memoryPressure: SlowdownMemoryPressure.shared.underPressure),
                anchorsBlocked: anchorsBlockedReason(sample: sample),
                onBattery: Battery.onBatteryPower,
                fullQualityOnBattery: control.currentSmoothingOnBattery,
                estimateCost: warp.estimateCost, pairCost: anchors.pairCost,
                sharers: cruisesSharingMaker,
                pairSeconds: 1.0 / Double(currentFrameRate) / max(effectiveRate, 0.001))
        }
        if let chosen = choice.cruise {
            countHelpedCruise(chosen.help != .crossfade)
            noteSmoothingInUse(chosen.help.setting)
            if chosen != cruise {
                let fresh = cruise == nil
                cruise = chosen
                cruiseOffNote = nil
                landingPresenter.beginCruise(chosen, frameDuration: 1.0 / Double(currentFrameRate),
                                             refresh: displayRefreshCap, cuts: blendCuts.map(\.seconds), sample: sample)
                if fresh {
                    cruiseLoggedAt = now
                    // What the warp needs is now the cruise's to hold and let go.
                    makerPreloaded = chosen.help != .crossfade
                    offerInflightPairsToCruise()
                }
                debugLog("  [Slowdown] cruise \(fresh ? "on" : "changed") (\(chosen.summary)\(choice.note.isEmpty ? "" : "; \(choice.note)"), \(String(format: "%.2f", currentFrameRate)) fps, \(landingPresenter.warpExperience.estimateCost.map { String(format: "%.0f ms an estimate", $0 * 1000) } ?? "no estimate measured yet"), shared by \(cruisesSharingMaker)) asset=\(asset.url.lastPathComponent)")
            } else {
                landingPresenter.updateCruise(cuts: blendCuts.map(\.seconds), refresh: displayRefreshCap)
                if now - cruiseLoggedAt >= Self.cruiseLogEvery { logCruise(now: now) }
            }
        } else if cruise != nil {
            endCruise(choice.note)
        } else if cruiseOffNote != choice.note {
            cruiseResumes = false
            cruiseOffNote = choice.note
            debugLog("  [Slowdown] no cruise (\(choice.note)) asset=\(asset.url.lastPathComponent)")
        }
    }

    /// Records the method this renderer smooths with, and has the status file say so when
    /// it changed.
    private func noteSmoothingInUse(_ method: MotionSmoothingMethod?) {
        guard SmoothingInUse.shared.note(method, for: self) else { return }
        DispatchQueue.main.async { writeWallpaperStatus(reason: "smoothing") }
    }

    /// Closes the cruise, saying why. The presenter answers with the video's own frames from
    /// its next refresh; the makers and their memory go unless a landing is using them.
    private func endCruise(_ reason: String) {
        guard cruise != nil else { return }
        logCruise(now: CACurrentMediaTime())
        cruise = nil
        countHelpedCruise(false)
        cruiseResumes = isRunning && ["paused", "paused on a frame", "deep pause"].contains(reason)
        // A pause keeps what was in use on record: Settings covering the desktop pauses the
        // wallpaper, and that is when its notice is read.
        if !cruiseResumes { noteSmoothingInUse(nil) }
        cruiseOffNote = reason
        makerPreloaded = false
        landingPresenter.endCruise()
        debugLog("  [Slowdown] cruise off (\(reason))")
    }

    /// What the cruise made since its last line, when it made anything.
    private func logCruise(now: Double) {
        cruiseLoggedAt = now
        let stats = landingPresenter.takeCruiseStats()
        guard stats.blended > 0 || stats.motionWanted > 0 || stats.anchorsWanted > 0 else { return }
        var line = "  [Slowdown] cruise: \(stats.blended) pictures over \(stats.asked) refreshes, \(stats.missingNext) without a next frame, average \(String(format: "%.1f", stats.average * 1000)) ms, slowest \(String(format: "%.1f", stats.slowest * 1000)) ms, \(Self.helpSummary(stats))"
        if stats.helpFailures > 0 { line += ", \(stats.helpFailures) pairs' help failed" }
        debugLog(line)
    }

    /// The pairs among the frames already fed, offered to the cruise: the pump only reports
    /// frames it feeds from now on, and at the wallpaper's speed those are a second away.
    private func offerInflightPairsToCruise() {
        guard cruise != nil else { return }
        let rate = Double(CMTimebaseGetRate(timebase))
        var earlier = transition.bracketingSamples().current
        for sample in transition.inflightSamples() {
            if let earlier {
                let first = CMSampleBufferGetPresentationTimeStamp(earlier), second = CMSampleBufferGetPresentationTimeStamp(sample)
                if first.isNumeric, second.isNumeric,
                   let before = CMSampleBufferGetImageBuffer(earlier), let after = CMSampleBufferGetImageBuffer(sample) {
                    landingPresenter.offer(previous: .init(time: first.seconds, buffer: before),
                                           next: .init(time: second.seconds, buffer: after), rate: rate)
                }
            }
            earlier = sample
        }
    }

    /// Settings › Advanced changed motion smoothing (on/off, method, battery). What was got
    /// ready for the old choice is let go; a landing already running finishes as planned, and
    /// the next stretch of playback pre-loads for the new one. Any thread.
    func motionSmoothingSettingsDidChange() {
        queue.async { [self] in
            guard isRunning else { return }
            landingPresenter.releaseMaker()
            makerPreloaded = false
            preload.reset()
            // The cruise is chosen again with the next frame fed. What was in use under the old
            // choice says nothing about the new one: Settings is told again once that is known.
            cruiseReviewedAt = 0
            cruiseOffNote = nil
            noteSmoothingInUse(nil)
            if !WallpaperControlListener.shared.currentMotionSmoothing { endCruise("switched off") }
            cutDipDecidedFor = nil
            cutDipSkipNote = nil
            armCutDip()
        }
    }

    // MARK: - Slowdown at a cut

    /// Where the current pass ends on the clock, as far as can be told before the swap: the
    /// clip's length from where this pass began, or sooner when a play-duration budget cuts it.
    private var predictedCut: Double {
        var cut = CMTimeAdd(ptsOffset, videoTrack.timeRange.duration).seconds
        if let budget = budgetCutTB?.seconds, budget.isFinite { cut = min(cut, budget) }
        return cut
    }

    /// Sets the timebase timer for where the next cut's dip begins, or parks it. Cheap, and
    /// called wherever that moment may have moved or a dip may have become possible: playback
    /// converged (`reassertPlaybackState`), a pass began, the next video became ready.
    private func armCutDip() {
        guard isRunning, cutDip == nil else { return }
        let control = WallpaperControlListener.shared
        let cut = predictedCut
        let now = CMTimebaseGetTime(timebase).seconds
        guard control.currentSlowdownAtTransitions, control.currentMotionSmoothing,
              SlowdownCrossfade.applies(frameRate: currentFrameRate),
              !isPaused, cut.isFinite, cut > now,
              cutDipDecidedFor.map({ abs($0 - cut) > 0.05 }) ?? true else {
            parkCutDipTimer()
            return
        }
        if cutDipTimer == nil {
            guard let timer = DispatchSource.makeTimerSource(queue: queue) as? DispatchSource else { return }
            timer.setEventHandler { [weak self] in self?.cutDipTimerFired() }
            timer.resume()
            CMTimebaseAddTimerDispatchSource(timebase, timerSource: timer)
            cutDipTimer = timer
        }
        guard let timer = cutDipTimer else { return }
        let start = cut - SlowdownCrossfade.CutDip(cut: cut).startDistance(base: effectiveRate)
        cutDipArmedFor = cut
        CMTimebaseSetTimerDispatchSourceNextFireTime(
            timebase, timerSource: timer,
            fireTime: CMTime(seconds: max(start, 0), preferredTimescale: 90_000), flags: 0)
    }

    private func parkCutDipTimer() {
        cutDipArmedFor = nil
        guard let timer = cutDipTimer else { return }
        CMTimebaseSetTimerDispatchSourceNextFireTime(timebase, timerSource: timer, fireTime: .invalid, flags: 0)
    }

    /// The clock reached the start of a dip (or was already past it when armed): begin it,
    /// or say why this cut gets none.
    private func cutDipTimerFired() {
        guard let cut = cutDipArmedFor else { return }
        parkCutDipTimer()
        guard isRunning, cutDip == nil else { return }
        let next = nextReader?.asset as? AVURLAsset
        let ready = nextReader != nil && nextOutput != nil
        let budgetIsTheCut = budgetCutTB.map { abs($0.seconds - cut) < 0.05 } ?? false
        let skipped = SlowdownCrossfade.CutDip.skipped(
            enabled: true, frameRate: currentFrameRate,
            transitions: transition.config.style != .none,
            reduceMotion: reduceMotion,
            playing: !isPaused && !effectivePaused && firstFramesHold == nil && !subscribers.isEmpty,
            otherRamp: rampTimer != nil,
            nextReady: ready || (budgetIsTheCut && budgetCutSwitchesEngine),
            sameClip: ready && (nextOrigin != .provider || next?.url == asset.url),
            switchesEngine: budgetIsTheCut && budgetCutSwitchesEngine,
            audible: audioShouldPlay,
            smoothingDrawn: cruise != nil)
        if let skipped {
            // What may yet change before the cut is asked again at the next arming; the rest
            // is settled for this cut.
            let passing = ["not playing", "another ease is running", "the next video is not ready",
                           "nothing is smoothing this video"].contains(skipped)
            if !passing { cutDipDecidedFor = cut }
            if cutDipSkipNote != "\(cut) \(skipped)" {
                cutDipSkipNote = "\(cut) \(skipped)"
                debugLog("  [Renderer] cut dip skipped (\(skipped)) cut=\(String(format: "%.2f", cut))s")
            }
            return
        }
        var dip = SlowdownCrossfade.CutDip(cut: cut)
        // The cut's fade is as long as playback without the dip calls for, and the rate
        // comes back up under it.
        if transition.baseRate == nil { transition.baseRate = { [weak self] in self?.effectiveRate ?? 1 } }
        dip.recover = transition.boundaryDuration(baseRate: effectiveRate)
        cutDip = dip
        cutDipCrossedAt = nil
        cutDipDecidedFor = cut
        debugLog("  [Renderer] cut dip start: cut=\(String(format: "%.2f", cut))s, to \(String(format: "%.0f", dip.floor * 100))% of \(String(format: "%.3f", effectiveRate))×, back up over \(String(format: "%.2f", dip.recover))s")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.rampStepInterval, repeating: Self.rampStepInterval)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning, let dip = self.cutDip else {
                timer.cancel()
                return
            }
            let base = self.effectiveRate
            let clock = CMTimebaseGetTime(self.timebase).seconds
            let wanted: Double
            if clock < dip.cut, self.cutDipCrossedAt == nil {
                wanted = base * dip.factor(distance: dip.cut - clock, base: base)
            } else {
                let tick = CACurrentMediaTime()
                let crossed = self.cutDipCrossedAt ?? tick
                self.cutDipCrossedAt = crossed
                if dip.isOver(sinceCut: tick - crossed) {
                    timer.cancel()
                    self.rampTimer = nil
                    self.activeRampKind = nil
                    self.cutDip = nil
                    self.cutDipCrossedAt = nil
                    CMTimebaseSetRate(self.timebase, rate: base)
                    debugLog("  [Renderer] cut dip done")
                    // Intent may have changed meanwhile; this also arms the next cut's dip.
                    self.reassertPlaybackState(easeRate: true, context: "cutDip-complete")
                    return
                }
                wanted = base * dip.factor(sinceCut: tick - crossed)
            }
            let current = Double(CMTimebaseGetRate(self.timebase))
            CMTimebaseSetRate(self.timebase, rate: SlowdownCrossfade.CutDip.eased(
                from: current, to: wanted, base: base, tick: Self.rampStepInterval))
        }
        rampTimer = timer
        activeRampKind = .dip
        timer.resume()
        // The video's sound stops for a ramp; none was playing, or there would be no dip.
        publish()
    }

    /// Ease the timebase from its CURRENT rate to `target` — no pause at
    /// the end (unlike rampDown). Drives the saver/lock rate glides
    /// (1.0× ↔ nominal) in both directions.
    private func rampRate(to target: Double, duration: TimeInterval) {
        cancelRamp()
        let from = Double(CMTimebaseGetRate(timebase))
        guard abs(from - target) > 0.0001 else { return }
        let totalSteps = max(1, Int(sanitizing: duration / Self.rampStepInterval, "ramp steps", fallback: 1))
        var step = 0

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.rampStepInterval, repeating: Self.rampStepInterval)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else {
                timer.cancel()
                return
            }
            step += 1
            let progress = Double(step) / Double(totalSteps)
            let eased = Self.easeInOut(progress)
            CMTimebaseSetRate(self.timebase, rate: from + (target - from) * eased)

            if step >= totalSteps {
                timer.cancel()
                self.rampTimer = nil
                self.activeRampKind = nil
                self.reassertPlaybackState(easeRate: true, context: "rampRate-complete")
            }
        }
        rampTimer = timer
        activeRampKind = .rate
        timer.resume()
    }

    // MARK: - Off-queue mirror

    /// Refresh the off-queue mirror from the queue-confined state. Must
    /// run on `queue`. Cheap (one lock write, a few retains); called at
    /// every state change and at the end of every pump pass, so a site
    /// this list misses is corrected within one callback while playing.
    private func publish() {
        let stuck = Set(consecutiveSkips.lazy.filter { $0.value >= Self.stuckSkipThreshold }.map { $0.key })
        let snap = Published(
            asset: asset,
            ptsOffset: ptsOffset,
            pauseReasons: pauseReasons,
            isPaused: isPaused,
            saverActive: (screensaverSubscriberCount > 0 || screensaverActiveFromNotification) && !screensaverRateSuspended,
            lockedCount: lockedScreenCount,
            ssCount: screensaverSubscriberCount,
            ssNotif: screensaverActiveFromNotification,
            nominalRate: nominalRate,
            extraRotation: presentation.extraRotation,
            subscriberIDs: subscribers.map { ObjectIdentifier($0) },
            stuckIDs: stuck,
            lastSample: lastSample,
            currentReader: currentReader,
            nextReader: nextReader,
            lastEnqueueAt: lastEnqueueAt,
            framesEnqueued: framesEnqueued,
            wdRecreates: wdRecreates,
            wdAttempt: wdAttempt
        )
        published.withLockUnchecked { p in
            let cancels = p.wdCancels
            p = snap
            p.wdCancels = cancels
        }
    }

    // MARK: - Pump watchdog (off-queue)

    /// Seconds the pump has been inside its current blocking AVFoundation
    /// call (sleep time excluded); nil when it is not in one. Lock read —
    /// any thread.
    var pumpBlockedSeconds: TimeInterval? {
        pumpBlock.withLockUnchecked { block in
            block.map { ProcessInfo.processInfo.systemUptime - $0.enteredAt }
        }
    }

    /// Run `body` (a call that may block inside AVFoundation) with the
    /// pump marker set, so the off-queue watchdog can see it. On `queue`.
    private func withPumpMarker<T>(phase: String, cold: Bool, _ body: () -> T) -> T {
        pumpBlock.withLockUnchecked { $0 = PumpBlock(phase: phase, cold: cold, enteredAt: ProcessInfo.processInfo.systemUptime) }
        defer { pumpBlock.withLockUnchecked { $0 = nil } }
        injectStallIfArmed(phase: phase)
        return body()
    }

    private func blockingCopyNext() -> CMSampleBuffer? {
        guard let output = currentOutput, let reader = currentReader else { return nil }
        let sample = withPumpMarker(phase: "copyNext", cold: warmReader !== reader) { output.copyNextSampleBuffer() }
        if sample != nil { warmReader = reader }
        return sample
    }

    private func startReadingUnderMarker(_ reader: AVAssetReader) {
        _ = withPumpMarker(phase: "startReading", cold: true) { reader.startReading() }
    }

    /// The watchdog proper: runs from the 2 s feed-health timer OFF the
    /// renderer queue. Reads the marker and, past the stall threshold,
    /// reports the stall through `onPumpStalled` — the handler replaces
    /// this renderer and abandons it. It never touches the reader: an
    /// off-queue `cancelReading()` against the read in flight is what
    /// crashed the process (see `stop()`). Never calls out under the lock.
    private func runPumpWatchdogOffQueue() {
        pollStallInjector()
        guard !isAbandoned else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var stalled = false
        var blockedFor: TimeInterval = 0
        var phase = ""
        var cold = false
        pumpBlock.withLockUnchecked { block in
            guard var b = block else { return }
            guard PumpWatchdogPolicy.decide(enteredAt: b.enteredAt, cold: b.cold,
                                            lastReportedAt: b.stallReportedAt, now: now) == .stalled else { return }
            blockedFor = now - b.enteredAt
            phase = b.phase
            cold = b.cold
            b.stallReportedAt = now
            block = b
            stalled = true
        }
        guard stalled else { return }
        let (reports, url, resumeAt) = published.withLockUnchecked { p -> (Int, URL, Double?) in
            p.wdCancels += 1
            return (p.wdCancels, p.asset.url, stallResumePosition(p))
        }
        let at = resumeAt.map { String(format: "%.1fs", $0) } ?? "start"
        debugLog("⚠️🐕 [Renderer] pump watchdog: \(phase) blocked \(String(format: "%.1f", blockedFor))s (\(cold ? "cold" : "warm") read, asset=\(url.lastPathComponent)) — reporting stall #\(reports), resume at \(at); reader left untouched")
        onPumpStalled?(url, resumeAt)
    }

    /// In-asset position a replacement renderer should resume at: the
    /// last frame fed (what is frozen on screen) when it is on the
    /// current timeline and close behind the clock, else the clock —
    /// which kept running during the stall. Mirror + timebase reads only.
    private func stallResumePosition(_ p: Published) -> Double? {
        let clock = CMTimeSubtract(CMTimebaseGetTime(timebase), p.ptsOffset).seconds
        var position = clock
        if let sample = p.lastSample {
            let fed = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), p.ptsOffset).seconds
            if fed.isFinite, fed <= clock, clock - fed <= 120 { position = fed }
        }
        return (position.isFinite && position > 0) ? position : nil
    }

    private func scheduleWatchdogRecreate(after delay: TimeInterval) {
        watchdogRecreateTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            self?.runWatchdogRecreate()
        }
        watchdogRecreateTimer = timer
        timer.resume()
    }

    private func cancelWatchdogRecreateTimer() {
        watchdogRecreateTimer?.cancel()
        watchdogRecreateTimer = nil
    }

    /// Backoff rebuild. Skips (and re-arms) while the renderer has no
    /// reason to decode — paused, or nobody subscribed; a resume that
    /// finds `currentReader == nil` rebuilds through the normal path and
    /// this handler then no-ops. On `queue`.
    private func runWatchdogRecreate() {
        watchdogRecreateTimer = nil
        guard isRunning, currentReader == nil, wdAttempt > 0 else { return }
        guard !effectivePaused, !subscribers.isEmpty else {
            let why = effectivePaused ? "paused [\(pauseReasons.summary)]" : "no subscribers"
            debugLog("🐕 [Renderer] watchdog rebuild deferred — \(why) (re-check in \(Int(PumpWatchdogPolicy.recheckDelay))s)")
            scheduleWatchdogRecreate(after: PumpWatchdogPolicy.recheckDelay)
            return
        }
        wdRecreates += 1
        debugLog("🐕 [Renderer] watchdog rebuild attempt #\(wdAttempt)")
        recreatePlayback()
        reassertPlaybackState(context: "watchdog-rebuild")
    }

    // MARK: - Debug stall injector

    /// One-shot trigger file: `soft` (spins until this renderer is
    /// abandoned for a replacement, max 60 s) or `hard` (sleeps 60 s no
    /// matter what). Debug mode only; consumed on arm. Exercises the whole
    /// watchdog / mirror / replacement chain locally without a real wedge.
    private static let stallTriggerURL = URL(fileURLWithPath: "/Users/Shared/Aerial/Logs/debug-stall-pump")

    private func pollStallInjector() {
        guard PrefsAdvanced.debugMode,
              FileManager.default.fileExists(atPath: Self.stallTriggerURL.path),
              let raw = try? String(contentsOf: Self.stallTriggerURL, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: Self.stallTriggerURL)
        let mode = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mode.isEmpty else { return }
        armedStall.withLock { $0 = mode }
        debugLog("🧪 [Renderer] pump stall armed (\(mode)) — fires on the next blocking read")
    }

    private func injectStallIfArmed(phase: String) {
        let mode = armedStall.withLock { armed -> String? in
            defer { armed = nil }
            return armed
        }
        guard let mode else { return }
        debugLog("🧪 [Renderer] injected pump stall (\(mode), 60s) in \(phase) — debugMode")
        let deadline = CFAbsoluteTimeGetCurrent() + 60
        while CFAbsoluteTimeGetCurrent() < deadline {
            if mode == "soft", isAbandoned { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        debugLog("🧪 [Renderer] injected pump stall over (\(mode), abandoned=\(isAbandoned))")
    }

    // MARK: - Deep Pause

    private static let deepPauseDelay: TimeInterval = 30

    private func scheduleDeepPause() {
        cancelDeepPauseTimer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.deepPauseDelay)
        timer.setEventHandler { [weak self] in
            self?.enterDeepPause()
        }
        deepPauseTimer = timer
        timer.resume()
    }

    private func cancelDeepPauseTimer() {
        deepPauseTimer?.cancel()
        deepPauseTimer = nil
    }

    private func enterDeepPause() {
        deepPauseTimer = nil
        guard isRunning, isPaused, currentReader != nil else { return }
        // Capture the in-asset position (timebase time minus the
        // accumulated loop shift) so the recreate resumes here rather
        // than rolling the clip back to zero. Out-of-range values
        // (edge races around a loop boundary) fall back to zero.
        let inAsset = CMTimeSubtract(CMTimebaseGetTime(timebase), ptsOffset)
        let clipDuration = videoTrack.timeRange.duration
        deepPauseResumePosition = (inAsset > .zero && inAsset < clipDuration) ? inAsset : .zero
        endCruise("deep pause")
        transition.cancelScheduled(reason: "deepPause")
        transition.clearRing()
        resetCatchUpWatermarks()
        audio?.reset(context: "deep-pause")
        stopFeedingAll()
        currentReader?.cancelReading()
        nextReader?.cancelReading()
        currentReader = nil
        currentOutput = nil
        nextPreload.invalidate()
        nextOutput = nil
        pendingSwapWhenPrepared = false
        debugLog("  [Renderer] Deep-paused — freed asset readers")
        publish()
    }

    /// Rebuild the playback pipeline from scratch on the renderer queue.
    /// Used by deep-pause-wake and the error recovery path. Resumes the
    /// timeline at the position captured at deep pause when one exists
    /// (same cold-start-resume mechanics as `start()`), from zero
    /// otherwise (error recovery) — caller restores timebase rate.
    private func recreatePlayback(preparingNext: Bool = true) {
        let resumeAt = deepPauseResumePosition
        deepPauseResumePosition = .zero
        // Bounded loop: the budget window lives on the timeline being
        // reset — carry the playtime consumed so far over to the new
        // origin, so a deep-pause wake (or error recovery) neither
        // restarts nor forfeits the entry's budget.
        let budgetElapsed = max(CMTimeSubtract(CMTimebaseGetTime(timebase), budgetStartTB), .zero)
        // Timeline restarts below — a pending boundary fire would park
        // forever (backwards SetTime), the ring's PTS are stale, and
        // any ghost belongs to the old timeline.
        transition.cancelScheduled(reason: "recreate")
        transition.clearRing()
        resetCatchUpWatermarks()
        transition.removeAllGhosts()
        // Timeline resets below — stale audio PTS are garbage on it. The
        // reassert that always follows a recreate restarts audio anchored
        // at the resumed position.
        audio?.reset(context: "recreate")
        feedSuspended = false
        stopFeedingAll()
        for layer in subscribers {
            layer.sampleBufferRenderer.flush()
        }
        ptsOffset = .zero
        lastEnqueuedEnd = .zero
        // `lastSample` deliberately survives: same asset, and the wake
        // recovery / snapshot reply need a frame right now (see its doc).
        CMTimebaseSetTime(timebase, time: resumeAt)
        // Published at once: until the publish at the end of this rebuild a
        // status reading had the new timebase with the old offset, and where
        // the two were within three seconds that read as a video waiting
        // for its cut (`SavedPictureRule.isBeforeCut`).
        publish()
        budgetStartTB = CMTimeSubtract(resumeAt, budgetElapsed)
        budgetCutTB = nil
        budgetCutSwitchesEngine = false
        budgetCutFired = false

        currentReader?.cancelReading()
        nextReader?.cancelReading()
        nextPreload.invalidate()
        nextOutput = nil
        pendingSwapWhenPrepared = false

        guard let reader = try? AVAssetReader(asset: asset) else {
            // Used to leave the renderer readerless forever — retry on
            // the watchdog ladder instead.
            currentReader = nil
            currentOutput = nil
            wdAttempt += 1
            let delay = PumpWatchdogPolicy.backoffDelay(attempt: wdAttempt)
            debugLog("⚠️🐕 [Renderer] Failed to create reader during recreate — retry in \(Int(delay))s (attempt #\(wdAttempt))")
            scheduleWatchdogRecreate(after: delay)
            publish()
            return
        }
        if resumeAt > .zero {
            reader.timeRange = CMTimeRange(start: resumeAt, duration: .positiveInfinity)
            debugLog("  [Renderer] recreate resumes at \(String(format: "%.1f", resumeAt.seconds))s")
        }
        let output = Self.makeOutput(track: videoTrack, presentation: presentation, frameRate: currentFrameRate)
        reader.add(output)
        startReadingUnderMarker(reader)
        currentReader = reader
        currentOutput = output

        // `preparingNext: false` when a jump queued just before this will
        // rebuild the next reader itself (see the deferred-cut resume).
        if preparingNext { prepareNextReader(request: .reprime) }
        startFeeding()
        // Rebuilt again during a hold (a reader error): the count and the cap
        // belong to the reader that will play.
        if firstFramesHold != nil { beginFirstFramesHold() }
        publish()
    }

    // MARK: - Preloaded Loop Reader

    /// Repeat-one mode: short-circuits `prepareNextReader` onto the
    /// current asset. Set via `setLoopCurrentVideo(_:)`.
    private var loopCurrentVideo = false

    /// Ask `nextVideoProvider` what plays next. New URL → load + install
    /// next reader on a different asset. Same/nil → re-use current asset
    /// (gapless loop).
    private func prepareNextReader(request: NextVideoRequest) {
        queue.async { [weak self] in
            guard let self, isRunning else { return }
            // This runs later than the code that asked for it. A jump or
            // Previous queued in between has begun its own rebuild by now:
            // preparing here began a newer generation, their rebuild was
            // dropped as stale and the video they chose never showed
            // (choosing a scene for a wallpaper paused by hand, which
            // unpauses and jumps in one update). Every caller wants "a next
            // reader, if none is on its way", so leave theirs alone.
            guard nextPreload.needsPreparation else { return }
            prepareNextReaderOnQueue(request: request)
        }
    }

    /// Body of `prepareNextReader` — must be called on `queue`.
    ///
    /// `skipBudget`: an explicit advance is completing through the
    /// deferred-swap path — the current entry's budget must not re-prime
    /// the clip the user just skipped.
    ///
    /// `request`: why the provider is being asked — a mid-clip re-pick
    /// must not be mistaken for the loop boundary by the handler's hook.
    private func prepareNextReaderOnQueue(skipBudget: Bool = false, request: NextVideoRequest) {
        let generation = beginNextPreparation()
        if loopCurrentVideo {
            nextPlayDuration = currentPlayDuration
            installNextReader(asset: asset, track: videoTrack, frameRate: currentFrameRate, presentation: presentation,
                              generation: generation, origin: .repeatOne)
            return
        }
        // Bounded loop: decide at the start of this pass whether the clip
        // gets another pass after it (re-prime, no pop — repeat-one's
        // shape) or the playlist advances, and whether the budget runs
        // out before this pass ends (mid-pass cut, armed below once the
        // provider has confirmed a DIFFERENT clip follows — a
        // single-entry playlist keeps its seamless loop).
        var pendingCut: Double?
        if !skipBudget, let budget = currentPlayDuration, budget > 0 {
            let clip = videoTrack.timeRange.duration.seconds
            let plan = PlaybackMath.boundedLoopPlan(
                passStart: ptsOffset.seconds, clipDuration: clip,
                budgetStart: budgetStartTB.seconds, budget: budget
            )
            if plan.loopAgain {
                boundedLoopPasses += 1
                let playedAtPassEnd = ptsOffset.seconds + clip - budgetStartTB.seconds
                debugLog("  [Renderer] bounded loop: pass \(boundedLoopPasses + 1) queued — \(String(format: "%.1f", playedAtPassEnd))/\(String(format: "%.0f", budget))s at this pass end")
                nextPlayDuration = currentPlayDuration
                installNextReader(asset: asset, track: videoTrack, frameRate: currentFrameRate, presentation: presentation,
                                  generation: generation, origin: .boundedLoop)
                return
            }
            pendingCut = plan.cutAt
        }
        var kept = unplayedPick
        if let waiting = kept, unplayedPickIsCurrent?(waiting.url) == false {
            debugLog("  [Renderer] the pick waiting to play is out of date — popping another (\(waiting.url.lastPathComponent))")
            kept = nil
        } else if kept != nil {
            debugLog("  [Renderer] preparing the pick already made, not popping another")
        }
        let pick = kept ?? nextVideoProvider?(request)
        unplayedPick = PlaybackMath.isUnplayed(pick: pick?.url, playing: asset.url) ? pick : nil
        // nil pick = loop the current clip until a queued engine switch
        // lands; that stopgap loop carries no budget.
        nextPlayDuration = pick?.playDuration
        let successor = PlaybackMath.budgetCutSuccessor(
            pick: pick?.url, current: asset.url,
            engineSwitchPending: pick == nil && (hasPendingEngineSwitch?() ?? false)
        )
        budgetCutSwitchesEngine = false
        if successor == .engineSwitch, let cut = pendingCut {
            // The next entry is a live feed: the cut hands the slot to the
            // live engine instead of swapping readers.
            budgetCutTB = CMTime(sanitizedSeconds: cut, "bounded loop cut")
            budgetCutSwitchesEngine = true
            debugLog("  [Renderer] bounded loop: budget ends mid-pass — engine switch at tb=\(String(format: "%.2f", cut))s")
        }
        if let pick, pick.url != asset.url {
            if let cut = pendingCut {
                budgetCutTB = CMTime(sanitizedSeconds: cut, "bounded loop cut")
                debugLog("  [Renderer] bounded loop: budget ends mid-pass — cut at tb=\(String(format: "%.2f", cut))s")
            }
            let nextURL = pick.url
            let newAsset = AVURLAsset(url: nextURL)
            let rotationFor = rotationOverrideProvider
            Task.detached { @Sendable [weak self] in
                guard let self else { return }
                guard let track = try? await newAsset.loadTracks(withMediaType: .video).first else {
                    debugLog("  [Renderer] No video track in next video: \(nextURL.lastPathComponent)")
                    queue.async { [weak self] in
                        guard let self, isRunning else { return }
                        // Not to be tried again at every rebuild.
                        if unplayedPick?.url == nextURL { unplayedPick = nil }
                        installNextReader(asset: asset, track: videoTrack, frameRate: currentFrameRate, presentation: presentation, generation: generation)
                    }
                    return
                }
                nonisolated(unsafe) let loadedTrack = track
                let fps = (try? await loadedTrack.load(.nominalFrameRate)) ?? 30
                let nextPres = await Self.loadPresentation(track: loadedTrack, extraRotation: rotationFor?(nextURL) ?? 0)
                queue.async { [weak self] in
                    guard let self, isRunning else { return }
                    installNextReader(asset: newAsset, track: loadedTrack, frameRate: fps, presentation: nextPres, generation: generation)
                }
            }
        } else {
            if pick == nil {
                debugLog("  [Renderer] nextVideoProvider returned nil — looping current asset")
            }
            installNextReader(asset: asset, track: videoTrack, frameRate: currentFrameRate, presentation: presentation, generation: generation)
        }
    }

    /// Start a preparation: the token every completion must present. The
    /// old buffer goes NOW, not when the replacement lands — an EOF in
    /// between defers (see `swapToNextReader`) rather than consuming a
    /// video picked under an old rule or before a jump. Must be called on
    /// `queue`.
    private func beginNextPreparation() -> UInt64 {
        nextReader?.cancelReading()
        let generation = nextPreload.begin()
        nextOutput = nil
        nextTrack = nil
        nextPresentation = nil
        nextFrameRate = nil
        budgetCutTB = nil
        publish()
        return generation
    }

    @discardableResult
    private func installNextReader(asset: AVURLAsset, track: AVAssetTrack, frameRate: Float,
                                   presentation nextPres: TrackPresentation, generation: UInt64,
                                   origin: NextReaderOrigin = .provider) -> Bool {
        // Successful loads AND fallback completions from an older
        // preparation (rule, jump or pipeline lifetime) are rejected
        // before any companion metadata changes.
        guard nextPreload.isCurrent(generation) else {
            debugLog("  [Renderer] stale next-reader completion ignored (\(asset.url.lastPathComponent))")
            return false
        }
        guard let reader = try? AVAssetReader(asset: asset) else {
            debugLog("  [Renderer] Failed to create next reader")
            if unplayedPick?.url == asset.url { unplayedPick = nil }
            nextPreload.invalidate()
            pendingSwapWhenPrepared = false
            return false
        }
        guard nextPreload.complete(reader, generation: generation) else { return false }
        if asset.url != self.asset.url {
            debugLog("🔄 [Renderer] next \(asset.url.lastPathComponent): \(nextPres.summary)\(Self.playForSuffix(nextPlayDuration))")
        }
        nextOrigin = origin
        let output = Self.makeOutput(track: track, presentation: nextPres, frameRate: frameRate)
        reader.add(output)
        nextOutput = output
        nextTrack = track
        nextPresentation = nextPres
        nextFrameRate = frameRate
        publish()
        // The dip before this cut can now tell what follows.
        armCutDip()
        if pendingSwapWhenPrepared {
            pendingSwapWhenPrepared = false
            debugLog("  [Renderer] completing deferred swap (next reader prepared)")
            swapToNextReader(flushDisplayBuffer: pendingSwapFlush)
        }
        return true
    }

    /// Swap to the preloaded next reader.
    ///
    /// `flushDisplayBuffer = false` (default): natural EOF loop — uses
    /// PTS offset for gapless continuation, no flush.
    ///
    /// `flushDisplayBuffer = true`: explicit advance/regress — flushes
    /// every subscriber's queue, resets PTS state and timebase to zero
    /// so the new video shows immediately. Rate untouched.
    private func swapToNextReader(flushDisplayBuffer: Bool = false) {
        feedSuspended = false
        stopFeedingAll()
        // Any reader swap starts a new timeline segment — a position
        // captured at an earlier deep pause must not leak into a later
        // recreate of a different video.
        deepPauseResumePosition = .zero
        // A bounded-loop cut is one-shot per pass; the prepare that
        // follows the swap re-arms it for the new pass when needed.
        let cutFired = budgetCutFired
        budgetCutFired = false
        budgetCutTB = nil
        budgetCutSwitchesEngine = false

        if flushDisplayBuffer {
            // Defensive even when the caller already ran the manual
            // transition: a pending boundary fire would be silently
            // parked forever by the backwards SetTime below, and the
            // ring's PTS belong to the old timeline.
            transition.cancelScheduled(reason: "flushSwap")
            transition.clearRing()
            resetCatchUpWatermarks()
            for layer in subscribers {
                layer.sampleBufferRenderer.flush()
            }
            ptsOffset = .zero
            lastEnqueuedEnd = .zero
            lastSample = nil   // never instant-join with the outgoing video
            CMTimebaseSetTime(timebase, time: .zero)
        } else {
            // Continue where the decoder left off — but never in the
            // past. After a decode gap (cold-start EOF, a stall) the
            // enqueued end trails the timebase, and basing the next clip
            // there presented its first seconds late in a burst
            // (fast-forward). Re-basing to now costs nothing in the normal
            // case, where the decoder runs ahead.
            let now = CMTimebaseGetTime(timebase)
            let base = PlaybackMath.gaplessSwapBase(enqueuedEnd: lastEnqueuedEnd.seconds, now: now.seconds)
            if base.rebased {
                debugLog("⏱ [Renderer] gapless swap re-based: enqueuedEnd=\(String(format: "%.2f", lastEnqueuedEnd.seconds))s < now=\(String(format: "%.2f", now.seconds))s")
                ptsOffset = now
            } else {
                ptsOffset = lastEnqueuedEnd
            }
            // A dip on its way to this cut now knows exactly where it is.
            if cutDip != nil, cutDipCrossedAt == nil {
                cutDip?.cut = ptsOffset.seconds
                cutDipDecidedFor = ptsOffset.seconds
            }
            // The next pass or clip starts here: a landing never cross-fades across it.
            blendCuts.append(ptsOffset)
            if blendCuts.count > 4 { blendCuts.removeFirst(blendCuts.count - 4) }
            if let landing = crossfadeLanding {
                landingPresenter.update(landing, cuts: blendCuts.map(\.seconds))
            }
            // The cruise too, now: left to its next review, it mixed this video's last frame
            // with the next one's first for up to two seconds (and where the two differ in
            // size the picture could not be made, which closed it: 2026-12-06).
            if cruise != nil {
                landingPresenter.updateCruise(cuts: blendCuts.map(\.seconds), refresh: displayRefreshCap)
            }
        }

        if let nr = nextReader, let no = nextOutput {
            let origin = nextOrigin
            nextOrigin = .provider
            var videoChanged = false
            if let nrAsset = nr.asset as? AVURLAsset, nrAsset.url != asset.url {
                debugLog("  [Renderer] Switched to next video: \(nrAsset.url.lastPathComponent)")
                // On screen now: no longer a pick waiting to play.
                if unplayedPick?.url == nrAsset.url { unplayedPick = nil }
                if !flushDisplayBuffer {
                    // Natural gapless change: the cut *presents* when
                    // the timebase reaches the new ptsOffset — arm the
                    // ghost dance for that moment. Same-URL loops never
                    // reach here and stay seamless.
                    transition.scheduleBoundaryTransition(cutTime: ptsOffset) { [weak self] in
                        self?.transitionTargets() ?? []
                    }
                }
                asset = nrAsset
                if let nextTrack { videoTrack = nextTrack }
                videoChanged = true
            }
            if let nextPresentation { presentation = nextPresentation }
            // Bounded loop bookkeeping: a re-prime (repeat-one / bounded
            // loop) continues the current entry's window so playtime
            // accumulates across passes; anything the provider chose — a
            // different clip, the same clip again (single-entry playlist)
            // or an explicit restart — opens a new window at this pass
            // start (zero after a flush).
            if flushDisplayBuffer || origin == .provider {
                budgetStartTB = ptsOffset
                boundedLoopPasses = 0
            }
            currentPlayDuration = nextPlayDuration
            nextPlayDuration = nil
            currentReader = nr
            currentOutput = no
            nextPreload.invalidate()
            nextOutput = nil
            nextTrack = nil
            nextPresentation = nil
            let outgoingFrameRate = currentFrameRate
            currentFrameRate = nextFrameRate ?? currentFrameRate
            nextFrameRate = nil
            if videoChanged { cruiseGaveUp = false }
            if cruise != nil, currentFrameRate != outgoingFrameRate {
                // The cruise divides pairs by the frame rate: it changes when the clock
                // reaches this video's first frame, not while the last one's are on screen.
                cruiseFrameRateChangeAt = flushDisplayBuffer ? 0 : ptsOffset.seconds
            }
            // Mirror BEFORE the hook: the handler resolves the Location
            // overlay's video and the status write from `currentAssetURL`
            // / `statusSnapshot()` off-queue, and `startReadingUnderMarker`
            // below can block — firing first let them read the OUTGOING
            // asset (overlay one video behind, 2026-09-24 report). Every
            // mirrored field already holds its post-swap value here, so
            // this snapshot equals the trailing publish. Same order as
            // LiveStreamRenderer.rotate(using:).
            publish()
            if videoChanged { onVideoChanged?() }
        } else {
            // No pre-buffered next reader. The old fallback rebuilt the
            // CURRENT asset with `outputSettings: nil` — passthrough,
            // compressed samples, the only such reader in this file. It
            // silently restarted the clip instead of advancing, never
            // fired onVideoChanged, and blinded every variant-D window:
            // compressed samples have no image buffer, so the presenting
            // ring went dark while playback continued invisibly
            // (2026-08-29 field bundle — every hourly auto-advance on a
            // deep-paused renderer took this path and poisoned the next
            // saver engage). Defer instead: pop the real next video and
            // complete the swap when its DECODED reader lands.
            guard !pendingSwapWhenPrepared else { return }
            debugLog("  [Renderer] Next reader not ready — deferring swap until prepared")
            pendingSwapWhenPrepared = true
            pendingSwapFlush = flushDisplayBuffer
            // This prepare stands in for the boundary itself: the swap is
            // already due and completes as soon as the pick is ready.
            // Unless a re-prime or a manual jump is already loading
            // exactly the wanted video: wait for it instead of popping
            // another entry (and invalidating that in-flight selection).
            if nextPreload.needsPreparation {
                prepareNextReaderOnQueue(skipBudget: flushDisplayBuffer, request: .passStart)
            } else {
                debugLog("  [Renderer] a next-reader preparation is in flight — waiting for it")
            }
            publish()
            return
        }

        if let reader = currentReader { startReadingUnderMarker(reader) }
        prepareNextReader(request: .passStart)
        startFeeding()
        armCutDip()
        // A jump during a hold (a deferred cut after a wake): the count and
        // the cap belong to the new reader.
        if flushDisplayBuffer, firstFramesHold != nil { beginFirstFramesHold() }

        // Audio follows the swap: flush path re-anchors at the reset
        // timeline; the gapless path queues the new video's audio behind
        // the outgoing tail with the fresh ptsOffset.
        // A bounded-loop cut ends the outgoing clip mid-stream: its audio
        // was read past the cut, so restart anchored (as a flush would)
        // instead of queueing the next segment behind that tail.
        audio?.videoDidSwap(
            asset: asset,
            shouldPlay: audioShouldPlay,
            videoTime: CMTimebaseGetTime(timebase),
            ptsBase: ptsOffset,
            flushed: flushDisplayBuffer || cutFired
        )

        // A paused explicit skip presents its one due frame and must then
        // wind down again. Without this, an hourly auto-advance on a
        // coverage-paused renderer left a live reader, a re-saturating
        // ring and NO deep-pause timer until the next resume — the
        // 2026-08-29 saver-join jam's precondition.
        if isPaused { scheduleDeepPause() }
        publish()
    }

    // MARK: - Playback Loop (multi-driver)

    /// Register a `requestMediaDataWhenReady` feed callback on EVERY
    /// subscriber. Whichever fires first pulls the next frames from the
    /// shared reader and fans them out to all layers with room; the rest
    /// then find their queues full and no-op. No single "pacer" drives the
    /// feed, so a stalled or removed layer can't freeze the others — and
    /// there's no handoff to elect on disconnect.
    private func startFeeding() {
        feedPendingResume = false
        for layer in subscribers {
            registerFeed(on: layer)
        }
    }

    private func registerFeed(on layer: AVSampleBufferDisplayLayer) {
        let renderer = layer.sampleBufferRenderer
        renderer.requestMediaDataWhenReady(on: queue) { [weak self] in
            self?.pumpFrames(driver: renderer)
        }
    }

    /// Revive a subscriber whose sampleBufferRenderer went `.failed`.
    /// Throttled per layer (2 s between attempts) so a permanently sick
    /// layer can't trigger recovery hundreds of times a second from the
    /// pump; the third revival inside 60 s logs a loud beacon. Runs on
    /// the renderer queue.
    private func reviveFailedLayer(_ layer: AVSampleBufferDisplayLayer) {
        let key = ObjectIdentifier(layer)
        let now = CFAbsoluteTimeGetCurrent()
        var tally = layerRevivals[key] ?? (count: 0, windowStart: now, lastAttempt: 0, lifetime: 0)
        if tally.lastAttempt > 0, now - tally.lastAttempt > Self.revivalEpisodeReset {
            tally.lifetime = 0
        }
        let interval: CFAbsoluteTime =
            tally.lifetime >= Self.revivalBackoffAfter ? Self.revivalBackoffInterval : 2
        guard now - tally.lastAttempt > interval else { return }
        if now - tally.windowStart > 60 {
            tally = (count: 0, windowStart: now, lastAttempt: tally.lastAttempt, lifetime: tally.lifetime)
        }
        tally.count += 1
        tally.lifetime += 1
        tally.lastAttempt = now
        layerRevivals[key] = tally
        layerRevives &+= 1
        if tally.lifetime == Self.revivalBackoffAfter {
            debugLog("⚠️⏳ [Renderer] layer \(Self.layerTag(layer)) still dead after \(tally.lifetime) revivals — backing off to \(Int(Self.revivalBackoffInterval))s probes (agent likely abandoned the window)")
        }

        let r = layer.sampleBufferRenderer
        if tally.lifetime <= 3 || tally.lifetime % 10 == 0 {
            let err = r.error.map { String(describing: $0) } ?? "no error"
            let age = Int(now - (subscribedAt[key] ?? now))
            debugLog("🚑 [Renderer] subscriber renderer failed (\(err)) — flush + re-prime + rejoin (layer \(Self.layerTag(layer)) age=\(age)s, revival #\(tally.lifetime)\(tally.lifetime > 3 ? ", logging every 10th" : ""))")
        }
        if tally.lifetime == 3 {
            debugLog("⚠️🚑 [Renderer] layer \(Self.layerTag(layer)) keeps failing — hosting side likely recycling its surface")
        }
        r.flush()
        if let sample = lastSample, let immediate = Self.displayImmediatelyCopy(of: sample) {
            r.enqueue(immediate)
        }
        registerFeed(on: layer)
    }

    /// Revive a subscriber stuck at `isReadyForMoreMediaData == false`
    /// (skip-streak detector in the fan-out). Same medicine as a failed
    /// layer — flush drops the jammed queue, the DisplayImmediately
    /// re-prime restores the current frame, in-flight replay bridges to
    /// the next fan-out round — and the same 2 s per-layer throttle via
    /// `layerRevivals`. Runs on the renderer queue.
    private func reviveStuckLayer(_ layer: AVSampleBufferDisplayLayer, streak: Int) {
        // Never during a ramp: thinning is suspended there, so the
        // fan-out runs at up to 8× the settled cadence and a joining
        // layer burns the 240-skip threshold in ~150 ms while the
        // timebase still crawls — reviving then flushes frames the layer
        // was about to present. The streak keeps counting; if the layer
        // is still stuck once the ramp settles, the next fan-out revives
        // it (2026-08-29: revival #1 at age=0s inside the resume ramp).
        guard rampTimer == nil else { return }
        let key = ObjectIdentifier(layer)
        let now = CFAbsoluteTimeGetCurrent()
        var tally = layerRevivals[key] ?? (count: 0, windowStart: now, lastAttempt: 0, lifetime: 0)
        if tally.lastAttempt > 0, now - tally.lastAttempt > Self.revivalEpisodeReset {
            tally.lifetime = 0
        }
        let interval: CFAbsoluteTime =
            tally.lifetime >= Self.revivalBackoffAfter ? Self.revivalBackoffInterval : 2
        guard now - tally.lastAttempt > interval else { return }
        if now - tally.windowStart > 60 {
            tally = (count: 0, windowStart: now, lastAttempt: tally.lastAttempt, lifetime: tally.lifetime)
        }
        tally.count += 1
        tally.lifetime += 1
        tally.lastAttempt = now
        layerRevivals[key] = tally
        layerRevives &+= 1
        if tally.lifetime == Self.revivalBackoffAfter {
            debugLog("⚠️⏳ [Renderer] layer \(Self.layerTag(layer)) still dead after \(tally.lifetime) revivals — backing off to \(Int(Self.revivalBackoffInterval))s probes (agent likely abandoned the window)")
        }

        if tally.lifetime <= 3 || tally.lifetime % 10 == 0 {
            let age = Int(now - (subscribedAt[key] ?? now))
            debugLog("⚠️🩹 [Renderer] subscriber stuck not-ready (\(streak) consecutive skips) — flush + re-prime (layer \(Self.layerTag(layer)) age=\(age)s, revival #\(tally.lifetime)\(tally.lifetime > 3 ? ", logging every 10th" : ""))")
        }
        if tally.lifetime == 3 {
            debugLog("⚠️🩹 [Renderer] layer \(Self.layerTag(layer)) keeps jamming — its presentation queue isn't draining (abandoned-window signature if it never recovers)")
        }
        let r = layer.sampleBufferRenderer
        r.flush()
        // The flush dropped this layer's queued frames — clear its
        // watermark so catch-up can re-offer them, then prime + replay
        // only the near-now window (re-stuffing the FULL ring is what
        // kept re-jamming the layer every 2 s).
        lastEnqueuedPTS.removeValue(forKey: key)
        if let sample = lastSample, let immediate = Self.displayImmediatelyCopy(of: sample) {
            r.enqueue(immediate)
        }
        replayInflight(into: layer)
        if currentReader != nil, !isPaused, !feedSuspended {
            registerFeed(on: layer)
        }
        consecutiveSkips[key] = 0
    }

    /// Wake recovery: unconditionally flush + re-prime + re-register every
    /// subscriber. The wake-stall shape (2026-07-06 trace) freezes one
    /// display's hosted surface across a system sleep while its layer looks
    /// healthy — `status != .failed` and no flush requested — so neither
    /// `reviveFailedLayer` nor the pump sweep can see it. `flush()` keeps
    /// the currently displayed image (unlike `flushAndRemoveImage`), so a
    /// paused wallpaper doesn't blank; the DisplayImmediately re-prime then
    /// forces a fresh composite of the last decoded frame through the
    /// hosted surface.
    func recoverAllLayers(reason: String) {
        queue.async { [weak self] in
            guard let self, isRunning else { return }
            // Refill from the presenting ring after the flush: the
            // DisplayImmediately prime restores the on-screen frame, and
            // the in-flight samples keep presentation seamless until the
            // re-registered feed takes over (frames already pinned by the
            // ring — zero extra memory).
            let primed = lastSample != nil
            debugLog("🚑 [Renderer] wake recovery (\(reason)): flushing \(subscribers.count) subscriber(s)\(primed ? " + re-prime" : " (no frame to re-prime — deep-paused)") + near-now ring replay")
            for layer in subscribers {
                let r = layer.sampleBufferRenderer
                r.flush()
                lastEnqueuedPTS.removeValue(forKey: ObjectIdentifier(layer))
                if let sample = lastSample, let immediate = Self.displayImmediatelyCopy(of: sample) {
                    r.enqueue(immediate)
                }
                replayInflight(into: layer)
                if currentReader != nil, !isPaused, !feedSuspended {
                    registerFeed(on: layer)
                }
            }
        }
    }

    /// Not a layer another renderer has claimed since: its request there is
    /// that renderer's (`DisplayLayerFeedOwners`), and our `removeSubscriber`
    /// for it is still on its way.
    private func stopFeedingAll() {
        let me = ObjectIdentifier(self)
        for layer in subscribers {
            DisplayLayerFeedOwners.shared.ifOwner(layer: ObjectIdentifier(layer), owner: me) {
                layer.sampleBufferRenderer.stopRequestingMediaData()
            }
        }
    }

    /// Raise a subscriber's enqueued-PTS high-water mark. Marks never
    /// lower — samples arrive in decode order, so a reordered B-frame
    /// can carry a PTS below the mark. Renderer queue only.
    private func raiseWatermark(_ key: ObjectIdentifier, to pts: CMTime) {
        guard pts.isValid else { return }
        if let current = lastEnqueuedPTS[key], current.isValid, current >= pts { return }
        lastEnqueuedPTS[key] = pts
    }

    /// Drop all catch-up watermarks. Call wherever the ring is cleared —
    /// PTS from the old timeline are garbage on the new one, and a stale
    /// high mark would permanently disable catch-up for its layer.
    private func resetCatchUpWatermarks() {
        lastEnqueuedPTS.removeAll()
        lastFanoutPTS = .invalid
        // The same timeline reset: the old one's frame times and boundaries mean nothing now.
        lastSourceFrame = nil
        blendCuts.removeAll()
        landingPresenter.flush()
        // A timer set for a time on the old timeline would never fire, and a dip on its way
        // to a cut there would never reach it: the one is set again by the next arming, the
        // other eases back up from here.
        parkCutDipTimer()
        cutDipDecidedFor = nil
        if cutDip != nil, cutDipCrossedAt == nil { cutDipCrossedAt = CACurrentMediaTime() }
        // Nor does a landing planned on it: its stop is a time that will not come.
        if crossfadeLanding != nil { abandonCrossfadeLanding("the timeline restarted") }
    }

    /// Timeline window for ring replays into a fresh/flushed layer: only
    /// frames within this many timeline-seconds of `now` are handed over.
    /// A saturated ring on a frozen timebase used to dump 64 far-future
    /// frames into a joining layer in one shot — it went not-ready before
    /// its first live frame and the healer kept re-stuffing the same set
    /// (2026-08-29 saver-join jam). Frames beyond the window stay in the
    /// ring for `catchUpLaggards()` once the layer has room again.
    private static let replayWindowSeconds = 2.0

    /// Replay in-flight ring samples into `layer`: readiness-gated per
    /// enqueue, oldest first, capped to the near-`now` window above.
    /// Raises the layer's watermark per replayed frame — a partial
    /// replay deliberately leaves catch-up room. Renderer queue only.
    @discardableResult
    private func replayInflight(into layer: AVSampleBufferDisplayLayer) -> Int {
        let r = layer.sampleBufferRenderer
        let key = ObjectIdentifier(layer)
        let horizon = CMTimeAdd(
            CMTimebaseGetTime(timebase),
            CMTime(seconds: Self.replayWindowSeconds, preferredTimescale: 600)
        )
        var replayed = 0
        for sample in transition.inflightSamples() {
            guard r.isReadyForMoreMediaData else { break }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard pts.isValid else { continue }
            if pts > horizon { break }
            r.enqueue(sample)
            raiseWatermark(key, to: pts)
            replayed += 1
        }
        return replayed
    }

    /// Re-offer missed, still-presentable samples to subscribers the
    /// fan-out passed by while they were momentarily full. Without this
    /// a skipped sample is gone for that layer — tolerable on 8×-
    /// oversampled 240 fps aerials, a visible hole on genuine 30 fps
    /// content. Replays from the in-flight ring (not-yet-presented
    /// samples only), so a laggard never shows a stale frame; a frame
    /// whose presentation time already passed stays skipped, as it
    /// would have been dropped as late anyway. Watermarks are PTS high
    /// marks, so a reordered frame below a layer's mark that raced the
    /// fan-out stays missed — rare, and strictly better than dropping
    /// every raced frame. Runs on `queue`.
    private func catchUpLaggards() {
        guard lastFanoutPTS.isValid else { return }
        var inflight: [CMSampleBuffer]?
        for layer in subscribers {
            let key = ObjectIdentifier(layer)
            if let mark = lastEnqueuedPTS[key], mark.isValid, mark >= lastFanoutPTS { continue }
            let r = layer.sampleBufferRenderer
            guard r.status != .failed, r.isReadyForMoreMediaData else { continue }
            let samples: [CMSampleBuffer]
            if let cached = inflight {
                samples = cached
            } else {
                samples = transition.inflightSamples()
                inflight = samples
            }
            for sample in samples {
                guard r.isReadyForMoreMediaData else { break }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                guard pts.isValid else { continue }
                if let mark = lastEnqueuedPTS[key], mark.isValid, pts <= mark { continue }
                r.enqueue(sample)
                raiseWatermark(key, to: pts)
                framesCaughtUp &+= 1
            }
        }
    }

    /// Feed body, invoked by whichever subscriber's renderer is ready for
    /// data. Pulls from the shared reader and enqueues to every ready
    /// subscriber. At end-of-reader, swap (or rebuild on reader failure).
    private func pumpFrames(driver: AVSampleBufferVideoRenderer) {
        // Abandoned: the layers feed from the replacement renderer now —
        // not even a stopRequestingMediaData on them.
        guard !isAbandoned else { return }
        guard isRunning, !subscribers.isEmpty, !feedSuspended else {
            // Only a layer that is still ours: one already removed was
            // stopped then (or left alone, taken by another renderer).
            if let layer = subscribers.first(where: { $0.sampleBufferRenderer === driver }) {
                DisplayLayerFeedOwners.shared.ifOwner(layer: ObjectIdentifier(layer), owner: ObjectIdentifier(self)) {
                    driver.stopRequestingMediaData()
                }
            }
            return
        }
        // Every pass refreshes the off-queue mirror (lastSample, ptsOffset,
        // counters) — one lock write per callback, not per frame.
        defer { publish() }

        // Per-layer recovery — one stuck layer never forces a full renderer
        // reset. Two shapes:
        //  - `requiresFlushToResumeDecoding`: flush and it rejoins the
        //    fan-out on its own.
        //  - `.failed`: its own requestMediaData callback is DEAD, so it can
        //    only be revived here, on a HEALTHY driver's callback — flush,
        //    re-prime with the last frame, re-register its feed. Left alone
        //    it self-excludes forever: the fan-out skips it (never ready)
        //    while `fed=` keeps rising from the healthy layers — the frozen
        //    full-screen window behind the corner overlap (Logs-5 repro).
        // Reader-level failure is caught below; an all-layers wedge is
        // caught by the feed watchdog.
        for layer in subscribers {
            let r = layer.sampleBufferRenderer
            if r.status == .failed {
                reviveFailedLayer(layer)
            } else if r.requiresFlushToResumeDecoding {
                r.flush()
            }
        }

        catchUpLaggards()

        // Set when the clock held for first frames is to start: the pump
        // leaves its loop and comes back behind that start.
        var yieldsToFirstFrames = false
        while driver.isReadyForMoreMediaData {
            if firstFramesDeadlinePassed() {
                yieldsToFirstFrames = true
                break
            }
            let next = blockingCopyNext()
            // Replaced while that read was blocked: whatever it returned
            // is dropped, and the layers (now fed by the replacement) are
            // left alone. The queued teardown runs next.
            guard !isAbandoned else { return }
            guard let sample = next else {
                // End of this reader. Two shapes: a genuine reader
                // failure rebuilds; a clean EOF gaplessly swaps to the
                // next video. The `feedSuspended` latch stops a second
                // already-queued driver callback from racing into a
                // double swap.
                feedSuspended = true
                stopFeedingAll()
                let readerFailed = (currentReader?.status == .failed)
                queue.async { [weak self] in
                    guard let self, isRunning else { return }
                    if readerFailed {
                        recoverFromError()
                    } else {
                        swapToNextReader()
                    }
                }
                return
            }

            let adjusted = offsetTimingForLoop(sample)

            let pts = CMSampleBufferGetPresentationTimeStamp(adjusted)
            noteSourceFrame(adjusted, pts: pts)
            // Bounded loop: the entry's budget ends inside this pass — stop
            // feeding at the cut and swap exactly like a clean EOF (gapless
            // base at the last enqueued end, ghost transition armed there).
            // Waits for the next reader so the cut never takes the
            // deferred-swap path, which would pop the playlist a second
            // time; a slow load just delays the cut by a few frames.
            if let cut = budgetCutTB, pts.isValid, pts >= cut, budgetCutSwitchesEngine {
                // A live entry follows: hand the slot over and KEEP feeding
                // this clip until the switch lands. Swapping to the loop
                // reader first (the file → file shape below) would jump
                // the picture back to the clip's first frame while the
                // stream connects.
                budgetCutTB = nil
                budgetCutSwitchesEngine = false
                let switching = triggerPendingEngineSwitch?() ?? false
                debugLog("  [Renderer] bounded loop: cut reached at tb=\(String(format: "%.2f", pts.seconds))s — \(switching ? "switching to the live entry" : "no live entry stashed any more, playing on")")
            } else if let cut = budgetCutTB, pts.isValid, pts >= cut, nextReader != nil {
                budgetCutTB = nil
                budgetCutFired = true
                debugLog("  [Renderer] bounded loop: cut reached at tb=\(String(format: "%.2f", pts.seconds))s — advancing")
                feedSuspended = true
                stopFeedingAll()
                queue.async { [weak self] in
                    guard let self, isRunning else { return }
                    swapToNextReader()
                }
                return
            }
            let dur = CMSampleBufferGetDuration(adjusted)
            if pts.isValid {
                // Invalid duration: assume one frame at the source rate —
                // a hardcoded guess (formerly 1/60 s) halves the real
                // frame duration for 30 fps content and shifts the
                // gapless-loop offset.
                let fallbackDuration = CMTime(
                    value: 1,
                    timescale: max(1, CMTimeScale(sanitizing: currentFrameRate.rounded(), "fallback frame duration", fallback: 30))
                )
                let sampleEnd = dur.isValid && dur > .zero
                    ? CMTimeAdd(pts, dur)
                    : CMTimeAdd(pts, fallbackDuration)
                if sampleEnd > lastEnqueuedEnd {
                    lastEnqueuedEnd = sampleEnd
                }
            }

            // Thin the stream to the display's refresh BEFORE the
            // fan-out/ring so watermarks, laggard catch-up, and ghost
            // frames all see the same kept timeline. The loop
            // bookkeeping above (`lastEnqueuedEnd`) intentionally sees
            // every decoded sample so gapless offsets stay exact —
            // decode itself can't be skipped (HEVC reference chains),
            // but everything downstream of it can.
            if shouldDropForRefresh(pts) {
                framesDroppedForRefresh &+= 1
                continue
            }

            // Fan out to every subscriber with room; a momentarily-full
            // layer skips this sample and `catchUpLaggards()` re-offers
            // it from the in-flight ring on the next pump (a lost frame
            // is a 4 ms gap at 240 fps but a visible 33 ms hole at
            // 30 fps). A layer that skips a whole streak is stuck
            // (not-ready forever with healthy status) and gets flushed
            // back to life.
            for layer in subscribers {
                let r = layer.sampleBufferRenderer
                let key = ObjectIdentifier(layer)
                if r.isReadyForMoreMediaData {
                    r.enqueue(adjusted)
                    consecutiveSkips[key] = 0
                    if layerRevivals[key] != nil {
                        // The layer accepted a frame again — close its
                        // revival episode. Without this, the 300 s
                        // backoff could never expire (each probe
                        // refreshed lastAttempt before the 600 s episode
                        // reset could fire) and a healed layer restarted
                        // its next jam five minutes behind.
                        layerRevivals.removeValue(forKey: key)
                    }
                    raiseWatermark(key, to: pts)
                } else {
                    let streak = (consecutiveSkips[key] ?? 0) + 1
                    consecutiveSkips[key] = streak
                    totalSkips[key] = (totalSkips[key] ?? 0) + 1
                    if streak >= Self.stuckSkipThreshold {
                        reviveStuckLayer(layer, streak: streak)
                    }
                }
            }
            if pts.isValid, !(lastFanoutPTS.isValid && lastFanoutPTS >= pts) {
                lastFanoutPTS = pts
            }
            lastSample = adjusted
            if CMSampleBufferGetImageBuffer(adjusted) != nil {
                transition.noteEnqueued(adjusted, pts: pts)
                if firstFramesHold != nil, noteFirstFramesFed() { yieldsToFirstFrames = true }
            } else if !warnedCompressedSamples {
                warnedCompressedSamples = true
                debugLog("⚠️ [Renderer] compressed sample reached the pump (no image buffer) — presenters cannot show these")
            }
            lastEnqueueAt = CFAbsoluteTimeGetCurrent()
            framesEnqueued &+= 1
            if wdAttempt > 0 {
                // A frame reached the fan-out on a rebuilt reader — the
                // rebuild ladder is over.
                debugLog("🐕 [Renderer] pump recovered after reader rebuild (attempt #\(wdAttempt))")
                wdAttempt = 0
            }
            if yieldsToFirstFrames { break }
        }
        if yieldsToFirstFrames {
            // The clock's start is queued; the feed goes on behind it. Left
            // in the loop, the next read (which may block) held both the
            // start and the cap's timer back on this queue.
            queue.async { [weak self] in
                guard let self, isRunning,
                      subscribers.contains(where: { $0.sampleBufferRenderer === driver }) else { return }
                pumpFrames(driver: driver)
            }
            return
        }
        // Out of the loop because the layer stopped asking: with the clock
        // held its queue is full and this callback will not come again
        // until the clock moves.
        if firstFramesHold != nil { noteFirstFramesQueueFull() }
    }

    /// Refresh-cap thinning: should this decoded sample be dropped
    /// before the fan-out because the display can't present it anyway?
    /// Frames must land at least one vsync apart in WALL time, so the
    /// minimum CONTENT-time spacing between kept frames is
    /// `rate / refresh` — computed from the INSTANTANEOUS timebase
    /// rate, not the target: during a resume/saver ramp the target
    /// snaps to 1.0 while the timebase still crawls, and thinning for
    /// the target collapsed the displayed cadence at ramp start (the
    /// 2026-07-27 "stutter then fine mid-ramp" report). Tracking the
    /// real rate keeps ramps full-granularity and fades thinning in as
    /// the rate genuinely exceeds the display; the mild over-keep of
    /// frames presented later at a higher rate costs enqueues, never
    /// smoothness. Rate 0 (paused/priming) keeps everything, so the
    /// poster frame always lands. Runs on `queue`.
    private func shouldDropForRefresh(_ pts: CMTime) -> Bool {
        guard pts.isValid else { return false }
        guard lastKeptPTS.isValid, pts > lastKeptPTS else {
            // Fresh timeline (first frame, or a reader rebuild reset
            // PTS backwards) — keep and re-anchor the grid.
            lastKeptPTS = pts
            return false
        }
        // Never thin while a ramp is easing the rate: the grid spacing
        // is computed at ENQUEUE time but consumed at PRESENTATION time
        // ~a queue-depth later — during acceleration the rate has moved
        // by then and the mispredicted spacing lands frames 1-then-2
        // vsyncs apart (the 2026-07-27 mid-ramp judder). Ramps enqueue
        // everything (the pre-thinning, historically smooth config);
        // thinning resumes at the settled rate.
        guard rampTimer == nil else {
            lastKeptPTS = pts
            return false
        }
        let rate = Double(CMTimebaseGetRate(timebase))
        guard rate > 0, displayRefreshCap > 0,
              Double(currentFrameRate) > (displayRefreshCap / rate) * 1.05 else {
            lastKeptPTS = pts
            return false
        }
        let minSpacing = rate / displayRefreshCap
        let halfFrame = 0.5 / Double(max(1, currentFrameRate))
        if CMTimeGetSeconds(CMTimeSubtract(pts, lastKeptPTS)) + halfFrame < minSpacing {
            return true
        }
        lastKeptPTS = pts
        return false
    }

    /// Note the refresh rate of a display this renderer now feeds. The
    /// thinning cap keeps the MAX seen — a 120 Hz panel joining a 60 Hz
    /// one must not lose its extra frames; standing at 60 when nothing
    /// was ever reported is the conservative default.
    func noteDisplayRefresh(_ hz: Double) {
        queue.async { [weak self] in
            guard let self, hz > 0 else { return }
            if hz > displayRefreshCap { displayRefreshCap = hz }
        }
    }

    /// Copy a sample with the DisplayImmediately attachment set, so a
    /// freshly-joined layer presents it this frame instead of waiting
    /// for the timebase to reach the sample's PTS. The copy shares the
    /// underlying pixel buffer — only attachments differ. Also used by
    /// VideoTransitionCoordinator for its frozen ghost frames.
    static func displayImmediatelyCopy(of sample: CMSampleBuffer) -> CMSampleBuffer? {
        var copy: CMSampleBuffer?
        CMSampleBufferCreateCopy(allocator: kCFAllocatorDefault, sampleBuffer: sample, sampleBufferOut: &copy)
        guard let copy else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(copy, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return copy
    }

    /// Offset both DTS and PTS of a sample for gapless looping.
    /// Returns the original sample unchanged for the first loop (no copy needed).
    /// For subsequent loops, creates a lightweight copy with adjusted timing
    /// (shares the underlying data buffer — only the timing metadata differs).
    private func offsetTimingForLoop(_ sample: CMSampleBuffer) -> CMSampleBuffer {
        guard ptsOffset > .zero else { return sample }

        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let dts = CMSampleBufferGetDecodeTimeStamp(sample)
        let dur = CMSampleBufferGetDuration(sample)

        var timingInfo = CMSampleTimingInfo(
            duration: dur,
            presentationTimeStamp: pts.isValid ? CMTimeAdd(pts, ptsOffset) : pts,
            decodeTimeStamp: dts.isValid ? CMTimeAdd(dts, ptsOffset) : .invalid
        )

        var adjusted: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil,
            sampleBuffer: sample,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleBufferOut: &adjusted
        )

        return adjusted ?? sample
    }

    /// Reset everything and restart playback from scratch after a decoder error.
    private func recoverFromError() {
        recreatePlayback()
        reassertPlaybackState(context: "recover")
    }

    /// One-line state summary for `dumpTopology` traces. Bounded hop onto
    /// the renderer queue so the counters read coherently; when the queue
    /// is wedged (or already known to be inside a long blocking call)
    /// the line is served from the off-queue mirror instead of piling
    /// another block behind the wedge. Never call from `queue` itself.
    func diagnosticsSnapshot() -> String {
        if let blocked = pumpBlockedSeconds, blocked > PumpWatchdogPolicy.skipHopAfter {
            noteQueueUnresponsive(blocked)
            return degradedDiagnosticsLine(blockedFor: blocked)
        }
        let started = CFAbsoluteTimeGetCurrent()
        if let line = BoundedSync.run(on: queue, timeout: .seconds(2), { [weak self] in
            self?.diagnosticsLineOnQueue() ?? "renderer gone"
        }) {
            queueUnresponsiveLogged.withLock { $0 = false }
            return line
        }
        noteQueueUnresponsive(pumpBlockedSeconds ?? (CFAbsoluteTimeGetCurrent() - started))
        return degradedDiagnosticsLine(blockedFor: pumpBlockedSeconds)
    }

    private func noteQueueUnresponsive(_ seconds: TimeInterval) {
        let first = queueUnresponsiveLogged.withLock { logged -> Bool in
            if logged { return false }
            logged = true
            return true
        }
        if first {
            debugLog("⚠️ [Renderer] renderer queue unresponsive for \(String(format: "%.1f", seconds))s — degraded diagnostics from mirror")
        }
    }

    private func degradedDiagnosticsLine(blockedFor: TimeInterval?) -> String {
        let p = published.withLockUnchecked { $0 }
        let phase = pumpBlock.withLockUnchecked { $0?.phase }
        return RendererDegradedLine.format(
            subs: p.subscriberIDs.count, paused: p.isPaused, reasons: p.pauseReasons.summary,
            fed: p.framesEnqueued, sinceFeed: CFAbsoluteTimeGetCurrent() - p.lastEnqueueAt,
            tbTime: CMTimebaseGetTime(timebase).seconds, tbRate: Double(CMTimebaseGetRate(timebase)),
            asset: p.asset.url.lastPathComponent, blockedFor: blockedFor, phase: phase,
            wdCancels: p.wdCancels, wdRecreates: p.wdRecreates, wdAttempt: p.wdAttempt
        )
    }

    /// The live diagnostics line. Runs on `queue`.
    private func diagnosticsLineOnQueue() -> String {
        let tbTime = String(format: "%.1f", CMTimebaseGetTime(timebase).seconds)
        let tbRate = CMTimebaseGetRate(timebase)
        let sinceFeed = String(format: "%.1f", CFAbsoluteTimeGetCurrent() - lastEnqueueAt)
        // Per-subscriber skip totals in subscription order — a large
        // or growing number on one layer is the stuck-not-ready
        // signature (see reviveStuckLayer).
        let skips = subscribers
            .map { "\(totalSkips[ObjectIdentifier($0)] ?? 0)" }
            .joined(separator: "/")
        // Subscriber attach ages in the same order as skips= — an
        // OLD subscriber with a runaway skip total is a window the
        // agent abandoned without invalidating (Tahoe churn).
        let nowAbs = CFAbsoluteTimeGetCurrent()
        let ages = subscribers
            .map { "\(Int(nowAbs - (subscribedAt[ObjectIdentifier($0)] ?? nowAbs)))s" }
            .joined(separator: "/")
        // locked=/ssNotif= : the pause-inhibition inputs. A non-zero
        // locked count while every window is mode=default is the
        // leaked-counter signature (2026-07-10) — rate pinned at
        // 1.0×, every Companion pause deferred forever.
        let budget = currentPlayDuration.map { String(format: " playFor=%.0fs pass=%d", $0, boundedLoopPasses + 1) } ?? ""
        let cancels = published.withLockUnchecked { $0.wdCancels }
        let wd = (cancels > 0 || wdRecreates > 0) ? " wd=cancels:\(cancels)/recreates:\(wdRecreates)/attempt:\(wdAttempt)" : ""
        return "subs=\(subscribers.count) ssCount=\(screensaverSubscriberCount) locked=\(lockedScreenCount) ssNotif=\(screensaverActiveFromNotification) nominal=\(nominalRate) tbRate=\(tbRate) tbTime=\(tbTime)s paused=\(isPaused) reasons=\(pauseReasons.summary) audio=\(audioEnabled ? audio?.diagnostics() ?? "off" : "off") fed=\(framesEnqueued) dropped=\(framesDroppedForRefresh) skips=\(skips) age=\(ages) caughtUp=\(framesCaughtUp) revived=\(layerRevives) lastFeed=\(sinceFeed)s\(budget)\(wd) asset=\(asset.url.lastPathComponent)"
    }

    /// Watchdog: a renderer that claims to play but hasn't enqueued a
    /// sample in several seconds has a dead feed loop. The known shape: the
    /// pacer's `requestMediaDataWhenReady` callback never fires (e.g. the
    /// layer's renderer went `.failed` while it WASN'T the pacer — all
    /// failure/flush recovery lives inside that callback, so a dead pacer
    /// can never heal itself). At any playing rate the feed enqueues many
    /// times per second (the interval depends on source fps and rate —
    /// ~4 ms for 240 fps at 1.0×, up to ~33 ms for 30 fps sources or
    /// 240 fps at 0.125×) and swaps are gapless, so 4 s of silence is
    /// unambiguous. Recovery reuses
    /// `recoverFromError()` (full flush + reader rebuild + pacer
    /// re-registration). Called from a dedicated ~2 s feed-watchdog timer.
    func checkFeedHealth() {
        // Off-queue first: the on-queue check below can't run while the
        // pump is wedged — it would sit behind the very call it should
        // be catching. This phase reads only lock-protected markers.
        runPumpWatchdogOffQueue()
        queue.async { [weak self] in
            guard let self else { return }
            // Belt for the first-frames hold: its cap has a timer and a
            // check in the pump; a hold still there past the cap would be a
            // wallpaper that never starts, which the check below (running
            // clocks only) cannot see.
            if isRunning, let hold = firstFramesHold, hold.startQueued == nil,
               case .expired = hold.check(now: CACurrentMediaTime()) {
                releaseFirstFramesHold(hold.check(now: CACurrentMediaTime()))
            }
            guard isRunning,
                  !isPaused,
                  !subscribers.isEmpty,
                  currentReader != nil,
                  CMTimebaseGetRate(timebase) > 0.01 else { return }
            let silence = CFAbsoluteTimeGetCurrent() - lastEnqueueAt
            guard silence > 4 else { return }
            debugLog("⚠️ [Renderer] feed watchdog: no samples enqueued in \(String(format: "%.0f", silence))s (subs=\(subscribers.count), asset=\(asset.url.lastPathComponent)) — recovering")
            // Give recovery a fresh full window so the tighter threshold
            // can't re-fire on the next ~2 s tick before the rebuilt feed
            // lands its first frame.
            lastEnqueueAt = CFAbsoluteTimeGetCurrent()
            recoverFromError()
        }
    }

    /// Shared CIContext for the lastSample → CGImage conversion below.
    /// One per process — CIContext setup is expensive.
    private static let snapshotContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Variant D (contents-swap experiment): the pixel buffer of the
    /// frame that should be ON SCREEN right now, per the presenting
    /// ring's timebase pick — NOT `lastSample`, which is the newest
    /// DECODED frame and runs ahead of presentation by the enqueue
    /// watermark. Zero-copy: decoder output is IOSurface-backed
    /// (`decodedOutputSettings`), so the caller can hand the surface
    /// straight to `CALayer.contents`.
    func presentingImageBuffer() -> CVPixelBuffer? {
        // Deliberately NOT queue.sync: the presenter polls this at
        // vsync, and syncing onto the renderer queue made every poll
        // wait out whole decode batches (2026-07-24 profile). The ring
        // read is lock-guarded inside the coordinator.
        guard landingPresenter.noteAsked(at: CACurrentMediaTime()) else {
            return transition.presentingSample().flatMap { CMSampleBufferGetImageBuffer($0) }
        }
        // A cross-fade landing: the frame on screen mixed with the next one, by how far the
        // clock is between them. Made off this thread; nil means show the frame as it is.
        let pair = transition.bracketingSamples()
        func frame(_ sample: CMSampleBuffer?) -> SlowdownLandingPresenter.Frame? {
            guard let sample, let buffer = CMSampleBufferGetImageBuffer(sample) else { return nil }
            return .init(time: CMSampleBufferGetPresentationTimeStamp(sample).seconds, buffer: buffer)
        }
        return landingPresenter.frame(current: frame(pair.current), next: frame(pair.next), clock: pair.now.seconds,
                                      rate: Double(CMTimebaseGetRate(timebase)), following: frame(pair.following))
            ?? transition.presentingSample().flatMap { CMSampleBufferGetImageBuffer($0) }
    }

    /// The frame of the video on screen, never the in-between picture a landing is showing
    /// in its place: for saved snapshots and anything that samples the picture (menu bar).
    /// Not counted as a presenter asking (`SlowdownLandingPresenter.lastAsked`).
    func snapshotImageBuffer() -> CVPixelBuffer? {
        transition.presentingSample().flatMap { CMSampleBufferGetImageBuffer($0) }
    }

    /// Capture a CGImage of the current playback frame for snapshot
    /// use (cold-start prime, picker snapshot reply).
    /// Cheap capture of the newest decoded frame (mirror read +
    /// CIContext). No AVFoundation reader involved — safe while the pump
    /// is wedged, and the rung the snapshot XPC tries before anything
    /// that could open a decoder session.
    ///
    /// The frame ON SCREEN first, the newest decoded one only when the
    /// screen's gives none (`SavedPictureRule.picture`): the newest decoded
    /// frame runs about three frames ahead of the screen.
    func captureFromLastSample() -> CGImage? {
        guard let pixelBuffer = SavedPictureRule.picture(onScreen: transition.presentingSample(),
                                                         newestDecoded: published.withLockUnchecked({ $0.lastSample }),
                                                         { CMSampleBufferGetImageBuffer($0) }) else { return nil }
        return Self.picture(of: pixelBuffer)
    }

    /// A CGImage of one decoded frame, whatever its pixel format (the
    /// vImage blit in `bgraCGImage` handles 8-bit BGRA only; every 4K
    /// video decodes to 10-bit). The saved picture goes through here so it
    /// is the SAME frame the position was read for.
    static func picture(of pixelBuffer: CVPixelBuffer) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: pixelBuffer)
        return snapshotContext.createCGImage(ci, from: ci.extent)
    }

    func captureCurrentFrame() async -> CGImage? {
        if let cg = captureFromLastSample() { return cg }
        // The poster decode below is a fresh VideoToolbox session. Don't
        // open one while the pump's own decode is stuck — same decoder.
        if let blocked = pumpBlockedSeconds, blocked > PumpWatchdogPolicy.posterSkipAfter {
            return nil
        }
        // Fallback (no frame fed yet): decode a poster frame from the
        // asset at the current position. The timebase runs continuously
        // across gapless loop / next-video boundaries — `ptsOffset`
        // accumulates there without resetting it — so subtract the
        // offset to get the position within the current asset; both come
        // from one mirror read so they're coherent.
        let (offset, currentAsset, extraRotation) = published.withLockUnchecked { ($0.ptsOffset, $0.asset, $0.extraRotation) }
        let captureTime = CMTimeSubtract(CMTimebaseGetTime(timebase), offset)
        let requestTime: CMTime = captureTime.isValid && captureTime.seconds > 0 ? captureTime : .zero
        let generator = AVAssetImageGenerator(asset: currentAsset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        do {
            let result = try await generator.image(at: requestTime)
            // The generator applies the file's own matrix; the user's
            // extra rotation is ours to add, as the composition does.
            guard extraRotation != 0 else { return result.image }
            let oriented = CIImage(cgImage: result.image).oriented(Self.exifOrientation(clockwiseDegrees: extraRotation))
            return Self.snapshotContext.createCGImage(oriented, from: oriented.extent) ?? result.image
        } catch {
            return nil
        }
    }
}
