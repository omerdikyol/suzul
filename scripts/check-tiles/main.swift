// Seam and quality check for tiled generation on real footage: for real frames r0 r1 r2, generate the middle
// from r0 and r2 and compare with r1. Tiled 1080p vs 720p-and-scale-back. Also a seam score.
import AVFoundation; import VideoToolbox; import CoreImage
let path = CommandLine.arguments[1], outDir = CommandLine.arguments[2]
func frames() -> [CVPixelBuffer] {
  let asset = AVURLAsset(url: URL(fileURLWithPath: path)); let sem = DispatchSemaphore(value: 0); var track: AVAssetTrack?
  Task { track = try? await asset.loadTracks(withMediaType: .video).first; sem.signal() }; sem.wait()
  let r = try! AVAssetReader(asset: asset)
  let o = AVAssetReaderTrackOutput(track: track!, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey as String: [:]])
  r.add(o); r.startReading(); var out: [CVPixelBuffer] = []
  while let sb = o.copyNextSampleBuffer() { if let pb = CMSampleBufferGetImageBuffer(sb) { out.append(pb) } }
  return out }
func Y(_ b: CVPixelBuffer) -> (UnsafePointer<UInt8>, Int) { CVPixelBufferLockBaseAddress(b, .readOnly); return (UnsafePointer(CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)), CVPixelBufferGetBytesPerRowOfPlane(b, 0)) }
func psnr(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
  let (pa, sa) = Y(a), (pb, sb) = Y(b); var se = 0.0, n = 0
  for y in stride(from: 0, to: 1080, by: 2) { for x in stride(from: 0, to: 1920, by: 2) { let d = Double(pa[y*sa+x]) - Double(pb[y*sb+x]); se += d*d; n += 1 } }
  return 10 * log10(255*255 / max(se / Double(n), 1e-9)) }
/// Error in a 4-px band on each side of the seams vs error 24-40 px away; 1.0 means the seam adds nothing.
func seamRatio(_ g: CVPixelBuffer, _ t: CVPixelBuffer) -> Double {
  let (pg, sg) = Y(g), (pt, st) = Y(t)
  func err(_ x: Int, _ y: Int) -> Double { abs(Double(pg[y*sg+x]) - Double(pt[y*st+x])) }
  var near = 0.0, nn = 0, far = 0.0, nf = 0
  for y in 0..<1080 { for dx in -40...39 { let x = 960 + dx; let a = abs(dx < 0 ? dx + 1 : dx); if a < 4 { near += err(x, y); nn += 1 } else if a >= 24 { far += err(x, y); nf += 1 } } }
  for x in 0..<1920 { for dy in -40...39 { let y = 540 + dy; let a = abs(dy < 0 ? dy + 1 : dy); if a < 4 { near += err(x, y); nn += 1 } else if a >= 24 { far += err(x, y); nf += 1 } } }
  return (near / Double(nn)) / max(far / Double(nf), 1e-9) }
var xfer: VTPixelTransferSession?; VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &xfer)
func scaled(_ b: CVPixelBuffer, _ w: Int, _ h: Int) -> CVPixelBuffer {
  var o: CVPixelBuffer?; CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &o)
  VTPixelTransferSessionTransferImage(xfer!, from: b, to: o!); return o! }
let all = frames()
var real: [CVPixelBuffer] = []; var last: CVPixelBuffer?
for f in all { if let l = last, RepeatDetector.difference(l, f) < 1.0 { continue }; real.append(f); last = f }
print("frames \(all.count), distinct (diff >= 1) \(real.count)")
let tiled = FrameGenerator(); precondition(tiled.start(width: 1920, height: 1080)); print("tiled:", tiled.tiled, tiled.width, tiled.height)
let small = FrameGenerator(); precondition(small.start(width: 1280, height: 720)); print("small:", small.tiled, small.width, small.height)
var pT = 0.0, pS = 0.0, pR = 0.0, seamT = 0.0, seamS = 0.0, n = 0
for i in stride(from: 0, to: real.count - 2, by: 3) {
  let r0 = tiled.copy(real[i])!, r1 = real[i+1], r2 = tiled.copy(real[i+2])!
  guard let gT = tiled.interpolate(previous: r0, at: 0, current: r2, at: 1)?.frames.first else { print("tiled fail"); continue }
  guard let gs = small.interpolate(previous: scaled(r0, 1280, 720), at: 0, current: scaled(r2, 1280, 720), at: 1)?.frames.first else { print("small fail"); continue }
  let gS = scaled(gs, 1920, 1080)
  pT += psnr(gT, r1); pS += psnr(gS, r1); pR += psnr(r0, r1); seamT += seamRatio(gT, r1); seamS += seamRatio(gS, r1); n += 1
  if n == 4 { // save crops around the frame centre for eyeballing
    for (name, b) in [("tiled", gT), ("small", gS), ("truth", r1)] {
      let ci = CIImage(cvPixelBuffer: b).cropped(to: CGRect(x: 640, y: 290, width: 640, height: 500))
      try! CIContext().writePNGRepresentation(of: ci, to: URL(fileURLWithPath: "\(outDir)/\(name).png"), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) } }
}
let d = Double(n)
print(String(format: "triples %d  PSNR vs real middle frame: tiled-1080p %.2f dB  720p-scaled %.2f dB  repeat-previous %.2f dB", n, pT/d, pS/d, pR/d))
print(String(format: "seam error ratio (1.0 = no seam): tiled %.3f  720p (no seams, control) %.3f", seamT/d, seamS/d))
