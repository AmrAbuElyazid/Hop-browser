// Grain pattern and favicon contrast thresholds adapted in part from Search
// (https://github.com/driceroland/Search), Design.swift (Grain, IconBackdrop).
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import SwiftUI

/// Subtle deterministic monochrome film grain layered above the window's
/// translucent tint and floating sidebar card (never over web pages).
struct Grain: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Image(nsImage: Self.tile)
            .resizable(resizingMode: .tile)
            .opacity(scheme == .dark ? 0.04 : 0.035)
            .allowsHitTesting(false)
    }

    private static let tile: NSImage = makeTile()

    private static func makeTile() -> NSImage {
        let size = 128
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        var state: UInt32 = 0x9E37_79B9
        for i in 0..<(size * size) {
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            // Map to [-1, 1]; positive pixels are premultiplied white, negative premultiplied black.
            let signed = (Double(state) / Double(UInt32.max)) * 2.0 - 1.0
            let alpha = UInt8(min(255, max(0, Int((abs(signed) * 255.0).rounded()))))
            let base = i * 4
            if signed >= 0 {
                pixels[base] = alpha
                pixels[base + 1] = alpha
                pixels[base + 2] = alpha
                pixels[base + 3] = alpha
            } else {
                pixels[base] = 0
                pixels[base + 1] = 0
                pixels[base + 2] = 0
                pixels[base + 3] = alpha
            }
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let image: NSImage = pixels.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(data: ptr, width: size, height: size, bitsPerComponent: 8,
                                      bytesPerRow: size * 4, space: colorSpace, bitmapInfo: bitmapInfo.rawValue),
                  let cg = ctx.makeImage() else {
                return NSImage(size: NSSize(width: size, height: size))
            }
            // Render the 128px bitmap at 64pt so 2x Retina displays get crisp 1:1 physical grain pixels.
            return NSImage(cgImage: cg, size: NSSize(width: size / 2, height: size / 2))
        }
        return image
    }
}

/// Measures a favicon's luminance and coverage to decide whether it would
/// vanish against the current sidebar appearance (e.g. black GitHub/X/Notion
/// glyphs in dark mode) and should sit on a quiet contrast plate.
enum IconContrast {
    enum Kind: Equatable {
        case light
        case dark
    }

    struct Shade: Equatable {
        let mean: Double
        let lightShare: Double
        let darkShare: Double
        let cover: Double
    }

    static let lightGround = 0.86
    static let darkGround = 0.035
    static let threshold = 1.9
    static let readable = 0.03
    static let ownGround = 0.8

    private final class Box: NSObject {
        let shade: Shade?
        init(_ shade: Shade?) { self.shade = shade }
    }

    private static let cache = NSMapTable<NSImage, Box>.weakToStrongObjects()

    /// WCAG 2.1 relative luminance for sRGB channels in [0, 1].
    static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        func linear(_ channel: Double) -> Double {
            let c = min(max(channel, 0), 1)
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// WCAG contrast ratio in [1, 21].
    static func contrast(_ a: Double, _ b: Double) -> Double {
        (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    static func plate(for shade: Shade, dark: Bool, template: Bool) -> Kind? {
        guard !template, shade.cover > 0, shade.cover < ownGround else { return nil }
        let ground = dark ? darkGround : lightGround
        guard contrast(shade.mean, ground) < threshold else { return nil }
        if dark {
            guard shade.lightShare < readable else { return nil }
            return .light
        } else {
            guard shade.darkShare < readable else { return nil }
            return .dark
        }
    }

    static func plate(for image: NSImage, dark: Bool) -> Kind? {
        guard !image.isTemplate, let shade = measure(image) else { return nil }
        return plate(for: shade, dark: dark, template: false)
    }

    /// Samples `image` once into a 16×16 RGBA bitmap and caches the summary
    /// weakly by `NSImage` identity.
    static func measure(_ image: NSImage) -> Shade? {
        if let hit = cache.object(forKey: image) { return hit.shade }
        let computed = computeShade(image)
        cache.setObject(Box(computed), forKey: image)
        return computed
    }

    private static func computeShade(_ image: NSImage) -> Shade? {
        let side = 16
        let total = side * side
        var bytes = [UInt8](repeating: 0, count: total * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let drew: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(data: ptr, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: colorSpace, bitmapInfo: bitmapInfo.rawValue) else {
                return false
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            image.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        guard drew else { return nil }

        var alphaSum = 0.0
        var lumSum = 0.0
        var lightAlpha = 0.0
        var darkAlpha = 0.0
        var opaqueCount = 0

        for i in 0..<total {
            let base = i * 4
            let aByte = bytes[base + 3]
            guard aByte >= 26 else { continue } // ignore <10% alpha fringes
            opaqueCount += 1
            let a = Double(aByte)
            let alpha = a / 255.0
            let r = min(1.0, Double(bytes[base]) / a)
            let g = min(1.0, Double(bytes[base + 1]) / a)
            let b = min(1.0, Double(bytes[base + 2]) / a)
            let lum = luminance(r, g, b)
            alphaSum += alpha
            lumSum += lum * alpha
            if contrast(lum, darkGround) >= threshold { lightAlpha += alpha }
            if contrast(lum, lightGround) >= threshold { darkAlpha += alpha }
        }
        guard alphaSum > 0 else { return nil }
        return Shade(
            mean: lumSum / alphaSum,
            lightShare: lightAlpha / alphaSum,
            darkShare: darkAlpha / alphaSum,
            cover: Double(opaqueCount) / Double(total)
        )
    }
}
