// PaperLift.swift
//
// Takes the paper out of a picture of a page as it is shown (its
// thumbnail), leaving very nearly what an export of the marks alone has,
// over white, without opening the page's canvas. Only the signatures'
// preview uses it: the PDF is made from the canvas itself.
//
// Ink and pencil darken the paper, so dividing by its colour takes it
// away. Marks lighter than the paper (on dark stock) cover it, by how much
// has to be guessed: all the way where they are colourful, and by their
// lightness where they are grey or white. What lies between the paper's
// colour and its printed pattern's is bare paper.

import Foundation

struct PaperLift {
    enum Pattern { case none, lines, dots }

    /// sRGB, 0 to 1.
    private let paper: SIMD3<Float>
    /// From the paper's colour to its pattern's, and that squared.
    private let rule: SIMD3<Float>?
    private let ruleSquared: Float
    /// How far from bare paper a colour starts to count as a mark, and
    /// where it counts for all it is. Ruled lines are blue, and a JPEG
    /// spreads that about, so there it takes more.
    private let near: Float, far: Float

    /// `paper`: the stock's colour, sRGB (CarnetCore's paperWhite).
    init(paper: SIMD3<Float>, pattern: Pattern, dark: Bool) {
        self.paper = paper
        // CarnetCore's paperAlbedo.
        let printed: SIMD3<Float>?
        switch pattern {
        case .none: printed = nil
        case .lines: printed = dark ? SIMD3(0.24, 0.33, 0.42) : SIMD3(0.56, 0.74, 0.88)
        case .dots: printed = dark ? SIMD3(0.36, 0.38, 0.41) : SIMD3(0.62, 0.65, 0.70)
        }
        rule = printed.map { $0 - paper }
        ruleSquared = rule.map { max(($0 * $0).sum(), 1e-6) } ?? 1
        near = pattern == .lines ? 0.05 : 0.03
        far = pattern == .lines ? 0.12 : 0.07
    }

    /// In place, `count` pixels of 4 bytes each: sRGB, red first; the
    /// fourth byte is left alone. Returns what the bare paper there was
    /// looks like on the whole, sRGB from 0 to 1 (nil: there was none).
    @discardableResult
    func lift(_ pixels: UnsafeMutablePointer<UInt8>, count: Int) -> SIMD3<Float>? {
        var sum = SIMD3<Double>(repeating: 0)
        var found = 0
        let linear = (0...255).map { Self.linear(Float($0) / 255) }
        let p = SIMD3(Self.linear(paper.x), Self.linear(paper.y), Self.linear(paper.z))
        let one = SIMD3<Float>(repeating: 1)
        for i in 0..<count {
            let px = pixels + i * 4
            let shown = SIMD3(Float(px[0]), Float(px[1]), Float(px[2])) / 255
            var bare = paper
            if let r = rule { bare += r * min(max(((shown - paper) * r).sum() / ruleSquared, 0), 0.8) }
            let off = shown - bare
            let mark = Self.smooth(near, far, max(off.max(), -off.min()))
            guard mark > 0 else {
                sum += SIMD3(Double(px[0]), Double(px[1]), Double(px[2]))
                found += 1
                px[0] = 255; px[1] = 255; px[2] = 255
                continue
            }
            let t = SIMD3(linear[Int(px[0])], linear[Int(px[1])], linear[Int(px[2])])
            let through = (t / p).clamped(lowerBound: SIMD3(repeating: 0), upperBound: one)
            var cover = min(max(((t - p) / (one - p)).max(), 0), 1)
            let most = t.max()
            cover += (1 - cover) * (most - t.min()) / max(most, 1e-4) * Self.smooth(0, 0.1, cover)
            let alone = t + through * (one - p) * (1 - cover)
            for c in 0..<3 {
                let v = 1 + (Self.encoded(alone[c]) - 1) * mark
                px[c] = UInt8(min(max(v, 0), 1) * 255 + 0.5)
            }
        }
        return found > 0 ? SIMD3<Float>(sum / Double(found * 255)) : nil
    }

    private static func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private static func linear(_ c: Float) -> Float {
        c <= 0.04045 ? c / 12.92 : Float(pow(Double((c + 0.055) / 1.055), 2.4))
    }

    private static func encoded(_ c: Float) -> Float {
        let c = min(max(c, 0), 1)
        return c <= 0.0031308 ? c * 12.92 : 1.055 * Float(pow(Double(c), 1 / 2.4)) - 0.055
    }
}
