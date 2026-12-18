// Derived from cell-use / skydive-ios (Examples/CellUseDemo/SkydiveBloom.swift @ ce85dbd4), Apache-2.0.
// Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.
// Modified for Kairos (2026-12-18): renders `KairosOrbGlass` from a procedural texture instead of the
// SkydiveHero artwork, falls back to a pure SwiftUI orb, and uses the Kairos shadow tint.

import MetalKit
import SwiftUI

struct KairosOrbBloom: View {
    let size: CGFloat
    let listening: Bool
    let visible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var fallback = false

    var body: some View {
        Group {
            if fallback {
                KairosOrbFallback(size:size)
            } else {
                GlassView(animated:visible && phase == .active && !reduceMotion,
                          listening:listening, fallback:$fallback)
                    .frame(width:size*1.13,height:size*1.13)
            }
        }
        .shadow(color:Color(red:1.0,green:0.353,blue:0.122).opacity(0.16),radius:15,y:12)
        .frame(width:size,height:size*1.2)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

private struct GlassView: UIViewRepresentable {
    let animated: Bool
    let listening: Bool
    @Binding var fallback: Bool

    func makeCoordinator() -> Driver { Driver() }

    func makeUIView(context:Context) -> MTKView {
        let view = MTKView(frame:.zero,device:MTLCreateSystemDefaultDevice())
        view.isOpaque = false
        view.backgroundColor = .clear
        view.clearColor = MTLClearColorMake(0,0,0,0)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.preferredFramesPerSecond = 30
        view.isPaused = true
        guard let device = view.device, let image = KairosOrbArt.make() else {
            Task { @MainActor in fallback = true }
            return view
        }
        view.sampleCount = device.supportsTextureSampleCount(4) ? 4 : 1
        let driver = context.coordinator
        view.delegate = driver
        driver.setup = Task {
            do {
                let glass = try await KairosOrbGlass.load(device:device,image:image,samples:view.sampleCount)
                guard !Task.isCancelled else { return }
                driver.glass = glass
                view.isPaused = !driver.animated
                view.draw()
            } catch {
                if !Task.isCancelled { fallback = true }
            }
        }
        return view
    }

    func updateUIView(_ view:MTKView,context:Context) {
        let driver = context.coordinator
        driver.animated = animated
        driver.listening = listening
        view.isPaused = !animated || driver.glass == nil
        if view.isPaused && driver.glass != nil { view.setNeedsDisplay() }
    }

    static func dismantleUIView(_ view:MTKView, coordinator:Driver) {
        view.isPaused = true
        view.delegate = nil
        coordinator.setup?.cancel()
        coordinator.glass = nil
    }

    @MainActor final class Driver: NSObject, MTKViewDelegate {
        var animated = false
        var listening = false
        var glass: KairosOrbGlass?
        var setup: Task<Void,Never>?
        private var last: CFTimeInterval?
        private var time: Float = 0
        private var strength: Float = 0

        func mtkView(_ view:MTKView, drawableSizeWillChange size:CGSize) {
            if view.isPaused && glass != nil { view.draw() }
        }

        func draw(in view:MTKView) {
            guard let glass, let pass = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable, let buffer = glass.queue.makeCommandBuffer(),
                  let encoder = buffer.makeRenderCommandEncoder(descriptor:pass) else { return }
            let now = CACurrentMediaTime()
            let dt = Float(min(0.05,now-(last ?? now)))
            last = now
            if animated {
                strength += ((listening ? 1 : 0) - strength)*dt*4
                time += dt*(1+strength*0.32)
            }
            glass.draw(encoder,time:time,listening:strength)
            buffer.present(drawable)
            buffer.commit()
        }
    }
}

/// Non-Metal fallback (no GPU, or the shader failed to compile): the same lens + ember core in SwiftUI.
struct KairosOrbFallback: View {
    let size: CGFloat
    var body: some View {
        ZStack {
            Circle().fill(RadialGradient(colors: [Color(red:0.12,green:0.13,blue:0.16), Color(red:0.04,green:0.043,blue:0.055)],
                                         center: UnitPoint(x:0.38,y:0.3), startRadius: 1, endRadius: size*0.55))
            Circle().fill(RadialGradient(colors: [Color(red:1,green:0.62,blue:0.36), Color(red:1,green:0.353,blue:0.122).opacity(0.85), .clear],
                                         center: .center, startRadius: 0, endRadius: size*0.24))
                .frame(width: size*0.5, height: size*0.5)
            Circle().strokeBorder(Color(red:0.93,green:0.96,blue:1).opacity(0.35), lineWidth: 1)
        }
        .frame(width: size, height: size)
    }
}
