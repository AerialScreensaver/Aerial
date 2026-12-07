//
//  UnifiedPaths.swift
//  AerialCompanion
//
//  Unified path management for Aerial Companion
//  All Aerial data now lives in /Users/Shared/Aerial/
//

import Foundation
import AppKit

/// Companion-specific path initialization and management
/// Uses shared AerialPaths constants for path locations
/// Contains UI and initialization logic specific to the Companion app
struct UnifiedPaths {

    // MARK: - Initialization

    /// Ensures the base Aerial directory exists and is properly configured
    /// This should be called VERY EARLY during app startup, before any file operations
    ///
    /// - Returns: true if successful, false if there was an error
    static func ensureBaseDirectory() -> Bool {
        let fileManager = FileManager.default
        let basePath = AerialPaths.baseDirectory
        let markerPath = basePath + "/" + AerialPaths.companionMarker

        // Step 1: Check if base directory exists
        var alreadyInitialized = false

        if fileManager.fileExists(atPath: basePath) {
            // Check for companion.json marker
            if fileManager.fileExists(atPath: markerPath) {
                alreadyInitialized = true
                // Don't return - continue to subdirectory creation below
            } else if looksLikeOurData(basePath) {
                // Our own folder with the marker missing: an interrupted first run, or a
                // user who deleted a corrupt companion.json to "reset". Renaming it would
                // move their whole video cache away; just recreate the marker.
                debugLog("🚀 UnifiedPaths: Folder has Aerial data but no companion.json, recreating marker")
                do {
                    try "{}\n".write(toFile: markerPath, atomically: true, encoding: .utf8)
                    alreadyInitialized = true
                } catch {
                    errorLog("🚀 UnifiedPaths: Failed to recreate companion.json: \(error.localizedDescription)")
                    showPermissionError(details: String(localized: "Could not recreate companion.json in \(AerialPaths.baseDirectory)/.\n\nError: \(error.localizedDescription)"))
                    return false
                }
            } else {
                // Directory exists but no companion.json - user might have created it
                // Rename it to preserve any user data
                debugLog("🚀 UnifiedPaths: Pre-existing folder found without companion.json, renaming")
                let renamedPath = "/Users/Shared/Aerial-user"
                var finalRenamedPath = renamedPath

                do {
                    // Check if Aerial-user already exists
                    if fileManager.fileExists(atPath: renamedPath) {
                        // Add timestamp to make it unique
                        let timestamp = Int(Date().timeIntervalSince1970)
                        finalRenamedPath = "/Users/Shared/Aerial-user-\(timestamp)"
                        try fileManager.moveItem(atPath: basePath, toPath: finalRenamedPath)
                        debugLog("🚀 UnifiedPaths: Renamed to \(finalRenamedPath)")
                    } else {
                        try fileManager.moveItem(atPath: basePath, toPath: renamedPath)
                        debugLog("🚀 UnifiedPaths: Renamed to Aerial-user")
                    }

                    // Inform user about the rename
                    showRenameNotification(newPath: finalRenamedPath)
                } catch {
                    errorLog("🚀 UnifiedPaths: Failed to rename pre-existing folder: \(error.localizedDescription)")
                    showPermissionError(details: String(localized: "Could not rename existing /Users/Shared/Aerial/ folder.\n\nError: \(error.localizedDescription)"))
                    return false
                }
            }
        }

        // Step 2: Create base directory (skip if already initialized)
        if !alreadyInitialized {
            debugLog("🚀 UnifiedPaths: Starting initialization")
            debugLog("🚀 UnifiedPaths: Creating base directory")
            do {
                try fileManager.createDirectory(
                    atPath: basePath,
                    withIntermediateDirectories: true,
                    attributes: nil
                )
            } catch {
                errorLog("🚀 UnifiedPaths: Failed to create base directory: \(error.localizedDescription)")
                showPermissionError(details: String(localized: "Could not create /Users/Shared/Aerial/ directory.\n\nError: \(error.localizedDescription)"))
                return false
            }

            // Step 3: Create companion.json marker. Only its presence
            // matters, but keep it valid JSON so anything that opens it
            // as a document doesn't choke on an empty file.
            debugLog("🚀 UnifiedPaths: Creating companion.json marker")
            do {
                try "{}\n".write(toFile: markerPath, atomically: true, encoding: .utf8)
            } catch {
                errorLog("🚀 UnifiedPaths: Failed to create companion.json: \(error.localizedDescription)")
                showPermissionError(details: String(localized: "Could not create companion.json marker file.\n\nError: \(error.localizedDescription)"))
                return false
            }
        }

        // Step 4: ALWAYS ensure subdirectories exist (even if already initialized)
        // This ensures Logs, My Videos, etc. exist regardless of init state
        if !alreadyInitialized {
            debugLog("🚀 UnifiedPaths: Ensuring subdirectories exist")
        }

        // Create Logs subdirectory
        let logsPath = AerialPaths.logsPath()
        do {
            try fileManager.createDirectory(
                atPath: logsPath,
                withIntermediateDirectories: true,
                attributes: nil
            )
        } catch {
            errorLog("🚀 UnifiedPaths: Failed to create Logs directory: \(error.localizedDescription)")
            // Non-fatal, but log it
        }

        // Create "My Videos" directory for user's personal videos
        let myVideosPath = AerialPaths.myVideosPath()
        do {
            try fileManager.createDirectory(
                atPath: myVideosPath,
                withIntermediateDirectories: true,
                attributes: nil
            )
        } catch {
            errorLog("🚀 UnifiedPaths: Failed to create My Videos directory: \(error.localizedDescription)")
            // Non-fatal, but log it
        }

        if alreadyInitialized {
            debugLog("🚀 UnifiedPaths: Initialized")
        } else {
            debugLog("🚀 UnifiedPaths: Initialization complete!")
        }
        return true
    }

    /// Files only this app creates. Any one of them proves the folder is ours.
    static func looksLikeOurData(_ basePath: String) -> Bool {
        let fm = FileManager.default
        return ["screensaver.json", "overlay-config.json", "Cache", "Logs", "wallpaper-control.json"]
            .contains { fm.fileExists(atPath: basePath + "/" + $0) }
    }

    // MARK: - Helper Methods (Delegate to AerialPaths)

    /// Get the full path for the Logs directory
    static func logsPath() -> String {
        return AerialPaths.logsPath()
    }

    // MARK: - User Notifications

    /// Show a notification that we renamed the user's pre-existing folder
    private static func showRenameNotification(newPath: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = String(localized: "Existing Folder Renamed")
            alert.informativeText = String(localized: """
            We found an existing /Users/Shared/Aerial/ folder that wasn't created by Aerial.

            To preserve your data, we've renamed it to:
            \(newPath)

            Aerial will now use /Users/Shared/Aerial/ for its data.
            """)
            alert.alertStyle = .informational
            alert.icon = NSImage(named: NSImage.infoName)
            alert.addButton(withTitle: String(localized: "OK"))
            WindowFronting.runModalFronted(alert)
        }
    }

    // MARK: - Error Handling

    /// Show a permission error dialog to the user. Synchronous: the caller quits
    /// the app right after a `false` return, and an alert dispatched for later
    /// would never appear.
    private static func showPermissionError(details: String) {
        let present = {
            Helpers.showErrorAlert(
                question: String(localized: "Cannot Initialize Aerial Directory"),
                text: String(localized: """
                Aerial needs to create /Users/Shared/Aerial/ but doesn't have permission.

                This may happen if:
                • Permissions are misconfigured
                • Parental controls are active
                • System Integrity Protection is blocking access

                \(details)

                Please check permissions and try again, or contact support.
                """),
                button: String(localized: "Quit")
            )
        }
        // swiftlint:disable:next main_queue_sync
        if Thread.isMainThread { present() } else { DispatchQueue.main.sync(execute: present) }
    }
}
