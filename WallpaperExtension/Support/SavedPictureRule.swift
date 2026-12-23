// The rules for the picture a display's last frame is saved as
// (`wallpaper-snapshots/did-N.heic`), which a new extension process shows
// until its first frame. The video then resumes from the saved position,
// so the picture has to be the frame at that position: ahead of it the
// video steps back, behind it the video jumps forward (2026-12-04).
// Pure, so the app's tests can run them. (From the Magic Window Air fork's
// final design, 2026-12; `Position` and the pair-write contract are ours.)

import Foundation

enum SavedPictureRule {
    /// The reason a save is made for when a window is invalidated: the
    /// last one before the position is flushed.
    static let windowGone = "invalidate"

    /// Seconds within which a display's saves collapse into one.
    static let debounce: Double = 3

    /// The picture of the frame on screen, and of the newest decoded frame
    /// only when the screen's gives none (nothing presenting, as in a deep
    /// pause, or a sample with no image). The newest decoded frame runs
    /// ahead of the screen: taken first, the picture was three frames past
    /// the saved position.
    static func picture<Frame, Picture>(onScreen: Frame?, newestDecoded: Frame?, _ make: (Frame) -> Picture?) -> Picture? {
        onScreen.flatMap(make) ?? newestDecoded.flatMap(make)
    }

    /// Whether a save is passed over for coming too soon after the
    /// display's last one. Never the save made when the Screen Saver's
    /// window goes: the position is flushed then whatever was saved
    /// before, and in Screen Saver Only the video plays on at the
    /// wallpaper's speed between the Screen Saver's exit and that moment.
    /// Passed over, the picture was left behind the position. Only the
    /// Screen Saver's window: its process is the one that ends and starts
    /// again from the picture, while a desktop's windows go in bursts
    /// (Spaces, a spanned canvas) and each would write a 4K picture.
    static func isDebounced(reason: String, isScreenSaver: Bool, sinceLast: Double?) -> Bool {
        guard let sinceLast else { return false }
        if reason == windowGone, isScreenSaver { return false }
        return sinceLast < debounce
    }

    /// The order a display's pictures are written in. Each capture takes a
    /// number when it reads its frame; its encode then runs in the
    /// background, and a picture is written only if no later capture's has
    /// been written for that display. Encodes finish in any order: the exit
    /// ramp's and the invalidate's ran side by side, and when the older
    /// finished last, the next Screen Saver started from the older picture
    /// and jumped to the newer position (review of 2026-12-05).
    struct WriteOrder {
        private var last: UInt64 = 0
        private var written: [UInt32: UInt64] = [:]

        /// The number for a capture read now.
        mutating func take() -> UInt64 {
            last += 1
            return last
        }

        /// Whether the capture numbered `sequence` may still be written
        /// for `display`.
        func isCurrent(_ sequence: UInt64, display: UInt32) -> Bool {
            sequence > written[display, default: 0]
        }

        /// The capture numbered `sequence` was written for `display`.
        mutating func wrote(_ sequence: UInt64, display: UInt32) {
            written[display] = max(written[display, default: 0], sequence)
        }
    }

    /// What the saves know about a display's picture: the order pictures
    /// are written in and what the picture on disk shows, kept under one
    /// lock. Two saves of one frame close together both write it, and the
    /// order keeps the newer. The ledger is this process's and the file
    /// every process's: a picture another extension process wrote meanwhile
    /// is not known here. Accepted: two processes saving one display at once
    /// is rare.
    struct Ledger {
        private(set) var order = WriteOrder()
        private(set) var onDisk: [UInt32: String] = [:]

        mutating func take() -> UInt64 { order.take() }

        /// Whether the picture on disk is this frame.
        func isOnDisk(_ identity: String, display: UInt32) -> Bool {
            onDisk[display] == identity
        }

        /// Whether the save numbered `sequence` can skip its picture: the
        /// frame it read is the one on disk. The skip then counts as that
        /// save's write, in one step under the caller's lock: an older
        /// save still encoding another frame must not be written after it.
        /// Not counted, frame B's encode (started first, finished last)
        /// replaced frame A on disk after the last save had found A there.
        mutating func skipsSave(of identity: String, numbered sequence: UInt64, display: UInt32) -> Bool {
            guard onDisk[display] == identity else { return false }
            order.wrote(sequence, display: display)
            return true
        }

        func mayWrite(_ sequence: UInt64, display: UInt32) -> Bool {
            order.isCurrent(sequence, display: display)
        }

        /// The picture numbered `sequence` is on disk, showing `identity`
        /// (nil when not known).
        mutating func wrote(_ sequence: UInt64, display: UInt32, identity: String?) {
            order.wrote(sequence, display: display)
            onDisk[display] = identity
        }
    }

    /// What a saved picture shows, for skipping a save of the same frame:
    /// the video and its position to a hundredth of a second, under a
    /// frame of 30 FPS video. To a tenth, a picture up to three frames old
    /// counted as the one on screen. A paused video's is unchanged.
    static func identity(name: String, position: Double) -> String {
        "\(name)@\(String(format: "%.2f", position))"
    }

    /// A playback position as the progress sidecar stores it: the scope
    /// (nil = the shared playlist), the asset on screen and the time in it
    /// (nil = from the start). A picture save carries the position read
    /// WITH its frame, and the two are written together or not at all: a
    /// process that ends before the picture is encoded then leaves the
    /// previous picture with the previous position, which agree.
    struct Position: Equatable, Sendable {
        var scope: String?
        var assetPath: String
        var timestamp: Double?
    }

    enum PositionToSave: Equatable {
        case nothing
        case fromStart
        case at(Double)
    }

    /// What a progress flush writes for a renderer. Ahead of a cut the
    /// renderer already names the next video and its position there is
    /// not yet positive: that video is saved from its start, which is what
    /// was about to play. Skipped, a Screen Saver ending in those moments
    /// resumed the outgoing video from its last timed save, up to 30 s
    /// back. A position of zero otherwise is a renderer that has not
    /// played, whose video may be one resumed part-way: nothing is saved.
    ///
    /// Only for a video that is playing. A wallpaper paused in those
    /// moments stays on the outgoing video for as long as it is paused:
    /// saved as the next one, a new extension process (an update) changed
    /// the scene of a desktop that was standing still. Nothing is saved
    /// for it, which leaves its last timed position, as before this rule.
    static func positionToSave(position: Double, beforeCut: Bool, playing: Bool) -> PositionToSave {
        if beforeCut { return playing ? .fromStart : .nothing }
        return position > 0 ? .at(position) : .nothing
    }

    /// The furthest below zero a position can be ahead of a cut: the feed
    /// runs up to about two seconds ahead of the screen.
    static let longestLead: Double = 3

    /// Whether a position within the renderer's asset, not yet clamped, is
    /// that of a video waiting for its cut. It is the timebase less the
    /// published offset, read one after the other: while the renderer
    /// rebuilds its timeline (a resume from a deep pause, a flush-swap) the
    /// published offset is the old one and the timebase is already back at
    /// the new position, far below zero. Taken for a cut, that saved the
    /// playing video from its start.
    static func isBeforeCut(rawPosition: Double) -> Bool {
        rawPosition < 0 && rawPosition > -longestLead
    }

    /// Whether a reused renderer's second prime (the "defensive prime") replaces what the
    /// window was primed with at acquire.
    ///
    /// It always replaces with the frame on screen. With none (a reader just rebuilt after
    /// a deep pause, nothing decoded yet) it has only the last decoded frame, and replaces
    /// with that only what is not a live frame: a saved picture from disk, or nothing. A
    /// prime that is a surface is the frame on the desktop or the renderer's own, and stays.
    /// From the fork (air4 `149cdebd`, 2026-12-06): the first Screen Saver start of a new
    /// extension process went black for a moment twice, both times where the last decoded
    /// frame had replaced the desktop's frame for about 27 ms, and at no start where it had
    /// not. What that frame showed was never looked at.
    static func secondPrimeReplaces(frameOnScreen: Bool, primedWithLiveFrame: Bool) -> Bool {
        frameOnScreen || !primedWithLiveFrame
    }
}
