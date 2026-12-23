//
//  ExtensionVideoLoader.swift
//  Aerial
//
//  Video loader that delegates to the full VideoList/Source subsystem.
//  Reads cached manifests from disk (read-only — no downloads).
//  When a persisted playlist exists (written by Companion), uses it
//  for deterministic playback order with resume support.
//

import Foundation
import AVFoundation

/// Video loader that uses the full playlist/source subsystem
/// to select videos respecting user preferences (rotation, favorites,
/// hidden videos, format, day/night filtering).
class ExtensionVideoLoader {

    static let shared = ExtensionVideoLoader()

    /// The underlying VideoList instance
    private var videoList: VideoList {
        return VideoList.instance
    }

    /// Guards ALL the mutable playlist state below. The wallpaper
    /// extension calls this singleton from EACH renderer's own serial
    /// queue (one per display) at video boundaries — concurrent
    /// `setPlaylist`/`loadPlaylistIfNeeded` corrupted the
    /// `screenPlaylists` dictionary and aborted the process (SIGABRT in
    /// Dictionary.setValue, 2026-07-26 .ips; the agent then never
    /// re-acquired → black desktop). Critical sections stay tiny and
    /// NEVER span callouts — `getNextVideo` must not hold this around
    /// `videoList.randomVideo`, whose override closures write the
    /// `pending*` side-channels below (non-reentrant lock).
    private let stateLock = NSLock()

    /// Loaded playlist state from disk (lazy, loaded once per activation).
    /// Guarded by `stateLock`.
    private var playlistState: PlaylistState?
    private var playlistLoaded = false

    /// True on first video request after activation; plays currentIndex (resume).
    /// After the first video, set to false so subsequent calls advance.
    /// Guarded by `stateLock`.
    private var isFirstVideoThisActivation = true

    /// One-shot self-heal guard for `tryPersistedPlaylist`: when no entry
    /// resolves against the in-memory catalog we refresh it from disk and
    /// retry ONCE per playlist load (reset in `resetPlaylistCache`).
    /// Guarded by `stateLock`.
    private var catalogRefreshAttempted = false

    /// Last presenting asset that failed to resolve to a playlist index,
    /// per scope — the "progress not flushed" line logs once per asset,
    /// not on every 30 s flush (fallback videos can play for a while).
    private var lastUnresolvedProgressPath: [String: String] = [:]

    /// Resume-after-teardown, per scope key (`screenUUID ?? "shared"`).
    /// The handler tears a renderer down after its idle grace (nobody
    /// subscribed for 120 s) and the next acquire builds a fresh one,
    /// whose first pop used to take the NEXT entry — so a saver
    /// restarted 2–5 min after the last one changed video, while a
    /// restart under 2 min continued the old one and a restart after the
    /// process reclaim resumed it from the sidecar (2026-09-21). The
    /// teardown hook records the presenting entry + held position; the
    /// next pop for that scope rewinds the cursor to it and resumes
    /// there. One-shot. Guarded by `stateLock`.
    /// Kept by VIDEO, not by index: a reload between the teardown and the
    /// next pop can put another video at that index.
    private var pendingTeardownResume: [String: (videoId: String, timestamp: Double?)] = [:]

    /// Bumped by every `resetPlaylistCache()`. A pop takes a value copy of
    /// its playlist, works outside the lock and writes the copy back: one
    /// that started before a reload would put the OLD playlist over the
    /// reloaded state. Such a copy is dropped. Guarded by `stateLock`.
    private var loadGeneration: UInt64 = 0

    /// Serialises the progress sidecar's read-change-write: flushes for two
    /// displays (or a flush and a picture save's position) overwrote each
    /// other's scope. Never taken with `stateLock` held.
    private let sidecarLock = NSLock()

    /// Per scope: whether its renderer goes on after a playlist reload, the
    /// video last handed out to it, and a jump, cut or Previous whose own
    /// pop is still to come (`PlaylistReloadContinuity`). Guarded by
    /// `stateLock`.
    private var continuity = PlaylistReloadContinuity()

    /// Saver-launch advance, per scope key ("Don't resume video at launch").
    /// Armed by the extension right before an acquire's FIRST pop; that pop
    /// advances instead of resuming — sidecar position and teardown record
    /// both dropped. Consumed on ENTRY to the next `getNextVideo` for the
    /// scope, whatever it returns, so it can never leak into the renderer's
    /// pre-pop or a later pop. Survives `resetPlaylistCache()`. Guarded by
    /// `stateLock`.
    private var pendingLaunchAdvance: Set<String> = []

    /// Resume timestamp set by PlaylistManager's override closure (Companion only).
    /// Used as a side-channel since the override returns (AerialVideo?, Bool) without timestamp.
    var pendingResumeTimestamp: Double? {
        get { stateLock.withLock { _pendingResumeTimestamp } }
        set { stateLock.withLock { _pendingResumeTimestamp = newValue } }
    }
    private var _pendingResumeTimestamp: Double?

    /// Per-video play-duration override set by PlaylistManager's override closure
    /// (Companion only). Side-channel mirroring `pendingResumeTimestamp`: the override
    /// returns (AerialVideo?, Bool) and can't carry the popped entry's playDuration.
    var pendingPlayDuration: Double? {
        get { stateLock.withLock { _pendingPlayDuration } }
        set { stateLock.withLock { _pendingPlayDuration = newValue } }
    }
    private var _pendingPlayDuration: Double?

    private init() {
        // Explicitly trigger video list loading after VideoList.instance is initialized.
        // Cannot happen during VideoList.init() due to dispatch_once re-entrancy
        // from SourceInfo.findDuplicate accessing VideoList.instance.
        videoList.reloadSources()
        let cachedCount = videoList.videos.filter { $0.isAvailableOffline }.count
        debugLog("ExtensionVideoLoader: Initialized with \(videoList.videos.count) videos (\(cachedCount) cached)")
    }

    // MARK: - Video Selection

    /// Result of a next-video selection. Carries the per-pop metadata that can't
    /// ride the `nextVideoOverride` closure return (which is only (AerialVideo?, Bool)):
    /// the resume timestamp and the entry's optional play-duration override.
    struct LoaderResult {
        let video: AerialVideo?
        let shouldLoop: Bool
        let resumeTimestamp: Double?
        let playDuration: Double?
    }

    /// Get the next video to play, respecting persisted playlist if available.
    /// resumeTimestamp is non-nil only on first video resume; playDuration is the
    /// popped entry's optional per-video play-duration override (nil otherwise).
    ///
    /// `forJump`: this is a jump's (or a playlist cut's) own pop, the only
    /// one that may use the scope's waiting jump entry or end its waiting
    /// cut. `presentingLocalPath`: the asset on screen, to see a waiting
    /// cut overtaken.
    func getNextVideo(isVertical: Bool, screenUUID: String? = nil, forJump: Bool = false,
                      presentingLocalPath: String? = nil) -> LoaderResult {
        // A saver-launch advance request is consumed by this call whatever
        // it returns, so it can never leak into the renderer's pre-pop.
        let advanceRequested = stateLock.withLock { pendingLaunchAdvance.remove(screenUUID ?? "shared") != nil }
        // In Companion mode (override installed), PlaylistManager is the single source of truth.
        // Skip tryPersistedPlaylist() so we go through videoList.randomVideo() → the override.
        if videoList.nextVideoOverride != nil {
            pendingResumeTimestamp = nil
            pendingPlayDuration = nil
            let (video, loop) = videoList.randomVideo(excluding: [], isVertical: isVertical, screenUUID: screenUUID)
            let timestamp = pendingResumeTimestamp
            let playDuration = pendingPlayDuration
            pendingResumeTimestamp = nil
            pendingPlayDuration = nil
            return LoaderResult(video: video, shouldLoop: loop, resumeTimestamp: timestamp, playDuration: playDuration)
        }

        // Extension mode: use persisted playlist directly from disk
        if let pop = tryPersistedPlaylist(screenUUID: screenUUID, advanceRequested: advanceRequested,
                                          forJump: forJump, presentingLocalPath: presentingLocalPath) {
            debugLog("ExtensionVideoLoader: Using persisted playlist → \(pop.video.secondaryName), shouldLoop=\(pop.shouldLoop), resumeAt=\(pop.resumeTimestamp.map { String(format: "%.1fs", $0) } ?? "nil"), playFor=\(pop.playDuration.map { String(format: "%.0fs", $0) } ?? "nil")")
            return LoaderResult(video: pop.video, shouldLoop: pop.shouldLoop, resumeTimestamp: pop.resumeTimestamp, playDuration: pop.playDuration)
        }

        debugLog("ExtensionVideoLoader: No persisted playlist, falling back to VideoList")
        let (video, loop) = videoList.randomVideo(excluding: [], isVertical: isVertical)
        return LoaderResult(video: video, shouldLoop: loop, resumeTimestamp: nil, playDuration: nil)
    }

    /// "Don't resume video at launch" (saver-only installs): the next pop
    /// for this scope advances instead of resuming — see
    /// `pendingLaunchAdvance`. The extension arms it right before an
    /// acquire's first pop; the renderer's pre-pop that follows is an
    /// ordinary advance.
    func requestAdvanceOnNextPop(screenUUID: String?) {
        let scopeKey = screenUUID ?? "shared"
        stateLock.withLock { _ = pendingLaunchAdvance.insert(scopeKey) }
        debugLog("ExtensionVideoLoader: launch advance armed (scope=\(scopeKey.prefix(8)))")
    }

    /// Get the local file path for a video
    func localPathFor(video: AerialVideo) -> String {
        return videoList.localPathFor(video: video)
    }

    /// filename → (name, id) lookup cache. The status reporter resolves
    /// the same asset path on every write, and each miss is a LINEAR
    /// scan of the whole catalog building a cache path per video —
    /// that scan showed up as a per-flush CPU burst in the 2026-07-24
    /// profile. Negative results are cached too; the cache clears when
    /// the catalog count changes (list reloads are rare). Lock-guarded:
    /// callers arrive from several queues.
    private let pathInfoLock = NSLock()
    private var pathInfoCacheCount = -1
    private var pathInfoCache: [String: (name: String?, id: String?)] = [:]

    /// Name + id of the video whose cache file lives at `localPath`,
    /// resolved together (one catalog scan per NEW path, cached after).
    /// Name feeds the dashboard's now-playing line; id lets Companion
    /// sync each display's playlist position to what's rendering.
    func videoInfo(forLocalPath localPath: String) -> (name: String?, id: String?) {
        let filename = (localPath as NSString).lastPathComponent
        let videoCount = videoList.videos.count

        pathInfoLock.lock()
        if pathInfoCacheCount != videoCount {
            pathInfoCacheCount = videoCount
            pathInfoCache.removeAll()
        } else if let cached = pathInfoCache[filename] {
            pathInfoLock.unlock()
            return cached
        }
        pathInfoLock.unlock()

        var result: (name: String?, id: String?) = (nil, nil)
        for video in videoList.videos {
            if (videoList.localPathFor(video: video) as NSString).lastPathComponent == filename {
                result = (video.secondaryName, video.id)
                break
            }
        }

        pathInfoLock.lock()
        pathInfoCache[filename] = result
        pathInfoLock.unlock()
        return result
    }

    /// Display name of the video whose cache file lives at `localPath`,
    /// or nil if it doesn't map to a known video.
    func videoName(forLocalPath localPath: String) -> String? {
        videoInfo(forLocalPath: localPath).name
    }

    /// Video id of the video whose cache file lives at `localPath`, or
    /// nil.
    func videoId(forLocalPath localPath: String) -> String? {
        videoInfo(forLocalPath: localPath).id
    }

    /// Verdict on whether the video at `localPath` survives the persisted
    /// playlist for a screen. The wallpaper extension uses this when a
    /// playlist-changed signal arrives.
    ///
    /// - `survives`: still listed — no reason to cut it.
    /// - `removed`: the playlist loaded, is non-empty and resolvable, but
    ///   no longer lists this video — a legitimate cut.
    /// - `unavailable`: no playlist, an empty playlist, or none of its
    ///   entries resolve to known videos. That's no EVIDENCE the current
    ///   video was removed, so don't cut. (A former bool version conflated
    ///   this with `removed`, which turned a transient empty regeneration
    ///   mid-Companion-reload into a visible cut on paused wallpapers.)
    ///
    /// Call after `resetPlaylistCache()` so the comparison sees the
    /// fresh on-disk playlist.
    enum PlaylistVerdict {
        case survives
        case removed
        case unavailable
    }

    func playlistVerdict(forLocalPath localPath: String, screenUUID: String?) -> PlaylistVerdict {
        loadPlaylistIfNeeded()
        guard let playlist = resolvePlaylist(screenUUID), !playlist.entries.isEmpty else {
            return .unavailable
        }
        let filename = (localPath as NSString).lastPathComponent
        var resolvedAny = false
        for entry in playlist.entries {
            guard let video = videoList.videos.first(where: { $0.id == entry.videoId }) else { continue }
            resolvedAny = true
            if (videoList.localPathFor(video: video) as NSString).lastPathComponent == filename {
                return .survives
            }
        }
        return resolvedAny ? .removed : .unavailable
    }

    /// Verdict on whether the video at `localPath` fits the CURRENT
    /// time-slice rule (`TimeManagement.videoMatchesCurrentTime`). The
    /// wallpaper extension uses it when the rule changes underneath a
    /// running renderer — a time-settings bump from Companion, or a
    /// system appearance flip while the rule depends on Dark Mode.
    ///
    /// - `matches`: fits (or no restriction is active) — keep it.
    /// - `mismatch`: a restriction is active and this video is in another
    ///   slice — a legitimate cut.
    /// - `unknown`: the path doesn't resolve to a catalogued video (a
    ///   live feed, a transient fallback). No evidence, so never cut on
    ///   it — same stance as `PlaylistVerdict.unavailable`.
    enum TimeRuleVerdict {
        case matches
        case mismatch
        case unknown
    }

    /// `screenUUID`: the renderer's playlist scope (nil = shared). A video
    /// in another slice is a `mismatch` only when that playlist has a
    /// better fit to cut to: with none, the pop falls back to the adjacent
    /// slice and then to any video, and the cut would trade one off-slice
    /// video for another at every slice change.
    func timeRuleVerdict(forLocalPath localPath: String, screenUUID: String?) -> (verdict: TimeRuleVerdict, video: AerialVideo?) {
        guard let videoId = videoId(forLocalPath: localPath),
              let video = videoList.videos.first(where: { $0.id == videoId }) else {
            return (.unknown, nil)
        }
        loadPlaylistIfNeeded()
        return (fitsTimeRuleAsWellAsPlaylistAllows(video, screenUUID: screenUUID) ? .matches : .mismatch, video)
    }

    /// Whether `video` fits the time-of-day rule as well as anything
    /// downloaded in the scope's playlist does: the rule's own test is
    /// strict, but the pop falls back to the adjacent slice and then to
    /// any video when nothing fits.
    private func fitsTimeRuleAsWellAsPlaylistAllows(_ video: AerialVideo, screenUUID: String?) -> Bool {
        if TimeManagement.videoMatchesCurrentTime(video) { return true }
        guard let playlist = resolvePlaylist(screenUUID) else { return true }
        let catalog = Dictionary(videoList.videos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let playable = playlist.entries.compactMap { catalog[$0.videoId] }.filter { $0.isAvailableOffline }
        return PlaylistPopRule.pickFitsTimeRule(
            strict: false,
            fallback: TimeManagement.videoMatchesCurrentTimeWithFallback(video),
            anyStrict: playable.contains { TimeManagement.videoMatchesCurrentTime($0) },
            anyFallback: playable.contains { TimeManagement.videoMatchesCurrentTimeWithFallback($0) })
    }

    /// Cycle mode of the persisted playlist for a screen (shared playlist
    /// when nil). Drives the renderer's repeat-one flag.
    func cycleMode(for screenUUID: String?) -> PlaylistCycleMode {
        loadPlaylistIfNeeded()
        return resolvePlaylist(screenUUID)?.cycleMode ?? .loop
    }

    // MARK: - Persisted Playlist

    private func tryPersistedPlaylist(screenUUID: String?, advanceRequested: Bool = false, forJump: Bool = false,
                                      presentingLocalPath: String? = nil) -> (video: AerialVideo, shouldLoop: Bool, resumeTimestamp: Double?, playDuration: Double?)? {
        loadPlaylistIfNeeded()
        let loadedAt = stateLock.withLock { loadGeneration }

        guard var playlist = resolvePlaylist(screenUUID) else { return nil }

        // User playlists (filterMode == -1): load fresh entries from Playlists/<uuid>.json
        if playlist.filterMode == -1,
           let sentinel = playlist.filterStrings.first,
           sentinel.hasPrefix("userPlaylist:"),
           let uuid = UUID(uuidString: String(sentinel.dropFirst("userPlaylist:".count))) {
            // Reload entries from the user playlist file on disk
            let fileURL = UserPlaylistIndex.playlistURL(for: uuid)
            if let data = try? Data(contentsOf: fileURL),
               let manifest = try? JSONDecoder().decode(UserPlaylistManifest.self, from: data) {
                playlist.entries = manifest.entries
                debugLog("ExtensionVideoLoader: Loaded user playlist \"\(manifest.name)\" with \(manifest.entries.count) entries")
            } else {
                debugLog("ExtensionVideoLoader: Failed to load user playlist file for \(uuid)")
                return nil
            }
        } else {
            // For shared playlists (cloned/mirrored/spanned mode), validate that
            // the stored filter matches current settings to catch stale playlists
            let isSharedPlaylist = (screenUUID == nil) || !hasScreenPlaylist(screenUUID!)
            if isSharedPlaylist {
                let currentMode = PrefsVideos.newShouldPlay.rawValue
                let currentStrings = Set(PrefsVideos.newShouldPlayString)
                if playlist.filterMode != currentMode || Set(playlist.filterStrings) != currentStrings {
                    debugLog("ExtensionVideoLoader: Shared playlist filter mismatch (stored mode=\(playlist.filterMode) vs current=\(currentMode)), skipping")
                    return nil
                }
            }
        }

        // Capture resume timestamp before popNextVideo() clears it.
        // Snapshot the activation flag once (locked) — the pop below
        // runs outside the lock.
        let scopeKey = screenUUID ?? "shared"
        let teardownRecord = stateLock.withLock { pendingTeardownResume.removeValue(forKey: scopeKey) }
        // Found by video in the playlist as it is NOW (see the property).
        let teardownResume: (index: Int, timestamp: Double?)? = teardownRecord.flatMap { record in
            playlist.index(ofVideoId: record.videoId).map { (index: $0, timestamp: record.timestamp) }
        }
        // A record that is found holds whatever reset came between: this
        // pop is then not treated as "first", which would resume the disk's
        // cursor instead (and, with two displays, the shared flag otherwise
        // discarded the second display's record).
        let isFirstActivation = stateLock.withLock { isFirstVideoThisActivation } && teardownResume == nil
        // A cut waiting for its pop (the video on screen left the playlist)
        // resumes at the new playlist's current entry, by this scope's own
        // record: going by the shared first-pop flag, another display's pop
        // made it advance and skip that entry.
        //
        // The cut is over once the screen shows a video the playlist lists:
        // Next (or a saver start's advance) swapped to the buffered video
        // without a pop, and the cut's entry was then that same video,
        // handed out again while it played. The scope goes on from the
        // video last handed out instead. "Lists" is the verdict's own test
        // (`playlistVerdict`, by file), the one that made the cut.
        let cutIsWaiting = stateLock.withLock { continuity.awaitsCut(scope: scopeKey) }
        let screenIsListed = cutIsWaiting && (presentingLocalPath.map {
            playlistVerdict(forLocalPath: $0, screenUUID: screenUUID) == .survives
        } ?? false)
        let cutWaiting = stateLock.withLock { () -> Bool in
            guard continuity.awaitsCut(scope: scopeKey) else { return false }
            // Only against the playlists loaded now: a pop that copied its
            // playlist before a later reload would judge the screen against
            // the old list and call off the cut that reload has just made.
            if loadedAt == loadGeneration, screenIsListed {
                continuity.cutOvertaken(scope: scopeKey)
                return false
            }
            return true
        }
        // Looked at, not used up: a pop that finds nothing leaves the
        // scope continuing, and the pop that hands a video out ends it.
        let (continues, continueCursor, jumpTarget) = stateLock.withLock {
            (continuity.continues(scope: scopeKey), continuity.cursor(scope: scopeKey, in: playlist),
             // Only the jump's own pop: a routine pre-pop queued ahead of
             // it took the entry as the next video, and the jump advanced.
             forJump ? continuity.jumpTarget(scope: scopeKey, in: playlist) : nil)
        }
        let decision = PlaylistPopRule.decide(
            isFirstActivation: isFirstActivation,
            sidecarTimestamp: playlist.playbackTimestamp,
            teardownResume: teardownResume,
            advanceRequested: advanceRequested,
            continuesAfterReload: continues,
            // Where the video last handed out sits in the reloaded order.
            // Not listed any more: advance from the saved cursor.
            continueCursor: continues ? continueCursor : nil,
            // This scope's own jump, kept apart from the flag and the
            // cursor above: both are shared with, or reloaded by, whatever
            // the other displays do before this pop runs.
            jumpTarget: jumpTarget,
            cutWaiting: cutWaiting
        )
        if let cursor = decision.cursorOverride {
            // A renderer for this scope was torn down after its idle grace:
            // put the cursor back on the entry that was on screen (the
            // stored cursor is one ahead of it — the pre-pop).
            playlist.currentIndex = cursor
        }
        let isResume = decision.isResume
        let resumeTimestamp = decision.resumeTimestamp
        // The saved time is the entry's at the cursor. A pop that hands out
        // another video (the entry's file gone, or passed over by the time
        // rule) starts it from the top.
        let resumedEntry: String? = (isResume && !playlist.entries.isEmpty)
            ? playlist.entries[((playlist.currentIndex % playlist.entries.count) + playlist.entries.count) % playlist.entries.count].videoId
            : nil
        switch decision.path {
        case .cut:
            debugLog("ExtensionVideoLoader: cut → index \(playlist.currentIndex) (scope=\(scopeKey.prefix(8)))")
        case .jump:
            debugLog("ExtensionVideoLoader: jump → index \(playlist.currentIndex) (scope=\(scopeKey.prefix(8)))")
        case .reloadAdvance:
            debugLog("ExtensionVideoLoader: continuing after a playlist reload — advancing from index \(playlist.currentIndex) (scope=\(scopeKey.prefix(8)))")
        case .teardownResume:
            debugLog("ExtensionVideoLoader: resuming after renderer teardown → index \(playlist.currentIndex) at \(resumeTimestamp.map { String(format: "%.1fs", $0) } ?? "start") (scope=\(scopeKey.prefix(8)))")
        case .launchAdvance(let overrode):
            let what: String
            switch overrode {
            case .coldResume: what = "cold resume"
            case .teardownResume: what = "teardown resume"
            case .nothing: what = "plain advance"
            }
            debugLog("⏭ ExtensionVideoLoader: launch advance — popping next instead of \(what) (scope=\(scopeKey.prefix(8)), cursor=\(playlist.currentIndex))")
        case .coldResume, .advance:
            break
        }

        debugLog("ExtensionVideoLoader: Playlist has \(playlist.entries.count) entries, currentIndex=\(playlist.currentIndex), resume=\(isResume)")

        let resolveVideo: (String) -> AerialVideo? = { [self] id in
            videoList.videos.first(where: { $0.id == id && $0.isAvailableOffline })
        }
        let shouldPlay: (AerialVideo) -> Bool = { TimeManagement.videoMatchesCurrentTime($0) }
        let shouldPlayFallback: (AerialVideo) -> Bool = { TimeManagement.videoMatchesCurrentTimeWithFallback($0) }

        var popped = playlist.popNextVideo(
            isResume: isResume,
            resolveVideo: resolveVideo,
            shouldPlay: shouldPlay,
            shouldPlayFallback: shouldPlayFallback
        )

        // Self-heal (once per playlist load): nothing resolving usually
        // means the CATALOG is stale, not the playlist — SourceList/
        // VideoList are load-once in this process, so a source created
        // after launch (My Videos on first launch) or a file added to it
        // mid-session is invisible until a respawn. 2026-08-25 bundle: a
        // "My Videos" playlist fell back to random rotation videos for
        // two days for exactly this reason. Refresh from disk and retry
        // before giving up; the claim flag keeps this bounded. Runs
        // outside `stateLock` (the refresh is a callout).
        if popped == nil, !playlist.entries.isEmpty, claimCatalogRefreshAttempt() {
            debugLog("ExtensionVideoLoader: no playlist entry resolved — refreshing catalog from disk and retrying once")
            videoList.refreshCatalogFromDisk(reason: "playlist-resolve")
            popped = playlist.popNextVideo(
                isResume: isResume,
                resolveVideo: resolveVideo,
                shouldPlay: shouldPlay,
                shouldPlayFallback: shouldPlayFallback
            )
        }

        guard let pop = popped else {
            debugLog("ExtensionVideoLoader: No valid offline entries found in playlist, reshuffled")
            setPlaylist(playlist, for: screenUUID, loadedAt: loadedAt)
            return nil
        }

        // One locked step: the cursor, the first-pop flag and the scope's
        // marks belong together. Playlists reloaded during this pop: its
        // cursor is of the old order and is not written, and then the
        // reset's mark must stay too, or the next pop resumed or advanced
        // from the reloaded cursor and a video repeated.
        let written = stateLock.withLock { () -> Bool in
            guard loadedAt == loadGeneration else {
                continuity.handedOutAcrossReset(pop.video.id, scope: scopeKey, forJump: forJump)
                return false
            }
            isFirstVideoThisActivation = false
            continuity.handedOut(pop.video.id, scope: scopeKey, forJump: forJump)
            if let uuid = screenUUID {
                playlistState?.screenPlaylists[uuid] = playlist
            } else {
                playlistState?.sharedPlaylist = playlist
            }
            return true
        }
        // The popped entry is at playlist.currentIndex (popNextVideo set it). Read its
        // optional per-video play-duration override directly from the (freshly-loaded) entry.
        let playDuration = playlist.entries.indices.contains(playlist.currentIndex)
            ? playlist.entries[playlist.currentIndex].playDuration : nil
        debugLog("ExtensionVideoLoader: Selected \(pop.video.secondaryName) at index \(playlist.currentIndex)\(written ? "" : " — playlists were reloaded during the pop, cursor not written")")
        // No sidecar write here: this pop is usually the renderer's
        // PRE-pop for its pipelined next reader, so `currentIndex` is
        // one ahead of the screen. The progress flush (`updateProgress`)
        // records the video actually presenting.
        let timestamp = Self.resumeTimestamp(resumeTimestamp, savedFor: resumedEntry, handedOut: pop.video.id)
        if resumeTimestamp != nil, timestamp == nil {
            debugLog("ExtensionVideoLoader: the saved time was another video's — \(pop.video.secondaryName) starts from the top (scope=\(scopeKey.prefix(8)))")
        }
        return (video: pop.video, shouldLoop: pop.shouldLoop, resumeTimestamp: timestamp, playDuration: playDuration)
    }

    /// A saved time goes with the video it was saved for: a resume that
    /// hands out another video (the entry's file gone, or passed over by
    /// the time rule) used to get the first one's time.
    static func resumeTimestamp(_ saved: Double?, savedFor entry: String?, handedOut video: String) -> Double? {
        entry == video ? saved : nil
    }

    /// Locked value-copy read (PersistedPlaylist is a struct — callers
    /// mutate their copy and write it back via `setPlaylist`).
    private func resolvePlaylist(_ screenUUID: String?) -> PersistedPlaylist? {
        stateLock.lock(); defer { stateLock.unlock() }
        guard let state = playlistState else { return nil }
        if let uuid = screenUUID, let perScreen = state.screenPlaylists[uuid] {
            return perScreen
        }
        return state.sharedPlaylist
    }

    /// Locked write — this was the 2026-07-26 crash site (concurrent
    /// dictionary mutation from two renderer queues).
    ///
    /// `loadedAt`: the `loadGeneration` read before the copy was taken. A
    /// reset since then means the copy is of playlists no longer loaded:
    /// it is not written (see `loadGeneration`).
    private func setPlaylist(_ playlist: PersistedPlaylist, for screenUUID: String?, loadedAt: UInt64) {
        stateLock.lock(); defer { stateLock.unlock() }
        guard loadedAt == loadGeneration else {
            debugLog("ExtensionVideoLoader: playlists were reloaded during a pop — its copy is not written back (scope=\((screenUUID ?? "shared").prefix(8)))")
            return
        }
        if let uuid = screenUUID {
            playlistState?.screenPlaylists[uuid] = playlist
        } else {
            playlistState?.sharedPlaylist = playlist
        }
    }

    /// Whether a per-screen playlist exists for `uuid` (locked read).
    private func hasScreenPlaylist(_ uuid: String) -> Bool {
        stateLock.withLock { playlistState?.screenPlaylists[uuid] != nil }
    }

    private func loadPlaylistIfNeeded() {
        // Whole body under the lock: runs once per activation, and a
        // second queue arriving mid-load must wait for the loaded state
        // rather than race the decode. No re-entrant callouts inside
        // (mergeSidecarProgress is lock-held-only, see below).
        stateLock.lock(); defer { stateLock.unlock() }
        guard !playlistLoaded else { return }
        playlistLoaded = true

        let fileURL = PlaylistState.fileURL
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }

        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            playlistState = try decoder.decode(PlaylistState.self, from: data)
            debugLog("ExtensionVideoLoader: Loaded persisted playlist")
        } catch {
            debugLog("ExtensionVideoLoader: Failed to load playlist: \(error.localizedDescription)")
            playlistState = nil
            return
        }

        // Merge own sidecar for cross-activation resumption
        // (handles the case where extension activates multiple times
        // without the Companion restarting to consume the sidecar)
        mergeSidecarProgress()
    }

    /// Merge the progress sidecar into in-memory playlistState.
    /// This lets the extension resume from where it left off across activations.
    /// Called ONLY from `loadPlaylistIfNeeded` with `stateLock` held —
    /// do not lock here, and do not call from anywhere else.
    private func mergeSidecarProgress() {
        let fileURL = PlaylistProgressState.fileURL
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let progress = try? JSONDecoder().decode(PlaylistProgressState.self, from: data) else {
            return
        }

        // The one merge the app's PlaylistManager uses too: progress is
        // placed by the VIDEO it names (the index alone is only good in
        // the order it was taken from, and shuffle reshuffles in memory).
        playlistState?.merge(progress, note: { debugLog("ExtensionVideoLoader: \($0)") })

        debugLog("ExtensionVideoLoader: Merged sidecar progress")
    }

    /// A renderer for `screenUUID`'s scope is being torn down after its
    /// idle grace. Remember the entry on screen and its held position so
    /// the next pop for that scope resumes it (see `pendingTeardownResume`).
    /// Unresolvable assets (random fallback, not in this playlist) record
    /// nothing — the next pop advances as before.
    func noteRendererTornDown(presentingLocalPath: String, timestamp: Double?, screenUUID: String?) {
        let scopeKey = screenUUID ?? "shared"
        stateLock.withLock { continuity.rendererGone(scope: scopeKey) }
        // A reset leaves nothing loaded until the next pop (see `updateProgress`).
        loadPlaylistIfNeeded()
        guard let playlist = resolvePlaylist(screenUUID),
              let videoId = videoId(forLocalPath: presentingLocalPath),
              let index = playlist.index(ofVideoId: videoId) else {
            debugLog("ExtensionVideoLoader: teardown resume not recorded — presenting asset not in playlist (\(URL(fileURLWithPath: presentingLocalPath).lastPathComponent), scope=\(scopeKey.prefix(8)))")
            return
        }
        stateLock.withLock { pendingTeardownResume[scopeKey] = (videoId, timestamp) }
        debugLog("ExtensionVideoLoader: renderer torn down — next pop resumes index \(index) at \(timestamp.map { String(format: "%.1fs", $0) } ?? "start") (scope=\(scopeKey.prefix(8)))")
    }

    /// Update the progress sidecar with the video ON SCREEN and its
    /// playback position. Called from the periodic / video-change /
    /// invalidate flushes. `presentingLocalPath` is the renderer's
    /// current asset; its playlist index is resolved from there — NOT
    /// from `currentIndex`, which is the cursor and runs one entry ahead
    /// (the pre-popped next reader). Unresolvable (random fallback
    /// video, live feed, id not in this playlist) → no write, so the
    /// sidecar never carries a wrong index.
    func updateProgress(timestamp: Double?, presentingLocalPath: String, screenUUID: String?) {
        // A playlist reset (every playlist change, every jump) leaves
        // nothing loaded until the next pop: a screen saver that ended in
        // between saved no position at all. Load first.
        loadPlaylistIfNeeded()
        guard let playlist = resolvePlaylist(screenUUID) else { return }
        guard let videoId = videoId(forLocalPath: presentingLocalPath),
              let index = playlist.index(ofVideoId: videoId) else {
            let scopeKey = screenUUID ?? "shared"
            let firstTime = stateLock.withLock { () -> Bool in
                guard lastUnresolvedProgressPath[scopeKey] != presentingLocalPath else { return false }
                lastUnresolvedProgressPath[scopeKey] = presentingLocalPath
                return true
            }
            if firstTime {
                debugLog("ExtensionVideoLoader: progress not flushed — presenting asset not in playlist (\(URL(fileURLWithPath: presentingLocalPath).lastPathComponent), scope=\(scopeKey.prefix(8)))")
            }
            return
        }
        writeProgressSidecar(index: index, videoId: videoId, timestamp: timestamp, screenUUID: screenUUID)
    }

    /// Write the extension's position to the sidecar file. `index` is the
    /// entry ON SCREEN — never the cursor. Read back by
    /// `mergeSidecarProgress` on respawn (resume the same video at
    /// `timestamp`) and by the Companion's PlaylistManager (highlight /
    /// position sync).
    ///
    /// `videoId` travels with the index: the index is only good in the
    /// order it was taken from (see `PlaylistProgress.videoId`).
    private func writeProgressSidecar(index: Int, videoId: String, timestamp: Double? = nil, screenUUID: String?) {
        let progress = PlaylistProgress(
            currentIndex: index,
            playbackTimestamp: timestamp,
            updatedAt: Date(),
            videoId: videoId
        )
        sidecarLock.lock(); defer { sidecarLock.unlock() }

        // Read existing sidecar or create new
        var state: PlaylistProgressState
        let fileURL = PlaylistProgressState.fileURL

        if let data = try? Data(contentsOf: fileURL),
           let existing = try? JSONDecoder().decode(PlaylistProgressState.self, from: data) {
            state = existing
        } else {
            state = PlaylistProgressState(sharedProgress: nil, screenProgress: [:])
        }

        if let uuid = screenUUID {
            state.screenProgress[uuid] = progress
        } else {
            state.sharedProgress = progress
        }

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(state)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            debugLog("ExtensionVideoLoader: Failed to write progress sidecar: \(error.localizedDescription)")
        }
    }

    /// Update in-memory playlist position for immediate skip (called from Companion).
    /// `others`: the scopes of the other live renderers, which keep their
    /// videos across the reload this makes (see `resetPlaylistCache`).
    func seekPlaylist(to index: Int, screenUUID: String?, continuing others: [String?] = []) {
        // Force reload from disk to pick up any playlist changes (e.g. after download)
        resetPlaylistCache(continuing: others)
        loadPlaylistIfNeeded()
        let loadedAt = stateLock.withLock { loadGeneration }
        var target = index
        if var playlist = resolvePlaylist(screenUUID) {
            target = max(0, min(index, playlist.entries.count - 1))
            playlist.currentIndex = target
            setPlaylist(playlist, for: screenUUID, loadedAt: loadedAt)
        }
        stateLock.withLock {
            isFirstVideoThisActivation = true
            // An explicit jump lands on its entry, by this scope's own
            // record: nothing to continue, and no other display's pop can
            // take it.
            continuity.jumped(scope: screenUUID ?? "shared", to: target)
        }
    }

    /// Pop the previous video from the persisted playlist, scanning backward.
    /// Returns (video, shouldLoop), or nil if no playlist or no valid entry found.
    ///
    /// `presentingLocalPath`: the asset on screen. The cursor runs one entry
    /// AHEAD of the screen (the pre-popped next reader), so stepping back
    /// from the cursor returned the video on screen, and the renderer then
    /// showed its buffered NEXT: the first press of Previous went forward.
    /// The step back starts from the on-screen entry instead.
    func popPreviousFromPlaylist(screenUUID: String?, presentingLocalPath: String? = nil) -> (video: AerialVideo, shouldLoop: Bool, playDuration: Double?)? {
        // Companion mode: PlaylistManager owns the in-memory currentIndex
        // and persists it. Defer to its override so backward navigation
        // stays in sync with `nextVideoOverride`. Without this, the two
        // managers' currentIndex diverge whenever the user mixes
        // next / previous and we get "skipped two ahead" / "refuses to
        // skip" symptoms.
        if let override = videoList.previousVideoOverride {
            pendingPlayDuration = nil
            let (video, shouldLoop) = override(screenUUID)
            let playDuration = pendingPlayDuration
            pendingPlayDuration = nil
            if let video = video {
                return (video: video, shouldLoop: shouldLoop, playDuration: playDuration)
            }
            return nil
        }

        loadPlaylistIfNeeded()
        let loadedAt = stateLock.withLock { loadGeneration }
        let scopeKey = screenUUID ?? "shared"

        guard var playlist = resolvePlaylist(screenUUID) else { return nil }

        // User playlists: reload entries from disk (same as tryPersistedPlaylist)
        if playlist.filterMode == -1,
           let sentinel = playlist.filterStrings.first,
           sentinel.hasPrefix("userPlaylist:"),
           let uuid = UUID(uuidString: String(sentinel.dropFirst("userPlaylist:".count))) {
            let fileURL = UserPlaylistIndex.playlistURL(for: uuid)
            if let data = try? Data(contentsOf: fileURL),
               let manifest = try? JSONDecoder().decode(UserPlaylistManifest.self, from: data) {
                playlist.entries = manifest.entries
            } else {
                return nil
            }
        }

        // Step back from the entry ON SCREEN. Except on a second press
        // before the first has swapped in: the screen still shows the old
        // video, and stepping back from it again gave the same entry. The
        // cursor is already on the first press's entry.
        let steppingBack = stateLock.withLock { continuity.steppingBack(scope: scopeKey) }
        if let presentingLocalPath, let onScreen = videoId(forLocalPath: presentingLocalPath),
           steppingBack == nil || steppingBack == onScreen {
            playlist.currentIndex = playlist.cursorOnScreen(videoId: onScreen)
        }

        // No time-of-day filter for user-initiated backward navigation:
        // the user explicitly asked to go back, so just find the nearest
        // cached video in reverse playlist order.
        guard let pop = playlist.popPreviousVideo(
            resolveVideo: { [self] id in
                videoList.videos.first(where: { $0.id == id && $0.isAvailableOffline })
            }
        ) else {
            debugLog("ExtensionVideoLoader: No valid previous entry found in playlist")
            return nil
        }

        let playDuration = playlist.entries.indices.contains(playlist.currentIndex)
            ? playlist.entries[playlist.currentIndex].playDuration : nil
        debugLog("ExtensionVideoLoader: Previous → \(pop.video.secondaryName) at index \(playlist.currentIndex)")
        // One locked step, as for a forward pop. Previous is a pop: the
        // cursor is exactly on its entry, so the next one advances plainly
        // from it, whatever reload came before.
        stateLock.withLock {
            guard loadedAt == loadGeneration else {
                continuity.handedOutAcrossReset(pop.video.id, scope: scopeKey)
                return
            }
            isFirstVideoThisActivation = false
            continuity.steppedBack(to: pop.video.id, scope: scopeKey)
            if let uuid = screenUUID {
                playlistState?.screenPlaylists[uuid] = playlist
            } else {
                playlistState?.sharedPlaylist = playlist
            }
        }
        // Sidecar follows on the video-change flush once this entry is
        // presenting (see `updateProgress`).
        return (video: pop.video, shouldLoop: pop.shouldLoop, playDuration: playDuration)
    }

    /// Reset loaded state (call on each screensaver activation to pick up fresh playlist)
    ///
    /// `scopes`: every renderer playing now (nil = the shared playlist's).
    /// The reset reloads the playlists for ALL of them, whichever display
    /// the change was for, and makes each one's next pop a "first" pop.
    /// They are marked to continue under the same lock as the reset:
    /// marked afterwards, a pop that ran in between, and any display the
    /// change was not for, still resumed the saved entry and replayed a
    /// scene. A scope whose own cut or jump is waiting is left to it; a
    /// verdict that cuts a video takes its mark back
    /// (`cancelContinueAfterReload`).
    func resetPlaylistCache(continuing scopes: [String?] = []) {
        stateLock.lock(); defer { stateLock.unlock() }
        playlistLoaded = false
        playlistState = nil
        loadGeneration &+= 1
        isFirstVideoThisActivation = true
        catalogRefreshAttempted = false
        for scope in scopes { continuity.keepsVideoAcrossReset(scope: scope ?? "shared") }
    }

    // MARK: - Continuity across reloads, jumps and cuts

    /// The renderer for `screenUUID`'s scope keeps its video across the
    /// playlist reload that just happened (`playlistVerdict` said
    /// `.survives`): its next pop advances (see `PlaylistReloadContinuity`).
    func continueAfterReload(screenUUID: String?) {
        stateLock.withLock { continuity.keepsVideo(scope: screenUUID ?? "shared") }
    }

    /// Whether `screenUUID`'s scope is marked to go on at its next pop. For
    /// tests and diagnostics; pops read the mark themselves, under the lock.
    func continuesAfterReload(screenUUID: String?) -> Bool {
        stateLock.withLock { continuity.continues(scope: screenUUID ?? "shared") }
    }

    /// A renderer is about to be made for `screenUUID`'s scope and will pop
    /// its first video. Whatever the scope's last renderer was continuing
    /// is over: not every way a renderer goes reports a teardown (a re-key
    /// does not), and a mark left behind made the new renderer advance
    /// where it should resume the saved entry.
    func rendererWillBeCreated(screenUUID: String?) {
        stateLock.withLock { continuity.rendererGone(scope: screenUUID ?? "shared") }
    }

    /// Whether the last pop for `screenUUID`'s scope found its waiting cut
    /// overtaken (the screen already shows a listed video). Asked once,
    /// right after that pop, by the renderer's provider, which then drops
    /// the renderer's own deferred jump.
    func takeCutOvertaken(screenUUID: String?) -> Bool {
        stateLock.withLock { continuity.takeCutOvertaken(scope: screenUUID ?? "shared") }
    }

    /// The reload's verdict cut the video (`.removed`): the jump's pop
    /// resumes at the new playlist's current entry.
    func cancelContinueAfterReload(screenUUID: String?) {
        stateLock.withLock { continuity.cut(scope: screenUUID ?? "shared") }
    }

    /// Whether the scope has a jump or a cut whose own pop is still to come.
    func awaitsJumpOrCut(screenUUID: String?) -> Bool {
        stateLock.withLock { continuity.awaitsJumpOrCut(scope: screenUUID ?? "shared") }
    }

    /// The video last handed out for the scope was dropped unplayed (a
    /// stashed live entry cleared by a reload): go on from the one on screen.
    func handOutDropped(screenUUID: String?, presentingLocalPath: String?) {
        let onScreen = presentingLocalPath.flatMap { videoId(forLocalPath: $0) }
        stateLock.withLock { continuity.handOutDropped(scope: screenUUID ?? "shared", to: onScreen) }
    }

    /// Whether the scope's playlist, as loaded now, lists `videoId`.
    func lists(videoId: String, screenUUID: String?) -> Bool {
        loadPlaylistIfNeeded()
        return resolvePlaylist(screenUUID)?.index(ofVideoId: videoId) != nil
    }

    /// Whether a pick the renderer kept (`VideoRenderer.unplayedPick`) is
    /// still what a pop would give: the playlist lists it (no evidence that
    /// it was removed keeps it), it is on disk, and it fits the time-of-day
    /// rule as well as anything downloaded does. The rule's own test is
    /// strict, but the pop falls back to the adjacent slice and then to any
    /// video when nothing fits: judged strictly, such a pick was dropped at
    /// every rebuild and its entry skipped.
    func pickIsCurrent(forLocalPath localPath: String, screenUUID: String?) -> Bool {
        guard playlistVerdict(forLocalPath: localPath, screenUUID: screenUUID) != .removed else { return false }
        guard let id = videoId(forLocalPath: localPath),
              let video = videoList.videos.first(where: { $0.id == id }) else { return true }
        // A pop only gives a video that is on disk. A pick deleted during a
        // pause was prepared, failed to load, and the video on screen
        // played one more pass before a real pop.
        guard video.isAvailableOffline else { return false }
        return fitsTimeRuleAsWellAsPlaylistAllows(video, screenUUID: screenUUID)
    }

    /// Claims the single catalog-refresh retry for the current playlist
    /// load: true the first time, false until `resetPlaylistCache()`.
    private func claimCatalogRefreshAttempt() -> Bool {
        stateLock.withLock {
            if catalogRefreshAttempted { return false }
            catalogRefreshAttempted = true
            return true
        }
    }

    // MARK: - Status

    /// Whether any videos are cached locally for offline playback
    var hasCachedVideos: Bool {
        return videoList.videos.contains(where: { $0.isAvailableOffline })
    }

}

// MARK: - Going on after a playlist reload (pure)

/// Per scope key (`screenUUID ?? "shared"`): whether its renderer goes on
/// from where it is after a playlist reload, and the video it was last
/// handed. A reload makes the next pop a "first" one, which resumes the
/// saved entry; for a renderer still playing that brought back the scene
/// that had just played, one video later and part-way through (the same scene twice with
/// one other between; Magic Window Air fork, 2026-12-01). A value type so
/// the rules are tested without the loader's files.
struct PlaylistReloadContinuity {
    /// The video last handed out: with the renderer's pre-pop, the one
    /// queued to play next.
    private(set) var lastHandedOut: [String: String] = [:]
    /// Scopes whose next pop advances instead of resuming.
    private(set) var continuing: Set<String> = []
    /// Scopes jumped to an entry whose pop has not happened yet: the entry,
    /// when, and how many jump pops are still to come (two quick jumps on
    /// one display queue two; the first used the entry up and the second
    /// advanced past it). Those pops land on the entry, so nothing may mark
    /// the scope until then. The pop follows within moments; a jump that never pops
    /// (its renderer was not running) stops counting after `jumpWait`, or
    /// the scope could never be marked again.
    ///
    /// The entry is kept here, per scope, because the pop is asynchronous
    /// and what the loader otherwise goes by is shared: another display's
    /// pop in between cleared the one "first pop" flag and the jump played
    /// the entry after its target, and a second jump in the same control
    /// update reloaded every playlist and lost the first's cursor.
    private(set) var awaitingJump: [String: (at: Date, index: Int, pops: Int)] = [:]
    static let jumpWait: TimeInterval = 10
    /// Scopes whose video a reload cut, the cut's pop still to come: at
    /// once, after its short grace, or when a paused wallpaper resumes,
    /// which can be hours. That pop resumes at the new playlist's current
    /// entry. Only a later reload that keeps the video ends the wait.
    private(set) var awaitingCut: Set<String> = []

    /// The video Previous handed out that a pop has not followed yet: the
    /// screen may still show the one before it.
    private(set) var steppedBackTo: [String: String] = [:]

    func steppingBack(scope: String) -> String? { steppedBackTo[scope] }

    /// A pop handed `videoId` out, but the playlists were reset while it
    /// ran, so its cursor was not kept. The scope is playing across that
    /// reset: its mark stays (and is set after a jump's own pop), so the
    /// next pop goes on from this video in the reloaded order.
    mutating func handedOutAcrossReset(_ videoId: String, scope: String, forJump: Bool = false, now: Date = Date()) {
        lastHandedOut[scope] = videoId
        steppedBackTo[scope] = nil
        // A cut waiting: a jump pop was the cut's own. Left waiting, the
        // next pop resumed the cut's entry again and it played twice.
        if forJump { awaitingCut.remove(scope) }
        dropExpiredJump(scope, now: now)
        if forJump, let jump = awaitingJump[scope] {
            awaitingJump[scope] = jump.pops > 1 ? (jump.at, jump.index, jump.pops - 1) : nil
        }
        keepsVideoAcrossReset(scope: scope, now: now)
    }

    /// A pop handed `videoId` out: what the scope was waiting for is done.
    /// A jump's entry is used only by a jump's own pop (`forJump`), one per
    /// jump; a routine pop leaves it for the jump still queued behind it.
    mutating func handedOut(_ videoId: String, scope: String, forJump: Bool = false, now: Date = Date()) {
        lastHandedOut[scope] = videoId
        steppedBackTo[scope] = nil
        continuing.remove(scope)
        // A cut is carried out by a jump pop (`jumpNow`, at once or when a
        // paused wallpaper resumes). A routine pop that comes first is given
        // the cut's entry too but leaves it waiting: used up there, the
        // cut's own pop advanced past the entry.
        if forJump { awaitingCut.remove(scope) }
        dropExpiredJump(scope, now: now)
        if forJump, let jump = awaitingJump[scope] {
            awaitingJump[scope] = jump.pops > 1 ? (jump.at, jump.index, jump.pops - 1) : nil
        }
    }

    /// Previous handed `videoId` out. Without this a later reload went on
    /// from the video handed out before the step back, skipping entries.
    ///
    /// The user has navigated: a cut that was waiting is over (the renderer
    /// drops its deferred jump too). The loader's cursor is exactly on this
    /// entry and it clears the first-pop flag, so the next pop advances
    /// plainly from it: no mark, whose search by video picked the wrong
    /// copy of a video listed twice in a row.
    mutating func steppedBack(to videoId: String, scope: String) {
        lastHandedOut[scope] = videoId
        steppedBackTo[scope] = videoId
        awaitingCut.remove(scope)
        continuing.remove(scope)
    }

    /// Scopes whose cut was found overtaken and whose renderer has not been
    /// told yet (`takeCutOvertaken`).
    private(set) var overtakenCuts: Set<String> = []

    mutating func takeCutOvertaken(scope: String) -> Bool {
        overtakenCuts.remove(scope) != nil
    }

    /// The screen has moved to a video the playlist lists while a cut was
    /// waiting (Next swapped to the buffered video without a pop): the cut
    /// is over, and the scope goes on from the video last handed out.
    mutating func cutOvertaken(scope: String, now: Date = Date()) {
        overtakenCuts.insert(scope)
        awaitingCut.remove(scope)
        dropExpiredJump(scope, now: now)
        if !awaitsJump(scope, now: now) { continuing.insert(scope) }
    }

    /// Whether the scope's video was cut and the cut's pop is still to come.
    func awaitsCut(scope: String) -> Bool {
        awaitingCut.contains(scope)
    }

    /// A reload's verdict kept the scope's video. A cut that was waiting
    /// is called off with it (the listener cancels the deferred jump).
    mutating func keepsVideo(scope: String, now: Date = Date()) {
        awaitingCut.remove(scope)
        dropExpiredJump(scope, now: now)
        guard !awaitsJump(scope, now: now) else { return }
        continuing.insert(scope)
    }

    /// The playlists were reset and reloaded (a playlist change on any
    /// display, or another scope's jump) and this scope's renderer is
    /// still playing. Its own cut or jump, still waiting for its pop, is
    /// left to resume.
    mutating func keepsVideoAcrossReset(scope: String, now: Date = Date()) {
        dropExpiredJump(scope, now: now)
        guard !awaitingCut.contains(scope), !awaitsJump(scope, now: now) else { return }
        continuing.insert(scope)
    }

    /// The scope was jumped to an entry.
    mutating func jumped(scope: String, to index: Int, now: Date = Date()) {
        continuing.remove(scope)
        awaitingCut.remove(scope)
        dropExpiredJump(scope, now: now)
        awaitingJump[scope] = (now, index, (awaitingJump[scope]?.pops ?? 0) + 1)
    }

    /// The entry a jump's pop lands on in `playlist`, while the jump still
    /// counts: kept inside the playlist, and none for an empty one.
    func jumpTarget(scope: String, in playlist: PersistedPlaylist, now: Date = Date()) -> Int? {
        guard awaitsJump(scope, now: now), let index = awaitingJump[scope]?.index,
              !playlist.entries.isEmpty else { return nil }
        return max(0, min(index, playlist.entries.count - 1))
    }

    /// A jump whose pop never came stops counting after `jumpWait`; its
    /// entry is removed then, not just ignored.
    private mutating func dropExpiredJump(_ scope: String, now: Date) {
        if awaitingJump[scope] != nil, !awaitsJump(scope, now: now) { awaitingJump[scope] = nil }
    }

    /// The reload's verdict cut the scope's video.
    mutating func cut(scope: String) {
        continuing.remove(scope)
        awaitingCut.insert(scope)
    }

    /// The scope's renderer is gone, or a new one is about to be made.
    mutating func rendererGone(scope: String) {
        steppedBackTo[scope] = nil
        overtakenCuts.remove(scope)
        continuing.remove(scope)
        awaitingJump[scope] = nil
        awaitingCut.remove(scope)
    }

    private func awaitsJump(_ scope: String, now: Date) -> Bool {
        guard let since = awaitingJump[scope]?.at else { return false }
        return now.timeIntervalSince(since) < Self.jumpWait
    }

    func continues(scope: String) -> Bool {
        continuing.contains(scope)
    }

    /// Whether the scope has a jump or a cut whose own pop is still to
    /// come. (Ours: the handler asks it before letting a stashed live entry
    /// answer a jump pop — the stash would swallow the pop the cut or jump
    /// is waiting for, and the same entry would be handed out for ever.)
    func awaitsJumpOrCut(scope: String, now: Date = Date()) -> Bool {
        awaitingCut.contains(scope) || awaitsJump(scope, now: now)
    }

    /// The video last handed out was dropped without being played (a
    /// stashed live entry cleared by a reload): the scope goes on from the
    /// video on screen instead. (Ours.)
    mutating func handOutDropped(scope: String, to onScreen: String?) {
        lastHandedOut[scope] = onScreen
    }

    /// Where the video last handed out sits in `playlist`, a reloaded
    /// order whose cursor is the video on screen. Searched back from the
    /// entry after the cursor, so of a video listed twice the copy queued
    /// next is found first, then the one on screen.
    func cursor(scope: String, in playlist: PersistedPlaylist) -> Int? {
        guard let videoId = lastHandedOut[scope] else { return nil }
        return playlist.index(ofVideoId: videoId, searchingBackFrom: playlist.currentIndex + 1)
    }
}

// MARK: - Pop rule (pure)

/// How a playlist pop treats the cursor: resume the entry under it (cold
/// start from the sidecar, or a renderer torn down after its idle grace),
/// advance past it (every later pop), or — the saver's "Don't resume video
/// at launch" — advance even where a resume was due. Pure so the override
/// is testable without the loader's file IO.
enum PlaylistPopRule {
    enum Overrode: Equatable { case nothing, coldResume, teardownResume }
    enum Path: Equatable {
        case coldResume, teardownResume, advance
        case launchAdvance(overrode: Overrode)
        /// The renderer kept its video across a playlist reload.
        case reloadAdvance
        /// The scope was jumped to an entry and this is the jump's pop.
        case jump
        /// The scope's video left the playlist and this is the cut's pop.
        case cut
    }
    struct Decision: Equatable {
        let isResume: Bool
        let resumeTimestamp: Double?
        /// Cursor to install before popping — the teardown record's ON-SCREEN
        /// index (the stored cursor is one ahead after the pre-pop, so
        /// advancing from it would skip an entry). nil = keep the cursor.
        let cursorOverride: Int?
        let path: Path
    }

    /// Whether a kept pick fits the time-of-day rule as a pop would apply it
    /// now: strictly; or by the adjacent slice when nothing playable fits
    /// strictly; or at all when nothing fits either way (`popNextVideo`'s
    /// three passes).
    static func pickFitsTimeRule(strict: Bool, fallback: Bool, anyStrict: Bool, anyFallback: Bool) -> Bool {
        if strict { return true }
        if anyStrict { return false }
        if fallback { return true }
        return !anyFallback
    }

    /// `teardownResume`: nil when there is no record or its index is out of
    /// range for the playlist.
    static func decide(isFirstActivation: Bool, sidecarTimestamp: Double?,
                       teardownResume: (index: Int, timestamp: Double?)?,
                       advanceRequested: Bool,
                       continuesAfterReload: Bool = false,
                       continueCursor: Int? = nil,
                       jumpTarget: Int? = nil,
                       cutWaiting: Bool = false) -> Decision {
        if let jumpTarget {
            // Before everything else: the user chose this entry. From its
            // start, whatever time the playlist carries for another video.
            return Decision(isResume: true, resumeTimestamp: nil, cursorOverride: jumpTarget, path: .jump)
        }
        if cutWaiting {
            // The video on screen left the playlist: resume at the entry
            // the new playlist is on, from its start. Not by the shared
            // first-pop flag below.
            return Decision(isResume: true, resumeTimestamp: nil, cursorOverride: nil, path: .cut)
        }
        // A record only applies to a pop that is not the activation's
        // first. The loader finds the record's video in the playlist as it
        // is now and does not call such a pop "first".
        let teardown = isFirstActivation ? nil : teardownResume
        if advanceRequested {
            let overrode: Overrode = isFirstActivation ? .coldResume : (teardown != nil ? .teardownResume : .nothing)
            return Decision(isResume: false, resumeTimestamp: nil, cursorOverride: teardown?.index,
                            path: .launchAdvance(overrode: overrode))
        }
        if continuesAfterReload {
            // A reload makes the next pop "first", which would resume the
            // saved entry: the video on screen, or the one before it. The
            // renderer is still playing, so advance, from the video last
            // handed out when it is still listed (`continueCursor`).
            return Decision(isResume: false, resumeTimestamp: nil, cursorOverride: continueCursor, path: .reloadAdvance)
        }
        if isFirstActivation {
            return Decision(isResume: true, resumeTimestamp: sidecarTimestamp, cursorOverride: nil, path: .coldResume)
        }
        if let teardown {
            return Decision(isResume: true, resumeTimestamp: teardown.timestamp, cursorOverride: teardown.index,
                            path: .teardownResume)
        }
        return Decision(isResume: false, resumeTimestamp: nil, cursorOverride: nil, path: .advance)
    }
}
