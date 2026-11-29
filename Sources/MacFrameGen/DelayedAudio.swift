import AVFoundation
import CoreMedia

/// Plays the capture card's sound held back by the same amount as the picture.
///
/// Frame generation holds each real frame back (about 41 ms at 60 fps and 51 ms at 120 fps in the self-test on an
/// M4, 58 ms live with the card's own delay), so sound played straight through ran ahead of the picture. Here the
/// sound goes through an audio engine whose queue is kept at the picture's delay: each chunk should start playing
/// at its capture time plus that delay. When the queue is more than 5 ms short, silence is added; more than 5 ms
/// long, the chunk is skipped.
///
/// (A first version timed chunks onto an AVSampleBufferAudioRenderer. It reported itself playing and accepted
/// every chunk, yet nothing was heard, and it offers no way to check its output. AVAudioEngine can be checked: see
/// `outputLevel`.)
///
/// Known limits: each correction can click once; the display's and the audio device's own latencies are left out
/// (a few milliseconds each, partly cancelling).
final class DelayedAudio: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "macframegen.audio", qos: .userInteractive)
    /// The format asked of the capture output, and played: 48 kHz stereo, 32-bit float, one buffer per channel.
    static let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    static var captureSettings: [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
         AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true, AVLinearPCMIsBigEndianKey: false]
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private weak var session: AVCaptureSession?
    private let delay: () -> Double
    private var scheduled: AVAudioFramePosition = 0     // frames handed to the player so far
    private let lock = NSLock()
    private var level: Float = 0

    /// 0 mutes, 1 is full volume.
    var volume: Float {
        get { player.volume }
        set { player.volume = newValue }
    }
    /// Loudest sample going to the speakers in the last tenth of a second or so (0 to 1). For checking that sound plays.
    var outputLevel: Float { lock.lock(); defer { lock.unlock() }; return level }

    init(session: AVCaptureSession, delay: @escaping () -> Double) {
        self.session = session; self.delay = delay
        super.init()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Self.format)
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 4800, format: nil) { [weak self] b, _ in
            guard let self, let ch = b.floatChannelData else { return }
            var m: Float = 0
            for c in 0..<Int(b.format.channelCount) { for i in 0..<Int(b.frameLength) { m = max(m, abs(ch[c][i])) } }
            self.lock.lock(); self.level = m; self.lock.unlock()
        }
        do { try engine.start(); player.play() } catch { NSLog("MacFrameGen: audio engine did not start: \(error)") }
    }

    func stop() { queue.async { self.player.stop(); self.engine.stop() } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pcm = Self.pcm(sb) else { return }
        var t = CMSampleBufferGetPresentationTimeStamp(sb)
        if let clk = session?.synchronizationClock { t = CMSyncConvertTime(t, from: clk, to: CMClockGetHostTimeClock()) }
        let rate = Self.format.sampleRate

        // How much is queued but not yet played, against how much should be: this chunk is due at capture + delay.
        let played = player.lastRenderTime.flatMap { player.playerTime(forNodeTime: $0) }?.sampleTime ?? 0
        let queued = Double(scheduled - max(0, played)) / rate
        let want = t.seconds + delay() - CMClockGetTime(CMClockGetHostTimeClock()).seconds
        if queued > want + 0.005 { return }                              // ahead: skip this chunk
        if queued < want - 0.005, let gap = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount((want - queued) * rate)) {
            gap.frameLength = gap.frameCapacity                         // behind: pad with silence (zeroed)
            for c in 0..<Int(Self.format.channelCount) { memset(gap.floatChannelData![c], 0, Int(gap.frameLength) * 4) }
            player.scheduleBuffer(gap); scheduled += AVAudioFramePosition(gap.frameLength)
        }
        player.scheduleBuffer(pcm); scheduled += AVAudioFramePosition(pcm.frameLength)
    }

    /// Copies a captured chunk into a buffer the player takes. Nil if it is not in `format`.
    private static func pcm(_ sb: CMSampleBuffer) -> AVAudioPCMBuffer? {
        let n = CMSampleBufferGetNumSamples(sb)
        guard n > 0, let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        b.frameLength = AVAudioFrameCount(n)
        let st = CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(n), into: b.mutableAudioBufferList)
        return st == noErr ? b : nil
    }
}
