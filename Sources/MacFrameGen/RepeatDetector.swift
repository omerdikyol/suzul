import CoreVideo

/// Tells repeated frames from new ones.
///
/// A console running a 30 fps game still sends 60 frames a second: every game frame arrives twice. Frame
/// generation needs the real frames only, so each arriving frame is compared with the last accepted one.
struct RepeatDetector {
    /// Frames scoring below this are treated as repeats. Found automatically; 0 means "skip nothing".
    ///
    /// No fixed number suits every source and scene. Measured live: repeats score about 0.1 (a clean capture
    /// card gives 0.00), real frames in a slow scene 0.3-2.5, and in motion 5 or more. Every 5 frames the last
    /// 30 scores are sorted and the cut-off is put in the widest gap between the low group and the high group,
    /// at most 1.0. If there is no clear gap (a true 60 fps source, or a still picture) nothing is skipped.
    ///
    /// It used to be the last 90 scores and a cut-off up to 3. Measured on a PS5 (three recordings, 2-3 minutes
    /// each): after fast motion the old cut-off stayed high for 1.5 s, so when the scene slowed down, real new
    /// frames scoring 1-2.8 were thrown away as repeats (a stutter), and repeats got through as new frames. PS5
    /// repeats scored 0.25-0.73. Replaying the recorded scores (old -> new): two new frames in a row, mostly
    /// repeats let through, 161 -> 75, 5412 -> 5315 and 837 -> 771; two repeats in a row, mostly real frames lost
    /// (some are the game's own hitches), 39 -> 47, 147 -> 88 and 203 -> 161; and no frame scoring above 1 skipped.
    private(set) var threshold = 0.5
    private var recent: [Double] = []
    private var learned = 0

    /// How long look-alike frames may be skipped before one is let through anyway, in seconds. Without a limit
    /// a nearly still scene, where real frames barely differ either, would freeze the picture. At 27 ms, repeats
    /// that simply arrived late were let through as new frames several times a second, so it is 45 ms.
    let maxHold = 0.045

    mutating func reset() { threshold = 0.5; recent.removeAll(); learned = 0 }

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
        // 1.7: in slow scenes the two groups were measured only about 3x apart (0.09 against 0.30).
        threshold = best >= 1.7 ? min(at, 1.0) : (Self.cadenceThreshold(recent) ?? 0)
    }

    /// Fallback for when the scores have no clear gap: look for the low-high-low-high rhythm of a 30 fps game in
    /// a 60 Hz stream. Measured on a PS5 through the same card: repeats are not exact copies and score 0.15 in a
    /// slow scene against 0.27 for real frames (Xbox repeats scored 0.00), too close for the gap test above, so
    /// every frame was taken as new and nothing was generated. A true 60 fps source or a still picture has no
    /// rhythm and returns nil. One dropped frame flips the rhythm for a window; it returns nil until it settles.
    static func cadenceThreshold(_ r: [Double]) -> Double? {
        guard r.count >= 30 else { return nil }
        func median(_ p: Int) -> Double { let v = stride(from: p, to: r.count, by: 2).map { r[$0] }.sorted(); return v[v.count / 2] }
        let m0 = median(0), m1 = median(1)
        let lowPhase = m0 < m1 ? 0 : 1, lo = min(m0, m1), hi = max(m0, m1)
        guard hi >= lo * 1.4 + 0.02 else { return nil }
        // Every neighbouring pair must agree: the low-phase frame is below the other one in at least 90% of them.
        var agree = 0
        for i in 1..<r.count {
            let (l, h) = i % 2 == lowPhase ? (r[i], r[i - 1]) : (r[i - 1], r[i])
            if l < h { agree += 1 }
        }
        guard Double(agree) >= Double(r.count - 1) * 0.9 else { return nil }
        return min((lo * hi).squareRoot(), 3)
    }

    /// How different two frames' brightness histograms are, 0 (same) to 1 (no overlap), on a sparse grid.
    /// Motion moves pixels around but keeps the histogram; a cut to another shot replaces it.
    static func histogramDistance(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        func hist(_ p: CVPixelBuffer) -> [Int] {
            CVPixelBufferLockBaseAddress(p, .readOnly); defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
            var h = [Int](repeating: 0, count: 32)
            guard let r = CVPixelBufferGetBaseAddressOfPlane(p, 0) else { return h }
            let px = r.assumingMemoryBound(to: UInt8.self), st = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
            let w = CVPixelBufferGetWidthOfPlane(p, 0), hh = CVPixelBufferGetHeightOfPlane(p, 0)
            var y = 0
            while y < hh { var x = 0; while x < w { h[Int(px[y * st + x]) >> 3] += 1; x += 8 }; y += 8 }
            return h
        }
        let ha = hist(a), hb = hist(b), n = ha.reduce(0, +)
        guard n > 0 else { return 0 }
        return Double(zip(ha, hb).map { abs($0 - $1) }.reduce(0, +)) / Double(2 * n)
    }

    /// True when `b` looks like a different shot from `a`, not the same shot moved: generating a frame between
    /// them would only blend two unrelated pictures. `diff` is `difference(a, b)`. Both tests must agree, so fast
    /// motion or a fade alone does not count. Measured over 165 s of GTA 6 on a PS5 with camera switches, menus
    /// and fast spins: fast motion scored up to 47 but at most 0.23 histogram distance (99% of frames under 0.21);
    /// cuts scored 24-67 and 0.38-1.0. A fade to black scores low on `diff` and is left to the interpolator.
    static func isCut(_ a: CVPixelBuffer, _ b: CVPixelBuffer, diff: Double) -> Bool {
        diff > 20 && histogramDistance(a, b) > 0.35
    }

    /// Mean absolute brightness difference on a sparse grid. Small values mean "same frame again".
    static func difference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let ra = CVPixelBufferGetBaseAddressOfPlane(a, 0), let rb = CVPixelBufferGetBaseAddressOfPlane(b, 0) else { return 255 }
        let pa = ra.assumingMemoryBound(to: UInt8.self), pb = rb.assumingMemoryBound(to: UInt8.self)
        let sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0), sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        let w = min(CVPixelBufferGetWidthOfPlane(a, 0), CVPixelBufferGetWidthOfPlane(b, 0))
        let h = min(CVPixelBufferGetHeightOfPlane(a, 0), CVPixelBufferGetHeightOfPlane(b, 0))
        var sum = 0, n = 0, y = 0
        while y < h {
            var x = 0
            while x < w { sum += abs(Int(pa[y * sa + x]) - Int(pb[y * sb + x])); n += 1; x += 6 }
            y += 6
        }
        return n == 0 ? 255 : Double(sum) / Double(n)
    }
}
