import CoreVideo
import Metal
import MetalFX

/// Picture & color configuration for the unified Metal pipeline.
struct PictureConfig: Equatable {
    enum ColorRange: Int, CaseIterable {
        case auto = 0, limited = 1, full = 2
        var label: String {
            switch self { case .auto: "auto"; case .limited: "limited"; case .full: "full" }
        }
    }
    enum ColorSpace: Int, CaseIterable {
        case auto = 0, bt709 = 1, bt601 = 2
        var label: String {
            switch self { case .auto: "auto"; case .bt709: "BT.709"; case .bt601: "BT.601" }
        }
    }
    enum GammaMode: Int, CaseIterable {
        case gamma22 = 0, srgb = 1, gamma24 = 2
        var label: String {
            switch self { case .gamma22: "2.2"; case .srgb: "sRGB"; case .gamma24: "2.4" }
        }
    }

    /// Post-upscale CAS sharpening strength, 0 (off) to 1.
    var sharpen: Float = 0.5
    /// Mid-tone contrast boost, 0 = none.
    var contrast: Float = 0
    /// Linear-light saturation, 1 = unchanged.
    var saturation: Float = 1
    /// HDR/EDR highlight expansion, 0 = SDR.
    var hdrBoost: Float = 0
    /// Input Y'CbCr range (Auto inspects the pixel buffer format).
    var colorRange: ColorRange = .auto
    /// Input Y'CbCr matrix (Auto inspects the buffer attachment, defaulting to BT.709).
    var colorSpace: ColorSpace = .auto
    /// Console/display transfer curve: 2.2 (TV standard) avoids sRGB's lifted near-blacks.
    var gammaMode: GammaMode = .gamma22
    /// Available EDR headroom from the display (1.0 on SDR screens, >1.0 on XDR/HDR displays).
    var edrHeadroom: Float = 1.0
}

/// Unified 16-bit float Metal color, upscaling (MetalFX), post-upscale CAS sharpening, and EDR/HDR pipeline.
///
/// Pipeline per frame (single GPU command buffer per batch):
/// 1. `nv12ToRGB`: Y'CbCr -> R'G'B' (display-referred, 0..1) into `.rgba16Float`, with exact BT.709/BT.601 matrix,
///    Limited/Full range, and left-sited 4:2:0 chroma sampling.
/// 2. `MTLFXSpatialScaler` (when upscaling): scales `.rgba16Float` -> `.rgba16Float` in perceptual space.
/// 3. `postProcess`: runs at output resolution on `.rgba16Float` — luminance-guided AMD CAS sharpening (on
///    normalized 0..1 values, after upscaling so MetalFX never amplifies ringing), contrast S-curve, gamma
///    decode (2.2 / sRGB / 2.4) to linear light, linear-light saturation, and smooth chromaticity-preserving
///    EDR highlight expansion clamped cleanly to the screen's EDR headroom.
///
/// Outputs `.rgba16Float` extended-linear-sRGB `MTLTexture`s directly for `MetalDisplay` (no 8-bit quantization,
/// no 4:2:0 HDR re-subsampling, and identical color whether upscaling is on or off).
final class Upscaler {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private var cache: CVMetalTextureCache?
    private var convert: MTLComputePipelineState?
    private var convert422: MTLComputePipelineState?
    private var post: MTLComputePipelineState?
    private var scaler: MTLFXSpatialScaler?
    private var scalerUsesHalf = true
    private var inRGB: [MTLTexture] = []
    private var scaledRGB: [MTLTexture] = []
    private var outPool: [MTLTexture] = []
    private var outPoolIndex = 0
    private var key = ""

    var config = PictureConfig()

    private struct ConvertParams {
        var fullRange: UInt32
        var bt601: UInt32
        var is2vuy: UInt32 = 0
        var pad1: UInt32 = 0
    }

    private struct PostParams {
        var sharpen: Float
        var contrast: Float
        var saturation: Float
        var hdrBoost: Float
        var edrHeadroom: Float
        var gammaMode: UInt32
        var pad0: Float = 0
        var pad1: Float = 0
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct ConvertParams {
        uint fullRange;
        uint bt601;
        uint is2vuy;
        uint pad1;
    };

    struct PostParams {
        float sharpen;
        float contrast;
        float saturation;
        float hdrBoost;
        float edrHeadroom;
        uint gammaMode; // 0 = gamma 2.2, 1 = sRGB, 2 = gamma 2.4
        float pad0;
        float pad1;
    };

    // Pass 1: 4:2:0 bi-planar Y'CbCr -> display-referred R'G'B' [0, 1] in rgba16Float.
    // Uses BT.709 left-sited horizontal chroma sampling and exact BT.709 or BT.601 matrices.
    kernel void nv12ToRGB(texture2d<float, access::read> yT [[texture(0)]],
                          texture2d<float, access::sample> cT [[texture(1)]],
                          texture2d<float, access::write> o [[texture(2)]],
                          constant ConvertParams &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        uint w = o.get_width(), h = o.get_height();
        if (gid.x >= w || gid.y >= h) return;

        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float y = yT.read(gid).r;

        // Left-sited horizontal (MPEG-2 / BT.709 4:2:0), vertically centered between rows.
        float u = (float(gid.x) * 0.5 + 0.5) / float(cT.get_width());
        float v = (float(gid.y) + 0.5) / float(h);
        float2 cbcr = cT.sample(s, float2(u, v)).rg;

        if (p.fullRange != 0u) {
            cbcr = cbcr - (128.0 / 255.0);
        } else {
            y = (y - 16.0 / 255.0) * (255.0 / 219.0);
            cbcr = (cbcr - 128.0 / 255.0) * (255.0 / 224.0);
        }

        float3 rgb;
        if (p.bt601 != 0u) {
            // ITU-R BT.601
            rgb = float3(
                y + 1.4020 * cbcr.y,
                y - 0.344136 * cbcr.x - 0.714136 * cbcr.y,
                y + 1.7720 * cbcr.x
            );
        } else {
            // ITU-R BT.709
            rgb = float3(
                y + 1.5748 * cbcr.y,
                y - 0.187324 * cbcr.x - 0.468124 * cbcr.y,
                y + 1.8556 * cbcr.x
            );
        }
        o.write(float4(saturate(rgb), 1.0), gid);
    }

    // Pass 1b: Packed 4:2:2 Y'CbCr (`yuvs`: Y0 Cb Y1 Cr, or `2vuy`: Cb Y0 Cr Y1) -> R'G'B' [0, 1] in rgba16Float.
    // Preserves full vertical chroma resolution (2x 4:2:0) with exact co-sited horizontal chroma interpolation.
    kernel void yuyvToRGB(texture2d<float, access::read> packed [[texture(0)]],
                          texture2d<float, access::write> o [[texture(1)]],
                          constant ConvertParams &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        uint w = o.get_width(), h = o.get_height();
        if (gid.x >= w || gid.y >= h) return;

        uint px = gid.x >> 1;
        uint maxPx = packed.get_width() - 1;
        float4 cur = packed.read(uint2(px, gid.y));
        bool odd = (gid.x & 1u) != 0u;

        float y;
        float2 cbcr;
        if (p.is2vuy != 0u) {
            // [Cb, Y0, Cr, Y1]
            y = odd ? cur.a : cur.g;
            cbcr = float2(cur.r, cur.b);
            if (odd) {
                float4 nxt = packed.read(uint2(min(px + 1, maxPx), gid.y));
                cbcr = 0.5 * (cbcr + float2(nxt.r, nxt.b));
            }
        } else {
            // yuvs: [Y0, Cb, Y1, Cr]
            y = odd ? cur.b : cur.r;
            cbcr = float2(cur.g, cur.a);
            if (odd) {
                float4 nxt = packed.read(uint2(min(px + 1, maxPx), gid.y));
                cbcr = 0.5 * (cbcr + float2(nxt.g, nxt.a));
            }
        }

        if (p.fullRange != 0u) {
            cbcr = cbcr - (128.0 / 255.0);
        } else {
            y = (y - 16.0 / 255.0) * (255.0 / 219.0);
            cbcr = (cbcr - 128.0 / 255.0) * (255.0 / 224.0);
        }

        float3 rgb;
        if (p.bt601 != 0u) {
            rgb = float3(
                y + 1.4020 * cbcr.y,
                y - 0.344136 * cbcr.x - 0.714136 * cbcr.y,
                y + 1.7720 * cbcr.x
            );
        } else {
            rgb = float3(
                y + 1.5748 * cbcr.y,
                y - 0.187324 * cbcr.x - 0.468124 * cbcr.y,
                y + 1.8556 * cbcr.x
            );
        }
        o.write(float4(saturate(rgb), 1.0), gid);
    }

    inline float srgbToLinear(float c) {
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
    }

    inline float3 decodeGamma(float3 c, uint mode) {
        c = max(c, 0.0);
        if (mode == 1u) {
            return float3(srgbToLinear(c.r), srgbToLinear(c.g), srgbToLinear(c.b));
        } else if (mode == 2u) {
            return pow(c, float3(2.4));
        }
        // Default: pure gamma 2.2 (console / TV standard)
        return pow(c, float3(2.2));
    }

    // Pass 3: Post-upscale CAS sharpening (in normalized [0,1] perceptual space), contrast S-curve,
    // gamma decode to linear light, linear-light saturation, and smooth EDR highlight expansion.
    kernel void postProcess(texture2d<float, access::read> src [[texture(0)]],
                            texture2d<float, access::write> dst [[texture(1)]],
                            constant PostParams &p [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        uint w = dst.get_width(), h = dst.get_height();
        if (gid.x >= w || gid.y >= h) return;

        float3 c = src.read(gid).rgb;

        // Post-upscale luminance-guided AMD CAS sharpening (on normalized [0,1] RGB, no color halos).
        if (p.sharpen > 0.001) {
            uint2 last = uint2(w - 1, h - 1);
            float3 n = src.read(uint2(gid.x, gid.y > 0 ? gid.y - 1 : 0)).rgb;
            float3 s = src.read(uint2(gid.x, min(gid.y + 1, last.y))).rgb;
            float3 l = src.read(uint2(gid.x > 0 ? gid.x - 1 : 0, gid.y)).rgb;
            float3 r = src.read(uint2(min(gid.x + 1, last.x), gid.y)).rgb;

            const float3 lumaW = float3(0.2126, 0.7152, 0.0722);
            float lc = dot(c, lumaW);
            float ln = dot(n, lumaW), ls = dot(s, lumaW), ll = dot(l, lumaW), lr = dot(r, lumaW);

            float mn = min(lc, min(min(ln, ls), min(ll, lr)));
            float mx = max(lc, max(max(ln, ls), max(ll, lr)));
            float amp = sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4)));
            float k = -amp / mix(8.0, 5.0, p.sharpen);
            float lSharp = saturate((lc + k * (ln + ls + ll + lr)) / (1.0 + 4.0 * k));
            // Apply the sharpened luminance delta while keeping chroma clean and bounded.
            c = saturate(c + (lSharp - lc));
        }

        // Perceptual mid-tone contrast S-curve (black 0, mid 0.5, white 1 stay anchored).
        if (p.contrast > 0.001) {
            c = saturate(c + p.contrast * 2.0 * c * (1.0 - c) * (2.0 * c - 1.0));
        }

        // Decode to linear light for physically accurate saturation and EDR output.
        float3 lin = decodeGamma(c, p.gammaMode);

        // Linear-light saturation (Rec.709 luminance weights — hue-preserving).
        if (abs(p.saturation - 1.0) > 0.001) {
            float l = dot(lin, float3(0.2126, 0.7152, 0.0722));
            lin = max(float3(0.0), l + (lin - l) * p.saturation);
        }

        // Smooth chromaticity-preserving EDR highlight expansion when display supports headroom > 1.
        if (p.hdrBoost > 0.001 && p.edrHeadroom > 1.05) {
            float l = dot(lin, float3(0.2126, 0.7152, 0.0722));
            float maxBoost = max(0.0, p.edrHeadroom - 1.0);
            float rawGain = 1.0 + p.hdrBoost * l * l;
            // Soft knee so highlights roll smoothly into available display headroom without clipping.
            float excess = rawGain - 1.0;
            float knee = 1.0 + (excess * maxBoost) / (excess + maxBoost + 1e-4);
            lin *= knee;
        }

        dst.write(float4(lin, 1.0), gid);
    }
    """

    init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return nil }
        device = d
        queue = q
        CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
        guard let lib = try? d.makeLibrary(source: Upscaler.shader, options: nil),
              let f1 = lib.makeFunction(name: "nv12ToRGB"),
              let ps1 = try? d.makeComputePipelineState(function: f1),
              let f1b = lib.makeFunction(name: "yuyvToRGB"),
              let ps1b = try? d.makeComputePipelineState(function: f1b),
              let f2 = lib.makeFunction(name: "postProcess"),
              let ps2 = try? d.makeComputePipelineState(function: f2) else { return nil }
        convert = ps1
        convert422 = ps1b
        post = ps2
    }

    private func tex(_ pb: CVPixelBuffer, plane: Int, _ fmt: MTLPixelFormat, _ usage: MTLTextureUsage, widthOverride: Int? = nil) -> (CVMetalTexture, MTLTexture)? {
        guard let cache else { return nil }
        var t: CVMetalTexture?
        let planar = CVPixelBufferIsPlanar(pb)
        let w = widthOverride ?? (planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb))
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary, fmt, w, h, plane, &t)
        guard let t, let m = CVMetalTextureGetTexture(t) else { return nil }
        return (t, m)
    }

    private func detectRange(_ pb: CVPixelBuffer) -> Bool {
        switch config.colorRange {
        case .full: return true
        case .limited: return false
        case .auto:
            let fmt = CVPixelBufferGetPixelFormatType(pb)
            return fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        }
    }

    private func detectBT601(_ pb: CVPixelBuffer) -> Bool {
        switch config.colorSpace {
        case .bt601: return true
        case .bt709: return false
        case .auto:
            if let att = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) {
                return CFEqual(att, kCVImageBufferYCbCrMatrix_ITU_R_601_4)
            }
            return false
        }
    }

    /// Processes every frame in `srcs` in a single GPU submission, returning `.rgba16Float` extended-linear-sRGB
    /// textures ready for `MetalDisplay`. When `upscale` is true and `outW > w && outH > h`, scales with MetalFX
    /// before running post-upscale CAS and color/EDR grading.
    func process(_ srcs: [CVPixelBuffer], outW ow: Int, outH oh: Int, upscale: Bool) -> [MTLTexture?] {
        guard let first = srcs.first, let convert, let post else { return srcs.map { _ in nil } }
        let w = CVPixelBufferGetWidth(first), h = CVPixelBufferGetHeight(first)
        let scaling = upscale && ow > w && oh > h && MTLFXSpatialScalerDescriptor.supportsDevice(device)
        let outW = scaling ? ow : w, outH = scaling ? oh : h
        let k = "\(w)x\(h)>\(outW)x\(outH):\(scaling ? 1 : 0)"

        if k != key {
            scaler = nil
            inRGB = []
            scaledRGB = []
            outPool = []
            outPoolIndex = 0
            scalerUsesHalf = true
            if scaling {
                let d = MTLFXSpatialScalerDescriptor()
                d.inputWidth = w; d.inputHeight = h
                d.outputWidth = outW; d.outputHeight = outH
                d.colorTextureFormat = .rgba16Float
                d.outputTextureFormat = .rgba16Float
                d.colorProcessingMode = .perceptual
                if let s = d.makeSpatialScaler(device: device) {
                    scaler = s
                } else {
                    d.colorTextureFormat = .bgra8Unorm
                    d.outputTextureFormat = .bgra8Unorm
                    scaler = d.makeSpatialScaler(device: device)
                    scalerUsesHalf = false
                }
            }
            // Ring of 8 output textures: plenty for 3-4 queued/displayed frames + batch of up to 4.
            let otd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: outW, height: outH, mipmapped: false)
            otd.usage = [.shaderWrite, .shaderRead]
            otd.storageMode = .private
            for _ in 0..<8 {
                if let t = device.makeTexture(descriptor: otd) { outPool.append(t) }
            }
            key = k
        }

        guard outPool.count >= max(4, srcs.count) else { return srcs.map { _ in nil } }
        let activeScaler = scaling ? scaler : nil
        let midFmt: MTLPixelFormat = (activeScaler != nil && !scalerUsesHalf) ? .bgra8Unorm : .rgba16Float

        while inRGB.count < srcs.count {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: midFmt, width: w, height: h, mipmapped: false)
            td.usage = [.shaderWrite, .shaderRead]
            if let s = activeScaler { td.usage.formUnion(s.colorTextureUsage) }
            td.storageMode = .private
            guard let t = device.makeTexture(descriptor: td) else { return srcs.map { _ in nil } }
            inRGB.append(t)
        }
        while activeScaler != nil, scaledRGB.count < srcs.count {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: midFmt, width: outW, height: outH, mipmapped: false)
            td.usage = [.shaderWrite, .shaderRead, activeScaler!.outputTextureUsage]
            td.storageMode = .private
            guard let t = device.makeTexture(descriptor: td) else { return srcs.map { _ in nil } }
            scaledRGB.append(t)
        }

        var outs: [MTLTexture?] = []
        var keep: [CVMetalTexture] = []
        var last: MTLCommandBuffer?

        let cfg = config
        for (i, src) in srcs.enumerated() {
            guard CVPixelBufferGetWidth(src) == w, CVPixelBufferGetHeight(src) == h,
                  let cb = queue.makeCommandBuffer(),
                  let enc1 = cb.makeComputeCommandEncoder() else { outs.append(nil); continue }

            let fmt = CVPixelBufferGetPixelFormatType(src)
            let is422 = (fmt == kCVPixelFormatType_422YpCbCr8_yuvs || fmt == kCVPixelFormatType_422YpCbCr8)

            let outTex = outPool[outPoolIndex]
            outPoolIndex = (outPoolIndex + 1) % outPool.count

            // Pass 1: 4:2:2 (yuyvToRGB) or 4:2:0 (nv12ToRGB) -> RGB [0,1] in rgba16Float
            var cp = ConvertParams(
                fullRange: detectRange(src) ? 1 : 0,
                bt601: detectBT601(src) ? 1 : 0,
                is2vuy: fmt == kCVPixelFormatType_422YpCbCr8 ? 1 : 0
            )
            if is422, let convert422, let (k1, pT) = tex(src, plane: 0, .rgba8Unorm, .shaderRead, widthOverride: w / 2) {
                keep.append(k1)
                enc1.setComputePipelineState(convert422)
                enc1.setTexture(pT, index: 0)
                enc1.setTexture(inRGB[i], index: 1)
                enc1.setBytes(&cp, length: MemoryLayout<ConvertParams>.size, index: 0)
                let tw1 = convert422.threadExecutionWidth, th1 = max(1, convert422.maxTotalThreadsPerThreadgroup / tw1)
                enc1.dispatchThreadgroups(MTLSize(width: (w + tw1 - 1) / tw1, height: (h + th1 - 1) / th1, depth: 1),
                                          threadsPerThreadgroup: MTLSize(width: tw1, height: th1, depth: 1))
                enc1.endEncoding()
            } else if let (k1, yT) = tex(src, plane: 0, .r8Unorm, .shaderRead),
                      let (k2, cT) = tex(src, plane: 1, .rg8Unorm, .shaderRead) {
                keep += [k1, k2]
                enc1.setComputePipelineState(convert)
                enc1.setTexture(yT, index: 0)
                enc1.setTexture(cT, index: 1)
                enc1.setTexture(inRGB[i], index: 2)
                enc1.setBytes(&cp, length: MemoryLayout<ConvertParams>.size, index: 0)
                let tw1 = convert.threadExecutionWidth, th1 = max(1, convert.maxTotalThreadsPerThreadgroup / tw1)
                enc1.dispatchThreadgroups(MTLSize(width: (w + tw1 - 1) / tw1, height: (h + th1 - 1) / th1, depth: 1),
                                          threadsPerThreadgroup: MTLSize(width: tw1, height: th1, depth: 1))
                enc1.endEncoding()
            } else {
                enc1.endEncoding(); outs.append(nil); continue
            }

            // Pass 2: MetalFX spatial upscale (if active)
            let postInput: MTLTexture
            if let s = activeScaler {
                s.colorTexture = inRGB[i]
                s.outputTexture = scaledRGB[i]
                s.inputContentWidth = w
                s.inputContentHeight = h
                s.encode(commandBuffer: cb)
                postInput = scaledRGB[i]
            } else {
                postInput = inRGB[i]
            }

            // Pass 3: Post-upscale CAS, contrast, gamma decode, linear saturation, EDR highlight roll-off
            if let enc2 = cb.makeComputeCommandEncoder() {
                var pp = PostParams(
                    sharpen: cfg.sharpen,
                    contrast: cfg.contrast,
                    saturation: cfg.saturation,
                    hdrBoost: cfg.hdrBoost,
                    edrHeadroom: cfg.edrHeadroom,
                    gammaMode: UInt32(cfg.gammaMode.rawValue)
                )
                enc2.setComputePipelineState(post)
                enc2.setTexture(postInput, index: 0)
                enc2.setTexture(outTex, index: 1)
                enc2.setBytes(&pp, length: MemoryLayout<PostParams>.size, index: 0)
                let tw2 = post.threadExecutionWidth, th2 = max(1, post.maxTotalThreadsPerThreadgroup / tw2)
                enc2.dispatchThreadgroups(MTLSize(width: (outW + tw2 - 1) / tw2, height: (outH + th2 - 1) / th2, depth: 1),
                                          threadsPerThreadgroup: MTLSize(width: tw2, height: th2, depth: 1))
                enc2.endEncoding()
            } else {
                cb.commit(); outs.append(nil); continue
            }

            cb.commit()
            last = cb
            outs.append(outTex)
        }
        last?.waitUntilCompleted()
        if last?.error != nil { return srcs.map { _ in nil } }
        _ = keep
        return outs
    }
}
