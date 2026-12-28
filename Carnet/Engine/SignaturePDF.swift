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

    init(layout: SignatureLayout, url: URL, profile: Data?) throws {
        self.layout = layout
        file = try PDFFile(url: url, profile: profile)
    }

    /// A page's picture, a JPEG of any size: it fills the page.
    func add(_ jpeg: Data, for picture: SignatureLayout.Picture) throws {
        pictures[picture] = try file.addJPEG(jpeg)
    }

    /// The same picture as another page's (bare paper twice).
    func share(_ from: SignatureLayout.Picture, with to: SignatureLayout.Picture) {
        pictures[to] = pictures[from]
    }

    /// Lays out every sheet, front then back, and closes the file. A page
    /// with no picture is left bare.
    func finish() throws {
        for i in 0..<layout.sheetCount {
            for back in [false, true] {
                let side = layout.side(i, back: back)
                try file.addPage(size: layout.sheet, content: content(side), pictures: side.pages.compactMap { pictures[$0.picture] })
            }
        }
        try file.finish(title: layout.book.name, longEdge: layout.turnEdge == .long)
    }

    private func content(_ side: SignatureLayout.Side) -> Data {
        let t = PDFFile.text
        var s = ""
        if side.shift != .zero { s += "1 0 0 1 \(t(side.shift.x)) \(t(side.shift.y)) cm\n" }
        if side.turned { s += "-1 0 0 -1 \(t(layout.sheet.width)) \(t(layout.sheet.height)) cm\n" }
        for p in side.pages {
            guard let n = pictures[p.picture] else { continue }
            s += "q \(t(p.rect.width)) 0 0 \(t(p.rect.height)) \(t(p.rect.minX)) \(t(p.rect.minY)) cm /I\(n) Do Q\n"
        }
        // Black alone, so nothing is out of register: a quarter point for
        // a cut, dashed and grey for a fold.
        for m in side.marks {
            s += m.kind == .crop ? "0 G 0.25 w [] 0 d " : "0.45 G 0.25 w [2 1.5] 0 d "
            s += "\(t(m.from.x)) \(t(m.from.y)) m \(t(m.to.x)) \(t(m.to.y)) l S\n"
        }
        if !side.labels.isEmpty {
            s += "BT /F \(t(SignatureLayout.labelSize)) Tf 0.45 g\n"
            for l in side.labels { s += "1 0 0 1 \(t(l.at.x)) \(t(l.at.y)) Tm \(PDFFile.string(l.text)) Tj\n" }
            s += "ET\n"
        }
        return Data(s.utf8)
    }
}
