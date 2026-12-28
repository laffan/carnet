// SignaturePDF.swift
//
// The PDF of a notebook's signatures: the pictures as the pages are
// rendered, then each printed sheet's front and back as SignatureLayout
// lays them out.

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

final class SignaturePDF {
    private let layout: SignatureLayout
    private let file: PDFFile
    private var pictures: [SignatureLayout.Picture: Int] = [:]

    private struct Paper {
        var object: Int
        var width: Int
        var height: Int
        var beyond: Int
    }
    /// By spread.
    private var papers: [Int: Paper] = [:]

    init(layout: SignatureLayout, url: URL, profile: Data?) throws {
        self.layout = layout
        file = try PDFFile(url: url, profile: profile)
    }

    /// A page's picture, a JPEG of any size: it fills the page.
    func add(_ jpeg: Data, for picture: SignatureLayout.Picture) throws {
        pictures[picture] = try file.addJPEG(jpeg)
    }

    /// The bare paper these spreads are on: a picture of a whole open
    /// spread and of `beyond` more pixels on every side.
    func add(_ jpeg: Data, paperOf spreads: [Int], beyond: Int) throws {
        guard let size = PDFFile.jpegSize(jpeg) else { throw PDFFile.Failure.notJPEG }
        let paper = Paper(object: try file.addJPEG(jpeg), width: size.width, height: size.height, beyond: beyond)
        for k in spreads { papers[k] = paper }
    }

    /// Lays out every sheet, front then back, and closes the file. A page
    /// with no picture is left bare.
    func finish() throws {
        for i in 0..<layout.sheetCount {
            for back in [false, true] {
                let side = layout.side(i, back: back)
                let shown = side.pages.flatMap { [pictures[$0.picture], paper(under: $0)?.object] }.compactMap { $0 }
                try file.addPage(size: layout.sheet, content: content(side), pictures: shown)
            }
        }
        try file.finish(title: layout.book.name, longEdge: layout.turnEdge == .long)
    }

    private func paper(under p: SignatureLayout.Placed) -> Paper? {
        layout.spread(under: p.picture).flatMap { papers[$0] }
    }

    private func content(_ side: SignatureLayout.Side) -> Data {
        let t = PDFFile.text
        var s = ""
        if side.shift != .zero { s += "1 0 0 1 \(t(side.shift.x)) \(t(side.shift.y)) cm\n" }
        if side.turned { s += "-1 0 0 -1 \(t(layout.sheet.width)) \(t(layout.sheet.height)) cm\n" }
        // The paper first, all of it, so none lies over a page. It carries
        // on from the page's own at the same scale. A left-hand page's goes
        // a little under the right's: two edges that only meet can show a
        // line between them.
        for p in side.pages {
            guard let paper = paper(under: p) else { continue }
            let left = p.page % 2 == 0
            let fold = (paper.width - 2 * paper.beyond) / 2
            let across = left ? fold : paper.width - 2 * paper.beyond - fold
            let sx = p.rect.width / CGFloat(max(across, 1))
            let sy = p.rect.height / CGFloat(max(paper.height - 2 * paper.beyond, 1))
            let x = p.rect.minX - CGFloat(paper.beyond + (left ? 0 : fold)) * sx
            let y = p.rect.minY - CGFloat(paper.beyond) * sy
            s += "q \(t(p.paper.minX)) \(t(p.paper.minY)) \(t(p.paper.width + (left ? 0.5 : 0))) \(t(p.paper.height)) re W n "
            s += "\(t(CGFloat(paper.width) * sx)) 0 0 \(t(CGFloat(paper.height) * sy)) \(t(x)) \(t(y)) cm /I\(paper.object) Do Q\n"
        }
        for p in side.pages {
            guard let n = pictures[p.picture] else { continue }
            s += "q \(t(p.rect.width)) 0 0 \(t(p.rect.height)) \(t(p.rect.minX)) \(t(p.rect.minY)) cm /I\(n) Do Q\n"
        }
        // White round the marks that lie on paper, which may be dark.
        if layout.bleed > 0 && !side.marks.isEmpty {
            s += "1 G 1.25 w [] 0 d\n"
            for m in side.marks { s += "\(t(m.from.x)) \(t(m.from.y)) m \(t(m.to.x)) \(t(m.to.y)) l S\n" }
        }
        // Black alone, so nothing is out of register: a quarter point for
        // a cut, dashed and grey for a fold.
        for m in side.marks {
            s += m.kind == .crop ? "0 G 0.25 w [] 0 d " : "0.45 G 0.25 w [2 1.5] 0 d "
            s += "\(t(m.from.x)) \(t(m.from.y)) m \(t(m.to.x)) \(t(m.to.y)) l S\n"
        }
        for l in side.labels where l.onPaper {
            let size = SignatureLayout.labelSize
            s += "1 g \(t(l.at.x - 1)) \(t(l.at.y - 0.3 * size)) \(t(PDFFile.width(l.text, size: size) + 2)) \(t(1.2 * size)) re f\n"
        }
        if !side.labels.isEmpty {
            s += "BT /F \(t(SignatureLayout.labelSize)) Tf 0.45 g\n"
            for l in side.labels { s += "1 0 0 1 \(t(l.at.x)) \(t(l.at.y)) Tm \(PDFFile.string(l.text)) Tj\n" }
            s += "ET\n"
        }
        return Data(s.utf8)
    }
}

// MARK: - Print Duplex Test Page

extension SignaturePDF {
    /// A sheet to find the duplex offset with, as printfold's: on the front
    /// a scale of millimetres either way from a cross in the middle, on the
    /// back the cross alone, and a cross near each corner of both. Printed
    /// and held to the light, the back's cross falls on the scale where the
    /// offset is to be set. The front is moved by the offset there is, so
    /// that a second sheet shows whether it is right.
    static func writeTestPage(_ layout: SignatureLayout, to url: URL) throws {
        let t = PDFFile.text
        let sheet = layout.sheet
        let middle = CGPoint(x: sheet.width / 2, y: sheet.height / 2)
        func line(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> String {
            "\(t(x0)) \(t(y0)) m \(t(x1)) \(t(y1)) l S\n"
        }
        func cross(_ x: CGFloat, _ y: CGFloat, _ arm: CGFloat) -> String { line(x - arm, y, x + arm, y) + line(x, y - arm, x, y + arm) }
        func words(_ s: String, _ size: CGFloat, middle x: CGFloat, y: CGFloat) -> String {
            "BT /F \(t(size)) Tf 1 0 0 1 \(t(x - PDFFile.width(s, size: size) / 2)) \(t(y)) Tm \(PDFFile.string(s)) Tj ET\n"
        }

        var crosses = "0 G 0 g 0.5 w\n" + cross(middle.x, middle.y, 7.5)
        for x in [36, sheet.width - 36] { for y in [36, sheet.height - 36] { crosses += cross(x, y, 20) } }

        let millimetre = CGFloat(SignatureOptions.millimetre)
        let most = 15, long: CGFloat = 10, short: CGFloat = 5
        var front = "1 0 0 1 \(t(CGFloat(layout.options.duplexOffsetX))) \(t(CGFloat(layout.options.duplexOffsetY))) cm\n" + crosses
        for mm in 1...most {
            let five = mm % 5 == 0
            let half = five ? long : short
            front += five ? "0 G\n" : "0.7 G\n"
            for d in [CGFloat(mm) * millimetre, -CGFloat(mm) * millimetre] {
                front += line(middle.x + d, middle.y - half, middle.x + d, middle.y + half)
                front += line(middle.x - half, middle.y + d, middle.x + half, middle.y + d)
            }
        }
        let end = CGFloat(most) * millimetre + long + 5
        let beside = end + PDFFile.width("+X", size: 10) / 2
        front += words("+X", 10, middle: middle.x + beside, y: middle.y - 5) + words("-X", 10, middle: middle.x - beside, y: middle.y - 5)
        front += words("+Y", 10, middle: middle.x, y: middle.y + end) + words("-Y", 10, middle: middle.x, y: middle.y - end - 10)
        front += words("Each dark line represents 5mm", 9, middle: middle.x, y: middle.y - end - 25)
        func offset(_ v: Double) -> String { SignatureOptions.number(v, millimetres: true) + "mm" }
        let title = "Duplex Offset: X=\(offset(layout.options.duplexOffsetX)), Y=\(offset(layout.options.duplexOffsetY))"
        let size = min(20, 20 * (sheet.width - 72) / max(PDFFile.width(title, size: 20), 1))
        if size > 2 { front += words(title, size, middle: middle.x, y: middle.y + 100) }

        let file = try PDFFile(url: url, profile: nil)
        for content in [front, crosses] { try file.addPage(size: sheet, content: Data(content.utf8), pictures: []) }
        try file.finish(title: "Duplex test page", longEdge: layout.turnEdge == .long)
    }
}
