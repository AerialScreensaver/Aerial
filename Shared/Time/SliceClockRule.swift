//
//  SliceClockRule.swift
//  Aerial
//
//  Time Adaptation: what to do when the clock is looked at and the time
//  slice (sunrise / day / sunset / night, or "none" when nothing
//  restricts playback) may have moved on by itself. Until 2026-12-06 a
//  boundary reached by the clock changed nothing on screen: only the
//  next pop saw the new slice, so the video of the previous period
//  played to its end — hours, on a desktop paused under windows.
//
//  Edge-triggered on purpose. A playlist with no video for the current
//  slice plays an adjacent one, which never "fits": a check of the
//  video on screen at every tick would cut it every time.
//
//  Pure so it is unit-tested without a clock.
//

import Foundation

enum SliceClockRule {

    enum Action: Equatable, Sendable {
        /// Nothing to do, and nothing to remember.
        case none
        /// First look with nothing remembered (no video picked yet in
        /// this process, `seeded`): remember the slice.
        case adopt
        /// The slice changed since the last look: remember it and
        /// re-evaluate what every renderer shows.
        case reevaluate
    }

    /// - Parameters:
    ///   - lastSeen: the slice at the last look that was acted on, nil
    ///     before the first.
    ///   - current: the slice now.
    ///   - asleep: the system is in its sleep span. Nothing is decoded
    ///     on a dark wake, and the slice is not remembered either: the
    ///     change stays pending for the wake.
    static func decide(lastSeen: String?, current: String, asleep: Bool) -> Action {
        if asleep { return .none }
        guard let lastSeen else { return .adopt }
        return lastSeen == current ? .none : .reevaluate
    }

    /// The slice to remember when a process picks its first video: the one
    /// the pick is made under, unless a look or a pass has remembered one.
    /// Remembered during the sleep span too: the pick was made under it.
    static func seeded(lastSeen: String?, current: String) -> String {
        lastSeen ?? current
    }

    /// Whether a video that no longer fits the slice is kept because it is
    /// set to repeat. Only at a boundary the clock reached: a change of the
    /// time settings is the user's own and still cuts it.
    static func keepsRepeating(byClock: Bool, repeatOne: Bool) -> Bool {
        byClock && repeatOne
    }
}
