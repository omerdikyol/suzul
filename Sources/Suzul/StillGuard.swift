import CoreVideo
import Foundation

/// Keeps the still parts of the picture (HUD text, crosshair, health bars, the minimap's frame) sharp in generated
/// frames. The interpolator moves every pixel with the motion around it, so a static HUD over a fast-moving scene
/// gets smeared. Here the two real frames are compared in 4x4 blocks; a block that is the same in both (within
/// `tolerance` levels, for capture noise: PS5 repeats differ by up to 4 levels at HUD edges) is copied from the
/// current real frame into each generated frame.
///
/// Known limits: anything semi-transparent or rotating (GTA's minimap map itself) is not still and is not helped.
/// An object that crosses a block between the two real frames, but is in neither, would be cut from that block of
/// the generated frame; it would have to move more than a block's width past it in one frame interval.
enum StillGuard {
    /// All buffers 4:2:0 bi-planar of the same size. Returns the share of blocks copied (0...1).
    @discardableResult
    static func apply(prev a: CVPixelBuffer, cur b: CVPixelBuffer, to gens: [CVPixelBuffer], tolerance: Int = 8) -> Double {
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
        guard let (ay, ays) = plane(a, 0), let (auv, auvs) = plane(a, 1), let (by, bys) = plane(b, 0), let (buv, buvs) = plane(b, 1) else { return 0 }
        let gp = gens.compactMap { g -> (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt8>, Int)? in
            guard let (y, ys) = plane(g, 0), let (uv, uvs) = plane(g, 1) else { return nil }
            return (y, ys, uv, uvs)
        }
        guard gp.count == gens.count else { return 0 }

        let bw = w / 4, bh = h / 4
        var still = [Bool](repeating: false, count: bw)
        var copied = 0
        for bry in 0..<bh {
            // Which blocks in this row are still: 4 brightness rows and the 2 colour rows under them, 4 bytes wide each.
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
                still[bx] = ok
            }
            // Copy runs of still blocks from the real frame into every generated frame.
            var bx = 0
            while bx < bw {
                guard still[bx] else { bx += 1; continue }
                var end = bx
                while end < bw, still[end] { end += 1 }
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
