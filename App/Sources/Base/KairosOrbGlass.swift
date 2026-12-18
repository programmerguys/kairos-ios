// Derived from cell-use / skydive-ios (Examples/CellUseDemo/SkydiveGlass.swift @ ce85dbd4), Apache-2.0.
// Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.
// Modified for Kairos (2026-12-18): the upstream mesh traced the Skydive mark and sampled the
// SkydiveHero artwork; both are gone. The mesh is now an original lens + core built from circles,
// the texture is generated in code (`KairosOrbArt`), and the palette is Kairos obsidian / ember / ice.
// See THIRD_PARTY_NOTICES.md.

import CoreGraphics
import Foundation
import MetalKit
import simd

/// Original Kairos orb mesh: a wide glass lens with a raised ember core.
/// Contours are plain circles in unit space; each profile row gives (radius scale, depth).
private enum OrbGeometry {
    typealias Point = SIMD2<Float>
    struct Vertex {
        let position: SIMD4<Float>
        let normal: SIMD4<Float>
    }

    static func circle(radius: Float, steps: Int = 192) -> [Point] {
        (0..<steps).map { k in
            let a = Float(k) / Float(steps) * 2 * .pi
            return Point(cos(a), sin(a)) * radius
        }
    }

    static func make() -> ([Vertex], [UInt32]) {
        var vertices = [Vertex]()
        var indices = [UInt32]()
        func shell(_ contour: [Point], profile: [Point], raised: Bool) {
            let count = contour.count
            let offset = vertices.count
            let center = raised ? Point(0, 0.01) : .zero
            func pos(_ row: Int, _ column: Int) -> SIMD3<Float> {
                let p = center + (contour[(column + count) % count] - center) * profile[row].x
                return SIMD3(p.x, p.y, profile[row].y)
            }
            for row in profile.indices {
                for j in contour.indices {
                    let here = pos(row, j)
                    let tangent = pos(row, j + 1) - pos(row, j - 1)
                    let slope = pos(min(row + 1, profile.count - 1), j) - pos(max(row - 1, 0), j)
                    // Row 0 collapses every contour vertex onto the apex, so its normal is set by hand.
                    // It must carry the same sign as the shell's computed normals: the core flips its
                    // normals, and an apex of (0,0,+1) against a first ring of ~(0,0,-1) made the
                    // interpolated normal pass through zero, normalize() returned NaN, and a 1–2 px
                    // dot rendered at the dead centre of the orb.
                    let apex = SIMD3<Float>(0, 0, raised ? -1 : 1)
                    let normal = row == 0 ? apex : normalize(cross(slope, tangent)) * (raised ? -1 : 1)
                    vertices.append(Vertex(position: SIMD4(here, raised ? 1 : 0), normal: SIMD4(normal, profile[row].x)))
                    if row > 0 {
                        let a = UInt32(offset + (row - 1) * count + j)
                        let b = UInt32(offset + (row - 1) * count + (j + 1) % count)
                        let c = a + UInt32(count), d = b + UInt32(count)
                        indices += [a, c, d, a, d, b]
                    }
                }
            }
        }
        // Outer lens: a near-hemispherical dome that rolls over at the rim.
        shell(circle(radius: 0.98), profile: [
            Point(0, 0.30), Point(0.30, 0.292), Point(0.55, 0.266), Point(0.72, 0.232),
            Point(0.83, 0.196), Point(0.90, 0.160), Point(0.945, 0.122), Point(0.975, 0.082),
            Point(0.992, 0.042), Point(1, 0), Point(0.994, -0.05), Point(0.97, -0.094),
            Point(0.92, -0.13), Point(0.84, -0.15)
        ], raised: false)
        // Ember core: a small bright bead floating above the lens.
        shell(circle(radius: 0.34, steps: 96), profile: [
            Point(0, 0.40), Point(0.15, 0.399), Point(0.3, 0.396), Point(0.45, 0.39), Point(0.72, 0.372), Point(0.88, 0.344),
            Point(0.96, 0.312), Point(1, 0.276), Point(0.98, 0.236), Point(0.9, 0.21)
        ], raised: true)
        return (vertices, indices)
    }
}

/// Procedural refraction texture seen through the lens: obsidian depth, an ember glow at the
/// center and a faint ice-white caustic arc. No bitmap assets are bundled.
enum KairosOrbArt {
    static func make(size: Int = 512) -> CGImage? {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let s = CGFloat(size)
        let c = CGPoint(x: s / 2, y: s / 2)
        ctx.setFillColor(CGColor(red: 0.039, green: 0.043, blue: 0.055, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))
        func radial(_ colors: [CGColor], _ locations: [CGFloat], center: CGPoint, radius: CGFloat) {
            guard let g = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations) else { return }
            ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
        }
        // Deep blue-grey body so the lens reads as glass, not a flat disc.
        radial([CGColor(red: 0.10, green: 0.11, blue: 0.14, alpha: 1), CGColor(red: 0.039, green: 0.043, blue: 0.055, alpha: 0)],
               [0, 1], center: CGPoint(x: c.x - s * 0.08, y: c.y + s * 0.1), radius: s * 0.48)
        // Ember glow (#FF5A1F) under the core.
        radial([CGColor(red: 1, green: 0.62, blue: 0.36, alpha: 1), CGColor(red: 1, green: 0.353, blue: 0.122, alpha: 0.85),
                CGColor(red: 0.72, green: 0.2, blue: 0.05, alpha: 0.35), CGColor(red: 0.2, green: 0.06, blue: 0.02, alpha: 0)],
               [0, 0.22, 0.55, 1], center: c, radius: s * 0.36)
        // Ice-white caustic arc on the lower right.
        ctx.setStrokeColor(CGColor(red: 0.93, green: 0.96, blue: 1, alpha: 0.22))
        ctx.setLineWidth(s * 0.012)
        ctx.addArc(center: c, radius: s * 0.3, startAngle: -0.35 * .pi, endAngle: 0.1 * .pi, clockwise: false)
        ctx.strokePath()
        return ctx.makeImage()
    }
}

final class KairosOrbGlass {
    nonisolated static func load(device: MTLDevice, image: CGImage, samples: Int) async throws -> sending KairosOrbGlass {
        try KairosOrbGlass(device: device, image: image, samples: samples)
    }
    private let pipeline: MTLRenderPipelineState
    private let depth: MTLDepthStencilState
    private let mesh, indices: MTLBuffer
    private let count: Int
    private let texture: MTLTexture
    let queue: MTLCommandQueue

    init(device: MTLDevice, image: CGImage, samples: Int) throws {
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "rotateOrb")
        descriptor.fragmentFunction = library.makeFunction(name: "shadeOrb")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.depthAttachmentPixelFormat = .depth32Float
        descriptor.rasterSampleCount = samples
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let state = MTLDepthStencilDescriptor()
        state.isDepthWriteEnabled = true
        state.depthCompareFunction = .less
        let (v, i) = OrbGeometry.make()
        guard let q = device.makeCommandQueue(), let ds = device.makeDepthStencilState(descriptor: state),
              let vb = device.makeBuffer(bytes: v, length: v.count * MemoryLayout<OrbGeometry.Vertex>.stride),
              let ib = device.makeBuffer(bytes: i, length: i.count * MemoryLayout<UInt32>.stride)
        else { throw CocoaError(.coderInvalidValue) }
        queue = q; depth = ds; mesh = vb; indices = ib; count = i.count
        texture = try MTKTextureLoader(device: device).newTexture(cgImage: image, options: [.SRGB: false])
    }

    func draw(_ encoder: MTLRenderCommandEncoder, time: Float, listening: Float) {
        var settings = SIMD2(time, listening)
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depth)
        encoder.setVertexBuffer(mesh, offset: 0, index: 0)
        encoder.setVertexBytes(&settings, length: 8, index: 1)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&settings, length: 8, index: 0)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: count, indexType: .uint32, indexBuffer: indices, indexBufferOffset: 0)
        encoder.endEncoding()
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 point, normal; };
    struct Surface { float4 pos [[position]]; float3 n; float3 p; float2 uv; float raised; float radius; };
    vertex Surface rotateOrb(uint id [[vertex_id]], device const Vertex *mesh [[buffer(0)]],
                             constant float2 &params [[buffer(1)]]) {
        Vertex v = mesh[id];
        float t = params.x;
        float pitch = 0.20*sin(t*0.83+0.3);
        float yaw = 0.30*sin(t*0.67-0.28);
        float3x3 rx(float3(1,0,0),float3(0,cos(pitch),sin(pitch)),float3(0,-sin(pitch),cos(pitch)));
        float3x3 ry(float3(cos(yaw),0,-sin(yaw)),float3(0,1,0),float3(sin(yaw),0,cos(yaw)));
        float3x3 rotation = ry*rx;
        float3 p = rotation*v.point.xyz;
        float zoom = 0.86 + 0.014*sin(t*1.2) + params.y*(0.019+0.014*sin(t*3.1));
        float w = 1.0 - p.z*0.135;
        Surface s;
        s.pos = float4(p.x*zoom,-p.y*zoom+0.03*sin(t*1.2),0.5-0.4*p.z,w);
        s.uv = v.point.xy*0.47 + 0.5;
        float3 normal = v.normal.xyz;
        if (v.point.w < 0.5) {
            float3 dome = normalize(float3(v.point.xy*0.42,1.0));
            normal = normalize(mix(dome,normal,smoothstep(0.6,0.985,v.normal.w)));
        }
        s.n = rotation*normal;
        s.p = p;
        s.raised = v.point.w;
        s.radius = v.normal.w;
        return s;
    }
    float softbox(float3 r,float3 dir,float2 size) {
        float3 u = normalize(cross(float3(0,1,0),dir));
        float3 v = cross(dir,u);
        float2 d = abs(float2(dot(r,u),dot(r,v))) / size;
        return smoothstep(0.25,0.7,dot(r,dir))*(1.0-smoothstep(0.54,1.18,length(d)));
    }
    fragment float4 shadeOrb(Surface s [[stage_in]],texture2d<float> art [[texture(0)]],
                             constant float2 &params [[buffer(0)]]) {
        constexpr sampler sampleArt(filter::linear,address::clamp_to_edge);
        float3 n = normalize(s.n);
        float3 eye = normalize(float3(0,0,7.4)-s.p);
        float3 r = reflect(-eye,n);
        float t = params.x;
        float edge = pow(1.0-saturate(dot(n,eye)),2.1);
        float3 key = normalize(float3(-0.62+0.35*sin(t*0.68),-0.86,0.72));
        float3 fill = normalize(float3(0.97,0.30*cos(t*0.69),0.39));
        float glint = softbox(r,key,float2(0.49,0.115));
        float ribbon = softbox(r,fill,float2(0.105,0.68));
        float diffuse = dot(n,key);
        float3 ice = float3(0.93,0.96,1.0);
        float3 ember = float3(1.0,0.353,0.122);
        // Refraction: offset the lookup along the normal so the ember bends at the rim.
        float2 bent = s.uv - n.xy*0.06*(1.0-s.raised);
        float3 col = art.sample(sampleArt,bent).rgb;
        if (s.raised > 0.5) {
            float pulse = 0.85 + 0.15*params.y*(0.5+0.5*sin(t*6.0));
            col = mix(float3(1.0,0.74,0.55),ember,smoothstep(0.1,0.85,s.radius))*pulse;
            col = mix(col,float3(0.55,0.14,0.04),smoothstep(0.8,1.0,s.radius)*0.6);
            col += ember*0.12*diffuse;
            col += ice*(glint*0.9+ribbon*0.35+edge*0.25);
        } else {
            col *= 0.86+0.14*diffuse;
            col += float3(0.10,0.11,0.13)*pow(saturate(dot(r,key)),5.0);
            col += ice*ribbon*0.38 + ice*glint*0.55;
            col = mix(col,float3(0.16,0.17,0.2),edge*0.45);
            col += ice*edge*0.30;
            col += ember*0.10*pow(saturate(dot(r,normalize(float3(-0.1,0.91,-0.4)))),16.0);
        }
        return float4(saturate(col),1);
    }
    """
}
