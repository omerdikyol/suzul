import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Wraps Apple's low-latency frame interpolator (`VTLowLatencyFrameInterpolation`, macOS 26+).
/// Given two real frames it produces the frame halfway between them.
final class FrameGenerator {
    /// The interpolator accepts at most 1920x1080.
    static let maxWidth = 1920, maxHeight = 1080
    /// The most pixels one interpolation accepts on macOS 26.6 (measured on an M4): 1280x720 worth.
    static let fallbackPixels = 1280 * 720
    /// In tiled mode, how far each tile reaches past the seam it shares with its neighbour, in pixels.
    /// That strip is generated but thrown away, because flow near a tile's edge has nothing beyond it to match.
    static let tileMargin = 64

    /// Interpolation engine mode:
    /// - `.fast`: Apple `VTLowLatencyFrameInterpolation` (lowest latency; 4-tile feathered on macOS 26.6 at 1080p).
    /// - `.quality`: Apple `VTFrameRateConversion` (full-frame untiled 1080p optical-flow + occlusion ML, zero seams).
    enum QualityMode: Int, CaseIterable {
        case fast = 0, quality = 1
        var label: String { self == .fast ? "fast" : "quality" }
    }

    private(set) var width = 0, height = 0
    /// True when each frame is generated as four overlapping tiles (see `start`).
    private(set) var tiled = false
    /// True when running full-frame untiled `VTFrameRateConversion`.
    private(set) var usingFRC = false
    /// Off (`--no-tiles`): skip tiling and shrink the frame instead. For comparing the two.
    var allowTiles = true
    /// Fast (low-latency) vs Quality (untiled 1080p `VTFrameRateConversion`). Takes effect on the next `start`.
    var qualityMode: QualityMode = .fast
    /// Generated frames between each pair of real ones: 1 (30 -> 60 fps) or 3 (30 -> 120 fps).
    var framesBetween = 1
    private var processor: VTFrameProcessor?
    private var frcSequential = false
    private var sourcePool: CVPixelBufferPool?, outputPool: CVPixelBufferPool?   // full frame size (4:2:0)
    private var tileSrcPool: CVPixelBufferPool?, tileOutPool: CVPixelBufferPool?  // tile size, tiled mode only
    private var raw422Pool: CVPixelBufferPool?
    private var raw422Format: OSType = 0

    /// A tile's top-left corner in the frame, and the part of the frame it writes (x0..<x1, y0..<y1).
    private struct Tile { let x, y, x0, y0, x1, y1: Int }
    private var tiles: [Tile] = []
    private var tileW = 0, tileH = 0

    static var isSupported: Bool { VTLowLatencyFrameInterpolationConfiguration.isSupported }

    /// Starts an interpolator for the given size. Returns false if nothing works.
    ///
    /// The interpolator silently fails at some sizes: it starts without error and then every frame fails with
    /// "Processor is not initialized". Measured at height 1080: widths 1896-1904 fail while 1888 and 1920 work.
    /// So one real interpolation is run for each size tried, and the width is stepped down by 8 until it succeeds.
    ///
    /// The size limit also depends on the OS: on macOS 27 (M5 Pro) 1920x1080 works, but on macOS 26.6 (M4) every
    /// size above 1280x720 worth of pixels fails this way. Then the frame is cut into a 2x2 grid of overlapping
    /// tiles, each small enough, which are generated together and pasted back up to the seams. Measured on the M4:
    /// 2.1 ms a tile at 1024x604. Known limit: each tile sees only its own part of the picture, so something moving
    /// further than `tileMargin` across a seam in one frame can tear there. If tiles fail too, the frame is shrunk to
    /// fit and the upscaler makes up the rest. (macOS 27's `maximumPixelCount(forSpatialScaleFactor:)` could replace
    /// this probing there.)
    func start(width w: Int, height h: Int) -> Bool {
        stop()
        if qualityMode == .quality, framesBetween == 1, startFRC(width: w, height: h) { return true }
        if let (p, cfg, sw) = openSession(width: w, height: h, steps: 16) {
            width = sw; height = h; processor = p
            sourcePool = makePool(cfg.sourcePixelBufferAttributes, sw, h)
            outputPool = makePool(cfg.destinationPixelBufferAttributes, sw, h)
            if trialRun() { return true }
            stop()
        }
        if framesBetween == 1, allowTiles, startTiled(width: w, height: h) { return true }
        let k = min(1.0, (Double(Self.fallbackPixels) / Double(w * h)).squareRoot())
        guard k < 1 else { return false }
        return start(width: Int(Double(w) * k + 1e-6) / 16 * 16, height: Int(Double(h) * k + 1e-6) / 2 * 2)
    }

    private func startFRC(width w: Int, height h: Int) -> Bool {
        guard VTFrameRateConversionConfiguration.isSupported,
              let cfg = VTFrameRateConversionConfiguration(frameWidth: w, frameHeight: h, usePrecomputedFlow: false,
                                                           qualityPrioritization: .normal, revision: .revision1) else { return false }
        let p = VTFrameProcessor()
        guard (try? p.startSession(configuration: cfg)) != nil else { return false }
        width = w; height = h; processor = p; usingFRC = true; frcSequential = false
        sourcePool = makePool(cfg.sourcePixelBufferAttributes, w, h)
        outputPool = makePool(cfg.destinationPixelBufferAttributes, w, h)
        if trialRun() { frcSequential = false; return true }
        stop()
        return false
    }

    /// Resets sequential motion history (call on scene cuts so FRC starts fresh).
    func resetTemporalState() { frcSequential = false }

    private func startTiled(width w: Int, height h: Int) -> Bool {
        let midX = w / 4 * 2, midY = h / 4 * 2      // seams, kept even for the half-size colour plane
        let tw = min(w, (midX + Self.tileMargin + 15) / 16 * 16), th = min(h, (midY + Self.tileMargin + 1) / 2 * 2)
        guard tw < w || th < h, tw * th <= Self.fallbackPixels,
              let (p, cfg, _) = openSession(width: tw, height: th, steps: 1) else { return false }
        width = w; height = h; tileW = tw; tileH = th; processor = p; tiled = true
        tileSrcPool = makePool(cfg.sourcePixelBufferAttributes, tw, th)
        tileOutPool = makePool(cfg.destinationPixelBufferAttributes, tw, th)
        sourcePool = makePool(cfg.sourcePixelBufferAttributes, w, h)
        outputPool = makePool(cfg.destinationPixelBufferAttributes, w, h)
        tiles = [(0, 0), (1, 0), (0, 1), (1, 1)].map { c, r in
            Tile(x: c == 0 ? 0 : w - tw, y: r == 0 ? 0 : h - th,
                 x0: c == 0 ? 0 : midX, y0: r == 0 ? 0 : midY, x1: c == 0 ? midX : w, y1: r == 0 ? midY : h)
        }
        if trialRun() { return true }
        stop()
        return false
    }

    /// Opens a session at `width` x `height` and proves it with one real interpolation, stepping the width
    /// down by 8 up to `steps` times. Returns the session, its configuration and the width that worked.
    private func openSession(width w: Int, height h: Int, steps: Int) -> (VTFrameProcessor, VTLowLatencyFrameInterpolationConfiguration, Int)? {
        var w = w
        for _ in 0..<steps {
            // numberOfInterpolatedFrames 2 offers the points 1/4, 1/2 and 3/4.
            if let cfg = VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h, numberOfInterpolatedFrames: framesBetween == 1 ? 1 : 2) {
                let p = VTFrameProcessor()
                if (try? p.startSession(configuration: cfg)) != nil {
                    if let src = makePool(cfg.sourcePixelBufferAttributes, w, h), let dst = makePool(cfg.destinationPixelBufferAttributes, w, h),
                       let a = newBuffer(src), let b = newBuffer(src), case let outs = (0..<framesBetween).compactMap({ _ in newBuffer(dst) }),
                       outs.count == framesBetween, Self.run(p, a, 0, b, 1.0 / 30.0, outs) {
                        return (p, cfg, w)
                    }
                    p.endSession()
                }
            }
            w -= 8
        }
        return nil
    }

    func stop() {
        processor?.endSession()
        processor = nil; sourcePool = nil; outputPool = nil; tileSrcPool = nil; tileOutPool = nil; raw422Pool = nil; raw422Format = 0
        tiled = false; usingFRC = false; frcSequential = false; tiles = []
    }

    /// A new, uninitialised frame buffer in the layout the interpolator reads (4:2:0 bi-planar, video range).
    func newSourceBuffer() -> CVPixelBuffer? { sourcePool.flatMap(newBuffer) }

    /// Copies a captured frame into a 4:2:0 buffer the interpolator can read. Accepts both 4:2:0 bi-planar
    /// (`420v`/`420f`) and packed 4:2:2 (`yuvs`/`2vuy`), preserving the colour matrix attachment.
    func copy(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        guard let dst = newSourceBuffer() else { return nil }
        let w = min(CVPixelBufferGetWidth(src), width) & ~1
        let h = min(CVPixelBufferGetHeight(src), height) & ~1
        if CVPixelBufferIsPlanar(src) {
            Self.copyRect(from: src, 0, 0, to: dst, 0, 0, width: w, height: h)
        } else {
            Self.convert422To420(from: src, to: dst, width: w, height: h)
        }
        if let m = CVBufferCopyAttachment(src, kCVImageBufferYCbCrMatrixKey, nil) {
            CVBufferSetAttachment(dst, kCVImageBufferYCbCrMatrixKey, m, .shouldPropagate)
        }
        return dst
    }

    /// Copies a packed 4:2:2 (`yuvs`/`2vuy`) captured frame into a Metal-compatible 4:2:2 buffer so real frames
    /// keep full uncompressed 4:2:2 chroma all the way into the Metal shader.
    func copyRaw422(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let fmt = CVPixelBufferGetPixelFormatType(src)
        guard fmt == kCVPixelFormatType_422YpCbCr8_yuvs || fmt == kCVPixelFormatType_422YpCbCr8 else { return nil }
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        if raw422Pool == nil || raw422Format != fmt {
            var p: CVPixelBufferPool?
            let attrs: [String: Any] = [
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferPixelFormatTypeKey as String: fmt,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
            raw422Pool = p; raw422Format = fmt
        }
        guard let pool = raw422Pool, let dst = newBuffer(pool) else { return nil }
        CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly); CVPixelBufferUnlockBaseAddress(dst, []) }
        if let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) {
            let ss = CVPixelBufferGetBytesPerRow(src), ds = CVPixelBufferGetBytesPerRow(dst)
            let rowBytes = min(w * 2, ss, ds)
            if ss == ds && rowBytes == ss {
                memcpy(d, s, ss * h)
            } else {
                for y in 0..<h { memcpy(d + y * ds, s + y * ss, rowBytes) }
            }
        }
        if let m = CVBufferCopyAttachment(src, kCVImageBufferYCbCrMatrixKey, nil) {
            CVBufferSetAttachment(dst, kCVImageBufferYCbCrMatrixKey, m, .shouldPropagate)
        }
        return dst
    }

    /// Converts packed 4:2:2 (`yuvs`: Y0 Cb Y1 Cr, or `2vuy`: Cb Y0 Cr Y1) to bi-planar 4:2:0 (`420v`).
    private static func convert422To420(from src: CVPixelBuffer, to dst: CVPixelBuffer, width w: Int, height h: Int) {
        CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly); CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let sp = CVPixelBufferGetBaseAddress(src)?.assumingMemoryBound(to: UInt8.self),
              let dy = CVPixelBufferGetBaseAddressOfPlane(dst, 0)?.assumingMemoryBound(to: UInt8.self),
              let duv = CVPixelBufferGetBaseAddressOfPlane(dst, 1)?.assumingMemoryBound(to: UInt8.self) else { return }
        let ss = CVPixelBufferGetBytesPerRow(src)
        let dys = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
        let duvs = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)
        let is2vuy = CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_422YpCbCr8
        let pairs = w >> 1
        let y0Off = is2vuy ? 1 : 0, cbOff = is2vuy ? 0 : 1, y1Off = is2vuy ? 3 : 2, crOff = is2vuy ? 2 : 3
        for row in stride(from: 0, to: h, by: 2) {
            let s0 = sp + row * ss
            let s1 = sp + (row + 1) * ss
            let y0 = dy + row * dys
            let y1 = dy + (row + 1) * dys
            let uv = duv + (row >> 1) * duvs
            for p in 0..<pairs {
                let b = p << 2
                let x = p << 1
                y0[x]     = s0[b + y0Off]
                y0[x + 1] = s0[b + y1Off]
                y1[x]     = s1[b + y0Off]
                y1[x + 1] = s1[b + y1Off]
                uv[x]     = UInt8((Int(s0[b + cbOff]) + Int(s1[b + cbOff]) + 1) >> 1)
                uv[x + 1] = UInt8((Int(s0[b + crOff]) + Int(s1[b + crOff]) + 1) >> 1)
            }
        }
    }

    /// Generates the `framesBetween` frames evenly spaced between `previous` and `current`, in time order.
    /// Blocks until done. Returns nil if the request could not be made at all; otherwise the time taken and the
    /// frames (empty on failure).
    func interpolate(previous: CVPixelBuffer, at tPrev: Double, current: CVPixelBuffer, at tCur: Double) -> (frames: [CVPixelBuffer], seconds: Double)? {
        guard let processor, let pool = outputPool, let out = newBuffer(pool) else { return nil }
        let t0 = hostNow()
        if usingFRC {
            let outs = [out] + (1..<max(1, framesBetween)).compactMap { _ in newBuffer(pool) }
            guard outs.count == framesBetween else { return nil }
            let ok = Self.runFRC(processor, previous, tPrev, current, tCur, outs, sequential: frcSequential)
            frcSequential = ok
            return (ok ? outs : [], hostNow() - t0)
        }
        guard tiled else {
            let outs = [out] + (1..<max(1, framesBetween)).compactMap { _ in newBuffer(pool) }
            guard outs.count == framesBetween else { return nil }
            let ok = Self.run(processor, previous, tPrev, current, tCur, outs)
            return (ok ? outs : [], hostNow() - t0)
        }
        guard let sp = tileSrcPool, let op = tileOutPool else { return nil }
        var parts: [(Tile, CVPixelBuffer, CVPixelBuffer, CVPixelBuffer)] = []
        for t in tiles {
            guard let a = newBuffer(sp), let b = newBuffer(sp), let o = newBuffer(op) else { return nil }
            Self.copyRect(from: previous, t.x, t.y, to: a, 0, 0, width: tileW, height: tileH)
            Self.copyRect(from: current, t.x, t.y, to: b, 0, 0, width: tileW, height: tileH)
            parts.append((t, a, b, o))
        }
        // One after another: submitting all four before waiting measured the same, 13 ms for the whole frame.
        var failed = false
        for (_, a, b, o) in parts where !failed { failed = !Self.run(processor, a, tPrev, b, tCur, [o]) }
        if failed { return ([], hostNow() - t0) }
        for (t, _, _, o) in parts {
            Self.copyRect(from: o, t.x0 - t.x, t.y0 - t.y, to: out, t.x0, t.y0, width: t.x1 - t.x0, height: t.y1 - t.y0)
        }
        // Smoothly feather the 32 px overlap band across both tile seams so moving objects never show a hard tear line.
        if parts.count == 4 {
            let midX = tiles[0].x1, midY = tiles[0].y1
            Self.blendSeams(tl: parts[0].3, tr: parts[1].3, bl: parts[2].3, br: parts[3].3,
                            into: out, midX: midX, midY: midY, rx: tiles[1].x, by: tiles[2].y,
                            width: width, height: height, feather: min(16, Self.tileMargin / 2))
        }
        return ([out], hostNow() - t0)
    }

    /// Feathers the 2x2 tile overlap across a `2 * feather` pixel band centered on `(midX, midY)` in both Y and CbCr.
    /// `rx` is the right tiles' left X in frame coords (`w - tileW`), `by` is the bottom tiles' top Y (`h - tileH`).
    private static func blendSeams(tl: CVPixelBuffer, tr: CVPixelBuffer, bl: CVPixelBuffer, br: CVPixelBuffer,
                                   into out: CVPixelBuffer, midX: Int, midY: Int, rx: Int, by: Int,
                                   width w: Int, height h: Int, feather f: Int) {
        guard f > 0, midX >= f, midX + f <= w, midY >= f, midY + f <= h else { return }
        let bufs = [tl, tr, bl, br]
        bufs.forEach { CVPixelBufferLockBaseAddress($0, .readOnly) }
        CVPixelBufferLockBaseAddress(out, [])
        defer {
            bufs.forEach { CVPixelBufferUnlockBaseAddress($0, .readOnly) }
            CVPixelBufferUnlockBaseAddress(out, [])
        }
        func plane(_ b: CVPixelBuffer, _ p: Int) -> (UnsafeMutablePointer<UInt8>, Int)? {
            guard let ptr = CVPixelBufferGetBaseAddressOfPlane(b, p) else { return nil }
            return (ptr.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRowOfPlane(b, p))
        }

        // Plane 0: Luma (1 byte/pixel)
        if let (tly, tls) = plane(tl, 0), let (try_, trs) = plane(tr, 0),
           let (bly, bls) = plane(bl, 0), let (bry, brs) = plane(br, 0),
           let (oy, os) = plane(out, 0) {
            let band = 2 * f
            let x0 = midX - f, x1 = midX + f
            let y0 = midY - f, y1 = midY + f

            // Vertical seam (left <-> right) across full height (outside the center cross we write directly).
            for y in 0..<h {
                let isTop = y < midY
                let lRow = isTop ? (tly + y * tls) : (bly + (y - by) * bls)
                let rRow = isTop ? (try_ + y * trs) : (bry + (y - by) * brs)
                let oRow = oy + y * os
                for x in x0..<x1 {
                    let a = x - x0 + 1
                    let lv = Int(lRow[x]), rv = Int(rRow[x - rx])
                    oRow[x] = UInt8((lv * (band - a) + rv * a + f) / band)
                }
            }
            // Horizontal seam (top <-> bottom) across full width, including smooth bilinear blend at the center cross.
            for y in y0..<y1 {
                let b = y - y0 + 1
                let invB = band - b
                let tlRow = tly + y * tls, trRow = try_ + y * trs
                let blRow = bly + (y - by) * bls, brRow = bry + (y - by) * brs
                let oRow = oy + y * os
                for x in 0..<w {
                    let topV: Int, botV: Int
                    if x < x0 {
                        topV = Int(tlRow[x]); botV = Int(blRow[x])
                    } else if x >= x1 {
                        topV = Int(trRow[x - rx]); botV = Int(brRow[x - rx])
                    } else {
                        let a = x - x0 + 1, invA = band - a
                        topV = (Int(tlRow[x]) * invA + Int(trRow[x - rx]) * a + f) / band
                        botV = (Int(blRow[x]) * invA + Int(brRow[x - rx]) * a + f) / band
                    }
                    oRow[x] = UInt8((topV * invB + botV * b + f) / band)
                }
            }
        }

        // Plane 1: Interleaved CbCr (half width in pairs, half height; 2 bytes per chroma sample).
        if let (tlc, tls) = plane(tl, 1), let (trc, trs) = plane(tr, 1),
           let (blc, bls) = plane(bl, 1), let (brc, brs) = plane(br, 1),
           let (oc, os) = plane(out, 1) {
            let cf = max(1, f / 2)
            let band = 2 * cf
            let cmidX = midX / 2, cmidY = midY / 2, crx = rx / 2, cby = by / 2
            let cw = w / 2, ch = h / 2
            let cx0 = cmidX - cf, cx1 = cmidX + cf
            let cy0 = cmidY - cf, cy1 = cmidY + cf

            for y in 0..<ch {
                let isTop = y < cmidY
                let lRow = isTop ? (tlc + y * tls) : (blc + (y - cby) * bls)
                let rRow = isTop ? (trc + y * trs) : (brc + (y - cby) * brs)
                let oRow = oc + y * os
                for x in cx0..<cx1 {
                    let a = x - cx0 + 1, invA = band - a
                    let lx = x * 2, rx2 = (x - crx) * 2
                    oRow[lx]     = UInt8((Int(lRow[lx])     * invA + Int(rRow[rx2])     * a + cf) / band)
                    oRow[lx + 1] = UInt8((Int(lRow[lx + 1]) * invA + Int(rRow[rx2 + 1]) * a + cf) / band)
                }
            }
            for y in cy0..<cy1 {
                let b = y - cy0 + 1, invB = band - b
                let tlRow = tlc + y * tls, trRow = trc + y * trs
                let blRow = blc + (y - cby) * bls, brRow = brc + (y - cby) * brs
                let oRow = oc + y * os
                for x in 0..<cw {
                    let lx = x * 2, rx2 = (x - crx) * 2
                    for chIdx in 0..<2 {
                        let topV: Int, botV: Int
                        if x < cx0 {
                            topV = Int(tlRow[lx + chIdx]); botV = Int(blRow[lx + chIdx])
                        } else if x >= cx1 {
                            topV = Int(trRow[rx2 + chIdx]); botV = Int(brRow[rx2 + chIdx])
                        } else {
                            let a = x - cx0 + 1, invA = band - a
                            topV = (Int(tlRow[lx + chIdx]) * invA + Int(trRow[rx2 + chIdx]) * a + cf) / band
                            botV = (Int(blRow[lx + chIdx]) * invA + Int(brRow[rx2 + chIdx]) * a + cf) / band
                        }
                        oRow[lx + chIdx] = UInt8((topV * invB + botV * b + cf) / band)
                    }
                }
            }
        }
    }

    private static func params(_ prev: CVPixelBuffer, _ tPrev: Double, _ cur: CVPixelBuffer, _ tCur: Double, _ out: [CVPixelBuffer]) -> VTLowLatencyFrameInterpolationParameters? {
        guard let pf = VTFrameProcessorFrame(buffer: prev, presentationTimeStamp: CMTime(seconds: tPrev, preferredTimescale: 90000)),
              let cf = VTFrameProcessorFrame(buffer: cur, presentationTimeStamp: CMTime(seconds: tCur, preferredTimescale: 90000)),
              case let phases = (1...out.count).map({ Float($0) / Float(out.count + 1) }),
              case let ofs = zip(out, phases).compactMap({ VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: CMTime(seconds: tPrev + (tCur - tPrev) * Double($1), preferredTimescale: 90000)) }),
              ofs.count == out.count
        else { return nil }
        return VTLowLatencyFrameInterpolationParameters(sourceFrame: cf, previousFrame: pf, interpolationPhase: phases, destinationFrames: ofs)
    }

    /// One interpolation into every buffer of `out` (evenly spaced points), waited for. True on success.
    private static func run(_ p: VTFrameProcessor, _ prev: CVPixelBuffer, _ tPrev: Double, _ cur: CVPixelBuffer, _ tCur: Double, _ out: [CVPixelBuffer]) -> Bool {
        guard let params = params(prev, tPrev, cur, tCur, out) else { return false }
        let sem = DispatchSemaphore(value: 0)
        var err: Error?
        p.process(parameters: params, completionHandler: { _, e in err = e; sem.signal() })
        sem.wait()
        return err == nil
    }

    /// Full-frame untiled `VTFrameRateConversion` interpolation.
    private static func runFRC(_ p: VTFrameProcessor, _ prev: CVPixelBuffer, _ tPrev: Double, _ cur: CVPixelBuffer, _ tCur: Double, _ out: [CVPixelBuffer], sequential: Bool) -> Bool {
        guard let pf = VTFrameProcessorFrame(buffer: prev, presentationTimeStamp: CMTime(seconds: tPrev, preferredTimescale: 90000)),
              let cf = VTFrameProcessorFrame(buffer: cur, presentationTimeStamp: CMTime(seconds: tCur, preferredTimescale: 90000)),
              case let phases = (1...out.count).map({ Float($0) / Float(out.count + 1) }),
              case let ofs = zip(out, phases).compactMap({ VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: CMTime(seconds: tPrev + (tCur - tPrev) * Double($1), preferredTimescale: 90000)) }),
              ofs.count == out.count,
              let params = VTFrameRateConversionParameters(sourceFrame: pf, nextFrame: cf, opticalFlow: nil,
                                                           interpolationPhase: phases,
                                                           submissionMode: sequential ? .sequential : .random,
                                                           destinationFrames: ofs)
        else { return false }
        let sem = DispatchSemaphore(value: 0)
        var err: Error?
        p.process(parameters: params, completionHandler: { _, e in err = e; sem.signal() })
        sem.wait()
        return err == nil
    }

    /// Copies a `width` x `height` rectangle between two 4:2:0 bi-planar buffers. Positions and sizes must be even.
    /// The colour plane is half height, with two bytes per pair of pixels, so its byte offsets match the brightness plane's.
    private static func copyRect(from src: CVPixelBuffer, _ sx: Int, _ sy: Int, to dst: CVPixelBuffer, _ dx: Int, _ dy: Int, width w: Int, height h: Int) {
        CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly); CVPixelBufferUnlockBaseAddress(dst, []) }
        for p in 0..<2 {
            guard let s = CVPixelBufferGetBaseAddressOfPlane(src, p), let d = CVPixelBufferGetBaseAddressOfPlane(dst, p) else { continue }
            let ss = CVPixelBufferGetBytesPerRowOfPlane(src, p), ds = CVPixelBufferGetBytesPerRowOfPlane(dst, p)
            let rows = min(h >> p, CVPixelBufferGetHeightOfPlane(src, p) - (sy >> p), CVPixelBufferGetHeightOfPlane(dst, p) - (dy >> p))
            let n = min(w, ss - sx, ds - dx)
            guard rows > 0, n > 0 else { continue }
            for y in 0..<rows { memcpy(d + (dy >> p + y) * ds + dx, s + (sy >> p + y) * ss + sx, n) }
        }
    }

    private func trialRun() -> Bool {
        guard let a = newSourceBuffer(), let b = newSourceBuffer() else { return false }
        return interpolate(previous: a, at: 0, current: b, at: 1.0 / 30.0)?.frames.isEmpty == false
    }

    private func makePool(_ attrs: [String: Any], _ w: Int, _ h: Int) -> CVPixelBufferPool? {
        var a = attrs
        a[kCVPixelBufferWidthKey as String] = w; a[kCVPixelBufferHeightKey as String] = h
        a[kCVPixelBufferPixelFormatTypeKey as String] = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        if a[kCVPixelBufferIOSurfacePropertiesKey as String] == nil { a[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]() }
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, a as CFDictionary, &p)
        return p
    }
    private func newBuffer(_ pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var b: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
        return b
    }
}

/// Labels a frame's colours for the display: BT.709 matrix and primaries, and the sRGB transfer curve.
///
/// Not the BT.709 curve: macOS colour-manages that tag as a camera curve (Apple's simplified gamma 1.961) and
/// lifts the mid-tones. Measured through Core Video's colour path to an sRGB display: a mid-grey code of 126
/// came out as 139 instead of 128, 80 as 84 instead of 75, which is the washed-out, "pastel" look. A console's
/// picture is made for a gamma 2.2 display and should be shown with its code values as they are, which the sRGB
/// tag does exactly (126 -> 128), as Windows shows it. Black and white are the same either way.
func tagVideo(_ b: CVPixelBuffer) {
    CVBufferSetAttachment(b, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(b, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(b, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
}

func hostNow() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
