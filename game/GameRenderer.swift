import AppKit
import Metal
import QuartzCore
import CoreVideo

// Back-pressure stays on a private queue. The low-latency path has one slot.
// Optional Wi-Fi smoothing holds only frames with future playback deadlines.
final class GameRenderer: @unchecked Sendable {
    let layer = CAMetalLayer()
    let counters = GameCounters()
    private let gpu: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let cache: CVMetalTextureCache
    private let queue = DispatchQueue(label:"LinkDesk.Game.render",qos:.userInteractive)
    private let lock = NSLock()
    private var pending = GameFrameQueue<CVPixelBuffer>(smoothing:false)
    private var drawing = false
    private var visible = false

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Raster { float4 position [[position]]; float2 uv; };
    vertex Raster plane(uint i [[vertex_id]]) {
        float2 corner = float2((i << 1) & 2, i & 2);
        return {float4(corner * float2(2,-2) + float2(-1,1), 0, 1), corner};
    }
    fragment half4 rgb(Raster v [[stage_in]], texture2d<half> y [[texture(0)]],
                       texture2d<half> uv [[texture(1)]]) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        half luma = (y.sample(s, v.uv).r - 16.0h/255.0h) * (255.0h/219.0h);
        half2 c = (uv.sample(s, v.uv).rg - 128.0h/255.0h) * (255.0h/224.0h);
        // Limited-range BT.709, as negotiated with Sunshine.
        return half4(luma + 1.5748h*c.y, luma - 0.187324h*c.x - 0.468124h*c.y,
                     luma + 1.8556h*c.x, 1.0h);
    }
    """

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else { throw GameError("当前 Mac 没有可用的 Metal 设备。") }
        gpu = queue
        var textureCache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil,nil,device,nil,&textureCache) == kCVReturnSuccess, let textureCache
        else { throw GameError("无法创建视频纹理。") }
        cache = textureCache
        let library = try device.makeLibrary(source:Self.shader,options:nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name:"plane")
        descriptor.fragmentFunction = library.makeFunction(name:"rgb")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor:descriptor)
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.colorspace = CGColorSpace(name:CGColorSpace.sRGB)
        layer.isOpaque = true
        layer.displaySyncEnabled = true
        layer.maximumDrawableCount = 3
        layer.actions = ["bounds":NSNull(),"position":NSNull(),"contents":NSNull()]
    }

    var bufferMs: Int { lock.withLock { pending.bufferMs } }
    func setSmoothing(_ value:Bool) {
        lock.withLock {
            pending = .init(smoothing:value)
            if visible { ld_audio_buffer_ms(0) }
        }
    }
    func setVisible(_ value:Bool) {
        lock.withLock {
            visible = value
            if !value { pending = .init(smoothing:pending.smoothing) }
        }
    }

    func submit(_ frame:CVPixelBuffer, pts:Double) {
        let schedule = lock.withLock {
            guard visible else { return false }
            let old = pending.bufferMs
            pending.append(frame,source:pts,now:CACurrentMediaTime())
            if old != pending.bufferMs { ld_audio_buffer_ms(Int32(pending.bufferMs)) }
            guard !drawing else { return false }
            drawing = true
            return true
        }
        if schedule { queue.async { [self] in drain() } }
    }

    private func drain() {
        while true {
            let next = lock.withLock { () -> GameFrameQueue<CVPixelBuffer>.Item? in
                let now = CACurrentMediaTime()
                if let item = pending.ready(at:now) { return item }
                if let due = pending.deadline {
                    queue.asyncAfter(deadline:.now()+max(0,due-now)) { [weak self] in self?.drain() }
                } else {
                    drawing = false
                }
                return nil
            }
            guard let next else { return }
            autoreleasepool { draw(next.frame,next.stamp) }
        }
    }

    private func plane(_ buffer:CVPixelBuffer, _ index:Int, _ format:MTLPixelFormat) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        let w = CVPixelBufferGetWidthOfPlane(buffer,index), h = CVPixelBufferGetHeightOfPlane(buffer,index)
        guard CVMetalTextureCacheCreateTextureFromImage(nil,cache,buffer,nil,format,w,h,index,&texture)
                == kCVReturnSuccess else { return nil }
        return texture
    }

    private func draw(_ frame:CVPixelBuffer, _ stamp:Double) {
        guard let luma = plane(frame,0,.r8Unorm), let chroma = plane(frame,1,.rg8Unorm),
              let y = CVMetalTextureGetTexture(luma), let uv = CVMetalTextureGetTexture(chroma),
              let drawable = layer.nextDrawable(), let job = gpu.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = job.makeRenderCommandEncoder(descriptor:pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(y,index:0)
        encoder.setFragmentTexture(uv,index:1)
        encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        encoder.endEncoding()
        job.addCompletedHandler { [frame,luma,chroma] _ in withExtendedLifetime((frame,luma,chroma)) {} }
        drawable.addPresentedHandler { [counters] item in
            if item.presentedTime > 0 { counters.displayed((item.presentedTime-stamp)*1000,at:item.presentedTime) }
        }
        counters.submitted()
        job.present(drawable)
        job.commit()
    }
}
