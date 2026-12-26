import AppKit
import CoreGraphics
import Foundation
import Metal
import UniformTypeIdentifiers

let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut iconVertex(uint vid [[vertex_id]]) {
    float2 pos[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    VertexOut out;
    out.position = float4(pos[vid], 0.0, 1.0);
    out.uv = pos[vid];
    return out;
}

// Tapered teardrop glass petal SDF matching Daisy's layered geometry cleanly
float sdCrystalPetal(float2 p, float innerR, float outerR, float maxHalfWidth) {
    float mid = (innerR + outerR) * 0.5;
    float halfLen = max((outerR - innerR) * 0.5, 0.01);
    float x = p.x - mid;
    float nx = clamp(x / halfLen, -1.0, 1.0);

    float profile = sqrt(max(0.0, 1.0 - nx * nx));
    float taper = mix(0.46, 0.96, smoothstep(-1.0, 0.35, nx)) * (1.0 - 0.38 * smoothstep(0.30, 1.0, nx));
    float w = maxHalfWidth * profile * taper;

    float dx = abs(x) - halfLen;
    float dy = abs(p.y) - w;
    if (dx > 0.0 && dy > 0.0) {
        return length(float2(dx, dy));
    }
    return max(dx, dy);
}

fragment float4 iconFragment(VertexOut in [[stage_in]]) {
    float2 uv = float2(in.uv.x, -in.uv.y);
    float dist = length(uv);
    float2 dir = dist > 1e-4 ? (uv / dist) : float2(0.0, 1.0);

    // Soft top-left crystal studio lighting
    float keyLight = 0.5 + 0.5 * dot(dir, normalize(float2(-0.55, 0.83)));

    const int N = 8;
    float sector = 6.2831853 / float(N);

    float outerFill  = 0.0;
    float outerRim   = 0.0;
    float outerRidge = 0.0;
    float outerGlow  = 0.0;

    for (int i = 0; i < N; i++) {
        float theta = float(i) * sector;
        float ca = cos(-theta), sa = sin(-theta);
        float2 p = float2(uv.x * ca - uv.y * sa, uv.x * sa + uv.y * ca);

        float d = sdCrystalPetal(p, 0.09, 0.84, 0.165);
        float mask = 1.0 - smoothstep(-0.004, 0.004, d);
        float rim  = exp(-abs(d) * 105.0);
        float ridge = exp(-abs(p.y) * 24.0) * mask;
        float rad = smoothstep(0.09, 0.84, p.x);

        outerFill  = max(outerFill, mask * (0.44 + 0.34 * rad));
        outerRim   = max(outerRim, rim * (0.52 + 0.45 * keyLight));
        outerRidge = max(outerRidge, ridge * 0.42);
        outerGlow  += exp(-max(d, 0.0) * 18.0) * 0.055;
    }

    float innerFill  = 0.0;
    float innerRim   = 0.0;
    float innerRidge = 0.0;

    for (int i = 0; i < N; i++) {
        float theta = (float(i) + 0.5) * sector;
        float ca = cos(-theta), sa = sin(-theta);
        float2 p = float2(uv.x * ca - uv.y * sa, uv.x * sa + uv.y * ca);

        float d = sdCrystalPetal(p, 0.055, 0.56, 0.118);
        float mask = 1.0 - smoothstep(-0.0032, 0.0032, d);
        float rim  = exp(-abs(d) * 135.0);
        float ridge = exp(-abs(p.y) * 32.0) * mask;
        float rad = smoothstep(0.055, 0.56, p.x);

        innerFill  = max(innerFill, mask * (0.58 + 0.30 * rad));
        innerRim   = max(innerRim, rim * (0.72 + 0.38 * keyLight));
        innerRidge = max(innerRidge, ridge * 0.55);
    }

    // Subtle luminous golden core nexus
    float coreGlow  = exp(-dist * 7.8) * 0.65;
    float corePearl = exp(-dist * 24.0) * 0.55;

    // Warm, rich molten gold & brushed champagne glass (zero acid yellow)
    float3 amberDeep   = float3(0.54, 0.24, 0.03);
    float3 moltenGold  = float3(0.89, 0.56, 0.12);
    float3 warmGold    = float3(0.98, 0.77, 0.36);
    float3 champagne   = float3(1.00, 0.93, 0.76);

    float3 outerCol = mix(amberDeep, moltenGold, 0.42 + 0.52 * keyLight);
    float3 innerCol = mix(moltenGold, warmGold, 0.48 + 0.42 * keyLight);

    // Build straight RGB first, then premultiply cleanly by alpha
    float3 straight = float3(0.0);
    straight += amberDeep * outerGlow * 0.80;
    straight = mix(straight, outerCol, clamp(outerFill * 0.95, 0.0, 1.0));
    straight += warmGold * outerRidge * 0.28;
    straight = mix(straight, innerCol, clamp(innerFill * 0.92, 0.0, 1.0));
    straight += champagne * innerRidge * 0.26;
    straight += champagne * (outerRim * 0.48 + innerRim * 0.68);
    straight += warmGold * coreGlow * 0.50 + champagne * corePearl * 0.45;
    straight = clamp(straight, 0.0, 1.0);

    float alphaRaw =
        outerGlow * 0.50 +
        outerFill * 0.72 +
        innerFill * 0.88 +
        max(outerRim * 0.65, innerRim * 0.85) +
        coreGlow * 0.60;

    float edgeFade = 1.0 - smoothstep(0.84, 0.96, dist);
    float alpha = clamp(alphaRaw * edgeFade, 0.0, 1.0);

    // Output cleanly premultiplied RGBA
    return float4(straight * alpha, alpha);
}
"""

guard let device = MTLCreateSystemDefaultDevice(),
      let queue = device.makeCommandQueue() else {
    fatalError("Metal unavailable")
}

let library = try device.makeLibrary(source: shaderSource, options: nil)
let pipeDesc = MTLRenderPipelineDescriptor()
pipeDesc.vertexFunction = library.makeFunction(name: "iconVertex")
pipeDesc.fragmentFunction = library.makeFunction(name: "iconFragment")
pipeDesc.colorAttachments[0].pixelFormat = .rgba8Unorm
let pipeline = try device.makeRenderPipelineState(descriptor: pipeDesc)

let size = 1024
let texDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: false)
texDesc.usage = [.renderTarget, .shaderRead]
texDesc.storageMode = .shared
let tex = device.makeTexture(descriptor: texDesc)!

let rpd = MTLRenderPassDescriptor()
rpd.colorAttachments[0].texture = tex
rpd.colorAttachments[0].loadAction = .clear
rpd.colorAttachments[0].storeAction = .store
rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

let cmd = queue.makeCommandBuffer()!
let enc = cmd.makeRenderCommandEncoder(descriptor: rpd)!
enc.setRenderPipelineState(pipeline)
enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
enc.endEncoding()
cmd.commit()
cmd.waitUntilCompleted()

var bytes = [UInt8](repeating: 0, count: size * size * 4)
tex.getBytes(&bytes, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)

let provider = CGDataProvider(data: Data(bytes) as CFData)!
let cgImg = CGImage(
    width: size,
    height: size,
    bitsPerComponent: 8,
    bitsPerPixel: 32,
    bytesPerRow: size * 4,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
    provider: provider,
    decode: nil,
    shouldInterpolate: true,
    intent: .defaultIntent
)!

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/daisy_icon_1024.png"
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, cgImg, nil)
guard CGImageDestinationFinalize(dest) else {
    fatalError("Failed to write PNG")
}
print("Generated refined transparent 1024x1024 icon at \(outPath)")
