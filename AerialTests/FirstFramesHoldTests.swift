//
//  FirstFramesHoldTests.swift
//  AerialTests
//
//  The clock after a rebuilt reader waits for its first frames (2026-12-06,
//  rule and tests from the Magic Window Air fork).
//

import Foundation
import Testing
@testable import Aerial

@Suite("First frames hold")
struct FirstFramesHoldTests {

    @Test func holdsUntilThreeFramesAreFed() {
        var hold = FirstFramesHold(began: 100)
        #expect(hold.frameFed(now: 100.1) == .hold)
        #expect(hold.frameFed(now: 100.2) == .hold)
        #expect(hold.frameFed(now: 100.3) == .release(afterSeconds: 100.3 - 100, frames: 3))
    }

    /// The wake of 2026-12-05: two frames, then nothing for a second and a
    /// half. One frame was not enough to start the clock on.
    @Test func twoFramesThenAStallStillHolds() {
        var hold = FirstFramesHold(began: 0)
        _ = hold.frameFed(now: 0.25)
        _ = hold.frameFed(now: 0.26)
        #expect(hold.check(now: 1.5) == .hold)
        #expect(hold.frameFed(now: 1.7) == .release(afterSeconds: 1.7, frames: 3))
    }

    @Test func startsTheClockAnywayAfterTheCap() {
        let hold = FirstFramesHold(began: 10)
        #expect(hold.check(now: 10 + FirstFramesHold.cap - 0.01) == .hold)
        #expect(hold.check(now: 10 + FirstFramesHold.cap) == .expired(afterSeconds: FirstFramesHold.cap, frames: 0))
    }

    @Test func aLateFrameAfterTheCapIsExpiredNotReleased() {
        var hold = FirstFramesHold(began: 0)
        _ = hold.frameFed(now: 0.1)
        #expect(hold.frameFed(now: 3.5) == .expired(afterSeconds: 3.5, frames: 2))
    }

    /// A stopped layer holds only a few frames. Once it stops asking, the
    /// frames fed are all there will be until the clock moves.
    @Test func aFullQueueStartsTheClockWithFewerFrames() {
        var hold = FirstFramesHold(began: 0)
        _ = hold.frameFed(now: 0.2)
        _ = hold.frameFed(now: 0.21)
        #expect(hold.queueFull(now: 0.22) == .release(afterSeconds: 0.22, frames: 2))
    }

    /// The pump leaves its loop for every verdict that queues the clock's
    /// start, and for no other.
    @Test func thePumpYieldsOnlyToAStart() {
        #expect(!FirstFramesHold.yieldsAfter(.hold))
        #expect(FirstFramesHold.yieldsAfter(.release(afterSeconds: 0.1, frames: 3)))
        #expect(FirstFramesHold.yieldsAfter(.expired(afterSeconds: 3, frames: 0)))
    }

    /// Every layer has its own feed callback. Once one pump has queued the
    /// start, another layer's, already queued ahead of the start, must not
    /// read: its read may block, and the start waits behind it.
    @Test func noPumpReadsOnceTheStartIsQueued() {
        var hold = FirstFramesHold(began: 0)
        #expect(hold.mayRead(now: 0.1))
        _ = hold.frameFed(now: 0.1)
        _ = hold.frameFed(now: 0.11)
        let verdict = hold.frameFed(now: 0.12)
        hold.noteStartQueued(verdict)
        #expect(!hold.mayRead(now: 0.13))
        // The first start queued is the one kept.
        hold.noteStartQueued(.expired(afterSeconds: 3, frames: 3))
        #expect(hold.startQueued == verdict)
        // A full queue's start, with fewer frames, counts the same.
        var full = FirstFramesHold(began: 0)
        _ = full.frameFed(now: 0.2)
        full.noteStartQueued(full.queueFull(now: 0.21))
        #expect(!full.mayRead(now: 0.22))
        // A hold verdict queues nothing.
        var held = FirstFramesHold(began: 0)
        held.noteStartQueued(.hold)
        #expect(held.startQueued == nil)
        #expect(held.mayRead(now: 1))
    }

    @Test func noPumpReadsPastTheCap() {
        let hold = FirstFramesHold(began: 0)
        #expect(hold.mayRead(now: FirstFramesHold.cap - 0.01))
        #expect(!hold.mayRead(now: FirstFramesHold.cap))
    }

    @Test func aFullQueueWithNothingFedStillHolds() {
        let hold = FirstFramesHold(began: 0)
        #expect(hold.queueFull(now: 0.5) == .hold)
        #expect(hold.queueFull(now: FirstFramesHold.cap) == .expired(afterSeconds: FirstFramesHold.cap, frames: 0))
    }
}
