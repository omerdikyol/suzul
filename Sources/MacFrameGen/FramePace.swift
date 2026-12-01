import Foundation

/// "1% low": the frame rate of the slowest 1% of hand-overs to the display over the last 10 seconds, the way
/// overlay tools such as RTSS report it. "60 fps" can hide stutter; this shows it (GTA 6 on a PS5 holds a frame for
/// 50 ms about 1.5 times a second, which a plain average misses).
struct FramePace {
    private var gaps: [(at: Double, gap: Double)] = []
    /// Seconds of history kept.
    let window = 10.0

    /// Records the time since the previous hand-over. Gaps over half a second are pauses, not stutter, and skipped.
    mutating func add(gap: Double, at t: Double) {
        if gap > 0, gap < 0.5 { gaps.append((t, gap)) }
        if let first = gaps.first, t - first.at > window { gaps.removeAll { t - $0.at > window } }
    }

    /// The last `n` gaps in milliseconds, oldest first.
    func recent(_ n: Int) -> [Double] { gaps.suffix(n).map { $0.gap * 1000 } }

    /// The 1% low in frames per second, or 0 with fewer than 100 gaps to judge by.
    var low1: Double { Self.low1(gaps.map { $0.gap }) }

    static func low1(_ g: [Double]) -> Double {
        guard g.count >= 100 else { return 0 }
        let s = g.sorted()
        return 1 / s[min(s.count - 1, Int(Double(s.count) * 0.99))]
    }
}
