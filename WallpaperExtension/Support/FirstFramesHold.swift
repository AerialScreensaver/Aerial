// The clock after a reader is rebuilt (a deep pause ending: a wake, the lock
// screen, the Screen Saver). It stays stopped until the new reader has fed a
// few frames, and only then eases up as every resume does.
//
// Started at once, the clock ran on while the reader was still getting going:
// observed in the Magic Window Air fork after a night's sleep (2026-12-05),
// the lock screen played 1.2 s with two frames fed, the picture stood still,
// and when frames came the picture jumped forward to where the clock was. A few frames, not one: there the
// first two came and the next ones a second and a half later. Fewer when the
// layer's queue is full: a stopped clock never drains it.
//
// Pure, so the app's tests can run it.

import Foundation

struct FirstFramesHold: Equatable {
    /// Frames the rebuilt reader feeds before the clock starts.
    static let framesNeeded = 3

    /// Seconds after which the clock starts anyway, as it did before the
    /// hold: a reader that never feeds is the feed watchdog's to repair, and
    /// that watchdog only looks at a running clock.
    static let cap: Double = 3

    /// When the hold began (`CACurrentMediaTime`). Also tells one hold from
    /// the next, for the cap's timer.
    let began: Double
    private(set) var framesFed = 0
    /// The start queued for this hold, once one is: from then on no pump
    /// reads until it has run.
    private(set) var startQueued: Verdict?

    init(began: Double) {
        self.began = began
    }

    enum Verdict: Equatable {
        case hold
        /// Enough frames: start the clock.
        case release(afterSeconds: Double, frames: Int)
        /// Out of time: start the clock anyway.
        case expired(afterSeconds: Double, frames: Int)
    }

    /// A frame the rebuilt reader fed.
    mutating func frameFed(now: Double) -> Verdict {
        framesFed += 1
        if framesFed >= Self.framesNeeded {
            return .release(afterSeconds: now - began, frames: framesFed)
        }
        return check(now: now)
    }

    /// The layer stopped asking for frames: with the clock stopped its queue
    /// is full, and the pump is not called again until the clock moves. Any
    /// frame fed is then as far ahead as the reader can get, so the clock
    /// starts. Waiting for `framesNeeded` there would sit out the whole cap
    /// on a layer that holds fewer.
    func queueFull(now: Double) -> Verdict {
        if framesFed > 0 {
            return .release(afterSeconds: now - began, frames: framesFed)
        }
        return check(now: now)
    }

    /// Whether the pump leaves its loop after this verdict. A start is
    /// queued on the renderer's queue, where the pump runs: had the pump
    /// gone on reading, a read that blocks kept that start, and the cap's
    /// timer, waiting behind it.
    static func yieldsAfter(_ verdict: Verdict) -> Bool {
        verdict != .hold
    }

    /// A start was queued for this hold.
    mutating func noteStartQueued(_ verdict: Verdict) {
        guard verdict != .hold, startQueued == nil else { return }
        startQueued = verdict
    }

    /// Whether a pump may read now. Not once a start is queued: every layer
    /// has its own feed callback, and one already queued behind the pump
    /// that queued the start runs before it; reading, it kept the start
    /// waiting behind a read that may block. Nor past the cap.
    func mayRead(now: Double) -> Bool {
        startQueued == nil && check(now: now) == .hold
    }

    /// Where the hold stands at `now`, with no new frame.
    func check(now: Double) -> Verdict {
        if now - began >= Self.cap {
            return .expired(afterSeconds: now - began, frames: framesFed)
        }
        return .hold
    }
}
