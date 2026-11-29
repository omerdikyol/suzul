// Self-check for RepeatDetector's thresholds. Run:
//   swiftc Sources/MacFrameGen/RepeatDetector.swift scripts/check-repeats/main.swift -o /tmp/check-repeats && /tmp/check-repeats
func run(_ scores: [Double]) -> Double { var d = RepeatDetector(); scores.forEach { d.learn($0) }; return d.threshold }
func noisy(_ x: Double, _ i: Int) -> Double { x * (1 + 0.08 * Double((i * 7919) % 11 - 5) / 5) }
let ps5Slow = (0..<90).map { noisy($0 % 2 == 0 ? 0.15 : 0.27, $0) }       // measured PS5, slow scene
let motion = (0..<90).map { noisy($0 % 2 == 0 ? 0.45 : 7.0, $0) }         // measured PS5, motion
let real60 = (0..<90).map { noisy(0.27, $0 * 3 + 1) }                       // true 60 fps, no rhythm
let still = [Double](repeating: 0, count: 90)                               // still picture
let t1 = run(ps5Slow), t2 = run(motion), t3 = run(real60), t4 = run(still)
assert(t1 > 0.16 && t1 < 0.25, "PS5 slow scene: repeats not separated (\(t1))")
assert(t2 > 0.5 && t2 <= 3, "motion: \(t2)")
assert(t3 == 0, "true 60 fps must skip nothing (\(t3))")
assert(t4 == 0, "still picture must skip nothing (\(t4))")
print("ok  ps5-slow \(t1)  motion \(t2)  60fps \(t3)  still \(t4)")
