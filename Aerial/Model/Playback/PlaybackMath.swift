//
//  PlaybackMath.swift
//  Pure playback-loop math, extracted so it's unit-testable independent
//  of any player.
//

import Foundation

enum PlaybackMath {
    /// Bounded-loop plan for the clip pass that just started, in the file
    /// engine's timebase seconds (rate-driven, so playtime is speed-factored
    /// and pause-safe by construction — no accumulator needed).
    ///
    /// - `passStart`: timebase time this pass began at (its PTS base).
    /// - `clipDuration`: the clip's length; the pass ends at `passStart + clipDuration`.
    /// - `budgetStart`: timebase time the entry's play-duration window opened at.
    /// - `budget`: the entry's play duration (seconds of playtime).
    /// - `minTail`: shortest slice of a pass worth playing — decides whether a
    ///   nearly-spent budget queues one more pass, and snaps a cut that would
    ///   land within `minTail` of a pass edge onto that edge (no sub-second
    ///   stubs, no cut a few frames before the natural end).
    ///
    /// Returns `loopAgain` (queue another pass of the same clip after this
    /// one) and `cutAt` (absolute timebase time at which THIS pass ends early
    /// because the budget runs out mid-clip; nil = play to the clip's end).
    /// Both false/nil without a usable budget or clip length.
    static func boundedLoopPlan(passStart: Double, clipDuration: Double, budgetStart: Double, budget: Double,
                                minTail: Double = 1.0) -> (loopAgain: Bool, cutAt: Double?) {
        guard budget > 0, clipDuration > 0,
              budget.isFinite, clipDuration.isFinite, passStart.isFinite, budgetStart.isFinite else {
            return (false, nil)
        }
        let passEnd = passStart + clipDuration
        let budgetEnd = budgetStart + budget
        // At least minTail of another pass still fits: keep looping.
        if budgetEnd - passEnd >= minTail { return (true, nil) }
        // The budget ends inside this pass: cut there, unless the cut would
        // sit within minTail of either edge.
        if budgetEnd >= passStart + minTail, budgetEnd <= passEnd - minTail {
            return (false, budgetEnd)
        }
        return (false, nil)
    }

    /// What follows the current clip, as far as a bounded-loop budget cut
    /// is concerned.
    enum BudgetCutSuccessor: Equatable {
        /// Nothing different follows (single-entry playlist, the same file
        /// again, no pick): no cut — the clip keeps its seamless loop.
        case none
        /// A different file is buffered: cut and swap gaplessly.
        case nextClip
        /// A live entry is stashed for this slot: cut by switching engines.
        case engineSwitch
    }

    /// Whether a play-duration cut may be armed for this pass, and how it
    /// completes. The cut used to be armed only for a different FILE, so a
    /// clip followed by a live feed ignored its play duration and ran to
    /// its end (2026-11-17: "play for 20 s" still playing at 23 s).
    static func budgetCutSuccessor(pick: URL?, current: URL, engineSwitchPending: Bool) -> BudgetCutSuccessor {
        if let pick, pick != current { return .nextClip }
        return engineSwitchPending ? .engineSwitch : .none
    }

    /// Cold-start resume position for a clip: 0 when the request is nil,
    /// non-finite, ≤ 0, or within `minTail` of the clip's end. A stale
    /// sidecar past EOF (2026-09-21: the idle timebase used to keep
    /// running with no subscriber, so the persisted position drifted
    /// beyond short clips) made `start()` seek past the last sample —
    /// instant EOF, then the next clip presented seconds late and
    /// fast-forwarded to catch up. Unknown/invalid clip duration → trust
    /// the request (the reader will clamp itself).
    /// What a jump (or Previous) does once the provider has picked.
    enum JumpAction: Equatable {
        /// Swap to the reader already buffered.
        case swapBuffered
        /// Load the pick fresh and swap to that.
        case rebuild
    }

    /// A pick that is the video already playing may only take the buffered
    /// reader when that reader holds the same video (repeat-one, a playlist
    /// of one). Otherwise the buffer holds the NEXT entry, and swapping to
    /// it played the scene after the one asked for: rebuild, which restarts
    /// the playing video. No pick at all keeps the old behaviour (swap).
    static func jumpAction(pick: URL?, playing: URL, buffered: URL?) -> JumpAction {
        guard let pick else { return .swapBuffered }
        if pick != playing { return .rebuild }
        return buffered == playing ? .swapBuffered : .rebuild
    }

    /// Whether the provider's `pick` is a video still to be played: a file
    /// other than the one playing. Such a pick is kept across a rebuild of
    /// the pipeline (`VideoRenderer.unplayedPick`); no pick, or the video
    /// already playing (a loop), is not.
    static func isUnplayed(pick: URL?, playing: URL) -> Bool {
        guard let pick else { return false }
        return pick.isFileURL && pick != playing
    }

    static func resumeStart(requested: Double?, clipDuration: Double, minTail: Double = 1.0) -> Double {
        guard let requested, requested.isFinite, requested > 0 else { return 0 }
        guard clipDuration.isFinite, clipDuration > 0 else { return requested }
        return requested <= clipDuration - minTail ? requested : 0
    }

    /// PTS base for a gapless (natural EOF) swap: the next clip continues
    /// at `enqueuedEnd` when the decoder is ahead of the timebase (the
    /// normal case), but never in the past — after any decode gap the
    /// next clip starts at `now` instead of presenting seconds of late
    /// frames in a burst. `rebased` reports when the clamp changed the
    /// base.
    static func gaplessSwapBase(enqueuedEnd: Double, now: Double) -> (base: Double, rebased: Bool) {
        guard now.isFinite, enqueuedEnd.isFinite else { return (enqueuedEnd, false) }
        return now > enqueuedEnd ? (now, true) : (enqueuedEnd, false)
    }

    /// Overlay text follows the picture, not the decoder: after a gapless
    /// swap the new clip's content position (timebase − ptsOffset) is
    /// negative until the cut presents. nil = apply now; otherwise the
    /// seconds to wait before re-checking — the remaining time at the
    /// current rate, floored at 0.1 s, capped at 1 s so a rate change is
    /// picked up (rate 0 = paused: 1 s polls, the old text stays with the
    /// old picture).
    static func overlayCutDelay(position: Double, rate: Double) -> Double? {
        guard position.isFinite, position < 0 else { return nil }
        guard rate.isFinite, rate > 0 else { return 1.0 }
        return min(max(-position / rate, 0.1), 1.0)
    }
}
