//
//  TimeMachine.swift
//  Aerial
//
//  Created by Guillaume Louel on 13/09/2020.
//  Copyright © 2020 Guillaume Louel. All rights reserved.
//

import Foundation

struct TimeMachine {

    /// What to exclude: the external disk image bundle when the cache
    /// lives in one (the mount point is a volume root and the sticky
    /// exclusion must follow the backing file on the drive), otherwise
    /// the cache folder itself.
    private static var targetPath: String {
        if Cache.isExternalImageMode, let image = PrefsCache.externalCacheImagePath, !image.isEmpty {
            return image
        }
        return Cache.path
    }

    /// The attribute `tmutil addexclusion` puts on a folder (the "sticky"
    /// exclusion, which moves with it). Its value is a property list
    /// holding `com.apple.backupd`.
    static let exclusionAttribute = "com.apple.metadata:com_apple_backup_excludeItem"

    /// Whether the cache carries the exclusion this app sets, for the
    /// Settings switch.
    ///
    /// Read from the folder's own attribute, not by asking `tmutil
    /// isexcluded`: to answer, Time Machine looks at every mounted disk,
    /// and with a network volume mounted macOS then asks "Aerial would
    /// like to access files on a network volume" each time Settings ›
    /// Cache opens (seen by Magic Window Air, 2026-12-20).
    ///
    /// So only the exclusion `exclude()` sets is seen. One made by path
    /// (`tmutil addexclusion -p`, or the list in System Settings › Time
    /// Machine) reads as not excluded, and so does a cache on a disk Time
    /// Machine leaves out as a whole: the switch reads off there although
    /// nothing is backed up. Accepted.
    static func isExcluded() -> Bool {
        let path = targetPath
        let excluded = hasExclusionAttribute(atPath: path)
        debugLog("Time Machine exclusion attribute on \(path): \(excluded ? "set" : "not set")")
        return excluded
    }

    /// True when `path` has the exclusion attribute with Time Machine's
    /// value. Touches nothing but that one file or folder.
    static func hasExclusionAttribute(atPath path: String) -> Bool {
        var value = [UInt8](repeating: 0, count: 256)
        let length = getxattr(path, exclusionAttribute, &value, value.count, 0, 0)
        guard length > 0 else { return false }
        return Data(value[..<length]).range(of: Data("com.apple.backupd".utf8)) != nil
    }

    /// Time Machine's own answer, which also counts a disk it leaves out
    /// as a whole. Only for the legacy cache moves, which carry the
    /// exclusion over to the new cache and run once at the user's request:
    /// it may bring up the network-volume prompt (see `isExcluded`).
    static func isExcludedByTimeMachine() -> Bool {
        let process: Process = Process()

        debugLog("Checking if our path \(targetPath) is excluded in Time Machine")

        process.launchPath = "/usr/bin/tmutil"
        process.arguments = ["isexcluded", targetPath]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        process.launch()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8)
        debugLog(output ?? "No output from tmutil")
        process.waitUntilExit()

        // Now parse output if any, we're looking for "Excluded" string
        // Tested on 10.14/10.16, should be "safe" even if it doesn't work on other oses
        if let output = output {
            return output.contains("Excluded")
        } else {
            return false
        }
    }

    static func exclude() {
        let process: Process = Process()

        debugLog("Trying to exclude our path \(targetPath) in Time Machine")

        process.launchPath = "/usr/bin/tmutil"
        process.arguments = ["addexclusion", targetPath]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        process.launch()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8)
        debugLog(output ?? "No output from tmutil")

        process.waitUntilExit()
    }

    static func reinclude() {
        let process: Process = Process()

        debugLog("Trying to reinclude our path \(targetPath) in Time Machine")

        process.launchPath = "/usr/bin/tmutil"
        process.arguments = ["removeexclusion", targetPath]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        process.launch()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8)
        debugLog(output ?? "No output from tmutil")

        process.waitUntilExit()
    }
}
