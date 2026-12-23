//
//  CacheTrimPlannerTests.swift
//  AerialTests
//
//  Pure planner behind Settings → "Trim Cache to Limit": tiers, ordering,
//  protection, and the stop condition.
//

import Foundation
import Testing
@testable import Aerial

@Suite("Cache trim planner")
struct CacheTrimPlannerTests {

    private typealias C = CacheTrimPlanner.Candidate
    private let gb = 1_000_000_000

    private func plan(current: Int, target: Int, _ candidates: [C], protecting: Set<String> = []) -> CacheTrimPlanner.Result {
        CacheTrimPlanner.plan(currentBytes: current, targetBytes: target, candidates: candidates, protecting: protecting)
    }

    @Test("already under target: nothing to delete")
    func underTarget() {
        let result = plan(current: 10 * gb, target: 20 * gb, [C(id: "a", bytes: gb, isHidden: false, inRotation: false, order: 0)])
        #expect(result.ids.isEmpty)
        #expect(result.bytes == 0)
        #expect(result.reachedTarget == true)
    }

    @Test("hidden videos go first, even when small")
    func hiddenFirst() {
        let result = plan(current: 30 * gb, target: 29 * gb, [
            C(id: "old-visible", bytes: 5 * gb, isHidden: false, inRotation: false, order: 0),
            C(id: "hidden", bytes: gb / 10, isHidden: true, inRotation: false, order: 5),
        ])
        #expect(result.ids.first == "hidden")
    }

    @Test("out of rotation before in rotation, oldest first within a tier")
    func tiersAndOrder() {
        let result = plan(current: 40 * gb, target: 10 * gb, [
            C(id: "rot-old", bytes: 5 * gb, isHidden: false, inRotation: true, order: 0),
            C(id: "free-new", bytes: 5 * gb, isHidden: false, inRotation: false, order: 3),
            C(id: "free-old", bytes: 5 * gb, isHidden: false, inRotation: false, order: 1),
            C(id: "rot-new", bytes: 5 * gb, isHidden: false, inRotation: true, order: 4),
        ])
        #expect(result.ids == ["free-old", "free-new", "rot-old", "rot-new"])
        #expect(result.reachedTarget == false)   // 40 − 20 = 20 > 10
    }

    @Test("stops at the first candidate that brings the size under target")
    func stopsEarly() {
        let result = plan(current: 22 * gb, target: 20 * gb, [
            C(id: "a", bytes: gb, isHidden: false, inRotation: false, order: 0),
            C(id: "b", bytes: gb, isHidden: false, inRotation: false, order: 1),
            C(id: "c", bytes: gb, isHidden: false, inRotation: false, order: 2),
        ])
        #expect(result.ids == ["a", "b"])
        #expect(result.bytes == 2 * gb)
        #expect(result.reachedTarget == true)
    }

    @Test("protected ids are never selected, even when they are the only way under target")
    func protectedSkipped() {
        let result = plan(current: 22 * gb, target: 20 * gb, [
            C(id: "playing", bytes: 5 * gb, isHidden: false, inRotation: false, order: 0),
            C(id: "small", bytes: gb, isHidden: false, inRotation: false, order: 1),
        ], protecting: ["playing"])
        #expect(result.ids == ["small"])
        #expect(result.reachedTarget == false)
    }

    @Test("equal ranks keep input order")
    func stableOnTies() {
        let result = plan(current: 30 * gb, target: 0, [
            C(id: "x", bytes: gb, isHidden: false, inRotation: false, order: 0),
            C(id: "y", bytes: gb, isHidden: false, inRotation: false, order: 0),
        ])
        #expect(result.ids == ["x", "y"])
    }
}

@Suite("Cache admission planner")
struct CacheAdmissionPlannerTests {

    private typealias C = CacheTrimPlanner.Candidate

    private func plan(current: Int, incoming: Int, limit: Int, _ candidates: [C] = [],
                      protecting: Set<String> = []) -> CacheAdmissionPlanner.Result {
        CacheAdmissionPlanner.plan(currentBytes: current, incomingBytes: incoming, limitBytes: limit,
                                   candidates: candidates, protecting: protecting)
    }

    @Test("a download that fits leaves cached videos alone, including at the exact limit")
    func fitsWithoutEviction() {
        let old = C(id: "old", bytes: 20, isHidden: true, inRotation: false, order: 0)
        for incoming in [19, 20] {
            let result = plan(current: 80, incoming: incoming, limit: 100, [old])
            #expect(result.admitted)
            #expect(result.ids.isEmpty)
            #expect(result.bytes == 0)
        }
    }

    @Test("evicts in tier order, oldest first, while protecting the playing video")
    func evictionOrder() {
        let result = plan(current: 100, incoming: 50, limit: 100, [
            C(id: "playing", bytes: 40, isHidden: true, inRotation: true, order: 0, isDisabledSource: true),
            C(id: "rotating-new", bytes: 10, isHidden: false, inRotation: true, order: 6),
            C(id: "rotating", bytes: 10, isHidden: false, inRotation: true, order: 1),
            C(id: "free-new", bytes: 10, isHidden: false, inRotation: false, order: 3),
            C(id: "free-old", bytes: 10, isHidden: false, inRotation: false, order: 2),
            C(id: "hidden", bytes: 10, isHidden: true, inRotation: false, order: 4),
            C(id: "disabled", bytes: 10, isHidden: false, inRotation: true, order: 5, isDisabledSource: true),
        ], protecting: ["playing"])
        #expect(result.admitted)
        #expect(result.ids == ["disabled", "hidden", "free-old", "free-new", "rotating"])
        #expect(result.bytes == 50)
    }

    @Test("a video larger than the limit is discarded without evicting anything")
    func oversized() {
        let old = C(id: "old", bytes: 100, isHidden: true, inRotation: false, order: 0)
        let result = plan(current: 100, incoming: 101, limit: 100, [old])
        #expect(!result.admitted)
        #expect(result.ids.isEmpty)
        #expect(result.bytes == 0)
    }

    @Test("insufficient evictable bytes leaves every candidate in place")
    func insufficientCandidates() {
        let old = C(id: "old", bytes: 29, isHidden: true, inRotation: false, order: 0)
        let result = plan(current: 80, incoming: 50, limit: 100, [old])
        #expect(!result.admitted)
        #expect(result.ids.isEmpty)
        #expect(result.bytes == 0)
    }

    @Test("reservations count toward the limit and may fill it exactly")
    func pendingBytes() {
        #expect(CacheAdmissionPlanner.canQueue(currentBytes: 70, pendingBytes: 10, estimateBytes: 20, limitBytes: 100))
        #expect(!CacheAdmissionPlanner.canQueue(currentBytes: 70, pendingBytes: 11, estimateBytes: 20, limitBytes: 100))
    }

    @Test("one eviction can make a required download fit exactly")
    func oneEvictionIsEnough() {
        #expect(CacheAdmissionPlanner.canQueueAfterEvicting(currentBytes: 90, victimBytes: 20, pendingBytes: 10,
                                                            estimateBytes: 20, limitBytes: 100))
    }

    @Test("keep the victim if one eviction falls short")
    func oneEvictionFallsShort() {
        #expect(!CacheAdmissionPlanner.canQueueAfterEvicting(currentBytes: 90, victimBytes: 19, pendingBytes: 10,
                                                             estimateBytes: 20, limitBytes: 100))
    }

    @Test("keep the victim when reservations alone exceed the limit")
    func reservationsExcludeEviction() {
        #expect(!CacheAdmissionPlanner.canQueueAfterEvicting(currentBytes: 90, victimBytes: 90, pendingBytes: 101,
                                                             estimateBytes: 1, limitBytes: 100))
    }

    @Test("a cache already over its limit is not trimmed back to it: the download pays for its own size")
    func overLimitCacheIsNotTrimmed() {
        // 18 GB on a 5 GB limit, 1 GB incoming: evict 1 GB, not 14.
        let gb = 1_000_000_000
        let candidates = (0..<18).map { C(id: "v\($0)", bytes: gb, isHidden: false, inRotation: false, order: $0) }
        let result = plan(current: 18 * gb, incoming: gb, limit: 5 * gb, candidates)
        #expect(result.admitted)
        #expect(result.ids == ["v0"])
        #expect(result.bytes == gb)
    }

    @Test("an over-limit cache with nothing to evict refuses the download")
    func overLimitNothingEvictable() {
        let kept = C(id: "playing", bytes: 50, isHidden: false, inRotation: true, order: 0)
        let result = plan(current: 120, incoming: 10, limit: 100, [kept], protecting: ["playing"])
        #expect(!result.admitted)
        #expect(result.ids.isEmpty)
    }

    @Test("over the limit, one eviction is enough to queue a required download")
    func requiredDownloadOnOverLimitCache() {
        // 5.6 GB on 5 GB, 1.2 GB videos: no single eviction gets under the limit.
        #expect(CacheAdmissionPlanner.canQueueAfterEvicting(currentBytes: 5_600, victimBytes: 1_200, pendingBytes: 0,
                                                            estimateBytes: 1_200, limitBytes: 5_000))
        // Still nothing without a victim, or when reservations alone exceed the limit.
        #expect(!CacheAdmissionPlanner.canQueueAfterEvicting(currentBytes: 5_600, victimBytes: 0, pendingBytes: 0,
                                                             estimateBytes: 1_200, limitBytes: 5_000))
        #expect(!CacheAdmissionPlanner.canQueueAfterEvicting(currentBytes: 5_600, victimBytes: 1_200, pendingBytes: 4_000,
                                                             estimateBytes: 1_200, limitBytes: 5_000))
    }

    @Test("a refused size is reserved for the next downloads until the cache admits one")
    func refusalMemory() {
        var memory = CacheRefusalMemory()
        #expect(memory.estimate(for: "a", average: 600) == 600)

        memory.refused(id: "a", bytes: 900, limitBytes: 5_000)
        #expect(memory.estimate(for: "a", average: 600) == 900)
        #expect(memory.estimate(for: "b", average: 600) == 900)     // no second doomed download
        #expect(memory.estimate(for: "b", average: 1_000) == 1_000)

        memory.refused(id: "b", bytes: 700, limitBytes: 5_000)
        #expect(memory.estimate(for: "c", average: 600) == 900)     // the floor only rises
        #expect(memory.estimate(for: "b", average: 600) == 700)     // its own size is known

        memory.admitted(id: "c")
        #expect(memory.estimate(for: "d", average: 600) == 600)
        #expect(memory.estimate(for: "a", average: 600) == 900)     // still that video's size
    }

    @Test("a video larger than the whole limit does not hold back the others")
    func oversizedRefusal() {
        var memory = CacheRefusalMemory()
        memory.refused(id: "huge", bytes: 6_000, limitBytes: 5_000)
        #expect(memory.estimate(for: "huge", average: 600) == 6_000)
        #expect(memory.estimate(for: "other", average: 600) == 600)
    }

    @Test("two evaluations before any landing respect a 5 GB limit even with low estimates")
    func backToBackEvaluations() {
        let mb = 1_000_000
        let limit = 5_000 * mb
        var current = 4_400 * mb
        let estimate = 300 * mb
        var pending = 0
        var queued: [Int] = []
        for batch in [[854, 849, 643], [621, 603, 588]] {
            for sizeMB in batch where CacheAdmissionPlanner.canQueue(currentBytes: current, pendingBytes: pending,
                                                                     estimateBytes: estimate, limitBytes: limit) {
                pending += estimate
                queued.append(sizeMB)
                #expect(current + pending <= limit)
            }
        }
        #expect(queued == [854, 849])

        // Only one old video can be evicted. Its space admits the first download.
        var candidates = [C(id: "old", bytes: 1_000 * mb, isHidden: true, inRotation: false, order: 0)]
        for sizeMB in queued {
            let result = plan(current: current, incoming: sizeMB * mb, limit: limit, candidates)
            pending -= estimate
            if result.admitted {
                current += sizeMB * mb - result.bytes
                candidates.removeAll { result.ids.contains($0.id) }
            }
            #expect(current + pending <= limit)
        }
        #expect(current == 4_254 * mb)
        #expect(pending == 0)
    }
}

/// Every evictor exempts the videos of user playlists; this is the id set
/// they exempt, read from the manifests on disk.
@Suite("User playlist video ids (eviction exemption)")
struct UserPlaylistVideoIdsTests {

    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AerialTests-Playlists-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ json: String, _ name: String, in dir: URL) throws {
        try json.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    @Test("union of every manifest's entries; index and unreadable files ignored")
    func unionAcrossManifests() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Same shape the Companion writes (field bundle 4.1.0beta15).
        try write("""
        { "createdAt": 811705198.45, "cycleMode": 0, "id": "67322176-CA50-47F3-9A45-C9B60F92193F", "name": "sea",
          "entries": [
            { "duration": 241.2, "secondaryName": "Bumpheads", "videoId": "A", "videoName": "Sea" },
            { "secondaryName": "Cownose Rays", "videoId": "B", "videoName": "Sea" } ] }
        """, "67322176-CA50-47F3-9A45-C9B60F92193F.json", in: dir)
        try write("""
        { "entries": [ { "videoId": "B" }, { "videoId": "C" } ] }
        """, "second.json", in: dir)
        try write("""
        { "version": 1, "playlists": [ { "id": "67322176-CA50-47F3-9A45-C9B60F92193F", "name": "sea", "entryCount": 2, "order": 0 } ] }
        """, "_index.json", in: dir)
        try write("not json", "broken.json", in: dir)
        try write("{ \"entries\": [ { \"videoId\": \"Z\" } ] }", "notes.txt", in: dir)

        #expect(UserPlaylistIndex.allVideoIds(in: dir) == ["A", "B", "C"])
    }

    @Test("no Playlists directory: nothing exempted")
    func missingDirectory() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AerialTests-missing-\(UUID().uuidString)")
        #expect(UserPlaylistIndex.allVideoIds(in: dir).isEmpty)
    }
}
