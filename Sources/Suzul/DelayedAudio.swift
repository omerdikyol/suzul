import AVFoundation
import CoreAudio
import CoreMedia

/// Plays the capture card's sound held back by the same amount as the picture.
///
/// Frame generation holds each real frame back (about 41 ms at 60 fps and 51 ms at 120 fps in the self-test on an
/// M4, 58 ms live with the card's own delay), so sound played straight through ran ahead of the picture. Here the
/// sound goes through an audio engine whose queue is kept at the picture's delay: each chunk should start playing
/// at its capture time plus that delay. The samples are played exactly as captured. Only when the queue is more
/// than 40 ms off, or is about to run dry, is it corrected by adding silence or leaving sound out, with the join smoothed
/// over 10 ms (see AudioSync). Earlier versions corrected at 5 ms with hard cuts, then by resampling slightly.
///
/// (A first version timed chunks onto an AVSampleBufferAudioRenderer. It reported itself playing and accepted
/// every chunk, yet nothing was heard, and it offers no way to check its output. AVAudioEngine can be checked: see
/// `outputLevel` and the recording option.)
///
/// Known limits: the display's and the audio device's own latencies are left out (a few milliseconds each, partly
/// cancelling). Clicks that are already in the card's sound stay in it; the recording is how to tell.
final class DelayedAudio: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "suzul.audio", qos: .userInteractive)
    /// The format asked of the capture output, and played: 48 kHz stereo, 32-bit float, one buffer per channel.
    static let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    static var captureSettings: [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
         AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true, AVLinearPCMIsBigEndianKey: false]
    }
    private static let seamFrames = 480                 // 10 ms, over which a correction is smoothed

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var sync = AudioSync()
    private var dropping = 0                            // frames still to leave out
    private var fadeNext = false
    private var last = [Float](repeating: 0, count: 2)  // last sample scheduled, per channel
    private var stopped = false
    private var configObserver: NSObjectProtocol?
    private weak var session: AVCaptureSession?
    private let delay: () -> Double
    private var scheduled: AVAudioFramePosition = 0     // frames handed to the player so far
    private let lock = NSLock()
    private var level: Float = 0
    // Since the last takeStats(), under `lock`: corrections made, and the range of the queue's length in seconds.
    private var drops = 0, pads = 0, queueMin = Double.infinity, queueMax = -Double.infinity
    private var queuedNow = 0.0

    // Recording for diagnosis (`--record-audio`): what the card delivers, and what the player plays (before volume).
    private let recording: Bool
    private let bufferFrames: Int?                      // output device buffer size to ask for (`--audio-buffer`)
    private let writeQueue = DispatchQueue(label: "suzul.audio.write")
    private var inFile: AVAudioFile?, outFile: AVAudioFile?
    private var inFrames: AVAudioFramePosition = 0, outFrames: AVAudioFramePosition = 0   // on writeQueue

    /// 0 mutes, 1 is full volume.
    var volume: Float {
        get { player.volume }
        set { player.volume = newValue }
    }
    /// Loudest sample played (before volume) in the last tenth of a second or so (0 to 1). For checking that sound plays.
    var outputLevel: Float { lock.lock(); defer { lock.unlock() }; return level }

    /// What the sync did since the last call, for the log. Empty if no sound arrived.
    func takeStats() -> String {
        lock.lock(); defer { lock.unlock() }
        guard queueMin <= queueMax else { return "" }
        let s = String(format: "  audio drop %d  pad %d  queue %.0f..%.0f ms  level %.2f", drops, pads, queueMin * 1000, queueMax * 1000, level)
        drops = 0; pads = 0; queueMin = .infinity; queueMax = -.infinity
        return s
    }

    /// Where in the two recordings the sound heard right now is. Nil if not recording.
    func marker() -> String? {
        guard recording else { return nil }
        lock.lock(); let q = queuedNow; lock.unlock()
        let out = writeQueue.sync { Double(outFrames) / Self.format.sampleRate }
        return String(format: "out.wav %.2f s, in.wav %.2f s (queue %.0f ms)", out, out - q, q * 1000)
    }

    init(session: AVCaptureSession, delay: @escaping () -> Double, recordTo dir: URL? = nil, bufferFrames: Int? = nil) {
        self.session = session; self.delay = delay; recording = dir != nil; self.bufferFrames = bufferFrames
        super.init()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: Self.format)
        if let dir { openRecording(in: dir) }
        player.installTap(onBus: 0, bufferSize: 4800, format: Self.format) { [weak self] b, _ in
            guard let self, let ch = b.floatChannelData else { return }
            var m: Float = 0
            for c in 0..<Int(b.format.channelCount) { for i in 0..<Int(b.frameLength) { m = max(m, abs(ch[c][i])) } }
            self.lock.lock(); self.level = m; self.lock.unlock()
            self.write(b, out: true)
        }
        // A change of output device (headphones, a screen's speakers) stops the engine and resets its clocks.
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.queue.async { guard let self, !self.stopped else { return }; self.player.stop(); self.start(); NSLog("Suzul: audio engine restarted") }
        }
        start()
    }

    private func start() {
        scheduled = 0; dropping = 0; fadeNext = true; sync = AudioSync(); last = [0, 0]
        if let n = bufferFrames { setOutputBuffer(n) }      // before the engine starts: afterwards it stalls the player
        do { try engine.start(); player.play() } catch { NSLog("Suzul: audio engine did not start: \(error)") }
    }

    /// Asks the output device for a bigger buffer: fewer, longer render passes, so a busy Mac is less likely to miss
    /// one (that is heard as crackle, and is invisible to anything inside the app). Costs `n / 48000` s of delay.
    private func setOutputBuffer(_ n: Int) {
        var id = engine.outputNode.auAudioUnit.deviceID, frames = UInt32(n)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
        var now = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &now); id = 0
        NSLog("Suzul: output buffer asked for \(n) frames: \(st == noErr ? "now \(now)" : "refused (\(st)), still \(now)")")
    }

    func stop() {
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        queue.async { self.stopped = true; self.player.stop(); self.engine.stop() }
        writeQueue.sync { self.inFile = nil; self.outFile = nil }      // closing the files finishes the WAV headers
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard engine.isRunning, var pcm = Self.pcm(sb) else { return }
        write(pcm, out: false)
        var t = CMSampleBufferGetPresentationTimeStamp(sb)
        if let clk = session?.synchronizationClock { t = CMSyncConvertTime(t, from: clk, to: CMClockGetHostTimeClock()) }
        let rate = Self.format.sampleRate

        // How much is queued but not yet played, against how much should be: this chunk is due at capture + delay.
        let played = playedFrames()
        scheduled = max(scheduled, played)      // the player's clock runs on while the queue is dry
        let queued = Double(scheduled - played) / rate
        let want = t.seconds + delay() - CMClockGetTime(CMClockGetHostTimeClock()).seconds
        lock.lock(); queuedNow = queued; queueMin = min(queueMin, queued); queueMax = max(queueMax, queued); lock.unlock()

        if dropping == 0 {
            switch sync.step(queued: queued, want: want, dt: Double(pcm.frameLength) / rate) {
            case .play: break
            case .pad(let seconds):
                schedule(Self.seam(from: last, silence: Int(seconds * rate)))
                fadeNext = true; count(pad: true)
            case .drop(let seconds):
                schedule(Self.seam(from: last, silence: 0))     // the sound so far fades out; the rest is left out
                dropping = max(0, Int(seconds * rate) - Self.seamFrames); fadeNext = true; count(pad: false)
            }
        }
        if dropping > 0 {
            let n = min(dropping, Int(pcm.frameLength))
            dropping -= n; fadeNext = true
            guard let rest = Self.dropFirst(n, of: pcm) else { return }
            pcm = rest
        }
        if fadeNext { Self.fadeIn(pcm); fadeNext = false }
        schedule(pcm)
    }

    private func count(pad: Bool) { lock.lock(); if pad { pads += 1 } else { drops += 1 }; lock.unlock() }

    private func schedule(_ b: AVAudioPCMBuffer?) {
        guard let b, b.frameLength > 0, let ch = b.floatChannelData else { return }
        for c in 0..<Int(Self.format.channelCount) { last[c] = ch[c][Int(b.frameLength) - 1] }
        player.scheduleBuffer(b); scheduled += AVAudioFramePosition(b.frameLength)
    }

    /// Where the player is now. Its render time only moves once per render pass (about 11 ms), so the time since
    /// then is added; without that the queue seems to jump by that much.
    private func playedFrames() -> AVAudioFramePosition {
        guard let node = player.lastRenderTime, let p = player.playerTime(forNodeTime: node) else { return 0 }
        let host = node.isHostTimeValid ? node : engine.outputNode.lastRenderTime
        var since = 0.0
        if let host, host.isHostTimeValid {
            since = CMClockGetTime(CMClockGetHostTimeClock()).seconds - AVAudioTime.seconds(forHostTime: host.hostTime)
        }
        since = max(-0.05, min(0.05, since))
        return max(0, p.sampleTime + AVAudioFramePosition(since * p.sampleRate))
    }

    // MARK: Buffers

    /// Copies a captured chunk into a buffer the player takes. Nil if it is not in `format`.
    private static func pcm(_ sb: CMSampleBuffer) -> AVAudioPCMBuffer? {
        let n = CMSampleBufferGetNumSamples(sb)
        guard n > 0, let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        b.frameLength = AVAudioFrameCount(n)
        let st = CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(n), into: b.mutableAudioBufferList)
        return st == noErr ? b : nil
    }

    /// The join for a correction: the last sample played ramps to zero over 10 ms, then `silence` frames of zeros.
    private static func seam(from last: [Float], silence: Int) -> AVAudioPCMBuffer? {
        let n = seamFrames + max(0, silence)
        guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        b.frameLength = AVAudioFrameCount(n)
        for c in 0..<Int(format.channelCount) {
            let d = b.floatChannelData![c]
            for i in 0..<n { d[i] = i < seamFrames ? last[c] * (1 - Float(i + 1) / Float(seamFrames)) : 0 }
        }
        return b
    }

    /// The buffer without its first `n` frames; nil if nothing is left.
    private static func dropFirst(_ n: Int, of b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let left = Int(b.frameLength) - n
        guard left > 0, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(left)) else { return nil }
        out.frameLength = AVAudioFrameCount(left)
        for c in 0..<Int(format.channelCount) { memcpy(out.floatChannelData![c], b.floatChannelData![c] + n, left * 4) }
        return out
    }

    /// Ramps the first 10 ms up from silence, so sound resuming after a correction does not start with a step.
    private static func fadeIn(_ b: AVAudioPCMBuffer) {
        let n = min(seamFrames, Int(b.frameLength))
        for c in 0..<Int(format.channelCount) { for i in 0..<n { b.floatChannelData![c][i] *= Float(i + 1) / Float(n) } }
    }

    // MARK: Recording

    private func openRecording(in dir: URL) {
        let stamp = Int(Date().timeIntervalSince1970)
        func open(_ name: String) -> AVAudioFile? {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
                                           AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true]
            return try? AVAudioFile(forWriting: dir.appendingPathComponent("\(stamp)-\(name).wav"), settings: settings,
                                    commonFormat: .pcmFormatFloat32, interleaved: false)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        inFile = open("in"); outFile = open("out")
        NSLog("Suzul: recording sound to \(dir.path) (\(stamp)-in.wav, \(stamp)-out.wav)")
    }

    /// Queues a copy of `b` for the in (card) or out (player) file, off the audio threads.
    private func write(_ b: AVAudioPCMBuffer, out: Bool) {
        guard recording, let copy = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength) else { return }
        copy.frameLength = b.frameLength
        for c in 0..<Int(b.format.channelCount) { memcpy(copy.floatChannelData![c], b.floatChannelData![c], Int(b.frameLength) * 4) }
        writeQueue.async {
            if out { try? self.outFile?.write(from: copy); self.outFrames += AVAudioFramePosition(copy.frameLength) }
            else { try? self.inFile?.write(from: copy); self.inFrames += AVAudioFramePosition(copy.frameLength) }
        }
    }
}
