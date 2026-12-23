//
//  Cache.swift
//  Aerial
//
//  Created by Guillaume Louel on 06/06/2020.
//  Copyright © 2020 Guillaume Louel. All rights reserved.
//

import Cocoa
import AVKit

#if canImport(CoreWLAN)
import CoreWLAN
#endif

/**
 Aerial's unified Cache management

 Everything Cache related is managed here.

 - Note: Where is our data?

 **Unified Path System (3.3.0+):**

 All Aerial data is now stored in `/Users/Shared/Aerial/` across all macOS versions:
 - `/Users/Shared/Aerial/` : Base directory for all Aerial data
 - `/Users/Shared/Aerial/Cache/` : Video cache
 - `/Users/Shared/Aerial/Thumbnails/` : Thumbnail cache
 - `/Users/Shared/Aerial/Sources/` : Per-source manifests and files
 - `/Users/Shared/Aerial/Logs/` : Application and screensaver logs

 **Benefits:**
 - No more container issues
 - Accessible to all users on the system
 - Consistent across all macOS versions
 - Simpler code and easier debugging

 **Custom Paths:**
 Users can still override the cache location via `PrefsCache.overrideCache` for advanced use cases.
 */

// swiftlint:disable:next type_body_length
struct Cache {
    /**
     Returns the SSID of the Wi-Fi network the user is currently connected to.
     - Note: Returns an empty string if not connected to Wi-Fi or if CoreWLAN is not available (sandboxed extension)
     */
    static var ssid: String {
        #if canImport(CoreWLAN)
        return CWWiFiClient.shared().interface(withName: nil)?.ssid() ?? ""
        #else
        return ""
        #endif
    }

    /// Guards the memoized paths below (`processedSupportPath`,
    /// `_resolvedCachePath`, `_resolvedExternalSourcesRoot`). They are read
    /// from every queue that touches the cache and first-resolved lazily, so
    /// two threads racing the first access could tear the optional String.
    /// Recursive: resolving one path may read a preference whose store
    /// lives under `supportPath`.
    private static let memoLock = NSRecursiveLock()
    nonisolated(unsafe) private static var processedSupportPath = ""   // memoLock

    /**
     Returns Aerial's unified path.

     All data is now stored in `/Users/Shared/Aerial/` across all macOS versions.
     Only the Cache subfolder is relocatable via `PrefsCache.overrideCache`.

     - Note: Returns `/` on failure (extremely rare - would indicate permissions issue)
     */
    static var supportPath: String {
        memoLock.lock(); defer { memoLock.unlock() }
        // Cache the computed value
        if processedSupportPath != "" {
            return processedSupportPath
        }

        let appPath = "/Users/Shared/Aerial"

        // Ensure directory exists
        if FileManager.default.fileExists(atPath: appPath) {
            processedSupportPath = appPath
            return processedSupportPath
        } else {
            debugLog("Creating support directory at \(appPath)")
            do {
                try FileManager.default.createDirectory(
                    atPath: appPath,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
                processedSupportPath = appPath
                return appPath
            } catch let error {
                errorLog("FATAL: Couldn't create directory at \(appPath): \(error)")
                return "/"
            }
        }
    }

    /**
     Returns Aerial's video cache path.

     By default returns `/Users/Shared/Aerial/Cache/`. When `PrefsCache.overrideCache` is
     enabled with a valid `cachePath`, returns the custom location instead.

     - Note: Returns `/` on failure (extremely rare).
     */
    nonisolated(unsafe) private static var _resolvedCachePath: String?   // memoLock

    static var path: String {
        memoLock.lock(); defer { memoLock.unlock() }
        if let p = _resolvedCachePath { return p }
        let p = resolveCachePath()
        _resolvedCachePath = p
        return p
    }

    // MARK: - External cache disk image (mount point under /Users/Shared/Aerial)

    /// Where Companion attaches the external-drive sparsebundle. Fixed and
    /// under `supportPath` on purpose: the sandboxed wallpaper extension
    /// can read /Users/Shared/ but never /Volumes/, so the image's contents
    /// are only reachable through a mount point on this side of the wall.
    static var externalCacheMountPoint: String {
        supportPath.appending("/ExternalCache")
    }

    /// Marker written INSIDE the image at creation. Its presence at the
    /// mount point means the image is attached (stat-only, works in the
    /// extension sandbox); it vanishes with the volume on detach.
    static var externalCacheMarkerPath: String {
        externalCacheMountPoint.appending("/.aerial-cache-image")
    }

    /// True when the cache lives in an external disk image (Companion is
    /// responsible for attaching it at `externalCacheMountPoint`).
    static var isExternalImageMode: Bool {
        PrefsCache.overrideCache && !(PrefsCache.externalCacheImagePath ?? "").isEmpty
    }

    /// Where the cache lives, classified once so every gate agrees.
    enum LocationKind: Equatable {
        /// `/Users/Shared/Aerial/Cache`.
        case internalFolder
        /// A user-chosen folder the extension can read (under /Users/Shared).
        case customFolder(String)
        /// A plain folder outside /Users/Shared: a 4.0-style cache on an
        /// external volume, or a folder in the user's home. Companion reads
        /// it fine; the sandboxed extension never can. Companion offers to
        /// convert it into a disk image (`LegacyExternalCacheMigration`).
        case legacyExternalFolder(String)
        /// Sparsebundle on an external drive, attached at the mount point.
        case externalImage(String)
    }

    /// Classifier (unit-tested); `locationKind` feeds it the prefs. Not
    /// quite pure: symlinks in `cachePath` are resolved on disk.
    static func classify(overrideCache: Bool, cachePath: String?, externalCacheImagePath: String?) -> LocationKind {
        guard overrideCache else { return .internalFolder }
        if let image = externalCacheImagePath, !image.isEmpty { return .externalImage(image) }
        guard let custom = cachePath, !custom.isEmpty else { return .internalFolder }
        let resolved = URL(fileURLWithPath: custom).standardizedFileURL.path
        if !isExtensionReadablePath(resolved) {
            return .legacyExternalFolder(custom)
        }
        return .customFolder(custom)
    }

    /// The wallpaper extension is sandboxed separately from Aerial.app.
    /// It can read the shared support directory, but not arbitrary folders
    /// selected by the user (including a folder in the user's home directory).
    /// Such folders must be exposed through the cache disk image mounted below
    /// `/Users/Shared/Aerial`.
    static func isExtensionReadablePath(_ path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return resolved == "/Users/Shared" || resolved.hasPrefix("/Users/Shared/")
    }

    static var locationKind: LocationKind {
        classify(overrideCache: PrefsCache.overrideCache, cachePath: PrefsCache.cachePath,
                 externalCacheImagePath: PrefsCache.externalCacheImagePath)
    }

    /// The plain folder awaiting conversion, when that is the configuration.
    static var legacyExternalFolderPath: String? {
        if case .legacyExternalFolder(let folder) = locationKind { return folder }
        return nil
    }

    /// Live (never memoized). False in external image mode while the
    /// image is not attached, and for a legacy external folder while its
    /// drive is not connected. Both processes must then treat the cache
    /// as unavailable — no downloads into the bare mount point or onto
    /// the boot drive, no fallback to the internal Cache folder, no
    /// reaping, no rotation.
    static var isAvailable: Bool {
        switch locationKind {
        case .externalImage:
            return FileManager.default.fileExists(atPath: externalCacheMarkerPath)
        case .legacyExternalFolder(let folder):
            return FileManager.default.fileExists(atPath: folder)
        case .internalFolder, .customFolder:
            return true
        }
    }

    private static func resolveCachePath() -> String {
        let effectivePath: String
        switch locationKind {
        case .externalImage:
            // Image layout: `Cache/` (videos) beside `Expansions/` (packs)
            // at the mount root. The constant, not `PrefsCache.cachePath`:
            // a stale or foreign value must never redirect the extension.
            effectivePath = externalCacheMountPoint.appending("/Cache")
            if !isAvailable {
                debugLog("💽 External cache image not attached at \(externalCacheMountPoint) — cache unavailable")
                // Do NOT create `Cache/` inside the bare mount point.
                return effectivePath
            }
        case .legacyExternalFolder(let folder):
            // Plain folder outside /Users/Shared (4.0 layout on an external
            // volume, or a folder in the home). Same contract as image
            // mode: the folder IS the cache whether or not the drive is
            // here — never fall back to the internal folder (that is how
            // boot drives silently filled up while a drive was unplugged),
            // never create anything. `isAvailable` follows the drive;
            // Companion offers the conversion; the extension can't read
            // it either way.
            let mounted = FileManager.default.fileExists(atPath: folder)
            warnLog("💽 plain cache folder \(folder) outside /Users/Shared (\(mounted ? "present" : "missing or drive not connected")) — the wallpaper extension cannot read it; conversion pending")
            return folder
        case .customFolder(let custom):
            if FileManager.default.fileExists(atPath: custom) {
                effectivePath = custom
            } else {
                debugLog("Custom cache path \(custom) not found, falling back to default")
                effectivePath = defaultCachePath
            }
        case .internalFolder:
            effectivePath = defaultCachePath
        }

        if !FileManager.default.fileExists(atPath: effectivePath) {
            do {
                try FileManager.default.createDirectory(atPath: effectivePath,
                    withIntermediateDirectories: true, attributes: nil)
            } catch {
                errorLog("FATAL: Couldn't create Cache directory: \(error)")
                return "/"
            }
        }
        return effectivePath
    }

    /// The default cache folder, `/Users/Shared/Aerial/Cache` — where the
    /// cache lives with no custom location, and the one folder the
    /// wallpaper extension can always read.
    static var defaultCachePath: String {
        supportPath.appending("/Cache")
    }

    /// Invalidate cached path values (call after changing cache location settings).
    static func invalidateCachePath() {
        memoLock.lock(); defer { memoLock.unlock() }
        _resolvedCachePath = nil
    }

    // MARK: - Sources roots (default + optional external Expansions root)

    /// The default, always-present Sources root: `/Users/Shared/Aerial/Sources`.
    static var defaultSourcesRoot: String {
        supportPath.appending("/Sources")
    }

    nonisolated(unsafe) private static var _resolvedExternalSourcesRoot: String??   // memoLock

    /// The custom cache LOCATION (as opposed to the cache folder): the
    /// image's mount point in image mode, the chosen folder for a plain
    /// custom cache, nil for the default location. Expansion packs kept
    /// "at the cache location" live in `<locationRoot>/Expansions`.
    static var locationRoot: String? {
        guard PrefsCache.overrideCache else { return nil }
        if isExternalImageMode { return externalCacheMountPoint }
        guard let custom = PrefsCache.cachePath, !custom.isEmpty else { return nil }
        return custom
    }

    /// Where packs go when `expansionsAtCacheLocation` is on, whether or
    /// not the folder exists yet (Companion creates it; the extension only
    /// reads). nil without a custom location.
    static var expansionsRootCandidate: String? {
        locationRoot.map { $0.appending("/Expansions") }
    }

    /// The external root for non-cacheable Expansion sources — derived
    /// from the cache location (`<location>/Expansions`) when the user
    /// enabled the sub-option, or nil. Memoized; call
    /// `invalidateSourcesRoots()` after settings changes or image
    /// attach/detach. No fallback location: while the image is detached
    /// the packs stored in it are simply hidden.
    ///
    /// Inside the disk image the sandboxed wallpaper extension CAN read
    /// them (mount point under /Users/Shared/); packs stored directly on
    /// a /Volumes path never were playable there — see
    /// `ExternalCacheImage`.
    static var externalSourcesRoot: String? {
        memoLock.lock(); defer { memoLock.unlock() }
        if let resolved = _resolvedExternalSourcesRoot { return resolved }
        let resolved = resolveExternalSourcesRoot()
        _resolvedExternalSourcesRoot = resolved
        return resolved
    }

    private static func resolveExternalSourcesRoot() -> String? {
        guard PrefsCache.expansionsAtCacheLocation, let root = expansionsRootCandidate else { return nil }
        guard isAvailable else {
            debugLog("💽 Expansions root \(root) hidden — cache location unavailable (image not attached)")
            return nil
        }
        guard FileManager.default.fileExists(atPath: root) else {
            debugLog("💽 Expansions root \(root) does not exist yet — nothing to scan")
            return nil
        }
        debugLog("💽 Expansions at \(root)")
        return root
    }

    /// Every root to scan for source folders, default root first (it wins
    /// on name collisions).
    static var sourcesRoots: [String] {
        var roots = [defaultSourcesRoot]
        if let external = externalSourcesRoot {
            roots.append(external)
        }
        return roots
    }

    /// Invalidate the memoized external root (settings change, drive
    /// mount/unmount).
    static func invalidateSourcesRoots() {
        memoLock.lock(); defer { memoLock.unlock() }
        _resolvedExternalSourcesRoot = nil
    }
    /**
     Returns Aerial's thumbnail cache path, creating it if needed.

     Always returns `/Users/Shared/Aerial/Thumbnails/` across all macOS versions.

     - Note: Returns `/` on failure (extremely rare).
     */
    static let thumbnailsPath: String = {
        let path = Cache.supportPath.appending("/Thumbnails")

        if FileManager.default.fileExists(atPath: path as String) {
            return path
        } else {
            do {
                try FileManager.default.createDirectory(atPath: path,
                                                withIntermediateDirectories: true, attributes: nil)
                return path
            } catch let error {
                errorLog("FATAL : Couldn't create Thumbnails directory in Aerial's AppSupport directory: \(error)")
                return "/"
            }
        }
    }()

    /// This clears the whole cache. User beware !
    static func clearCache() {
        guard isAvailable else {
            debugLog("💽 clearCache skipped — external cache image not attached")
            return
        }
        let pathURL = URL(fileURLWithPath: path)
        do {
            let directoryContent = try FileManager.default.contentsOfDirectory(at: pathURL, includingPropertiesForKeys: nil)
            let videoURLs = directoryContent.filter { $0.pathExtension == "mov" }

            for video in videoURLs {
                try? FileManager.default.removeItem(at: video)
            }
        } catch {
            errorLog("Error during removal of videos in wrong format, please report")
            errorLog(error.localizedDescription)
        }
    }

    static func clearNonCacheableSources() {
        // Then we need to look at individual online sources
        // let onlineVideos = VideoList.instance.videos.filter({ !$0.source.isCachable })

        for source in SourceList.foundSources.filter({!$0.isCachable}) {
            let pathSource = URL(fileURLWithPath: source.folderPath)
            if FileManager.default.fileExists(atPath: pathSource.path) {
                do {
                    let directoryContent = try FileManager.default.contentsOfDirectory(at: pathSource, includingPropertiesForKeys: nil)

                    let videoURLs = directoryContent.filter { $0.pathExtension == "mov" }

                    for video in videoURLs {
                        debugLog("Removing file : \(video)")
                        try? FileManager.default.removeItem(at: video)
                    }

                } catch {
                    errorLog("Error during removing of videos in wrong format, please report")
                    errorLog(error.localizedDescription)
                }
            }
        }

    }

    // Set by Companion at startup. The wallpaper status monitor is app-only.
    nonisolated(unsafe) static var nowPlayingProvider: () -> Set<String> = { [] }

    // MARK: - About the cache

    /**
     Do we still have a bit of free space (0.5 GB)

     Returns `true` unconditionally when `PrefsCache.unlimitedCache` is set,
     so eviction paths short-circuit and `freeCache()` becomes a no-op.
     */
    static func hasSomeFreeSpace() -> Bool {
        if PrefsCache.unlimitedCache { return true }
        return size() < PrefsCache.cacheLimit - 0.5
    }

    /**
     Returns the cache size in GB as a string (eg. 5.1 GB)
     */
    static func sizeString() -> String {
        let pathURL = Foundation.URL(fileURLWithPath: path)

        // check if the url is a directory
        if (try? pathURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let folderSize = shallowAllocatedSize(of: pathURL)
            let byteCountFormatter =  ByteCountFormatter()
            byteCountFormatter.allowedUnits = .useGB
            byteCountFormatter.countStyle = .file
            byteCountFormatter.allowsNonnumericFormatting = false   // "0 GB", not "Zero KB"
            let sizeToDisplay = byteCountFormatter.string(for: folderSize) ?? ""
            return sizeToDisplay
        }

        // In case it fails somehow
        return String(localized: "No cache found")
    }

    // MARK: - Helpers

    struct FileSizes {
        fileprivate let sizes: [String: Int]
        fileprivate let caseSensitive: Bool

        /// Directory enumeration can return a resolved folder path even when the
        /// user's cache path contains a symlink. Keep the filename itself intact:
        /// replacing a symlink unlinks the link, not the file it points to.
        fileprivate func cacheFileKey(_ path: String) -> String {
            let url = URL(fileURLWithPath: path)
            let key = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
            return caseSensitive ? key : key.lowercased()
        }

        subscript(path: String) -> Int? { sizes[cacheFileKey(path)] }

        var bytes: Int { sizes.values.reduce(0, +) }

        var averageVideoBytes: Int? {
            let movies = sizes.filter { URL(fileURLWithPath: $0.key).pathExtension == "mov" }
            return movies.isEmpty ? nil : movies.values.reduce(0, +) / movies.count
        }
    }

    private static func usesCaseSensitiveNames(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
    }

    /// Allocated bytes of the regular files directly inside `url`. The
    /// cache folder is flat (`.mov` files); subfolders such as
    /// `Expansions/` beside a custom cache are NOT part of the cache and
    /// must not count against its budget (`hasSomeFreeSpace` would
    /// otherwise evict cacheable videos to make room for packs it can
    /// never reclaim). Matches `clearCache` / the reaper, both shallow.
    private static func shallowFileSizes(of url: URL, requiringComplete: Bool = true, caseSensitive: Bool? = nil) -> FileSizes? {
        let folder = url.resolvingSymlinksInPath()
        let sensitive = caseSensitive ?? usesCaseSensitiveNames(folder)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        let entries: [URL]
        do {
            // Follow a symlinked cache root for admission. Keep the existing
            // best-effort enumeration used by the manual trim.
            entries = try FileManager.default.contentsOfDirectory(
                at: requiringComplete ? folder : url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
            )
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return FileSizes(sizes: [:], caseSensitive: sensitive)
        } catch {
            return nil
        }
        var files: [String: Int] = [:]
        for entry in entries {
            let values: URLResourceValues?
            do {
                values = try entry.resourceValues(forKeys: keys)
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                continue
            } catch {
                values = nil
            }
            if values?.isRegularFile == false { continue }
            guard values?.isRegularFile == true, let bytes = values?.totalFileAllocatedSize else {
                if requiringComplete { return nil }
                continue
            }
            let path = folder.appendingPathComponent(entry.lastPathComponent).path
            files[sensitive ? path : path.lowercased()] = bytes
        }
        return FileSizes(sizes: files, caseSensitive: sensitive)
    }

    private static func shallowAllocatedSize(of url: URL) -> Int {
        shallowFileSizes(of: url, requiringComplete: false)?.bytes ?? 0
    }

    /// Use one directory snapshot for both the queue budget and its estimate.
    static func budgetUsage() -> FileSizes? {
        shallowFileSizes(of: URL(fileURLWithPath: path))
    }

    /**
     Returns cache size in GB
     */
    static func size() -> Double {
        let pathURL = URL(fileURLWithPath: path)

        // check if the url is a directory
        if (try? pathURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let folderSize = shallowAllocatedSize(of: pathURL)

            return Double(folderSize) / 1000000000
        }

        return 0
    }

    static func getDirectorySize(directory: String) -> Double {
        if FileManager.default.fileExists(atPath: directory) {
            let pathURL = URL(fileURLWithPath: directory)

            // check if the url is a directory
            if (try? pathURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                var folderSize = 0
                (FileManager.default.enumerator(at: pathURL, includingPropertiesForKeys: nil)?.allObjects as? [URL])?.lazy.forEach {
                    folderSize += (try? $0.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0
                }

                return Double(folderSize) / 1000000000
            }

            return 0
        } else {
            return 0
        }
    }

    /// Total size of the installed Expansion packs (their own folders,
    /// beside the cache). Never part of the cache budget — see
    /// `hasSomeFreeSpace()`, which compares the cache folder alone.
    static func packsSize() -> Double {
        var totalSize: Double = 0
        for source in SourceList.foundSources where source.isExpansionPack {
            totalSize += getDirectorySize(directory: source.folderPath)
        }

        return totalSize
    }

    /**
    Can we safely use network ?
    
    Depending on user's settings, they may not be on a trusted network.
    - Note: If a user disabled cache management (full manual mode), this will always be true.
    */
    static func canNetwork() -> Bool {
        if !PrefsCache.enableManagement {
            return true
        }

        if PrefsCache.restrictOnWiFi {
            // If we are not connected to WiFi we allow
            if Cache.ssid == "" || PrefsCache.allowedNetworks.contains(ssid) {
                return true
            } else {
                return false
            }
        } else {
            return true
        }
    }

    // MARK: - Eviction

    /// Cached videos of DISABLED cacheable sources, favourites excluded.
    /// `VideoList` only loads enabled sources, so without this pass those
    /// files were invisible to every evictor and never aged out, while the
    /// orphan reaper deleted them as unreferenced. Decided 2026-10-13:
    /// unticking a source keeps its downloads (the reaper's keep-set now
    /// covers them) and they are the first thing rotation and trim reclaim.
    static func disabledSourceCachedVideos() -> [AerialVideo] {
        SourceList.list
            .filter { $0.isCachable && !$0.isEnabled() && $0.type != .local && $0.type != .live && $0.isCached() }
            .flatMap { $0.getVideos(dedupingAgainst: []) }
            .filter { $0.isAvailableOffline && !PrefsVideos.favorites.contains($0.id) }
    }

    /// Cached videos that are safe to evict — from a cacheable source and
    /// not a favourite. Disabled-source videos first (the first tier of
    /// every evictor), then oldest file first (creation date). `cutoff`
    /// restricts the list to files older than that date (the Replace
    /// cadence); nil means every candidate, which is what a manual trim
    /// needs. Hidden videos are included (they go next in every evictor).
    /// Videos in any user playlist are never candidates, like favourites:
    /// nothing re-downloads what a playlist lost except the coordinator's
    /// active-playlist pass, and a playlist with no cached entry plays
    /// random videos instead.
    static func evictionCandidates(olderThan cutoff: Date?) -> [AerialVideo] {
        let disabled = disabledSourceCachedVideos()
        let disabledIds = Set(disabled.map(\.id))
        let allCached = disabled + VideoList.instance.videos.filter {
            $0.isAvailableOffline && $0.source.isCachable && !PrefsVideos.favorites.contains($0.id)
                && !disabledIds.contains($0.id)
        }
        let playlistIds = UserPlaylistIndex.allVideoIds()
        let currentlyCached = allCached.filter { !playlistIds.contains($0.id) }
        if currentlyCached.count != allCached.count {
            debugLog("Cache rotation: keeping \(allCached.count - currentlyCached.count) user-playlist video(s)")
        }
        var dated: [(date: Date, disabled: Bool, video: AerialVideo)] = []
        for video in currentlyCached {
            // A video can vanish between enumeration and stat (another
            // eviction pass, the user clearing the cache, Time Machine
            // pruning) — skip it rather than crash.
            guard let path = VideoCache.cachePath(forVideo: video),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let creationDate = attributes[.creationDate] as? Date
            else { continue }
            if let cutoff, creationDate >= cutoff { continue }
            dated.append((date: creationDate, disabled: disabledIds.contains(video.id), video: video))
        }
        // Stable on equal dates — two downloads finishing in the same
        // second used to collide in a dictionary and one silently vanished.
        return dated.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.disabled != rhs.element.disabled { return lhs.element.disabled }
                return lhs.element.date != rhs.element.date
                    ? lhs.element.date < rhs.element.date
                    : lhs.offset < rhs.offset
            }
            .map(\.element.video)
    }

    /// The Replace-cadence cutoff, or nil for "Never".
    static func rotationCutoffDate(now: Date = Date()) -> Date? {
        switch PrefsCache.cachePeriodicity {
        case .daily: return Calendar.current.date(byAdding: .day, value: -1, to: now)
        case .weekly: return Calendar.current.date(byAdding: .day, value: -7, to: now)
        case .monthly: return Calendar.current.date(byAdding: .month, value: -1, to: now)
        case .never: return nil
        }
    }

    /// A monthly rotation is due one calendar month after the last one
    /// (the same month the cutoff above counts back).
    static func monthlyRotationDue(lastRun: Date?, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard let lastRun else { return true }
        guard let due = calendar.date(byAdding: .month, value: 1, to: lastRun) else { return true }
        return now >= due
    }

    static func outdatedVideos() -> [AerialVideo] {
        guard PrefsCache.enableManagement else {
            return []
        }
        guard isAvailable else {
            debugLog("💽 outdatedVideos skipped — external cache image not attached")
            return []
        }
        guard let cutoffDate = rotationCutoffDate() else {
            return []
        }
        let outdated = evictionCandidates(olderThan: cutoffDate)
        debugLog("Cache rotation: cutoff=\(cutoffDate), \(outdated.count) outdated candidate(s)")
        return outdated
    }

    /// Whether hiding a video lets the rotation delete its file: only a
    /// file this cache downloaded. A video of a source that is not cached
    /// (My Videos, a local folder) plays from the user's own file, and
    /// without this test hiding one had its original deleted at the next
    /// rotation (found by reading, 2026-12-23).
    static func hiddenVideoIsDeleted(isHidden: Bool, sourceIsCachable: Bool, isLive: Bool) -> Bool {
        isHidden && sourceIsCachable && !isLive
    }

    /// Delete every cached video the user hid. Returns the count removed.
    /// Only files inside the cache: see `hiddenVideoIsDeleted`.
    @discardableResult
    static func deleteHiddenCachedVideos() -> Int {
        var removed = 0
        let hidden = PrefsVideos.hidden
        let candidates = VideoList.instance.videos.filter {
            hiddenVideoIsDeleted(isHidden: hidden.contains($0.id), sourceIsCachable: $0.source.isCachable, isLive: $0.isLive)
                && $0.isAvailableOffline
        }
        for video in candidates {
            // The cache's own path, never the source's: a file URL in a
            // cachable source's manifest must not be followed out of the cache.
            guard let path = VideoCache.cachePath(forVideo: video) else { continue }
            debugLog("Deleting hidden video \(video.secondaryName)")
            do {
                try FileManager.default.removeItem(atPath: path)
                removed += 1
            } catch {
                errorLog("Could not delete video : \(video.secondaryName)")
            }
        }
        return removed
    }

    /// Scheduled rotation: hidden videos first, then outdated ones (out of
    /// rotation before in rotation), oldest first, until under the limit.
    /// `protecting` = ids that must survive — the videos on screen right
    /// now (callers read them from the wallpaper status echo).
    ///
    /// Returns how many OUTDATED videos were replaced (hidden-video
    /// deletions are housekeeping, not a rotation): the caller stamps the
    /// cadence only when that is above zero.
    @discardableResult
    static func freeCache(protecting protected: Set<String> = []) -> Int {
        guard PrefsCache.enableManagement else {
            return 0
        }
        guard isAvailable else {
            debugLog("💽 freeCache skipped — external cache image not attached")
            return 0
        }

        // One summary line per rotation pass, on every exit path, so a field
        // log tells "nothing older than the cutoff" from "catalog empty".
        var removed = 0
        defer {
            debugLog("Cache rotation: removed \(removed) video(s), size now \(String(format: "%.1f", size())) GB (limit \(String(format: "%.1f", PrefsCache.cacheLimit)) GB)")
        }

        // Step 1 : Delete hidden videos
        debugLog("Looking for hidden videos to delete...")
        removed += deleteHiddenCachedVideos()

        // We may be good ?
        if hasSomeFreeSpace() {
            return 0
        }

        // Step 2 + 3 : outdated videos, out of rotation first, then the rest
        let evictables = outdatedVideos()
        if evictables.isEmpty {
            debugLog("No outdated videos, we won't delete anything")
            return 0
        }
        let rotated = evict(evictables, protecting: protected, reason: "outdated")
        removed += rotated
        // At this point we can't do more
        return rotated
    }

    /// Two passes over `candidates` (already oldest first): videos out of
    /// the current rotation, then the ones still in rotation, skipping
    /// `protecting`; stops as soon as `hasSomeFreeSpace()`. Returns the
    /// count removed.
    private static func evict(_ candidates: [AerialVideo], protecting protected: Set<String>, reason: String) -> Int {
        var removed = 0
        let inRotation = Set(VideoList.instance.currentRotation().map(\.id))
        debugLog("Looking for \(reason) videos to remove (candidates : \(candidates.count))")
        for pass in 0..<2 {
            for video in candidates {
                if hasSomeFreeSpace() {
                    return removed
                }
                let rotating = inRotation.contains(video.id)
                // First pass spares in-rotation videos; the second takes them.
                if (pass == 0) == rotating {
                    continue
                }
                if protected.contains(video.id) {
                    debugLog("\(video.secondaryName) is currently playing, keeping")
                    continue
                }
                guard let path = VideoCache.cachePath(forVideo: video) else { continue }
                debugLog("Removing \(reason) video \(rotating ? "that was in rotation" : "not in rotation"): \(video.secondaryName)")
                do {
                    try FileManager.default.removeItem(atPath: path)
                    removed += 1
                } catch {
                    errorLog("Could not delete video : \(video.secondaryName)")
                }
            }
        }
        return removed
    }

    // MARK: - Manual trim (Settings → "Trim Cache to Limit")

    struct TrimPlan {
        let videos: [AerialVideo]
        let bytes: Int
        /// The size the trim aims for: the limit minus the same 0.5 GB
        /// headroom `hasSomeFreeSpace()` uses.
        let targetGB: Double
        var isEmpty: Bool { videos.isEmpty }
    }

    /// What a manual trim would delete, without touching disk, so the UI
    /// can say exactly what will go. Same candidate rules as the rotation
    /// (cacheable, not favourite) but no cadence cutoff; hidden first, out
    /// of rotation before in rotation, oldest first; `protecting` never
    /// selected. Empty when unlimited, unavailable, or already under target.
    static func trimPlan(protecting protected: Set<String>) -> TrimPlan {
        let targetGB = PrefsCache.cacheLimit - 0.5
        let empty = TrimPlan(videos: [], bytes: 0, targetGB: targetGB)
        guard !PrefsCache.unlimitedCache, isAvailable else { return empty }
        let currentBytes = shallowAllocatedSize(of: URL(fileURLWithPath: path))
        let targetBytes = Int(max(0, targetGB) * 1_000_000_000)
        guard currentBytes > targetBytes else { return empty }

        let (candidates, byId) = trimCandidates()
        let picked = CacheTrimPlanner.plan(currentBytes: currentBytes, targetBytes: targetBytes,
                                           candidates: candidates, protecting: protected)
        let videos = picked.ids.compactMap { byId[$0] }
        debugLog("Cache trim: plan \(videos.count) video(s) / \(String(format: "%.1f", Double(picked.bytes) / 1e9)) GB (size \(String(format: "%.1f", Double(currentBytes) / 1e9)) GB → target \(String(format: "%.1f", targetGB)) GB, reached=\(picked.reachedTarget))")
        return TrimPlan(videos: videos, bytes: picked.bytes, targetGB: targetGB)
    }

    private static func trimCandidates(in files: FileSizes? = nil, protecting protected: Set<String> = [],
                                       destinationPath: String? = nil) -> ([CacheTrimPlanner.Candidate], [String: AerialVideo]) {
        let hidden = Set(PrefsVideos.hidden)
        let inRotation = Set(VideoList.instance.currentRotation().map(\.id))
        let disabledSource = Set(disabledSourceCachedVideos().map(\.id))
        var byId: [String: AerialVideo] = [:]
        var candidates: [CacheTrimPlanner.Candidate] = []
        let evictables = evictionCandidates(olderThan: nil)
        var excludedPaths = Set<String>()
        if let files {
            if let destinationPath { excludedPaths.insert(files.cacheFileKey(destinationPath)) }
            let keeping = protected.union(PrefsVideos.favorites).union(UserPlaylistIndex.allVideoIds())
            var catalog = VideoList.instance.videos + evictables
            let missing = keeping.subtracting(catalog.map(\.id))
            // Disabled sources and ids merged across manifests may be absent
            // from both lists. Their files can still have an evictable alias.
            if !missing.isEmpty {
                for source in SourceList.list where source.isCached() {
                    catalog += source.getVideos(dedupingAgainst: []).filter { missing.contains($0.id) }
                }
            }
            for video in catalog where keeping.contains(video.id) {
                if let path = VideoCache.cachePath(forVideo: video) { excludedPaths.insert(files.cacheFileKey(path)) }
            }
        }
        for (order, video) in evictables.enumerated() {
            guard let cachePath = VideoCache.cachePath(forVideo: video) else { continue }
            let bytes: Int
            if let files {
                // Legacy files may live beside the cache. Only reclaim files
                // counted in this budget, and count each file and id once.
                let key = files.cacheFileKey(cachePath)
                guard let size = files.sizes[key], byId[video.id] == nil,
                      excludedPaths.insert(key).inserted else { continue }
                bytes = size
            } else {
                guard let size = try? URL(fileURLWithPath: cachePath)
                    .resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize else { continue }
                bytes = size
            }
            byId[video.id] = video
            candidates.append(CacheTrimPlanner.Candidate(
                id: video.id, bytes: bytes,
                isHidden: hidden.contains(video.id), inRotation: inRotation.contains(video.id),
                order: order, isDisabledSource: disabledSource.contains(video.id)
            ))
        }
        return (candidates, byId)
    }

    /// Delete the planned files; returns what was actually removed. The
    /// caller regenerates playlists and notifies; a manual trim deliberately
    /// does NOT stamp `lastRotationRun` (it must not push the scheduled
    /// rotation out by a whole cadence).
    static func applyTrim(_ plan: TrimPlan) -> (removed: Int, bytes: Int) {
        let (removed, bytes) = removeVideos(plan.videos, reason: "Cache trim")
        debugLog("Cache trim: removed \(removed) video(s) / \(String(format: "%.1f", Double(bytes) / 1e9)) GB, size now \(String(format: "%.1f", size())) GB (limit \(String(format: "%.1f", PrefsCache.cacheLimit)) GB)")
        return (removed, bytes)
    }

    private static func removeVideos(_ videos: [AerialVideo], reason: String) -> (removed: Int, bytes: Int) {
        var removed = 0
        var bytes = 0
        for video in videos {
            guard let cachePath = VideoCache.cachePath(forVideo: video) else { continue }
            let size = (try? URL(fileURLWithPath: cachePath)
                .resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
            do {
                try FileManager.default.removeItem(atPath: cachePath)
                removed += 1
                bytes += size
            } catch {
                errorLog("\(reason): could not delete \(video.secondaryName): \(error.localizedDescription)")
            }
        }
        return (removed, bytes)
    }

    // MARK: - Download admission

    /// Whether a finished download of `incomingBytes` may move into the
    /// cache, evicting old videos first if that is what it takes.
    ///
    /// A cache already over its limit (an older build let it overshoot,
    /// or the limit was lowered) is not trimmed here: the download only
    /// has to pay for its own size, so the cache does not grow. Trimming
    /// the overshoot is the user's call (Settings, "Trim Cache to Limit").
    ///
    /// `allowEviction` false: the download is discarded when it does not
    /// fit as is (automatic downloads with Replace = Never).
    static func makeRoom(forIncomingBytes incomingBytes: Int, incomingVideoId: String, protecting protected: Set<String>,
                         destination: URL? = nil, allowEviction: Bool = true) -> Bool {
        guard PrefsCache.enableManagement, !PrefsCache.unlimitedCache else { return true }
        let folder = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let sensitive = usesCaseSensitiveNames(folder)
        let destinationPath = destination?.path ?? VideoList.instance.videos.first { $0.id == incomingVideoId }
            .flatMap { VideoCache.cachePath(forVideo: $0) }
        if let destinationPath {
            let parent = URL(fileURLWithPath: destinationPath).deletingLastPathComponent().resolvingSymlinksInPath().path
            guard sensitive ? parent == folder.path : parent.lowercased() == folder.path.lowercased() else { return true }
        }
        guard let files = shallowFileSizes(of: folder, caseSensitive: sensitive) else {
            errorLog("Cache admission: could not measure cache for \(incomingVideoId) — discarded")
            return false
        }
        let sizeBytes = files.bytes
        let currentBytes = sizeBytes - (destinationPath.flatMap { files[$0] } ?? 0)
        let limitBytes = Int(PrefsCache.cacheLimit * 1_000_000_000)
        func usage(_ bytes: Int) -> String {
            "size now \(String(format: "%.1f", Double(bytes) / 1e9)) GB, limit \(String(format: "%.1f", PrefsCache.cacheLimit)) GB"
        }
        // Remember what was refused: the coordinator would otherwise
        // fetch the same sizes again only to discard them here.
        func discard(_ bytes: Int, why: String = "no room") -> Bool {
            noteRefusedDownload(id: incomingVideoId, bytes: incomingBytes, limitBytes: limitBytes)
            debugLog("Cache admission: \(why) for \(incomingVideoId) (\(String(format: "%.2f", Double(incomingBytes) / 1e9)) GB, \(usage(bytes))) — discarded")
            return false
        }
        func admit() -> Bool {
            noteAdmittedDownload(id: incomingVideoId)
            return true
        }
        guard incomingBytes <= limitBytes else { return discard(sizeBytes, why: "larger than the limit, no room") }
        if currentBytes <= limitBytes - incomingBytes { return admit() }
        guard allowEviction else { return discard(sizeBytes, why: "Replace is Never, nothing evicted") }

        let keeping = protected.union([incomingVideoId])
        let (candidates, byId) = trimCandidates(in: files, protecting: keeping, destinationPath: destinationPath)
        let plan = CacheAdmissionPlanner.plan(currentBytes: currentBytes, incomingBytes: incomingBytes, limitBytes: limitBytes,
                                              candidates: candidates, protecting: keeping)
        guard plan.admitted else { return discard(sizeBytes) }
        let removed = removeVideos(plan.ids.compactMap { byId[$0] }, reason: "Cache admission")

        // An unlink may have failed, or the file being replaced may have
        // disappeared during eviction. Only credit what is on disk now.
        guard let remaining = shallowFileSizes(of: folder, caseSensitive: sensitive) else {
            errorLog("Cache admission: could not measure cache after eviction for \(incomingVideoId) — discarded")
            return false
        }
        let sizeNow = remaining.bytes
        let replacing = destinationPath.flatMap { remaining[$0] } ?? 0
        guard sizeNow - replacing <= CacheAdmissionPlanner.ceiling(currentBytes: currentBytes, limitBytes: limitBytes) - incomingBytes else {
            return discard(sizeNow)
        }
        debugLog("Cache admission: evicted \(removed.removed) video(s) / \(String(format: "%.1f", Double(removed.bytes) / 1e9)) GB to admit \(incomingVideoId) (\(usage(sizeNow)))")
        return admit()
    }

    // MARK: - Refused downloads

    private static let refusalLock = NSLock()
    nonisolated(unsafe) private static var refusals = CacheRefusalMemory()   // refusalLock

    private static func noteRefusedDownload(id: String, bytes: Int, limitBytes: Int) {
        refusalLock.lock(); defer { refusalLock.unlock() }
        refusals.refused(id: id, bytes: bytes, limitBytes: limitBytes)
    }

    private static func noteAdmittedDownload(id: String) {
        refusalLock.lock(); defer { refusalLock.unlock() }
        refusals.admitted(id: id)
    }

    /// The size to reserve for a download of `id` whose size is not known:
    /// `average` (the cached videos'), raised by what the cache refused
    /// since it last admitted a download. See `CacheRefusalMemory`.
    static func downloadEstimate(for id: String, average: Int) -> Int {
        refusalLock.lock(); defer { refusalLock.unlock() }
        return refusals.estimate(for: id, average: average)
    }

}

/// Pure "what to delete" for a manual cache trim — no filesystem, no
/// singletons, so it can be unit tested. Tiers: disabled-source videos
/// first, then hidden, then out of rotation, then in rotation; oldest
/// first within a tier (`order` is the caller's oldest-first rank);
/// protected ids never selected; stops once the projected size is under
/// the target.
enum CacheTrimPlanner {
    struct Candidate {
        let id: String
        let bytes: Int
        let isHidden: Bool
        let inRotation: Bool
        let order: Int
        /// Downloaded for a source the user has since unticked. Reclaimed
        /// before anything else (decided 2026-10-13).
        var isDisabledSource: Bool = false
    }

    struct Result: Equatable {
        let ids: [String]
        let bytes: Int
        /// False when every eligible candidate was taken and the size is
        /// still above the target (everything else is protected).
        let reachedTarget: Bool
    }

    static func plan(currentBytes: Int, targetBytes: Int, candidates: [Candidate], protecting: Set<String>) -> Result {
        guard currentBytes > targetBytes else {
            return Result(ids: [], bytes: 0, reachedTarget: true)
        }
        let eligible = candidates.filter { !protecting.contains($0.id) }
        let tiers: [[Candidate]] = [
            eligible.filter { $0.isDisabledSource },
            eligible.filter { !$0.isDisabledSource && $0.isHidden },
            eligible.filter { !$0.isDisabledSource && !$0.isHidden && !$0.inRotation },
            eligible.filter { !$0.isDisabledSource && !$0.isHidden && $0.inRotation },
        ].map { tier in tier.sorted { $0.order < $1.order } }

        var remaining = currentBytes
        var ids: [String] = []
        var freed = 0
        for tier in tiers {
            for candidate in tier where remaining > targetBytes {
                ids.append(candidate.id)
                freed += candidate.bytes
                remaining -= candidate.bytes
            }
        }
        return Result(ids: ids, bytes: freed, reachedTarget: remaining <= targetBytes)
    }
}

/// A download is admitted only if its entire file fits after eviction.
enum CacheAdmissionPlanner {
    struct Result: Equatable {
        let ids: [String]
        let bytes: Int
        let admitted: Bool
    }

    static func plan(currentBytes: Int, incomingBytes: Int, limitBytes: Int,
                     candidates: [CacheTrimPlanner.Candidate], protecting: Set<String>) -> Result {
        let rejected = Result(ids: [], bytes: 0, admitted: false)
        guard incomingBytes <= limitBytes else { return rejected }
        let target = ceiling(currentBytes: currentBytes, limitBytes: limitBytes) - incomingBytes
        let trim = CacheTrimPlanner.plan(currentBytes: currentBytes, targetBytes: target,
                                         candidates: candidates, protecting: protecting)
        guard trim.reachedTarget else { return rejected }
        return Result(ids: trim.ids, bytes: trim.bytes, admitted: true)
    }

    /// What the cache may weigh once a download has landed: its limit,
    /// or its current size when it is already over. An over-limit cache
    /// must not grow, and is not trimmed back to the limit either: one
    /// download must not delete gigabytes the user never agreed to lose.
    static func ceiling(currentBytes: Int, limitBytes: Int) -> Int {
        max(limitBytes, currentBytes)
    }

    static func canQueue(currentBytes: Int, pendingBytes: Int, estimateBytes: Int, limitBytes: Int) -> Bool {
        guard currentBytes <= limitBytes, pendingBytes <= limitBytes - currentBytes else { return false }
        return estimateBytes <= limitBytes - currentBytes - pendingBytes
    }

    static func canQueueAfterEvicting(currentBytes: Int, victimBytes: Int, pendingBytes: Int,
                                      estimateBytes: Int, limitBytes: Int) -> Bool {
        guard victimBytes > 0, victimBytes <= currentBytes else { return false }
        // Over the limit, no single eviction brings the cache back under
        // it, and a selection with nothing to play can't wait for that.
        // One eviction pays for the download; the landing check then
        // keeps the cache from growing (`ceiling`).
        if currentBytes > limitBytes {
            return estimateBytes <= limitBytes && pendingBytes <= limitBytes - estimateBytes
        }
        return canQueue(currentBytes: currentBytes - victimBytes, pendingBytes: pendingBytes,
                        estimateBytes: estimateBytes, limitBytes: limitBytes)
    }
}

/// What the cache refused at landing, so the same bytes are not fetched
/// again only to be discarded: sizes are unknown before a download, and
/// nothing else stops the hourly fill from trying another video of the
/// same size while the cache has not changed. Pure, unit tested.
struct CacheRefusalMemory {
    /// The size of each refused video, now known.
    private(set) var sizes: [String: Int] = [:]
    /// The largest refused size since the last admitted download. A video
    /// larger than the whole limit says nothing about the others.
    private(set) var floor = 0

    mutating func refused(id: String, bytes: Int, limitBytes: Int) {
        sizes[id] = bytes
        if bytes <= limitBytes { floor = max(floor, bytes) }
    }

    /// The cache changed: whatever was refused before may fit now.
    mutating func admitted(id: String) {
        sizes[id] = nil
        floor = 0
    }

    func estimate(for id: String, average: Int) -> Int {
        sizes[id] ?? max(average, floor)
    }
}

#if COMPANION_APP
extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let divisor = pow(10.0, Double(places))
        return (self * divisor).rounded() / divisor
    }
}
#endif
