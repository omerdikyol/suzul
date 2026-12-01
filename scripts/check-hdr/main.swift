// Self-check for the HDR output (Upscaler.hdrBoost): flat grey frames in, HDR10 out, brightness read back in nits.
//   swiftc -O Sources/MacFrameGen/Upscaler.swift scripts/check-hdr/main.swift -o /tmp/check-hdr && /tmp/check-hdr
import CoreVideo
import Foundation

func grey(_ y: UInt8) -> CVPixelBuffer {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &b)
    CVPixelBufferLockBaseAddress(b!, [])
    memset(CVPixelBufferGetBaseAddressOfPlane(b!, 0), Int32(y), CVPixelBufferGetBytesPerRowOfPlane(b!, 0) * 64)
    memset(CVPixelBufferGetBaseAddressOfPlane(b!, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(b!, 1) * 32)
    CVPixelBufferUnlockBaseAddress(b!, [])
    return b!
}
func nits(_ out: CVPixelBuffer) -> Double {        // centre pixel: 10-bit video-range PQ code -> nits
    CVPixelBufferLockBaseAddress(out, .readOnly); defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
    let y = CVPixelBufferGetBaseAddressOfPlane(out, 0)!.assumingMemoryBound(to: UInt16.self)
    let code = Double(y[32 * CVPixelBufferGetBytesPerRowOfPlane(out, 0) / 2 + 32] >> 6)
    let e = max(0, (code - 64) / 876), m1 = 0.1593017578125, m2 = 78.84375
    let p = pow(e, 1 / m2)
    return 10000 * pow(max(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p), 1 / m1)
}
guard let up = Upscaler() else { fatalError("no Metal/MetalFX") }
func expected(_ y: UInt8, _ boost: Double) -> Double {
    let c = (Double(y) - 16) / 219, l = c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    return 203 * l * (1 + boost * l * l)
}
for boost in [2.0, 4.0] {
    up.hdrBoost = Float(boost)
    for y: UInt8 in [16, 126, 235] {
        guard let out = up.run([grey(y)], outW: 64, outH: 64).first ?? nil else { fatalError("no output") }
        precondition(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, "not 10-bit")
        precondition(CVBufferCopyAttachment(out, kCVImageBufferTransferFunctionKey, nil) as? String == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String, "not tagged PQ")
        let got = nits(out), want = expected(y, boost)
        precondition(abs(got - want) <= max(0.5, want * 0.02), "boost \(boost), Y \(y): \(got) nits, expected \(want)")
        print(String(format: "boost %.0f  Y %3d -> %6.1f nits (expected %6.1f)", boost, y, got, want))
    }
}
up.hdrBoost = 0                                     // SDR stays SDR
let sdr = up.run([grey(126)], outW: 64, outH: 64).first!!
precondition(CVPixelBufferGetPixelFormatType(sdr) == kCVPixelFormatType_32BGRA, "SDR output changed format")
print("ok  HDR output matches the formula; SDR unchanged")
