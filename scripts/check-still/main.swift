// Self-check and timing for StillGuard. Run:
//   swiftc -O Sources/MacFrameGen/StillGuard.swift scripts/check-still/main.swift -o /tmp/check-still && /tmp/check-still
import CoreVideo
import Foundation

func make(_ w: Int, _ h: Int, _ fill: (Int, Int) -> UInt8) -> CVPixelBuffer {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &b)
    let p = b!
    CVPixelBufferLockBaseAddress(p, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self), ys = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
    let uv = CVPixelBufferGetBaseAddressOfPlane(p, 1)!.assumingMemoryBound(to: UInt8.self), uvs = CVPixelBufferGetBytesPerRowOfPlane(p, 1)
    for r in 0..<h { for x in 0..<w { y[r * ys + x] = fill(x, r) } }
    for r in 0..<h / 2 { for x in 0..<w { uv[r * uvs + x] = 128 } }
    CVPixelBufferUnlockBaseAddress(p, [])
    return p
}
func lumaAt(_ p: CVPixelBuffer, _ x: Int, _ r: Int) -> UInt8 {
    CVPixelBufferLockBaseAddress(p, .readOnly); defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
    return CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self)[r * CVPixelBufferGetBytesPerRowOfPlane(p, 0) + x]
}

let w = 1920, h = 1080
let hud = (x: 100..<400, y: 900..<960)                      // a still HUD bar
func inHud(_ x: Int, _ r: Int) -> Bool { hud.x.contains(x) && hud.y.contains(r) }
// Background: random texture that moves 5 px between the two real frames (no block matches by chance).
func tex(_ x: Int, _ r: Int) -> UInt8 { var v = UInt32(truncatingIfNeeded: x &* 73856093 ^ r &* 19349663); v ^= v >> 13; v = v &* 0x5bd1e995; v ^= v >> 15; return UInt8(16 + v % 220) }
let a = make(w, h) { x, r in inHud(x, r) ? 235 : tex(x, r) }
let b = make(w, h) { x, r in inHud(x, r) ? 235 : tex(x + 5, r) }
// Add capture-like noise (up to 4 levels) to the HUD in the current frame.
CVPixelBufferLockBaseAddress(b, [])
let by = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self), bys = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
for r in hud.y where r % 3 == 0 { for x in hud.x where x % 5 == 0 { by[r * bys + x] = 231 } }
CVPixelBufferUnlockBaseAddress(b, [])
let g = make(w, h) { _, _ in 16 }                            // a "smeared" generated frame

let share = StillGuard.apply(prev: a, cur: b, to: [g])
precondition(lumaAt(g, 250, 930) == lumaAt(b, 250, 930), "HUD pixel was not restored")
precondition(lumaAt(g, 300, 903) == 231, "noisy HUD pixel should come from the current frame")
precondition(lumaAt(g, 1000, 300) == 16, "moving background must keep the generated pixel")
precondition(share > 0.005 && share < 0.02, "unexpected share of still blocks: \(share)")

let t0 = CFAbsoluteTimeGetCurrent()
for _ in 0..<50 { StillGuard.apply(prev: a, cur: b, to: [g]) }
let worst = make(w, h) { x, r in tex(x, r) }   // all still: compare and copy everything
let t1 = CFAbsoluteTimeGetCurrent()
for _ in 0..<50 { StillGuard.apply(prev: worst, cur: worst, to: [g, g, g]) }
let t2 = CFAbsoluteTimeGetCurrent()
print(String(format: "ok  still share %.3f  1080p: %.2f ms (mostly moving), %.2f ms (all still, 3 generated frames)",
             share, (t1 - t0) / 50 * 1000, (t2 - t1) / 50 * 1000))
