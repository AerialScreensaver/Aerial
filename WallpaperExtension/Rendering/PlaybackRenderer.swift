// The renderer abstraction behind every SharedRenderer.
//
// Two engines implement it:
//  - `VideoRenderer` — local files via AVAssetReader + shared CMTimebase
//    (the everyday path: cached aerials, gapless loops, transitions).
//  - `LiveStreamRenderer` — remote HLS live feeds via a headless
//    AVPlayer + AVPlayerItemVideoOutput frame bridge (AVAssetReader
//    cannot stream).
//
// The handler and control listener only ever talk through this
// protocol; creation sites branch on `PlaybackSelection` and keep the
// concrete type just long enough to install their hooks
// (nextVideoProvider / selectNext / onVideoChanged), which stay OFF the
// protocol on purpose — they differ in shape between the engines.

import AVFoundation
import CoreGraphics

/// What the playlist layer picked for a renderer slot. Live entries are
/// detected BEFORE the local-file existence check (their "local path"
/// never exists — that guard is what silently substituted cached clips
/// for live feeds after the AVPlayer engine was removed).
enum PlaybackSelection {
    /// `rotation`: the Library's extra rotation for this video (degrees,
    /// clockwise, 0 when none) — applied on top of the file's metadata.
    /// `playDuration`: the playlist entry's play-duration override in
    /// seconds of playtime (nil = play once) — the file engine loops the
    /// clip until that much has elapsed, then advances (bounded looping).
    case file(url: URL, resumeAt: Double?, rotation: Int, playDuration: Double?)
    case live(url: URL, videoId: String, name: String, playSeconds: Double)
}

/// A display layer changing hands between engines (live↔file switch,
/// re-key) or leaving one for good.
///
/// The two engines drive a layer differently — the file engine slaves it
/// to its own `CMTimebase` and enqueues timed frames ahead of the clock,
/// the live engine enqueues DisplayImmediately frames and uses no
/// timebase — and neither can drain what the other left behind:
///  - file → live: the layer kept the stopped file timebase (rate 0) and
///    its unpresented frames; every live frame queued behind them and
///    was never released (2026-11-15/16 field bundles: ~52,000 frames,
///    154 GiB charged to VTDecoderXPCService).
///  - live → file: the layer's request-media-data callback never fired
///    for the new feed, which starved after its 2 instant-join frames.
///
/// So both sides reset the layer, each on its own queue: the outgoing
/// engine once it has stopped feeding, the incoming one before its first
/// enqueue. The two run on different queues in either order; each step
/// is safe after the other. `flush()` keeps the displayed image.
enum SubscriberLayerHandover {
    /// Incoming engine, before its first enqueue. `timebase` nil = the
    /// engine does not pace the layer (live).
    /// `owner` (the engine) claims the layer first, so the engine it leaves,
    /// whose release may still be on its way on another queue, no longer
    /// cancels, flushes or unslaves it (`DisplayLayerFeedOwners`).
    static func adopt(_ layer: AVSampleBufferDisplayLayer, timebase: CMTimebase?, owner: AnyObject) {
        DisplayLayerFeedOwners.shared.claim(layer: ObjectIdentifier(layer), owner: ObjectIdentifier(owner))
        layer.sampleBufferRenderer.flush()
        layer.controlTimebase = timebase
    }

    /// Outgoing engine, after it stopped feeding `layer`. `timebase` is
    /// the one this engine slaved the layer to (nil for live): it is
    /// cleared only while still installed, so a late release never
    /// unslaves a layer the next file engine already adopted.
    ///
    /// Nothing is done, and false returned, when another engine has claimed
    /// the layer since: `stop` (cancelling the layer's request for frames)
    /// would end that engine's feed, and the flush would drop its frames.
    /// The check and the three steps run under one lock.
    @discardableResult
    static func release(_ layer: AVSampleBufferDisplayLayer, from timebase: CMTimebase?, owner: AnyObject,
                        stop: () -> Void = {}) -> Bool {
        DisplayLayerFeedOwners.shared.release(layer: ObjectIdentifier(layer), owner: ObjectIdentifier(owner)) {
            stop()
            layer.sampleBufferRenderer.flush()
            if let timebase, layer.controlTimebase === timebase {
                layer.controlTimebase = nil
            }
        }
    }
}

protocol PlaybackRenderer: AnyObject {
    // Subscribers
    func addSubscriber(_ layer: AVSampleBufferDisplayLayer)
    func removeSubscriber(_ layer: AVSampleBufferDisplayLayer)
    /// Diagnostics: does this renderer currently feed `layer`? Used by
    /// the topology dump's stale-layer detector to catch a window whose
    /// hosted layer is fed by a renderer other than the window's key
    /// (re-key leftovers), or by nobody at all.
    func feedsLayer(_ layer: AVSampleBufferDisplayLayer) -> Bool
    var subscriberCount: Int { get }

    // Lifecycle (start is creation-site-only, off-protocol)
    func stop()

    // Pause-reason model
    func pause(reason: PauseReasons)
    func resume(reason: PauseReasons)
    func syncCompanionPauseReasons(user: Bool, battery: Bool, coverage: Bool, thermal: Bool, camera: Bool, systemSleep: Bool)
    func applyActivityPolicy(paused: Bool, animated: Bool)

    // Saver / lock modes
    func enterScreensaverMode()
    func exitScreensaverMode()
    func setScreensaverModeFromNotification(_ active: Bool)
    func enterLockedMode()
    func exitLockedMode()
    func beginScreensaverExitRamp()
    func cancelScreensaverExitRamp()

    // Live config
    func setNominalRate(_ rate: Double)
    func setTransitionConfig(_ config: TransitionConfig)
    /// Motion smoothing (videos under 240 FPS) was switched or its method
    /// changed in Settings.
    func motionSmoothingSettingsDidChange()
    /// Play the video's own audio track. `enabled` arrives with the
    /// audio-owner policy already folded in (exactly one renderer gets
    /// true); the engine still gates on its own state (rate 1.0, not
    /// paused, not locked).
    func setAudio(enabled: Bool, volume: Double)

    // Navigation
    func advanceNow()
    func regressNow()
    func jumpNow()

    // Recovery
    /// Wake recovery: flush + re-prime + re-register EVERY subscriber.
    /// Targets the wake-stall shape (2026-07-06): a display's hosted
    /// surface stops compositing across system sleep while its layer
    /// reports healthy (`status != .failed`, no flush required), so the
    /// per-layer detectors never fire. Called on
    /// `handleNotification(com.apple.wallpaper.hostDidWake)`.
    func recoverAllLayers(reason: String)

    // Variant D contents-swap: the pixel buffer of the frame that
    // should be ON SCREEN right now (nil when nothing is presentable
    // yet). File engine answers from the presenting ring's timebase
    // pick; live engine answers with its latest bridged frame.
    func presentingImageBuffer() -> CVPixelBuffer?
    /// The frame of the video on screen for anything that is not the
    /// on-screen presenter (saved snapshots, the menu bar samplers). The
    /// file engine never answers with a motion-smoothing in-between
    /// picture here, and the ask is not counted as a presenter drawing.
    func snapshotImageBuffer() -> CVPixelBuffer?

    // Status / diagnostics
    var currentAssetURL: URL { get }
    var currentContentPosition: Double { get }
    /// Live feeds report their name/id directly — their asset path is a
    /// stream URL whose last component (`index.m3u8`) would mis-map in
    /// the filename-based lookup. Nil = use the path-based mapping.
    var nowPlayingOverride: (name: String, id: String)? { get }
    /// Live feeds: (elapsed, length) toward the next rotation — their
    /// progress bar. Nil for files (their bar uses the content position).
    var rotationProgress: (elapsed: Double, length: Double)? { get }
    func statusSnapshot() -> VideoRenderer.StatusSnapshot
    func diagnosticsSnapshot() -> String
    func checkFeedHealth()
    func captureCurrentFrame() async -> CGImage?
    /// Cheap, non-blocking capture of the newest decoded frame (nil when
    /// nothing is decoded). Never touches a decoder or the render queue —
    /// the rung the snapshot XPC tries before anything that could block.
    func captureFromLastSample() -> CGImage?
    /// Seconds the engine's feed has been inside one blocking
    /// AVFoundation call (nil = not blocked). Lets the snapshot reply
    /// avoid opening a second decoder session on a wedged one.
    var pumpBlockedSeconds: TimeInterval? { get }
}

extension PlaybackRenderer {
    /// Default no-op so future engines without an audio path still
    /// conform; both current engines implement the real thing.
    func setAudio(enabled: Bool, volume: Double) {}
    /// Engines without a blocking pull (live) are never "blocked".
    var pumpBlockedSeconds: TimeInterval? { nil }
}

extension VideoRenderer: PlaybackRenderer {
    var nowPlayingOverride: (name: String, id: String)? { nil }
    var rotationProgress: (elapsed: Double, length: Double)? { nil }
}
