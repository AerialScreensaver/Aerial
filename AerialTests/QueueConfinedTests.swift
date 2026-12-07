//
//  QueueConfinedTests.swift
//  AerialTests
//
//  The primitive behind `ActiveWallpaper`'s window state: writes confined
//  to one serial queue, reads from anywhere through a lock-backed mirror.
//  Real-thread contention so the Thread Sanitizer pass in Scripts/audit.sh
//  has something to bite, plus an exact end state and an invariant that a
//  torn read would break even without TSan.
//

import Foundation
import Testing
import os
@testable import Aerial

@Suite("QueueConfined (TSan targets)")
struct QueueConfinedTests {

    /// The two fields that must agree in the real window state: a window
    /// is either attached to its CURRENT key or to nothing — a reader must
    /// never see `attached` naming a key the window was re-keyed away
    /// from.
    private struct WindowLike {
        var key = "k0"
        var attached: String?
        var rekeys = 0
        var attaches = 0
    }

    @Test("writers on the owner queue vs readers on other threads: exact end state, never a torn mirror")
    func writersVersusReaders() {
        let owner = DispatchQueue(label: "queueconfined-test-owner")
        let box = QueueConfined(owner: owner, initialState: WindowLike())
        let rounds = 3_000
        let group = DispatchGroup()
        for i in 0..<rounds {
            owner.async(group: group) {
                // The rekey sequence: detach, move the key, attach — three
                // separate edits, so a reader can land between any two.
                box.mutate { $0.attached = nil }
                box.mutate { $0.key = "k\(i + 1)"; $0.rekeys += 1 }
                box.mutate { $0.attached = $0.key; $0.attaches += 1 }
            }
        }
        let torn = OSAllocatedUnfairLock(initialState: 0)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<2_000 {
                let m = box.mirror
                if let attached = m.attached, attached != m.key {
                    torn.withLock { $0 += 1 }
                }
                reads.withLock { $0 += 1 }
            }
        }
        group.wait()
        let final = box.mirror
        #expect(final.rekeys == rounds)
        #expect(final.attaches == rounds)
        #expect(final.key == "k\(rounds)")
        #expect(final.attached == final.key)
        #expect(torn.withLock { $0 } == 0)
        #expect(reads.withLock { $0 } == 16_000)
    }

    @Test("mutate inside an owner.sync block from another thread passes the owner check and hands back the body's result")
    func mutateFromSyncHop() {
        final class Token {}
        struct Holder { var token: Token? }
        let owner = DispatchQueue(label: "queueconfined-test-owner-sync")
        let token = Token()
        let box = QueueConfined(owner: owner, initialState: Holder(token: token))
        // The XPC handler shape: a foreign thread `sync`s onto the owner
        // and takes a reference out of the state to act on it afterwards.
        let taken: Token? = owner.sync {
            box.mutate { state -> Token? in
                defer { state.token = nil }
                return state.token
            }
        }
        #expect(taken === token)
        #expect(box.mirror.token == nil)
    }

    @Test("a reader on the owner queue sees its own writes immediately")
    func readAfterWriteOnOwner() {
        let owner = DispatchQueue(label: "queueconfined-test-owner-raw")
        let box = QueueConfined(owner: owner, initialState: 0)
        let seen: [Int] = owner.sync {
            var out: [Int] = []
            for i in 1...5 {
                box.mutate { $0 = i }
                out.append(box.mirror)
            }
            return out
        }
        #expect(seen == [1, 2, 3, 4, 5])
    }
}

// The suites below cover the other pure, queue-confined rules of the
// extension that are dual-compiled for tests (from the Magic Window Air
// port, 2026-11).

@Suite("Wallpaper install completion")
struct WallpaperInstallRuleTests {
    @Test("Resize during creation retries a live unattached window after releasing the stale reference")
    func resizeDuringInstall() {
        #expect(WallpaperInstallRule.decide(sameWindow: true, expectedGeneration: 0, rendererKey: "A",
            current: .init(generation: 1, rendererKey: "A")) == .retry)
    }
    @Test("Removed, replaced, rekeyed and already-attached windows do not retry")
    func staleCompletionsAreDiscarded() {
        #expect(WallpaperInstallRule.decide(sameWindow: true, expectedGeneration: 0, rendererKey: "A", current: nil) == .discard)
        #expect(WallpaperInstallRule.decide(sameWindow: false, expectedGeneration: 0, rendererKey: "A", current: .init(generation: 0, rendererKey: "A")) == .discard)
        #expect(WallpaperInstallRule.decide(sameWindow: true, expectedGeneration: 0, rendererKey: "A", current: .init(generation: 1, rendererKey: "B")) == .discard)
        #expect(WallpaperInstallRule.decide(sameWindow: true, expectedGeneration: 0, rendererKey: "A", current: .init(generation: 1, rendererKey: "A", attachedRendererKey: "A")) == .discard)
    }
    @Test("An unchanged window attaches; A to B to A retries without accepting stale geometry")
    func unchangedAndRoundTrip() {
        #expect(WallpaperInstallRule.decide(sameWindow: true, expectedGeneration: 0, rendererKey: "A", current: .init(generation: 0, rendererKey: "A")) == .attach)
        #expect(WallpaperInstallRule.decide(sameWindow: true, expectedGeneration: 0, rendererKey: "A", current: .init(generation: 2, rendererKey: "A")) == .retry)
    }
}

@Suite("Video preload replacement")
struct VideoPreloadTests {
    @Test("An older load finishing last cannot replace the current time-rule selection")
    func oldLoadFinishesLast() {
        var preload = VideoPreload<String>()
        let day = preload.begin()
        let night = preload.begin()
        let acceptedNight = preload.complete("night", generation: night)
        #expect(acceptedNight)
        let acceptedDay = preload.complete("day", generation: day)
        #expect(!acceptedDay)
        #expect(preload.value == "night")
    }

    @Test("Changing the rule removes the obsolete buffer before replacement finishes")
    func replacementClearsBuffer() {
        var preload = VideoPreload<String>()
        let day = preload.begin()
        let acceptedDay = preload.complete("day", generation: day)
        #expect(acceptedDay)
        let night = preload.begin()
        #expect(preload.value == nil)
        let acceptedNight = preload.complete("night", generation: night)
        #expect(acceptedNight)
        #expect(preload.value == "night")
    }

    @Test("Pipeline teardown rejects outstanding loads even before another load starts")
    func teardownInvalidatesLoad() {
        var preload = VideoPreload<String>()
        let pending = preload.begin()
        preload.invalidate()
        let accepted = preload.complete("obsolete", generation: pending)
        #expect(!accepted)
        #expect(preload.value == nil)
    }

    @Test("EOF waits for an outstanding replacement instead of selecting another video")
    func eofWaitsForReplacement() {
        var preload = VideoPreload<String>()
        #expect(preload.needsPreparation)
        let selected = preload.begin()
        #expect(!preload.needsPreparation)
        let accepted = preload.complete("selected", generation: selected)
        #expect(accepted)
        #expect(!preload.needsPreparation)
        preload.invalidate()
        #expect(preload.needsPreparation)
    }
}

@Suite("System sleep pause state")
struct SystemSleepPauseStateTests {
    @Test("Cold-start sleep stays paused through dark wakes and clears on host full wake")
    func hostWakeClearsStrandedSleep() {
        var state = SystemSleepPauseState(companionAsleep: true)
        #expect(state.isAsleep)
        state.update(companionAsleep: true) // Other control writes during dark wake.
        #expect(state.isAsleep)
        state.noteHostDidWake() // Companion may have died while asleep.
        #expect(!state.isAsleep)
        state.update(companionAsleep: true) // Stale persisted flag cannot re-pause.
        #expect(!state.isAsleep)
        state.update(companionAsleep: false)
        state.update(companionAsleep: true) // Next sleep span must pause again.
        #expect(state.isAsleep)
    }

    @Test("Companion wake or restart clears sleep without waiting for a host wake")
    func companionWakeClearsSleep() {
        var state = SystemSleepPauseState(companionAsleep: true)
        state.update(companionAsleep: false)
        #expect(!state.isAsleep)
        state.noteHostDidWake()
        state.update(companionAsleep: true)
        #expect(state.isAsleep)
    }
}

@Suite("Display layer feed owners")
struct DisplayLayerFeedOwnersTests {
    final class Token {}

    @Test("The renderer a layer leaves cancels its request only while the layer is still its own")
    func handover() {
        let owners = DisplayLayerFeedOwners()
        let layer = Token(), old = Token(), new = Token()
        let layerID = ObjectIdentifier(layer), oldID = ObjectIdentifier(old), newID = ObjectIdentifier(new)
        var stops = 0

        // In order: the old renderer cancels, then the new one claims.
        owners.claim(layer: layerID, owner: oldID)
        #expect(owners.release(layer: layerID, owner: oldID) { stops += 1 })
        owners.claim(layer: layerID, owner: newID)
        #expect(stops == 1)

        // Out of order: the new one claimed first, so the old one's late cancel is skipped.
        owners.claim(layer: layerID, owner: oldID)
        owners.claim(layer: layerID, owner: newID)
        #expect(!owners.release(layer: layerID, owner: oldID) { stops += 1 })
        #expect(stops == 1)
        // The new one can still cancel its own, once.
        #expect(owners.release(layer: layerID, owner: newID) { stops += 1 })
        #expect(stops == 2)

        // A layer nobody claimed is the caller's to stop.
        #expect(owners.release(layer: layerID, owner: oldID) { stops += 1 })
        #expect(stops == 3)
    }

    @Test("A renderer stops a layer's request for a while only when no other renderer feeds it, and keeps its claim")
    func ifOwner() {
        let owners = DisplayLayerFeedOwners()
        let layer = Token(), old = Token(), new = Token()
        let layerID = ObjectIdentifier(layer), oldID = ObjectIdentifier(old), newID = ObjectIdentifier(new)
        var runs = 0

        // Nobody claimed it: the caller's.
        #expect(owners.ifOwner(layer: layerID, owner: oldID) { runs += 1 })
        owners.claim(layer: layerID, owner: oldID)
        #expect(owners.ifOwner(layer: layerID, owner: oldID) { runs += 1 })
        #expect(runs == 2)
        // The claim is kept: another renderer is still refused.
        #expect(!owners.ifOwner(layer: layerID, owner: newID) { runs += 1 })
        // Once the layer has moved on, the old renderer is refused.
        owners.claim(layer: layerID, owner: newID)
        #expect(!owners.ifOwner(layer: layerID, owner: oldID) { runs += 1 })
        #expect(runs == 2)
    }

    @Test("An abandoned renderer gives up its claim without touching the layer, and never another renderer's")
    func giveUpClaim() {
        let owners = DisplayLayerFeedOwners()
        let layer = Token(), old = Token(), new = Token()
        let layerID = ObjectIdentifier(layer), oldID = ObjectIdentifier(old), newID = ObjectIdentifier(new)

        owners.claim(layer: layerID, owner: oldID)
        #expect(owners.release(layer: layerID, owner: oldID) {})
        // The claim is gone: anyone may now stop the layer.
        var ran = false
        #expect(owners.ifOwner(layer: layerID, owner: newID) { ran = true })
        #expect(ran)

        // Giving up after the layer moved on leaves the new claim in place.
        owners.claim(layer: layerID, owner: newID)
        #expect(!owners.release(layer: layerID, owner: oldID) {})
        #expect(!owners.ifOwner(layer: layerID, owner: oldID) {})
    }
}
