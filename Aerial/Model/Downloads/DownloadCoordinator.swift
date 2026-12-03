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

    /// Debounce interval for selection changes (seconds)
    private let debounceInterval: TimeInterval = 3.0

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
    /// Starts a debounce timer; after 3s of inactivity, evaluates downloads.
    func selectionDidChange() {
        workQueue.async { [weak self] in
            guard let self = self else { return }

            // Cancel previous debounce
            self.debounceTimer?.cancel()

            let work = DispatchWorkItem { [weak self] in
                self?.evaluateAndDownload()
            }
            self.debounceTimer = work
            self.workQueue.asyncAfter(deadline: .now() + self.debounceInterval, execute: work)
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
        Cache.freeCache(protecting: WallpaperStatusMonitor.nowPlayingVideoIds())
        PrefsCache.lastRotationRun = Date()
        evaluateAndDownload()                  // Queues replacements into freed space
    }

    private func cadenceElapsedSinceLastRotation() -> Bool {
        let last = PrefsCache.lastRotationRun ?? .distantPast
        let elapsed = Date().timeIntervalSince(last)
        switch PrefsCache.cachePeriodicity {
        case .daily:   return elapsed >= 24 * 3600
        case .weekly:  return elapsed >= 7 * 24 * 3600
        case .monthly: return elapsed >= 30 * 24 * 3600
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
        let playlistIds = PlaylistManager.shared.activeUserPlaylistVideoIds()
        let missingFromPlaylists = VideoList.instance.videos.filter {
            playlistIds.contains($0.id) && !$0.isAvailableOffline
        }
        if downloadUserPlaylistEntries(missingFromPlaylists) > 0 {
            debugLog("DownloadCoordinator: user playlist downloads queued — skipping \(priority) downloads this cycle")
        } else {
            switch priority {
            case .critical:
                downloadCritical(uncached: uncached)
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
    /// all, whatever the Replace cadence says — the user picked these
    /// videos by hand. Returns the number queued.
    ///
    /// On a full cache each cacheable download is paid for by one eviction
    /// (cadence-gated rotation first, then the critical path's single
    /// force-evict), so a playlist-sized batch can't push the cache over
    /// its limit. Evictors never pick playlist videos, so this can't eat
    /// the playlist it is restoring.
    private func downloadUserPlaylistEntries(_ missing: [AerialVideo]) -> Int {
        var queued = 0
        var cacheIsTight = false
        var queuedCacheable = 0
        for video in missing {
            if video.source.isCachable {
                if !Cache.hasSomeFreeSpace() {
                    cacheIsTight = true
                    ensureSpaceOnce()
                }
                // Downloads queued so far haven't landed on disk yet, so on
                // a tight cache the size check alone would wave them all in.
                if cacheIsTight, !Cache.hasSomeFreeSpace() || queuedCacheable > 0 {
                    forceEvictOneForCritical()
                }
                guard Cache.hasSomeFreeSpace() else {
                    debugLog("DownloadCoordinator: no room for user playlist video \(video.secondaryName)")
                    continue
                }
                queuedCacheable += 1
            }
            debugLog("DownloadCoordinator: user playlist download \(video.secondaryName)")
            VideoManager.sharedInstance.queueDownload(video)
            queued += 1
        }
        return queued
    }

    /// Critical: download smallest video immediately for fastest first playback.
    private func downloadCritical(uncached: [AerialVideo]) {
        guard let smallest = uncached.first else { return }

        // Only gate the global-cache space for cacheable downloads.
        // Non-cacheable sources write to their own folder (default
        // Sources root, or `<cache location>/Expansions` beside the
        // cache), which `Cache.size()` never counts (shallow, cache folder
        // only) — applying the gate here would (incorrectly) block
        // non-cacheable Expansion downloads when the global cache
        // happens to be full and nothing's evictable.
        if smallest.source.isCachable {
            ensureSpaceOnce()

            // If the cadence-aware eviction didn't free anything (e.g. Replace =
            // Never, or nothing is outdated yet), force one eviction anyway. The
            // user just picked a filter with zero cached matches — having nothing
            // to play is worse than breaking the "don't rotate on a schedule"
            // promise for a single video.
            if !Cache.hasSomeFreeSpace() {
                forceEvictOneForCritical()
            }

            guard Cache.hasSomeFreeSpace() else {
                debugLog("DownloadCoordinator: critical mode but couldn't make space")
                return
            }
        }

        debugLog("DownloadCoordinator: critical download \(smallest.secondaryName)")
        VideoManager.sharedInstance.queueDownload(smallest)
    }

    /// Evict the single oldest cached video that's safe to remove (not a
    /// favorite, not in a user playlist, not hidden, from a cacheable
    /// source). Only called when the cadence-gated `freeCache()` declined
    /// to free anything but a download can't wait: the critical path (the
    /// user needs at least one playable video) and missing user playlist
    /// entries.
    private func forceEvictOneForCritical() {
        // Same oldest-first order as every other evictor; additionally
        // skips hidden videos (they're the rotation's own first tier) and
        // whatever is on screen right now.
        let hidden = Set(PrefsVideos.hidden)
        let protected = WallpaperStatusMonitor.nowPlayingVideoIds()
        guard let video = Cache.evictionCandidates(olderThan: nil)
                .first(where: { !hidden.contains($0.id) && !protected.contains($0.id) }),
              let path = VideoCache.cachePath(forVideo: video)
        else { return }
        do {
            try FileManager.default.removeItem(atPath: path)
            debugLog("DownloadCoordinator: force-evicted \(video.secondaryName) to make room for a required download")
        } catch {
            errorLog("DownloadCoordinator: force-evict failed for \(video.secondaryName): \(error.localizedDescription)")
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
                    guard Cache.hasSomeFreeSpace() else { continue }
                }
                debugLog("DownloadCoordinator: coverage download \(video.secondaryName) for \(location)")
                VideoManager.sharedInstance.queueDownload(video)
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
                guard Cache.hasSomeFreeSpace() else { continue }
            }
            debugLog("DownloadCoordinator: variety download \(video.secondaryName)")
            VideoManager.sharedInstance.queueDownload(video)
            queued += 1
        }
    }

    // MARK: - Helpers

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
    private func ensureSpaceOnce() {
        guard !freedThisCycle else { return }
        guard !Cache.hasSomeFreeSpace() else { return }
        guard canFreeSpaceThisCycle() else { return }
        Cache.freeCache(protecting: WallpaperStatusMonitor.nowPlayingVideoIds())
        PrefsCache.lastRotationRun = Date()
        freedThisCycle = true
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
            return
        }

        guard let video = VideoList.instance.videos.first(where: { $0.id == videoId }) else {
            errorLog("DownloadCoordinator: cannot re-queue \(videoId) — not in catalog")
            md5RetryCount[videoId] = nil
            return
        }

        debugLog("DownloadCoordinator: MD5 retry \(used)/\(Self.md5MaxRetries) for \(videoId)")
        VideoManager.sharedInstance.queueDownload(video)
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
            return
        }

        guard let video = VideoList.instance.videos.first(where: { $0.id == videoId }) else {
            errorLog("DownloadCoordinator: cannot re-queue \(videoId) — not in catalog")
            staleURLRetryCount[videoId] = nil
            return
        }

        debugLog("DownloadCoordinator: stale-URL retry \(used)/\(Self.staleURLMaxRetries) for \(videoId)")
        VideoManager.sharedInstance.queueDownload(video)
    }
}
