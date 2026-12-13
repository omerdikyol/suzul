import AppKit
import QuartzCore
import Metal

/// Vsync-paced `CAMetalLayer` renderer for 16-bit float extended-linear-sRGB frames.
///
/// Replaces `AVSampleBufferDisplayLayer` + `DisplayImmediately` timers:
/// - Presents frames strictly on the display's `CADisplayLink` vsync (eliminating beat-frequency judder on 60 Hz monitors).
/// - Renders `.rgba16Float` directly in `extendedLinearSRGB` with native EDR/HDR support and zero 8-bit/4:2:0 re-encoding.
/// - Aspect-fits the picture cleanly with black letterbox/pillarbox bars.
final class MetalDisplay: NSObject {
    struct Item {
        let texture: MTLTexture
        let due: Double          // hostNow() target time; 0 means show on the very next vsync
        let capturedAt: Double?
        let kind: String
    }

    let layer = CAMetalLayer()
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let lock = NSLock()
    private var pending: [Item] = []
    private var currentTexture: MTLTexture?
    private var needsRedraw = false
    private var displayLink: CADisplayLink?

    /// Called on the display link thread whenever a newly queued frame is presented to the drawable.
    var onPresented: ((_ presentedAt: Double, _ due: Double, _ capturedAt: Double?, _ kind: String) -> Void)?

    private struct BlitUniforms {
        var scaleX: Float
        var scaleY: Float
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct BlitUniforms {
        float scaleX;
        float scaleY;
    };

    struct VertOut {
        float4 pos [[position]];
        float2 uv;
    };

    vertex VertOut blitVert(uint vid [[vertex_id]], constant BlitUniforms &u [[buffer(0)]]) {
        const float2 pos[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
        const float2 uv[4]  = { float2(0, 1),   float2(1, 1),  float2(0, 0),  float2(1, 0) };
        VertOut o;
        o.pos = float4(pos[vid].x * u.scaleX, pos[vid].y * u.scaleY, 0.0, 1.0);
        o.uv = uv[vid];
        return o;
    }

    fragment float4 blitFrag(VertOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        return float4(tex.sample(s, in.uv).rgb, 1.0);
    }
    """

    init?(device: MTLDevice, queue: MTLCommandQueue) {
        self.device = device
        self.queue = queue
        guard let lib = try? device.makeLibrary(source: Self.shader, options: nil),
              let vf = lib.makeFunction(name: "blitVert"),
              let ff = lib.makeFunction(name: "blitFrag") else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        guard let ps = try? device.makeRenderPipelineState(descriptor: desc) else { return nil }
        self.pipeline = ps
        super.init()

        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        layer.wantsExtendedDynamicRangeContent = true
        layer.framebufferOnly = true
        layer.displaySyncEnabled = true
        layer.maximumDrawableCount = 3
        layer.backgroundColor = NSColor.black.cgColor
        layer.isOpaque = true
    }

    @MainActor
    func attach(to view: NSView) {
        layer.frame = view.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(layer)
        updateDrawableSize(for: view)

        displayLink?.invalidate()
        let dl = view.displayLink(target: self, selector: #selector(vsync(_:)))
        dl.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        dl.add(to: .main, forMode: .common)
        displayLink = dl
    }

    @MainActor
    func updateDrawableSize(for view: NSView) {
        let scale = view.window?.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer.contentsScale = scale
        let w = max(1, Int((view.bounds.width * scale).rounded()))
        let h = max(1, Int((view.bounds.height * scale).rounded()))
        if Int(layer.drawableSize.width) != w || Int(layer.drawableSize.height) != h {
            layer.drawableSize = CGSize(width: w, height: h)
            lock.lock(); needsRedraw = true; lock.unlock()
        }
    }

    func enqueue(_ item: Item) {
        lock.lock()
        pending.append(item)
        // Keep queue bounded so we never accumulate stale frames during a pause/stall.
        if pending.count > 6 { pending.removeFirst(pending.count - 6) }
        lock.unlock()
    }

    func clear() {
        lock.lock()
        pending.removeAll()
        currentTexture = nil
        needsRedraw = false
        lock.unlock()
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        clear()
    }

    @objc private func vsync(_ link: CADisplayLink) {
        let now = hostNow()
        let target = now + max(0, link.targetTimestamp - CACurrentMediaTime())
        // 2.5 ms lead tolerance: a frame due right on this vsync shouldn't wait an extra 8–16 ms.
        let horizon = target + 0.0025

        var chosen: Item?
        var redrawTex: MTLTexture?

        lock.lock()
        if !pending.isEmpty {
            // If we fell way behind (> 3 frames queued), drop the oldest stale ones,
            // but NEVER let a real frame jump over its own generated frame in the same vsync.
            while pending.count > 3 && pending[1].due <= horizon {
                pending.removeFirst()
            }
            if pending[0].due <= horizon {
                chosen = pending.removeFirst()
                currentTexture = chosen?.texture
                needsRedraw = false
            }
        }
        if chosen == nil, needsRedraw {
            redrawTex = currentTexture
            needsRedraw = false
        }
        lock.unlock()

        guard let tex = chosen?.texture ?? redrawTex else { return }
        guard let drawable = layer.nextDrawable(),
              let cb = queue.makeCommandBuffer() else { return }

        let dw = Float(drawable.texture.width), dh = Float(drawable.texture.height)
        let tw = Float(tex.width), th = Float(tex.height)
        guard dw > 0, dh > 0, tw > 0, th > 0 else { return }

        let dstAspect = dw / dh
        let srcAspect = tw / th
        var u = BlitUniforms(scaleX: 1, scaleY: 1)
        if srcAspect > dstAspect {
            u.scaleY = dstAspect / srcAspect
        } else {
            u.scaleX = srcAspect / dstAspect
        }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store

        if let enc = cb.makeRenderCommandEncoder(descriptor: rp) {
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBytes(&u, length: MemoryLayout<BlitUniforms>.size, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
        }

        cb.present(drawable)
        cb.commit()

        if let c = chosen {
            onPresented?(target, c.due, c.capturedAt, c.kind)
        }
    }
}
