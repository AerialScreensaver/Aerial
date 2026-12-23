// Per-display snapshot cache on disk.
//
// ExtensionKit kills the wallpaper-extension process every ~30–45s. On
// every fresh process, the slow path of `acquire` builds the renderer
// asynchronously and replies before the first frame has decoded — the
// rootLayer's `aerialBlue` background shows for ~100ms ("blue flash").
//
// We dodge this by keeping the last known frame per display on disk.
// On a cold-start acquire we set `rootLayer.contents` to the cached
// PNG before reply; AVSampleBufferDisplayLayer (added as a sublayer)
// is transparent until its first frame is enqueued, so the cached
// image shows through until live playback takes over.
//
// Storage root: `/Users/Shared/Aerial/wallpaper-snapshots/`. The
// agent-provided `cacheDirectory` lives in WallpaperAgent's sandbox
// container, which our extension can't write to (entitlements only
// cover `/Users/Shared/`). Granting access to the agent's container
// would need a per-user temporary-exception path, not worth it.

import Accelerate
import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import os

private let snapshotDir = URL(fileURLWithPath: "/Users/Shared/Aerial/wallpaper-snapshots", isDirectory: true)

private func snapshotURL(displayID: UInt32) -> URL {
    snapshotDir.appendingPathComponent("did-\(displayID).heic")
}

/// Pre-HEIC snapshots (≤ 2026-09) — still readable, retired on the next
/// successful HEIC write.
private func legacySnapshotURL(displayID: UInt32) -> URL {
    snapshotDir.appendingPathComponent("did-\(displayID).png")
}

// MARK: - Saved picture ledger

/// What the saves know about each display's picture (order of writes, the
/// frame on disk). Tiny critical sections only: the handler queue reads it.
private let snapshotLedger = OSAllocatedUnfairLock(initialState: SavedPictureRule.Ledger())

/// Serialises "may this picture still be written → write it → write its
/// position → record it". Held across file I/O, so never taken on the
/// handler queue. Order: this lock, then the ledger, then the playlist
/// loader's own locks (through `writeSavedPosition`).
private let snapshotWriteLock = NSLock()

/// The number for a picture whose frame is being read now. Pictures reach
/// the disk in the order of these numbers, whatever order their encodes
/// finish in.
func takeSnapshotSequence() -> UInt64 {
    snapshotLedger.withLock { $0.take() }
}

/// Whether the picture on disk for `displayID` already shows `identity`,
/// for the save numbered `sequence`: when it does, that save is the
/// display's latest and no older save's picture is written after it.
func snapshotIsOnDisk(_ identity: String, for displayID: UInt32, sequence: UInt64) -> Bool {
    snapshotLedger.withLock { $0.skipsSave(of: identity, numbered: sequence, display: displayID) }
}

/// Write a playback position to the progress sidecar.
func writeSavedPosition(_ position: SavedPictureRule.Position) {
    ExtensionVideoLoader.shared.updateProgress(
        timestamp: position.timestamp,
        presentingLocalPath: position.assetPath,
        screenUUID: position.scope
    )
}

/// Write a display's saved picture, and WITH it the position it was read
/// at: the next process shows one and resumes from the other, so they are
/// written together or not at all. A process that ends before this runs
/// (the idle exit) leaves the previous picture with the previous position.
///
/// `sequence` (from `takeSnapshotSequence`, taken when the frame was read)
/// keeps pictures in the order their frames were read: of two saves started
/// close together, the older could finish encoding last and be the one
/// left on disk. `identity` is what the picture shows, for skipping a later
/// save of the same frame. Returns whether the picture was written.
///
/// Atomic write so a half-written file is never read. Errors are logged
/// loudly — a silent `try?` here once masked a sandbox failure that broke
/// the snapshot cache entirely.
@discardableResult
func writeSnapshot(_ image: CGImage, for displayID: UInt32, sequence: UInt64,
                   identity: String? = nil, position: SavedPictureRule.Position? = nil) -> Bool {
    let fm = FileManager.default
    do {
        try fm.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
    } catch {
        debugLog("  [SnapshotCache] mkdir failed for \(snapshotDir.path): \(error)")
        return false
    }
    let url = snapshotURL(displayID: displayID)
    // Encoded OUTSIDE the write lock (the slow part). HEIC first (hardware
    // HEVC): a photographic 4K frame lands ~0.4 MB vs ~4 MB as lossless
    // PNG — the PNG volume is what tripped macOS's daily disk-write budget
    // in the 2026-08-29 field bundle (PNG also ignores
    // `.compressionFactor`, so there was no smaller PNG to ask for). PNG
    // remains only as the encode-failure fallback.
    let heic = NSMutableData()
    var encoded = false
    if let dest = CGImageDestinationCreateWithData(heic as CFMutableData, "public.heic" as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        encoded = CGImageDestinationFinalize(dest)
    }
    var png: Data?
    if !encoded {
        debugLog("  [SnapshotCache] HEIC encode failed for did=\(displayID) — writing PNG fallback")
        png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        if png == nil {
            debugLog("  [SnapshotCache] failed to encode PNG for did=\(displayID)")
            return false
        }
    }

    snapshotWriteLock.lock(); defer { snapshotWriteLock.unlock() }
    guard snapshotLedger.withLock({ $0.mayWrite(sequence, display: displayID) }) else {
        debugLog("  [SnapshotCache] did=\(displayID): a newer picture is already on disk — this one is dropped")
        return false
    }
    do {
        if encoded {
            try (heic as Data).write(to: url, options: .atomic)
            // Retire the PNG so the loader can't resurrect a stale frame.
            try? fm.removeItem(at: legacySnapshotURL(displayID: displayID))
        } else if let png {
            try png.write(to: legacySnapshotURL(displayID: displayID), options: .atomic)
            // The loader tries the HEIC first: an older one left beside
            // this PNG would win.
            try? fm.removeItem(at: url)
        }
    } catch {
        debugLog("  [SnapshotCache] write failed for did=\(displayID) at \(url.path): \(error)")
        return false
    }
    // The picture is on disk: now its position, before anything else can
    // write this display's picture.
    if let position { writeSavedPosition(position) }
    snapshotLedger.withLock { $0.wrote(sequence, display: displayID, identity: identity) }
    return true
}

// MARK: - Cheap pixel-buffer → BGRA (the CIContext-render replacement)

/// Convert a decoded video pixel buffer (BGRA or 8-bit biplanar YCbCr —
/// the formats VideoToolbox hands us for SDR content) into BGRA bytes
/// at `destination` (rowBytes-strided). Returns false for formats we
/// don't handle (10-bit HDR etc.) — callers fall back to the CIContext
/// path. A 4K vImage convert runs ~10-20 ms vs ~250 ms for the
/// CIContext render it replaces (which fired 2-3× inside the first
/// second of every saver engage — 2026-07-27 analysis).
func blitBGRA(from buffer: CVPixelBuffer, to destination: UnsafeMutableRawPointer, rowBytes: Int) -> Bool {
    let format = CVPixelBufferGetPixelFormatType(buffer)
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    guard width > 0, height > 0 else { return false }
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

    var dst = vImage_Buffer(
        data: destination,
        height: vImagePixelCount(height),
        width: vImagePixelCount(width),
        rowBytes: rowBytes
    )

    switch format {
    case kCVPixelFormatType_32BGRA:
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
        var src = vImage_Buffer(
            data: base,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: CVPixelBufferGetBytesPerRow(buffer)
        )
        return vImageCopyBuffer(&src, &dst, 4, vImage_Flags(kvImageNoFlags)) == kvImageNoError

    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
         kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let cbcrBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return false }
        var srcY = vImage_Buffer(
            data: yBase,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        )
        var srcCbCr = vImage_Buffer(
            data: cbcrBase,
            height: vImagePixelCount(height / 2),
            width: vImagePixelCount(width / 2),
            rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        )
        var info = vImage_YpCbCrToARGB()
        var pixelRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            ? vImage_YpCbCrPixelRange(Yp_bias: 0, CbCr_bias: 128, YpRangeMax: 255,
                                      CbCrRangeMax: 255, YpMax: 255, YpMin: 0,
                                      CbCrMax: 255, CbCrMin: 0)
            : vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235,
                                      CbCrRangeMax: 240, YpMax: 235, YpMin: 16,
                                      CbCrMax: 240, CbCrMin: 16)
        guard vImageConvert_YpCbCrToARGB_GenerateConversion(
            kvImage_YpCbCrToARGBMatrix_ITU_R_709_2, &pixelRange, &info,
            kvImage420Yp8_CbCr8, kvImageARGB8888, vImage_Flags(kvImageNoFlags)
        ) == kvImageNoError else { return false }
        // Output memory order BGRA — matching the 'BGRA' reply
        // IOSurfaces and the premultipliedFirst|byteOrder32Little
        // CGImages used across the snapshot path. permuteMap indexes
        // into semantic ARGB.
        var permuteMap: [UInt8] = [3, 2, 1, 0]
        return vImageConvert_420Yp8_CbCr8ToARGB8888(
            &srcY, &srcCbCr, &dst, &info, &permuteMap, 255, vImage_Flags(kvImageNoFlags)
        ) == kvImageNoError

    default:
        return false
    }
}

/// BGRA CGImage from a decoded pixel buffer via the vImage blit — the
/// cheap replacement for a CIContext render when a CGImage is actually
/// needed (the PNG cache write). nil for unhandled formats.
func bgraCGImage(from buffer: CVPixelBuffer) -> CGImage? {
    // Refuse what the blit can't convert BEFORE building the bitmap: a 4K
    // context is 33 MB, and every 10-bit frame (all 4K video) came this
    // far only to fail in the blit.
    switch CVPixelBufferGetPixelFormatType(buffer) {
    case kCVPixelFormatType_32BGRA,
         kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
         kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        break
    default:
        return nil
    }
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    guard width > 0, height > 0,
          let ctx = CGContext(
              data: nil, width: width, height: height, bitsPerComponent: 8,
              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
          ),
          let data = ctx.data,
          blitBGRA(from: buffer, to: data, rowBytes: ctx.bytesPerRow) else { return nil }
    return ctx.makeImage()
}

/// Load the last cached frame for this display. Returns nil if no
/// snapshot has been written yet (first cold start ever) or if the
/// file is unreadable. Caller falls back to `aerialBlue`.
func loadCachedSnapshotImage(displayID: UInt32) -> CGImage? {
    // HEIC first, then the pre-2026-09 PNG (kept readable so an upgrade
    // doesn't cold-boot to aerial blue).
    for url in [snapshotURL(displayID: displayID), legacySnapshotURL(displayID: displayID)] {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let rep = NSBitmapImageRep(data: data) else { continue }
        return rep.cgImage
    }
    return nil
}
