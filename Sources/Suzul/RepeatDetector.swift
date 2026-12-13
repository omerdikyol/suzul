import CoreVideo

/// Tells repeated frames from new ones.
///
/// A console running a 30 fps game still sends 60 frames a second: every game frame arrives twice. Frame
/// generation needs the real frames only, so each arriving frame is compared with the last accepted one.
struct RepeatDetector {
    enum CadenceMode: Int, CaseIterable {
        /// Automatically detects 30 fps (2:2) vs 60 fps vs still pictures with phase-lock stabilization.
        case auto = 0
        /// Locks to a 30 fps game inside a 60 Hz stream (drops every alternating frame, resyncing only on cuts/drops).
        case lock30 = 1
        var label: String { self == .auto ? "auto" : "30 fps lock" }
    }

    var cadenceMode: CadenceMode = .auto

    /// Frames scoring below this are treated as repeats. Found automatically; 0 means "skip nothing".
    private(set) var threshold = 0.5
    /// True when the detector has locked onto a 2:2 (30 fps in 60 Hz) alternating rhythm.
    private(set) var cadenceLocked = false
    /// Estimated median diff of real frames when cadence is locked.
    private var realMedian = 2.0
    /// Whether the *next* arriving frame is expected to be a repeat of the last accepted real frame.
    private var expectRepeat = false
    private var recent: [Double] = []
    private var learned = 0

    /// How long look-alike frames may be skipped before one is let through anyway, in seconds.
    let maxHold = 0.045

    mutating func reset() {
        threshold = 0.5
        cadenceLocked = false
        realMedian = 2.0
        expectRepeat = false
        recent.removeAll()
        learned = 0
    }

    /// Decides whether the arriving frame (with `diff` against `prev`, `dt` seconds after `prevCap`) is a repeat.
    mutating func shouldDrop(diff: Double, dt: Double) -> Bool {
        learn(diff)
        guard dt < maxHold else {
            expectRepeat = true
            return false
        }
        if cadenceMode == .lock30 {
            // In explicit 30 fps lock: drop the expected alternating frame unless a huge jump (> 6.0) indicates a dropped input frame flipped phase.
            if expectRepeat && dt < 0.024 && diff < max(threshold * 2.0, 4.0) {
                expectRepeat = false
                return true
            }
            expectRepeat = true
            return false
        }
        // Auto mode: standard learned threshold, plus phase-locked assist when 2:2 rhythm is established.
        let isRepeat: Bool
        if diff < threshold {
            isRepeat = true
        } else if cadenceLocked && expectRepeat && dt < 0.023 && diff < min(max(threshold * 1.6, realMedian * 0.42), 2.5) {
            isRepeat = true
        } else {
            isRepeat = false
        }
        expectRepeat = !isRepeat
        return isRepeat
    }

    mutating func learn(_ score: Double) {
        recent.append(min(score, 50)); if recent.count > 30 { recent.removeFirst() }
        learned += 1
        guard recent.count >= 30, learned % 5 == 0 else { return }
        let v = recent.sorted(), n = v.count
        var best = 0.0, at = 0.0
        for i in (n / 5)..<(n * 4 / 5) {
            let lo = v[i] + 0.02, hi = v[i + 1] + 0.02
            if hi / lo > best { best = hi / lo; at = (lo * hi).squareRoot() }
        }
        if let cad = Self.cadenceInfo(recent) {
            cadenceLocked = true
            realMedian = cad.hi
            threshold = best >= 1.7 ? min(at, 2.0) : cad.cut
        } else {
            cadenceLocked = false
            threshold = best >= 1.7 ? min(at, 1.0) : 0
        }
    }

    /// Fallback for when the scores have no clear gap: look for the low-high-low-high rhythm of a 30 fps game in
    /// a 60 Hz stream.
    static func cadenceThreshold(_ r: [Double]) -> Double? {
        cadenceInfo(r)?.cut
    }

    private static func cadenceInfo(_ r: [Double]) -> (cut: Double, lo: Double, hi: Double)? {
        guard r.count >= 30 else { return nil }
        func median(_ p: Int) -> Double { let v = stride(from: p, to: r.count, by: 2).map { r[$0] }.sorted(); return v[v.count / 2] }
        let m0 = median(0), m1 = median(1)
        let lowPhase = m0 < m1 ? 0 : 1, lo = min(m0, m1), hi = max(m0, m1)
        guard hi >= lo * 1.4 + 0.02 else { return nil }
        var agree = 0
        for i in 1..<r.count {
            let (l, h) = i % 2 == lowPhase ? (r[i], r[i - 1]) : (r[i - 1], r[i])
            if l < h { agree += 1 }
        }
        guard Double(agree) >= Double(r.count - 1) * 0.9 else { return nil }
        return (min((lo * hi).squareRoot(), 3), lo, hi)
    }

    /// Returns luma pointer, row stride, width, height, horizontal byte step (1 for 4:2:0, 2 for 4:2:2), and byte offset (0 or 1).
    static func lumaLayout(_ p: CVPixelBuffer) -> (ptr: UnsafePointer<UInt8>, stride: Int, width: Int, height: Int, step: Int, offset: Int)? {
        if CVPixelBufferIsPlanar(p) {
            guard let r = CVPixelBufferGetBaseAddressOfPlane(p, 0) else { return nil }
            return (UnsafePointer(r.assumingMemoryBound(to: UInt8.self)), CVPixelBufferGetBytesPerRowOfPlane(p, 0),
                    CVPixelBufferGetWidthOfPlane(p, 0), CVPixelBufferGetHeightOfPlane(p, 0), 1, 0)
        } else {
            guard let r = CVPixelBufferGetBaseAddress(p) else { return nil }
            let fmt = CVPixelBufferGetPixelFormatType(p)
            let off = (fmt == kCVPixelFormatType_422YpCbCr8) ? 1 : 0  // 2vuy: Cb Y0 Cr Y1; yuvs: Y0 Cb Y1 Cr
            return (UnsafePointer(r.assumingMemoryBound(to: UInt8.self)), CVPixelBufferGetBytesPerRow(p),
                    CVPixelBufferGetWidth(p), CVPixelBufferGetHeight(p), 2, off)
        }
    }

    /// How different two frames' brightness histograms are, 0 (same) to 1 (no overlap), on a sparse grid.
    static func histogramDistance(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        func hist(_ p: CVPixelBuffer) -> [Int] {
            CVPixelBufferLockBaseAddress(p, .readOnly); defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
            var h = [Int](repeating: 0, count: 32)
            guard let l = lumaLayout(p) else { return h }
            var y = 0
            while y < l.height {
                let row = l.ptr + y * l.stride + l.offset
                var x = 0
                while x < l.width { h[Int(row[x * l.step]) >> 3] += 1; x += 8 }
                y += 8
            }
            return h
        }
        let ha = hist(a), hb = hist(b), n = ha.reduce(0, +)
        guard n > 0 else { return 0 }
        return Double(zip(ha, hb).map { abs($0 - $1) }.reduce(0, +)) / Double(2 * n)
    }

    /// True when `b` looks like a different shot from `a`, not the same shot moved.
    static func isCut(_ a: CVPixelBuffer, _ b: CVPixelBuffer, diff: Double) -> Bool {
        diff > 20 && histogramDistance(a, b) > 0.35
    }

    /// Mean absolute brightness difference on a sparse grid. Small values mean "same frame again".
    static func difference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let la = lumaLayout(a), let lb = lumaLayout(b) else { return 255 }
        let w = min(la.width, lb.width), h = min(la.height, lb.height)
        var sum = 0, n = 0, y = 0
        while y < h {
            let ra = la.ptr + y * la.stride + la.offset
            let rb = lb.ptr + y * lb.stride + lb.offset
            var x = 0
            while x < w { sum += abs(Int(ra[x * la.step]) - Int(rb[x * lb.step])); n += 1; x += 6 }
            y += 6
        }
        return n == 0 ? 255 : Double(sum) / Double(n)
    }
}
