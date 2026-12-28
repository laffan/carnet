// Folds what Signatures.swift lays out. Every sheet is cut, stacked, folded
// and nested the way the printed one is, and the book read through: its
// pages must come in order, each on the back of the right one, whatever the
// signature, paper, turn or creep. Then the PDF's structure, and the paper
// taken out of the preview's pictures. With a folder of page pictures
// (<spread>L.jpg and <spread>R.jpg from 0, and paper.jpg, their paper and
// 60 pixels more on every side), also writes sample PDFs into it.
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    if !ok { failures += 1; print("FAIL " + what) }
}
func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.01 }

typealias Layout = SignatureLayout

/// A page as it lies on the paper, seen from the front of the sheet as if
/// the paper were clear, and which way its picture's top points.
struct Printed {
    var page: Int
    var rect: CGRect
    var up: CGFloat
}

/// Where a side of the sheet ends up on the paper once the printer has
/// turned it over on `edge`.
func onPaper(_ l: Layout, _ side: Layout.Side, turnedOn edge: SignatureOptions.Edge) -> [Printed] {
    let w = l.sheet.width, h = l.sheet.height
    return side.pages.map { p in
        var r = p.rect
        var up: CGFloat = 1
        if side.turned { r = CGRect(x: w - r.maxX, y: h - r.maxY, width: r.width, height: r.height); up = -up }
        r = r.offsetBy(dx: side.shift.x, dy: side.shift.y)
        if side.isBack {
            // The long edge of a tall sheet, or the short one of a wide
            // one, stands upright: the sheet turns like a page. The other
            // turns it top to bottom.
            let likeAPage = (edge == .long) == (h >= w)
            if likeAPage {
                r.origin.x = w - r.maxX
            } else {
                r.origin.y = h - r.maxY
                up = -up
            }
        }
        return Printed(page: p.page, rect: r, up: up)
    }
}

var layouts = 0
func bind(_ o: SignatureOptions, _ book: Layout.Book, _ name: String) {
    layouts += 1
    let l = Layout(options: o, book: book)
    check(l.pageCount % 4 == 0 && l.pageCount >= 2 * book.spreads + 2 && l.pageCount < 2 * book.spreads + 6, "\(name): page count")
    check(l.signatures.reduce(0, +) == l.pageCount && l.signatures.allSatisfy { $0 % 4 == 0 && $0 > 0 }, "\(name): signatures add up")
    if o.pagesPerSignature > 0 { check(l.signatures.allSatisfy { $0 <= o.pagesPerSignature }, "\(name): signature size") }

    // Cut each place's stack out: a leaf is a cut sheet, its front's two
    // pages and its back's.
    struct Leaf { var front: [Printed]; var back: [Printed] }
    var piles = [[Leaf]](repeating: [], count: l.spreadsPerSheet)
    for i in 0..<l.sheetCount {
        let front = onPaper(l, l.side(i, back: false), turnedOn: l.turnEdge)
        let back = onPaper(l, l.side(i, back: true), turnedOn: l.turnEdge)
        check(front.count == back.count, "\(name): fronts and backs")
        // Pages overlap no others of their side, and lie on the sheet.
        for side in [front, back] {
            for (a, p) in side.enumerated() {
                if l.fits {
                    check(p.rect.minX > -0.02 && p.rect.minY > -0.02 && p.rect.maxX < l.sheet.width + 0.02
                          && p.rect.maxY < l.sheet.height + 0.02, "\(name): page \(p.page) on the sheet")
                }
                for q in side[(a + 1)...] {
                    let x = p.rect.intersection(q.rect)
                    check(x.isNull || x.width < 0.02 || x.height < 0.02, "\(name): pages \(p.page) and \(q.page) overlap")
                }
            }
        }
        var places = l.folios(onSheet: i).enumerated().filter { $0.element != nil }.map(\.offset)[...]
        for f in stride(from: 0, to: front.count, by: 2) {
            let pair = Array(front[f..<(f + 2)])
            // Behind each front page is exactly one page, the same size
            // and way up.
            let behind = pair.map { p in
                back.filter { close($0.rect.minX, p.rect.minX) && close($0.rect.minY, p.rect.minY)
                    && close($0.rect.width, p.rect.width) && close($0.rect.height, p.rect.height) }
            }
            check(behind.allSatisfy { $0.count == 1 }, "\(name): a page behind each page")
            guard behind.allSatisfy({ $0.count == 1 }) else { return }
            check(pair.allSatisfy { $0.up == 1 } && behind.allSatisfy { $0[0].up == 1 }, "\(name): backs the same way up")
            piles[places.removeFirst()].append(Leaf(front: pair, back: behind.map { $0[0] }))
        }
    }
    // The piles, the first on top, are the folded sheets in order.
    var leaves = piles.flatMap { $0 }[...]
    var read: [Int] = []
    for n in l.signatures {
        let sheets = leaves.prefix(n / 4)
        leaves = leaves.dropFirst(n / 4)
        // Nested outermost first and folded, fronts outside: down through
        // the right halves, then up through the left ones.
        for s in sheets { read += [s.front[1].page, s.back[1].page] }
        for s in sheets.reversed() { read += [s.back[0].page, s.front[0].page] }
        // Folded, each page reaches as far as its width less nothing: the
        // ones further in are pushed out by the paper round them.
        if o.creep {
            let edges = sheets.enumerated().map { $1.front[1].rect.width + CGFloat($0) * CGFloat(o.creepPerSheet) }
            check(edges.allSatisfy { close($0, edges[0]) }, "\(name): edges flush once folded")
        }
        for s in sheets {
            check(close(s.front[0].rect.maxX, s.front[1].rect.minX), "\(name): halves meet at the fold")
            check(close(s.front[0].rect.width, s.front[1].rect.width), "\(name): fold in the middle")
        }
    }
    check(read == Array(1...l.pageCount), "\(name): reads \(read.prefix(12))…")
    // Every spread opens as drawn, each half once.
    let shown = read.map(l.picture(ofPage:))
    for k in 0..<book.spreads {
        let at = shown.firstIndex(of: .spread(k, right: false))
        check(at.map { $0 % 2 == 1 && shown[$0 + 1] == .spread(k, right: true) } == true, "\(name): spread \(k) opens flat")
        check(shown.filter { if case .spread(k, _) = $0 { return true } else { return false } }.count == 2, "\(name): spread \(k) once")
    }
    check(shown.first == .blank(last: false, right: true), "\(name): first page bare")
    check(shown.last == .blank(last: true, right: false), "\(name): last page bare")

    // Marks and labels keep off the pages and on the sheet.
    guard l.fits else { return }
    for i in [0, l.sheetCount - 1] {
        for back in [false, true] {
            let s = l.side(i, back: back)
            var boxes = s.marks.map { CGRect(x: min($0.from.x, $0.to.x), y: min($0.from.y, $0.to.y),
                                             width: abs($0.to.x - $0.from.x), height: abs($0.to.y - $0.from.y)) }
            boxes += s.labels.map { CGRect(x: $0.at.x, y: $0.at.y, width: CGFloat($0.text.count) * 2.75, height: 4) }
            for b in boxes {
                check(b.minX > -0.01 && b.minY > -0.01 && b.maxX < l.sheet.width + 0.01 && b.maxY < l.sheet.height + 0.01,
                      "\(name): a mark off the sheet")
                for p in s.pages {
                    check(b.maxX <= p.rect.minX + 0.01 || b.minX >= p.rect.maxX - 0.01 || b.maxY <= p.rect.minY + 0.01
                          || b.minY >= p.rect.maxY - 0.01, "\(name): a mark on page \(p.page)")
                }
            }
            if o.cropMarks && !l.marksAreCut {
                // Each corner has its two, in line with the page's edges.
                for p in stride(from: 0, to: s.pages.count, by: 2) {
                    let r = s.pages[p].rect.union(s.pages[p + 1].rect)
                    for x in [r.minX, r.maxX] {
                        check(s.marks.contains { $0.kind == .crop && close($0.from.x, x) && close($0.to.x, x) && $0.from.y >= r.maxY },
                              "\(name): crop marks above")
                        check(s.marks.contains { $0.kind == .crop && close($0.from.x, x) && close($0.to.x, x) && $0.from.y <= r.minY },
                              "\(name): crop marks below")
                    }
                    for y in [r.minY, r.maxY] {
                        check(s.marks.contains { $0.kind == .crop && close($0.from.y, y) && close($0.to.y, y) && $0.to.x <= r.minX }
                              && s.marks.contains { $0.kind == .crop && close($0.from.y, y) && close($0.to.y, y) && $0.to.x >= r.maxX },
                              "\(name): crop marks beside")
                    }
                }
            }
        }
    }
}

let shapes: [(String, CGSize)] = [("3 × 5 in", CGSize(width: 216, height: 360)), ("5 × 3 in", CGSize(width: 360, height: 216)),
                                  ("2 × 2 in", CGSize(width: 144, height: 144)), ("8.5 × 11 in", CGSize(width: 612, height: 792))]
for (shape, page) in shapes {
    for spreads in [0, 1, 2, 3, 7, 8, 15, 22] {
        let book = Layout.Book(name: "Test", spreads: spreads, page: page)
        for size in SignatureOptions.signatureSizes {
            for variant in 0..<12 {
                var o = SignatureOptions()
                o.pagesPerSignature = size
                o.paper = [.letter, .tabloid, .a4, .sra3][variant % 4]
                o.fillSheet = variant % 2 == 1
                o.sizing = variant % 5 == 4 ? .fit : .actual
                o.orientation = [.auto, .portrait, .landscape][variant % 3]
                o.turnEdge = [nil, .short, .long][(variant / 2) % 3]
                o.creep = variant % 3 != 0
                o.creepPerSheet = 0.5
                o.cropMarks = variant != 7
                o.foldMarks = variant != 7 && variant != 8
                bind(o, book, "\(shape), \(spreads) spreads, \(size) a signature, variant \(variant)")
            }
        }
    }
}
print("\(layouts) layouts folded")

// Known cases, worked by hand.
do {
    var o = SignatureOptions()
    let book = Layout.Book(name: "", spreads: 7, page: CGSize(width: 216, height: 360))
    var l = Layout(options: o, book: book)
    check(l.pageCount == 16 && l.signatures == [16] && l.sheetCount == 4, "7 spreads: one signature of 16 on 4 sheets")
    check(l.folios[0].front == .init(left: 16, right: 1) && l.folios[0].back == .init(left: 2, right: 15), "outside sheet: 16 1, 2 15")
    check(l.folios[3].front == .init(left: 10, right: 7) && l.folios[3].back == .init(left: 8, right: 9), "inside sheet: 10 7, 8 9")
    check(l.sheet == CGSize(width: 792, height: 612) && l.turnEdge == .short, "a 6 × 5 in spread on Letter turned sideways, the way with more room round it")
    check(l.side(0, back: false).labels.map(\.text) == ["signature 1 of 1 · sheet 1 of 4 · front"], "the outside sheet's label")
    check(Layout(options: o, book: .init(name: "Été", spreads: 7, page: book.page)).side(3, back: true).labels.map(\.text)
          == ["Été · signature 1 of 1 · sheet 4 of 4 · back"], "a label with the notebook's name")
    check(Layout(options: o, book: .init(name: "手帳", spreads: 7, page: book.page)).side(3, back: true).labels.map(\.text)
          == ["signature 1 of 1 · sheet 4 of 4 · back"], "a name the font can't write is left out")
    o.fillSheet = true
    l = Layout(options: o, book: book)
    check(l.columns == 1 && l.rows == 2 && l.sheetCount == 2 && l.turnEdge == .long, "two to a Letter sheet, upright")
    o.paper = .tabloid
    l = Layout(options: o, book: book)
    check(l.spreadsPerSheet == 3 || l.spreadsPerSheet == 4, "three or four to a Tabloid sheet: \(l.columns) × \(l.rows)")
    o = SignatureOptions()
    o.creep = true
    l = Layout(options: o, book: book)
    check(close(l.creep(3), 3 * 0.1 * 72 / 25.4), "the inside sheet of four is three sheets' thickness narrower")
    let letter = Layout.Book(name: "", spreads: 3, page: CGSize(width: 612, height: 792))
    l = Layout(options: SignatureOptions(), book: letter)
    check(!l.fits, "a Letter page's spread is too large for Letter")
    check(l.warning(millimetres: false) == "The open pages are 17 × 11 in, too large for Letter.", "and it says so")
    var f = SignatureOptions()
    f.sizing = .fit
    l = Layout(options: f, book: letter)
    check(l.fits && l.isLandscape && !l.marksAreCut && !l.isTight && l.warning(millimetres: false) == nil,
          "fitted, it goes on sideways with its marks")
    f = SignatureOptions()
    f.paper = .tabloid
    l = Layout(options: f, book: letter)
    check(l.fits && l.marksAreCut && l.isTight, "on Tabloid it fits exactly, without room for marks")
    // The edge kept still as the sheet turns is the same one on both sides.
    for (paper, orientation) in [(SignatureOptions.Paper.letter, SignatureOptions.Orientation.portrait), (.letter, .landscape)] {
        for edge in [SignatureOptions.Edge.short, .long] {
            var e = SignatureOptions()
            e.paper = paper
            e.orientation = orientation
            e.turnEdge = edge
            let l = Layout(options: e, book: book)
            let front = l.turningEdge(back: false), behind = l.turningEdge(back: true)
            check(l.kind(of: front) == edge && l.kind(of: behind) == edge, "the edge shown is the one chosen")
            // A strip along the back's, turned over, lies along the front's.
            let w = l.sheet.width, h = l.sheet.height
            var side = l.side(0, back: true)
            side.turned = false
            side.pages = [.init(page: 0, picture: .blank(last: false, right: true),
                                rect: behind == .right ? CGRect(x: w - 5, y: 0, width: 5, height: h) : CGRect(x: 0, y: 0, width: w, height: 5), paper: .zero)]
            let strip = onPaper(l, side, turnedOn: edge)[0].rect
            check(front == .left ? close(strip.minX, 0) && close(strip.width, 5) : close(strip.maxY, h) && close(strip.height, 5),
                  "the edge that stays put is the same on both sides")
        }
    }
    // The duplex offset moves the fronts, right and up, and nothing else.
    var d = SignatureOptions()
    let still = Layout(options: d, book: book)
    d.duplexOffsetX = 3
    d.duplexOffsetY = 5
    let moved = Layout(options: d, book: book)
    check(moved.side(0, back: false).shift == CGPoint(x: 3, y: 5) && moved.side(0, back: true).shift == .zero
          && moved.side(0, back: false).pages.map(\.rect) == still.side(0, back: false).pages.map(\.rect), "the duplex offset")
    check(!SignatureOptions().backgroundTexture, "no background texture unless asked for")
    // Options an earlier version kept: what is known is read.
    let old = try JSONDecoder().decode(SignatureOptions.self, from: Data(#"{"paper":"a3","printsPaper":true,"pagesPerSignature":8,"backShiftX":4}"#.utf8))
    check(old.paper == .a3 && old.pagesPerSignature == 8 && !old.backgroundTexture && old.duplexOffsetX == 0 && old.cropMarks, "an earlier version's options")
    // The paper past the crop: an eighth of an inch on the three cut edges,
    // none at the fold, and none on another spread's.
    var t = SignatureOptions()
    t.paper = .sra3
    t.fillSheet = true
    t.creep = true
    check(Layout(options: t, book: book).bleed == 0, "no paper past the crop without the texture")
    t.backgroundTexture = true
    t.cropMarks = false
    check(Layout(options: t, book: book).bleed == 0, "nor without crop marks to cut at")
    t.cropMarks = true
    let spread = Layout(options: t, book: book)
    check(spread.columns > 1 && spread.rows > 1, "several spreads to a sheet")
    for i in 0..<spread.sheetCount {
        for back in [false, true] {
            let side = spread.side(i, back: back)
            for (n, p) in side.pages.enumerated() {
                let left = p.page % 2 == 0
                check(left == (n % 2 == 0), "even pages at the left")
                check(close(p.rect.minX - p.paper.minX, left ? 9 : 0) && close(p.paper.maxX - p.rect.maxX, left ? 0 : 9)
                      && close(p.rect.minY - p.paper.minY, 9) && close(p.paper.maxY - p.rect.maxY, 9), "the paper past the crop")
                for q in side.pages[(n + 1)...] {
                    let over = p.paper.intersection(q.paper)
                    check(over.isNull || over.width < 0.01 || over.height < 0.01, "no paper on another page's")
                }
            }
        }
    }
    // Pixels enough for it on the page that creep makes narrowest.
    let narrowest = spread.page.width - spread.creep(spread.signatures.max()! / 4 - 1)
    let enough = spread.bleedPixels(pageWidth: 900)
    check(CGFloat(enough) * narrowest / 900 >= 9 && enough < 60, "pixels past the crop: \(enough)")
    check(spread.spread(under: .blank(last: false, right: true)) == 0 && spread.spread(under: .blank(last: true, right: false)) == 6
          && spread.spread(under: .spread(3, right: true)) == 3, "the paper a page is on")
    // The options come back as saved.
    f.turnEdge = .long
    let back = try JSONDecoder().decode(SignatureOptions.self, from: JSONEncoder().encode(f))
    check(back == f, "options saved and read")
}

// Measures in words.
check(SignatureOptions.number(0.1 * SignatureOptions.millimetre, millimetres: false) == "0.0039", "a sheet's thickness in inches")
check(SignatureOptions.number(0.1 * SignatureOptions.millimetre, millimetres: true) == "0.1", "and in millimetres")
check(SignatureOptions.points(" 1,5", millimetres: false) == 108 && SignatureOptions.points("x", millimetres: false) == nil, "typed measures")

// The PDF: every object where the table says, pages in order.
let spot = Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDABALDA4MChAODQ4SERATGCgaGBYWGDEjJR0oOjM9PDkzODdASFxOQERXRTc4UG1RV19iZ2hnPk1xeXBkeFxlZ2P/2wBDARESEhgVGC8aGi9jQjhCY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2P/wAARCAAYABADASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAX/xAAUEAEAAAAAAAAAAAAAAAAAAAAA/8QAFgEBAQEAAAAAAAAAAAAAAAAAAAQG/8QAFBEBAAAAAAAAAAAAAAAAAAAAAP/aAAwDAQACEQMRAD8AlAIGmAAf/9k=")!
do {
    let s = PDFFile.jpegSize(spot)
    check(s?.width == 16 && s?.height == 24 && s?.channels == 3, "a JPEG's size")
    check(PDFFile.jpegSize(Data([1, 2, 3, 4, 5, 6])) == nil, "not a JPEG")
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("signatures-\(UUID().uuidString).pdf")
    defer { try? FileManager.default.removeItem(at: url) }
    let book = Layout.Book(name: "Carnet (à la mode) ✏️", spreads: 5, page: CGSize(width: 216, height: 360))
    let l = Layout(options: SignatureOptions(), book: book)
    let pdf = try SignaturePDF(layout: l, url: url, profile: Data(repeating: 7, count: 100))
    for k in 0..<5 { for right in [false, true] { try pdf.add(spot, for: .spread(k, right: right)) } }
    try pdf.finish()
    let d = try Data(contentsOf: url)
    func string(_ r: Range<Int>) -> String { String(decoding: d[r], as: UTF8.self) }
    let tail = string((d.count - 40)..<d.count)
    let start = Int(tail.components(separatedBy: "startxref\n")[1].components(separatedBy: "\n")[0])!
    let table = string(start..<d.count).components(separatedBy: "\n")
    check(table[0] == "xref", "the table is where the file says")
    let n = Int(table[1].components(separatedBy: " ")[1])!
    for i in 1..<n {
        let at = Int(table[2 + i].prefix(10))!
        check(table[2 + i].utf8.count == 19 && string(at..<(at + 12)).hasPrefix("\(i) 0 obj\n"), "object \(i) is where the table says")
    }
    let whole = String(decoding: d, as: UTF8.self)
    check(whole.components(separatedBy: "/Type /Page ").count - 1 == 2 * l.sheetCount, "a page for each side")
    check(whole.contains("/DuplexFlipShortEdge") && whole.contains("/PrintScaling /None"), "asks to be printed right")
    do {
        try pdf.add(Data("nonsense".utf8), for: .spread(0, right: true))
        check(false, "takes only JPEGs")
    } catch {}
}

// The paper taken out of a page's picture for the preview, a pixel at a time.
do {
    func lifted(_ px: [UInt8], _ l: PaperLift) -> [UInt8] {
        var d = px
        _ = d.withUnsafeMutableBufferPointer { l.lift($0.baseAddress!, count: px.count / 4) }
        return d
    }
    func near(_ a: [UInt8], _ b: [Int], _ by: Int) -> Bool { zip(a, b).allSatisfy { abs(Int($0) - $1) <= by } }
    var some: [UInt8] = [240, 242, 246, 0, 250, 248, 246, 0, 0, 0, 0, 0]
    let mean = PaperLift(paper: SIMD3(0.965, 0.965, 0.965), pattern: .none, dark: false).lift(&some, count: 3)
    check(mean.map { abs($0.x * 255 - 245) < 0.1 && abs($0.y * 255 - 245) < 0.1 && abs($0.z * 255 - 246) < 0.1 } == true, "the bare paper's colour")
    let light = PaperLift(paper: SIMD3(0.976, 0.976, 0.966), pattern: .lines, dark: false)
    let dark = PaperLift(paper: SIMD3(0.145, 0.157, 0.173), pattern: .dots, dark: true)
    check(lifted([249, 249, 246, 7, 244, 246, 243, 7], light) == [255, 255, 255, 7, 255, 255, 255, 7], "bare paper and its grain go")
    check(lifted([196, 219, 235, 0, 230, 238, 241, 0], light) == [255, 255, 255, 0, 255, 255, 255, 0], "a ruled line goes")
    check(near(lifted([0, 0, 0, 0], light), [0, 0, 0, 0], 0), "black stays")
    check(near(lifted([200, 30, 35, 0], light), [200, 30, 35, 0], 6), "a colour stays")
    check(lifted([37, 40, 44, 0, 60, 62, 67, 0], dark) == [255, 255, 255, 0, 255, 255, 255, 0], "dark paper and its dots go")
    check(near(lifted([200, 30, 35, 0], dark), [200, 30, 35, 0], 12), "a colour on dark paper stays")
    check(near(lifted([255, 255, 255, 0, 150, 150, 150, 0], dark), [255, 255, 255, 0, 255, 255, 255, 0], 3), "white on dark paper is white on white")
}

if CommandLine.arguments.count > 1 {
    let folder = URL(fileURLWithPath: CommandLine.arguments[1])
    let spreads = (0...).first { !FileManager.default.fileExists(atPath: folder.appendingPathComponent("\($0)L.jpg").path) }!
    func write(_ name: String, _ change: (inout SignatureOptions) -> Void) throws {
        var o = SignatureOptions()
        change(&o)
        let l = Layout(options: o, book: Layout.Book(name: "Sample", spreads: spreads, page: CGSize(width: 216, height: 360)))
        let pdf = try SignaturePDF(layout: l, url: folder.appendingPathComponent(name + ".pdf"), profile: nil)
        for k in 0..<spreads {
            try pdf.add(Data(contentsOf: folder.appendingPathComponent("\(k)L.jpg")), for: .spread(k, right: false))
            try pdf.add(Data(contentsOf: folder.appendingPathComponent("\(k)R.jpg")), for: .spread(k, right: true))
        }
        if o.backgroundTexture { try pdf.add(Data(contentsOf: folder.appendingPathComponent("paper.jpg")), paperOf: Array(0..<spreads), beyond: 60) }
        try pdf.finish()
        print("\(name).pdf: \(l.sheetCount) sheets of \(l.columns) × \(l.rows), signatures of \(l.signatures)")
    }
    try write("letter") { _ in }
    try write("letter-paper") { $0.backgroundTexture = true }
    try write("tabloid") { $0.paper = .tabloid; $0.fillSheet = true; $0.backgroundTexture = true; $0.creep = true; $0.creepPerSheet = 3; $0.pagesPerSignature = 12 }
    try write("a4-turned") { $0.paper = .a4; $0.sizing = .fit; $0.turnEdge = .long; $0.pagesPerSignature = 8; $0.duplexOffsetX = 9; $0.duplexOffsetY = 18 }
    for (name, x, y) in [("test-page", 0.0, 0.0), ("test-page-moved", 2.0, -1.5)] {
        var o = SignatureOptions()
        o.duplexOffsetX = x * SignatureOptions.millimetre
        o.duplexOffsetY = y * SignatureOptions.millimetre
        try SignaturePDF.writeTestPage(Layout(options: o, book: Layout.Book(name: "Sample", spreads: spreads, page: CGSize(width: 216, height: 360))),
                                       to: folder.appendingPathComponent(name + ".pdf"))
    }
}

print(failures == 0 ? "signatures: OK" : "\(failures) failures")
exit(failures == 0 ? 0 : 1)
