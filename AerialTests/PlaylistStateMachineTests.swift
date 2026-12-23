//
//  PlaylistStateMachineTests.swift
//  AerialTests
//
//  Tests for PersistedPlaylist.popNextVideo() — the core playlist iteration logic.
//

import Testing
import Foundation
@testable import Aerial

// Simple video stand-in for testing
private struct FakeVideo: Equatable {
    let id: String
}

@Suite("Playlist State Machine")
struct PlaylistStateMachineTests {

    private func makePlaylist(
        ids: [String],
        currentIndex: Int = 0,
        cycleMode: PlaylistCycleMode = .loop
    ) -> PersistedPlaylist {
        let entries = ids.map { PlaylistEntry(videoId: $0, videoName: $0, secondaryName: "", duration: nil) }
        return PersistedPlaylist(
            entries: entries,
            currentIndex: currentIndex,
            playbackTimestamp: nil,
            filterMode: 0,
            filterStrings: [],
            generatedAt: Date(),
            cycleMode: cycleMode
        )
    }

    private func resolve(_ id: String) -> FakeVideo? {
        FakeVideo(id: id)
    }

    // MARK: - Empty Playlist

    @Test("Empty playlist returns nil")
    func emptyPlaylist() {
        var playlist = makePlaylist(ids: [])
        let result = playlist.popNextVideo(isResume: false, resolveVideo: resolve)
        #expect(result == nil)
    }

    // MARK: - Single Entry

    @Test("Single entry resume returns the entry")
    func singleEntryResume() {
        var playlist = makePlaylist(ids: ["A"])
        let result = playlist.popNextVideo(isResume: true, resolveVideo: resolve)
        #expect(result?.video.id == "A")
        #expect(result?.shouldLoop == true)
    }

    @Test("Single entry advance wraps to same entry")
    func singleEntryAdvance() {
        var playlist = makePlaylist(ids: ["A"], currentIndex: 0)
        let result = playlist.popNextVideo(isResume: false, resolveVideo: resolve)
        #expect(result?.video.id == "A")
        #expect(result?.shouldLoop == true)
    }

    // MARK: - Sequential Mode

    @Test("Sequential mode advances index")
    func sequentialAdvance() {
        var playlist = makePlaylist(ids: ["A", "B", "C"], currentIndex: 0)
        let result = playlist.popNextVideo(isResume: false, resolveVideo: resolve)
        #expect(result?.video.id == "B")
        #expect(playlist.currentIndex == 1)
    }

    @Test("Sequential mode wraps at end")
    func sequentialWrap() {
        var playlist = makePlaylist(ids: ["A", "B", "C"], currentIndex: 2)
        let result = playlist.popNextVideo(isResume: false, resolveVideo: resolve)
        #expect(result?.video.id == "A")
        #expect(playlist.currentIndex == 0)
    }

    @Test("Sequential mode full cycle")
    func sequentialFullCycle() {
        var playlist = makePlaylist(ids: ["A", "B", "C"], currentIndex: 0)
        // Resume at 0
        var r = playlist.popNextVideo(isResume: true, resolveVideo: resolve)
        #expect(r?.video.id == "A")
        // Advance through B, C, wrap to A
        r = playlist.popNextVideo(isResume: false, resolveVideo: resolve)
        #expect(r?.video.id == "B")
        r = playlist.popNextVideo(isResume: false, resolveVideo: resolve)
        #expect(r?.video.id == "C")
        r = playlist.popNextVideo(isResume: false, resolveVideo: resolve)
        #expect(r?.video.id == "A")
    }

    // MARK: - Resume Behavior

    @Test("Resume returns current index without advancing")
    func resumeDoesNotAdvance() {
        var playlist = makePlaylist(ids: ["A", "B", "C"], currentIndex: 1)
        let result = playlist.popNextVideo(isResume: true, resolveVideo: resolve)
        #expect(result?.video.id == "B")
        #expect(playlist.currentIndex == 1)
    }

    @Test("Resume clears playback timestamp")
    func resumeClearsTimestamp() {
        var playlist = makePlaylist(ids: ["A", "B"], currentIndex: 0)
        playlist.playbackTimestamp = 42.0
        _ = playlist.popNextVideo(isResume: true, resolveVideo: resolve)
        #expect(playlist.playbackTimestamp == nil)
    }

    // MARK: - Shuffle Mode

    @Test("Shuffle mode reshuffles at wrap")
    func shuffleReshufflesAtWrap() {
        var playlist = makePlaylist(ids: ["A", "B", "C", "D", "E"], currentIndex: 4, cycleMode: .shuffle)
        let result = playlist.popNextVideo(isResume: false, resolveVideo: resolve)
        #expect(result != nil)
        #expect(result?.didReshuffle == true)
    }

    @Test("Shuffle mode does not reshuffle mid-playlist")
    func shuffleNoReshuffleMid() {
        var playlist = makePlaylist(ids: ["A", "B", "C"], currentIndex: 0, cycleMode: .shuffle)
        let result = playlist.popNextVideo(isResume: false, resolveVideo: resolve)
        #expect(result?.didReshuffle == false)
    }

    // MARK: - shouldPlay Filter

    @Test("shouldPlay filter skips entries")
    func shouldPlayFilterSkips() {
        var playlist = makePlaylist(ids: ["A", "B", "C"], currentIndex: 0)
        let result = playlist.popNextVideo(
            isResume: false,
            resolveVideo: resolve,
            shouldPlay: { $0.id != "B" }
        )
        #expect(result?.video.id == "C")
        #expect(playlist.currentIndex == 2)
    }

    @Test("shouldPlay filter falls back when all filtered")
    func shouldPlayFallback() {
        var playlist = makePlaylist(ids: ["A", "B"], currentIndex: 0)
        // Filter rejects everything — should fall back to pass 2
        let result = playlist.popNextVideo(
            isResume: false,
            resolveVideo: resolve,
            shouldPlay: { _ in false }
        )
        #expect(result?.video.id == "B")
    }

    // MARK: - resolveVideo Returning Nil

    @Test("Unresolvable entries are skipped")
    func skipUnresolvable() {
        var playlist = makePlaylist(ids: ["A", "B", "C"], currentIndex: 0)
        let result = playlist.popNextVideo(isResume: false, resolveVideo: { id in
            id == "B" ? nil : FakeVideo(id: id)
        })
        #expect(result?.video.id == "C")
    }

    @Test("All unresolvable returns nil")
    func allUnresolvable() {
        var playlist = makePlaylist(ids: ["A", "B"], currentIndex: 0)
        let result = playlist.popNextVideo(isResume: false, resolveVideo: { _ in nil as FakeVideo? })
        #expect(result == nil)
    }

    // MARK: - reshuffleEntries Invariant

    @Test("Reshuffle ensures first differs from old last")
    func reshuffleInvariant() {
        for _ in 0..<50 {
            var playlist = makePlaylist(ids: ["A", "B", "C", "D"])
            // Set last entry to "D"
            playlist.entries = [
                PlaylistEntry(videoId: "A", videoName: "A", secondaryName: "", duration: nil),
                PlaylistEntry(videoId: "B", videoName: "B", secondaryName: "", duration: nil),
                PlaylistEntry(videoId: "C", videoName: "C", secondaryName: "", duration: nil),
                PlaylistEntry(videoId: "D", videoName: "D", secondaryName: "", duration: nil),
            ]
            let lastBefore = playlist.entries.last!.videoId
            playlist.reshuffleEntries()
            #expect(playlist.entries.first!.videoId != lastBefore)
        }
    }

    // MARK: - On-screen index resolution (progress sidecar)
    //
    // The extension's cursor runs one entry ahead of the screen (the
    // renderer pre-pops its next reader), so the sidecar resolves the
    // presenting video's index by searching BACKWARDS from the cursor.

    @Test("index(ofVideoId:) resolves the entry at the cursor")
    func indexOfVideoAtCursor() {
        let pl = makePlaylist(ids: ["a", "b", "c", "d"], currentIndex: 2)
        #expect(pl.index(ofVideoId: "c") == 2)
    }

    @Test("Cursor one ahead (pre-popped next reader) → on-screen entry is cursor − 1")
    func indexOfVideoBehindCursor() {
        let pl = makePlaylist(ids: ["a", "b", "c", "d"], currentIndex: 3)
        #expect(pl.index(ofVideoId: "c") == 2)
        #expect(pl.index(ofVideoId: "a") == 0)
    }

    @Test("Backward search wraps past index 0")
    func indexOfVideoWraps() {
        let pl = makePlaylist(ids: ["a", "b", "c", "d"], currentIndex: 0)
        #expect(pl.index(ofVideoId: "d") == 3)
        #expect(pl.index(ofVideoId: "c") == 2)
    }

    @Test("Duplicate entries resolve to the occurrence at or just before the cursor")
    func indexOfDuplicateVideo() {
        let pl = makePlaylist(ids: ["x", "a", "x", "b", "x"], currentIndex: 3)
        #expect(pl.index(ofVideoId: "x") == 2)
        #expect(pl.index(ofVideoId: "x", searchingBackFrom: 1) == 0)
        #expect(pl.index(ofVideoId: "x", searchingBackFrom: 4) == 4)
    }

    @Test("Absent video and empty playlist → nil")
    func indexOfMissingVideo() {
        #expect(makePlaylist(ids: ["a", "b"], currentIndex: 1).index(ofVideoId: "zzz") == nil)
        #expect(makePlaylist(ids: [], currentIndex: 0).index(ofVideoId: "a") == nil)
    }
}

// MARK: - Bounded Loop Plan (file engine)

/// Tests for the pass-boundary decision behind the wallpaper extension's
/// bounded looping (PlaybackMath.boundedLoopPlan). Times are timebase
/// seconds; a pass runs from passStart to passStart + clipDuration.
@Suite("Bounded Loop Plan")
struct BoundedLoopPlanTests {

    @Test("60 s on a 10 s clip queues five more passes, then advances at the sixth pass end")
    func sixPassesExactly() {
        var passStart = 0.0
        var loops = 0
        while true {
            let plan = PlaybackMath.boundedLoopPlan(passStart: passStart, clipDuration: 10, budgetStart: 0, budget: 60)
            guard plan.loopAgain else {
                #expect(plan.cutAt == nil)   // budget ends exactly at the pass end → natural EOF
                break
            }
            loops += 1
            passStart += 10
        }
        #expect(loops == 5)
        #expect(passStart == 50)
    }

    @Test("Budget shorter than the clip cuts mid-pass at budgetStart + budget")
    func shortBudgetCutsMidPass() {
        let plan = PlaybackMath.boundedLoopPlan(passStart: 0, clipDuration: 600, budgetStart: 0, budget: 60)
        #expect(plan.loopAgain == false)
        #expect(plan.cutAt == 60)
    }

    @Test("Budget not a multiple of the clip: loops while a pass fits, then cuts inside the last pass")
    func nonMultipleBudget() {
        // 25 s on a 10 s clip: the passes at 0 and 10 loop, the pass at 20 cuts at 25.
        #expect(PlaybackMath.boundedLoopPlan(passStart: 0, clipDuration: 10, budgetStart: 0, budget: 25).loopAgain == true)
        #expect(PlaybackMath.boundedLoopPlan(passStart: 10, clipDuration: 10, budgetStart: 0, budget: 25).loopAgain == true)
        let last = PlaybackMath.boundedLoopPlan(passStart: 20, clipDuration: 10, budgetStart: 0, budget: 25)
        #expect(last.loopAgain == false)
        #expect(last.cutAt == 25)
    }

    @Test("Cold-start resume: the window opens at the resumed position, passes start at their PTS base")
    func resumedWindow() {
        // Resumed 22.7 s into a 30 s clip with a 60 s budget → the window ends at 82.7.
        #expect(PlaybackMath.boundedLoopPlan(passStart: 0, clipDuration: 30, budgetStart: 22.7, budget: 60).loopAgain == true)
        #expect(PlaybackMath.boundedLoopPlan(passStart: 30, clipDuration: 30, budgetStart: 22.7, budget: 60).loopAgain == true)
        let last = PlaybackMath.boundedLoopPlan(passStart: 60, clipDuration: 30, budgetStart: 22.7, budget: 60)
        #expect(last.loopAgain == false)
        #expect(last.cutAt.map { abs($0 - 82.7) < 1e-9 } == true)
    }

    @Test("Stubs shorter than minTail snap to the pass edges")
    func minTailSnapping() {
        // 10.5 s on a 10 s clip: the extra half second isn't worth another pass.
        let tail = PlaybackMath.boundedLoopPlan(passStart: 0, clipDuration: 10, budgetStart: 0, budget: 10.5)
        #expect(tail.loopAgain == false)
        #expect(tail.cutAt == nil)
        // 9.6 s on a 10 s clip: cutting 0.4 s before the natural end is pointless.
        let nearEnd = PlaybackMath.boundedLoopPlan(passStart: 0, clipDuration: 10, budgetStart: 0, budget: 9.6)
        #expect(nearEnd.loopAgain == false)
        #expect(nearEnd.cutAt == nil)
        // 0.3 s budget: no sub-second stub either.
        let stub = PlaybackMath.boundedLoopPlan(passStart: 0, clipDuration: 10, budgetStart: 0, budget: 0.3)
        #expect(stub.loopAgain == false)
        #expect(stub.cutAt == nil)
    }

    @Test("No budget, no clip length, or non-finite input → play once")
    func degenerateInputs() {
        #expect(PlaybackMath.boundedLoopPlan(passStart: 0, clipDuration: 10, budgetStart: 0, budget: 0).loopAgain == false)
        #expect(PlaybackMath.boundedLoopPlan(passStart: 0, clipDuration: 0, budgetStart: 0, budget: 60).loopAgain == false)
        #expect(PlaybackMath.boundedLoopPlan(passStart: 0, clipDuration: .nan, budgetStart: 0, budget: 60).cutAt == nil)
        #expect(PlaybackMath.boundedLoopPlan(passStart: 0, clipDuration: 10, budgetStart: .infinity, budget: 60).loopAgain == false)
    }
}

@Suite("Resume clamp + gapless re-base")
struct ResumeClampTests {
    @Test("resume position inside the clip is kept")
    func inRange() {
        #expect(PlaybackMath.resumeStart(requested: 5, clipDuration: 12) == 5)
        #expect(PlaybackMath.resumeStart(requested: 10.9, clipDuration: 12) == 10.9)
    }

    @Test("stale positions past the clip, inside the tail, negative or nil start from 0")
    func outOfRange() {
        #expect(PlaybackMath.resumeStart(requested: 16.3, clipDuration: 12) == 0)
        #expect(PlaybackMath.resumeStart(requested: 11.2, clipDuration: 12) == 0)   // inside the 1 s tail
        #expect(PlaybackMath.resumeStart(requested: 12.0, clipDuration: 12) == 0)
        #expect(PlaybackMath.resumeStart(requested: -3, clipDuration: 12) == 0)
        #expect(PlaybackMath.resumeStart(requested: 0, clipDuration: 12) == 0)
        #expect(PlaybackMath.resumeStart(requested: nil, clipDuration: 12) == 0)
        #expect(PlaybackMath.resumeStart(requested: .nan, clipDuration: 12) == 0)
    }

    @Test("unknown clip duration trusts the request")
    func unknownDuration() {
        #expect(PlaybackMath.resumeStart(requested: 16.3, clipDuration: 0) == 16.3)
        #expect(PlaybackMath.resumeStart(requested: 16.3, clipDuration: .nan) == 16.3)
    }

    @Test("gapless swap keeps the enqueued end when the decoder is ahead")
    func swapAhead() {
        let ahead = PlaybackMath.gaplessSwapBase(enqueuedEnd: 12.0, now: 11.3)
        #expect(ahead.base == 12.0)
        #expect(ahead.rebased == false)
        let equal = PlaybackMath.gaplessSwapBase(enqueuedEnd: 12.0, now: 12.0)
        #expect(equal.base == 12.0)
        #expect(equal.rebased == false)
    }

    @Test("gapless swap re-bases to now when the decoder is behind")
    func swapBehind() {
        let cold = PlaybackMath.gaplessSwapBase(enqueuedEnd: 0, now: 16.31)
        #expect(cold.base == 16.31)
        #expect(cold.rebased == true)
        let late = PlaybackMath.gaplessSwapBase(enqueuedEnd: 5.93, now: 16.31)
        #expect(late.base == 16.31)
        #expect(late.rebased == true)
        let bad = PlaybackMath.gaplessSwapBase(enqueuedEnd: 5.93, now: .nan)
        #expect(bad.base == 5.93)
        #expect(bad.rebased == false)
    }
}

// MARK: - Saver launch pop rule

@Suite("Saver launch pop rule")
struct PlaylistPopRuleTests {

    private let record: (index: Int, timestamp: Double?) = (index: 0, timestamp: 12.5)

    private func makePlaylist(ids: [String], currentIndex: Int, cycleMode: PlaylistCycleMode = .loop) -> PersistedPlaylist {
        let entries = ids.map { PlaylistEntry(videoId: $0, videoName: $0, secondaryName: "", duration: nil) }
        return PersistedPlaylist(entries: entries, currentIndex: currentIndex, playbackTimestamp: nil,
                                 filterMode: 0, filterStrings: [], generatedAt: Date(), cycleMode: cycleMode)
    }

    @Test("without a request: cold resume, teardown resume, plain advance")
    func baseline() {
        let cold = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 30, teardownResume: nil, advanceRequested: false)
        #expect(cold == .init(isResume: true, resumeTimestamp: 30, cursorOverride: nil, path: .coldResume))
        let teardown = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: nil, teardownResume: record, advanceRequested: false)
        #expect(teardown == .init(isResume: true, resumeTimestamp: 12.5, cursorOverride: 0, path: .teardownResume))
        let advance = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: nil, teardownResume: nil, advanceRequested: false)
        #expect(advance == .init(isResume: false, resumeTimestamp: nil, cursorOverride: nil, path: .advance))
    }

    @Test("a launch advance drops the resume position but keeps the teardown record's cursor")
    func launchAdvance() {
        let cold = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 30, teardownResume: nil, advanceRequested: true)
        #expect(cold == .init(isResume: false, resumeTimestamp: nil, cursorOverride: nil, path: .launchAdvance(overrode: .coldResume)))
        let teardown = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: nil, teardownResume: record, advanceRequested: true)
        #expect(teardown == .init(isResume: false, resumeTimestamp: nil, cursorOverride: 0, path: .launchAdvance(overrode: .teardownResume)))
        let plain = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: nil, teardownResume: nil, advanceRequested: true)
        #expect(plain == .init(isResume: false, resumeTimestamp: nil, cursorOverride: nil, path: .launchAdvance(overrode: .nothing)))
    }

    @Test("a teardown record never applies to an activation's first pop")
    func recordIgnoredOnFirstActivation() {
        let resume = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 3, teardownResume: record, advanceRequested: false)
        #expect(resume.cursorOverride == nil)
        #expect(resume.path == .coldResume)
        let advance = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 3, teardownResume: record, advanceRequested: true)
        #expect(advance.cursorOverride == nil)
        #expect(advance.path == .launchAdvance(overrode: .coldResume))
    }

    @Test("end to end: the launch advance lands on the entry after the one on screen")
    func popLandsOnNext() {
        // After a teardown: on screen A (index 0), stored cursor 1 (pre-popped B).
        var playlist = makePlaylist(ids: ["A", "B", "C"], currentIndex: 1)
        let decision = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: nil,
                                              teardownResume: (index: 0, timestamp: 5), advanceRequested: true)
        if let cursor = decision.cursorOverride { playlist.currentIndex = cursor }
        let popped = playlist.popNextVideo(isResume: decision.isResume, resolveVideo: { FakeVideo(id: $0) })
        #expect(popped?.video == FakeVideo(id: "B"))

        // Cold start: the sidecar cursor IS the on-screen entry.
        var cold = makePlaylist(ids: ["A", "B", "C"], currentIndex: 0)
        let coldDecision = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 9, teardownResume: nil, advanceRequested: true)
        let coldPop = cold.popNextVideo(isResume: coldDecision.isResume, resolveVideo: { FakeVideo(id: $0) })
        #expect(coldPop?.video == FakeVideo(id: "B"))

        // Shuffle wrap on an advance still reshuffles.
        var wrap = makePlaylist(ids: ["A", "B", "C"], currentIndex: 2, cycleMode: .shuffle)
        let wrapDecision = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: nil, teardownResume: nil, advanceRequested: true)
        let wrapPop = wrap.popNextVideo(isResume: wrapDecision.isResume, resolveVideo: { FakeVideo(id: $0) })
        #expect(wrapPop?.didReshuffle == true)
    }
}

// MARK: - Overlay cut delay

@Suite("Overlay cut delay")
struct OverlayCutDelayTests {

    @Test("apply now once the content position reached zero")
    func applyNow() {
        #expect(PlaybackMath.overlayCutDelay(position: 0, rate: 1) == nil)
        #expect(PlaybackMath.overlayCutDelay(position: 3.2, rate: 0.125) == nil)
        #expect(PlaybackMath.overlayCutDelay(position: .nan, rate: 1) == nil)
    }

    @Test("hold for the remaining time to the cut, floored and capped")
    func hold() {
        #expect(PlaybackMath.overlayCutDelay(position: -0.5, rate: 1) == 0.5)
        #expect(PlaybackMath.overlayCutDelay(position: -2, rate: 1) == 1.0)
        #expect(PlaybackMath.overlayCutDelay(position: -2, rate: 0.125) == 1.0)
        #expect(PlaybackMath.overlayCutDelay(position: -0.05, rate: 1) == 0.1)
        #expect(PlaybackMath.overlayCutDelay(position: -2, rate: 0) == 1.0)
    }
}

// From the second Magic Window Air harvest (2026-12): navigation landing
// on the right video, and the download / rotation bookkeeping rules.

@Suite("Jump and Previous landing")
struct JumpLandingTests {
    private let a = URL(fileURLWithPath: "/videos/a.mov")
    private let b = URL(fileURLWithPath: "/videos/b.mov")
    private let c = URL(fileURLWithPath: "/videos/c.mov")

    @Test("A different video is always loaded fresh")
    func differentVideoRebuilds() {
        #expect(PlaybackMath.jumpAction(pick: b, playing: a, buffered: b) == .rebuild)
        #expect(PlaybackMath.jumpAction(pick: b, playing: a, buffered: c) == .rebuild)
        #expect(PlaybackMath.jumpAction(pick: b, playing: a, buffered: nil) == .rebuild)
    }

    @Test("The video already playing restarts; the buffered NEXT entry is not played instead")
    func playingVideoRestarts() {
        // The buffer holds the next entry (the usual case): rebuild.
        #expect(PlaybackMath.jumpAction(pick: a, playing: a, buffered: b) == .rebuild)
        // Nothing buffered (deep pause): rebuild, not a deferred pop of the next.
        #expect(PlaybackMath.jumpAction(pick: a, playing: a, buffered: nil) == .rebuild)
        // The buffer holds the same video (repeat-one, a playlist of one): use it.
        #expect(PlaybackMath.jumpAction(pick: a, playing: a, buffered: a) == .swapBuffered)
    }

    @Test("No pick keeps the buffered swap")
    func noPick() {
        #expect(PlaybackMath.jumpAction(pick: nil, playing: a, buffered: b) == .swapBuffered)
    }

    private func playlist(_ ids: [String], cursor: Int) -> PersistedPlaylist {
        PersistedPlaylist(
            entries: ids.map { PlaylistEntry(videoId: $0, videoName: $0, secondaryName: "", duration: nil) },
            currentIndex: cursor, playbackTimestamp: nil, filterMode: 0, filterStrings: [],
            generatedAt: Date(), cycleMode: .loop)
    }

    @Test("Previous steps back from the entry on screen, not from the cursor one ahead")
    func previousFromOnScreen() {
        // "b" is on screen; the cursor already sits on the pre-popped "c".
        var list = playlist(["a", "b", "c", "d"], cursor: 2)
        // From the cursor, Previous hands out "b" again (the bug).
        var fromCursor = list
        #expect(fromCursor.popPreviousVideo(resolveVideo: { $0 })?.video == "b")
        // Anchored on the screen, it hands out "a".
        list.currentIndex = list.cursorOnScreen(videoId: "b")
        #expect(list.currentIndex == 1)
        #expect(list.popPreviousVideo(resolveVideo: { $0 })?.video == "a")
        #expect(list.currentIndex == 0)
    }

    @Test("A video that is not in the playlist leaves the cursor alone")
    func unknownOnScreen() {
        let list = playlist(["a", "b", "c"], cursor: 2)
        #expect(list.cursorOnScreen(videoId: "zzz") == 2)
    }

    @Test("Previous at the first entry wraps to the last")
    func previousWraps() {
        var list = playlist(["a", "b", "c"], cursor: 1)   // "a" on screen
        list.currentIndex = list.cursorOnScreen(videoId: "a")
        #expect(list.popPreviousVideo(resolveVideo: { $0 })?.video == "c")
    }
}

@Suite("Download and rotation bookkeeping")
struct DownloadBookkeepingTests {

    @Test("A cancelled or self-retried download is not held against the video")
    func noBackoff() {
        #expect(CriticalDownloadRule.failureBackoff(error: nil) == nil)
        #expect(CriticalDownloadRule.failureBackoff(error: VideoDownload.md5MismatchErrorMessage) == nil)
        #expect(CriticalDownloadRule.failureBackoff(error: VideoDownload.staleURLErrorMessage) == nil)
        #expect(CriticalDownloadRule.failureBackoff(error: VideoDownload.renditionChangedErrorMessage) == nil)
    }

    @Test("A download discarded at the cache limit backs off critical picks")
    func cacheLimitBackoff() {
        #expect(CriticalDownloadRule.failureBackoff(error: VideoDownload.cacheLimitErrorMessage) == CriticalDownloadRule.transientBackoff)
    }

    @Test("A file the server refuses backs off for hours; anything else for minutes")
    func backoffLengths() {
        let prefix = VideoDownload.httpErrorMessagePrefix
        #expect(CriticalDownloadRule.failureBackoff(error: prefix + "404") == CriticalDownloadRule.brokenFileBackoff)
        #expect(CriticalDownloadRule.failureBackoff(error: prefix + "403") == CriticalDownloadRule.brokenFileBackoff)
        // Timeouts and rate limits clear up on their own.
        #expect(CriticalDownloadRule.failureBackoff(error: prefix + "408") == CriticalDownloadRule.transientBackoff)
        #expect(CriticalDownloadRule.failureBackoff(error: prefix + "429") == CriticalDownloadRule.transientBackoff)
        #expect(CriticalDownloadRule.failureBackoff(error: prefix + "503") == CriticalDownloadRule.transientBackoff)
        #expect(CriticalDownloadRule.failureBackoff(error: "The network connection was lost.") == CriticalDownloadRule.transientBackoff)
    }

    @Test("Only failures still backing off are passed over")
    func recentFailures() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let failures = ["old": now.addingTimeInterval(-1), "edge": now, "fresh": now.addingTimeInterval(60)]
        #expect(CriticalDownloadRule.recentFailures(failures, now: now) == ["fresh"])
    }

    @Test("A monthly rotation is due one calendar month after the last, whatever the month's length")
    func monthlyDue() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
            calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
        }
        #expect(Cache.monthlyRotationDue(lastRun: nil, now: date(2026, 1, 1), calendar: calendar))
        // A 31-day month: 30 days later is NOT due yet (the old fixed gate said it was).
        #expect(!Cache.monthlyRotationDue(lastRun: date(2026, 1, 1), now: date(2026, 1, 31), calendar: calendar))
        #expect(Cache.monthlyRotationDue(lastRun: date(2026, 1, 1), now: date(2026, 2, 1), calendar: calendar))
        // February: due after 28 days, where 30 days would have waited longer.
        #expect(Cache.monthlyRotationDue(lastRun: date(2026, 2, 1), now: date(2026, 3, 1), calendar: calendar))
        // End of month clamps (Jan 31 → Feb 28).
        #expect(Cache.monthlyRotationDue(lastRun: date(2026, 1, 31), now: date(2026, 2, 28), calendar: calendar))
        #expect(!Cache.monthlyRotationDue(lastRun: date(2026, 1, 31), now: date(2026, 2, 27), calendar: calendar))
    }
}

// From the Magic Window Air harvest, batch B (2026-12): the saved picture
// and the saved position must be the same frame of the same video.

@Suite("Playlist progress is matched by video, not by index")
struct PlaylistProgressPositionTests {

    private func makePlaylist(ids: [String], currentIndex: Int = 0) -> PersistedPlaylist {
        let entries = ids.map { PlaylistEntry(videoId: $0, videoName: $0, secondaryName: "", duration: nil) }
        return PersistedPlaylist(entries: entries, currentIndex: currentIndex, playbackTimestamp: nil,
                                 filterMode: 0, filterStrings: [], generatedAt: Date(timeIntervalSinceNow: -60), cycleMode: .shuffle)
    }

    private func progress(index: Int, videoId: String?, timestamp: Double? = 50.4) -> PlaylistProgress {
        PlaylistProgress(currentIndex: index, playbackTimestamp: timestamp, updatedAt: Date(), videoId: videoId)
    }

    @Test("an index from a reshuffled order is corrected to where the video is")
    func reshuffledOrder() {
        // On disk "salton" is at 1; the extension's own order had it at 7.
        let onDisk = makePlaylist(ids: ["sierra", "salton", "napa", "mary", "sausalito", "gabriel", "ivanpah", "shasta", "oak"])
        let position = onDisk.position(of: progress(index: 7, videoId: "salton"))
        #expect(position.index == 1)
        #expect(position.timestamp == 50.4)
    }

    @Test("the same order keeps the index and the time")
    func sameOrder() {
        let playlist = makePlaylist(ids: ["a", "b", "c"])
        let position = playlist.position(of: progress(index: 2, videoId: "c", timestamp: 9))
        #expect(position.index == 2)
        #expect(position.timestamp == 9)
    }

    @Test("a video listed twice resolves to the occurrence at the saved index")
    func duplicates() {
        let playlist = makePlaylist(ids: ["x", "a", "x", "b"])
        #expect(playlist.position(of: progress(index: 2, videoId: "x")).index == 2)
        #expect(playlist.position(of: progress(index: 0, videoId: "x")).index == 0)
    }

    @Test("a video no longer in the playlist keeps the cursor and drops the time")
    func videoGone() {
        let playlist = makePlaylist(ids: ["a", "b", "c"], currentIndex: 1)
        let position = playlist.position(of: progress(index: 2, videoId: "gone"))
        #expect(position.index == 1)
        #expect(position.timestamp == nil)
    }

    @Test("a file from an older build, with no video named, is read by index as before")
    func olderFile() throws {
        let json = #"{"currentIndex": 7, "playbackTimestamp": 12.5, "updatedAt": 700000000}"#
        let old = try JSONDecoder().decode(PlaylistProgress.self, from: Data(json.utf8))
        #expect(old.videoId == nil)
        let playlist = makePlaylist(ids: ["a", "b", "c"])
        let position = playlist.position(of: old)
        #expect(position.index == 2)
        #expect(position.timestamp == 12.5)
    }

    @Test("an empty playlist and a negative index stay in range")
    func bounds() {
        #expect(makePlaylist(ids: []).position(of: progress(index: 4, videoId: "a")).index == 0)
        #expect(makePlaylist(ids: ["a", "b"]).position(of: progress(index: -3, videoId: nil)).index == 0)
    }

    // MARK: The time belongs to the video

    @Test("the time is kept only when the adopted index plays the saved video")
    func timeFollowsTheVideo() {
        let playlist = makePlaylist(ids: ["a", "b", "c"])
        let saved = progress(index: 0, videoId: "a", timestamp: 40)
        #expect(playlist.timestamp(of: saved, at: 0) == 40)
        // The app's now-playing echo moved the index to another video.
        #expect(playlist.timestamp(of: saved, at: 1) == nil)
        #expect(playlist.timestamp(of: saved, at: 9) == nil)
        // An older build's progress names no video: its time is kept.
        #expect(playlist.timestamp(of: progress(index: 0, videoId: nil, timestamp: 40), at: 1) == 40)
    }

    // MARK: What is logged

    @Test("a note is made for a corrected index, a missing video and a clamped index, and not otherwise")
    func notes() {
        let playlist = makePlaylist(ids: ["a", "b", "c"], currentIndex: 1)
        #expect(playlist.placementNote(of: progress(index: 2, videoId: "c")) == nil)
        #expect(playlist.placementNote(of: progress(index: 0, videoId: "c")) == "index 0 → 2 in this order (c)")
        #expect(playlist.placementNote(of: progress(index: 1, videoId: "gone"))
                == "video gone is not in this playlist: cursor kept at 1, time dropped")
        #expect(playlist.placementNote(of: progress(index: 7, videoId: nil)) == "index 7 → 2 in this order (no video named)")
    }

    // MARK: The merge both readers use

    private func state(shared: PersistedPlaylist?, screens: [String: PersistedPlaylist] = [:]) -> PlaylistState {
        PlaylistState(sharedPlaylist: shared, screenPlaylists: screens)
    }

    @Test("the merge places a screen's and the shared playlist's progress by video, and says so")
    func mergePlacesByVideo() {
        var playlists = state(shared: makePlaylist(ids: ["a", "b", "c"]),
                              screens: ["screen-1": makePlaylist(ids: ["x", "y", "z"])])
        var notes: [String] = []
        let merged = playlists.merge(
            PlaylistProgressState(sharedProgress: progress(index: 0, videoId: "c", timestamp: 5),
                                  screenProgress: ["screen-1": progress(index: 2, videoId: "x", timestamp: 6)]),
            note: { notes.append($0) })
        #expect(merged)
        #expect(playlists.sharedPlaylist?.currentIndex == 2)
        #expect(playlists.sharedPlaylist?.playbackTimestamp == 5)
        #expect(playlists.screenPlaylists["screen-1"]?.currentIndex == 0)
        #expect(playlists.screenPlaylists["screen-1"]?.playbackTimestamp == 6)
        #expect(notes.sorted() == ["saved progress index 0 → 2 in this order (c) (scope=shared)",
                                   "saved progress index 2 → 0 in this order (x) (scope=screen-1)"])
    }

    @Test("progress older than the playlist, or for a screen with no playlist, is not merged")
    func mergeIgnoresOlderProgress() {
        var playlists = state(shared: nil, screens: ["screen-1": makePlaylist(ids: ["x", "y"], currentIndex: 1)])
        let old = PlaylistProgress(currentIndex: 0, playbackTimestamp: 9,
                                   updatedAt: Date(timeIntervalSinceNow: -3600), videoId: "x")
        let merged = playlists.merge(PlaylistProgressState(sharedProgress: old,
                                                           screenProgress: ["screen-1": old, "screen-2": old]))
        #expect(!merged)
        #expect(playlists.screenPlaylists["screen-1"]?.currentIndex == 1)
        #expect(playlists.screenPlaylists["screen-1"]?.playbackTimestamp == nil)
    }

    @Test("an index moved by the caller to another video loses the saved time")
    func mergeDropsTimeWhenTheIndexMoves() {
        var playlists = state(shared: nil, screens: ["screen-1": makePlaylist(ids: ["a", "b", "c"])])
        var asked: [String?] = []
        playlists.merge(
            PlaylistProgressState(sharedProgress: nil, screenProgress: ["screen-1": progress(index: 0, videoId: "a", timestamp: 40)]),
            adopting: { index, _, scope in
                asked.append(scope)
                return index + 1
            })
        #expect(asked == ["screen-1"])
        #expect(playlists.screenPlaylists["screen-1"]?.currentIndex == 1)
        #expect(playlists.screenPlaylists["screen-1"]?.playbackTimestamp == nil)
    }

    @Test("the progress file keeps the video's name through encoding")
    func roundTrip() throws {
        let file = PlaylistProgressState(sharedProgress: nil, screenProgress: ["screen-1": progress(index: 3, videoId: "salton")])
        let read = try JSONDecoder().decode(PlaylistProgressState.self, from: JSONEncoder().encode(file))
        #expect(read.screenProgress["screen-1"]?.videoId == "salton")
        #expect(read.screenProgress["screen-1"]?.currentIndex == 3)
    }
}

@Suite("The saved picture is the frame on screen")
struct SavedPictureRuleTests {
    /// The 4K videos decode to 10-bit frames, which the 8-bit blit refuses,
    /// so every saved picture comes from the renderer's capture. It took
    /// the newest DECODED frame, which runs ahead of the screen: the
    /// picture a new Screen Saver process showed first was three frames
    /// past the place the video then resumed from (2026-12-04, measured
    /// against the video's own frames).
    @Test("the frame on screen is the picture; the newest decoded one only when the screen's gives none")
    func onScreenFirst() {
        let make: (String) -> String? = { $0 == "no image" ? nil : "picture of \($0)" }
        #expect(SavedPictureRule.picture(onScreen: "on screen", newestDecoded: "ahead", make) == "picture of on screen")
        #expect(SavedPictureRule.picture(onScreen: nil, newestDecoded: "ahead", make) == "picture of ahead")
        #expect(SavedPictureRule.picture(onScreen: "no image", newestDecoded: "ahead", make) == "picture of ahead")
        #expect(SavedPictureRule.picture(onScreen: nil, newestDecoded: nil, make) == nil)
    }

    /// The position is saved when a window is invalidated, whatever was
    /// saved before. A picture passed over then for coming within three
    /// seconds of the Screen Saver's exit was left behind the position:
    /// in Screen Saver Only the video plays on at 1/8 speed in between.
    @Test("a save when the window goes is never passed over for coming soon after another")
    func theLastSaveIsNotDebounced() {
        #expect(SavedPictureRule.isDebounced(reason: "saver-exit-ramp", isScreenSaver: true, sinceLast: 1))
        #expect(SavedPictureRule.isDebounced(reason: "activity-suspend", isScreenSaver: true, sinceLast: 2.9))
        #expect(!SavedPictureRule.isDebounced(reason: "saver-exit-ramp", isScreenSaver: true, sinceLast: 3))
        #expect(!SavedPictureRule.isDebounced(reason: "saver-exit-ramp", isScreenSaver: true, sinceLast: nil))
        #expect(!SavedPictureRule.isDebounced(reason: SavedPictureRule.windowGone, isScreenSaver: true, sinceLast: 0.2))
    }

    /// Only the Screen Saver's window: its process is the one that ends and
    /// starts again from the picture. A desktop's windows go in bursts
    /// (Spaces, a spanned canvas) and each would write a 4K picture.
    @Test("a desktop window going is debounced as every other save is")
    func desktopWindowsStayDebounced() {
        #expect(SavedPictureRule.isDebounced(reason: SavedPictureRule.windowGone, isScreenSaver: false, sinceLast: 0.2))
        #expect(!SavedPictureRule.isDebounced(reason: SavedPictureRule.windowGone, isScreenSaver: false, sinceLast: 3))
    }

    /// Ahead of a cut the renderer already names the next video and its
    /// position there is not yet positive. Nothing was saved then, so a
    /// Screen Saver ending in those moments resumed the outgoing video from
    /// its last timed save, up to 30 s back. The next video from its start
    /// is what was about to play.
    @Test("before a cut the next video is saved from its start; a renderer that has not played saves nothing")
    func positionToSave() {
        #expect(SavedPictureRule.positionToSave(position: 61.8, beforeCut: false, playing: true) == .at(61.8))
        #expect(SavedPictureRule.positionToSave(position: 0, beforeCut: true, playing: true) == .fromStart)
        #expect(SavedPictureRule.positionToSave(position: 0, beforeCut: false, playing: true) == .nothing)
    }

    /// A wallpaper paused in the last moments of a video stays on that
    /// video: saved as the next one, a new extension process (an update)
    /// changed the scene of a desktop that was standing still. Nothing is
    /// saved for it then, as before the rule for a cut.
    @Test("a paused video before its cut is not saved as the next one")
    func pausedBeforeCutSavesNothing() {
        #expect(SavedPictureRule.positionToSave(position: 0, beforeCut: true, playing: false) == .nothing)
        #expect(SavedPictureRule.positionToSave(position: 61.8, beforeCut: false, playing: false) == .at(61.8))
    }

    /// The position is the timebase less the published offset, read one
    /// after the other. While the renderer rebuilds its timeline (a resume
    /// from a deep pause) the offset it has published is the old one and
    /// the timebase is already back at the resumed position: far below
    /// zero, and not a cut. Taken for one, the playing video was saved from
    /// its start. A real cut is never further off than the feed runs ahead.
    @Test("with no frame on screen, the second prime leaves a live frame alone")
    func secondPrimeKeepsALiveFrame() {
        // The frame on screen always replaces what the window was primed with.
        #expect(SavedPictureRule.secondPrimeReplaces(frameOnScreen: true, primedWithLiveFrame: true))
        #expect(SavedPictureRule.secondPrimeReplaces(frameOnScreen: true, primedWithLiveFrame: false))
        // The last decoded frame replaces a saved picture or nothing, never a live frame.
        #expect(SavedPictureRule.secondPrimeReplaces(frameOnScreen: false, primedWithLiveFrame: false))
        #expect(!SavedPictureRule.secondPrimeReplaces(frameOnScreen: false, primedWithLiveFrame: true))
    }

    @Test("only a position just below zero is before a cut")
    func beforeCutIsWithinTheFeedsLead() {
        #expect(SavedPictureRule.isBeforeCut(rawPosition: -0.1))
        #expect(SavedPictureRule.isBeforeCut(rawPosition: -2.9))
        #expect(!SavedPictureRule.isBeforeCut(rawPosition: -3))
        #expect(!SavedPictureRule.isBeforeCut(rawPosition: -260))
        #expect(!SavedPictureRule.isBeforeCut(rawPosition: 0))
        #expect(!SavedPictureRule.isBeforeCut(rawPosition: 40))
        #expect(!SavedPictureRule.isBeforeCut(rawPosition: .nan))
    }

    /// The exit ramp's save and the invalidate's ran their encodes side by
    /// side. When the older finished last, its picture was left on disk with
    /// the newer position, and the next Screen Saver jumped forward at its
    /// start (review of 2026-12-05).
    @Test("an older picture is never written over a newer one of the same display")
    func writeOrder() {
        var order = SavedPictureRule.WriteOrder()
        let exitRamp = order.take()
        let invalidate = order.take()
        #expect(order.isCurrent(invalidate, display: 1))
        order.wrote(invalidate, display: 1)
        #expect(!order.isCurrent(exitRamp, display: 1))
        // Another display keeps its own order.
        #expect(order.isCurrent(exitRamp, display: 2))
        // In order, each is written.
        let next = order.take()
        #expect(order.isCurrent(next, display: 1))
        order.wrote(next, display: 1)
        order.wrote(exitRamp, display: 1)
        #expect(!order.isCurrent(invalidate, display: 1), "an older write does not take the order back")
        #expect(order.isCurrent(order.take(), display: 1))
    }

    /// Only a picture written records what the disk shows, and a picture
    /// written without an identity clears it.
    @Test("the ledger knows the frame on disk and keeps the order")
    func ledger() {
        var ledger = SavedPictureRule.Ledger()
        let first = ledger.take()
        ledger.wrote(first, display: 1, identity: "a@12.30")
        #expect(ledger.isOnDisk("a@12.30", display: 1))
        #expect(!ledger.isOnDisk("a@20.00", display: 1))
        #expect(!ledger.isOnDisk("a@12.30", display: 2), "displays are apart")
        #expect(!ledger.mayWrite(first, display: 1))
        let unknown = ledger.take()
        ledger.wrote(unknown, display: 1, identity: nil)
        #expect(!ledger.isOnDisk("a@12.30", display: 1))
    }

    /// Frame A on disk, frame B still encoding, and a last save that finds
    /// A on screen again: its skip is the display's latest, so B is not
    /// written after it.
    @Test("a save skipped for the frame on disk takes its place in the order")
    func skippedSaveTakesItsPlace() {
        var ledger = SavedPictureRule.Ledger()
        ledger.wrote(ledger.take(), display: 1, identity: "a@12.30")
        let encodingB = ledger.take()
        let otherDisplay = ledger.take()
        let lastA = ledger.take()
        let skipped = ledger.skipsSave(of: "a@12.30", numbered: lastA, display: 1)
        #expect(skipped)
        #expect(!ledger.mayWrite(encodingB, display: 1), "the older encode is dropped")
        #expect(ledger.mayWrite(otherDisplay, display: 2), "another display's save is not")
        #expect(ledger.isOnDisk("a@12.30", display: 1))
        let later = ledger.take()
        let skippedLater = ledger.skipsSave(of: "b@1.00", numbered: later, display: 1)
        #expect(!skippedLater)
        #expect(ledger.mayWrite(later, display: 1), "a save that is not skipped keeps its turn")
    }

    @Test("a saved time goes only with the video it was saved for")
    func aSavedTimeStaysWithItsVideo() {
        #expect(ExtensionVideoLoader.resumeTimestamp(42, savedFor: "a", handedOut: "a") == 42)
        #expect(ExtensionVideoLoader.resumeTimestamp(42, savedFor: "a", handedOut: "b") == nil)
        #expect(ExtensionVideoLoader.resumeTimestamp(42, savedFor: nil, handedOut: "a") == nil)
        #expect(ExtensionVideoLoader.resumeTimestamp(nil, savedFor: "a", handedOut: "a") == nil)
    }

    @Test("the same frame is the same picture; the next frame of a 30 FPS video is another")
    func identityIsPerFrame() {
        #expect(SavedPictureRule.identity(name: "a.mov", position: 65.712) == SavedPictureRule.identity(name: "a.mov", position: 65.712))
        #expect(SavedPictureRule.identity(name: "a.mov", position: 65.700) != SavedPictureRule.identity(name: "a.mov", position: 65.733))
        #expect(SavedPictureRule.identity(name: "a.mov", position: 65.7) != SavedPictureRule.identity(name: "b.mov", position: 65.7))
    }
}

@Suite("Saved position rule (pair write)")
struct SavedPositionPairTests {
    @Test("an old progress file without a video still merges by index")
    func oldSidecarMergesByIndex() throws {
        let json = #"{"screenProgress": {}, "sharedProgress": {"currentIndex": 1, "playbackTimestamp": 12.5, "updatedAt": 900000000}}"#
        let old = try JSONDecoder().decode(PlaylistProgressState.self, from: Data(json.utf8))
        let entries = ["a", "b", "c"].map { PlaylistEntry(videoId: $0, videoName: $0, secondaryName: "", duration: nil) }
        var playlists = PlaylistState(
            sharedPlaylist: PersistedPlaylist(entries: entries, currentIndex: 0, playbackTimestamp: nil, filterMode: 0,
                                              filterStrings: [], generatedAt: Date(timeIntervalSinceReferenceDate: 0),
                                              cycleMode: .shuffle),
            screenPlaylists: [:])
        let merged = playlists.merge(old)
        #expect(merged)
        #expect(playlists.sharedPlaylist?.currentIndex == 1)
        #expect(playlists.sharedPlaylist?.playbackTimestamp == 12.5)
    }

    @Test("a position is one value: scope, asset and time travel together")
    func positionValue() {
        let a = SavedPictureRule.Position(scope: nil, assetPath: "/v/a.mov", timestamp: 12.5)
        #expect(a == SavedPictureRule.Position(scope: nil, assetPath: "/v/a.mov", timestamp: 12.5))
        #expect(a != SavedPictureRule.Position(scope: "screen-1", assetPath: "/v/a.mov", timestamp: 12.5))
        #expect(a != SavedPictureRule.Position(scope: nil, assetPath: "/v/a.mov", timestamp: nil))
    }
}

// From the Magic Window Air harvest, batch D (2026-12): going on after a
// playlist reload, jumps and cuts by scope, and the pick kept across a
// rebuild. (Their source-reading tests and the shuffle-order tests are not
// ported.)

@Suite("Pop rule after a reload")
struct PopRuleAfterReloadTests {
    private func makePlaylist(ids: [String], currentIndex: Int) -> PersistedPlaylist {
        let entries = ids.map { PlaylistEntry(videoId: $0, videoName: $0, secondaryName: "", duration: nil) }
        return PersistedPlaylist(entries: entries, currentIndex: currentIndex, playbackTimestamp: nil,
                                 filterMode: 0, filterStrings: [], generatedAt: Date(), cycleMode: .loop)
    }

    @Test("after a reload the next pop advances from the video last handed out, not back to the saved entry")
    func reloadContinues() {
        // The reload made this pop "first": without the rule it resumed
        // the saved entry, which had just played.
        let decision = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 10.2, teardownResume: nil,
                                              advanceRequested: false, continuesAfterReload: true, continueCursor: 5)
        #expect(decision == .init(isResume: false, resumeTimestamp: nil, cursorOverride: 5, path: .reloadAdvance))

        // The video last handed out is no longer listed: advance from the saved cursor.
        let unlisted = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 10.2, teardownResume: nil,
                                              advanceRequested: false, continuesAfterReload: true, continueCursor: nil)
        #expect(unlisted == .init(isResume: false, resumeTimestamp: nil, cursorOverride: nil, path: .reloadAdvance))

        // Sausalito (0) on screen at the reload, Lake Mary (1) queued: the pop gives 2.
        var playlist = makePlaylist(ids: ["sausalito", "mary", "gabriel"], currentIndex: 0)
        let queued = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 10.2, teardownResume: nil,
                                            advanceRequested: false, continuesAfterReload: true,
                                            continueCursor: playlist.index(ofVideoId: "mary"))
        playlist.currentIndex = queued.cursorOverride ?? playlist.currentIndex
        #expect(playlist.popNextVideo(isResume: queued.isResume, resolveVideo: { $0 })?.video == "gabriel")
    }

    @Test("without a reload to continue from, the first pop still resumes the saved entry")
    func coldResumeUnchanged() {
        let decision = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 10.2, teardownResume: nil,
                                              advanceRequested: false)
        #expect(decision == .init(isResume: true, resumeTimestamp: 10.2, cursorOverride: nil, path: .coldResume))
    }

    @Test("the launch advance still wins over a reload")
    func launchAdvanceWins() {
        let decision = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 10.2, teardownResume: nil,
                                              advanceRequested: true, continuesAfterReload: true, continueCursor: 5)
        #expect(decision.path == .launchAdvance(overrode: .coldResume))
    }
}

@Suite("Playlist reload continuity")
struct PlaylistReloadContinuityTests {

    private func makePlaylist(ids: [String], currentIndex: Int) -> PersistedPlaylist {
        let entries = ids.map { PlaylistEntry(videoId: $0, videoName: $0, secondaryName: "", duration: nil) }
        return PersistedPlaylist(entries: entries, currentIndex: currentIndex, playbackTimestamp: nil,
                                 filterMode: 0, filterStrings: [], generatedAt: Date(), cycleMode: .loop)
    }

    @Test("a scope that keeps its video continues until a pop hands a video out")
    func continuesUntilHandedOut() {
        var continuity = PlaylistReloadContinuity()
        #expect(!continuity.continues(scope: "a"))
        continuity.keepsVideo(scope: "a")
        // Asking does not use it up: a pop that finds nothing asks again.
        #expect(continuity.continues(scope: "a"))
        #expect(continuity.continues(scope: "a"))
        #expect(!continuity.continues(scope: "b"))
        continuity.handedOut("v1", scope: "a")
        #expect(!continuity.continues(scope: "a"))
    }

    @Test("a renderer that is gone, or about to be made, has nothing to continue")
    func rendererGone() {
        var continuity = PlaylistReloadContinuity()
        continuity.keepsVideo(scope: "a")
        continuity.rendererGone(scope: "a")
        #expect(!continuity.continues(scope: "a"))
    }

    @Test("a cut ends it")
    func cut() {
        var continuity = PlaylistReloadContinuity()
        continuity.keepsVideo(scope: "a")
        continuity.cut(scope: "a")
        #expect(!continuity.continues(scope: "a"))
    }

    @Test("a jumped scope is not marked until its own pop has happened")
    func jumpWaitsForItsPop() {
        var continuity = PlaylistReloadContinuity()
        continuity.keepsVideo(scope: "a")
        continuity.jumped(scope: "a", to: 3)
        #expect(!continuity.continues(scope: "a"))
        // Another display's jump, or a reload, arrives before the pop.
        continuity.keepsVideo(scope: "a")
        #expect(!continuity.continues(scope: "a"))
        continuity.handedOut("target", scope: "a", forJump: true)
        continuity.keepsVideo(scope: "a")
        #expect(continuity.continues(scope: "a"))
    }

    @Test("a jump on one scope leaves another continuing")
    func jumpElsewhere() {
        var continuity = PlaylistReloadContinuity()
        continuity.jumped(scope: "a", to: 3)
        continuity.keepsVideoAcrossReset(scope: "b")
        #expect(continuity.continues(scope: "b"))
        #expect(!continuity.continues(scope: "a"))
    }

    @Test("a cut scope is not marked by another scope's jump while its cut waits")
    func cutWaitsForItsPop() {
        var continuity = PlaylistReloadContinuity()
        continuity.keepsVideo(scope: "b")
        continuity.cut(scope: "b")
        // Paused: the cut is deferred. Another display is jumped meanwhile.
        continuity.keepsVideoAcrossReset(scope: "b")
        #expect(!continuity.continues(scope: "b"))
        // The cut's pop has happened: later jumps elsewhere mark it again.
        continuity.handedOut("first", scope: "b", forJump: true)
        continuity.keepsVideoAcrossReset(scope: "b")
        #expect(continuity.continues(scope: "b"))
    }

    @Test("a later reload that keeps the video calls a waiting cut off")
    func keptAfterCut() {
        var continuity = PlaylistReloadContinuity()
        continuity.cut(scope: "b")
        continuity.keepsVideo(scope: "b")
        #expect(continuity.continues(scope: "b"))
        // And the cut no longer holds the scope.
        continuity.handedOut("v", scope: "b")
        continuity.keepsVideoAcrossReset(scope: "b")
        #expect(continuity.continues(scope: "b"))
    }

    @Test("a jump replaces a waiting cut, and a new renderer clears both waits")
    func jumpAfterCut() {
        var continuity = PlaylistReloadContinuity()
        continuity.cut(scope: "b")
        continuity.jumped(scope: "b", to: 3)
        continuity.keepsVideo(scope: "b")
        #expect(!continuity.continues(scope: "b"))
        continuity.cut(scope: "b")
        continuity.rendererGone(scope: "b")
        continuity.keepsVideoAcrossReset(scope: "b")
        #expect(continuity.continues(scope: "b"))
    }

    @Test("a jump that never pops stops holding its scope after the wait")
    func jumpWaitRunsOut() {
        var continuity = PlaylistReloadContinuity()
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        continuity.jumped(scope: "a", to: 3, now: start)
        continuity.keepsVideo(scope: "a", now: start.addingTimeInterval(PlaylistReloadContinuity.jumpWait - 1))
        #expect(!continuity.continues(scope: "a"))
        continuity.keepsVideo(scope: "a", now: start.addingTimeInterval(PlaylistReloadContinuity.jumpWait + 1))
        #expect(continuity.continues(scope: "a"))
    }

    // MARK: A pop that ran across a reset

    @Test("a pop whose cursor was dropped leaves the scope marked, to go on from the video it handed out")
    func popAcrossReset() {
        var continuity = PlaylistReloadContinuity()
        // Display 1's pre-pop is in flight; display 2's jump resets and marks it.
        continuity.keepsVideoAcrossReset(scope: "one")
        continuity.handedOutAcrossReset("c", scope: "one")
        #expect(continuity.continues(scope: "one"))
        let reloaded = makePlaylist(ids: ["a", "b", "c", "d"], currentIndex: 1)
        #expect(continuity.cursor(scope: "one", in: reloaded) == 2)
        // The pop after it hands a video out in the ordinary way.
        continuity.handedOut("d", scope: "one")
        #expect(!continuity.continues(scope: "one"))
    }

    @Test("a jump's own pop across a reset uses its entry up and then goes on like any playing scope")
    func jumpPopAcrossReset() {
        var continuity = PlaylistReloadContinuity()
        continuity.jumped(scope: "a", to: 4)
        continuity.handedOutAcrossReset("target", scope: "a", forJump: true)
        #expect(continuity.awaitingJump["a"] == nil)
        #expect(continuity.continues(scope: "a"))
        // A routine pop across a reset leaves a jump still waiting alone.
        continuity.jumped(scope: "b", to: 2)
        continuity.handedOutAcrossReset("pre-pop", scope: "b")
        #expect(continuity.awaitingJump["b"]?.index == 2)
        #expect(!continuity.continues(scope: "b"))
    }

    // MARK: A cut waits for its own pop

    @Test("a cut's pop resumes the new playlist's entry whatever the shared first-pop flag says")
    func cutDecision() {
        // Another display has popped: the flag is cleared, which used to make this an advance.
        let cut = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: 31, teardownResume: nil,
                                         advanceRequested: false, cutWaiting: true)
        #expect(cut == .init(isResume: true, resumeTimestamp: nil, cursorOverride: nil, path: .cut))
        // A jump still comes first.
        let jump = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: nil, teardownResume: nil,
                                          advanceRequested: false, jumpTarget: 2, cutWaiting: true)
        #expect(jump.path == .jump)
    }

    @Test("a cut's own pop that ran across a reset is not left waiting")
    func cutPopAcrossReset() {
        var continuity = PlaylistReloadContinuity()
        continuity.cut(scope: "a")
        continuity.handedOutAcrossReset("first", scope: "a", forJump: true)
        #expect(!continuity.awaitsCut(scope: "a"))
        #expect(continuity.continues(scope: "a"))
    }

    @Test("Previous while a cut waits ends the cut and goes on from the video it picked")
    func previousEndsACut() {
        var continuity = PlaylistReloadContinuity()
        continuity.cut(scope: "a")
        continuity.steppedBack(to: "p1", scope: "a")
        #expect(!continuity.awaitsCut(scope: "a"))
        // No mark: the loader's cursor is exactly on the entry and it clears
        // the first-pop flag, so the next pop advances plainly from it.
        #expect(!continuity.continues(scope: "a"))
        // A mark from an earlier reload goes too, for the same reason.
        continuity.keepsVideo(scope: "c")
        continuity.steppedBack(to: "x", scope: "c")
        #expect(!continuity.continues(scope: "c"))
    }

    @Test("Previous onto a video listed twice in a row is followed by the second copy, not the entry after it")
    func previousOntoARepeat() {
        // The second A is on screen (cursor on Y after the pre-pop).
        var playlist = makePlaylist(ids: ["x", "a", "a", "y"], currentIndex: 3)
        playlist.currentIndex = 2
        #expect(playlist.popPreviousVideo(resolveVideo: { $0 })?.video == "a")
        #expect(playlist.currentIndex == 1)
        // The pop after Previous is a plain advance from that exact entry.
        let decision = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: nil, teardownResume: nil,
                                              advanceRequested: false)
        #expect(decision.path == .advance)
        #expect(playlist.popNextVideo(isResume: decision.isResume, resolveVideo: { $0 })?.video == "a")
        #expect(playlist.currentIndex == 2)
    }

    @Test("a routine pop while a cut waits leaves it waiting; the cut's own jump pop ends it")
    func routinePopLeavesTheCut() {
        var continuity = PlaylistReloadContinuity()
        continuity.cut(scope: "a")
        // A re-prime, or a pre-pop, before the deferred cut runs.
        continuity.handedOut("entry", scope: "a")
        #expect(continuity.awaitsCut(scope: "a"))
        continuity.handedOutAcrossReset("entry", scope: "a")
        #expect(continuity.awaitsCut(scope: "a"))
        continuity.handedOut("entry", scope: "a", forJump: true)
        #expect(!continuity.awaitsCut(scope: "a"))
    }

    @Test("a cut is over once the screen shows a listed video, and the scope goes on from the video last handed out")
    func cutOvertaken() {
        var continuity = PlaylistReloadContinuity()
        // A on screen is removed; B was handed out as next. Next swaps to B with no pop.
        continuity.handedOut("b", scope: "a")
        continuity.cut(scope: "a")
        continuity.cutOvertaken(scope: "a")
        #expect(!continuity.awaitsCut(scope: "a"))
        #expect(continuity.continues(scope: "a"))
        // The renderer is told once, so its own deferred jump is dropped.
        let told = continuity.takeCutOvertaken(scope: "a")
        let toldAgain = continuity.takeCutOvertaken(scope: "a")
        let toldOther = continuity.takeCutOvertaken(scope: "other")
        #expect(told)
        #expect(!toldAgain)
        #expect(!toldOther)
        // The pre-pop advances from B: it is not handed out again while it plays.
        var playlist = makePlaylist(ids: ["x", "b", "c"], currentIndex: 0)
        let decision = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: nil, teardownResume: nil,
                                              advanceRequested: false, continuesAfterReload: true,
                                              continueCursor: continuity.cursor(scope: "a", in: playlist))
        playlist.currentIndex = decision.cursorOverride ?? playlist.currentIndex
        #expect(playlist.popNextVideo(isResume: decision.isResume, resolveVideo: { $0 })?.video == "c")
    }

    // MARK: Two presses of Previous

    @Test("Previous is remembered until a pop follows it, so a second press steps back again")
    func steppingBack() {
        var continuity = PlaylistReloadContinuity()
        #expect(continuity.steppingBack(scope: "a") == nil)
        continuity.steppedBack(to: "a-video", scope: "a")
        #expect(continuity.steppingBack(scope: "a") == "a-video")
        #expect(continuity.steppingBack(scope: "b") == nil)
        // The pre-pop after the swap: the screen has caught up.
        continuity.handedOut("b-video", scope: "a")
        #expect(continuity.steppingBack(scope: "a") == nil)
        continuity.steppedBack(to: "x", scope: "a")
        continuity.rendererGone(scope: "a")
        #expect(continuity.steppingBack(scope: "a") == nil)
    }

    // MARK: Every display playing at a reset goes on

    @Test("a reset marks a display the change was not for, and its verdict can take the mark back")
    func resetMarksEveryLiveScope() {
        var continuity = PlaylistReloadContinuity()
        // Display A's playlist changed; B and C are playing too.
        for scope in ["a", "b", "c"] { continuity.keepsVideoAcrossReset(scope: scope) }
        // Marked before any verdict: a pop in between already advances.
        #expect(continuity.continues(scope: "a"))
        #expect(continuity.continues(scope: "b"))
        // A's verdict keeps its video; C's cuts it.
        continuity.keepsVideo(scope: "a")
        continuity.cut(scope: "c")
        #expect(continuity.continues(scope: "a"))
        #expect(continuity.continues(scope: "b"))
        #expect(!continuity.continues(scope: "c"))
    }

    @Test("a reset leaves a display waiting for its own cut or jump alone")
    func resetRespectsHolds() {
        var continuity = PlaylistReloadContinuity()
        continuity.cut(scope: "paused")
        continuity.jumped(scope: "jumped", to: 3)
        for scope in ["paused", "jumped"] { continuity.keepsVideoAcrossReset(scope: scope) }
        #expect(!continuity.continues(scope: "paused"))
        #expect(!continuity.continues(scope: "jumped"))
    }

    // MARK: A jump lands on its entry whatever the other displays do

    private var ten: PersistedPlaylist { makePlaylist(ids: (0..<10).map { "v\($0)" }, currentIndex: 0) }

    @Test("a jump's entry is kept for its scope until its pop, another scope's pop and jump between")
    func jumpTargetIsPerScope() {
        var continuity = PlaylistReloadContinuity()
        continuity.jumped(scope: "a", to: 4)
        // Display B reaches a video boundary, then is jumped itself: both
        // used to cost A its entry.
        continuity.keepsVideoAcrossReset(scope: "b")
        continuity.handedOut("b-next", scope: "b")
        continuity.jumped(scope: "b", to: 9)
        continuity.keepsVideoAcrossReset(scope: "a")
        #expect(continuity.jumpTarget(scope: "a", in: ten) == 4)
        #expect(continuity.jumpTarget(scope: "b", in: ten) == 9)
        #expect(!continuity.continues(scope: "a"))
        // A's jump pop lands and uses the entry up; B's is still to come.
        continuity.handedOut("a-target", scope: "a", forJump: true)
        #expect(continuity.jumpTarget(scope: "a", in: ten) == nil)
        #expect(continuity.jumpTarget(scope: "b", in: ten) == 9)
    }

    @Test("the display's own routine pop does not use the jump's entry up")
    func routinePopLeavesTheEntry() {
        var continuity = PlaylistReloadContinuity()
        continuity.jumped(scope: "a", to: 4)
        // A's video ended as the scene was picked: its boundary pre-pop
        // runs ahead of the queued jump. It used to take the entry.
        continuity.handedOut("pre-pop", scope: "a")
        #expect(continuity.jumpTarget(scope: "a", in: ten) == 4)
        // And the scope still waits for its jump: nothing marks it.
        continuity.keepsVideo(scope: "a")
        #expect(!continuity.continues(scope: "a"))
        continuity.handedOut("a-target", scope: "a", forJump: true)
        #expect(continuity.jumpTarget(scope: "a", in: ten) == nil)
    }

    @Test("two quick jumps on one display both land on the second entry")
    func twoQuickJumps() {
        var continuity = PlaylistReloadContinuity()
        continuity.jumped(scope: "a", to: 4)
        continuity.jumped(scope: "a", to: 9)
        #expect(continuity.jumpTarget(scope: "a", in: ten) == 9)
        // The first jump's pop: the second's used to find nothing and advance.
        continuity.handedOut("v9", scope: "a", forJump: true)
        #expect(continuity.jumpTarget(scope: "a", in: ten) == 9)
        continuity.handedOut("v9", scope: "a", forJump: true)
        #expect(continuity.jumpTarget(scope: "a", in: ten) == nil)
    }

    @Test("a jump's entry is kept inside the playlist, and there is none for an empty one")
    func jumpTargetIsClamped() {
        var continuity = PlaylistReloadContinuity()
        continuity.jumped(scope: "a", to: 40)
        #expect(continuity.jumpTarget(scope: "a", in: ten) == 9)
        #expect(continuity.jumpTarget(scope: "a", in: makePlaylist(ids: [], currentIndex: 0)) == nil)
        continuity.jumped(scope: "b", to: -2)
        #expect(continuity.jumpTarget(scope: "b", in: ten) == 0)
        #expect(continuity.jumpTarget(scope: "c", in: ten) == nil)
    }

    @Test("a jump's entry stops counting after the wait and is then removed, and goes with the renderer")
    func jumpTargetRunsOut() {
        var continuity = PlaylistReloadContinuity()
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let late = start.addingTimeInterval(PlaylistReloadContinuity.jumpWait + 1)
        continuity.jumped(scope: "a", to: 4, now: start)
        #expect(continuity.jumpTarget(scope: "a", in: ten, now: start.addingTimeInterval(1)) == 4)
        #expect(continuity.jumpTarget(scope: "a", in: ten, now: late) == nil)
        // Removed, not just ignored, the next time the scope is touched.
        #expect(continuity.awaitingJump["a"] != nil)
        continuity.handedOut("later", scope: "a", now: late)
        #expect(continuity.awaitingJump["a"] == nil)
        // An expired jump is not counted with a new one.
        continuity.jumped(scope: "b", to: 4, now: start)
        continuity.jumped(scope: "b", to: 6, now: late)
        #expect(continuity.awaitingJump["b"]?.pops == 1)

        continuity.jumped(scope: "a", to: 4, now: start)
        continuity.rendererGone(scope: "a")
        #expect(continuity.jumpTarget(scope: "a", in: ten, now: start) == nil)
    }

    @Test("the jump's pop lands on its entry from the start, with the first-pop flag already cleared")
    func jumpDecision() {
        // Another display popped first: isFirstActivation is false, which
        // used to make this an advance to the entry after the target.
        let late = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: 31, teardownResume: nil,
                                          advanceRequested: false, jumpTarget: 4)
        #expect(late == .init(isResume: true, resumeTimestamp: nil, cursorOverride: 4, path: .jump))

        // It wins over a mark and a teardown record, and takes no time from another video.
        let marked = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 31,
                                            teardownResume: (index: 1, timestamp: 8), advanceRequested: false,
                                            continuesAfterReload: true, continueCursor: 2, jumpTarget: 4)
        #expect(marked == .init(isResume: true, resumeTimestamp: nil, cursorOverride: 4, path: .jump))

        // The entry, not the one after it, with a cursor a second jump's reload reset to 0.
        var playlist = makePlaylist(ids: ["a", "b", "c", "d", "target", "after"], currentIndex: 0)
        playlist.currentIndex = late.cursorOverride ?? playlist.currentIndex
        #expect(playlist.popNextVideo(isResume: late.isResume, resolveVideo: { $0 })?.video == "target")
    }

    @Test("without a jump the decision is as before")
    func noJump() {
        let advance = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: nil, teardownResume: nil,
                                             advanceRequested: false, jumpTarget: nil)
        #expect(advance == .init(isResume: false, resumeTimestamp: nil, cursorOverride: nil, path: .advance))
    }

    // MARK: The loader marks with the reset

    @Test("the cursor is where the video last handed out sits in the reloaded order")
    func cursor() {
        var continuity = PlaylistReloadContinuity()
        #expect(continuity.cursor(scope: "a", in: makePlaylist(ids: ["x", "y"], currentIndex: 0)) == nil)
        continuity.handedOut("mary", scope: "a")
        #expect(continuity.cursor(scope: "a", in: makePlaylist(ids: ["gabriel", "sausalito", "mary"], currentIndex: 1)) == 2)
        #expect(continuity.cursor(scope: "a", in: makePlaylist(ids: ["x", "y"], currentIndex: 0)) == nil)
    }

    @Test("of a video listed twice, the copy queued after the screen is the one")
    func cursorWithRepeatedVideo() {
        var continuity = PlaylistReloadContinuity()
        continuity.handedOut("b", scope: "a")
        // "a" on screen at 0, "b" queued at 1; "b" is also at 3.
        let playlist = makePlaylist(ids: ["a", "b", "c", "b", "d"], currentIndex: 0)
        #expect(continuity.cursor(scope: "a", in: playlist) == 1)
        // No pre-pop yet: the video on screen is the one last handed out.
        continuity.handedOut("a", scope: "a")
        #expect(continuity.cursor(scope: "a", in: makePlaylist(ids: ["a", "b", "a"], currentIndex: 0)) == 0)
    }

    @Test("Previous is the video last handed out")
    func steppedBack() {
        var continuity = PlaylistReloadContinuity()
        continuity.handedOut("six", scope: "a")
        continuity.steppedBack(to: "four", scope: "a")
        let playlist = makePlaylist(ids: ["three", "four", "five", "six", "seven"], currentIndex: 1)
        #expect(continuity.cursor(scope: "a", in: playlist) == 1)
    }
}

@Suite("A pick not yet played is kept across a rebuild")
struct UnplayedPickTests {
    private let playing = URL(fileURLWithPath: "/videos/three.mov")

    @Test("a different file is a pick still to play; no pick, the playing video and a stream are not")
    func isUnplayed() throws {
        #expect(PlaybackMath.isUnplayed(pick: URL(fileURLWithPath: "/videos/four.mov"), playing: playing))
        #expect(!PlaybackMath.isUnplayed(pick: nil, playing: playing))
        #expect(!PlaybackMath.isUnplayed(pick: playing, playing: playing))
        #expect(!PlaybackMath.isUnplayed(pick: try #require(URL(string: "https://example.com/live.m3u8")), playing: playing))
    }

    /// The renderer cannot be driven from a test: this reads its source for

    @Test("a kept pick fits the time rule as a pop would apply it: strictly, by the adjacent slice, or at all")
    func pickFitsTimeRule() {
        // Fits the slice.
        #expect(PlaylistPopRule.pickFitsTimeRule(strict: true, fallback: true, anyStrict: true, anyFallback: true))
        // Something else fits the slice: a pop would give that.
        #expect(!PlaylistPopRule.pickFitsTimeRule(strict: false, fallback: true, anyStrict: true, anyFallback: true))
        // Nothing fits the slice: the adjacent one is what a pop gives.
        #expect(PlaylistPopRule.pickFitsTimeRule(strict: false, fallback: true, anyStrict: false, anyFallback: true))
        #expect(!PlaylistPopRule.pickFitsTimeRule(strict: false, fallback: false, anyStrict: false, anyFallback: true))
        // Nothing fits either way (night, only day videos): any video is what a pop
        // gives. Judged strictly, this pick was dropped at every rebuild.
        #expect(PlaylistPopRule.pickFitsTimeRule(strict: false, fallback: false, anyStrict: false, anyFallback: false))
    }

}

@Suite("Jump pops, live entries and the continuity record (our adaptations)")
struct JumpPopAdaptationTests {

    @Test("only .jump is a jump's own pop; it may hand the slot to a stashed live entry")
    func jumpRequest() {
        #expect(NextVideoRequest.jump.isJumpPop)
        for request in [NextVideoRequest.initial, .passStart, .reprime, .explicit] {
            #expect(!request.isJumpPop)
        }
        #expect(NextVideoRequest.jump.allowsPendingEngineSwitch)
        #expect(NextVideoRequest.explicit.allowsPendingEngineSwitch)
        #expect(NextVideoRequest.passStart.allowsPendingEngineSwitch)
        #expect(!NextVideoRequest.reprime.allowsPendingEngineSwitch)
        #expect(!NextVideoRequest.initial.allowsPendingEngineSwitch)
    }

    @Test("nothing stashed: every request pops the playlist")
    func nothingStashed() {
        for request in [NextVideoRequest.initial, .passStart, .reprime, .explicit, .jump] {
            for awaits in [false, true] {
                #expect(PendingSwitchRule.decide(request: request, hasPending: false, scopeAwaitsJumpOrCut: awaits) == .pop)
            }
        }
    }

    @Test("a stashed live entry takes the slot at a boundary or an advance, and stays put on a mid-clip re-pick")
    func stashWithoutAWait() {
        func decide(_ request: NextVideoRequest) -> PendingSwitchRule.Decision {
            PendingSwitchRule.decide(request: request, hasPending: true, scopeAwaitsJumpOrCut: false)
        }
        #expect(decide(.passStart) == .switchEngine)
        #expect(decide(.explicit) == .switchEngine)
        #expect(decide(.jump) == .switchEngine)
        #expect(decide(.reprime) == .keepLooping)
        #expect(decide(.initial) == .keepLooping)
    }

    @Test("a jump's own pop while its scope waits for a jump or a cut drops the stash and pops")
    func stashWhileWaiting() {
        func decide(_ request: NextVideoRequest) -> PendingSwitchRule.Decision {
            PendingSwitchRule.decide(request: request, hasPending: true, scopeAwaitsJumpOrCut: true)
        }
        #expect(decide(.jump) == .dropStashAndPop)
        // Routine pops are not the jump's: the stash answers them as before.
        #expect(decide(.passStart) == .switchEngine)
        #expect(decide(.explicit) == .switchEngine)
        #expect(decide(.reprime) == .keepLooping)
    }

    private func playlist(_ ids: [String], cursor: Int) -> PersistedPlaylist {
        PersistedPlaylist(
            entries: ids.map { PlaylistEntry(videoId: $0, videoName: $0, secondaryName: "", duration: nil) },
            currentIndex: cursor, playbackTimestamp: nil, filterMode: 0, filterStrings: [],
            generatedAt: Date(), cycleMode: .loop)
    }

    @Test("a scope waits for its jump or its cut, until the wait runs out or the pop comes")
    func awaitsJumpOrCut() {
        var continuity = PlaylistReloadContinuity()
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(!continuity.awaitsJumpOrCut(scope: "a", now: now))
        continuity.jumped(scope: "a", to: 2, now: now)
        #expect(continuity.awaitsJumpOrCut(scope: "a", now: now))
        #expect(!continuity.awaitsJumpOrCut(scope: "b", now: now))
        // A jump that never pops stops counting.
        #expect(!continuity.awaitsJumpOrCut(scope: "a", now: now.addingTimeInterval(PlaylistReloadContinuity.jumpWait + 1)))
        // Its own pop ends it; a routine pop does not.
        continuity.handedOut("x", scope: "a", now: now)
        #expect(continuity.awaitsJumpOrCut(scope: "a", now: now))
        continuity.handedOut("y", scope: "a", forJump: true, now: now)
        #expect(!continuity.awaitsJumpOrCut(scope: "a", now: now))
        // A cut waits with no time limit (a paused wallpaper resumes hours later).
        continuity.cut(scope: "a")
        #expect(continuity.awaitsJumpOrCut(scope: "a", now: now.addingTimeInterval(86_400)))
        continuity.handedOut("z", scope: "a", forJump: true, now: now)
        #expect(!continuity.awaitsJumpOrCut(scope: "a", now: now))
    }

    @Test("a stashed live entry is the video last handed out: a reload goes on AFTER it, unless it was dropped")
    func liveEntryAsLastHandedOut() {
        // "file" is on screen (cursor on it after the reload); "live" was popped and stashed.
        let reloaded = playlist(["a", "file", "live", "next"], cursor: 1)
        var continuity = PlaylistReloadContinuity()
        continuity.handedOut("file", scope: "s")
        continuity.handedOut("live", scope: "s")
        continuity.keepsVideoAcrossReset(scope: "s")
        // Stash kept: the feed plays at the boundary, and the pop after it advances from the feed.
        #expect(continuity.cursor(scope: "s", in: reloaded) == 2)
        // Stash dropped (the new playlist no longer lists the feed): go on from the video on screen.
        continuity.handOutDropped(scope: "s", to: "file")
        #expect(continuity.cursor(scope: "s", in: reloaded) == 1)
        let decision = PlaylistPopRule.decide(isFirstActivation: true, sidecarTimestamp: 12, teardownResume: nil,
                                              advanceRequested: false, continuesAfterReload: true,
                                              continueCursor: continuity.cursor(scope: "s", in: reloaded))
        var list = reloaded
        list.currentIndex = decision.cursorOverride ?? list.currentIndex
        // The entry after the one on screen: the feed if it is still listed here, and never "file" again.
        #expect(list.popNextVideo(isResume: decision.isResume, resolveVideo: { $0 })?.video == "live")
    }

    @Test("stash dropped for a waiting cut, then the cut's own pop lands on the new playlist's entry once")
    func stashDroppedThenCutPop() {
        var continuity = PlaylistReloadContinuity()
        continuity.handedOut("old", scope: "s")
        continuity.cut(scope: "s")
        // The provider's gate: a stash from before the cut must not answer the cut's pop.
        #expect(PendingSwitchRule.decide(request: .jump, hasPending: true,
                                         scopeAwaitsJumpOrCut: continuity.awaitsJumpOrCut(scope: "s")) == .dropStashAndPop)
        let cutPop = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: nil, teardownResume: nil,
                                            advanceRequested: false, cutWaiting: continuity.awaitsCut(scope: "s"))
        #expect(cutPop.path == .cut && cutPop.isResume)
        var list = playlist(["new0", "new1", "new2"], cursor: 1)
        #expect(list.popNextVideo(isResume: cutPop.isResume, resolveVideo: { $0 })?.video == "new1")
        continuity.handedOut("new1", scope: "s", forJump: true)
        // The cut is over: the next pop advances, it does not hand "new1" out again.
        #expect(!continuity.awaitsCut(scope: "s"))
        let next = PlaylistPopRule.decide(isFirstActivation: false, sidecarTimestamp: nil, teardownResume: nil,
                                          advanceRequested: false, cutWaiting: continuity.awaitsCut(scope: "s"))
        #expect(next.path == .advance)
        #expect(list.popNextVideo(isResume: next.isResume, resolveVideo: { $0 })?.video == "new2")
    }
}
