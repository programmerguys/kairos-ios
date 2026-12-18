#!/usr/bin/env swift
// Generates the original Kairos app icon (1024×1024, square, no rounded corners) with CoreGraphics.
// Obsidian #0A0B0E ground, a liquid-glass lens, an ember #FF5A1F core and ice-white rim highlights.
//
//   swift Scripts/make-app-icon.swift App/Resources/Assets.xcassets/AppIcon.appiconset
//
// Writes AppIcon-Light.png (default), AppIcon-Dark.png (transparent ground, as iOS dark icons expect)
// and AppIcon-Tinted.png (grayscale luminance on black, for the tinted appearance).

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let S: CGFloat = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgba(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, a])!
}

enum Variant { case light, dark, tinted }

func render(_ variant: Variant) -> CGImage {
    let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: (variant == .dark ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
    // CoreGraphics origin is bottom-left; flip so "top" reads naturally.
    ctx.translateBy(x: 0, y: S); ctx.scaleBy(x: 1, y: -1)
    let c = CGPoint(x: S / 2, y: S / 2)
    let R = S * 0.33

    func radial(_ stops: [(CGColor, CGFloat)], at p: CGPoint, r: CGFloat, from p0: CGPoint? = nil, r0: CGFloat = 0) {
        let g = CGGradient(colorsSpace: space, colors: stops.map(\.0) as CFArray, locations: stops.map(\.1))!
        ctx.drawRadialGradient(g, startCenter: p0 ?? p, startRadius: r0, endCenter: p, endRadius: r,
                               options: [.drawsAfterEndLocation])
    }

    // Ground.
    if variant != .dark {
        ctx.setFillColor(rgba(0x0A0B0E)); ctx.fill(CGRect(x: 0, y: 0, width: S, height: S))
        // A whisper of ember light pooling under the orb.
        radial([(rgba(0xFF5A1F, 0.05), 0), (rgba(0xFF5A1F, 0), 1)], at: CGPoint(x: c.x, y: c.y + R * 1.05), r: S * 0.42)
    }

    // Soft ember bloom behind the lens.
    radial([(rgba(0xFF5A1F, 0.22), 0.55), (rgba(0xFF5A1F, 0.06), 0.8), (rgba(0xFF5A1F, 0), 1)], at: c, r: R * 1.32)

    // Glass body, clipped to the lens.
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: c.x - R, y: c.y - R, width: 2 * R, height: 2 * R)); ctx.clip()
    radial([(rgba(0x30343D), 0), (rgba(0x181A20), 0.5), (rgba(0x0C0D10), 1)],
           at: c, r: R, from: CGPoint(x: c.x - R * 0.3, y: c.y - R * 0.35))
    // Ember core, refracted larger toward the bottom like light through a thick lens.
    radial([(rgba(0xFFF1E6), 0), (rgba(0xFFB07F), 0.14), (rgba(0xFF5A1F), 0.4), (rgba(0xB8370C, 0.5), 0.7), (rgba(0xB8370C, 0), 1)],
           at: CGPoint(x: c.x + R * 0.04, y: c.y + R * 0.16), r: R * 0.5, from: CGPoint(x: c.x - R * 0.02, y: c.y + R * 0.1))
    // Internal caustic: an ember crescent hugging the lower rim.
    // Refracted ember light pooling in the bottom of the sphere.
    radial([(rgba(0xFF7D4D, 0.42), 0), (rgba(0xFF5A1F, 0.16), 0.55), (rgba(0xFF5A1F, 0), 1)],
           at: CGPoint(x: c.x, y: c.y + R * 1.05), r: R * 0.95)
    // Large soft reflection across the upper left.
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: c.x - R * 0.82, y: c.y - R * 0.9, width: R * 1.25, height: R * 0.78)); ctx.clip()
    let sheen = CGGradient(colorsSpace: space, colors: [rgba(0xEEF4FF, 0.30), rgba(0xEEF4FF, 0.0)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: c.x - R * 0.5, y: c.y - R * 0.9), end: CGPoint(x: c.x - R * 0.1, y: c.y - R * 0.15), options: [])
    ctx.restoreGState()
    ctx.restoreGState()

    // Ice-white rim: bright at the top left, fading around the lens.
    ctx.saveGState()
    ctx.setLineWidth(S * 0.010)
    ctx.addEllipse(in: CGRect(x: c.x - R, y: c.y - R, width: 2 * R, height: 2 * R).insetBy(dx: S * 0.005, dy: S * 0.005))
    ctx.replacePathWithStrokedPath(); ctx.clip()
    let rim = CGGradient(colorsSpace: space, colors: [rgba(0xEEF4FF, 0.95), rgba(0xEEF4FF, 0.18), rgba(0xFF7D4D, 0.55)] as CFArray,
                         locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(rim, start: CGPoint(x: c.x - R, y: c.y - R), end: CGPoint(x: c.x + R, y: c.y + R), options: [])
    ctx.restoreGState()

    // Specular glint.
    radial([(rgba(0xFFFFFF, 0.95), 0), (rgba(0xEEF4FF, 0.35), 0.4), (rgba(0xEEF4FF, 0), 1)],
           at: CGPoint(x: c.x - R * 0.42, y: c.y - R * 0.5), r: R * 0.16)

    let image = ctx.makeImage()!
    guard variant == .tinted else { return image }
    // Tinted: luminance only, on black; iOS applies the user's tint.
    let gray = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    gray.setFillColor(gray: 0, alpha: 1); gray.fill(CGRect(x: 0, y: 0, width: S, height: S))
    gray.draw(image, in: CGRect(x: 0, y: 0, width: S, height: S))
    return gray.makeImage()!
}

func write(_ image: CGImage, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "could not write \(url.path)")
}

let out = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? ".")
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
write(render(.light), to: out.appendingPathComponent("AppIcon-Light.png"))
write(render(.dark), to: out.appendingPathComponent("AppIcon-Dark.png"))
write(render(.tinted), to: out.appendingPathComponent("AppIcon-Tinted.png"))
print("wrote 3 icons to \(out.path)")
