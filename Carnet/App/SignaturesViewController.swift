// SignaturesViewController.swift
//
// Export > Signatures: a notebook as a PDF of folded signatures to print,
// fold and sew. The options are down the left; on the right is each printed
// sheet as it will come out, front and back, with the pages' own pictures
// and the edge the printer flips it on. Export renders every page at its
// canvas's full resolution (SignatureExport.swift) and shares the file. The
// options are kept between launches, for every notebook.

import MetalKit
import UIKit

final class SignaturesViewController: UIViewController {
    /// Sees that everything drawn is saved and that a page's canvas has
    /// room beside what the app has open, putting that away if it must:
    /// calls back with whether it has.
    var makeRoom: ((_ width: Int, _ height: Int, _ then: @escaping (Bool) -> Void) -> Void)?
    /// Gone from the screen: what makeRoom put away can come back.
    var onClosed: (() -> Void)?

    private let library: DocumentLibrary
    private let notebook: DocumentLibrary.Notebook
    private let device: MTLDevice
    private let book: SignatureLayout.Book
    private var options: SignatureOptions { didSet { if options != oldValue { optionsChanged() } } }
    private var layout: SignatureLayout
    private var millimetres: Bool
    /// The side shown: each sheet's front, then its back.
    private var shown = 0
    private var exporter: SignatureExporter?
    /// What the preview shows of each spread, and those being read: each
    /// with a number of its own, so one read from an old picture is known.
    private var pictures: [Int: SheetPreview.Picture] = [:]
    private var reading: [Int: Int] = [:]
    private var reads = 0

    private static let optionsKey = "SignatureOptions"
    private static let millimetresKey = "SignatureMillimetres"
    /// Narrower than this, the options go under the sheet.
    private static let sideBySide: CGFloat = 700
    /// Room at the options' right, inside what scrolls: a switch is drawn a
    /// little wider than the space it takes, and scrolling cuts it off.
    private static let formInset: CGFloat = 8

    private let columns = UIStackView()
    private let scroll = UIScrollView()
    private let form = UIStackView()
    private let right = UIStackView()
    private let preview = SheetPreview()
    private let sideLabel = UILabel()
    private let backButton = UIButton(type: .system)
    private let forwardButton = UIButton(type: .system)
    private let warningLabel = UILabel()
    private let progressRow = UIStackView()
    private let progressBar = UIProgressView(progressViewStyle: .default)
    private let progressLabel = UILabel()

    private let unitControl = UISegmentedControl(items: ["in", "mm"])
    private let pagesButton = UIButton(type: .system)
    private let paperButton = UIButton(type: .system)
    private let widthField = UITextField()
    private let heightField = UITextField()
    private var customRow: UIView?
    private let orientationControl = UISegmentedControl(items: ["Auto", "Portrait", "Landscape"])
    private let sizingControl = UISegmentedControl(items: ["Actual", "Fit", "%"])
    private let percentField = UITextField()
    private var percentRow: UIView?
    private let fillSwitch = UISwitch()
    private var fillRow: UIView?
    private let textureSwitch = UISwitch()
    private let cropSwitch = UISwitch()
    private let foldSwitch = UISwitch()
    private let labelSwitch = UISwitch()
    private let creepSwitch = UISwitch()
    private let creepField = UITextField()
    private var creepRow: UIView?
    private let flipControl = UISegmentedControl(items: ["Short edge", "Long edge"])
    private let offsetXField = UITextField()
    private let offsetYField = UITextField()
    private let testPageButton = UIButton(type: .system)
    private var unitLabels: [UILabel] = []

    /// `screenPixelsPerInch`: what a page made to the screen's size, with
    /// no dpi of its own, prints at.
    init(library: DocumentLibrary, notebook: DocumentLibrary.Notebook, device: MTLDevice, screenPixelsPerInch: Float) {
        self.library = library
        self.notebook = notebook
        self.device = device
        let perInch = CGFloat(notebook.dpi.flatMap { $0 > 0 ? $0 : nil } ?? screenPixelsPerInch)
        book = SignatureLayout.Book(name: notebook.name, spreads: notebook.pages.count,
                                    page: CGSize(width: CGFloat(notebook.width) / 2 / perInch * 72,
                                                 height: CGFloat(notebook.height) / perInch * 72))
        let metric = Locale.current.measurementSystem == .metric
        let defaults = UserDefaults.standard
        millimetres = defaults.object(forKey: Self.millimetresKey) as? Bool
            ?? notebook.centimetres ?? (notebook.dpi == nil && metric)
        if let data = defaults.data(forKey: Self.optionsKey), let kept = try? JSONDecoder().decode(SignatureOptions.self, from: data) {
            options = kept
        } else {
            var o = SignatureOptions()
            // Letter where it is sold, A4 everywhere else.
            let letter: Set<String> = ["US", "CA", "MX", "PH", "CL", "CO", "VE", "GT", "CR", "PA", "DO", "PR"]
            o.paper = letter.contains(Locale.current.region?.identifier ?? "US") ? .letter : .a4
            options = o
        }
        layout = SignatureLayout(options: options, book: book)
        super.init(nibName: nil, bundle: nil)
        title = "Signatures"
        preferredContentSize = CGSize(width: 900, height: 680)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Layout

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
            self?.cancelTapped()
        }, menu: nil)
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Export PDF", image: nil, primaryAction: UIAction { [weak self] _ in
            self?.exportTapped()
        }, menu: nil)
        navigationItem.rightBarButtonItem?.style = .done

        makeControls()
        buildForm()

        preview.picture = { [weak self] k in self?.picture(k) }
        preview.isAccessibilityElement = true
        preview.setContentHuggingPriority(.defaultLow, for: .vertical)
        preview.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        backButton.setImage(UIImage(systemName: "chevron.left"), for: .normal)
        backButton.accessibilityLabel = "Previous side"
        backButton.addAction(UIAction { [weak self] _ in self?.step(-1) }, for: .touchUpInside)
        forwardButton.setImage(UIImage(systemName: "chevron.right"), for: .normal)
        forwardButton.accessibilityLabel = "Next side"
        forwardButton.addAction(UIAction { [weak self] _ in self?.step(1) }, for: .touchUpInside)
        for b in [backButton, forwardButton] {
            b.widthAnchor.constraint(equalToConstant: 44).isActive = true
            b.heightAnchor.constraint(equalToConstant: 36).isActive = true
        }
        sideLabel.font = .preferredFont(forTextStyle: .subheadline)
        sideLabel.textAlignment = .center
        let pager = UIStackView(arrangedSubviews: [backButton, sideLabel, forwardButton])
        pager.alignment = .center
        warningLabel.numberOfLines = 0
        warningLabel.font = .preferredFont(forTextStyle: .footnote)
        warningLabel.textColor = .systemRed
        warningLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        progressLabel.font = .preferredFont(forTextStyle: .footnote)
        progressLabel.textColor = .secondaryLabel
        progressRow.axis = .vertical
        progressRow.spacing = 6
        progressRow.addArrangedSubview(progressLabel)
        progressRow.addArrangedSubview(progressBar)
        progressRow.isHidden = true

        for v in [preview, pager, warningLabel, progressRow] { right.addArrangedSubview(v) }
        right.axis = .vertical
        right.spacing = 10

        scroll.addSubview(form)
        scroll.alwaysBounceVertical = true
        scroll.keyboardDismissMode = .interactive
        form.translatesAutoresizingMaskIntoConstraints = false
        columns.spacing = 24 - Self.formInset
        columns.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(columns)
        let g = view.safeAreaLayoutGuide
        let c = scroll.contentLayoutGuide
        NSLayoutConstraint.activate([
            columns.topAnchor.constraint(equalTo: g.topAnchor, constant: 12),
            columns.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 20),
            columns.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -20),
            // Up above the keyboard while a size is typed.
            columns.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -12),
            form.topAnchor.constraint(equalTo: c.topAnchor),
            form.leadingAnchor.constraint(equalTo: c.leadingAnchor),
            form.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -Self.formInset),
            form.bottomAnchor.constraint(equalTo: c.bottomAnchor, constant: -12),
            form.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -Self.formInset),
        ])
        arrange(sideBySide: true)
        showOptions()
        optionsChanged()
    }

    private var isSideBySide: Bool?
    private var arrangement: [NSLayoutConstraint] = []

    /// The options beside the sheet, or under it in a narrow window.
    private func arrange(sideBySide: Bool) {
        guard isSideBySide != sideBySide else { return }
        isSideBySide = sideBySide
        NSLayoutConstraint.deactivate(arrangement)
        for v in columns.arrangedSubviews { v.removeFromSuperview() }
        columns.axis = sideBySide ? .horizontal : .vertical
        for v in sideBySide ? [scroll, right] : [right, scroll] { columns.addArrangedSubview(v) }
        arrangement = sideBySide ? [scroll.widthAnchor.constraint(equalToConstant: 360 + Self.formInset)]
            : [right.heightAnchor.constraint(equalTo: columns.heightAnchor, multiplier: 0.5)]
        NSLayoutConstraint.activate(arrangement)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        arrange(sideBySide: view.bounds.width >= Self.sideBySide)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Not when only covered by the share sheet.
        guard isBeingDismissed || navigationController?.isBeingDismissed == true else { return }
        exporter?.cancel()
        exporter = nil
        onClosed?()
    }

    private func makeControls() {
        /// In the units chosen, or always in millimetres.
        func number(_ f: UITextField, _ name: String, alwaysMillimetres: Bool = false, _ changed: @escaping (Double) -> Void) {
            f.borderStyle = .roundedRect
            f.keyboardType = .numbersAndPunctuation
            f.returnKeyType = .done
            f.textAlignment = .right
            f.font = .monospacedDigitSystemFont(ofSize: 16, weight: .regular)
            f.accessibilityLabel = name
            f.widthAnchor.constraint(equalToConstant: 76).isActive = true
            f.addAction(UIAction { [weak self, weak f] _ in
                guard let self = self,
                      let v = SignatureOptions.points(f?.text ?? "", millimetres: alwaysMillimetres || self.millimetres) else { return }
                changed(v)
            }, for: .editingChanged)
            // Back to what is in use, if it can't be read.
            f.addAction(UIAction { [weak self] _ in self?.showNumbers() }, for: .editingDidEnd)
            f.addAction(UIAction { [weak f] _ in f?.resignFirstResponder() }, for: .editingDidEndOnExit)
        }
        number(widthField, "Sheet width") { [weak self] v in if v >= 36 && v <= 14400 { self?.options.customWidth = v } }
        number(heightField, "Sheet height") { [weak self] v in if v >= 36 && v <= 14400 { self?.options.customHeight = v } }
        number(creepField, "Creep per sheet") { [weak self] v in if v >= 0 && v <= 36 { self?.options.creepPerSheet = v } }
        number(offsetXField, "Duplex offset X, millimetres", alwaysMillimetres: true) { [weak self] v in
            if abs(v) <= 144 { self?.options.duplexOffsetX = v }
        }
        number(offsetYField, "Duplex offset Y, millimetres", alwaysMillimetres: true) { [weak self] v in
            if abs(v) <= 144 { self?.options.duplexOffsetY = v }
        }
        number(percentField, "Per cent of the notebook's size") { _ in }
        percentField.addAction(UIAction { [weak self] _ in
            guard let self = self, let v = Double((self.percentField.text ?? "").replacingOccurrences(of: ",", with: ".")),
                  v >= 5, v <= 1000 else { return }
            self.options.percent = v
        }, for: .editingChanged)

        func menu(_ b: UIButton, _ name: String) {
            b.configuration = .gray()
            b.showsMenuAsPrimaryAction = true
            b.accessibilityLabel = name
            b.setContentHuggingPriority(.required, for: .horizontal)
        }
        menu(pagesButton, "Pages in a signature")
        menu(paperButton, "Paper")

        for (s, name) in [(fillSwitch, "Fill the sheet"), (textureSwitch, "Background texture"), (cropSwitch, "Crop marks"),
                          (foldSwitch, "Fold marks"), (labelSwitch, "Sheet labels"), (creepSwitch, "Creep compensation")] {
            s.accessibilityLabel = name
        }
        fillSwitch.addAction(UIAction { [weak self] _ in self.map { $0.options.fillSheet = $0.fillSwitch.isOn } }, for: .valueChanged)
        textureSwitch.addAction(UIAction { [weak self] _ in self.map { $0.options.backgroundTexture = $0.textureSwitch.isOn } }, for: .valueChanged)
        cropSwitch.addAction(UIAction { [weak self] _ in self.map { $0.options.cropMarks = $0.cropSwitch.isOn } }, for: .valueChanged)
        foldSwitch.addAction(UIAction { [weak self] _ in self.map { $0.options.foldMarks = $0.foldSwitch.isOn } }, for: .valueChanged)
        labelSwitch.addAction(UIAction { [weak self] _ in self.map { $0.options.labels = $0.labelSwitch.isOn } }, for: .valueChanged)
        creepSwitch.addAction(UIAction { [weak self] _ in self.map { $0.options.creep = $0.creepSwitch.isOn } }, for: .valueChanged)

        unitControl.accessibilityLabel = "Units"
        unitControl.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.view.endEditing(true)
            self.millimetres = self.unitControl.selectedSegmentIndex == 1
            UserDefaults.standard.set(self.millimetres, forKey: Self.millimetresKey)
            self.showOptions()
            self.showWarning()
        }, for: .valueChanged)
        orientationControl.accessibilityLabel = "Sheet"
        orientationControl.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.options.orientation = SignatureOptions.Orientation(rawValue: self.orientationControl.selectedSegmentIndex) ?? .auto
        }, for: .valueChanged)
        sizingControl.accessibilityLabel = "Printed size"
        sizingControl.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.options.sizing = SignatureOptions.Sizing(rawValue: self.sizingControl.selectedSegmentIndex) ?? .actual
        }, for: .valueChanged)
        testPageButton.configuration = .gray()
        testPageButton.configuration?.title = "Print Duplex Test Page"
        testPageButton.addAction(UIAction { [weak self] _ in self?.testPageTapped() }, for: .touchUpInside)
        flipControl.accessibilityLabel = "Flip on"
        flipControl.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            let edge = SignatureOptions.Edge(rawValue: self.flipControl.selectedSegmentIndex) ?? .short
            // The usual edge follows the sheet when it is turned.
            self.options.turnEdge = edge == self.layout.naturalEdge ? nil : edge
        }, for: .valueChanged)
    }

    private func buildForm() {
        func label(_ text: String, _ style: UIFont.TextStyle, _ color: UIColor) -> UILabel {
            let l = UILabel()
            l.text = text
            l.font = .preferredFont(forTextStyle: style)
            l.textColor = color
            l.numberOfLines = 0
            return l
        }
        func unit() -> UILabel {
            let l = label("", .body, .secondaryLabel)
            l.setContentHuggingPriority(.required, for: .horizontal)
            unitLabels.append(l)
            return l
        }
        /// A name at the left, its controls at the right.
        func row(_ name: String, _ controls: UIView...) -> UIView {
            let words = label(name, .body, .label)
            words.setContentHuggingPriority(.defaultLow, for: .horizontal)
            for c in controls {
                c.setContentHuggingPriority(.required, for: .horizontal)
                c.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            let r = UIStackView(arrangedSubviews: [words] + controls)
            r.spacing = 8
            r.alignment = .center
            return r
        }
        /// A stack of its own, so the room under it stays when its last row
        /// is hidden.
        func section(_ name: String, _ rows: [UIView]) {
            let head = label(name, .headline, .label)
            let s = UIStackView(arrangedSubviews: [head] + rows)
            s.axis = .vertical
            s.spacing = 12
            s.setCustomSpacing(8, after: head)
            form.addArrangedSubview(s)
        }
        form.axis = .vertical
        form.spacing = 22

        section("Signatures", [row("Pages in each", pagesButton)])

        let custom = row("Width × height", widthField, label("×", .body, .secondaryLabel), heightField, unit())
        customRow = custom
        section("Sheet", [row("Paper", paperButton, unitControl), custom, orientationControl])

        let percent = row("Per cent of the notebook's size", percentField)
        percentRow = percent
        let fill = row("Fill the sheet", fillSwitch)
        fillRow = fill
        section("Pages", [sizingControl, percent, fill, row("Background texture", textureSwitch)])

        section("Marks", [row("Crop marks", cropSwitch), row("Fold marks", foldSwitch), row("Sheet labels", labelSwitch)])

        let each = row("Per sheet", creepField, unit())
        creepRow = each
        section("Creep", [row("Creep compensation", creepSwitch), each])

        // As printfold has it, and in millimetres whatever the units.
        func offset(_ axis: String, _ field: UITextField) -> UIView {
            let r = UIStackView(arrangedSubviews: [label(axis, .body, .label), field, label("mm", .body, .secondaryLabel)])
            r.spacing = 8
            r.alignment = .center
            return r
        }
        let offsets = UIStackView(arrangedSubviews: [offset("X", offsetXField), offset("Y", offsetYField), UIView()])
        offsets.spacing = 24
        let test = UIStackView(arrangedSubviews: [testPageButton, UIView()])
        section("Printer", [row("Flip on", flipControl), label("Duplex offset", .body, .label), offsets, test])
    }

    // MARK: Options

    private func optionsChanged() {
        if let data = try? JSONEncoder().encode(options) { UserDefaults.standard.set(data, forKey: Self.optionsKey) }
        layout = SignatureLayout(options: options, book: book)
        guard isViewLoaded else { return }
        shown = min(shown, layout.sheetCount * 2 - 1)
        customRow?.isHidden = options.paper != .custom
        percentRow?.isHidden = options.sizing != .percent
        fillRow?.isHidden = options.sizing == .fit
        creepRow?.isHidden = !options.creep
        flipControl.selectedSegmentIndex = layout.turnEdge.rawValue
        updateMenus()
        navigationItem.rightBarButtonItem?.isEnabled = layout.fits && exporter == nil
        showSide()
        showWarning()
    }

    /// Every control as the options are.
    private func showOptions() {
        unitControl.selectedSegmentIndex = millimetres ? 1 : 0
        for l in unitLabels { l.text = millimetres ? "mm" : "in" }
        orientationControl.selectedSegmentIndex = options.orientation.rawValue
        sizingControl.selectedSegmentIndex = options.sizing.rawValue
        flipControl.selectedSegmentIndex = layout.turnEdge.rawValue
        fillSwitch.isOn = options.fillSheet
        textureSwitch.isOn = options.backgroundTexture
        cropSwitch.isOn = options.cropMarks
        foldSwitch.isOn = options.foldMarks
        labelSwitch.isOn = options.labels
        creepSwitch.isOn = options.creep
        updateMenus()
        showNumbers()
    }

    private func showNumbers() {
        func show(_ f: UITextField, _ v: Double, alwaysMillimetres: Bool = false) {
            if !f.isFirstResponder { f.text = SignatureOptions.number(v, millimetres: alwaysMillimetres || millimetres) }
        }
        show(widthField, options.customWidth)
        show(heightField, options.customHeight)
        show(creepField, options.creepPerSheet)
        show(offsetXField, options.duplexOffsetX, alwaysMillimetres: true)
        show(offsetYField, options.duplexOffsetY, alwaysMillimetres: true)
        if !percentField.isFirstResponder { percentField.text = String(format: "%g", options.percent) }
    }

    private static func signatureName(_ n: Int) -> String { n == 0 ? "All in one" : "\(n)" }

    private func updateMenus() {
        pagesButton.configuration?.title = Self.signatureName(options.pagesPerSignature)
        pagesButton.menu = UIMenu(children: SignatureOptions.signatureSizes.map { n in
            let sheets = n / 4
            return UIAction(title: Self.signatureName(n), subtitle: n == 0 ? nil : "\(sheets) folded sheet\(sheets == 1 ? "" : "s")",
                            state: n == options.pagesPerSignature ? .on : .off) { [weak self] _ in
                self?.options.pagesPerSignature = n
            }
        })
        paperButton.configuration?.title = options.paper.name
        paperButton.menu = UIMenu(children: SignatureOptions.Paper.allCases.map { p in
            UIAction(title: p.name, subtitle: p.size.map { SignatureOptions.size($0, millimetres: millimetres) },
                     state: p == options.paper ? .on : .off) { [weak self] _ in self?.options.paper = p }
        })
    }

    // MARK: The sheet

    private func step(_ by: Int) {
        shown = min(max(shown + by, 0), layout.sheetCount * 2 - 1)
        showSide()
    }

    private func showSide() {
        let back = shown % 2 == 1
        preview.showsPaper = options.backgroundTexture
        preview.marksLieOnPaper = layout.bleed > 0
        preview.show(layout.side(shown / 2, back: back), of: layout)
        sideLabel.text = "Sheet \(shown / 2 + 1) of \(layout.sheetCount), \(back ? "back" : "front")"
        preview.accessibilityLabel = "\(sideLabel.text ?? ""), flips on the \(layout.turnEdge == .long ? "long" : "short") edge"
        backButton.isEnabled = shown > 0
        forwardButton.isEnabled = shown < layout.sheetCount * 2 - 1
    }

    private func showWarning() {
        warningLabel.text = layout.warning(millimetres: millimetres)
        warningLabel.isHidden = warningLabel.text == nil || exporter != nil || isPreparing
    }

    /// A spread's picture, with its paper and without (nil while it is
    /// being read).
    private func picture(_ k: Int) -> SheetPreview.Picture? {
        if let p = pictures[k] { return p }
        guard notebook.pages.indices.contains(k), reading[k] == nil else { return nil }
        reads += 1
        let number = reads
        reading[k] = number
        library.thumbnailAndPaper(notebook.pages[k]) { image, surface in
            let made = Self.picture(image, surface)
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.reading[k] == number else { return }
                self.reading[k] = nil
                self.pictures[k] = made
                self.preview.setNeedsDisplay()
            }
        }
        return nil
    }

    private static func picture(_ image: UIImage?, _ surface: SurfaceKind?) -> SheetPreview.Picture {
        guard let surface = surface else { return .init(whole: image, marks: image, paper: .white) }
        let stock = PaperPresets.paperColor(surface)
        guard let cg = image?.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            return .init(whole: image, marks: image, paper: stock)
        }
        c.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard let pixels = c.data?.assumingMemoryBound(to: UInt8.self) else { return .init(whole: image, marks: image, paper: stock) }
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        stock.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let pattern = surface.asCustom.pattern
        let bare = PaperLift(paper: SIMD3(Float(red), Float(green), Float(blue)),
                             pattern: pattern == .none ? .none : pattern == .dot ? .dots : .lines, dark: surface.dark)
            .lift(pixels, count: cg.width * cg.height)
        // The paper past the crop is one colour here: as its grain and
        // pattern look from afar, so the page's edge doesn't show.
        let paper = bare.map { UIColor(red: CGFloat($0.x), green: CGFloat($0.y), blue: CGFloat($0.z), alpha: 1) } ?? stock
        return .init(whole: image, marks: c.makeImage().map { UIImage(cgImage: $0) } ?? image, paper: paper)
    }

    /// A page's picture was made afresh.
    func pictureChanged(_ page: UUID) {
        guard let k = notebook.pages.firstIndex(of: page) else { return }
        pictures[k] = nil
        reading[k] = nil
        preview.setNeedsDisplay()
    }

    // MARK: Export

    /// Stops an export under way; otherwise closes.
    private func cancelTapped() {
        guard exporter != nil || isPreparing else { dismiss(animated: true); return }
        isPreparing = false
        exporter?.cancel()
        exportEnded()
    }

    private var isPreparing = false

    private func exportTapped() {
        guard exporter == nil, !isPreparing, layout.fits else { return }
        view.endEditing(true)
        isPreparing = true
        showExporting(true)
        progressLabel.text = "Preparing"
        progressBar.progress = 0
        // Its paper, printed too, is made a little larger than a page.
        let page = notebook.canvasSize
        let beyond = layout.bleedPixels(pageWidth: page.width / 2)
        let size = (width: page.width + 2 * beyond, height: page.height + 2 * beyond)
        let start: (Bool) -> Void = { [weak self] ready in
            guard let self = self, self.isPreparing else { return }
            self.isPreparing = false
            guard ready else {
                self.exportEnded()
                self.showFailure("There isn't enough memory to open the pages at their full size.")
                return
            }
            self.startExport()
        }
        if let make = makeRoom { make(size.width, size.height, start) } else { start(true) }
    }

    private func startExport() {
        let e: SignatureExporter
        do {
            e = try SignatureExporter(library: library, notebook: notebook, layout: layout, device: device)
        } catch {
            exportEnded()
            showFailure("The pages could not be drawn.")
            return
        }
        exporter = e
        let count = notebook.pages.count
        e.onProgress = { [weak self] p, page in
            self?.progressBar.progress = Float(p)
            self?.progressLabel.text = page.map { "Page \($0) of \(count)" } ?? "Laying out the sheets"
        }
        e.onDone = { [weak self] result in
            guard let self = self else { return }
            self.exportEnded()
            switch result {
            case .success(let url): self.share(url, from: self.navigationItem.rightBarButtonItem)
            case .failure(let error): self.showFailure(Self.message(error))
            }
        }
        e.start()
    }

    private static func message(_ error: Error) -> String {
        switch error as? SignatureExporter.Failure {
        case .unreadable(let page)?: return "Page \(page) could not be read."
        case .picture(let page)?: return "Page \(page) could not be drawn at its full size."
        case .file?: return "The PDF could not be written. The iPad may be out of space."
        default: return "The pages could not be drawn."
        }
    }

    private func exportEnded() {
        exporter = nil
        showExporting(false)
    }

    private func showExporting(_ on: Bool) {
        form.isUserInteractionEnabled = !on
        form.alpha = on ? 0.4 : 1
        showWarning()
        progressRow.isHidden = !on
        navigationItem.rightBarButtonItem?.isEnabled = !on && layout.fits
        // Not swiped away with the export under way.
        isModalInPresentation = on
        navigationController?.isModalInPresentation = on
    }

    /// Print Duplex Test Page: a sheet to find the duplex offset with, shared as
    /// the signatures are, so that it is printed the same way.
    private func testPageTapped() {
        view.endEditing(true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("duplex-test-page.pdf")
        do {
            try SignaturePDF.writeTestPage(layout, to: url)
        } catch {
            showFailure("The test page could not be written. The iPad may be out of space.")
            return
        }
        share(url, from: testPageButton)
    }

    private func share(_ url: URL, from source: UIPopoverPresentationControllerSourceItem?) {
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        share.popoverPresentationController?.sourceItem = source
        present(share, animated: true)
    }

    private func showFailure(_ message: String) {
        let alert = UIAlertController(title: "Export failed", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

/// One side of a printed sheet, drawn to fit: its pages' pictures, the page
/// numbers they have in the book, and the marks. Only what prints is drawn
/// on it, but for the numbers: no lines round the pages or at the folds.
final class SheetPreview: UIView {
    /// A spread as its page strip shows it, the same without its paper,
    /// and the paper's colour.
    struct Picture {
        var whole: UIImage?
        var marks: UIImage?
        var paper: UIColor
    }
    /// By its place in the notebook from 0.
    var picture: ((Int) -> Picture?)?
    var showsPaper = false
    /// Marks have white round them, as they are printed on paper.
    var marksLieOnPaper = false
    private var layout: SignatureLayout?
    private var side: SignatureLayout.Side?
    private var sheet = CGSize(width: 612, height: 792)
    /// The sheet's edges that are named: one short and one long, one of
    /// them the one the printer flips it on.
    private var edges: [(edge: SignatureLayout.SheetEdge, kind: SignatureOptions.Edge, flips: Bool)] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ side: SignatureLayout.Side, of layout: SignatureLayout) {
        self.side = side
        self.layout = layout
        sheet = layout.sheet
        let flips = layout.turningEdge(back: side.isBack)
        let named: [SignatureLayout.SheetEdge] = side.isBack ? [.right, .bottom] : [.left, .top]
        edges = named.map { ($0, layout.kind(of: $0), $0 == flips) }
        setNeedsDisplay()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        // Room for the edges' names on every side, so the sheet stays put
        // from its front to its back.
        let box = bounds.insetBy(dx: 26, dy: 26)
        guard let side = side, let c = UIGraphicsGetCurrentContext(), box.width > 0, box.height > 0,
              sheet.width > 0, sheet.height > 0 else { return }
        let s = min(box.width / sheet.width, box.height / sheet.height)
        let paper = CGRect(x: box.midX - sheet.width * s / 2, y: box.midY - sheet.height * s / 2,
                           width: sheet.width * s, height: sheet.height * s)
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: 1), blur: 5, color: UIColor(white: 0, alpha: 0.35).cgColor)
        c.setFillColor(gray: 1, alpha: 1)
        c.fill(paper)
        c.restoreGState()

        c.saveGState()
        c.clip(to: paper)
        // The sheet's measures start at its bottom left; the whole side may
        // be turned half round on it.
        c.translateBy(x: paper.minX, y: paper.minY)
        if side.turned {
            c.translateBy(x: paper.width, y: paper.height)
            c.rotate(by: .pi)
        }
        c.translateBy(x: side.shift.x * s, y: -side.shift.y * s)
        func place(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * s, y: (sheet.height - p.y) * s) }
        func place(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX * s, y: (sheet.height - r.maxY) * s, width: r.width * s, height: r.height * s)
        }
        if showsPaper {
            for p in side.pages {
                guard let k = layout?.spread(under: p.picture), let paper = picture?(k)?.paper else { continue }
                var r = place(p.paper)
                // Under the right-hand page too, or a line shows between.
                if p.page % 2 == 0 { r.size.width += 1 }
                c.setFillColor(paper.cgColor)
                c.fill(r)
            }
        }
        for p in side.pages {
            let r = place(p.rect)
            var hasPicture = false
            if case .spread(let k, let right) = p.picture, let shown = picture?(k), let image = showsPaper ? shown.whole : shown.marks {
                // Half of the spread's picture: all of it, with the rest cut off.
                c.saveGState()
                c.clip(to: r)
                image.draw(in: CGRect(x: right ? r.minX - r.width : r.minX, y: r.minY, width: 2 * r.width, height: r.height))
                c.restoreGState()
                hasPicture = true
            }
            drawNumber(p.page, in: r, over: hasPicture)
        }
        for halo in marksLieOnPaper ? [true, false] : [false] {
            for m in side.marks {
                c.setStrokeColor(gray: halo ? 1 : m.kind == .crop ? 0 : 0.5, alpha: 1)
                c.setLineWidth(halo ? 1.5 : 0.5)
                c.setLineDash(phase: 0, lengths: halo || m.kind == .crop ? [] : [2, 1.5])
                c.strokeLineSegments(between: [place(m.from), place(m.to)])
            }
        }
        let small: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: SignatureLayout.labelSize * s),
                                                    .foregroundColor: UIColor(white: 0.45, alpha: 1)]
        for l in side.labels {
            let at = place(l.at)
            let text = l.text as NSString
            let size = text.size(withAttributes: small)
            if l.onPaper {
                c.setFillColor(gray: 1, alpha: 1)
                c.fill(CGRect(x: at.x - s, y: at.y - size.height * 0.8, width: size.width + 2 * s, height: size.height))
            }
            text.draw(at: CGPoint(x: at.x, y: at.y - size.height * 0.8), withAttributes: small)
        }
        c.restoreGState()
        for e in edges { drawEdge(e.edge, e.kind, flips: e.flips, of: paper, in: c) }
    }

    /// An edge's name, along it outside the sheet, and a bar down the one
    /// the printer flips the sheet on.
    private func drawEdge(_ edge: SignatureLayout.SheetEdge, _ kind: SignatureOptions.Edge, flips: Bool, of paper: CGRect, in c: CGContext) {
        let text = (flips ? (kind == .long ? "Flip on long edge" : "Flip on short edge")
                          : (kind == .long ? "Long edge" : "Short edge")) as NSString
        let color: UIColor = flips ? tintColor : .secondaryLabel
        let style: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 12, weight: flips ? .semibold : .regular),
                                                    .foregroundColor: color]
        let size = text.size(withAttributes: style)
        let bar: CGFloat = 3, out = bar + 3 + size.height / 2
        let strip: CGRect, middle: CGPoint, turn: CGFloat
        switch edge {
        case .left:
            strip = CGRect(x: paper.minX - bar, y: paper.minY, width: bar, height: paper.height)
            middle = CGPoint(x: paper.minX - out, y: paper.midY)
            turn = -.pi / 2
        case .right:
            strip = CGRect(x: paper.maxX, y: paper.minY, width: bar, height: paper.height)
            middle = CGPoint(x: paper.maxX + out, y: paper.midY)
            turn = .pi / 2
        case .top:
            strip = CGRect(x: paper.minX, y: paper.minY - bar, width: paper.width, height: bar)
            middle = CGPoint(x: paper.midX, y: paper.minY - out)
            turn = 0
        case .bottom:
            strip = CGRect(x: paper.minX, y: paper.maxY, width: paper.width, height: bar)
            middle = CGPoint(x: paper.midX, y: paper.maxY + out)
            turn = 0
        }
        c.saveGState()
        if flips {
            c.setFillColor(color.cgColor)
            c.fill(strip)
        }
        c.translateBy(x: middle.x, y: middle.y)
        c.rotate(by: turn)
        text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2), withAttributes: style)
        c.restoreGState()
    }

    /// The page's number in the book, in the middle, on a disc where there
    /// is a picture under it.
    private func drawNumber(_ n: Int, in r: CGRect, over picture: Bool) {
        let size = min(max(min(r.width, r.height) * 0.16, 9), 22)
        let text = "\(n)" as NSString
        let style: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: size, weight: .semibold),
                                                    .foregroundColor: UIColor(white: 0.25, alpha: 1)]
        let t = text.size(withAttributes: style)
        let side = max(t.width, t.height) + size * 0.5
        if picture {
            UIColor(white: 1, alpha: 0.75).setFill()
            UIBezierPath(ovalIn: CGRect(x: r.midX - side / 2, y: r.midY - side / 2, width: side, height: side)).fill()
        }
        text.draw(at: CGPoint(x: r.midX - t.width / 2, y: r.midY - t.height / 2), withAttributes: style)
    }
}
