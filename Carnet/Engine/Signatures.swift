// Signatures.swift
//
// Lays a notebook's open spreads out as signatures: folded sheets nested in
// one another, to print on both sides, cut, fold and sew. Page numbers here
// are the bound book's, from 1. The first and last are blank, so every
// spread opens in the book as it was drawn: spread k (from 0) is pages
// 2k + 2 and 2k + 3. All measures are in points (1/72 inch), with the
// origin at a sheet's bottom left, as in a PDF.
//
// Plain Foundation: the preview (SignaturesViewController.swift) and the PDF
// (SignaturePDF.swift) both draw what this lays out, and
// harness/signature_test folds it.

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

struct SignatureOptions: Codable, Equatable {
    enum Paper: String, Codable, CaseIterable {
        case letter, legal, tabloid, superB, a5, a4, a3, sra3, custom

        var name: String {
            switch self {
            case .letter: return "Letter"
            case .legal: return "Legal"
            case .tabloid: return "Tabloid"
            case .superB: return "13 × 19 in"
            case .a5: return "A5"
            case .a4: return "A4"
            case .a3: return "A3"
            case .sra3: return "SRA3"
            case .custom: return "Custom"
            }
        }

        /// The sheet held upright (nil: the size typed).
        var size: CGSize? {
            func mm(_ w: Double, _ h: Double) -> CGSize {
                CGSize(width: w * SignatureOptions.millimetre, height: h * SignatureOptions.millimetre)
            }
            switch self {
            case .letter: return CGSize(width: 612, height: 792)
            case .legal: return CGSize(width: 612, height: 1008)
            case .tabloid: return CGSize(width: 792, height: 1224)
            case .superB: return CGSize(width: 936, height: 1368)
            case .a5: return mm(148, 210)
            case .a4: return mm(210, 297)
            case .a3: return mm(297, 420)
            case .sra3: return mm(320, 450)
            case .custom: return nil
            }
        }
    }

    enum Orientation: Int, Codable { case auto, portrait, landscape }
    /// How large the pages print: the size the notebook was made, as large
    /// as the sheet takes, or a percentage of the notebook's size.
    enum Sizing: Int, Codable { case actual, fit, percent }
    /// The edge the printer turns the sheet over on.
    enum Edge: Int, Codable { case short, long }

    static let millimetre = 72 / 25.4
    /// Pages in a signature, in fours; 0: the whole book in one.
    static let signatureSizes = [4, 8, 12, 16, 20, 24, 28, 32, 0]

    var pagesPerSignature = 16
    var paper = Paper.letter
    var customWidth: Double = 612
    var customHeight: Double = 792
    var orientation = Orientation.auto
    var sizing = Sizing.actual
    var percent: Double = 100
    /// As many spreads on a sheet as fit, to cut apart (not when fitted).
    var fillSheet = false
    var cropMarks = true
    var foldMarks = true
    var labels = true
    /// Makes up for the inner sheets of a signature standing out past the
    /// outer ones once folded: each is narrower than the one round it by
    /// `creepPerSheet` a page, about a sheet's thickness.
    var creep = false
    var creepPerSheet: Double = 0.1 * SignatureOptions.millimetre
    /// The notebook's own paper (its grain, tint and pattern) under the
    /// marks; off, the marks alone, over white.
    var backgroundTexture = false
    /// Nil: the edge that leaves the backs the same way up as the fronts.
    var turnEdge: Edge?
    /// The fronts moved right and up, on a printer that doesn't lay the two
    /// sides over each other. As in printfold, so its figures do here.
    var duplexOffsetX: Double = 0
    var duplexOffsetY: Double = 0

    /// The sheet, held upright.
    var sheetSize: CGSize {
        paper.size ?? CGSize(width: min(customWidth, customHeight), height: max(customWidth, customHeight))
    }
}

extension SignatureOptions {
    /// Options kept by an earlier version lack some and have others: those
    /// known are read, the rest are as they start.
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ value: inout T) {
            if let v = (try? c.decodeIfPresent(T.self, forKey: key)) ?? nil { value = v }
        }
        read(.pagesPerSignature, &pagesPerSignature)
        read(.paper, &paper)
        read(.customWidth, &customWidth)
        read(.customHeight, &customHeight)
        read(.orientation, &orientation)
        read(.sizing, &sizing)
        read(.percent, &percent)
        read(.fillSheet, &fillSheet)
        read(.cropMarks, &cropMarks)
        read(.foldMarks, &foldMarks)
        read(.labels, &labels)
        read(.creep, &creep)
        read(.creepPerSheet, &creepPerSheet)
        read(.backgroundTexture, &backgroundTexture)
        turnEdge = (try? c.decodeIfPresent(Edge.self, forKey: .turnEdge)) ?? nil
        read(.duplexOffsetX, &duplexOffsetX)
        read(.duplexOffsetY, &duplexOffsetY)
    }
}

struct SignatureLayout {
    /// What is bound: a notebook's name, how many spreads it has, and its
    /// folded page as it was made.
    struct Book: Equatable {
        var name: String
        var spreads: Int
        var page: CGSize
    }

    /// What a page of the book shows: half a spread, or bare paper (the
    /// first spread's paper, or the last one's). A right-hand page is the
    /// right half.
    enum Picture: Hashable {
        case spread(Int, right: Bool)
        case blank(last: Bool, right: Bool)
    }

    /// One folded sheet: four pages of the book.
    struct Folio: Equatable {
        var signature: Int
        /// 0 for the outside sheet of its signature.
        var nest: Int
        /// Sheets in its signature.
        var count: Int
        var front: Pair
        var back: Pair
    }

    struct Pair: Equatable {
        var left: Int
        var right: Int
    }

    struct Placed {
        var page: Int
        var picture: Picture
        var rect: CGRect
        /// Where its paper is printed, when it is: under the page, and past
        /// the crop lines round it.
        var paper: CGRect
    }

    struct Mark {
        enum Kind { case crop, fold }
        var kind: Kind
        var from: CGPoint
        var to: CGPoint
    }

    struct Label {
        var text: String
        var at: CGPoint
        /// Paper is printed under it.
        var onPaper = false
    }

    /// One side of a printed sheet.
    struct Side {
        var isBack: Bool
        var pages: [Placed] = []
        var marks: [Mark] = []
        var labels: [Label] = []
        /// The whole side is turned half round on its sheet.
        var turned = false
        /// The whole side is moved by this.
        var shift = CGPoint.zero
    }

    /// Room for the marks round what is cut out, and between two of them;
    /// also the least a sheet's edge is kept clear when fitting to it
    /// (printers leave up to a quarter inch bare).
    static let margin: CGFloat = 18
    static let markOffset: CGFloat = 6
    static let markLength: CGFloat = 12
    static let labelSize: CGFloat = 5
    /// How far the notebook's paper runs on past a crop line: an eighth of
    /// an inch, so a cut a little off doesn't leave a white edge. Half the
    /// room between two spreads, so there one's paper meets the next's.
    static let fullBleed = margin / 2

    let options: SignatureOptions
    let book: Book
    /// The sheet as it is printed.
    let sheet: CGSize
    /// Pages of the book, blanks included.
    let pageCount: Int
    /// Pages in each signature.
    let signatures: [Int]
    let folios: [Folio]
    /// Spreads across and down a sheet.
    let columns: Int
    let rows: Int
    /// The folded page as it prints, before any creep.
    let page: CGSize
    /// The pages lie inside the sheet.
    let fits: Bool

    init(options: SignatureOptions, book: Book) {
        self.options = options
        self.book = book
        let total = max(4, (2 * book.spreads + 2 + 3) / 4 * 4)
        pageCount = total
        let most = options.pagesPerSignature > 0 ? max(4, options.pagesPerSignature / 4 * 4) : total
        var sizes: [Int] = []
        var left = total
        while left > 0 {
            sizes.append(min(most, left))
            left -= min(most, left)
        }
        signatures = sizes
        var all: [Folio] = []
        var first = 1
        for (s, n) in sizes.enumerated() {
            for k in 0..<(n / 4) {
                all.append(Folio(signature: s, nest: k, count: n / 4,
                                 front: Pair(left: first + n - 1 - 2 * k, right: first + 2 * k),
                                 back: Pair(left: first + 2 * k + 1, right: first + n - 2 - 2 * k)))
            }
            first += n
        }
        folios = all

        let upright = options.sheetSize
        let across = CGSize(width: upright.height, height: upright.width)
        let portrait = Self.arrange(options, page: book.page, sheet: upright)
        let landscape = Self.arrange(options, page: book.page, sheet: across)
        let turned: Bool
        switch options.orientation {
        case .portrait: turned = false
        case .landscape: turned = true
        case .auto: turned = !portrait.isBetter(than: landscape)
        }
        let a = turned ? landscape : portrait
        sheet = turned ? across : upright
        columns = a.columns
        rows = a.rows
        page = a.page
        fits = a.fits
    }

    // MARK: On the sheet

    private struct Arrangement {
        var columns = 1, rows = 1
        var page: CGSize
        var fits: Bool
        /// The least room left at the sheet's edges.
        var slack: CGFloat

        func isBetter(than o: Arrangement) -> Bool {
            if fits != o.fits { return fits }
            if columns * rows != o.columns * o.rows { return columns * rows > o.columns * o.rows }
            if abs(page.width - o.page.width) > 0.01 { return page.width > o.page.width }
            return slack > o.slack + 0.01
        }
    }

    private static func arrange(_ o: SignatureOptions, page: CGSize, sheet: CGSize) -> Arrangement {
        var scale: CGFloat = 1
        switch o.sizing {
        case .actual: break
        case .percent: scale = max(CGFloat(o.percent) / 100, 0.01)
        case .fit:
            scale = max(min((sheet.width - 2 * margin) / (2 * page.width), (sheet.height - 2 * margin) / page.height), 0.01)
        }
        let p = CGSize(width: page.width * scale, height: page.height * scale)
        let gap = gap(o)
        var columns = 1, rows = 1
        if o.fillSheet && o.sizing != .fit {
            // A hair over still counts, for sizes that come out exact.
            columns = max(1, Int((sheet.width - 2 * margin + gap + 0.01) / (2 * p.width + gap)))
            rows = max(1, Int((sheet.height - 2 * margin + gap + 0.01) / (p.height + gap)))
        }
        let w = CGFloat(columns) * 2 * p.width + CGFloat(columns - 1) * gap
        let h = CGFloat(rows) * p.height + CGFloat(rows - 1) * gap
        let slack = min(sheet.width - w, sheet.height - h) / 2
        return Arrangement(columns: columns, rows: rows, page: p, fits: slack >= -0.01, slack: slack)
    }

    private static func gap(_ o: SignatureOptions) -> CGFloat { o.cropMarks || o.foldMarks ? margin : 0 }

    var spreadsPerSheet: Int { columns * rows }
    /// Sheets of paper to print.
    var sheetCount: Int { (folios.count + spreadsPerSheet - 1) / spreadsPerSheet }
    var isLandscape: Bool { sheet.width > sheet.height }

    /// The edge the backs come out upright on: the sheet is then turned
    /// over like a page, about an upright line.
    var naturalEdge: SignatureOptions.Edge { isLandscape ? .short : .long }
    var turnEdge: SignatureOptions.Edge { options.turnEdge ?? naturalEdge }

    /// A sheet's edges, as one of its sides is looked at.
    enum SheetEdge { case left, top, right, bottom }

    /// The edge that stays put when the printer turns the sheet over: a
    /// front's left or top one, which is its back's right or bottom one.
    func turningEdge(back: Bool) -> SheetEdge {
        turnEdge == naturalEdge ? (back ? .right : .left) : (back ? .bottom : .top)
    }

    /// Which edge a side of the sheet is (a square's upright ones are long).
    func kind(of edge: SheetEdge) -> SignatureOptions.Edge {
        edge == .left || edge == .right ? (isLandscape ? .short : .long) : (isLandscape ? .long : .short)
    }

    /// How much narrower a page of the sheet `nest` in from the outside is.
    func creep(_ nest: Int) -> CGFloat {
        options.creep ? min(CGFloat(nest) * max(CGFloat(options.creepPerSheet), 0), page.width / 2) : 0
    }

    /// Room for marks at the sheet's edges: across, and up and down.
    private var room: CGPoint {
        let gap = Self.gap(options)
        let w = CGFloat(columns) * 2 * page.width + CGFloat(columns - 1) * gap
        let h = CGFloat(rows) * page.height + CGFloat(rows - 1) * gap
        return CGPoint(x: (sheet.width - w) / 2, y: (sheet.height - h) / 2)
    }

    /// Marks are asked for, and the pages come too near the sheet's edges
    /// for all of them.
    var marksAreCut: Bool {
        let least = Self.markOffset + 0.5 * Self.markLength
        return (options.cropMarks && (room.x < least || room.y < least)) || (options.foldMarks && room.y < least)
    }

    /// The pages come so near the sheet's edges that many printers would
    /// leave some of them out.
    var isTight: Bool { fits && min(room.x, room.y) < 12 }

    /// What page `p` of the book shows.
    func picture(ofPage p: Int) -> Picture {
        let right = p % 2 == 1
        let k = p / 2 - 1
        if k >= 0 && k < book.spreads { return .spread(k, right: right) }
        return .blank(last: p > 1, right: right)
    }

    /// The spread whose paper a page is on (nil: the book has none).
    func spread(under picture: Picture) -> Int? {
        switch picture {
        case .spread(let k, _): return k
        case .blank(let last, _): return book.spreads > 0 ? (last ? book.spreads - 1 : 0) : nil
        }
    }

    /// How far the paper is printed past the crop lines. Only with crop
    /// marks: with none, where the paper ends is where to cut.
    var bleed: CGFloat { options.backgroundTexture && options.cropMarks ? Self.fullBleed : 0 }

    /// That in a page's own pixels, on the sheet it is narrowest on.
    func bleedPixels(pageWidth: Int) -> Int {
        let narrowest = page.width - creep((signatures.max() ?? 4) / 4 - 1)
        guard bleed > 0, narrowest > 0 else { return 0 }
        return min(Int((bleed / narrowest * CGFloat(pageWidth)).rounded(.up)) + 1, pageWidth)
    }

    /// The folded sheets on printed sheet `i`, along each row from the top
    /// left (nil: nothing there). Cut apart as a stack, each place's pile
    /// carries on from the last one's, so the piles go together in order.
    func folios(onSheet i: Int) -> [Folio?] {
        (0..<spreadsPerSheet).map { place in
            let f = place * sheetCount + i
            return f < folios.count ? folios[f] : nil
        }
    }

    /// One side of printed sheet `i`, from 0.
    func side(_ i: Int, back: Bool) -> Side {
        var side = Side(isBack: back)
        if back {
            side.turned = turnEdge != naturalEdge
        } else {
            side.shift = CGPoint(x: options.duplexOffsetX, y: options.duplexOffsetY)
        }
        let gap = Self.gap(options)
        let room = self.room
        for (place, folio) in folios(onSheet: i).enumerated() {
            guard let folio = folio else { continue }
            let row = place / columns
            // Turned over like a page, the last column is behind the first.
            let column = back ? columns - 1 - place % columns : place % columns
            let middle = CGPoint(x: room.x + CGFloat(column) * (2 * page.width + gap) + page.width,
                                 y: sheet.height - room.y - CGFloat(row) * (page.height + gap) - page.height / 2)
            let w = page.width - creep(folio.nest)
            let trim = CGRect(x: middle.x - w, y: middle.y - page.height / 2, width: 2 * w, height: page.height)
            let pair = back ? folio.back : folio.front
            let high = trim.height + 2 * bleed
            side.pages.append(Placed(page: pair.left, picture: picture(ofPage: pair.left),
                                     rect: CGRect(x: trim.minX, y: trim.minY, width: w, height: trim.height),
                                     paper: CGRect(x: trim.minX - bleed, y: trim.minY - bleed, width: w + bleed, height: high)))
            side.pages.append(Placed(page: pair.right, picture: picture(ofPage: pair.right),
                                     rect: CGRect(x: trim.midX, y: trim.minY, width: w, height: trim.height),
                                     paper: CGRect(x: trim.midX, y: trim.minY - bleed, width: w + bleed, height: high)))
            addMarks(round: trim, folio: folio, row: row, column: column, to: &side)
        }
        return side
    }

    private func addMarks(round r: CGRect, folio: Folio, row: Int, column: Int, to side: inout Side) {
        let o = Self.markOffset
        // Between two spreads a mark stops as far short of the next one.
        let between = Self.margin - 2 * o
        func length(_ outside: Bool, _ room: CGFloat) -> CGFloat {
            outside ? min(Self.markLength, room - o) : between
        }
        let above = length(row == 0, room.y), below = length(row == rows - 1, room.y)
        let before = length(column == 0, room.x), after = length(column == columns - 1, room.x)
        let least: CGFloat = 2
        func upright(_ kind: Mark.Kind, _ x: CGFloat) {
            if above >= least {
                side.marks.append(Mark(kind: kind, from: CGPoint(x: x, y: r.maxY + o), to: CGPoint(x: x, y: r.maxY + o + above)))
            }
            if below >= least {
                side.marks.append(Mark(kind: kind, from: CGPoint(x: x, y: r.minY - o), to: CGPoint(x: x, y: r.minY - o - below)))
            }
        }
        if options.cropMarks {
            upright(.crop, r.minX)
            upright(.crop, r.maxX)
            for y in [r.minY, r.maxY] {
                if before >= least {
                    side.marks.append(Mark(kind: .crop, from: CGPoint(x: r.minX - o, y: y), to: CGPoint(x: r.minX - o - before, y: y)))
                }
                if after >= least {
                    side.marks.append(Mark(kind: .crop, from: CGPoint(x: r.maxX + o, y: y), to: CGPoint(x: r.maxX + o + after, y: y)))
                }
            }
        }
        if options.foldMarks { upright(.fold, r.midX) }
        // Between spreads there is only room for it when there are marks.
        let under = row == rows - 1 ? room.y : Self.gap(options)
        if options.labels && under >= o + Self.labelSize + 2 {
            let room = r.width / 2 - 16
            let part = "signature \(folio.signature + 1) of \(signatures.count) · sheet \(folio.nest + 1) of \(folio.count) · "
                + (side.isBack ? "back" : "front")
            let short = "\(folio.signature + 1)/\(signatures.count) · \(folio.nest + 1)/\(folio.count) · "
                + (side.isBack ? "back" : "front")
            for text in [book.name.isEmpty ? part : "\(book.name) · \(part)", part, short]
            where Self.labelWidth(text) <= room && PDFFile.canWrite(text) {
                // Below the paper past the crop line, where there is room.
                let clear = row == rows - 1 && under >= bleed + Self.labelSize + 4
                let down = bleed > 0 && clear ? bleed + 2 : o
                side.labels.append(Label(text: text, at: CGPoint(x: r.minX + 8, y: r.minY - down - Self.labelSize),
                                         onPaper: bleed > 0 && !clear))
                break
            }
        }
    }

    /// Helvetica runs a little over half its size to a letter.
    private static func labelWidth(_ text: String) -> CGFloat { CGFloat(text.count) * labelSize * 0.55 }
}

// MARK: - In words

extension SignatureOptions {
    /// A measure in the unit chosen, without it: inches to a ten
    /// thousandth, millimetres to a hundredth.
    static func number(_ points: Double, millimetres: Bool) -> String {
        let v = millimetres ? (points / millimetre * 100).rounded() / 100 : (points / 72 * 10000).rounded() / 10000
        return String(format: "%g", v)
    }

    static func size(_ s: CGSize, millimetres: Bool) -> String {
        // Whole sizes come out whole: a page is not made to a ten thousandth.
        func text(_ p: CGFloat) -> String {
            let v = Double(p) / (millimetres ? millimetre : 72)
            return String(format: "%g", (v * (millimetres ? 10 : 100)).rounded() / (millimetres ? 10 : 100))
        }
        return "\(text(s.width)) × \(text(s.height)) \(millimetres ? "mm" : "in")"
    }

    /// What was typed, in points (nil: not a number).
    static func points(_ text: String, millimetres: Bool) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "\u{2212}", with: "-")
        guard let v = Double(t), v.isFinite else { return nil }
        return v * (millimetres ? millimetre : 72)
    }
}

extension SignatureLayout {
    /// What will go wrong on paper, if anything.
    func warning(millimetres: Bool) -> String? {
        if !fits {
            let open = CGSize(width: 2 * page.width, height: page.height)
            let paper = options.paper == .custom ? "a \(SignatureOptions.size(sheet, millimetres: millimetres)) sheet" : options.paper.name
            return "The open pages are \(SignatureOptions.size(open, millimetres: millimetres)), too large for \(paper)."
        }
        if isTight {
            return "The pages come within \(SignatureOptions.number(12, millimetres: millimetres)) \(millimetres ? "mm" : "in") "
                + "of the sheet's edge, where many printers can't print."
        }
        return marksAreCut ? "There isn't room round the pages for all the marks." : nil
    }
}
