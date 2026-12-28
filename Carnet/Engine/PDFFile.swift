// PDFFile.swift
//
// Writes a PDF piece by piece, straight to disk: JPEG pictures as they are
// made (kept byte for byte, so a picture is compressed once), then pages
// that show them with lines and small text. Only the last picture made is
// ever in memory, however long the book. Plain Foundation, checked by
// harness/signature_test.

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

final class PDFFile {
    enum Failure: Error { case notJPEG }

    private let file: FileHandle
    private var length = 0
    /// Where each object starts (index 0 is object 1; nil until written).
    private var offsets: [Int?] = []
    private var pages: [Int] = []
    private let catalog, tree, font: Int
    private let colour: String

    /// `profile`: an ICC profile for the pictures' colours (nil: the
    /// printer's own idea of RGB).
    init(url: URL, profile: Data?) throws {
        try Data().write(to: url)
        file = try FileHandle(forWritingTo: url)
        offsets = [nil, nil, nil]
        catalog = 1
        tree = 2
        font = 3
        if profile != nil {
            offsets.append(nil)
            colour = "[/ICCBased 4 0 R]"
        } else {
            colour = "/DeviceRGB"
        }
        // The second line's high bytes mark the file as binary.
        try write(Data("%PDF-1.7\n%".utf8) + Data([0xE2, 0xE3, 0xCF, 0xD3, 0x0A]))
        try object(font, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
        if let p = profile { try object(4, "<< /N 3 /Alternate /DeviceRGB /Length \(p.count) >>", stream: p) }
    }

    deinit { try? file.close() }

    private func write(_ d: Data) throws {
        try file.write(contentsOf: d)
        length += d.count
    }

    private func newObject() -> Int {
        offsets.append(nil)
        return offsets.count
    }

    private func object(_ n: Int, _ body: String, stream: Data? = nil) throws {
        offsets[n - 1] = length
        try write(Data("\(n) 0 obj\n\(body)\n".utf8))
        if let s = stream {
            try write(Data("stream\n".utf8))
            try write(s)
            try write(Data("\nendstream\n".utf8))
        }
        try write(Data("endobj\n".utf8))
    }

    /// Adds a picture; the number pages show it by.
    func addJPEG(_ data: Data) throws -> Int {
        guard let s = Self.jpegSize(data), s.channels == 3 || s.channels == 1 else { throw Failure.notJPEG }
        let n = newObject()
        try object(n, "<< /Type /XObject /Subtype /Image /Width \(s.width) /Height \(s.height) /BitsPerComponent 8 "
                   + "/ColorSpace \(s.channels == 1 ? "/DeviceGray" : colour) /Filter /DCTDecode /Length \(data.count) >>",
                   stream: data)
        return n
    }

    /// Adds a page of `size` points drawn by `content`, whose pictures are
    /// /I and their numbers, and whose font is /F.
    func addPage(size: CGSize, content: Data, pictures: [Int]) throws {
        let c = newObject()
        try object(c, "<< /Length \(content.count) >>", stream: content)
        let n = newObject()
        let images = Set(pictures).sorted().map { "/I\($0) \($0) 0 R" }.joined(separator: " ")
        try object(n, "<< /Type /Page /Parent \(tree) 0 R /MediaBox [0 0 \(Self.text(size.width)) \(Self.text(size.height))] "
                   + "/Resources << /Font << /F \(font) 0 R >> /XObject << \(images) >> >> /Contents \(c) 0 R >>")
        pages.append(n)
    }

    /// Writes the end. The viewer's print sheet is asked for actual size,
    /// both sides, turned on the edge given.
    func finish(title: String, longEdge: Bool) throws {
        try object(tree, "<< /Type /Pages /Count \(pages.count) /Kids [\(pages.map { "\($0) 0 R" }.joined(separator: " "))] >>")
        try object(catalog, "<< /Type /Catalog /Pages \(tree) 0 R /ViewerPreferences << /PrintScaling /None "
                   + "/Duplex \(longEdge ? "/DuplexFlipLongEdge" : "/DuplexFlipShortEdge") >> >>")
        let info = newObject()
        // UTF-16, which takes any name.
        let name = title.utf16.map { String(format: "%04X", $0) }.joined()
        try object(info, "<< /Title <FEFF\(name)> /Creator (Carnet) /Producer (Carnet) >>")
        let start = length
        var table = "xref\n0 \(offsets.count + 1)\n0000000000 65535 f \n"
        for o in offsets { table += String(format: "%010d 00000 n \n", o ?? 0) }
        table += "trailer\n<< /Size \(offsets.count + 1) /Root \(catalog) 0 R /Info \(info) 0 R >>\nstartxref\n\(start)\n%%EOF\n"
        try write(Data(table.utf8))
        try file.close()
    }

    // MARK: Drawing

    static func text(_ v: CGFloat) -> String {
        let s = String(format: "%.3f", Double(v))
        return s == "-0.000" ? "0.000" : s
    }

    /// Windows Latin 1's letters outside Latin 1 that a name may have.
    private static let extraLetters: [Unicode.Scalar: UInt8] = [
        "€": 0x80, "…": 0x85, "Š": 0x8A, "Œ": 0x8C, "Ž": 0x8E, "‘": 0x91, "’": 0x92, "“": 0x93, "”": 0x94,
        "•": 0x95, "–": 0x96, "—": 0x97, "™": 0x99, "š": 0x9A, "œ": 0x9C, "ž": 0x9E, "Ÿ": 0x9F,
    ]

    /// `s` in the font's encoding; nil when it has a letter the font lacks.
    private static func encoded(_ s: String) -> [UInt8]? {
        var out: [UInt8] = []
        // Accented letters as one letter each.
        for u in s.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch u.value {
            case 0x20...0x7E, 0xA0...0xFF: out.append(UInt8(u.value))
            default:
                guard let b = extraLetters[u] else { return nil }
                out.append(b)
            }
        }
        return out
    }

    /// The font has every letter of `s`.
    static func canWrite(_ s: String) -> Bool { encoded(s) != nil }

    /// Helvetica's own widths, in thousandths of its size, from the space
    /// to the tilde.
    private static let widths: [CGFloat] = [
        278, 278, 355, 556, 556, 889, 667, 191, 333, 333, 389, 584, 278, 333, 278, 278,
        556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 278, 278, 584, 584, 584, 556,
        1015, 667, 667, 722, 722, 667, 611, 778, 722, 278, 500, 667, 556, 833, 722, 778,
        667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 278, 278, 278, 469, 556,
        333, 556, 556, 500, 556, 556, 278, 556, 556, 222, 222, 500, 222, 833, 556, 556,
        556, 556, 333, 500, 278, 556, 500, 722, 500, 500, 500, 334, 260, 334, 584,
    ]

    /// How long `s` is, set at `size` (other letters as wide as most are).
    static func width(_ s: String, size: CGFloat) -> CGFloat {
        s.unicodeScalars.reduce(0) { n, u in
            let i = Int(u.value) - 32
            return n + (widths.indices.contains(i) ? widths[i] : 556)
        } * size / 1000
    }

    /// `s` as a string in a page's content.
    static func string(_ s: String) -> String {
        "<" + (encoded(s) ?? []).map { String(format: "%02X", $0) }.joined() + ">"
    }

    /// A JPEG's size and channels, from its frame header.
    static func jpegSize(_ d: Data) -> (width: Int, height: Int, channels: Int)? {
        let b = [UInt8](d.prefix(1 << 20))
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return nil }
        var i = 2
        while i + 9 < b.count {
            guard b[i] == 0xFF else { return nil }
            let m = b[i + 1]
            if m == 0xFF { i += 1; continue }
            // Every frame header: SOF0 to SOF15 but DHT, JPG and DAC.
            if m >= 0xC0 && m <= 0xCF && m != 0xC4 && m != 0xC8 && m != 0xCC {
                return (Int(b[i + 7]) << 8 | Int(b[i + 8]), Int(b[i + 5]) << 8 | Int(b[i + 6]), Int(b[i + 9]))
            }
            i += 2 + (Int(b[i + 2]) << 8 | Int(b[i + 3]))
        }
        return nil
    }
}
