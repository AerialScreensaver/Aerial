import Foundation

/// Completion policy for an asynchronous renderer install. A stale install owns
/// one surplus reference, which must be released before any retry takes it back.
enum WallpaperInstallRule {
    struct State {
        var generation: UInt64
        var rendererKey: String
        var attachedRendererKey: String?
    }
    enum Decision { case attach, retry, discard }

    static func decide(sameWindow: Bool, expectedGeneration: UInt64, rendererKey: String,
                       current: State?) -> Decision {
        guard sameWindow, let current, current.rendererKey == rendererKey,
              current.attachedRendererKey == nil else { return .discard }
        return current.generation == expectedGeneration ? .attach : .retry
    }
}

/// Which renderer feeds each display layer, so a layer handed from one renderer to another is
/// never left without a feed.
///
/// A layer has one "ask me for frames" request at a time. The renderer it leaves cancels the
/// request on its own queue, and the renderer it joins makes a new one on another queue, with
/// nothing ordering the two: a cancel that lands second kills the new renderer's feed for that
/// layer. Here the joining renderer claims the layer first, and the leaving one cancels only
/// while the layer is still its own, with the check and the cancel under one lock.
final class DisplayLayerFeedOwners: @unchecked Sendable {
    static let shared = DisplayLayerFeedOwners()

    private let lock = NSLock()
    private var owners: [ObjectIdentifier: ObjectIdentifier] = [:]

    /// `owner` feeds `layer` from now on. Call before asking the layer for frames.
    func claim(layer: ObjectIdentifier, owner: ObjectIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        owners[layer] = owner
    }

    /// `owner` is done with `layer`. Runs `stop` (the cancel) unless another renderer has
    /// claimed the layer since, and says whether it ran. A layer nobody claimed is the
    /// caller's to stop.
    @discardableResult
    func release(layer: ObjectIdentifier, owner: ObjectIdentifier, stop: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let current = owners[layer], current != owner { return false }
        owners[layer] = nil
        stop()
        return true
    }

    /// Runs `body` unless another renderer has claimed `layer`, and says whether it ran.
    /// The claim is left as it is: for a renderer that stops a layer's request for a while
    /// (a pause, a reader change) and will feed it again.
    @discardableResult
    func ifOwner(layer: ObjectIdentifier, owner: ObjectIdentifier, _ body: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let current = owners[layer], current != owner { return false }
        body()
        return true
    }
}
