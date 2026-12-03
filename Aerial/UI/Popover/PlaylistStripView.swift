//
//  PlaylistStripView.swift
//  Aerial Companion
//
//  Playlist section with toggle between horizontal strip and vertical list modes.
//  Persists the user's view mode preference across launches.
//

import SwiftUI
import Combine

struct PlaylistSectionView: View {
    @ObservedObject var playbackManager: PlaybackManager
    /// Which playlist this section reflects. `.popover` follows the
    /// menubar's effective screen (default — unchanged behavior); `.screen`
    /// pins it to a specific display (Dashboard mini-player cards).
    var scope: PlaybackScope = .popover
    /// Dashboard cards suppress the embedded global speed slider (speed
    /// lives in the recap strip); the menubar popover keeps it.
    var showsSpeedSlider: Bool = true
    @StateObject private var downloadTracker = DownloadTracker.shared
    @State private var entries: [PlaylistEntry] = []
    @State private var uncachedEntries: [PlaylistEntry] = []
    @State private var currentIdx: Int = 0
    @State private var thumbnails: [String: NSImage] = [:]
    @State private var listMode: Bool = Preferences.playlistListMode
    @State private var cycleMode: PlaylistCycleMode = Preferences.playlistMode
    @State private var displayToPlaylistIndex: [Int: Int] = [:]
    @State private var videoById: [String: AerialVideo] = [:]
    /// Held in state (refreshed by `reload()`) so the .contextMenu
    /// snapshot never serves a stale playlist list.
    @State private var userPlaylists: [UserPlaylistSummary] = []
    @State private var pendingCacheDelete: PendingCacheDelete?
    /// Live feeds the wallpaper is skipping: feed id → when it tries
    /// again. From the extension's status file.
    @State private var feedDownUntil: [String: Date] = [:]
    /// YouTube feeds with no playable URL because their resolve keeps
    /// failing: feed id → hint. From `LiveFeedManager`.
    @State private var unresolvedFeeds: [String: String] = [:]

    var body: some View {
        VStack(spacing: 4) {
            if entries.isEmpty && uncachedEntries.isEmpty {
                emptyState
            } else {
                HStack {
                    cycleModeIndicator
                    timeFilterIndicator
                    if !listMode {
                        directionIndicator
                    }
                    Spacer()
                    viewModeToggle
                }.padding(4)
            

                if listMode {
                    PlaylistListView(
                        entries: entries,
                        uncachedEntries: uncachedEntries,
                        currentIdx: currentIdx,
                        thumbnails: thumbnails,
                        feedDownUntil: feedDownUntil,
                        unresolvedFeeds: unresolvedFeeds,
                        playbackManager: playbackManager,
                        downloadTracker: downloadTracker,
                        onTapEntry: { tapEntry(index: $0) },
                        onDownload: { downloadEntry(videoId: $0) },
                        contextMenu: { videoMenu(for: $0) }
                    )
                } else {
                    thumbnailStrip
                }
            }

            if showsSpeedSlider {
                SpeedSliderView(speed: Binding(
                    get: { playbackManager.globalSpeed },
                    set: { playbackManager.globalSpeed = $0 }
                ))
                .padding(.top, 4)
            }
        }
        .videoCacheDeleteAlert($pendingCacheDelete) { reload() }
        .onAppear { reload(); reloadUnresolvedFeeds() }
        .onReceive(NotificationCenter.default.publisher(for: LiveFeedManager.didChangeNotification)) { _ in
            reloadUnresolvedFeeds()
        }
        // Only the retry map, de-duplicated — the status file is rewritten
        // every 30 s and must not redraw the playlist each time.
        .onReceive(WallpaperStatusMonitor.shared.$status
            .map { $0?.unavailableLiveFeedsRetryAt ?? [:] }
            .removeDuplicates()) { feedDownUntil = LiveFeedDownMessage.pending($0) }
        .onChange(of: playbackManager.popoverScreenUUID) { _ in
            // Only the popover scope follows the active screen; a pinned
            // `.screen` scope ignores popover navigation.
            if case .popover = scope { reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: PlaylistManager.playlistDidChangeNotification)) { _ in
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: TimeAdaptationCoordinator.didChangeNotification)) { _ in
            // The strip filters entries by the current slice.
            reload()
        }
        .onReceive(downloadTracker.$downloadingVideoIds) { _ in
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: DownloadCoordinator.downloadDidCompleteNotification)) { _ in
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: UserPlaylistManager.didChangeNotification)) { _ in
            // Reload active user playlist from disk if it changed
            PlaylistManager.shared.reloadActiveUserPlaylistIfNeeded(for: scopeScreenUUID)
            reload()
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        HStack(spacing: 8) {
            ProgressView()
                .scaleEffect(0.7)
            Text("Building playlist...")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(height: 68)
    }

    // MARK: - Cycle Mode Indicator

    private var cycleModeIndicator: some View {
        Group {
            if entries.count <= 1 {
                // Single video: static repeat.1 icon
                Image(systemName: "repeat.1")
                    .font(.system(size: 14))
                    .foregroundColor(.secondary.opacity(0.5))
            } else {
                // 2+ videos: loop / shuffle / repeat-one selector
                HStack(spacing: 4) {
                    cycleModeButton(.loop, icon: "repeat",
                                    help: "Loop: replays the same order.",
                                    label: String(localized: "Loop"))
                    cycleModeButton(.shuffle, icon: "shuffle",
                                    help: "Shuffle: plays in a random order, reshuffled now and on each loop.",
                                    label: String(localized: "Shuffle"))
                    cycleModeButton(.repeatOne, icon: "repeat.1",
                                    help: "Loop One: keeps replaying the current video.",
                                    label: String(localized: "Loop One"))
                }
            }
        }
    }

    private func cycleModeButton(_ mode: PlaylistCycleMode, icon: String,
                                 help: LocalizedStringKey, label: String) -> some View {
        Button(action: {
            guard cycleMode != mode else { return }
            cycleMode = mode
            PlaylistManager.shared.setPlaybackMode(mode)
        }) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundColor(cycleMode == mode ? .aerial : .secondary.opacity(0.5))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(help)
        .accessibilityLabel(cycleMode == mode ? "\(label) on" : label)
        .accessibilityAddTraits(cycleMode == mode ? .isSelected : [])
    }

    // MARK: - Time Filter Indicator

    private var timeFilterIndicator: some View {
        Group {
            let (isRestricted, restrictTo) = TimeManagement.sharedInstance.shouldRestrictPlaybackToDayNightVideo()
            if isRestricted {
                let next = nextTimeSlice(restrictTo)
                HStack(spacing: 3) {
                    Image(systemName: timeOfDayIcon(restrictTo))
                        .font(.system(size: 14))
                        .foregroundColor(.aerial)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundColor(.secondary.opacity(0.5))
                    Image(systemName: timeOfDayIcon(next))
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)
                    if let transitionDate = TimeManagement.sharedInstance.nextTransitionDate() {
                        Text("in \(timeRemainingString(until: transitionDate))")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                }
                .help("\(restrictTo.capitalized) → \(next) in \(TimeManagement.sharedInstance.nextTransitionDate().map { timeRemainingString(until: $0) } ?? "...")")
            }
        }
    }

    private func timeOfDayIcon(_ timeSlice: String) -> String {
        switch timeSlice {
        case "night":
            return "moon.fill"
        case "sunrise":
            return "sunrise.fill"
        case "sunset":
            return "sunset.fill"
        default:
            return "sun.max.fill"
        }
    }

    // MARK: - Direction Indicator

    private var directionIndicator: some View {
        HStack(spacing: 3) {
            Image(systemName: "chevron.backward")
            Image(systemName: "circle.fill")
                .font(.system(size: 5))
            Image(systemName: "chevron.forward")
        }
        .font(.system(size: 9, weight: .medium))
        .foregroundColor(.secondary.opacity(0.45))
    }

    // MARK: - View Mode Toggle

    private var viewModeToggle: some View {
        HStack(spacing: 4) {
            Button(action: {
                listMode = false
                Preferences.playlistListMode = false
            }) {
                Image(systemName: "rectangle.split.1x2.fill")
                    .font(.system(size: 14))
                    .foregroundColor(listMode ? .secondary.opacity(0.5) : .aerial)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Show the playlist as a thumbnail strip")
            .accessibilityLabel("Show the playlist as a thumbnail strip")

            Button(action: {
                listMode = true
                Preferences.playlistListMode = true
            }) {
                Image(systemName: "list.bullet")
                    .font(.system(size: 14))
                    .foregroundColor(listMode ? .aerial : .secondary.opacity(0.5))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Show the playlist as a list")
            .accessibilityLabel("Show the playlist as a list")
        }
    }

    // MARK: - Thumbnail Strip

    private var thumbnailStrip: some View {
        GeometryReader { geo in
            let sidePadding = max(0, (geo.size.width - 96) / 2)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                            playlistThumbnail(entry: entry, index: index)
                                .id(index)
                        }
                        ForEach(Array(uncachedEntries.enumerated()), id: \.offset) { _, entry in
                            uncachedThumbnail(entry: entry)
                                .id("dl-\(entry.videoId)")
                        }
                    }
                    .padding(.horizontal, sidePadding)
                    .padding(.vertical, 2)
                }
                .onChange(of: currentIdx) { newIndex in
                    guard newIndex >= 0 && newIndex < entries.count else { return }
                    withAnimation(.easeInOut(duration: 0.3)) {
                        proxy.scrollTo(newIndex, anchor: .center)
                    }
                }
                .onChange(of: entries.count) { newCount in
                    // Same shrink rescue as PlaylistListView: a deep
                    // horizontal offset outlives a smaller playlist.
                    guard newCount > 0 else { return }
                    DispatchQueue.main.async {
                        proxy.scrollTo(min(max(currentIdx, 0), newCount - 1), anchor: .center)
                    }
                }
                .onAppear {
                    // Scroll to current on appear
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [entries, currentIdx] in
                        guard currentIdx >= 0 && currentIdx < entries.count else { return }
                        proxy.scrollTo(currentIdx, anchor: .center)
                    }
                }
            }
        }
        .frame(height: 68)
        // Group the strip as a single VO container with a summary
        // label, so VoiceOver users can step into it intentionally
        // instead of having every thumbnail announced as the user
        // walks the popover.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(playlistAccessibilityLabel)
    }

    private var playlistAccessibilityLabel: String {
        let total = entries.count + uncachedEntries.count
        if total == 0 { return String(localized: "Playlist, empty") }
        if total == 1 { return String(localized: "Playlist, 1 video") }
        return String(localized: "Playlist, \(total) videos")
    }

    // MARK: - Individual Thumbnail

    private func playlistThumbnail(entry: PlaylistEntry, index: Int) -> some View {
        let isCurrent = index == currentIdx

        return VStack(spacing: 2) {
            ZStack(alignment: .leading) {
                // Thumbnail image
                if let thumb = thumbnails[entry.videoId] {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 96, height: 54)
                        .clipped()
                        .cornerRadius(4)
                } else {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.15))
                        .frame(width: 96, height: 54)
                        .cornerRadius(4)
                        .overlay(
                            Image(systemName: "film")
                                .foregroundColor(.secondary.opacity(0.4))
                                .font(.system(size: 14))
                        )
                }

                // Progress bar on the current video — 6 pt tall strip
                // pinned to the bottom edge, fills left → right per
                // `playbackProgress`. Faint Aerial-color track behind the
                // fill keeps it visible at low progress against a dark
                // thumbnail. Driven by PlaybackManager's 1 Hz refresh,
                // which interpolates the extension's status echo
                // (position + elapsed × rate); persisted timestamp as
                // fallback when the extension isn't running.
                if isCurrent {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        PlaybackProgressBar(width: 96)
                    }
                    .frame(width: 96, height: 54)
                    .allowsHitTesting(false)
                }

                // Pause/play toggle overlay on current thumbnail.
                // Visual states: battery-paused (battery icon),
                // thermal/LPM-paused (thermometer/bolt icon),
                // user-paused (play icon), playing (pause icon).
                if isCurrent {
                    let isBatteryPaused = playbackManager.isBatteryPaused
                    let thermalCause = playbackManager.thermalPauseCause
                    let isCameraPaused = playbackManager.isCameraPaused
                    let icon: String = isBatteryPaused
                        ? "battery.25percent"
                        : thermalCause == .thermalPressure ? "thermometer.medium"
                        : thermalCause == .lowPowerMode ? "bolt.circle"
                        : isCameraPaused ? "video.fill"
                        : (playbackManager.isPaused ? "play.fill" : "pause.fill")
                    let label: String = isBatteryPaused
                        ? String(localized: "Resume (paused on battery)")
                        : thermalCause == .thermalPressure ? String(localized: "Resume (paused — thermal pressure)")
                        : thermalCause == .lowPowerMode ? String(localized: "Resume (paused — Low Power Mode)")
                        : isCameraPaused ? String(localized: "Resume (paused — camera in use)")
                        : (playbackManager.isPaused ? String(localized: "Resume") : String(localized: "Pause"))
                    Button(action: { playbackManager.togglePause() }) {
                        Image(systemName: icon)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.black.opacity(0.5)))
                    }
                    .buttonStyle(.borderless)
                    .frame(width: 96, height: 54)
                    .help(label)
                    .accessibilityLabel(label)
                    .keyboardShortcut(.space, modifiers: [])
                }

                // A live feed the wallpaper is skipping: badge + tooltip
                // (the strip has no room for the sentence itself).
                if let message = feedWarning(for: entry) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                        .padding(3)
                        .background(Circle().fill(Color.black.opacity(0.55)))
                        .frame(width: 96, height: 54, alignment: .topTrailing)
                        .padding(.top, 2)
                        .help(message)
                        .accessibilityLabel(message)
                }
            }
            .shadow(color: isCurrent ? Color.aerial.opacity(0.3) : .clear, radius: 4)

            // Label
            Text(entry.secondaryName.isEmpty ? entry.videoName : entry.secondaryName)
                .font(.system(size: 9))
                .foregroundColor(isCurrent ? .primary : .secondary)
                .lineLimit(1)
                .frame(width: 96)
        }
        .onTapGesture {
            guard !isCurrent else { return }
            tapEntry(index: index)
        }
        .contextMenu { videoMenu(for: entry) }
        // Each thumbnail is announced as a single VO element with
        // position context; the play/pause overlay button keeps its
        // own label so it remains separately reachable.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(thumbnailAccessibilityLabel(entry: entry, index: index))
        .accessibilityAddTraits(isCurrent ? [.isSelected, .isButton] : .isButton)
    }

    /// Strip tooltip for a live entry in trouble: the wallpaper is skipping
    /// it, or its YouTube URL can't be resolved.
    private func feedWarning(for entry: PlaylistEntry) -> String? {
        if let retryAt = feedDownUntil[entry.videoId], retryAt > Date() {
            return LiveFeedDownMessage.text(retryAt: retryAt)
        }
        if let hint = unresolvedFeeds[entry.videoId] {
            return "\(LiveFeedDownMessage.cannotResolve). \(hint)"
        }
        return nil
    }

    private func reloadUnresolvedFeeds() {
        var map: [String: String] = [:]
        for feed in LiveFeedManager.shared.allFeeds() where feed.kind == .youtube {
            guard feed.resolvedURL == nil, let error = feed.lastResolveError, !error.isEmpty else { continue }
            map[feed.id.uuidString] = LiveFeedResolver.hint(for: error)
        }
        if map != unresolvedFeeds { unresolvedFeeds = map }
    }

    private func thumbnailAccessibilityLabel(entry: PlaylistEntry, index: Int) -> String {
        let title = entry.secondaryName.isEmpty ? entry.videoName : entry.secondaryName
        let total = entries.count
        if total <= 1 { return title }
        return String(localized: "\(title), \(index + 1) of \(total)")
    }

    // MARK: - Uncached Thumbnail

    private func uncachedThumbnail(entry: PlaylistEntry) -> some View {
        let dlState = downloadTracker.state(for: entry.videoId)

        return VStack(spacing: 2) {
            ZStack {
                // Thumbnail image (dimmed)
                if let thumb = thumbnails[entry.videoId] {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 96, height: 54)
                        .clipped()
                        .cornerRadius(4)
                } else {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.15))
                        .frame(width: 96, height: 54)
                        .cornerRadius(4)
                }

                // Dark scrim
                Rectangle()
                    .fill(Color.black.opacity(0.4))
                    .frame(width: 96, height: 54)
                    .cornerRadius(4)

                // Badge overlay
                switch dlState {
                case .downloading(let progress):
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.3), lineWidth: 2)
                            .frame(width: 28, height: 28)
                        Circle()
                            .trim(from: 0, to: progress)
                            .stroke(Color.aerial, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .frame(width: 28, height: 28)
                            .rotationEffect(.degrees(-90))
                        Image(systemName: "arrow.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                    }
                case .queued:
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.white.opacity(0.8))
                case .none:
                    Button(action: { downloadEntry(videoId: entry.videoId) }) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 22))
                            .foregroundColor(.white.opacity(0.8))
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Download this video")
                    .accessibilityLabel("Download this video")
                }
            }
            .opacity(0.6)

            // Label
            Text(entry.secondaryName.isEmpty ? entry.videoName : entry.secondaryName)
                .font(.system(size: 9))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 96)
        }
        .contextMenu { videoMenu(for: entry) }
        // Combine the dimmed thumbnail + label as one VO node and
        // surface "not downloaded yet" so users understand why these
        // entries can't be activated.
        .accessibilityElement(children: .combine)
        .accessibilityLabel({
            let title = entry.secondaryName.isEmpty ? entry.videoName : entry.secondaryName
            return String(localized: "\(title), not downloaded")
        }())
    }

    // MARK: - Actions

    private func tapEntry(index: Int) {
        let playlistIndex = displayToPlaylistIndex[index] ?? index
        PlaylistManager.shared.setCurrentIndex(playlistIndex, for: scopeScreenUUID)
        // Route the jump to the wallpaper extension (the player).
        playbackManager.skipTo(playlistIndex: playlistIndex, screenUUID: scopeScreenUUID)
    }

    private func downloadEntry(videoId: String) {
        downloadTracker.queueDownload(videoId: videoId)
    }

    /// The shared right-click menu for one entry (no multi-selection here).
    @ViewBuilder
    private func videoMenu(for entry: PlaylistEntry) -> some View {
        if let video = videoById[entry.videoId] {
            VideoContextMenu(
                videos: [video],
                userPlaylists: userPlaylists,
                pendingCacheDelete: $pendingCacheDelete,
                onChange: { reload() }
            )
        }
    }

    // MARK: - Data Loading

    /// The screen this section's queries resolve against. `.popover`
    /// tracks the menubar's effective screen; `.screen` is pinned.
    private var scopeScreenUUID: String? {
        switch scope {
        case .popover:          return playbackManager.effectiveScreenUUID
        case .screen(let uuid): return uuid
        }
    }

    private func reload() {
        let screenUUID = scopeScreenUUID
        let allEntries = PlaylistManager.shared.allEntries(for: screenUUID)
        // Build lookup once instead of linear scan per entry
        let lookup = Dictionary(
            VideoList.instance.videos.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        videoById = lookup
        userPlaylists = UserPlaylistManager.shared.allSummaries()
        let playlistCurrentIdx = PlaylistManager.shared.currentIndex(for: screenUUID)

        // Re-read the mode so a change made elsewhere (dashboard Order
        // card) is reflected when the strip refreshes.
        cycleMode = Preferences.playlistMode

        // Compute time restriction once — reused by both cached and uncached sections
        let (isRestricted, restrictTo) = TimeManagement.sharedInstance.shouldRestrictPlaybackToDayNightVideo()

        if isRestricted {
            var filtered: [PlaylistEntry] = []
            var indexMap: [Int: Int] = [:]

            for (originalIdx, entry) in allEntries.enumerated() {
                let matches = lookup[entry.videoId].map(TimeManagement.videoMatchesCurrentTime) ?? false
                let isCurrent = originalIdx == playlistCurrentIdx

                if matches || isCurrent {
                    indexMap[filtered.count] = originalIdx
                    filtered.append(entry)
                }
            }

            entries = filtered
            displayToPlaylistIndex = indexMap
            currentIdx = indexMap.first(where: { $0.value == playlistCurrentIdx })?.key ?? 0
        } else {
            entries = allEntries
            displayToPlaylistIndex = Dictionary(uniqueKeysWithValues: allEntries.indices.map { ($0, $0) })
            currentIdx = playlistCurrentIdx
        }

        reloadUncachedEntries(isRestricted: isRestricted, restrictTo: restrictTo)
        loadMissingThumbnails(videoById: lookup)
    }

    private func reloadUncachedEntries(isRestricted: Bool, restrictTo: String) {
        let screenUUID = scopeScreenUUID

        // User playlists are explicit — no uncached section
        if PlaylistManager.shared.isUserPlaylistActive(for: screenUUID) {
            uncachedEntries = []
            return
        }

        let existingIds = Set(entries.map { $0.videoId })

        // Determine the effective filter
        let mode: NewShouldPlay
        let filterStrings: [String]
        if let info = PlaylistManager.shared.filterInfo(for: screenUUID) {
            mode = info.mode
            filterStrings = info.filterStrings
        } else {
            mode = PrefsVideos.newShouldPlay
            filterStrings = PrefsVideos.newShouldPlayString
        }

        // Get all matching videos, keep only uncached ones not already in playlist
        let allMatching = VideoList.instance.videosMatchingFilter(mode: mode, filterStrings: filterStrings)
        uncachedEntries = allMatching
            .filter { !$0.isAvailableOffline && !existingIds.contains($0.id) }
            .filter { !isRestricted || $0.timeOfDay == restrictTo }
            .map { PlaylistEntry(videoId: $0.id, videoName: $0.name, secondaryName: $0.secondaryName, duration: $0.duration) }
    }

    private func loadMissingThumbnails(videoById: [String: AerialVideo]) {
        let allVideoEntries = entries + uncachedEntries
        for entry in allVideoEntries {
            guard thumbnails[entry.videoId] == nil else { continue }
            if let video = videoById[entry.videoId] {
                Thumbnails.get(forVideo: video) { image in
                    if let image = image {
                        DispatchQueue.main.async {
                            thumbnails[entry.videoId] = image
                        }
                    }
                }
            }
        }
    }
}

struct PlaylistSectionView_Previews: PreviewProvider {
    static var previews: some View {
        PlaylistSectionView(playbackManager: PlaybackManager.shared)
            .padding()
            .frame(width: 380)
    }
}

/// The 6 pt bottom-edge progress track on the current-video thumbnail
/// (faint Aerial-color track behind an Aerial-color fill). Shared by
/// the strip and list layouts.
///
/// Deliberately a LEAF observer: it is the only view watching
/// `PlaybackProgressModel`'s 1 Hz publish, so a progress tick
/// re-renders just this bar — publishing from PlaybackManager itself
/// re-rendered every observer of the whole object, including a closed
/// popover's still-alive hosting view.
struct PlaybackProgressBar: View {
    @ObservedObject private var progress = PlaybackProgressModel.shared
    let width: CGFloat

    init(width: CGFloat) {
        self.width = width
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Rectangle()
                .fill(Color.aerial.opacity(0.25))
                .frame(height: 6)
            Rectangle()
                .fill(Color.aerial)
                .frame(width: width * CGFloat(progress.fraction), height: 6)
        }
    }
}
