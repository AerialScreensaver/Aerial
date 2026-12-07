//
//  PlaylistListView.swift
//  Aerial Companion
//
//  Vertical list view for playlists — an alternative to the horizontal strip.
//  Purely presentational: receives all data and callbacks from parent.
//

import SwiftUI

struct PlaylistListView<MenuContent: View>: View {
    let entries: [PlaylistEntry]
    let uncachedEntries: [PlaylistEntry]
    let currentIdx: Int
    let thumbnails: [String: NSImage]
    /// Live feeds the wallpaper is skipping: feed id → when it tries again.
    var feedDownUntil: [String: Date] = [:]
    /// YouTube feeds with no playable URL: feed id → what to do about it.
    var unresolvedFeeds: [String: String] = [:]
    @ObservedObject var playbackManager: PlaybackManager
    @ObservedObject var downloadTracker: DownloadTracker
    var onTapEntry: (Int) -> Void
    var onDownload: (String) -> Void
    /// Right-click menu for an entry (the shared `VideoContextMenu`).
    @ViewBuilder var contextMenu: (PlaylistEntry) -> MenuContent

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: 4) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                        cachedRow(entry: entry, index: index)
                            .id(index)
                    }
                    ForEach(Array(uncachedEntries.enumerated()), id: \.offset) { _, entry in
                        uncachedRow(entry: entry)
                            .id("dl-\(entry.videoId)")
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(height: 220)
            .onChange(of: currentIdx) { newIndex in
                guard newIndex >= 0 && newIndex < entries.count else { return }
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo(newIndex, anchor: .center)
                }
            }
            .onChange(of: entries.count) { newCount in
                // A shrinking playlist (switching from a large playlist,
                // scrolled deep, to a small one) leaves the scroll offset
                // beyond the new content — an empty viewport. Re-anchor
                // once layout settles.
                guard newCount > 0 else { return }
                DispatchQueue.main.async {
                    proxy.scrollTo(min(max(currentIdx, 0), newCount - 1), anchor: .center)
                }
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    guard currentIdx >= 0 && currentIdx < entries.count else { return }
                    proxy.scrollTo(currentIdx, anchor: .center)
                }
            }
        }
    }

    // MARK: - Cached Row

    private func cachedRow(entry: PlaylistEntry, index: Int) -> some View {
        let isCurrent = index == currentIdx
        let video = VideoList.instance.videos.first(where: { $0.id == entry.videoId })

        return HStack(spacing: 8) {
            // Thumbnail
            ZStack(alignment: .leading) {
                thumbnailImage(for: entry)
                    .frame(width: 80, height: 45)
                    .clipped()
                    .cornerRadius(4)

                // Progress bar pinned to the bottom edge of the 80×45
                // list thumbnail. Same shape as PlaylistStripView's bar
                // (Aerial-color fill on a faint Aerial track), scaled to
                // the list thumbnail's narrower 80 pt width.
                if isCurrent {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        PlaybackProgressBar(width: 80)
                    }
                    .frame(width: 80, height: 45)
                    .allowsHitTesting(false)
                }

                // Play/pause overlay — visual states (battery-paused,
                // thermal/LPM-paused, user-paused, playing) mirroring
                // PlaylistStripView.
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
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.black.opacity(0.5)))
                    }
                    .buttonStyle(.borderless)
                    .frame(width: 80, height: 45)
                    .help(label)
                    .accessibilityLabel(label)
                    .keyboardShortcut(.space, modifiers: [])
                }
            }

            // Text + metadata
            VStack(alignment: .leading, spacing: 2) {
                if !entry.secondaryName.isEmpty {
                    Text(entry.secondaryName)
                        .font(.system(size: 12, weight: isCurrent ? .bold : .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                }

                if let retryAt = feedDownUntil[entry.videoId], retryAt > Date() {
                    // The wallpaper is skipping this feed until then;
                    // clicking the row tries it at once.
                    Label(LiveFeedDownMessage.text(retryAt: retryAt), systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .help("Click to try this feed now")
                } else if let hint = unresolvedFeeds[entry.videoId] {
                    Label(LiveFeedDownMessage.cannotResolve, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .help(hint)
                } else {
                    Text(entry.videoName)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                if let video = video {
                    HStack(spacing: 6) {
                        Image(systemName: timeOfDayIcon(video.timeOfDay))
                            .font(.system(size: 16))
                            .foregroundColor(.secondary)
                            .help(localizedTimeOfDay(video.timeOfDay))
                        Image(systemName: sceneIcon(video.scene))
                            .font(.system(size: 16))
                            .foregroundColor(.secondary)
                            .help(video.scene.localizedName)
                    }
                }
                if let duration = entry.duration {
                    metadataPill(icon: "clock", text: formatDuration(duration))
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isCurrent ? Color.aerial.opacity(0.1) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isCurrent else { return }
            onTapEntry(index)
        }
        .contextMenu { contextMenu(entry) }
    }

    // MARK: - Uncached Row

    private func uncachedRow(entry: PlaylistEntry) -> some View {
        let dlState = downloadTracker.state(for: entry.videoId)
        let video = VideoList.instance.videos.first(where: { $0.id == entry.videoId })

        return HStack(spacing: 8) {
            // Thumbnail with download badge
            ZStack {
                thumbnailImage(for: entry)
                    .frame(width: 80, height: 45)
                    .clipped()
                    .cornerRadius(4)

                // Dark scrim
                Rectangle()
                    .fill(Color.black.opacity(0.4))
                    .frame(width: 80, height: 45)
                    .cornerRadius(4)

                // Download badge
                switch dlState {
                case .downloading(let progress):
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.3), lineWidth: 2)
                            .frame(width: 22, height: 22)
                        Circle()
                            .trim(from: 0, to: progress)
                            .stroke(Color.aerial, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .frame(width: 22, height: 22)
                            .rotationEffect(.degrees(-90))
                        Image(systemName: "arrow.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(.white)
                    }
                case .queued:
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(.white.opacity(0.8))
                case .none:
                    Button(action: { onDownload(entry.videoId) }) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 18))
                            .foregroundColor(.white.opacity(0.8))
                    }
                    .buttonStyle(.borderless)
                    .help("Download this video")
                    .accessibilityLabel("Download this video")
                }
            }

            // Text + metadata
            VStack(alignment: .leading, spacing: 2) {
                if !entry.secondaryName.isEmpty {
                    Text(entry.secondaryName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                }

                Text(entry.videoName)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                if let video = video {
                    HStack(spacing: 6) {
                        Image(systemName: timeOfDayIcon(video.timeOfDay))
                            .font(.system(size: 16))
                            .foregroundColor(.secondary)
                            .help(localizedTimeOfDay(video.timeOfDay))
                        Image(systemName: sceneIcon(video.scene))
                            .font(.system(size: 16))
                            .foregroundColor(.secondary)
                            .help(video.scene.localizedName)
                    }
                }
                if let duration = entry.duration {
                    metadataPill(icon: "clock", text: formatDuration(duration))
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .opacity(0.6)
        .contentShape(Rectangle())
        .contextMenu { contextMenu(entry) }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func thumbnailImage(for entry: PlaylistEntry) -> some View {
        if let thumb = thumbnails[entry.videoId] {
            Image(nsImage: thumb)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            Rectangle()
                .fill(Color.secondary.opacity(0.15))
                .overlay(
                    Image(systemName: "film")
                        .foregroundColor(.secondary.opacity(0.4))
                        .font(.system(size: 12))
                )
        }
    }

    private func metadataPill(icon: String, text: String?) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
            if let text = text {
                Text(text)
            }
        }
        .font(.system(size: 11))
        .foregroundColor(.secondary)
    }

}
