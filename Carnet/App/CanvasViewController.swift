// CanvasViewController.swift
//
// Full-screen canvas with a bar on top:
//   ‹ (the drawings) | canvas settings | ☰ (Export, Clear, Replay), the
//   open/redraw progress and a notebook's pages (or a layered scrap's
//   layers, a dropdown: see LayersPanel.swift) on the left; the colour on
//   the right (a dot that opens the wheel, a strip of hue and lightness,
//   the saturation), with the colour history under it (or a palette, in a
//   tray joined to the palette button), tucked under the page's top edge
// and a sidebar on the left edge: Move, one icon per tool with the
// selected tool's settings in a tray joined under it (hold one and slide
// up or down to change it; the ink brush's include the dry time and Dry),
// and below them the saved presets (+ saves the current tool). Hold a
// preset to put the presets in order or delete it.
// Under the sidebar's buttons hangs a sheet of scratch paper, torn on
// three sides and cut by the screen's left edge, a canvas of its own: the Pencil tries colours on it, and a finger slides
// the sidebar with it (see buildScratchPaper).
// Two fingers slide the page on the screen (zoomed in, they move the
// view over it), or twist to turn the page (as a notebook turned on a
// desk); a two-finger tap undoes. Zoom, under Move, shows the page at 2x.
// Drawings save themselves a moment after each change (DocumentLibrary).

import ImageIO
import MetalKit
import simd
import UIKit
import UniformTypeIdentifiers
#if os(iOS)
import os
#endif

final class CanvasViewController: UIViewController {

    private struct ToolPrefs {
        var radius: Float
        var load: Float
        var water: Float = 0
        var presence: Float = 0.5
        var paintDensity: Float = 0.5
        /// Sponge outline: 0 = roughly round, 1 = roughly square, 2 = torn.
        var shape: Float = 0
        /// Sponge: the pattern kept from one press to the next, or nil.
        var keptSeed: Float?
        /// Pencil: a water-soluble lead.
        var soluble = false
        /// Marker: a chisel nib, following the Pencil's lean; otherwise the
        /// nib sits square across the stroke.
        var chisel = false
        /// Pencil: its grade's hardness (PencilGrade), 0 = 8B ... 1 = 6H.
        var hardness: Float = PencilGrade.defaultHardness
        var color: UIColor
    }

    private static let spongeShapes: [(name: String, symbol: String)] = [
        ("Round", "circle.fill"), ("Square", "square.fill"), ("Torn", "seal.fill"),
    ]

    private var renderer: Renderer?
    private var canvasView: CanvasView?
    /// The scratch paper in the sidebar (see buildScratchPaper).
    private var scratchRenderer: Renderer?
    private var scratchView: CanvasView?
    /// One finger on the scratch paper slides the sidebar.
    private var scratchPan: UIPanGestureRecognizer?
    /// The size (points) its torn edges were made for.
    private var scratchMaskSize: CGSize = .zero
    /// Which canvas each recent stroke went on, oldest first (true: the
    /// scratch paper), so Undo takes back the latest of either; and those
    /// Undo took back, for Redo.
    private var paintLog: [Bool] = []
    private var undonePaint: [Bool] = []
    /// The reference images over the canvas, their sidebar button, and how
    /// strongly they show.
    private let referenceOverlay = ReferenceOverlay()
    private var referencesButton = UIButton()
    private let referenceScrub = ScrubControl(title: "Opacity")
    /// Changes to the reference images, for Undo, and those it took back,
    /// for Redo (see changeReferences).
    private var referenceUndo: [ReferenceStep] = []
    private var referenceRedo: [ReferenceStep] = []
    /// Reference images deleted, whose pictures are kept while Undo could
    /// bring them back.
    private var droppedReferences: Set<UUID> = []
    /// The notebook or scrap they were last shown over.
    private var referencedItem: UUID?
    /// The Background tab's colour.
    private let backgroundWell = UIColorWell()

    private static let toolNames: [ToolKind: String] = [.ink: "Ink brush", .pencil: "Pencil", .oil: "Oil",
                                                        .sponge: "Sponge", .marker: "Marker",
                                                        .imported: "Imported brush"]
    /// The tools, top to bottom in the sidebar.
    private static let toolOrder: [ToolKind] = [.pencil, .ink, .marker, .oil, .sponge]
    /// The brush palette's buttons, one per tool.
    private var paletteButtons: [ToolKind: UIButton] = [:]
    /// The current tool inverted, picked with a double tap on the Pencil's
    /// barrel: every brush, exactly as it is set, takes marks away instead
    /// of laying them down (k_invert), whatever kind of mark they are.
    /// Choosing a tool goes back to drawing with it.
    private var erasing = false
    /// The brushes imported from Procreate, under the presets: each a tool
    /// button with a stroke of it (ToolArt.preview), all on one sheet of
    /// paper (PaperStrip), in the user's order; and the one the imported
    /// tool paints with.
    private let importedSection = BarView()
    private let importedList = JiggleList(axis: .vertical, inset: .zero)
    private var importedButtons: [String: UIButton] = [:]
    /// Their presets (+ in their settings), under them on a sheet of paper
    /// of their own: each a stroke of its brush at its size and opacity.
    private let importedPresetSection = BarView()
    private let importedPresetList = JiggleList(axis: .vertical, inset: .zero)
    private var importedPresetButtons: [(preset: ImportedBrushes.Preset, button: UIButton)] = []
    private var currentImportedTip: BrushTip?
    /// The Import Brush sheet, while it is up.
    private weak var importSheet: ImportBrushViewController?
    private var lastPencilTap: TimeInterval = 0
    /// What VoiceOver calls a tool while it is inverted.
    private static func eraseName(_ kind: ToolKind) -> String {
        "\(toolNames[kind] ?? "Tool"), inverted to erase"
    }
    private var canvasButton = UIButton()
    private var canvasSettings: CanvasSettingsViewController?
    /// The paper's tabs in the canvas settings, and its presets.
    private let paperControls = PaperControls()
    // The selected tool's settings, shown under its icon in the sidebar.
    /// An imported brush's name, over its settings.
    private let tipNameLabel = UILabel()
    private let sizeScrub = ScrubControl(title: "Size")
    private let loadScrub = ScrubControl(title: "Load")
    private let waterScrub = ScrubControl(title: "Water")
    private let presenceScrub = ScrubControl(title: "Presence")
    private let densityScrub = ScrubControl(title: "Density")
    /// Pencil: its grade, soft (8B) to hard (6H), in steps of one grade.
    private let gradeScrub = ScrubControl(title: "Grade")
    // Sponge: its outline, whether each press keeps the same pattern, and
    // washing it out.
    private let shapeButton = UIButton(type: .system)
    private let keepPatternButton = UIButton(type: .system)
    private let rinseButton = UIButton(type: .system)
    // Pencil: a water-soluble lead.
    private let solubleButton = UIButton(type: .system)
    // Marker: a chisel nib.
    private let chiselButton = UIButton(type: .system)
    // Ink: how long a typical stroke stays wet, and Dry (everything, now).
    private let dryTimeScrub = ScrubControl(title: "Dry time")
    private let dryButton = UIButton(type: .system)
    private static let dryTimeRange: ClosedRange<Float> = 1...120
    // The colour, at the right of the top bar: the dot (it opens the
    // wheel), a strip of hue and lightness, and the saturation.
    private let colorWell = ColorSwatchButton()
    private let colorStrip = HueLightnessStrip()
    private let saturationScrub = ScrubControl(title: "Sat")
    private let toolOptions = UIStackView()
    /// The tray under the selected tool's icon that holds its settings.
    private let toolTray = UIView()
    /// The sidebar's buttons (Move, Cut and the tools, in the order they
    /// were put in) with the tray under the selected tool; hold one to put
    /// them in order.
    private let toolList = JiggleList(axis: .vertical, inset: .zero)
    private var toolColumn: UIStackView { toolList.stack }
    /// Each sidebar button by its name in the saved order.
    private var sidebarButtons: [String: UIButton] = [:]
    /// The pictured buttons (the tools and Cut): each one's height, and
    /// what its picture was last drawn for.
    private var artHeights: [ObjectIdentifier: NSLayoutConstraint] = [:]
    private var artDrawn: [ObjectIdentifier: String] = [:]
    /// The selected tool's settings are folded away (by tapping the tool
    /// again, or by using a preset); its presets still show.
    private var optionsCollapsed = false
    /// Each brush's presets: their places in `presets`, top to bottom.
    private var shownPresets: [ToolKind: [Int]] = [:]
    /// Each brush's presets, pictures of it in a column of their own under
    /// it (under its settings while it is selected), whichever tool is in use.
    private var presetLists: [ToolKind: JiggleList] = [:]
    private var presetTrays: [ToolKind: UIView] = [:]
    /// The settings tray's own stack (its margins change as presets join it).
    private let toolTrayStack = UIStackView()
    /// + at the foot of a brush's settings: saves it as a preset.
    private let addPresetButton = UIButton(type: .system)
    // The guide's tray, under the Ruler while a guide shows: its Type.
    private let guideTray = UIView()
    private let guideTypeButton = UIButton(type: .system)
    // The stamp (see Stampbox): the button, its settings (which stamp,
    // drawn as a small picture of it, and how much ink), and the stamp
    // floating over the page while it is selected.
    private var stampButton = UIButton()
    private let stampScrub = ScrubControl(title: "Stamp")
    private let inkScrub = ScrubControl(title: "Ink")
    private let stampOverlay = StampOverlay()
    /// The stamp tool: the Pencil and fingers move, turn and print the
    /// stamp instead of drawing. The brush stays selected underneath.
    private var stampMode = false
    /// A brush (not Move, Cut or the stamp) is in use.
    private var brushActive: Bool { !moveMode && !cutMode && !stampMode }
    /// The current paper, for the pencil and ink presets to lie on.
    // The sidebar runs on a rail of its own from the top bar's bottom edge
    // to the bottom of the screen, slid up and down by dragging it; nil
    // offset: centred, as it starts. Nothing else is laid out from it.
    private let sidebarClip = PassThroughView()
    /// Move, Zoom and the rest, over the tools.
    private let viewTray = UIView()
    /// Slides the sidebar, from anywhere on it but a setting.
    private let sidebarPan = UIPanGestureRecognizer()
    private var sidebarArea: UILayoutGuide?
    private var sidebarOffset: CGFloat?
    private var sidebarTop: NSLayoutConstraint?
    /// Hidden, the sidebar is off the screen's left edge (setSidebarHidden).
    private var sidebarHidden = false
    private var sidebarLeading: NSLayoutConstraint?
    private let sidebarToggle = SidebarToggle()
    private var sidebarToggleLeading: NSLayoutConstraint?
    /// Slides the sidebar by a trackpad or a mouse's wheel.
    private let sidebarScroll = UIPanGestureRecognizer()
    private var sidebarDragStart: CGFloat = 0
    private static let sidebarOffsetKey = "SidebarTop"
    // Under the colour: the colours used last, newest on the left, as
    // many as fit across it, and at its right end the palette button; a
    // palette chosen there lies in a tray joined to the button, over the
    // history's right end (hold a history colour and drag it there to add
    // it). They lie over the page wherever it reaches them. And the brushes
    // used last, in a list from the clock beside the presets' +.
    private var recentColors: [[Float]] = []
    private let colorHolder = PassThroughView()
    /// Over `colorHolder`, the same size: the palette button and its tray.
    private let paletteHolder = PassThroughView()
    private let historyRow = LayoutReportingView()
    /// How many chips fit across the history's row.
    private var historyFits = 0
    private let paletteButton = UIButton(type: .system)
    private let paletteTray = UIView()
    private let paletteStack = UIStackView()
    /// In the tray, between the palette's colours and the palette button:
    /// puts the palette away.
    private let paletteCloseButton = UIButton(type: .system)
    private var activePalette: ColorGroup?
    /// A history colour being dragged to the palette: its chip, lifted
    /// over everything, and its colour.
    private var draggedChip: UIView?
    private var draggedColor: [Float]?
    private var recentBrushes: [ToolPreset] = []
    private let recentBrushButton = UIButton(type: .system)
    // Presets: saved tools, below the tools.
    private var presets: [ToolPreset] = []
    /// Catches a touch outside the lists being put in order.
    private var reorderCatcher: UIControl?
    private var reorderScope: ReorderScope?
    /// While the sidebar is being put in order, where its top is held (it
    /// is neither centred nor kept to its limits meanwhile), how far that
    /// is from where it was, and whether it was slid since.
    private var sidebarHeld: CGFloat?
    private var sidebarShift: CGFloat = 0
    private var reorderSlid = false
    // The active brushes (see ActiveTray): what is in the tray and where it
    // is, the tray, its dock in the sidebar, and the one in hand (nil: the
    // tool in use is the sidebar's own).
    private var active = ActiveSet()
    private var savedActive = ActiveSet()
    /// The saved sets of them (the one in the tray too, as it was when it
    /// was put there).
    private var activeSets: [SavedActiveSet] = []
    private let activeSection = BarView()
    private let activeDock = ActiveDock()
    private let activeTray = ActiveTrayView()
    private let activeLayer = PassThroughView()
    private var activeInHand: UUID?
    private var activeButtons: [UUID: UIButton] = [:]
    private var activeChips: [UIButton] = []
    private var activeX: NSLayoutConstraint?
    private var activeY: NSLayoutConstraint?
    private var activeDocked: [NSLayoutConstraint] = []
    private var dockFollows: NSLayoutConstraint?
    private var dockAway: NSLayoutConstraint?
    private let activeTrayPan = UIPanGestureRecognizer()
    /// Where the tray was as a drag of it began (nil: not being dragged),
    /// whether it is near enough its dock to go in, and whether the drag
    /// slides the sidebar instead.
    private var activeDragStart: CGPoint?
    private var activeNearDock = false
    private var activeSlidesSidebar = false
    /// Pulls a brush out of the sidebar, to the right.
    private let toolPull = UIPanGestureRecognizer()
    private var colorPulls: [UIPanGestureRecognizer] = []
    private var pulling: Pull?
    private let errorLabel = UILabel()

    // Canvas resolution and documents.
    private static let scales: [Float] = [1, 1.5, 2, 2.5, 3, 4]
    private let scaleControl = UISegmentedControl(items: ["1×", "1.5×", "2×", "2.5×", "3×", "4×"])
    private let canvasLabel = UILabel()
    /// In a notebook, the Scale tab shows the canvas and its page sizes
    /// in place of the scales (every page keeps the notebook's size).
    private let canvasDiagram = CanvasDiagramView()
    private let progressLabel = UILabel()
    private let progressBar = UIProgressView(progressViewStyle: .default)
    private var editButtons: [UIButton] = []
    /// Off while a drawing opens or a crop is being chosen: no undo then.
    private var editsEnabled = true
    /// The top bar's menu: Export, Clear, Replay.
    private var menuButton = UIButton()
    private var docsButton = UIButton()
    private var replayCropOverlay: ReplayCropOverlayView?
    // A notebook's pages, in the top bar while one of them is open: a
    // thumbnail per page and a + for a new one.
    private let pageStrip = UIScrollView()
    // The + after the pages shows only while a pointer or the Pencil
    // hovers over the strip, or for a few seconds after a touch on the
    // strip outside a page (a finger can't hover).
    private weak var pageAddButton: UIButton?
    private var pageHovering = false
    private var pagePlusTouched = false
    private var pagePlusTimer: Timer?
    // The top bar and sidebar: the canvas is fitted beside them, not under.
    private weak var topPanel: UIView?
    private weak var sidebarView: UIView?
    private weak var topRowView: UIView?
    private weak var navView: UIView?
    private weak var colorRowView: UIView?
    /// Space between the canvas and the bars, and the screen's edges.
    private static let canvasMargin: CGFloat = 15
    /// Rounding at a notebook page's corners, in points.
    private static let pageCornerRadius: CGFloat = 12
    /// How much of a notebook's cover shows past its open pages, in points.
    private static let coverLip: CGFloat = 10
    private let pageStack = UIStackView()
    private var pageThumbs: [UUID: UIImage] = [:]
    /// The page opened from its thumbnail: the progress shows under it
    /// (in place of the bar's), and how far it has got.
    private var stripOpening: UUID?
    private var stripProgress: Double = 0
    private var stripBars: [UUID: ThumbProgressView] = [:]
    private weak var progressStack: UIView?
    // A layered scrap's layers (a scrap made from a Photoshop file): a
    // dropdown in the top bar, where a notebook's pages sit.
    private let layersButton = UIButton(configuration: .gray())
    private weak var layersPanel: LayersPanelViewController?
    /// Counts the flattenings of the other layers, so only the latest shows.
    private var layersGeneration = 0
    // Saved drawings. Each is saved a moment after it changes; `savedAt`
    // is the edit time last written for each.
    private let library = DocumentLibrary()
    private var savedAt: [UUID: Date] = [:]
    // The canvas is saved too, a few seconds after the drawing settles, so
    // it opens without a redraw: the edit time it shows, and whether ink
    // was still wet (then it is saved again once dry).
    private var canvasSavedAt: [UUID: Date] = [:]
    private var canvasSavedWet: Set<UUID> = []
    /// Canvases read back from the GPU but not yet handed to the library,
    /// and what waits for them (opening another drawing waits, so the one
    /// left is on disk before anything reads it).
    private var canvasSaving = 0
    private var canvasRequestedAt: [UUID: Date] = [:]
    private var afterCanvasSaves: [() -> Void] = []
    private static let canvasSaveDelay: TimeInterval = 3
    private var autosaveTimer: Timer?
    private weak var signaturesSheet: SignaturesViewController?
    /// The open drawing while a notebook's pages need its memory to be
    /// exported (see makeRoom), and whether they still do.
    private var putAway: StrokeDocument?
    private var roomWanted = false
    /// The grid of drawings the app opens to (over the canvas).
    private var browser: DocumentBrowserViewController?
    /// The dimmed screen with a bright hole in it (see NightMode.swift).
    private let nightMode = NightMode()
    /// Runs once the drawing being opened is on the canvas (Export from the grid).
    private var afterOpen: (() -> Void)?
    /// A document is being read from disk.
    private var opening = false
    /// A Photoshop file is being read and turned into a scrap.
    private var importing = false
    /// The card over everything while a Photoshop file comes in (nil when
    /// none is), from the moment it arrives until it is open.
    private var importProgress: ImportProgressView?
    /// The scrap made of a Photoshop file is opening (its progress goes on
    /// the card).
    private var importOpening = false
    /// A look for the next file sent from another app is waiting to run.
    private var incomingRetry = false
    /// The drawing being opened was picked on the desk, which stays up
    /// (its cover and the progress over it) until the canvas is ready.
    private var revealOnOpen = false

    private var currentTool: ToolKind = .ink
    private var currentSurface: SurfaceKind = .flat
    /// The colour tool used last (the eyedropper sets its colour while the
    /// sponge, which has none, is selected).
    private var lastColorTool: ToolKind = .ink
    /// The move tool: the Pencil drags the marks instead of drawing. The
    /// brush selected before stays current underneath.
    private var moveMode = false
    private var moveButton = UIButton()
    /// Zoom, under Move: the page at 2x and back.
    private var zoomButton = UIButton()
    /// The size and level the Zoom button shows.
    private var zoomButtonKey = ""
    /// The page's angle, over the sidebar while it is turned; a tap puts
    /// the page back square at its whole size.
    private let turnLabel = UIButton(configuration: .plain())
    /// The scissors: an outline drawn on the canvas cuts out the marks in
    /// it, which then float to be moved, turned and scaled (as a pasted or
    /// dropped image does) until they are placed.
    private var cutMode = false
    private var cutButton = UIButton()
    private let pieceOverlay = PieceOverlay()
    private let guideOverlay = GuideOverlay()
    /// The ruler (the sidebar's Ruler shows and hides it).
    private let rulerOverlay = RulerOverlay()
    private var rulerButton = UIButton()
    /// Pan and turn: off while the ruler shows (two fingers move it).
    private var zoomGestures: [UIGestureRecognizer] = []
    /// A piece floats over the canvas with its frame shown.
    private var placing = false
    /// The canvas's own finger gestures (pan, turn, undo, eyedropper),
    /// paused while a piece is placed.
    private var canvasGestures: [UIGestureRecognizer] = []
    private weak var panGesture: UIPanGestureRecognizer?
    private weak var twistGesture: UIRotationGestureRecognizer?

    // Eyedropper: hold a finger still on the canvas. The ring shows the
    // colour under it (top) against the current one (bottom); lifting the
    // finger takes it.
    private let loupe = EyedropperLoupe()
    /// Beside the loupe: what is around the eyedropper, magnified.
    private let magnifier = EyedropperMagnifier()
    private var magnifyInFlight = false
    private var pendingMagnify: CGPoint?
    private var picking = false
    private var pickInFlight = false
    private var pendingPick: CGPoint?
    private var pickedColor: UIColor?
    private var applyPickWhenDone = false

    private var prefs: [ToolKind: ToolPrefs] = [
        // Ink starts at 70% load, 50% water and size S2 (see BrushSize).
        .ink: ToolPrefs(radius: BrushSize.radius(ofIndex: 1, .ink), load: 0.7, water: 0.5,
                        color: CanvasViewController.srgb(12, 12, 14)),
        // Graphite by default; any colour gives a coloured pencil.
        .pencil: ToolPrefs(radius: BrushSize.radius(ofIndex: 1, .pencil), load: 1.0, color: CanvasViewController.srgb(13, 14, 17)),
        .oil: ToolPrefs(radius: BrushSize.radius(ofIndex: 3, .oil), load: 1.0, color: CanvasViewController.srgb(28, 52, 170)),
        // Load is how fast the sponge drinks (Absorb); it has no colour.
        // Its paint density is its softness: 1 a soft kitchen sponge, 0 a
        // hard sea sponge.
        .sponge: ToolPrefs(radius: BrushSize.radius(ofIndex: 2, .sponge), load: 0.8, paintDensity: 0.7,
                           color: CanvasViewController.srgb(255, 255, 255)),
        // A fresh black marker (its load is how fresh: Age is 1 - load).
        .marker: ToolPrefs(radius: BrushSize.radius(ofIndex: 2, .marker), load: 0.85,
                           color: CanvasViewController.srgb(13, 14, 17)),
        // An imported brush: its load is its Opacity.
        .imported: ToolPrefs(radius: BrushSize.radius(ofIndex: 2, .imported), load: 1.0,
                             color: CanvasViewController.srgb(13, 14, 17)),
    ]

    private static func srgb(_ r: Int, _ g: Int, _ b: Int) -> UIColor {
        UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.17, green: 0.17, blue: 0.18, alpha: 1)

        guard let device = MTLCreateSystemDefaultDevice(), let r = Renderer(device: device) else {
            showError("Metal is not available on this device.")
            return
        }
        renderer = r
        buildScratchPaper(device: device)
        let cv = CanvasView(frame: view.bounds, device: device)
        cv.renderer = r
        cv.delegate = r
        cv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(cv)
        canvasView = cv
        showBackground(CanvasBackground.color)
        // A double tap on the Pencil's barrel turns the tool around.
        let pencilTap = UIPencilInteraction()
        pencilTap.delegate = self
        cv.addInteraction(pencilTap)
        r.onRedrawProgress = { [weak self] p in self?.redrawProgress(p) }
        r.onSpongeChanged = { [weak self] in self?.updateRinseButton() }

        // Fingers navigate (the Pencil draws).
        // One or two fingers slide the page (no pinch: the Zoom button
        // zooms). With the move or cut tool one finger drags or cuts
        // instead (see gestureRecognizerShouldBegin).
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.minimumNumberOfTouches = moveMode || cutMode ? 2 : 1
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        panGesture = pan
        // Two-finger tap: undo, as soon as the fingers lift. It requires pan
        // and the twist to fail, so moving never undoes; they fail the
        // moment still fingers lift, so the tap does not wait.
        let undoTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped))
        undoTap.numberOfTouchesRequired = 2
        undoTap.require(toFail: pan)
        // Three-finger tap: redo.
        let redoTap = UITapGestureRecognizer(target: self, action: #selector(threeFingerTapped))
        redoTap.numberOfTouchesRequired = 3
        redoTap.require(toFail: pan)
        // One finger held still: the eyedropper.
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        hold.minimumPressDuration = 0.45
        hold.allowableMovement = 12
        hold.delegate = self
        // Two fingers twisting: the page turns, as a notebook on a desk
        // (it is not zoomed while it turns; see turned(_:)). It runs with
        // the slide, so two fingers turn and slide the page at once.
        let twist = UIRotationGestureRecognizer(target: self, action: #selector(turned(_:)))
        twist.delegate = self
        twistGesture = twist
        undoTap.require(toFail: twist)
        redoTap.require(toFail: twist)
        for g in [pan, twist, undoTap, redoTap, hold] as [UIGestureRecognizer] {
            g.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            // A finger dragging with the move tool ends the move as it lifts,
            // not once these have given up on it.
            g.delaysTouchesEnded = false
            cv.addGestureRecognizer(g)
        }
        canvasGestures = [pan, twist, undoTap, redoTap, hold]
        zoomGestures = [pan, twist]
        cv.onCut = { [weak self] outline in self?.cut(outline) }
        cv.onStroke = { [weak self] in self?.strokeStarted(onScratch: false) }
        pieceOverlay.renderer = r
        r.onPieceDone = { [weak self] in self?.pieceEnded() }
        pieceOverlay.frame = cv.bounds
        pieceOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pieceOverlay.isHidden = true
        pieceOverlay.onPlace = { [weak self] in self?.placeTapped() }
        pieceOverlay.onCancel = { [weak self] in self?.finishPlacing(apply: false) }
        pieceOverlay.onCopy = { [weak self] in self?.copyPiece() }
        pieceOverlay.onCut = { [weak self] in self?.cutPiece() }
        pieceOverlay.onRemove = { [weak self] in self?.removePiece() }
        pieceOverlay.onTear = { [weak self] in self?.toggleTearing() }
        pieceOverlay.onGuide = { [weak self] in self?.createGuide() }
        pieceOverlay.onUndo = { [weak self] in self?.undoTapped() }
        pieceOverlay.onRedo = { [weak self] in self?.redoTapped() }
        guideOverlay.renderer = r
        guideOverlay.frame = cv.bounds
        guideOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        guideOverlay.onEdit = { [weak self] in self?.editGuide() }
        guideOverlay.onRelease = { [weak self] in self?.renderer?.releaseGuide() }
        r.onGuideChanged = { [weak self] in self?.guideOverlay.refresh() }
        // The Zoom button's sizes: the screen's density, the zoom level
        // chosen last, and each page's print size.
        r.screenPixelsPerInch = Self.screenPointsPerInch * Float(cv.contentScaleFactor)
        r.zoomLevel = Float(Self.savedZoomLevel)
        r.printDensity = { [weak self] doc in
            // A drawing made to the screen's size: a reference pixel is a
            // screen pixel.
            guard let self, let dpi = self.library.dpi(of: doc.id), dpi > 0 else {
                return (self?.renderer?.screenPixelsPerInch ?? 264) * doc.scale
            }
            return dpi * doc.scale
        }
        r.onViewChanged = { [weak self] in
            if Thread.isMainThread {
                self?.guideOverlay.refresh()
                self?.referenceOverlay.refresh()
                self?.rulerOverlay.refresh()
                self?.updateViewControls()
                self?.updateStampSide()
            } else {
                DispatchQueue.main.async {
                    self?.guideOverlay.refresh()
                    self?.referenceOverlay.refresh()
                    self?.rulerOverlay.refresh()
                    self?.updateViewControls()
                    self?.updateStampSide()
                }
            }
        }
        rulerOverlay.frame = cv.bounds
        rulerOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        rulerOverlay.install(on: cv, undoTap: undoTap)
        rulerOverlay.onShownChanged = { [weak self] _ in
            self?.updateCanvasGestures()
            self?.placeTray()
            self?.updateToolPalette()
        }
        rulerOverlay.onKindChanged = { [weak self] _ in
            self?.updateGuideType()
            self?.updateToolPalette()
        }
        cv.strokeSnap = { [weak self] p in self?.rulerOverlay.snap(startingAt: p) }
        rulerOverlay.pencilDown = { [weak self] in self?.canvasView?.pencilDown ?? false }
        rulerOverlay.page = { [weak self] in
            guard let r = self?.renderer, let cv = self?.canvasView,
                  let p = r.printedPage(scale: cv.contentScaleFactor) else { return nil }
            return PrintedPage(id: r.document.id, corner: p.corner, inch: p.inch, turn: CGFloat(r.viewTurn))
        }
        // Two fingers on the stamp turn the stamp, not the guide.
        // (Nor do fingers on a reference image.)
        rulerOverlay.yieldsTouch = { [weak self] t in
            guard let self = self else { return false }
            return self.stampOverlay.claims(t) || self.referenceOverlay.claims(t)
        }
        // One thing in hand at a time.
        rulerOverlay.onPointPicked = { [weak self] in self?.referenceOverlay.pick(nil) }
        stampOverlay.frame = cv.bounds
        stampOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stampOverlay.onPrint = { [weak self] p, angle in self?.printStamp(at: p, angle: angle) }
        stampOverlay.comesToPencil = { [weak self] p in self?.stampComes(to: p) ?? false }
        // The reference images, under all the rest.
        referenceOverlay.frame = cv.bounds
        referenceOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        referenceOverlay.toView = { [weak self] p in
            guard let self = self, let r = self.renderer, let cv = self.canvasView else { return .zero }
            return r.viewPoint(fromCanvasPoint: p * self.canvasPerPagePixel, scale: cv.contentScaleFactor)
        }
        referenceOverlay.toPage = { [weak self] p in
            guard let self = self, let r = self.renderer, let cv = self.canvasView else { return .zero }
            return r.canvasPoint(fromViewPoint: p, scale: cv.contentScaleFactor) / self.canvasPerPagePixel
        }
        referenceOverlay.load = { [weak self] id, done in self?.library.readReference(id, then: done) }
        referenceOverlay.onChange = { [weak self] before, after in self?.changeReferences(from: before, to: after) }
        // A guide and the stamp take a touch first; with a curve's point
        // picked, a finger's tap lets go of that.
        referenceOverlay.yields = { [weak self] t in
            guard let self = self, let cv = self.canvasView else { return false }
            return self.rulerOverlay.isOnGuide(t.location(in: cv)) || self.rulerOverlay.hasPickedPoint
                || (self.stampMode && self.stampOverlay.claims(t))
        }
        referenceOverlay.install(on: cv)
        cv.yieldsTouch = { [weak self] t in self?.referenceOverlay.claims(t) ?? false }
        // Under the piece's frame, which takes every touch while it is up.
        cv.addSubview(referenceOverlay)
        cv.addSubview(guideOverlay)
        cv.addSubview(rulerOverlay)
        cv.addSubview(stampOverlay)
        cv.addSubview(pieceOverlay)
        // Images dragged in from another app float to be placed.
        cv.addInteraction(UIDropInteraction(delegate: self))
        loupe.isHidden = true
        view.addSubview(loupe)
        magnifier.isHidden = true
        view.addSubview(magnifier)

        // Before any stroke: the engine asks here for an imported brush's
        // shape and grain.
        Renderer.tipImages = { ImportedBrushes.shared.images($0) }
        buildImportedSection()
        buildPanel()
        // The tools as they were last used.
        if let saved = ToolSettings.load() {
            for t in saved.tools { setPrefs(from: t) }
            savedToolSettings = saved
            currentImportedTip = saved.importedBrush.flatMap { ImportedBrushes.shared.tip($0) }
            // (An imported brush deleted since is not there to select.)
            let last = ToolKind(rawValue: saved.current) ?? .ink
            selectTool(prefs[last] == nil || (last == .imported && currentImportedTip == nil) ? .ink : last)
        } else {
            selectTool(.ink)
        }
        if let e = r.setupError { showError(e) }

        // Open to the grid of drawings; the canvas waits underneath.
        r.document.name = library.nextName()
        showBrowser(animated: false)
        autosaveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.autosave() }
        let center = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            center.addObserver(self, selector: #selector(appWillPause), name: name, object: nil)
        }
        // Photoshop files sent from other apps, including one that
        // launched Carnet.
        center.addObserver(self, selector: #selector(incomingFileArrived), name: IncomingFiles.arrived, object: nil)
        center.addObserver(self, selector: #selector(incomingFileCopying), name: IncomingFiles.copying, object: nil)
        DispatchQueue.main.async { [weak self] in self?.incomingFileArrived() }
    }

    override func viewDidLayoutSubviews() {
        if let r = renderer, let cv = canvasView {
            r.screenPixelsPerInch = Self.screenPointsPerInch * Float(cv.contentScaleFactor)
        }
        super.viewDidLayoutSubviews()
        // The bar's buttons and colour first: the canvas is placed from
        // where they are now, not where they were last time.
        topPanel?.layoutIfNeeded()
        updateCanvasInsets()
        layoutScratchPaper()
        // Centred, or kept in sight after a turn or resize.
        layoutSidebar()
        layoutActiveTray()
    }

    // MARK: - Scratch paper

    /// A torn sheet of dot paper in the sidebar, under Move, Zoom and the
    /// recent brushes: the sidebar's width and as tall as the space under
    /// the top bar, so the sidebar runs past the screen's foot and slides
    /// up to show it all. A canvas of its own at a canvas pixel to a screen
    /// pixel. The Pencil paints on it with the tool in use (not while the
    /// move, cut or stamp tool is); one finger slides the sidebar, as
    /// anywhere on it, and never the page; a finger held still picks a colour
    /// from it; two- and three-finger taps undo and redo. Its paint dries
    /// as the page's does, Undo takes back its strokes in turn with the
    /// page's, and Clear Scratch Paper (in the menu) takes it all off; it
    /// is not saved. Its top, right and bottom edges are torn as the tear
    /// tool tears a piece (see TornPaper); its left edge runs on off the
    /// screen, cut straight by its edge as the tools' pictures are.
    private func buildScratchPaper(device: MTLDevice) {
        guard let sr = Renderer(device: device) else { return }
        // Fitted to its strip, not shown at a print size (Zoom is the
        // page's alone).
        sr.show(.fit, scale: 1)
        let sv = CanvasView(frame: CGRect(x: 0, y: 0, width: Self.sidebarWidth, height: 100), device: device)
        sv.renderer = sr
        sv.delegate = sr
        sv.translatesAutoresizingMaskIntoConstraints = false
        // Not drawn until it has its canvas (layoutScratchPaper).
        sv.isPaused = true
        sv.onStroke = { [weak self] in self?.strokeStarted(onScratch: true) }
        sv.onLayout = { [weak self] in self?.layoutScratchPaper() }
        // Clear past its canvas and where its edges are torn away.
        sv.isOpaque = false
        sv.layer.isOpaque = false
        sv.backgroundColor = .clear
        sv.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        sr.gutterColor = SIMD4<Float>(0, 0, 0, 0)
        sv.accessibilityLabel = "Scratch paper"
        sv.accessibilityHint = "Paint on it with the Pencil to try a colour. Drag with a finger to slide the sidebar."

        // Fingers: one (or two) slide the sidebar; a tap of two or three
        // undoes or redoes; one held still picks a colour. None of them
        // reach the page.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(sidebarDragged(_:)))
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        let undoTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped))
        undoTap.numberOfTouchesRequired = 2
        undoTap.require(toFail: pan)
        let redoTap = UITapGestureRecognizer(target: self, action: #selector(threeFingerTapped))
        redoTap.numberOfTouchesRequired = 3
        redoTap.require(toFail: pan)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        hold.minimumPressDuration = 0.45
        hold.allowableMovement = 12
        hold.delegate = self
        for g in [pan, undoTap, redoTap, hold] as [UIGestureRecognizer] {
            g.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            sv.addGestureRecognizer(g)
        }
        scratchPan = pan
        sr.onSpongeChanged = { [weak self] in self?.updateRinseButton() }
        scratchRenderer = sr
        scratchView = sv
    }

    /// The scratch paper: white, a light tooth, a 5 mm dot grid.
    private static let scratchPaper = SurfaceKind(grain: 24, pattern: .dot, spacing: SurfaceKind.usualSpacing,
                                                  hue: 0, tint: 0, dark: false)

    /// The sheet's canvas, made the first time it is laid out in the window
    /// (or on a taller screen) as tall as the screen's long side, so
    /// turning the iPad keeps its paint where it was (in the shorter
    /// orientation the sheet is shorter, and its foot is out of sight);
    /// and its torn edges, made again when its size changes.
    private func layoutScratchPaper() {
        guard let sr = scratchRenderer, let sv = scratchView, view.window != nil else { return }
        let b = sv.bounds
        guard b.width > 0, b.height > 0 else { return }
        let scale = sv.contentScaleFactor
        var long = max(view.bounds.width, view.bounds.height)
        if let screen = view.window?.windowScene?.screen {
            long = max(long, screen.bounds.width, screen.bounds.height)
        }
        let size = SIMD2<Float>(Float((b.width * scale).rounded()), Float((max(long, b.height) * scale).rounded()))
        let have = sr.latestDocument.size
        if have.x < size.x - 0.5 || have.y < size.y - 0.5 {
            // A canvas pixel to a screen pixel: sharp as the screen.
            _ = sr.newDocument(scale: 1, name: "Scratch paper", size: size)
            sr.setSurface(Self.scratchPaper)
            if let dry = renderer?.document.currentDryTime { sr.setDryTime(dry) }
            paintLog.removeAll { $0 }
            undonePaint.removeAll { $0 }
        }
        sv.isPaused = false
        // A reference pixel to a screen pixel, from the top: the canvas's
        // foot runs past the sheet's when the sheet is shorter.
        let shown = CGSize(width: CGFloat(sr.latestDocument.size.x) / scale,
                           height: CGFloat(sr.latestDocument.size.y) / scale)
        sr.setDisplayInsets(top: 0, left: 0, bottom: b.height - shown.height, right: b.width - shown.width,
                            scale: scale)
        tearScratchEdges(size: b.size, scale: scale)
    }

    /// Masks the sheet with torn top, right and bottom edges for its size
    /// (worked out off the main thread; the newest size wins). The left
    /// edge is the screen's, not torn.
    private func tearScratchEdges(size: CGSize, scale: CGFloat) {
        guard let sv = scratchView, size != scratchMaskSize else { return }
        scratchMaskSize = size
        let w = Int((size.width * scale).rounded()), h = Int((size.height * scale).rounded())
        // As the tear tool tears at a medium press (12 points), the torn
        // line wandering about 9 points in from each torn edge.
        let radius = Float(12 * scale), inset = Float(9 * scale)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let image = TornPaper.mask(width: w, height: h, radius: radius, inset: inset)
            DispatchQueue.main.async {
                guard let self = self, self.scratchMaskSize == size, let image = image else { return }
                let mask = sv.layer.mask ?? CALayer()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                mask.contents = image
                mask.contentsScale = scale
                mask.frame = CGRect(origin: .zero, size: size)
                CATransaction.commit()
                if sv.layer.mask !== mask { sv.layer.mask = mask }
            }
        }
    }

    /// Clear Scratch Paper: all the paint off it.
    private func clearScratchPaper() {
        guard let sr = scratchRenderer else { return }
        sr.clear()
        paintLog.removeAll { $0 }
        undonePaint.removeAll { $0 }
    }

    // MARK: - Background

    /// The colour round the page (sRGB 0...1): the page canvas's gutter
    /// (and the view's own, under it), and the magnifier's past the page's
    /// edge.
    private func showBackground(_ rgb: SIMD3<Float>) {
        view.backgroundColor = UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
        renderer?.gutterColor = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 1)
        renderer?.magnifierGutter = rgb
        canvasView?.clearColor = MTLClearColor(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z), alpha: 1)
    }

    /// The Background tab's colour chosen.
    @objc private func backgroundColorChanged() {
        guard let c = backgroundWell.selectedColor else { return }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        let rgb = SIMD3<Float>(Float(r), Float(g), Float(b)).clamped(lowerBound: .zero, upperBound: .one)
        CanvasBackground.color = rgb
        showBackground(rgb)
    }

    /// The Background tab: the colour round the page.
    private func backgroundPage() -> UIView {
        let c = CanvasBackground.color
        backgroundWell.supportsAlpha = false
        backgroundWell.title = "Background"
        backgroundWell.selectedColor = UIColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
        backgroundWell.addTarget(self, action: #selector(backgroundColorChanged), for: .valueChanged)
        backgroundWell.widthAnchor.constraint(equalToConstant: 36).isActive = true
        backgroundWell.heightAnchor.constraint(equalToConstant: 36).isActive = true
        let label = UILabel()
        label.text = "Colour"
        label.font = .systemFont(ofSize: 15, weight: .medium)
        // A few to start from.
        let presets: [(name: String, rgb: SIMD3<Float>)] = [
            ("Light grey", CanvasBackground.standard), ("White", SIMD3(1, 1, 1)), ("Cream", SIMD3(0.96, 0.93, 0.86)),
            ("Grey", SIMD3(0.62, 0.62, 0.6)), ("Dark grey", SIMD3(0.17, 0.17, 0.18)),
        ]
        let swatches = presets.map { preset -> UIButton in
            let rgb = preset.rgb
            var config = UIButton.Configuration.plain()
            config.background.backgroundColor = UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y),
                                                        blue: CGFloat(rgb.z), alpha: 1)
            config.background.cornerRadius = 14
            config.background.strokeColor = UIColor(white: 1, alpha: 0.35)
            config.background.strokeWidth = 1
            let b = UIButton(configuration: config)
            b.widthAnchor.constraint(equalToConstant: 28).isActive = true
            b.heightAnchor.constraint(equalToConstant: 28).isActive = true
            b.accessibilityLabel = preset.name
            b.addAction(UIAction { [weak self] _ in
                guard let self = self else { return }
                self.backgroundWell.selectedColor = UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y),
                                                            blue: CGFloat(rgb.z), alpha: 1)
                self.backgroundColorChanged()
            }, for: .touchUpInside)
            return b
        }
        let colorRow = UIStackView(arrangedSubviews: [label, backgroundWell] + swatches + [UIView()])
        colorRow.spacing = 10
        colorRow.alignment = .center
        colorRow.setCustomSpacing(16, after: backgroundWell)

        let note = UILabel()
        note.text = "The colour round the page, in every drawing."
        note.font = .systemFont(ofSize: 13)
        note.textColor = .secondaryLabel
        note.numberOfLines = 0

        let page = UIStackView(arrangedSubviews: [colorRow, note])
        page.axis = .vertical
        page.spacing = 12
        return page
    }

    /// Fits the canvas below the top bar's buttons and right of the
    /// sidebar's icons, as far from them as they are from the screen's
    /// top and left edges, and a margin from the bottom and right edges,
    /// so all four of its edges show. The top edge also clears the colour
    /// history's row. A notebook's cover shows past its pages, so there it
    /// is the cover's edge that sits so.
    private func updateCanvasInsets() {
        guard let r = renderer, let cv = canvasView, let row = topRowView, toolColumn.window != nil else { return }
        let m = Self.canvasMargin
        let buttons = row.convert(row.bounds, to: cv)
        let chips = colorHolder.convert(colorHolder.bounds, to: cv)
        // The page starts at the sidebar column's right edge (the tools'
        // tips stop just short of it). A fixed figure: where the sidebar
        // has slid to changes nothing here.
        let top = max(buttons.maxY + buttons.minY, chips.maxY + Self.colorClearance)
        let left: CGFloat = Self.sidebarWidth
        let lip = currentNotebook != nil ? Self.coverLip : 0
        r.setDisplayInsets(top: max(top, m) + lip, left: max(left, m) + lip, bottom: m + lip, right: m + lip,
                           scale: cv.contentScaleFactor)
        referenceOverlay.clear = UIEdgeInsets(top: top, left: left, bottom: m, right: m)
        r.cornerRadius = currentNotebook != nil ? Float(Self.pageCornerRadius * cv.contentScaleFactor) : 0
        r.coverLip = Float(lip * cv.contentScaleFactor)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        layoutScratchPaper()
        updateCanvasControls()
        // For Paste (Command-V) and the keys that place a piece.
        becomeFirstResponder()
    }

    // MARK: - Panel

    private func buildPanel() {
        let panel = BarView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.layer.cornerRadius = 14
        panel.clipsToBounds = true
        view.addSubview(panel)

        // Canvas settings: a dropdown (popover) with a tab per kind of
        // setting: the paper (its tint, texture and appearance), its
        // pattern, then the canvas's scale, with the paper presets under
        // them; and the colour round the page.
        paperControls.onChange = { [weak self] s in self?.surfaceChanged(s) }
        // New canvas at a multiple of the screen's resolution.
        scaleControl.selectedSegmentIndex = 0
        scaleControl.addTarget(self, action: #selector(scaleChanged), for: .valueChanged)
        canvasLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        canvasDiagram.isHidden = true
        let scalePage = UIStackView(arrangedSubviews: [scaleControl, canvasLabel, canvasDiagram])
        scalePage.axis = .vertical
        scalePage.spacing = 8
        let settings = CanvasSettingsViewController(tabs: [
            .init(title: "Paper", symbol: "doc", page: paperControls.paperPage),
            .init(title: "Pattern", symbol: "squareshape.split.3x3", page: paperControls.patternPage),
            .init(title: "Scale", symbol: "arrow.up.left.and.arrow.down.right", page: scalePage),
            .init(title: "Background", symbol: "rectangle.on.rectangle", page: backgroundPage(), showsFooter: false),
        ], footer: paperControls.presetsView)
        paperControls.host = settings
        paperControls.onResize = { [weak settings] in settings?.fitContent() }
        canvasSettings = settings

        // Back to the drawings, the canvas settings and a menu of Export,
        // Clear and Replay, joined in one piece.
        docsButton = makeSegment("chevron.backward", label: "Drawings")
        docsButton.addTarget(self, action: #selector(documentsTapped), for: .touchUpInside)
        canvasButton = makeSegment("photo.artframe", label: "Canvas")
        canvasButton.addTarget(self, action: #selector(canvasTapped), for: .touchUpInside)
        menuButton = makeSegment("line.3.horizontal", label: "Menu")
        menuButton.showsMenuAsPrimaryAction = true
        // Built as it opens, so Replay shows whether it can be used now.
        menuButton.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] done in done(self?.menuItems() ?? []) },
        ])
        let nav = UIStackView(arrangedSubviews: [docsButton, canvasButton, menuButton])
        nav.axis = .horizontal
        nav.spacing = 1
        // The hairlines between the pieces are the gutter showing through.
        nav.backgroundColor = UIColor(white: 0.17, alpha: 1)
        nav.layer.cornerRadius = 10
        nav.layer.cornerCurve = .continuous
        nav.clipsToBounds = true

        progressLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        // Opening a drawing (reading it, then redrawing its strokes).
        progressBar.isHidden = true
        preferWidth(progressBar, 120, minimum: 60)
        let progress = UIStackView(arrangedSubviews: [progressLabel, progressBar])
        progress.axis = .vertical
        progress.spacing = 3
        progress.alignment = .leading
        // The joined control at the left edge, then the progress, then a
        // notebook's pages.
        progressStack = progress
        // A layered scrap's layers: the open one's name, tap for the list.
        var layersConfig = UIButton.Configuration.gray()
        layersConfig.image = UIImage(systemName: "square.3.stack.3d")
        layersConfig.imagePadding = 6
        layersConfig.baseBackgroundColor = UIColor(white: 0.3, alpha: 1)
        layersConfig.baseForegroundColor = .white
        layersConfig.titleLineBreakMode = .byTruncatingTail
        layersConfig.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 12)
        layersButton.configuration = layersConfig
        layersButton.isHidden = true
        layersButton.addTarget(self, action: #selector(layersTapped), for: .touchUpInside)
        layersButton.heightAnchor.constraint(equalToConstant: 40).isActive = true
        layersButton.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        layersButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let leftGroup = UIStackView(arrangedSubviews: [nav, layersButton, progress, pageStrip])
        leftGroup.axis = .horizontal
        leftGroup.spacing = 16
        leftGroup.alignment = .center

        // The colour, on the right: the dot (which opens the wheel), a strip
        // of hues across and lightness down, and the saturation (hold it
        // and slide up or down, like a tool's settings).
        colorWell.accessibilityLabel = "Colour"
        colorWell.addTarget(self, action: #selector(colorChanged), for: .valueChanged)
        colorStrip.addTarget(self, action: #selector(stripChanged), for: .valueChanged)
        colorStrip.heightAnchor.constraint(equalToConstant: 32).isActive = true
        preferWidth(colorStrip, 400, minimum: 220)
        saturationScrub.format = { String(format: "%.0f%%", $0 * 100) }
        saturationScrub.value = 1
        saturationScrub.addTarget(self, action: #selector(saturationChanged), for: .valueChanged)
        // A double tap: full saturation, or none when it is full already
        // (so double taps go back and forth between 100% and 0%).
        saturationScrub.onDoubleTap = { [weak self] in
            guard let self = self else { return }
            self.saturationScrub.value = self.saturationScrub.value >= 0.995 ? 0 : 1
            self.saturationChanged()
        }
        saturationScrub.accessibilityHint = "Touch and slide up or down to change. Double tap for 100% or 0%."
        saturationScrub.widthAnchor.constraint(equalToConstant: 52).isActive = true
        let colorRow = UIStackView(arrangedSubviews: [colorWell, colorStrip, saturationScrub])
        colorRow.axis = .horizontal
        colorRow.spacing = 6
        colorRow.alignment = .center
        colorRow.backgroundColor = BarView.fill
        colorRow.layer.cornerRadius = 22
        colorRow.layer.cornerCurve = .continuous
        colorRow.isLayoutMarginsRelativeArrangement = true
        colorRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 6)

        // One row: the left group (a notebook's pages, then the joined
        // control) and the colour on the right.
        let topRow = LayoutReportingView(frame: .zero)
        topRowView = topRow
        var rowConstraints: [NSLayoutConstraint] = []
        // The pages from the left; they scroll when they don't fit. The
        // strip is as wide as its pages, up to 40% of the row, and gives
        // way before the colour strip does.
        pageStack.axis = .horizontal
        pageStack.spacing = 3
        pageStack.alignment = .top
        pageStrip.showsHorizontalScrollIndicator = false
        pageStrip.alwaysBounceHorizontal = false
        pageStrip.isHidden = true
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(pageStripHovered(_:)))
        pageStrip.addGestureRecognizer(hover)
        let touch = UITapGestureRecognizer(target: self, action: #selector(pageStripTouched))
        touch.cancelsTouchesInView = false
        pageStrip.addGestureRecognizer(touch)
        let pageContent = UIView()
        for v in [pageStrip, pageContent, pageStack] as [UIView] { v.translatesAutoresizingMaskIntoConstraints = false }
        pageStrip.addSubview(pageContent)
        pageContent.addSubview(pageStack)
        let snugPages = pageContent.widthAnchor.constraint(equalTo: pageStack.widthAnchor)
        snugPages.priority = .defaultHigh
        let snugStrip = pageStrip.widthAnchor.constraint(equalTo: pageStack.widthAnchor)
        snugStrip.priority = UILayoutPriority(740)
        rowConstraints += [
            pageStrip.heightAnchor.constraint(equalToConstant: Self.pageStripHeight),
            pageStrip.widthAnchor.constraint(lessThanOrEqualTo: topRow.widthAnchor, multiplier: 0.4),
            snugStrip,
            pageContent.topAnchor.constraint(equalTo: pageStrip.contentLayoutGuide.topAnchor),
            pageContent.bottomAnchor.constraint(equalTo: pageStrip.contentLayoutGuide.bottomAnchor),
            pageContent.leadingAnchor.constraint(equalTo: pageStrip.contentLayoutGuide.leadingAnchor),
            pageContent.trailingAnchor.constraint(equalTo: pageStrip.contentLayoutGuide.trailingAnchor),
            pageContent.heightAnchor.constraint(equalTo: pageStrip.frameLayoutGuide.heightAnchor),
            pageContent.widthAnchor.constraint(greaterThanOrEqualTo: pageStrip.frameLayoutGuide.widthAnchor),
            snugPages,
            pageStack.leadingAnchor.constraint(equalTo: pageContent.leadingAnchor),
            pageStack.centerYAnchor.constraint(equalTo: pageContent.centerYAnchor),
        ]
        for v in [leftGroup, colorRow] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            topRow.addSubview(v)
            rowConstraints += [
                v.centerYAnchor.constraint(equalTo: topRow.centerYAnchor),
                v.topAnchor.constraint(greaterThanOrEqualTo: topRow.topAnchor),
                v.bottomAnchor.constraint(lessThanOrEqualTo: topRow.bottomAnchor),
            ]
        }
        let snug = topRow.heightAnchor.constraint(equalToConstant: 0)
        snug.priority = UILayoutPriority(1)
        rowConstraints += [
            leftGroup.leadingAnchor.constraint(equalTo: topRow.leadingAnchor),
            colorRow.leadingAnchor.constraint(greaterThanOrEqualTo: leftGroup.trailingAnchor, constant: 16),
            colorRow.trailingAnchor.constraint(equalTo: topRow.trailingAnchor),
            snug,
        ]
        NSLayoutConstraint.activate(rowConstraints)
        editButtons = [dryButton, docsButton, menuButton]

        let stack = UIStackView(arrangedSubviews: [topRow])
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(stack)

        let g = panelLayoutGuide()
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: g.topAnchor, constant: 8),
            panel.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12),
            panel.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor, constant: -14),
        ])

        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.textColor = .systemRed
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true
        view.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.8),
        ])

        topPanel = panel
        buildToolPalette(below: panel)
        buildColorHistory(under: colorRow)
        navView = nav
        colorRowView = colorRow
        updateDryTimeControl()
    }

    /// A stroke began on the page or the scratch paper: Undo takes it
    /// back first, and its colour and brush are the most recent (not an
    /// eraser's or the solvent's; the sponge has no colour).
    private func strokeStarted(onScratch: Bool) {
        paintLog.append(onScratch)
        if paintLog.count > 200 { paintLog.removeFirst(paintLog.count - 200) }
        undonePaint.removeAll()
        guard !erasing, brushActive, let brush = preset(of: currentTool) else { return }
        if currentTool != .sponge {
            let colors = Recents.adding(brush.color, to: recentColors)
            if colors != recentColors {
                recentColors = colors
                Recents.saveColors(colors)
                rebuildColorHistory()
            }
        }
        // (The recent brushes are kept as presets are, which can't say which
        // imported brush it was.)
        guard currentTool != .imported else { return }
        let brushes = Recents.adding(brush, to: recentBrushes)
        if brushes != recentBrushes {
            recentBrushes = brushes
            Recents.saveBrushes(brushes)
        }
    }

    /// The recent brushes button's height, under the presets.
    private static let recentBrushRowHeight: CGFloat = 32

    /// The brushes used last, newest first, each its tool's picture with
    /// its settings under it; tap one to take it up again, or its + to
    /// keep it as a preset.
    @objc private func recentBrushesTapped() {
        guard !recentBrushes.isEmpty else {
            showMessage("No recent brushes", "The brushes you paint with show here, the last used first.")
            return
        }
        let reach: CGFloat = 120
        let rows: [RecentBrushesViewController.Row] = recentBrushes.map { b in
            let kind = b.kind
            let pick = ToolArt.pick(kind, width: markWidth(radius: b.radius))
            let c = b.color + [0, 0, 0]
            let image = ToolArt.strip(ToolArt.name(kind, index: pick.index), width: reach, tipInset: Self.tipIn,
                                      color: kind == .sponge ? nil : SIMD3<Float>(c[0], c[1], c[2]),
                                      flipped: false, scale: pick.scale, look: ToolArt.Look.of(b))
            return RecentBrushesViewController.Row(image: image, title: Self.toolNames[kind] ?? "Tool",
                                                   summary: b.summary,
                                                   color: kind == .sponge ? nil : b.uiColor,
                                                   saved: presets.contains(b))
        }
        let list = RecentBrushesViewController(rows: rows)
        list.onPick = { [weak self] i in
            guard let self = self, i < self.recentBrushes.count else { return }
            self.applyPreset(self.recentBrushes[i])
        }
        list.onAdd = { [weak self] i in
            guard let self = self, i < self.recentBrushes.count else { return }
            let b = self.recentBrushes[i]
            guard !self.presets.contains(b) else { return }
            self.presets.append(b)
            ToolPreset.save(self.presets)
            self.rebuildPresets()
            self.placeTray()
        }
        list.modalPresentationStyle = .popover
        if let pop = list.popoverPresentationController {
            pop.sourceView = recentBrushButton
            pop.sourceRect = recentBrushButton.bounds
            pop.permittedArrowDirections = [.left]
        }
        present(list, animated: true)
    }

    /// Under the colour: the colours used last, newest on the left, as
    /// many as fit across the colour's width. The page starts under them,
    /// and slides under them when it is zoomed or moved. At their
    /// right end the palette button, whose list (PalettePickerViewController)
    /// can lay a palette in a tray joined to the button, over the history's
    /// right end, with an × to put it away. Tap a colour in either to use
    /// it; hold a history colour and drag it onto the tray (or the palette
    /// button) to add it to the palette.
    private func buildColorHistory(under colorRow: UIView) {
        var paletteConfig = UIButton.Configuration.filled()
        paletteConfig.image = UIImage(systemName: "swatchpalette",
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold))
        paletteConfig.baseBackgroundColor = BarView.fill
        paletteConfig.baseForegroundColor = .white
        paletteConfig.cornerStyle = .capsule
        paletteConfig.contentInsets = .zero
        paletteButton.configuration = paletteConfig
        paletteButton.accessibilityLabel = "Palettes"
        paletteButton.addAction(UIAction { [weak self] _ in self?.palettesTapped() }, for: .touchUpInside)
        historyRow.onLayout = { [weak self] in self?.fitColorHistory() }
        historyRow.passesTouches = true
        historyRow.nearest = Self.colorGap / 2 + 1
        paletteStack.axis = .horizontal
        paletteStack.spacing = Self.colorGap
        paletteStack.alignment = .center
        // The tray: the button's own fill, run out to the left round the
        // palette's chips, so the two read as one piece.
        paletteTray.backgroundColor = BarView.fill
        paletteTray.layer.cornerRadius = Self.colorChip / 2 + Self.trayMargin
        paletteTray.layer.cornerCurve = .continuous
        paletteTray.isHidden = true
        Self.liftOffPage(paletteTray)
        Self.liftOffPage(paletteButton)
        // Rimmed while a dragged colour is over it.
        paletteTray.layer.borderColor = UIColor.tintColor.cgColor
        var closeConfig = UIButton.Configuration.plain()
        closeConfig.image = UIImage(systemName: "xmark",
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold))
        closeConfig.baseForegroundColor = UIColor(white: 1, alpha: 0.75)
        closeConfig.contentInsets = .zero
        paletteCloseButton.configuration = closeConfig
        paletteCloseButton.accessibilityLabel = "Close palette"
        paletteCloseButton.accessibilityHint = "Puts the palette away."
        paletteCloseButton.addAction(UIAction { [weak self] _ in self?.showPalette(nil) }, for: .touchUpInside)
        paletteCloseButton.translatesAutoresizingMaskIntoConstraints = false
        paletteCloseButton.widthAnchor.constraint(equalToConstant: Self.colorChip - 6).isActive = true
        paletteCloseButton.heightAnchor.constraint(equalToConstant: Self.colorChip).isActive = true
        let holder = colorHolder
        let paletteHolder = paletteHolder
        for v in [holder, paletteHolder, historyRow, paletteTray, paletteStack, paletteButton] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        paletteTray.addSubview(paletteStack)
        holder.addSubview(historyRow)
        paletteHolder.addSubview(paletteTray)
        paletteHolder.addSubview(paletteButton)
        view.addSubview(holder)
        view.addSubview(paletteHolder)
        // Any of them pulled down, or the colour in use: it goes to the
        // active brushes.
        colorPulls = ([holder, paletteHolder, colorWell] as [UIView]).map { v -> UIPanGestureRecognizer in
            let pull = UIPanGestureRecognizer(target: self, action: #selector(colorPulled(_:)))
            pull.maximumNumberOfTouches = 1
            pull.delegate = self
            v.addGestureRecognizer(pull)
            return pull
        }
        NSLayoutConstraint.activate([
            holder.topAnchor.constraint(equalTo: colorRow.bottomAnchor, constant: 2),
            holder.heightAnchor.constraint(equalToConstant: Self.colorBadgeRoom + Self.colorChip),
            holder.leadingAnchor.constraint(equalTo: colorRow.leadingAnchor, constant: 10),
            holder.trailingAnchor.constraint(equalTo: colorRow.trailingAnchor, constant: -10),
            paletteHolder.topAnchor.constraint(equalTo: holder.topAnchor),
            paletteHolder.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            paletteHolder.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            paletteHolder.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            // In from the holder's edge by the tray's margin.
            paletteButton.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -Self.trayMargin),
            paletteButton.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            paletteButton.widthAnchor.constraint(equalToConstant: Self.colorChip),
            paletteButton.heightAnchor.constraint(equalToConstant: Self.colorChip),
            historyRow.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 4),
            historyRow.trailingAnchor.constraint(equalTo: paletteButton.leadingAnchor, constant: -Self.colorGap),
            historyRow.bottomAnchor.constraint(equalTo: paletteButton.bottomAnchor),
            historyRow.heightAnchor.constraint(equalToConstant: Self.colorChip),
            // The same margin all round the chips and the button (the
            // tray reaches a little past the holder).
            paletteTray.trailingAnchor.constraint(equalTo: paletteButton.trailingAnchor, constant: Self.trayMargin),
            paletteTray.topAnchor.constraint(equalTo: paletteButton.topAnchor, constant: -Self.trayMargin),
            paletteTray.bottomAnchor.constraint(equalTo: paletteButton.bottomAnchor, constant: Self.trayMargin),
            paletteStack.leadingAnchor.constraint(equalTo: paletteTray.leadingAnchor, constant: Self.trayMargin),
            paletteStack.trailingAnchor.constraint(equalTo: paletteButton.leadingAnchor, constant: -Self.colorGap),
            paletteStack.centerYAnchor.constraint(equalTo: paletteButton.centerYAnchor),
        ])
        recentColors = Recents.loadColors()
        recentBrushes = Recents.loadBrushes()
        activePalette = Palettes.loadActive()
        rebuildColorHistory()
    }

    /// A colour's chip under the colour, the room between chips, the room
    /// between the chips and the page fitted under them (the palette's
    /// tray reaches into it), and the room above the chips (the tray rises
    /// into it).
    private static let colorChip: CGFloat = 24
    private static let colorGap: CGFloat = 8
    private static let colorClearance: CGFloat = 8
    private static let colorBadgeRoom: CGFloat = 6
    /// The palette tray's margin round its chips and the palette button.
    private static let trayMargin: CGFloat = 4

    /// A soft shadow, so what lies over the page shows on any colour of it.
    private static func liftOffPage(_ v: UIView) {
        v.layer.shadowColor = UIColor.black.cgColor
        v.layer.shadowOpacity = 0.3
        v.layer.shadowRadius = 3
        v.layer.shadowOffset = CGSize(width: 0, height: 1)
    }

    /// The menu: Paste Image, Import Brush (the sheet where Procreate
    /// brushes are tried and given a picture), Export (a notebook's whole
    /// as signatures, too), Clear (which asks
    /// first: it can't be undone; or the scratch paper), Replay (not
    /// for a notebook's pages, nor while a drawing opens) and Night Mode.
    private func menuItems() -> [UIMenuElement] {
        var exports: [UIMenuElement] = [
            UIAction(title: "JPEG with paper") { [weak self] _ in
                guard let self = self else { return }
                self.export(.jpeg, from: self.menuButton)
            },
            UIAction(title: "PNG, transparent") { [weak self] _ in
                guard let self = self else { return }
                self.export(.png, from: self.menuButton)
            },
            UIAction(title: "Photoshop (PSD)") { [weak self] _ in
                guard let self = self else { return }
                self.export(.psd, from: self.menuButton)
            },
        ]
        if let n = currentNotebook {
            let signatures = UIAction(title: "Signatures (PDF)…") { [weak self] _ in self?.showSignatures(n.id) }
            exports.append(signatures)
        }
        let exportMenu = UIMenu(title: "Export", image: UIImage(systemName: "square.and.arrow.up"), children: exports)
        let clearDrawing = UIAction(title: "Clear Drawing", image: UIImage(systemName: "trash"),
                                    attributes: .destructive) { [weak self] _ in self?.clearTapped() }
        clearDrawing.subtitle = "This can't be undone."
        var clearItems: [UIMenuElement] = [clearDrawing]
        if scratchRenderer != nil {
            clearItems.append(UIAction(title: "Clear Scratch Paper", image: UIImage(systemName: "sidebar.left")) {
                [weak self] _ in self?.clearScratchPaper()
            })
        }
        let clear = UIMenu(title: "Clear", image: UIImage(systemName: "trash"), children: clearItems)
        let replayOff: UIMenuElement.Attributes = replayAllowed ? [] : .disabled
        let replay = UIMenu(title: "Replay", image: UIImage(systemName: "play.circle"), children: [
            UIAction(title: "Resize", image: UIImage(systemName: "arrow.up.left.and.arrow.down.right"),
                     attributes: replayOff) { [weak self] _ in self?.replayResizeTapped() },
            UIAction(title: "Crop", image: UIImage(systemName: "crop"), attributes: replayOff) { [weak self] _ in
                self?.replayCropTapped()
            },
        ])
        let paste = UIAction(title: referenceOverlay.isShown ? "Paste Reference Image" : "Paste Image",
                             image: UIImage(systemName: "doc.on.clipboard"),
                             attributes: UIPasteboard.general.hasImages && editsEnabled ? [] : .disabled) { [weak self] _ in
            self?.placeImage()
        }
        let importBrush = UIAction(title: "Import Brush…", image: UIImage(systemName: "paintbrush.pointed")) { [weak self] _ in
            self?.showImportBrushSheet()
        }
        var items: [UIMenuElement] = [paste, importBrush, exportMenu, clear, replay,
                                      UIMenu(options: .displayInline, children: [nightModeItem()])]
        // Turned with two fingers: back square in one tap.
        if let r = renderer, r.viewTurn != 0 {
            items.insert(UIAction(title: "Straighten Page", image: UIImage(systemName: "rotate.left")) { [weak self] _ in
                guard let r = self?.renderer else { return }
                r.viewTurn = 0
            }, at: 0)
        }
        return items
    }

    /// Replay redraws the strokes at a new size or as a crop: not for a
    /// notebook's pages (they keep the notebook's size) or a layered
    /// scrap's layers (they keep the picture's), nor while busy.
    private var replayAllowed: Bool {
        progressBar.isHidden && currentNotebook == nil && currentStack == nil && replayCropOverlay == nil
    }

    /// Night Mode, checked while it is on.
    private func nightModeItem() -> UIMenuElement {
        let on = nightMode.isOn
        return UIAction(title: "Night Mode", image: UIImage(systemName: on ? "moon.fill" : "moon"),
                        state: on ? .on : .off) { [weak self] _ in
            guard let self = self else { return }
            self.nightMode.toggle(over: self.view) { [weak self] in
                guard let self = self else { return [] }
                let grounds: [UIView?] = [self.canvasView, self.scratchView, self.browser?.view]
                return grounds.compactMap { $0 }
            }
        }
    }

    /// One piece of the joined buttons at the top left: an icon.
    private func makeSegment(_ symbol: String, label: String) -> UIButton {
        var config = UIButton.Configuration.gray()
        config.image = UIImage(systemName: symbol) ?? UIImage(systemName: "square")
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        config.baseBackgroundColor = UIColor(white: 0.3, alpha: 1)
        config.baseForegroundColor = .white
        config.cornerStyle = .fixed
        config.background.cornerRadius = 0
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)
        let b = UIButton(configuration: config)
        b.accessibilityLabel = label
        b.largeContentTitle = label
        b.showsLargeContentViewer = true
        b.widthAnchor.constraint(equalToConstant: 50).isActive = true
        b.heightAnchor.constraint(equalToConstant: 40).isActive = true
        return b
    }

    /// Sidebar on the left edge, centred below the panel: Move, then a
    /// column of tool icons with the selected tool's settings in a tray
    /// joined to the bottom of its icon, and the presets.
    private func buildToolPalette(below panel: UIView) {
        let palette = makeSidebarPanel()

        toolColumn.axis = .vertical
        toolColumn.spacing = 16
        toolColumn.alignment = .center
        toolList.translatesAutoresizingMaskIntoConstraints = false
        // The scissors and the ruler first, unless they were put elsewhere.
        // Move and Zoom sit over them, in a tray of their own (see below).
        let moveB = makeSidebarIcon("arrow.up.and.down.and.arrow.left.and.right", label: "Move")
        moveB.accessibilityHint = "Drag with the Pencil or a finger to move the drawing on the paper"
        moveB.addAction(UIAction { [weak self] _ in self?.selectMove() }, for: .touchUpInside)
        moveButton = moveB
        Self.squareOffCorners(moveB)
        let zoomB = makeSidebarIcon("plus.magnifyingglass", label: "Zoom")
        zoomB.accessibilityHint = "Shows the page at its print size, the whole page, or zoomed. Hold to choose the zoom"
        zoomB.addAction(UIAction { [weak self] _ in self?.nextViewSize() }, for: .touchUpInside)
        // Held: the zoom level (the menu; a tap is the action above).
        zoomB.showsMenuAsPrimaryAction = false
        zoomButton = zoomB
        Self.squareOffCorners(zoomB)
        let referencesB = makeSidebarIcon("photo.on.rectangle", label: "Reference images")
        referencesB.accessibilityHint = "Shows or hides the reference images. While they show, images dragged or pasted in join them"
        referencesB.addAction(UIAction { [weak self] _ in self?.toggleReferences() }, for: .touchUpInside)
        referencesButton = referencesB
        Self.squareOffCorners(referencesB)
        referenceScrub.value = ReferenceImages.usualOpacity
        referenceScrub.accessibilityLabel = "Reference images' opacity"
        referenceScrub.isHidden = true
        referenceScrub.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth - 4).isActive = true
        referenceScrub.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.referenceOverlay.opacity = self.referenceScrub.value
        }, for: .valueChanged)
        referenceScrub.addAction(UIAction { [weak self] _ in self?.saveReferenceOpacity() }, for: .editingDidEnd)
        let cutB = makeArtButton(label: "Cut")
        cutB.accessibilityHint = "Draw around marks to cut them out, then move, turn or scale them"
        cutB.addAction(UIAction { [weak self] _ in self?.selectCut() }, for: .touchUpInside)
        cutButton = cutB
        sidebarButtons["cut"] = cutB
        let rulerB = makeArtButton(label: "Ruler")
        rulerB.accessibilityHint = "Shows or hides the guide (a ruler, circle, square or curve): one finger moves the ruler or shapes the others, two move and turn it"
        rulerB.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.rulerOverlay.setShown(!self.rulerOverlay.isShown)
        }, for: .touchUpInside)
        rulerButton = rulerB
        sidebarButtons["ruler"] = rulerB
        // The stamp: tap to take it up, and again (or with no stamps yet)
        // to open the Stampbox, where stamps are made.
        let stampB = makeArtButton(label: "Stamp")
        stampB.accessibilityHint = "Tap to stamp; tap again to make and choose stamps"
        stampB.addAction(UIAction { [weak self] _ in self?.stampButtonTapped() }, for: .touchUpInside)
        stampButton = stampB
        sidebarButtons["stamp"] = stampB
        // Icons only; the name is the button's accessibility label.
        for kind in Self.toolOrder {
            // A picture of the tool, at its size, its tip in its colour.
            let b = makeArtButton(label: Self.toolNames[kind] ?? "Tool")
            b.accessibilityHint = "Tap again to show or hide its settings; hold to put the tools in order."
            b.addAction(UIAction { [weak self] _ in self?.toolButtonTapped(kind) }, for: .touchUpInside)
            b.accessibilityCustomActions = [activeAction { [weak self] in self?.activeCopy(of: kind) }]
            paletteButtons[kind] = b
            sidebarButtons[Self.sidebarID(kind)] = b
        }
        // In the saved order; any button it doesn't name goes at the end
        // (Move and Zoom, in orders saved while they were among the tools,
        // are left out).
        var order = ToolSettings.load()?.order ?? []
        order = order.filter { sidebarButtons[$0] != nil }
        // The ruler came later: under Cut in an order saved before it.
        if !order.isEmpty, !order.contains("ruler") {
            order.insert("ruler", at: order.firstIndex(of: "cut").map { $0 + 1 } ?? order.count)
        }
        // So did the marker: under the ink brush.
        let markerID = Self.sidebarID(.marker)
        if !order.isEmpty, !order.contains(markerID) {
            order.insert(markerID, at: order.firstIndex(of: Self.sidebarID(.ink)).map { $0 + 1 } ?? order.count)
        }
        let defaults = ["cut", "ruler"] + Self.toolOrder.map { Self.sidebarID($0) } + ["stamp"]
        for id in defaults where !order.contains(id) { order.append(id) }
        for id in Array(NSOrderedSet(array: order)) as? [String] ?? defaults {
            if let b = sidebarButtons[id] { toolColumn.addArrangedSubview(b) }
        }
        // Hold any of them to put them in order (no delete badges): the
        // settings are put away meanwhile, and a tool's presets go with it.
        toolList.deletable = false
        toolList.isMovable = { [weak self] v in
            guard let self = self else { return false }
            return v !== self.toolTray && v !== self.guideTray && !self.presetTrays.values.contains { $0 === v }
        }
        toolList.onHold = { [weak self] v in
            guard let self = self else { return }
            self.beginReorder(self.toolList, at: v)
        }
        toolList.onMove = { [weak self] _, _ in self?.saveToolSettings() }

        // The selected tool's settings: hold one and slide up or down.
        sizeScrub.addTarget(self, action: #selector(sizeChanged), for: .valueChanged)
        loadScrub.addTarget(self, action: #selector(loadChanged), for: .valueChanged)
        waterScrub.addTarget(self, action: #selector(waterChanged), for: .valueChanged)
        presenceScrub.addTarget(self, action: #selector(presenceChanged), for: .valueChanged)
        densityScrub.addTarget(self, action: #selector(densityChanged), for: .valueChanged)
        gradeScrub.addTarget(self, action: #selector(gradeChanged), for: .valueChanged)
        // Slide up for harder, down for softer; one grade every 14 points.
        gradeScrub.format = { PencilGrade.name(of: $0) }
        gradeScrub.snap = { PencilGrade.snapped($0) }
        gradeScrub.step = 1 / Float(PencilGrade.names.count - 1)
        gradeScrub.travel = CGFloat(PencilGrade.names.count - 1) * 14
        gradeScrub.accessibilityLabel = "Pencil grade"
        gradeScrub.accessibilityHint = "Slide up for a harder, lighter lead, down for a softer, darker one."
        presenceScrub.accessibilityLabel = "Brush Presence"
        configureSizeScrub(for: currentTool)
        // An imported brush keeps its sliders as they are left.
        sizeScrub.addTarget(self, action: #selector(importedSlidersSet), for: .editingDidEnd)
        loadScrub.addTarget(self, action: #selector(importedSlidersSet), for: .editingDidEnd)
        // Dry time: how long a typical ink stroke stays wet (1 s to 2 min,
        // on a log scale), set when the finger lifts. Dry dries everything
        // now, paint included.
        dryTimeScrub.format = { [weak self] v in self?.dryTimeText(self?.dryTime(forSlider: v) ?? 0) ?? "" }
        dryTimeScrub.addTarget(self, action: #selector(dryTimeChanged), for: .editingDidEnd)
        buildSpongeOptions()
        buildSmallButton(dryButton, title: "Dry", image: "sun.max.fill")
        dryButton.accessibilityLabel = "Dry"
        dryButton.accessibilityHint = "Dries all ink and paint now."
        dryButton.addTarget(self, action: #selector(dryTapped), for: .touchUpInside)
        buildSmallButton(solubleButton, title: "Soluble", image: nil)
        solubleButton.accessibilityLabel = "Water soluble"
        solubleButton.accessibilityHint = "Water dissolves the pencil's marks, like a watercolour pencil."
        solubleButton.addAction(UIAction { [weak self] _ in self?.toggleSoluble() }, for: .touchUpInside)
        buildSmallButton(chiselButton, title: "Chisel", image: nil)
        chiselButton.accessibilityLabel = "Chisel nib"
        chiselButton.accessibilityHint = "A chisel nib, its broad edge across the way the Pencil leans: lines broad or thin by direction, with slanted ends. Off, the nib sits square across the stroke."
        chiselButton.addAction(UIAction { [weak self] _ in self?.toggleChisel() }, for: .touchUpInside)
        buildStampOptions()
        tipNameLabel.numberOfLines = 4
        tipNameLabel.textAlignment = .center
        tipNameLabel.textColor = .white
        tipNameLabel.isHidden = true
        // The tray is as wide as the tool's button, less a sliver each side.
        for v in [tipNameLabel, sizeScrub, gradeScrub, loadScrub, waterScrub, presenceScrub, densityScrub, shapeButton, keepPatternButton, rinseButton,
                  solubleButton, chiselButton, dryTimeScrub, dryButton, stampScrub, inkScrub] as [UIView] {
            v.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth - 4).isActive = true
            toolOptions.addArrangedSubview(v)
        }
        toolOptions.axis = .vertical
        toolOptions.spacing = 2
        toolOptions.alignment = .center
        // + at the foot of a brush's settings saves it as a preset.
        var addConfig = UIButton.Configuration.plain()
        addConfig.image = UIImage(systemName: "plus")
        addConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        addPresetButton.configuration = addConfig
        addPresetButton.accessibilityLabel = "Save preset"
        addPresetButton.addAction(UIAction { [weak self] _ in self?.savePreset() }, for: .touchUpInside)
        addPresetButton.translatesAutoresizingMaskIntoConstraints = false
        addPresetButton.heightAnchor.constraint(equalToConstant: 34).isActive = true
        addPresetButton.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth - 4).isActive = true
        toolOptions.addArrangedSubview(addPresetButton)
        // Each brush's presets, under its picture: tap one to use it (the
        // settings fold away), hold one to put them in order or delete them.
        for kind in Self.toolOrder { buildPresetTray(kind) }
        let trayStack = toolTrayStack
        trayStack.addArrangedSubview(toolOptions)
        trayStack.axis = .vertical
        trayStack.spacing = 2
        // The top tucks under the tool's picture (see placeTray).
        trayStack.layoutMargins = UIEdgeInsets(top: 6 + Self.trayTuck, left: 0, bottom: 6, right: 0)
        trayStack.isLayoutMarginsRelativeArrangement = true
        trayStack.translatesAutoresizingMaskIntoConstraints = false
        toolTray.backgroundColor = BarView.fill
        // A rounded box whose top tucks under the tool's picture.
        toolTray.layer.cornerRadius = Self.toolCorner
        toolTray.layer.cornerCurve = .continuous
        toolTray.overrideUserInterfaceStyle = .dark
        toolTray.clipsToBounds = true
        toolTray.addSubview(trayStack)
        NSLayoutConstraint.activate([
            toolTray.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth),
            trayStack.topAnchor.constraint(equalTo: toolTray.topAnchor),
            trayStack.bottomAnchor.constraint(equalTo: toolTray.bottomAnchor),
            trayStack.leadingAnchor.constraint(equalTo: toolTray.leadingAnchor, constant: 2),
            trayStack.trailingAnchor.constraint(equalTo: toolTray.trailingAnchor, constant: -2),
        ])
        buildGuideTray()

        // Over the tools: Move, Zoom and the brushes used last.
        let viewPanel = makeSidebarPanel()
        recentBrushButton.setImage(UIImage(systemName: "clock.arrow.circlepath",
                                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)),
                                   for: .normal)
        recentBrushButton.tintColor = UIColor(white: 0.62, alpha: 1)
        recentBrushButton.accessibilityLabel = "Recent brushes"
        recentBrushButton.addTarget(self, action: #selector(recentBrushesTapped), for: .touchUpInside)
        recentBrushButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            recentBrushButton.widthAnchor.constraint(equalToConstant: 36),
            recentBrushButton.heightAnchor.constraint(equalToConstant: Self.recentBrushRowHeight),
        ])
        // Move, Zoom, the reference images and the recent brushes in a tray
        // of their own, as the brush settings are, so they show over a light
        // page or background.
        // The tray comes out of the screen's left edge.
        let viewTrayStack = UIStackView(arrangedSubviews: [moveB, zoomB, referencesB, referenceScrub, recentBrushButton])
        viewTrayStack.axis = .vertical
        viewTrayStack.alignment = .center
        viewTrayStack.spacing = 8
        viewTrayStack.setCustomSpacing(2, after: referencesB)
        viewTrayStack.layoutMargins = UIEdgeInsets(top: 6, left: 0, bottom: 4, right: 0)
        viewTrayStack.isLayoutMarginsRelativeArrangement = true
        viewTrayStack.translatesAutoresizingMaskIntoConstraints = false
        viewTray.backgroundColor = BarView.fill
        viewTray.layer.cornerRadius = Self.toolCorner
        viewTray.layer.cornerCurve = .continuous
        viewTray.layer.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        viewTray.overrideUserInterfaceStyle = .dark
        viewTray.translatesAutoresizingMaskIntoConstraints = false
        viewTray.addSubview(viewTrayStack)
        NSLayoutConstraint.activate([
            viewTrayStack.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth),
            viewTrayStack.topAnchor.constraint(equalTo: viewTray.topAnchor),
            viewTrayStack.bottomAnchor.constraint(equalTo: viewTray.bottomAnchor),
            // Its buttons stay in the middle of the column.
            viewTrayStack.leadingAnchor.constraint(equalTo: viewTray.leadingAnchor,
                                                   constant: (Self.sidebarWidth - Self.toolButtonWidth) / 2),
            viewTrayStack.trailingAnchor.constraint(equalTo: viewTray.trailingAnchor),
        ])
        viewPanel.contentView.addSubview(viewTray)
        palette.contentView.addSubview(toolList)
        buildActiveTray()

        // The sections, one above the other, centred top to bottom in the
        // space between the top bar and the bottom of the screen. When they
        // are taller than that space, dragging any of them slides them all.
        // Move and Zoom at the top, then the active brushes, the tools, the
        // imported brushes and their presets, and the scratch paper.
        let sidebar = UIStackView(arrangedSubviews: [viewPanel, activeSection, palette, importedSection, importedPresetSection] + (scratchView.map { [$0] } ?? []))
        sidebar.axis = .vertical
        sidebar.spacing = 8
        sidebar.setCustomSpacing(4, after: viewPanel)
        sidebar.setCustomSpacing(4, after: activeSection)
        sidebar.setCustomSpacing(4, after: importedSection)
        sidebar.setCustomSpacing(4, after: importedPresetSection)
        sidebar.alignment = .leading
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        // Clipped at the top bar's bottom edge, so what slides up goes out
        // of sight under it.
        sidebarClip.clipsToBounds = true
        sidebarClip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(sidebarClip)
        sidebarClip.addSubview(sidebar)
        sidebarView = sidebar
        // A finger or the Pencil slides it, from any part of it (a tap
        // still picks a tool, and a hold puts them in order).
        sidebarPan.addTarget(self, action: #selector(sidebarDragged(_:)))
        sidebarPan.delegate = self
        sidebar.addGestureRecognizer(sidebarPan)
        // To the right, off a brush: the brush comes out instead.
        sidebar.addGestureRecognizer(toolPull)
        sidebarPan.require(toFail: toolPull)
        // A trackpad's or mouse's scrolling, anywhere over the column (no
        // touches: see gestureRecognizer(_:shouldReceive:)).
        sidebarScroll.addTarget(self, action: #selector(sidebarScrolled(_:)))
        sidebarScroll.allowedScrollTypesMask = .all
        sidebarScroll.delegate = self
        view.addGestureRecognizer(sidebarScroll)
        // The page's angle rides just above the sidebar's top, but never
        // under the top bar (over Move, if the sidebar has slid that high).
        var turnConfig = UIButton.Configuration.plain()
        turnConfig.baseForegroundColor = UIColor(white: 0.3, alpha: 1)
        turnConfig.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4)
        turnConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a
            a.font = UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
            return a
        }
        turnLabel.configuration = turnConfig
        turnLabel.accessibilityLabel = "Page angle"
        turnLabel.accessibilityHint = "Puts the page back square, at its whole size"
        turnLabel.addAction(UIAction { [weak self] _ in self?.squareUpView() }, for: .touchUpInside)
        turnLabel.isHidden = true
        turnLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(turnLabel)
        let area = UILayoutGuide()
        view.addLayoutGuide(area)
        sidebarArea = area

        // The sidebar's top: where it was dragged to, or centred (see
        // layoutSidebar). Not required, so it can never pull on anything.
        let top = sidebar.topAnchor.constraint(equalTo: sidebarClip.topAnchor, constant: 12)
        top.priority = UILayoutPriority(999)
        sidebarTop = top
        let leading = sidebarClip.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        sidebarLeading = leading
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            area.topAnchor.constraint(equalTo: panel.bottomAnchor, constant: 12),
            area.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -12),
            sidebarClip.topAnchor.constraint(equalTo: panel.bottomAnchor),
            sidebarClip.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            leading,
            // Room for a tool picked up to grow a little.
            sidebarClip.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: 12),
            sidebar.leadingAnchor.constraint(equalTo: sidebarClip.leadingAnchor),
            top,
            {
                let c = turnLabel.bottomAnchor.constraint(equalTo: sidebar.topAnchor, constant: -2)
                c.priority = .defaultHigh
                return c
            }(),
            turnLabel.topAnchor.constraint(greaterThanOrEqualTo: panel.bottomAnchor, constant: 2),
            {
                let c = turnLabel.centerXAnchor.constraint(equalTo: toolList.centerXAnchor)
                c.priority = .defaultHigh
                return c
            }(),
            // It stays when the sidebar is hidden.
            turnLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 4),

            toolList.topAnchor.constraint(equalTo: palette.contentView.topAnchor, constant: 8),
            toolList.bottomAnchor.constraint(equalTo: palette.contentView.bottomAnchor, constant: -8),
            // From the screen's edge: the pictures run off it.
            toolList.leadingAnchor.constraint(equalTo: palette.contentView.leadingAnchor),
            toolList.trailingAnchor.constraint(equalTo: palette.contentView.trailingAnchor),
            toolList.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),

            viewPanel.widthAnchor.constraint(equalTo: palette.widthAnchor),
            activeSection.widthAnchor.constraint(equalTo: palette.widthAnchor),
            importedSection.widthAnchor.constraint(equalTo: palette.widthAnchor),
            importedPresetSection.widthAnchor.constraint(equalTo: palette.widthAnchor),
            viewTray.topAnchor.constraint(equalTo: viewPanel.contentView.topAnchor, constant: 4),
            viewTray.bottomAnchor.constraint(equalTo: viewPanel.contentView.bottomAnchor, constant: -4),
            viewTray.leadingAnchor.constraint(equalTo: viewPanel.contentView.leadingAnchor),
        ])
        if let sv = scratchView {
            // The scratch paper as wide as the column, as tall as the space
            // under the top bar.
            NSLayoutConstraint.activate([
                sv.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
                sv.heightAnchor.constraint(equalTo: area.heightAnchor),
            ])
        }
        presets = ToolPreset.load()
        rebuildPresets()
        rebuildImportedButtons()
        layActiveLayer(below: panel)
        buildSidebarToggle()
        if let saved = UserDefaults.standard.object(forKey: Self.sidebarOffsetKey) as? Double {
            sidebarOffset = CGFloat(saved)
        }
    }

    private static func sidebarID(_ kind: ToolKind) -> String { "tool.\(kind.rawValue)" }

    /// The sidebar's buttons top to bottom, by name.
    private var sidebarOrder: [String] {
        toolColumn.arrangedSubviews.compactMap { v in sidebarButtons.first(where: { $0.value === v })?.key }
    }

    // MARK: - Hiding the sidebar

    private static let sidebarHiddenKey = "sidebarHidden"
    /// How far left the sidebar goes to be out of sight.
    private static let sidebarAway: CGFloat = sidebarWidth + 4

    /// The arrow that hides the sidebar, over the page's left edge.
    private func buildSidebarToggle() {
        guard let area = sidebarArea else { return }
        sidebarToggle.translatesAutoresizingMaskIntoConstraints = false
        sidebarToggle.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.setSidebarHidden(!self.sidebarHidden)
        }, for: .touchUpInside)
        // Under the active brushes' tray, when that lies there.
        view.insertSubview(sidebarToggle, belowSubview: activeLayer)
        let x = sidebarToggle.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: sidebarToggleX)
        sidebarToggleLeading = x
        NSLayoutConstraint.activate([x, sidebarToggle.centerYAnchor.constraint(equalTo: area.centerYAnchor)])
        // As it was left.
        guard UserDefaults.standard.bool(forKey: Self.sidebarHiddenKey) else { return }
        sidebarHidden = true
        placeSidebar()
        showSidebarParts()
        sidebarToggle.turn(true)
    }

    private var sidebarToggleX: CGFloat {
        sidebarHidden ? 6 : Self.sidebarWidth - 4
    }

    /// Slides the sidebar off the screen's left edge, or back. The page
    /// stays where it is.
    private func setSidebarHidden(_ hide: Bool) {
        guard hide != sidebarHidden else { return }
        endReorder()
        view.layoutIfNeeded()
        sidebarHidden = hide
        UserDefaults.standard.set(hide, forKey: Self.sidebarHiddenKey)
        if !hide { showSidebarParts() }
        UIView.animate(withDuration: 0.32, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut], animations: {
            if !hide { self.sidebarToggle.turn(false) }
            self.placeSidebar()
            self.layoutActiveTray()
            self.view.layoutIfNeeded()
        }, completion: { _ in
            // (Unless it was brought back meanwhile.)
            guard hide, self.sidebarHidden else { return }
            self.showSidebarParts()
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.sidebarToggle.turn(true)
            }
        })
        UIAccessibility.post(notification: .layoutChanged, argument: sidebarToggle)
    }

    private func placeSidebar() {
        sidebarLeading?.constant = sidebarHidden ? -Self.sidebarAway : 0
        placeSidebarToggle()
    }

    private func placeSidebarToggle() {
        guard let x = sidebarToggleLeading, x.constant != sidebarToggleX else { return }
        x.constant = sidebarToggleX
    }

    /// Off the screen, nothing in it (nor the tray, in its dock) is there
    /// for a touch or VoiceOver.
    private func showSidebarParts() {
        sidebarClip.isHidden = sidebarHidden
        activeTray.isHidden = sidebarHidden && active.docked
    }

    /// Two fingers on a trackpad, or a mouse's wheel, over the sidebar
    /// slide it, and it glides on a little as they stop.
    @objc private func sidebarScrolled(_ g: UIPanGestureRecognizer) {
        sidebarDragged(g)
        guard g.state == .ended, sidebarHeld == nil, let top = sidebarTop else { return }
        let on = clampedSidebarOffset(top.constant + g.velocity(in: sidebarClip).y * 0.12)
        guard abs(on - top.constant) > 1 else { return }
        sidebarOffset = on
        UserDefaults.standard.set(Double(on), forKey: Self.sidebarOffsetKey)
        UIView.animate(withDuration: 0.4, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
            self.layoutSidebar()
            self.view.layoutIfNeeded()
        }
    }

    /// Whether the pointer is over the sidebar's column, and nothing lies
    /// over that (the projects, a tray).
    private func pointsAtSidebar(_ g: UIGestureRecognizer) -> Bool {
        let p = g.location(in: view)
        guard !sidebarHidden, sidebarClip.frame.contains(p), let hit = view.hitTest(p, with: nil) else { return false }
        let mine: [UIView?] = [sidebarClip, activeTray, turnLabel, reorderCatcher, canvasView]
        return mine.contains { $0.map { hit.isDescendant(of: $0) } ?? false }
    }

    // MARK: - Sliding the sidebar

    /// Puts the sidebar's top where it was dragged to, or, before it was
    /// moved, where the tools and presets are centred in the space under
    /// the top bar.
    private func layoutSidebar() {
        guard let top = sidebarTop, let area = sidebarArea, let sidebar = sidebarView,
              sidebarClip.bounds.height > 0 else { return }
        // Being put in order: it stays where it is (see beginReorder).
        if let held = sidebarHeld {
            if abs(top.constant - held) > 0.5 { top.constant = held }
            return
        }
        // As tall as what is in it now.
        sidebarClip.layoutIfNeeded()
        let areaTop = area.layoutFrame.minY - sidebarClip.frame.minY
        let want: CGFloat
        if let o = sidebarOffset {
            want = clampedSidebarOffset(o)
        } else {
            // Centred; when taller than the space (as it is with the scratch
            // paper under it), from its top.
            let content = sidebar.bounds.height
            var y = areaTop + max(0, (area.layoutFrame.height - content) / 2)
            // High enough to show an imported brush's settings, as they are
            // low down the column, but no higher: its picture is over them.
            if toolTray.isDescendant(of: importedSection) {
                let foot = toolTray.convert(toolTray.bounds, to: sidebar).maxY + Self.paperMargin
                y = min(y, area.layoutFrame.maxY - sidebarClip.frame.minY - foot)
            } else if active.docked && toolTray.isDescendant(of: activeTray) {
                let foot = activeDock.convert(activeDock.bounds, to: sidebar).maxY
                y = min(y, area.layoutFrame.maxY - sidebarClip.frame.minY - foot)
            }
            want = clampedSidebarOffset(y)
        }
        if abs(top.constant - want) > 0.5 { top.constant = want }
    }

    /// The sidebar goes down as far as keeps the tools' foot above the bottom
    /// of its space (or to its top, when it is taller than that down to
    /// there), and up as far as leaves the last of the tools under the top
    /// bar, or shows the scratch paper's foot at the bottom of the space,
    /// whichever is higher up.
    private func clampedSidebarOffset(_ offset: CGFloat) -> CGFloat {
        guard let sidebar = sidebarView, let area = sidebarArea, sidebarClip.bounds.height > 0 else { return offset }
        let foot = toolList.convert(toolList.bounds, to: sidebar).maxY
        let areaTop = area.layoutFrame.minY - sidebarClip.frame.minY
        let areaBottom = area.layoutFrame.maxY - sidebarClip.frame.minY
        let lo = min(areaTop - foot + 64, areaBottom - sidebar.bounds.height)
        let hi = max(areaTop, areaBottom - foot - 6)
        return min(max(offset, lo), hi)
    }

    @objc private func sidebarDragged(_ g: UIPanGestureRecognizer) {
        guard let top = sidebarTop else { return }
        switch g.state {
        case .began:
            // Being put in order itself, it stays so while it is slid.
            if reorderScope == .tray { endReorder() }
            sidebarDragStart = top.constant
        case .changed:
            let from = sidebarDragStart
            let y = from + g.translation(in: sidebarClip).y
            let within = clampedSidebarOffset(y)
            if sidebarHeld != nil {
                // Held a little past its limits, it is not thrown back to
                // them: it can only be slid their way.
                sidebarHeld = y < from ? max(y, min(within, from)) : min(y, max(within, from))
                reorderSlid = true
            } else {
                sidebarOffset = within
            }
            layoutSidebar()
        case .ended, .cancelled:
            if sidebarHeld == nil, let o = sidebarOffset { UserDefaults.standard.set(Double(o), forKey: Self.sidebarOffsetKey) }
        default:
            break
        }
    }

    /// Whether a touch may slide the sidebar: not on a setting, which it
    /// slides instead, nor on the scratch paper, where the Pencil paints (a
    /// finger there slides the sidebar by the paper's own gesture), nor a
    /// resting palm.
    private func slidesSidebar(_ touch: UITouch) -> Bool {
        var v = touch.view
        while let u = v, u !== sidebarView {
            if u is ScrubControl || u === scratchView { return false }
            v = u.superview
        }
        return touch.majorRadius - touch.majorRadiusTolerance < 55
    }

    /// A tool button's width; the settings tray under it is as wide.
    private static let toolButtonWidth: CGFloat = 56
    /// The sidebar's column, from the screen's edge (the page starts at
    /// twice its centre, see updateCanvasInsets).
    private static let sidebarWidth: CGFloat = 80
    /// Where a tool's tip sits from the column's right edge: the selected
    /// tool is pulled out a little further than the rest.
    private static let tipOut: CGFloat = 4
    private static let tipIn: CGFloat = 10
    /// The same for the imported brushes' strokes, short of the torn edge of
    /// the paper they are on. (The selected one's mark ends 4 points past
    /// its stroke, in line with the settings under it.)
    private static let strokeOut: CGFloat = 16
    private static let strokeIn: CGFloat = 22
    /// The paper left above and under them, its torn edges in it.
    private static let paperMargin: CGFloat = 16
    /// How far the settings tray's top tucks under its tool's picture.
    private static let trayTuck: CGFloat = 12

    /// A button showing a picture (a tool, the knife), as wide as the
    /// column; its height follows the picture (see refreshToolArt).
    private func makeArtButton(label: String, width: CGFloat? = nil) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.contentInsets = .zero
        config.background.backgroundColor = .clear
        let b = UIButton(configuration: config)
        b.accessibilityLabel = label
        b.largeContentTitle = label
        b.showsLargeContentViewer = true
        b.widthAnchor.constraint(equalToConstant: width ?? Self.sidebarWidth).isActive = true
        let h = b.heightAnchor.constraint(equalToConstant: 30)
        h.isActive = true
        artHeights[ObjectIdentifier(b)] = h
        return b
    }

    /// Draws each pictured button for what it shows now: the tool's size
    /// picture whose tip is as wide as its mark (drawn a little larger or
    /// smaller to match, see ToolArt.pick), its tip in its colour (not the
    /// sponge's or the marker's) as its settings have it (ToolArt.Look), turned round while
    /// its other end is in use, and pulled out when selected. Only the
    /// ones that changed are drawn again.
    private func refreshToolArt() {
        var items: [(UIButton, String, SIMD3<Float>?, Bool, Bool, CGFloat, ToolArt.Look?)] = []
        for kind in Self.toolOrder {
            guard let b = paletteButtons[kind], let p = prefs[kind] else { continue }
            let pick = ToolArt.pick(kind, width: markWidth(radius: p.radius))
            let on = brushActive && activeInHand == nil && kind == currentTool
            let flipped = on && erasing
            items.append((b, ToolArt.name(kind, index: pick.index),
                          kind == .sponge ? nil : Self.srgb(p.color),
                          flipped, on, pick.scale, look(kind, p)))
        }
        items.append((cutButton, "tool-cut", nil, false, cutMode, 1, nil))
        items.append((rulerButton, rulerOverlay.kind.artName, nil, false, rulerOverlay.isShown, 1, nil))
        items.append((stampButton, "tool-stamp", nil, false, stampMode, 1, nil))
        func steps(_ c: SIMD3<Float>) -> String {
            "\(Int((c.x * 63).rounded())),\(Int((c.y * 63).rounded())),\(Int((c.z * 63).rounded()))"
        }
        for (b, name, color, flipped, on, scale, look) in items {
            let c = color.map(steps) ?? "-"
            let key = "\(name) \(c) \(flipped) \(on) \(Int((scale * 100).rounded())) \(look?.key ?? "-")"
            let id = ObjectIdentifier(b)
            guard artHeights[id] != nil, artDrawn[id] != key,
                  let image = ToolArt.strip(name, width: Self.sidebarWidth, tipInset: on ? Self.tipOut : Self.tipIn,
                                            color: color, flipped: flipped, scale: scale, look: look) else { continue }
            artDrawn[id] = key
            b.configuration?.image = image.withRenderingMode(.alwaysOriginal)
            artHeights[id]?.constant = image.size.height
        }
        // The imported brushes: a stroke of each, on their sheet of paper, in
        // the imported tool's colour.
        let paint = Self.legibleOnPaper(prefs[.imported].map { Self.srgb($0.color) } ?? .zero)
        for (id, b) in importedButtons {
            let on = brushActive && activeInHand == nil && currentTool == .imported && currentImportedTip?.id == id
            let key = "preview \(steps(paint)) \(on && erasing) \(on)", button = ObjectIdentifier(b)
            guard artHeights[button] != nil, artDrawn[button] != key else { continue }
            let image = ToolArt.preview(id, name: ImportedBrushes.shared.tip(id)?.name ?? "", width: Self.sidebarWidth,
                                        inset: on ? Self.strokeOut : Self.strokeIn, color: paint,
                                        selected: on, inverted: on && erasing)
            artDrawn[button] = key
            b.configuration?.image = image.withRenderingMode(.alwaysOriginal)
            artHeights[button]?.constant = image.size.height
        }
        // Their presets: the same at each one's size and opacity, the one
        // the brush in use is set to marked as it is.
        let inHand = brushActive && activeInHand == nil && currentTool == .imported ? currentImportedTip.map {
            ImportedBrushes.Preset(brush: $0.id, size: sizeScrub.value, opacity: loadScrub.value)
        } : nil
        for (preset, b) in importedPresetButtons {
            let on = preset == inHand
            let key = "preset \(steps(paint)) \(on && erasing) \(on)", button = ObjectIdentifier(b)
            guard artHeights[button] != nil, artDrawn[button] != key,
                  let e = ImportedBrushes.shared.entry(preset.brush) else { continue }
            let mark = markWidth(radius: BrushTip.diameter(slider: preset.size, settings: e.settings) / 2)
            let image = ToolArt.preview(preset.brush, name: "\(Self.percent(preset.size)) \(e.tip.name)", width: Self.sidebarWidth,
                                        inset: on ? Self.strokeOut : Self.strokeIn, color: paint,
                                        selected: on, inverted: on && erasing, mark: mark,
                                        opacity: CGFloat(BrushTip.opacityLoad(slider: preset.opacity, settings: e.settings)))
            artDrawn[button] = key
            b.configuration?.image = image.withRenderingMode(.alwaysOriginal)
            artHeights[button]?.constant = image.size.height
        }
        refreshActiveArt()
    }

    /// `color`, darkened as far as it takes to show on white paper (sRGB,
    /// 0...1).
    private static func legibleOnPaper(_ color: SIMD3<Float>) -> SIMD3<Float> {
        let light = 0.2126 * color.x + 0.7152 * color.y + 0.0722 * color.z
        return light > 0.7 ? color * (0.7 / light) : color
    }

    /// What a tool's picture shows of these settings (see ToolArt.Look).
    private func look(_ kind: ToolKind, _ p: ToolPrefs) -> ToolArt.Look? {
        ToolArt.Look.of(kind, load: p.load, water: p.water, density: p.paintDensity,
                        hardness: p.hardness, soluble: p.soluble)
    }

    /// A brush's mark across, in points on screen (its radius is in screen
    /// pixels on an unzoomed canvas).
    private func markWidth(radius: Float) -> CGFloat {
        let scale = view.traitCollection.displayScale > 0 ? view.traitCollection.displayScale : 2
        return CGFloat(radius) * 2 / scale
    }

    /// UIColor (any colour space) -> sRGB components, 0...1.
    private static func srgb(_ c: UIColor) -> SIMD3<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD3<Float>(Float(min(max(r, 0), 1)), Float(min(max(g, 0), 1)), Float(min(max(b, 0), 1)))
    }
    private static let toolCorner: CGFloat = 10

    /// Rounds a sidebar button with a mask of its own (SidebarButton), so
    /// the corners that meet the settings tray can be squared off (see
    /// updateToolPalette); the button's own background stays square.
    private static func squareOffCorners(_ b: UIButton) {
        b.configuration?.cornerStyle = .fixed
        b.configuration?.background.cornerRadius = 0
        (b as? SidebarButton)?.corner = toolCorner
    }

    /// What is being put in order: everything in the sidebar at once (the
    /// tray of active brushes too, while it is docked there), or a tray over
    /// the canvas by itself.
    private enum ReorderScope { case sidebar, tray }

    /// An item of one of the lists was held. Every list of its scope
    /// jiggles, each to be put in order within itself. The settings are put
    /// away first, which moves what lies under them: the sidebar (or the
    /// tray) shifts by as much the other way, so the item stays under the
    /// finger, and stays put until they are done. A touch anywhere else
    /// ends it: a clear layer just under that part of the screen catches it.
    private func beginReorder(_ list: JiggleList, at item: UIView) {
        endReorder()
        let scope: ReorderScope = list.isDescendant(of: activeTray) && !active.docked ? .tray : .sidebar
        func height() -> CGFloat { item.convert(CGPoint(x: item.bounds.midX, y: item.bounds.midY), to: view).y }
        view.layoutIfNeeded()
        let before = height()
        reorderScope = scope
        reorderSlid = false
        if scope == .sidebar { sidebarHeld = sidebarTop?.constant }
        putSettingsAway(scope)
        view.layoutIfNeeded()
        let moved = before - height()
        if scope == .sidebar {
            sidebarShift = moved
            sidebarHeld = sidebarHeld.map { $0 + moved }
            layoutSidebar()
        } else {
            activeY?.constant += moved
        }
        view.layoutIfNeeded()
        for l in reorderLists(scope) { l.setEditing(true) }
        let catcher = reorderCatcher ?? {
            let c = UIControl()
            c.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            c.addAction(UIAction { [weak self] _ in self?.endReorder() }, for: .touchDown)
            return c
        }()
        reorderCatcher = catcher
        catcher.frame = view.bounds
        view.insertSubview(catcher, belowSubview: scope == .tray ? activeLayer : sidebarClip)
    }

    private func endReorder() {
        guard let scope = reorderScope else { return }
        for list in reorderLists(scope) { list.setEditing(false) }
        reorderScope = nil
        reorderCatcher?.removeFromSuperview()
        // Slid meanwhile, the sidebar stays there; else it goes back as the
        // settings do.
        if let held = sidebarHeld, reorderSlid {
            sidebarOffset = held - sidebarShift
            UserDefaults.standard.set(Double(held - sidebarShift), forKey: Self.sidebarOffsetKey)
        }
        sidebarHeld = nil
        sidebarShift = 0
        placeTray()
        updateToolPalette()
        view.setNeedsLayout()
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.view.layoutIfNeeded()
        }
    }

    private func reorderLists(_ scope: ReorderScope) -> [JiggleList] {
        let tray = [activeTray.brushList, activeTray.colorList]
        guard scope == .sidebar else { return tray }
        return [toolList, importedList, importedPresetList] + Self.toolOrder.compactMap { presetLists[$0] }
            + (active.docked ? tray : [])
    }

    /// One section of the left sidebar (no tray: its icons sit on the gutter).
    private func makeSidebarPanel() -> BarView {
        let p = BarView()
        p.translatesAutoresizingMaskIntoConstraints = false
        return p
    }

    /// An icon button in the sidebar, the size of a tool's.
    private func makeSidebarIcon(_ symbol: String, label: String) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: symbol)
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 2, bottom: 6, trailing: 2)
        let b = SidebarButton(configuration: config)
        b.accessibilityLabel = label
        b.largeContentTitle = label
        b.showsLargeContentViewer = true
        b.widthAnchor.constraint(equalToConstant: 56).isActive = true
        b.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return b
    }

    // MARK: - The stamp

    /// The stamp's settings: which stamp (a small picture of it; slide to
    /// go through them) and how much ink the pad gives it.
    private func buildStampOptions() {
        stampScrub.picture = { [weak self] v in self?.stampThumbnail(forValue: v) }
        stampScrub.format = { [weak self] v in
            guard let self = self else { return "" }
            let n = StampStore.shared.ids.count
            return n == 0 ? "None" : "\(self.stampIndex(forValue: v) + 1) of \(n)"
        }
        // The picture alone, a little larger; a tap opens the Stampbox.
        stampScrub.showsTitle = false
        stampScrub.pictureSide = 44
        stampScrub.onTap = { [weak self] in self?.openStampbox() }
        stampScrub.accessibilityHint = "Slide up or down to choose a stamp. Tap to make and edit stamps."
        stampScrub.addTarget(self, action: #selector(stampScrubChanged), for: .valueChanged)
        inkScrub.value = StampStore.shared.ink
        inkScrub.accessibilityLabel = "Stamp ink"
        inkScrub.accessibilityHint = "Slide up for more ink on the stamp, down for less."
        inkScrub.addTarget(self, action: #selector(stampInkChanged), for: .valueChanged)
        NotificationCenter.default.addObserver(self, selector: #selector(stampsChanged),
                                               name: StampStore.didChange, object: nil)
        refreshStampScrub()
    }

    @objc private func stampsChanged() { refreshStampScrub() }

    private func refreshStampScrub() {
        let ids = StampStore.shared.ids
        let n = ids.count
        if n > 1 {
            let last = Float(n - 1)
            stampScrub.snap = { ($0 * last).rounded() / last }
            stampScrub.step = 1 / last
        } else {
            stampScrub.snap = { _ in 0 }
            stampScrub.step = 1
        }
        stampScrub.travel = CGFloat(max(n - 1, 1)) * 24
        let i = StampStore.shared.selected.flatMap { ids.firstIndex(of: $0) } ?? 0
        stampScrub.value = n > 1 ? Float(i) / Float(n - 1) : 0
    }

    private func stampIndex(forValue v: Float) -> Int {
        let n = StampStore.shared.ids.count
        return n > 1 ? min(max(Int((v * Float(n - 1)).rounded()), 0), n - 1) : 0
    }

    private func stampThumbnail(forValue v: Float) -> UIImage? {
        let ids = StampStore.shared.ids
        guard !ids.isEmpty else { return UIImage(systemName: "square.dashed") }
        return StampStore.shared.thumbnail(ids[stampIndex(forValue: v)])
    }

    @objc private func stampScrubChanged() {
        let ids = StampStore.shared.ids
        guard !ids.isEmpty else { return }
        let id = ids[stampIndex(forValue: stampScrub.value)]
        if id != StampStore.shared.selected { StampStore.shared.selected = id }
    }

    @objc private func stampInkChanged() {
        StampStore.shared.ink = inkScrub.value
    }

    /// The stamp's button: the first tap takes the stamp up (with no stamps
    /// yet, the Stampbox opens to make one); a tap while it is in hand
    /// folds its settings away or brings them back. A tap on the stamp's
    /// picture in its settings opens the Stampbox.
    private func stampButtonTapped() {
        if StampStore.shared.ids.isEmpty {
            openStampbox()
        } else if stampMode {
            // As a brush: its settings fold away and come back.
            optionsCollapsed.toggle()
            placeTray()
        } else {
            selectStamp()
        }
    }

    private func openStampbox() {
        let box = StampboxViewController()
        box.onUse = { [weak self] _ in self?.selectStamp() }
        present(box, animated: true)
    }

    private func selectStamp() {
        setMode(move: false, cut: false, stamp: true)
        optionsCollapsed = false
        refreshStampScrub()
        inkScrub.value = StampStore.shared.ink
        showOptions(for: nil)
        if let c = prefs[colorTarget]?.color { showColor(c) }
        updateStampSide()
        placeTray()
        updateToolPalette()
    }

    /// Whether the Pencil down at `p`, away from the stamp, brings the stamp
    /// there: only on the page, and not as it closes a colour picker or
    /// reaches for a colour. (The colour history and a palette's tray lie
    /// over the page where it reaches them, and take touches only on their
    /// chips: one between two chips brought the stamp up to them.)
    private func stampComes(to p: CGPoint) -> Bool {
        guard let r = renderer, let cv = canvasView, presentedViewController == nil else { return false }
        let colors = colorHolder.convert(colorHolder.bounds, to: cv).insetBy(dx: -16, dy: -12)
        return !colors.contains(p) && r.isInsideFrame(viewPoint: p, scale: cv.contentScaleFactor)
    }

    /// The stamp shows on screen as wide as it prints on the page.
    private func updateStampSide() {
        guard stampMode, let r = renderer, let cv = canvasView else { return }
        let s = cv.contentScaleFactor
        let c = CGPoint(x: cv.bounds.midX, y: cv.bounds.midY)
        let a = r.canvasPoint(fromViewPoint: c, scale: s)
        let b = r.canvasPoint(fromViewPoint: CGPoint(x: c.x + 100, y: c.y), scale: s)
        let perPoint = CGFloat(simd_length(b - a)) / 100
        guard perPoint > 0 else { return }
        stampOverlay.side = CGFloat(StampStore.printSide * r.document.scale) / perPoint
    }

    /// A tap on the stamp: it prints there, in the current colour.
    private func printStamp(at p: CGPoint, angle: CGFloat) {
        guard let r = renderer, let cv = canvasView, editsEnabled, canvasShowing, !placing,
              let id = StampStore.shared.selected, let face = StampStore.shared.face(id) else { return }
        guard r.isInsideFrame(viewPoint: p, scale: cv.contentScaleFactor) else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        let k = r.document.scale
        let c = r.canvasPoint(fromViewPoint: p, scale: cv.contentScaleFactor)
        // The screen's turn on the page.
        let x = r.canvasDirection(fromViewVector: SIMD2<Float>(1, 0))
        let color = Self.linear(prefs[colorTarget]?.color ?? .black)
        r.printStamp(StampPrint(face: face, center: c / k, side: StampStore.printSide,
                                rotation: Float(angle) + atan2(x.y, x.x), color: color,
                                ink: StampStore.shared.ink, seed: Float.random(in: 0.001..<1)))
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    /// The guide's tray, under the Ruler while a guide shows: its Type, a
    /// menu of the ruler, circle, square and curve.
    private func buildGuideTray() {
        buildSmallButton(guideTypeButton, title: nil, image: nil)
        guideTypeButton.showsMenuAsPrimaryAction = true
        guideTypeButton.accessibilityLabel = "Guide Type"
        guideTypeButton.translatesAutoresizingMaskIntoConstraints = false
        guideTray.backgroundColor = BarView.fill
        guideTray.layer.cornerRadius = Self.toolCorner
        guideTray.layer.cornerCurve = .continuous
        guideTray.overrideUserInterfaceStyle = .dark
        guideTray.addSubview(guideTypeButton)
        NSLayoutConstraint.activate([
            guideTray.widthAnchor.constraint(equalToConstant: Self.toolButtonWidth),
            guideTypeButton.topAnchor.constraint(equalTo: guideTray.topAnchor, constant: 6 + Self.trayTuck),
            guideTypeButton.bottomAnchor.constraint(equalTo: guideTray.bottomAnchor, constant: -6),
            guideTypeButton.leadingAnchor.constraint(equalTo: guideTray.leadingAnchor, constant: 2),
            guideTypeButton.trailingAnchor.constraint(equalTo: guideTray.trailingAnchor, constant: -2),
        ])
        updateGuideType()
    }

    private func updateGuideType() {
        let kind = rulerOverlay.kind
        guideTypeButton.configuration?.title = kind.name
        guideTypeButton.configuration?.image = UIImage(systemName: kind.symbol)
        guideTypeButton.accessibilityValue = kind.name
        rulerButton.accessibilityLabel = kind.name
        guideTypeButton.menu = UIMenu(title: "Guide Type", children: GuideKind.allCases.map { k in
            UIAction(title: k.name, image: UIImage(systemName: k.symbol), state: k == kind ? .on : .off) { [weak self] _ in
                self?.rulerOverlay.setKind(k)
            }
        })
    }

    /// The sponge's own settings: a menu of outlines, a toggle that keeps
    /// the pattern of the last press for every press after it (each press
    /// otherwise forms a new sponge face and outline), and Rinse, which
    /// washes out what it has taken up.
    private func buildSpongeOptions() {
        for b in [shapeButton, keepPatternButton, rinseButton] { buildSmallButton(b, title: nil, image: nil) }
        shapeButton.showsMenuAsPrimaryAction = true
        shapeButton.accessibilityLabel = "Sponge Shape"
        keepPatternButton.accessibilityLabel = "Keep Pattern"
        keepPatternButton.addAction(UIAction { [weak self] _ in self?.toggleKeepPattern() }, for: .touchUpInside)
        rinseButton.accessibilityLabel = "Rinse Sponge"
        rinseButton.addAction(UIAction { [weak self] _ in self?.rinseSponge() }, for: .touchUpInside)
    }

    /// A settings button: a small icon over a caption.
    private func buildSmallButton(_ b: UIButton, title: String?, image: String?) {
        var config = UIButton.Configuration.plain()
        config.imagePlacement = .top
        config.imagePadding = 2
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { a in
            var a = a
            a.font = UIFont.preferredFont(forTextStyle: .caption2)
            return a
        }
        config.titleAlignment = .center
        config.title = title
        config.image = image.flatMap { UIImage(systemName: $0) }
        b.configuration = config
    }

    /// The pencil's water-soluble toggle: a drop, checked when on.
    private func updateSolubleOption() {
        let on = prefs[.pencil]?.soluble ?? false
        solubleButton.configuration?.image = SidebarIcons.soluble(on: on)
        solubleButton.configuration?.baseForegroundColor = on ? UIColor.tintColor : UIColor.secondaryLabel
        solubleButton.accessibilityValue = on ? "On" : "Off"
    }

    /// The marker's chisel toggle: a chisel's face, checked when on.
    private func updateChiselOption() {
        let on = prefs[.marker]?.chisel ?? false
        chiselButton.configuration?.image = SidebarIcons.chisel(on: on)
        chiselButton.configuration?.baseForegroundColor = on ? UIColor.tintColor : UIColor.secondaryLabel
        chiselButton.accessibilityValue = on ? "On" : "Off"
    }

    private func toggleChisel() {
        guard var p = prefs[.marker] else { return }
        p.chisel.toggle()
        prefs[.marker] = p
        updateChiselOption()
        pushTool()
    }

    private func toggleSoluble() {
        guard var p = prefs[.pencil] else { return }
        p.soluble.toggle()
        prefs[.pencil] = p
        updateSolubleOption()
        pushTool()
    }

    private func updateSpongeOptions() {
        guard let p = prefs[.sponge] else { return }
        let i = min(max(Int(p.shape.rounded()), 0), Self.spongeShapes.count - 1)
        shapeButton.configuration?.title = Self.spongeShapes[i].name
        shapeButton.configuration?.image = UIImage(systemName: Self.spongeShapes[i].symbol)
        shapeButton.accessibilityValue = Self.spongeShapes[i].name
        shapeButton.menu = UIMenu(title: "Sponge Shape", children: Self.spongeShapes.enumerated().map { j, s in
            UIAction(title: s.name, image: UIImage(systemName: s.symbol), state: j == i ? .on : .off) { [weak self] _ in
                self?.setSpongeShape(Float(j))
            }
        })
        let kept = p.keptSeed != nil
        keepPatternButton.configuration?.title = "Keep pattern"
        keepPatternButton.configuration?.image = UIImage(systemName: kept ? "pin.fill" : "pin")
        keepPatternButton.configuration?.baseForegroundColor = kept ? UIColor.tintColor : UIColor.secondaryLabel
        keepPatternButton.accessibilityValue = kept ? "On" : "Off"
        updateRinseButton()
    }

    /// Rinse is dimmed while the sponge is clean.
    private func updateRinseButton() {
        let used = renderer?.spongeHolds == true || scratchRenderer?.spongeHolds == true
        rinseButton.configuration?.title = "Rinse"
        rinseButton.configuration?.image = UIImage(systemName: used ? "drop.fill" : "drop")
        rinseButton.configuration?.baseForegroundColor = used ? UIColor.tintColor : UIColor.secondaryLabel
        rinseButton.isEnabled = used
        rinseButton.accessibilityValue = used ? "Used" : "Clean"
    }

    /// The sponge keeps the ink, paint and graphite it takes up from one
    /// stroke to the next, on the page and on the scratch paper, until this.
    private func rinseSponge() {
        renderer?.rinseSponge()
        scratchRenderer?.rinseSponge()
        updateRinseButton()
    }

    private func setSpongeShape(_ shape: Float) {
        guard var p = prefs[.sponge] else { return }
        p.shape = shape
        prefs[.sponge] = p
        updateSpongeOptions()
        pushTool()
    }

    /// On: every press after this one has the last press's face and outline
    /// (a fresh one if the sponge has not been used yet). Off: new each press.
    private func toggleKeepPattern() {
        guard var p = prefs[.sponge] else { return }
        p.keptSeed = p.keptSeed == nil ? (renderer?.lastSpongeSeed ?? Float.random(in: 0..<1)) : nil
        prefs[.sponge] = p
        updateSpongeOptions()
        pushTool()
    }

    // MARK: - Presets

    /// A tool's current settings as a preset.
    private func preset(of kind: ToolKind) -> ToolPreset? {
        guard let p = prefs[kind] else { return nil }
        let sponge = kind == .sponge
        return ToolPreset(tool: kind.rawValue, radius: p.radius, load: p.load, water: p.water,
                          presence: p.presence, paintDensity: p.paintDensity,
                          color: ToolPreset.components(of: p.color),
                          shape: sponge ? p.shape : nil, patternSeed: sponge ? p.keptSeed : nil,
                          soluble: kind == .pencil ? p.soluble : nil,
                          hardness: kind == .pencil ? p.hardness : nil,
                          chisel: kind == .marker ? p.chisel : nil)
    }

    private func savePreset() {
        if brushActive, currentTool == .imported {
            saveImportedPreset()
            return
        }
        guard brushActive, let preset = preset(of: currentTool) else { return }
        guard !presets.contains(preset) else { return }
        presets.append(preset)
        ToolPreset.save(presets)
        rebuildPresets()
        placeTray()
    }

    /// Takes up a preset (or a recent brush): its brush with its settings,
    /// which fold away under the brush's picture, leaving its presets.
    private func applyPreset(_ preset: ToolPreset) {
        setPrefs(from: preset)
        optionsCollapsed = true
        selectTool(preset.kind)
    }

    private func setPrefs(from preset: ToolPreset) {
        let kind = preset.kind
        guard var p = prefs[kind] else { return }
        // One of the six sizes (an older preset takes the nearest).
        p.radius = BrushSize.snapped(preset.radius, kind)
        p.load = preset.load
        p.water = preset.water
        p.presence = preset.presence
        p.paintDensity = preset.paintDensity
        if kind == .sponge {
            p.shape = preset.shape ?? 0
            p.keptSeed = preset.patternSeed
        }
        if kind == .marker { p.chisel = preset.chisel ?? false }
        if kind == .pencil {
            p.soluble = preset.soluble ?? false
            p.hardness = PencilGrade.snapped(preset.hardness ?? PencilGrade.defaultHardness)
        }
        p.color = preset.uiColor
        prefs[kind] = p
    }

    // Each tool's settings and the selected tool, kept across drawings and
    // launches; written when they have changed (checked with the autosave).
    private var savedToolSettings: ToolSettings?

    private func saveToolSettings() {
        let settings = ToolSettings(current: currentTool.rawValue,
                                    tools: (Self.toolOrder + [.imported]).compactMap { preset(of: $0) },
                                    order: sidebarOrder, importedBrush: currentImportedTip?.id)
        saveActive()
        guard settings != savedToolSettings else { return }
        settings.save()
        savedToolSettings = settings
    }

    /// A brush's tray of presets, under its picture (see placeTray).
    private func buildPresetTray(_ kind: ToolKind) {
        let list = JiggleList(axis: .vertical, inset: .zero)
        list.stack.spacing = 6
        list.stack.alignment = .fill
        // A preset's badge goes by its tip (the rest runs off the screen).
        list.badgeAnchor = { $0.subviews.last ?? $0 }
        list.onMove = { [weak self] from, to in
            guard let self = self, let shown = self.shownPresets[kind], from < shown.count, to < shown.count else { return }
            self.presets.insert(self.presets.remove(at: shown[from]), at: shown[to])
            ToolPreset.save(self.presets)
            self.rebuildPresets()
        }
        list.onDelete = { [weak self] i in
            guard let self = self, let shown = self.shownPresets[kind], i < shown.count else { return }
            self.presets.remove(at: shown[i])
            ToolPreset.save(self.presets)
            self.rebuildPresets()
            self.placeTray()
        }
        list.onHold = { [weak self, weak list] v in
            if let list = list { self?.beginReorder(list, at: v) }
        }
        // No tray: the pictures lie across the column as the tools do.
        let column = UIView()
        list.translatesAutoresizingMaskIntoConstraints = false
        column.addSubview(list)
        NSLayoutConstraint.activate([
            column.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
            list.topAnchor.constraint(equalTo: column.topAnchor),
            list.bottomAnchor.constraint(equalTo: column.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: column.trailingAnchor),
        ])
        presetLists[kind] = list
        presetTrays[kind] = column
    }

    /// Each brush's presets, under its picture: each is the brush's
    /// picture as it would look with those settings (the size whose tip is
    /// as wide as its mark, the tip in its colour), lying across the column
    /// as the tools do.
    private func rebuildPresets() {
        for kind in Self.toolOrder {
            let shown = presets.indices.filter { presets[$0].kind == kind }
            shownPresets[kind] = shown
            let rows: [UIView] = shown.map { i in
                let preset = presets[i]
                var config = UIButton.Configuration.plain()
                let pick = ToolArt.pick(kind, width: markWidth(radius: preset.radius))
                let c = preset.color + [0, 0, 0]
                config.image = ToolArt.strip(ToolArt.name(kind, index: pick.index), width: Self.sidebarWidth,
                                             tipInset: Self.tipIn,
                                             color: kind == .sponge ? nil : SIMD3<Float>(c[0], c[1], c[2]),
                                             flipped: false, scale: pick.scale, look: ToolArt.Look.of(preset))?
                    .withRenderingMode(.alwaysOriginal)
                config.contentInsets = .zero
                config.background.backgroundColor = .clear
                let height = config.image?.size.height ?? 30
                let b = UIButton(configuration: config)
                b.accessibilityLabel = "\(Self.toolNames[kind] ?? "Tool") preset, size \(BrushSize.name(ofRadius: preset.radius, kind))"
                b.accessibilityHint = "Hold to put the presets in order or delete them."
                b.addAction(UIAction { [weak self] _ in self?.applyPreset(preset) }, for: .touchUpInside)
                b.accessibilityCustomActions = [activeAction { ActiveBrush(preset: preset) }]
                let row = UIView()
                b.translatesAutoresizingMaskIntoConstraints = false
                row.addSubview(b)
                NSLayoutConstraint.activate([
                    b.topAnchor.constraint(equalTo: row.topAnchor),
                    b.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                    b.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                    b.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                    b.heightAnchor.constraint(equalToConstant: height),
                ])
                // Where the badge goes while they jiggle: by the tip.
                let tip = UIView()
                tip.isUserInteractionEnabled = false
                tip.translatesAutoresizingMaskIntoConstraints = false
                row.addSubview(tip)
                NSLayoutConstraint.activate([
                    tip.topAnchor.constraint(equalTo: row.topAnchor),
                    tip.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                    tip.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                    tip.widthAnchor.constraint(equalToConstant: 44),
                ])
                return row
            }
            presetLists[kind]?.setItems(rows)
        }
        // Centred anew for the trays' heights (see layoutSidebar).
        view.setNeedsLayout()
    }

    // MARK: - Colour history and palettes

    /// The palettes' list, from the palette button.
    private func palettesTapped() {
        guard presentedViewController == nil else { return }
        let picker = PalettePickerViewController(yours: Palettes.yours(), active: activePalette)
        picker.onPickColor = { [weak self] rgb in self?.applyColorPreset(rgb) }
        picker.onUse = { [weak self] group in self?.showPalette(group) }
        picker.onDeleteYours = { i in
            var groups = ColorGroups.load()
            guard i < groups.count else { return }
            groups.remove(at: i)
            ColorGroups.save(groups)
        }
        picker.modalPresentationStyle = .popover
        if let pop = picker.popoverPresentationController {
            pop.sourceView = paletteButton
            pop.sourceRect = paletteButton.bounds
            pop.permittedArrowDirections = [.up, .down]
        }
        present(picker, animated: true)
    }

    /// Lays `group` in the tray over the history (nil: takes it away).
    private func showPalette(_ group: ColorGroup?) {
        activePalette = group
        Palettes.saveActive(group)
        rebuildColorHistory()
    }

    /// As many chips as fit, once the row's width is known or changes.
    private func fitColorHistory() {
        let width = historyRow.bounds.width
        let fits = max(Int((width + Self.colorGap) / (Self.colorChip + Self.colorGap)), 0)
        guard fits != historyFits else { return }
        historyFits = fits
        // Not while the row is being laid out.
        DispatchQueue.main.async { [weak self] in self?.rebuildColorHistory() }
    }

    private func colorChip(_ rgb: [Float]) -> UIButton {
        let b = UIButton(type: .custom)
        b.backgroundColor = ColorPresets.uiColor(rgb)
        b.layer.cornerRadius = Self.colorChip / 2
        b.layer.borderWidth = 1
        b.layer.borderColor = UIColor(white: 1, alpha: 0.35).cgColor
        b.addAction(UIAction { [weak self] _ in self?.applyColorPreset(rgb) }, for: .touchUpInside)
        return b
    }

    /// A chip per colour used, newest on the left, as many as fit; and,
    /// while a palette is chosen, its colours in the tray over the
    /// history's right end, then the × that puts it away.
    private func rebuildColorHistory() {
        for v in historyRow.subviews { v.removeFromSuperview() }
        for v in paletteStack.arrangedSubviews { v.removeFromSuperview() }
        for (i, rgb) in recentColors.prefix(historyFits).enumerated() {
            let b = colorChip(rgb)
            b.accessibilityLabel = i == 0 ? "Last colour used" : "Recent colour \(i + 1)"
            b.frame = CGRect(x: CGFloat(i) * (Self.colorChip + Self.colorGap), y: 0,
                             width: Self.colorChip, height: Self.colorChip)
            Self.liftOffPage(b)
            b.layer.shadowPath = UIBezierPath(ovalIn: b.bounds).cgPath
            // Hold and drag it onto the palette to add it there.
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(historyChipHeld(_:)))
            hold.minimumPressDuration = 0.3
            b.addGestureRecognizer(hold)
            b.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Add to Palette") { [weak self] _ in
                self?.addToPalette(rgb)
                return true
            }]
            historyRow.addSubview(b)
        }
        if let palette = activePalette {
            // As many as fit with the × (a long palette shows its first).
            for (i, rgb) in palette.colors.prefix(max(historyFits - 1, 1)).enumerated() {
                let b = colorChip(rgb)
                b.accessibilityLabel = "\(palette.name), colour \(i + 1)"
                b.translatesAutoresizingMaskIntoConstraints = false
                b.widthAnchor.constraint(equalToConstant: Self.colorChip).isActive = true
                b.heightAnchor.constraint(equalToConstant: Self.colorChip).isActive = true
                paletteStack.addArrangedSubview(b)
            }
            paletteStack.addArrangedSubview(paletteCloseButton)
            paletteButton.accessibilityValue = palette.name
        } else {
            paletteButton.accessibilityValue = nil
        }
        paletteTray.isHidden = activePalette == nil
    }

    /// A history colour held and dragged: lifted from the row, it follows
    /// the finger; let go over the palette's tray (or the palette button)
    /// it joins the palette, over the active brushes' tray it joins those,
    /// anywhere else it goes back.
    @objc private func historyChipHeld(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: view)
        switch g.state {
        case .began:
            guard let chip = g.view, let i = historyRow.subviews.firstIndex(of: chip), i < recentColors.count else {
                return
            }
            draggedChip?.removeFromSuperview()
            let lifted = UIView(frame: chip.convert(chip.bounds, to: view))
            lifted.backgroundColor = chip.backgroundColor
            lifted.layer.cornerRadius = Self.colorChip / 2
            lifted.layer.borderWidth = 1
            lifted.layer.borderColor = UIColor(white: 1, alpha: 0.6).cgColor
            lifted.layer.shadowColor = UIColor.black.cgColor
            lifted.layer.shadowOpacity = 0.35
            lifted.layer.shadowRadius = 4
            lifted.layer.shadowOffset = CGSize(width: 0, height: 2)
            lifted.isUserInteractionEnabled = false
            view.addSubview(lifted)
            draggedChip = lifted
            draggedColor = recentColors[i]
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            UIView.animate(withDuration: 0.15) {
                lifted.center = p
                lifted.transform = CGAffineTransform(scaleX: 1.3, y: 1.3)
            }
            markPaletteDrop(over: p)
        case .changed:
            draggedChip?.center = p
            markPaletteDrop(over: p)
        case .ended:
            let rgb = draggedColor
            let onPalette = overPalette(p)
            markPaletteDrop(over: nil)
            if onPalette, let rgb {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                addToPalette(rgb)
                dropDraggedChip(to: paletteStack.arrangedSubviews.dropLast().last ?? paletteButton)
            } else if let rgb, !activeTray.isHidden, activeTray.convert(activeTray.bounds, to: view).insetBy(dx: -12, dy: -12).contains(p),
                      let chip = addActive(color: rgb) {
                // Or into the tray of active brushes.
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                springLayout()
                dropDraggedChip(to: chip)
            } else {
                dropDraggedChip(to: g.view)
            }
        default:
            markPaletteDrop(over: nil)
            dropDraggedChip(to: g.view)
        }
    }

    /// Whether a point (in the controller's view) is over the palette's
    /// tray, or the palette button.
    private func overPalette(_ p: CGPoint) -> Bool {
        let targets: [UIView] = paletteTray.isHidden ? [paletteButton] : [paletteTray, paletteButton]
        return targets.contains { $0.convert($0.bounds.insetBy(dx: -8, dy: -12), to: view).contains(p) }
    }

    /// The tray rimmed (or the palette button, with no palette out) while
    /// a dragged colour is over it; nil takes the rim away.
    private func markPaletteDrop(over p: CGPoint?) {
        let on = p.map { overPalette($0) } ?? false
        let rim: CGFloat = on ? 2 : 0
        if paletteTray.isHidden {
            paletteButton.layer.cornerRadius = Self.colorChip / 2
            paletteButton.layer.borderColor = UIColor.tintColor.cgColor
            paletteButton.layer.borderWidth = rim
        } else {
            paletteTray.layer.borderWidth = rim
            paletteButton.layer.borderWidth = 0
        }
    }

    /// The lifted chip shrinks into `target` (where it joined, or the chip
    /// it came from) and goes.
    private func dropDraggedChip(to target: UIView?) {
        guard let lifted = draggedChip else { return }
        draggedChip = nil
        draggedColor = nil
        view.layoutIfNeeded()
        let end = target.map { $0.convert(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: view) } ?? lifted.center
        UIView.animate(withDuration: 0.2, animations: {
            lifted.center = end
            lifted.transform = .identity
            lifted.alpha = 0
        }, completion: { _ in lifted.removeFromSuperview() })
    }

    /// A colour added at the end of the palette in the tray (with none
    /// out, a new palette is started with it); one it already has is not
    /// added again. The changed palette stays in the tray across launches;
    /// Save Palette, in the palettes' list, keeps it among yours.
    private func addToPalette(_ rgb: [Float]) {
        var group = activePalette ?? ColorGroup(name: Palettes.newName(), colors: [])
        guard !group.colors.contains(where: { Palettes.same([$0], [rgb]) }) else { return }
        group.colors.append(rgb)
        showPalette(group)
    }

    private func applyColorPreset(_ rgb: [Float]) {
        applyColor(ColorPresets.uiColor(rgb))
    }

    /// The colour for the current tool (the last colour tool's, for the
    /// sponge), as a chip under the colour or a palette gives it.
    private func applyColor(_ c: UIColor) {
        let target = colorTarget
        guard var p = prefs[target] else { return }
        p.color = c
        prefs[target] = p
        if target == currentTool { showColor(c) }
        pushTool()
    }

    /// Preferred width that may shrink (to `minimum`) when the panel is
    /// narrow, and below it rather than break the layout when it must.
    /// The area the panel may use. On iPadOS 26 a resizable window puts its
    /// close, minimise and full-screen buttons in the top-left corner, over
    /// the app. The corner-adapted safe area is inset sideways around them,
    /// so the panel starts to their right instead of under them. Builds made
    /// with an older SDK run in compatibility mode, where the system keeps
    /// those buttons in a bar above the app and the plain safe area is enough.
    private func panelLayoutGuide() -> UILayoutGuide {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal))
        }
        #endif
        return view.safeAreaLayoutGuide
    }

    private func preferWidth(_ v: UIView, _ width: CGFloat, minimum: CGFloat) {
        let c = v.widthAnchor.constraint(equalToConstant: width)
        c.priority = .defaultHigh
        c.isActive = true
        let m = v.widthAnchor.constraint(greaterThanOrEqualToConstant: minimum)
        m.priority = UILayoutPriority(999)
        m.isActive = true
    }

    private func showError(_ message: String) {
        if errorLabel.superview == nil {
            errorLabel.frame = view.bounds.insetBy(dx: 40, dy: 40)
            errorLabel.textColor = .systemRed
            errorLabel.numberOfLines = 0
            view.addSubview(errorLabel)
        }
        errorLabel.text = message
        errorLabel.isHidden = false
    }

    // MARK: - Tool state

    /// `active`: the active brush this takes up (nil: the sidebar's own).
    private func selectTool(_ kind: ToolKind, active: UUID? = nil) {
        activeInHand = active
        currentTool = kind
        erasing = false
        if kind != .sponge { lastColorTool = kind }
        setMode(move: false, cut: false)
        rebuildPresets()
        placeTray()
        updateToolPalette()
        if kind == .imported { takeImportedSliders() }
        guard let p = prefs[kind] else { return }
        configureSizeScrub(for: kind)
        loadScrub.title = kind == .oil ? "Paint" : kind == .sponge ? "Absorb" : kind == .marker ? "Age" : kind == .imported ? "Opacity" : "Load"
        loadScrub.accessibilityHint = kind == .marker
            ? "Slide up for an older marker, whose line streaks, down for a fresh one." : nil
        if kind == .imported, let e = currentImportedTip.flatMap({ ImportedBrushes.shared.entry($0.id) }) {
            sizeScrub.value = e.sizeSlider
            loadScrub.value = e.opacitySlider
        } else {
            sizeScrub.value = BrushSize.value(ofRadius: p.radius, kind)
            loadScrub.value = kind == .marker ? 1 - p.load : p.load
        }
        waterScrub.value = p.water
        presenceScrub.value = p.presence
        densityScrub.value = p.paintDensity
        gradeScrub.value = p.hardness
        showColor(p.color)
        showOptions(for: kind)
        pushTool()
    }

    /// The settings the tray shows: the brush's (nil: the stamp's).
    private func showOptions(for kind: ToolKind?) {
        let brush = kind != nil
        showTipName(kind == .imported)
        sizeScrub.isHidden = !brush
        gradeScrub.isHidden = kind != .pencil
        loadScrub.isHidden = !brush || kind == .pencil
        waterScrub.isHidden = kind != .ink
        presenceScrub.isHidden = kind != .ink
        densityScrub.title = kind == .sponge ? "Softness" : "Density"
        densityScrub.isHidden = kind != .oil && kind != .sponge
        shapeButton.isHidden = kind != .sponge
        keepPatternButton.isHidden = kind != .sponge
        rinseButton.isHidden = kind != .sponge
        updateSpongeOptions()
        solubleButton.isHidden = kind != .pencil
        updateSolubleOption()
        chiselButton.isHidden = kind != .marker
        updateChiselOption()
        dryTimeScrub.isHidden = kind != .ink
        dryButton.isHidden = kind != .ink
        stampScrub.isHidden = brush
        inkScrub.isHidden = brush
        addPresetButton.isHidden = !brush
        addPresetButton.accessibilityHint = kind == .imported
            ? "Saves the brush with its size and opacity; its presets show under the imported brushes."
            : "Saves the brush and its settings; its presets show under its picture."
        // The sponge has no colour; the colour stays in place, dimmed.
        let colourless = kind == .sponge
        for c in [colorWell, colorStrip, saturationScrub] as [UIControl] {
            c.isEnabled = !colourless
            c.alpha = colourless ? 0.35 : 1
        }
    }

    /// The imported brush's name at the head of its settings, in type small
    /// enough for its longest word to fit across the tray.
    private func showTipName(_ show: Bool) {
        let name = currentImportedTip?.name ?? ""
        tipNameLabel.isHidden = !show || name.isEmpty
        guard !tipNameLabel.isHidden else { return }
        let room = Self.toolButtonWidth - 8
        let words = name.split(separator: " ").map(String.init)
        var size: CGFloat = 12
        func font(_ size: CGFloat) -> UIFont { .systemFont(ofSize: size, weight: .semibold) }
        while size > 8, words.contains(where: { ($0 as NSString).size(withAttributes: [.font: font(size)]).width > room }) {
            size -= 0.5
        }
        tipNameLabel.font = font(size)
        tipNameLabel.text = name
    }

    /// The move tool: the brush stays selected underneath, its settings
    /// put away until a brush is chosen again.
    private func selectMove() {
        setMode(move: true, cut: false)
        placeTray()
        updateToolPalette()
    }

    /// The scissors: as Move, the brush stays selected underneath.
    private func selectCut() {
        setMode(move: false, cut: true)
        placeTray()
        updateToolPalette()
    }

    /// A tool's button: another tool is selected with its settings showing;
    /// the selected one folds its settings away or brings them back (its
    /// presets stay).
    private func toolButtonTapped(_ kind: ToolKind) {
        if kind == currentTool && brushActive && activeInHand == nil {
            optionsCollapsed.toggle()
            placeTray()
            updateToolPalette()
            return
        }
        optionsCollapsed = false
        selectTool(kind)
    }

    /// The selected tool's settings sit in a tray joined to its picture
    /// (unless they are folded away, Move or Cut is in use, or the tools
    /// are being put in order). Each brush's presets lie under its picture
    /// (under its settings while they show), whatever tool is in use. The guide's tray (its Type)
    /// sits under the Ruler while a guide shows. (The trays come out first:
    /// they may sit above their buttons.)
    private func placeTray() {
        view.setNeedsLayout()
        guard reorderScope == nil else { return keepPresetTrays() }
        toolTray.removeFromSuperview()
        guideTray.removeFromSuperview()
        for t in presetTrays.values { t.removeFromSuperview() }
        for b in sidebarButtons.values { toolColumn.setCustomSpacing(UIStackView.spacingUseDefault, after: b) }
        for b in importedButtons.values { importedList.stack.setCustomSpacing(UIStackView.spacingUseDefault, after: b) }
        for b in activeTray.brushList.items { activeTray.brushList.stack.setCustomSpacing(UIStackView.spacingUseDefault, after: b) }
        addPresetButton.isEnabled = brushActive
        if rulerOverlay.isShown, let at = toolColumn.arrangedSubviews.firstIndex(of: rulerButton) {
            toolColumn.insertArrangedSubview(guideTray, at: at + 1)
            toolColumn.setCustomSpacing(-Self.trayTuck, after: rulerButton)
            toolColumn.sendSubviewToBack(guideTray)
        }
        let owner: UIButton?
        if stampMode {
            owner = optionsCollapsed ? nil : stampButton
        } else if brushActive && !optionsCollapsed {
            // An active brush's settings go under it in the tray; an
            // imported brush's under its picture, among the imported
            // brushes.
            owner = activeInHand != nil ? activeInHand.flatMap { activeButtons[$0] }
                : currentTool == .imported ? currentImportedTip.flatMap { importedButtons[$0.id] } : paletteButtons[currentTool]
        } else {
            owner = nil
        }
        if let b = owner, let column = b.superview as? UIStackView, let at = column.arrangedSubviews.firstIndex(of: b) {
            column.insertArrangedSubview(toolTray, at: at + 1)
            // Its top behind the tool's picture, or on the imported brushes'
            // paper (or in the tray), clear of the stroke.
            let onPaper = column !== toolColumn
            toolTrayStack.layoutMargins.top = onPaper ? 8 : 6 + Self.trayTuck
            column.setCustomSpacing(onPaper ? 0 : -Self.trayTuck, after: b)
            column.setCustomSpacing(onPaper ? 6 : UIStackView.spacingUseDefault, after: toolTray)
            column.sendSubviewToBack(toolTray)
        }
        for kind in Self.toolOrder {
            guard let presetsView = presetTrays[kind], let b = paletteButtons[kind],
                  !(shownPresets[kind] ?? []).isEmpty else { continue }
            // Under the settings while they show, else under the picture.
            let above: UIView = owner === b ? toolTray : b
            guard let at = toolColumn.arrangedSubviews.firstIndex(of: above) else { continue }
            toolColumn.insertArrangedSubview(presetsView, at: at + 1)
            toolColumn.setCustomSpacing(6, after: above)
        }
    }

    /// While the sidebar is being put in order the settings are away, and
    /// each brush's presets stay with it (those there are not taken out and
    /// put back: that would stop their jiggling).
    private func keepPresetTrays() {
        for kind in Self.toolOrder {
            guard let tray = presetTrays[kind], let b = paletteButtons[kind] else { continue }
            if (shownPresets[kind] ?? []).isEmpty {
                tray.removeFromSuperview()
            } else if tray.superview !== toolColumn, let at = toolColumn.arrangedSubviews.firstIndex(of: b) {
                toolColumn.insertArrangedSubview(tray, at: at + 1)
            }
            toolColumn.setCustomSpacing(tray.superview === toolColumn ? 6 : UIStackView.spacingUseDefault, after: b)
        }
    }

    /// Takes out the settings that lie in what is being put in order.
    private func putSettingsAway(_ scope: ReorderScope) {
        let inLooseTray = toolTray.isDescendant(of: activeTray) && !active.docked
        if inLooseTray == (scope == .tray) {
            toolTray.removeFromSuperview()
            for b in activeTray.brushList.items { activeTray.brushList.stack.setCustomSpacing(UIStackView.spacingUseDefault, after: b) }
        }
        guard scope == .sidebar else { return }
        guideTray.removeFromSuperview()
        for b in sidebarButtons.values { toolColumn.setCustomSpacing(UIStackView.spacingUseDefault, after: b) }
        for b in importedButtons.values { importedList.stack.setCustomSpacing(UIStackView.spacingUseDefault, after: b) }
        keepPresetTrays()
    }

    /// A piece still floating is placed before the tool changes.
    private func setMode(move: Bool, cut: Bool, stamp: Bool = false) {
        finishPlacing(apply: true)
        moveMode = move
        cutMode = cut
        stampMode = stamp
        canvasView?.moveMode = move
        canvasView?.cutMode = cut
        // The stamp takes the Pencil: it moves and prints the stamp.
        canvasView?.stampMode = stamp
        scratchView?.drawingDisabled = move || cut || stamp
        stampOverlay.setActive(stamp)
        // With the move or cut tool one finger drags or cuts, so only two
        // slide the page.
        panGesture?.minimumNumberOfTouches = move || cut ? 2 : 1
    }

    // MARK: - Pieces (the scissors, pasted and dropped images)

    /// The scissors' outline lifted: cut out what it holds and float it.
    private func cut(_ outline: [CGPoint]) {
        guard let r = renderer, let cv = canvasView, editsEnabled, canvasShowing, !placing else {
            canvasView?.clearLasso()
            return
        }
        r.beginLift(viewOutline: outline, scale: cv.contentScaleFactor) { [weak self] found in
            guard let self = self else { return }
            self.canvasView?.clearLasso()
            if found {
                self.startPlacing()
            } else {
                // Nothing there to cut.
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
        }
    }

    /// Floats an image (the clipboard's when nil) to be placed, centred on
    /// `point` (canvas view points) when given.
    private func placeImage(_ image: UIImage? = nil, at point: CGPoint? = nil) {
        guard let r = renderer, let cv = canvasView, editsEnabled, canvasShowing, presentedViewController == nil,
              !cv.isDrawing, !r.isRedrawing else { return }
        // While the reference images show, it is one of them.
        if referenceOverlay.isShown {
            if let picture = image ?? UIPasteboard.general.image { addReferences([picture], at: point) }
            return
        }
        guard let picture = image ?? UIPasteboard.general.image, let cg = Self.uprightImage(picture) else { return }
        finishPlacing(apply: true)
        guard r.beginImage(cg, atViewPoint: point, scale: cv.contentScaleFactor) else {
            showMessage("Can't Place Image", "This image could not be read.")
            return
        }
        startPlacing()
    }

    private func startPlacing() {
        guard let r = renderer, r.isPlacing, r.pieceIsReady else { return }
        placing = true
        updateCanvasGestures()
        guideOverlay.closePanel()
        pieceOverlay.reset()
        pieceOverlay.update(cut: r.pieceIsCut, copied: r.pieceIsCopied, tearing: false, guide: r.pieceIsGuide)
        pieceOverlay.isHidden = false
        pieceOverlay.refresh()
    }

    /// The canvas's finger gestures: none while a piece floats (its frame
    /// takes the touches), and no pan or turn while the ruler shows.
    private func updateCanvasGestures() {
        for g in canvasGestures {
            g.isEnabled = !placing && !(rulerOverlay.isShown && zoomGestures.contains(where: { $0 === g }))
        }
        rulerOverlay.gesturesAllowed = !placing
        referenceOverlay.allowsTouches = !placing
    }

    /// Copy: the cut marks go back and a copy floats in the frame.
    private func copyPiece() {
        guard let r = renderer, placing, !r.isTearing else { return }
        r.copyPiece()
        pieceOverlay.update(cut: r.pieceIsCut, copied: r.pieceIsCopied, tearing: false, guide: r.pieceIsGuide)
    }

    /// Cut: a picture of the cut marks as they float (torn and recoloured,
    /// without their copies) goes on the clipboard, where Paste Image
    /// finds it, and the marks come off the page (one step Undo takes
    /// back; after Copy, the copy goes and the original stays).
    private func cutPiece() {
        guard let r = renderer, placing, !r.isTearing, r.pieceIsCut, !r.pieceIsGuide else { return }
        pieceOverlay.isUserInteractionEnabled = false
        r.cutPiece { [weak self] picture in
            guard let self = self else { return }
            self.pieceOverlay.isUserInteractionEnabled = true
            guard let picture = picture else {
                self.showMessage("Can't Cut", "A picture of these marks could not be made.")
                return
            }
            UIPasteboard.general.image = UIImage(cgImage: picture)
            self.pieceEnded()
        }
    }

    /// Tear: the handles go and the Pencil (or a finger) tears the piece;
    /// Finish Tearing brings them back, the piece torn.
    private func toggleTearing() {
        guard let r = renderer, placing else { return }
        if r.isTearing { r.endTearing() } else { r.beginTearing() }
        pieceOverlay.update(cut: r.pieceIsCut, copied: r.pieceIsCopied, tearing: r.isTearing, guide: r.pieceIsGuide)
    }

    /// Remove: the cut marks come off the page (after Copy, the copy goes).
    /// For the guide taken up to be moved, Delete Guide, once confirmed.
    private func removePiece() {
        guard let r = renderer, placing else { return }
        if r.pieceIsGuide {
            let alert = UIAlertController(title: "Delete Guide?",
                                          message: "The guide goes without being placed on the drawing.",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
                guard let self = self, let r = self.renderer, self.placing, r.pieceIsGuide else { return }
                r.cancelPiece()
                self.pieceEnded()
            })
            present(alert, animated: true)
            return
        }
        r.removePiece()
        pieceEnded()
    }

    /// Place, or for the guide taken up to be moved, Release Guide.
    private func placeTapped() {
        guard let r = renderer, placing, !r.isTearing else { return }
        if r.pieceIsGuide {
            r.releaseFloatingGuide()
            pieceEnded()
        } else {
            finishPlacing(apply: true)
        }
    }

    /// Places the floating piece (`apply`) or drops it. The guide, taken up
    /// to be moved, is held as the guide again either way.
    private func finishPlacing(apply: Bool) {
        if let r = renderer, r.isPlacing {
            if r.pieceIsGuide {
                r.makeGuide { _ in }
            } else if apply {
                r.commitPiece()
            } else {
                r.cancelPiece()
            }
        }
        pieceEnded()
    }

    /// Create Guide (Done, for the guide taken up to be moved): the floating
    /// piece becomes the guide. Cut marks go back and a picture of them is
    /// made first, so the frame waits for it.
    private func createGuide() {
        guard let r = renderer, placing, !r.isTearing else { return }
        pieceOverlay.isUserInteractionEnabled = false
        r.makeGuide { [weak self] made in
            guard let self = self else { return }
            self.pieceOverlay.isUserInteractionEnabled = true
            if made {
                self.pieceEnded()
                self.guideOverlay.refresh()
            } else if self.renderer?.isPlacing == true {
                self.showMessage("Can't Make Guide", "These marks could not be made into a guide.")
            } else {
                self.pieceEnded()
            }
        }
    }

    /// Edit Guide: the guide floats in the frame again, to be moved, turned,
    /// scaled or torn.
    private func editGuide() {
        guard let r = renderer, let cv = canvasView, editsEnabled, canvasShowing, presentedViewController == nil,
              !cv.isDrawing, !r.isRedrawing else { return }
        finishPlacing(apply: true)
        guard r.editGuide() else { return }
        startPlacing()
    }

    /// The piece is down (or dropped): the frame goes and the canvas's
    /// gestures come back.
    private func pieceEnded() {
        guard placing else { return }
        placing = false
        updateCanvasGestures()
        pieceOverlay.update(cut: false, copied: false, tearing: false)
        pieceOverlay.isHidden = true
        pieceOverlay.isUserInteractionEnabled = true
    }

    /// The canvas is on screen (the grid of drawings is not over it).
    private var canvasShowing: Bool { browser.map { $0.view.isHidden } ?? true }

    /// The image as its pixels stand upright, at most 4096 pixels across
    /// (the renderer scales it down further to suit the canvas).
    private static func uprightImage(_ image: UIImage) -> CGImage? {
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        guard w >= 1, h >= 1 else { return nil }
        if image.imageOrientation == .up, let cg = image.cgImage { return cg }
        let k = min(1, 4096 / max(w, h))
        let size = CGSize(width: (w * k).rounded(), height: (h * k).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }

    override var canBecomeFirstResponder: Bool { true }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            return editsEnabled && canvasShowing && UIPasteboard.general.hasImages
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        placeImage()
    }

    override var keyCommands: [UIKeyCommand]? {
        // Command-Z undoes and Command-Shift-Z redoes, on the canvas and
        // while a piece floats.
        let undo = UIKeyCommand(input: "z", modifierFlags: .command, action: #selector(undoKey))
        undo.discoverabilityTitle = "Undo"
        let redo = UIKeyCommand(input: "z", modifierFlags: [.command, .shift], action: #selector(redoKey))
        redo.discoverabilityTitle = "Redo"
        guard placing else {
            guard canvasShowing, presentedViewController == nil else { return super.keyCommands }
            guard referenceOverlay.selected != nil else { return (super.keyCommands ?? []) + [undo, redo] }
            // A reference image picked: Delete takes it away.
            let remove = UIKeyCommand(input: "\u{8}", modifierFlags: [], action: #selector(removeReferenceKey))
            remove.discoverabilityTitle = "Delete Reference Image"
            return (super.keyCommands ?? []) + [undo, redo, remove]
        }
        let place = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(placeKey))
        place.discoverabilityTitle = "Place"
        let cancel = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(cancelKey))
        cancel.discoverabilityTitle = "Cancel"
        guard renderer?.pieceIsCut == true else { return [place, cancel, undo, redo] }
        // Cut marks: Delete removes them, Command-D copies them.
        let remove = UIKeyCommand(input: "\u{8}", modifierFlags: [], action: #selector(removeKey))
        remove.discoverabilityTitle = "Remove"
        let copy = UIKeyCommand(input: "d", modifierFlags: .command, action: #selector(copyKey))
        copy.discoverabilityTitle = "Copy"
        let cut = UIKeyCommand(input: "x", modifierFlags: .command, action: #selector(cutKey))
        cut.discoverabilityTitle = "Cut"
        return [place, cancel, undo, redo, copy, cut, remove]
    }

    @objc private func undoKey() {
        guard placing || (editsEnabled && canvasView?.isDrawing != true) else { return }
        undoTapped()
    }
    @objc private func redoKey() {
        guard placing || (editsEnabled && canvasView?.isDrawing != true) else { return }
        redoTapped()
    }

    @objc private func placeKey() { finishPlacing(apply: true) }
    @objc private func cancelKey() { finishPlacing(apply: false) }
    @objc private func removeKey() { removePiece() }
    @objc private func removeReferenceKey() {
        if let id = referenceOverlay.selected { referenceOverlay.remove(id) }
    }
    @objc private func copyKey() { copyPiece() }
    @objc private func cutKey() { cutPiece() }

    private func pushTool() {
        guard let p = prefs[currentTool] else { return }
        var t = ToolState(kind: currentTool, radius: p.radius, load: p.load, water: p.water,
                          presence: p.presence, paintDensity: p.paintDensity,
                          color: Self.linear(p.color), shape: p.shape,
                          soluble: currentTool == .pencil && p.soluble,
                          erase: erasing,
                          hardness: currentTool == .pencil ? p.hardness : nil,
                          chisel: currentTool == .marker && p.chisel, invert: erasing)
        t.keptSeed = currentTool == .sponge ? p.keptSeed : nil
        if currentTool == .imported { t.tip = currentImportedTip }
        renderer?.tool = t
        // The scratch paper paints with the same tool.
        scratchRenderer?.tool = t
        keepActiveBrush()
        // The tool's picture follows its size and colour.
        refreshToolArt()
    }

    /// UIColor (any colour space) -> linear sRGB, clamped to the sRGB gamut.
    private static func linear(_ c: UIColor) -> SIMD3<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        func lin(_ x: CGFloat) -> Float {
            let v = Float(min(max(x, 0), 1))
            return v <= 0.04045 ? v / 12.92 : Float(pow(Double((v + 0.055) / 1.055), 2.4))
        }
        return SIMD3<Float>(lin(r), lin(g), lin(b))
    }

    // MARK: - Actions

    /// The brush palette fills the current tool's button.
    private func updateToolPalette() {
        let buttons: [(ToolKind?, UIButton)] = paletteButtons.map { ($0.key, $0.value) } +
            [(nil, moveButton), (nil, cutButton), (nil, stampButton), (nil, referencesButton)]
        rulerButton.accessibilityTraits = rulerOverlay.isShown ? [.button, .selected] : .button
        for (kind, b) in buttons {
            let on = b === moveButton ? moveMode : b === cutButton ? cutMode : b === stampButton ? stampMode
                : b === referencesButton ? referenceOverlay.isShown
                : (brushActive && activeInHand == nil && kind == currentTool)
            b.accessibilityTraits = on ? [.button, .selected] : .button
            if b === moveButton || b === referencesButton {
                // Move and the references have no picture: an icon on a blue
                // fill, rounded by its mask (SidebarButton).
                var config = b.configuration
                config?.background.backgroundColor = .clear
                config?.baseForegroundColor = on ? UIColor.white : UIColor.label
                b.configuration = config
                b.backgroundColor = on ? UIColor.tintColor : UIColor.clear
            }
            if let kind {
                // The selected tool's picture turns round while its other
                // end is in use (see refreshToolArt).
                let reversed = erasing && activeInHand == nil && kind == currentTool
                b.accessibilityLabel = reversed ? Self.eraseName(kind) : Self.toolNames[kind]
                b.largeContentTitle = b.accessibilityLabel
            }
        }
        for (id, b) in importedButtons {
            let on = brushActive && activeInHand == nil && currentTool == .imported && currentImportedTip?.id == id
            let name = ImportedBrushes.shared.tip(id)?.name ?? "Imported brush"
            b.accessibilityTraits = on ? [.button, .selected] : .button
            b.accessibilityLabel = on && erasing ? "\(name), inverted to erase" : name
            b.largeContentTitle = b.accessibilityLabel
        }
        refreshToolArt()
    }

    /// The double tap on the Pencil: inverts the current brush, so the same
    /// brush with the same settings erases, and back. Taps in the move tool
    /// (or any mode that isn't a brush) are ignored, as is the double tap
    /// when the system setting says to ignore it.
    fileprivate func pencilDoubleTapped() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPencilTap > 0.2 else { return }   // one tap, reported twice
        lastPencilTap = now
        guard UIPencilInteraction.preferredTapAction != .ignore,
              brushActive else { return }
        erasing.toggle()
        updateToolPalette()
        pushTool()
    }

    @objc private func canvasTapped() {
        guard let settings = canvasSettings, presentedViewController == nil else { return }
        if let pop = settings.popoverPresentationController {
            pop.sourceView = canvasButton
            pop.sourceRect = canvasButton.bounds
            pop.permittedArrowDirections = .up
        }
        present(settings, animated: true)
    }

    // The paper changes under the existing marks.
    private func surfaceChanged(_ next: SurfaceKind) {
        guard next != currentSurface else { return }
        currentSurface = next
        renderer?.setSurface(next)
        updateDryTimeControl()
    }

    @objc private func sizeChanged() {
        guard var p = prefs[currentTool] else { return }
        if currentTool == .imported, let e = currentImportedTip.flatMap({ ImportedBrushes.shared.entry($0.id) }) {
            p.radius = BrushTip.diameter(slider: sizeScrub.value, settings: e.settings) / 2
            // A dual brush's second brush has a size slider of its own.
            if let s = e.second {
                currentImportedTip?.second?.sizeScale = BrushTip.secondScale(slider: sizeScrub.value, first: e.settings,
                                                                             second: s.settings)
            }
        } else {
            p.radius = BrushSize.radius(ofIndex: BrushSize.index(ofValue: sizeScrub.value), currentTool)
        }
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func loadChanged() {
        guard var p = prefs[currentTool] else { return }
        if currentTool == .imported, let e = currentImportedTip.flatMap({ ImportedBrushes.shared.entry($0.id) }) {
            p.load = BrushTip.opacityLoad(slider: loadScrub.value, settings: e.settings)
        } else {
            // The marker's scrub is its Age.
            p.load = currentTool == .marker ? 1 - loadScrub.value : loadScrub.value
        }
        prefs[currentTool] = p
        pushTool()
    }

    /// The Size control: the six sizes, or for an imported brush
    /// Procreate's slider, 1% to 100% of the way from the brush's smallest
    /// size to its largest.
    private func configureSizeScrub(for kind: ToolKind) {
        if kind == .imported {
            sizeScrub.format = { "\(Int((max($0, 0.01) * 100).rounded()))%" }
            sizeScrub.snap = nil
            sizeScrub.step = 0.01
            sizeScrub.travel = 220
            sizeScrub.accessibilityHint = "Slide up for a larger brush, down for a smaller one, as in Procreate."
        } else {
            // Six sizes, S1 to L2, a step every 24 points of slide.
            sizeScrub.format = { BrushSize.names[BrushSize.index(ofValue: $0)] }
            sizeScrub.snap = { Float(BrushSize.index(ofValue: $0)) / Float(BrushSize.count - 1) }
            sizeScrub.step = 1 / Float(BrushSize.count - 1)
            sizeScrub.travel = CGFloat(BrushSize.count - 1) * 24
            sizeScrub.accessibilityHint = "Slide up for a larger brush, down for a smaller one: S1, S2, M1, M2, L1, L2."
        }
    }

    /// The imported brush in hand draws at its own sliders' size and
    /// opacity (each brush keeps its own, as in Procreate).
    private func takeImportedSliders() {
        guard let tip = currentImportedTip, let e = ImportedBrushes.shared.entry(tip.id),
              var p = prefs[.imported] else { return }
        p.radius = BrushTip.diameter(slider: e.sizeSlider, settings: e.settings) / 2
        p.load = BrushTip.opacityLoad(slider: e.opacitySlider, settings: e.settings)
        if let s = e.second {
            currentImportedTip?.second?.sizeScale = BrushTip.secondScale(slider: e.sizeSlider, first: e.settings,
                                                                         second: s.settings)
        }
        prefs[.imported] = p
    }

    /// A slide of an imported brush's Size or Opacity ended: the brush
    /// keeps them.
    @objc private func importedSlidersSet() {
        guard currentTool == .imported, let tip = currentImportedTip else { return }
        ImportedBrushes.shared.setSliders(tip.id, size: sizeScrub.value, opacity: loadScrub.value)
    }

    @objc private func presenceChanged() {
        guard var p = prefs[currentTool] else { return }
        p.presence = presenceScrub.value
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func densityChanged() {
        guard var p = prefs[currentTool] else { return }
        p.paintDensity = densityScrub.value
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func gradeChanged() {
        guard var p = prefs[currentTool], currentTool == .pencil else { return }
        p.hardness = PencilGrade.snapped(gradeScrub.value)
        prefs[currentTool] = p
        pushTool()
    }

    @objc private func waterChanged() {
        guard var p = prefs[currentTool] else { return }
        p.water = waterScrub.value
        prefs[currentTool] = p
        pushTool()
    }

    /// The wheel (from the dot) picked a colour.
    @objc private func colorChanged() {
        guard var p = prefs[currentTool], let c = colorWell.selectedColor else { return }
        p.color = c
        prefs[currentTool] = p
        showColor(c)
        pushTool()
    }

    /// Shows a colour in the dot, the strip and the saturation. A grey
    /// (or black or white) keeps the strip's hue, and black or white its
    /// saturation, so sliding back out of them returns to the same hue.
    private func showColor(_ c: UIColor) {
        colorWell.selectedColor = c
        let hsl = HueLightnessStrip.hsl(of: c)
        if hsl.l > 0.002 && hsl.l < 0.998 {
            if hsl.s > 0.002 { colorStrip.hue = hsl.h }
            saturationScrub.value = Float(hsl.s)
        }
        colorStrip.lightness = hsl.l
        colorStrip.saturation = CGFloat(saturationScrub.value)
    }

    /// The strip's hue and lightness at the saturation beside it.
    private var stripColor: UIColor {
        HueLightnessStrip.color(h: colorStrip.hue, s: CGFloat(saturationScrub.value), l: colorStrip.lightness)
    }

    @objc private func stripChanged() { setToolColor(stripColor) }

    @objc private func saturationChanged() {
        colorStrip.saturation = CGFloat(saturationScrub.value)
        setToolColor(stripColor)
    }

    private func setToolColor(_ c: UIColor) {
        guard currentTool != .sponge, var p = prefs[currentTool] else { return }
        p.color = c
        prefs[currentTool] = p
        colorWell.selectedColor = c
        pushTool()
    }

    // MARK: - Dry time

    private func dryTime(forSlider v: Float) -> Float {
        let lo = Self.dryTimeRange.lowerBound, hi = Self.dryTimeRange.upperBound
        let s = lo * Float(pow(Double(hi / lo), Double(v)))
        return s < 10 ? (s * 2).rounded() / 2 : s.rounded()
    }

    private func sliderValue(forDryTime s: Float) -> Float {
        let lo = Self.dryTimeRange.lowerBound, hi = Self.dryTimeRange.upperBound
        return Float(log(Double(min(max(s, lo), hi) / lo)) / log(Double(hi / lo)))
    }

    private func dryTimeText(_ s: Float) -> String {
        if s < 10 { return String(format: "%g s", (s * 2).rounded() / 2) }
        if s < 60 { return String(format: "%.0f s", s) }
        let whole = Int(s.rounded())
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    /// Shows the document's dry time (the paper's natural one until set).
    private func updateDryTimeControl() {
        let s = renderer?.latestDocument.currentDryTime ?? Renderer.naturalDryTime(paper: currentSurface.texture)
        dryTimeScrub.value = sliderValue(forDryTime: s)
    }

    /// The new dry time applies once the finger lifts.
    @objc private func dryTimeChanged() {
        guard let r = renderer else { return }
        let s = dryTime(forSlider: dryTimeScrub.value)
        let now = r.document.currentDryTime ?? Renderer.naturalDryTime(paper: currentSurface.texture)
        if abs(s - now) > 0.01 {
            r.setDryTime(s)
            // The scratch paper's paint dries as the page's does.
            scratchRenderer?.setDryTime(s)
        }
        updateDryTimeControl()
    }

    // MARK: - Canvas resolution, redraw, documents

    /// Memory the app may still allocate (iPadOS reports it per process).
    private var availableMemory: Int {
        #if os(iOS)
        return Int(os_proc_available_memory())
        #else
        return Int.max
        #endif
    }

    /// Whether a canvas of this size fits the GPU and the app's memory.
    /// Allows a quarter extra for undo snapshots and export.
    private func canvasFits(width: Int, height: Int) -> Bool {
        guard let r = renderer, width <= r.maxTextureSide, height <= r.maxTextureSide else { return false }
        let need = Renderer.canvasBytes(width: width, height: height) * 5 / 4
        return need <= availableMemory + r.canvasBytes
    }

    private func updateCanvasControls() {
        guard let r = renderer else { return }
        let doc = r.latestDocument
        let size = doc.canvasSize
        let notebook = currentNotebook
        let page = notebook != nil
        canvasLabel.text = "Now \(size.width) × \(size.height) px. A scale starts a new, blank canvas."
        if page {
            canvasDiagram.centimetres = notebook?.centimetres == true
            canvasDiagram.dpi = notebook?.dpi
            canvasDiagram.canvas = size
        }
        if scaleControl.isHidden != page || canvasDiagram.isHidden == page {
            scaleControl.isHidden = page
            canvasLabel.isHidden = page
            canvasDiagram.isHidden = !page
            canvasSettings?.fitContent()
        }
        let base = doc.size
        for (i, s) in Self.scales.enumerated() {
            let c = StrokeDocument.canvasSize(size: base, scale: s)
            scaleControl.setEnabled(canvasFits(width: c.width, height: c.height), forSegmentAt: i)
        }
        if let i = Self.scales.firstIndex(where: { abs($0 - doc.scale) < 0.001 }), doc.size == base {
            scaleControl.selectedSegmentIndex = i
        } else {
            scaleControl.selectedSegmentIndex = UISegmentedControl.noSegment
        }
        let busy = !progressBar.isHidden
        scaleControl.isEnabled = !busy && !page && currentStack == nil
        browser?.refresh()
    }

    private func afterLoad() {
        squareUpIfNewItem()
        showReferencesOfOpenDrawing()
        currentSurface = renderer.flatMap { SurfaceKind(rawValue: $0.latestDocument.currentSurface) } ?? .flat
        paperControls.show(currentSurface)
        updateCanvasControls()
        updateDryTimeControl()
        renderer?.showsFold = currentNotebook != nil
        updateCanvasInsets()
        refreshPageStrip()
        refreshLayersButton()
        applyLayers()
    }

    /// Redraw progress from the renderer. While a drawing opens, reading
    /// it is the first tenth of the bar and redrawing its strokes the rest.
    private func redrawProgress(_ p: Double?) {
        showBusy(p.map { opening ? 0.1 + 0.9 * $0 : $0 }, opening ? "Opening" : "Redrawing")
        if let p = p, afterOpen != nil { browser?.setBusy(String(format: "Preparing export %.0f%%", (0.1 + 0.9 * p) * 100)) }
        if p == nil {
            let wasOpening = opening
            opening = false
            updateCanvasControls()
            if wasOpening { finishOpen() }
        }
    }

    private func showBusy(_ p: Double?, _ verb: String) {
        let busy = p != nil
        if busy { finishPlacing(apply: true) }
        for b in editButtons { b.isEnabled = !busy }
        editsEnabled = !busy
        dryTimeScrub.isEnabled = !busy
        scaleControl.isEnabled = !busy
        paperControls.isEnabled = !busy
        progressLabel.text = p.map { String(format: "\(verb) %.0f%%", $0 * 100) }
        progressBar.isHidden = !busy
        if let p = p { progressBar.setProgress(Float(p), animated: false) }
        // A page opened from its thumbnail shows its progress under it.
        if !busy { stripOpening = nil }
        if let id = stripOpening, let p = p {
            stripProgress = p
            stripBars[id]?.isHidden = false
            stripBars[id]?.progress = CGFloat(p)
        } else {
            for b in stripBars.values { b.isHidden = true }
        }
        progressStack?.isHidden = stripOpening != nil
        layersButton.isEnabled = !busy
        if revealOnOpen, let p = p { browser?.setLoadingProgress(p) }
        if importOpening {
            if let p = p {
                importProgress?.show(.opening, p)
            } else {
                importOpening = false
                hideImportProgress()
            }
        }
        pageStrip.isUserInteractionEnabled = !busy
        applyPageLimits()
    }

    /// A document that takes the current one's place (a new scale or a
    /// crop) keeps its file.
    private func replaceCurrentDocument(with doc: StrokeDocument) {
        guard let r = renderer else { return }
        doc.id = r.document.id
        doc.name = r.document.name
    }

    // MARK: - Documents

    @objc private func documentsTapped() {
        guard presentedViewController == nil, !opening else { return }
        finishPlacing(apply: true)
        showBrowser(animated: true)
    }

    /// Shows the grid of drawings over the canvas, with the current one as
    /// it is now.
    private func showBrowser(animated: Bool) {
        endReorder()
        finishPlacing(apply: true)
        autosave(force: true)
        // A layer's picture is brought up to date, for the desk's exports.
        refreshLayerPicture { [weak self] in self?.browser?.refresh() }
        let b: DocumentBrowserViewController
        if let existing = browser {
            b = existing
        } else {
            b = DocumentBrowserViewController(library: library) { [weak self] in
                guard let self = self, let r = self.renderer, self.library.contains(r.latestDocument.id) else { return nil }
                // A layer stands for its scrap on the desk.
                return self.library.stack(ofLayer: r.latestDocument.id)?.id ?? r.latestDocument.id
            }
            b.onOpen = { [weak self] id in self?.browserOpen(id) }
            b.onOpenNotebook = { [weak self] id in self?.openNotebook(id) }
            b.onNew = { [weak self] notebook in self?.askNew(notebook: notebook) }
            b.onDeleteNotebook = { [weak self] id in self?.deleteNotebook(id) }
            b.onDecorate = { [weak self] id in self?.decorateNotebook(id) }
            b.onSignatures = { [weak self] id in self?.showSignatures(id) }
            b.onRename = { [weak self] id, name in
                if let doc = self?.renderer?.document, doc.id == id { doc.name = name }
            }
            b.onDelete = { [weak self] id in self?.deleteDocument(id) }
            b.onExport = { [weak self] id, format, source in
                self?.exportDocument(id, format: format, from: source)
            }
            b.onImport = { [weak self] in self?.askImportPhotoshop() }
            addChild(b)
            b.view.frame = view.bounds
            b.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(b.view)
            b.didMove(toParent: self)
            browser = b
        }
        view.bringSubviewToFront(b.view)
        if let card = importProgress { view.bringSubviewToFront(card) }
        b.endLoading()
        b.refresh()
        b.view.isHidden = false
        b.view.alpha = animated ? 0 : 1
        if animated { UIView.animate(withDuration: 0.2) { b.view.alpha = 1 } }
    }

    /// Decorate: the notebook's cover to paint on, with the oil brush as
    /// it is on the canvas; the brush comes back as it was left.
    private func decorateNotebook(_ id: UUID) {
        guard let r = renderer, let n = library.notebook(id), let p = prefs[.oil], presentedViewController == nil else {
            return
        }
        let start = CoverDecoratorViewController.Oil(radius: p.radius, load: p.load, density: p.paintDensity, color: p.color)
        // The cover's canvas sits beside the open drawing's.
        let vc = CoverDecoratorViewController(library: library, notebook: n, device: r.device, oil: start) { [weak self] w, h in
            guard let self = self, let r = self.renderer, w <= r.maxTextureSide, h <= r.maxTextureSide else { return false }
            return Renderer.canvasBytes(width: w, height: h) * 5 / 4 <= self.availableMemory
        }
        vc.onBrushChanged = { [weak self] oil in
            guard let self = self, var p = self.prefs[.oil] else { return }
            p.radius = oil.radius
            p.load = oil.load
            p.paintDensity = oil.density
            p.color = oil.color
            self.prefs[.oil] = p
        }
        vc.onDone = { [weak self] in
            self?.browser?.refresh()
            if let self = self, self.currentTool == .oil, self.brushActive { self.selectTool(.oil, active: self.activeInHand) }
        }
        present(vc, animated: true)
    }

    // MARK: - Signatures

    /// Export > Signatures: the whole notebook as a PDF to print and bind.
    private func showSignatures(_ id: UUID) {
        guard let r = renderer, let n = library.notebook(id), !n.pages.isEmpty, !opening,
              presentedViewController == nil else { return }
        finishPlacing(apply: true)
        autosave(force: true)
        let perInch = Self.screenPointsPerInch * Float(canvasView?.contentScaleFactor ?? 2)
        let vc = SignaturesViewController(library: library, notebook: n, device: r.device, screenPixelsPerInch: perInch)
        vc.makeRoom = { [weak self] w, h, then in
            self?.roomWanted = true
            // The open page is written first, to be read back as it is now.
            self?.whenCanvasSaved { self?.makeRoom(width: w, height: h, then: then) }
        }
        vc.onClosed = { [weak self] in self?.bringBack() }
        signaturesSheet = vc
        let nav = UINavigationController(rootViewController: vc)
        nav.modalPresentationStyle = .formSheet
        // The sheet's size goes by what holds it.
        nav.preferredContentSize = vc.preferredContentSize
        present(nav, animated: true)
    }

    /// Room for a canvas of this size beside the open one. Where there
    /// isn't, but would be without the open drawing, that (saved already)
    /// gives way to a speck of paper until bringBack.
    private func makeRoom(width: Int, height: Int, then done: @escaping (Bool) -> Void) {
        guard let r = renderer, roomWanted, width <= r.maxTextureSide, height <= r.maxTextureSide else { done(false); return }
        let need = Renderer.canvasBytes(width: width, height: height) * 5 / 4
        if need <= availableMemory { done(true); return }
        if putAway == nil {
            guard need <= availableMemory + r.canvasBytes, !r.isRedrawing, !r.hasPendingLoad else { done(false); return }
            putAway = r.latestDocument
            _ = r.newDocument(scale: 1, name: "", size: SIMD2<Float>(64, 64))
        }
        // The canvas goes once the refreshes that still show it are done
        // (and an earlier export's once its own are).
        waitFor(3, { [weak self] in self.map { need <= $0.availableMemory } ?? false }, then: done)
    }

    /// The drawing put away is opened again, as it was saved.
    private func bringBack() {
        roomWanted = false
        guard let doc = putAway else { return }
        putAway = nil
        let size = doc.canvasSize
        // Once the export's canvas has gone: opened in too little memory,
        // it would be opened smaller.
        waitFor(3, { [weak self] in self?.canvasFits(width: size.width, height: size.height) ?? true }) { [weak self] _ in
            guard let self = self, let r = self.renderer, !self.opening else { return }
            if self.library.contains(doc.id) {
                self.openDocument(doc.id)
            } else {
                r.load(doc)
                self.afterLoad()
            }
        }
    }

    /// Calls back once `ready`, or after so many seconds, with whether it is.
    private func waitFor(_ seconds: Double, _ ready: @escaping () -> Bool, then done: @escaping (Bool) -> Void) {
        if ready() { done(true); return }
        guard seconds > 0 else { done(false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.waitFor(seconds - 0.1, ready, then: done)
        }
    }

    private func hideBrowser() {
        guard let b = browser else { return }
        b.endArranging()
        guard !b.view.isHidden else { b.endLoading(); return }
        b.setBusy(nil)
        UIView.animate(withDuration: 0.2, animations: { b.view.alpha = 0 }) { _ in
            if b.view.alpha == 0 {
                b.view.isHidden = true
                b.endLoading()
            }
        }
    }

    /// Opens a drawing picked on the desk. The desk stays up, covered by
    /// the drawing's cover or picture and the progress, until the canvas
    /// shows it, so the drawing left is never seen in the meantime.
    private func browserOpen(_ id: UUID) {
        guard let r = renderer, !opening else { return }
        afterOpen = nil
        // A layered scrap opens at the layer it was left at.
        guard layerToOpen(id) != r.latestDocument.id else { hideBrowser(); return }
        revealOnOpen = true
        browser?.beginLoading(id)
        openDocument(id)
        if !opening {
            // It did not start.
            revealOnOpen = false
            browser?.endLoading()
        }
    }

    /// Deletes a drawing; the open one gives way to a blank canvas.
    private func deleteDocument(_ id: UUID) {
        guard let r = renderer else { return }
        // A layered scrap is open when one of its layers is.
        let openScrap = library.stack(ofLayer: r.latestDocument.id)?.id
        library.delete(id)
        savedAt[id] = nil
        canvasSavedAt[id] = nil
        canvasSavedWet.remove(id)
        pageThumbs[id] = nil
        if (id == r.latestDocument.id || id == openScrap) && !opening {
            _ = r.newDocument(scale: 1, name: library.nextName())
            afterLoad()
        }
        browser?.refresh()
    }

    /// Deletes a notebook and its pages; an open page gives way to a blank
    /// canvas.
    private func deleteNotebook(_ id: UUID) {
        guard let r = renderer, let n = library.notebook(id) else { return }
        let wasOpen = n.pages.contains(r.latestDocument.id)
        library.deleteNotebook(id)
        for page in n.pages {
            savedAt[page] = nil
            canvasSavedAt[page] = nil
            canvasSavedWet.remove(page)
            pageThumbs[page] = nil
        }
        if wasOpen && !opening {
            _ = r.newDocument(scale: 1, name: library.nextName())
            afterLoad()
        }
        browser?.refresh()
    }

    /// Opens a notebook at the page it was last open at.
    private func openNotebook(_ id: UUID) {
        guard renderer != nil, !opening, let n = library.notebook(id) else { return }
        if let page = n.openPage {
            browserOpen(page)
        } else {
            // Its pages are gone: start it again with a blank one.
            hideBrowser()
            addPage(to: n)
        }
    }

    /// Exports a drawing from the grid: the open one directly, any other
    /// once it has been opened under the grid.
    private func exportDocument(_ id: UUID, format: ExportFormat, from source: UIView) {
        guard let r = renderer, !opening else { return }
        // A layered scrap's PNG and PSD are made from its layers' pictures,
        // without opening it.
        if format != .jpeg, library.stack(id) != nil {
            exportLayered(id, format: format, from: source)
            return
        }
        if layerToOpen(id) == r.document.id && !r.isRedrawing && !r.hasPendingLoad {
            export(format, from: source)
            return
        }
        browser?.setBusy("Preparing export")
        afterOpen = { [weak self, weak source] in
            guard let self = self else { return }
            self.browser?.setBusy(nil)
            self.export(format, from: source ?? self.view)
        }
        openDocument(id)
    }

    /// A drawing has finished opening.
    private func finishOpen() {
        let next = afterOpen
        afterOpen = nil
        let reveal = revealOnOpen
        revealOnOpen = false
        next?()
        browser?.refresh()
        if reveal { hideBrowser() }
    }

    /// Saves the current drawing, then reads the chosen one and redraws it.
    private func openDocument(_ id: UUID) {
        guard renderer != nil, !opening else { return }
        let id = layerToOpen(id)
        finishPlacing(apply: true)
        autosave(force: true)
        opening = true
        showBusy(0, "Opening")
        // The drawing left is read back and written before this one is read
        // (it may be this one, opened again straight away); a layer left
        // has its picture written first, to show under or over the next.
        refreshLayerPicture { [weak self] in
            self?.whenCanvasSaved { [weak self] in self?.readAndOpen(id) }
        }
    }

    /// The drawing to open for `id`: a layered scrap's layer it was left
    /// at (or its top layer); any other drawing itself.
    private func layerToOpen(_ id: UUID) -> UUID {
        guard let s = library.stack(id) else { return id }
        if let c = s.current, s.layerIDs.contains(c) { return c }
        return s.layerIDs.first ?? id
    }

    private func readAndOpen(_ id: UUID) {
        guard let r = renderer else { return }
        library.open(id, progress: { [weak self] p in
            guard let self = self, self.opening, !(self.renderer?.isRedrawing ?? false) else { return }
            self.showBusy(0.1 * p, "Opening")
        }, completion: { [weak self] doc, canvas in
            guard let self = self else { return }
            guard let doc = doc else {
                self.opening = false
                self.afterOpen = nil
                self.revealOnOpen = false
                self.browser?.setBusy(nil)
                self.browser?.endLoading()
                self.showBusy(nil, "")
                self.showMessage("Could not open", "The drawing could not be read.")
                return
            }
            // Its strokes as saved: nothing new to write until it changes.
            self.savedAt[doc.id] = doc.modified
            if let canvas = canvas {
                self.canvasSavedAt[doc.id] = Date(timeIntervalSince1970: canvas.modified)
                if canvas.wet { self.canvasSavedWet.insert(doc.id) } else { self.canvasSavedWet.remove(doc.id) }
            }
            let c = doc.canvasSize
            if !self.canvasFits(width: c.width, height: c.height) {
                // Too large for this iPad now: fit it to the largest canvas that fits.
                var scale = doc.scale
                while scale > 0.25 {
                    scale *= 0.8
                    let t = StrokeDocument.canvasSize(size: doc.size, scale: scale)
                    if self.canvasFits(width: t.width, height: t.height) { break }
                }
                doc.setScale(scale)
            }
            // The canvas as it was left when it is of these strokes;
            // otherwise the strokes are redrawn.
            r.open(doc, snapshot: canvas)
            self.library.setCurrentPage(doc.id)
            self.library.setCurrentLayer(doc.id)
            self.afterLoad()
            // An empty drawing has nothing to redraw (no progress follows).
            if doc.isEmpty {
                self.opening = false
                self.showBusy(nil, "")
                self.finishOpen()
            }
        })
    }

    // MARK: - Notebooks and scraps

    private static let pageThumbHeight: CGFloat = 30
    /// The strip's height: a page, the ring round the open one, and the
    /// progress under a page being opened.
    private static let pageStripHeight: CGFloat = 40
    /// The gap and ring round the open page.
    private static let pageRing: CGFloat = 3

    /// The notebook the open drawing is a page of (nil for a scrap).
    private var currentNotebook: DocumentLibrary.Notebook? {
        renderer.flatMap { library.notebook(ofPage: $0.latestDocument.id) }
    }

    /// New Notebook or New Scrap: a name and a size, typed in pixels or a
    /// multiple of the screen's, with a preview of the shape.
    private func askNew(notebook: Bool) {
        guard let r = renderer, !opening else { return }
        let base = r.baseSize.x > 0 ? r.baseSize : r.document.size
        let sheet = NewCanvasViewController(notebook: notebook, name: library.nextName(notebook ? "Notebook" : "Scrap"),
                                            base: base) { [weak self] w, h in
            self?.canvasFits(width: w, height: h) ?? false
        }
        sheet.onCreate = { [weak self] name, size, scale, dpi, centimetres in
            self?.create(notebook: notebook, name: name, size: size, scale: scale, dpi: dpi, centimetres: centimetres)
        }
        let nav = UINavigationController(rootViewController: sheet)
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true)
    }

    private func create(notebook: Bool, name: String, size: SIMD2<Float>, scale: Float, dpi: Float?,
                        centimetres: Bool) {
        guard let r = renderer, !opening else { return }
        hideBrowser()
        finishPlacing(apply: true)
        autosave(force: true)
        if notebook {
            let n = library.createNotebook(name: name.isEmpty ? library.nextName("Notebook") : name,
                                           size: size, scale: scale, dpi: dpi, centimetres: centimetres)
            addPage(to: n)
        } else {
            let doc = r.newDocument(scale: scale, name: name.isEmpty ? library.nextName() : name, size: size)
            library.save(doc, dpi: dpi, centimetres: centimetres)
            afterLoad()
        }
    }

    /// A blank page at the end of a notebook, opened.
    private func addPage(to n: DocumentLibrary.Notebook) {
        guard let r = renderer, !opening else { return }
        finishPlacing(apply: true)
        autosave(force: true)
        var scale = n.scale
        while scale > 0.25 {
            let c = StrokeDocument.canvasSize(size: n.size, scale: scale)
            if canvasFits(width: c.width, height: c.height) { break }
            scale *= 0.8
        }
        let doc = r.newDocument(scale: scale, name: "Page \(n.pages.count + 1)", size: n.size)
        library.addPage(doc.id, to: n.id)
        library.save(doc)
        afterLoad()
    }

    @objc private func addPageTapped() {
        guard let n = currentNotebook else { return }
        addPage(to: n)
    }

    @objc private func pageStripHovered(_ g: UIHoverGestureRecognizer) {
        switch g.state {
        case .began, .changed: pageHovering = true
        default: pageHovering = false
        }
        showPagePlus()
    }

    /// A touch on the strip outside a page (a page's button keeps its own
    /// taps) shows the + for three seconds.
    @objc private func pageStripTouched() {
        pagePlusTouched = true
        pagePlusTimer?.invalidate()
        pagePlusTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            self?.pagePlusTouched = false
            self?.showPagePlus()
        }
        showPagePlus()
    }

    /// Fades the + in or out; it keeps its place, so the pages don't move.
    private func showPagePlus(animated: Bool = true) {
        guard let add = pageAddButton else { return }
        let shown = pageHovering || pagePlusTouched || UIAccessibility.isVoiceOverRunning
        // Hidden, a touch on it goes to the strip and shows it.
        add.isUserInteractionEnabled = shown
        add.accessibilityElementsHidden = !shown
        let alpha: CGFloat = shown ? 1 : 0
        guard add.alpha != alpha else { return }
        if animated {
            UIView.animate(withDuration: 0.15) { add.alpha = alpha }
        } else {
            add.alpha = alpha
        }
    }

    private func openPage(_ id: UUID) {
        guard let r = renderer, !opening, id != r.latestDocument.id else { return }
        // Its progress shows under its thumbnail.
        stripOpening = id
        stripProgress = 0
        openDocument(id)
        if !opening { stripOpening = nil }
    }

    /// A copy of a page, put after it; the open page is saved first and
    /// stays open.
    private func duplicatePage(_ id: UUID) {
        guard let r = renderer, !opening else { return }
        if id == r.latestDocument.id {
            finishPlacing(apply: true)
            autosave(force: true)
        }
        library.duplicatePage(id) { [weak self] copy in
            guard let self = self else { return }
            if copy == nil {
                self.showMessage("Can't Duplicate", "The page could not be read.")
            }
            self.refreshPageStrip()
        }
    }

    /// Clears a page after asking: all its strokes go (Undo can't bring
    /// them back). The open page is cleared as Clear Drawing clears it.
    private func confirmClearPage(_ id: UUID) {
        guard let n = library.notebook(ofPage: id), let i = n.pages.firstIndex(of: id) else { return }
        let alert = UIAlertController(title: "Clear page \(i + 1)?",
                                      message: "Its strokes are removed. This can't be undone.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Clear", style: .destructive) { [weak self] _ in
            guard let self = self, let r = self.renderer, !self.opening else { return }
            if id == r.latestDocument.id {
                self.clearTapped()
                return
            }
            self.library.clearPage(id) { [weak self] cleared in
                guard let self = self else { return }
                self.canvasSavedAt[id] = nil
                self.canvasSavedWet.remove(id)
                self.pageThumbs[id] = nil
                if !cleared { self.showMessage("Can't Clear", "The page could not be read.") }
                self.refreshPageStrip()
            }
        })
        present(alert, animated: true)
    }

    /// Deletes a page after asking; an open page gives way to its neighbour.
    private func confirmDeletePage(_ id: UUID) {
        guard let n = library.notebook(ofPage: id), n.pages.count > 1,
              let i = n.pages.firstIndex(of: id) else { return }
        let alert = UIAlertController(title: "Delete page \(i + 1)?", message: "Its strokes are removed.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
            guard let self = self, let r = self.renderer, !self.opening else { return }
            let wasOpen = id == r.latestDocument.id
            self.library.deletePage(id)
            self.canvasSavedAt[id] = nil
            self.canvasSavedWet.remove(id)
            self.pageThumbs[id] = nil
            if wasOpen {
                // Not written again on the way to the next page.
                self.savedAt[id] = .distantFuture
                let next = i + 1 < n.pages.count ? n.pages[i + 1] : n.pages[i - 1]
                self.openDocument(next)
            } else {
                self.savedAt[id] = nil
                self.refreshPageStrip()
            }
        })
        present(alert, animated: true)
    }

    /// The page thumbnails and + in the top bar; hidden for a scrap.
    private func refreshPageStrip() {
        for v in pageStack.arrangedSubviews { v.removeFromSuperview() }
        // The row makes room for the pages, or takes it back.
        defer { view.setNeedsLayout() }
        guard let r = renderer, let n = library.notebook(ofPage: r.latestDocument.id) else {
            pageStrip.isHidden = true
            stripBars.removeAll()
            return
        }
        pageStrip.isHidden = false
        let h = Self.pageThumbHeight
        let w = min(max(h * CGFloat(n.width / max(n.height, 1)), 20), 3 * h)
        let ring = Self.pageRing
        var current: UIView?
        stripBars.removeAll()
        for (i, id) in n.pages.enumerated() {
            // Each page: its thumbnail, a thin ring round it when it is the
            // open one, and under it the progress while it opens.
            let cell = UIView()
            cell.translatesAutoresizingMaskIntoConstraints = false
            let b = UIButton(type: .custom)
            b.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(b)
            NSLayoutConstraint.activate([
                cell.widthAnchor.constraint(equalToConstant: w + 2 * ring),
                cell.heightAnchor.constraint(equalToConstant: Self.pageStripHeight),
                b.widthAnchor.constraint(equalToConstant: w),
                b.heightAnchor.constraint(equalToConstant: h),
                b.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: ring),
                b.topAnchor.constraint(equalTo: cell.topAnchor, constant: ring),
            ])
            b.backgroundColor = UIColor(white: 0.92, alpha: 1)
            b.layer.cornerRadius = 3
            b.clipsToBounds = true
            let isCurrent = id == r.latestDocument.id
            b.layer.borderWidth = 0.5
            b.layer.borderColor = UIColor(white: 0.5, alpha: 1).cgColor
            if isCurrent {
                let outline = UIView()
                outline.translatesAutoresizingMaskIntoConstraints = false
                outline.isUserInteractionEnabled = false
                outline.layer.borderWidth = 1.5
                outline.layer.borderColor = UIColor(white: 0.95, alpha: 1).cgColor
                outline.layer.cornerRadius = 3 + ring
                outline.layer.cornerCurve = .continuous
                cell.insertSubview(outline, belowSubview: b)
                NSLayoutConstraint.activate([
                    outline.leadingAnchor.constraint(equalTo: b.leadingAnchor, constant: -ring),
                    outline.trailingAnchor.constraint(equalTo: b.trailingAnchor, constant: ring),
                    outline.topAnchor.constraint(equalTo: b.topAnchor, constant: -ring),
                    outline.bottomAnchor.constraint(equalTo: b.bottomAnchor, constant: ring),
                ])
            }
            let bar = ThumbProgressView()
            bar.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: b.leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: b.trailingAnchor),
                bar.heightAnchor.constraint(equalToConstant: 3),
                bar.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -1),
            ])
            bar.isHidden = id != stripOpening
            bar.progress = CGFloat(stripProgress)
            stripBars[id] = bar
            if pageThumbs[id] == nil { pageThumbs[id] = library.thumbnail(id) }
            if let image = pageThumbs[id] {
                b.setImage(image, for: .normal)
                b.imageView?.contentMode = .scaleAspectFill
                b.contentHorizontalAlignment = .fill
                b.contentVerticalAlignment = .fill
            } else {
                b.setTitle("\(i + 1)", for: .normal)
                b.setTitleColor(.darkGray, for: .normal)
                b.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
            }
            b.accessibilityLabel = "Page \(i + 1)" + (isCurrent ? ", open" : "")
            b.addAction(UIAction { [weak self] _ in self?.openPage(id) }, for: .touchUpInside)
            // Hold a page for Duplicate, Clear and Delete (not the last one).
            var actions: [UIMenuElement] = [
                UIAction(title: "Duplicate Page", image: UIImage(systemName: "plus.square.on.square")) {
                    [weak self] _ in self?.duplicatePage(id)
                },
                UIAction(title: "Clear Page", image: UIImage(systemName: "eraser"), attributes: .destructive) {
                    [weak self] _ in self?.confirmClearPage(id)
                },
            ]
            if n.pages.count > 1 {
                actions.append(UIAction(title: "Delete Page", image: UIImage(systemName: "trash"),
                                        attributes: .destructive) { [weak self] _ in self?.confirmDeletePage(id) })
            }
            b.menu = UIMenu(children: actions)
            pageStack.addArrangedSubview(cell)
            if isCurrent { current = cell }
        }
        var plus = UIButton.Configuration.gray()
        plus.image = UIImage(systemName: "plus")
        let add = UIButton(configuration: plus)
        add.translatesAutoresizingMaskIntoConstraints = false
        let addCell = UIView()
        addCell.translatesAutoresizingMaskIntoConstraints = false
        addCell.addSubview(add)
        NSLayoutConstraint.activate([
            addCell.widthAnchor.constraint(equalToConstant: h + 2 * ring),
            addCell.heightAnchor.constraint(equalToConstant: Self.pageStripHeight),
            add.widthAnchor.constraint(equalToConstant: h),
            add.heightAnchor.constraint(equalToConstant: h),
            add.leadingAnchor.constraint(equalTo: addCell.leadingAnchor, constant: ring),
            add.topAnchor.constraint(equalTo: addCell.topAnchor, constant: ring),
        ])
        add.accessibilityLabel = "New page"
        add.addTarget(self, action: #selector(addPageTapped), for: .touchUpInside)
        pageStack.addArrangedSubview(addCell)
        pageAddButton = add
        add.alpha = 0
        showPagePlus(animated: false)
        let busy = !progressBar.isHidden
        pageStrip.isUserInteractionEnabled = !busy
        if let current = current {
            pageStrip.layoutIfNeeded()
            pageStrip.scrollRectToVisible(current.convert(current.bounds, to: pageStrip).insetBy(dx: -40, dy: 0),
                                          animated: false)
        }
    }

    /// Pages of a notebook keep its size, and a layered scrap's layers the
    /// picture's: no new scale.
    private func applyPageLimits() {
        guard currentNotebook != nil || currentStack != nil else { return }
        scaleControl.isEnabled = false
    }

    /// Writes the drawing if it changed since it was last written. Skipped
    /// mid-stroke and while a drawing opens or redraws (its canvas is not
    /// the drawing yet). A blank drawing is only written once it has a file.
    private func autosave(force: Bool = false) {
        saveToolSettings()
        guard let r = renderer, !opening, !r.isRedrawing, !r.hasPendingLoad else { return }
        if !force && canvasView?.isDrawing == true { return }
        let doc = r.document
        let settled = Date().timeIntervalSince(doc.modified) > Self.canvasSaveDelay
        if force || settled { saveCanvas(force: force) }
        guard doc.size.x > 0, doc.modified > (savedAt[doc.id] ?? .distantPast) else { return }
        guard !doc.isEmpty || library.contains(doc.id) else { return }
        savedAt[doc.id] = doc.modified
        library.save(doc)
        // A layer's canvas shows every layer: it is its scrap's thumbnail.
        let id = library.stack(ofLayer: doc.id)?.id ?? doc.id
        r.thumbnail(maxSide: 512) { [weak self] bytes, w, h in
            guard let self = self, let bytes = bytes else { return }
            self.library.saveThumbnail(id, bgra: bytes, width: w, height: h) { [weak self] in
                self?.browser?.refresh()
                self?.pageThumbs[id] = nil
                if self?.currentNotebook?.pages.contains(id) == true { self?.refreshPageStrip() }
                self?.signaturesSheet?.pictureChanged(id)
            }
        }
        browser?.refresh()
    }

    /// Saves the canvas beside the drawing if it changed since it was last
    /// saved, or was saved wet and the ink has dried. `done` runs on the
    /// main queue once it is written (or nothing needed writing). `force`
    /// (leaving the drawing) saves even while an earlier save is under way
    /// or edits are still queued: the snapshot is taken after them, before
    /// the next drawing replaces the canvas.
    private func saveCanvas(force: Bool = false, done: (() -> Void)? = nil) {
        guard let r = renderer, !opening, !r.isRedrawing, !r.hasPendingLoad,
              force || (canvasSaving == 0 && r.isQuiet && canvasView?.isDrawing != true) else { done?(); return }
        let doc = r.document
        let id = doc.id
        // A save of this version already under way counts as saved.
        let requested = canvasRequestedAt[id]
        let changed = doc.modified != (requested ?? canvasSavedAt[id])
        let dried = canvasSavedWet.contains(id) && !r.isWet && requested == nil
        guard !doc.isEmpty, library.contains(id), changed || dried else { done?(); return }
        canvasSaving += 1
        let version = doc.modified
        canvasRequestedAt[id] = version
        r.snapshot { [weak self] id, snap in
            guard let self = self else { return }
            defer { self.canvasSaveFinished() }
            if self.canvasRequestedAt[id] == version { self.canvasRequestedAt[id] = nil }
            guard let snap = snap, self.library.contains(id) else { done?(); return }
            self.library.saveCanvas(id, snap)
            self.canvasSavedAt[id] = Date(timeIntervalSince1970: snap.modified)
            if snap.wet { self.canvasSavedWet.insert(id) } else { self.canvasSavedWet.remove(id) }
            if let done = done { self.library.afterCanvasWrites(done) }
        }
    }

    private func canvasSaveFinished() {
        canvasSaving = max(canvasSaving - 1, 0)
        guard canvasSaving == 0, !afterCanvasSaves.isEmpty else { return }
        let waiting = afterCanvasSaves
        afterCanvasSaves.removeAll()
        waiting.forEach { $0() }
    }

    /// Runs `f` once every canvas being saved has been handed to the
    /// library (whose reads wait for its writes).
    private func whenCanvasSaved(_ f: @escaping () -> Void) {
        if canvasSaving == 0 { f() } else { afterCanvasSaves.append(f) }
    }

    @objc private func appWillPause() {
        autosave(force: true)
        library.flush()
        // The canvas is read back from the GPU first; finish in the background.
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        task = app.beginBackgroundTask(withName: "Save canvas") {
            app.endBackgroundTask(task)
            task = .invalid
        }
        let end = {
            guard task != .invalid else { return }
            app.endBackgroundTask(task)
            task = .invalid
        }
        // A layer's picture too, so the desk can export its scrap.
        refreshLayerPicture { [weak self] in
            guard let self = self else { end(); return }
            self.whenCanvasSaved { [weak self] in
                guard let self = self else { end(); return }
                self.library.afterCanvasWrites(end)
            }
        }
    }

    // A new, empty canvas at the chosen multiple of the screen resolution.
    @objc private func scaleChanged() {
        guard let r = renderer, scaleControl.selectedSegmentIndex >= 0 else { return }
        let scale = Self.scales[scaleControl.selectedSegmentIndex]
        let start = {
            let name = r.document.name
            let doc = r.newDocument(scale: scale, name: name, size: r.document.size)
            self.replaceCurrentDocument(with: doc)
            self.afterLoad()
        }
        if r.document.isEmpty { start(); return }
        let c = StrokeDocument.canvasSize(size: r.document.size, scale: scale)
        let alert = UIAlertController(title: "New \(c.width) × \(c.height) canvas?",
                                      message: "Changing the canvas scale clears the drawing. Replay > Resize redraws it instead.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in self?.updateCanvasControls() })
        alert.addAction(UIAlertAction(title: "Clear and resize", style: .destructive) { _ in start() })
        // The scale control lives in the canvas settings popover; close it first.
        if presentedViewController != nil {
            dismiss(animated: true) { [weak self] in self?.present(alert, animated: true) }
        } else {
            present(alert, animated: true)
        }
    }

    // Redraw every stroke at a new canvas size (aspect ratio kept).
    private func replayResizeTapped() {
        guard let r = renderer else { return }
        finishPlacing(apply: true)
        let doc = r.document
        let size = doc.canvasSize
        let alert = UIAlertController(title: "Replay: Resize",
                                      message: "Every stroke is redrawn at the new size, with brushes, paper and ink scaled to match. The aspect ratio is kept.",
                                      preferredStyle: .alert)
        alert.addTextField { f in f.text = "\(size.width)"; f.placeholder = "Width"; f.keyboardType = .numberPad }
        alert.addTextField { f in f.text = "\(size.height)"; f.placeholder = "Height"; f.keyboardType = .numberPad }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Redraw", style: .default) { [weak self, weak alert] _ in
            guard let self = self, let fields = alert?.textFields, fields.count == 2,
                  let w = Int(fields[0].text ?? ""), let h = Int(fields[1].text ?? ""), w > 0, h > 0 else { return }
            let scale = doc.scaleToFit(width: w, height: h)
            let c = StrokeDocument.canvasSize(size: doc.size, scale: scale)
            guard self.canvasFits(width: c.width, height: c.height) else {
                self.showMessage("Too large", "A \(c.width) × \(c.height) canvas does not fit this iPad's memory or GPU limits.")
                return
            }
            doc.setScale(scale)
            r.load(doc)
            self.afterLoad()
        })
        present(alert, animated: true)
    }

    private func replayCropTapped() {
        guard let r = renderer, let cv = canvasView, replayCropOverlay == nil else { return }
        finishPlacing(apply: true)
        showReferences(false)
        // The crop's box is square to the screen: so is the page.
        r.viewTurn = 0
        let scale = cv.contentScaleFactor
        let size = SIMD2<Float>(Float(r.document.canvasSize.width), Float(r.document.canvasSize.height))
        let topLeft = r.viewPoint(fromCanvasPoint: SIMD2<Float>(0, 0), scale: scale)
        let bottomRight = r.viewPoint(fromCanvasPoint: size, scale: scale)
        let canvasRect = CGRect(x: topLeft.x, y: topLeft.y, width: bottomRight.x - topLeft.x,
                                height: bottomRight.y - topLeft.y).intersection(cv.bounds)
        let overlay = ReplayCropOverlayView(frame: cv.bounds, limit: canvasRect)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.onCancel = { [weak self] in self?.endReplayCrop() }
        overlay.onCrop = { [weak self] rect, only in self?.finishReplayCrop(rect, asNew: false, onlyInside: only) }
        overlay.onNew = { [weak self] rect, only in self?.finishReplayCrop(rect, asNew: true, onlyInside: only) }
        cv.addSubview(overlay)
        replayCropOverlay = overlay
        finishPlacing(apply: true)
        for b in editButtons { b.isEnabled = false }
        editsEnabled = false
        dryTimeScrub.isEnabled = false
    }

    private func endReplayCrop() {
        replayCropOverlay?.removeFromSuperview()
        replayCropOverlay = nil
        for b in editButtons { b.isEnabled = true }
        editsEnabled = true
        dryTimeScrub.isEnabled = true
        applyPageLimits()
    }

    /// Replay Crop: the region becomes the document, its long edge drawn at the
    /// current canvas's long edge; the strokes are magnified, the paper is
    /// not. New: the same, as another document. `onlyInside` redraws only
    /// the parts of strokes near the region.
    private func finishReplayCrop(_ rect: CGRect, asNew: Bool, onlyInside: Bool) {
        guard let r = renderer, let cv = canvasView else { return }
        endReplayCrop()
        let scale = cv.contentScaleFactor
        let doc = r.document
        let a = r.canvasPoint(fromViewPoint: CGPoint(x: rect.minX, y: rect.minY), scale: scale) / doc.scale
        let b = r.canvasPoint(fromViewPoint: CGPoint(x: rect.maxX, y: rect.maxY), scale: scale) / doc.scale
        let lo = SIMD2<Float>(max(min(a.x, b.x), 0), max(min(a.y, b.y), 0))
        let hi = SIMD2<Float>(min(max(a.x, b.x), doc.size.x), min(max(a.y, b.y), doc.size.y))
        guard hi.x - lo.x >= 4, hi.y - lo.y >= 4 else { return }
        let size = doc.canvasSize
        let name = asNew ? library.nextName() : doc.name
        let cropped = doc.cropped(origin: lo, size: hi - lo, longEdge: max(size.width, size.height), name: name,
                                  onlyInside: onlyInside)
        let c = cropped.canvasSize
        guard canvasFits(width: c.width, height: c.height) else {
            showMessage("Too large", "A \(c.width) × \(c.height) canvas does not fit this iPad's memory or GPU limits.")
            return
        }
        cropped.elapsed = doc.elapsed
        if asNew {
            autosave(force: true)
            // The region keeps its print size (its reference pixels are the page's).
            library.save(cropped, dpi: library.dpi(of: doc.id), centimetres: library.entry(doc.id)?.centimetres == true)
        } else {
            replaceCurrentDocument(with: cropped)
            // (The reference images stay whole, where they lie.)
            if let id = referenceOwner {
                var set = library.references(of: id)
                for i in set.images.indices {
                    let p = set.images[i].placement
                    set.images[i].placement = ReferencePlacement(center: p.middle - lo, scale: p.scale, rotation: p.rotation)
                }
                if !set.images.isEmpty { library.keepReferences(set, of: id) }
            }
        }
        r.load(cropped)
        afterLoad()
    }

    private func showMessage(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    // MARK: - View navigation

    /// The Zoom button: on to the next size (print size, the whole page,
    /// zoomed), about the middle of the screen.
    private func nextViewSize() {
        guard let cv = canvasView, let r = renderer else { return }
        r.show(r.viewSize.next, scale: cv.contentScaleFactor)
        updateViewControls()
    }

    /// The Zoom button held: how many times its print size Zoom shows the
    /// page (kept until changed), and the page shown so.
    private func setZoomLevel(_ level: Int) {
        guard let cv = canvasView, let r = renderer else { return }
        UserDefaults.standard.set(level, forKey: Self.zoomLevelKey)
        r.zoomLevel = Float(level)
        r.show(.zoom, scale: cv.contentScaleFactor)
        updateViewControls()
    }

    private static let zoomLevelKey = "zoomLevel"
    static let zoomLevels = [2, 3, 4]
    private static var savedZoomLevel: Int {
        let v = UserDefaults.standard.integer(forKey: zoomLevelKey)
        return zoomLevels.contains(v) ? v : 2
    }

    /// Points per inch of this screen, which iOS doesn't give: an iPad
    /// mini's 326 pixels per inch at 2x, the other iPads' 264 at 2x, an
    /// iPhone's about 160 (an estimate).
    static let screenPointsPerInch: Float = {
        var info = utsname()
        uname(&info)
        var model = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { model = simulated }
        let minis: Set<String> = ["iPad2,5", "iPad2,6", "iPad2,7", "iPad4,4", "iPad4,5", "iPad4,6", "iPad4,7",
                                  "iPad4,8", "iPad4,9", "iPad5,1", "iPad5,2", "iPad11,1", "iPad11,2",
                                  "iPad14,1", "iPad14,2", "iPad16,1", "iPad16,2"]
        if minis.contains(model) { return 163 }
        if model.hasPrefix("iPhone") { return 160 }
        return 132
    }()

    /// The Zoom button's picture: a magnifying glass showing the size in
    /// its lens: 1:1 (the print size), a double arrow (the whole page) or
    /// the zoom level (2×, 3×, 4×).
    private static func zoomIcon(_ size: Renderer.ViewSize, level: Int) -> UIImage {
        let side: CGFloat = 26
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
            let g = ctx.cgContext
            let c = CGPoint(x: 10.5, y: 10.5), r: CGFloat = 9
            g.setStrokeColor(UIColor.black.cgColor)
            g.setFillColor(UIColor.black.cgColor)
            g.setLineWidth(1.7)
            g.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            g.strokePath()
            g.setLineWidth(3)
            g.setLineCap(.round)
            let out = (r + 1) / 2.squareRoot()
            g.move(to: CGPoint(x: c.x + out, y: c.y + out))
            g.addLine(to: CGPoint(x: side - 2.5, y: side - 2.5))
            g.strokePath()
            switch size {
            case .fit:
                // A double arrow across the lens.
                g.setLineWidth(1.4)
                g.setLineCap(.round)
                g.setLineJoin(.round)
                let w: CGFloat = 5.2, h: CGFloat = 2.6
                g.move(to: CGPoint(x: c.x - w, y: c.y))
                g.addLine(to: CGPoint(x: c.x + w, y: c.y))
                g.move(to: CGPoint(x: c.x - w + h, y: c.y - h))
                g.addLine(to: CGPoint(x: c.x - w, y: c.y))
                g.addLine(to: CGPoint(x: c.x - w + h, y: c.y + h))
                g.move(to: CGPoint(x: c.x + w - h, y: c.y - h))
                g.addLine(to: CGPoint(x: c.x + w, y: c.y))
                g.addLine(to: CGPoint(x: c.x + w - h, y: c.y + h))
                g.strokePath()
            case .actual, .zoom:
                let text = NSAttributedString(string: size == .actual ? "1:1" : "\(level)×", attributes: [
                    .font: UIFont.systemFont(ofSize: size == .actual ? 7 : 8, weight: .heavy),
                    .foregroundColor: UIColor.black,
                ])
                let t = text.size()
                text.draw(at: CGPoint(x: c.x - t.width / 2, y: c.y - t.height / 2))
            }
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    /// The angle at the top of the sidebar: back to the page square, at
    /// the size Zoom chose, in the middle between the bars.
    private func squareUpView() {
        guard let r = renderer, let cv = canvasView else { return }
        r.viewTurn = 0
        r.show(r.viewSize, scale: cv.contentScaleFactor)
        updateViewControls()
    }

    /// Zoom lit while zoomed in; the page's angle shown while it is turned.
    private func updateViewControls() {
        updateZoomButton()
        let t = renderer?.viewTurn ?? 0
        turnLabel.isHidden = t == 0
        if t != 0 {
            let degrees = Int((atan2(sin(t), cos(t)) * 180 / .pi).rounded())
            var config = turnLabel.configuration
            config?.title = "\(degrees)°"
            turnLabel.configuration = config
            turnLabel.accessibilityValue = "\(degrees) degrees"
        }
    }

    /// The size Zoom shows (in its lens), and its menu (held) with the
    /// zoom level ticked; drawn again only when they change.
    private func updateZoomButton() {
        let size = renderer?.viewSize ?? .actual
        let level = Int((renderer?.zoomLevel ?? 2).rounded())
        let key = "\(size.rawValue) \(level)"
        guard key != zoomButtonKey else { return }
        zoomButtonKey = key
        let b = zoomButton
        var config = b.configuration
        config?.image = Self.zoomIcon(size, level: level)
        config?.background.backgroundColor = .clear
        config?.baseForegroundColor = UIColor.label
        b.configuration = config
        b.backgroundColor = .clear
        b.accessibilityTraits = .button
        b.accessibilityValue = size == .actual ? "Print size" : size == .fit ? "Whole page" : "\(level) times print size"
        b.menu = UIMenu(title: "Zoom", children: Self.zoomLevels.map { n in
            UIAction(title: "\(n)×", state: n == level ? .on : .off) { [weak self] _ in self?.setZoomLevel(n) }
        })
    }

    /// The page turns about the point between the two fingers, a step at
    /// a time, while the slide moves it with them.
    @objc private func turned(_ g: UIRotationGestureRecognizer) {
        guard let cv = canvasView, let r = renderer else { return }
        switch g.state {
        case .began, .changed:
            guard canvasView?.isDrawing != true else { g.rotation = 0; return }
            r.turn(by: Float(g.rotation), around: g.location(in: cv), scale: cv.contentScaleFactor)
            g.rotation = 0
        default:
            // Kept between -pi and pi (the same turn, so nothing moves).
            var t = r.viewTurn
            t = atan2(sin(t), cos(t))
            if abs(t) < 1e-4 { t = 0 }
            r.viewTurn = t
        }
    }

    /// Opening another notebook or scrap squares the page up again
    /// (another page of the same notebook stays turned).
    private var turnedItem: UUID?

    private func squareUpIfNewItem() {
        guard let r = renderer else { return }
        let id = r.latestDocument.id
        let item = library.notebook(ofPage: id)?.id ?? id
        if item != turnedItem { r.viewTurn = 0 }
        turnedItem = item
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        guard let cv = canvasView else { return }
        // Not while the Pencil draws (a resting hand would drag the page
        // under the stroke).
        if !cv.isDrawing {
            renderer?.pan(by: g.translation(in: cv), scale: cv.contentScaleFactor)
        }
        g.setTranslation(.zero, in: cv)
    }

    /// Undo. While a piece floats, its own latest change goes back (a
    /// move, a tear, its colour or copies); with none left, it is dropped
    /// as Cancel drops it.
    @objc private func undoTapped() {
        guard let r = renderer else { return }
        if !placing, undoReferenceStep() { return }
        // The latest stroke on the scratch paper goes first, when it is
        // later than the page's.
        if !placing, let last = paintLog.last {
            if last, let sr = scratchRenderer, sr.latestDocument.canUndo {
                sr.undo()
                undonePaint.append(paintLog.removeLast())
                return
            }
            undonePaint.append(paintLog.removeLast())
        }
        r.undo()
        if placing {
            if r.isPlacing {
                pieceOverlay.update(cut: r.pieceIsCut, copied: r.pieceIsCopied, tearing: r.isTearing,
                                    guide: r.pieceIsGuide)
                pieceOverlay.pieceChanged()
            } else {
                pieceEnded()
            }
        }
    }

    @objc private func twoFingerTapped() {
        // Fingers resting on the glass while the Pencil draws are not an undo.
        // Nor is a tap while a drawing opens or redraws, or a crop is chosen.
        guard canvasView?.isDrawing != true, scratchView?.isDrawing != true, editsEnabled else { return }
        undoTapped()
    }

    /// Redo: what the latest Undo took back comes back (while a piece
    /// floats, its own latest undone change).
    @objc private func redoTapped() {
        guard let r = renderer else { return }
        if !placing, redoReferenceStep() { return }
        if !placing, let last = undonePaint.last {
            if last, let sr = scratchRenderer, sr.latestDocument.canRedo {
                sr.redo()
                paintLog.append(undonePaint.removeLast())
                return
            }
            paintLog.append(undonePaint.removeLast())
        }
        r.redo()
        if placing, r.isPlacing {
            pieceOverlay.update(cut: r.pieceIsCut, copied: r.pieceIsCopied, tearing: r.isTearing,
                                guide: r.pieceIsGuide)
            pieceOverlay.pieceChanged()
        }
    }

    @objc private func threeFingerTapped() {
        guard canvasView?.isDrawing != true, scratchView?.isDrawing != true, editsEnabled else { return }
        redoTapped()
    }

    // The system's own three-finger undo and redo (and its menu) would
    // answer the same touches as the canvas's three-finger tap.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    /// Dry: the page, and the scratch paper.
    @objc private func dryTapped() {
        renderer?.dryAll()
        scratchRenderer?.dryAll()
    }

    // MARK: - Eyedropper

    @objc private func longPressed(_ g: UILongPressGestureRecognizer) {
        guard let cv = canvasView, let r = renderer else { return }
        // Not while the Pencil draws or drags.
        if g.state == .began, cv.isDrawing || r.isMoving { return }
        eyedropper(g)
    }

    /// Where the eyedropper reads at a point (in the controller's view):
    /// the scratch paper where it shows, else the page.
    private func pickSource(at viewPoint: CGPoint) -> (view: CanvasView, renderer: Renderer)? {
        guard let cv = canvasView, let r = renderer else { return nil }
        if let sv = scratchView, let sr = scratchRenderer, sv.window != nil,
           sv.bounds.contains(view.convert(viewPoint, to: sv)),
           sidebarClip.bounds.contains(view.convert(viewPoint, to: sidebarClip)) {
            return (sv, sr)
        }
        return (cv, r)
    }

    /// A finger held still picks the colour under it (on the page, or off
    /// it on the scratch paper), shown in the loupe, for the current tool
    /// when it lifts.
    private func eyedropper(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: view)
        switch g.state {
        case .began:
            guard !picking else { return }
            picking = true
            pickedColor = nil
            applyPickWhenDone = false
            let current = prefs[colorTarget]?.color ?? .black
            loupe.show(new: current, old: current)
            magnifier.clear()
            placeLoupe(at: p)
            loupe.isHidden = false
            magnifier.isHidden = false
            view.bringSubviewToFront(loupe)
            view.bringSubviewToFront(magnifier)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            requestPick(at: p)
        case .changed:
            guard picking else { return }
            placeLoupe(at: p)
            requestPick(at: p)
        case .ended:
            guard picking else { return }
            applyPickWhenDone = true
            requestPick(at: p)
        default:
            // Cancelled (a second finger, the Pencil): nothing changes.
            picking = false
            applyPickWhenDone = false
            pendingPick = nil
            loupe.isHidden = true
            magnifier.isHidden = true
        }
    }

    /// The tool the eyedropper's colour goes to.
    private var colorTarget: ToolKind { currentTool == .sponge ? lastColorTool : currentTool }

    /// The loupe around the point, the magnifier to its left (to its right
    /// near the screen's left edge).
    private func placeLoupe(at p: CGPoint) {
        loupe.center = p
        let gap = loupe.bounds.width / 2 + magnifier.bounds.width / 2 + 10
        let left = p.x - gap
        let x = left - magnifier.bounds.width / 2 < view.safeAreaInsets.left + 4 ? p.x + gap : left
        let half = magnifier.bounds.height / 2
        let y = min(max(p.y, view.safeAreaInsets.top + half + 4), view.bounds.height - view.safeAreaInsets.bottom - half - 4)
        magnifier.center = CGPoint(x: x, y: y)
        requestMagnify(at: p)
    }

    /// The magnifier's picture of the page (or the scratch paper)
    /// around `viewPoint` (in the controller's view); one read at a time,
    /// the newest waiting.
    private func requestMagnify(at viewPoint: CGPoint) {
        if magnifyInFlight {
            pendingMagnify = viewPoint
            return
        }
        guard picking, let source = pickSource(at: viewPoint) else { return }
        magnifyInFlight = true
        let cv = source.view, r = source.renderer
        let p = view.convert(viewPoint, to: cv)
        r.magnified(atViewPoint: p, scale: cv.contentScaleFactor, diameter: magnifier.bounds.width,
                    zoom: EyedropperMagnifier.zoom) { [weak self] image in
            guard let self = self else { return }
            self.magnifyInFlight = false
            if self.picking, let image = image { self.magnifier.show(image) }
            if let next = self.pendingMagnify {
                self.pendingMagnify = nil
                self.requestMagnify(at: next)
            }
        }
    }

    /// One read at a time; the newest place (in the controller's view)
    /// waits for the one in flight.
    private func requestPick(at p: CGPoint) {
        if pickInFlight {
            pendingPick = p
            return
        }
        guard let source = pickSource(at: p) else {
            if applyPickWhenDone { finishPick() }
            return
        }
        pickInFlight = true
        let cv = source.view
        source.renderer.pickColor(atViewPoint: view.convert(p, to: cv), scale: cv.contentScaleFactor) { [weak self] c in
            guard let self = self else { return }
            self.pickInFlight = false
            guard self.picking else { return }
            if let c = c {
                let colour = UIColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
                self.pickedColor = colour
                self.loupe.show(new: colour, old: self.prefs[self.colorTarget]?.color ?? .black)
            }
            if let next = self.pendingPick {
                self.pendingPick = nil
                self.requestPick(at: next)
            } else if self.applyPickWhenDone {
                self.finishPick()
            }
        }
    }

    private func finishPick() {
        picking = false
        applyPickWhenDone = false
        loupe.isHidden = true
        magnifier.isHidden = true
        let target = colorTarget
        guard let c = pickedColor, var p = prefs[target] else { return }
        p.color = c
        prefs[target] = p
        if target == currentTool { showColor(c) }
        pushTool()
    }
    @objc private func clearTapped() { renderer?.clear() }

    // MARK: - Layered scraps

    // MARK: - Reference images

    /// The sidebar's Reference images: they show over the canvas, and what
    /// is dragged or pasted in joins them, until it is tapped again.
    private func toggleReferences() {
        guard renderer != nil, !opening else { return }
        showReferences(!referenceOverlay.isShown)
    }

    /// Whose reference images the open drawing's are: its own, or its
    /// layered scrap's.
    private var referenceOwner: UUID? {
        renderer.map { currentStack?.id ?? $0.latestDocument.id }
    }

    /// The canvas on the screen, to a pixel of the page. (Not the drawing's
    /// own scale: one being redrawn at another size has the new scale
    /// before its canvas does.)
    private var canvasPerPagePixel: Float {
        guard let r = renderer, r.canvasWidth > 0, r.latestDocument.size.x > 0 else { return 1 }
        return Float(r.canvasWidth) / r.latestDocument.size.x
    }

    private func showReferences(_ on: Bool) {
        guard on != referenceOverlay.isShown else { return }
        if on { setReferences() }
        referenceOverlay.isShown = on
        referenceScrub.isHidden = !on
        if !on { forgetReferenceSteps() }
        updateToolPalette()
        // (The sidebar is taller or shorter now.)
        view.setNeedsLayout()
    }

    /// The open drawing's own, in the overlay.
    private func setReferences() {
        guard let id = referenceOwner else { return }
        let set = library.references(of: id)
        referenceOverlay.opacity = set.opacity ?? ReferenceImages.usualOpacity
        referenceScrub.value = referenceOverlay.opacity
        referenceOverlay.set(set.images)
    }

    /// A drawing was opened (or redrawn): with another notebook or scrap the
    /// references are put away; over another page of the same notebook they
    /// are that page's.
    private func showReferencesOfOpenDrawing() {
        let item = currentNotebook?.id ?? referenceOwner
        if item != referencedItem { showReferences(false) }
        referencedItem = item
        // (The strokes before them are not the ones Undo takes back now.)
        forgetReferenceSteps()
        if referenceOverlay.isShown { setReferences() }
    }

    private func saveReferenceOpacity() {
        guard let id = referenceOwner, let r = renderer, library.contains(r.latestDocument.id) else { return }
        var set = library.references(of: id)
        guard (set.opacity ?? ReferenceImages.usualOpacity) != referenceScrub.value else { return }
        set.opacity = referenceScrub.value
        library.keepReferences(set, of: id)
    }

    /// Images dropped (at a view point) or pasted while the references
    /// show: added to them, each half the page's size and upright on the
    /// screen, the last one picked.
    private func addReferences(_ pictures: [UIImage], at point: CGPoint?) {
        guard editsEnabled, canvasShowing, !opening, presentedViewController == nil, let cv = canvasView,
              let r = renderer, let owner = referenceOwner, !pictures.isEmpty else { return }
        let page = r.latestDocument.size
        guard page.x > 0, page.y > 0 else { return }
        var middle = page * 0.5
        if let p = referenceOverlay.toPage?(point ?? CGPoint(x: cv.bounds.midX, y: cv.bounds.midY)) {
            middle = point == nil ? simd_clamp(p, SIMD2<Float>(0, 0), page) : p
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let kept = pictures.compactMap { ReferenceImages.kept($0) }
            DispatchQueue.main.async {
                guard let self = self, let r = self.renderer, self.referenceOwner == owner else { return }
                guard !kept.isEmpty else {
                    self.showMessage("Can't Add Reference", "This image could not be read.")
                    return
                }
                // A blank drawing has no file until something is on it.
                if !self.library.contains(r.latestDocument.id) {
                    self.savedAt[r.latestDocument.id] = r.latestDocument.modified
                    self.library.save(r.latestDocument)
                }
                let before = self.library.references(of: owner).images
                var after = before
                let up = PageTurn.upright(r.viewTurn)
                // Several at once: each a little down and right on the screen.
                let step = PageTurn.rotated(PageTurn.size(page, at: up) * 0.03, by: up)
                for (i, k) in kept.enumerated() {
                    let image = ReferenceImage(id: UUID(), width: k.width, height: k.height,
                                               placement: ReferenceImages.placed(width: k.width, height: k.height, on: page,
                                                                                 at: middle + step * Float(i), rotation: up))
                    self.library.writeReference(image.id, k.data)
                    after.append(image)
                }
                self.changeReferences(from: before, to: after)
                self.referenceOverlay.pick(after.last?.id)
            }
        }
    }

    /// A change to the reference images, and the latest edits of the page
    /// and the scratch paper when it was made: Undo takes it back before
    /// them, and after any made since.
    private struct ReferenceStep {
        var before: [ReferenceImage]
        var after: [ReferenceImage]
        var page: Int?
        var scratch: Int?
    }

    /// The reference images changed (added, moved, sized, turned or
    /// deleted), as a step to undo.
    private func changeReferences(from before: [ReferenceImage], to after: [ReferenceImage]) {
        guard let r = renderer, before != after else { return }
        referenceRedo.removeAll()
        referenceUndo.append(ReferenceStep(before: before, after: after, page: r.latestDocument.lastEditID,
                                           scratch: scratchRenderer?.latestDocument.lastEditID))
        if referenceUndo.count > 100 { referenceUndo.removeFirst() }
        setReferences(after)
    }

    private func setReferences(_ now: [ReferenceImage]) {
        guard let owner = referenceOwner, let r = renderer, library.contains(r.latestDocument.id) else { return }
        var set = library.references(of: owner)
        let ids = Set(now.map(\.id))
        droppedReferences.formUnion(set.images.map(\.id).filter { !ids.contains($0) })
        set.images = now
        library.keepReferences(set, of: owner)
        if referenceOverlay.isShown { referenceOverlay.set(now) }
    }

    /// The references hidden, or another drawing opened: Undo leaves them
    /// alone from now on, and the pictures of those deleted go.
    private func forgetReferenceSteps() {
        referenceUndo.removeAll()
        referenceRedo.removeAll()
        guard !droppedReferences.isEmpty else { return }
        library.deleteReferencePictures(Array(droppedReferences))
        droppedReferences = []
    }

    /// Something was drawn (on the page or the scratch paper) after Undo
    /// took the references' latest step back: Redo no longer has it, as it
    /// has no stroke from before.
    private func dropStaleReferenceRedo() {
        guard let step = referenceRedo.last, let r = renderer else { return }
        func since(_ doc: StrokeDocument?, _ mark: Int?) -> Bool { (doc?.lastEditID ?? -1) > (mark ?? -1) }
        if since(r.latestDocument, step.page) || since(scratchRenderer?.latestDocument, step.scratch) {
            referenceRedo.removeAll()
        }
    }

    /// Undo, when the references' latest step is later than anything drawn
    /// (or nothing drawn can be undone any more).
    private func undoReferenceStep() -> Bool {
        dropStaleReferenceRedo()
        guard let step = referenceUndo.last, let r = renderer else { return false }
        func isPast(_ doc: StrokeDocument?, _ mark: Int?) -> Bool { doc?.lastEditID == mark || doc?.canUndo != true }
        guard isPast(r.latestDocument, step.page), isPast(scratchRenderer?.latestDocument, step.scratch) else { return false }
        referenceRedo.append(referenceUndo.removeLast())
        setReferences(step.before)
        UIAccessibility.post(notification: .announcement, argument: "Reference image undone")
        return true
    }

    /// Redo, when what the references' step came after is all back.
    private func redoReferenceStep() -> Bool {
        dropStaleReferenceRedo()
        guard let step = referenceRedo.last, let r = renderer else { return false }
        func isBack(_ doc: StrokeDocument?, _ mark: Int?) -> Bool { doc?.lastEditID == mark || doc?.canRedo != true }
        guard isBack(r.latestDocument, step.page), isBack(scratchRenderer?.latestDocument, step.scratch) else { return false }
        referenceUndo.append(referenceRedo.removeLast())
        setReferences(step.after)
        UIAccessibility.post(notification: .announcement, argument: "Reference image redone")
        return true
    }

    /// The layered scrap the open drawing is a layer of (nil otherwise).
    private var currentStack: LayerStack? {
        renderer.flatMap { library.stack(ofLayer: $0.latestDocument.id) }
    }

    /// Shows the layers button for a layered scrap (with the open layer's
    /// name), and the list again if it is up.
    private func refreshLayersButton() {
        guard let r = renderer, let s = library.stack(ofLayer: r.latestDocument.id) else {
            if !layersButton.isHidden {
                layersButton.isHidden = true
                view.setNeedsLayout()
            }
            if let panel = layersPanel, panel.presentingViewController != nil { panel.dismiss(animated: true) }
            return
        }
        let name = s.node(r.latestDocument.id)?.name ?? ""
        var c = layersButton.configuration
        c?.title = name.isEmpty ? "Layer" : name
        layersButton.configuration = c
        layersButton.accessibilityLabel = "Layers"
        layersButton.accessibilityValue = name
        if layersButton.isHidden {
            layersButton.isHidden = false
            view.setNeedsLayout()
        }
        layersPanel?.reload()
    }

    @objc private func layersTapped() {
        guard presentedViewController == nil, !opening, currentStack != nil else { return }
        finishPlacing(apply: true)
        let panel = LayersPanelViewController(stack: { [weak self] in self?.currentStack },
                                              current: { [weak self] in self?.renderer?.latestDocument.id })
        panel.thumbnail = { [weak self] id, done in
            guard let self = self else { return }
            self.library.layerThumbnail(id, maxSide: 96, then: done)
        }
        panel.onAction = { [weak self] action in self?.layerAction(action) }
        panel.modalPresentationStyle = .popover
        panel.preferredContentSize = CGSize(width: 340, height: 320)
        if let pop = panel.popoverPresentationController {
            pop.sourceView = layersButton
            pop.sourceRect = layersButton.bounds
            pop.permittedArrowDirections = .up
            pop.backgroundColor = BarView.fill
        }
        layersPanel = panel
        present(panel, animated: true)
    }

    /// Lays the other layers of a layered scrap under and over the canvas
    /// (or none for any other drawing). Their pictures are flattened in
    /// the background; `thenThumbnail` saves the scrap's thumbnail once
    /// they show.
    private func applyLayers(thenThumbnail: Bool = false) {
        guard let r = renderer else { return }
        let doc = r.latestDocument
        layersGeneration += 1
        let generation = layersGeneration
        guard let s = library.stack(ofLayer: doc.id) else {
            r.setLayers(under: nil, over: nil, width: 0, height: 0)
            return
        }
        let order = s.paintOrder
        guard let at = order.firstIndex(where: { $0.id == doc.id }) else { return }
        let below = order[..<at].filter { $0.shown }
        let above = order[(at + 1)...].filter { $0.shown }
        let opacity = order[at].shown ? order[at].opacity : 0
        let size = doc.canvasSize
        library.readLayerPictures((below + above).map { $0.id }) { [weak self] pictures in
            func flat(_ layers: [(id: UUID, shown: Bool, opacity: Float)]) -> [UInt8] {
                LayerPictures.flatten(layers.compactMap { l in pictures[l.id].map { (image: $0, opacity: l.opacity) } },
                                      width: size.width, height: size.height)
            }
            let under = flat(below), over = flat(above)
            DispatchQueue.main.async {
                guard let self = self, let r = self.renderer, generation == self.layersGeneration,
                      r.latestDocument.id == doc.id else { return }
                r.setLayers(under: under, over: over, width: size.width, height: size.height, opacity: opacity)
                if thenThumbnail { self.saveScrapThumbnail() }
            }
        }
    }

    /// The desk's picture of a layered scrap, as the canvas shows it now
    /// (a few frames on, once the layers are laid down again).
    private func saveScrapThumbnail() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self, let r = self.renderer, !r.hasPendingLoad,
                  let s = self.library.stack(ofLayer: r.document.id) else { return }
            let id = s.id
            r.thumbnail(maxSide: 512) { [weak self] bytes, w, h in
                guard let self = self, let bytes = bytes else { return }
                self.library.saveThumbnail(id, bgra: bytes, width: w, height: h) { [weak self] in
                    self?.browser?.refresh()
                }
            }
        }
    }

    /// Writes the open layer's picture (its transparent export) if its
    /// strokes changed since it was last written; then `done` (main queue).
    private func refreshLayerPicture(then done: @escaping () -> Void) {
        guard let r = renderer, !r.isRedrawing, !r.hasPendingLoad else { done(); return }
        let doc = r.document
        guard let s = library.stack(ofLayer: doc.id), library.contains(doc.id) else { done(); return }
        let version = doc.modified
        if let at = s.pictureOf[doc.id], at >= version { done(); return }
        r.export(transparent: true) { [weak self] data in
            guard let self = self, let data = data, self.library.stack(ofLayer: doc.id) != nil else { done(); return }
            self.library.saveLayerPicture(doc.id, png: data, of: version) { [weak self] in
                self?.layersPanel?.forgetThumbnails()
                done()
            }
        }
    }

    private func layerAction(_ action: LayerAction) {
        guard let r = renderer, var s = currentStack else { return }
        let open = r.latestDocument.id
        switch action {
        case .open(let id):
            guard id != open, !opening else { return }
            openDocument(id)
        case .newLayer:
            addLayer()
        case .newFolder:
            // Above the open layer, beside it.
            let slot = s.slot(of: open) ?? LayerSlot(folder: nil, index: 0)
            s.insert(LayerNode(id: UUID(), name: Self.unusedName("Folder", in: s), isFolder: true), at: slot)
            commitStack(s, relayer: false)
        case .rename(let id, let name):
            library.renameRow(id, of: s.id, to: name)
            if r.latestDocument.id == id { r.latestDocument.name = name }
            refreshLayersButton()
        case .toggleHidden(let id):
            s.update(id) { $0.hidden.toggle() }
            commitStack(s, relayer: true)
        case .toggleExpanded(let id):
            s.update(id) { $0.expanded.toggle() }
            commitStack(s, relayer: false)
        case .shift(let id, let up):
            s.shift(id, up: up)
            commitStack(s, relayer: true)
        case .moveOut(let id):
            s.moveOut(id)
            commitStack(s, relayer: true)
        case .moveInto(let id, let folder):
            s.moveInto(id, folder: folder)
            s.update(folder) { $0.expanded = true }
            commitStack(s, relayer: true)
        case .move(let id, let slot):
            s.move(id, to: slot)
            commitStack(s, relayer: true)
        case .delete(let id):
            deleteLayerRow(id, of: s)
        }
    }

    /// Keeps a changed list of layers; `relayer` when what shows under or
    /// over the canvas may have changed.
    private func commitStack(_ changed: LayerStack, relayer: Bool) {
        var s = changed
        s.modified = Date()
        library.writeStack(s)
        refreshLayersButton()
        if relayer { applyLayers(thenThumbnail: true) }
    }

    /// "Layer 4", "Folder 2": the first number no row has.
    private static func unusedName(_ base: String, in s: LayerStack) -> String {
        var names = Set<String>()
        func walk(_ rows: [LayerNode]) { for r in rows { names.insert(r.name); walk(r.children) } }
        walk(s.rows)
        var n = 1
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    /// A new, empty layer above the open one, opened.
    private func addLayer() {
        guard let r = renderer, !opening, let s = currentStack else { return }
        finishPlacing(apply: true)
        autosave(force: true)
        let open = r.latestDocument
        let slot = s.slot(of: open.id) ?? LayerSlot(folder: nil, index: 0)
        let size = open.size, scale = open.scale
        let name = Self.unusedName("Layer", in: s)
        // The layer left is shown under the new one as its picture.
        refreshLayerPicture { [weak self] in
            guard let self = self, let r = self.renderer, !self.opening, self.currentStack?.id == s.id else { return }
            let doc = r.newDocument(scale: scale, name: name, size: size)
            self.library.addLayer(doc, to: s.id, at: slot)
            self.savedAt[doc.id] = doc.modified
            self.afterLoad()
        }
    }

    /// Deletes a layer or a folder (and all in it). The scrap keeps a
    /// layer; when the open one goes, its neighbour opens.
    private func deleteLayerRow(_ id: UUID, of s: LayerStack) {
        guard let r = renderer, !opening, let node = s.node(id) else { return }
        let open = r.latestDocument.id
        let gone = Set(s.layerIDs.filter { $0 == id || (node.isFolder && s.isInside($0, id)) })
        let all = s.layerIDs
        let left = all.filter { !gone.contains($0) }
        guard !left.isEmpty else { return }
        for g in gone {
            canvasSavedAt[g] = nil
            canvasSavedWet.remove(g)
        }
        guard gone.contains(open) else {
            library.deleteRow(id, of: s.id)
            refreshLayersButton()
            applyLayers(thenThumbnail: true)
            return
        }
        // The layer below the open one, or else the one above.
        let i = all.firstIndex(of: open) ?? 0
        let next = all[(i + 1)...].first { !gone.contains($0) } ?? all[..<i].last { !gone.contains($0) } ?? left[0]
        // Not written again on the way to the next layer.
        savedAt[open] = .distantFuture
        library.deleteRow(id, of: s.id)
        openDocument(next)
    }

    // MARK: - Active brushes

    /// The tray of active brushes (ActiveTray.swift): its dock is a section
    /// of the sidebar, and the tray itself lies in a layer over the
    /// sidebar and the canvas, so it can be dragged from one to the other.
    private func buildActiveTray() {
        active = ActiveSet.load()
        activeSets = SavedActiveSet.load()
        savedActive = active
        activeSection.translatesAutoresizingMaskIntoConstraints = false
        activeDock.translatesAutoresizingMaskIntoConstraints = false
        activeSection.contentView.addSubview(activeDock)
        activeTray.more.addTarget(self, action: #selector(activeSetsTapped), for: .touchUpInside)
        activeDock.addAction(UIAction { [weak self] _ in self?.dockActiveTray() }, for: .touchUpInside)
        let brushes = activeTray.brushList, colors = activeTray.colorList
        brushes.isMovable = { [weak self] v in v !== self?.toolTray }
        brushes.onHold = { [weak self, weak brushes] v in
            if let list = brushes { self?.beginReorder(list, at: v) }
        }
        brushes.onMove = { [weak self] from, to in
            guard let self = self, from < self.active.brushes.count, to < self.active.brushes.count else { return }
            self.active.brushes.insert(self.active.brushes.remove(at: from), at: to)
            self.saveActive()
        }
        brushes.onDelete = { [weak self] i in
            guard let self = self, i < self.active.brushes.count else { return }
            self.removeActive(self.active.brushes[i].id)
        }
        colors.onHold = { [weak self, weak colors] v in
            if let list = colors { self?.beginReorder(list, at: v) }
        }
        colors.onMove = { [weak self] from, to in
            guard let self = self, from < self.active.colors.count, to < self.active.colors.count else { return }
            self.active.colors.insert(self.active.colors.remove(at: from), at: to)
            self.activeChips.insert(self.activeChips.remove(at: from), at: to)
            self.saveActive()
        }
        colors.onDelete = { [weak self] i in
            guard let self = self, i < self.active.colors.count else { return }
            self.active.colors.remove(at: i)
            self.rebuildActive()
        }
        activeTrayPan.addTarget(self, action: #selector(activeTrayDragged(_:)))
        activeTrayPan.maximumNumberOfTouches = 1
        activeTrayPan.delegate = self
        activeTray.addGestureRecognizer(activeTrayPan)
        toolPull.addTarget(self, action: #selector(toolPulled(_:)))
        toolPull.maximumNumberOfTouches = 1
        toolPull.delegate = self
    }

    /// Once the sidebar is in place: the layer the tray lies in, from the
    /// top bar's bottom edge, over the sidebar.
    private func layActiveLayer(below panel: UIView) {
        activeLayer.clipsToBounds = true
        activeLayer.translatesAutoresizingMaskIntoConstraints = false
        activeTray.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(activeLayer)
        activeLayer.addSubview(activeTray)
        let x = activeTray.leadingAnchor.constraint(equalTo: activeLayer.leadingAnchor)
        let y = activeTray.topAnchor.constraint(equalTo: activeLayer.topAnchor)
        activeX = x
        activeY = y
        activeDocked = [activeTray.leadingAnchor.constraint(equalTo: activeDock.leadingAnchor),
                        activeTray.topAnchor.constraint(equalTo: activeDock.topAnchor)]
        dockFollows = activeDock.heightAnchor.constraint(equalTo: activeTray.heightAnchor)
        dockAway = activeDock.heightAnchor.constraint(equalToConstant: ActiveDock.awayHeight)
        NSLayoutConstraint.activate([
            activeLayer.topAnchor.constraint(equalTo: panel.bottomAnchor),
            activeLayer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            activeLayer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            activeLayer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // Centred in the sidebar's column, as the settings are.
            activeDock.widthAnchor.constraint(equalToConstant: ActiveTrayView.width),
            activeDock.centerXAnchor.constraint(equalTo: activeSection.contentView.centerXAnchor),
            activeDock.topAnchor.constraint(equalTo: activeSection.contentView.topAnchor, constant: 4),
            activeDock.bottomAnchor.constraint(equalTo: activeSection.contentView.bottomAnchor, constant: -4),
        ])
        x.constant = CGFloat(active.x)
        y.constant = CGFloat(active.y)
        activeTray.floats = !active.docked
        placeActiveTray(docked: active.docked, dockOpen: false)
        rebuildActive()
    }

    private func saveActive() {
        guard active != savedActive else { return }
        active.save()
        savedActive = active
    }

    /// Lays the tray's brushes and colours out again (a brush that stays
    /// keeps its button).
    private func rebuildActive() {
        // A brush deleted since takes its place in the tray with it.
        let imported = Set(ImportedBrushes.shared.all().map(\.id))
        active.brushes.removeAll { a in
            if let i = a.imported { return !imported.contains(i.brush) }
            return !Self.toolOrder.contains(a.preset.kind)
        }
        for (id, b) in activeButtons where !active.brushes.contains(where: { $0.id == id }) {
            artHeights[ObjectIdentifier(b)] = nil
            artDrawn[ObjectIdentifier(b)] = nil
            activeButtons[id] = nil
            if activeInHand == id { activeInHand = nil }
        }
        let buttons = active.brushes.map { a -> UIButton in
            if let b = activeButtons[a.id] { return b }
            let b = makeActiveButton(a.id)
            activeButtons[a.id] = b
            return b
        }
        let list = activeTray.brushList
        let shown = list.items.filter { $0 !== toolTray }
        if shown.count != buttons.count || zip(shown, buttons).contains(where: { $0 !== $1 }) { list.setItems(buttons) }
        activeChips = []
        for (i, rgb) in active.colors.enumerated() {
            let b = ActiveTrayView.chip(rgb)
            b.accessibilityLabel = "Active colour \(i + 1)"
            b.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Remove") { [weak self] _ in
                guard let self = self, let i = self.active.colors.firstIndex(of: rgb) else { return false }
                self.active.colors.remove(at: i)
                self.rebuildActive()
                return true
            }]
            b.addAction(UIAction { [weak self] _ in
                self?.endReorder()
                self?.applyActiveColor(rgb)
            }, for: .touchUpInside)
            activeChips.append(b)
        }
        activeTray.colorList.setItems(activeChips)
        activeTray.showParts(brushes: !buttons.isEmpty, colors: !activeChips.isEmpty)
        // Emptied by hand, it is no longer the set it was: that stays in
        // the list as it was when it was last put in the tray (or saved).
        if active.isEmpty { active.saved = nil }
        // Emptied over the canvas, it goes back to where it is filled.
        if active.isEmpty && !active.docked { dockActiveTray(showing: false) }
        saveActive()
        placeTray()
        updateToolPalette()
        view.setNeedsLayout()
    }

    private func makeActiveButton(_ id: UUID) -> UIButton {
        let b = makeArtButton(label: "Active brush", width: ActiveTrayView.width)
        b.configuration?.cornerStyle = .fixed
        b.configuration?.background.cornerRadius = 0
        b.accessibilityHint = "Tap again to show or hide its settings; hold to put the tray in order or take a brush out."
        b.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Remove") { [weak self] _ in
            self?.removeActive(id)
            return true
        }]
        b.addAction(UIAction { [weak self] _ in self?.activeButtonTapped(id) }, for: .touchUpInside)
        return b
    }

    /// Draws the tray's brushes for what they are now (called with the
    /// sidebar's own pictures, see refreshToolArt).
    private func refreshActiveArt() {
        for a in active.brushes {
            guard let b = activeButtons[a.id] else { continue }
            let on = brushActive && activeInHand == a.id
            b.accessibilityTraits = on ? [.button, .selected] : .button
            let id = ObjectIdentifier(b), color = activeColor(a)
            let c = color.map { "\(Int(($0.x * 63).rounded())),\(Int(($0.y * 63).rounded())),\(Int(($0.z * 63).rounded()))" } ?? "-"
            let key = "\(a.preset) \(a.imported.map { "\($0)" } ?? "") \(c) \(on) \(on && erasing)"
            guard artHeights[id] != nil, artDrawn[id] != key,
                  let image = activePicture(a, width: ActiveTrayView.width, inset: on ? 5 : 11, on: on) else { continue }
            artDrawn[id] = key
            b.configuration?.image = image.withRenderingMode(.alwaysOriginal)
            b.configuration?.background.backgroundColor = on ? UIColor.systemBlue.withAlphaComponent(0.3) : UIColor.clear
            artHeights[id]?.constant = image.size.height
            b.accessibilityLabel = "Active \(activeName(a))"
            b.largeContentTitle = b.accessibilityLabel
        }
        for (rgb, chip) in zip(active.colors, activeChips) { ActiveTrayView.ring(chip, on: isColorInUse(rgb)) }
    }

    private func activeName(_ a: ActiveBrush) -> String {
        if let i = a.imported {
            return "\(ImportedBrushes.shared.tip(i.brush)?.name ?? "brush"), size \(Self.percent(i.size)), opacity \(Self.percent(i.opacity))"
        }
        return "\(Self.toolNames[a.preset.kind] ?? "brush"), \(a.preset.summary)"
    }

    /// A brush's picture as the sidebar draws it, its tip (or its stroke's
    /// end) `inset` points from the right; an imported brush's stroke is on
    /// a slip of paper.
    private func activePicture(_ a: ActiveBrush, width: CGFloat, inset: CGFloat, on: Bool) -> UIImage? {
        let color = activeColor(a)
        if let i = a.imported {
            guard let e = ImportedBrushes.shared.entry(i.brush) else { return nil }
            let mark = markWidth(radius: BrushTip.diameter(slider: i.size, settings: e.settings) / 2)
            let stroke = ToolArt.preview(i.brush, name: e.tip.name, width: width, inset: inset + 2,
                                         color: Self.legibleOnPaper(color ?? .zero), selected: false,
                                         inverted: on && erasing, mark: mark,
                                         opacity: CGFloat(BrushTip.opacityLoad(slider: i.opacity, settings: e.settings)))
            return ActiveTrayView.onPaper(stroke)
        }
        let kind = a.preset.kind
        let pick = ToolArt.pick(kind, width: markWidth(radius: a.preset.radius))
        return ToolArt.strip(ToolArt.name(kind, index: pick.index), width: width, tipInset: inset, color: color,
                             flipped: on && erasing, scale: pick.scale, look: ToolArt.Look.of(a.preset))
    }

    /// A tool as it is set now, to go in the tray.
    private func activeCopy(of kind: ToolKind) -> ActiveBrush? {
        guard kind != .imported else { return currentImportedTip.flatMap { activeCopy(ofImported: $0.id) } }
        return preset(of: kind).map { ActiveBrush(preset: $0) }
    }

    private func activeCopy(ofImported id: String) -> ActiveBrush? {
        guard let e = ImportedBrushes.shared.entry(id), var p = preset(of: .imported) else { return nil }
        let inHand = currentTool == .imported && currentImportedTip?.id == id
        let sliders = ImportedBrushes.Preset(brush: id, size: inHand ? sizeScrub.value : e.sizeSlider,
                                             opacity: inHand ? loadScrub.value : e.opacitySlider)
        // (These two follow from the sliders and the brush.)
        p.radius = 0
        p.load = 0
        return ActiveBrush(preset: p, imported: sliders)
    }

    /// The active brush in hand keeps up with its settings.
    private func keepActiveBrush() {
        guard let id = activeInHand, let i = active.brushes.firstIndex(where: { $0.id == id }),
              active.brushes[i].preset.kind == currentTool, var now = activeCopy(of: currentTool),
              now.imported?.brush == active.brushes[i].imported?.brush else { return }
        now.id = id
        if now != active.brushes[i] { active.brushes[i] = now }
    }

    private func activeButtonTapped(_ id: UUID) {
        endReorder()
        if activeInHand == id && brushActive {
            // As a tool: its settings fold away and come back.
            optionsCollapsed.toggle()
            placeTray()
            updateToolPalette()
            return
        }
        guard let a = active.brushes.first(where: { $0.id == id }), prefs[a.preset.kind] != nil else { return }
        optionsCollapsed = true
        if let i = a.imported {
            guard let tip = ImportedBrushes.shared.tip(i.brush) else { return }
            ImportedBrushes.shared.setSliders(i.brush, size: i.size, opacity: i.opacity)
            currentImportedTip = tip
            prefs[.imported]?.color = a.preset.uiColor
            selectTool(.imported, active: id)
            prepareImported(i.brush)
        } else {
            setPrefs(from: a.preset)
            selectTool(a.preset.kind, active: id)
        }
    }

    /// Out of the tray; in hand, it goes on as the tool it is.
    private func removeActive(_ id: UUID) {
        guard let i = active.brushes.firstIndex(where: { $0.id == id }) else { return }
        active.brushes.remove(at: i)
        rebuildActive()
        // (While they jiggle, the tray closes up when that ends.)
        springLayout()
    }

    /// Adds a brush to the tray; its button there, or that of the same
    /// brush if it has it already. Nil if the tray is full.
    private func addActive(_ brush: ActiveBrush) -> UIView? {
        if let there = active.brushes.first(where: { $0.matches(brush) }) { return activeButtons[there.id] }
        guard active.brushes.count < ActiveSet.limit else {
            BriefNote.show("The active tray holds \(ActiveSet.limit) brushes. Hold one to take it out", in: view)
            return nil
        }
        active.brushes.append(brush)
        rebuildActive()
        return activeButtons[brush.id]
    }

    private func addActive(color rgb: [Float]) -> UIView? {
        if let i = active.colors.firstIndex(where: { ActiveSet.same($0, rgb) }) { return activeChips[i] }
        guard active.colors.count < ActiveSet.limit else {
            BriefNote.show("The active tray holds \(ActiveSet.limit) colours. Hold one to take it out", in: view)
            return nil
        }
        active.colors.append(rgb)
        rebuildActive()
        return activeChips.last
    }

    /// For VoiceOver, which can't pull one out.
    private func activeAction(_ brush: @escaping () -> ActiveBrush?) -> UIAccessibilityCustomAction {
        UIAccessibilityCustomAction(name: "Add to Active Brushes") { [weak self] _ in
            guard let self = self, let a = brush(), self.addActive(a) != nil else { return false }
            self.springLayout()
            return true
        }
    }

    // MARK: Sets of them

    /// The dots at the tray's foot: the set in the tray and the saved ones.
    @objc private func activeSetsTapped() {
        guard presentedViewController == nil else { return }
        endReorder()
        keepActiveBrush()
        let list = ActiveSetsViewController { [weak self] in
            self?.shownActiveSets() ?? .init(tray: .init(id: nil, brushes: [], colors: [], label: ""), isSaved: false, others: [])
        }
        list.onSave = { [weak self] in self?.saveActiveSet() }
        list.onNew = { [weak self] in self?.fillActiveTray(from: nil) }
        list.onUse = { [weak self] id in
            guard let self = self, let set = self.activeSets.first(where: { $0.id == id }) else { return }
            self.fillActiveTray(from: set)
        }
        list.onDelete = { [weak self] id in
            guard let self = self else { return }
            self.activeSets.removeAll { $0.id == id }
            SavedActiveSet.save(self.activeSets)
        }
        let nav = UINavigationController(rootViewController: list)
        nav.modalPresentationStyle = .popover
        if let pop = nav.popoverPresentationController {
            pop.sourceView = activeTray.more
            pop.sourceRect = activeTray.more.bounds
            // (The tray may float at the right of the screen.)
            pop.permittedArrowDirections = [.left, .right]
        }
        present(nav, animated: true)
    }

    private func shownActiveSets() -> ActiveSetsViewController.Shown {
        func row(_ id: UUID?, _ brushes: [ActiveBrush], _ colors: [[Float]]) -> ActiveSetsViewController.Row {
            // (An imported brush deleted since has no picture.)
            let there = brushes.compactMap { b in
                activePicture(b, width: 92, inset: 6, on: false).map { (name: activeName(b), image: ActiveTrayView.upright($0)) }
            }
            var label = there.map { $0.name }
            if !colors.isEmpty { label.append(colors.count == 1 ? "1 colour" : "\(colors.count) colours") }
            return .init(id: id, brushes: there.map { $0.image }, colors: colors, label: label.joined(separator: "; "))
        }
        return .init(tray: row(active.saved, active.brushes, active.colors), isSaved: active.saved != nil && !active.isEmpty,
                     others: activeSets.filter { $0.id != active.saved }.map { row($0.id, $0.brushes, $0.colors) }.filter { !$0.isEmpty })
    }

    /// Saves what is in the tray as a set, the newest first.
    private func saveActiveSet() {
        guard active.saved == nil, !active.isEmpty else { return }
        let set = SavedActiveSet(brushes: active.brushes, colors: active.colors)
        activeSets.insert(set, at: 0)
        SavedActiveSet.save(activeSets)
        active.saved = set.id
        saveActive()
    }

    /// Puts a saved set in the tray, or empties it for a new one. The set
    /// that was there, if it is a saved one, is kept as it is now.
    private func fillActiveTray(from set: SavedActiveSet?) {
        endReorder()
        keepActiveBrush()
        if let id = active.saved {
            let now = SavedActiveSet(id: id, brushes: active.brushes, colors: active.colors)
            let at = activeSets.firstIndex { $0.id == id }
            if let at {
                activeSets[at] = now
            } else {
                activeSets.insert(now, at: 0)
            }
            SavedActiveSet.save(activeSets)
        }
        // A new one is filled from the sidebar.
        if set == nil && !active.docked { dockActiveTray() }
        active.brushes = set?.brushes ?? []
        active.colors = set?.colors ?? []
        active.saved = set?.id
        rebuildActive()
        springLayout()
    }

    // MARK: Pulling brushes and colours out

    /// What is being pulled: a brush to the right out of the sidebar, or a
    /// colour down out of the top bar. It slides along stiffly at first;
    /// past `pullOut` it is out, follows the finger, and goes into the tray
    /// when let go.
    private struct Pull {
        var brush: ActiveBrush?
        var color: [Float]?
        var picture: UIView
        var home: CGPoint
        /// The button it is pulled from, empty until it is out.
        var source: UIView?
        var out = false
    }
    private static let pullOut: CGFloat = 44

    /// The brush under a point of the sidebar, and its picture's button.
    private func pullable(at p: CGPoint) -> (brush: ActiveBrush, view: UIView)? {
        guard let sidebar = sidebarView else { return nil }
        func on(_ v: UIView) -> Bool { v.window != nil && v.convert(v.bounds, to: sidebar).contains(p) }
        for (kind, b) in paletteButtons where on(b) { return activeCopy(of: kind).map { ($0, b) } }
        for kind in Self.toolOrder {
            guard let list = presetLists[kind], let shown = shownPresets[kind], on(list) else { continue }
            for (row, i) in zip(list.items, shown) where on(row) && i < presets.count {
                return (ActiveBrush(preset: presets[i]), row)
            }
        }
        for (id, b) in importedButtons where on(b) { return activeCopy(ofImported: id).map { ($0, b) } }
        for (preset, b) in importedPresetButtons where on(b) {
            guard var a = activeCopy(ofImported: preset.brush) else { return nil }
            a.imported = preset
            return (a, b)
        }
        return nil
    }

    @objc private func toolPulled(_ g: UIPanGestureRecognizer) {
        guard g.state == .began else { return pullMoved(g) }
        let t = g.translation(in: sidebarView), p = g.location(in: sidebarView)
        guard pulling == nil, let (brush, button) = pullable(at: CGPoint(x: p.x - t.x, y: p.y - t.y)) else { return }
        let home = button.convert(button.bounds, to: activeLayer)
        // The whole of the tool, most of it off the screen until it is
        // pulled out; an imported brush's slip of paper as it is.
        let whole = brush.imported == nil ? max(home.width, 190) : home.width
        let inHand = brushActive && activeInHand == nil && paletteButtons[currentTool] === button
        guard let image = activePicture(brush, width: whole, inset: inHand ? Self.tipOut : Self.tipIn, on: false) else { return }
        let picture = UIImageView(image: image)
        picture.frame = CGRect(x: home.maxX - image.size.width, y: home.midY - image.size.height / 2,
                               width: image.size.width, height: image.size.height)
        activeLayer.addSubview(picture)
        button.alpha = 0
        pulling = Pull(brush: brush, picture: picture, home: picture.center, source: button)
        lend(shadowTo: picture)
        UISelectionFeedbackGenerator().selectionChanged()
        pullMoved(g)
    }

    /// A colour's drop comes away from its swatch.
    @objc private func colorPulled(_ g: UIPanGestureRecognizer) {
        guard g.state == .began else { return pullMoved(g) }
        guard pulling == nil, let (rgb, swatch) = pullableColor(g) else { return }
        let side = ActiveTrayView.chipSide
        let drop = UIView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        drop.center = swatch.convert(CGPoint(x: swatch.bounds.midX, y: swatch.bounds.midY), to: view)
        drop.backgroundColor = ColorPresets.uiColor(rgb)
        drop.layer.cornerRadius = side / 2
        drop.layer.borderWidth = 1.5
        drop.layer.borderColor = UIColor(white: 1, alpha: 0.7).cgColor
        drop.isUserInteractionEnabled = false
        view.addSubview(drop)
        pulling = Pull(color: rgb, picture: drop, home: drop.center)
        lend(shadowTo: drop)
        UISelectionFeedbackGenerator().selectionChanged()
        pullMoved(g)
    }

    private func lend(shadowTo v: UIView) {
        v.layer.shadowColor = UIColor.black.cgColor
        v.layer.shadowOpacity = 0.35
        v.layer.shadowRadius = 5
        v.layer.shadowOffset = CGSize(width: 0, height: 3)
    }

    private func pullMoved(_ g: UIPanGestureRecognizer) {
        guard var p = pulling else { return }
        let down = p.color != nil
        let t = g.translation(in: view), v = g.velocity(in: view)
        let along = down ? t.y : t.x
        switch g.state {
        case .began, .changed:
            // Pushed most of the way back in, it is in again.
            let out = along > (p.out ? Self.pullOut * 0.5 : Self.pullOut)
            if out != p.out {
                p.out = out
                pulling = p
                UIImpactFeedbackGenerator(style: out ? .medium : .light).impactOccurred()
                UIView.animate(withDuration: 0.2) { p.source?.alpha = out ? 1 : 0 }
            }
            let stiff = max(along, 0) * 0.7
            let to = out ? CGPoint(x: p.home.x + t.x, y: p.home.y + t.y)
                : down ? CGPoint(x: p.home.x, y: p.home.y + stiff) : CGPoint(x: p.home.x + stiff, y: p.home.y)
            UIView.animate(withDuration: 0.1, delay: 0, options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction]) {
                p.picture.center = to
                p.picture.transform = out && down ? CGAffineTransform(scaleX: 1.25, y: 1.25) : .identity
            }
        case .ended:
            pulling = nil
            // A quick swipe counts too, however short.
            let speed = down ? v.y : v.x
            let out = p.out ? speed > -500 : along > 12 && speed > 350
            guard out else { return putBack(p) }
            UIView.animate(withDuration: 0.2) { p.source?.alpha = 1 }
            let had = active
            var target: UIView?
            if let brush = p.brush {
                target = addActive(brush)
            } else if let rgb = p.color {
                target = addActive(color: rgb)
            }
            if let target { land(p.picture, on: target, new: active != had) } else { putBack(p) }
        default:
            pulling = nil
            putBack(p)
        }
    }

    private func putBack(_ p: Pull) {
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.75, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: {
            p.picture.center = p.home
            p.picture.transform = .identity
            if p.color != nil { p.picture.alpha = 0 }
        }, completion: { _ in
            p.source?.alpha = 1
            p.picture.removeFromSuperview()
        })
    }

    /// The tray makes room, and the picture flies into its place there.
    private func land(_ picture: UIView, on target: UIView, new: Bool) {
        if new { target.alpha = 0 }
        springLayout()
        let space: UIView = picture.superview ?? view
        let to = target.convert(target.bounds, to: space)
        let isBrush = picture is UIImageView
        // A brush lands with its tip on the tray's, the rest of it off the
        // tray's left edge.
        let scale = isBrush ? 0.85 : to.width / max(picture.bounds.width, 1)
        let center = isBrush ? CGPoint(x: to.maxX - picture.bounds.width * scale / 2, y: to.midY)
            : CGPoint(x: to.midX, y: to.midY)
        UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.4,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: {
            picture.center = center
            picture.transform = CGAffineTransform(scaleX: scale, y: scale)
        }, completion: { _ in
            UIView.animate(withDuration: 0.14, animations: {
                picture.alpha = 0
                target.alpha = 1
            }, completion: { _ in picture.removeFromSuperview() })
            self.activeTray.nudge()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        })
        // The dock may be off the screen, with the sidebar slid up or
        // hidden.
        let y = target.convert(CGPoint(x: target.bounds.midX, y: target.bounds.midY), to: view).y
        guard let area = sidebarArea?.layoutFrame,
              (sidebarHidden && active.docked) || y < area.minY || y > area.maxY else { return }
        BriefNote.show(new ? "Added to the active brushes in the sidebar" : "Already in the active brushes in the sidebar", in: view)
    }

    // MARK: Moving the tray

    /// Over its dock (which it follows as the sidebar slides), or loose at
    /// activeX, activeY. The dock is as tall as the tray while it is there,
    /// or open for it.
    private func placeActiveTray(docked: Bool, dockOpen: Bool) {
        let loose = [activeX, activeY].compactMap { $0 }
        NSLayoutConstraint.deactivate(docked ? loose : activeDocked)
        NSLayoutConstraint.activate(docked ? activeDocked : loose)
        let open = docked || dockOpen
        // (The one goes before the other comes.)
        if open { dockAway?.isActive = false } else { dockFollows?.isActive = false }
        if open { dockFollows?.isActive = true } else { dockAway?.isActive = true }
        activeDock.look = docked ? .taken : dockOpen ? .open : .away
        activeTray.grip.accessibilityHint = docked ? "Drag it out over the canvas" : "Drag it back to the sidebar to dock it"
        activeTray.grip.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: docked ? "Move Over Canvas" : "Dock in Sidebar") { [weak self] _ in
                guard let self = self else { return false }
                if self.active.docked { self.floatActiveTray(at: CGPoint(x: Self.sidebarWidth + 24, y: 60)) } else { self.dockActiveTray() }
                return true
            },
        ]
        view.setNeedsLayout()
    }

    /// Where the tray can float: on the screen, clear of the sidebar (or,
    /// with that hidden, of the button that brings it back); one
    /// taller than the screen, anywhere from its top to its foot.
    private func clampedActivePlace(_ p: CGPoint) -> CGPoint {
        let room = activeLayer.bounds.size, size = activeTray.bounds.size, m: CGFloat = 8
        guard room.width > 0, room.height > 0 else { return p }
        let left = sidebarToggleX + SidebarToggle.size.width + m
        let slack = room.height - size.height - m
        return CGPoint(x: min(max(p.x, left), max(left, room.width - size.width - m)),
                       y: min(max(p.y, min(m, slack)), max(m, slack)))
    }

    /// Keeps a floating tray on the screen after a turn or resize, or as its
    /// settings open. Its own place is remembered for when there is room.
    private func layoutActiveTray() {
        guard !active.docked, activeDragStart == nil, reorderScope != .tray, let x = activeX, let y = activeY else { return }
        activeLayer.layoutIfNeeded()
        let p = clampedActivePlace(CGPoint(x: active.x, y: active.y))
        if abs(x.constant - p.x) > 0.5 { x.constant = p.x }
        if abs(y.constant - p.y) > 0.5 { y.constant = p.y }
    }

    /// Everything to its new place at once, springing.
    private func springLayout() {
        view.setNeedsLayout()
        UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.view.layoutIfNeeded()
        }
    }

    /// Dragged by its grip or any part of it but a setting. In its dock, a
    /// drag up or down (off the grip) slides the sidebar, as it does on the
    /// tools round it. Near the sidebar the dock opens, and takes the tray
    /// when it is let go there.
    @objc private func activeTrayDragged(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: activeLayer), v = g.velocity(in: activeLayer)
        if g.state == .began {
            let onGrip = !activeTray.grip.isHidden && g.location(in: activeTray).y - t.y < ActiveTrayView.gripHeight + 4
            activeSlidesSidebar = active.docked && (active.isEmpty || !onGrip && (v.x <= 0 || abs(v.y) > abs(v.x)))
        }
        if activeSlidesSidebar { return sidebarDragged(g) }
        guard let x = activeX, let y = activeY else { return }
        switch g.state {
        case .began:
            let from = activeTray.convert(CGPoint.zero, to: activeLayer)
            activeDragStart = from
            activeNearDock = active.docked
            x.constant = from.x + t.x
            y.constant = from.y + t.y
            placeActiveTray(docked: false, dockOpen: active.docked)
            activeTray.lift(true)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .changed:
            guard let from = activeDragStart else { return }
            x.constant = from.x + t.x
            y.constant = from.y + t.y
            // (With the sidebar hidden, right at the screen's edge.)
            let near = x.constant < (sidebarHidden ? 16 : Self.sidebarWidth * 0.6)
            guard near != activeNearDock else { return }
            activeNearDock = near
            if near { setSidebarHidden(false) }
            activeLayer.layoutIfNeeded()
            placeActiveTray(docked: false, dockOpen: near)
            UIImpactFeedbackGenerator(style: near ? .medium : .light).impactOccurred()
            springLayout()
        default:
            guard activeDragStart != nil else { return }
            activeDragStart = nil
            activeTray.lift(false)
            if activeNearDock {
                dockActiveTray()
            } else {
                // It carries on a little the way it was going.
                floatActiveTray(at: CGPoint(x: x.constant + v.x * 0.06, y: y.constant + v.y * 0.06))
            }
        }
    }

    /// `showing`: the sidebar comes back for it, if it is hidden.
    private func dockActiveTray(showing: Bool = true) {
        endReorder()
        if showing { setSidebarHidden(false) }
        activeDragStart = nil
        active.docked = true
        activeTray.floats = false
        placeActiveTray(docked: true, dockOpen: true)
        showSidebarParts()
        saveActive()
        showDock()
        springLayout()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func floatActiveTray(at p: CGPoint) {
        // (In the sidebar it was being put in order with the rest.)
        if active.docked { endReorder() }
        let q = clampedActivePlace(p)
        active.docked = false
        active.x = Double(q.x)
        active.y = Double(q.y)
        activeX?.constant = q.x
        activeY?.constant = q.y
        activeTray.floats = true
        placeActiveTray(docked: false, dockOpen: false)
        saveActive()
        springLayout()
    }

    /// Slides the sidebar just far enough to show the dock, when it is off
    /// the screen as the tray goes back to it.
    private func showDock() {
        guard let sidebar = sidebarView, let area = sidebarArea, let top = sidebarTop, sidebarHeld == nil,
              sidebarClip.bounds.height > 0 else { return }
        let dock = activeDock.convert(activeDock.bounds, to: sidebar)
        let height = activeTray.bounds.height
        // Still centred, with room for all of it: nothing is off the screen.
        if sidebarOffset == nil, sidebar.bounds.height - dock.height + height <= area.layoutFrame.height { return }
        let areaTop = area.layoutFrame.minY - sidebarClip.frame.minY
        let areaBottom = area.layoutFrame.maxY - sidebarClip.frame.minY
        var want = min(top.constant, areaBottom - dock.minY - height)
        want = max(want, areaTop - dock.minY)
        guard abs(want - top.constant) > 1 else { return }
        sidebarOffset = want
        UserDefaults.standard.set(Double(want), forKey: Self.sidebarOffsetKey)
    }

    /// Each brush has its own colour, but for the sponge, which has none.
    private func activeColor(_ a: ActiveBrush) -> SIMD3<Float>? {
        a.preset.kind == .sponge ? nil : Self.srgb(a.preset.uiColor)
    }

    private func isColorInUse(_ rgb: [Float]) -> Bool {
        guard let c = prefs[colorTarget]?.color else { return false }
        return ActiveSet.same(rgb, ToolPreset.components(of: c))
    }

    /// A colour in the tray tapped: the tool in use takes it.
    private func applyActiveColor(_ rgb: [Float]) { applyColorPreset(rgb) }

    /// The colour under the finger as it is pulled down: the colour in use,
    /// one of the history's or one of the palette's.
    private func pullableColor(_ g: UIPanGestureRecognizer) -> (rgb: [Float], view: UIView)? {
        let t = g.translation(in: view), p = g.location(in: view)
        let at = CGPoint(x: p.x - t.x, y: p.y - t.y)
        func on(_ v: UIView) -> Bool { v.convert(v.bounds, to: view).insetBy(dx: -4, dy: -4).contains(at) }
        if g.view === colorWell { return (ToolPreset.components(of: prefs[colorTarget]?.color ?? .black), colorWell) }
        if g.view === paletteHolder {
            guard let palette = activePalette, !paletteTray.isHidden else { return nil }
            for (chip, rgb) in zip(paletteStack.arrangedSubviews, palette.colors) where chip !== paletteCloseButton && on(chip) {
                return (rgb, chip)
            }
            return nil
        }
        for (chip, rgb) in zip(historyRow.subviews, recentColors) where on(chip) { return (rgb, chip) }
        return nil
    }

    private func prepareImported(_ id: String) {
        renderer?.prepareTip(id)
        scratchRenderer?.prepareTip(id)
    }

    // MARK: - Imported brushes

    /// The imported brushes under the presets: hold one to put them in
    /// order or delete one (the tray is put away meanwhile).
    private func buildImportedSection() {
        // One sheet of paper behind them all, and behind the settings;
        // another, torn from further down, behind their presets.
        lay(importedList, on: PaperStrip(), in: importedSection)
        lay(importedPresetList, on: PaperStrip(from: 234), in: importedPresetSection)
        importedList.isMovable = { [weak self] v in v !== self?.toolTray }
        importedList.onHold = { [weak self] v in
            guard let self = self else { return }
            self.beginReorder(self.importedList, at: v)
        }
        importedList.onMove = { [weak self] _, _ in
            guard let self = self else { return }
            ImportedBrushes.shared.setOrder(self.importedList.items.compactMap { v in
                self.importedButtons.first { $0.value === v }?.key
            })
        }
        importedList.onDelete = { [weak self] i in
            guard let self = self else { return }
            // The list has taken the picture away; the brush goes only if
            // the user says so (else its picture comes back).
            let ids = ImportedBrushes.shared.all().map(\.id)
            let shown = Set(self.importedList.items.compactMap { v in self.importedButtons.first { $0.value === v }?.key })
            guard let id = ids.first(where: { !shown.contains($0) }) ?? (i < ids.count ? ids[i] : nil) else { return }
            self.askDeleteBrush(id)
        }
        importedPresetList.onMove = { [weak self] from, to in
            guard let self = self, from < self.importedPresetButtons.count, to < self.importedPresetButtons.count else { return }
            self.importedPresetButtons.insert(self.importedPresetButtons.remove(at: from), at: to)
            ImportedBrushes.shared.setPresetOrder(self.importedPresetButtons.map(\.preset))
        }
        importedPresetList.onDelete = { [weak self] i in
            guard let self = self, i < self.importedPresetButtons.count else { return }
            ImportedBrushes.shared.deletePreset(self.importedPresetButtons[i].preset)
            self.rebuildImportedPresets()
        }
        importedPresetList.onHold = { [weak self] v in
            guard let self = self else { return }
            self.beginReorder(self.importedPresetList, at: v)
        }
        importedSection.isHidden = true
        importedPresetSection.isHidden = true
        NotificationCenter.default.addObserver(self, selector: #selector(importedBrushesChanged(_:)),
                                               name: ImportedBrushes.didChange, object: nil)
    }

    /// A list of strokes on a sheet of paper that fills its section.
    private func lay(_ list: JiggleList, on paper: PaperStrip, in section: BarView) {
        list.stack.spacing = 0
        list.stack.alignment = .center
        section.translatesAutoresizingMaskIntoConstraints = false
        for v in [paper, list] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            section.contentView.addSubview(v)
        }
        NSLayoutConstraint.activate([
            paper.topAnchor.constraint(equalTo: section.contentView.topAnchor),
            paper.bottomAnchor.constraint(equalTo: section.contentView.bottomAnchor),
            paper.leadingAnchor.constraint(equalTo: section.contentView.leadingAnchor),
            paper.trailingAnchor.constraint(equalTo: section.contentView.trailingAnchor),
            list.topAnchor.constraint(equalTo: section.contentView.topAnchor, constant: Self.paperMargin),
            list.bottomAnchor.constraint(equalTo: section.contentView.bottomAnchor, constant: -Self.paperMargin),
            list.leadingAnchor.constraint(equalTo: section.contentView.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: section.contentView.trailingAnchor),
            list.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
        ])
    }

    /// A button for each imported brush, in their order (those there are
    /// kept); the section shows only when there are any.
    private func rebuildImportedButtons() {
        let tips = ImportedBrushes.shared.all()
        var kept: [String: UIButton] = [:]
        var buttons: [UIButton] = []
        for tip in tips {
            let b = importedButtons[tip.id] ?? {
                let b = makeArtButton(label: tip.name)
                // Square, so the stroke runs off the screen's edge.
                b.configuration?.cornerStyle = .fixed
                b.configuration?.background.cornerRadius = 0
                b.accessibilityHint = "Tap again to show or hide its settings; hold to put the brushes in order or delete one."
                let id = tip.id
                b.addAction(UIAction { [weak self] _ in self?.importedButtonTapped(id) }, for: .touchUpInside)
                b.accessibilityCustomActions = [activeAction { [weak self] in self?.activeCopy(ofImported: id) }]
                return b
            }()
            // (A picture the list took away and the user kept.)
            b.transform = .identity
            b.alpha = 1
            kept[tip.id] = b
            buttons.append(b)
        }
        for (id, b) in importedButtons where kept[id] == nil {
            artHeights[ObjectIdentifier(b)] = nil
            artDrawn[ObjectIdentifier(b)] = nil
        }
        importedButtons = kept
        let shown = importedList.items.filter { $0 !== toolTray }
        if shown.count != buttons.count || zip(shown, buttons).contains(where: { $0 !== $1 }) {
            importedList.setItems(buttons)
        }
        importedSection.isHidden = buttons.isEmpty
        rebuildImportedPresets()
        placeTray()
        updateToolPalette()
    }

    /// A button for each preset of the imported brushes, in their order
    /// (drawn by refreshToolArt); their sheet shows only when there are any.
    private func rebuildImportedPresets() {
        for (_, b) in importedPresetButtons {
            artHeights[ObjectIdentifier(b)] = nil
            artDrawn[ObjectIdentifier(b)] = nil
        }
        importedPresetButtons = ImportedBrushes.shared.presets().map { preset in
            let name = ImportedBrushes.shared.tip(preset.brush)?.name ?? ""
            let b = makeArtButton(label: "\(name) preset, size \(Self.percent(preset.size)), opacity \(Self.percent(preset.opacity))")
            b.configuration?.cornerStyle = .fixed
            b.configuration?.background.cornerRadius = 0
            b.accessibilityHint = "Hold to put the presets in order or delete them."
            b.addAction(UIAction { [weak self] _ in self?.applyImportedPreset(preset) }, for: .touchUpInside)
            return (preset, b)
        }
        importedPresetList.setItems(importedPresetButtons.map(\.button))
        importedPresetSection.isHidden = importedPresetButtons.isEmpty
        refreshToolArt()
        view.setNeedsLayout()
    }

    private static func percent(_ v: Float) -> String { "\(Int((v * 100).rounded()))%" }

    /// + in an imported brush's settings: the brush with its Size and
    /// Opacity, among the presets under the imported brushes.
    private func saveImportedPreset() {
        guard let tip = currentImportedTip else { return }
        let preset = ImportedBrushes.Preset(brush: tip.id, size: sizeScrub.value, opacity: loadScrub.value)
        let added = ImportedBrushes.shared.addPreset(preset)
        if added { rebuildImportedPresets() }
        // Its place may be off the screen, below a long list of brushes.
        view.layoutIfNeeded()
        guard let b = importedPresetButtons.first(where: { $0.preset == preset })?.button, let area = sidebarArea,
              !area.layoutFrame.contains(CGPoint(x: area.layoutFrame.midX, y: b.convert(b.bounds, to: view).midY)) else { return }
        BriefNote.show(added ? "Preset saved under the imported brushes" : "Already saved under the imported brushes", in: view)
    }

    /// Takes up a preset: its brush, with its sliders as the preset has
    /// them and its settings folded away.
    private func applyImportedPreset(_ preset: ImportedBrushes.Preset) {
        ImportedBrushes.shared.setSliders(preset.brush, size: preset.size, opacity: preset.opacity)
        selectImported(preset.brush, showingSettings: false)
    }

    private func importedButtonTapped(_ id: String) {
        if brushActive && activeInHand == nil && currentTool == .imported && currentImportedTip?.id == id {
            optionsCollapsed.toggle()
            placeTray()
            updateToolPalette()
            return
        }
        selectImported(id)
    }

    /// Takes up an imported brush, its settings showing (folded away for a
    /// preset).
    private func selectImported(_ id: String, showingSettings: Bool = true) {
        guard let tip = ImportedBrushes.shared.tip(id) else { return }
        currentImportedTip = tip
        optionsCollapsed = !showingSettings
        selectTool(.imported)
        renderer?.prepareTip(id)
        scratchRenderer?.prepareTip(id)
    }

    /// Brushes were imported or deleted, or found their images (those under
    /// "ids"): they are read again, and the one in hand follows. Strokes
    /// already drawn stay as they were drawn.
    @objc private func importedBrushesChanged(_ note: Notification) {
        for id in note.userInfo?["ids"] as? [String] ?? [] {
            renderer?.forgetTip(id)
            scratchRenderer?.forgetTip(id)
        }
        if let tip = currentImportedTip {
            currentImportedTip = ImportedBrushes.shared.all().contains { $0.id == tip.id } ? ImportedBrushes.shared.tip(tip.id) : nil
            if currentTool == .imported {
                if currentImportedTip == nil {
                    selectTool(.ink)
                } else {
                    showTipName(!tipNameLabel.isHidden)
                    pushTool()
                }
            }
        }
        rebuildImportedButtons()
        rebuildActive()
    }

    private func askDeleteBrush(_ id: String) {
        guard let tip = ImportedBrushes.shared.tip(id), presentedViewController == nil else {
            rebuildImportedButtons()
            return
        }
        let presets = ImportedBrushes.shared.presets().contains { $0.brush == id }
        let alert = UIAlertController(title: "Delete “\(tip.name)”?",
                                      message: "Drawings made with it redraw its strokes with a plain round tip."
                                          + (presets ? " Its presets are deleted too." : ""),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in self?.rebuildImportedButtons() })
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { _ in ImportedBrushes.shared.delete(id) })
        present(alert, animated: true)
    }

    /// The Import Brush sheet (the menu, or brush files sent from another
    /// app: `urls`, the app's own copies, are added to it, up already or
    /// not). `names`: the files' own names.
    private func showImportBrushSheet(adding urls: [URL] = [], names: [String]? = nil) {
        if let sheet = importSheet, sheet.presentingViewController != nil {
            sheet.add(urls, names: names, removeAfter: true)
            return
        }
        guard presentedViewController == nil else {
            for u in urls { try? FileManager.default.removeItem(at: u) }
            return
        }
        let color = prefs[.imported]?.color ?? .black
        let sheet = ImportBrushViewController(store: .shared) { [weak self] tip, radius, load in
            var t = ToolState(kind: .imported, radius: radius, load: load, color: Self.linear(color))
            if let p = self?.prefs[.imported] {
                t = ToolState(kind: .imported, radius: radius, load: load, water: p.water, presence: p.presence,
                              paintDensity: p.paintDensity, color: Self.linear(p.color))
            }
            t.tip = tip
            return t
        }
        sheet.preferredContentSize = ImportBrushViewController.size(in: view.bounds.size)
        sheet.onImported = { [weak self] ids in self?.brushesImported(ids) }
        importSheet = sheet
        present(sheet, animated: true)
        sheet.add(urls, names: names, removeAfter: true)
    }

    /// The sheet imported these: the first is taken up.
    private func brushesImported(_ ids: [String]) {
        rebuildImportedButtons()
        guard let first = ids.first, let tip = ImportedBrushes.shared.tip(first) else { return }
        selectImported(first)
        let lacking = ids.contains { ImportBrushViewController.lacking(ImportedBrushes.shared.entry($0)) != nil }
        BriefNote.show((ids.count == 1 ? "Imported “\(tip.name)”" : "Imported \(ids.count) brushes")
                       + (lacking ? "\nSome textures are missing: add the texture library in Import Brush" : ""), in: view)
    }

    // MARK: - Importing Photoshop files

    private func askImportPhotoshop() {
        guard presentedViewController == nil, !opening else { return }
        var types = [UTType("com.adobe.photoshop-image"), UTType(filenameExtension: "psd"),
                     UTType(filenameExtension: "psb")].compactMap { $0 }
        if types.isEmpty { types = [.image] }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    /// Imports the files other apps have sent, one at a time, once
    /// nothing else is opening or importing. The card with the progress
    /// shows from the moment one arrives, while it is still copied in.
    @objc private func incomingFileArrived() {
        guard let first = IncomingFiles.pending.first else {
            // Another window took it: its card here is over.
            if !importing { hideImportProgress() }
            return
        }
        guard first.ready else {
            // Its copy tells when it is in (`IncomingFiles.arrived` again).
            if !importing { showImportProgress(first.name, .copying, first.copied) }
            return
        }
        // (Nor while a message is up: the next file waits for it to be read;
        // nor, unless it is a brush for it, while the Import Brush sheet is.)
        let brush = first.ext == "brush" || first.ext == "brushset"
        guard renderer != nil, !opening, !importing, !(presentedViewController is UIAlertController),
              importSheet?.finishing != true, brush || importSheet?.presentingViewController == nil else {
            if !importing { showImportProgress(first.name, .waiting, 0) }
            guard !incomingRetry else { return }
            incomingRetry = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.incomingRetry = false
                self?.incomingFileArrived()
            }
            return
        }
        guard let item = IncomingFiles.take() else { return }
        Self.removeInboxCopy(item.original)
        let shown = item.ext.isEmpty ? item.name : "\(item.name).\(item.ext)"
        // Procreate brushes go to the Import Brush sheet, to be tried there.
        if brush {
            hideImportProgress()
            if let sheet = importSheet, sheet.presentingViewController != nil, item.copy == nil {
                let alert = UIAlertController(title: "Could not add the brush",
                                              message: "Carnet could not read “\(shown)”." + (item.failure.map { " \($0)" } ?? ""),
                                              preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                sheet.present(alert, animated: true)
            } else if let copy = item.copy {
                if importSheet?.presentingViewController == nil, presentedViewController != nil { dismiss(animated: false) }
                showImportBrushSheet(adding: [copy], names: [shown])
            }
            if item.copy != nil || importSheet?.presentingViewController != nil {
                DispatchQueue.main.async { [weak self] in self?.incomingFileArrived() }
                return
            }
        }
        // A menu or sheet left open would stand in the way of a message or
        // of opening it.
        if presentedViewController != nil { dismiss(animated: false) }
        guard let copy = item.copy else {
            hideImportProgress()
            showMessage("Could not import", "Carnet could not read “\(shown)”."
                        + (item.failure.map { " \($0)" } ?? ""))
            incomingFileArrived()
            return
        }
        // Known by its first bytes, not its name.
        guard IncomingFiles.isPhotoshop(copy) else {
            try? FileManager.default.removeItem(at: copy)
            hideImportProgress()
            showMessage("Could not import", "“\(shown)” is not a Photoshop file or a Procreate brush. Carnet opens Photoshop files (.psd) and Procreate brushes (.brush, .brushset) from other apps.")
            incomingFileArrived()
            return
        }
        importPhotoshop(at: copy, name: item.name, removeAfter: true)
    }

    /// A file from another app is being copied in: its share on the card.
    @objc private func incomingFileCopying() {
        guard !importing, let first = IncomingFiles.pending.first, !first.ready else { return }
        showImportProgress(first.name, .copying, first.copied)
    }

    /// Shows the import card (made for `name` if it is not up, or is up
    /// for another file) at `step`, `share` of the way through it.
    private func showImportProgress(_ name: String, _ step: ImportProgressView.Step, _ share: Double) {
        if let card = importProgress, card.name != name {
            card.removeFromSuperview()
            importProgress = nil
        }
        let card: ImportProgressView
        if let existing = importProgress {
            card = existing
        } else {
            card = ImportProgressView(name: name)
            card.frame = view.bounds
            card.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            card.alpha = 0
            view.addSubview(card)
            UIView.animate(withDuration: 0.15) { card.alpha = 1 }
            importProgress = card
        }
        view.bringSubviewToFront(card)
        card.show(step, share)
    }

    private func hideImportProgress() {
        guard let card = importProgress else { return }
        importProgress = nil
        UIView.animate(withDuration: 0.2, animations: { card.alpha = 0 }) { _ in card.removeFromSuperview() }
    }

    /// iPadOS hands Carnet a copy of a shared file in Documents/Inbox;
    /// once read, the copy is not needed.
    private static func removeInboxCopy(_ url: URL) {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        // Resolved, so /private/var and /var compare alike.
        let inbox = docs.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath().path
        guard url.resolvingSymlinksInPath().path.hasPrefix(inbox + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Reads a Photoshop file and makes a layered scrap of it, then opens it.
    /// `name`: the scrap's name (the file's own, by default); `removeAfter`:
    /// the file is Carnet's own copy, deleted once read.
    fileprivate func importPhotoshop(at url: URL, name: String? = nil, removeAfter: Bool = false) {
        guard renderer != nil, !opening, !importing else {
            if removeAfter { try? FileManager.default.removeItem(at: url) }
            return
        }
        importing = true
        let name = name ?? url.deletingPathExtension().lastPathComponent
        showImportProgress(name, .reading, 0)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let access = url.startAccessingSecurityScopedResource()
            let result = Result {
                try PSDFile.read(try Data(contentsOf: url, options: .mappedIfSafe)) { share in
                    DispatchQueue.main.async { self?.importProgress?.show(.reading, share) }
                }
            }
            if access { url.stopAccessingSecurityScopedResource() }
            if removeAfter { try? FileManager.default.removeItem(at: url) }
            Self.removeInboxCopy(url)
            DispatchQueue.main.async { self?.finishImport(result, name: name) }
        }
    }

    private func finishImport(_ result: Result<PSDPicture, Error>, name: String) {
        let picture: PSDPicture
        switch result {
        case .success(let p):
            picture = p
        case .failure(let error):
            importing = false
            hideImportProgress()
            var reason = "The file could not be read."
            if case PSDFile.Failure.unreadable(let why)? = error as? PSDFile.Failure, !why.isEmpty { reason = why }
            if case PSDFile.Failure.tooLarge? = error as? PSDFile.Failure {
                reason = "The picture is larger than Carnet can open."
            }
            showMessage("Could not import", reason)
            return
        }
        // At its own size when it fits this iPad; smaller when it doesn't.
        let size = SIMD2<Float>(Float(picture.width), Float(picture.height))
        var scale: Float = 1
        while scale > 0.25 {
            let c = StrokeDocument.canvasSize(size: size, scale: scale)
            if canvasFits(width: c.width, height: c.height) { break }
            scale *= 0.8
        }
        let hadBlendModes = picture.hadBlendModes
        importProgress?.show(.layers, 0)
        library.importPicture(picture, name: name.isEmpty ? library.nextName() : name, scale: scale,
                              surface: SurfaceKind.flat.rawValue, memory: availableMemory, progress: { [weak self] p in
            self?.importProgress?.show(.layers, p)
        }, completion: { [weak self] id in
            guard let self = self else { return }
            self.importing = false
            self.browser?.refresh()
            guard let id = id else {
                self.hideImportProgress()
                self.showMessage("Could not import", "The file holds no layers Carnet can read.")
                return
            }
            // Its opening goes on the card too, which goes once it is open.
            self.importOpening = true
            self.browserOpen(id)
            if !self.opening {
                self.importOpening = false
                self.hideImportProgress()
            }
            if hadBlendModes {
                self.showMessage("Blend modes shown as Normal",
                                 "Some layers in this file use a blend mode other than Normal. Carnet shows them as Normal, and writes them as Normal when it exports.")
            }
        })
    }

    // MARK: - Export

    /// Exports the open drawing: JPEG with the paper (a layered scrap's
    /// every layer shown), a transparent PNG, or a Photoshop file of the
    /// transparent picture as one layer (a layered scrap's, its layers).
    private func export(_ format: ExportFormat, from source: UIView) {
        finishPlacing(apply: true)
        guard let r = renderer else { return }
        if format != .jpeg, let s = library.stack(ofLayer: r.document.id) {
            exportLayered(s.id, format: format, from: source)
            return
        }
        let name = r.document.name
        menuButton.isEnabled = false
        r.export(transparent: format != .jpeg) { [weak self] data in
            guard let self = self else { return }
            guard let data = data else {
                self.menuButton.isEnabled = true
                self.showExportFailure()
                return
            }
            guard format == .psd else {
                self.menuButton.isEnabled = true
                self.share(data, format: format, from: source)
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let psd = Self.psd(fromPNG: data, layerName: name)
                DispatchQueue.main.async {
                    self.menuButton.isEnabled = true
                    guard let psd = psd else { self.showExportFailure(); return }
                    self.share(psd, format: format, from: source)
                }
            }
        }
    }

    /// A Photoshop file of a transparent PNG: one layer, and the same
    /// picture as its merged image.
    private static func psd(fromPNG data: Data, layerName: String) -> Data? {
        guard let image = LayerPictures.read(data) else { return nil }
        let w = image.width, h = image.height
        let row = PSDFile.OutRow(name: layerName.isEmpty ? "Layer 1" : layerName, hidden: false, opacity: 1,
                                 expanded: true, picture: image, rows: nil)
        return PSDFile.write(width: w, height: h, rows: [row],
                             composite: LayerPictures.pixels(image, width: w, height: h))
    }

    /// A layered scrap's PNG (its shown layers flattened) or PSD (its
    /// layers and folders), at the picture's size, from the layers'
    /// pictures (the open layer's brought up to date first).
    private func exportLayered(_ id: UUID, format: ExportFormat, from source: UIView) {
        guard format != .jpeg else { return }
        menuButton.isEnabled = false
        browser?.setBusy("Preparing export")
        let done: (Data?) -> Void = { [weak self, weak source] data in
            guard let self = self else { return }
            self.menuButton.isEnabled = true
            self.browser?.setBusy(nil)
            guard let data = data else { self.showExportFailure(); return }
            self.share(data, format: format, from: source ?? self.view)
        }
        refreshLayerPicture { [weak self] in
            guard let self = self, let s = self.library.stack(id) else { done(nil); return }
            let w = s.width, h = s.height
            self.library.readLayerPictures(s.layerIDs) { pictures in
                let shown = s.paintOrder.filter { $0.shown }.compactMap { l in
                    pictures[l.id].map { (image: $0, opacity: l.opacity) }
                }
                let composite = LayerPictures.flatten(shown, width: w, height: h)
                var data: Data?
                if format == .png {
                    data = LayerPictures.image(premultiplied: composite, width: w, height: h).flatMap { LayerPictures.png($0) }
                } else {
                    func rows(_ nodes: [LayerNode]) -> [PSDFile.OutRow] {
                        nodes.map { n in
                            PSDFile.OutRow(name: n.name, hidden: n.hidden, opacity: n.opacity, expanded: n.expanded,
                                           picture: n.isFolder ? nil : pictures[n.id],
                                           rows: n.isFolder ? rows(n.children) : nil)
                        }
                    }
                    data = PSDFile.write(width: w, height: h, rows: rows(s.rows), composite: composite)
                }
                DispatchQueue.main.async { done(data) }
            }
        }
    }

    /// Writes an export to a file and offers it to share.
    private func share(_ data: Data, format: ExportFormat, from source: UIView) {
        let stamp = Self.fileStamp.string(from: Date())
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Carnet \(stamp).\(format.fileExtension)")
        do {
            try data.write(to: url)
        } catch {
            showExportFailure()
            return
        }
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = source
        share.popoverPresentationController?.sourceRect = source.bounds
        present(share, animated: true)
    }

    private func showExportFailure() {
        let alert = UIAlertController(title: "Export failed", message: "The image could not be written.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()
}

extension CanvasViewController: UIPencilInteractionDelegate {
    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        pencilDoubleTapped()
    }

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        pencilDoubleTapped()
    }
}

/// Canvas settings, shown as a popover under the Canvas button: a tab per
/// kind of setting (background, scale), each with its own page of controls.
/// The controls belong to the canvas view controller; this only lays them
/// out. Add a tab by passing another (title, page).
extension CanvasViewController: UIDropInteractionDelegate {
    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        session.canLoadObjects(ofClass: UIImage.self)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: editsEnabled && canvasShowing && presentedViewController == nil ? .copy : .forbidden)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        let point = session.location(in: interaction.view ?? view)
        // Delivered on the main queue.
        _ = session.loadObjects(ofClass: UIImage.self) { [weak self] items in
            let images = items.compactMap { $0 as? UIImage }
            guard let self = self, let image = images.first else { return }
            if self.referenceOverlay.isShown {
                self.addReferences(images, at: point)
            } else {
                self.placeImage(image, at: point)
            }
        }
    }
}

extension CanvasViewController: UIGestureRecognizerDelegate {
    // A resting palm is not a finger held still: skip only contacts far
    // broader than a fingertip. (A fingertip pressed and held reports a
    // radius of 20 to 40 points; the first cut-off, 30, turned most of
    // them away, so the eyedropper never started.)
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // (Only scrolling, which comes with no touch.)
        if g === sidebarScroll { return false }
        if g === sidebarPan || g === toolPull || g === activeTrayPan || isColorPull(g) { return slidesSidebar(touch) }
        // The stamp's own touches (on it, or the Pencil) are the stamp's.
        if stampMode && stampOverlay.claims(touch) { return false }
        // So are a reference image's, once it is picked.
        if referenceOverlay.claims(touch) { return false }
        // A finger holding the ruler, or a point of the curve, picks no colour.
        if g is UILongPressGestureRecognizer && rulerOverlay.holdsFinger(touch) { return false }
        // A palm resting while the Pencil draws neither picks a colour nor
        // slides the page.
        guard g is UILongPressGestureRecognizer || g === panGesture || g === scratchPan else { return true }
        return touch.majorRadius - touch.majorRadiusTolerance < 55
    }

    private func isColorPull(_ g: UIGestureRecognizer) -> Bool { colorPulls.contains { $0 === g } }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        // A brush comes out of the sidebar to the right, a colour out of the
        // top bar downwards; any other way, the drag is something else.
        if let pan = g as? UIPanGestureRecognizer, g === toolPull || isColorPull(g) {
            guard canvasView?.isDrawing != true && scratchView?.isDrawing != true, reorderScope == nil, pulling == nil else { return false }
            let v = pan.velocity(in: view)
            if g === toolPull {
                let t = pan.translation(in: sidebarView), p = pan.location(in: sidebarView)
                return v.x > abs(v.y) * 1.2 && pullable(at: CGPoint(x: p.x - t.x, y: p.y - t.y)) != nil
            }
            return v.y > abs(v.x) && pullableColor(pan) != nil
        }
        if g === activeTrayPan { return canvasView?.isDrawing != true && scratchView?.isDrawing != true }
        if g === sidebarScroll { return canvasView?.isDrawing != true && scratchView?.isDrawing != true && pointsAtSidebar(g) }
        if g === panGesture {
            // One finger slides the page except with the move or cut tool,
            // where it drags or cuts (setMode asks for two there); two
            // fingers always slide it. Never while the Pencil draws or drags.
            guard canvasView?.isDrawing != true, renderer?.isMoving != true else { return false }
            return g.numberOfTouches >= 2 || (!moveMode && !cutMode)
        }
        if g === twistGesture { return canvasView?.isDrawing != true }
        // Nothing slides the sidebar while the Pencil draws.
        if g === scratchPan || g === sidebarPan { return canvasView?.isDrawing != true && scratchView?.isDrawing != true }
        guard g is UILongPressGestureRecognizer else { return true }
        // Not while the Pencil draws, nor in move mode (a finger drags there).
        return canvasView?.isDrawing != true && scratchView?.isDrawing != true && renderer?.isMoving != true
            && brushActive && !placing
    }

    // Two fingers turn and slide the page at once.
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === panGesture && other === twistGesture) || (g === twistGesture && other === panGesture)
    }
}

/// The eyedropper's ring around the finger: the colour under it on top,
/// the current colour below.
final class EyedropperLoupe: UIView {
    private let picked = CAShapeLayer()
    private let current = CAShapeLayer()
    private let rims = CAShapeLayer()

    init(diameter: CGFloat = 112) {
        super.init(frame: CGRect(x: 0, y: 0, width: diameter, height: diameter))
        isUserInteractionEnabled = false
        let ring: CGFloat = 18
        let centre = CGPoint(x: diameter / 2, y: diameter / 2)
        let radius = diameter / 2 - ring / 2 - 2
        // UIKit angles run clockwise from +x: pi to 2 pi is the top half.
        for (half, from, to) in [(picked, CGFloat.pi, 2 * CGFloat.pi), (current, CGFloat(0), CGFloat.pi)] {
            half.path = UIBezierPath(arcCenter: centre, radius: radius, startAngle: from, endAngle: to,
                                     clockwise: true).cgPath
            half.fillColor = nil
            half.lineWidth = ring
            layer.addSublayer(half)
        }
        let edges = UIBezierPath(arcCenter: centre, radius: radius + ring / 2, startAngle: 0,
                                 endAngle: 2 * .pi, clockwise: true)
        edges.append(UIBezierPath(arcCenter: centre, radius: radius - ring / 2, startAngle: 0,
                                  endAngle: 2 * .pi, clockwise: true))
        rims.path = edges.cgPath
        rims.fillColor = nil
        rims.strokeColor = UIColor.white.cgColor
        rims.lineWidth = 1.5
        layer.addSublayer(rims)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 4
        layer.shadowOffset = .zero
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(new: UIColor, old: UIColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picked.strokeColor = new.cgColor
        current.strokeColor = old.cgColor
        CATransaction.commit()
    }
}

/// Beside the eyedropper's loupe: the canvas around it, magnified (each
/// canvas pixel a little square), with the spot read marked in the middle.
final class EyedropperMagnifier: UIView {
    /// How much larger than the canvas shows it.
    static let zoom: CGFloat = 4
    private let picture = UIImageView()
    private let mark = CAShapeLayer()

    init(diameter: CGFloat = 112) {
        super.init(frame: CGRect(x: 0, y: 0, width: diameter, height: diameter))
        isUserInteractionEnabled = false
        picture.frame = bounds
        picture.layer.cornerRadius = diameter / 2
        picture.layer.masksToBounds = true
        picture.layer.magnificationFilter = .nearest
        picture.layer.borderColor = UIColor.white.cgColor
        picture.layer.borderWidth = 2
        picture.backgroundColor = UIColor(white: 0.17, alpha: 1)
        addSubview(picture)
        // A small ring, white over a dark edge, where the colour is read.
        let r: CGFloat = 6
        mark.path = UIBezierPath(ovalIn: CGRect(x: diameter / 2 - r, y: diameter / 2 - r, width: 2 * r, height: 2 * r)).cgPath
        mark.fillColor = nil
        mark.strokeColor = UIColor.white.cgColor
        mark.lineWidth = 1.5
        mark.shadowColor = UIColor.black.cgColor
        mark.shadowOpacity = 0.6
        mark.shadowRadius = 1
        mark.shadowOffset = .zero
        layer.addSublayer(mark)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 4
        layer.shadowOffset = .zero
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ image: CGImage) { picture.image = UIImage(cgImage: image) }
    func clear() { picture.image = nil }
}

/// Torn paper edges, as the tear tool tears a floating piece: the same
/// torn line, fringe of fibres and thinner split band (carnet::tearLeft
/// and the noise under it in CarnetCore.h, worked out here on the CPU for
/// a picture used once).
enum TornPaper {
    /// A mask for a sheet `width` x `height` pixels torn along its top,
    /// right and bottom edges, as by pulls of the tear tool `radius` pixels
    /// wide just outside it, so the torn line wanders about `inset` pixels
    /// in: white, its alpha what is left of the paper (premultiplied sRGB
    /// RGBA). The left edge is left whole, to be cut by the screen's edge
    /// (the top and bottom tears run on past it).
    static func mask(width w: Int, height h: Int, radius r: Float, inset: Float) -> CGImage? {
        guard w > 0, h > 0, r > 0 else { return nil }
        let W = Float(w), H = Float(h)
        let near = inset - r, far = W + r - inset, foot = H + r - inset
        let past = r * 4
        // Right, top and bottom.
        let pulls: [(SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3(far, -past, r), SIMD3(far, H + past, r)),
            (SIMD3(-past, near, r), SIMD3(W + past, near, r)),
            (SIMD3(-past, foot, r), SIMD3(W + past, foot, r)),
        ]
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let q = SIMD2<Float>(Float(x) + 0.5, Float(y) + 0.5)
                var left: Float = 1
                for (a, b) in pulls where left > 0 { left = min(left, Self.left(q, a, b)) }
                let v = UInt8((left * 255).rounded())
                let o = (y * w + x) * 4
                px[o] = v; px[o + 1] = v; px[o + 2] = v; px[o + 3] = v
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// carnet::tearLeft: how much of the paper is left at q after a pull
    /// from a to b (xy and the radius); 1 out of reach.
    static func left(_ q: SIMD2<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let pa = SIMD2<Float>(a.x, a.y)
        let ab = SIMD2<Float>(b.x - a.x, b.y - a.y)
        let l2 = (ab * ab).sum()
        let t = l2 > 1e-6 ? min(max(((q - pa) * ab).sum() / l2, 0), 1) : 0
        let off = q - (pa + ab * t)
        let d = (off * off).sum().squareRoot()
        let r = a.z + (b.z - a.z) * t
        let fringe = 3 + 0.4 * r
        if !(r > 0) || d > r * 1.9 + fringe + 4 { return 1 }
        let edge = r * (1 + 0.42 * fbm(q / 55, 11, 3)) + 0.22 * r * fbm(q / 9, 17, 3) + 1 * fbm(q / 2.2, 23, 2)
        let e = d - edge
        // Well inside the torn line and past the split band, or well out
        // past the fringe, it comes out whole or gone whatever the fibres.
        let band = r * 0.45 * max(fbm(q / 30, 53, 3) + 0.3, 0) + 1.2
        if e >= max(band, 2) { return 1 }
        if e < -(fringe + 1.5) { return 0 }
        let fibre = fibres(q)
        let reach = fringe * (0.15 + 0.85 * smoothstep(0.3, 0.75, noise(q / 6, 43)))
        let hairs = fibre * (1 - smoothstep(0, reach, max(-e, 0))) * 0.9
        let body = smoothstep(-0.4, 0.9, e + (fibre - 0.3) * 1.5)
        let split = 1 - smoothstep(0, band, e)
        let thin = 1 - split * 0.5 * (1 - fibre)
        return min(max(max(body * thin, hairs), 0), 1)
    }

    private static func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
        let t = min(max((x - e0) / (e1 - e0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    // carnet::hashU, hash2i, h01 and h2.
    private static func hashU(_ v: UInt32) -> UInt32 {
        var x = v
        x ^= x >> 16; x = x &* 0x7feb352d
        x ^= x >> 15; x = x &* 0x846ca68b
        x ^= x >> 16
        return x
    }

    private static func hash2i(_ x: Int32, _ y: Int32, _ seed: UInt32) -> UInt32 {
        hashU(UInt32(bitPattern: x) &* 0x8da6b343 &+ hashU(UInt32(bitPattern: y) &* 0xd8163841 &+ seed &* 0xcb1ab31f))
    }

    private static func h01(_ h: UInt32) -> Float { Float(h >> 8) * (1 / 16_777_216) }

    private static func h2(_ h: UInt32) -> SIMD2<Float> { SIMD2(h01(h), h01(hashU(h ^ 0x9e37_79b9))) }

    /// carnet::tearNoise: value noise, 0...1.
    private static func noise(_ p: SIMD2<Float>, _ seed: UInt32) -> Float {
        let i = p.rounded(.down)
        let f = p - i
        let ix = Int32(i.x), iy = Int32(i.y)
        let a = h01(hash2i(ix, iy, seed)), b = h01(hash2i(ix &+ 1, iy, seed))
        let c = h01(hash2i(ix, iy &+ 1, seed)), d = h01(hash2i(ix &+ 1, iy &+ 1, seed))
        let u = f * f * (3 - 2 * f)
        let top = a + (b - a) * u.x, bottom = c + (d - c) * u.x
        return top + (bottom - top) * u.y
    }

    /// carnet::tearFbm: value noise at a few sizes, -1...1.
    private static func fbm(_ start: SIMD2<Float>, _ seed: UInt32, _ octaves: Int) -> Float {
        var sum: Float = 0, amp: Float = 0.5, total: Float = 0
        var p = start
        for o in 0..<octaves {
            sum += amp * noise(p, seed &+ UInt32(o))
            total += amp
            amp *= 0.55
            p *= 2.03
        }
        return sum / total * 2 - 1
    }

    /// carnet::tearFibres: loose fibres, thin strands every way, 0...1.
    private static func fibres(_ p: SIMD2<Float>) -> Float {
        let cell: Float = 7
        let c = (p / cell).rounded(.down)
        var acc: Float = 0
        for dy: Int32 in -1...1 {
            for dx: Int32 in -1...1 {
                let cx = Int32(c.x) &+ dx, cy = Int32(c.y) &+ dy
                for k: UInt32 in 0..<3 {
                    let h = hash2i(cx, cy, 61 &+ k &* 7919)
                    let ctr = (SIMD2<Float>(Float(cx), Float(cy)) + h2(h)) * cell
                    let ang = h01(hashU(h &+ 1)) * 3.14159265
                    let dir = SIMD2<Float>(cos(ang), sin(ang))
                    let halfLen = cell * (0.3 + 0.5 * h01(hashU(h &+ 2)))
                    let width = 0.15 + 0.3 * h01(hashU(h &+ 3))
                    let rel = p - ctr
                    let t = min(max((rel * dir).sum(), -halfLen), halfLen)
                    let off = rel - dir * t
                    let d = (off * off).sum().squareRoot()
                    let taper = 1 - 0.6 * smoothstep(halfLen * 0.4, halfLen, abs(t))
                    acc = max(acc, (1 - smoothstep(width, width + 0.7, d)) * taper)
                }
            }
        }
        return acc
    }
}

/// The colour round the page (the Background tab), kept between launches.
enum CanvasBackground {
    /// A light grey.
    static let standard = SIMD3<Float>(0.8, 0.8, 0.78)
    private static let key = "BackgroundColor"

    /// sRGB 0...1.
    static var color: SIMD3<Float> {
        get {
            guard let v = UserDefaults.standard.array(forKey: key) as? [Double], v.count == 3 else { return standard }
            return SIMD3<Float>(Float(v[0]), Float(v[1]), Float(v[2]))
        }
        set { UserDefaults.standard.set([Double(newValue.x), Double(newValue.y), Double(newValue.z)], forKey: key) }
    }
}

// MARK: - Canvas settings: the paper

/// A paper kept from the canvas settings, for any drawing (PaperPresets.json).
struct PaperPreset: Codable, Equatable {
    var name: String
    var surface: SurfaceKind
}

enum PaperPresets {
    static func load() -> [PaperPreset] {
        guard let url = ToolPreset.settingsFile("PaperPresets.json"), let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([PaperPreset].self, from: data) else { return [] }
        return list
    }

    static func save(_ list: [PaperPreset]) {
        guard let url = ToolPreset.settingsFile("PaperPresets.json"),
              let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// The paper's colour as the canvas shows it (CarnetCore's
    /// customPaperWhite), sRGB.
    static func paperColor(_ s: SurfaceKind) -> UIColor {
        let p = s.asCustom
        let t = CGFloat(p.grain) / CGFloat(SurfaceKind.maxGrain)
        func mix(_ a: [CGFloat], _ b: [CGFloat], _ f: CGFloat) -> [CGFloat] { zip(a, b).map { $0 + ($1 - $0) * f } }
        var c = p.dark ? mix([0.145, 0.157, 0.173], [0.157, 0.157, 0.165], t)
                       : mix([0.976, 0.976, 0.966], [0.965, 0.950, 0.912], t)
        let k = CGFloat(p.tint) / CGFloat(SurfaceKind.maxTint)
        if k > 0 {
            let hue = hueColor(CGFloat(p.hue) / CGFloat(SurfaceKind.hues))
            if p.dark {
                c = mix(c, zip(c, hue).map { $0 * 0.55 + $1 * 0.20 }, k)
            } else {
                c = zip(c, hue).map { $0 * (1 - 0.42 * k * (1 - $1)) }
            }
        }
        return UIColor(red: c[0], green: c[1], blue: c[2], alpha: 1)
    }

    static func hueColor(_ h: CGFloat) -> [CGFloat] {
        let f: CGFloat = (h - floor(h)) * 6
        let r: CGFloat = abs(f - 3) - 1, g: CGFloat = 2 - abs(f - 2), b: CGFloat = 2 - abs(f - 4)
        return [r, g, b].map { min(max($0, 0), 1) }
    }

    /// A small picture of the paper: its colour, its grain as speckle and
    /// its pattern.
    static func swatch(_ s: SurfaceKind, size: CGSize) -> UIImage {
        let p = s.asCustom
        let format = UIGraphicsImageRendererFormat.default()
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let g = ctx.cgContext
            let rect = CGRect(origin: .zero, size: size)
            paperColor(p).setFill()
            g.fill(rect)
            // Grain: speckle, the same each time.
            var seed: UInt32 = 2_463_534_242
            func next() -> CGFloat {
                seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
                return CGFloat(seed % 10_000) / 10_000
            }
            let grain = CGFloat(p.grain) / CGFloat(SurfaceKind.maxGrain)
            if grain > 0 {
                let n = Int(size.width * size.height / 14)
                for _ in 0..<n {
                    let x = next() * size.width, y = next() * size.height, r = 0.6 + 1.6 * next() * grain
                    let shade: CGFloat = next() < 0.5 ? 0 : 1
                    UIColor(white: shade, alpha: 0.10 * grain).setFill()
                    g.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
                }
            }
            let rule = p.pattern == .dot
                ? (p.dark ? UIColor(red: 0.36, green: 0.38, blue: 0.41, alpha: 1)
                          : UIColor(red: 0.62, green: 0.65, blue: 0.70, alpha: 1))
                : (p.dark ? UIColor(red: 0.24, green: 0.33, blue: 0.42, alpha: 1)
                          : UIColor(red: 0.56, green: 0.74, blue: 0.88, alpha: 1))
            rule.withAlphaComponent(CGFloat(p.patternOpacity) / 100).set()
            g.setLineWidth(0.75)
            let pitch = 8 * CGFloat(p.spacingScale)
            switch p.pattern {
            case .none:
                break
            case .grid:
                var x = pitch / 2
                while x < size.width { g.move(to: CGPoint(x: x, y: 0)); g.addLine(to: CGPoint(x: x, y: size.height)); x += pitch }
                var y = pitch / 2
                while y < size.height { g.move(to: CGPoint(x: 0, y: y)); g.addLine(to: CGPoint(x: size.width, y: y)); y += pitch }
                g.strokePath()
            case .lines:
                var y = pitch * 0.9
                while y < size.height { g.move(to: CGPoint(x: 0, y: y)); g.addLine(to: CGPoint(x: size.width, y: y)); y += pitch * 1.1 }
                g.strokePath()
            case .dot:
                var y = pitch / 2
                while y < size.height {
                    var x = pitch / 2
                    while x < size.width { g.fillEllipse(in: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8)); x += pitch }
                    y += pitch
                }
            case .isometric:
                var x: CGFloat = 0
                while x < size.width { g.move(to: CGPoint(x: x, y: 0)); g.addLine(to: CGPoint(x: x, y: size.height)); x += pitch }
                // Rules at 30 degrees either way through the same crossings.
                let rise = tan(CGFloat.pi / 6)
                let step = pitch / cos(CGFloat.pi / 6)
                var c = -size.width * rise
                while c < size.height + size.width * rise {
                    g.move(to: CGPoint(x: 0, y: c)); g.addLine(to: CGPoint(x: size.width, y: c + size.width * rise))
                    g.move(to: CGPoint(x: 0, y: c)); g.addLine(to: CGPoint(x: size.width, y: c - size.width * rise))
                    c += step
                }
                g.strokePath()
            }
        }
    }
}

/// The paper's part of the canvas settings: a page each for its tint,
/// texture, pattern and appearance (light or dark), and the presets under
/// them, shared by every drawing. Sliders change the paper as they move.
final class PaperControls: NSObject {
    var onChange: ((SurfaceKind) -> Void)?
    /// Presents the presets' name prompts.
    weak var host: UIViewController?
    private(set) var surface = SurfaceKind.flat.asCustom

    /// Tint, Texture and Appearance, one under the other.
    let paperPage = UIStackView()
    let patternPage = UIStackView()
    let presetsView = UIStackView()
    /// Called when a page's height changes (the pattern's spacing shown
    /// or hidden).
    var onResize: (() -> Void)?

    private let hueSlider = UISlider()
    private let tintSlider = UISlider()
    private let tintSwatch = UIView()
    private let grainSlider = UISlider()
    private let patternControl = UISegmentedControl(items: ["None", "Grid", "Dot", "Lines", "Isometric"])
    private let spacingSlider = UISlider()
    private let spacingLabel = UILabel()
    private var spacingRow = UIView()
    private let opacitySlider = UISlider()
    private let opacityLabel = UILabel()
    private var opacityRow = UIView()
    private let toneControl = UISegmentedControl(items: ["Light", "Dark"])
    private let presetStack = UIStackView()
    private let presetEmpty = UILabel()
    private var presets = PaperPresets.load()

    var isEnabled = true {
        didSet {
            let controls: [UIControl] = [hueSlider, tintSlider, grainSlider, spacingSlider, opacitySlider,
                                         patternControl, toneControl]
            for c in controls { c.isEnabled = isEnabled }
            spacingSlider.isEnabled = isEnabled && surface.pattern != .none
            opacitySlider.isEnabled = isEnabled && surface.pattern != .none
            presetStack.isUserInteractionEnabled = isEnabled
        }
    }

    override init() {
        super.init()
        build()
        show(surface)
    }

    private static func caption(_ text: String, width: CGFloat? = nil) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .systemFont(ofSize: 13)
        l.textColor = .secondaryLabel
        l.setContentHuggingPriority(.required, for: .horizontal)
        if let w = width { l.widthAnchor.constraint(equalToConstant: w).isActive = true }
        return l
    }

    private static func row(_ views: [UIView]) -> UIStackView {
        let r = UIStackView(arrangedSubviews: views)
        r.axis = .horizontal
        r.spacing = 10
        r.alignment = .center
        return r
    }

    private func page(_ s: UIStackView, _ rows: [UIView]) {
        for r in rows { s.addArrangedSubview(r) }
        s.axis = .vertical
        s.spacing = 10
    }

    /// A section's name over its controls, inside a tab (smaller than the
    /// tabs, so the two layers read apart).
    private static func heading(_ text: String, accessory: UIView? = nil) -> UIView {
        let l = UILabel()
        l.text = text.uppercased()
        l.font = .systemFont(ofSize: 12, weight: .semibold)
        l.textColor = .secondaryLabel
        l.accessibilityTraits = .header
        guard let a = accessory else { return l }
        return row([l, UIView(), a])
    }

    private static func section(_ name: String, accessory: UIView? = nil, _ content: [UIView]) -> UIStackView {
        let s = UIStackView(arrangedSubviews: [heading(name, accessory: accessory)] + content)
        s.axis = .vertical
        s.spacing = 6
        return s
    }

    /// A slider with its name above it, for two side by side.
    private static func cell(_ name: String, _ slider: UISlider) -> UIStackView {
        let c = UIStackView(arrangedSubviews: [caption(name), slider])
        c.axis = .vertical
        c.alignment = .fill
        c.spacing = 2
        return c
    }

    private func build() {
        // Tint: a hue round the wheel and how strongly the paper takes it.
        hueSlider.minimumValue = 0
        hueSlider.maximumValue = Float(SurfaceKind.hues - 1)
        let rainbow = Self.rainbow(width: 240)
        hueSlider.setMinimumTrackImage(rainbow, for: .normal)
        hueSlider.setMaximumTrackImage(rainbow, for: .normal)
        tintSlider.minimumValue = 0
        tintSlider.maximumValue = Float(SurfaceKind.maxTint)
        tintSwatch.layer.cornerRadius = 9
        tintSwatch.layer.borderWidth = 1
        tintSwatch.layer.borderColor = UIColor.separator.cgColor
        tintSwatch.widthAnchor.constraint(equalToConstant: 18).isActive = true
        tintSwatch.heightAnchor.constraint(equalToConstant: 18).isActive = true
        let tintSliders = UIStackView(arrangedSubviews: [Self.cell("Hue", hueSlider), Self.cell("Strength", tintSlider)])
        tintSliders.distribution = .fillEqually
        tintSliders.spacing = 18

        // Texture: smooth bristol to cold-press watercolour.
        grainSlider.minimumValue = 0
        grainSlider.maximumValue = Float(SurfaceKind.maxGrain)

        // Paper: Tint, Texture and Appearance under one tab.
        page(paperPage, [
            Self.section("Tint", accessory: tintSwatch, [tintSliders]),
            Self.section("Texture", [Self.row([Self.caption("Smooth"), grainSlider, Self.caption("Cold press")])]),
            Self.section("Appearance", [toneControl]),
        ])
        paperPage.spacing = 16

        // Pattern, and its spacing (graph, dot, lines, isometric); no
        // spacing for None.
        spacingSlider.minimumValue = 0
        spacingSlider.maximumValue = Float(SurfaceKind.maxSpacing)
        spacingLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        spacingLabel.textAlignment = .right
        spacingLabel.widthAnchor.constraint(equalToConstant: 48).isActive = true
        spacingRow = Self.row([Self.caption("Spacing", width: 58), spacingSlider, spacingLabel])
        // How strongly the pattern is printed.
        opacitySlider.minimumValue = 0
        opacitySlider.maximumValue = 100
        opacityLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        opacityLabel.textAlignment = .right
        opacityLabel.widthAnchor.constraint(equalToConstant: 48).isActive = true
        opacityRow = Self.row([Self.caption("Opacity", width: 58), opacitySlider, opacityLabel])
        page(patternPage, [patternControl, spacingRow, opacityRow])
        patternPage.spacing = 14

        for s in [hueSlider, tintSlider, grainSlider, spacingSlider, opacitySlider] {
            s.addTarget(self, action: #selector(changed), for: .valueChanged)
        }
        patternControl.addTarget(self, action: #selector(changed), for: .valueChanged)
        toneControl.addTarget(self, action: #selector(changed), for: .valueChanged)

        // Presets: kept papers, for any drawing, with Save Paper beside them.
        var saveConfig = UIButton.Configuration.tinted()
        saveConfig.image = UIImage(systemName: "plus")
        saveConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        saveConfig.imagePadding = 5
        saveConfig.cornerStyle = .capsule
        var saveTitle = AttributedString("Save Paper")
        saveTitle.font = .systemFont(ofSize: 14, weight: .medium)
        saveConfig.attributedTitle = saveTitle
        let save = UIButton(configuration: saveConfig)
        save.addTarget(self, action: #selector(saveTapped), for: .touchUpInside)
        save.setContentHuggingPriority(.required, for: .horizontal)
        save.setContentCompressionResistancePriority(.required, for: .horizontal)
        presetStack.axis = .horizontal
        presetStack.spacing = 10
        presetStack.alignment = .top
        presetEmpty.text = "Save this paper to use it in any drawing."
        presetEmpty.font = .systemFont(ofSize: 13)
        presetEmpty.textColor = .secondaryLabel
        presetEmpty.numberOfLines = 2
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        presetStack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(presetStack)
        NSLayoutConstraint.activate([
            presetStack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            presetStack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            presetStack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            presetStack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            presetStack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 62),
        ])
        let rule = UIView()
        rule.backgroundColor = .separator
        rule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
        let presetRow = Self.row([presetEmpty, scroll, save])
        presetRow.spacing = 12
        presetsView.axis = .vertical
        presetsView.spacing = 12
        for v in [rule, presetRow] { presetsView.addArrangedSubview(v) }
        rebuildPresets()
    }

    private static func rainbow(width: CGFloat) -> UIImage {
        let size = CGSize(width: width, height: 6)
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            let n = 48
            for i in 0..<n {
                let c = PaperPresets.hueColor(CGFloat(i) / CGFloat(n))
                UIColor(red: c[0], green: c[1], blue: c[2], alpha: 1).setFill()
                ctx.fill(CGRect(x: width * CGFloat(i) / CGFloat(n), y: 0, width: width / CGFloat(n) + 1, height: 6))
            }
        }
        return image.resizableImage(withCapInsets: .zero, resizingMode: .stretch)
    }

    /// Sets the controls to `s` (as the settings see it), sending nothing.
    func show(_ s: SurfaceKind) {
        surface = s.asCustom
        hueSlider.value = Float(surface.hue)
        tintSlider.value = Float(surface.tint)
        grainSlider.value = Float(surface.grain)
        patternControl.selectedSegmentIndex = surface.pattern.rawValue
        spacingSlider.value = Float(surface.spacing)
        opacitySlider.value = Float(surface.patternOpacity)
        toneControl.selectedSegmentIndex = surface.dark ? 1 : 0
        refreshLabels()
    }

    private func refreshLabels() {
        tintSwatch.backgroundColor = PaperPresets.paperColor(surface)
        spacingLabel.text = String(format: "%.2g×", surface.spacingScale)
        opacityLabel.text = "\(surface.patternOpacity)%"
        spacingSlider.isEnabled = isEnabled && surface.pattern != .none
        opacitySlider.isEnabled = isEnabled && surface.pattern != .none
        let hide = surface.pattern == .none
        if spacingRow.isHidden != hide {
            spacingRow.isHidden = hide
            opacityRow.isHidden = hide
            onResize?()
        }
    }

    @objc private func changed() {
        let next = SurfaceKind(grain: Int(grainSlider.value.rounded()),
                               pattern: SurfaceKind.Pattern(rawValue: patternControl.selectedSegmentIndex) ?? .none,
                               spacing: Int(spacingSlider.value.rounded()),
                               hue: Int(hueSlider.value.rounded()), tint: Int(tintSlider.value.rounded()),
                               dark: toneControl.selectedSegmentIndex == 1,
                               patternOpacity: Int(opacitySlider.value.rounded()))
        guard next != surface else { return }
        surface = next
        refreshLabels()
        onChange?(next)
    }

    private func apply(_ preset: PaperPreset) {
        show(preset.surface)
        onChange?(surface)
    }

    private func rebuildPresets() {
        for v in presetStack.arrangedSubviews { v.removeFromSuperview() }
        presetEmpty.isHidden = !presets.isEmpty
        presetStack.superview?.isHidden = presets.isEmpty
        for (i, preset) in presets.enumerated() {
            let tile = UIButton(type: .custom)
            tile.accessibilityLabel = preset.name
            let image = UIImageView(image: PaperPresets.swatch(preset.surface, size: CGSize(width: 64, height: 40)))
            image.layer.cornerRadius = 6
            image.layer.borderWidth = 1
            image.layer.borderColor = UIColor.separator.cgColor
            image.clipsToBounds = true
            let name = UILabel()
            name.text = preset.name
            name.font = .systemFont(ofSize: 11)
            name.textColor = .secondaryLabel
            name.textAlignment = .center
            name.lineBreakMode = .byTruncatingTail
            for v in [image, name] {
                v.isUserInteractionEnabled = false
                v.translatesAutoresizingMaskIntoConstraints = false
                tile.addSubview(v)
            }
            NSLayoutConstraint.activate([
                tile.widthAnchor.constraint(equalToConstant: 64),
                tile.heightAnchor.constraint(equalToConstant: 60),
                image.topAnchor.constraint(equalTo: tile.topAnchor),
                image.leadingAnchor.constraint(equalTo: tile.leadingAnchor),
                image.trailingAnchor.constraint(equalTo: tile.trailingAnchor),
                image.heightAnchor.constraint(equalToConstant: 40),
                name.topAnchor.constraint(equalTo: image.bottomAnchor, constant: 3),
                name.leadingAnchor.constraint(equalTo: tile.leadingAnchor),
                name.trailingAnchor.constraint(equalTo: tile.trailingAnchor),
            ])
            tile.addAction(UIAction { [weak self] _ in self?.apply(preset) }, for: .touchUpInside)
            tile.addInteraction(UIContextMenuInteraction(delegate: self))
            tile.tag = i
            presetStack.addArrangedSubview(tile)
        }
    }

    @objc private func saveTapped() {
        let alert = UIAlertController(title: "Save Paper", message: "For any drawing, from the canvas settings.",
                                      preferredStyle: .alert)
        alert.addTextField { $0.text = "Paper \(self.presets.count + 1)"; $0.clearButtonMode = .whileEditing }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self, weak alert] _ in
            guard let self = self else { return }
            let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespaces) ?? ""
            self.presets.append(PaperPreset(name: name.isEmpty ? "Paper \(self.presets.count + 1)" : name,
                                            surface: self.surface))
            PaperPresets.save(self.presets)
            self.rebuildPresets()
        })
        host?.present(alert, animated: true)
    }

    private func rename(_ i: Int) {
        guard i < presets.count else { return }
        let alert = UIAlertController(title: "Rename Paper", message: nil, preferredStyle: .alert)
        alert.addTextField { $0.text = self.presets[i].name; $0.clearButtonMode = .whileEditing }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Rename", style: .default) { [weak self, weak alert] _ in
            guard let self = self, i < self.presets.count else { return }
            let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !name.isEmpty else { return }
            self.presets[i].name = name
            PaperPresets.save(self.presets)
            self.rebuildPresets()
        })
        host?.present(alert, animated: true)
    }
}

extension PaperControls: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let i = interaction.view?.tag, i < presets.count else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Update to This Paper", image: UIImage(systemName: "arrow.triangle.2.circlepath")) { _ in
                    guard let self = self, i < self.presets.count else { return }
                    self.presets[i].surface = self.surface
                    PaperPresets.save(self.presets)
                    self.rebuildPresets()
                },
                UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { _ in self?.rename(i) },
                UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    guard let self = self, i < self.presets.count else { return }
                    self.presets.remove(at: i)
                    PaperPresets.save(self.presets)
                    self.rebuildPresets()
                },
            ])
        }
    }
}

/// The canvas settings: a row of tabs (Paper, Pattern, Scale) with an
/// icon each, the selected one lit as the transform tray lights its tools;
/// the selected tab's page under them, its sections headed in small
/// capitals; and the paper presets under every tab. Dark and nearly opaque,
/// like the app's trays, so its blue controls stand out.
/// A notebook's canvas drawn to its shape, for the Scale tab: the open
/// spread with its fold, the whole canvas's size along its edges and one
/// page's size inside the left page, in pixels and, for a notebook made
/// to a print size, inches.
private final class CanvasDiagramView: UIView {
    var canvas = (width: 1, height: 1) { didSet { update() } }
    /// Dots per inch (nil: no print size, so pixels only).
    var dpi: Float? { didSet { update() } }
    /// The print size is shown in centimetres rather than inches.
    var centimetres = false { didSet { update() } }
    private var unit: String { centimetres ? "cm" : "in" }

    private static let height: CGFloat = 220

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
        isAccessibilityElement = true
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    private func inches(_ px: Int) -> String? {
        guard let d = dpi, d > 0 else { return nil }
        let v = Double(px) / Double(d) * (centimetres ? 2.54 : 1)
        let t = v == v.rounded() ? "\(Int(v))" : String(format: "%.2f", v)
            .replacingOccurrences(of: "\\.?0+$", with: "", options: .regularExpression)
        return t
    }

    private func size(_ w: Int, _ h: Int) -> (px: String, inch: String?) {
        let px = "\(w) × \(h) px"
        guard let iw = inches(w), let ih = inches(h) else { return (px, nil) }
        return (px, "\(iw) × \(ih) \(unit)")
    }

    private func length(_ px: Int) -> String {
        inches(px).map { "\(px) px · \($0) \(unit)" } ?? "\(px) px"
    }

    private func update() {
        let c = size(canvas.width, canvas.height)
        let p = size(canvas.width / 2, canvas.height)
        accessibilityLabel = "Canvas \(c.px)\(c.inch.map { ", \($0)" } ?? ""). Page \(p.px)\(p.inch.map { ", \($0)" } ?? "")"
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let small = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let dim: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: UIColor.secondaryLabel]
        // Room for the width above and the height on the left.
        let area = bounds.inset(by: UIEdgeInsets(top: 26, left: 30, bottom: 6, right: 30))
        let aspect = CGFloat(canvas.width) / CGFloat(max(1, canvas.height))
        var w = area.width, h = w / aspect
        if h > area.height { h = area.height; w = h * aspect }
        let spread = CGRect(x: area.midX - w / 2, y: area.minY, width: w, height: h).integral

        // The paper and its fold.
        UIColor.white.withAlphaComponent(0.08).setFill()
        UIBezierPath(rect: spread).fill()
        let left = CGRect(x: spread.minX, y: spread.minY, width: spread.width / 2, height: spread.height)
        tintColor.withAlphaComponent(0.18).setFill()
        UIBezierPath(rect: left).fill()
        UIColor.secondaryLabel.setStroke()
        let edge = UIBezierPath(rect: spread.insetBy(dx: 0.5, dy: 0.5))
        edge.lineWidth = 1
        edge.stroke()
        let fold = UIBezierPath()
        fold.move(to: CGPoint(x: spread.midX, y: spread.minY))
        fold.addLine(to: CGPoint(x: spread.midX, y: spread.maxY))
        fold.setLineDash([4, 3], count: 2, phase: 0)
        fold.lineWidth = 1
        fold.stroke()

        // The canvas's width above it, its height up its left side.
        func dimension(from a: CGPoint, to b: CGPoint) {
            let line = UIBezierPath()
            line.move(to: a)
            line.addLine(to: b)
            line.lineWidth = 1
            UIColor.tertiaryLabel.setStroke()
            line.stroke()
        }
        let top = spread.minY - 8
        dimension(from: CGPoint(x: spread.minX, y: top), to: CGPoint(x: spread.maxX, y: top))
        for x in [spread.minX, spread.maxX] {
            dimension(from: CGPoint(x: x, y: top - 4), to: CGPoint(x: x, y: top + 4))
        }
        let wText = length(canvas.width) as NSString
        let wSize = wText.size(withAttributes: dim)
        let wRect = CGRect(x: spread.midX - wSize.width / 2 - 6, y: top - wSize.height / 2,
                           width: wSize.width + 12, height: wSize.height)
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fill(wRect)
        ctx.restoreGState()
        wText.draw(at: CGPoint(x: wRect.minX + 6, y: wRect.minY), withAttributes: dim)

        let side = spread.minX - 8
        dimension(from: CGPoint(x: side, y: spread.minY), to: CGPoint(x: side, y: spread.maxY))
        for y in [spread.minY, spread.maxY] {
            dimension(from: CGPoint(x: side - 4, y: y), to: CGPoint(x: side + 4, y: y))
        }
        let hText = length(canvas.height) as NSString
        let hSize = hText.size(withAttributes: dim)
        ctx.saveGState()
        ctx.translateBy(x: side, y: spread.midY)
        ctx.rotate(by: -.pi / 2)
        let hRect = CGRect(x: -hSize.width / 2 - 6, y: -hSize.height / 2, width: hSize.width + 12, height: hSize.height)
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fill(hRect)
        ctx.restoreGState()
        hText.draw(at: CGPoint(x: hRect.minX + 6, y: hRect.minY), withAttributes: dim)
        ctx.restoreGState()

        // One page's size, in the left page.
        let page = size(canvas.width / 2, canvas.height)
        let body: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: UIColor.label]
        let head: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 13, weight: .semibold),
                                                   .foregroundColor: UIColor.label]
        var lines: [(String, [NSAttributedString.Key: Any])] = [("Page", head), (page.px, body)]
        if let inch = page.inch { lines.append((inch, body)) }
        let sizes = lines.map { ($0.0 as NSString).size(withAttributes: $0.1) }
        var y = left.midY - sizes.reduce(0) { $0 + $1.height + 2 } / 2
        for (l, s) in zip(lines, sizes) {
            (l.0 as NSString).draw(at: CGPoint(x: left.midX - s.width / 2, y: y), withAttributes: l.1)
            y += s.height + 2
        }
    }
}

private final class CanvasSettingsViewController: UIViewController {

    struct Tab {
        let title: String
        let symbol: String
        let page: UIView
        /// The footer (the paper presets) shows under this tab.
        var showsFooter = true
    }

    private let tabs: [Tab]
    private let footer: UIView?
    private var tabButtons: [UIButton] = []
    private var selected = 0
    private let stack = UIStackView()
    private static let width: CGFloat = 520

    init(tabs: [Tab], footer: UIView? = nil) {
        self.tabs = tabs
        self.footer = footer
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .popover
        overrideUserInterfaceStyle = .dark
        popoverPresentationController?.backgroundColor = BarView.fill
        preferredContentSize = CGSize(width: Self.width, height: 300)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func tabButton(_ tab: Tab, index: Int) -> UIButton {
        var c = UIButton.Configuration.plain()
        c.image = UIImage(systemName: tab.symbol)
        c.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        c.imagePadding = 6
        var title = AttributedString(tab.title)
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        c.attributedTitle = title
        // One line: a configuration's title wraps unless told not to.
        c.titleLineBreakMode = .byTruncatingTail
        c.cornerStyle = .capsule
        c.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 14)
        let b = UIButton(configuration: c)
        // As wide as its title: the row's spacer gives way, not the tab.
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.addAction(UIAction { [weak self] _ in self?.select(index) }, for: .touchUpInside)
        return b
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = BarView.fill
        tabButtons = tabs.enumerated().map { tabButton($0.element, index: $0.offset) }
        let spacer = UIView()
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let tabRow = UIStackView(arrangedSubviews: tabButtons + [spacer])
        tabRow.spacing = 6
        tabRow.alignment = .center
        // Under the tabs, a rule: the tabs above it, the chosen tab's
        // sections below.
        let rule = UIView()
        rule.backgroundColor = .separator
        rule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
        let holder = UIView()
        for tab in tabs {
            tab.page.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(tab.page)
            NSLayoutConstraint.activate([
                tab.page.topAnchor.constraint(equalTo: holder.topAnchor),
                tab.page.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
                tab.page.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            ])
        }
        pageBottoms = tabs.map { $0.page.bottomAnchor.constraint(equalTo: holder.bottomAnchor) }
        for v in [tabRow, rule, holder] + (footer.map { [$0] } ?? []) { stack.addArrangedSubview(v) }
        stack.axis = .vertical
        stack.spacing = 14
        stack.setCustomSpacing(10, after: tabRow)
        stack.setCustomSpacing(18, after: holder)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: g.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -16),
        ])
        select(selected)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        fitContent()
    }

    /// Each page's bottom held to the holder's while it shows, so the
    /// holder is as tall as the page showing.
    private var pageBottoms: [NSLayoutConstraint] = []

    private func select(_ i: Int) {
        selected = i
        for (k, tab) in tabs.enumerated() {
            tab.page.isHidden = k != i
            if k < pageBottoms.count { pageBottoms[k].isActive = k == i }
        }
        footer?.isHidden = !(tabs.indices.contains(i) && tabs[i].showsFooter)
        for (k, b) in tabButtons.enumerated() {
            let lit = k == i
            b.configuration?.baseForegroundColor = lit ? .white : .tintColor
            b.configuration?.background.backgroundColor = lit ? .tintColor : .clear
            if lit { b.accessibilityTraits.insert(.selected) } else { b.accessibilityTraits.remove(.selected) }
        }
        fitContent()
    }

    /// The popover as tall as the tab showing.
    func fitContent() {
        guard isViewLoaded else { return }
        let width = Self.width - 32
        let size = stack.systemLayoutSizeFitting(CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                                                 withHorizontalFittingPriority: .required,
                                                 verticalFittingPriority: .fittingSizeLevel)
        let want = CGSize(width: Self.width, height: ceil(size.height) + 12 + 16)
        if abs(want.height - preferredContentSize.height) > 0.5 { preferredContentSize = want }
    }
}

/// A sidebar button (Move, Cut, a tool), rounded by a mask on its layer
/// so nothing the button styles itself with can square it off; with
/// `squareBottom` only its top corners are round (it meets the tray).
final class SidebarButton: UIButton {
    var corner: CGFloat = 10 { didSet { setNeedsLayout() } }
    var squareBottom = false { didSet { if squareBottom != oldValue { setNeedsLayout() } } }
    private let shape = CAShapeLayer()

    override func layoutSubviews() {
        super.layoutSubviews()
        let corners: UIRectCorner = squareBottom ? [.topLeft, .topRight] : .allCorners
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds
        shape.path = UIBezierPath(roundedRect: bounds, byRoundingCorners: corners,
                                  cornerRadii: CGSize(width: corner, height: corner)).cgPath
        CATransaction.commit()
        if layer.mask !== shape { layer.mask = shape }
    }
}

/// A view that takes no touches itself, only its subviews do (the space
/// the sidebar slides in, over the canvas).
/// A view that says when it has laid out its subviews.
final class LayoutReportingView: UIView {
    var onLayout: (() -> Void)?
    /// Touches that land on the view itself (not on one of its subviews)
    /// go through to what lies under it.
    var passesTouches = false
    /// But one this near a subview, to its left or right, is that one's:
    /// between two small chips, the nearer takes it.
    var nearest: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        guard passesTouches, hit === self else { return hit }
        func gap(_ v: UIView) -> CGFloat { max(v.frame.minX - point.x, point.x - v.frame.maxX, 0) }
        return subviews.filter { gap($0) <= nearest && nearest > 0 }.min { gap($0) < gap($1) }
    }
}

final class PassThroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// A group of the top bar's or sidebar's controls, with no tray of its
/// own: the controls sit on the gutter around the canvas, in their dark
/// appearance. Subviews go in `contentView` (itself). `fill` is the
/// colour of the trays that remain (the selected tool's settings, the
/// colour wheel).
final class BarView: UIView {
    static let fill = UIColor(white: 0.25, alpha: 0.97)

    var contentView: UIView { self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        overrideUserInterfaceStyle = .dark
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

extension CanvasViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        importPhotoshop(at: url)
    }
}

/// The progress under a notebook page's thumbnail while it opens.
final class ThumbProgressView: UIView {
    var progress: CGFloat = 0 { didSet { setNeedsLayout() } }
    private let fill = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 1, alpha: 0.2)
        layer.cornerRadius = 1.5
        clipsToBounds = true
        fill.backgroundColor = .white
        addSubview(fill)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        fill.frame = CGRect(x: 0, y: 0, width: bounds.width * min(max(progress, 0), 1), height: bounds.height)
    }
}

/// A card over everything while a Photoshop file comes in: its name, the
/// step it is at and one bar for the whole import (copying the file in,
/// reading it, making its layers, opening it). The bar never goes back.
/// It takes the touches under it meanwhile.
final class ImportProgressView: UIView {
    enum Step {
        case copying, waiting, reading, layers, opening

        /// The part of the bar the step fills.
        var range: ClosedRange<Double> {
            switch self {
            case .copying: return 0...0.1
            case .waiting: return 0.1...0.1
            case .reading: return 0.1...0.4
            case .layers: return 0.4...0.9
            case .opening: return 0.9...1
            }
        }

        var title: String {
            switch self {
            case .copying: return "Copying the file"
            case .waiting: return "Waiting to import"
            case .reading: return "Reading its layers"
            case .layers: return "Making the layers"
            case .opening: return "Opening"
            }
        }
    }

    private(set) var step: Step = .copying
    /// The file's name, as shown.
    let name: String
    private let card = UIView()
    private let nameLabel = UILabel()
    private let stepLabel = UILabel()
    private let percentLabel = UILabel()
    private let bar = UIProgressView(progressViewStyle: .default)
    private var shown: Double = 0

    init(name: String) {
        self.name = name
        super.init(frame: .zero)
        backgroundColor = UIColor(white: 0, alpha: 0.45)
        card.backgroundColor = UIColor(white: 0.13, alpha: 0.96)
        card.layer.cornerRadius = 14
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        nameLabel.text = "Importing “\(name)”"
        nameLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        nameLabel.textColor = .white
        nameLabel.lineBreakMode = .byTruncatingMiddle
        stepLabel.font = .systemFont(ofSize: 15)
        stepLabel.textColor = UIColor(white: 0.75, alpha: 1)
        percentLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        percentLabel.textColor = UIColor(white: 0.75, alpha: 1)
        percentLabel.textAlignment = .right
        bar.progressTintColor = .white
        bar.trackTintColor = UIColor(white: 1, alpha: 0.2)
        let line = UIStackView(arrangedSubviews: [stepLabel, percentLabel])
        line.spacing = 12
        let stack = UIStackView(arrangedSubviews: [nameLabel, line, bar])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: centerYAnchor),
            card.widthAnchor.constraint(equalToConstant: 360),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .updatesFrequently
        show(.copying, 0)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// At `step`, `share` (0...1) of the way through it.
    func show(_ step: Step, _ share: Double) {
        self.step = step
        let r = step.range
        shown = max(shown, r.lowerBound + (r.upperBound - r.lowerBound) * min(max(share, 0), 1))
        stepLabel.text = step.title
        percentLabel.text = String(format: "%.0f%%", shown * 100)
        bar.setProgress(Float(shown), animated: false)
        accessibilityLabel = "\(nameLabel.text ?? ""), \(step.title)"
        accessibilityValue = percentLabel.text
    }
}
