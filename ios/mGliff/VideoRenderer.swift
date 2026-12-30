import CoreVideo
import Metal
import QuartzCore

/// Where the picture is on the view, in the view's pixels.
struct Placement: Equatable {
    var origin = CGPoint.zero
    var size = CGSize.zero
}

/// The computer's pointer, for a stream that does not have it drawn in.
struct Pointer {
    var texture: MTLTexture
    var frame: CGRect
}

/// Turns decoded pictures into what is on screen: first the colours, at the
/// video's own size, then the picture where the view wants it.
final class VideoRenderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let combine: MTLRenderPipelineState
    private let place: MTLRenderPipelineState
    private let blend: MTLRenderPipelineState
    private var cache: CVMetalTextureCache?
    /// The last picture, kept to draw again when only its place changes.
    private(set) var image: MTLTexture?

    // Compiled when the app starts, which needs no Metal toolchain to build.
    private static let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct Corner { float4 position [[position]]; float2 uv; };

        // `rect` is x, y, width and height, from 0 to 1 with y down.
        vertex Corner corner(uint id [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
            float2 uv = float2(id & 1, id >> 1);
            float2 at = rect.xy + uv * rect.zw;
            return { float4(at.x * 2 - 1, 1 - at.y * 2, 0, 1), uv };
        }

        // The inverse of gliff's split.comp, and BT.709 limited range as in
        // gliff-proto's colour reference. The main stream has the chroma of
        // even columns in even rows. The second has that of the odd columns
        // as its chroma, and the odd rows as its luma: U above, V below.
        fragment float4 combine(Corner in [[stage_in]],
                                constant uint &height [[buffer(0)]],
                                texture2d<float> y [[texture(0)]],
                                texture2d<float> uv [[texture(1)]],
                                texture2d<float> aux_y [[texture(2)]],
                                texture2d<float> aux_uv [[texture(3)]]) {
            uint2 p = uint2(in.position.xy);
            float2 c = uv.read(p / 2).rg;
            if (height > 0) {
                if (p.y & 1) {
                    c = float2(aux_y.read(uint2(p.x, p.y / 2)).r,
                               aux_y.read(uint2(p.x, height / 2 + p.y / 2)).r);
                } else if (p.x & 1) {
                    c = aux_uv.read(p / 2).rg;
                }
            }
            float l = 1.1644 * (y.read(p).r - 16.0 / 255);
            c -= 128.0 / 255;
            return float4(l + 1.7927 * c.y,
                          l - 0.2132 * c.x - 0.5329 * c.y,
                          l + 2.1124 * c.x, 1);
        }

        fragment float4 place(Corner in [[stage_in]], texture2d<float> image [[texture(0)]]) {
            constexpr sampler smooth(filter::linear);
            return image.sample(smooth, in.uv);
        }
        """

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
            let library = try? device.makeLibrary(source: Self.source, options: nil)
        else { return nil }
        let pipeline = { (fragment: String, blends: Bool) -> MTLRenderPipelineState? in
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "corner")
            d.fragmentFunction = library.makeFunction(name: fragment)
            let color = d.colorAttachments[0]!
            color.pixelFormat = .bgra8Unorm
            color.isBlendingEnabled = blends
            color.sourceRGBBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let combine = pipeline("combine", false), let place = pipeline("place", false),
            let blend = pipeline("place", true)
        else { return nil }
        self.device = device
        self.queue = queue
        self.combine = combine
        self.place = place
        self.blend = blend
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
    }

    /// Take a new picture. Returns the work, still to be shown or waited for.
    func load(_ picture: Picture) -> MTLCommandBuffer? {
        let (width, height) = (Int(picture.info.width), Int(picture.info.height))
        let buffers = [picture.main, picture.aux ?? picture.main]
        // The textures belong to these, so they have to outlive the work.
        let planes = buffers.flatMap { [plane($0, 0), plane($0, 1)] }
        let textures = planes.compactMap { $0.flatMap(CVMetalTextureGetTexture) }
        guard textures.count == 4,
            [textures[0], textures[2]].allSatisfy({ $0.width >= width && $0.height >= height }),
            let target = target(width, height), let commands = queue.makeCommandBuffer()
        else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.setRenderPipelineState(combine)
        var rect = SIMD4<Float>(0, 0, 1, 1)
        encoder.setVertexBytes(&rect, length: 16, index: 0)
        var split = UInt32(picture.aux == nil ? 0 : height)
        encoder.setFragmentBytes(&split, length: 4, index: 0)
        for (index, texture) in textures.enumerated() {
            encoder.setFragmentTexture(texture, index: index)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        commands.addCompletedHandler { _ in withExtendedLifetime(planes) {} }
        image = target
        return commands
    }

    /// Draw the last picture on `layer`, after `work` if there is any.
    func draw(on layer: CAMetalLayer, at placement: Placement, pointer: Pointer?, after work: MTLCommandBuffer?) {
        guard let image, let drawable = layer.nextDrawable(),
            let commands = work ?? queue.makeCommandBuffer()
        else {
            work?.commit()
            return
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        if let encoder = commands.makeRenderCommandEncoder(descriptor: pass) {
            let view = CGSize(width: drawable.texture.width, height: drawable.texture.height)
            draw(image, in: CGRect(origin: placement.origin, size: placement.size), of: view, with: place, encoder)
            if let pointer {
                draw(pointer.texture, in: pointer.frame, of: view, with: blend, encoder)
            }
            encoder.endEncoding()
        }
        commands.present(drawable)
        commands.commit()
    }

    private func draw(
        _ texture: MTLTexture, in frame: CGRect, of view: CGSize, with pipeline: MTLRenderPipelineState,
        _ encoder: MTLRenderCommandEncoder
    ) {
        var rect = SIMD4<Float>(
            Float(frame.minX / view.width), Float(frame.minY / view.height),
            Float(frame.width / view.width), Float(frame.height / view.height))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&rect, length: 16, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    /// The pointer as a texture.
    func texture(for cursor: CursorImage) -> MTLTexture? {
        let (width, height) = (Int(cursor.width), Int(cursor.height))
        guard width > 0, height > 0, cursor.bgra.count == width * height * 4 else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        let texture = device.makeTexture(descriptor: d)
        cursor.bgra.withUnsafeBytes {
            texture?.replace(
                region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                withBytes: $0.baseAddress!, bytesPerRow: width * 4)
        }
        return texture
    }

    private func target(_ width: Int, _ height: Int) -> MTLTexture? {
        if let image, image.width == width, image.height == height { return image }
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        return device.makeTexture(descriptor: d)
    }

    private func plane(_ buffer: CVPixelBuffer, _ index: Int) -> CVMetalTexture? {
        guard let cache else { return nil }
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, buffer, nil, index == 0 ? .r8Unorm : .rg8Unorm,
            CVPixelBufferGetWidthOfPlane(buffer, index), CVPixelBufferGetHeightOfPlane(buffer, index),
            index, &texture)
        return texture
    }
}
