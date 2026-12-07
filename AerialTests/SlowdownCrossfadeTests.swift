//
//  SlowdownCrossfadeTests.swift
//  AerialTests
//
//  Ported from Magic Window Air (air4 @ db5a8bd6) with the landing itself; the tests of what
//  Aerial does not have (Still style, Explorer preview, repeat fade, their settings) are left
//  out, and Aerial's own gate, settings and `fastPairs` tests are at the end.
//
//  The cross-fade Slowdown landing for video below 240 fps: where the clock stops (on a whole
//  source frame, never between two), the rate that gets it there when timer ticks are late,
//  which in-between position a moment falls on, the cross-fade itself, and the presenter that
//  answers "what to show now" during a landing.
//

import CoreMedia
import CoreVideo
import Foundation
import Testing
import os
@testable import Aerial

@Suite("Slowdown cross-fade landing")
struct SlowdownCrossfadeTests {

    private let frame = 1.0 / 30.0

    private func plan(now: Double = 10.013, rate: Double = 1.0, anchor: Double = 10.5) -> SlowdownCrossfade.Landing {
        SlowdownCrossfade.Landing.plan(now: now, rate: rate, nominalDuration: 3.0,
                                       anchor: anchor, frameDuration: 1.0 / 30.0)!
    }

    @Test("every video below 240 fps gets the cross-fade, and 240 fps video never does",
          arguments: [(23.976, true), (24, true), (25, true), (29.97, true), (30, true), (50, true),
                      (59.94, true), (60, true), (119.88, true), (120, true),
                      (239.76, false), (240, false), (0, false), (1, false)] as [(Float, Bool)])
    func appliesBelowTwoForty(rate: Float, applies: Bool) {
        #expect(SlowdownCrossfade.applies(frameRate: rate) == applies)
    }

    @Test("the landing stops on a whole source frame, close to where the plain ease-out would")
    func stopsOnAWholeFrame() {
        let landing = plan()
        let framesFromAnchor = (landing.stillFrame - 10.5) / frame
        #expect(abs(framesFromAnchor - framesFromAnchor.rounded()) < 1e-6)
        // The plain cubic ease-out covers rate × duration / 4 = 0.75 s.
        #expect(abs(landing.stillFrame - (10.013 + 0.75)) <= frame / 2 + 1e-9)
        // The clock stops after the frame's time and before the first in-between frame.
        #expect(landing.target > landing.stillFrame)
        #expect(landing.target < landing.stillFrame + frame / Double(SlowdownCrossfade.maxSteps))
        // The duration follows the distance, so the landing starts at the rate it had.
        #expect(abs(landing.duration - 3.0) < 0.1)
        #expect(landing.step(clock: 10.013, elapsed: 0, tick: 1.0 / 120, ceiling: 1.0) == .run(rate: 1.0))
    }

    @Test("the wallpaper's own speed lands at least one whole frame ahead, within the longest landing")
    func wallpaperRateStillMovesToAFrame() {
        // 0.125× covers under three frames in the plain ease-out; wherever the frames fall,
        // there is a landing and it is not much longer than three seconds.
        for offset in stride(from: 0.0, to: frame, by: frame / 7) {
            let landing = plan(now: 20.0, rate: 0.125, anchor: 20.4 + offset)
            #expect(landing.stillFrame >= 20.0 + frame - 1e-9)
            #expect(landing.duration <= 3.0 * SlowdownCrossfade.longestLandingFactor)
        }
    }

    @Test("a clock that is barely moving gets no landing, so a pause can never crawl for many seconds")
    func barelyMovingClockHasNoLanding() {
        func landing(rate: Double) -> SlowdownCrossfade.Landing? {
            SlowdownCrossfade.Landing.plan(now: 20.0, rate: rate, nominalDuration: 3.0, anchor: 20.4, frameDuration: frame)
        }
        // A pause 50 ms into a resume: one frame at this rate would take over eleven seconds.
        #expect(landing(rate: 0.012) == nil)
        #expect(landing(rate: 0.02) == nil)
        #expect(landing(rate: 0) == nil)
        #expect(landing(rate: 0.125) != nil)
        #expect(landing(rate: 1) != nil)
    }

    @Test("the stop moves onto the real time of the frame it stops on")
    func retargetsToTheRealFrame() throws {
        let landing = plan()
        // Frames well before the stop are not it.
        #expect(landing.retargeted(toFrameAt: landing.stillFrame - frame, frameDuration: frame) == nil)
        #expect(landing.retargeted(toFrameAt: landing.start, frameDuration: frame) == nil)
        // A variable-frame-rate video: the real frame is 5 ms after the evenly spaced guess.
        let moved = try #require(landing.retargeted(toFrameAt: landing.stillFrame + 0.005, frameDuration: frame))
        #expect(abs(moved.stillFrame - (landing.stillFrame + 0.005)) < 1e-12)
        #expect(moved.target > moved.stillFrame)
        #expect(moved.target < moved.stillFrame + frame / Double(SlowdownCrossfade.maxSteps))
        #expect(moved.start == landing.start)
        #expect(moved.duration == landing.duration)
        // A frame exactly where planned changes nothing that matters.
        let same = try #require(landing.retargeted(toFrameAt: landing.stillFrame, frameDuration: frame))
        #expect(abs(same.target - landing.target) < 1e-12)
        // The landing still ends on the moved frame, with the rate never rising.
        let result = run(moved) { 1.0 / 120 }
        #expect(result.clock >= moved.stillFrame)
        #expect(result.clock < moved.stillFrame + frame / Double(SlowdownCrossfade.maxSteps))
        #expect(zip(result.rates, result.rates.dropFirst()).allSatisfy { $0 >= $1 })
    }

    /// Runs the landing the way the renderer's timer does: ask for a rate, hold it for one tick.
    private func run(_ landing: SlowdownCrossfade.Landing, tick: () -> Double) -> (clock: Double, wall: Double, rates: [Double]) {
        var clock = landing.start, wall = 0.0, rate = landing.startRate
        var rates: [Double] = []
        // The first tick comes one interval in, at the starting rate.
        let first = tick()
        clock += rate * first
        wall += first
        for _ in 0..<5_000 {
            guard case .run(let next) = landing.step(clock: clock, elapsed: wall, tick: 1.0 / 120, ceiling: rate) else {
                return (clock, wall, rates)
            }
            rate = next
            rates.append(rate)
            let interval = tick()
            clock += rate * interval
            wall += interval
        }
        Issue.record("the landing never ended")
        return (clock, wall, rates)
    }

    @Test("steady ticks end on the still frame, in about three seconds, never speeding up")
    func steadyTicksLandOnTheFrame() {
        let landing = plan()
        let result = run(landing) { 1.0 / 120 }
        #expect(result.clock >= landing.stillFrame)
        #expect(result.clock < landing.stillFrame + frame / Double(SlowdownCrossfade.maxSteps))
        #expect(abs(result.wall - landing.duration) < 0.05)
        #expect(zip(result.rates, result.rates.dropFirst()).allSatisfy { $0 >= $1 })
        // The shape is the cubic ease-out: an eighth of the rate left at half time.
        let half = result.rates[result.rates.count / 2]
        #expect(abs(half - 0.125) < 0.02)
    }

    @Test("late and uneven ticks still end on the still frame")
    func unevenTicksLandOnTheFrame() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            let landing = plan(now: Double.random(in: 5...6, using: &generator),
                               rate: Double.random(in: 0.3...1.0, using: &generator))
            // A busy queue: ticks arrive one to five intervals apart.
            let result = run(landing) { Double(Int.random(in: 1...5, using: &generator)) / 120 }
            #expect(result.clock >= landing.stillFrame)
            #expect(result.clock < landing.stillFrame + frame / Double(SlowdownCrossfade.maxSteps))
        }
    }

    /// Wall seconds between the last changes of picture in a landing: each in-between position
    /// shows from the moment the clock reaches it.
    private func lastGaps(_ landing: SlowdownCrossfade.Landing) -> [Double] {
        var changes: [Double] = []
        var clock = landing.start, wall = 0.0, rate = landing.startRate
        var shown = Int.min
        let tick = 1.0 / 600
        for _ in 0..<10_000 {
            guard case .run(let next) = landing.step(clock: clock, elapsed: wall, tick: tick, ceiling: rate) else { break }
            rate = next
            clock += rate * tick
            wall += tick
            // Positions counted back from the still frame; reaching it is the last change.
            let position = Int(((clock - landing.stillFrame) / (frame / Double(landing.maxSteps))).rounded(.down))
            if position != shown, position <= 0 {
                shown = position
                changes.append(wall)
            }
        }
        return zip(changes.dropFirst(), changes).map { $0 - $1 }.suffix(3).map { $0 }
    }

    @Test("the tuned landing is shorter, and its last pictures change much sooner after one another")
    func tunedLandingHasAShorterTail() throws {
        let tuning = SlowdownCrossfade.Tuning()
        #expect(tuning == SlowdownCrossfade.Tuning(duration: 2.0, power: 2, maxSteps: 64))
        let cubic = plan()
        let tuned = try #require(SlowdownCrossfade.Landing.plan(
            now: 10.013, rate: 1.0, nominalDuration: tuning.duration, anchor: 10.5, frameDuration: frame,
            power: tuning.power, maxSteps: tuning.maxSteps))
        #expect(abs(tuned.duration - 2.0) < 0.1)
        // It still ends on its frame, before the first in-between position, never speeding up.
        let result = run(tuned) { 1.0 / 120 }
        #expect(result.clock >= tuned.stillFrame)
        #expect(result.clock < tuned.stillFrame + frame / Double(tuned.maxSteps))
        #expect(abs(result.wall - tuned.duration) < 0.05)
        #expect(zip(result.rates, result.rates.dropFirst()).allSatisfy { $0 >= $1 })
        // The cubic landing holds its last picture for about a quarter of a second; the tuned
        // one for well under half that, and each of its changes is a quarter the size.
        let before = try #require(lastGaps(cubic).max()), after = try #require(lastGaps(tuned).max())
        #expect(before > 0.2)
        #expect(after < before * 0.5)
    }

    @Test("values set by hand are kept in range")
    func tuningIsClamped() {
        #expect(SlowdownCrossfade.Tuning(duration: 0.1, power: 9, maxSteps: 100)
                == SlowdownCrossfade.Tuning(duration: 0.5, power: 4, maxSteps: 64))
        #expect(SlowdownCrossfade.Tuning(duration: 60, power: 0, maxSteps: 1)
                == SlowdownCrossfade.Tuning(duration: 6, power: 1, maxSteps: 2))
        // Not a power of two: the one below. Nothing set: the built-in values.
        #expect(SlowdownCrossfade.Tuning(maxSteps: 12).maxSteps == 8)
        #expect(SlowdownCrossfade.Tuning(duration: .nan) == SlowdownCrossfade.Tuning())
    }

    @Test("a landing that cannot reach its frame still ends")
    func stalledLandingEnds() {
        let landing = plan()
        // The clock never moved (no subscribers took a frame): time runs out, the pause lands.
        #expect(landing.step(clock: landing.start, elapsed: landing.duration + 1.01, tick: 1.0 / 120, ceiling: 1) == .land)
    }

    @Test("in-between frames follow the rate: few at speed, eight at the end, none after the stop")
    func stepsFollowTheRate() {
        let landing = plan()
        // At full speed a 60 Hz display shows two refreshes per 30 fps frame.
        #expect(landing.steps(forPairAt: landing.start, frameDuration: frame, refresh: 60) == 2)
        #expect(landing.steps(forPairAt: landing.start, frameDuration: frame, refresh: 120) == 4)
        #expect(landing.steps(forPairAt: landing.stillFrame - frame, frameDuration: frame, refresh: 60) == 8)
        #expect(landing.steps(forPairAt: landing.stillFrame, frameDuration: frame, refresh: 60) == 1)
        #expect(landing.steps(forPairAt: landing.stillFrame + 1, frameDuration: frame, refresh: 60) == 1)
        // Never fewer as the landing goes on.
        var previous = 1
        var content = landing.start
        while content < landing.stillFrame - 1e-9 {
            let steps = landing.steps(forPairAt: content, frameDuration: frame, refresh: 60)
            #expect(steps >= previous)
            #expect([1, 2, 4, 8].contains(steps))
            previous = steps
            content += frame
        }
    }

    @Test("a moment between two neighbouring frames falls on an in-between position")
    func positionInAPair() throws {
        let landing = plan()
        let late = landing.stillFrame - 3 * frame
        func position(clock: Double, next: Double? = nil, cuts: [Double] = []) -> (steps: Int, index: Int)? {
            landing.position(previous: late, next: next ?? late + frame, frameDuration: frame,
                             cuts: cuts, refresh: 60, clock: clock)
        }
        // The slow end divides a pair into eight; 5/8 of the way through is position 5.
        let fiveEighths = try #require(position(clock: late + frame * 5 / 8 + 1e-6))
        #expect(fiveEighths.steps == 8)
        #expect(fiveEighths.index == 5)
        #expect(position(clock: late + frame - 1e-6)?.index == 7)
        // The pair's first position is the frame itself, from its exact time on.
        #expect(position(clock: late + frame / 16)?.index == 0)
        #expect(position(clock: late)?.index == 0)
        #expect(position(clock: late - 1e-6) == nil)
        // Outside the pair, a dropped frame, a pass or clip boundary: the frame as it is.
        #expect(position(clock: late + 2 * frame) == nil)
        #expect(position(clock: late + frame / 2, next: late + 2 * frame) == nil)
        #expect(position(clock: late + frame / 2, cuts: [late + frame]) == nil)
        #expect(position(clock: late + frame / 2, cuts: [late]) != nil)
        // From the stop on there is nothing between frames.
        #expect(landing.position(previous: landing.stillFrame, next: landing.stillFrame + frame, frameDuration: frame,
                                 cuts: [], refresh: 60, clock: landing.stillFrame + frame / 2) == nil)
    }

    @Test("the ring gives the frame on screen and the one after it")
    func ringBracketsAMoment() {
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }
        var ring = PresentingRing<String>()
        ring.note("a", pts: time(1.0), now: time(1.2))
        ring.note("c", pts: time(3.0), now: time(1.2))
        ring.note("b", pts: time(2.0), now: time(1.2))
        let pair = ring.bracketing(at: time(1.2))
        #expect(pair.current?.payload == "a")
        #expect(pair.next?.payload == "b")
        // Nothing presented yet: no frame on screen, and no falling back to a future one.
        #expect(ring.bracketing(at: time(0.5)).current == nil)
        #expect(ring.bracketing(at: time(0.5)).next?.payload == "a")
        #expect(ring.bracketing(at: time(9)).next == nil)
    }

    // MARK: The cross-fade

    private func buffer(luma: UInt8, width: Int = 64, height: Int = 36,
                        format: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) -> CVPixelBuffer {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary, &created)
        let buffer = created!
        CVPixelBufferLockBaseAddress(buffer, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
            let bytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
            memset(base, plane == 0 ? Int32(luma) : 128, bytes)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private func centreLuma(_ buffer: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let offset = row * (CVPixelBufferGetHeight(buffer) / 2) + CVPixelBufferGetWidth(buffer) / 2
        return Int(base.load(fromByteOffset: offset, as: UInt8.self))
    }

    @Test("the blend is the weighted mix of the two frames, in a buffer of its own")
    func blendMixesTheFrames() throws {
        let blender = SlowdownFrameBlender()
        let dark = buffer(luma: 60), bright = buffer(luma: 180)
        let quarter = try #require(blender.blend(dark, bright, phase: 0.25))
        let half = try #require(blender.blend(dark, bright, phase: 0.5))
        #expect(abs(centreLuma(quarter) - 90) <= 3)
        #expect(abs(centreLuma(half) - 120) <= 3)
        #expect(CVPixelBufferGetPixelFormatType(half) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        #expect(CVPixelBufferGetIOSurface(half) != nil)
        // The sources are untouched.
        #expect(centreLuma(dark) == 60)
        #expect(centreLuma(bright) == 180)
        blender.releaseResources()
        #expect(blender.blend(dark, bright, phase: 0.5) != nil)
    }

    @Test("frames of different sizes are not blended")
    func mismatchedFramesAreNotBlended() {
        let blender = SlowdownFrameBlender()
        #expect(blender.blend(buffer(luma: 60), buffer(luma: 60, width: 32, height: 18), phase: 0.5) == nil)
    }

    @Test("in-between frames are written in the plain format of the source's bit depth and range")
    func outputFormats() {
        #expect(SlowdownFrameBlender.outputFormat(for: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
                == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(SlowdownFrameBlender.outputFormat(for: kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange)
                == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(SlowdownFrameBlender.outputFormat(for: kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange)
                == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        // The hardware decoder's packed 10-bit format is written as plain 10-bit.
        #expect(SlowdownFrameBlender.outputFormat(for: SlowdownFrameBlender.packed10BitVideoRange)
                == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(SlowdownFrameBlender.outputFormat(for: kCVPixelFormatType_OneComponent8) == nil)
    }

    // MARK: The presenter

    private func presenterFrames(_ landing: SlowdownCrossfade.Landing) -> (SlowdownLandingPresenter.Frame, SlowdownLandingPresenter.Frame) {
        let late = landing.stillFrame - 3 * frame
        return (.init(time: late, buffer: buffer(luma: 60)), .init(time: late + frame, buffer: buffer(luma: 180)))
    }

    @Test("during a landing the presenter is given the cross-fade for the clock's position, a refresh later")
    func presenterBlendsByPosition() throws {
        let landing = plan()
        let presenter = SlowdownLandingPresenter()
        let (current, next) = presenterFrames(landing)
        // Outside a landing: always the frame as it is, and nothing is made.
        #expect(presenter.frame(current: current, next: next, clock: current.time + frame / 2) == nil)
        #expect(!presenter.noteAsked(at: 5))
        #expect(presenter.lastAsked == 5)

        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [])
        #expect(presenter.noteAsked(at: 6))
        // First refresh at the half-way position: not made yet, so the frame as it is.
        #expect(presenter.frame(current: current, next: next, clock: current.time + frame / 2 + 1e-6) == nil)
        presenter.waitForBlend()
        let half = try #require(presenter.frame(current: current, next: next, clock: current.time + frame / 2 + 1e-6))
        #expect(abs(centreLuma(half) - 120) <= 3)
        // The same position again is the same buffer: nothing new is made.
        #expect(presenter.frame(current: current, next: next, clock: current.time + frame / 2 + 2e-6) === half)
        // A later position of the same pair: the earlier cross-fade holds until the new one is ready.
        #expect(presenter.frame(current: current, next: next, clock: current.time + frame * 7 / 8 + 1e-6) === half)
        presenter.waitForBlend()
        let late = try #require(presenter.frame(current: current, next: next, clock: current.time + frame * 7 / 8 + 1e-6))
        #expect(abs(centreLuma(late) - 165) <= 3)
        // The next pair starts from its own frame, never from the old pair's cross-fade.
        let after = SlowdownLandingPresenter.Frame(time: next.time + frame, buffer: buffer(luma: 20))
        #expect(presenter.frame(current: next, next: after, clock: next.time + frame / 2) == nil)
        presenter.waitForBlend()
        // In a pair's first position the frame shows as it is: these test frames are already in
        // the format cross-fades are written in, so there is nothing to match.
        #expect(presenter.frame(current: next, next: after, clock: next.time + frame / 32) == nil)

        let stats = presenter.end()
        #expect(stats.blended == 3)
        #expect(stats.missingNext == 0)
        #expect(presenter.frame(current: current, next: next, clock: current.time + frame / 2) == nil)
    }

    @Test("with no next frame fed, the frame shows as it is and the miss is counted")
    func presenterWithoutANextFrame() {
        let landing = plan()
        let presenter = SlowdownLandingPresenter()
        let (current, _) = presenterFrames(landing)
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [])
        #expect(presenter.frame(current: current, next: nil, clock: current.time + frame / 2) == nil)
        #expect(presenter.frame(current: nil, next: nil, clock: current.time) == nil)
        // At the frame's own time nothing was due.
        #expect(presenter.frame(current: current, next: nil, clock: current.time) == nil)
        #expect(presenter.end().missingNext == 1)
    }

    @Test("frames that cannot be cross-faded fail the landing once and are shown as they are")
    func presenterReportsFailure() {
        let landing = plan()
        let presenter = SlowdownLandingPresenter()
        let late = landing.stillFrame - 3 * frame
        let current = SlowdownLandingPresenter.Frame(time: late, buffer: buffer(luma: 60))
        let other = SlowdownLandingPresenter.Frame(time: late + frame, buffer: buffer(luma: 60, width: 32, height: 18))
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [])
        #expect(presenter.frame(current: current, next: other, clock: late + frame / 2 + 1e-6) == nil)
        presenter.waitForBlend()
        #expect(presenter.hasFailed)
        #expect(presenter.frame(current: current, next: other, clock: late + frame * 3 / 4) == nil)
        #expect(presenter.end().blended == 0)
        // The next landing starts clean.
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [])
        #expect(!presenter.hasFailed)
        presenter.end()
    }

    // MARK: Anchors

    private func anchoredLanding() -> SlowdownCrossfade.Landing {
        SlowdownCrossfade.Landing.plan(now: 10.013, rate: 1.0, nominalDuration: 2.5, anchor: 10.5,
                                       frameDuration: 1.0 / 30.0, power: 2, maxSteps: 32, anchorPairs: 3)!
    }

    @Test("only the last pairs before the stop want anchors")
    func tailPairsWantAnchors() {
        let landing = anchoredLanding()
        func wants(_ pairsBeforeStop: Int, cuts: [Double] = []) -> Bool {
            let previous = landing.stillFrame - Double(pairsBeforeStop) * frame
            return landing.wantsAnchors(previous: previous, next: previous + frame, frameDuration: frame, cuts: cuts)
        }
        #expect(wants(1) && wants(2) && wants(3))
        #expect(!wants(4))
        #expect(!wants(0))          // the pair after the stop
        #expect(!wants(2, cuts: [landing.stillFrame - frame]))
        // Not neighbours, and a landing with anchors switched off.
        #expect(!landing.wantsAnchors(previous: landing.stillFrame - 2 * frame, next: landing.stillFrame,
                                      frameDuration: frame, cuts: []))
        #expect(!plan().wantsAnchors(previous: plan().stillFrame - frame, next: plan().stillFrame,
                                     frameDuration: frame, cuts: []))
    }

    @Test("a moment in an anchored pair lies between its two nearest pictures")
    func anchorSegments() {
        #expect(SlowdownCrossfade.Landing.anchorSegment(phase: 0, anchors: 3).segment == 0)
        let early = SlowdownCrossfade.Landing.anchorSegment(phase: 0.1, anchors: 3)
        #expect(early.segment == 0 && abs(early.local - 0.4) < 1e-9)
        let late = SlowdownCrossfade.Landing.anchorSegment(phase: 0.6, anchors: 3)
        #expect(late.segment == 2 && abs(late.local - 0.4) < 1e-9)
        let last = SlowdownCrossfade.Landing.anchorSegment(phase: 0.999, anchors: 3)
        #expect(last.segment == 3 && last.local < 1)
        // One anchor: two halves.
        let single = SlowdownCrossfade.Landing.anchorSegment(phase: 0.75, anchors: 1)
        #expect(single.segment == 1 && abs(single.local - 0.5) < 1e-9)
        #expect(SlowdownCrossfade.anchorPhases(count: 3) == [0.25, 0.5, 0.75])
        #expect(SlowdownCrossfade.anchorPhases(count: 0).isEmpty)
    }

    @Test("a pair gets more anchor pictures the longer it is on screen")
    func anchorPicturesFollowTheGap() {
        let landing = anchoredLanding()
        let counts = (1...6).map { landing.anchorCount(pairsBeforeStill: $0, frameDuration: frame) }
        // The last pair is shown for most of a second and gets the most; the ones a few before
        // it are shown for a tenth of a second and get the fewest, which is three: fewer would
        // not be any quicker to make.
        #expect(counts[0] == SlowdownCrossfade.maxAnchorsPerPair)
        #expect(SlowdownCrossfade.maxAnchorsPerPair == 6)
        #expect(SlowdownCrossfade.minAnchorsPerPair == 3)
        #expect(counts[5] == 3)
        #expect(zip(counts, counts.dropFirst()).allSatisfy { $0 >= $1 })
        #expect(counts.allSatisfy { $0 >= 3 && $0 <= SlowdownCrossfade.maxAnchorsPerPair })
        // No cross-fade between neighbouring pictures lasts longer than the limit, unless the
        // pair already has the most pictures allowed.
        for pair in 1...6 where counts[pair - 1] < SlowdownCrossfade.maxAnchorsPerPair {
            let shown = landing.wallTime(contentBeforeStill: Double(pair - 1) * frame)
                - landing.wallTime(contentBeforeStill: Double(pair) * frame)
            #expect(shown / Double(counts[pair - 1] + 1) <= SlowdownCrossfade.anchorSegmentSeconds + 1e-9)
        }
        // By a frame's time, the same answer.
        #expect(landing.anchorCount(previous: landing.stillFrame - 2 * frame, frameDuration: frame) == counts[1])
        // Past four pictures a pair costs a little more.
        #expect(SlowdownCrossfade.anchorCostFactor(count: 3) == 1)
        #expect(abs(SlowdownCrossfade.anchorCostFactor(count: 6) - 1.2) < 1e-9)
    }

    /// Stands in for VideoToolbox: every anchor is a flat picture of one brightness, far from
    /// what a cross-fade of the two frames would give, so the tests can tell which was used.
    private func fakeAnchors(luma: UInt8, fails: Bool = false) -> SlowdownAnchorSource {
        SlowdownAnchorSource(begin: { _ in true },
                             make: { [self] _, _, phases in fails ? nil : (phases.map { _ in buffer(luma: luma) }, 0.1) },
                             end: {})
    }

    @Test("a tail pair is shown from its anchors once they are ready, and cross-faded until then")
    func presenterUsesAnchors() async throws {
        let landing = anchoredLanding()
        let presenter = SlowdownLandingPresenter(anchors: fakeAnchors(luma: 100))
        let start = landing.stillFrame - 2 * frame
        let current = SlowdownLandingPresenter.Frame(time: start, buffer: buffer(luma: 40))
        let next = SlowdownLandingPresenter.Frame(time: start + frame, buffer: buffer(luma: 200))
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: current.buffer)

        // A pair well before the tail is not offered for anchors at all.
        let body = SlowdownLandingPresenter.Frame(time: landing.stillFrame - 10 * frame, buffer: buffer(luma: 40))
        presenter.offer(previous: body, next: .init(time: body.time + frame, buffer: buffer(luma: 200)))
        await presenter.waitForMakers()

        presenter.offer(previous: current, next: next)
        presenter.offer(previous: current, next: next)      // offered twice, made once
        await presenter.waitForMakers()

        // 0.6 of the way: between two anchors, both 100. A cross-fade of the two frames would
        // be 136.
        let clock = start + frame * 0.6 + 1e-6
        _ = presenter.frame(current: current, next: next, clock: clock)
        presenter.waitForBlend()
        let shown = try #require(presenter.frame(current: current, next: next, clock: clock))
        #expect(abs(centreLuma(shown) - 100) <= 3)
        // An eighth of the way: part of the way from the first frame (40) to the first anchor
        // (100), by how many anchors this pair has.
        let early = start + frame * 0.125 + 1e-6
        _ = presenter.frame(current: current, next: next, clock: early)
        presenter.waitForBlend()
        let first = try #require(presenter.frame(current: current, next: next, clock: early))
        let anchors = landing.anchorCount(previous: start, frameDuration: frame)
        let place = SlowdownCrossfade.Landing.anchorSegment(phase: 0.125, anchors: anchors)
        #expect(place.segment == 0)
        #expect(abs(Double(centreLuma(first)) - (40 + place.local * 60)) <= 4)

        let stats = presenter.end()
        #expect(stats.anchorsWanted == 1)
        #expect(stats.anchorsMade == 1)
        #expect(stats.anchorPictures == anchors)
        #expect(stats.beforeAnchors == 0)
    }

    @Test("a pair whose anchors cannot be made is cross-faded, and no more are asked for")
    func presenterWithoutAnchors() async throws {
        let landing = anchoredLanding()
        let presenter = SlowdownLandingPresenter(anchors: fakeAnchors(luma: 100, fails: true))
        let start = landing.stillFrame - 2 * frame
        let current = SlowdownLandingPresenter.Frame(time: start, buffer: buffer(luma: 40))
        let next = SlowdownLandingPresenter.Frame(time: start + frame, buffer: buffer(luma: 200))
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: current.buffer)
        presenter.offer(previous: current, next: next)
        await presenter.waitForMakers()
        presenter.offer(previous: next, next: .init(time: next.time + frame, buffer: buffer(luma: 40)))
        await presenter.waitForMakers()

        let clock = start + frame * 0.5 + 1e-6
        _ = presenter.frame(current: current, next: next, clock: clock)
        presenter.waitForBlend()
        let shown = try #require(presenter.frame(current: current, next: next, clock: clock))
        #expect(abs(centreLuma(shown) - 120) <= 3)
        #expect(!presenter.hasFailed)
        let stats = presenter.end()
        #expect(stats.anchorsWanted == 1)
        #expect(stats.anchorsMade == 0)
    }

    @Test("with anchors switched off, nothing is offered")
    func presenterAnchorsOff() async {
        let presenter = SlowdownLandingPresenter(anchors: fakeAnchors(luma: 100))
        let landing = plan()        // anchorPairs 0
        let current = SlowdownLandingPresenter.Frame(time: landing.stillFrame - frame, buffer: buffer(luma: 40))
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: current.buffer)
        presenter.offer(previous: current, next: .init(time: landing.stillFrame, buffer: buffer(luma: 200)))
        await presenter.waitForMakers()
        #expect(presenter.end().anchorsWanted == 0)
    }

    @Test("a pre-loaded anchor maker stays ready through the landing and is let go once after it")
    func presenterPreloadsAnchors() async {
        let calls = OSAllocatedUnfairLock(initialState: (begins: 0, ends: 0))
        let source = SlowdownAnchorSource(begin: { _ in calls.withLock { $0.begins += 1 }; return true },
                                          make: { _, _, _ in nil },
                                          end: { calls.withLock { $0.ends += 1 } })
        let presenter = SlowdownLandingPresenter(anchors: source)
        let sample = buffer(luma: 40)

        // Nothing prepared: nothing to let go.
        presenter.releaseMaker()
        await presenter.waitForMakers()
        #expect(calls.withLock { $0.ends } == 0)

        // Pre-loaded, then playback paused another way: let go once.
        presenter.prepareAnchors(sample: sample)
        presenter.releaseMaker()
        presenter.releaseMaker()
        await presenter.waitForMakers()
        #expect(calls.withLock { $0.begins } == 1)
        #expect(calls.withLock { $0.ends } == 1)

        // Pre-loaded, then a landing: kept through it (not let go mid-landing), let go at its end.
        presenter.prepareAnchors(sample: sample)
        presenter.begin(anchoredLanding(), frameDuration: frame, refresh: 60, cuts: [], sample: sample)
        presenter.releaseMaker()
        await presenter.waitForMakers()
        #expect(calls.withLock { $0.ends } == 1)
        presenter.end()
        await presenter.waitForMakers()
        #expect(calls.withLock { $0.ends } == 2)
        // The landing did not ask again: the maker counts its users, and the pre-load had asked.
        #expect(calls.withLock { $0.begins } == 2)
        // A landing with nothing pre-loaded gets the maker ready itself, and lets it go.
        presenter.begin(anchoredLanding(), frameDuration: frame, refresh: 60, cuts: [], sample: sample)
        presenter.end()
        await presenter.waitForMakers()
        #expect(calls.withLock { $0.begins } == 3)
        #expect(calls.withLock { $0.ends } == 3)
    }

    // MARK: How many anchor pairs

    @Test("fewer anchor pairs fit as a pair's anchors take longer")
    func anchorPairsFitTheMac() {
        let landing = anchoredLanding()     // 2.5 s, quadratic
        func fit(_ cost: Double, cap: Int = 6, readyAfter: Double = 0) -> Int {
            landing.anchorPairsThatFit(cap: cap, pairCost: cost, readyAfter: readyAfter, feedLead: 0.089, frameDuration: frame)
        }
        // A fast Mac gets every pair asked for, a slow one only the last, a very slow one none.
        #expect(fit(0.06) == 6)
        #expect((2...5).contains(fit(0.15)))
        #expect(fit(0.25) <= 2 && fit(0.25) >= 1)
        #expect(fit(2.0) == 0)
        // Two displays sharing: each pair takes twice as long, so each display gets fewer.
        #expect(fit(0.11 * 2) < fit(0.11))
        #expect(fit(0.11 * 2) >= 1)
        // Never more than the setting allows, and never more pairs for a slower Mac.
        #expect(fit(0.06, cap: 3) == 3)
        #expect(fit(0.1, cap: 0) == 0)
        var previous = 6
        for cost in stride(from: 0.05, through: 0.6, by: 0.01) {
            let pairs = fit(cost)
            #expect(pairs <= previous)
            previous = pairs
        }
        // A maker that is not ready until late in the landing leaves room for fewer.
        #expect(fit(0.1, readyAfter: 1.6) < fit(0.1))
        #expect(fit(0.1, readyAfter: 5) == 0)
    }

    @Test("the landing's clock position gives the wall time, for the anchor budget")
    func wallTimeFollowsTheCurve() {
        let landing = anchoredLanding()
        #expect(landing.wallTime(contentBeforeStill: landing.stillFrame - landing.start) == 0)
        #expect(landing.wallTime(contentBeforeStill: 100) == 0)
        #expect(abs(landing.wallTime(contentBeforeStill: 0) - landing.duration) < 1e-9)
        // The last pair starts being shown well over a second in, and each earlier one sooner.
        let last = landing.wallTime(contentBeforeStill: frame), before = landing.wallTime(contentBeforeStill: 2 * frame)
        #expect(last > 1.5 && before < last)
    }

    @Test("some setups get no anchors whatever the timing")
    func anchorGates() {
        let gigabyte: UInt64 = 1 << 30
        let fourK = 3840 * 2160, hd = 1920 * 1080
        func blocked(lowPower: Bool = false, thermal: Bool = false, memory: UInt64 = 32 << 30,
                     pixels: Int = 3840 * 2160) -> Bool {
            SlowdownCrossfade.anchorsBlocked(lowPower: lowPower, thermalPressure: thermal, memory: memory,
                                             pixels: pixels) != nil
        }
        #expect(!blocked())
        #expect(blocked(lowPower: true))
        #expect(blocked(thermal: true))
        // 4K needs a 16 GB Mac; 1080p an 8 GB one.
        #expect(blocked(memory: 8 * gigabyte, pixels: fourK))
        #expect(!blocked(memory: 16 * gigabyte, pixels: fourK))
        #expect(!blocked(memory: 8 * gigabyte, pixels: hd))
        #expect(blocked(memory: 4 * gigabyte, pixels: hd))
    }

    @Test("a landing whose anchors came late holds a pair back; clean landings win it back")
    func presenterLearnsFromLandings() async throws {
        // Anchors that take a while, so refreshes can be asked for before they exist.
        let slow = SlowdownAnchorSource(begin: { _ in true },
                                        make: { [self] _, _, phases in
                                            try? await Task.sleep(nanoseconds: 60_000_000)
                                            return (phases.map { _ in buffer(luma: 100) }, 0.06)
                                        }, end: {})
        let presenter = SlowdownLandingPresenter(anchors: slow)
        let landing = anchoredLanding()
        let start = landing.stillFrame - 2 * frame
        let current = SlowdownLandingPresenter.Frame(time: start, buffer: buffer(luma: 40))
        let next = SlowdownLandingPresenter.Frame(time: start + frame, buffer: buffer(luma: 200))
        #expect(presenter.anchorExperience.pairCost == nil)
        #expect(!presenter.anchorsReady)

        func land(late: Bool, landed: Bool = true) async {
            presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: current.buffer)
            presenter.offer(previous: current, next: next)
            if late {
                // The pair is on screen while its anchors are still being made.
                // Each picture at a position of its own, and each asked for by two windows: a
                // picture counts once however many windows show it.
                let asks = SlowdownLandingPresenter.latePicturesAllowed + 1
                for ask in 1...asks {
                    let clock = start + frame * Double(ask) / Double(asks + 1)
                    _ = presenter.frame(current: current, next: next, clock: clock)
                    _ = presenter.frame(current: current, next: next, clock: clock)
                }
            }
            await presenter.waitForMakers()
            presenter.end(landed: landed)
        }

        await land(late: false)
        let cost = try #require(presenter.anchorExperience.pairCost)
        #expect(cost > 0.04 && cost < 0.5)
        #expect(presenter.anchorExperience.heldBack == 0)

        // A landing cut short teaches nothing.
        await land(late: true, landed: false)
        #expect(presenter.anchorExperience.heldBack == 0)

        await land(late: true)
        #expect(presenter.anchorExperience.heldBack == 1)
        for _ in 1..<SlowdownLandingPresenter.cleanLandingsToRecover { await land(late: false) }
        #expect(presenter.anchorExperience.heldBack == 1)
        await land(late: false)
        #expect(presenter.anchorExperience.heldBack == 0)
    }

    // MARK: The warp

    private func warpedLanding(level: Int = 0) -> SlowdownCrossfade.Landing {
        var landing = SlowdownCrossfade.Landing.plan(now: 10.013, rate: 1.0, nominalDuration: 2.0, anchor: 10.5,
                                                     frameDuration: 1.0 / 30.0, power: 2, maxSteps: 64)!
        landing.warpFromSeconds = SlowdownCrossfade.warpLevelSeconds[level]
        return landing
    }

    @Test("a level warps the pairs shown long enough: all of them, or all but the fast start")
    func warpLevelsDrawTheLine() {
        func warped(level: Int) -> [Int] {
            let landing = warpedLanding(level: level)
            return (1...20).filter { pair in
                let previous = landing.stillFrame - Double(pair) * frame
                return landing.wantsWarp(previous: previous, next: previous + frame, frameDuration: frame, cuts: [])
            }
        }
        // Counting back from the stop: level 0 takes every pair of the landing, level 1 leaves
        // out the nine shown for under three refreshes, level 2 keeps the last four.
        #expect(warped(level: 0) == Array(1...20))
        #expect(warped(level: 1) == Array(1...11))
        #expect(warped(level: 2) == Array(1...4))
        let landing = warpedLanding()
        // The last pair is on screen for most of a second, an early one for about a frame's
        // time, and each for longer than the one before it.
        #expect(landing.secondsOnScreen(pairsBeforeStill: 1, frameDuration: frame) > 0.6)
        #expect(abs(landing.secondsOnScreen(pairsBeforeStill: 19, frameDuration: frame) - frame) < 0.006)
        let shown = (1...19).map { landing.secondsOnScreen(pairsBeforeStill: $0, frameDuration: frame) }
        #expect(zip(shown, shown.dropFirst()).allSatisfy { $0 > $1 })
        // Not across a pass or clip boundary, not after the stop, not without the warp.
        let last = landing.stillFrame - frame
        #expect(!landing.wantsWarp(previous: last, next: landing.stillFrame, frameDuration: frame, cuts: [landing.stillFrame]))
        #expect(!landing.wantsWarp(previous: landing.stillFrame, next: landing.stillFrame + frame, frameDuration: frame, cuts: []))
        #expect(!plan().wantsWarp(previous: plan().stillFrame - frame, next: plan().stillFrame, frameDuration: frame, cuts: []))
    }

    @Test("the level a landing starts at follows what a motion estimate costs and how many displays share it")
    func warpLevelFollowsTheCost() {
        func level(_ cost: Double, sharers: Int = 1) -> Int {
            SlowdownCrossfade.warpLevel(estimateCost: cost, sharers: sharers, firstPair: frame)
        }
        // A pair's whole time on screen is the most an estimate may take: one per new pair.
        #expect(level(0.012) == 0)
        #expect(level(0.030) == 0)
        #expect(level(0.040) == 1)
        #expect(level(0.060) == 2)
        #expect(level(0.012, sharers: 2) == 0)
        #expect(level(0.022, sharers: 2) == 1)
        #expect(level(0.030, sharers: 2) == 2)
        // Frames fed ahead of the clock are headroom, an eighth of the lead at each fast pair.
        func led(_ cost: Double, _ lead: Double?) -> Int {
            SlowdownCrossfade.warpLevel(estimateCost: cost, sharers: 1, firstPair: frame, lead: lead)
        }
        #expect(led(0.038, nil) == 1)
        #expect(led(0.038, 0.090) == 0)
        #expect(led(0.050, 0.090) == 1)
        #expect(led(0.038, 0.018) == 1)              // a feed that is barely ahead gives little
        #expect(led(0.038, -0.4) == 1)               // and one that is behind gives none
        // A wallpaper playing slowly shows its first pair for longer, so everything fits.
        #expect(SlowdownCrossfade.warpLevel(estimateCost: 0.022, sharers: 1, firstPair: frame / 0.125) == 0)
        #expect(SlowdownCrossfade.warpBlocked(lowPower: false, thermalPressure: false, memory: 8 << 30) == nil)
        #expect(SlowdownCrossfade.warpBlocked(lowPower: true, thermalPressure: false, memory: 32 << 30) != nil)
        #expect(SlowdownCrossfade.warpBlocked(lowPower: false, thermalPressure: true, memory: 32 << 30) != nil)
        #expect(SlowdownCrossfade.warpBlocked(lowPower: false, thermalPressure: false, memory: 4 << 30) != nil)
    }

    @Test("the maker is pre-loaded once per stretch of playback, two seconds in, at any speed")
    func preloadIsDueOnce() {
        var preload = SlowdownCrossfade.Preload()
        func due(now: Double, rate: Double) -> Bool { preload.due(now: now, rate: rate) }
        // Frames fed while the clock is stopped start nothing.
        #expect(!due(now: 10, rate: 0))
        #expect(!due(now: 20, rate: 0))
        // A wallpaper at an eighth of full speed counts like any playback.
        #expect(!due(now: 100, rate: 0.125))
        #expect(!due(now: 101.9, rate: 0.125))
        #expect(due(now: 102, rate: 0.125))
        #expect(!due(now: 103, rate: 1))
        #expect(!due(now: 500, rate: 1))
        // A pause or a resume starts a new stretch.
        preload.reset()
        #expect(preload == SlowdownCrossfade.Preload())
        #expect(!due(now: 600, rate: 1))
        #expect(!due(now: 600.3, rate: 1))      // a quick stop is over long before
        preload.reset()
        #expect(!due(now: 900, rate: 1))
        #expect(due(now: 902.5, rate: 1))
    }

    @Test("after the pre-load, a keep-warm estimate is due every few seconds of the stretch")
    func keepWarmIsDueAfterThePreload() {
        var preload = SlowdownCrossfade.Preload()
        func due(now: Double, rate: Double) -> Bool { preload.due(now: now, rate: rate) }
        func warm(now: Double, rate: Double = 1) -> Bool { preload.keepWarmDue(now: now, rate: rate) }
        let every = SlowdownCrossfade.Preload.keepWarmEvery
        // Nothing to keep warm before the pre-load.
        #expect(!warm(now: 100))
        #expect(!due(now: 100, rate: 1))
        #expect(!warm(now: 100 + every + 1))
        #expect(due(now: 110, rate: 1))
        // Counted from the pre-load, then from each estimate.
        #expect(!warm(now: 110 + every - 0.1))
        #expect(warm(now: 110 + every))
        #expect(!warm(now: 110 + every + 0.1))
        #expect(!warm(now: 110 + 2 * every, rate: 0))      // not while the clock is stopped
        #expect(warm(now: 110 + 2 * every, rate: 0.125))
        // A pause or a resume starts over.
        preload.reset()
        #expect(!warm(now: 500))
        // Estimates this far apart were measured fast; a minute apart they were not.
        #expect(every >= 2 && every <= 6)
    }

    @Test("a keep-warm estimate is made by the pre-loaded warp only, one at a time, and never during a landing")
    func presenterKeepsTheWarpWarm() async {
        let warmed = OSAllocatedUnfairLock(initialState: 0)
        var source = fakeMotion(luma: 100)
        source.keepWarm = { _, _ in
            try? await Task.sleep(nanoseconds: 20_000_000)
            warmed.withLock { $0 += 1 }
            return 0.03
        }
        let presenter = SlowdownLandingPresenter(motion: source)
        let first = buffer(luma: 40), second = buffer(luma: 200)
        // Not pre-loaded: nothing to keep warm.
        presenter.keepWarm(previous: first, next: second)
        await presenter.waitForMakers()
        #expect(warmed.withLock { $0 } == 0)
        presenter.prepareWarp(sample: first)
        await presenter.waitForMakers()
        // Two asks while the first is still running make one estimate.
        presenter.keepWarm(previous: first, next: second)
        presenter.keepWarm(previous: first, next: second)
        await presenter.waitForMakers()
        #expect(warmed.withLock { $0 } == 1)
        presenter.keepWarm(previous: first, next: second)
        await presenter.waitForMakers()
        #expect(warmed.withLock { $0 } == 2)
        let stats = presenter.takeWarmStats()
        #expect(stats.count == 2 && stats.slowest == 0.03)
        #expect(presenter.takeWarmStats().count == 0)
        // A landing's estimates are its own.
        let landing = warpedLanding()
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: first)
        presenter.keepWarm(previous: first, next: second)
        await presenter.waitForMakers()
        #expect(warmed.withLock { $0 } == 2)
        #expect(presenter.end().motionMade == 0)
        // The landing let the maker go.
        presenter.keepWarm(previous: first, next: second)
        await presenter.waitForMakers()
        #expect(warmed.withLock { $0 } == 2)
    }

    @Test("a Mac without VideoToolbox's motion estimation or interpolation gets neither, with no attempt")
    func unsupportedMacsAreBlocked() {
        #expect(SlowdownCrossfade.warpBlocked(lowPower: false, thermalPressure: false, memory: 32 << 30, opticalFlow: false) != nil)
        #expect(SlowdownCrossfade.warpBlocked(lowPower: false, thermalPressure: false, memory: 32 << 30, opticalFlow: true) == nil)
        #expect(SlowdownCrossfade.anchorsBlocked(lowPower: false, thermalPressure: false, memory: 32 << 30, pixels: 1920 * 1080,
                                                 frameRateConversion: false) != nil)
        #expect(SlowdownCrossfade.anchorsBlocked(lowPower: false, thermalPressure: false, memory: 32 << 30, pixels: 1920 * 1080,
                                                 frameRateConversion: true) == nil)
    }

    @Test("a motion session opened for one video estimates frames of another size and bit depth")
    func motionSessionTakesOtherFrames() async throws {
        // The real maker, where this Mac has VideoToolbox's motion estimation and Metal.
        let source = SlowdownWarpMaker().source
        guard SlowdownCrossfade.opticalFlowSupported,
              await source.begin(buffer(luma: 60, width: 1920, height: 1080)) else { return }
        // Where the session opens but cannot estimate even its own frames (a virtual machine,
        // say), there is nothing to learn here about other frames.
        guard await source.estimate(buffer(luma: 60, width: 1920, height: 1080),
                                    buffer(luma: 90, width: 1920, height: 1080)) != nil else {
            await source.end()
            return
        }
        // The playlist moved on to a smaller 10-bit video, or another display plays one.
        let tenBit = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let first = buffer(luma: 60, width: 1280, height: 720, format: tenBit)
        let second = buffer(luma: 90, width: 1280, height: 720, format: tenBit)
        let made = try #require(await source.estimate(first, second))
        #expect(CVPixelBufferGetWidth(made.motion.first) == 1280 && CVPixelBufferGetHeight(made.motion.first) == 720)
        #expect(CVPixelBufferGetPixelFormatType(made.motion.first) == tenBit)
        let picture = try #require(source.warp(made.motion, 0.5))
        #expect(CVPixelBufferGetWidth(picture) == 1280 && CVPixelBufferGetHeight(picture) == 720)
        // And one of another shape altogether.
        let wide = try #require(await source.estimate(buffer(luma: 60, width: 1920, height: 800), buffer(luma: 90, width: 1920, height: 800)))
        #expect(CVPixelBufferGetHeight(try #require(source.warp(wide.motion, 0.5))) == 800)
        // Two displays' pairs in turn, each pair starting on the frame the one before ended on:
        // every picture is still its own video's.
        let a = [60, 90, 120].map { buffer(luma: UInt8($0), width: 1280, height: 720) }
        let b = [200, 180, 160].map { buffer(luma: UInt8($0), width: 640, height: 360) }
        for index in 0..<2 {
            let ours = try #require(await source.estimate(a[index], a[index + 1]))
            let theirs = try #require(await source.estimate(b[index], b[index + 1]))
            #expect(CVPixelBufferGetWidth(ours.motion.first) == 1280 && CVPixelBufferGetWidth(theirs.motion.first) == 640)
            #expect(abs(centreLuma(ours.motion.first) - (60 + 30 * index)) <= 2)
            #expect(abs(centreLuma(theirs.motion.second) - (180 - 20 * index)) <= 2)
        }
        await source.end()
    }

    @Test("the anchors' session is opened again when the playlist moves to a video of another size")
    func anchorSessionFollowsTheVideo() async throws {
        // The real maker, where this Mac has VideoToolbox's frame interpolation.
        let source = SlowdownAnchorMaker().source
        guard SlowdownCrossfade.frameRateConversionSupported,
              await source.begin(buffer(luma: 60, width: 640, height: 360)) else { return }
        guard await source.make(buffer(luma: 60, width: 640, height: 360), buffer(luma: 90, width: 640, height: 360), [0.5]) != nil else {
            await source.end()
            return
        }
        // Pre-loaded for one video; the landing comes during the next, which is smaller.
        let made = try #require(await source.make(buffer(luma: 60, width: 480, height: 270),
                                                  buffer(luma: 90, width: 480, height: 270), [0.25, 0.75]))
        #expect(made.pictures.count == 2)
        #expect(CVPixelBufferGetWidth(made.pictures[0]) == 480 && CVPixelBufferGetHeight(made.pictures[0]) == 270)
        // The same for one of another bit depth, and the reopening is not in the pair's cost.
        let tenBit = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let deep = try #require(await source.make(buffer(luma: 60, width: 480, height: 270, format: tenBit),
                                                  buffer(luma: 90, width: 480, height: 270, format: tenBit), [0.5]))
        #expect(CVPixelBufferGetPixelFormatType(deep.pictures[0]) == tenBit)
        let again = try #require(await source.make(buffer(luma: 60, width: 480, height: 270, format: tenBit),
                                                   buffer(luma: 90, width: 480, height: 270, format: tenBit), [0.5]))
        #expect(deep.seconds < again.seconds * 20 + 0.5)
        await source.end()
        guard await source.begin(buffer(luma: 60, width: 480, height: 270)) else { return }
        // While another display uses the session it stays as it is, and that pair goes without.
        #expect(await source.begin(buffer(luma: 60, width: 480, height: 270)))
        #expect(await source.make(buffer(luma: 60, width: 640, height: 360), buffer(luma: 90, width: 640, height: 360), [0.5]) == nil)
        await source.end()
        await source.end()
    }

    @Test("two windows asking on every refresh, their displays out of step, count as one refresh")
    func asksCountOncePerRefresh() {
        let presenter = SlowdownLandingPresenter()
        let landing = warpedLanding()
        let start = landing.stillFrame - 2 * frame
        let current = SlowdownLandingPresenter.Frame(time: start, buffer: buffer(luma: 40))
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: nil)
        // No next frame fed, mid-pair: each refresh is one "without a next frame".
        for refresh in 0..<3 {
            let now = 1000 + Double(refresh) / 60
            // The second window's display refreshes 9 ms after the first's.
            for window in 0..<2 {
                _ = presenter.noteAsked(at: now + Double(window) * 0.009)
                _ = presenter.frame(current: current, next: nil, clock: start + frame / 2)
            }
        }
        let stats = presenter.end()
        #expect(stats.asked == 3)
        #expect(stats.missingNext == 3)
    }

    @Test("a landing warps at the level its cost, its history or a setting calls for, and says why")
    func landingChoosesItsWarpLevel() {
        func choose(blocked: String? = nil, readable: Bool = true, forced: Int? = nil, cost: Double? = 0.012,
                    learned: Int = 0, sharers: Int = 1, preloaded: Bool = true) -> (fromSeconds: Double?, note: String) {
            SlowdownCrossfade.chooseWarp(blocked: blocked, readable: readable, forced: forced, estimateCost: cost,
                                         learnedLevel: learned, sharers: sharers, firstPair: frame, preloaded: preloaded)
        }
        let levels = SlowdownCrossfade.warpLevelSeconds
        #expect(choose().fromSeconds == levels[0])
        #expect(choose().note.contains("every pair"))
        #expect(choose(cost: 0.040).fromSeconds == levels[1])
        // Nothing measured yet: the guess, which fits every pair.
        #expect(choose(cost: nil).fromSeconds == levels[0])
        #expect(choose(cost: nil).note.contains("guessed"))
        // Earlier landings ended up higher than the cost alone asks for.
        #expect(choose(learned: 2).fromSeconds == levels[2])
        #expect(choose(learned: 2).note.contains("after late estimates"))
        #expect(choose(cost: 0.060, learned: 1).fromSeconds == levels[2])
        #expect(!choose(cost: 0.060, learned: 1).note.contains("after late estimates"))
        // A setting wins over both, and a level out of range is brought back in.
        #expect(choose(forced: 0, cost: 0.040, learned: 2).fromSeconds == levels[0])
        #expect(choose(forced: 9).fromSeconds == levels[2])
        #expect(choose(forced: -1).fromSeconds == levels[0])
        #expect(choose(forced: 1).note.contains("set by hand"))
        #expect(choose(cost: 0.022, sharers: 2).fromSeconds == levels[1])
        #expect(choose(sharers: 2).note.contains("shared by 2 displays"))
        // The feed's lead is passed on and named.
        let fed = SlowdownCrossfade.chooseWarp(blocked: nil, readable: true, forced: nil, estimateCost: 0.038, learnedLevel: 0,
                                               sharers: 1, firstPair: frame, preloaded: true, lead: 0.090)
        #expect(fed.fromSeconds == levels[0] && fed.note.contains("fed 90 ms ahead"))
        #expect(choose(preloaded: false).note.contains("not pre-loaded"))
        // No warp at all, whatever a setting says.
        #expect(choose(blocked: "Low Power Mode", forced: 0).fromSeconds == nil)
        #expect(choose(blocked: "Low Power Mode").note == "no warp: Low Power Mode")
        #expect(choose(readable: false, forced: 0).fromSeconds == nil)
    }

    private func zeroMap() -> CVPixelBuffer {
        let map = SlowdownFrameBlender.newBuffer(width: 24, height: 14, format: kCVPixelFormatType_TwoComponent16Half)!
        CVPixelBufferLockBaseAddress(map, [])
        memset(CVPixelBufferGetBaseAddress(map), 0, CVPixelBufferGetBytesPerRow(map) * CVPixelBufferGetHeight(map))
        CVPixelBufferUnlockBaseAddress(map, [])
        return map
    }

    @Test("with no motion the warp is the plain mix of the two frames, in the frames' own format")
    func warperMixesTheFrames() throws {
        let warper = try #require(SlowdownWarper())
        let blender = SlowdownFrameBlender()
        // Copies Metal can read, as the motion maker hands them over.
        let first = try #require(blender.freshCopy(buffer(luma: 40))), second = try #require(blender.freshCopy(buffer(luma: 200)))
        let motion = SlowdownMotion(first: first, second: second, forward: zeroMap(), backward: zeroMap())
        let quarter = try #require(warper.warp(motion, phase: 0.25))
        #expect(abs(centreLuma(quarter) - 80) <= 3)
        #expect(abs(centreLuma(try #require(warper.warp(motion, phase: 0))) - 40) <= 2)
        #expect(abs(centreLuma(try #require(warper.warp(motion, phase: 1))) - 200) <= 2)
        #expect(CVPixelBufferGetPixelFormatType(quarter) == CVPixelBufferGetPixelFormatType(first))
        #expect(CVPixelBufferGetWidth(quarter) == 64 && CVPixelBufferGetHeight(quarter) == 36)
        // The frames it read are untouched.
        #expect(centreLuma(first) == 40 && centreLuma(second) == 200)
    }

    @Test("the warp reads plain 8- and 10-bit frames and nothing else")
    func warperFormats() {
        #expect(SlowdownWarper.planeFormats(for: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) == [.r8Unorm, .rg8Unorm])
        #expect(SlowdownWarper.planeFormats(for: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange) == [.r16Unorm, .rg16Unorm])
        #expect(SlowdownWarper.planeFormats(for: SlowdownFrameBlender.packed10BitVideoRange) == nil)
        #expect(SlowdownWarper.planeFormats(for: kCVPixelFormatType_32BGRA) == nil)
    }

    /// Stands in for VideoToolbox and Metal: the "warp" of any pair is a flat picture of one
    /// brightness, far from a cross-fade of the two frames.
    private func fakeMotion(luma: UInt8, delay: UInt64 = 0, calls: OSAllocatedUnfairLock<(begins: Int, ends: Int)>? = nil) -> SlowdownMotionSource {
        SlowdownMotionSource(
            begin: { _ in calls?.withLock { $0.begins += 1 }; return true },
            estimate: { [self] previous, next in
                if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                return (SlowdownMotion(first: previous, second: next, forward: zeroMap(), backward: zeroMap()), 0.02)
            },
            warp: { [self] _, _ in buffer(luma: luma) },
            end: { calls?.withLock { $0.ends += 1 } })
    }

    @Test("a pair with its motion is shown warped; one without is cross-faded")
    func presenterWarps() async throws {
        let landing = warpedLanding()
        let presenter = SlowdownLandingPresenter(motion: fakeMotion(luma: 100))
        let start = landing.stillFrame - 2 * frame
        let current = SlowdownLandingPresenter.Frame(time: start, buffer: buffer(luma: 40))
        let next = SlowdownLandingPresenter.Frame(time: start + frame, buffer: buffer(luma: 200))
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: current.buffer)
        presenter.offer(previous: current, next: next)
        presenter.offer(previous: current, next: next)
        await presenter.waitForMakers()

        let clock = start + frame * 0.5 + 1e-6
        _ = presenter.frame(current: current, next: next, clock: clock)
        presenter.waitForBlend()
        let shown = try #require(presenter.frame(current: current, next: next, clock: clock))
        #expect(abs(centreLuma(shown) - 100) <= 3)     // a cross-fade would be 120
        // At the frame's own time: the frame, as the warp holds it.
        let atFrame = try #require(presenter.frame(current: current, next: next, clock: start))
        #expect(centreLuma(atFrame) == 40)

        // The next pair was never offered: cross-faded.
        let after = SlowdownLandingPresenter.Frame(time: next.time + frame, buffer: buffer(luma: 40))
        _ = presenter.frame(current: next, next: after, clock: next.time + frame * 0.5 + 1e-6)
        presenter.waitForBlend()
        let faded = try #require(presenter.frame(current: next, next: after, clock: next.time + frame * 0.5 + 1e-6))
        #expect(abs(centreLuma(faded) - 120) <= 3)

        let stats = presenter.end()
        #expect(stats.motionWanted == 1)
        #expect(stats.motionMade == 1)
        #expect(stats.warped == 1)
        #expect(stats.beforeMotion == 0)
        #expect(stats.anchorsWanted == 0)
    }

    @Test("a picture shown before its motion was ready counts once, however many windows show it")
    func latePicturesCountOncePerPosition() async {
        let presenter = SlowdownLandingPresenter(motion: fakeMotion(luma: 100, delay: 60_000_000))
        let landing = warpedLanding()
        let start = landing.stillFrame - 2 * frame
        let current = SlowdownLandingPresenter.Frame(time: start, buffer: buffer(luma: 40))
        let next = SlowdownLandingPresenter.Frame(time: start + frame, buffer: buffer(luma: 200))
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: current.buffer)
        presenter.offer(previous: current, next: next)
        // Two displays showing one video: each of their windows asks on every refresh.
        for clock in [start + frame * 0.25, start + frame * 0.75] {
            _ = presenter.frame(current: current, next: next, clock: clock)
            _ = presenter.frame(current: current, next: next, clock: clock)
        }
        await presenter.waitForMakers()
        #expect(presenter.end().beforeMotion == 2)
    }

    @Test("pictures shown before their motion at the very start of a landing are not counted")
    func startUpLatenessIsNotCounted() async {
        let presenter = SlowdownLandingPresenter(motion: fakeMotion(luma: 100, delay: 60_000_000))
        let landing = warpedLanding()
        let start = landing.stillFrame - 2 * frame
        let current = SlowdownLandingPresenter.Frame(time: start, buffer: buffer(luma: 40))
        let next = SlowdownLandingPresenter.Frame(time: start + frame, buffer: buffer(luma: 200))
        // The pair on screen when the landing begins cannot have its motion yet.
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: current.buffer, startUpGrace: 60)
        presenter.offer(previous: current, next: next)
        for clock in [start + frame * 0.25, start + frame * 0.75] {
            _ = presenter.frame(current: current, next: next, clock: clock)
        }
        await presenter.waitForMakers()
        #expect(presenter.end().beforeMotion == 0)
        #expect(SlowdownCrossfade.startUpGrace > 0.1 && SlowdownCrossfade.startUpGrace < 0.3)
    }

    @Test("pairs shown before their motion was ready move the next landing up a level; clean landings bring it back")
    func presenterLearnsTheWarpLevel() async throws {
        let presenter = SlowdownLandingPresenter(motion: fakeMotion(luma: 100, delay: 60_000_000))
        let landing = warpedLanding()
        let start = landing.stillFrame - 2 * frame
        let current = SlowdownLandingPresenter.Frame(time: start, buffer: buffer(luma: 40))
        let next = SlowdownLandingPresenter.Frame(time: start + frame, buffer: buffer(luma: 200))
        func land(late: Bool, landed: Bool = true, preloaded: Bool = true, processAge: Double = .infinity,
                  firstInProcess: Bool = false) async {
            if preloaded {
                presenter.prepareWarp(sample: current.buffer)
                await presenter.waitForMakers()
            }
            presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: current.buffer, processAge: processAge,
                            firstInProcess: firstInProcess)
            presenter.offer(previous: current, next: next)
            if late {
                // Each picture at a position of its own, and each asked for by two windows: a
                // picture counts once however many windows show it.
                let asks = SlowdownLandingPresenter.latePicturesAllowed + 1
                for ask in 1...asks {
                    let clock = start + frame * Double(ask) / Double(asks + 1)
                    _ = presenter.frame(current: current, next: next, clock: clock)
                    _ = presenter.frame(current: current, next: next, clock: clock)
                }
            }
            await presenter.waitForMakers()
            presenter.end(landed: landed)
        }
        #expect(presenter.warpExperience.estimateCost == nil)
        await land(late: false)
        #expect(presenter.warpExperience.estimateCost == 0.02)
        #expect(presenter.warpExperience.level == 0)
        // A landing that had to get the warp ready itself (a quick exit from the screen saver)
        // shows its first pairs late on any Mac: that is not a reason to warp less.
        await land(late: true, preloaded: false)
        await land(late: true, preloaded: false)
        #expect(presenter.warpExperience.level == 0)
        await land(late: true, landed: false)       // cut short: teaches nothing
        #expect(presenter.warpExperience.level == 0)
        // Nor does one in the first seconds of the process: slow there on any Mac.
        await land(late: true, processAge: 10)
        await land(late: true, processAge: SlowdownCrossfade.settleAfterStart - 1)
        #expect(presenter.warpExperience.level == 0)
        #expect(!SlowdownCrossfade.landingTeaches(readyAtStart: true, processAge: 12))
        #expect(SlowdownCrossfade.landingTeaches(readyAtStart: true, processAge: SlowdownCrossfade.settleAfterStart))
        #expect(!SlowdownCrossfade.landingTeaches(readyAtStart: false, processAge: 1000))
        // Nor the process's first landing, however long after the start it comes.
        await land(late: true, firstInProcess: true)
        #expect(presenter.warpExperience.level == 0)
        #expect(!SlowdownCrossfade.landingTeaches(readyAtStart: true, processAge: 1000, firstInProcess: true))
        // Every display lands at once when the screen saver is left, each with a renderer and
        // a level of its own: all of those are the first landing, and none after them.
        let window = SlowdownCrossfade.firstLandingWindow
        let first = SlowdownCrossfade.firstLanding(began: nil, now: 500)
        #expect(first.isFirst && first.began == 500)
        let second = SlowdownCrossfade.firstLanding(began: first.began, now: 500.002)       // the other display
        #expect(second.isFirst && second.began == 500)
        #expect(SlowdownCrossfade.firstLanding(began: 500, now: 500 + window - 0.1).isFirst)
        let later = SlowdownCrossfade.firstLanding(began: 500, now: 500 + window)
        #expect(!later.isFirst && later.began == 500)                                       // never moves on
        #expect(!SlowdownCrossfade.firstLanding(began: 500, now: 4000).isFirst)
        #expect(window >= 2 && window <= 10)
        // One time shared by every renderer: whichever asks first sets it, for all of them.
        let shared = SlowdownCrossfade.FirstLanding()
        #expect(shared.isFirst(now: 900))               // display A
        #expect(shared.isFirst(now: 900.001))           // display B, the same moment
        #expect(!shared.isFirst(now: 900 + window))     // either of them, later
        #expect(!shared.isFirst(now: 5000))
        // A display that first lands alone, long after the process's first, is exempt as its
        // presenter's first: the second from the same presenter teaches.
        let alone = SlowdownLandingPresenter(motion: fakeMotion(luma: 100, delay: 60_000_000))
        func landAlone() async {
            alone.prepareWarp(sample: current.buffer)
            await alone.waitForMakers()
            alone.begin(landing, frameDuration: frame, refresh: 60, cuts: [], sample: current.buffer, firstInProcess: false)
            alone.offer(previous: current, next: next)
            let asks = SlowdownLandingPresenter.latePicturesAllowed + 1
            for ask in 1...asks {
                _ = alone.frame(current: current, next: next, clock: start + frame * Double(ask) / Double(asks + 1))
            }
            await alone.waitForMakers()
            alone.end()
        }
        await landAlone()
        #expect(alone.warpExperience.level == 0)
        await landAlone()
        #expect(alone.warpExperience.level == 1)
        #expect(SlowdownCrossfade.settleAfterStart >= 15 && SlowdownCrossfade.settleAfterStart <= 60)
        await land(late: true)
        #expect(presenter.warpExperience.level == 1)
        await land(late: true)
        await land(late: true)
        #expect(presenter.warpExperience.level == 2)        // never above the last level
        for _ in 0..<SlowdownLandingPresenter.cleanLandingsToRecover { await land(late: false) }
        #expect(presenter.warpExperience.level == 1)
    }

    @Test("a maker pre-loaded for one method is let go when the landing uses the other")
    func presenterSwitchesMakers() async {
        let anchorCalls = OSAllocatedUnfairLock(initialState: (begins: 0, ends: 0))
        let warpCalls = OSAllocatedUnfairLock(initialState: (begins: 0, ends: 0))
        let anchors = SlowdownAnchorSource(begin: { _ in anchorCalls.withLock { $0.begins += 1 }; return true },
                                           make: { _, _, _ in nil }, end: { anchorCalls.withLock { $0.ends += 1 } })
        let presenter = SlowdownLandingPresenter(anchors: anchors, motion: fakeMotion(luma: 100, calls: warpCalls))
        let sample = buffer(luma: 40)
        presenter.prepareAnchors(sample: sample)
        await presenter.waitForMakers()
        #expect(presenter.anchorsReady && !presenter.warpReady)
        presenter.begin(warpedLanding(), frameDuration: frame, refresh: 60, cuts: [], sample: sample)
        await presenter.waitForMakers()
        #expect(anchorCalls.withLock { $0.ends } == 1)
        #expect(warpCalls.withLock { $0.begins } == 1)
        presenter.end()
        await presenter.waitForMakers()
        #expect(warpCalls.withLock { $0.ends } == 1)
        // Pre-loaded for the warp and used for the warp: asked once.
        presenter.prepareWarp(sample: sample)
        await presenter.waitForMakers()
        #expect(presenter.warpReady)
        presenter.begin(warpedLanding(), frameDuration: frame, refresh: 60, cuts: [], sample: sample)
        presenter.end()
        await presenter.waitForMakers()
        #expect(warpCalls.withLock { $0.begins } == 2)
        #expect(warpCalls.withLock { $0.ends } == 2)
        #expect(anchorCalls.withLock { $0.begins } == 1)
    }

    @Test("a maker that could not begin is never told to end: the session may be another display's")
    func failedBeginIsNotEnded() async {
        let calls = OSAllocatedUnfairLock(initialState: (begins: 0, ends: 0))
        let refusing = SlowdownMotionSource(
            begin: { _ in calls.withLock { $0.begins += 1 }; return false },
            estimate: { _, _ in nil }, warp: { _, _ in nil },
            end: { calls.withLock { $0.ends += 1 } })
        let presenter = SlowdownLandingPresenter(motion: refusing)
        let sample = buffer(luma: 40)
        // Pre-loaded and let go, then a whole landing: asked to begin each time, never ended.
        presenter.prepareWarp(sample: sample)
        presenter.releaseMaker()
        presenter.begin(warpedLanding(), frameDuration: frame, refresh: 60, cuts: [], sample: sample)
        presenter.end()
        await presenter.waitForMakers()
        #expect(calls.withLock { $0.begins } == 2)
        #expect(calls.withLock { $0.ends } == 0)
        #expect(!presenter.warpReady)
    }

    // MARK: Aerial's own

    @Test("the warp is kept warm on mains power where a landing now would be warped, and on battery only when asked")
    func keepWarmGate() {
        func skipped(blocked: String? = nil, onBattery: Bool = false, fullQuality: Bool = false) -> String? {
            SlowdownCrossfade.keepWarmSkipped(blocked: blocked, onBattery: onBattery, fullQualityOnBattery: fullQuality)
        }
        #expect(skipped() == nil)
        #expect(skipped(onBattery: true) == "on battery")
        #expect(skipped(onBattery: true, fullQuality: true) == nil)     // "Keep full-quality smoothing on battery"
        #expect(skipped(fullQuality: true) == nil)
        // Blocked comes first, and no setting lifts it.
        let lowPower = SlowdownCrossfade.warpBlocked(lowPower: true, thermalPressure: false, memory: 32 << 30)
        #expect(skipped(blocked: lowPower, onBattery: true, fullQuality: true) == "Low Power Mode")
        #expect(skipped(blocked: SlowdownCrossfade.warpBlocked(lowPower: false, thermalPressure: true, memory: 32 << 30)) != nil)
        #expect(SlowdownCrossfade.keepsWarm(blocked: nil, onBattery: false, fullQualityOnBattery: false))
        #expect(!SlowdownCrossfade.keepsWarm(blocked: nil, onBattery: true, fullQualityOnBattery: false))
    }

    @Test("pauses land with the Slowdown only with smoothing on, Aerial as the wallpaper, and video below 240 fps")
    func landsWithSlowdown() {
        func lands(rate: Float = 30, enabled: Bool = true, wallpaper: Bool = true) -> Bool {
            SlowdownCrossfade.landsWithSlowdown(frameRate: rate, enabled: enabled, wallpaperActive: wallpaper)
        }
        #expect(lands())
        #expect(lands(rate: 60) && lands(rate: 120))
        #expect(!lands(rate: 240))
        #expect(!lands(enabled: false))
        // Screen saver only: no wallpaper to slow down, and nothing is got ready for it.
        #expect(!lands(wallpaper: false))
    }

    @Test("the control file carries the smoothing settings, and an older file reads as the default for this Mac's memory, warp, reduced on battery")
    func controlStateFields() throws {
        let old = try JSONDecoder().decode(WallpaperControlState.self, from: Data("{}".utf8))
        #expect(old.motionSmoothing == nil && old.motionSmoothingMethod == nil && old.motionSmoothingOnBattery == nil)
        // Never switched: on with 16 GB of memory or more, off below.
        #expect(old.motionSmoothingEnabled == WallpaperControlState.motionSmoothingDefault())
        #expect(WallpaperControlState.motionSmoothingDefault(memory: 16 << 30))
        #expect(WallpaperControlState.motionSmoothingDefault(memory: 64 << 30))
        #expect(!WallpaperControlState.motionSmoothingDefault(memory: 8 << 30))
        #expect(!WallpaperControlState.motionSmoothingDefault(memory: (16 << 30) - 1))
        // A choice made in Settings holds whatever the memory.
        var chosen = old
        chosen.motionSmoothing = true
        #expect(chosen.motionSmoothingEnabled)
        #expect(old.motionSmoothingMethodValue == .warp)
        #expect(!old.motionSmoothingOnBatteryEnabled)
        var state = old
        state.motionSmoothing = false
        state.motionSmoothingMethod = MotionSmoothingMethod.frameGeneration.rawValue
        state.motionSmoothingOnBattery = true
        let again = try JSONDecoder().decode(WallpaperControlState.self, from: JSONEncoder().encode(state))
        #expect(!again.motionSmoothingEnabled)
        #expect(again.motionSmoothingMethodValue == .frameGeneration)
        #expect(again.motionSmoothingOnBatteryEnabled)
        // A method a newer Companion wrote and this build does not know is the default.
        state.motionSmoothingMethod = "something newer"
        #expect(state.motionSmoothingMethodValue == .warp)
        // Settings' three methods are the landing's three.
        #expect(SlowdownCrossfade.Tuning(method: MotionSmoothingMethod.warp).method == .warp)
        #expect(SlowdownCrossfade.Tuning(method: MotionSmoothingMethod.frameGeneration).method == .anchors)
        #expect(SlowdownCrossfade.Tuning(method: MotionSmoothingMethod.crossfade).method == .crossfade)
        // Only the method is a setting: the shape is the fork's.
        let tuning = SlowdownCrossfade.Tuning(method: MotionSmoothingMethod.frameGeneration)
        #expect(tuning.duration == 2.0 && tuning.power == 2 && tuning.maxSteps == 64 && tuning.anchorPairs == 4 && tuning.preload)
    }

    @Test("the wallpaper's slow speeds still land: 0.125× as shaped, 0.05× with the straight ease-out")
    func landsAtWallpaperSpeeds() throws {
        let tuning = SlowdownCrossfade.Tuning()
        func plan(rate: Double, fps: Double, power: Double) -> SlowdownCrossfade.Landing? {
            SlowdownCrossfade.Landing.plan(now: 10.013, rate: rate, nominalDuration: tuning.duration,
                                           anchor: 10.0, frameDuration: 1 / fps, power: power, maxSteps: tuning.maxSteps)
        }
        for fps in [24.0, 30, 60, 120] {
            let landing = try #require(plan(rate: 0.125, fps: fps, power: tuning.power))
            #expect(landing.duration <= tuning.duration * SlowdownCrossfade.longestLandingFactor)
            #expect(landing.stillFrame >= 10.013 + 1 / fps - 1e-9)
        }
        // 0.05× on 30 fps video: a frame is 0.67 s of clock away, too far for the shaped landing…
        #expect(plan(rate: 0.05, fps: 30, power: tuning.power) == nil)
        // …and within reach of the straight one, which the renderer tries next.
        let straight = try #require(plan(rate: 0.05, fps: 30, power: 1))
        #expect(straight.duration <= tuning.duration * SlowdownCrossfade.longestLandingFactor)
        #expect(straight.power == 1)
    }

    @Test("a landing counts its own fast pairs: 8 on 30 fps video from full speed, more at 60 and 120")
    func fastPairsFollowTheFrameRate() throws {
        let tuning = SlowdownCrossfade.Tuning()
        func fast(fps: Double, rate: Double = 1) throws -> Double {
            let landing = try #require(SlowdownCrossfade.Landing.plan(
                now: 10.013, rate: rate, nominalDuration: tuning.duration, anchor: 10.0,
                frameDuration: 1 / fps, power: tuning.power, maxSteps: tuning.maxSteps))
            return landing.fastPairs(frameDuration: 1 / fps)
        }
        let thirty = try fast(fps: 30), sixty = try fast(fps: 60), oneTwenty = try fast(fps: 120)
        #expect(abs(thirty - SlowdownCrossfade.fastPairs) <= 2)       // the fork's constant, measured
        #expect(sixty > thirty && oneTwenty > sixty)
        // At the wallpaper's speed every pair is on screen for long: one, the floor.
        #expect(try fast(fps: 30, rate: 0.125) == 1)
        // More fast pairs spread the feed's lead thinner, so the same Mac starts a level up.
        let cost = 0.034, lead = 0.08
        #expect(SlowdownCrossfade.warpLevel(estimateCost: cost, sharers: 1, firstPair: 1.0 / 30, lead: lead, fastPairs: thirty) == 0)
        #expect(SlowdownCrossfade.warpLevel(estimateCost: cost, sharers: 1, firstPair: 1.0 / 120, lead: lead, fastPairs: oneTwenty) >= 1)
    }

    // MARK: Continuous smoothing

    @Test("a cruise divides a pair by how long the clock's rate keeps it on screen")
    func cruiseSteps() {
        let cruise = SlowdownCrossfade.Cruise()
        let frame = 1.0 / 30
        // Full speed: 33 ms a pair, real frames are enough.
        #expect(cruise.steps(gap: frame, rate: 1, refresh: 60) == 1)
        // The wallpaper's 0.125×: 267 ms a pair, 16 refreshes at 60 Hz, each on a grid four
        // times as fine, up to the most positions.
        #expect(cruise.steps(gap: frame, rate: 0.125, refresh: 60) == 64)
        #expect(cruise.steps(gap: frame, rate: 0.125, refresh: 120) == 64)
        #expect(cruise.steps(gap: frame, rate: 0.5, refresh: 60) == 16)
        // Never finer than the most positions, and that many when the clock is stopped
        // between two frames: the picture on screen stays where it is.
        #expect(cruise.steps(gap: frame, rate: 0.01, refresh: 120) == cruise.maxSteps)
        #expect(cruise.steps(gap: frame, rate: 0, refresh: 60) == cruise.maxSteps)
        // 60 fps at 0.125× is 133 ms a pair; at 0.5× it is 33 ms and left alone.
        #expect(cruise.steps(gap: 1.0 / 60, rate: 0.125, refresh: 60) == 32)
        #expect(cruise.steps(gap: 1.0 / 60, rate: 0.5, refresh: 60) == 1)
        // The threshold itself: 50 ms on screen is 20 real frames a second.
        #expect(cruise.steps(gap: frame, rate: frame / 0.05, refresh: 60) > 1)
        #expect(cruise.steps(gap: frame, rate: frame / 0.045, refresh: 60) == 1)
        // On battery: at most 30 pictures a second, each held until the next.
        var capped = cruise
        capped.pictureRateCap = 30
        #expect(capped.steps(gap: frame, rate: 0.125, refresh: 60) == 8)
        #expect(cruise.steps(gap: 0, rate: 0.125, refresh: 60) == 1)
    }

    @Test("a cruise places the clock between neighbouring frames only, never across a cut")
    func cruisePosition() throws {
        let cruise = SlowdownCrossfade.Cruise()
        let frame = 1.0 / 30
        func position(_ previous: Double, _ next: Double, clock: Double, rate: Double = 0.125, cuts: [Double] = []) -> (steps: Int, index: Int)? {
            cruise.position(previous: previous, next: next, frameDuration: frame, cuts: cuts, refresh: 60, clock: clock, rate: rate)
        }
        let half = try #require(position(10, 10 + frame, clock: 10 + frame / 2))
        #expect(half.steps == 64 && half.index == 32)
        #expect(try #require(position(10, 10 + frame, clock: 10)).index == 0)
        #expect(try #require(position(10, 10 + frame, clock: 10 + frame * 0.999)).index == 63)
        // A dropped frame, a clock outside the pair, a pass boundary between the two, full speed.
        #expect(position(10, 10 + 2 * frame, clock: 10.01) == nil)
        #expect(position(10, 10 + frame, clock: 10 + frame) == nil)
        #expect(position(10, 10 + frame, clock: 10.01, cuts: [10 + frame]) == nil)
        #expect(position(10, 10 + frame, clock: 10.01, cuts: [10]) != nil)      // the cut before this pair
        #expect(position(10, 10 + frame, clock: 10.01, rate: 1) == nil)
        // The same pair asks for help only where it is on screen long enough.
        #expect(cruise.wantsHelp(previous: 10, next: 10 + frame, frameDuration: frame, cuts: [], rate: 0.125))
        #expect(!cruise.wantsHelp(previous: 10, next: 10 + frame, frameDuration: frame, cuts: [], rate: 1))
        #expect(!cruise.wantsHelp(previous: 10, next: 10 + frame, frameDuration: frame, cuts: [10 + frame], rate: 0.125))
        var slow = cruise
        slow.helpFromSeconds = 0.3                                               // a slow Mac, or three displays
        #expect(!slow.wantsHelp(previous: 10, next: 10 + frame, frameDuration: frame, cuts: [], rate: 0.125))
        #expect(slow.wantsHelp(previous: 10, next: 10 + frame, frameDuration: frame, cuts: [], rate: 0.05))
        var plain = cruise
        plain.help = .crossfade
        #expect(!plain.wantsHelp(previous: 10, next: 10 + frame, frameDuration: frame, cuts: [], rate: 0.125))
        // VideoToolbox pictures by time on screen, within the landing's limits.
        #expect(SlowdownCrossfade.Cruise.anchorCount(secondsOnScreen: 0.05) == SlowdownCrossfade.minAnchorsPerPair)
        #expect(SlowdownCrossfade.Cruise.anchorCount(secondsOnScreen: 0.267) == 4)
        #expect(SlowdownCrossfade.Cruise.anchorCount(secondsOnScreen: 5) == SlowdownCrossfade.maxAnchorsPerPair)
        #expect(SlowdownCrossfade.Cruise.anchorCount(secondsOnScreen: .infinity) == SlowdownCrossfade.maxAnchorsPerPair)
    }

    @Test("what a cruise does follows the method, what this Mac can do, and the battery")
    func cruiseChoice() throws {
        func choose(_ method: SlowdownCrossfade.Method = .warp, readable: Bool = true, warpReadable: Bool = true,
                    critical: Bool = false, warpBlocked: String? = nil, anchorsBlocked: String? = nil,
                    battery: Bool = false, fullQuality: Bool = false, estimate: Double? = nil, pair: Double? = nil,
                    sharers: Int = 1) -> (cruise: SlowdownCrossfade.Cruise?, note: String) {
            SlowdownCrossfade.chooseCruise(method: method, readable: readable, warpReadable: warpReadable, criticalHeat: critical,
                                           warpBlocked: warpBlocked, anchorsBlocked: anchorsBlocked, onBattery: battery,
                                           fullQualityOnBattery: fullQuality, estimateCost: estimate, pairCost: pair, sharers: sharers)
        }
        #expect(try #require(choose().cruise).help == .warp)
        #expect(try #require(choose(.anchors).cruise).help == .anchors)
        #expect(try #require(choose(.crossfade).cruise).help == .crossfade)
        // Nothing at all: a format that cannot be mixed, or a Mac at its thermal limit.
        #expect(choose(readable: false).cruise == nil)
        #expect(choose(critical: true).cruise == nil)
        // Each method falls back to the next when it cannot run.
        #expect(try #require(choose(.anchors, anchorsBlocked: "8 GB of memory").cruise).help == .warp)
        #expect(try #require(choose(.anchors, warpBlocked: "Low Power Mode", anchorsBlocked: "Low Power Mode").cruise).help == .crossfade)
        #expect(try #require(choose(warpBlocked: "no motion estimation on this Mac").cruise).help == .crossfade)
        #expect(try #require(choose(warpReadable: false).cruise).help == .crossfade)
        #expect(choose(warpBlocked: "thermal pressure").note.contains("thermal pressure"))
        // On battery: a cross-fade at half the pictures, unless full quality is asked for there.
        let battery = try #require(choose(battery: true).cruise)
        #expect(battery.help == .crossfade && battery.pictureRateCap == 30)
        let asked = try #require(choose(battery: true, fullQuality: true).cruise)
        #expect(asked.help == .warp && asked.pictureRateCap == nil)
        // Help only for pairs it can be ready for: slower estimates and more displays raise the bar.
        #expect(try #require(choose(estimate: 0.015).cruise).helpFromSeconds == 0.05)
        #expect(abs(try #require(choose(estimate: 0.06).cruise).helpFromSeconds - 0.08) < 1e-9)
        #expect(abs(try #require(choose(estimate: 0.03, sharers: 3).cruise).helpFromSeconds - 0.11) < 1e-9)
        // In hundredths, rounded up: a cost that moves by a millisecond is the same cruise.
        #expect(choose(estimate: 0.042).cruise == choose(estimate: 0.043).cruise)
        #expect(abs(try #require(choose(estimate: 0.042).cruise).helpFromSeconds - 0.06) < 1e-9)
        #expect(abs(try #require(choose(.anchors, pair: 0.1).cruise).helpFromSeconds - 0.15) < 1e-9)
        // 30 fps video at half speed (67 ms a pair) is warped when an estimate takes 40 ms, and
        // at an eighth (267 ms) gets VideoToolbox pictures before their cost has been measured.
        #expect(try #require(choose(estimate: 0.04).cruise).helpFromSeconds < 1.0 / 30 / 0.5)
        #expect(try #require(choose(.anchors).cruise).helpFromSeconds < 1.0 / 30 / 0.125)
        // The same choice again is the same value, so the renderer leaves the cruise alone.
        #expect(choose(estimate: 0.015).cruise == choose(estimate: 0.015).cruise)
    }

    @Test("frame generation too slow for the playback speed gives way to the warp, and Settings is told")
    func bestFallsBackToBetter() throws {
        func choose(pair: Double?, pairSeconds: Double?, warpBlocked: String? = nil) -> (cruise: SlowdownCrossfade.Cruise?, note: String) {
            SlowdownCrossfade.chooseCruise(method: .anchors, readable: true, warpReadable: true, criticalHeat: false,
                                           warpBlocked: warpBlocked, anchorsBlocked: nil, onBattery: false,
                                           fullQualityOnBattery: false, estimateCost: 0.042, pairCost: pair, sharers: 1,
                                           pairSeconds: pairSeconds)
        }
        let eighth = 1.0 / 30 / 0.125, half = 1.0 / 30 / 0.5
        // Unmeasured, it is tried at the wallpaper's default speed.
        #expect(try #require(choose(pair: nil, pairSeconds: eighth).cruise).help == .anchors)
        // An M1 Ultra's 0.26 s a pair: not at an eighth, not at half, yes at a twentieth.
        let slow = choose(pair: 0.257, pairSeconds: eighth)
        #expect(try #require(slow.cruise).help == .warp)
        #expect(slow.note.contains("no frame generation"))
        #expect(try #require(slow.cruise).helpFromSeconds < half)          // and the warp covers half speed
        #expect(try #require(choose(pair: 0.257, pairSeconds: half).cruise).help == .warp)
        #expect(try #require(choose(pair: 0.257, pairSeconds: 1.0 / 30 / 0.05).cruise).help == .anchors)
        // A fast Mac keeps it.
        #expect(try #require(choose(pair: 0.087, pairSeconds: eighth).cruise).help == .anchors)
        // With no warp either, a cross-fade.
        #expect(try #require(choose(pair: 0.257, pairSeconds: eighth, warpBlocked: "Low Power Mode").cruise).help == .crossfade)

        // What Settings says from what the extension reports in use.
        #expect(MotionSmoothingMethod.frameGeneration.fallbackNotice(inUse: []) == nil)
        #expect(MotionSmoothingMethod.frameGeneration.fallbackNotice(inUse: ["frameGeneration"]) == nil)
        #expect(try #require(MotionSmoothingMethod.frameGeneration.fallbackNotice(inUse: ["warp"])).contains("Better"))
        #expect(try #require(MotionSmoothingMethod.frameGeneration.fallbackNotice(inUse: ["crossfade"])).contains("Good"))
        #expect(MotionSmoothingMethod.frameGeneration.fallbackNotice(inUse: ["frameGeneration", "warp"]) == nil)
        #expect(MotionSmoothingMethod.warp.fallbackNotice(inUse: ["warp"]) == nil)
        #expect(try #require(MotionSmoothingMethod.warp.fallbackNotice(inUse: ["crossfade"])).contains("Good"))
        #expect(MotionSmoothingMethod.crossfade.fallbackNotice(inUse: ["crossfade"]) == nil)
        #expect(MotionSmoothingMethod.warp.fallbackNotice(inUse: ["something newer"]) == nil)
        #expect(SlowdownCrossfade.Method.anchors.setting == .frameGeneration)
        // The status file carries it; an older extension's file has none.
        var status = try JSONDecoder().decode(WallpaperStatusState.self, from: Data("{}".utf8))
        #expect(status.smoothingInUse.isEmpty)
        status.smoothingInUse = ["warp"]
        #expect(try JSONDecoder().decode(WallpaperStatusState.self, from: JSONEncoder().encode(status)).smoothingInUse == ["warp"])
        // The extension's record: one entry a renderer, said once per change.
        let record = SmoothingInUse(), one = NSObject(), two = NSObject()
        #expect(record.note(.warp, for: one))
        #expect(!record.note(.warp, for: one))
        #expect(record.note(.frameGeneration, for: two))
        #expect(record.inUse == ["frameGeneration", "warp"])
        #expect(record.note(nil, for: two))
        #expect(record.inUse == ["warp"])
    }

    @Test("what help costs is measured while it is made pair after pair: a cold session's slow estimate does not count")
    func costSamples() throws {
        var samples = SlowdownCrossfade.CostSamples()
        #expect(samples.typical == nil)
        // The first estimate of a session, and one made seconds after the last: cold, not counted.
        samples.noteWork(seconds: 0.364, endedAt: 100)
        #expect(samples.typical == nil)
        samples.noteWork(seconds: 0.387, endedAt: 111)
        #expect(samples.typical == nil)
        // Pair after pair: these are the cost.
        samples.noteWork(seconds: 0.046, endedAt: 111.3)
        samples.noteWork(seconds: 0.042, endedAt: 111.6)
        #expect(try #require(samples.typical) < 0.05)
        // Of the ones counted, the low side: one slow among them changes nothing.
        samples.note(0.3)
        #expect(try #require(samples.typical) < 0.05)
        samples.note(.nan)
        samples.note(-1)
        #expect(samples.samples.count == 3)
        for _ in 0..<20 { samples.note(0.02) }
        #expect(samples.samples.count == SlowdownCrossfade.CostSamples.kept && samples.typical == 0.02)
        // A Mac that is slow all the time is still found slow.
        var slow = SlowdownCrossfade.CostSamples()
        slow.noteWork(seconds: 0.2, endedAt: 10)
        for index in 1...5 { slow.noteWork(seconds: 0.2, endedAt: 10 + Double(index) * 0.25) }
        #expect(slow.typical == 0.2)
    }

    @Test("an open cruise makes each picture a refresh ahead, into the next pair, and stops when it ends")
    func cruisePresenter() throws {
        let presenter = SlowdownLandingPresenter()
        let frame = 1.0 / 30, rate = 0.125
        let refreshOfVideo = rate / 60                  // video played in one 60 Hz refresh
        func buffer() throws -> CVPixelBuffer {
            try #require(SlowdownFrameBlender.newBuffer(width: 16, height: 16, format: kCVPixelFormatType_32BGRA))
        }
        let first = try buffer(), second = try buffer(), third = try buffer()
        let current = SlowdownLandingPresenter.Frame(time: 10, buffer: first)
        let next = SlowdownLandingPresenter.Frame(time: 10 + frame, buffer: second)
        let following = SlowdownLandingPresenter.Frame(time: 10 + 2 * frame, buffer: third)
        #expect(!presenter.noteAsked(at: 1))
        var cruise = SlowdownCrossfade.Cruise()
        cruise.help = .crossfade
        presenter.beginCruise(cruise, frameDuration: frame, refresh: 60, cuts: [], sample: first)
        #expect(presenter.isCruising)
        #expect(presenter.noteAsked(at: 2))
        func ask(_ a: SlowdownLandingPresenter.Frame, _ b: SlowdownLandingPresenter.Frame, _ c: SlowdownLandingPresenter.Frame?,
                 clock: Double, rate: Double = 0.125) -> CVPixelBuffer? {
            let answer = presenter.frame(current: a, next: b, clock: clock, rate: rate, following: c)
            presenter.waitForBlend()
            return answer
        }
        // The first ask has nothing made yet and shows the frame; it makes the picture for
        // the next refresh, which is there when that refresh asks.
        var clock = 10 + frame / 2
        #expect(ask(current, next, following, clock: clock) == nil)
        clock += refreshOfVideo
        let ahead = try #require(ask(current, next, following, clock: clock))
        #expect(ahead !== first && ahead !== second)
        // Each refresh after it shows a new picture: none is shown twice.
        clock += refreshOfVideo
        let after = try #require(ask(current, next, following, clock: clock))
        #expect(after !== ahead)
        // The last refresh of the pair makes the next pair's first picture, so the change of
        // pair shows it at once and not the frame a second time.
        clock = 10 + frame - refreshOfVideo / 2
        _ = ask(current, next, following, clock: clock)
        clock += refreshOfVideo
        let entered = try #require(ask(next, following, nil, clock: clock))
        #expect(entered !== second)
        // At full speed the frames are shown as they are.
        #expect(ask(current, next, following, clock: 10 + frame / 2, rate: 1) == nil)
        // A clock stopped between two frames gets the picture for where it stopped.
        #expect(ask(current, next, following, clock: 10 + frame / 4, rate: 0) == nil)
        #expect(ask(current, next, following, clock: 10 + frame / 4, rate: 0) != nil)
        // A restarted timeline drops what was made for the old one.
        presenter.flush()
        #expect(ask(current, next, following, clock: 10 + frame / 4, rate: 0) == nil)
        #expect(presenter.takeCruiseStats().blended > 0)
        #expect(presenter.takeCruiseStats().blended == 0)
        presenter.endCruise()
        #expect(!presenter.isCruising)
        #expect(!presenter.noteAsked(at: 3))
        #expect(ask(current, next, following, clock: 10 + frame / 2) == nil)
    }

    @Test("a landing takes over from a cruise and hands back when it is cut short")
    func landingDuringCruise() throws {
        let presenter = SlowdownLandingPresenter()
        let frame = 1.0 / 30
        let buffer = try #require(SlowdownFrameBlender.newBuffer(width: 16, height: 16, format: kCVPixelFormatType_32BGRA))
        var cruise = SlowdownCrossfade.Cruise()
        cruise.help = .crossfade
        presenter.beginCruise(cruise, frameDuration: frame, refresh: 60, cuts: [], sample: buffer)
        let landing = try #require(SlowdownCrossfade.Landing.plan(now: 10, rate: 1, nominalDuration: 2, anchor: 10,
                                                                  frameDuration: frame, power: 2, maxSteps: 64))
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [])
        presenter.end(landed: false)
        #expect(presenter.isCruising)
        #expect(presenter.noteAsked(at: 5))
        presenter.begin(landing, frameDuration: frame, refresh: 60, cuts: [])
        presenter.endCruise()                       // paused on a frame: the cruise closes under the landing
        #expect(presenter.noteAsked(at: 6))         // the landing still answers
        presenter.end(landed: true)
        #expect(!presenter.noteAsked(at: 7))
    }

    // MARK: Slowdown at a cut

    @Test("a cut's dip eases down to its floor, holds across the cut, and never stops the clock")
    func cutDipShape() {
        let dip = SlowdownCrossfade.CutDip(cut: 100)
        for base in [1.0, 0.125, 0.05] {
            let start = dip.startDistance(base: base)
            // Before it begins: the rate as it is. At its start: still there, no step.
            #expect(dip.factor(distance: start * 2, base: base) == 1)
            #expect(abs(dip.factor(distance: start, base: base) - 1) < 1e-3)
            // Only ever slower on the way to the cut, never below the floor.
            var last = 1.0
            for step in stride(from: 100, through: 0, by: -1) {
                let factor = dip.factor(distance: start * Double(step) / 100, base: base)
                #expect(factor <= last + 1e-9)
                #expect(factor >= dip.floor - 1e-9)
                last = factor
            }
            // At the floor for the last 0.3 s of wall time before the cut, and at the cut.
            #expect(abs(dip.factor(distance: base * dip.floor * dip.hold * 0.9, base: base) - dip.floor) < 1e-9)
            #expect(dip.factor(distance: 0, base: base) == dip.floor)
        }
        // After the cut: up from the floor to the full rate over the recovery, then over.
        #expect(dip.factor(sinceCut: 0) == dip.floor)
        #expect(dip.factor(sinceCut: dip.recover / 2) > dip.floor && dip.factor(sinceCut: dip.recover / 2) < 1)
        #expect(abs(dip.factor(sinceCut: dip.recover) - 1) < 1e-9)
        #expect(!dip.isOver(sinceCut: dip.recover * 0.99) && dip.isOver(sinceCut: dip.recover))
        #expect(dip.floor > 0)
    }

    @Test("driven by the clock, the dip reaches its cut in about its planned time whatever the ticks")
    func cutDipConverges() {
        let dip = SlowdownCrossfade.CutDip(cut: 50)
        for (base, tick) in [(1.0, 1.0 / 120), (0.125, 1.0 / 120), (1.0, 1.0 / 20)] {
            var clock = dip.cut - dip.startDistance(base: base)
            var rate = base, wall = 0.0, lowest = base
            while clock < dip.cut, wall < 10 {
                let wanted = base * dip.factor(distance: dip.cut - clock, base: base)
                rate = SlowdownCrossfade.CutDip.eased(from: rate, to: wanted, base: base, tick: tick)
                lowest = min(lowest, rate)
                clock += rate * tick
                wall += tick
            }
            #expect(abs(wall - (dip.lead + dip.hold)) < 0.25)
            #expect(abs(lowest - base * dip.floor) < base * 0.02)
        }
        // Joined part-way, the rate eases to where it should be: no more than a tick's share at a time.
        let eased = SlowdownCrossfade.CutDip.eased(from: 1, to: 0.4, base: 1, tick: 1.0 / 120)
        #expect(eased < 1 && eased > 0.98)
        #expect(SlowdownCrossfade.CutDip.eased(from: 0.4, to: 0.401, base: 1, tick: 1.0 / 120) == 0.401)
    }

    @Test("a cut gets a dip only where it helps: another video follows, smoothing is drawn, nothing else is easing")
    func cutDipSkips() {
        func skipped(enabled: Bool = true, rate: Float = 30, transitions: Bool = true, reduceMotion: Bool = false,
                     playing: Bool = true, otherRamp: Bool = false, nextReady: Bool = true, sameClip: Bool = false,
                     engine: Bool = false, audible: Bool = false, drawn: Bool = true) -> String? {
            SlowdownCrossfade.CutDip.skipped(enabled: enabled, frameRate: rate, transitions: transitions, reduceMotion: reduceMotion,
                                             playing: playing, otherRamp: otherRamp, nextReady: nextReady, sameClip: sameClip,
                                             switchesEngine: engine, audible: audible, smoothingDrawn: drawn)
        }
        #expect(skipped() == nil)
        #expect(skipped(rate: 60) == nil && skipped(rate: 120) == nil)
        #expect(skipped(enabled: false) != nil)
        #expect(skipped(rate: 240) == "240 fps video")
        #expect(skipped(transitions: false) != nil)
        #expect(skipped(reduceMotion: true) != nil)
        #expect(skipped(playing: false) != nil)
        #expect(skipped(otherRamp: true) != nil)
        #expect(skipped(nextReady: false) != nil)
        #expect(skipped(sameClip: true) != nil)
        #expect(skipped(engine: true) != nil)
        #expect(skipped(audible: true) != nil)
        #expect(skipped(drawn: false) != nil)
    }

    @Test("the control file carries \"Slow down at transitions\", on unless switched off")
    func slowdownAtTransitionsField() throws {
        var state = try JSONDecoder().decode(WallpaperControlState.self, from: Data("{}".utf8))
        #expect(state.slowdownAtTransitions == nil && state.slowdownAtTransitionsEnabled)
        state.slowdownAtTransitions = false
        #expect(try !JSONDecoder().decode(WallpaperControlState.self, from: JSONEncoder().encode(state)).slowdownAtTransitionsEnabled)
    }

    @Test("pooled buffers have the shape asked for, and two held at once are two buffers")
    func pooledBuffers() throws {
        let pools = SlowdownBufferPools()
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let first = try #require(pools.buffer(width: 64, height: 36, format: format))
        let second = try #require(pools.buffer(width: 64, height: 36, format: format))
        #expect(first !== second)
        #expect(CVPixelBufferGetWidth(first) == 64 && CVPixelBufferGetHeight(first) == 36)
        #expect(CVPixelBufferGetPixelFormatType(first) == format)
        #expect(CVPixelBufferGetIOSurface(first) != nil)
        // Another size, and another format, each from a pool of its own.
        let half = try #require(pools.buffer(width: 32, height: 18, format: format))
        #expect(CVPixelBufferGetWidth(half) == 32)
        let deep = try #require(pools.buffer(width: 64, height: 36, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange))
        #expect(CVPixelBufferGetPixelFormatType(deep) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(pools.buffer(width: 0, height: 36, format: format) == nil)
        // More shapes than are kept still give buffers.
        for width in stride(from: 16, through: 16 * 12, by: 16) {
            #expect(pools.buffer(width: width, height: 16, format: format) != nil)
        }
    }

    // MARK: Memory (after the fork's findings, air4 @ 47640bbd)

    @Test("pools are let go when the work is over, and a recycled buffer brings no colour tags")
    func pooledBuffersAreLetGoAndUntagged() throws {
        let pools = SlowdownBufferPools()
        let format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let held = try #require(pools.buffer(width: 640, height: 360, format: format))
        _ = try #require(pools.buffer(width: 320, height: 180, format: format))
        #expect(pools.poolCount == 2)
        // A released buffer is handed out again, without the tags of the video it last carried.
        var surface: IOSurfaceRef?
        do {
            let one = try #require(pools.buffer(width: 1280, height: 720, format: format))
            CVBufferSetAttachment(one, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
            surface = CVPixelBufferGetIOSurface(one)?.takeUnretainedValue()
        }
        let again = try #require(pools.buffer(width: 1280, height: 720, format: format))
        #expect(CVPixelBufferGetIOSurface(again)?.takeUnretainedValue() === surface)
        #expect(CVBufferCopyAttachment(again, kCVImageBufferTransferFunctionKey, nil) == nil)
        // Let go: a buffer still held stays usable, and the next ask starts a new pool.
        pools.drop()
        #expect(pools.poolCount == 0)
        #expect(CVPixelBufferGetWidth(held) == 640)
        _ = try #require(pools.buffer(width: 640, height: 360, format: format))
        #expect(pools.poolCount == 1)
    }

    @Test("a keep-warm estimate leaves the pools while a display is warping")
    func poolsKeptWhileWarping() {
        #expect(!SlowdownWarpMaker.trimDropsPools(afterKeepWarm: true, sinceLastWarp: 0.05))
        #expect(SlowdownWarpMaker.trimDropsPools(afterKeepWarm: true, sinceLastWarp: 4))
        #expect(SlowdownWarpMaker.trimDropsPools(afterKeepWarm: true, sinceLastWarp: .infinity))
        // The pre-load's own warm-up warp and the session's end always let them go.
        #expect(SlowdownWarpMaker.trimDropsPools(afterKeepWarm: false, sinceLastWarp: 0))
    }

    @Test("memory pressure blocks the warp, and with it the keep-warm estimates")
    func memoryPressureBlocksWarp() {
        #expect(SlowdownCrossfade.warpBlocked(lowPower: false, thermalPressure: false, memory: 32 << 30,
                                              memoryPressure: true) == "memory pressure")
        #expect(SlowdownCrossfade.warpBlocked(lowPower: false, thermalPressure: false, memory: 32 << 30,
                                              memoryPressure: false) == nil)
        #expect(SlowdownCrossfade.keepWarmSkipped(
            blocked: SlowdownCrossfade.warpBlocked(lowPower: false, thermalPressure: false, memory: 32 << 30, memoryPressure: true),
            onBattery: false, fullQualityOnBattery: false) == "memory pressure")
        // Anything but a return to normal is pressure.
        #expect(SlowdownMemoryPressure.isPressure(.warning))
        #expect(SlowdownMemoryPressure.isPressure(.critical))
        #expect(!SlowdownMemoryPressure.isPressure(.normal))
        // A warning and a return to normal can arrive as one event, their order unknown.
        #expect(SlowdownMemoryPressure.isPressure([.warning, .normal]))
        // So the system's own level decides wherever it can be read…
        #expect(!SlowdownMemoryPressure.decide(level: 1, eventPressed: true, eventAge: 1))
        #expect(SlowdownMemoryPressure.decide(level: 2, eventPressed: false, eventAge: 1))
        #expect(SlowdownMemoryPressure.decide(level: 4, eventPressed: false, eventAge: 1))
        // …and pressure known only from an event is believed for a while, never for good.
        #expect(SlowdownMemoryPressure.decide(level: nil, eventPressed: true, eventAge: 10))
        #expect(!SlowdownMemoryPressure.decide(level: nil, eventPressed: true, eventAge: SlowdownMemoryPressure.eventLife + 1))
        #expect(!SlowdownMemoryPressure.decide(level: nil, eventPressed: false, eventAge: 10))
        if let level = SlowdownMemoryPressure.systemLevel { #expect([1, 2, 4].contains(level)) }
    }

    @Test("4K warps do not keep their pictures")
    func warpsDoNotKeepTheirPictures() throws {
        func footprint() -> Int {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return Int(info.phys_footprint) >> 20
        }
        guard let warper = SlowdownWarper() else { return }   // no Metal here
        let format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let first = try #require(SlowdownFrameBlender.newBuffer(width: 3840, height: 2160, format: format))
        let second = try #require(SlowdownFrameBlender.newBuffer(width: 3840, height: 2160, format: format))
        let forward = try #require(SlowdownFrameBlender.newBuffer(width: 240, height: 135, format: kCVPixelFormatType_TwoComponent16Half))
        let backward = try #require(SlowdownFrameBlender.newBuffer(width: 240, height: 135, format: kCVPixelFormatType_TwoComponent16Half))
        let motion = SlowdownMotion(first: first, second: second, forward: forward, backward: backward)
        _ = try #require(warper.warp(motion, phase: 0.5))
        let before = footprint()
        // As the screen shows them: each picture held for a few refreshes, then let go.
        var shown: [CVPixelBuffer] = []
        var peak = 0
        for index in 0..<120 {
            try autoreleasepool {
                shown.append(try #require(warper.warp(motion, phase: Double(index % 64) / 64)))
                if shown.count > 4 { shown.removeFirst() }
            }
            peak = max(peak, footprint() - before)
        }
        shown = []
        SlowdownBufferPools.shared.drop()
        Thread.sleep(forTimeInterval: 0.2)
        warper.flush()
        let kept = footprint() - before
        print("warpsDoNotKeepTheirPictures: peak \(peak) MB, kept \(kept) MB after 120 4K warps")
        // The fork measured about 2.4 GB at the end, staying, with the cache never flushed.
        // The limits leave room for what other suites allocate meanwhile: the footprint is
        // the whole test host's.
        #expect(peak < 1500, "peak \(peak) MB")
        #expect(kept < 800, "kept \(kept) MB")
    }

    @Test("at 60 and 120 fps a landing shows the frames as they are while they pass faster than the display refreshes")
    func fastVideoGetsPositionsOnlyAsItSlows() throws {
        let tuning = SlowdownCrossfade.Tuning()
        for fps in [60.0, 120] {
            let frame = 1 / fps
            let landing = try #require(SlowdownCrossfade.Landing.plan(
                now: 10.0, rate: 1, nominalDuration: tuning.duration, anchor: 10.0,
                frameDuration: frame, power: tuning.power, maxSteps: tuning.maxSteps))
            // The first pair: one position, so nothing is made for it.
            #expect(landing.steps(forPairAt: 10.0, frameDuration: frame, refresh: 60) == 1)
            // The last pair: as fine as it gets.
            #expect(landing.steps(forPairAt: landing.stillFrame - frame, frameDuration: frame, refresh: 60) == tuning.maxSteps)
        }
    }
}
