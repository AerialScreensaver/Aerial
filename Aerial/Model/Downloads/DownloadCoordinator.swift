//
//  DownloadCoordinator.swift
//  Aerial Companion
//
//  Intelligent download scheduler that replaces opportunistic fillOrRollCache().
//  Handles priority downloads (empty cache), coverage (one per group),
//  variety (best-effort diversity), and maintenance (periodic rolling).
//

import Foundation
import AppKit

class DownloadCoordinator {

    // MARK: - Singleton

    static let shared = DownloadCoordinator()

    // MARK: - Types

    enum Priority {
        case critical   // Zero cached videos match selection
        case coverage   // Some groups have no cached video
        case variety    // Best-effort diversity
        case maintenance // Periodic fill
    }

    // MARK: - Private Properties

    private let workQueue = DispatchQueue(label: "com.glouel.aerial.downloadcoord")
    private var debounceTimer: DispatchWorkItem?
    private var isEvaluating = false

    /// Set true once `ensureSpaceOnce()` has freed cache in the current
    /// evaluation cycle so further per-candidate calls are no-ops. Reset at
    /// the top of `evaluateAndDownload()`. Confined to `workQueue`.
    private var freedThisCycle = false
    private var loggedBudgetThisCycle = false

    /// Debounce interval for selection changes (seconds)
    private let debounceInterval: TimeInterval = 3.0
    /// The wait when a selection on screen has nothing downloaded
    /// (`CriticalDownloadRule.delay`).
    private let urgentInterval: TimeInterval = 0.5

    /// Max videos to queue in variety mode
    private let varietyBatchSize = 3

    /// Track completed count to regenerate playlists per-video, not just per-batch
    private var lastSeenCompleted = 0

    /// Interval between scheduled fill/rotate checks (seconds).
    private let scheduledInterval: TimeInterval = 3600

    /// Repeating timer driving hourly checks. Scheduled on the main runloop.
    private var scheduledTimer: Timer?

    /// Per-video count of MD5-mismatch retries already used. Cleared on
    /// eventual success or once the budget is exhausted, so a future
    /// manifest update can try fresh.
    private var md5RetryCount: [String: Int] = [:]

    /// When each video whose download failed may be picked again as the
    /// critical download, cleared on success. Critical picks pass over it
    /// until then, so a broken file doesn't force an eviction on every
    /// evaluation; how long depends on how it failed
    /// (`CriticalDownloadRule.failureBackoff`). Confined to `workQueue`.
    private var criticalFailures: [String: Date] = [:]

    /// How many MD5 retries we'll burn before giving up (so 1 + this =
    /// total attempts: 3 by default).
    private static let md5MaxRetries = 2

    /// Per-video count of stale-URL retries already used. A stale URL
    /// (GitHub's 618/jwt:expired and similar) means the resume blob is
    /// dead — one fresh-URL fetch is enough to recover; if that also
    /// fails it's a different problem and we let it bubble up.
    private var staleURLRetryCount: [String: Int] = [:]
    private static let staleURLMaxRetries = 1

    // MARK: - Notifications

    static let downloadDidCompleteNotification = Notification.Name("com.glouel.aerial.downloadDidComplete")
    static let downloadDidStartNotification = Notification.Name("com.glouel.aerial.downloadDidStart")

    // MARK: - Init

    private init() {
        Cache.nowPlayingProvider = WallpaperStatusMonitor.nowPlayingVideoIds

        // Observe download completions from VideoManager
        VideoManager.sharedInstance.addCallback { [weak self] completed, total in
            guard let self = self else { return }
            // Regenerate after each individual download so newly cached videos
            // appear in the playlist immediately
            if completed > self.lastSeenCompleted && completed > 0 {
                // Update duration for any freshly downloaded video
                for video in VideoList.instance.videos where video.duration == 0 && video.isAvailableOffline {
                    video.updateDuration()
                }
                debugLog("DownloadCoordinator: video \(completed)/\(total) done, regenerating all playlists")
                PlaylistManager.shared.regenerateAll()
            }
            self.lastSeenCompleted = completed
            // Reset tracking and notify when batch finishes
            if completed == total && total > 0 {
                self.lastSeenCompleted = 0
                self.onDownloadBatchComplete()
            }
        }

        // Per-video completion callback — used to react to MD5 verification
        // failures and stale-URL failures with bounded retry budgets.
        // Non-handled outcomes are ignored here (the queue-progress callback
        // above handles success counting and other failures fall through).
        VideoManager.sharedInstance.addFinishedCallback { [weak self] videoId, success, errorMessage in
            guard let self = self else { return }
            if success {
                self.workQueue.async { self.criticalFailures[videoId] = nil }
            } else if let backoff = CriticalDownloadRule.failureBackoff(error: errorMessage) {
                self.recordFailure(videoId, backoff: backoff)
            }
            if success {
                // Eventual success — clear any retry state we accumulated.
                self.md5RetryCount[videoId] = nil
                self.staleURLRetryCount[videoId] = nil
                // VoiceOver: announce the completion so users with the
                // popover closed know a download finished. Falls back
                // to a generic phrasing when the video isn't yet in
                // the catalog (rare; shouldn't happen on success).
                let name = VideoList.instance.videos
                    .first(where: { $0.id == videoId })?
                    .secondaryName ?? String(localized: "A video")
                NSAccessibility.post(
                    element: NSApp as Any,
                    notification: .announcementRequested,
                    userInfo: [
                        .announcement: String(localized: "\(name) finished downloading"),
                        .priority: NSAccessibilityPriorityLevel.low.rawValue
                    ]
                )
                return
            }
            switch errorMessage {
            case VideoDownload.md5MismatchErrorMessage:
                self.handleMD5Mismatch(videoId: videoId)
            case VideoDownload.staleURLErrorMessage:
                self.handleStaleURL(videoId: videoId)
            default:
                break
            }
        }

        // Hourly scheduler: fills the cache while there's room, rotates once full
        // according to the user's "Replace videos" cadence. Start on the main
        // runloop so the Timer has a live runloop to fire on.
        DispatchQueue.main.async { [weak self] in
            self?.startScheduledChecks()
        }

        // System sleep/wake handling — including the catch-up that re-runs
        // this hourly check on the next *full* wake — now lives in
        // SystemSleepState, which calls performScheduledCheck() on wake.
        // The scheduled check itself bails while the system is asleep, so the
        // hourly Timer firing during a Power Nap dark wake is a cheap no-op.
    }

    // MARK: - Public API

    /// Queue every uncached video belonging to `sourceName` for
    /// download. Skips videos already in `VideoManager`'s queue so a
    /// double-click is a no-op. No-op if the source isn't loaded yet
    /// (e.g. its entries.json hasn't finished downloading). Used by
    /// the post-install thank-you sheet's "Download all videos now"
    /// toggle and by each installed `ExpansionCard`'s download CTA.
    func enqueueAllVideos(forSource sourceName: String) {
        guard Cache.isAvailable else {
            debugLog("💽 DownloadCoordinator: enqueueAllVideos skipped — external cache image not attached")
            return
        }
        let alreadyQueued = Set(VideoManager.sharedInstance.queuedVideoIds)
        let videos = VideoList.instance.videos.filter {
            $0.source.name == sourceName
                && !$0.isAvailableOffline
                && !alreadyQueued.contains($0.id)
        }
        for video in videos {
            VideoManager.sharedInstance.queueDownload(video)
        }
        if !videos.isEmpty {
            infoLog("Enqueued \(videos.count) video(s) from source '\(sourceName)' for download.")
        }
    }

    /// Single entry point for a video-format change (Settings › Advanced,
    /// the first-launch wizard). Order matters:
    /// 1. stop every queued/in-flight download — their bytes are the old
    ///    rendition (`VideoDownload` also discards on completion if one
    ///    slips through);
    /// 2. write the preference;
    /// 3. optionally wipe the cache (Settings asks first; the wizard has
    ///    nothing cached yet);
    /// 4. tell the extension — playlist IDs don't change with the format,
    ///    so the usual content-signature gate would stay silent and the
    ///    extension would keep resolving the old rendition's filenames;
    /// 5. re-plan downloads for the new rendition.
    func applyVideoFormat(_ format: VideoFormat, clearingCache: Bool) {
        let previous = PrefsVideos.videoFormat
        guard format != previous || clearingCache else { return }
        VideoManager.sharedInstance.cancelDownloadsForFormatChange()
        PrefsVideos.videoFormat = format
        infoLog("DownloadCoordinator: video format \(previous) → \(format) (clearCache=\(clearingCache))")
        if clearingCache {
            Cache.clearCache()
            Cache.clearNonCacheableSources()
        }
        PlaylistManager.shared.videoFormatDidChange()
        selectionDidChange()
    }

    /// Called when the user changes video selection in the popover.
    /// Evaluates downloads after 3 s of inactivity, so a run of quick picks
    /// costs one pass, or after a short wait when a selection on screen has
    /// nothing downloaded (see `CriticalDownloadRule`).
    func selectionDidChange() {
        workQueue.async { [weak self] in
            guard let self = self else { return }

            // Cancel previous debounce
            self.debounceTimer?.cancel()

            let work = DispatchWorkItem { [weak self] in
                self?.evaluateAndDownload()
            }
            self.debounceTimer = work

            let delay = CriticalDownloadRule.delay(
                selections: self.onScreenMatches().map(Self.candidates),
                debounce: self.debounceInterval,
                urgent: self.urgentInterval
            )
            if delay < self.debounceInterval {
                debugLog("DownloadCoordinator: a selection on screen has nothing downloaded — waiting \(delay)s, not \(Int(self.debounceInterval))s")
            }
            self.workQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Matching videos of each selection that can be on screen now: the
    /// shared playlist and attached screens' playlists. Stored playlists of
    /// disconnected displays don't count — one with nothing downloaded
    /// would otherwise keep the short wait on, and draw a critical
    /// download, on every pass.
    private func onScreenMatches() -> [[AerialVideo]] {
        CriticalDownloadRule.onScreenFilters(
            attachedScreens: Self.attachedScreenUUIDs(),
            filterInfo: { PlaylistManager.shared.filterInfo(for: $0) },
            fallback: (PrefsVideos.newShouldPlay, PrefsVideos.newShouldPlayString)
        ).map { VideoList.instance.videosMatchingFilter(mode: $0.mode, filterStrings: $0.filterStrings) }
    }

    private static func candidates(_ videos: [AerialVideo]) -> [CriticalDownloadRule.Candidate] {
        videos.map { .init(id: $0.id, downloaded: $0.isAvailableOffline) }
    }

    /// UUIDs of the displays in use, in the form `NSScreen.screenUuid`
    /// gives (the playlists' keys). From CoreGraphics, so it can be read on
    /// `workQueue`; a mirror set counts once, as in `NSScreen.screens`.
    private static func attachedScreenUUIDs() -> [String] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).compactMap { id in
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let string = CFUUIDCreateString(nil, uuid) else { return nil }
            return string as String
        }
    }

    /// Trigger an hourly check immediately (e.g. on app wake). Also the entry
    /// point the repeating timer calls. Safe to call from any thread — the
    /// actual work runs on `workQueue`.
    func performScheduledCheck() {
        workQueue.async { [weak self] in
            self?.runScheduledCheck()
        }
    }

    // MARK: - Scheduled Checks

    private func startScheduledChecks() {
        scheduledTimer?.invalidate()
        scheduledTimer = Timer.scheduledTimer(
            withTimeInterval: scheduledInterval,
            repeats: true
        ) { [weak self] _ in
            self?.performScheduledCheck()
        }
    }

    /// The hourly check. Two phases:
    ///   1. Fill — cache has room → let `evaluateAndDownload` queue more videos
    ///   2. Rotate — cache is full and cadence has elapsed → evict outdated,
    ///      queue replacements, stamp `lastRotationRun`
    /// In both phases, refresh source manifests so newly released videos surface.
    private func runScheduledCheck() {
        // Stand down while the Mac is asleep. The hourly Timer's fire date
        // elapses during sleep and gets serviced on a Power Nap dark wake
        // (when didWakeNotification does NOT fire), so without this guard the
        // check would hit the network and evaluate downloads mid-sleep.
        // SystemSleepState re-runs this on the next full wake.
        guard !SystemSleepState.shared.isAsleep else {
            debugLog("DownloadCoordinator: scheduled check skipped (system asleep / dark wake)")
            return
        }

        guard PrefsCache.enableManagement, Cache.canNetwork() else {
            debugLog("DownloadCoordinator: scheduled check skipped (management off or offline)")
            return
        }

        guard Cache.isAvailable else {
            debugLog("💽 DownloadCoordinator: scheduled check skipped — external cache image not attached")
            return
        }

        // Refresh manifests so any new Apple/community videos are discovered.
        // `reloadSources()` synchronously re-parses the cached manifests and
        // kicks the network refresh in the background. The fill/rotate
        // decision MUST wait for that synchronous rebuild: this used to be a
        // fire-and-forget main.async while we carried straight on here, and
        // on a build whose `refreshVideoList` empties `videos` before
        // re-appending, `Cache.outdatedVideos()` + `evaluateAndDownload()`
        // ran against an EMPTY catalog — "No outdated videos", cached=0
        // uncached=0, nothing evicted or queued, and `lastRotationRun`
        // stamped anyway (2026-08 4.0.14 log: 5/5 rotation cycles on a
        // 20 GB cache that never rotated). So: reload on main, then come
        // back to `workQueue` for phase 2.
        DispatchQueue.main.async { [weak self] in
            VideoList.instance.reloadSources()
            self?.workQueue.async { [weak self] in
                self?.runScheduledCheckPhase2()
            }
        }
    }

    /// Fill / rotate decision — runs on `workQueue` AFTER the catalog was
    /// rebuilt from the cached manifests (see `runScheduledCheck`).
    private func runScheduledCheckPhase2() {
        // Re-check: sleep could have started while we hopped queues.
        guard !SystemSleepState.shared.isAsleep else {
            debugLog("DownloadCoordinator: scheduled check skipped (system asleep / dark wake)")
            return
        }

        if Cache.hasSomeFreeSpace() {
            debugLog("DownloadCoordinator: scheduled fill (cache has free space)")
            evaluateAndDownload()
            return
        }

        // Cache is full — only rotate if the user opted into a cadence.
        guard PrefsCache.cachePeriodicity != .never else {
            debugLog("DownloadCoordinator: cache full, Replace=Never, skipping")
            return
        }

        guard cadenceElapsedSinceLastRotation() else {
            debugLog("DownloadCoordinator: cache full, cadence not yet elapsed")
            return
        }

        // A genuinely empty catalog (sources not parsed yet) must never burn
        // the cadence window — defer, don't stamp.
        guard !VideoList.instance.videos.isEmpty else {
            debugLog("DownloadCoordinator: catalog empty — deferring rotation (not stamping lastRotationRun)")
            return
        }

        debugLog("DownloadCoordinator: rotation cycle starting (cadence=\(PrefsCache.cachePeriodicity))")
        // Evicts all outdated videos (cadence-aware), sparing what's on screen.
        // Stamped only when something was replaced: with every outdated
        // video on screen, or none old enough yet, stamping made the next
        // try wait a whole cadence for nothing.
        let removed = Cache.freeCache(protecting: WallpaperStatusMonitor.nowPlayingVideoIds())
        if removed > 0 {
            PrefsCache.lastRotationRun = Date()
        } else {
            debugLog("DownloadCoordinator: rotation removed nothing — not stamping lastRotationRun")
        }
        evaluateAndDownload()                  // Queues replacements into freed space
    }

    private func cadenceElapsedSinceLastRotation() -> Bool {
        let last = PrefsCache.lastRotationRun ?? .distantPast
        let elapsed = Date().timeIntervalSince(last)
        switch PrefsCache.cachePeriodicity {
        case .daily:   return elapsed >= 24 * 3600
        case .weekly:  return elapsed >= 7 * 24 * 3600
        // One calendar month, like the cutoff (`Cache.rotationCutoffDate`):
        // a fixed 30 days ran the rotation before the videos of a 31-day
        // month were old enough to be replaced.
        case .monthly: return Cache.monthlyRotationDue(lastRun: PrefsCache.lastRotationRun)
        case .never:   return false
        }
    }

    // MARK: - Core Logic

    private func evaluateAndDownload() {
        guard !isEvaluating else { return }
        isEvaluating = true
        defer { isEvaluating = false }

        // Defense-in-depth for the debounced path: a reloadSources() kicked
        // just before sleep could land its callback (→ selectionDidChange →
        // here) after the sleep flag was set. Guard A covers the Timer path.
        guard !SystemSleepState.shared.isAsleep else {
            debugLog("DownloadCoordinator: evaluate skipped (system asleep)")
            return
        }

        guard PrefsCache.enableManagement, Cache.canNetwork() else { return }

        // External-drive cache: never download into the bare mount point.
        guard Cache.isAvailable else {
            debugLog("💽 DownloadCoordinator: evaluate skipped — external cache image not attached")
            return
        }

        // New cycle — allow ensureSpaceOnce() to free cache once more.
        freedThisCycle = false
        loggedBudgetThisCycle = false

        // Union the matching videos across every active playlist filter
        // (shared + per-screen). A per-screen selection change in independent
        // mode must produce downloads just like a global change does.
        var filters = PlaylistManager.shared.activeFilters()
        if filters.isEmpty {
            // No playlists have been generated yet (first launch); fall back
            // to global prefs so fresh installs still queue the initial batch.
            filters = [(PrefsVideos.newShouldPlay, PrefsVideos.newShouldPlayString)]
        }

        var matchingIds = Set<String>()
        for filter in filters {
            let matches = VideoList.instance.videosMatchingFilter(
                mode: filter.mode,
                filterStrings: filter.filterStrings
            )
            for video in matches { matchingIds.insert(video.id) }
        }
        let allMatching = VideoList.instance.videos.filter { matchingIds.contains($0.id) }

        let cached = allMatching.filter { $0.isAvailableOffline }
        let uncached = allMatching.filter { !$0.isAvailableOffline }

        // Priority classification is mode-sensitive only for the coverage
        // heuristic (<=5 locations). With a union of filters we may have many
        // modes at play; pick the first active mode for the heuristic, or the
        // global one as a final fallback.
        let priorityMode = filters.first?.mode ?? PrefsVideos.newShouldPlay
        let priority = determinePriority(cached: cached, uncached: uncached, mode: priorityMode)

        debugLog("DownloadCoordinator: priority=\(priority) cached=\(cached.count) uncached=\(uncached.count) filters=\(filters.count)")

        // Whether this cycle may make room for cacheable downloads. Computed
        // once — it depends only on free space + the global Replace cadence,
        // never on the individual video — so the strategy loops don't re-check
        // (and re-log) it per candidate. This is what eliminated the ~120
        // "ensureSpace skipped" lines we saw every cycle.
        let canFree = Cache.hasSomeFreeSpace() || canFreeSpaceThisCycle()
        if !canFree {
            debugLog("DownloadCoordinator: cache full, cadence not elapsed — skipping space-gated downloads this cycle")
        }

        // Active user playlists first: their entries are not covered by any
        // filter above, so a video that went missing from the cache was
        // never fetched again. When this queues something, the filter
        // strategies sit this cycle out — they would compete for the same
        // space and the next evaluation picks them up.
        // Before those: each selection on screen with nothing downloaded gets
        // one video, judged on its own. The union above hides a starved
        // screen whenever another selection has videos: priority then isn't
        // critical, and with a full cache coverage/variety may queue nothing
        // for it.
        let onScreen = onScreenMatches()
        let recentlyFailed = CriticalDownloadRule.recentFailures(criticalFailures, now: Date())
        let starvedPicks = CriticalDownloadRule.criticalPicks(
            selections: onScreen.map(Self.candidates),
            avoiding: recentlyFailed
        )
        if !starvedPicks.isEmpty {
            let byId = Dictionary(onScreen.joined().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            debugLog("DownloadCoordinator: \(starvedPicks.count) selection(s) on screen have nothing downloaded")
            for id in starvedPicks {
                if let video = byId[id] { downloadCritical(video) }
            }
        }

        let playlistIds = PlaylistManager.shared.activeUserPlaylistVideoIds()
        let missingFromPlaylists = VideoList.instance.videos.filter {
            playlistIds.contains($0.id) && !$0.isAvailableOffline
        }
        if downloadUserPlaylistEntries(missingFromPlaylists) > 0 {
            debugLog("DownloadCoordinator: user playlist downloads queued — skipping \(priority) downloads this cycle")
        } else {
            switch priority {
            case .critical:
                // Starved on-screen selections were served above; this
                // covers selections only stored (a disconnected display's).
                if starvedPicks.isEmpty {
                    if let id = CriticalDownloadRule.firstPick(uncached.map(\.id), avoiding: recentlyFailed),
                       let first = uncached.first(where: { $0.id == id }) {
                        downloadCritical(first)
                    } else if !uncached.isEmpty {
                        debugLog("DownloadCoordinator: critical mode but every candidate failed recently — waiting")
                    }
                }
            case .coverage:
                downloadCoverage(cached: cached, uncached: uncached, canFree: canFree)
            case .variety:
                downloadVariety(uncached: uncached, canFree: canFree)
            case .maintenance:
                // Nothing urgent, just regenerate playlist
                break
            }
        }

        notifyIfDownloading()

        // Refresh playlists after evaluation. regenerateAll() refreshes
        // every scope with its own stored filter and skips active user
        // playlists by construction — the no-mode regenerate() here used
        // to clobber an active user playlist back to the global filter
        // on every hourly/wake evaluation.
        PlaylistManager.shared.regenerateAll()
    }

    private func determinePriority(cached: [AerialVideo], uncached: [AerialVideo], mode: NewShouldPlay) -> Priority {
        if cached.isEmpty && !uncached.isEmpty {
            return .critical
        }

        if uncached.isEmpty {
            return .maintenance
        }

        // Check coverage: group by location name
        let cachedLocations = Set(cached.map { $0.name })
        let allLocations = Set((cached + uncached).map { $0.name })
        let uncoveredLocations = allLocations.subtracting(cachedLocations)

        if !uncoveredLocations.isEmpty && allLocations.count <= 5 {
            return .coverage
        }

        return .variety
    }

    // MARK: - Download Strategies

    /// Active user playlist entries that are not in the cache: queue them
    /// as space allows, whatever the Replace cadence says — the user picked
    /// these videos by hand. Returns the number queued.
    ///
    /// If the budget is tight, try the cadence-gated rotation first, then
    /// the critical path's single force-evict. Evictors never pick playlist
    /// videos, so this can't eat the playlist it is restoring.
    private func downloadUserPlaylistEntries(_ missing: [AerialVideo]) -> Int {
        var queued = 0
        for video in missing {
            guard canQueue(video, required: true, onBudgetExhausted: {
                debugLog("DownloadCoordinator: no room for user playlist video \(video.secondaryName)")
            }) else { continue }
            debugLog("DownloadCoordinator: user playlist download \(video.secondaryName)")
            VideoManager.sharedInstance.queueDownload(video)
            queued += 1
        }
        return queued
    }

    /// Critical: download smallest video immediately for fastest first playback.
    /// The caller's pick passes over videos whose download failed recently
    /// (`CriticalDownloadRule.firstPick`): retrying one on every evaluation
    /// forced an eviction each time (below).
    private func downloadCritical(_ smallest: AerialVideo) {
        // Already on its way: evaluations repeat while it downloads (every
        // selection change, catalog refresh), and each would otherwise force
        // another eviction below for a download that's already queued.
        let manager = VideoManager.sharedInstance
        guard manager.activeDownloadId != smallest.id, !manager.queuedVideoIds.contains(smallest.id) else { return }

        // If the cadence-aware eviction didn't free enough (e.g. Replace =
        // Never, or nothing is outdated yet), try one eviction anyway. The
        // user just picked a filter with zero cached matches — having nothing
        // to play is worse than breaking the "don't rotate on a schedule"
        // promise for a single video.
        guard canQueue(smallest, required: true, onBudgetExhausted: {
            debugLog("DownloadCoordinator: critical mode but couldn't make space")
        }) else { return }

        debugLog("DownloadCoordinator: critical download \(smallest.secondaryName)")
        VideoManager.sharedInstance.queueDownload(smallest)
    }

    /// Evict the single oldest cached video that's safe to remove (not a
    /// favorite, not in a user playlist, not hidden, from a cacheable
    /// source). Only called when the cadence-gated `freeCache()` declined
    /// to free anything but a download can't wait: the critical path (the
    /// user needs at least one playable video) and missing user playlist
    /// entries.
    private func forceEvictOneForCritical(usage: Cache.FileSizes, pendingBytes: Int,
                                          estimateBytes: Int, limitBytes: Int) -> Bool {
        // Same oldest-first order as every other evictor; additionally
        // skips hidden videos (they're the rotation's own first tier) and
        // whatever is on screen right now.
        let hidden = Set(PrefsVideos.hidden)
        let protected = WallpaperStatusMonitor.nowPlayingVideoIds()
        guard let video = Cache.evictionCandidates(olderThan: nil)
                .first(where: { !hidden.contains($0.id) && !protected.contains($0.id) }),
              let path = VideoCache.cachePath(forVideo: video),
              let victimBytes = usage[path],
              CacheAdmissionPlanner.canQueueAfterEvicting(currentBytes: usage.bytes, victimBytes: victimBytes,
                                                          pendingBytes: pendingBytes, estimateBytes: estimateBytes,
                                                          limitBytes: limitBytes)
        else { return false }
        do {
            try FileManager.default.removeItem(atPath: path)
            debugLog("DownloadCoordinator: force-evicted \(video.secondaryName) to make room for a required download")
            return true
        } catch {
            errorLog("DownloadCoordinator: force-evict failed for \(video.secondaryName): \(error.localizedDescription)")
            return false
        }
    }

    /// Coverage: ensure at least one cached video per location/group.
    private func downloadCoverage(cached: [AerialVideo], uncached: [AerialVideo], canFree: Bool) {
        let cachedLocations = Set(cached.map { $0.name })

        // Group uncached by location, pick one from each uncovered
        var byLocation: [String: [AerialVideo]] = [:]
        for video in uncached {
            byLocation[video.name, default: []].append(video)
        }

        for (location, videos) in byLocation {
            if !cachedLocations.contains(location), let video = videos.first {
                if video.source.isCachable, !Cache.hasSomeFreeSpace() {
                    // `continue` (not `break`) so later non-cacheable videos
                    // in the loop can still be queued even when the global
                    // cache is saturated. `canFree` short-circuits the global
                    // cadence decision without re-deriving it per candidate.
                    guard canFree else { continue }
                    ensureSpaceOnce()
                }
                guard canQueue(video, onBudgetExhausted: logAutomaticBudgetOnce) else { continue }
                debugLog("DownloadCoordinator: coverage download \(video.secondaryName) for \(location)")
                VideoManager.sharedInstance.queueDownload(video, automatic: true)
            }
        }
    }

    /// Variety: shuffle uncached, download up to N, weighted toward uncovered locations.
    private func downloadVariety(uncached: [AerialVideo], canFree: Bool) {
        var shuffled = uncached.shuffled()

        // Weight toward locations with 0 cached videos
        let cachedLocations = Set(
            VideoList.instance.videos
                .filter { $0.isAvailableOffline && !PrefsVideos.hidden.contains($0.id) }
                .map { $0.name }
        )
        shuffled.sort { a, b in
            let aUncovered = !cachedLocations.contains(a.name)
            let bUncovered = !cachedLocations.contains(b.name)
            if aUncovered != bUncovered { return aUncovered }
            return false // stable sort
        }

        var queued = 0
        for video in shuffled {
            guard queued < varietyBatchSize else { break }
            if video.source.isCachable, !Cache.hasSomeFreeSpace() {
                // `continue` rather than `break` — non-cacheable videos later
                // in the shuffle still get a chance when the global cache is
                // saturated. `canFree` short-circuits the per-candidate global
                // cadence re-check (and the log spam it produced).
                guard canFree else { continue }
                ensureSpaceOnce()
            }
            guard canQueue(video, onBudgetExhausted: logAutomaticBudgetOnce) else { continue }
            debugLog("DownloadCoordinator: variety download \(video.secondaryName)")
            VideoManager.sharedInstance.queueDownload(video, automatic: true)
            queued += 1
        }
    }

    // MARK: - Helpers

    /// Each queued cacheable download reserves its estimated size until its
    /// file lands. Required videos may pay for their reservation by evicting
    /// one video when the cadence-aware pass didn't free enough.
    private func canQueue(_ video: AerialVideo, required: Bool = false, onBudgetExhausted: () -> Void) -> Bool {
        // Only gate the global-cache space for cacheable downloads.
        // Non-cacheable sources write to their own folder (default
        // Sources root, or `<cache location>/Expansions` beside the
        // cache), which `Cache.size()` never counts (shallow, cache folder
        // only) — applying the gate here would (incorrectly) block
        // non-cacheable Expansion downloads when the global cache
        // happens to be full and nothing's evictable.
        guard video.source.isCachable, !PrefsCache.unlimitedCache else { return true }
        let queuedIds = Set(VideoManager.sharedInstance.queuedVideoIds)
        guard !queuedIds.contains(video.id), !video.isAvailableOffline else { return false }

        // Read pending files before measuring disk use. A file that lands
        // between the two reads is conservatively counted in both.
        let pending = VideoList.instance.videos.filter {
            queuedIds.contains($0.id) && $0.source.isCachable && !$0.isAvailableOffline
        }
        guard var usage = Cache.budgetUsage() else { return false }
        let averageBytes = usage.averageVideoBytes ?? 1_000_000_000
        // No size is known before a download. Reserve the cache average,
        // or more when the cache refused a download since it last changed:
        // without that, a cache that can't make room has the same doomed
        // download fetched and discarded at every evaluation.
        func estimatedBytes(_ video: AerialVideo) -> Int {
            video.contentLength > 0 ? video.contentLength
                : Cache.downloadEstimate(for: video.id, average: averageBytes)
        }
        let pendingBytes = pending.reduce(0) { $0 + estimatedBytes($1) }
        let limitBytes = Int(PrefsCache.cacheLimit * 1_000_000_000)
        let estimate = estimatedBytes(video)
        // Eviction can't help when reservations alone exhaust the budget.
        guard CacheAdmissionPlanner.canQueue(currentBytes: 0, pendingBytes: pendingBytes,
                                             estimateBytes: estimate, limitBytes: limitBytes) else {
            onBudgetExhausted()
            return false
        }
        if required, ensureSpaceOnce() {
            guard let remaining = Cache.budgetUsage() else { return false }
            usage = remaining
        }
        if CacheAdmissionPlanner.canQueue(currentBytes: usage.bytes, pendingBytes: pendingBytes,
                                          estimateBytes: estimate, limitBytes: limitBytes) {
            return true
        }
        if required, forceEvictOneForCritical(usage: usage, pendingBytes: pendingBytes,
                                              estimateBytes: estimate, limitBytes: limitBytes) {
            return true
        }
        onBudgetExhausted()
        return false
    }

    private func logAutomaticBudgetOnce() {
        guard !loggedBudgetThisCycle else { return }
        debugLog("DownloadCoordinator: cache budget including queued downloads is too small for an automatic download")
        loggedBudgetThisCycle = true
    }

    private func notifyIfDownloading() {
        if !VideoManager.sharedInstance.queuedVideoIds.isEmpty {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.downloadDidStartNotification, object: nil)
            }
        }
    }

    /// Whether the user's Replace cadence permits freeing cache this cycle.
    /// Global per evaluation — depends only on prefs + `lastRotationRun`,
    /// never on an individual video — so callers compute it once and pass it
    /// down rather than re-deriving (and re-logging) it per candidate.
    ///
    /// Respect the user's Replace cadence: if they chose Never, or the cadence
    /// window hasn't elapsed since the last rotation, don't trim
    /// opportunistically — the download loops fall through via their
    /// `continue` checks, and the .critical path has its own single-video
    /// forceEvictOneForCritical() escape hatch. Without this gate, any
    /// download trigger could wipe outdated-but-in-rotation videos far ahead
    /// of the user's chosen schedule.
    private func canFreeSpaceThisCycle() -> Bool {
        guard PrefsCache.cachePeriodicity != .never else { return false }
        return cadenceElapsedSinceLastRotation()
    }

    /// Free cache at most once per evaluation cycle. The download strategies
    /// call this per cacheable candidate, but `Cache.freeCache()` evicts
    /// everything outdated in one pass, so later calls would be wasted
    /// directory walks — `freedThisCycle` collapses them to a no-op. Callers
    /// gate on `canFree` first, so this only runs when freeing is permitted.
    /// Returns true if the pass ran and the disk budget needs measuring again.
    @discardableResult
    private func ensureSpaceOnce() -> Bool {
        guard !freedThisCycle else { return false }
        guard !Cache.hasSomeFreeSpace() else { return false }
        guard canFreeSpaceThisCycle() else { return false }
        if Cache.freeCache(protecting: WallpaperStatusMonitor.nowPlayingVideoIds()) > 0 {
            PrefsCache.lastRotationRun = Date()
        }
        freedThisCycle = true
        return true
    }

    private func onDownloadBatchComplete() {
        debugLog("DownloadCoordinator: batch complete, regenerating all playlists")
        PlaylistManager.shared.regenerateAll()
        NotificationCenter.default.post(name: Self.downloadDidCompleteNotification, object: nil)
    }

    /// Bounded retry on MD5 verification failure. Re-queues the same
    /// video up to `md5MaxRetries` times before giving up; the next
    /// attempt downloads at the user's currently-effective format
    /// (which is what the verifier checks against), so a manifest
    /// update mid-flight that fixes the published checksum will let
    /// the next retry succeed.
    private func handleMD5Mismatch(videoId: String) {
        let used = (md5RetryCount[videoId] ?? 0) + 1
        md5RetryCount[videoId] = used

        guard used <= Self.md5MaxRetries else {
            errorLog("DownloadCoordinator: MD5 retry budget exhausted for \(videoId) — giving up")
            md5RetryCount[videoId] = nil
            recordFailure(videoId, backoff: CriticalDownloadRule.brokenFileBackoff)
            return
        }

        guard let video = VideoList.instance.videos.first(where: { $0.id == videoId }) else {
            errorLog("DownloadCoordinator: cannot re-queue \(videoId) — not in catalog")
            md5RetryCount[videoId] = nil
            return
        }

        debugLog("DownloadCoordinator: MD5 retry \(used)/\(Self.md5MaxRetries) for \(videoId)")
        let manager = VideoManager.sharedInstance
        manager.queueDownload(video, automatic: manager.wasQueuedAutomatically(id: videoId))
    }

    /// Bounded retry on stale-URL failure (e.g. GitHub's 618/jwt:expired).
    /// `VideoDownload` already cleared the resume blob, so the next
    /// `startDownload()` falls back to `video.url` fresh — for redirector
    /// URLs (github.com/.../releases/download/...) that produces a new
    /// signed redirect with a fresh JWT.
    private func handleStaleURL(videoId: String) {
        let used = (staleURLRetryCount[videoId] ?? 0) + 1
        staleURLRetryCount[videoId] = used

        guard used <= Self.staleURLMaxRetries else {
            errorLog("DownloadCoordinator: stale-URL retry budget exhausted for \(videoId) — giving up")
            staleURLRetryCount[videoId] = nil
            recordFailure(videoId, backoff: CriticalDownloadRule.brokenFileBackoff)
            return
        }

        guard let video = VideoList.instance.videos.first(where: { $0.id == videoId }) else {
            errorLog("DownloadCoordinator: cannot re-queue \(videoId) — not in catalog")
            staleURLRetryCount[videoId] = nil
            return
        }

        debugLog("DownloadCoordinator: stale-URL retry \(used)/\(Self.staleURLMaxRetries) for \(videoId)")
        let manager = VideoManager.sharedInstance
        manager.queueDownload(video, automatic: manager.wasQueuedAutomatically(id: videoId))
    }
}

// MARK: - Critical download rule

extension DownloadCoordinator {
    /// Pass over `videoId` in critical picks for `backoff`.
    fileprivate func recordFailure(_ videoId: String, backoff: TimeInterval) {
        let until = Date().addingTimeInterval(backoff)
        workQueue.async { [weak self] in self?.criticalFailures[videoId] = until }
    }
}

/// How long a failed download keeps a video out of the critical pick.
/// Pure, unit tested. (From the Magic Window Air fork, 2026-11.)
enum CriticalDownloadRule {
    /// A video whose file is broken (missing on the server, retries used
    /// up): a broken file then costs at most a few forced evictions a day.
    static let brokenFileBackoff: TimeInterval = 6 * 3600

    /// A failure that may clear up on its own (a dropped connection, a
    /// server error).
    static let transientBackoff: TimeInterval = 30 * 60

    /// How long to pass over a video whose download failed with `error`,
    /// or nil to not hold it against the video: a cancellation (nil error,
    /// or a rendition change that discards the file) or a failure that
    /// `DownloadCoordinator` retries itself, which records its own failure
    /// once the retries are used up.
    static func failureBackoff(error: String?) -> TimeInterval? {
        guard let error else { return nil }
        switch error {
        case VideoDownload.md5MismatchErrorMessage, VideoDownload.staleURLErrorMessage,
             VideoDownload.renditionChangedErrorMessage:
            return nil
        default:
            if error.hasPrefix(VideoDownload.httpErrorMessagePrefix),
               let status = Int(error.dropFirst(VideoDownload.httpErrorMessagePrefix.count)),
               (400..<500).contains(status), status != 408, status != 429 {
                return brokenFileBackoff
            }
            return transientBackoff
        }
    }

    /// Videos still passed over at `now`; `failures` holds when each may
    /// be picked again.
    static func recentFailures(_ failures: [String: Date], now: Date) -> Set<String> {
        Set(failures.filter { $0.value > now }.keys)
    }

    // MARK: Selections on screen with nothing downloaded
    //
    // Judged over the union of every selection, a screen whose new
    // collection had nothing downloaded got no critical download whenever
    // another selection had videos; and after the full 3 s wait a screen
    // saver started meanwhile opened on the old selection.

    typealias Filter = (mode: NewShouldPlay, filterStrings: [String])

    /// One matching video of a selection.
    struct Candidate: Equatable {
        let id: String
        let downloaded: Bool
    }

    /// Playlist scopes that count: the shared one (nil) and each attached
    /// screen. Stored playlists of disconnected displays don't.
    static func scopes(attachedScreens: [String]) -> [String?] {
        [nil] + attachedScreens.map { Optional($0) }
    }

    /// Filters of the scopes that count. A scope with no filter of its own
    /// (an active user playlist) adds nothing; with none at all (first
    /// launch, no playlist yet) the global prefs count.
    static func onScreenFilters(
        attachedScreens: [String],
        filterInfo: (String?) -> Filter?,
        fallback: Filter
    ) -> [Filter] {
        let filters = scopes(attachedScreens: attachedScreens).compactMap(filterInfo)
        return filters.isEmpty ? [fallback] : filters
    }

    /// The usual wait folds a run of quick picks into one pass. A starved
    /// selection gets the short wait: not zero, because a pass the next
    /// click can't cancel downloads, and with a full cache evicts, for
    /// every collection the user passes through.
    static func delay(selections: [[Candidate]], debounce: TimeInterval, urgent: TimeInterval) -> TimeInterval {
        selections.contains(where: isStarved) ? urgent : debounce
    }

    /// One video to fetch for each starved selection, each judged on its
    /// own. Starved selections that share a video share its download.
    /// Videos in `avoiding` (failed recently) are passed over for the next
    /// one in the selection; with none left, no pick.
    static func criticalPicks(selections: [[Candidate]], avoiding: Set<String> = []) -> [String] {
        var picks: [String] = []
        for selection in selections where isStarved(selection) {
            guard !selection.contains(where: { picks.contains($0.id) }),
                  let pick = firstPick(selection.map(\.id), avoiding: avoiding) else { continue }
            picks.append(pick)
        }
        return picks
    }

    /// The first of `ids` that did not fail recently.
    static func firstPick(_ ids: [String], avoiding: Set<String>) -> String? {
        ids.first { !avoiding.contains($0) }
    }

    private static func isStarved(_ selection: [Candidate]) -> Bool {
        !selection.isEmpty && !selection.contains(where: \.downloaded)
    }
}

