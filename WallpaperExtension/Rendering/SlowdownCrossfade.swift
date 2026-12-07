// Motion smoothing for video below 240 fps: the Slowdown landing. Ported from Magic Window Air
// (air4 `WallpaperExtension/Rendering/SlowdownCrossfade.swift` @ db5a8bd6) and kept close to it
// so later changes there can be compared. What differs here: the frame-rate gate (below 240 fps,
// not below 60), no Still style, no Explorer preview hold, settings from Settings › Advanced
// (`WallpaperControlState.motionSmoothing…`), and `fastPairs` counted from the landing.
//
// Slowdown eases the shared timebase from its rate to a stop. On 240 fps video the landing has a
// source frame for nearly every display refresh. On 30 fps video it has about 20 frames for 120
// refreshes, and each is held for longer and longer: it steps.
//
// Here the gaps are filled where the picture is chosen, not where the video is fed. What is on
// screen is drawn by a presenter that asks the renderer, at every refresh, for the frame to show.
// During a landing the answer is a picture made from the frame on screen and the next one, for
// where the clock is between them. The feed (reader, pump, display layers, ring) is not touched
// at all, so normal playback before and after a landing runs exactly as without this.
//
// How that picture is made, in order of preference:
// - warped (the default): the motion between the two frames is estimated once per pair, and
//   each picture is both frames shifted along it and mixed. Cheap enough for the whole landing.
// - between anchors (an option kept to go back to): VideoToolbox makes a few in-between
//   pictures for each of the last pairs, and the picture is a cross-fade of the nearest two.
//   Sharper, far costlier.
// - cross-faded: a mix of the two frames as they are. What any pair gets when its help is not
//   ready, and what the fast start of a landing gets on a Mac that cannot keep up.
//
// The parts, all free of renderer state so tests can drive them:
// - `SlowdownCrossfade.Landing`: where the clock stops (on a whole source frame, never between
//   two), the rate that gets it there, which position a moment falls on, and which pairs get
//   which help. `Tuning` holds the values that can be set by hand.
// - `SlowdownLandingPresenter`: answers "what to show now", making pictures off the caller's
//   thread, and remembers from one landing to the next what this Mac kept up with.
// - `SlowdownWarpMaker` and `SlowdownWarper`: the motion estimate (VideoToolbox optical flow)
//   and the Metal shader that warps from it.
// - `SlowdownAnchorMaker`: the anchor pictures (VideoToolbox frame-rate conversion).
// - `SlowdownFrameBlender`: cross-fades and pixel-format copies (Core Image).
//
// The 240 fps landing (`VideoRenderer.rampDown`) does not use any of this.

import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Metal
import QuartzCore
import VideoToolbox
import os

enum SlowdownCrossfade {

    /// In-between positions per source frame on the 240 fps time grid (30 fps × 8), and the
    /// ease-out power of the 240 fps landing (`VideoRenderer.rampDown`: cubic). What a `Landing`
    /// has when none are given; the app always gives `Tuning`'s.
    static let maxSteps = 8
    static let easePower = 3.0

    /// How the cross-fade landing is shaped. With the cubic ease-out on the 240 fps grid the
    /// clock crawls at the end: the last three pictures are held for 0.10, 0.16 and 0.24 s,
    /// which shows as steps. So the defaults here ease out less steeply (quadratic), stop a
    /// second sooner, and divide each frame pair eight times as finely, so each change is an
    /// eighth the size and held for a fraction of the time. Any ease-out to a stop has a slow
    /// end; finer positions make its steps too small to see. In the app only the method is
    /// chosen (`init(method:)`); the other values are these defaults, and the wider `init` is
    /// for tests.
    struct Tuning: Equatable {
        /// Wall seconds from pause to stop.
        var duration: Double = 2.0
        /// The ease-out's power: rate ∝ (1 − t)^power. Higher crawls longer at the end.
        var power: Double = 2
        /// Most in-between positions per source frame, a power of two.
        var maxSteps: Int = 64
        /// The most of the last frame pairs that get VideoToolbox anchor pictures
        /// (`SlowdownAnchorMaker`); 0 is cross-fade to the end. Each landing uses as many of
        /// these as this Mac can have ready in time (`Landing.anchorPairsThatFit`).
        var anchorPairs: Int = 4
        /// What fills the gaps besides cross-fading: the warp (the default), VideoToolbox anchor
        /// pictures on the last pairs, or nothing.
        var method: Method = .warp
        /// The warp level to use whatever the Mac's speed (`warpLevelSeconds`); nil lets each
        /// landing choose.
        var warpLevel: Int?
        /// Whether VideoToolbox is got ready shortly after playback starts, not when the landing
        /// does. Getting ready takes about 0.65 s, a third of a landing; ready, it holds about
        /// 1.3 GB at 4K until the landing ends or playback pauses.
        var preload: Bool = true

        /// The values with anything missing or out of range replaced: 0.5–6 s, power 1–4,
        /// 2–64 positions rounded down to a power of two.
        init(duration: Double? = nil, power: Double? = nil, maxSteps: Int? = nil, anchorPairs: Int? = nil,
             preload: Bool? = nil, method: String? = nil, warpLevel: Int? = nil) {
            if let method, let known = Method(rawValue: method) { self.method = known }
            if let warpLevel { self.warpLevel = min(max(warpLevel, 0), SlowdownCrossfade.warpLevelSeconds.count - 1) }
            if let anchorPairs { self.anchorPairs = min(max(anchorPairs, 0), 6) }
            if let preload { self.preload = preload }
            if let duration, duration.isFinite { self.duration = min(max(duration, 0.5), 6) }
            if let power, power.isFinite { self.power = min(max(power, 1), 4) }
            if let maxSteps {
                var steps = 2
                while steps * 2 <= min(max(maxSteps, 2), 64) { steps *= 2 }
                self.maxSteps = steps
            }
        }

        /// The shape used in the app: only the method is a setting (Settings › Advanced).
        init(method: MotionSmoothingMethod) {
            switch method {
            case .warp: self.method = .warp
            case .frameGeneration: self.method = .anchors
            case .crossfade: self.method = .crossfade
            }
        }

        var summary: String {
            String(format: "%.2fs, power %.1f, %d positions", duration, power, maxSteps)
        }
    }

    /// A pair gets enough anchor pictures that no cross-fade between two neighbouring pictures
    /// stays on screen longer than this: four refreshes at 60 Hz. So the longer a pair is
    /// shown, the more pictures it gets, from `minAnchorsPerPair` to `maxAnchorsPerPair`.
    static let anchorSegmentSeconds = 4.0 / 60.0
    /// The fewest anchor pictures a pair gets. VideoToolbox takes as long over one picture of a
    /// pair as over four (the motion between the two frames is the work), so fewer would save
    /// only the pictures' memory, about 25 MB each at 4K, and each cross-fade would span more
    /// of the motion. Three splits a pair into quarters.
    static let minAnchorsPerPair = 3
    /// The most anchor pictures one pair gets. The last pair of a landing is on screen long
    /// enough to ask for a dozen; six is the limit for now.
    static let maxAnchorsPerPair = 6

    /// Where `count` anchor pictures sit between a pair's two frames: evenly spaced.
    static func anchorPhases(count: Int) -> [Double] {
        guard count > 0 else { return [] }
        return (1...count).map { Double($0) / Double(count + 1) }
    }

    /// How much longer a pair's anchors take with `count` pictures than with up to four.
    /// Measured at 4K on an M4 Pro: 1 to 4 pictures about 87 ms, 8 about 120 ms, 16 about
    /// 220 ms, so each picture past the fourth adds about a tenth.
    static func anchorCostFactor(count: Int) -> Double {
        1 + 0.1 * Double(max(0, count - 4))
    }

    /// What a landing does about the gaps between frames beyond cross-fading them.
    enum Method: String, Equatable {
        /// The same as Settings names it.
        var setting: MotionSmoothingMethod {
            switch self {
            case .warp: return .warp
            case .anchors: return .frameGeneration
            case .crossfade: return .crossfade
            }
        }

        /// Each picture is the two frames shifted along the motion between them and mixed
        /// (`SlowdownWarpMaker`): a motion estimate per pair, then about a cross-fade's cost per
        /// picture, so it can cover the whole landing.
        case warp
        /// VideoToolbox makes a few in-between pictures for each of the last pairs
        /// (`SlowdownAnchorMaker`) and those are cross-faded. Sharper than the warp, far
        /// costlier; kept to go back to.
        case anchors
        case crossfade
    }

    /// A landing warps the pairs that are on screen for at least this long, by level. Level 0
    /// warps everything. When the motion estimates cannot keep up with the fast start of a
    /// landing, where a new pair comes every thirtieth of a second, level 1 cross-fades the
    /// pairs shown for under three refreshes (the first third of a second of a 2 s landing) and
    /// level 2 those under six (the first 0.8 s). The last pairs are warped at every level.
    static let warpLevelSeconds: [Double] = [0, 3.0 / 60.0, 6.0 / 60.0]

    /// The level a landing starts at: the first whose shortest warped pair gives the motion
    /// estimate, `estimateCost` seconds for each of the `sharers` displays using it, time to
    /// keep up. Estimates are made one after another, so keeping up means one in the time a new
    /// pair takes to arrive: the pair's whole time on screen. (Until 2026-11-25 the budget was
    /// half of it, which no Mac measured so far met for the fast start, though nothing came
    /// late.) Frames are fed `lead` seconds before the clock reaches them, and a share of that
    /// is headroom: an estimate a little over a pair's time falls behind by the difference at
    /// each of the landing's fast pairs, about `fastPairs` of them, and may do so until the
    /// lead is used up. `firstPair` is how long the landing's first pair is shown.
    static func warpLevel(estimateCost: Double, sharers: Int, firstPair: Double, lead: Double? = nil,
                          fastPairs: Double = SlowdownCrossfade.fastPairs) -> Int {
        let cost = estimateCost * Double(max(sharers, 1))
        let headroom = max(lead ?? 0, 0) / max(fastPairs, 1)
        if cost <= firstPair + headroom { return 0 }
        return cost <= warpLevelSeconds[1] + headroom ? 1 : 2
    }

    /// Pairs of a landing from full speed that are shown for under three refreshes, on 30 fps
    /// video. A landing gives its own count (`Landing.fastPairs`): 60 and 120 fps video have
    /// two and four times as many.
    static let fastPairs = 8.0

    /// The start of a landing during which a pair shown before its motion was ready is not
    /// counted against the Mac. A landing begins without warning, so the pair on screen and
    /// the two or three already fed are estimated all at once, after the fact, and are
    /// cross-faded until their motion comes however fast the Mac is. Counting them made the
    /// next landing warp less, for a delay that warping less does not remove.
    static let startUpGrace = 0.15

    /// Seconds after the extension's process starts during which a landing does not teach
    /// the warp level. Just after an install or a restart of the wallpaper agent the first
    /// landing has a slow estimate and a stall whatever the Mac (93 ms and 40 ms, 77 ms and
    /// 61 ms on 2026-11-25), and its late pictures sent the next three landings a level up.
    static let settleAfterStart = 30.0

    /// Whether a warped landing's late pictures say something about this Mac: its maker was
    /// ready when it began, the process was not still starting up, and it is not the
    /// process's first landing. Which of the last two the slow first landing belongs to is
    /// not established (of three seen, the one at 9.5 s was clean), so neither teaches.
    static func landingTeaches(readyAtStart: Bool, processAge: Double, firstInProcess: Bool = false) -> Bool {
        readyAtStart && processAge >= settleAfterStart && !firstInProcess
    }

    /// Seconds after the process's first landing begins within which another landing is the
    /// same first one: leaving the screen saver pauses every display at once, and each
    /// display's renderer learns a level of its own.
    static let firstLandingWindow = 5.0

    /// Whether a landing beginning at `now` is the process's first, given when the first one
    /// began (nil: none has), and that time to remember. Seconds on one steady clock.
    static func firstLanding(began: Double?, now: Double) -> (isFirst: Bool, began: Double) {
        guard let began else { return (true, now) }
        return (now - began < firstLandingWindow && now >= began, began)
    }

    /// When the process's first landing began, shared by every renderer. Any thread.
    final class FirstLanding: Sendable {
        private let began = OSAllocatedUnfairLock<Double?>(initialState: nil)

        /// Whether a landing beginning at `now` is the process's first (`firstLanding`).
        func isFirst(now: Double) -> Bool {
            began.withLock { began in
                let first = SlowdownCrossfade.firstLanding(began: began, now: now)
                began = first.began
                return first.isFirst
            }
        }
    }

    /// The one for this process.
    static let processFirstLanding = FirstLanding()

    /// Which pairs of a landing are warped, and a note for the log saying why. Nothing when
    /// `blocked` gives a reason (`warpBlocked`) or the frames are in a format the warp cannot
    /// read. Otherwise the level `forced` by a setting, or the higher of the level the motion
    /// estimate's cost calls for (`estimateCost`, guessed before the first landing has
    /// measured it) and the level earlier landings ended up at (`learnedLevel`).
    static func chooseWarp(blocked: String?, readable: Bool, forced: Int?, estimateCost: Double?, learnedLevel: Int,
                           sharers: Int, firstPair: Double, preloaded: Bool, lead: Double? = nil,
                           fastPairs: Double = SlowdownCrossfade.fastPairs) -> (fromSeconds: Double?, note: String) {
        if let blocked { return (nil, "no warp: \(blocked)") }
        guard readable else { return (nil, "no warp: pixel format") }
        // Before the first landing: a careful guess, a little slower than an M4 Pro at 4K.
        let cost = estimateCost ?? 0.025
        let last = warpLevelSeconds.count - 1
        let level: Int
        var why = ""
        if let forced {
            level = min(max(forced, 0), last)
            why = ", set by hand"
        } else {
            let needed = warpLevel(estimateCost: cost, sharers: sharers, firstPair: firstPair, lead: lead,
                                   fastPairs: fastPairs)
            level = min(max(needed, learnedLevel), last)
            if learnedLevel > needed { why = ", after late estimates" }
        }
        let from = warpLevelSeconds[level]
        var note = "warp level \(level) (\(from > 0 ? String(format: "pairs shown %.0f ms or more", from * 1000) : "every pair"), \(String(format: "%.0f", cost * 1000)) ms an estimate\(estimateCost == nil ? ", guessed" : "")\(why)"
        if let lead { note += String(format: ", fed %.0f ms ahead", lead * 1000) }
        if sharers > 1 { note += ", shared by \(sharers) displays" }
        if !preloaded { note += ", not pre-loaded" }
        return (from, note + ")")
    }

    /// Whether pauses of a video land with this Slowdown at all: video below 240 fps, motion
    /// smoothing switched on, and Aerial the desktop wallpaper. With the screen saver alone
    /// there is no wallpaper to slow down, and nothing is got ready for it.
    static func landsWithSlowdown(frameRate: Float, enabled: Bool, wallpaperActive: Bool) -> Bool {
        applies(frameRate: frameRate) && enabled && wallpaperActive
    }

    /// Whether the pre-loaded warp is kept warm with throwaway estimates while a video plays
    /// (`Preload.keepWarmDue`). Not where a landing now would not be warped (`blocked`, from
    /// `warpBlocked`), and not on battery unless Settings asks for full quality there
    /// (`fullQualityOnBattery`): its cost there is unmeasured, and a first pair or two shown
    /// late is the smaller loss.
    static func keepsWarm(blocked: String?, onBattery: Bool, fullQualityOnBattery: Bool) -> Bool {
        keepWarmSkipped(blocked: blocked, onBattery: onBattery, fullQualityOnBattery: fullQualityOnBattery) == nil
    }

    /// Why the warp is not being kept warm, for the log, or nil when it is.
    static func keepWarmSkipped(blocked: String?, onBattery: Bool, fullQualityOnBattery: Bool) -> String? {
        if let blocked { return blocked }
        return onBattery && !fullQualityOnBattery ? "on battery" : nil
    }

    /// Whether VideoToolbox estimates motion on this Mac at all.
    static var opticalFlowSupported: Bool { VTOpticalFlowConfiguration.isSupported }

    /// Whether VideoToolbox makes in-between pictures (the anchors) on this Mac at all.
    static var frameRateConversionSupported: Bool { VTFrameRateConversionConfiguration.isSupported }

    /// When to get a landing's maker ready ahead of time: once per stretch of playback, when
    /// the video has been playing for `after` seconds at any speed. Long enough that the start
    /// of playback is over, short enough to be ready well before anyone leaves the screen
    /// saver; by time and not frames, since a wallpaper playing slowly is fed a few frames a
    /// second. `reset` starts a new stretch (a pause, or a resume from one).
    ///
    /// The motion session goes cold when left alone: its first estimate after a minute idle
    /// took about 240 ms here against 25 ms, and a landing's first pairs were shown before
    /// their motion. So after the pre-load, `keepWarmDue` asks for a throwaway estimate every
    /// `keepWarmEvery` seconds of the stretch; estimates up to six seconds apart stayed fast.
    struct Preload: Equatable {
        static let after = 2.0
        static let keepWarmEvery = 4.0
        private(set) var since: Double?
        private(set) var considered = false
        private(set) var warmed: Double?

        /// A source frame was fed at `now` (seconds on any steady clock) with the clock at
        /// `rate`. True the one time the pre-load is due.
        mutating func due(now: Double, rate: Double) -> Bool {
            guard rate > 0, !considered else { return false }
            guard let since else {
                self.since = now
                return false
            }
            guard now - since >= Self.after else { return false }
            considered = true
            warmed = now
            return true
        }

        /// A source frame was fed at `now` with the clock at `rate`. True each time the
        /// pre-loaded maker has gone `keepWarmEvery` seconds without a throwaway estimate.
        mutating func keepWarmDue(now: Double, rate: Double) -> Bool {
            guard rate > 0, considered, let warmed, now - warmed >= Self.keepWarmEvery else { return false }
            self.warmed = now
            return true
        }

        mutating func reset() {
            self = Preload()
        }
    }

    /// Why a landing here is not warped whatever the timing, or nil. The motion session holds
    /// about 290 MB in this process while it is in use, and more outside it: wired memory rose
    /// by roughly 0.6 to 1.1 GB with it on an M4 Max (the fork's standalone probe, 2026-12-06,
    /// the system figure noisy). So not while macOS reports memory pressure (`memoryPressure`,
    /// from `SlowdownMemoryPressure`): the pictures are cross-faded, and a session no longer in
    /// use gives most of its memory back by itself within seconds.
    static func warpBlocked(lowPower: Bool, thermalPressure: Bool, memory: UInt64, opticalFlow: Bool = true,
                            memoryPressure: Bool = false) -> String? {
        if !opticalFlow { return "no motion estimation on this Mac" }
        if lowPower { return "Low Power Mode" }
        if thermalPressure { return "thermal pressure" }
        if memoryPressure { return "memory pressure" }
        let gigabyte: UInt64 = 1 << 30
        if memory < 7 * gigabyte { return "\(memory / gigabyte) GB of memory" }
        return nil
    }

    /// Why a landing here gets no anchor pictures whatever the timing, or nil when it may have
    /// them. Things the timing cannot see: VideoToolbox's session holds about 1.3 GB at 4K, the
    /// and the work heats a Mac that is saving power or already hot. The memory sizes are a
    /// first guess from one 4K measurement. (Several displays are no reason: they share the
    /// one session, and each asks for fewer pairs.)
    static func anchorsBlocked(lowPower: Bool, thermalPressure: Bool, memory: UInt64, pixels: Int,
                               frameRateConversion: Bool = true) -> String? {
        if !frameRateConversion { return "no frame interpolation on this Mac" }
        if lowPower { return "Low Power Mode" }
        if thermalPressure { return "thermal pressure" }
        let gigabyte: UInt64 = 1 << 30
        let needed: UInt64 = pixels > 1920 * 1080 * 5 / 4 ? 15 * gigabyte : 7 * gigabyte
        if memory < needed { return "\(memory / gigabyte) GB of memory" }
        return nil
    }

    /// A landing may run this much longer than its set duration to reach a whole frame (at the
    /// wallpaper's 0.125× speed half a frame is half a second). Beyond it there is no landing.
    static let longestLandingFactor = 1.5

    /// Frame rates from here up are 240 fps video (239.76 and 240), which has a source frame
    /// for nearly every refresh of a landing and is left alone. Midway between 120 and 240, so
    /// a rate reported a little off falls on the right side.
    static let highFrameRate: Float = 180

    /// Video the cross-fade landing is for: anything below 240 fps (24 to 120). At 60 and 120
    /// a landing's first pairs pass faster than the display refreshes and are shown as they
    /// are (`Landing.steps` gives them one position); the gaps open as the clock slows.
    static func applies(frameRate: Float) -> Bool {
        frameRate > 1 && frameRate < highFrameRate
    }

    /// One landing: the clock eases from `start` to `target` over `duration` seconds of wall
    /// time along an ease-out, rate ∝ (1 − t)^power.
    struct Landing: Equatable {
        /// Timebase seconds when the landing began.
        let start: Double
        /// Timebase seconds where the clock stops: a sliver past `stillFrame`.
        let target: Double
        /// Presentation time of the source frame the landing stops on.
        let stillFrame: Double
        /// Wall seconds from start to stop.
        let duration: Double
        /// Timebase rate when the landing began.
        let startRate: Double
        /// The ease-out's power.
        var power: Double = SlowdownCrossfade.easePower
        /// Most in-between positions per source frame.
        var maxSteps: Int = SlowdownCrossfade.maxSteps
        /// How many of the last frame pairs get anchor pictures; 0 is none.
        var anchorPairs: Int = 0
        /// Pairs on screen for at least this many seconds are warped; nil is no warp.
        var warpFromSeconds: Double?

        /// Plans a landing from `now` at `rate`. `anchor` is the presentation time of any source
        /// frame on the timebase's timeline and `frameDuration` the spacing between source
        /// frames; together they say where whole frames are. The ease-out covers
        /// `rate × nominalDuration ÷ (power + 1)`; the stop moves to the nearest whole frame and
        /// the duration follows, so the landing still starts at exactly `rate`.
        static func plan(now: Double, rate: Double, nominalDuration: Double,
                         anchor: Double, frameDuration: Double,
                         power: Double = SlowdownCrossfade.easePower,
                         maxSteps: Int = SlowdownCrossfade.maxSteps,
                         anchorPairs: Int = 0) -> Landing? {
            guard rate > 0.01, nominalDuration > 0, frameDuration > 0, power > 0, maxSteps > 0,
                  now.isFinite, anchor.isFinite else { return nil }
            let natural = now + rate * nominalDuration / (power + 1)
            var still = anchor + ((natural - anchor) / frameDuration).rounded() * frameDuration
            // Always at least one whole frame ahead: a landing cannot stop behind the clock.
            if still < now + frameDuration {
                still = anchor + ((now + frameDuration - anchor) / frameDuration).rounded(.up) * frameDuration
            }
            let target = still + sliver(frameDuration, maxSteps: maxSteps)
            let duration = (power + 1) * (target - now) / rate
            // A clock that is barely moving (a pause just after a resume began) would take many
            // seconds to cover even one frame. No landing then: the quick stop is invisible at
            // that speed.
            guard duration <= nominalDuration * SlowdownCrossfade.longestLandingFactor else { return nil }
            return Landing(start: now, target: target, stillFrame: still, duration: duration, startRate: rate,
                           power: power, maxSteps: maxSteps, anchorPairs: anchorPairs)
        }

        /// How far past a frame's time the clock stops: well before the first in-between
        /// position, so the frame itself is what shows however the last timer tick falls.
        private static func sliver(_ frameDuration: Double, maxSteps: Int) -> Double {
            frameDuration / Double(maxSteps * 4)
        }

        /// The plan assumes evenly spaced frames; a variable-frame-rate video, or a frame rate
        /// that is slightly off, puts the real frame somewhere else. Called with the time of
        /// each source frame as it is fed: the first one at or after half a frame before the
        /// planned stop is the frame the landing really stops on, and the landing that comes
        /// back targets it. Nil for frames before that. Start, duration and starting rate are
        /// kept, so the rate bends to the new distance and nothing jumps.
        func retargeted(toFrameAt time: Double, frameDuration: Double) -> Landing? {
            guard time >= stillFrame - frameDuration / 2 else { return nil }
            return Landing(start: start, target: time + Landing.sliver(frameDuration, maxSteps: maxSteps),
                           stillFrame: time, duration: duration, startRate: startRate,
                           power: power, maxSteps: maxSteps, anchorPairs: anchorPairs,
                           warpFromSeconds: warpFromSeconds)
        }

        enum Step: Equatable {
            case run(rate: Double)
            case land
        }

        /// The rate for the next timer interval, from where the clock really is. With R the
        /// content left and W the wall time left, the ease-out's rate is (power + 1) R / W, so a late
        /// tick or a busy queue is corrected on the next one. `ceiling` is the rate in force:
        /// a landing never speeds up. Lands once the still frame is reached and the time is up.
        func step(clock: Double, elapsed: Double, tick: Double, ceiling: Double) -> Step {
            let remaining = target - clock
            let reachedStill = clock >= stillFrame
            if remaining <= 0 { return .land }
            if reachedStill, elapsed >= duration - tick { return .land }
            // Out of time short of the frame (the queue was held up): close the distance over
            // the next few ticks, then give up so a pause can never hang.
            if elapsed > duration + 1 { return .land }
            let wall = max(duration - elapsed, (power + 1) * tick)
            return .run(rate: max(0, min(ceiling, (power + 1) * remaining / wall)))
        }

        /// The rate the landing has when the clock is at `content`.
        func expectedRate(atContent content: Double) -> Double {
            let span = target - start
            guard span > 0 else { return 0 }
            let progress = min(max((content - start) / span, 0), 1)
            return startRate * pow(1 - progress, power / (power + 1))
        }

        /// How many positions the source pair starting at `content` is divided into (1 = no
        /// in-between positions): enough for one per display refresh at the rate the pair is
        /// shown at, rounded up to a power of two, at most `maxSteps`. None from the stop on.
        func steps(forPairAt content: Double, frameDuration: Double, refresh: Double) -> Int {
            guard frameDuration > 0, refresh > 0, content < stillFrame else { return 1 }
            // The slowest rate in the pair is at its end.
            let rate = expectedRate(atContent: content + frameDuration)
            guard rate > 0 else { return maxSteps }
            let wanted = refresh * frameDuration / rate
            var steps = 1
            // A position may be held up to a quarter of a refresh longer before the count
            // doubles: just past a power of two, twice the positions would buy nothing visible.
            while Double(steps) * 1.25 < wanted, steps < maxSteps { steps *= 2 }
            return steps
        }

        /// Where the clock is between two source frames: the pair is divided into `steps`
        /// positions and the clock has reached position `index` (0 ..< steps; 0 is the first
        /// frame itself). Nil when the pair has no in-between positions: the two frames are not
        /// neighbours (a dropped or reordered frame, or a pass or clip boundary in `cuts` lies
        /// between them), or the pair is at or after the stop.
        func position(previous: Double, next: Double, frameDuration: Double, cuts: [Double],
                      refresh: Double, clock: Double) -> (steps: Int, index: Int)? {
            let gap = next - previous
            guard frameDuration > 0, gap > frameDuration * 0.5, gap < frameDuration * 1.5,
                  clock >= previous, clock < next,
                  !cuts.contains(where: { $0 > previous && $0 <= next }) else { return nil }
            let steps = self.steps(forPairAt: previous, frameDuration: gap, refresh: refresh)
            guard steps > 1 else { return nil }
            return (steps, min(Int((clock - previous) / gap * Double(steps)), steps - 1))
        }

        /// Whether the pair of source frames at `previous` and `next` is one of the last
        /// `anchorPairs` before the stop, the pairs that stay on screen longest, where a plain
        /// cross-fade's doubled edges show. Neighbours only, as for `position`.
        func wantsAnchors(previous: Double, next: Double, frameDuration: Double, cuts: [Double]) -> Bool {
            let gap = next - previous
            guard anchorPairs > 0, frameDuration > 0, gap > frameDuration * 0.5, gap < frameDuration * 1.5,
                  !cuts.contains(where: { $0 > previous && $0 <= next }) else { return false }
            return next <= stillFrame + frameDuration / 2
                && previous >= stillFrame - (Double(anchorPairs) + 0.5) * frameDuration
        }

        /// Wall seconds into the landing when the clock is `content` seconds of video short of
        /// the still frame; 0 for anything the clock had passed when the landing began.
        func wallTime(contentBeforeStill content: Double) -> Double {
            let distance = stillFrame - start
            guard distance > 0 else { return 0 }
            let left = max(content, 0) / distance
            return left >= 1 ? 0 : duration * (1 - pow(left, 1 / (power + 1)))
        }

        /// How many of the last pairs, up to `cap`, can have their anchors ready before they
        /// are shown. A pair's anchors can be started once its second frame is fed, which is
        /// `feedLead` seconds of video ahead of the clock, and once the pair before is done
        /// (they are made one at a time) and the maker is ready (`readyAfter` seconds into the
        /// landing); they take `pairCost` seconds for up to four pictures and a little more
        /// for the long pairs' extra ones. All of the chosen pairs must make it with
        /// `margin` to spare, so the count falls as the Mac gets slower: about 5 pairs at
        /// 0.1 s a pair, 3 at 0.15 s, 1 at 0.25 s.
        func anchorPairsThatFit(cap: Int, pairCost: Double, readyAfter: Double, feedLead: Double,
                                frameDuration: Double, margin: Double = 0.01) -> Int {
            guard cap > 0, pairCost > 0, frameDuration > 0 else { return 0 }
            for count in stride(from: cap, through: 1, by: -1) {
                var done = readyAfter
                var fits = true
                for pair in stride(from: count, through: 1, by: -1) {
                    let fed = wallTime(contentBeforeStill: Double(pair - 1) * frameDuration + feedLead)
                    let shown = wallTime(contentBeforeStill: Double(pair) * frameDuration)
                    let pictures = anchorCount(pairsBeforeStill: pair, frameDuration: frameDuration)
                    done = max(fed, done) + pairCost * SlowdownCrossfade.anchorCostFactor(count: pictures)
                    if done > shown - margin { fits = false; break }
                }
                if fits { return count }
            }
            return 0
        }

        /// How long the pair `pairsBeforeStill` pairs from the end is on screen (1 is the last
        /// pair); 0 for a pair the clock had passed when the landing began.
        func secondsOnScreen(pairsBeforeStill pair: Int, frameDuration: Double) -> Double {
            guard pair >= 1, frameDuration > 0 else { return 0 }
            return wallTime(contentBeforeStill: Double(pair - 1) * frameDuration)
                - wallTime(contentBeforeStill: Double(pair) * frameDuration)
        }

        /// How many of the landing's pairs are shown for under three refreshes at 60 Hz, the
        /// ones a motion estimate has least time for (`SlowdownCrossfade.warpLevel`). Eight
        /// for a 2 s landing from full speed on 30 fps video; at least one.
        func fastPairs(frameDuration: Double) -> Double {
            guard frameDuration > 0 else { return SlowdownCrossfade.fastPairs }
            let pairs = Int(((stillFrame - start) / frameDuration).rounded(.up))
            guard pairs > 0 else { return 1 }
            let fast = (1...min(pairs, 2000)).filter {
                secondsOnScreen(pairsBeforeStill: $0, frameDuration: frameDuration) < SlowdownCrossfade.warpLevelSeconds[1]
            }.count
            return Double(max(fast, 1))
        }

        /// Whether the pair of source frames at `previous` and `next` is warped: neighbours in
        /// the landing, shown for at least `warpFromSeconds`.
        func wantsWarp(previous: Double, next: Double, frameDuration: Double, cuts: [Double]) -> Bool {
            let gap = next - previous
            guard let warpFromSeconds, frameDuration > 0, gap > frameDuration * 0.5, gap < frameDuration * 1.5,
                  next <= stillFrame + frameDuration / 2,
                  !cuts.contains(where: { $0 > previous && $0 <= next }) else { return false }
            let pair = Int(((stillFrame - previous) / frameDuration).rounded())
            return secondsOnScreen(pairsBeforeStill: pair, frameDuration: frameDuration) >= warpFromSeconds - 1e-9
        }

        /// How many anchor pictures the pair `pairsBeforeStill` pairs from the end gets (1 is
        /// the last pair): enough that each cross-fade between neighbouring pictures is on
        /// screen for no more than `anchorSegmentSeconds`.
        func anchorCount(pairsBeforeStill pair: Int, frameDuration: Double) -> Int {
            guard pair >= 1, frameDuration > 0 else { return 0 }
            let from = wallTime(contentBeforeStill: Double(pair) * frameDuration)
            let until = wallTime(contentBeforeStill: Double(pair - 1) * frameDuration)
            let segments = Int(((until - from) / SlowdownCrossfade.anchorSegmentSeconds).rounded(.up))
            return min(max(segments - 1, SlowdownCrossfade.minAnchorsPerPair), SlowdownCrossfade.maxAnchorsPerPair)
        }

        /// The same for the pair whose first frame is at `previous`.
        func anchorCount(previous: Double, frameDuration: Double) -> Int {
            guard frameDuration > 0 else { return 0 }
            return anchorCount(pairsBeforeStill: Int(((stillFrame - previous) / frameDuration).rounded()),
                               frameDuration: frameDuration)
        }

        /// Where in a pair's anchor pictures a moment falls. The pair's two frames and its
        /// `anchors` pictures make `anchors + 1` equal segments; `phase` (0..<1 through the
        /// pair) lies in segment `segment`, `local` of the way through it.
        static func anchorSegment(phase: Double, anchors: Int) -> (segment: Int, local: Double) {
            let scaled = min(max(phase, 0), 1) * Double(anchors + 1)
            let segment = min(Int(scaled), anchors)
            return (segment, scaled - Double(segment))
        }
    }

    // MARK: Continuous smoothing (ours, not in the fork)

    /// Smoothing while a video below 240 fps plays slowly, not only while it lands: at the
    /// wallpaper's 0.125× a 30 fps video shows under four frames a second, each held for a
    /// quarter of a second. The same presenter fills those gaps the same way, for as long as
    /// the video plays. Where a `Landing` knows the rate it will have at each pair, a cruise
    /// is told the clock's rate at each ask, so every ease of the rate (resume, leaving the
    /// screen saver, the dip at a cut) is smoothed with it.
    struct Cruise: Equatable {
        /// What fills the gaps: the warp, VideoToolbox pictures, or a plain cross-fade.
        var help: Method = .warp
        /// Most in-between positions per source frame, a power of two.
        var maxSteps: Int = 64
        /// Pairs on screen for less than this are shown as they are: real frames come often
        /// enough (20 a second and up), and no estimate would be ready in time.
        var minPairSeconds: Double = SlowdownCrossfade.warpLevelSeconds[1]
        /// Pairs on screen for less than this get a cross-fade and no help: what an estimate
        /// (or a pair's VideoToolbox pictures) costs on this Mac, for every display sharing it.
        var helpFromSeconds: Double = SlowdownCrossfade.warpLevelSeconds[1]
        /// The most pictures made a second, or nil for one a display refresh. On battery.
        var pictureRateCap: Double?
        /// How much finer than one position a refresh a pair is divided, when a picture is
        /// made for every refresh anyway: the clock is read a little early or late at each
        /// refresh, and on a grid of exactly one position a refresh that shows one position
        /// twice and skips the next. No more pictures are made, each is only nearer the clock.
        static let oversampling = 4.0

        /// How long the pair is on screen with the clock at `rate`; infinite when stopped.
        static func secondsOnScreen(gap: Double, rate: Double) -> Double {
            rate > 0 ? gap / rate : .infinity
        }

        /// How many positions a pair `gap` seconds of video long is divided into with the
        /// clock at `rate` (1 = shown as it is): one per display refresh, rounded up to a
        /// power of two as `Landing.steps` does. A clock stopped between two frames keeps the
        /// finest division, so the picture on screen does not step back to a frame.
        func steps(gap: Double, rate: Double, refresh: Double) -> Int {
            guard gap > 0, refresh > 0, rate >= 0 else { return 1 }
            guard rate > 0 else { return maxSteps }
            guard gap / rate >= minPairSeconds - 1e-9 else { return 1 }
            // Capped: a position is a picture, held until the next. Otherwise the finer grid.
            let wanted = pictureRateCap.map { min(refresh, $0) * gap / rate } ?? refresh * gap / rate * Self.oversampling
            var steps = 1
            while Double(steps) * 1.25 < wanted, steps < maxSteps { steps *= 2 }
            return steps
        }

        /// Where the clock is between two source frames, as `Landing.position`; nil when the
        /// pair is shown as it is (not neighbours, a boundary in `cuts` between them, or
        /// passing too fast).
        func position(previous: Double, next: Double, frameDuration: Double, cuts: [Double],
                      refresh: Double, clock: Double, rate: Double) -> (steps: Int, index: Int)? {
            let gap = next - previous
            guard frameDuration > 0, gap > frameDuration * 0.5, gap < frameDuration * 1.5,
                  clock >= previous, clock < next,
                  !cuts.contains(where: { $0 > previous && $0 <= next }) else { return nil }
            let steps = self.steps(gap: gap, rate: rate, refresh: refresh)
            guard steps > 1 else { return nil }
            return (steps, min(Int((clock - previous) / gap * Double(steps)), steps - 1))
        }

        /// Whether the pair gets help (motion, or VideoToolbox pictures) with the clock at
        /// `rate`: neighbours, and on screen long enough for the help to be worth making.
        func wantsHelp(previous: Double, next: Double, frameDuration: Double, cuts: [Double], rate: Double) -> Bool {
            let gap = next - previous
            guard help != .crossfade, frameDuration > 0, gap > frameDuration * 0.5, gap < frameDuration * 1.5,
                  !cuts.contains(where: { $0 > previous && $0 <= next }) else { return false }
            return Self.secondsOnScreen(gap: gap, rate: rate) >= max(helpFromSeconds, minPairSeconds) - 1e-9
        }

        /// VideoToolbox pictures for a pair on screen for `seconds`: as a landing's, enough
        /// that no cross-fade between two of them stays longer than `anchorSegmentSeconds`.
        static func anchorCount(secondsOnScreen seconds: Double) -> Int {
            guard seconds.isFinite else { return SlowdownCrossfade.maxAnchorsPerPair }
            let segments = Int((seconds / SlowdownCrossfade.anchorSegmentSeconds).rounded(.up))
            return min(max(segments - 1, SlowdownCrossfade.minAnchorsPerPair), SlowdownCrossfade.maxAnchorsPerPair)
        }

        var summary: String {
            let cap = pictureRateCap.map { String(format: ", at most %.0f pictures a second", $0) } ?? ""
            switch help {
            case .crossfade: return "cross-fade\(cap)"
            case .warp: return String(format: "warp for pairs shown %.0f ms or more", max(helpFromSeconds, minPairSeconds) * 1000) + cap
            case .anchors: return String(format: "frame generation for pairs shown %.0f ms or more", max(helpFromSeconds, minPairSeconds) * 1000) + cap
            }
        }
    }

    /// What a cruise does on this Mac right now, or nil with the reason it does nothing.
    /// `method` is the one chosen in Settings; `warpBlocked` and `anchorsBlocked` are the
    /// reasons from the functions of those names. Frame generation that cannot run falls back
    /// to the warp, the warp to a cross-fade. On battery, unless Settings asks for full
    /// quality there, a cross-fade at up to 30 pictures a second: no motion session, half
    /// the pictures. `estimateCost` and `pairCost` are what an estimate and a pair's
    /// VideoToolbox pictures take here (nil before either was measured).
    /// `pairSeconds` is how long a pair is on screen at the speed playback settles at: frame
    /// generation that would not be ready within it gives way to the warp, so the sharpest
    /// method is never worse than the one below it (on an M1 Ultra a pair's pictures took
    /// about 0.26 s, 2026-12-06, against 0.27 s a pair at the wallpaper's default speed).
    static func chooseCruise(method: Method, readable: Bool, warpReadable: Bool, criticalHeat: Bool,
                             warpBlocked: String?, anchorsBlocked: String?,
                             onBattery: Bool, fullQualityOnBattery: Bool,
                             estimateCost: Double?, pairCost: Double?, sharers: Int,
                             pairSeconds: Double? = nil) -> (cruise: Cruise?, note: String) {
        guard readable else { return (nil, "pixel format") }
        if criticalHeat { return (nil, "critical thermal pressure") }
        var cruise = Cruise()
        let share = Double(max(sharers, 1))
        if onBattery, !fullQualityOnBattery {
            cruise.help = .crossfade
            cruise.pictureRateCap = 30
            return (cruise, "on battery")
        }
        var note = ""
        var help = method
        // Until measured, the fork's figure for an M4 Pro at 4K: a guess too careful would
        // never be tried, and so never corrected.
        let anchorsFrom = max(cruise.minPairSeconds, roundedUp((pairCost ?? 0.1) * share * 1.5))
        if help == .anchors, let anchorsBlocked {
            help = .warp
            note = "no frame generation: \(anchorsBlocked)"
        } else if help == .anchors, let pairSeconds, pairSeconds < anchorsFrom - 1e-9 {
            help = .warp
            note = String(format: "no frame generation: it needs pairs shown %.0f ms or more, these are shown %.0f ms",
                          anchorsFrom * 1000, pairSeconds * 1000)
        }
        if help == .warp, let reason = warpBlocked ?? (warpReadable ? nil : "pixel format") {
            help = .crossfade
            note += (note.isEmpty ? "" : "; ") + "no warp: \(reason)"
        }
        cruise.help = help
        switch help {
        case .warp:
            // Estimates are made one after another, so one must be done inside its pair's
            // time on screen for every display sharing the session, with a fifth to spare.
            // Frames are fed well ahead of the clock, so one that runs a little over is not late.
            cruise.helpFromSeconds = max(cruise.minPairSeconds, roundedUp((estimateCost ?? 0.025) * share * 1.2))
        case .anchors:
            cruise.helpFromSeconds = anchorsFrom
        case .crossfade:
            break
        }
        return (cruise, note)
    }

    /// A threshold in whole hundredths of a second, rounded up: the measured cost moves by a
    /// millisecond from one review to the next, and each new value was a changed cruise
    /// (a log line and a call to the presenter every two seconds, 2026-12-06).
    static func roundedUp(_ seconds: Double) -> Double {
        ((seconds * 100) - 1e-9).rounded(.up) / 100
    }

    /// What a piece of help costs on this Mac while it is being made pair after pair, from
    /// the last few times: the lower quartile. A session left alone for a few seconds goes
    /// cold, and its next estimate takes nine times as long (364 to 388 ms against 42 ms on
    /// an M1 Ultra, 2026-12-06). A cruise that took that for the cost thought estimates too
    /// slow for its pairs and asked for none, so every later sample was a cold one too. So
    /// only work begun within `warmWithin` seconds of the last counts (`noteWork`), and of
    /// those the low side.
    struct CostSamples: Equatable {
        static let kept = 9
        /// Work begun this long after the last ended finds the session still warm.
        static let warmWithin = 1.0
        private(set) var samples: [Double] = []
        /// When the last piece of work ended, on any steady clock.
        private(set) var lastEnded: Double?

        mutating func note(_ seconds: Double) {
            guard seconds.isFinite, seconds > 0 else { return }
            samples.append(seconds)
            if samples.count > Self.kept { samples.removeFirst(samples.count - Self.kept) }
        }

        /// A piece of work that took `seconds` ended at `now`. Counted only when it began
        /// soon after the one before it; either way it is the last to have ended.
        mutating func noteWork(seconds: Double, endedAt now: Double) {
            defer { lastEnded = now }
            guard let lastEnded, now - seconds - lastEnded <= Self.warmWithin else { return }
            note(seconds)
        }

        /// Nil before anything was measured.
        var typical: Double? {
            guard !samples.isEmpty else { return nil }
            return samples.sorted()[(samples.count - 1) / 4]
        }
    }

    // MARK: Slowdown at a cut (ours, not in the fork)

    /// The dip of the clock's rate around a change of video: it eases down to `floor` of its
    /// rate before the cut, holds there across it, and eases back up after. Only the rate
    /// changes, as in every ramp: no frame's time moves, so the gapless swap, the cut's fade
    /// and a play-duration budget (all in clock time) are untouched. Before the cut the rate
    /// follows the video left to play, so the dip arrives at its floor where it should
    /// however the timer ticks fall; after it, the wall time since the cut. The rate never
    /// reaches zero.
    struct CutDip: Equatable {
        /// Clock time of the cut.
        var cut: Double
        /// The lowest rate, as a share of the rate without the dip.
        var floor: Double = 0.4
        /// Wall seconds easing down, at the floor before the cut, and easing back up after it.
        var lead: Double = 1.5
        var hold: Double = 0.3
        var recover: Double = 2.0

        private static func smooth(_ x: Double) -> Double {
            let u = min(max(x, 0), 1)
            return u * u * (3 - 2 * u)
        }

        /// Seconds of video played from `progress` (0...1) of the ease-down to its end, for
        /// each unit of the undipped rate: the integral of the rate's share over what is left.
        private func leadContent(from progress: Double) -> Double {
            let u = min(max(progress, 0), 1)
            let smoothLeft = 0.5 - u * u * u + u * u * u * u / 2
            return lead * ((1 - u) - (1 - floor) * smoothLeft)
        }

        /// How far ahead of the cut, in clock seconds, the dip begins with the clock at `base`.
        func startDistance(base: Double) -> Double {
            max(base, 0) * (hold * floor + leadContent(from: 0))
        }

        /// The share of `base` the clock runs at with `distance` clock seconds left to the cut.
        func factor(distance: Double, base: Double) -> Double {
            guard base > 0, distance > 0 else { return floor }
            let content = distance / base
            let held = hold * floor
            if content <= held { return floor }
            let wanted = content - held
            if wanted >= leadContent(from: 0) { return 1 }
            // Where in the ease-down this much video is left: it only shrinks, so halve.
            var low = 0.0, high = 1.0
            for _ in 0..<32 {
                let middle = (low + high) / 2
                if leadContent(from: middle) > wanted { low = middle } else { high = middle }
            }
            return 1 - (1 - floor) * Self.smooth((low + high) / 2)
        }

        /// The share of the rate `elapsed` wall seconds after the cut; 1 once it is over.
        func factor(sinceCut elapsed: Double) -> Double {
            guard recover > 0 else { return 1 }
            return floor + (1 - floor) * Self.smooth(elapsed / recover)
        }

        /// Whether the dip is over `elapsed` wall seconds after the cut.
        func isOver(sinceCut elapsed: Double) -> Bool { elapsed >= recover }

        /// The rate to set, no further than `tick` seconds' worth of change from `current`: a
        /// dip joined part-way (after a resume, or as the screen saver starts) eases to where
        /// it should be over half a second, never in one step.
        static func eased(from current: Double, to wanted: Double, base: Double, tick: Double) -> Double {
            let step = max(base, current, 0.001) * tick / 0.5
            return min(max(wanted, current - step), current + step)
        }

        /// Why a cut gets no dip, or nil when it gets one. A dip is for a change to another
        /// video of the same kind of playback: not a skip, a repeat of the same clip, or a
        /// change of engine; not with transitions or Reduce Motion saying no; not while the
        /// video's sound plays (every ramp mutes it); and not where nothing would fill the
        /// gaps between frames it opens.
        static func skipped(enabled: Bool, frameRate: Float, transitions: Bool, reduceMotion: Bool,
                            playing: Bool, otherRamp: Bool, nextReady: Bool, sameClip: Bool,
                            switchesEngine: Bool, audible: Bool, smoothingDrawn: Bool) -> String? {
            if !enabled { return "switched off" }
            if !SlowdownCrossfade.applies(frameRate: frameRate) { return "240 fps video" }
            if !transitions { return "transitions are off" }
            if reduceMotion { return "Reduce Motion" }
            if !playing { return "not playing" }
            if otherRamp { return "another ease is running" }
            if !nextReady { return "the next video is not ready" }
            if sameClip { return "the same video repeats" }
            if switchesEngine { return "a live feed follows" }
            if audible { return "the video's sound is playing" }
            if !smoothingDrawn { return "nothing is smoothing this video" }
            return nil
        }
    }
}

/// The smoothing method each renderer is using, for the whole process: what the status file
/// tells the Companion, so Settings can say when a lighter method than the one chosen is in
/// use. Any thread.
final class SmoothingInUse: Sendable {

    static let shared = SmoothingInUse()

    private let methods = OSAllocatedUnfairLock<[ObjectIdentifier: MotionSmoothingMethod]>(initialState: [:])

    /// Notes what `owner` is using (nil: nothing). True when that changed.
    func note(_ method: MotionSmoothingMethod?, for owner: AnyObject) -> Bool {
        methods.withLock { methods in
            let id = ObjectIdentifier(owner)
            guard methods[id] != method else { return false }
            methods[id] = method
            return true
        }
    }

    /// The distinct methods in use, in a steady order.
    var inUse: [String] {
        Set(methods.withLock { $0.values.map(\.rawValue) }).sorted()
    }
}

/// Whether macOS reports memory pressure (warning or critical), for `warpBlocked`. After the
/// fork's (2026-12-06). Any thread.
///
/// The answer is the system's own level, asked each time (`systemLevel`). The events are the
/// fallback where that cannot be read, and they cannot be relied on alone: what the handler
/// gets is every event since it last ran, combined, so a warning followed by a return to normal
/// while the process was suspended reads as a warning, and nothing would clear it. So pressure
/// known only from an event is believed for `eventLife` and no longer.
final class SlowdownMemoryPressure: @unchecked Sendable {

    static let shared = SlowdownMemoryPressure()

    /// How long pressure known only from an event is believed.
    static let eventLife = 300.0

    private struct Seen {
        var pressed = false
        var at = 0.0
        /// What the log last said: nil before the first answer.
        var logged: Bool?
    }

    private let seen = OSAllocatedUnfairLock(initialState: Seen())
    private let source: DispatchSourceMemoryPressure

    private init() {
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                         queue: DispatchQueue.global(qos: .utility))
        source.setEventHandler { [self] in
            let now = Self.isPressure(source.data)
            seen.withLock { seen in
                seen.pressed = now
                seen.at = CACurrentMediaTime()
            }
        }
        source.resume()
    }

    /// Whether an event from the system means pressure: any warning or critical in it, also
    /// beside a return to normal, whose order within one event is not known.
    static func isPressure(_ event: DispatchSource.MemoryPressureEvent) -> Bool {
        !event.intersection([.warning, .critical]).isEmpty
    }

    /// The system's memory pressure level (1 normal, 2 warning, 4 critical), or nil where it
    /// cannot be read. Whether the sandboxed extension can read it was not established when
    /// this was written: the first answer's log line says which source it came from.
    static var systemLevel: Int32? {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0, level > 0 else { return nil }
        return level
    }

    /// Pressure by the system's level where it is known; otherwise by the last event, for
    /// `eventLife` after it.
    static func decide(level: Int32?, eventPressed: Bool, eventAge: Double) -> Bool {
        if let level { return level >= 2 }
        return eventPressed && eventAge < eventLife
    }

    var underPressure: Bool {
        let now = CACurrentMediaTime()
        let level = Self.systemLevel
        let (pressed, before) = seen.withLock { seen -> (Bool, Bool?) in
            let pressed = Self.decide(level: level, eventPressed: seen.pressed, eventAge: now - seen.at)
            defer { seen.logged = pressed }
            return (pressed, seen.logged)
        }
        if before != pressed {
            let from = level.map { "level \($0)" } ?? "the level cannot be read here, going by events"
            if pressed {
                debugLog("  [Slowdown] memory pressure reported: no warp until it passes (\(from))")
            } else if before == true {
                debugLog("  [Slowdown] memory pressure over (\(from))")
            } else {
                debugLog("  [Slowdown] no memory pressure (\(from))")
            }
        }
        return pressed
    }
}

/// Pixel buffers for the pictures the warp makes and the copies it reads, recycled by size and
/// format (ours, not the fork's: there each was a fresh allocation, about 25 MB for a 4K 10-bit
/// picture, which a two-second landing can afford and hours of smoothing cannot). A buffer goes
/// back to its pool when nothing holds it any more, the screen included, and a pool lets go of
/// buffers unused for a second, so the memory follows the work. That ageing only happens when
/// the pool is asked for a buffer, so the pools themselves are let go when the work is over
/// (`drop`, the fork's, 2026-12-06): a pool's buffers then go as each is released. Any thread.
final class SlowdownBufferPools: @unchecked Sendable {

    static let shared = SlowdownBufferPools()

    private struct Shape: Hashable {
        let width: Int, height: Int
        let format: OSType
    }

    private let pools = OSAllocatedUnfairLock<[Shape: CVPixelBufferPool]>(uncheckedState: [:])
    /// Shapes kept at once: a few videos' pictures and their half-size copies.
    private static let shapesKept = 8

    /// An IOSurface-backed buffer Metal can use, its contents undefined. Nil when it cannot be made.
    func buffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        guard width > 0, height > 0 else { return nil }
        let shape = Shape(width: width, height: height, format: format)
        let pool = pools.withLockUnchecked { pools -> CVPixelBufferPool? in
            if let pool = pools[shape] { return pool }
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, [
                kCVPixelBufferPoolMaximumBufferAgeKey as String: 1.0,
            ] as CFDictionary, [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ] as CFDictionary, &created)
            if pools.count >= Self.shapesKept { pools.removeAll() }
            pools[shape] = created
            return created
        }
        guard let pool else { return SlowdownFrameBlender.newBuffer(width: width, height: height, format: format) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        // A recycled buffer still has the colour tags of the video it was last used for, and
        // propagating a frame's tags onto it only replaces the ones that frame has.
        if let buffer { CVBufferRemoveAllAttachments(buffer) }
        return buffer ?? SlowdownFrameBlender.newBuffer(width: width, height: height, format: format)
    }

    /// Lets every pool go. Buffers in use stay until released; the next ask makes a new pool.
    func drop() {
        pools.withLockUnchecked { $0.removeAll() }
    }

    /// How many pools are held, for tests.
    var poolCount: Int { pools.withLockUnchecked { $0.count } }
}

/// Cross-fades two decoded frames into a new pixel buffer. Not thread-safe: one queue at a time.
final class SlowdownFrameBlender {

    // Colour management off: the stored values are blended, as a shader on the Y and CbCr
    // planes would, and no conversion can shift colour between real and in-between frames.
    private let context = CIContext(options: [
        .workingColorSpace: NSNull(),
        .cacheIntermediates: false,
        .name: "slowdown-crossfade",
    ])
    private var pool: CVPixelBufferPool?
    private var poolShape: (width: Int, height: Int, format: OSType)?

    /// 'p420' and 'pf20': the packed 10-bit 4:2:0 formats the hardware HEVC decoder hands out on
    /// Apple silicon when no pixel format is requested (every 4K 10-bit video here). They have
    /// no named constant in the SDK. Core Image reads them quickly but writes them slowly
    /// (19 ms for a 4K frame on an M4 Pro, against 1.3 ms for plain 10-bit), so cross-fades of
    /// them are written as plain 10-bit.
    static let packed10BitVideoRange: OSType = 0x7034_3230
    static let packed10BitFullRange: OSType = 0x7066_3230

    /// The pixel format a cross-fade is written in for a source format: the plain biplanar
    /// format of the same bit depth, range and chroma layout. Nil for a format this does not
    /// know, which then gets no cross-fade.
    static func outputFormat(for source: OSType) -> OSType? {
        switch source {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_Lossy_420YpCbCr8BiPlanarVideoRange:
            return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_Lossy_420YpCbCr8BiPlanarFullRange:
            return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, packed10BitVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossy_420YpCbCr10PackedBiPlanarVideoRange:
            return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, packed10BitFullRange:
            return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_32BGRA:
            return source
        default:
            return nil
        }
    }

    /// `first` and `second` mixed, `phase` of the way from the first to the second (0...1).
    /// Nil when the frames differ in size or the format is not one `outputFormat` knows.
    func blend(_ first: CVPixelBuffer, _ second: CVPixelBuffer, phase: Double) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(first), height = CVPixelBufferGetHeight(first)
        guard width == CVPixelBufferGetWidth(second), height == CVPixelBufferGetHeight(second),
              let format = Self.outputFormat(for: CVPixelBufferGetPixelFormatType(first)),
              let destination = makeBuffer(width: width, height: height, format: format) else { return nil }
        // Before rendering: the colour tags decide the matrix the result is stored with.
        CVBufferPropagateAttachments(first, destination)
        let from = CIImage(cvPixelBuffer: first, options: [.colorSpace: NSNull()])
        let to = CIImage(cvPixelBuffer: second, options: [.colorSpace: NSNull()])
        let mixed = from.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: to,
            kCIInputTimeKey: min(max(phase, 0), 1),
        ])
        context.render(mixed, to: destination, bounds: from.extent, colorSpace: nil)
        return destination
    }

    /// `buffer` copied into the format cross-fades are written in, pixel for pixel; `buffer`
    /// itself when it already is in that format. Nil for a format `outputFormat` does not know.
    func plainCopy(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        let source = CVPixelBufferGetPixelFormatType(buffer)
        guard let format = Self.outputFormat(for: source) else { return nil }
        if format == source { return buffer }
        guard let destination = makeBuffer(width: CVPixelBufferGetWidth(buffer),
                                           height: CVPixelBufferGetHeight(buffer), format: format) else { return nil }
        CVBufferPropagateAttachments(buffer, destination)
        let image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        context.render(image, to: destination, bounds: image.extent, colorSpace: nil)
        return destination
    }

    /// A fresh copy of `buffer` in the plain format, at `width` × `height` (its own size when
    /// nil), that Metal can read. Not from this blender's pool, which holds one size: copies of
    /// two sizes are made in turn, so they come from the pools shared by size.
    func freshCopy(_ buffer: CVPixelBuffer, width: Int? = nil, height: Int? = nil, format: OSType? = nil) -> CVPixelBuffer? {
        guard let format = format ?? Self.outputFormat(for: CVPixelBufferGetPixelFormatType(buffer)) else { return nil }
        let sourceWidth = CVPixelBufferGetWidth(buffer), sourceHeight = CVPixelBufferGetHeight(buffer)
        let width = width ?? sourceWidth, height = height ?? sourceHeight
        guard let destination = SlowdownBufferPools.shared.buffer(width: width, height: height, format: format) else { return nil }
        CVBufferPropagateAttachments(buffer, destination)
        var image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        if width != sourceWidth || height != sourceHeight {
            image = image.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / CGFloat(sourceWidth),
                                                            y: CGFloat(height) / CGFloat(sourceHeight)))
        }
        context.render(image, to: destination, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: nil)
        return destination
    }

    /// A new IOSurface-backed buffer Metal can use.
    static func newBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ] as CFDictionary, &buffer)
        return buffer
    }

    /// An empty buffer of the size and format a cross-fade of `buffer` is written in.
    func emptyBuffer(like buffer: CVPixelBuffer) -> CVPixelBuffer? {
        guard let format = Self.outputFormat(for: CVPixelBufferGetPixelFormatType(buffer)),
              let destination = makeBuffer(width: CVPixelBufferGetWidth(buffer),
                                           height: CVPixelBufferGetHeight(buffer), format: format) else { return nil }
        CVBufferPropagateAttachments(buffer, destination)
        return destination
    }

    /// Lets go of the buffer pool once a landing is over. Buffers already handed out stay alive
    /// for as long as something shows them. The context stays warm for the next landing.
    func releaseResources() {
        pool = nil
        poolShape = nil
    }

    private func makeBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        if poolShape.map({ $0.width != width || $0.height != height || $0.format != format }) ?? true {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &created)
            pool = created
            poolShape = created == nil ? nil : (width, height, format)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        return buffer
    }
}

/// Makes the anchor pictures of a frame pair. A value of closures, so tests can stand in for
/// VideoToolbox.
struct SlowdownAnchorSource: Sendable {
    /// Gets ready for frames like `sample`; false when anchors are unavailable for this landing.
    var begin: @Sendable (_ sample: CVPixelBuffer) async -> Bool
    /// The pictures between `previous` and `next` at `phases` (each 0..<1) and the seconds the
    /// work itself took, not counting any wait for other displays' pairs; nil on failure.
    var make: @Sendable (_ previous: CVPixelBuffer, _ next: CVPixelBuffer, _ phases: [Double]) async -> (pictures: [CVPixelBuffer], seconds: Double)?
    var end: @Sendable () async -> Void
}

/// VideoToolbox frame-rate conversion (motion-compensated interpolation), used for the last
/// pairs of a landing only: three pictures of a 4K pair take about 0.1 s, far too slow for every
/// refresh but inside the fifth of a second a pair's frames arrive ahead of it.
///
/// One for the whole process (`shared`). Displays that each play a video of their own all land
/// at the same moment, so they share the one session and its memory, and their pairs are made
/// one at a time in the order they are asked for. Each display then has less time per pair,
/// which the landing allows for when it chooses how many pairs to ask for.
final class SlowdownAnchorMaker: @unchecked Sendable {

    static let shared = SlowdownAnchorMaker()

    private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

    /// The work waiting, one piece after another. Everything below it runs inside `serial`.
    private let tail = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private var processor: VTFrameProcessor?
    private var size: (width: Int, height: Int)?
    /// The plain pixel format of the frames the session was opened for.
    private var format: OSType?
    /// Landings (or pre-loads) that have begun and not ended.
    private var users = 0
    private let blender = SlowdownFrameBlender()

    var source: SlowdownAnchorSource {
        SlowdownAnchorSource(
            begin: { [self] sample in
                let boxed = Unchecked(value: sample)
                return await serial { await self.begin(sample: boxed.value) }
            },
            make: { [self] previous, next, phases in
                let first = Unchecked(value: previous), second = Unchecked(value: next)
                return await serial { Unchecked(value: await self.make(first.value, second.value, phases: phases)) }.value
            },
            end: { [self] in await serial { self.end() } })
    }

    /// Runs `work` after everything asked for before it, and returns its result.
    private func serial<Result: Sendable>(_ work: @escaping @Sendable () async -> Result) async -> Result {
        let task: Task<Result, Never> = tail.withLock { tail in
            let before = tail
            let task = Task(priority: .userInitiated) { () -> Result in
                await before?.value
                return await work()
            }
            tail = Task { _ = await task.value }
            return task
        }
        return await task.value
    }

    private func begin(sample: CVPixelBuffer) async -> Bool {
        let wanted = (CVPixelBufferGetWidth(sample), CVPixelBufferGetHeight(sample))
        if processor != nil, let size {
            // Ready already: pre-loaded, or another display is using it. A video of another
            // size cannot share the session; that display cross-fades to the end.
            guard size == wanted, format == SlowdownFrameBlender.outputFormat(for: CVPixelBufferGetPixelFormatType(sample)) else {
                debugLog("⚠️ [Slowdown] anchors unavailable: the session is in use for \(size.0)×\(size.1) frames, these are \(wanted.0)×\(wanted.1) or of another bit depth")
                return false
            }
            users += 1
            return true
        }
        guard open(for: sample) else { return false }
        users = 1
        // The first call is several times slower than the rest; spend it now, on one frame.
        _ = await make(sample, sample, phases: [0.5])
        return true
    }

    /// Opens a session for frames like `sample`.
    private func open(for sample: CVPixelBuffer) -> Bool {
        let wanted = (CVPixelBufferGetWidth(sample), CVPixelBufferGetHeight(sample))
        guard VTFrameRateConversionConfiguration.isSupported,
              SlowdownFrameBlender.outputFormat(for: CVPixelBufferGetPixelFormatType(sample)) != nil,
              let configuration = VTFrameRateConversionConfiguration(
                frameWidth: wanted.0, frameHeight: wanted.1,
                usePrecomputedFlow: false, qualityPrioritization: .normal,
                revision: VTFrameRateConversionConfiguration.defaultRevision) else {
            debugLog("⚠️ [Slowdown] anchors unavailable: VideoToolbox cannot interpolate \(wanted.0)×\(wanted.1) frames in this format")
            return false
        }
        let processor = VTFrameProcessor()
        do {
            try processor.startSession(configuration: configuration)
        } catch {
            debugLog("⚠️ [Slowdown] anchors unavailable: the session would not start (\(error.localizedDescription))")
            return false
        }
        self.processor = processor
        size = wanted
        format = SlowdownFrameBlender.outputFormat(for: CVPixelBufferGetPixelFormatType(sample))
        return true
    }

    private func make(_ previous: CVPixelBuffer, _ next: CVPixelBuffer, phases: [Double]) async -> (pictures: [CVPixelBuffer], seconds: Double)? {
        // The playlist moved on to a video of another size or bit depth since the session was
        // opened (the pre-load was for the one before). With no other display using it, the
        // session is opened again for these frames; this pair's pictures come late, the rest
        // in time.
        let wanted = (CVPixelBufferGetWidth(previous), CVPixelBufferGetHeight(previous))
        let plain = SlowdownFrameBlender.outputFormat(for: CVPixelBufferGetPixelFormatType(previous))
        if let size, self.processor != nil, size != wanted || format != plain {
            guard users <= 1 else { return nil }
            debugLog("  [Slowdown] anchors: session reopened for \(wanted.0)×\(wanted.1) frames (it was open for \(size.0)×\(size.1), or another bit depth)")
            self.processor?.endSession()
            self.processor = nil
            self.size = nil
            guard open(for: previous) else { return nil }
        }
        // The pair's own cost, which the next landing plans with: not the reopening.
        let started = CFAbsoluteTimeGetCurrent()
        // VideoToolbox takes the plain formats; the decoder's packed 10-bit one is copied first.
        guard let processor, !phases.isEmpty,
              let first = blender.plainCopy(previous), let second = blender.plainCopy(next) else { return nil }
        var destinations: [CVPixelBuffer] = []
        for _ in phases {
            guard let buffer = blender.emptyBuffer(like: first) else { return nil }
            destinations.append(buffer)
        }
        let scale: CMTimeScale = 90_000
        guard let source = VTFrameProcessorFrame(buffer: first, presentationTimeStamp: CMTime(value: 0, timescale: scale)),
              let following = VTFrameProcessorFrame(buffer: second, presentationTimeStamp: CMTime(value: 3000, timescale: scale)) else { return nil }
        let targets = zip(phases, destinations).compactMap { phase, buffer in
            VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: CMTime(value: CMTimeValue(phase * 3000), timescale: scale))
        }
        guard targets.count == phases.count,
              let parameters = VTFrameRateConversionParameters(
                sourceFrame: source, nextFrame: following, opticalFlow: nil,
                interpolationPhase: phases.map { Float($0) }, submissionMode: .random,
                destinationFrames: targets) else { return nil }
        do {
            // The waiting form of the call: without the type it resolves to a stream that is
            // never run.
            let _: any VTFrameProcessorParameters = try await processor.process(parameters: parameters)
        } catch {
            return nil
        }
        return (destinations, CFAbsoluteTimeGetCurrent() - started)
    }

    /// One user fewer; the session and its memory go when the last one ends.
    private func end() {
        guard users > 0 else { return }
        users -= 1
        guard users == 0 else { return }
        processor?.endSession()
        processor = nil
        size = nil
        format = nil
        blender.releaseResources()
    }
}

/// The motion between two neighbouring source frames, and the frames themselves in a form the
/// warp can read.
struct SlowdownMotion: @unchecked Sendable {
    /// The two frames, copied into the plain pixel format.
    let first: CVPixelBuffer
    let second: CVPixelBuffer
    /// VideoToolbox's motion maps: where each point of the first frame is in the second, and
    /// the reverse. Small (240 × 135 for a 1920-wide estimate), two half-floats a pixel.
    let forward: CVPixelBuffer
    let backward: CVPixelBuffer
}

/// Estimates the motion of a frame pair and warps pictures from it. A value of closures, so
/// tests can stand in for VideoToolbox and Metal.
struct SlowdownMotionSource: Sendable {
    /// Gets ready for frames like `sample`; false when the warp is unavailable.
    var begin: @Sendable (_ sample: CVPixelBuffer) async -> Bool
    /// The motion between `previous` and `next` and the seconds the work itself took; nil on
    /// failure.
    var estimate: @Sendable (_ previous: CVPixelBuffer, _ next: CVPixelBuffer) async -> (motion: SlowdownMotion, seconds: Double)?
    /// The picture `phase` (0...1) of the way through the pair. Called from the presenter's
    /// blend queue.
    var warp: @Sendable (_ motion: SlowdownMotion, _ phase: Double) -> CVPixelBuffer?
    var end: @Sendable () async -> Void
    /// An estimate made only to keep the session fast, nothing of it kept: the seconds it
    /// took, or nil on failure. Without one, `estimate` is used and its result dropped.
    var keepWarm: (@Sendable (_ previous: CVPixelBuffer, _ next: CVPixelBuffer) async -> Double?)?
}

/// The warp itself: a Metal compute shader that, for each plane of the picture, reads the first
/// frame a little back along the motion and the second a little forward, and mixes the two.
/// About 2 ms for a 4K picture on an M4 Pro. Any thread.
final class SlowdownWarper: @unchecked Sendable {

    private let pipeline: MTLComputePipelineState
    private let commands: MTLCommandQueue
    private let textures: CVMetalTextureCache
    /// Displays that each play a video of their own warp at the same moment, each from its
    /// presenter's queue, and the texture cache is not documented as safe to use from two
    /// threads at once. Wrapping a buffer is quick; the warp itself runs outside the lock.
    private let texturesLock = NSLock()
    /// When the last picture was warped (`CACurrentMediaTime`), 0 before the first.
    private let lastWarp = OSAllocatedUnfairLock(initialState: 0.0)

    /// Seconds since the last warp; smoothing warps a picture at nearly every refresh.
    var sinceLastWarp: Double {
        let last = lastWarp.withLock { $0 }
        return last == 0 ? .infinity : CACurrentMediaTime() - last
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Params { float t; float2 k; };
    kernel void warpPlane(texture2d<float, access::sample> first, texture2d<float, access::sample> second,
                          texture2d<float, access::sample> forward, texture2d<float, access::sample> backward,
                          texture2d<float, access::write> result, constant Params &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 uv = (float2(gid) + 0.5) / float2(result.get_width(), result.get_height());
        // The maps are in map pixels; k turns them into this plane's coordinates.
        float4 a = first.sample(s, uv - p.t * forward.sample(s, uv).rg * p.k);
        float4 b = second.sample(s, uv - (1.0 - p.t) * backward.sample(s, uv).rg * p.k);
        result.write(mix(a, b, p.t), gid);
    }
    """

    private struct Params {
        var t: Float
        var pad: Float = 0
        var k: SIMD2<Float>
    }

    /// Nil when Metal, or compiling the shader, is unavailable here.
    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil),
              let function = library.makeFunction(name: "warpPlane"),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let commands = device.makeCommandQueue() else { return nil }
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, [
            kCVMetalTextureCacheMaximumTextureAgeKey as String: Self.textureAge,
        ] as CFDictionary, device, nil, &cache)
        guard let cache else { return nil }
        self.pipeline = pipeline
        self.commands = commands
        textures = cache
    }

    /// How long the cache keeps a texture nobody uses, once flushed (`flush`). The default is
    /// a second, which at a picture a refresh is a hundred 4K pictures.
    static let textureAge = 0.05

    /// Lets the texture cache drop the textures no longer in use. The cache keeps every
    /// texture it wraps, and with it the picture's memory, until it is flushed: never flushed,
    /// it held about a hundred 4K pictures, 2.5 GB (the fork's installed extension, 2026-12-06,
    /// half an hour into a pause), and a picture it holds never goes back to its pool. Called
    /// after every warp that reached the GPU and when the work is over.
    func flush() {
        texturesLock.lock()
        CVMetalTextureCacheFlush(textures, 0)
        texturesLock.unlock()
    }

    /// The Metal formats of a plain biplanar frame's two planes; nil for anything else.
    static func planeFormats(for format: OSType) -> [MTLPixelFormat]? {
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return [.r8Unorm, .rg8Unorm]
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return [.r16Unorm, .rg16Unorm]
        default:
            return nil
        }
    }

    /// The picture `phase` of the way from the motion's first frame to its second.
    func warp(_ motion: SlowdownMotion, phase: Double) -> CVPixelBuffer? {
        lastWarp.withLock { $0 = CACurrentMediaTime() }
        let format = CVPixelBufferGetPixelFormatType(motion.first)
        guard format == CVPixelBufferGetPixelFormatType(motion.second),
              let planes = Self.planeFormats(for: format),
              let destination = SlowdownBufferPools.shared.buffer(width: CVPixelBufferGetWidth(motion.first),
                                                                  height: CVPixelBufferGetHeight(motion.first), format: format),
              let command = commands.makeCommandBuffer() else { return nil }
        CVBufferPropagateAttachments(motion.first, destination)
        // The wrappers must outlive the GPU's use of their textures.
        var held: [CVMetalTexture] = []
        func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> MTLTexture? {
            let planar = CVPixelBufferIsPlanar(buffer)
            let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer)
            let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
            var wrapped: CVMetalTexture?
            texturesLock.lock()
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textures, buffer, nil, format, width, height, plane, &wrapped)
            texturesLock.unlock()
            guard let wrapped, let texture = CVMetalTextureGetTexture(wrapped) else { return nil }
            held.append(wrapped)
            return texture
        }
        guard let forward = texture(motion.forward, plane: 0, format: .rg16Float),
              let backward = texture(motion.backward, plane: 0, format: .rg16Float) else { return nil }
        var params = Params(t: Float(min(max(phase, 0), 1)),
                            k: SIMD2(1 / Float(forward.width), 1 / Float(forward.height)))
        for (plane, planeFormat) in planes.enumerated() {
            guard let first = texture(motion.first, plane: plane, format: planeFormat),
                  let second = texture(motion.second, plane: plane, format: planeFormat),
                  let result = texture(destination, plane: plane, format: planeFormat),
                  let encoder = command.makeComputeCommandEncoder() else { return nil }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(first, index: 0)
            encoder.setTexture(second, index: 1)
            encoder.setTexture(forward, index: 2)
            encoder.setTexture(backward, index: 3)
            encoder.setTexture(result, index: 4)
            encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
            let width = pipeline.threadExecutionWidth, height = max(1, pipeline.maxTotalThreadsPerThreadgroup / width)
            encoder.dispatchThreadgroups(MTLSize(width: (result.width + width - 1) / width,
                                                 height: (result.height + height - 1) / height, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
            encoder.endEncoding()
        }
        // Nothing below reads `held`, so without this it may be let go before the GPU is done;
        // the cache used to keep the textures regardless, and is now flushed, by this warp
        // and by any other display's.
        let completed = withExtendedLifetime(held) { () -> Bool in
            command.commit()
            command.waitUntilCompleted()
            return command.status == .completed
        }
        held.removeAll()
        flush()
        return completed ? destination : nil
    }
}

/// Estimates motion with VideoToolbox's optical flow, at 1920 wide (half size for 4K): about
/// 15 ms a pair on an M4 Pro, and about 290 MB while the session is in use (it falls to about
/// 100 MB by itself after some seconds unused, and the next estimate then takes 0.4 s; the
/// fork's probe, 2026-12-06), against 0.1 s and 1.4 GB for the anchor pictures; both hold wired
/// memory outside the process too. One for the whole process (`shared`), shared by displays that
/// each play a video of their own, their pairs done one at a time in the order asked for.
final class SlowdownWarpMaker: @unchecked Sendable {

    static let shared = SlowdownWarpMaker()

    private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

    /// The work waiting, one piece after another. Everything below it runs inside `serial`,
    /// except `warper`, which is only read once set.
    private let tail = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private var processor: VTFrameProcessor?
    private var estimateSize: (width: Int, height: Int) = (0, 0)
    private var mapSize: (width: Int, height: Int) = (0, 0)
    /// The pixel format the session was opened with; estimates are made from frames in it.
    private var estimateFormat: OSType = 0
    private var users = 0
    private let blender = SlowdownFrameBlender()
    private let warper = OSAllocatedUnfairLock<SlowdownWarper?>(uncheckedState: nil)
    /// The last frame copied of each video being landed, and the copy the estimate was made
    /// from (the same one, or one scaled to the session's size), so the frame two pairs share
    /// is copied and scaled once. One entry a display: their pairs arrive in turn.
    private var lastCopies: [(source: CVPixelBuffer, copy: CVPixelBuffer, small: CVPixelBuffer)] = []
    /// More displays than this landing at once share the entries; the cost is a copy more.
    private static let copiesKept = 4
    /// Metal, or compiling the shader, turned out to be unavailable in this process. It will
    /// not become available, so it is not tried again at every landing.
    private var warperUnavailable = false

    var source: SlowdownMotionSource {
        SlowdownMotionSource(
            begin: { [self] sample in
                let boxed = Unchecked(value: sample)
                return await serial { await self.begin(sample: boxed.value) }
            },
            estimate: { [self] previous, next in
                let first = Unchecked(value: previous), second = Unchecked(value: next)
                return await serial { Unchecked(value: await self.estimate(first.value, second.value)) }.value
            },
            warp: { [self] motion, phase in
                warper.withLockUnchecked { $0 }?.warp(motion, phase: phase)
            },
            end: { [self] in await serial { self.end() } },
            keepWarm: { [self] previous, next in
                let first = Unchecked(value: previous), second = Unchecked(value: next)
                return await serial { await self.keepWarm(first.value, second.value) }
            })
    }

    /// An estimate nobody shows. The copies it made are let go at once: no pair follows it.
    private func keepWarm(_ previous: CVPixelBuffer, _ next: CVPixelBuffer) async -> Double? {
        guard processor != nil else { return nil }
        let seconds = await estimate(previous, next)?.seconds
        lastCopies.removeAll { $0.source === next }
        // Nothing follows for seconds: the copies' pools would hold their buffers until then.
        trim(afterKeepWarm: true)
        return seconds
    }

    /// How recent a warp means smoothing or a landing is running, on any display.
    static let warpingWithin = 1.0

    /// Whether a trim lets the buffer pools go. Not after a keep-warm estimate while a display
    /// is warping: its pictures come from those pools, and each drop would make it allocate
    /// its buffers anew. The pools then go at the next keep-warm, or when the session ends.
    static func trimDropsPools(afterKeepWarm: Bool, sinceLastWarp: Double) -> Bool {
        !(afterKeepWarm && sinceLastWarp < warpingWithin)
    }

    /// Lets go of what the work just done no longer needs: the buffer pools and the textures
    /// the warp's cache keeps.
    private func trim(afterKeepWarm: Bool = false) {
        let warper = warper.withLockUnchecked { $0 }
        if Self.trimDropsPools(afterKeepWarm: afterKeepWarm, sinceLastWarp: warper?.sinceLastWarp ?? .infinity) {
            SlowdownBufferPools.shared.drop()
        }
        warper?.flush()
    }

    private func serial<Result: Sendable>(_ work: @escaping @Sendable () async -> Result) async -> Result {
        let task: Task<Result, Never> = tail.withLock { tail in
            let before = tail
            let task = Task(priority: .userInitiated) { () -> Result in
                await before?.value
                return await work()
            }
            tail = Task { _ = await task.value }
            return task
        }
        return await task.value
    }

    private func begin(sample: CVPixelBuffer) async -> Bool {
        let wanted = (CVPixelBufferGetWidth(sample), CVPixelBufferGetHeight(sample))
        if processor != nil {
            // Ready already: pre-loaded, or another display is using it. Frames of any size
            // and format share it: each estimate is made from copies in the session's size
            // and format, and the motion maps are read by position.
            users += 1
            return true
        }
        guard VTOpticalFlowConfiguration.isSupported,
              let plain = SlowdownFrameBlender.outputFormat(for: CVPixelBufferGetPixelFormatType(sample)),
              SlowdownWarper.planeFormats(for: plain) != nil else {
            debugLog("⚠️ [Slowdown] warp unavailable: no optical flow here, or frames in a format it cannot read (\(String(format: "%08x", CVPixelBufferGetPixelFormatType(sample))))")
            return false
        }
        // 1920 wide, where the maps' units are known; a narrower video is estimated as it is.
        let scale = min(1, 1920 / Double(wanted.0))
        let estimate = (Int((Double(wanted.0) * scale / 2).rounded()) * 2, Int((Double(wanted.1) * scale / 2).rounded()) * 2)
        guard let configuration = VTOpticalFlowConfiguration(
            frameWidth: estimate.0, frameHeight: estimate.1, qualityPrioritization: .normal,
            revision: VTOpticalFlowConfiguration.defaultRevision) else {
            debugLog("⚠️ [Slowdown] warp unavailable: VideoToolbox refused a \(estimate.0)×\(estimate.1) motion estimate")
            return false
        }
        let attributes = configuration.destinationPixelBufferAttributes
        let map = (attributes[kCVPixelBufferWidthKey as String] as? Int ?? 0, attributes[kCVPixelBufferHeightKey as String] as? Int ?? 0)
        // The warp was calibrated with maps an eighth of the estimate's size, where a map's
        // values are in its own pixels. Any other arrangement is one it has not been shown.
        guard map.0 > 0, map.1 > 0, abs(map.0 * 8 - estimate.0) <= 8 else {
            debugLog("⚠️ [Slowdown] warp unavailable: a \(estimate.0)×\(estimate.1) estimate gives a \(map.0)×\(map.1) motion map, not one the warp knows the units of")
            return false
        }
        if warper.withLockUnchecked({ $0 }) == nil {
            guard !warperUnavailable else {
                debugLog("⚠️ [Slowdown] warp unavailable: Metal would not compile its shader earlier in this process")
                return false
            }
            guard let made = SlowdownWarper() else {
                warperUnavailable = true
                debugLog("⚠️ [Slowdown] warp unavailable: Metal would not compile its shader in this process; not trying again")
                return false
            }
            warper.withLockUnchecked { $0 = made }
        }
        let processor = VTFrameProcessor()
        do {
            try processor.startSession(configuration: configuration)
        } catch {
            debugLog("⚠️ [Slowdown] warp unavailable: the motion session would not start (\(error.localizedDescription))")
            return false
        }
        self.processor = processor
        estimateSize = estimate
        estimateFormat = plain
        mapSize = map
        users = 1
        // The first estimate and the first warp are slower than the rest; spend them now.
        if let warm = await self.estimate(sample, sample) {
            _ = warper.withLockUnchecked { $0 }?.warp(warm.motion, phase: 0.5)
        }
        lastCopies = []
        trim()
        return true
    }

    private func copy(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        lastCopies.first { $0.source === buffer }?.copy ?? blender.freshCopy(buffer)
    }

    private func estimate(_ previous: CVPixelBuffer, _ next: CVPixelBuffer) async -> (motion: SlowdownMotion, seconds: Double)? {
        let started = CFAbsoluteTimeGetCurrent()
        let shared = lastCopies.first { $0.source === previous }?.small
        guard let processor, let first = copy(previous), let second = copy(next) else { return nil }
        // The session was opened for one size and format, and the video may have changed
        // since (the playlist moved on, or another display shares the session): anything else
        // is estimated from a copy in the session's own.
        func fits(_ buffer: CVPixelBuffer) -> Bool {
            CVPixelBufferGetWidth(buffer) == estimateSize.width && CVPixelBufferGetHeight(buffer) == estimateSize.height
                && CVPixelBufferGetPixelFormatType(buffer) == estimateFormat
        }
        func sized(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
            fits(buffer) ? buffer : blender.freshCopy(buffer, width: estimateSize.width, height: estimateSize.height, format: estimateFormat)
        }
        guard let smallFirst = shared ?? sized(first), let smallSecond = sized(second) else { return nil }
        // This pair's second frame is the next pair's first; its own first is done with.
        lastCopies.removeAll { $0.source === previous || $0.source === next }
        lastCopies.append((next, second, smallSecond))
        if lastCopies.count > Self.copiesKept { lastCopies.removeFirst() }
        guard let forward = SlowdownFrameBlender.newBuffer(width: mapSize.width, height: mapSize.height, format: kCVPixelFormatType_TwoComponent16Half),
              let backward = SlowdownFrameBlender.newBuffer(width: mapSize.width, height: mapSize.height, format: kCVPixelFormatType_TwoComponent16Half),
              let flow = VTFrameProcessorOpticalFlow(forwardFlow: forward, backwardFlow: backward),
              let source = VTFrameProcessorFrame(buffer: smallFirst, presentationTimeStamp: CMTime(value: 0, timescale: 90_000)),
              let following = VTFrameProcessorFrame(buffer: smallSecond, presentationTimeStamp: CMTime(value: 3000, timescale: 90_000)),
              let parameters = VTOpticalFlowParameters(sourceFrame: source, nextFrame: following, submissionMode: .random,
                                                       destinationOpticalFlow: flow) else { return nil }
        do {
            // The waiting form of the call, as in the anchor maker.
            let _: any VTFrameProcessorParameters = try await processor.process(parameters: parameters)
        } catch {
            return nil
        }
        return (SlowdownMotion(first: first, second: second, forward: forward, backward: backward),
                CFAbsoluteTimeGetCurrent() - started)
    }

    private func end() {
        guard users > 0 else { return }
        users -= 1
        guard users == 0 else { return }
        processor?.endSession()
        processor = nil
        lastCopies = []
        blender.releaseResources()
        trim()
        // The last pictures were in use a moment ago, and the cache keeps a texture for
        // `textureAge` after its last use: once more when they are done with.
        let warper = warper.withLockUnchecked { $0 }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { warper?.flush() }
    }
}

/// Answers "what should be on screen now" during a landing. The on-screen presenter asks at every
/// display refresh, from the main thread, so the answer must be immediate: the cross-fade for
/// the clock's position is made on a queue of its own and shown from the next refresh on, one
/// refresh behind at most. Any thread.
///
/// A cross-fade of two frames shows doubled edges where the picture moved between them. So the
/// renderer offers each pair as soon as its frames are fed (`offer`), and help for it is made in
/// the background: by default the motion between the two frames, from which every picture of
/// the pair is warped; or, as the older way, a few VideoToolbox anchor pictures for the last
/// pairs, cross-faded between. A pair whose help is late, or cannot be made, is cross-faded.
final class SlowdownLandingPresenter: @unchecked Sendable {

    /// One source frame as the presenter knows it: its time on the timebase and its picture.
    struct Frame {
        let time: Double
        let buffer: CVPixelBuffer
    }

    struct Stats: Equatable {
        /// Cross-fades made.
        var blended = 0
        /// Refreshes where a cross-fade was due but the next source frame had not been fed.
        var missingNext = 0
        /// Longest single cross-fade, and all of them together, seconds.
        var slowest = 0.0
        var total = 0.0
        var average: Double { blended > 0 ? total / Double(blended) : 0 }
        /// Refreshes asked for during the landing, counted once however many windows ask.
        var asked = 0
        /// Pairs offered for anchors, pairs whose anchors were made, and the slowest of them.
        var anchorsWanted = 0
        var anchorsMade = 0
        var slowestAnchors = 0.0
        /// Their time, scaled to a pair of up to four pictures (`anchorCostFactor`), and the
        /// pictures made in all.
        var anchorsTotal = 0.0
        var averageAnchors: Double { anchorsMade > 0 ? anchorsTotal / Double(anchorsMade) : 0 }
        var anchorPictures = 0
        /// Pictures of an anchor pair shown before its anchors were ready, each counted once.
        var beforeAnchors = 0
        /// The warp: pairs offered, pairs whose motion was estimated, the estimates' time in
        /// all and the slowest, pictures warped, and pictures of a pair shown before its
        /// motion was ready, each counted once.
        var motionWanted = 0
        var motionMade = 0
        var motionTotal = 0.0
        var slowestMotion = 0.0
        var averageMotion: Double { motionMade > 0 ? motionTotal / Double(motionMade) : 0 }
        var warped = 0
        var beforeMotion = 0
        /// The landing asked for help and its maker could not start or failed part-way: the
        /// pairs after that were cross-faded. The makers log why.
        var helpFailed = false
        /// A cruise's pairs whose help could not be made; each is cross-faded and the next tried.
        var helpFailures = 0
    }

    private struct Key: Equatable {
        let pair: Double
        let steps: Int
        let index: Int
        /// 0 a cross-fade of the pair's frames, 1 between anchors, 2 warped.
        let mode: Int
    }

    private struct LateKey: Hashable {
        let pair: Double
        let index: Int
    }

    private struct State {
        var landing: SlowdownCrossfade.Landing?
        /// Continuous smoothing, open while the video plays (`beginCruise`). A landing that
        /// begins meanwhile takes over until it ends; both use the same makers and pictures.
        var cruise: SlowdownCrossfade.Cruise?
        /// What the cruise has made since `takeCruiseStats`. A landing counts in `stats`.
        var cruiseStats = Stats()
        /// The counts of whichever is answering asks now.
        var activeStats: Stats {
            get { landing != nil ? stats : cruiseStats }
            set { if landing != nil { stats = newValue } else { cruiseStats = newValue } }
        }
        var generation = 0
        var frameDuration = 0.0
        var refresh = 60.0
        var cuts: [Double] = []
        var shown: (key: Key, buffer: CVPixelBuffer)?
        /// A cruise's last few pictures, newest last. It makes each a refresh ahead of the
        /// clock, so the one to show is picked by position, not by being the latest.
        var made: [(key: Key, buffer: CVPixelBuffer)] = []
        var pending: Key?
        var failed = false
        /// Pictures in a row that could not be made (`failed` after one in a landing, after
        /// a run of them in a cruise).
        var failuresInARow = 0
        var stats = Stats()
        var lastAsked = 0.0
        /// When the landing began (`CACurrentMediaTime`), and how long after that late pictures
        /// are not counted (`SlowdownCrossfade.startUpGrace`).
        var beganAt = 0.0
        var startUpGrace = 0.0
        /// Whether the ask being answered is the first of its refresh. Several windows showing
        /// one video each ask on every refresh; the landing's counts are per refresh.
        var freshAsk = true
        /// Pairs offered, by the time of their first frame, and the anchors that are ready.
        var offered: Set<Double> = []
        var anchors: [Double: [CVPixelBuffer]] = [:]
        var motion: [Double: SlowdownMotion] = [:]
        var helpOff = false
        /// The maker (anchors, or the warp's when `preparedWarp`) has been asked to get ready
        /// and not yet told to let go, and whether it has answered that it is.
        var prepared = false
        var preparedWarp = false
        var ready = false
        /// The maker whose `begin` returned true and has not been ended (true: the warp's).
        /// Read and written only by the chain's pieces of work, so an end always follows the
        /// begin it answers, and a begin that failed is never answered with an end: the makers
        /// are shared, and an end too many would close a session another display is using.
        var begun: Bool?
        /// Whether the maker was ready when this landing began. One that had to be got ready
        /// during the landing shows its first pairs late whatever the Mac's speed.
        var readyAtStart = false
        /// How long the process had been running when this landing began, in seconds.
        var processAge = Double.infinity
        /// Whether this landing is the first one in the process, or this presenter's first.
        /// Displays also pause one at a time (a window covering one of them), so a display's
        /// first landing may come long after the process's, and each presenter sets up its
        /// own blender at its first. An exemption too many costs one landing's lesson.
        var firstInProcess = false
        var landingsBegun = 0
        /// A keep-warm estimate is waiting or running, and what those since the last
        /// `takeWarmStats` took.
        var warming = false
        var warmCount = 0
        var warmSlowest = 0.0
        /// What warped landings have taught: seconds a motion estimate takes here, the level to
        /// stay at or above because estimates came late, and the landings in a row with none.
        var estimateCost: Double?
        /// The last few estimates' and anchor pairs' times, whoever asked (a cruise, a
        /// keep-warm estimate): `estimateCost` and `pairCost` are their middle values.
        var estimateSamples = SlowdownCrossfade.CostSamples()
        var pairSamples = SlowdownCrossfade.CostSamples()
        var warpLevel = 0
        var cleanWarpLandings = 0
        /// Positions already counted as shown before their pair's help was ready. Each is
        /// counted once, however many windows ask for it on the same refresh.
        var lateSeen: Set<LateKey> = []
        /// What the landings so far have taught: seconds a pair's anchors take here (nil until
        /// one has been made), how many pairs to hold back because anchors came late, and the
        /// landings in a row that had none late.
        var pairCost: Double?
        var heldBack = 0
        var cleanLandings = 0
        /// The anchor work, one piece after another.
        var chain: Task<Void, Never>?
    }

    private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let queue = DispatchQueue(label: "slowdown-crossfade-blend", qos: .userInteractive)
    /// Blend-queue only.
    private var blender: SlowdownFrameBlender?
    private let anchorSource: SlowdownAnchorSource?
    private let motionSource: SlowdownMotionSource?

    /// `motion` estimates and warps; `anchors` makes the tail's anchor pictures. Without the one
    /// a landing asks for, it cross-fades.
    init(anchors: SlowdownAnchorSource? = nil, motion: SlowdownMotionSource? = nil) {
        anchorSource = anchors
        motionSource = motion
    }

    private func beginMaker(warp: Bool, _ sample: CVPixelBuffer) async -> Bool {
        if warp { return await motionSource?.begin(sample) ?? false }
        return await anchorSource?.begin(sample) ?? false
    }

    private func endMaker(warp: Bool) async {
        if warp { await motionSource?.end() } else { await anchorSource?.end() }
    }

    /// When the presenter last asked for a frame (`CACurrentMediaTime`-style seconds), landing
    /// or not; 0 if never. A landing is only worth starting while something is asking.
    var lastAsked: Double { state.withLockUnchecked { $0.lastAsked } }

    /// A cross-fade could not be made during this landing; nothing more is blended in it.
    var hasFailed: Bool { state.withLockUnchecked { $0.failed } }

    /// Whether the anchor maker is ready now (pre-loaded), so a landing need not wait for it.
    var anchorsReady: Bool { state.withLockUnchecked { $0.prepared && $0.ready && !$0.preparedWarp } }

    /// The same for the warp's motion maker.
    var warpReady: Bool { state.withLockUnchecked { $0.prepared && $0.ready && $0.preparedWarp } }

    /// What earlier warped landings measured: how long a motion estimate takes on this Mac
    /// (nil before the first), and the level not to go below because estimates arrived late.
    var warpExperience: (estimateCost: Double?, level: Int) {
        state.withLockUnchecked { ($0.estimateCost, $0.warpLevel) }
    }

    /// What earlier landings measured: how long a pair's anchors take on this Mac (nil before
    /// the first), and how many pairs to hold back because anchors arrived late.
    var anchorExperience: (pairCost: Double?, heldBack: Int) {
        state.withLockUnchecked { ($0.pairCost, $0.heldBack) }
    }

    /// Pictures of pairs shown before their help (motion, or anchors) was ready that a landing
    /// may have before the next one asks for less. A stray picture or two is not worth it.
    static let latePicturesAllowed = 4
    /// Landings in a row with none late before a held-back pair is tried again.
    static let cleanLandingsToRecover = 3

    /// Starts a landing. `sample` is any frame of the video, for sizing the anchor maker.
    func begin(_ landing: SlowdownCrossfade.Landing, frameDuration: Double, refresh: Double, cuts: [Double],
               sample: CVPixelBuffer? = nil, startUpGrace: Double = 0, processAge: Double = .infinity,
               firstInProcess: Bool = false) {
        let now = CACurrentMediaTime()
        let generation = state.withLockUnchecked { state -> Int in
            state.generation += 1
            state.beganAt = now
            state.startUpGrace = startUpGrace
            state.landing = landing
            state.frameDuration = frameDuration
            state.refresh = refresh
            state.cuts = cuts
            state.shown = nil
            state.made = []
            state.pending = nil
            state.failed = false
            state.failuresInARow = 0
            state.stats = Stats()
            state.offered = []
            state.anchors = [:]
            state.motion = [:]
            state.lateSeen = []
            return state.generation
        }
        // Core Image's set-up, before the first cross-fade is due.
        queue.async { [self] in
            if blender == nil { blender = SlowdownFrameBlender() }
        }
        let warp = landing.warpFromSeconds != nil
        let wanted = warp ? motionSource != nil : (landing.anchorPairs > 0 && anchorSource != nil)
        guard wanted, let sample else {
            state.withLockUnchecked { $0.helpOff = true }
            return
        }
        // The makers count their users, so each is asked once per stretch: not again here
        // when it was pre-loaded. One pre-loaded for the other method is let go first.
        state.withLockUnchecked { state in
            state.readyAtStart = state.prepared && state.ready && state.preparedWarp == warp
            state.processAge = processAge
            state.firstInProcess = firstInProcess || state.landingsBegun == 0
            state.landingsBegun += 1
            state.prepared = true
            state.preparedWarp = warp
            state.helpOff = false
        }
        chainBegin(warp: warp, sample: sample, generation: generation)
    }

    /// Gets the maker for `warp` ready, after the work already waiting: nothing to do when it
    /// has begun; one begun for the other method is ended first. A landing whose maker cannot
    /// begin (`generation`) goes without help.
    private func chainBegin(warp: Bool, sample: CVPixelBuffer, generation: Int? = nil) {
        let boxed = Unchecked(value: sample)
        chain { [self] in
            let begun = state.withLockUnchecked { $0.begun }
            var ready = begun == warp
            if !ready {
                if let begun {
                    await endMaker(warp: begun)
                    state.withLockUnchecked { $0.begun = nil }
                }
                ready = await beginMaker(warp: warp, boxed.value)
                if ready { state.withLockUnchecked { $0.begun = warp } }
            }
            state.withLockUnchecked { state in
                if state.prepared, state.preparedWarp == warp { state.ready = ready }
                if !ready, let generation, state.generation == generation {
                    state.helpOff = true
                    state.activeStats.helpFailed = true
                }
            }
        }
    }

    /// Ends whichever maker has begun, after the work already waiting.
    private func chainEnd() {
        chain { [self] in
            guard let begun = state.withLockUnchecked({ state -> Bool? in
                defer { state.begun = nil }
                return state.begun
            }) else { return }
            await endMaker(warp: begun)
        }
    }

    /// The landing's stop moved (`Landing.retargeted`), or a new pass or clip boundary appeared.
    func update(_ landing: SlowdownCrossfade.Landing, cuts: [Double]) {
        state.withLockUnchecked {
            guard $0.landing != nil else { return }
            $0.landing = landing
            $0.cuts = cuts
        }
    }

    /// Ends the landing and returns what it measured. A landing that ran to its stop
    /// (`landed`) also teaches the next one: what a pair's anchors cost here, and whether to
    /// use a pair fewer because some came late, or one more again after a few clean landings.
    @discardableResult
    func end(landed: Bool = true) -> Stats {
        let (stats, hadMaker, cruising) = state.withLockUnchecked { state -> (Stats, Bool, Bool) in
            // A cruise goes on after the landing with the same maker: it is not let go here,
            // unless the landing asked for the other one, which the cruise cannot use.
            let keeps = state.cruise.map { $0.help != .crossfade && ($0.help == .warp) == state.preparedWarp } ?? false
            let active = state.prepared && !keeps
            if !keeps {
                state.prepared = false
                state.ready = false
            }
            if landed, let landing = state.landing, landing.warpFromSeconds != nil, !state.helpOff {
                // The warp: remember what an estimate costs, go a level up when pairs were
                // shown before their motion was ready, and back down after a few clean landings.
                // A landing's average includes its first, cold estimate: a first guess only,
                // for a Mac no cruise has measured.
                if state.stats.motionMade > 0, state.estimateSamples.samples.isEmpty {
                    state.estimateCost = state.stats.averageMotion
                }
                if !SlowdownCrossfade.landingTeaches(readyAtStart: state.readyAtStart, processAge: state.processAge,
                                                     firstInProcess: state.firstInProcess) {
                    // Got ready during the landing, the process had only just started, or
                    // it is the process's first: its late pairs say nothing about this Mac.
                } else if state.stats.beforeMotion > Self.latePicturesAllowed {
                    state.warpLevel = min(state.warpLevel + 1, SlowdownCrossfade.warpLevelSeconds.count - 1)
                    state.cleanWarpLandings = 0
                } else {
                    state.cleanWarpLandings += 1
                    if state.cleanWarpLandings >= Self.cleanLandingsToRecover, state.warpLevel > 0 {
                        state.warpLevel -= 1
                        state.cleanWarpLandings = 0
                    }
                }
            } else if landed, state.landing != nil, state.stats.anchorsWanted > 0, !state.helpOff {
                if state.stats.anchorsMade > 0, state.pairSamples.samples.isEmpty {
                    state.pairCost = state.stats.averageAnchors
                }
                if state.stats.beforeAnchors > Self.latePicturesAllowed || state.stats.anchorsMade < state.stats.anchorsWanted {
                    state.heldBack += 1
                    state.cleanLandings = 0
                } else {
                    state.cleanLandings += 1
                    if state.cleanLandings >= Self.cleanLandingsToRecover, state.heldBack > 0 {
                        state.heldBack -= 1
                        state.cleanLandings = 0
                    }
                }
            } else if landed, state.landing != nil, state.heldBack > 0 {
                // Every pair was held back, so nothing could come late: these landings count
                // towards trying a pair again.
                state.cleanLandings += 1
                if state.cleanLandings >= Self.cleanLandingsToRecover {
                    state.heldBack -= 1
                    state.cleanLandings = 0
                }
            }
            state.landing = nil
            state.generation += 1
            state.shown = nil
            state.made = []
            state.pending = nil
            state.anchors = [:]
            state.motion = [:]
            state.offered = []
            // A landing that went without help says nothing about the cruise that goes on.
            if state.cruise != nil { state.helpOff = false }
            return (state.stats, active, state.cruise != nil)
        }
        if !cruising { queue.async { [self] in blender?.releaseResources() } }
        if hadMaker { chainEnd() }
        return stats
    }

    /// Gets the anchor maker ready ahead of a landing, for frames like `sample`: its set-up
    /// takes a third of a landing, so started with the landing the first tail pairs go
    /// without anchors. It stays ready, holding its memory, until the next landing ends or
    /// `releaseMaker` is called.
    func prepareAnchors(sample: CVPixelBuffer) {
        prepare(sample: sample, warp: false)
    }

    /// The same for the warp: opens the motion session and compiles the shader ahead of a
    /// landing (about a third of a second the first time).
    func prepareWarp(sample: CVPixelBuffer) {
        prepare(sample: sample, warp: true)
    }

    private func prepare(sample: CVPixelBuffer, warp: Bool) {
        guard warp ? motionSource != nil : anchorSource != nil,
              state.withLockUnchecked({ state -> Bool in
                  guard !state.prepared else { return false }
                  state.prepared = true
                  state.preparedWarp = warp
                  return true
              }) else { return }
        // Let go meanwhile: the release's own piece of work follows this one and ends it.
        chainBegin(warp: warp, sample: sample)
    }

    /// Has the pre-loaded warp make an estimate of `previous` and `next` that nobody shows,
    /// so the motion session is still fast when a landing starts (`Preload.keepWarmDue`).
    /// Nothing when the warp is not ready, a landing is running, or one is still waiting.
    func keepWarm(previous: CVPixelBuffer, next: CVPixelBuffer) {
        guard let motionSource, state.withLockUnchecked({ state -> Bool in
            guard state.prepared, state.ready, state.preparedWarp, state.landing == nil, !state.warming else { return false }
            state.warming = true
            return true
        }) else { return }
        let first = Unchecked(value: previous), second = Unchecked(value: next)
        chain { [self] in
            // A landing began, or the maker was let go, while this waited its turn.
            let wanted = state.withLockUnchecked { $0.prepared && $0.preparedWarp && $0.landing == nil && $0.begun == true }
            var took: Double?
            if wanted {
                if let keepWarm = motionSource.keepWarm {
                    took = await keepWarm(first.value, second.value)
                } else {
                    took = await motionSource.estimate(first.value, second.value)?.seconds
                }
            }
            state.withLockUnchecked { state in
                state.warming = false
                guard let took else { return }
                state.warmCount += 1
                state.warmSlowest = max(state.warmSlowest, took)
                // Seconds apart, these find the session cold: they keep it from going colder,
                // and count as a cost only if one happens to follow other work closely.
                state.estimateSamples.noteWork(seconds: took, endedAt: CACurrentMediaTime())
                if let typical = state.estimateSamples.typical { state.estimateCost = typical }
            }
        }
    }

    /// The keep-warm estimates made since this was last asked, for the log.
    func takeWarmStats() -> (count: Int, slowest: Double) {
        state.withLockUnchecked { state in
            defer { state.warmCount = 0; state.warmSlowest = 0 }
            return (state.warmCount, state.warmSlowest)
        }
    }

    /// Lets the pre-loaded maker go when no landing will use it (playback paused another way).
    func releaseMaker() {
        guard state.withLockUnchecked({ state -> Bool in
            // A cruise is using it: `endCruise` lets it go.
            guard state.cruise == nil || state.cruise?.help == .crossfade else { return false }
            guard state.prepared, state.landing == nil else { return false }
            state.prepared = false
            state.ready = false
            return true
        }) else { return }
        chainEnd()
    }

    // MARK: Cruise (continuous smoothing)

    /// Whether a cruise is open.
    var isCruising: Bool { state.withLockUnchecked { $0.cruise != nil } }

    /// Opens a cruise, or changes the one that is open (another method, the battery). From
    /// then on every ask is answered with an in-between picture where the clock's rate
    /// leaves a gap, until `endCruise`. `sample` is any frame of the video, for the maker.
    func beginCruise(_ cruise: SlowdownCrossfade.Cruise, frameDuration: Double, refresh: Double,
                     cuts: [Double], sample: CVPixelBuffer) {
        enum Maker { case keep, begin(warp: Bool), end }
        let now = CACurrentMediaTime()
        let maker = state.withLockUnchecked { state -> Maker in
            let fresh = state.cruise == nil
            state.cruise = cruise
            state.frameDuration = frameDuration
            state.refresh = refresh
            state.cuts = cuts
            // A landing in progress owns the pictures and the maker until it ends.
            guard state.landing == nil else { return .keep }
            state.failed = false
            state.failuresInARow = 0
            state.helpOff = false
            if fresh {
                state.generation += 1
                state.beganAt = now
                state.startUpGrace = 0.5
                state.shown = nil
                state.made = []
            state.made = []
                state.pending = nil
                state.offered = []
                state.anchors = [:]
                state.motion = [:]
                state.lateSeen = []
                state.cruiseStats = Stats()
            }
            guard cruise.help != .crossfade else {
                guard state.prepared else { return .keep }
                state.prepared = false
                state.ready = false
                return .end
            }
            let warp = cruise.help == .warp
            guard warp ? motionSource != nil : anchorSource != nil else { return .keep }
            if state.prepared, state.preparedWarp == warp { return .keep }
            state.prepared = true
            state.preparedWarp = warp
            state.ready = false
            return .begin(warp: warp)
        }
        queue.async { [self] in
            if blender == nil { blender = SlowdownFrameBlender() }
        }
        switch maker {
        case .keep: break
        case .begin(let warp): chainBegin(warp: warp, sample: sample)
        case .end: chainEnd()
        }
    }

    /// A new pass or clip boundary appeared, or the display's refresh changed, during a cruise.
    func updateCruise(cuts: [Double], refresh: Double) {
        state.withLockUnchecked {
            guard $0.cruise != nil else { return }
            $0.cuts = cuts
            $0.refresh = refresh
        }
    }

    /// Closes the cruise: asks are answered with the video's own frames again, and the maker
    /// and its memory go, unless a landing is running, whose end lets them go.
    func endCruise() {
        let (ended, release) = state.withLockUnchecked { state -> (Bool, Bool) in
            guard state.cruise != nil else { return (false, false) }
            state.cruise = nil
            guard state.landing == nil else { return (false, false) }
            state.generation += 1
            state.shown = nil
            state.made = []
            state.pending = nil
            state.anchors = [:]
            state.motion = [:]
            state.offered = []
            state.lateSeen = []
            let had = state.prepared
            state.prepared = false
            state.ready = false
            return (true, had)
        }
        if ended { queue.async { [self] in blender?.releaseResources() } }
        if release { chainEnd() }
    }

    /// The timeline restarted (a skip, a rebuilt reader): frame times begin again, so nothing
    /// made for the old ones may be shown for the new.
    func flush() {
        state.withLockUnchecked { state in
            state.generation += 1
            state.shown = nil
            state.made = []
            state.pending = nil
            state.anchors = [:]
            state.motion = [:]
            state.offered = []
            state.lateSeen = []
        }
    }

    /// What the cruise has made since this was last asked, for the log.
    func takeCruiseStats() -> Stats {
        state.withLockUnchecked { state in
            defer { state.cruiseStats = Stats() }
            return state.cruiseStats
        }
    }

    /// Notes that the presenter asked for a frame at `time`; true while a landing is running
    /// or a cruise is open.
    func noteAsked(at time: Double) -> Bool {
        state.withLockUnchecked {
            // Nine tenths of a refresh since the last ask that counted: another window's ask
            // falls inside that wherever its display's refresh sits against the first's.
            $0.freshAsk = time - $0.lastAsked >= 0.9 / max($0.refresh, 1)
            if $0.freshAsk { $0.lastAsked = time }
            return $0.landing != nil || $0.cruise != nil
        }
    }

    /// A pair of source frames has been fed, in order. If it is one of the landing's last
    /// pairs, its anchor pictures are made in the background; anything else is ignored.
    /// `rate` is the clock's rate now, which a cruise goes by (a landing knows its own).
    func offer(previous: Frame, next: Frame, rate: Double? = nil) {
        if offerForWarp(previous: previous, next: next, rate: rate) { return }
        guard let anchorSource else { return }
        let request = state.withLockUnchecked { state -> (generation: Int, phases: [Double])? in
            guard !state.helpOff, !state.offered.contains(previous.time) else { return nil }
            let count: Int
            if let landing = state.landing {
                guard landing.wantsAnchors(previous: previous.time, next: next.time,
                                           frameDuration: state.frameDuration, cuts: state.cuts) else { return nil }
                // More pictures for a pair that stays on screen longer.
                count = landing.anchorCount(previous: previous.time, frameDuration: state.frameDuration)
            } else if let cruise = state.cruise, let rate, cruise.help == .anchors, state.ready,
                      cruise.wantsHelp(previous: previous.time, next: next.time, frameDuration: state.frameDuration,
                                       cuts: state.cuts, rate: rate) {
                count = SlowdownCrossfade.Cruise.anchorCount(
                    secondsOnScreen: SlowdownCrossfade.Cruise.secondsOnScreen(gap: next.time - previous.time, rate: rate))
            } else {
                return nil
            }
            state.offered.insert(previous.time)
            state.activeStats.anchorsWanted += 1
            return (state.generation, SlowdownCrossfade.anchorPhases(count: count))
        }
        guard let request else { return }
        let generation = request.generation, phases = request.phases
        let first = Unchecked(value: previous.buffer), second = Unchecked(value: next.buffer)
        let pair = previous.time
        chain { [self] in
            // The landing ended, or anchors were switched off, while this waited its turn.
            guard state.withLockUnchecked({ $0.generation == generation && !$0.helpOff }) else { return }
            let made = await anchorSource.make(first.value, second.value, phases)
            let boxed = Unchecked(value: made)
            // Logged here, not under the lock the on-screen presenter takes at every refresh.
            let landing = state.withLockUnchecked { $0.landing != nil }
            if landing, made?.pictures.count != phases.count { debugLog("⚠️ [Slowdown] anchors stopped for this landing: a pair's pictures could not be made") }
            state.withLockUnchecked { state in
                guard state.generation == generation else { return }
                guard let result = boxed.value, result.pictures.count == phases.count, !phases.isEmpty else {
                    // A landing goes without from here; a cruise cross-fades this pair and
                    // tries the next.
                    if state.landing != nil {
                        state.helpOff = true
                        state.activeStats.helpFailed = true
                    } else {
                        state.cruiseStats.helpFailures += 1
                    }
                    return
                }
                let made = result.pictures, took = result.seconds
                if state.landing == nil {
                    let cost = took / SlowdownCrossfade.anchorCostFactor(count: phases.count)
                    state.pairSamples.noteWork(seconds: cost, endedAt: CACurrentMediaTime())
                    if let typical = state.pairSamples.typical { state.pairCost = typical }
                }
                state.anchors[pair] = [first.value] + made + [second.value]
                state.activeStats.anchorsMade += 1
                state.activeStats.slowestAnchors = max(state.activeStats.slowestAnchors, took)
                state.activeStats.anchorsTotal += took / SlowdownCrossfade.anchorCostFactor(count: phases.count)
                state.activeStats.anchorPictures += phases.count
            }
        }
    }

    /// The warp's side of `offer`: true when this landing warps, whether or not the pair is one
    /// it wants.
    private func offerForWarp(previous: Frame, next: Frame, rate: Double?) -> Bool {
        let (warps, generation) = state.withLockUnchecked { state -> (Bool, Int?) in
            if let landing = state.landing {
                guard landing.warpFromSeconds != nil else { return (false, nil) }
                guard !state.helpOff, !state.offered.contains(previous.time),
                      landing.wantsWarp(previous: previous.time, next: next.time,
                                        frameDuration: state.frameDuration, cuts: state.cuts) else { return (true, nil) }
            } else if let cruise = state.cruise {
                guard cruise.help == .warp else { return (false, nil) }
                // Not before the session is open: an estimate asked of it would only fail.
                guard let rate, state.ready, !state.helpOff, !state.offered.contains(previous.time),
                      cruise.wantsHelp(previous: previous.time, next: next.time, frameDuration: state.frameDuration,
                                       cuts: state.cuts, rate: rate) else { return (true, nil) }
            } else {
                return (false, nil)
            }
            state.offered.insert(previous.time)
            state.activeStats.motionWanted += 1
            return (true, state.generation)
        }
        guard warps, let generation, let motionSource else { return warps }
        let first = Unchecked(value: previous.buffer), second = Unchecked(value: next.buffer)
        let pair = previous.time
        chain { [self] in
            guard state.withLockUnchecked({ $0.generation == generation && !$0.helpOff }) else { return }
            let made = await motionSource.estimate(first.value, second.value)
            // Logged here, not under the lock the on-screen presenter takes at every refresh.
            let landing = state.withLockUnchecked { $0.landing != nil }
            if landing, made == nil { debugLog("⚠️ [Slowdown] warp stopped for this landing: a motion estimate failed") }
            state.withLockUnchecked { state in
                guard state.generation == generation else { return }
                guard let made else {
                    if state.landing != nil {
                        state.helpOff = true
                        state.activeStats.helpFailed = true
                    } else {
                        state.cruiseStats.helpFailures += 1
                    }
                    return
                }
                // A cruise's estimates say what one costs here, for its own threshold and
                // for the next landing's level.
                if state.landing == nil {
                    state.estimateSamples.noteWork(seconds: made.seconds, endedAt: CACurrentMediaTime())
                    if let typical = state.estimateSamples.typical { state.estimateCost = typical }
                }
                state.motion[pair] = made.motion
                state.activeStats.motionMade += 1
                state.activeStats.motionTotal += made.seconds
                state.activeStats.slowestMotion = max(state.activeStats.slowestMotion, made.seconds)
            }
        }
        return true
    }

    /// Adds a piece of the makers' work after the ones already waiting.
    private func chain(_ work: @escaping @Sendable () async -> Void) {
        state.withLockUnchecked { state in
            let before = state.chain
            state.chain = Task(priority: .userInitiated) {
                await before?.value
                await work()
            }
        }
    }

    /// The picture for this refresh, or nil to show `current` as it is. `current` is the source
    /// frame on screen, `next` the one after it, `clock` the timebase time.
    /// One answer to an ask: the picture to show now (`shown`, nil for the frame as it is),
    /// and the picture to make in the background when `start` is set.
    private struct Job {
        let key: Key
        let shown: CVPixelBuffer?
        let start: Bool
        let first: CVPixelBuffer
        let second: CVPixelBuffer
        let phase: Double
        var motion: SlowdownMotion?
        /// A cruise's picture, kept among `made`; a landing's replaces `shown`.
        var ahead = false
    }

    /// A cruise's answer. A landing shows each picture a refresh after asking for it, which
    /// nobody sees while the clock slows to a stop. Played steadily that lag shows at every
    /// change of pair: the new pair's frame is shown at once, then again while its first
    /// picture is made, and the old pair's last picture is never shown: a repeat and a
    /// double step for every source frame. So a cruise makes the picture for where the clock
    /// will be at the next refresh, into the next pair when that is where it will be
    /// (`following` is the frame after `next`), and shows the made picture nearest the clock.
    private static func cruiseJob(_ state: inout State, cruise: SlowdownCrossfade.Cruise, current: Frame, next: Frame?,
                                  following: Frame?, clock: Double, rate: Double) -> Job? {
        struct Spec {
            let key: Key
            let first: CVPixelBuffer
            let second: CVPixelBuffer
            let phase: Double
            var motion: SlowdownMotion?
            /// A picture that exists already for this position (the frame itself, an anchor).
            var exact: CVPixelBuffer?
        }
        let frameDuration = state.frameDuration, cuts = state.cuts, refresh = state.refresh
        let motions = state.motion, anchors = state.anchors
        func spec(_ a: Frame, _ b: Frame, at time: Double) -> Spec? {
            // Two frames of different videos cannot be mixed, whatever the cuts say.
            guard CVPixelBufferGetWidth(a.buffer) == CVPixelBufferGetWidth(b.buffer),
                  CVPixelBufferGetHeight(a.buffer) == CVPixelBufferGetHeight(b.buffer),
                  CVPixelBufferGetPixelFormatType(a.buffer) == CVPixelBufferGetPixelFormatType(b.buffer) else { return nil }
            guard let position = cruise.position(previous: a.time, next: b.time, frameDuration: frameDuration,
                                                 cuts: cuts, refresh: refresh, clock: time, rate: rate) else { return nil }
            let phase = Double(position.index) / Double(position.steps)
            if let motion = motions[a.time] {
                return Spec(key: Key(pair: a.time, steps: position.steps, index: position.index, mode: 2),
                            first: motion.first, second: motion.second, phase: phase, motion: motion,
                            exact: position.index == 0 ? motion.first : nil)
            }
            if let points = anchors[a.time], points.count >= 2 {
                let place = SlowdownCrossfade.Landing.anchorSegment(phase: phase, anchors: points.count - 2)
                return Spec(key: Key(pair: a.time, steps: position.steps, index: position.index, mode: 1),
                            first: points[place.segment], second: points[place.segment + 1], phase: place.local,
                            exact: place.segment > 0 && place.local < 0.002 ? points[place.segment] : nil)
            }
            return Spec(key: Key(pair: a.time, steps: position.steps, index: position.index, mode: 0),
                        first: a.buffer, second: b.buffer, phase: phase)
        }
        guard let next else {
            if state.freshAsk, rate > 0, clock > current.time + frameDuration / Double(cruise.maxSteps) {
                state.cruiseStats.missingNext += 1
            }
            return nil
        }
        guard let now = spec(current, next, at: clock) else { return nil }
        // A cruise goes on for hours: what pairs well behind the clock needed is let go.
        let oldest = current.time - 2 * frameDuration
        if state.motion.count > 6 { state.motion = state.motion.filter { $0.key >= oldest } }
        if state.anchors.count > 6 { state.anchors = state.anchors.filter { $0.key >= oldest } }
        if state.offered.count > 64 { state.offered = state.offered.filter { $0 >= oldest } }
        if state.lateSeen.count > 256 { state.lateSeen = state.lateSeen.filter { $0.pair >= oldest } }
        // A pair on screen before the help asked for it came, counted once a pair.
        if now.key.mode == 0, cruise.help != .crossfade, state.offered.contains(current.time), !state.helpOff,
           CACurrentMediaTime() - state.beganAt >= state.startUpGrace,
           state.lateSeen.insert(LateKey(pair: current.time, index: 0)).inserted {
            if cruise.help == .warp { state.cruiseStats.beforeMotion += 1 } else { state.cruiseStats.beforeAnchors += 1 }
        }
        // What to show: the made picture nearest the clock's position, when it is nearer
        // than the frame itself (position 0).
        var display = now.exact
        if display == nil, now.key.index > 0 {
            let near = state.made.filter { $0.key.pair == now.key.pair && $0.key.steps == now.key.steps }
                .min { abs($0.key.index - now.key.index) < abs($1.key.index - now.key.index) }
            if let near, abs(near.key.index - now.key.index) <= now.key.index { display = near.buffer }
        }
        // What to make: the picture for where the clock will be at the next refresh.
        let ahead = clock + max(rate, 0) / max(refresh, 1)
        var target = spec(current, next, at: ahead)
        if target == nil, ahead >= next.time, let following { target = spec(next, following, at: ahead) }
        // Nothing ahead to make and nothing to show (the clock stopped between two frames,
        // or the frame after next is not fed yet): the picture for now, a refresh late.
        if target == nil, display == nil { target = now }
        guard let target, target.exact == nil, !(target.key.index == 0 && target.key.mode == 0) else {
            return display.map { Job(key: now.key, shown: $0, start: false, first: now.first, second: now.second, phase: 0, ahead: true) }
        }
        let start = !state.made.contains { $0.key == target.key } && state.pending != target.key
        if start { state.pending = target.key }
        return Job(key: target.key, shown: display, start: start, first: target.first, second: target.second,
                   phase: target.phase, motion: target.motion, ahead: true)
    }

    /// `rate` is the clock's rate now, which a cruise divides its pairs by, and `following`
    /// the frame after `next`, which lets a cruise make the next pair's first picture ahead.
    func frame(current: Frame?, next: Frame?, clock: Double, rate: Double = 1, following: Frame? = nil) -> CVPixelBuffer? {
        let job = state.withLockUnchecked { state -> Job? in
            // A landing answers while one runs; otherwise the cruise, if one is open.
            let landing = state.landing
            let cruise = landing == nil ? state.cruise : nil
            guard landing != nil || cruise != nil, !state.failed, let current else { return nil }
            let maxSteps = landing?.maxSteps ?? cruise?.maxSteps ?? 1
            let warps = landing.map { $0.warpFromSeconds != nil } ?? (cruise?.help == .warp)
            if state.freshAsk { state.activeStats.asked += 1 }
            if landing == nil, let cruise {
                return Self.cruiseJob(&state, cruise: cruise, current: current, next: next, following: following,
                                      clock: clock, rate: rate)
            }
            guard let next else {
                // The pair's second half is not fed yet. Count it only where a cross-fade was
                // due: mid-landing (or with the clock running), past the frame's own time.
                if state.freshAsk, clock > current.time + state.frameDuration / Double(maxSteps),
                   landing.map({ clock < $0.stillFrame }) ?? (rate > 0) {
                    state.activeStats.missingNext += 1
                }
                return nil
            }
            let placed = landing.map {
                $0.position(previous: current.time, next: next.time, frameDuration: state.frameDuration,
                            cuts: state.cuts, refresh: state.refresh, clock: clock)
            } ?? cruise?.position(previous: current.time, next: next.time, frameDuration: state.frameDuration,
                                  cuts: state.cuts, refresh: state.refresh, clock: clock, rate: rate)
            guard let position = placed else { return nil }
            // Motion that pairs well behind the clock no longer need.
            if state.motion.count > 6 {
                state.motion = state.motion.filter { $0.key >= current.time - 2 * state.frameDuration }
            }
            // A cruise goes on for hours: what a landing leaves to its end is let go here.
            if cruise != nil {
                let oldest = current.time - 2 * state.frameDuration
                if state.anchors.count > 6 { state.anchors = state.anchors.filter { $0.key >= oldest } }
                if state.offered.count > 64 { state.offered = state.offered.filter { $0 >= oldest } }
                if state.lateSeen.count > 1024 { state.lateSeen = state.lateSeen.filter { $0.pair >= oldest } }
            }
            // Warped: every picture of the pair comes from the motion between its frames.
            if let motion = state.motion[current.time] {
                let key = Key(pair: current.time, steps: position.steps, index: position.index, mode: 2)
                // Position 0 is the frame itself, in the form the warped pictures are in.
                if position.index == 0 {
                    return Job(key: key, shown: motion.first, start: false, first: motion.first, second: motion.second, phase: 0)
                }
                let phase = Double(position.index) / Double(position.steps)
                if let shown = state.shown, shown.key == key {
                    return Job(key: key, shown: shown.buffer, start: false, first: motion.first, second: motion.second, phase: phase)
                }
                let earlier = state.shown.flatMap { $0.key.pair == key.pair ? $0.buffer : nil }
                let start = state.pending != key
                if start { state.pending = key }
                return Job(key: key, shown: earlier, start: start, first: motion.first, second: motion.second,
                           phase: phase, motion: motion)
            } else if warps, state.offered.contains(current.time), !state.helpOff,
                      CACurrentMediaTime() - state.beganAt >= state.startUpGrace,
                      state.lateSeen.insert(LateKey(pair: current.time, index: position.index)).inserted {
                state.activeStats.beforeMotion += 1
            }
            // With anchors, the cross-fade is between the two nearest of the pair's pictures.
            var first = current.buffer, second = next.buffer
            var phase = Double(position.index) / Double(position.steps)
            let points = state.anchors[current.time]
            if let points {
                let place = SlowdownCrossfade.Landing.anchorSegment(phase: phase, anchors: points.count - 2)
                first = points[place.segment]
                second = points[place.segment + 1]
                phase = place.local
                // Exactly on an anchor: that picture as it is.
                if place.segment > 0, phase < 0.002 { return Job(key: Key(pair: current.time, steps: position.steps, index: position.index, mode: 1), shown: first, start: false, first: first, second: second, phase: 0) }
            } else if state.offered.contains(current.time), !state.helpOff,
                      state.lateSeen.insert(LateKey(pair: current.time, index: position.index)).inserted {
                state.activeStats.beforeAnchors += 1
            }
            // Position 0 is the frame itself. It still goes through the blender when the
            // cross-fades are written in another pixel format than the decoder's, so that one
            // pair is shown in one format and cannot flicker between two.
            if position.index == 0 {
                let format = CVPixelBufferGetPixelFormatType(current.buffer)
                guard SlowdownFrameBlender.outputFormat(for: format).map({ $0 != format }) ?? false else { return nil }
            }
            let key = Key(pair: current.time, steps: position.steps, index: position.index, mode: points != nil ? 1 : 0)
            if let shown = state.shown, shown.key == key {
                return Job(key: key, shown: shown.buffer, start: false, first: first, second: second, phase: phase)
            }
            // Until the new cross-fade is ready, an earlier one of the same pair is the closest
            // picture there is. One of an older pair would be a step backwards.
            let earlier = state.shown.flatMap { $0.key.pair == key.pair ? $0.buffer : nil }
            let start = state.pending != key
            if start { state.pending = key }
            return Job(key: key, shown: earlier, start: start, first: first, second: second, phase: phase)
        }
        guard let job else { return nil }
        if job.start {
            queue.async { [self] in
                // A newer position was asked for while this one waited: skip to it.
                guard state.withLockUnchecked({ $0.pending == job.key && ($0.landing != nil || $0.cruise != nil) }) else { return }
                if blender == nil { blender = SlowdownFrameBlender() }
                let started = CFAbsoluteTimeGetCurrent()
                // Warped when the pair has its motion; a warp that fails is cross-faded.
                let warped = job.motion.flatMap { motionSource?.warp($0, job.phase) }
                let mixed = warped ?? blender?.blend(job.first, job.second, phase: job.phase)
                let took = CFAbsoluteTimeGetCurrent() - started
                state.withLockUnchecked { state in
                    guard state.landing != nil || state.cruise != nil else { return }
                    if state.pending == job.key { state.pending = nil }
                    guard let mixed else {
                        // A landing stops at its first picture that cannot be made. A cruise
                        // goes on for hours and shows the frame for one that fails; only a
                        // run of them (half a second's worth) says pictures cannot be made.
                        state.failuresInARow += 1
                        if !job.ahead || state.failuresInARow >= 30 { state.failed = true }
                        return
                    }
                    state.failuresInARow = 0
                    if job.ahead {
                        state.made.append((job.key, mixed))
                        if state.made.count > 4 { state.made.removeFirst(state.made.count - 4) }
                    } else {
                        state.shown = (job.key, mixed)
                    }
                    if warped != nil { state.activeStats.warped += 1 }
                    state.activeStats.blended += 1
                    state.activeStats.slowest = max(state.activeStats.slowest, took)
                    state.activeStats.total += took
                }
            }
        }
        return job.shown
    }

    /// Waits for the cross-fade in progress, if any. For tests.
    func waitForBlend() {
        queue.sync {}
    }

    /// Waits for the makers' work asked for so far. For tests.
    func waitForMakers() async {
        await state.withLockUnchecked { $0.chain }?.value
    }
}
