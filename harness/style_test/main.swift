// A placed piece's style written and read back (file version 15: copies
// turned, sized by an amount and tinted at random about a pivot), and the
// reach of copies so turned and sized.
import Foundation

func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok   " : "FAIL ") + what)
    if !ok { exit(1) }
}

let doc = StrokeDocument(name: "t", size: SIMD2<Float>(400, 300), scale: 1, surface: 0)
var g = PieceGrid(columns: -1...2, rows: 0...1, gap: SIMD2<Float>(0.2, 0.1))
g.rotates = true
g.scales = true
g.tinting = true
g.seed = 4321
g.scaleAmount = 0.35
g.pivot = SIMD2<Float>(0.125, -0.25)
g.tints = [SIMD3<Float>(1, 0.2, 0.1), SIMD3<Float>(0.1, 0.6, 1)]
let style = PieceStyle(hue: 0.1, tint: SIMD4<Float>(0.5, 0.5, 0.2, 0.4), grid: g)
doc.recordLift(outline: [SIMD2(10, 10), SIMD2(60, 10), SIMD2(60, 50)],
               to: Placement(center: SIMD2(100, 100), scale: 1, rotation: 0.3, style: style), time: 1)
let data = doc.encoded()
let back = try StrokeDocument.decode(data)
guard case .lift(_, let at, _, _, _)? = back.events.last else { check(false, "the lift comes back"); exit(1) }
let r = at.style.grid!
check(r.rotates && r.scales && r.tinting && r.seed == 4321, "flags and seed come back")
check(abs(r.scaleAmount - 0.35) < 1e-6, "Scale's amount comes back")
check(r.pivot == g.pivot, "the pivot comes back")
check(r.tints == g.tints, "the tints come back")
check(at.style == style, "the whole style comes back")
// The inverted tool's strokes (flag 16): written and read back, the old
// eraser (flag 2 alone) still read as the old eraser, and the file's
// version raised only when an inverted stroke is in it.
do {
    func sample(_ x: Float, _ t: Double) -> StylusSample {
        StylusSample(position: SIMD2(x, 40), force: 0.5, altitude: 1.2, azimuth: SIMD2(0, 1), timestamp: t)
    }
    let strokes = StrokeDocument(name: "e", size: SIMD2<Float>(200, 100), scale: 1, surface: 0)
    let old = RecordedTool(kind: .ink, radius: 8, load: 0.5, water: 0, presence: 0.5, color: SIMD3(0, 0, 0),
                           seed: 0.3, erase: true)
    strokes.beginStroke(tool: old, sample: sample(10, 0)); strokes.addSample(sample(40, 0.1)); strokes.endStroke()
    let plain = strokes.encoded()
    let version = { (d: Data) -> UInt32 in d.subdata(in: 4..<8).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
    check(version(plain) < 17, "no inverted stroke: the version older apps read")
    let inv = RecordedTool(kind: .marker, radius: 9, load: 0.85, water: 0, presence: 0, color: SIMD3(0, 0.3, 0),
                           seed: 0.4, erase: true, invert: true)
    strokes.beginStroke(tool: inv, sample: sample(10, 1)); strokes.addSample(sample(60, 1.1)); strokes.endStroke()
    let data = strokes.encoded()
    check(version(data) == 17, "an inverted stroke: version 17")
    let read = try StrokeDocument.decode(data)
    var tools: [RecordedTool] = []
    for e in read.events { if case .stroke(let s) = e { tools.append(s.tool) } }
    check(tools.count == 2 && tools[0].erase && !tools[0].invert, "the old eraser comes back as the old eraser")
    check(tools.count == 2 && tools[1].erase && tools[1].invert && tools[1].kind == .marker, "the inverted marker comes back inverted")
    check(!RecordedTool(kind: .pencil, radius: 2, load: 1, water: 0, presence: 0, color: .zero, seed: 0, invert: true).invert,
          "invert alone (not erasing) is not kept")
}
// Tint alone still makes a jittered grid; tints kept while Tint is off.
var t = PieceGrid(columns: 0...1, rows: 0...0, gap: .zero)
t.tints = [SIMD3<Float>(0, 0, 1)]
check(!t.isJittered, "tints with Tint off: no jitter")
t.tinting = true
t.seed = 7
check(t.isJittered && t.jitterCode == 28, "Tint alone jitters (seed * 4, no turn or size flags)")
// The reach: turned about an off-centre pivot reaches further on the far side.
var j = PieceGrid(columns: 0...1, rows: 0...0, gap: .zero)
j.rotates = true
let size = SIMD2<Float>(100, 50)
let mid = j.jitterReach(size: size)
let off = j.jitterReach(size: size, pivot: SIMD2<Float>(90, 25))
print("reach about the middle \(mid), about (90, 25) \(off)")
check(abs(mid - (Float(125).squareRoot() * 5 - 25)) < 1e-3, "about the middle: half the diagonal less half the short side")
check(off > mid, "about a pivot near one end, further")
j.rotates = false
j.scales = true
j.scaleAmount = 0.2
let sc = j.jitterReach(size: size)
check(abs(sc - 10) < 1e-3, "sized 20% about the middle: a tenth of the width past the box")
