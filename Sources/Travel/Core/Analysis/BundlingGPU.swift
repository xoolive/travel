import Foundation
import Metal

/// The bundling iterations on the GPU (Metal), as the day 27 notebook does
/// them in WebGL: each step splats every point into a density grid (point
/// sprites, added up: density and direction), then moves each point up the
/// density gradient of the cells going its way, sideways only, its ends
/// fixed, smoothed with its neighbours, never further than 0.8 radius from
/// where it started. Nil when there is no GPU to run it on.
enum BundlingGPU {
    /// Cells of the density grid on each side.
    static let grid = 2048

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float radius;     // kernel radius, domain units at the reference latitude
        float step;
        float cosAngle;
        float maxDrift;
        float smooth;
        float gain;
        float originY;
        float span;
        float cosRef;
        float alone;      // the density a lone trail makes on itself, times the setting
        uint count;
        uint grid;
    };

    // Mercator stretch here relative to the reference latitude.
    static float stretch(float2 d, constant Uniforms &u) {
        return u.cosRef * cosh(M_PI_F * (1.0 - 2.0 * (u.originY + d.y * u.span)));
    }

    struct Splat {
        float4 position [[position]];
        float size [[point_size]];
        float2 direction;
    };

    vertex Splat splat_vertex(uint i [[vertex_id]],
                              constant Uniforms &u [[buffer(0)]],
                              device const float2 *state [[buffer(1)]],
                              device const float4 *seed [[buffer(2)]]) {
        Splat out;
        float2 p = state[i];
        out.position = float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
        out.size = clamp(2.0 * u.radius * stretch(p, u) * float(u.grid), 1.0, 511.0);
        out.direction = seed[i].zw;
        return out;
    }

    fragment float4 splat_fragment(Splat in [[stage_in]], float2 c [[point_coord]]) {
        float2 d = c * 2.0 - 1.0;
        float r = dot(d, d);
        if (r >= 1.0) discard_fragment();
        float k = (1.0 - r) * (1.0 - r);
        return float4(k, k * in.direction, 0.0);
    }

    kernel void advect(uint i [[thread_position_in_grid]],
                       constant Uniforms &u [[buffer(0)]],
                       device const float2 *state [[buffer(1)]],
                       device const float4 *seed [[buffer(2)]],
                       device const int2 *neighbours [[buffer(3)]],
                       device float2 *next [[buffer(4)]],
                       texture2d<float> flow [[texture(0)]]) {
        if (i >= u.count) return;
        constexpr sampler linear(filter::linear, address::clamp_to_edge);
        float4 s = seed[i];
        int2 m = neighbours[i];
        bool first = m.x == int(i), last = m.y == int(i);
        if (first || last) { next[i] = s.xy; return; }
        float2 p = state[i];
        float k = stretch(s.xy, u), radius = u.radius * k;
        // The density of the traffic going this way (the notebook takes all
        // of it: flights in opposite directions then gather too).
        float center = max(0.0, dot(flow.sample(linear, p).gb, s.zw));
        // Nothing else going this way: a lone trail stays where it is.
        if (center < u.alone) { next[i] = p; return; }
        float2 gradient = float2(0.0);
        for (int a = -2; a <= 2; a++) for (int b = -2; b <= 2; b++) {
            if (a == 0 && b == 0) continue;
            float2 delta = float2(a, b) * radius * 0.5;
            float4 f = flow.sample(linear, p + delta);
            float magnitude = length(f.gb);
            if (magnitude < 1e-5 || dot(s.zw, f.gb / magnitude) < u.cosAngle) continue;
            float aligned = max(0.0, dot(f.gb, s.zw));
            gradient += (aligned - center) * delta / max(dot(delta, delta), 1e-8);
        }
        float g = length(gradient);
        float2 move = g > 1e-4 ? gradient / g * u.step * k * min(1.0, g / (u.gain / k)) : float2(0.0);
        // Sideways only: across the trajectory here.
        float2 t = state[m.y] - state[m.x];
        float tl = length(t);
        if (tl > 1e-12) { t /= tl; move -= dot(move, t) * t; }
        float2 middle = (state[m.x] + state[m.y]) * 0.5;
        float2 proposed = p + move + u.smooth * (middle - p), drift = proposed - s.xy;
        float dl = length(drift), maxDrift = u.maxDrift * k;
        if (dl > maxDrift) proposed = s.xy + drift * maxDrift / dl;
        next[i] = clamp(proposed, float2(0.0), float2(1.0));
    }
    """

    private struct Uniforms {
        var radius: Float
        var step: Float
        var cosAngle: Float
        var maxDrift: Float
        var smooth: Float
        var gain: Float
        var originY: Float
        var span: Float
        var cosRef: Float
        var alone: Float
        var count: UInt32
        var grid: UInt32
    }

    private static let pipelines: (MTLDevice, MTLRenderPipelineState, MTLComputePipelineState)? = {
        guard let device = MTLCreateSystemDefaultDevice(),
              let library = try? device.makeLibrary(source: source, options: nil),
              let vertex = library.makeFunction(name: "splat_vertex"),
              let fragment = library.makeFunction(name: "splat_fragment"),
              let advect = library.makeFunction(name: "advect")
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        let attachment = descriptor.colorAttachments[0]!
        attachment.pixelFormat = .rgba16Float
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .one
        attachment.destinationRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .one
        guard let render = try? device.makeRenderPipelineState(descriptor: descriptor),
              let compute = try? device.makeComputePipelineState(function: advect)
        else { return nil }
        return (device, render, compute)
    }()

    /// The bundled points, in the same Mercator units as `seed`; nil
    /// without a GPU. `neighbours[i]`: the points before and after i on
    /// its trail (i itself at an end).
    static func run(seed: [Bundling.Point], direction: [Bundling.Point], neighbours: [(Int, Int)],
                    settings: Bundling.Settings) -> [Bundling.Point]? {
        guard let (device, render, compute) = pipelines, !seed.isEmpty,
              let queue = device.makeCommandQueue() else { return nil }
        // A square domain around the points, with a margin of a radius.
        let xs = seed.map(\.x), ys = seed.map(\.y)
        let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
        let centreY = (minY + maxY) / 2
        let latC = atan(sinh(.pi * (1 - 2 * centreY)))
        let cosRef = cos(latC)
        let margin = settings.radius / (Bundling.earthKm * cosRef)
        let span = max(maxX - minX, maxY - minY) + 2 * margin
        let origin = (x: (minX + maxX) / 2 - span / 2, y: centreY - span / 2)
        let kmPerUnit = span * Bundling.earthKm * cosRef
        func unit(_ km: Double) -> Double { km / kmPerUnit }

        let n = seed.count
        var seeds = [SIMD4<Float>](), initial = [SIMD2<Float>](), links = [SIMD2<Int32>]()
        seeds.reserveCapacity(n)
        for i in 0..<n {
            let p = SIMD2<Float>(Float((seed[i].x - origin.x) / span), Float((seed[i].y - origin.y) / span))
            seeds.append(SIMD4(p.x, p.y, Float(direction[i].x), Float(direction[i].y)))
            initial.append(p)
            links.append(SIMD2(Int32(neighbours[i].0), Int32(neighbours[i].1)))
        }
        guard let seedBuffer = device.makeBuffer(bytes: seeds, length: n * MemoryLayout<SIMD4<Float>>.stride),
              let linkBuffer = device.makeBuffer(bytes: links, length: n * MemoryLayout<SIMD2<Int32>>.stride),
              let a = device.makeBuffer(bytes: initial, length: n * MemoryLayout<SIMD2<Float>>.stride),
              let b = device.makeBuffer(length: n * MemoryLayout<SIMD2<Float>>.stride)
        else { return nil }
        let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: grid, height: grid, mipmapped: false)
        textureDescriptor.usage = [.renderTarget, .shaderRead]
        textureDescriptor.storageMode = .private
        guard let flow = device.makeTexture(descriptor: textureDescriptor),
              let commands = queue.makeCommandBuffer() else { return nil }

        var buffers = [a, b]
        for iteration in 0..<settings.iterations {
            let progress = Double(iteration) / Double(max(1, settings.iterations - 1))
            let h = unit(settings.radius) * pow(0.4, progress)
            var uniforms = Uniforms(
                radius: Float(h), step: Float(h * 0.1), cosAngle: Float(cos(settings.angle * .pi / 180)),
                maxDrift: Float(unit(settings.radius) * 0.8), smooth: Float(settings.smooth), gain: Float(2 / h),
                originY: Float(origin.y), span: Float(span), cosRef: Float(cosRef),
                // Along a trail, points `spacing` apart add up to about
                // (16/15) h / spacing under a kernel of radius h.
                alone: Float(settings.alone * 16 / 15 * h / unit(settings.spacing)),
                count: UInt32(n), grid: UInt32(grid))

            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = flow
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[0].storeAction = .store
            guard let splat = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
            splat.setRenderPipelineState(render)
            splat.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            splat.setVertexBuffer(buffers[0], offset: 0, index: 1)
            splat.setVertexBuffer(seedBuffer, offset: 0, index: 2)
            splat.drawPrimitives(type: .point, vertexStart: 0, vertexCount: n)
            splat.endEncoding()

            guard let advect = commands.makeComputeCommandEncoder() else { return nil }
            advect.setComputePipelineState(compute)
            advect.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            advect.setBuffer(buffers[0], offset: 0, index: 1)
            advect.setBuffer(seedBuffer, offset: 0, index: 2)
            advect.setBuffer(linkBuffer, offset: 0, index: 3)
            advect.setBuffer(buffers[1], offset: 0, index: 4)
            advect.setTexture(flow, index: 0)
            let width = compute.threadExecutionWidth
            advect.dispatchThreads(MTLSize(width: n, height: 1, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
            advect.endEncoding()
            buffers.swapAt(0, 1)
        }
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else { return nil }

        let result = buffers[0].contents().bindMemory(to: SIMD2<Float>.self, capacity: n)
        return (0..<n).map { i in
            Bundling.Point(x: origin.x + Double(result[i].x) * span, y: origin.y + Double(result[i].y) * span)
        }
    }
}
