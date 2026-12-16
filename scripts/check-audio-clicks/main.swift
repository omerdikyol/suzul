// Finds clicks and dropouts in a recorded WAV (see Suzul --record-audio), and checks itself on synthetic sound.
//   swiftc -O scripts/check-audio-clicks/main.swift -o /tmp/check-audio-clicks
//   /tmp/check-audio-clicks --selftest
//   /tmp/check-audio-clicks <file.wav> [more.wav ...]     lists each event with its time in the file
//
// click:     a step between neighbouring samples more than 6x the usual step around it (and above 0.001)
// zero run:  8 to 2400 samples of exact zeros inside sound (a lost packet or a gap), not a pause in the game
import AVFoundation

struct Event { let time: Double, kind: String, size: Double }

func analyse(_ x: [[Float]], rate: Double) -> [Event] {
    var events: [Event] = []
    let w = 240                                       // 5 ms either side for the "usual step"
    for (ch, s) in x.enumerated() where s.count > 2 * w + 2 {
        var prefix = [Double](repeating: 0, count: s.count + 1)   // prefix[i] = sum of d[1..<i]^2, d[i] = s[i] - s[i-1]
        for i in 1..<s.count { let d = Double(s[i] - s[i - 1]); prefix[i + 1] = prefix[i] + d * d }
        var lastClick = -10000
        for i in w..<(s.count - w) {
            let d = Double(abs(s[i] - s[i - 1]))
            guard d > 0.001 else { continue }
            let own = d * d
            let usual = ((prefix[i + w] - prefix[i - w]) - own) / Double(2 * w - 1)
            if d > 6 * usual.squareRoot(), i - lastClick > 240 { events.append(Event(time: Double(i) / rate, kind: "click ch\(ch)", size: d)); lastClick = i }
        }
    }
    // Zero runs, in all channels at once.
    let n = x.map(\.count).min() ?? 0
    var i = 0
    func level(_ a: Int, _ b: Int) -> Float { var m: Float = 0; for c in x { for j in max(0, a)..<min(n, b) { m = max(m, abs(c[j])) } }; return m }
    while i < n {
        if x.allSatisfy({ $0[i] == 0 }) {
            var j = i; while j < n, x.allSatisfy({ $0[j] == 0 }) { j += 1 }
            let len = j - i
            if len >= 8, len <= 2400, level(i - 2400, i) > 0.005, level(j, j + 2400) > 0.005 {
                events.append(Event(time: Double(i) / rate, kind: "zero run", size: Double(len) / rate * 1000))   // size in ms
            }
            i = j
        } else { i += 1 }
    }
    return events.sorted { $0.time < $1.time }
}

/// Reads a 32-bit float WAV. The data chunk is read to the end of the file whatever its header says: a recording
/// that was not closed properly (app killed) has a header that still says it is empty.
func readWav(_ path: String) -> (x: [[Float]], rate: Double)? {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path)), d.count > 12 else { return nil }
    func u32(_ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 | Int(d[o + 2]) << 16 | Int(d[o + 3]) << 24 }
    var o = 12, channels = 0, rate = 0.0
    while o + 8 <= d.count {
        let id = String(decoding: d[o..<o + 4], as: UTF8.self), size = u32(o + 4)
        if id == "fmt " { guard u32(o + 8) & 0xFFFF == 3, u32(o + 20) >> 16 == 32 else { return nil }; channels = (u32(o + 8) >> 16) & 0xFFFF; rate = Double(u32(o + 12)) }
        if id == "data" {
            guard channels > 0 else { return nil }
            let start = o + 8, frames = (d.count - start) / (4 * channels)
            var x = [[Float]](repeating: [Float](repeating: 0, count: frames), count: channels)
            d.withUnsafeBytes { raw in
                let f = raw.baseAddress!.advanced(by: start).assumingMemoryBound(to: Float.self)
                for i in 0..<frames { for c in 0..<channels { x[c][i] = f[i * channels + c] } }
            }
            return (x, rate)
        }
        o += 8 + size + (size & 1)
    }
    return nil
}

func report(_ path: String) {
    guard let (x, rate) = readWav(path) else { print("\(path): cannot read (32-bit float WAV expected)"); return }
    let ev = analyse(x, rate: rate)
    print(String(format: "%@: %.1f s, %d events", (path as NSString).lastPathComponent, Double(x[0].count) / rate, ev.count))
    for e in ev { print(String(format: "  %8.2f s  %@  %@", e.time, e.kind, e.kind == "zero run" ? String(format: "%.1f ms", e.size) : String(format: "step %.4f", e.size))) }
}

func selftest() {
    let rate = 48000.0, n = 48000 * 5
    var seed: UInt64 = 1
    func noise() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: seed >> 11) % 2000 - 1000) / 1000 * 0.002 }
    func tone(_ amp: Float) -> [Float] { (0..<n).map { amp * Float(sin(2 * Double.pi * 220 * Double($0) / rate)) + noise() } }
    var clean = [tone(0.03), tone(0.03)]
    precondition(analyse(clean, rate: rate).isEmpty, "clean quiet sound: no events")
    precondition(analyse([tone(0.9), tone(0.9)], rate: rate).isEmpty, "clean loud sound: no events")
    var stepped = clean; for i in 100000..<n { stepped[0][i] += 0.02 }
    var ev = analyse(stepped, rate: rate)
    precondition(ev.count == 1 && ev[0].kind == "click ch0" && abs(ev[0].time - 100000 / rate) < 0.001, "a 0.02 step in quiet sound is found once: \(ev)")
    clean[1].replaceSubrange(150000..<150020, with: [Float](repeating: 0, count: 20))
    ev = analyse(clean, rate: rate)
    precondition(!ev.contains { $0.kind == "zero run" }, "zeros in one channel only are not a dropout: \(ev)")
    clean[0].replaceSubrange(150000..<150020, with: [Float](repeating: 0, count: 20))
    ev = analyse(clean, rate: rate)
    precondition(ev.contains { $0.kind == "zero run" && abs($0.time - 150000 / rate) < 0.001 }, "a 20-sample dropout is found: \(ev)")
    print("check-audio-clicks OK")
}

let args = Array(CommandLine.arguments.dropFirst())
if args == ["--selftest"] { selftest() } else if args.isEmpty { print("usage: check-audio-clicks --selftest | <file.wav> ...") } else { args.forEach(report) }
