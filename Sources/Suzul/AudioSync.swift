/// Decides when the sound's queue is corrected (see DelayedAudio). The sound itself is never resampled: the queue
/// is left alone while it stays within 40 ms of the wanted length, and only a bigger error, or a queue about to run dry, adds
/// silence or leaves some sound out (the caller smooths both ends over 10 ms).
struct AudioSync {
    static let resyncAt = 0.040      // s of smoothed error; ordinary jitter is a few ms
    static let smoothing = 4.0       // s, time constant of the error filter: a picture delay spike of a second or two is ignored
    static let minQueue = 0.030      // s; headroom so that one late capture callback cannot run the queue dry

    /// s; below this the queue is refilled. More than one render pass (about 12 ms): waiting until it is empty means
    /// seconds of short gaps first, as clock drift drains it, each one a click.
    static let lowWater = 0.015

    enum Action: Equatable {
        case play                    // schedule the chunk as it is
        case pad(Double)             // add this much silence first
        case drop(Double)            // leave out this much of the incoming sound
    }
    private var error = 0.0

    /// - queued: seconds scheduled but not yet played (0 or less: the queue ran dry)
    /// - want: how many there should be
    /// - dt: length of the chunk about to be scheduled
    mutating func step(queued: Double, want: Double, dt: Double) -> Action {
        let want = max(want, Self.minQueue)
        if queued < Self.lowWater { error = 0; return .pad(want - max(0, queued)) }
        let now = queued - want
        error += (now - error) * min(1, dt / Self.smoothing)
        if abs(error) > Self.resyncAt, now * error > 0 { error = 0; return now > 0 ? .drop(now) : .pad(-now) }
        return .play
    }
}
