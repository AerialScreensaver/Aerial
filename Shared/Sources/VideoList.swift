//
//  VideoList.swift
//  Aerial
//
//  Created by Guillaume Louel on 08/07/2020.
//  Copyright © 2020 Guillaume Louel. All rights reserved.
//

import Foundation

typealias VideoListRefreshCallback = () -> Void
extension RangeReplaceableCollection {
    /// Returns a collection containing, in order, the first instances of
    /// elements of the sequence that compare equally for the keyPath.
    func unique<T: Hashable>(for keyPath: KeyPath<Element, T>) -> Self {
        var unique = Set<T>()
        return filter { unique.insert($0[keyPath: keyPath]).inserted }
    }
}

// swiftlint:disable:next type_body_length
class VideoList {
    enum FilterMode {
        case location, cache, time, scene, source, rotation, favorite, hidden
    }

    static let instance: VideoList = VideoList()
    var callbacks = [VideoListRefreshCallback]()

    /// Published catalog. Rebuilt on main (`refreshVideoList`) and read from the
    /// download coordinator's work queue, the playlist barrier queue and, in the
    /// extension, every renderer queue. A Swift array is not safe to read while
    /// another thread reassigns it, so every access goes through `videosLock`;
    /// readers get a copy-on-write snapshot and never observe a half-written value.
    var videos: [AerialVideo] {
        get { videosLock.lock(); defer { videosLock.unlock() }; return publishedVideos }
        set { videosLock.lock(); defer { videosLock.unlock() }; publishedVideos = newValue }
    }
    private var publishedVideos: [AerialVideo] = []
    private let videosLock = NSLock()

    /// Serializes the legacy in-memory `playlist` (generate / pluck / fallback),
    /// which the extension's renderer queues can reach concurrently when no
    /// persisted playlist exists. Recursive: `randomVideo` calls `generatePlaylist`.
    private let playlistLock = NSRecursiveLock()

    /// Serializes `refreshCatalogFromDisk()` — the wallpaper extension
    /// calls it from the control-listener thread AND from renderer
    /// queues (ExtensionVideoLoader's resolve self-heal).
    private let catalogRefreshLock = NSLock()

    /// Optional override for video selection. When set (by PlaylistManager under Companion),
    /// randomVideo() delegates to this closure instead of using the in-memory playlist.
    /// Parameters: (excluding, isVertical, screenUUID) -> (video, shouldLoop)
    var nextVideoOverride: (([AerialVideo], Bool, String?) -> (AerialVideo?, Bool))?

    /// Sibling override for backward navigation. When set (by
    /// PlaylistManager under Companion), `ExtensionVideoLoader.popPreviousFromPlaylist`
    /// delegates to this closure so the previous-direction state is
    /// kept in sync with the same source of truth that drives `nextVideoOverride`.
    /// Without this, the two managers diverge after the user mixes
    /// next / previous calls.
    /// Parameters: (screenUUID) -> (video, shouldLoop)
    var previousVideoOverride: ((String?) -> (AerialVideo?, Bool))?

    /// Source names with a manifest download in flight. `downloadManifestsIfNeeded`
    /// runs several times during a launch (init, My Videos rescan, source
    /// toggles) and the not-cached / feed-upgrade conditions stay true
    /// until the download lands, so without this each call queued the
    /// same tar again (three installs of resources-27-0-1.tar observed
    /// in one launch). Cleared when the batch's completion runs, so a
    /// failed download is retried by the next call.
    private let manifestFetchLock = NSLock()
    private var manifestFetchesInFlight: Set<String> = []

    // OLD Playlist management
    var playlistIsRestricted = false
    var playlistRestrictedTo = ""
    var playlistHasVerticalVideos = false
    var playlist = [AerialVideo]()
    var lastPluckedFromPlaylist: AerialVideo?

    let cacheDownloaded = "Downloaded"
    let cacheOnline = "Online"
    init() {
        DispatchQueue.main.async {
            self.downloadManifestsIfNeeded()
        }
    }

    // This is used to grab the correct path depending on whether a source is cacheable or not
    func localPathFor(video: AerialVideo) -> String {
        if video.source.isCachable {
            return VideoCache.cachePath(forVideo: video) ?? ""
        } else {
            return VideoCache.sourcePathFor(video)
        }
    }

    // MARK: - Helpers for the various filterings
    private func cacheSources() -> [String] {
        var cache: [String] = []

        if !videos.filter({ $0.isAvailableOffline && !PrefsVideos.hidden.contains($0.id) }).isEmpty {
            cache.append(cacheDownloaded)
        }
        if !videos.filter({ !$0.isAvailableOffline && !PrefsVideos.hidden.contains($0.id) }).isEmpty {
            cache.append(cacheOnline)
        }

        return cache
    }

    private func sourcesFor(_ mode: FilterMode) -> [String] {
        switch mode {
        case .location:
            return videos.filter { !PrefsVideos.hidden.contains($0.id) }.map { $0.name }.unique(for: \.self).sorted()
        case .time:
            return videos.filter { !PrefsVideos.hidden.contains($0.id) }.map { $0.timeOfDay.capitalizeFirstLetter() }.unique(for: \.self).sorted()
        case .scene:
            return videos.filter { !PrefsVideos.hidden.contains($0.id) }.map { $0.scene.rawValue.capitalizeFirstLetter() }.unique(for: \.self).sorted()
        case .source:
            return videos.filter { !PrefsVideos.hidden.contains($0.id) }.flatMap { $0.sources }.map { $0.name }.unique(for: \.self).sorted()
        case .cache:
            return cacheSources()
        case .rotation:
            return ["On Rotation"]
        case .favorite:
            return ["Favorites"]
        case .hidden:
            return ["Hidden"]
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    private func filteredVideosFor(_ mode: FilterMode, filter: [String]) -> [AerialVideo] {
        // Our preference filters contains ALL sorts of filters (location, time) that are
        // saved for better user experience. So we need to filter the filters first !
        var filters: [String] = []

        // "prefix:value" with nothing after the colon is a corrupt persisted entry
        // (the files are world-writable JSON); skip it instead of trapping on [1].
        func value(after prefix: String, in afilter: String) -> String? {
            guard afilter.starts(with: prefix + ":") else { return nil }
            let rest = afilter.dropFirst(prefix.count + 1)
            return rest.isEmpty ? nil : rest.lowercased()
        }

        for afilter in filter {
            switch mode {
            case .location:
                if let value = value(after: "location", in: afilter) { filters.append(value) }
            case .cache:
                filters.append(afilter.lowercased())
            case .time:
                if let value = value(after: "time", in: afilter) { filters.append(value) }
            case .scene:
                if let value = value(after: "scene", in: afilter) { filters.append(value) }
            case .source:
                if let value = value(after: "source", in: afilter) { filters.append(value) }
            case .rotation:
                filters.append(afilter.lowercased())
            case .favorite:
                filters.append(afilter.lowercased())
            case .hidden:
                filters.append(afilter.lowercased())
            }
        }

        switch mode {
        case .location:
            let vids = videos
                .filter { filters.contains($0.name.lowercased()) && !PrefsVideos.hidden.contains($0.id) }
                .sorted { $0.secondaryName < $1.secondaryName }
            return vids
        case .time:
            return videos
                .filter { filters.contains($0.timeOfDay.lowercased()) && !PrefsVideos.hidden.contains($0.id) }
                .sorted { $0.secondaryName < $1.secondaryName }
        case .scene:
            return videos
                .filter { filters.contains($0.scene.rawValue.lowercased()) && !PrefsVideos.hidden.contains($0.id) }
                .sorted { $0.secondaryName < $1.secondaryName }
        case .source:
            return videos
                .filter { video in
                    video.sources.contains(where: { filters.contains($0.name.lowercased()) })
                        && !PrefsVideos.hidden.contains(video.id)
                }
                .sorted { $0.secondaryName < $1.secondaryName }
        case .favorite:
            return videos
                .filter { PrefsVideos.favorites.contains($0.id) && !PrefsVideos.hidden.contains($0.id) }
                .sorted { $0.secondaryName < $1.secondaryName }
        case .hidden:
            return videos
                .filter { PrefsVideos.hidden.contains($0.id) }
                .sorted { $0.secondaryName < $1.secondaryName }
        default:
            return videos
                .filter({ $0.isAvailableOffline })
                .sorted { $0.secondaryName < $1.secondaryName }
        }
    }

    // MARK: - Public getters to filter the list
    func getSources(mode: FilterMode) -> [String] {
        return sourcesFor(mode)
    }

    // MARK: - Callbacks
    func addCallback(_ callback:@escaping VideoListRefreshCallback) {
        callbacks.append(callback)

        // We may need to insta callback if we were already inited
        if !videos.isEmpty {
            callback()
        }
    }

    /// Force-refresh a single source by name. Used by the per-source Refresh
    /// button so clicking it only re-fetches the manifest the user is looking
    /// at, instead of iterating every source in `SourceList.list`. Bypasses
    /// the `shouldCheckForNewVideos()` periodicity gate but still requires
    /// network and a fetchable source type. Does NOT stamp `lastVideoCheck`
    /// — a per-source ad-hoc check shouldn't defer the global auto-refresh.
    func reloadSource(named name: String) {
        guard let source = SourceList.list.first(where: { $0.name == name }) else {
            debugLog("reloadSource: no source named '\(name)'")
            return
        }
        guard source.type != .local, source.type != .live else {
            debugLog("reloadSource: \(name) is not network-fetchable (type \(source.type))")
            return
        }
        guard source.isEnabled() else {
            debugLog("reloadSource: \(name) is disabled, skipping")
            return
        }
        guard let manifestURL = URL(string: source.manifestUrl) else {
            errorLog("reloadSource: \(name) has invalid manifestUrl (\(source.manifestUrl))")
            return
        }
        guard Cache.canNetwork() else {
            debugLog("reloadSource: \(name) skipped — no network")
            return
        }

        debugLog("\(name) force-refreshing single source")
        let downloadManager = DownloadManager()
        let operation = downloadManager.queueDownload(manifestURL, folder: source.name)
        let completion = BlockOperation {
            self.refreshVideoList()
        }
        completion.addDependency(operation)
        OperationQueue.main.addOperation(completion)
    }

    // This is how we force a source refresh, it will trigger various callbacks when done
    // (e.g. to refresh video list in the ui)
    //
    // Pass `force: true` to bypass the `PrefsVideos.shouldCheckForNewVideos()`
    // periodicity gate — used by the manual "Refresh" button so it actually
    // re-fetches manifests instead of deferring to the weekly/monthly window.
    func reloadSources(force: Bool = false) {
        // Populate `videos` synchronously from cached manifests first so callers
        // (notably ExtensionVideoLoader) see a
        // populated list immediately, rather than racing against async manifest
        // downloads. Callbacks are suppressed here; the final refresh after
        // downloads complete (or the synchronous refresh when nothing needs
        // fetching) will fire them.
        refreshVideoList(fireCallbacks: false)
        downloadManifestsIfNeeded(force: force)
    }

    /// Read-only catalog refresh for the wallpaper extension: re-scan
    /// the Sources roots and re-parse every enabled cached entries.json.
    ///
    /// `SourceList.list` is frozen at first access, so a source created
    /// AFTER this process started — My Videos on first launch (the
    /// wizard activates the extension a minute before Companion creates
    /// it), Live Feeds, a freshly installed Expansion — never appears
    /// until a respawn; and `videos` is only rebuilt by `reloadSources()`
    /// (init / settings-changed), so a file added to My Videos
    /// mid-session is invisible too. Either way every persisted-playlist
    /// entry for that source fails to resolve and the saver silently
    /// falls back to a random rotation video (2026-08-25 field bundle:
    /// two days of that on a never-respawned extension).
    ///
    /// Unlike `reloadSources()` this never downloads a manifest and never
    /// rewrites a local source's entries.json (`updateLocalSource`), so
    /// it can't race Companion's writer — a concurrent rescan of My
    /// Videos would mint fresh ids for new files and the playlist
    /// Companion just wrote would stop matching.
    func refreshCatalogFromDisk(reason: String) {
        catalogRefreshLock.lock(); defer { catalogRefreshLock.unlock() }
        SourceList.rescan()
        refreshVideoList()
        debugLog("Catalog refreshed from disk (\(reason)): \(SourceList.list.count) sources, \(videos.count) videos")
    }

    private func downloadManifestsIfNeeded(force: Bool = false) {
        let downloadManager = DownloadManager()

        var sourceQueue: [Source] = []

        func alreadyInFlight(_ source: Source) -> Bool {
            manifestFetchLock.lock(); defer { manifestFetchLock.unlock() }
            return manifestFetchesInFlight.contains(source.name)
        }

        // Let's check our sources first
        for source in SourceList.list {
            // Local sources are scanned by the updateLocalSource loop below and
            // have no network manifest to fetch. Queuing them here would pass a
            // schemeless path ("/Users/Shared/Aerial/My Videos") to URLSession
            // and log a spurious NSURLErrorUnsupportedURL (-1002).
            //
            // Live Feeds (.live) are synthesized locally by LiveFeedsSourceSync
            // and have an empty manifestUrl — they're not fetchable either.
            guard source.type != .local, source.type != .live else { continue }

            // But only the enabled ones
            if source.isEnabled() {
                // We may need to download it
                if alreadyInFlight(source) {
                    debugLog("\(source.name) manifest download already in flight, not re-queuing")
                } else if !source.isCached() {
                    debugLog("\(source.name) is not cached, downloading...")
                    sourceQueue.append(source)
                } else if source.needsFeedUpgrade() {
                    // The installed tar isn't the one this build points at
                    // (feed bump, or a staged install that never finished).
                    // Independent of the weekly window; still needs network.
                    let wanted = URL(string: source.manifestUrl)?.lastPathComponent ?? source.manifestUrl
                    if Cache.canNetwork() {
                        debugLog("🍎 [AppleFeed] \(source.name): installed feed ≠ \(wanted), upgrading...")
                        sourceQueue.append(source)
                    } else {
                        debugLog("🍎 [AppleFeed] \(source.name): feed upgrade to \(wanted) pending (no network)")
                    }
                } else if (force || PrefsVideos.shouldCheckForNewVideos()) && Cache.canNetwork() {
                    debugLog("\(source.name) looking for updated manifest\(force ? " (forced)" : "")...")
                    sourceQueue.append(source)
                }
            }
        }

        for source in SourceList.list {
            if source.type == .local {
                debugLog("\(source.name) updating local source")
                SourceList.updateLocalSource(source: source, reload: false)
            }
        }

        // Built here, after `sourceQueue` is final, so the closure captures
        // an immutable name list (a name that ends up skipped below is
        // simply never in the set — removing it is a no-op).
        let queuedNames = sourceQueue.map { $0.name }
        let completion = BlockOperation {
            self.manifestFetchLock.lock()
            for name in queuedNames { self.manifestFetchesInFlight.remove(name) }
            self.manifestFetchLock.unlock()
            self.refreshVideoList()
        }

        if !sourceQueue.isEmpty {
            var didQueue = false
            // Now queue and download
            for source in sourceQueue {
                guard let manifestURL = URL(string: source.manifestUrl) else {
                    errorLog("Skipping \(source.name): manifestUrl is not a valid URL (\(source.manifestUrl))")
                    continue
                }
                let operation = downloadManager.queueDownload(manifestURL, folder: source.name)
                completion.addDependency(operation)
                didQueue = true
                manifestFetchLock.lock()
                manifestFetchesInFlight.insert(source.name)
                manifestFetchLock.unlock()

                // Mark that we updated our sources
                PrefsVideos.saveLastVideoCheck()
            }

            if didQueue {
                OperationQueue.main.addOperation(completion)
            } else {
                refreshVideoList()
            }
        } else {
            refreshVideoList()
        }
    }
    //#endif

    // This is called when all our files are downloaded
    private func refreshVideoList(fireCallbacks: Bool = true) {
        // Build into a local and assign once: `videos` is read concurrently
        // (DownloadCoordinator's workQueue evaluation, the extension's
        // playlist survives-check), so it must never be observably empty
        // mid-rebuild — a transient [] here used to cascade into empty
        // persisted playlists and a visible cut on paused wallpapers.
        //
        // Cross-source dedup runs against `rebuilt`, never the published
        // `videos`: that array is a full generation stale during this loop,
        // so using it either skips dedup (first refresh — every id shared
        // between manifests lands twice) or marks everything as a dupe of
        // the previous generation (later refreshes — the list collapses to
        // empty). Both states shipped once; see the log signature
        // "Playlist raw count: 0" / inflated counts.
        var rebuilt: [AerialVideo] = []

        // A refresh follows manifest downloads / catalog rescans — the
        // strings for newly published assets live in the freshly
        // extracted TVIdleScreenStrings.bundle, so re-read it.
        PoiStringProvider.sharedInstance.invalidate()

        for source in SourceList.list {
            if source.isEnabled() {
                // We may need to download it
                if source.isCached() {
                    let vids = source.getVideos(dedupingAgainst: rebuilt)
                    rebuilt.append(contentsOf: vids)
                }
            }
        }

        videos = rebuilt.unique(for: \.id).sorted { $0.name < $1.name }

        // Let everyone who wants to know that our list is updated
        if fireCallbacks {
            for callback in callbacks {
                callback()
            }
        }
    }

    // MARK: - New rotation management
    /// Drops `source:<name>` entries that don't belong to the active
    /// grouping: in `.source` mode we keep only built-in / "My Videos";
    /// in `.expansions` mode we keep only non-built-ins. Other prefixes
    /// (location:, time:, scene:, …) pass through unchanged so existing
    /// non-source modes are unaffected.
    private static func partitionSourceFilterStrings(_ strings: [String],
                                                     forMode mode: NewShouldPlay) -> [String] {
        guard mode == .source || mode == .expansions else { return strings }
        return strings.filter { afilter in
            guard afilter.starts(with: "source:") else { return true }
            let name = String(afilter.dropFirst("source:".count))
            let isBuiltIn = name.hasPrefix("tvOS") || name.hasPrefix("macOS") || name == "My Videos"
            switch mode {
            case .source:     return isBuiltIn
            case .expansions: return !isBuiltIn && name != "Live Feeds"
            default:          return true
            }
        }
    }

    func currentRotation() -> [AerialVideo] {
        var mode: FilterMode
        switch PrefsVideos.newShouldPlay {
        case .location:
            mode = .location
        case .time:
            mode = .time
        case .scene:
            mode = .scene
        case .source, .expansions:
            // Expansions reuse source-name filtering; the picker just
            // partitions which source names appear in each grouping.
            mode = .source
        default:
            mode = .cache
        }

        switch PrefsVideos.newShouldPlay {
        case .everything:
            return everythingRotation()
        case .favorites:
            return videos
                .filter({ PrefsVideos.favorites.contains($0.id) && !PrefsVideos.hidden.contains($0.id) })
                .sorted { $0.secondaryName < $1.secondaryName }
        case .liveFeeds:
            return videos
                .filter({ $0.isLive && !PrefsVideos.hidden.contains($0.id) })
                .sorted { $0.secondaryName < $1.secondaryName }
        default:
            let strings = Self.partitionSourceFilterStrings(PrefsVideos.newShouldPlayString,
                                                            forMode: PrefsVideos.newShouldPlay)
            return filteredVideosFor(mode, filter: strings)
        }
    }
    
    func everythingRotation() -> [AerialVideo] {
        return videos
            .filter({ !PrefsVideos.hidden.contains($0.id) })
            .sorted { $0.secondaryName < $1.secondaryName }
    }

    // MARK: - Public filter for PlaylistManager / DownloadCoordinator

    /// Returns videos matching the given filter mode and strings, mirroring currentRotation() logic
    /// but with explicit parameters instead of reading from prefs.
    func videosMatchingFilter(mode: NewShouldPlay, filterStrings: [String]) -> [AerialVideo] {
        switch mode {
        case .everything:
            // No suboptions — filterStrings are ignored.
            return everythingRotation()
        case .favorites:
            return videos
                .filter { PrefsVideos.favorites.contains($0.id) && !PrefsVideos.hidden.contains($0.id) }
                .sorted { $0.secondaryName < $1.secondaryName }
        case .liveFeeds:
            // All live feed entries, regardless of filterStrings — the user's
            // Live Feeds library is the authoritative scope.
            return videos
                .filter { $0.isLive && !PrefsVideos.hidden.contains($0.id) }
                .sorted { $0.secondaryName < $1.secondaryName }
        default:
            var filterMode: FilterMode
            switch mode {
            case .location: filterMode = .location
            case .time:     filterMode = .time
            case .scene:    filterMode = .scene
            case .source, .expansions: filterMode = .source
            default:        filterMode = .cache
            }
            let strings = Self.partitionSourceFilterStrings(filterStrings, forMode: mode)
            return filteredVideosFor(filterMode, filter: strings)
        }
    }

    // MARK: - Playlist management
    func generatePlaylist(isRestricted: Bool, restrictedTo: String, isVertical: Bool) {
        playlistLock.lock(); defer { playlistLock.unlock() }
        debugLog("generate playlist (isVertical: \(isVertical)")
        // Start fresh
        playlist = [AerialVideo]()
        playlistIsRestricted = isRestricted
        playlistRestrictedTo = restrictedTo
        playlistHasVerticalVideos = false

        var shuffled = currentRotation().shuffled()

        // If we have nothing, just get everything
        if shuffled.count == 0 {
            shuffled = everythingRotation().shuffled()
        }
        
        let cachedShuffled = shuffled.filter({ $0.isAvailableOffline })

        
        debugLog("Playlist raw count: \(shuffled.count) raw cached count \(cachedShuffled.count) isRestricted: \(isRestricted) restrictedTo: \(restrictedTo)")

        if PrefsDisplays.viewingMode == .independent && PrefsAdvanced.favorOrientation {
            // We check cached videos only as those are the only ones for which we know the orientation
            for video in cachedShuffled {
                // swiftlint:disable:next for_where
                if video.isVertical {
                    playlistHasVerticalVideos = true
                    debugLog(">>> Playlist contains vertical videos (favoring ON)")
                }
            }
        }

        for video in shuffled {
            /*
            // Do we restrict videos by screen orientation ?
            if restrictOrientation {
                print(video.url)
                print(video.isVertical)
                if !video.isVertical && isVertical {
                    // Block landscape videos on vertical screens
                    continue
                } else if video.isVertical && !isVertical {
                    // Block portrait videos on horizontal screens
                    continue
                }
            }*/

            // Do we restrict video types by day/night ?
            if isRestricted {
                if video.timeOfDay != restrictedTo {
                    continue
                }
            }

            if !video.isAvailableOffline {
                continue
            }

            // All good ? Add to playlist
            playlist.append(video)
        }

        debugLog("Final count : \(playlist.count)")
        // On regenerating a new playlist, we try to avoid repeating the last thing we played!
        while playlist.count > 1 && lastPluckedFromPlaylist == playlist.first {
            playlist.shuffle()
        }
    }

    func randomVideo(excluding: [AerialVideo], isVertical: Bool, screenUUID: String? = nil) -> (AerialVideo?, Bool) {
        // If PlaylistManager has installed an override (Companion desktop mode), use it
        if let override = nextVideoOverride {
            let result = override(excluding, isVertical, screenUUID)
            if result.0 != nil {
                return result
            }
            // Fall through to normal behavior if override returned nil
        }

        // Everything below mutates the shared in-memory playlist.
        playlistLock.lock(); defer { playlistLock.unlock() }

        var shouldLoop = false
        let timeManagement = TimeManagement.sharedInstance

        let (shouldRestrictByDayNight, restrictTo) = timeManagement.shouldRestrictPlaybackToDayNightVideo()

        // Do we still have a video in the correct format in the playlist?
        var needOrientedVideo = false
        if playlistHasVerticalVideos && !playlist.isEmpty {
            needOrientedVideo = true
            for video in playlist {
                if isVertical && video.isVertical {
                    needOrientedVideo = false
                } else if !isVertical && !video.isVertical {
                    needOrientedVideo = false
                }
            }
        }

        debugLog("remaining in playlist : \(playlist.count) needOrientedVideo : \(needOrientedVideo)")

        // We may need to regenerate a playlist!
        if playlist.isEmpty || restrictTo != playlistRestrictedTo || shouldRestrictByDayNight != playlistIsRestricted || needOrientedVideo {
            generatePlaylist(isRestricted: shouldRestrictByDayNight, restrictedTo: restrictTo, isVertical: isVertical)
            if playlist.count == 1 {
                debugLog("playlist only has one element, looping!")
                shouldLoop = true
            }
        }

        // If not pluck one from current playlist and return that
        if !playlist.isEmpty {
            if playlistHasVerticalVideos {
                lastPluckedFromPlaylist = pluckOrientedVideo(isVertical: isVertical)
            } else {
                lastPluckedFromPlaylist = playlist.removeFirst()
            }

            return (lastPluckedFromPlaylist, shouldLoop)
        } else {
            // If we don't have any playlist, something's got awfully wrong so deal with that!
            return (findBestEffortVideo(), shouldLoop)
        }
    }

    func pluckOrientedVideo(isVertical: Bool) -> AerialVideo? {
        playlistLock.lock(); defer { playlistLock.unlock() }
        // Grab the first one matching the orientation. None is a real
        // outcome (a playlist made only of portrait-flagged local videos
        // asked for landscape) — callers fall back, never trap.
        guard let match = playlist.first(where: { $0.isVertical == isVertical }) else {
            return nil
        }
        lastPluckedFromPlaylist = match

        // And actually remove it
        playlist = playlist.filter { $0 != match }

        return match
    }

    // Find a backup plan when conditions are not met
    func findBestEffortVideo() -> AerialVideo? {
        playlistLock.lock(); defer { playlistLock.unlock() }
        // So this is embarassing. This can happen if :
        // - No video checked
        // - No video for current conditions (only day video checked, and looking for night)
        // - We don't want to stream but don't have any video
        // - We may not have the manifests
        // At this point we're doing a best effort :
        // - Did we play something previously ? If so play that back (will loop)
        // - return a random one from the manifest that is cached
        // - return a random video that is not cached (slight betrayal of the Never stream videos)

        warnLog("Empty playlist, not good !")

        // Repeating the last video is meant for "the condition changed and
        // nothing matches" (so it may be out of rotation by now), but a
        // video the user has hidden since must not come back through here.
        if let last = lastPluckedFromPlaylist, !PrefsVideos.hidden.contains(last.id) {
            warnLog("Repeating last played video, after condition change not met !")
            return last
        } else {
            // Start with a shuffled list
            let shuffled = videos.shuffled()

            if shuffled.isEmpty {
                // This is super bad, no manifest at all
                errorLog("No manifest, nothing to play !")
                return nil
            }

            for video in shuffled {
                // If we find anything cached and in rotation, we send that back
                if video.isAvailableOffline && currentRotation().contains(video) {
                    warnLog("returning random cached in rotation video after condition change not met !")
                    return video
                }
            }

            // We try to return something that's at least in the rotation, if there is one
            if !currentRotation().isEmpty {
                warnLog("returning random non cached BUT in rotation video after condition change not met !")
                return currentRotation().shuffled().first
            }

            // Really nothing in rotation? Anything the user hasn't hidden,
            // then — a hidden video must never come back through here.
            if let visible = shuffled.first(where: { !PrefsVideos.hidden.contains($0.id) }) {
                warnLog("returning truly random (non-hidden) video after condition change not met !")
                return visible
            }
            warnLog("every video is hidden — nothing to play")
            return nil
        }
    }

    /// The extension's last-resort pick when the playlist can't hand it a
    /// playable file (selection still downloading, filters too tight):
    /// a random CACHED video from the current rotation, so the stop-gap
    /// never shows a hidden or excluded video. Nil when nothing in
    /// rotation is cached — the caller may then widen to "anything
    /// cached at all".
    func cachedFallbackURL() -> URL? {
        // Live entries report "available offline" so the playlist keeps
        // them; they have no local file, so they are no fallback.
        let cached = currentRotation().filter { !$0.isLive && $0.isAvailableOffline }
        guard let pick = cached.randomElement(),
              let path = VideoCache.cachePath(forVideo: pick) else { return nil }
        return URL(fileURLWithPath: path)
    }

}
