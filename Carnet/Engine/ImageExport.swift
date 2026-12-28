// ImageExport.swift
//
// Encodes a composited canvas read back from the GPU. JPEG keeps the paper.
// The transparent PNG comes from a composite on flat white whose alpha says
// how much paint and pencil hide the paper; transparent glazes (ink) are
// recovered from their colour against white.

import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

enum ImageExport {

    /// In place, RGBA8 (sRGB) rendered over white, alpha = paper hidden ->
    /// premultiplied RGBA that looks the same over white. The alpha is the
    /// least that reproduces the colour (1 - darkest channel), raised to
    /// the covered share so that white paint stays opaque.
    static func whiteToAlpha(_ px: UnsafeMutablePointer<UInt8>, count: Int) {
        for i in 0..<count {
            let o = i * 4
            let r = Int(px[o]), g = Int(px[o + 1]), b = Int(px[o + 2])
            let a = max(Int(px[o + 3]), 255 - min(r, min(g, b)))
            let lift = 255 - a
            px[o] = UInt8(max(r - lift, 0))
            px[o + 1] = UInt8(max(g - lift, 0))
            px[o + 2] = UInt8(max(b - lift, 0))
            px[o + 3] = UInt8(a)
        }
    }

    /// PNG (transparent) or JPEG data, or nil where ImageIO is unavailable.
    static func encode(_ bytes: UnsafeMutableRawPointer, width: Int, height: Int, transparent: Bool) -> Data? {
        let px = bytes.assumingMemoryBound(to: UInt8.self)
        if transparent { whiteToAlpha(px, count: width * height) }
        #if canImport(ImageIO)
        return image(bytes, width: width, height: height, alpha: transparent ? .premultipliedLast : .noneSkipLast)
            .flatMap { encode($0, quality: transparent ? nil : 0.92) }
        #else
        return nil
        #endif
    }

    /// An open spread's two pages, left and right, as JPEGs to print (the
    /// alpha ignored): the canvas's own pixels, cut at the fold.
    static func encodeHalves(_ bytes: UnsafeMutableRawPointer, width: Int, height: Int) -> (left: Data, right: Data)? {
        #if canImport(ImageIO)
        let fold = width / 2
        guard fold > 0, let spread = image(bytes, width: width, height: height, alpha: .noneSkipLast),
              let left = spread.cropping(to: CGRect(x: 0, y: 0, width: fold, height: height)).flatMap({ encode($0, quality: 0.95) }),
              let right = spread.cropping(to: CGRect(x: fold, y: 0, width: width - fold, height: height))
                .flatMap({ encode($0, quality: 0.95) }) else { return nil }
        return (left, right)
        #else
        return nil
        #endif
    }

    /// The same whole: bare paper, for under the pages and past them.
    static func encodeWhole(_ bytes: UnsafeMutableRawPointer, width: Int, height: Int) -> Data? {
        #if canImport(ImageIO)
        return image(bytes, width: width, height: height, alpha: .noneSkipLast).flatMap { encode($0, quality: 0.95) }
        #else
        return nil
        #endif
    }

    /// The colours of these pictures, for a file that carries them (nil:
    /// not known here).
    static var profile: Data? {
        #if canImport(ImageIO)
        return CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData() as Data?
        #else
        return nil
        #endif
    }

    #if canImport(ImageIO)
    private static func image(_ bytes: UnsafeMutableRawPointer, width: Int, height: Int, alpha: CGImageAlphaInfo) -> CGImage? {
        let rowBytes = width * 4
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes: bytes, count: rowBytes * height) as CFData) else {
            return nil
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: rowBytes, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }

    /// JPEG at `quality`, or PNG when nil.
    private static func encode(_ image: CGImage, quality: Double?) -> Data? {
        let out = NSMutableData()
        let type = (quality == nil ? UTType.png : UTType.jpeg).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, type, 1, nil) else { return nil }
        let options: [CFString: Any] = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] } ?? [:]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
    #endif
}
