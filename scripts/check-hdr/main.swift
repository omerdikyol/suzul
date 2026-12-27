// Self-check for the HDR output (Upscaler hdrBoost, edrHeadroom): flat grey frames in, extended linear light out.
//   swiftc -O Sources/Suzul/Upscaler.swift scripts/check-hdr/main.swift -o /tmp/check-hdr && /tmp/check-hdr
import CoreVideo
import Foundation
import Metal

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
guard let up = Upscaler() else { fatalError("no Metal") }
func centre(_ y: UInt8) -> [Double] {       // RGB of the centre pixel of the private output texture
    guard let out = up.process([grey(y)], outW: 64, outH: 64, upscale: false).first ?? nil else { fatalError("no output") }
    precondition(out.pixelFormat == .rgba16Float, "not 16-bit float")
    let buf = up.device.makeBuffer(length: 8, options: .storageModeShared)!
    let cb = up.queue.makeCommandBuffer()!, blit = cb.makeBlitCommandEncoder()!
    blit.copy(from: out, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 32, y: 32, z: 0),
              sourceSize: MTLSize(width: 1, height: 1, depth: 1),
              to: buf, destinationOffset: 0, destinationBytesPerRow: 8, destinationBytesPerImage: 8)
    blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
    let p = buf.contents().assumingMemoryBound(to: Float16.self)
    return (0..<3).map { Double(p[$0]) }
}
func expected(_ y: UInt8, _ boost: Double, _ headroom: Double) -> Double {      // 1.0 = SDR white
    let l = pow((Double(y) - 16) / 219, 2.2)
    let excess = boost * l * l, room = headroom - 1
    return headroom > 1.05 && boost > 0 ? l * (1 + excess * room / (excess + room + 1e-4)) : l
}
for (boost, headroom) in [(0.0, 4.0), (2.0, 1.0), (2.0, 2.0), (2.0, 4.0), (4.0, 2.0), (4.0, 4.0)] {
    up.config.hdrBoost = Float(boost)
    up.config.edrHeadroom = Float(headroom)
    for y: UInt8 in [16, 126, 235] {
        let got = centre(y), want = expected(y, boost, headroom)
        precondition(got.allSatisfy { abs($0 - want) <= max(0.002, want * 0.01) && $0 <= headroom },
                     "boost \(boost), headroom \(headroom), Y \(y): \(got), expected \(want)")
        print(String(format: "boost %.0f  headroom %.0f  Y %3d -> %.3f (expected %.3f)", boost, headroom, y, got[0], want))
    }
}
print("ok  HDR output matches the formula; SDR unchanged")
