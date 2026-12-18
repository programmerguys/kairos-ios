#!/usr/bin/env swift
// Generates the Kairos UI v2 App Icon set (1024x1024 PNGs, square, no pre-rounded corners).
// Aesthetic: warm alabaster ceramic paper ground (#F4F4F6 -> #E8E8EC), a crisp porcelain-white
// optical cradle with diffused gallery shadow, a restrained charcoal-ink lens (#1B1B1B),
// and a single precision #FF5A1F vermilion aperture core.
//
// Usage:
//   swift Scripts/make-app-icon-v2.swift App/Resources/Assets.xcassets/AppIcon.appiconset

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let S: CGFloat = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgba(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(
        colorSpace: space,
        components: [
            CGFloat((hex >> 16) & 0xFF) / 255.0,
            CGFloat((hex >> 8) & 0xFF) / 255.0,
            CGFloat(hex & 0xFF) / 255.0,
            a
        ]
    )!
}

enum Variant { case light, dark, tinted }

func render(_ variant: Variant) -> CGImage {
    let ctx = CGContext(
        data: nil,
        width: Int(S),
        height: Int(S),
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: (variant == .dark ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
    )!

    // Flip origin to top-left for natural visual layout.
    ctx.translateBy(x: 0, y: S)
    ctx.scaleBy(x: 1, y: -1)

    let c = CGPoint(x: S * 0.5, y: S * 0.5)
    let cradleR = S * 0.355
    let lensR = S * 0.255

    func radial(
        _ stops: [(CGColor, CGFloat)],
        at p: CGPoint,
        r: CGFloat,
        from p0: CGPoint? = nil,
        r0: CGFloat = 0
    ) {
        let g = CGGradient(colorsSpace: space, colors: stops.map(\.0) as CFArray, locations: stops.map(\.1))!
        ctx.drawRadialGradient(
            g,
            startCenter: p0 ?? p,
            startRadius: r0,
            endCenter: p,
            endRadius: r,
            options: [.drawsAfterEndLocation]
        )
    }

    // 1) Ceramic Paper Ground
    if variant == .light {
        let bg = CGGradient(
            colorsSpace: space,
            colors: [rgba(0xF6F6F8), rgba(0xEFEFF2), rgba(0xE6E6EA)] as CFArray,
            locations: [0.0, 0.55, 1.0]
        )!
        ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: 0), end: CGPoint(x: S, y: S), options: [])

        // Ultra-subtle warm light wash from upper-left
        radial(
            [(rgba(0xFFFFFF, 0.72), 0.0), (rgba(0xFFFFFF, 0.0), 1.0)],
            at: CGPoint(x: S * 0.25, y: S * 0.18),
            r: S * 0.75
        )
    } else if variant == .tinted {
        ctx.setFillColor(rgba(0x0B0B0D))
        ctx.fill(CGRect(x: 0, y: 0, width: S, height: S))
    }

    // 2) Soft Diffused Gallery Shadow under the Porcelain Cradle
    if variant == .light {
        radial(
            [
                (rgba(0x000000, 0.12), 0.52),
                (rgba(0x000000, 0.05), 0.78),
                (rgba(0x000000, 0.0), 1.0)
            ],
            at: CGPoint(x: c.x, y: c.y + S * 0.036),
            r: cradleR * 1.24
        )
    }

    // 3) Porcelain-White / Matte-Obsidian Outer Cradle Ring
    let cradleRect = CGRect(x: c.x - cradleR, y: c.y - cradleR, width: cradleR * 2, height: cradleR * 2)
    ctx.saveGState()
    ctx.addEllipse(in: cradleRect)
    ctx.clip()
    if variant == .light {
        let cradleGrad = CGGradient(
            colorsSpace: space,
            colors: [rgba(0xFFFFFF), rgba(0xF7F7F9), rgba(0xEFEFF2)] as CFArray,
            locations: [0.0, 0.68, 1.0]
        )!
        ctx.drawLinearGradient(
            cradleGrad,
            start: CGPoint(x: c.x - cradleR, y: c.y - cradleR),
            end: CGPoint(x: c.x + cradleR, y: c.y + cradleR),
            options: []
        )
    } else {
        let cradleGrad = CGGradient(
            colorsSpace: space,
            colors: [rgba(0x28282D), rgba(0x18181B), rgba(0x121215)] as CFArray,
            locations: [0.0, 0.6, 1.0]
        )!
        ctx.drawLinearGradient(
            cradleGrad,
            start: CGPoint(x: c.x - cradleR, y: c.y - cradleR),
            end: CGPoint(x: c.x + cradleR, y: c.y + cradleR),
            options: []
        )
    }
    ctx.restoreGState()

    // Crisp 1pt-equivalent hairline border around cradle
    ctx.saveGState()
    ctx.setLineWidth(S * 0.0045)
    ctx.setStrokeColor(variant == .light ? rgba(0x000000, 0.08) : rgba(0xFFFFFF, 0.14))
    ctx.addEllipse(in: cradleRect.insetBy(dx: S * 0.0022, dy: S * 0.0022))
    ctx.strokePath()
    ctx.restoreGState()

    // Subtle recessed inner bevel shadow around the optical lens
    if variant == .light {
        radial(
            [
                (rgba(0x000000, 0.14), 0.72),
                (rgba(0x000000, 0.04), 0.90),
                (rgba(0x000000, 0.0), 1.0)
            ],
            at: CGPoint(x: c.x, y: c.y + S * 0.012),
            r: lensR * 1.15
        )
    }

    // 4) Restrained Charcoal-Ink Optical Lens (#1B1B1B -> #0D0E11)
    let lensRect = CGRect(x: c.x - lensR, y: c.y - lensR, width: lensR * 2, height: lensR * 2)
    ctx.saveGState()
    ctx.addEllipse(in: lensRect)
    ctx.clip()

    radial(
        [
            (rgba(0x2E3038), 0.0),
            (rgba(0x1B1B1F), 0.48),
            (rgba(0x0E0E11), 1.0)
        ],
        at: c,
        r: lensR,
        from: CGPoint(x: c.x - lensR * 0.28, y: c.y - lensR * 0.32)
    )

    // Precision #FF5A1F Vermilion Core Glow & Aperture
    let coreCenter = CGPoint(x: c.x, y: c.y + lensR * 0.06)
    radial(
        [
            (rgba(0xFF5A1F, 0.34), 0.0),
            (rgba(0xFF5A1F, 0.12), 0.55),
            (rgba(0xFF5A1F, 0.0), 1.0)
        ],
        at: coreCenter,
        r: lensR * 0.85
    )

    // Sculpted Vermilion Core Bead
    let beadR = lensR * 0.32
    radial(
        [
            (rgba(0xFFF3EB), 0.0),
            (rgba(0xFF9A6B), 0.22),
            (rgba(0xFF5A1F), 0.56),
            (rgba(0xD94210, 0.85), 0.88),
            (rgba(0xB8320A, 0.0), 1.0)
        ],
        at: coreCenter,
        r: beadR,
        from: CGPoint(x: coreCenter.x - beadR * 0.22, y: coreCenter.y - beadR * 0.24)
    )

    // Soft Upper-Left Optical Glass Reflection
    ctx.saveGState()
    ctx.addEllipse(
        in: CGRect(
            x: c.x - lensR * 0.78,
            y: c.y - lensR * 0.88,
            width: lensR * 1.20,
            height: lensR * 0.72
        )
    )
    ctx.clip()
    let sheen = CGGradient(
        colorsSpace: space,
        colors: [rgba(0xFFFFFF, 0.24), rgba(0xFFFFFF, 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        sheen,
        start: CGPoint(x: c.x - lensR * 0.45, y: c.y - lensR * 0.88),
        end: CGPoint(x: c.x - lensR * 0.08, y: c.y - lensR * 0.18),
        options: []
    )
    ctx.restoreGState()
    ctx.restoreGState()

    // Fine Specular Rim on the Optical Lens
    ctx.saveGState()
    ctx.setLineWidth(S * 0.005)
    ctx.addEllipse(in: lensRect.insetBy(dx: S * 0.0025, dy: S * 0.0025))
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rim = CGGradient(
        colorsSpace: space,
        colors: [rgba(0xFFFFFF, 0.48), rgba(0xFFFFFF, 0.08), rgba(0xFF713E, 0.36)] as CFArray,
        locations: [0.0, 0.55, 1.0]
    )!
    ctx.drawLinearGradient(
        rim,
        start: CGPoint(x: c.x - lensR, y: c.y - lensR),
        end: CGPoint(x: c.x + lensR, y: c.y + lensR),
        options: []
    )
    ctx.restoreGState()

    let image = ctx.makeImage()!
    guard variant == .tinted else { return image }

    // Tinted: luminance-only grayscale on black
    let gray = CGContext(
        data: nil,
        width: Int(S),
        height: Int(S),
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    )!
    gray.setFillColor(gray: 0, alpha: 1)
    gray.fill(CGRect(x: 0, y: 0, width: S, height: S))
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
print("Generated Kairos UI v2 1024x1024 AppIcon set in \(out.path)")
