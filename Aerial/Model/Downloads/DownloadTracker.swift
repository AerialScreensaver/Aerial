//
//  DownloadTracker.swift
//  Aerial Companion
//
//  Lightweight ObservableObject bridging VideoManager download callbacks to SwiftUI.
//  Publishes download state for playlist badges and menubar dot indicator.
//

import AppKit
import Foundation
import Combine

enum VideoDownloadState {
    case none
    case queued
    case downloading(progress: Double)
}

@MainActor
class DownloadTracker: ObservableObject {

    static let shared = DownloadTracker()

    // MARK: - Published State

    @Published var isDownloading: Bool = false
    @Published var activeProgress: Double = 0.0
    @Published var downloadingVideoIds: Set<String> = []

    // MARK: - Notifications

    static let isDownloadingDidChangeNotification = Notification.Name("com.glouel.aerial.isDownloadingDidChange")

    /// Downloads the user asked for by hand and that have not finished,
    /// and the names of those the cache refused: a download that vanishes
    /// at 100 % needs an explanation, once the batch is done.
    private var manualIds = Set<String>()
    private var refusedNames = [String]()

    // MARK: - Init

    private init() {
        // Per-video outcome, delivered on main.
        VideoManager.sharedInstance.addFinishedCallback { [weak self] videoId, success, errorMessage in
            MainActor.assumeIsolated {
                self?.handleFinished(videoId: videoId, success: success, errorMessage: errorMessage)
            }
        }

        // Manager callback: fires when a download finishes (completed/total counts)
        VideoManager.sharedInstance.addCallback { [weak self] completed, total in
            DispatchQueue.main.async {
                self?.handleManagerUpdate(completed: completed, total: total)
            }
        }

        // Progress callback: fires during active download with fractional progress
        VideoManager.sharedInstance.addProgressCallback { [weak self] completed, total, progress in
            DispatchQueue.main.async {
                self?.handleProgressUpdate(completed: completed, total: total, progress: progress)
            }
        }

        // Observe DownloadCoordinator start notification to refresh queued IDs
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onDownloadDidStart),
            name: DownloadCoordinator.downloadDidStartNotification,
            object: nil
        )

        // Observe DownloadCoordinator completion to clear state
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onDownloadDidComplete),
            name: DownloadCoordinator.downloadDidCompleteNotification,
            object: nil
        )
    }

    // MARK: - Public API

    func state(for videoId: String) -> VideoDownloadState {
        let vm = VideoManager.sharedInstance
        if vm.activeDownloadId == videoId {
            return .downloading(progress: activeProgress)
        }
        if vm.queuedVideoIds.contains(videoId) {
            return .queued
        }
        return .none
    }

    /// Queue a manual download for the given video ID.
    func queueDownload(videoId: String) {
        guard Cache.isAvailable else {
            debugLog("💽 DownloadTracker: manual download refused — external cache image not attached")
            return
        }
        guard let video = VideoList.instance.videos.first(where: { $0.id == videoId }) else { return }
        debugLog("DownloadTracker: manual download queued for \(video.secondaryName) (\(videoId))")
        manualIds.insert(videoId)
        VideoManager.sharedInstance.queueDownload(video)
        NotificationCenter.default.post(
            name: DownloadCoordinator.downloadDidStartNotification, object: nil
        )
    }

    // MARK: - Internal

    private func handleFinished(videoId: String, success: Bool, errorMessage: String?) {
        guard manualIds.remove(videoId) != nil else { return }
        if !success, errorMessage == VideoDownload.cacheLimitErrorMessage {
            let name = VideoList.instance.videos.first(where: { $0.id == videoId })?.secondaryName
            refusedNames.append(name ?? String(localized: "A video"))
        }
        // One alert for a batch (several videos selected), not one each.
        guard manualIds.isEmpty, !refusedNames.isEmpty else { return }
        let names = refusedNames
        refusedNames = []
        // Off this callback: a modal alert must not hold up the others.
        DispatchQueue.main.async { Self.explainRefusedDownloads(names) }
    }

    private static func explainRefusedDownloads(_ names: [String]) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = names.count == 1
            ? String(localized: "“\(names[0])” could not be added to the cache")
            : String(localized: "\(names.count) videos could not be added to the cache")
        alert.informativeText = String(localized: """
            The cache is at its size limit, and nothing in it could be removed to make room: \
            favorites, videos in your playlists and what is playing now are always kept.

            To download more, raise the cache limit in Settings › Cache.
            """)
        alert.addButton(withTitle: String(localized: "OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func handleManagerUpdate(completed: Int, total: Int) {
        refreshDownloadingIds()
    }

    private func handleProgressUpdate(completed: Int, total: Int, progress: Double) {
        self.activeProgress = progress
        refreshDownloadingIds()
    }

    @objc private func onDownloadDidStart() {
        refreshDownloadingIds()
    }

    @objc private func onDownloadDidComplete() {
        refreshDownloadingIds()
    }

    private func refreshDownloadingIds() {
        let ids = Set(VideoManager.sharedInstance.queuedVideoIds)
        if ids != downloadingVideoIds {
            downloadingVideoIds = ids
        }

        let nowDownloading = !ids.isEmpty
        if nowDownloading != isDownloading {
            isDownloading = nowDownloading
            NotificationCenter.default.post(name: Self.isDownloadingDidChangeNotification, object: nowDownloading)
        }

        // Reset progress when nothing is downloading
        if !nowDownloading {
            activeProgress = 0.0
        }
    }
}
