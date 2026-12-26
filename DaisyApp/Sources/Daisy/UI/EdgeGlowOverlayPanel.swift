import AppKit
import Metal
import MetalKit
import SwiftUI

struct EdgeGlowUniforms {
    var time: Float
    var intensity: Float
    var audioLevel: Float
    var stateIndex: Float // 1=Standby(Silver), 2=Listening(Navy), 3=Thinking(MoltenGold), 4=Speaking(RoseGold)
    var resolution: SIMD2<Float>
}

private let edgeGlowMetalSource = """
#include <metal_stdlib>
using namespace metal;

struct EdgeGlowUniforms {
    float time;
    float intensity;
    float audioLevel;
    float stateIndex;
    float2 resolution;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut edgeVertex(uint vertexID [[vertex_id]]) {
    float2 positions[6] = {
        float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
        float2(-1.0,  1.0), float2( 1.0, -1.0), float2( 1.0,  1.0)
    };
    VertexOut out;
    out.position = float4(positions[vertexID], 0.0, 1.0);
    out.uv = positions[vertexID] * 0.5 + 0.5;
    return out;
}

fragment float4 edgeFragment(VertexOut in [[stage_in]],
                             constant EdgeGlowUniforms &u [[buffer(0)]]) {
    if (u.intensity <= 0.002) {
        return float4(0.0);
    }

    float2 uv = in.uv;
    float dx = min(uv.x, 1.0 - uv.x);
    float dy = min(uv.y, 1.0 - uv.y);

    float aspect = u.resolution.x / max(u.resolution.y, 1.0);
    float edgeDist = min(dx * aspect, dy);

    float angle = atan2(uv.y - 0.5, uv.x - 0.5);
    float wave = 0.5 + 0.5 * sin(angle * 3.0 - u.time * 1.45) * cos(angle * 2.0 + u.time * 0.90);
    float breath = 0.88 + 0.12 * sin(u.time * 2.0);

    float wStandby = clamp(1.0 - abs(u.stateIndex - 1.0), 0.0, 1.0);
    float wListen  = clamp(1.0 - abs(u.stateIndex - 2.0), 0.0, 1.0);
    float wThink   = clamp(1.0 - abs(u.stateIndex - 3.0), 0.0, 1.0);
    float wSpeak   = clamp(1.0 - abs(u.stateIndex - 4.0), 0.0, 1.0);
    float wSum = max(wStandby + wListen + wThink + wSpeak, 0.001);
    wStandby /= wSum; wListen /= wSum; wThink /= wSum; wSpeak /= wSum;

    float audioBoost = 1.0 + clamp(u.audioLevel, 0.0, 1.0) * 0.55 * (wListen + wSpeak);
    float falloff = exp(-edgeDist * mix(27.0, 14.5, clamp(u.audioLevel * 0.65 + 0.20, 0.0, 1.0)));
    float innerRim = exp(-edgeDist * 105.0) * 0.72;

    // 1. Standby: Pure Crisp White / Moonlight Silver
    float3 silvDeep = float3(0.54, 0.58, 0.66);
    float3 silvMid  = float3(0.82, 0.85, 0.90);
    float3 silvSpec = float3(0.96, 0.98, 1.00);

    // 2. Listening: Deep Midnight Blue / Sapphire
    float3 navyDeep = float3(0.05, 0.14, 0.36);
    float3 navyMid  = float3(0.16, 0.40, 0.88);
    float3 navySpec = float3(0.52, 0.76, 1.00);

    // 3. Thinking: Elegant Rose Pink / Soft Blush (#E87A90, #F4A2B8)
    float3 pinkDeep = float3(0.54, 0.22, 0.32);
    float3 pinkMid  = float3(0.91, 0.48, 0.56);
    float3 pinkSpec = float3(0.97, 0.70, 0.78);

    // 4. Speaking: Signature Molten Gold / Solar Amber (#FFB347, #F59E0B)
    float3 goldDeep = float3(0.76, 0.44, 0.04);
    float3 goldMid  = float3(0.96, 0.62, 0.06);
    float3 goldSpec = float3(1.00, 0.80, 0.36);

    float3 deepCol   = silvDeep * wStandby + navyDeep * wListen + pinkDeep * wThink + goldDeep * wSpeak;
    float3 brightCol = silvMid  * wStandby + navyMid  * wListen + pinkMid  * wThink + goldMid  * wSpeak;
    float3 specCol   = silvSpec * wStandby + navySpec * wListen + pinkSpec * wThink + goldSpec * wSpeak;

    float3 col = mix(deepCol, brightCol, clamp(wave * 0.72 + 0.22, 0.0, 1.0));
    col = mix(col, specCol, innerRim * 0.55);

    // Prominent, vivid yet classy edge glow across all 4 states
    float stateScale = mix(0.76, 1.0, clamp(wListen + wThink + wSpeak, 0.0, 1.0));
    float alpha = clamp((falloff * (0.58 + 0.24 * wave) + innerRim) * u.intensity * stateScale * audioBoost * breath, 0.0, 0.86);
    return float4(col * alpha, alpha);
}
"""

private final class TransparentEdgeMTKView: MTKView {
    override var isOpaque: Bool { false }
}

struct EdgeGlowMetalView: NSViewRepresentable {
    var phase: AssistantPhase
    var audioLevel: Float
    var intensity: Double

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let view = TransparentEdgeMTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.delegate = context.coordinator
        view.preferredFramesPerSecond = 60
        view.framebufferOnly = true
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.layer?.backgroundColor = NSColor.clear.cgColor
        context.coordinator.configure(device: view.device)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        let active = phase != .idle && intensity > 0.01
        context.coordinator.targetIntensity = active ? Float(intensity) : 0.0
        context.coordinator.targetAudio = audioLevel
        context.coordinator.targetState = phase.shaderIndex
        nsView.enableSetNeedsDisplay = false
        nsView.isPaused = !active && context.coordinator.smoothedIntensity < 0.005
        if active {
            nsView.needsDisplay = true
        }
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?
        private var startTime = CFAbsoluteTimeGetCurrent()
        var smoothedIntensity: Float = 0.0
        private var smoothedAudio: Float = 0.0
        private var smoothedState: Float = 1.0

        var targetIntensity: Float = 0.0
        var targetAudio: Float = 0.0
        var targetState: Float = 1.0

        func configure(device: MTLDevice?) {
            guard let device else { return }
            commandQueue = device.makeCommandQueue()
            do {
                let lib = try device.makeLibrary(source: edgeGlowMetalSource, options: nil)
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = lib.makeFunction(name: "edgeVertex")
                desc.fragmentFunction = lib.makeFunction(name: "edgeFragment")
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                pipelineState = try device.makeRenderPipelineState(descriptor: desc)
            } catch {
                NSLog("Daisy EdgeGlow shader error: \(error)")
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let drawable = view.currentDrawable,
                  let pass = view.currentRenderPassDescriptor,
                  let commandQueue,
                  let pipelineState else { return }

            smoothedIntensity += (targetIntensity - smoothedIntensity) * 0.11
            smoothedAudio += (targetAudio - smoothedAudio) * 0.18
            smoothedState += (targetState - smoothedState) * 0.10

            if targetIntensity == 0 && smoothedIntensity < 0.004 {
                smoothedIntensity = 0
                view.isPaused = true
            }

            var uniforms = EdgeGlowUniforms(
                time: Float(CFAbsoluteTimeGetCurrent() - startTime),
                intensity: smoothedIntensity,
                audioLevel: smoothedAudio,
                stateIndex: smoothedState,
                resolution: SIMD2<Float>(
                    Float(max(view.drawableSize.width, 1)),
                    Float(max(view.drawableSize.height, 1))
                )
            )

            guard let cmd = commandQueue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
            enc.setRenderPipelineState(pipelineState)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<EdgeGlowUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }
}
