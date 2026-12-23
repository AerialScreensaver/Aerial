//
//  SliceClockRuleTests.swift
//  AerialTests
//
//  Time Adaptation (2026-12-06): a time slice reached by the clock now
//  switches the video at once, as a Light/Dark flip already did. These
//  pin the edge trigger (one re-evaluation per change, none while the
//  slice holds) and the sleep span, where the change waits for the wake.
//

import Foundation
import Testing
@testable import Aerial

@Suite("Slice clock rule")
struct SliceClockRuleTests {

    @Test("The first look adopts the slice without re-evaluating")
    func firstLookAdopts() {
        #expect(SliceClockRule.decide(lastSeen: nil, current: "night", asleep: false) == .adopt)
        #expect(SliceClockRule.decide(lastSeen: nil, current: "none", asleep: false) == .adopt)
    }

    @Test("An unchanged slice does nothing")
    func unchangedSliceDoesNothing() {
        #expect(SliceClockRule.decide(lastSeen: "day", current: "day", asleep: false) == .none)
        #expect(SliceClockRule.decide(lastSeen: "none", current: "none", asleep: false) == .none)
    }

    @Test("A changed slice re-evaluates", arguments: [
        ("night", "sunrise"), ("sunrise", "day"), ("day", "sunset"), ("sunset", "night"),
    ])
    func changedSliceReevaluates(from: String, to: String) {
        #expect(SliceClockRule.decide(lastSeen: from, current: to, asleep: false) == .reevaluate)
    }

    @Test("Losing or gaining the restriction counts as a change")
    func restrictionOnOffIsAChange() {
        #expect(SliceClockRule.decide(lastSeen: "night", current: "none", asleep: false) == .reevaluate)
        #expect(SliceClockRule.decide(lastSeen: "none", current: "day", asleep: false) == .reevaluate)
    }

    @Test("Nothing happens while the system sleeps, not even on the first look")
    func asleepDoesNothing() {
        #expect(SliceClockRule.decide(lastSeen: "night", current: "sunrise", asleep: true) == .none)
        #expect(SliceClockRule.decide(lastSeen: nil, current: "sunrise", asleep: true) == .none)
    }

    @Test("A change during sleep is still pending at the wake")
    func changeDuringSleepIsPendingAtWake() {
        // The caller remembers a slice only on `.adopt` / `.reevaluate`.
        var lastSeen: String? = "night"
        for asleep in [true, true, false] {
            let action = SliceClockRule.decide(lastSeen: lastSeen, current: "sunrise", asleep: asleep)
            #expect(action == (asleep ? .none : .reevaluate))
            if action != .none { lastSeen = "sunrise" }
        }
        #expect(SliceClockRule.decide(lastSeen: lastSeen, current: "sunrise", asleep: false) == .none)
    }

    @Test("A video set to repeat is kept at a boundary the clock reached, and cut by a settings change")
    func repeatingVideoKeptByTheClockOnly() {
        #expect(SliceClockRule.keepsRepeating(byClock: true, repeatOne: true))
        #expect(!SliceClockRule.keepsRepeating(byClock: false, repeatOne: true))
        #expect(!SliceClockRule.keepsRepeating(byClock: true, repeatOne: false))
    }

    /// A boundary between the first pick and the first 30 s look: seeded at
    /// the pick, the look sees a change; adopted at the look, it saw none.
    @Test("The slice is remembered at the first pick, so a boundary before the first look is acted on")
    func seededAtTheFirstPick() {
        let seeded = SliceClockRule.seeded(lastSeen: nil, current: "day")
        #expect(seeded == "day")
        #expect(SliceClockRule.decide(lastSeen: seeded, current: "sunset", asleep: false) == .reevaluate)
        #expect(SliceClockRule.decide(lastSeen: seeded, current: "day", asleep: false) == .none)
        #expect(SliceClockRule.seeded(lastSeen: "night", current: "day") == "night", "a slice already remembered is kept")
    }
}
