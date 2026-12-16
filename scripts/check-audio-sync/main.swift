// Self-check for AudioSync: jitter, drift and jumps in a simulated sound queue. Run:
//   swiftc Sources/Suzul/AudioSync.swift scripts/check-audio-sync/main.swift -o /tmp/check-audio-sync && /tmp/check-audio-sync
let dt = 0.01

/// Runs 60 s. `want(t)` is the wanted queue; returns the corrections made and the final error.
func run(start: Double, want: (Double) -> Double) -> (pads: Int, drops: Int, error: Double) {
    var sync = AudioSync(), queued = start, dropping = 0.0, pads = 0, drops = 0
    for i in 0..<6000 {
        let w = want(Double(i) * dt)
        var add = dt
        if dropping > 0 { let d = min(dropping, add); dropping -= d; add -= d }
        else {
            switch sync.step(queued: queued, want: w, dt: dt) {
            case .play: break
            case .pad(let s): pads += 1; queued += s
            case .drop(let s): drops += 1; dropping = s; let d = min(dropping, add); dropping -= d; add -= d
            }
        }
        queued = max(0, queued + add - dt)
    }
    return (pads, drops, queued - want(60))
}

var r = run(start: 0.05) { 0.05 + (Int($0 / dt) % 2 == 0 ? 0.01 : -0.01) }
precondition(r.pads == 0 && r.drops == 0, "jitter of 10 ms must not cut the sound: \(r)")
r = run(start: 0.05) { $0 < 10 ? 0.05 : 0.07 }
precondition(r.pads == 0 && r.drops == 0, "a 20 ms change leaves the sound alone: \(r)")
r = run(start: 0.05) { ($0 > 20 && $0 < 22.5) ? 0.10 : 0.05 }
precondition(r.pads == 0 && r.drops == 0, "a 2 s spike of 50 ms in the picture delay leaves the sound alone: \(r)")
r = run(start: 0.05) { 0.05 + 0.001 * $0 }
precondition(r.pads == 1 && r.drops == 0 && abs(r.error) < 0.02, "1 ms/s drift: one pad when 40 ms is passed: \(r)")
r = run(start: 0.05) { $0 < 10 ? 0.05 : 0.15 }
precondition(r.pads == 1 && r.drops == 0 && abs(r.error) < 0.005, "100 ms longer: one pad: \(r)")
r = run(start: 0.15) { _ in 0.05 }
precondition(r.pads == 0 && r.drops == 1 && abs(r.error) < 0.005, "100 ms too long: one drop: \(r)")
r = run(start: 0.05) { _ in 0.01 }
precondition(r.pads == 0 && r.drops == 0, "a short wanted queue is held at 30 ms, not chased: \(r)")
r = run(start: 0) { _ in 0.05 }
precondition(r.pads == 1 && r.drops == 0 && abs(r.error) < 0.005, "empty queue is filled at once: \(r)")
// The output's clock runs slightly fast and drains the queue: it is refilled before a render pass can come up short.
var sync = AudioSync(), queued = 0.03, lowest = 1.0
for _ in 0..<60000 {
    if case .pad(let s) = sync.step(queued: queued, want: 0.03, dt: dt) { queued += s }
    lowest = min(lowest, queued)
    queued = max(0, queued + dt - dt * 1.0005)
}
precondition(lowest > 0.012, "drift must not drain the queue below a render pass: \(lowest)")
print("AudioSync OK")
