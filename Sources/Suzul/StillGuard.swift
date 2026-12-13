import CoreVideo
import Foundation

/// Keeps the still parts of the picture (HUD text, crosshair, health bars, the minimap's frame) sharp in generated
/// frames without freezing smooth moving backgrounds (sky, fog, shadows, roads) into 30 fps 4x4 blocks.
///
/// How it avoids blocky shimmering:
/// 1. **Multi-frame persistence**: tracks how many consecutive real-frame pairs each 4x4 block has been still,
///    requiring at least `minPersist` pairs (default 2, i.e. 3 real frames) before guarding it.
/// 2. **Disagreement / smear gate**: only overwrites a persistent still block when the generated frame actually
///    disagrees with the real frame (smeared by surrounding motion) beyond `smearThreshold`. Smooth moving sky
///    or dark areas that interpolate cleanly are left untouched.
final class StillGuard {
    private var persist: [UInt8] = []
    private var bw = 0, bh = 0

    func reset() {
        persist.removeAll(keepingCapacity: true)
        bw = 0; bh = 0
    }

    /// Stateful HUD protection with multi-frame persistence and smear gating. Returns the share of blocks copied.
    @discardableResult
    func apply(prev a: CVPixelBuffer, cur b: CVPixelBuffer, to gens: [CVPixelBuffer], tolerance: Int = 6, minPersist: UInt8 = 2, smearThreshold: Int = 10) -> Double {
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        let nbw = w / 4, nbh = h / 4
        if nbw != bw || nbh != bh {
            bw = nbw; bh = nbh
            persist = [UInt8](repeating: 0, count: bw * bh)
        }
        return Self.run(prev: a, cur: b, to: gens, tolerance: tolerance, persist: &persist, minPersist: minPersist, smearThreshold: smearThreshold)
    }

    /// Stateless single-pair convenience (used by `scripts/check-still`).
    @discardableResult
    static func apply(prev a: CVPixelBuffer, cur b: CVPixelBuffer, to gens: [CVPixelBuffer], tolerance: Int = 8) -> Double {
        var dummy: [UInt8] = []
        return run(prev: a, cur: b, to: gens, tolerance: tolerance, persist: &dummy, minPersist: 0, smearThreshold: 0)
    }

    private static func run(prev a: CVPixelBuffer, cur b: CVPixelBuffer, to gens: [CVPixelBuffer],
                            tolerance: Int, persist: inout [UInt8], minPersist: UInt8, smearThreshold: Int) -> Double {
        guard !gens.isEmpty else { return 0 }
        let all = [a, b] + gens
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        guard all.allSatisfy({ CVPixelBufferGetWidth($0) == w && CVPixelBufferGetHeight($0) == h && CVPixelBufferGetPlaneCount($0) == 2 })
        else { return 0 }
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        gens.forEach { CVPixelBufferLockBaseAddress($0, []) }
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly)
            gens.forEach { CVPixelBufferUnlockBaseAddress($0, []) }
        }
        func plane(_ x: CVPixelBuffer, _ p: Int) -> (UnsafeMutablePointer<UInt8>, Int)? {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(x, p) else { return nil }
            return (base.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRowOfPlane(x, p))
        }
        guard let (ay, ays) = plane(a, 0), let (auv, auvs) = plane(a, 1),
              let (by, bys) = plane(b, 0), let (buv, buvs) = plane(b, 1) else { return 0 }
        let gp = gens.compactMap { g -> (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt8>, Int)? in
            guard let (y, ys) = plane(g, 0), let (uv, uvs) = plane(g, 1) else { return nil }
            return (y, ys, uv, uvs)
        }
        guard gp.count == gens.count else { return 0 }

        let bw = w / 4, bh = h / 4
        let usePersist = minPersist > 0 && persist.count == bw * bh
        let g0y = gp[0].0, g0ys = gp[0].1
        var copyMask = [Bool](repeating: false, count: bw)
        var copied = 0

        for bry in 0..<bh {
            let rowIdx = bry * bw
            for bx in 0..<bw {
                var ok = true
                let x0 = bx * 4
                for r in 0..<4 where ok {
                    let pa = ay + (bry * 4 + r) * ays + x0, pb = by + (bry * 4 + r) * bys + x0
                    for i in 0..<4 where abs(Int(pa[i]) - Int(pb[i])) > tolerance { ok = false; break }
                }
                for r in 0..<2 where ok {
                    let pa = auv + (bry * 2 + r) * auvs + x0, pb = buv + (bry * 2 + r) * buvs + x0
                    for i in 0..<4 where abs(Int(pa[i]) - Int(pb[i])) > tolerance { ok = false; break }
                }

                if usePersist {
                    if ok {
                        let p = persist[rowIdx + bx]
                        if p < 255 { persist[rowIdx + bx] = p + 1 }
                    } else {
                        persist[rowIdx + bx] = 0
                    }
                    guard ok, persist[rowIdx + bx] >= minPersist else { copyMask[bx] = false; continue }
                } else {
                    guard ok else { copyMask[bx] = false; continue }
                }

                // Smear gate: only overwrite if the generated frame actually smeared/disagrees with the real HUD.
                if smearThreshold > 0 {
                    var maxDiff = 0
                    for r in 0..<4 {
                        let pb = by + (bry * 4 + r) * bys + x0, pg = g0y + (bry * 4 + r) * g0ys + x0
                        for i in 0..<4 {
                            let d = abs(Int(pb[i]) - Int(pg[i]))
                            if d > maxDiff { maxDiff = d }
                        }
                    }
                    copyMask[bx] = maxDiff >= smearThreshold
                } else {
                    copyMask[bx] = true
                }
            }

            var bx = 0
            while bx < bw {
                guard copyMask[bx] else { bx += 1; continue }
                var end = bx
                while end < bw, copyMask[end] { end += 1 }
                let x0 = bx * 4, n = (end - bx) * 4
                copied += end - bx
                for (gy, gys, guv, guvs) in gp {
                    for r in 0..<4 { memcpy(gy + (bry * 4 + r) * gys + x0, by + (bry * 4 + r) * bys + x0, n) }
                    for r in 0..<2 { memcpy(guv + (bry * 2 + r) * guvs + x0, buv + (bry * 2 + r) * buvs + x0, n) }
                }
                bx = end
            }
        }
        return bw * bh == 0 ? 0 : Double(copied) / Double(bw * bh)
    }
}
