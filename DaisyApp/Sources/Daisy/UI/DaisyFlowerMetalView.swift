import AppKit
import Metal
import MetalKit
import SwiftUI

struct DaisyFlowerUniforms {
    var time: Float
    var audioLevel: Float
    var stateIndex: Float // 1=Standby(White/Silver), 2=Listening(MidnightBlue), 3=Thinking(RosePink), 4=Speaking(MoltenGold)
    var logoOpacity: Float
    var resolution: SIMD2<Float>
}

private let daisyPhase3RestoredMetalSource = """
#include <metal_stdlib>
using namespace metal;

struct DaisyUniforms {
    float time;
    float audioLevel;
    float stateIndex;
    float logoOpacity;
    float2 resolution;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut daisyRestoredVertex(uint vertexID [[vertex_id]]) {
    float2 positions[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    VertexOut out;
    out.position = float4(positions[vertexID], 0.0, 1.0);
    out.uv = positions[vertexID] * 0.5 + 0.5;
    return out;
}

float hash21(float2 p) {
    p = fract(p * float2(127.1, 311.7));
    p += dot(p, p + 34.23);
    return fract(p.x * p.y);
}

float noise2D(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    return mix(
        mix(hash21(i), hash21(i + float2(1.0, 0.0)), u.x),
        mix(hash21(i + float2(0.0, 1.0)), hash21(i + float2(1.0, 1.0)), u.x),
        u.y
    );
}

float fbm(float2 p) {
    float v = 0.0;
    float a = 0.5;
    float2x2 rot = float2x2(0.80, 0.60, -0.60, 0.80);
    for (int i = 0; i < 3; i++) {
        v += a * noise2D(p);
        p = rot * p * 2.04;
        a *= 0.5;
    }
    return v;
}

// Crisp sculpted teardrop petal SDF along +X
float sdFluidPetal(float2 p, float innerR, float outerR, float maxHalfWidth) {
    float mid = (innerR + outerR) * 0.5;
    float halfLen = max((outerR - innerR) * 0.5, 0.01);
    float x = p.x - mid;
    float nx = clamp(x / halfLen, -1.0, 1.0);

    float profile = sqrt(max(0.0, 1.0 - nx * nx));
    float taper = mix(0.62, 1.12, 0.5 + 0.5 * nx);
    float w = maxHalfWidth * profile * taper;

    float dx = abs(x) - halfLen;
    float dy = abs(p.y) - w;
    if (dx > 0.0 && dy > 0.0) {
        return length(float2(dx, dy));
    }
    return max(dx, dy);
}

fragment float4 daisyRestoredFragment(VertexOut in [[stage_in]],
                                      constant DaisyUniforms &u [[buffer(0)]]) {
    float2 uv = in.uv * 2.0 - 1.0;
    float aspect = u.resolution.x / max(u.resolution.y, 1.0);
    uv.x *= aspect;

    float t = u.time;
    float level = clamp(u.audioLevel, 0.0, 1.0);

    // 1=Standby(White/Silver), 2=Listening(MidnightBlue), 3=Thinking(RosePink), 4=Speaking(MoltenGold)
    float wStandby = clamp(1.0 - abs(u.stateIndex - 1.0), 0.0, 1.0);
    float wListen  = clamp(1.0 - abs(u.stateIndex - 2.0), 0.0, 1.0);
    float wThink   = clamp(1.0 - abs(u.stateIndex - 3.0), 0.0, 1.0);
    float wSpeak   = clamp(1.0 - abs(u.stateIndex - 4.0), 0.0, 1.0);
    float wSum = max(wStandby + wListen + wThink + wSpeak, 0.001);
    wStandby /= wSum; wListen /= wSum; wThink /= wSum; wSpeak /= wSum;

    // Gentle hover inside shader without shifting outer container
    float hoverY = sin(t * 1.10) * 0.012 * wStandby;
    uv.y -= hoverY;

    float rotSpeed = wStandby * 0.14 + wListen * 0.20 + wThink * 0.45 + wSpeak * 0.18;
    float rot = t * rotSpeed;
    float cr = cos(rot), sr = sin(rot);
    float2 ruv = float2(uv.x * cr - uv.y * sr, uv.x * sr + uv.y * cr);

    float dist = length(ruv);
    float angle = atan2(ruv.y, ruv.x);
    float shimmer = fbm(ruv * 2.8 + float2(t * 0.30, -t * 0.25));

    float standbyBreath = 0.5 + 0.5 * sin(t * 1.10);
    float outerReach = 0.58
        + wStandby * (standbyBreath * 0.08 - 0.02)
        + wListen  * (level * 0.11)
        + wThink   * 0.03
        + wSpeak   * (level * 0.10);

    float innerReach = 0.39
        + wStandby * ((1.0 - standbyBreath) * 0.05)
        + wListen  * (level * 0.07)
        + wThink   * 0.02
        + wSpeak   * (level * 0.07);

    // Speaking harmonic light waves inside petals (NO outer circle ring!)
    float speakWaveField = 0.5 + 0.5 * sin(dist * 15.0 - t * 4.8);
    float speakEnergy = wSpeak * (0.24 + level * 0.80) * speakWaveField;

    const int N = 8;
    float sector = 6.2831853 / float(N);

    float outerGlass = 0.0;
    float outerRim   = 0.0;
    float outerAura  = 0.0;
    float thinkSweep = 0.0;

    for (int i = 0; i < N; i++) {
        float theta = float(i) * sector;
        float ca = cos(-theta), sa = sin(-theta);
        float2 p = float2(ruv.x * ca - ruv.y * sa, ruv.x * sa + ruv.y * ca);

        float wave = sin(dist * 10.0 - t * 3.0 + float(i) * 0.9) * 0.008 * (wListen * level + wSpeak * (0.20 + level));
        float d = sdFluidPetal(p, 0.075, outerReach + wave + (shimmer - 0.5) * 0.014, 0.122 + level * 0.012 * (wListen + wSpeak));

        // Sharper, crisper petal silhouette & rims (minimal haze)
        outerGlass += (1.0 - smoothstep(-0.004, 0.004, d)) * 0.22;
        outerRim   += exp(-abs(d) * 74.0) * (0.65 + level * 0.45 * (wListen + wSpeak));
        outerAura  += exp(-max(d, 0.0) * 16.0) * 0.10;

        float dAng = atan2(sin(theta - t * 2.5), cos(theta - t * 2.5));
        float sweep = pow(max(0.0, cos(dAng * 0.95)), 4.0);
        thinkSweep += sweep * exp(-abs(d) * 34.0) * 1.15;
    }

    float innerGlass = 0.0;
    float innerRim   = 0.0;

    for (int i = 0; i < N; i++) {
        float theta = (float(i) + 0.5) * sector;
        float ca = cos(-theta), sa = sin(-theta);
        float2 p = float2(ruv.x * ca - ruv.y * sa, ruv.x * sa + ruv.y * ca);

        float d = sdFluidPetal(p, 0.055, innerReach + (shimmer - 0.5) * 0.010, 0.092 + level * 0.009 * (wListen + wSpeak));
        innerGlass += (1.0 - smoothstep(-0.0032, 0.0032, d)) * 0.34;
        innerRim   += exp(-abs(d) * 92.0) * (0.76 + level * 0.45 * (wListen + wSpeak));
    }

    // Soft center nexus glow (no dark disc, no outer circle ring)
    float coreGlow = exp(-dist * 7.8) * (0.55 + level * 0.50 * (wListen + wSpeak) + wStandby * standbyBreath * 0.18);

    // 4 State Palettes:
    // 1. Standby: Crisp White / Moonlight Silver
    float3 silvDeep = float3(0.58, 0.64, 0.72);
    float3 silvMid  = float3(0.86, 0.90, 0.96);
    float3 silvHot  = float3(0.99, 0.99, 1.00);

    // 2. Listening: Deep Midnight Blue / Sapphire
    float3 blueDeep = float3(0.06, 0.18, 0.54);
    float3 blueMid  = float3(0.20, 0.48, 0.96);
    float3 blueHot  = float3(0.72, 0.90, 1.00);

    // 3. Thinking / Working: Rose Pink / Blush (#E87A90, #F4A2B8)
    float3 pinkDeep = float3(0.72, 0.28, 0.40);
    float3 pinkMid  = float3(0.94, 0.56, 0.66);
    float3 pinkHot  = float3(1.00, 0.84, 0.90);

    // 4. Speaking: Molten Gold / Solar Amber (#FFB347, #F59E0B)
    float3 goldDeep = float3(0.90, 0.42, 0.04);
    float3 goldMid  = float3(1.00, 0.70, 0.26);
    float3 goldHot  = float3(1.00, 0.94, 0.78);

    float3 deepCol = silvDeep * wStandby + blueDeep * wListen + pinkDeep * wThink + goldDeep * wSpeak;
    float3 midCol  = silvMid  * wStandby + blueMid  * wListen + pinkMid  * wThink + goldMid  * wSpeak;
    float3 hotCol  = silvHot  * wStandby + blueHot  * wListen + pinkHot  * wThink + goldHot  * wSpeak;

    float irid = clamp(shimmer * 0.7 + 0.3 * sin(angle * 2.0 + t), 0.0, 1.0);
    float3 petalCol = mix(deepCol, midCol, irid);
    float3 innerCol = mix(petalCol, hotCol, 0.24);

    float3 rgb = float3(0.0);
    rgb += deepCol * outerAura * 0.75;
    rgb += petalCol * outerGlass * (0.85 + 0.30 * irid);
    rgb += innerCol * innerGlass * (0.98 + 0.25 * irid);
    rgb += mix(midCol, hotCol, 0.60) * (outerRim * 0.62 + innerRim * 0.78);
    rgb += pinkHot * thinkSweep * wThink * 0.85;
    rgb += mix(goldMid, goldHot, 0.65) * speakEnergy * (outerGlass + innerGlass) * 1.4;
    rgb += hotCol * coreGlow * 0.70;

    float rawEnergy = outerAura * 0.42 + (outerGlass + innerGlass * 1.12) * 0.72 + (outerRim + innerRim * 1.18) * 0.45 + coreGlow * 0.50 + thinkSweep * wThink * 0.42;
    float edgeClip = 1.0 - smoothstep(0.82, 0.98, dist);
    float alpha = clamp(rawEnergy * u.logoOpacity * edgeClip, 0.0, 0.98);

    rgb *= edgeClip;
    return float4(rgb * alpha, alpha);
}
"""

private final class TransparentRestoredMTKView: MTKView {
    override var isOpaque: Bool { false }
}

/// Restored Phase 3 2D Minimalist Luminous Daisy Flower (sharper edges, zero outer ring, 60fps Metal).
struct DaisyFlowerMetalView: NSViewRepresentable {
    var phase: AssistantPhase
    var audioLevel: Float
    var logoOpacity: Double
    var isActive: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let mtkView = TransparentRestoredMTKView()
        mtkView.device = MTLCreateSystemDefaultDevice()
        mtkView.delegate = context.coordinator
        mtkView.preferredFramesPerSecond = 60
        mtkView.framebufferOnly = true
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        mtkView.wantsLayer = true
        mtkView.layer?.isOpaque = false
        mtkView.layer?.backgroundColor = NSColor.clear.cgColor
        context.coordinator.configure(device: mtkView.device)
        return mtkView
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.targetState = phase.shaderIndex
        context.coordinator.targetAudioLevel = audioLevel
        context.coordinator.targetOpacity = Float(logoOpacity)
        nsView.isPaused = !isActive
        nsView.enableSetNeedsDisplay = false
        if isActive {
            nsView.needsDisplay = true
        }
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?
        private var startTime = CACurrentMediaTime()
        private var smoothedAudio: Float = 0.0
        private var smoothedState: Float = 1.0
        private var smoothedOpacity: Float = 0.94

        var targetAudioLevel: Float = 0.0
        var targetState: Float = 1.0
        var targetOpacity: Float = 0.94

        func configure(device: MTLDevice?) {
            guard let device else { return }
            commandQueue = device.makeCommandQueue()
            do {
                let library = try device.makeLibrary(source: daisyPhase3RestoredMetalSource, options: nil)
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = library.makeFunction(name: "daisyRestoredVertex")
                desc.fragmentFunction = library.makeFunction(name: "daisyRestoredFragment")
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                pipelineState = try device.makeRenderPipelineState(descriptor: desc)
            } catch {
                NSLog("Daisy Restored Flower Metal compile error: \(error)")
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let drawable = view.currentDrawable,
                  let renderPass = view.currentRenderPassDescriptor,
                  let commandQueue,
                  let pipelineState else { return }

            smoothedAudio += (targetAudioLevel - smoothedAudio) * 0.22
            smoothedState += (targetState - smoothedState) * 0.10
            smoothedOpacity += (targetOpacity - smoothedOpacity) * 0.15

            var uniforms = DaisyFlowerUniforms(
                time: Float(CACurrentMediaTime() - startTime),
                audioLevel: smoothedAudio,
                stateIndex: smoothedState,
                logoOpacity: smoothedOpacity,
                resolution: SIMD2<Float>(
                    Float(max(view.drawableSize.width, 1)),
                    Float(max(view.drawableSize.height, 1))
                )
            )

            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: renderPass) else { return }
            enc.setRenderPipelineState(pipelineState)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<DaisyFlowerUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}
