import CoreVideo
import Metal
import MetalFX

/// Upscales frames to the window's real pixel size with Apple's MetalFX spatial scaler. Without it the display
/// just stretches the 1080p frame. Also where sharpening and the picture control (contrast, colour) happen; with
/// no scaling to do (`outW`/`outH` not bigger than the frame) it only converts and adjusts, at the frame's size.
///
/// Everything happens on the GPU in one submission per pair of frames: a small compute shader turns the video's
/// Y'CbCr into RGB, then MetalFX scales it. Measured at 1080p -> 3024x1702: 3-5 ms per pair. (A first version that
/// converted colour with a separate CPU-side call and waited on the GPU once per frame measured 6.6 ms.)
final class Upscaler {
    private let dev: MTLDevice, queue: MTLCommandQueue
    private var cache: CVMetalTextureCache?
    private var convert: MTLComputePipelineState?
    private var scaler: MTLFXSpatialScaler?
    private var mids: [MTLTexture] = []
    private var outPool: CVPixelBufferPool?
    private var key = ""
    /// Sharpening strength before scaling, 0 (off) to 1. See the shader.
    var sharpen: Float = 0
    /// Picture control. `contrast`: extra mid-tone contrast, 0 = none (black and white stay put). `saturation`:
    /// colour strength, 1 = unchanged.
    var contrast: Float = 0, saturation: Float = 1
    /// HDR: 0 shows the picture as SDR. Above 0 the output is HDR10 (PQ, BT.2020, 10-bit) with highlights expanded:
    /// linear light is multiplied by 1 + hdrBoost * L^2 (L its luminance, 0...1), SDR white at 203 nits (BT.2408).
    /// So white reaches 203 * (1 + hdrBoost) nits while mid-tones barely move: 2 gives about 600, 4 about 1000.
    /// Measured: macOS shows such frames through AVSampleBufferDisplayLayer with EDR (an XDR screen's headroom
    /// went from 1.0 to 3.2 while a PQ test frame was up).
    var hdrBoost: Float = 0
    private var toHDR: MTLComputePipelineState?
    private var hdrPool: CVPixelBufferPool?
    private var hdrRGB: [MTLTexture] = []
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    // BT.709, video range (16-235 / 16-240).
    // With sharp > 0, brightness is sharpened first, the way AMD's CAS does it: a negative-lobe blend with the four
    // neighbours, weaker where local contrast is already high, so edges get crisper without bright or dark halos.
    kernel void nv12ToRGB(texture2d<float, access::read> yT [[texture(0)]],
                          texture2d<float, access::sample> cT [[texture(1)]],
                          texture2d<float, access::write> o [[texture(2)]],
                          constant float3 &prm [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= o.get_width() || gid.y >= o.get_height()) return;
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float sharp = prm.x, con = prm.y, sat = prm.z;
        float y = yT.read(gid).r;
        if (sharp > 0.0) {
            uint2 m = uint2(o.get_width() - 1, o.get_height() - 1);
            float n = yT.read(uint2(gid.x, gid.y > 0 ? gid.y - 1 : 0)).r, so = yT.read(uint2(gid.x, min(gid.y + 1, m.y))).r;
            float w = yT.read(uint2(gid.x > 0 ? gid.x - 1 : 0, gid.y)).r, e = yT.read(uint2(min(gid.x + 1, m.x), gid.y)).r;
            float mn = min(y, min(min(n, so), min(w, e))), mx = max(y, max(max(n, so), max(w, e)));
            float amp = sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4)));
            float k = -amp / mix(8.0, 5.0, sharp);
            y = saturate((y + k * (n + so + w + e)) / (1.0 + 4.0 * k));
        }
        y = (y - 16.0 / 255.0) * (255.0 / 219.0);
        float2 uv = (float2(gid) + 0.5) / float2(o.get_width(), o.get_height());
        float2 c = (cT.sample(s, uv).rg - 128.0 / 255.0) * (255.0 / 224.0);
        float3 rgb = saturate(float3(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x));
        // Picture control, on the display-ready values. Contrast is an S-curve x + con * 2x(1-x)(2x-1): 0, 0.5 and 1
        // stay where they are, mid-tone slope becomes 1 + con, monotonic for con < 0.5, so nothing clips.
        if (con != 0.0) rgb = rgb + con * 2.0 * rgb * (1.0 - rgb) * (2.0 * rgb - 1.0);
        if (sat != 1.0) { float l = dot(rgb, float3(0.2126, 0.7152, 0.0722)); rgb = l + (rgb - l) * sat; }
        o.write(float4(saturate(rgb), 1.0), gid);
    }

    // SDR (display-ready sRGB values) to HDR10: linear light, highlights expanded, BT.709 -> BT.2020, PQ,
    // Y'CbCr BT.2020, 10-bit video range in the top bits of 16. One thread per 2x2 block (shared colour sample).
    float toLinear(float c) { return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4); }
    float pqEncode(float nits) {
        float y = pow(max(nits, 0.0) / 10000.0, 0.1593017578125);
        return pow((0.8359375 + 18.8515625 * y) / (1.0 + 18.6875 * y), 78.84375);
    }
    kernel void toHDR(texture2d<float, access::read> rgbT [[texture(0)]],
                      texture2d<float, access::write> yT [[texture(1)]],
                      texture2d<float, access::write> cT [[texture(2)]],
                      constant float &boost [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
        uint2 o = gid * 2, last = uint2(rgbT.get_width() - 1, rgbT.get_height() - 1);
        if (o.x > last.x || o.y > last.y) return;
        const float3x3 to2020 = float3x3(float3(0.6274, 0.0691, 0.0164), float3(0.3293, 0.9195, 0.0880), float3(0.0433, 0.0114, 0.8956));
        float2 cc = float2(0.0);
        for (uint i = 0; i < 4; i++) {
            uint2 p = min(o + uint2(i & 1, i >> 1), last);
            float3 c = rgbT.read(p).rgb;
            float3 lin = float3(toLinear(c.r), toLinear(c.g), toLinear(c.b));
            float l = dot(lin, float3(0.2126, 0.7152, 0.0722));
            float3 n = (to2020 * (lin * (1.0 + boost * l * l))) * 203.0;
            float3 e = float3(pqEncode(n.r), pqEncode(n.g), pqEncode(n.b));
            float y = dot(e, float3(0.2627, 0.6780, 0.0593));
            yT.write(float4((64.0 + 876.0 * y) * 64.0 / 65535.0), p);
            cc += float2((e.b - y) / 1.8814, (e.r - y) / 1.4746);
        }
        cc *= 0.25;
        cT.write(float4((512.0 + 896.0 * cc) * 64.0 / 65535.0, 0.0, 0.0), gid);
    }
    """
    init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(), MTLFXSpatialScalerDescriptor.supportsDevice(d) else { return nil }
        dev = d; queue = q
        CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
        guard let lib = try? d.makeLibrary(source: Upscaler.shader, options: nil), let f = lib.makeFunction(name: "nv12ToRGB"),
              let ps = try? d.makeComputePipelineState(function: f) else { return nil }
        convert = ps
        toHDR = lib.makeFunction(name: "toHDR").flatMap { try? d.makeComputePipelineState(function: $0) }
    }
    private func tex(_ pb: CVPixelBuffer, plane: Int, _ fmt: MTLPixelFormat, _ usage: MTLTextureUsage) -> (CVMetalTexture, MTLTexture)? {
        guard let cache else { return nil }
        var t: CVMetalTexture?
        let planar = CVPixelBufferIsPlanar(pb)
        let w = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary, fmt, w, h, plane, &t)
        guard let t, let m = CVMetalTextureGetTexture(t) else { return nil }
        return (t, m)
    }
    // Upscales every frame given, in one GPU submission. An entry is nil if that frame could not be done
    // (the caller then shows it un-upscaled). With outW/outH not bigger than the frame: no scaling, same size out.
    func run(_ srcs: [CVPixelBuffer], outW ow: Int, outH oh: Int) -> [CVPixelBuffer?] {
        guard let first = srcs.first, let convert else { return srcs.map { _ in nil } }
        let w = CVPixelBufferGetWidth(first), h = CVPixelBufferGetHeight(first)
        let scaling = ow > w && oh > h, outW = scaling ? ow : w, outH = scaling ? oh : h
        let k = "\(w)x\(h)>\(outW)x\(outH)"
        if k != key {
            scaler = nil; mids = []
            if scaling {
                let d = MTLFXSpatialScalerDescriptor()
                d.inputWidth = w; d.inputHeight = h; d.outputWidth = outW; d.outputHeight = outH
                d.colorTextureFormat = .bgra8Unorm; d.outputTextureFormat = .bgra8Unorm; d.colorProcessingMode = .perceptual
                scaler = d.makeSpatialScaler(device: dev)
            }
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outW, kCVPixelBufferHeightKey as String: outH, kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &p)
            outPool = p; key = k
            var hp: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: outW, kCVPixelBufferHeightKey as String: outH, kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &hp)
            hdrPool = hp; hdrRGB = []
        }
        guard let outPool, !scaling || scaler != nil else { return srcs.map { _ in nil } }
        let hdr = hdrBoost > 0 && toHDR != nil && hdrPool != nil
        while hdr, hdrRGB.count < srcs.count {       // HDR: the SDR result goes here first, then into HDR10
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: outW, height: outH, mipmapped: false)
            td.usage = [.shaderWrite, .shaderRead, .renderTarget]; td.storageMode = .private
            if let s = scaler { td.usage.formUnion(s.outputTextureUsage) }
            guard let t = dev.makeTexture(descriptor: td) else { return srcs.map { _ in nil } }
            hdrRGB.append(t)
        }
        while let scaler, mids.count < srcs.count {   // one intermediate RGB texture per frame in the batch
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            td.usage = [.shaderWrite, .shaderRead, scaler.colorTextureUsage]; td.storageMode = .private
            guard let t = dev.makeTexture(descriptor: td) else { return srcs.map { _ in nil } }
            mids.append(t)
        }
        var outs: [CVPixelBuffer?] = [], keep: [CVMetalTexture] = [], last: MTLCommandBuffer?
        for (i, src) in srcs.enumerated() {
            var ob: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, hdr ? hdrPool! : outPool, &ob)
            guard let out = ob, CVPixelBufferGetWidth(src) == w, CVPixelBufferGetHeight(src) == h,
                  let (k1, yT) = tex(src, plane: 0, .r8Unorm, .shaderRead), let (k2, cT) = tex(src, plane: 1, .rg8Unorm, .shaderRead),
                  let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { outs.append(nil); continue }
            keep += [k1, k2]
            // Where the SDR picture lands: the output itself, or (HDR) a texture the HDR pass reads.
            let oT: MTLTexture
            if hdr { oT = hdrRGB[i] } else {
                guard let (k3, t) = tex(out, plane: 0, .bgra8Unorm, scaler?.outputTextureUsage ?? [.shaderWrite]) else { enc.endEncoding(); outs.append(nil); continue }
                keep.append(k3); oT = t
            }
            enc.setComputePipelineState(convert)
            enc.setTexture(yT, index: 0); enc.setTexture(cT, index: 1); enc.setTexture(scaling ? mids[i] : oT, index: 2)
            var prm = SIMD4<Float>(scaling ? sharpen : 0, contrast, saturation, 0)    // float3 in the shader: 16 bytes
            enc.setBytes(&prm, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            let tw = convert.threadExecutionWidth, th = max(1, convert.maxTotalThreadsPerThreadgroup / tw)
            enc.dispatchThreadgroups(MTLSize(width: (w + tw - 1) / tw, height: (h + th - 1) / th, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
            enc.endEncoding()
            if let scaler {
                scaler.colorTexture = mids[i]; scaler.outputTexture = oT
                scaler.inputContentWidth = w; scaler.inputContentHeight = h
                scaler.encode(commandBuffer: cb)
            }
            if hdr, let toHDR, let (k4, hy) = tex(out, plane: 0, .r16Unorm, .shaderWrite), let (k5, hc) = tex(out, plane: 1, .rg16Unorm, .shaderWrite),
               let e2 = cb.makeComputeCommandEncoder() {
                keep += [k4, k5]
                e2.setComputePipelineState(toHDR)
                e2.setTexture(oT, index: 0); e2.setTexture(hy, index: 1); e2.setTexture(hc, index: 2)
                var b = hdrBoost; e2.setBytes(&b, length: MemoryLayout<Float>.size, index: 0)
                let tw = toHDR.threadExecutionWidth, th = max(1, toHDR.maxTotalThreadsPerThreadgroup / tw)
                e2.dispatchThreadgroups(MTLSize(width: (outW / 2 + tw - 1) / tw, height: (outH / 2 + th - 1) / th, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
                e2.endEncoding()
                CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
                CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
                CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            } else if hdr {
                cb.commit(); outs.append(nil); continue
            } else {
                CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
                CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)   // see tagVideo
            }
            cb.commit(); last = cb
            outs.append(out)
        }
        last?.waitUntilCompleted()                 // the queue runs in order, so waiting on the last one covers them all
        if last?.error != nil { return srcs.map { _ in nil } }
        _ = keep
        return outs
    }
}
