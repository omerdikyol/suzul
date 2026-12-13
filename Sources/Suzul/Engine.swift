import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Metal
import ScreenCaptureKit

/// The pipeline: takes captured frames, drops repeats, generates the in-between frame, runs the unified 16-bit
/// Metal colour/upscale/sharpen/EDR pass, and hands textures to the vsync-paced `MetalDisplay`.
final class Engine {
    let upscaler: Upscaler?
    let display: MetalDisplay?
    let captureQueue = DispatchQueue(label: "suzul.capture", qos: .userInteractive)
    /// Dedicated GPU queue so upscaling/colour grading overlaps with the next frame's Neural Engine interpolation.
    private let upscaleQueue = DispatchQueue(label: "suzul.upscale", qos: .userInteractive)
    private let upscaleSem = DispatchSemaphore(value: 2)
    private var pipelineGen: UInt64 = 0

    /// The size frames are processed at (at most 1920x1080).
    var width: Int { generator.width }
    var height: Int { generator.height }

    // Switches, safe to flip while running.
    var genOn = true
    var upscaleOn = true
    /// Unified picture/colour config (sharpen, contrast, saturation, hdr, range, colour space, gamma, EDR headroom).
    var pictureConfig: PictureConfig {
        get { lock.lock(); defer { lock.unlock() }; return _pictureConfig }
        set { lock.lock(); _pictureConfig = newValue; lock.unlock() }
    }
    private var _pictureConfig = PictureConfig()

    /// Copy still parts of the picture (HUD) from the real frame into generated ones. See StillGuard.
    var stillGuardOn = true
    /// Cadence detection mode: `.auto` (2:2 phase-locked auto) or `.lock30` (explicit 30 fps console game lock).
    var cadenceMode: RepeatDetector.CadenceMode {
        get { lock.lock(); defer { lock.unlock() }; return _cadenceMode }
        set { lock.lock(); _cadenceMode = newValue; lock.unlock() }
    }
    private var _cadenceMode: RepeatDetector.CadenceMode = .auto
    /// "Even" pacing shows every real frame a fixed delay after it was captured and puts the generated frame
    /// halfway before it, aligned to display vsyncs.
    var evenPacing = true
    /// See `submit`.
    var turbo = true

    let generator = FrameGenerator()
    private var repeats = RepeatDetector()
    private let stillGuard = StillGuard()
    private var card: CardSource?

    private var prev: CVPixelBuffer?, prevArrive = 0.0, prevCap = 0.0
    private var interval = 1.0 / 30.0        // smoothed time between real frames
    private var latency = 0.060              // current fixed capture-to-show delay for real frames (seconds)
    private var readyHist: [Double] = []
    private var readyEst = 0.030             // recent capture-to-"frames ready" time (seconds)
    private var lastSched = 0.0
    private var outW = 0, outH = 0           // size to upscale to, in real pixels, set by the window code

    // Statistics for the current second, guarded by `lock`.
    private let lock = NSLock()
    private var nReal = 0, nGen = 0, nShown = 0, nFail = 0, nLateGen = 0, nUpFail = 0, nArrived = 0, nCut = 0
    private var brightness = 0.0
    private var interpMs: [Double] = [], delayMs: [Double] = [], showGaps: [Double] = [], upMs: [Double] = [], arriveMs: [Double] = []
    private var lastShown = 0.0
    private var smoothDelay = 0.0
    private var pace = FramePace()
    /// The last `n` times between hand-overs to the display, in milliseconds, oldest first. For the drawer's graph.
    func recentFrameTimes(_ n: Int) -> [Double] { lock.lock(); defer { lock.unlock() }; return pace.recent(n) }
    /// The last hand-overs to the display: when (host seconds) and whether it was a real frame. For the cadence strip.
    func recentCadence() -> [(at: Double, real: Bool)] { lock.lock(); defer { lock.unlock() }; return cadence }
    private var cadence: [(at: Double, real: Bool)] = []
    /// Smoothed time from a real frame's capture to its presentation on the display, in seconds (0 until known).
    var pictureDelay: Double { lock.lock(); defer { lock.unlock() }; return smoothDelay }

    /// Optional per-frame CSV for offline analysis (see scripts/analyze-frames.py).
    var frameLog: FileHandle?
    private var logBuf = "", logLines = 0
    private var probe: OutputProbe?
    private var probeTimes: [Double] = [], probeHanded = 0

    init() {
        let up = Upscaler()
        self.upscaler = up
        if let up {
            self.display = MetalDisplay(device: up.device, queue: up.queue)
        } else {
            self.display = nil
        }
        self.display?.onPresented = { [weak self] presentedAt, due, capturedAt, kind in
            self?.recordPresentation(at: presentedAt, due: due, capturedAt: capturedAt, kind: kind)
        }
    }

    /// The window's content size in real pixels; the upscaler renders to exactly this.
    func setOutputPixels(_ w: Int, _ h: Int) { lock.lock(); outW = w / 2 * 2; outH = h / 2 * 2; lock.unlock() }

    // MARK: Sources

    /// Starts reading from a capture device. Stops whatever was running before.
    func start(card c: CardSource, device: AVCaptureDevice) throws {
        stop()
        guard let f = CardSource.bestFormat(for: device) else { throw EngineError("\(device.localizedName) offers no usable video mode") }
        // Process at the card's own size, shrunk if needed to the interpolator's 1920x1080 limit.
        let k = min(1.0, min(Double(FrameGenerator.maxWidth) / Double(f.width), Double(FrameGenerator.maxHeight) / Double(f.height)))
        try configure(width: max(64, Int(Double(f.width) * k) / 2 * 2), height: max(64, Int(Double(f.height) * k) / 2 * 2))
        try c.start(device: device, format: f, width: width, height: height, queue: captureQueue, engine: self)
        card = c
        awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated],
                                                      reason: "Showing a game from a capture card")
    }

    func stop() {
        card?.stop(); card = nil
        if let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
        synthTimer?.cancel(); synthTimer = nil
        lock.lock(); pipelineGen &+= 1; lock.unlock()
        upscaleQueue.sync {}
        display?.clear()
    }

    /// Builds the interpolator for a frame size and clears everything carried over from the previous source.
    func configure(width w: Int, height h: Int) throws {
        guard FrameGenerator.isSupported else { throw EngineError("Apple's frame interpolator is not available on this Mac. It needs macOS 26 or later on Apple silicon.") }
        ingestLock.lock(); defer { ingestLock.unlock() }
        os_unfair_lock_lock(&slotLock); slot = nil; os_unfair_lock_unlock(&slotLock)
        lock.lock(); pipelineGen &+= 1; lock.unlock()
        upscaleQueue.sync {}
        prev = nil; lastSched = 0; readyHist.removeAll(); repeats.reset(); stillGuard.reset()
        display?.clear()
        guard generator.start(width: w, height: h) else { throw EngineError("the interpolator would not accept any size near \(w)x\(h)") }
    }

    var synthTimer: DispatchSourceTimer?
    private var awake: NSObjectProtocol?

    // MARK: Input

    private var slot: (CVPixelBuffer, Double)?
    private var slotLock = os_unfair_lock()
    private var nOverwritten = 0
    private let ingestLock = NSLock()
    private var worker: Thread?

    /// Entry point for every captured frame. `captured` is its capture time on the host clock.
    func submit(_ pb: CVPixelBuffer, _ captured: Double) {
        if !turbo { ingestLock.lock(); ingest(pb, captured); ingestLock.unlock(); return }
        os_unfair_lock_lock(&slotLock)
        if slot != nil { nOverwritten += 1 }
        slot = (pb, captured)
        os_unfair_lock_unlock(&slotLock)
        if worker == nil {
            let t = Thread { [weak self] in
                var lastFrame = hostNow()
                while let self {
                    os_unfair_lock_lock(&self.slotLock); let f = self.slot; self.slot = nil; os_unfair_lock_unlock(&self.slotLock)
                    if let f { self.ingestLock.lock(); self.ingest(f.0, f.1); self.ingestLock.unlock(); lastFrame = hostNow() }
                    else if !self.turbo || hostNow() - lastFrame > 1 { usleep(2000) }
                }
            }
            t.qualityOfService = .userInteractive; t.name = "suzul.turbo"; worker = t; t.start()
        }
    }

    private var nRealTotal = 0
    private static func meanBrightness(_ a: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly); defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard let l = RepeatDetector.lumaLayout(a) else { return 0 }
        var sum = 0, n = 0, y = 8
        while y < l.height {
            let row = l.ptr + y * l.stride + l.offset
            var x = 8
            while x < l.width { sum += Int(row[x * l.step]); n += 1; x += 16 }
            y += 16
        }
        return n == 0 ? 0 : Double(sum) / Double(n)
    }

    private func ingest(_ pb: CVPixelBuffer, _ captured: Double) {
        let now = hostNow()
        lock.lock(); nArrived += 1; let cMode = _cadenceMode; lock.unlock()
        repeats.cadenceMode = cMode

        let cap = (captured > 0 && captured <= now && now - captured < 0.25) ? captured : now
        let diff = prev.map { RepeatDetector.difference($0, pb) } ?? 255
        if prev != nil {
            if repeats.shouldDrop(diff: diff, dt: cap - prevCap) {
                record("A,D,%.4f,%.4f,%.2f\n", now, cap, diff)
                return
            }
        }
        guard let cur = generator.copy(pb) else { return }
        // Preserve full uncompressed 4:2:2 chroma for displaying the real frame when the card delivers yuvs/2vuy.
        let curDisplay = generator.copyRaw422(pb) ?? cur
        let gap = prev == nil ? 0 : cap - prevCap
        if prev != nil, gap > 0.004, gap < 0.2 { interval = interval * 0.8 + gap * 0.2 }
        let bright = nRealTotal % 15 == 0 ? Engine.meanBrightness(pb) : -1
        nRealTotal += 1
        lock.lock(); nReal += 1; arriveMs.append((now - cap) * 1000); if bright >= 0 { brightness = bright }; lock.unlock()
        let hd = frameLog != nil && prev != nil ? RepeatDetector.histogramDistance(prev!, pb) : 0
        record("A,R,%.4f,%.4f,%.2f,%.3f\n", now, cap, diff, hd)

        var mids: [CVPixelBuffer] = []
        let cut = prev.map { RepeatDetector.isCut($0, cur, diff: diff) } ?? false
        if cut { lock.lock(); nCut += 1; lock.unlock(); stillGuard.reset(); generator.resetTemporalState() }
        // Pass capture timestamps (prevCap, cap) rather than jittery arrival times.
        if genOn, !cut, let p = prev, gap < 0.12, gap > 0.022,
           let r = generator.interpolate(previous: p, at: prevCap, current: cur, at: cap) {
            mids = r.frames
            let t0 = hostNow()
            if stillGuardOn, !mids.isEmpty { stillGuard.apply(prev: p, cur: cur, to: mids) }
            lock.lock(); interpMs.append((r.seconds + hostNow() - t0) * 1000); if r.frames.isEmpty { nFail += 1 }; lock.unlock()
        }
        prev = cur; prevArrive = now; prevCap = cap

        // Hand off to the GPU upscale/colour queue so the Neural Engine can start the next pair immediately.
        lock.lock()
        let ow = outW, oh = outH, cfg = _pictureConfig, genTag = pipelineGen
        lock.unlock()
        let frames = mids + [curDisplay]
        let midCount = mids.count
        let snapGenOn = genOn, snapEven = evenPacing, snapUpscale = upscaleOn
        let snapInterval = interval, snapFramesBetween = generator.framesBetween

        upscaleSem.wait()
        upscaleQueue.async { [weak self] in
            guard let self else { return }
            defer { self.upscaleSem.signal() }
            self.lock.lock()
            let valid = (self.pipelineGen == genTag)
            self.lock.unlock()
            guard valid, let up = self.upscaler, let disp = self.display else { return }

            let tUp = hostNow()
            up.config = cfg
            let done = up.process(frames, outW: ow, outH: oh, upscale: snapUpscale)
            var midTex: [MTLTexture] = []
            var failed = 0
            for i in 0..<midCount {
                if let t = done[i] { midTex.append(t) } else { failed += 1 }
            }
            guard let curTex = done[frames.count - 1] else {
                self.lock.lock(); self.upMs.append((hostNow() - tUp) * 1000); self.nUpFail += failed + 1; self.lock.unlock()
                return
            }
            self.lock.lock(); self.upMs.append((hostNow() - tUp) * 1000); self.nUpFail += failed; self.nGen += midTex.count; self.lock.unlock()

            if !snapGenOn {
                disp.enqueue(MetalDisplay.Item(texture: curTex, due: 0, capturedAt: cap, kind: "R"))
            } else if snapEven {
                let n = Double(snapFramesBetween), share = n / (n + 1)
                let lead = min(max(snapInterval * share, 1.0 / 240.0), 0.1 * share)
                let ready = hostNow() - cap
                if ready > 0, ready < 0.2 {
                    self.readyHist.append(ready); if self.readyHist.count > 60 { self.readyHist.removeFirst() }
                    let v = self.readyHist.sorted(); self.readyEst = v[min(v.count - 1, Int(Double(v.count) * 0.90))]
                }
                self.latency += ((self.readyEst + 0.004 + lead) - self.latency) * 0.1
                var tReal = cap + self.latency
                var floor = max(hostNow(), self.lastSched + 0.004)
                for (k, tex) in midTex.enumerated() {
                    let want = tReal - min(gap, 0.1) * (1 - Double(k + 1) / Double(midTex.count + 1))
                    if want < floor - 0.001 { self.lock.lock(); self.nLateGen += 1; self.lock.unlock() }
                    let tM = max(want, floor)
                    if tReal - tM < 0.005 && midTex.count == 1 {
                        continue
                    }
                    disp.enqueue(MetalDisplay.Item(texture: tex, due: tM, capturedAt: nil, kind: "G"))
                    floor = tM + 0.006
                }
                tReal = max(tReal, floor)
                disp.enqueue(MetalDisplay.Item(texture: curTex, due: tReal, capturedAt: cap, kind: "R"))
                self.lastSched = tReal
            } else if !midTex.isEmpty {
                let base = hostNow()
                let step = min(max(snapInterval / Double(midTex.count + 1), 1.0 / 240.0), 1.0 / 30.0)
                for (k, tex) in midTex.enumerated() {
                    disp.enqueue(MetalDisplay.Item(texture: tex, due: base + step * Double(k), capturedAt: nil, kind: "G"))
                }
                disp.enqueue(MetalDisplay.Item(texture: curTex, due: base + step * Double(midTex.count), capturedAt: cap, kind: "R"))
            } else {
                disp.enqueue(MetalDisplay.Item(texture: curTex, due: 0, capturedAt: cap, kind: "R"))
            }
        }
    }

    // MARK: Presentation Stats

    private func recordPresentation(at t: Double, due: Double, capturedAt: Double?, kind: String) {
        lock.lock()
        nShown += 1
        if probe != nil { probeHanded += 1 }
        if let c = capturedAt {
            delayMs.append((t - c) * 1000)
            let d = t - c
            if d > 0, d < 0.3 { smoothDelay = smoothDelay == 0 ? d : smoothDelay * 0.95 + d * 0.05 }
        }
        if lastShown > 0 { showGaps.append((t - lastShown) * 1000); pace.add(gap: t - lastShown, at: t) }
        cadence.append((t, kind == "R")); if cadence.count > 240 { cadence.removeFirst(cadence.count - 240) }
        lastShown = t
        lock.unlock()
        record("S,%@,%.4f,%.4f,%.4f\n", kind, t, due, capturedAt ?? 0)
    }

    // MARK: Statistics

    private func record(_ format: String, _ args: CVarArg...) {
        guard frameLog != nil else { return }
        lock.lock(); defer { lock.unlock() }
        if logLines < 400_000 { logBuf += String(format: format, arguments: args); logLines += 1 }
    }

    struct Stats {
        var real = 0, generated = 0, shown = 0, longGaps = 0, late = 0
        var arrived = 0
        var brightness = 0.0
        var delayMs = 0.0, generateMs = 0.0, upscaleMs = 0.0, arriveMs = 0.0
        var low1Fps = 0.0
        var line = ""
    }
    private func takeOverwritten() -> Int {
        os_unfair_lock_lock(&slotLock); defer { os_unfair_lock_unlock(&slotLock) }
        let n = nOverwritten; nOverwritten = 0; return n
    }
    func takeStats() -> Stats {
        lock.lock(); defer { lock.unlock() }
        func med(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
        func sd(_ v: [Double]) -> Double {
            guard v.count > 1 else { return 0 }
            let m = v.reduce(0, +) / Double(v.count)
            return (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)).squareRoot()
        }
        let up = upMs.isEmpty ? "gpu idle" : String(format: "%@ %.1f ms%@", upscaleOn ? "upscale" : "colour", med(upMs), nUpFail > 0 ? " (FAILED \(nUpFail))" : "")
        let s = String(format: "%dx%d  real %d  gen %d%@  shown %d fps  1%%low %.0f  spacing +/-%.1f ms  gaps>25ms %d  late %d  cuts %d  skipped %d  arrive %.0f ms  gen %.0f ms  %@  delay %.0f ms  %@  FG %@%@",
                       width, height, nReal, nGen, nFail > 0 ? " (FAILED \(nFail))" : "", nShown, pace.low1, sd(showGaps), showGaps.filter { $0 > 25 }.count,
                       nLateGen, nCut, takeOverwritten(), med(arriveMs), med(interpMs), up, med(delayMs), evenPacing ? "even" : "immediate", genOn ? "on" : "OFF", turbo ? "  turbo" : "")
        if let h = frameLog, !logBuf.isEmpty, let d = logBuf.data(using: .utf8) { h.write(d) }
        logBuf = ""
        let out = Stats(real: nReal, generated: nGen, shown: nShown, longGaps: showGaps.filter { $0 > 25 }.count, late: nLateGen,
                        arrived: nArrived, brightness: brightness,
                        delayMs: med(delayMs), generateMs: med(interpMs), upscaleMs: med(upMs), arriveMs: med(arriveMs),
                        low1Fps: pace.low1, line: s)
        nReal = 0; nGen = 0; nShown = 0; nFail = 0; nLateGen = 0; nUpFail = 0; nArrived = 0; nCut = 0
        interpMs.removeAll(); delayMs.removeAll(); showGaps.removeAll(); upMs.removeAll(); arriveMs.removeAll()
        return out
    }

    // MARK: On-screen measurement

    func startOutputProbe(window: SCWindow) async -> Bool {
        let p = OutputProbe(); p.engine = self
        clearProbe()
        guard (try? await p.start(window: window)) != nil else { return false }
        probe = p
        return true
    }
    func noteOutput(_ t: Double) {
        lock.lock(); probeTimes.append(t); lock.unlock()
        record("O,,%.4f,0,0\n", t)
    }
    private func clearProbe() { lock.lock(); probeTimes.removeAll(); probeHanded = 0; lock.unlock() }
    private func takeProbe() -> ([Double], Int) {
        lock.lock(); defer { lock.unlock() }
        let r = (probeTimes.sorted(), probeHanded); probeTimes.removeAll(); return r
    }
    func finishProbe() async -> (short: String, full: String) {
        await probe?.stop(); probe = nil
        let (ts, handed) = takeProbe()
        guard ts.count > 20, let first = ts.first, let last = ts.last, last - first > 2 else {
            return ("No measurement: the window was not visible", "on-screen measurement: no data (is the window visible?)")
        }
        let g = zip(ts, ts.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
        let dur = last - first, m = g.reduce(0, +) / Double(g.count)
        let sd = (g.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(g.count)).squareRoot()
        func pc(_ p: Double) -> Double { g[min(g.count - 1, Int(Double(g.count) * p))] }
        let full = String(format: "ON SCREEN over %.0f s: %.1f updates/s (handed over %.1f/s)  spacing +/-%.1f ms  p5 %.1f  p50 %.1f  p95 %.1f  max %.0f  gaps>25ms %.1f/s",
                      dur, Double(ts.count - 1) / dur, Double(handed) / dur, sd, pc(0.05), pc(0.5), pc(0.95), g.last ?? 0, Double(g.filter { $0 > 25 }.count) / dur)
        return (String(format: "On screen: %.1f frames a second, spacing ±%.1f ms", Double(ts.count - 1) / dur, sd), full)
    }
}

struct EngineError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
