// Self-check for RepeatDetector: repeat thresholds and scene cuts. Run:
//   swiftc Sources/MacFrameGen/RepeatDetector.swift scripts/check-repeats/main.swift -o /tmp/check-repeats && /tmp/check-repeats
func run(_ scores: [Double]) -> Double { var d = RepeatDetector(); scores.forEach { d.learn($0) }; return d.threshold }
func noisy(_ x: Double, _ i: Int) -> Double { x * (1 + 0.08 * Double((i * 7919) % 11 - 5) / 5) }
let ps5Slow = (0..<90).map { noisy($0 % 2 == 0 ? 0.15 : 0.27, $0) }       // measured PS5, slow scene
let motion = (0..<90).map { noisy($0 % 2 == 0 ? 0.45 : 7.0, $0) }         // measured PS5, motion
let real60 = (0..<90).map { noisy(0.27, $0 * 3 + 1) }                       // true 60 fps, no rhythm
let still = [Double](repeating: 0, count: 90)                               // still picture
let t1 = run(ps5Slow), t2 = run(motion), t3 = run(real60), t4 = run(still)
precondition(t1 > 0.16 && t1 < 0.25, "PS5 slow scene: repeats not separated (\(t1))")
precondition(t2 > 0.5 && t2 <= 3, "motion: \(t2)")
precondition(t3 == 0, "true 60 fps must skip nothing (\(t3))")
precondition(t4 == 0, "still picture must skip nothing (\(t4))")
print("ok  ps5-slow \(t1)  motion \(t2)  60fps \(t3)  still \(t4)")

// Scene cuts: a different shot is a cut; the same shot panned 40 px is not.
import CoreVideo
func frame(_ fill: (Int, Int) -> UInt8) -> CVPixelBuffer {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &b)
    CVPixelBufferLockBaseAddress(b!, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(b!, 0)!.assumingMemoryBound(to: UInt8.self), st = CVPixelBufferGetBytesPerRowOfPlane(b!, 0)
    for r in 0..<720 { for x in 0..<1280 { y[r * st + x] = fill(x, r) } }
    CVPixelBufferUnlockBaseAddress(b!, [])
    return b!
}
func outdoor(_ x: Int, _ r: Int) -> UInt8 { r < 300 ? UInt8(150 + (x / 7 + r / 5) % 60) : UInt8(40 + ((x * 3) ^ (r * 5)) % 90) }  // sky over ground
func indoor(_ x: Int, _ r: Int) -> UInt8 { UInt8(20 + ((x / 40 + r / 40) % 2) * 25 + (x ^ r) % 12) }                        // dark room
let shotA = frame(outdoor), panned = frame { outdoor($0 + 40, $1) }, shotB = frame(indoor)
let dPan = RepeatDetector.difference(shotA, panned), dCut = RepeatDetector.difference(shotA, shotB)
precondition(!RepeatDetector.isCut(shotA, panned, diff: dPan), "a pan was taken for a cut (diff \(dPan), hist \(RepeatDetector.histogramDistance(shotA, panned)))")
precondition(RepeatDetector.isCut(shotA, shotB, diff: dCut), "a cut was missed (diff \(dCut), hist \(RepeatDetector.histogramDistance(shotA, shotB)))")
print(String(format: "ok  cuts: pan diff %.1f hist %.2f -> no cut; new shot diff %.1f hist %.2f -> cut",
             dPan, RepeatDetector.histogramDistance(shotA, panned), dCut, RepeatDetector.histogramDistance(shotA, shotB)))
