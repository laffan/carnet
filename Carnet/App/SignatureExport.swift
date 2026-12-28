// SignatureExport.swift
//
// Makes the PDF of a notebook's signatures. Every page is opened in turn on
// a canvas of its own, off the screen, exactly as the app opens it (its
// saved canvas, or its strokes redrawn), and read back at the canvas's full
// resolution; its two halves go straight into the file. The open drawing,
// its undo and its canvas are left alone, and nothing is written back to
// the library.

import MetalKit
import UIKit

final class SignatureExporter {
    enum Failure: Error {
        case noRenderer
        case unreadable(page: Int)
        case picture(page: Int)
        case file
    }

    /// How far along, 0 to 1, and the page being made (from 1; nil once
    /// the sheets are being laid out).
    var onProgress: ((Double, Int?) -> Void)?
    /// The finished file, or what went wrong. Not called once cancelled.
    var onDone: ((Result<URL, Error>) -> Void)?

    private let library: DocumentLibrary
    private let pages: [UUID]
    private let layout: SignatureLayout
    private let renderer: Renderer
    private let view: MTKView
    private let url: URL
    private var pdf: SignaturePDF?
    private let writing = DispatchQueue(label: "io.natelaffan.carnetpaint.signatures", qos: .userInitiated)
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    /// What is made one after another: every spread, then the bare paper
    /// of the first and last pages where they are printed with it.
    private enum Step: Equatable {
        case spread(Int)
        case bare(last: Bool)
    }
    private var steps: [Step] = []
    private var at = 0
    /// Grows with every page started and on cancelling, so a page's
    /// late answer is known for what it is.
    private var turn = 0
    private var opened = false
    private var asked = false
    private var storing = false
    private var paused = false
    private var finished = false
    /// The first and last spreads as they were read, for the bare pages.
    private var firstSpread: StrokeDocument?
    private var lastSpread: StrokeDocument?
    private var keptAwake = false

    init(library: DocumentLibrary, notebook: DocumentLibrary.Notebook, layout: SignatureLayout, device: MTLDevice) throws {
        guard let r = Renderer(device: device), r.setupError == nil else { throw Failure.noRenderer }
        self.library = library
        self.layout = layout
        pages = notebook.pages
        renderer = r
        r.offscreen = true
        view = MTKView(frame: .zero, device: device)
        view.isPaused = true
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: 64, height: 64)
        let safe = notebook.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe.isEmpty ? "Notebook" : safe) signatures.pdf")
        steps = pages.indices.map { Step.spread($0) }
        if layout.options.backgroundTexture && !pages.isEmpty { steps += [.bare(last: false), .bare(last: true)] }
    }

    deinit {
        timer?.invalidate()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func start() {
        do {
            pdf = try SignaturePDF(layout: layout, url: url, profile: ImageExport.profile)
        } catch {
            finish(.failure(Failure.file))
            return
        }
        // A long notebook takes a while; the GPU can't be used once the
        // app is in the background, so the page under way is started again
        // when it comes back.
        keptAwake = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        let centre = NotificationCenter.default
        observers = [
            centre.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.paused = true
            },
            centre.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self = self, self.paused else { return }
                self.paused = false
                if !self.finished && !self.storing { self.begin() }
            },
        ]
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        begin()
    }

    /// Stops, and leaves nothing behind.
    func cancel() {
        guard !finished else { return }
        close()
        let file = url
        // After anything still being written.
        writing.async { [pdf] in
            _ = pdf
            try? FileManager.default.removeItem(at: file)
        }
        pdf = nil
    }

    private func close() {
        finished = true
        turn += 1
        timer?.invalidate()
        timer = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        UIApplication.shared.isIdleTimerDisabled = keptAwake
    }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        if case .failure = result { cancel() } else { close() }
        onDone?(result)
    }

    // MARK: A page at a time

    private var pageNumber: Int? {
        guard at < steps.count, case .spread(let k) = steps[at] else { return nil }
        return k + 1
    }

    /// The step under way is `part` done.
    private func report(_ part: Double) {
        onProgress?((Double(at) + min(max(part, 0), 1)) / Double(steps.count + 1), pageNumber)
    }

    /// Starts the step at `at` (again, after a time in the background).
    private func begin() {
        turn += 1
        opened = false
        asked = false
        storing = false
        guard at < steps.count else { layOut(); return }
        report(0)
        let turn = self.turn
        switch steps[at] {
        case .spread(let k):
            library.open(pages[k], progress: { [weak self] p in
                guard let self = self, self.turn == turn else { return }
                self.report(0.2 * p)
            }, completion: { [weak self] doc, canvas in
                guard let self = self, self.turn == turn else { return }
                guard let doc = doc else { self.finish(.failure(Failure.unreadable(page: k + 1))); return }
                if k == 0 { self.firstSpread = Self.bare(like: doc) }
                if k == self.pages.count - 1 { self.lastSpread = Self.bare(like: doc) }
                self.renderer.onRedrawProgress = { [weak self] p in
                    if let p = p { self?.report(0.2 + 0.7 * p) }
                }
                self.renderer.open(doc, snapshot: canvas)
                self.opened = true
            })
        case .bare(let last):
            guard let doc = last ? lastSpread : firstSpread else { next(); return }
            if last, let first = firstSpread, first.surface == doc.surface, first.canvasSize == doc.canvasSize {
                // The same paper: the first page's does for both.
                share()
                return
            }
            renderer.load(doc)
            opened = true
        }
    }

    /// An empty page of the same size and paper.
    private static func bare(like doc: StrokeDocument) -> StrokeDocument {
        StrokeDocument(name: "", size: doc.size, scale: doc.scale, surface: doc.currentSurface)
    }

    /// One refresh of the canvas off the screen.
    private func tick() {
        guard opened, !paused, !finished else { return }
        renderer.draw(in: view)
        guard !asked, !renderer.hasPendingLoad, !renderer.isRedrawing else { return }
        asked = true
        let turn = self.turn
        renderer.pixels(clear: !layout.options.backgroundTexture) { [weak self] pixels, w, h in
            let halves = pixels.flatMap { ImageExport.encodeHalves($0.contents(), width: w, height: h) }
            DispatchQueue.main.async { self?.store(halves, turn: turn) }
        }
    }

    private func store(_ halves: (left: Data, right: Data)?, turn: Int) {
        guard self.turn == turn, !paused, let pdf = pdf else { return }
        opened = false
        guard let halves = halves else { finish(.failure(Failure.picture(page: pageNumber ?? 1))); return }
        report(0.95)
        storing = true
        let step = steps[at]
        write { [layout] in
            switch step {
            case .spread(let k):
                try pdf.add(halves.left, for: .spread(k, right: false))
                try pdf.add(halves.right, for: .spread(k, right: true))
            case .bare(let last):
                // Both halves of the first, which may do for the last too.
                for right in [false, true] where !last || layout.blanks.contains(.blank(last: true, right: right)) {
                    try pdf.add(right ? halves.right : halves.left, for: .blank(last: last, right: right))
                }
            }
        }
    }

    private func share() {
        guard let pdf = pdf else { return }
        storing = true
        write {
            for right in [false, true] { pdf.share(.blank(last: false, right: right), with: .blank(last: true, right: right)) }
        }
    }

    /// Writes to the file in the background, then goes on.
    private func write(_ work: @escaping () throws -> Void) {
        let turn = self.turn
        writing.async {
            let ok: Bool
            do { try work(); ok = true } catch { ok = false }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.turn == turn else { return }
                if ok { self.next() } else { self.finish(.failure(Failure.file)) }
            }
        }
    }

    private func next() {
        at += 1
        begin()
    }

    /// Every picture is in: the sheets.
    private func layOut() {
        guard let pdf = pdf else { return }
        report(0)
        storing = true
        let turn = self.turn
        let file = url
        writing.async {
            let ok: Bool
            do { try pdf.finish(); ok = true } catch { ok = false }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.turn == turn else { return }
                self.finish(ok ? .success(file) : .failure(Failure.file))
            }
        }
    }
}
