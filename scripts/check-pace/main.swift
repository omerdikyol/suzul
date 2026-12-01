// Self-check for FramePace (1% low). Run:
//   swiftc Sources/MacFrameGen/FramePace.swift scripts/check-pace/main.swift -o /tmp/check-pace && /tmp/check-pace
func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.5 }
var p = FramePace()
for i in 0..<99 { p.add(gap: 1 / 60, at: Double(i) / 60) }
precondition(p.low1 == 0, "needs 100 gaps first")
p.add(gap: 1 / 60, at: 99 / 60)
precondition(near(p.low1, 60), "steady 60: \(p.low1)")

var s = FramePace(), t = 0.0
for i in 0..<600 { let g = i % 50 == 49 ? 0.05 : 1 / 60; t += g; s.add(gap: g, at: t) }   // a 50 ms hitch every 50 frames
precondition(near(s.low1, 20), "hitches: \(s.low1)")

var q = FramePace(); t = 0
for _ in 0..<300 { t += 1 / 60; q.add(gap: 1 / 60, at: t) }
t += 3; q.add(gap: 3, at: t)                                    // a 3 s pause is not counted
precondition(near(q.low1, 60), "pause counted: \(q.low1)")

var r = FramePace(); t = 0
for _ in 0..<200 { t += 0.05; r.add(gap: 0.05, at: t) }         // 10 s of 20 fps...
for _ in 0..<1200 { t += 1 / 120; r.add(gap: 1 / 120, at: t) }  // ...then 10 s of 120 fps: the old part ages out
precondition(near(r.low1, 120), "window: \(r.low1)")
print("ok  1% low: steady 60, hitches 20, pause ignored, 10 s window")
