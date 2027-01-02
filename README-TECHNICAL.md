# Carnet: technical guide

For anyone, human or agent, changing the code. It covers how the parts fit together, the rules that aren't visible from a single file, and how to check your work. The source files are heavily commented and are the authority on detail: read the header comment of a file before editing it.

- User-facing overview and install steps: [README.md](README.md)
- Imported Procreate brushes: [docs/imported-brushes.md](docs/imported-brushes.md)
- Original design plan for pencil and ink (historical): [docs/pencil-and-ink-plan.md](docs/pencil-and-ink-plan.md)
- The previous 22,000-word version of this document, with a description of every control and a table of measurements: `git show 0274af4:README.md`

## Contents

1. [Quick start](#quick-start)
2. [Vocabulary](#vocabulary)
3. [Code map](#code-map)
4. [From Pencil to pixels](#from-pencil-to-pixels)
5. [Canvas layers](#canvas-layers)
6. [Rules to keep](#rules-to-keep)
7. [How each medium works](#how-each-medium-works)
8. [Documents and storage](#documents-and-storage)
9. [App features and where they live](#app-features-and-where-they-live)
10. [Recipes for common changes](#recipes-for-common-changes)
11. [Build and test](#build-and-test)
12. [Where to tune](#where-to-tune)
13. [Known limits](#known-limits)

## Quick start

Carnet is a UIKit app (with a thin SwiftUI shell) around a Metal compute engine. There are no package dependencies; the app links only system frameworks and zlib.

| You changed | Run at least |
|---|---|
| Shaders (`Carnet/Shaders`) | `make -C harness check`, the matching harness test, then `harness/metal_check/check.sh` on a Mac |
| Engine Swift (`Carnet/Engine`) | `stroke_test`, `style_test` or `signature_test`, then `harness/metal_check/check.sh` on a Mac |
| App Swift (`Carnet/App`) | `xcodebuild` on a Mac, or `harness/swiftstubs/typecheck.sh` on Linux |
| Anything recorded or saved | `style_test`, and open a drawing saved by the previous build |

Commands are in [Build and test](#build-and-test). No test covers the UI or how the Pencil feels: say so when you hand over a change that needs trying on an iPad.

## Vocabulary

| Term | Meaning |
|---|---|
| **Reference pixel** | 1/264 inch, the iPad Pro's screen density. Documents, brush sizes and physics are defined in these. |
| **Canvas pixel** | A texel of the canvas. `scale` canvas pixels per reference pixel of stroke geometry; `density` canvas pixels per reference pixel of paper. |
| **Dab** | One brush contact along a stroke (`Dab` in Swift, `CarnetDab` on the GPU). |
| **Tile / block** | 16 px square, the unit of simulation and compositing / 64 px square, the unit of undo and saved canvases. |
| **Desk** | The home screen of drawings (`DocumentBrowser.swift`). |
| **Scrap / notebook** | A single drawing of any size / a list of pages of one size. Every page is an ordinary drawing. |
| **Layered scrap** | A scrap made from a PSD, the only kind of drawing with layers. |
| **Scratch paper** | The torn sheet in the sidebar for trying colours: a second canvas with its own `Renderer`. |
| **Piece** | Marks lifted with the scissors, or a pasted image, floating over the canvas until placed. |
| **Guide** | Two different things: the ruler and stencils (`Guides.swift`), and a piece held over the canvas as a tracing guide (`Renderer.makeGuide`). |
| **Active brushes** | The tray of brushes in hand. Unlike a preset, an active brush follows changes to its settings. |
| **Inverted** | A brush turned into an eraser by a double tap on the Pencil. |

## Code map

### Shaders: `Carnet/Shaders`

| File | Role |
|---|---|
| `CarnetTypes.h` | Structs, constants, texture and buffer slots shared by Swift, Metal and the C++ harness. Also the per-paper physics (`CarnetDefaultSurface`). |
| `CarnetCore.h` | All the physics and colour, as pure functions. Most tuning happens here. |
| `CarnetCompat.h` | Lets `CarnetCore.h` compile as both Metal and C++. Its header lists the language rules. |
| `Kernels.metal` | GPU entry points (`k_*`). They gather texels, call `CarnetCore.h` and write results. `f_display` draws the canvas on screen. |

### Engine: `Carnet/Engine`

| File | Role |
|---|---|
| `Renderer.swift` | Owns the textures, the edit queue, the frame loop, undo, redraw, pieces, view transform and export. |
| `StrokeEngine.swift` | Pencil samples to evenly spaced dabs: smoothing, pressure, load, tapers. Pure Swift. |
| `StrokeDocument.swift` | The recorded drawing, its events, cropping, and the file format. Pure Swift. |
| `CanvasTiles.swift` | Tile sets, each dab's reach (`contact`), and `InkScheduler`, which decides what ink to simulate. |
| `CanvasSnapshot.swift` | The saved canvas that lets a drawing open without a redraw. |
| `BrushTip.swift`, `BrushCodec.c` | Imported brush settings; the `.brush` archive reader. |
| `PSDCodec.c` | PSD/PSB reader and writer. |
| `Signatures.swift`, `SignaturePDF.swift`, `PDFFile.swift`, `PaperLift.swift` | Laying a notebook out as folded signatures and writing the PDF. |
| `ImageExport.swift`, `FrameMetrics.swift` | JPEG/PNG encoding; the `CARNET_PROFILE` trace. |

### App: `Carnet/App`

`CanvasViewController.swift` (about 7,800 lines) is the hub: it builds the bars and sidebar, owns tool state, and handles autosave, opening and import. Find your way with its `// MARK:` sections. The other files are listed under [App features](#app-features-and-where-they-live).

### Everything else

| Path | Role |
|---|---|
| `harness/` | CPU mirror of the kernels, tests, preview renders, Metal checks |
| `art/` | Source sheets for the tool and notebook pictures, and the scripts that cut them into `Assets.xcassets` |
| `docs/harness/` | Reference renders, composed by `harness/make_docs.py` |
| `tools/check_pbxproj.py` | Checks the Xcode project's structure |

## From Pencil to pixels

1. `CanvasView` receives touches and reads coalesced samples at 240 Hz. It holds back the first few (up to about 40 ms) until the Pencil reports a measured force.
2. `Renderer.strokeBegan/Moved/Ended` freezes the tool into a `ToolState`, records the samples in the `StrokeDocument` (reference pixels, document seconds) and passes them to `StrokeEngine`.
3. `StrokeEngine` emits dabs. These join the renderer's `edits` queue as `.stroke` segments, in order with every other command (undo, dry, paper change, load, export).
4. On each display refresh `Renderer.frame` runs, on the main thread:
   - takes one of two GPU slots, or skips the refresh if both are busy
   - reads back which ink tiles are still wet or flowing (`InkScheduler.collect`)
   - encodes the queued edits in order, saving undo blocks before anything writes to them
   - steps the scheduled ink tiles (`encodeInk`)
   - composites only the tiles that changed into `display`, then draws that to the screen

`encodeSegment` is where the tools diverge:

| Tool | Path |
|---|---|
| Pencil | `k_pencil` |
| Ink | `k_inkDeposit`; once the stroke reaches earlier ink, paint or soluble pencil, also the brush exchange (`k_oilBrush` + `k_oilCanvas` in an ink mode) |
| Oil | the brush exchange, one dab at a time |
| Sponge | `k_spongeSoak`, then `k_spongeHeld` + `k_spongeCanvas` per dab |
| Marker / imported / inverted | `k_marker` / `k_tip` / `k_invert` |

**Ink scheduling.** Fast tiles (painted in the last 0.45 s, or flowing) step at 60 Hz and recomposite at 30 Hz. Settled wet tiles step at 10 Hz. Damp tiles only update fibre moisture. Tiles outside a pass act as walls for that pass. A late frame takes one longer, capped step; it never runs catch-up steps.

**Redraw.** Resize, Crop, and opening a drawing with no usable saved canvas replay the recorded events through the same `frame` path on a simulated clock (`startReplay`, `advanceReplay`). The result is close to the original but not bit for bit.

## Canvas layers

Slots and channels are defined in `CarnetTypes.h`. Layers are RGBA16F at canvas size unless noted.

| Texture | Holds |
|---|---|
| `paper` | Relief, absorbency, shading and printed rule of the current paper |
| `base` | Dry colour as it looks on white paper; alpha = how much paper shows through |
| `surf` | Pencil amount, burnish, dried paint height, paint relief − 1 |
| `oil` | Wet paint colour; alpha = volume |
| `ink` | Suspended pigment; alpha = water depth |
| `stain` | Ink in the paper as optical density; alpha = the opaque body of light inks |
| `lead` | Pencil colour as optical density; alpha = liftable share of a drying ink edge |
| `soluble` (R16F) | Share of the pencil that water can dissolve. **Below zero** it means something else: ink just settled here that a sponge can still lift |
| `cWater`, `cPaper`, `cField` (¼ size) | Coarse ink grid: mean water and paper, flow velocity, fibre moisture, stir |
| brush and sponge textures (128 × 128) | What the oil brush, ink brush or sponge is carrying |

There is no per-pixel layer stack. When paint goes over ink or pencil, those are folded into `base` at that moment, so stacking follows the order you worked in. The paper is applied only when compositing, which is why it can change under finished work.

A canvas costs 74 bytes per pixel (`Renderer.canvasBytes`): about 0.4 GB at 1× on a 12.9" iPad, 1.7 GB at 2× and 3.7 GB at 3×. `canvasFits` disables sizes that won't fit.

## Rules to keep

**Physics lives in `CarnetCore.h`, once.** Kernels stay thin, and `harness/engine.cpp` calls the same functions. If you put maths in `Kernels.metal`, the tests can't see it. A changed kernel nearly always needs the same change in `engine.cpp`.

**Follow the shared-language rules.** In `CarnetCore.h`: no lambdas, recursion, pointers or vector comparisons; build vectors with `f2/f3/f4`; suffix floats with `f`. `CarnetTypes.h` stays plain C, with only `simd_*` vectors. `make check` catches most violations.

**Don't make or lose material.** Ink and paint move by equal and opposite exchanges, and both sides of a brush or sponge trade are computed from the same old state. `media_test` checks this. Writes to 16-bit textures use dithered rounding so slow processes don't drift.

**Scale with resolution.** Lengths scale with `resScale`, speeds with *s*, and diffusive exchanges with *s*². Never hard-code a canvas pixel distance. A crop raises `scale` but keeps `density`, so strokes grow while the paper grain doesn't.

**Change the drawing only through recorded events.** Anything that alters marks must be a `DocumentEvent` as well as an `Edit`, or it disappears on the next redraw, resize or crop.

**Keep undo one to one.** Every undoable document event opens exactly one renderer undo level, even when it changed nothing (a tap that laid no dab, or Dry with nothing wet). Break this and Undo removes the wrong stroke from the record.

**Save blocks before writing.** Any new kernel that writes to the canvas must mark its blocks and call `saveBlocks` first. It must also mark touched tiles `dirty`, and add their blocks to `contentBlocks` so moves and snapshots include them.

**Keep reach in step.** `CanvasTiles.contact` must cover everything a dab can touch. Too small and marks are clipped along tile edges. It pairs with the reach and spacing in `StrokeEngine` and the footprint in `CarnetCore.h`.

**New saved fields must be optional.** Settings are read with `try?`. A new non-optional field in `ToolPreset`, `ToolSettings`, `ActiveBrush` and the like makes the whole file fail to decode, which silently discards the user's presets.

**Keep the engine free of UIKit.** `metal_check` compiles all of `Carnet/Engine` for macOS; `Renderer.swift` guards its few UIKit uses. `StrokeEngine`, `StrokeDocument`, `CanvasTiles` and `BrushTip` must also build on Linux, so no Metal there.

**Never commit Procreate's images.** They belong to Procreate's maker. Pass a path outside the repository when a harness command needs them.

## How each medium works

Function names are in `CarnetCore.h` unless noted.

**Ink.** Each dab stamps water and pigment at full resolution straight away, so marks appear on the refresh they are drawn. A coarse grid then works out a smooth flow velocity (`inkCoarseFace`), and the full-resolution pass carries water and pigment along it (`inkFaceFlux`). The wet front only advances where the head beats surface tension, which keeps edges crisp. `inkLocal` handles soaking in, settling and evaporation. Paper openness (`inkFibre`) makes fronts branch, and eddies (`inkSwirlCorner`) stir ink that meets standing water. Inks mix by adding optical density, like dyes; light inks also carry an opaque body so they show on dark paper. Load above 50% never runs dry (`StrokeEngine.inkNeverDries`).

**Dry time.** One multiplier scales every drying rate (`CarnetSurfaceDrying`). The advance of the wet front slows much more steeply than the rest, otherwise slow washes spread across the page. `Renderer.dryingSeconds` maps seconds to the multiplier from harness measurements, and `redrawDryingFactor` corrects for canvas density and crops. `harness/run.cpp` has a copy of the latter: keep them in step.

**Oil and acrylic.** The brush is a 128 × 128 buffer that trades paint with the canvas at every dab (`k_oilBrush`, `k_oilCanvas`). Colours mix with a spectral Kubelka–Munk model, so blue and yellow make green. Paint stays wet until the user presses Dry. Each stroke re-forms the bristles from a new seed.

**Ink and paint together.** Paint picks up wet ink and carries it. An ink brush ploughs wet paint (`inkPaintFlux`) in finer steps than its own dabs (`StrokeEngine.paintSteps`), and paint levels while ink stands on it (`k_paintSettle`). In wet paint, ink mixes as pigment (`inkMixPaint`); over dried paint it is a film (`inkOnCoat`). Paint relief must travel with the paint, or a thin line shows at its old edge.

**Pencil.** `pencilDabGraded` handles the grades; hardness runs from 0 (8B) to 1 (6H). Strokes recorded before grades have no hardness and use the older `pencilDab`. Soluble lead dissolves into the ink layer where water stands on it (`pencilDissolve`).

**Marker.** Laid dry into `stain` (`markerCover`, `markerStain`). Overlaps keep the denser value per channel, so a second pass of the same marker adds nothing.

**Sponge.** It holds ink, paint and graphite between strokes until rinsed. `spongeWork` computes both halves of every trade. It lifts wet ink and ink that has only just settled, smears wet paint, smudges pencil according to grade, and leaves marker and dried ink alone. Undo restores what it held, unless it has been rinsed since.

**Inverted brushes.** `invertKeep` turns the brush's own footprint into the share of marks to leave, and `invertTake` thins every layer by it. Older drawings also contain the previous erasers (`erase` without `invert`): `pencilErase`, the erase branch of `k_inkDeposit` and `k_solvent` exist only to redraw them. (`inkEraseKeep` is shared: the inverted ink brush uses it too.)

**Imported brushes.** `tipDab` and `tipShown` follow Procreate's own shaders. The build-up of the current stroke is kept in `TEX_TIP_AMOUNT`, tagged with a stroke serial. See [docs/imported-brushes.md](docs/imported-brushes.md).

**Stamps.** `stampPrint` presses a drawn face into `stain`, with a new seed for each print.

## Documents and storage

### The stroke record is the drawing

`StrokeDocument` is an ordered list of events: `stroke`, `dry`, `surface`, `dryTime`, `move`, `image`, `lift` and `stamp`. The canvas is one rendering of it. The saved canvas (`CanvasSnapshot`) is only a cache: it is used when its version matches the strokes and it fits in memory, and otherwise the drawing is replayed.

### File versions

The current version is **19** (`fileVersion` in `StrokeDocument.swift`). `encoded()` writes the **lowest** version that can hold the drawing, so older builds can still open drawings that don't use newer features.

| Version | Added |
|---|---|
| 5 | Baseline now written: moves, old erasers, images, scissors |
| 6–7 | Torn pieces, then a scale per tear |
| 8–10 | Recoloured and repeated pieces; wet paint kept wet, overlapping copies; reshaped grids |
| 11 | Faded paper patterns |
| 12 | Pencil grades (tool flag 4) |
| 13 | Stamps |
| 14–15 | Copies varied at random (15 is written in place of 14) |
| 16 | Marker (flag 8: chisel) |
| 17 | Inverted brushes (flag 16) |
| 18 | Imported brushes |
| 19 | Sponge strokes that start with what the sponge held (flag 32) |

The file's magic number still reads `SPLT`, because the app was called Splat until December 2026. Leave it alone.

### On disk

Everything is in the app's Application Support folder.

| Path | Contents |
|---|---|
| `Drawings/<id>.carnet` | Strokes (`.splat` files are renamed on launch) |
| `Drawings/<id>.json`, `.jpg`, `.canvas` | Listing details, thumbnail, saved canvas |
| `Drawings/<id>.references`, `<image id>.reference` | Which reference images a drawing or layered scrap has, where they lie and their opacity; each image's picture |
| `Drawings/<id>.notebook`, `.cover`, `.cover.png` | Notebook, and the paint on its cover |
| `Drawings/<id>.layers`, `<layer id>.layer.png` | A layered scrap's tree and its layers' pictures |
| `Drawings/order.json` | Order of the desk |
| `Stamps/`, `Brushes/`, `ProcreateLibrary/` | Stamps, imported brushes, texture libraries |
| `*.json` at the root | Presets, tool settings, recent colours and brushes, palettes, active brushes (`ToolPreset.settingsFile`) |

Small preferences such as zoom, sidebar position and Night Mode use `UserDefaults`.

`autosave()` runs every 2 seconds, on leaving a drawing and when the app goes to the background, but never while a drawing is opening or redrawing. `DocumentLibrary` writes on background queues, in order and atomically. Switching drawings waits for the canvas being left to be written.

## App features and where they live

| Feature | File | Worth knowing |
|---|---|---|
| Touch input, piece frame and handles | `CanvasView.swift` | Drawing is Pencil only, except on the Import Brush sheet. A stroke may start off the page and is held until it comes near. |
| Top bar, sidebar, tool state, zoom, eyedropper | `CanvasViewController.swift` | `pushTool()` sends the settings to the renderer. |
| Tool pictures, presets, colour strip, reordering | `ToolSidebar.swift` | `ToolArt` picks and tints the photograph; `JiggleList` does the reordering. |
| Active brushes and saved sets | `ActiveTray.swift`, `ActiveSets.swift` | The tray docks in the sidebar or floats over the canvas. |
| Colour wheel, palettes | `ColorWheel.swift`, `Palettes.swift` | |
| Cut, paste, copies, tear, crop | `CanvasView.swift` (`PieceOverlay`), `Renderer.swift` (`Piece`) | Nothing is recorded until the piece is placed or removed. A floating piece has an undo stack of its own. |
| Ruler, circle, square, curve | `Guides.swift`, `GuideGeometry.swift` | Drawn in screen space. They bend the Pencil's samples, so the stroke is recorded already snapped. The guide itself isn't saved. See [Guide gestures](#guide-gestures). |
| Reference images | `ReferenceImages.swift` | Plain views over the canvas, never in it. See [Reference images](#reference-images). |
| Stamps | `Stampbox.swift` | Shared by all drawings. |
| Desk, new canvas, cover painting | `DocumentBrowser.swift` | Cover measurements are written in by `art/prepare_notebooks.py`. |
| Reading and writing drawings | `DocumentLibrary.swift` | |
| PSD import and export, layers | `LayeredScrap.swift`, `LayersPanel.swift` | Each layer is a hidden drawing. Only the open one is on the canvas; the rest are pictures above and below it. |
| Procreate import | `ImportBrushSheet.swift`, `ImportedBrushes.swift` | Brushes stay `staged` until the user imports them. |
| Files from other apps | `CarnetApp.swift` (`IncomingFiles`), `Info.plist` | PSDs are recognised by their first bytes, not by extension. |
| Print signatures | `SignaturesViewController.swift`, `SignatureExport.swift` | Pages are rendered one at a time on a separate `Renderer`. |
| Resize and crop | `ReplayCropOverlayView.swift`, `StrokeDocument.cropped` | Off for notebook pages and layered scraps. |
| Night Mode | `NightMode.swift` | A separate window above the app that passes touches through. |

There can be several `Renderer`s at once: the page, the scratch paper, the Import Brush sheet, the cover being decorated, and signature export. Don't add global state to it.

The notebook's fold, rounded corners and cover edge are drawn by `f_display` only. They never enter the canvas or an export.

### Guide gestures

* **Ruler:** one finger on it moves it, with its markings. Three fingers, anywhere on the canvas, slide its markings along it. Double tap it to switch between inches and centimetres, which it remembers. Its markings measure the page as it prints: they grow and shrink with the page's zoom, each staying at its place on the page, with coarser ticks and fewer numbers when they would run together. The strip itself keeps its size. (The circle's and square's sizes are still inches of the screen.)
* **Circle and square:** one finger on the edge sizes them.
* **Curve:** one finger on a point moves it. Tap the curve to add a point, and double tap a point to take it away.
  * **Hold** a point to pick it. Its two rotation controls grow out of it, in line with each other: drag either to turn the curve there and set how far it swings. An end point has one.
  * **Hold** a rotation control to free it, so that it moves without the other and the curve can turn a corner. A small reset button shows at the foot of its stem while it is free: tap it to bring the control back in line.
  * Tap anywhere off the point to let go of it. The controls go back in, and the curve keeps its shape.
* **Any of them:** two fingers move and turn it (it holds at each 45°).

No finger moves a guide while the Pencil is drawing. The guide isn't saved.

`GuideGeometry.swift` holds the curve and its stems and has no UIKit, so `guide_test` can check it. `Guides.swift`, `GuideGeometry.swift` and `ActiveTray.swift` are shared with Floodfill, nearly line for line: make a change to one in both.

### Reference images

Pictures to look at or trace, over the canvas. They are off until **Reference images**, under Zoom in the sidebar, is tapped, and off again when another notebook or scrap opens. They are on the screen only: never in an export, a thumbnail or a redraw.

- **Whose they are:** each scrap and each notebook page has its own. A layered scrap's layers share one set, kept under the scrap's id.
- **Adding:** while they show, an image dragged or pasted in joins them instead of being placed on the page. It comes in upright at half the page's size.
- **Handling:** tap one with a finger to pick it. Then drag it, its corners or its knob, or use two fingers; the trash can or Delete removes it. The Pencil draws through them, except on a picked image's handles.
- **Undo:** changes to them are undone in turn with strokes (`undoReferenceStep` in `CanvasViewController.swift`, which compares `StrokeDocument.lastEditID`) until they are hidden or another page opens. A deleted image's picture stays on disk until then.
- **Positions** are in page pixels, so a redraw at another scale leaves them where they were. Cropping the page shifts them with it; a crop into a new scrap doesn't take them.

## Recipes for common changes

**Tune how something looks.** Find it in [Where to tune](#where-to-tune), change the constant in `CarnetCore.h` or `CarnetTypes.h`, render the matching harness preview before and after, then run the tests.

**Add a kernel.**
1. Write the maths in `CarnetCore.h` and a thin `k_name` in `Kernels.metal`.
2. Add new slots or structs to `CarnetTypes.h`. Some texture slots are shared by kernels that never run together, so read the comments there.
3. Add the name to the list in `Renderer.buildPipelines`.
4. Mirror it in `harness/engine.cpp` and add a test.

**Add a tool setting that affects the stroke.** It has to survive all of these:
1. `ToolState`: the field, `params`, `recorded` and `init(_:for:)`
2. `RecordedTool`, and the reader and writer in `StrokeDocument` (next recipe)
3. `ToolPrefs` in `CanvasViewController` and an **optional** field in `ToolPreset`
4. A control in the sidebar's settings tray

**Change the file format.** Use a free flag bit or event tag, raise `fileVersion`, add the case to the version chosen in `encoded()`, and document it in the comment above `fileVersion`. Old files must read as before and redraw the same way. Add a round trip to `harness/style_test`.

**Add a source file.** Add it in Xcode, or edit `project.pbxproj` by hand, then run `python3 tools/check_pbxproj.py`. **Don't run `tools/gen_xcodeproj.py`:** its file list is badly out of date, and it would overwrite the project and drop most of the app's sources.

**Use a new Apple API in the app.** If you work on Linux, add its declaration to `harness/swiftstubs/`.

## Build and test

### The app (Mac)

```sh
xcodebuild -project Carnet.xcodeproj -scheme Carnet -configuration Release \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

To install on an iPad, see [README.md](README.md#install).

### CPU harness (Linux or Mac)

It runs the shared physics on the CPU, driven by scripted Pencil input through the real `StrokeEngine`.

```sh
cd harness
make check       # mock-compile Kernels.metal; under a second
make test        # every test below, plus make psd and make brush
```

Apple's clang has no OpenMP. On a Mac, either use Homebrew LLVM (`make test CXX=$(brew --prefix llvm)/bin/clang++`) or build without it. This took about 2.5 minutes on an M2 Max:

```sh
make test CXXFLAGS="-std=c++17 -O2 -DCARNET_HARNESS -flax-vector-conversions=none -Wall -Wextra \
  -Wno-unused-parameter -Wno-unknown-pragmas -I. -I../Carnet/Shaders"
```

To run one test, build it with the same flags and run it: `make build/erase_test && build/erase_test`.

| Test | Covers |
|---|---|
| `media_test` | Ink, paint, pencil and sponge behaviour, and conservation |
| `erase_test` | Old erasers and inverted brushes on every kind of mark |
| `place_test` | Cutting and placing pieces |
| `tip_test` | Imported brush dabs |
| `stroke_test` | Dabs, tiles, ink scheduling, recording and cropping |
| `style_test` | File format round trips and version numbers |
| `signature_test` | Signatures laid out, folded and read through; PDF structure |
| `guide_test` | The curve guide, its stems and corners; how the ruler stays on the screen, and its markings at each zoom |
| `make psd`, `make brush` | The two C readers, including damaged files |

### Real renderer (Mac with Metal)

```sh
BENCH_BASE=none harness/metal_check/check.sh
```

This runs `Renderer.swift` offscreen and compares pixels through undo, wet ink, paper changes, redraws and export, then prints GPU timings. It takes about 1.5 minutes. To compare timings with another commit, set `BENCH_BASE=<commit>`. The commit must be newer than the rename from Splat (`8b73850`); the script's default is older, so it skips the comparison.

### Looking at renders

`make run` draws every scenario on three papers into `build/out/`. `make pencil`, `stamp`, `sponge`, `cover` and `signatures` draw test sheets, and `make tips` draws your own Procreate brushes on a Mac. The images need Python with Pillow.

For one scenario:

```sh
build/strokegen blend build/blend.dabs    # scenario names are at the end of strokegen/main.swift
build/run build/blend.dabs 2 build/out/blend    # paper: 0 flat, 1 graph, 2 watercolor, 3 dot; +16 dark
```

`run` also takes a canvas scale, a paper density and a crop box; see the top of `run.cpp`. Compare with the reference images in `docs/harness/`.

### Performance on an iPad

Use the Release configuration with `CARNET_PROFILE=1` in the scheme's environment variables. The console then reports encode time, GPU time, Pencil-down latency and memory each second. The frame budget is 8.3 ms at 120 Hz.

### Known tooling problems

As of December 2026:

- **CI doesn't run.** `.github/workflows/ipados-build.yml` still names `Splat/**` and `Splat.xcodeproj`, so changes to `Carnet/` don't trigger it, and its build step would fail if they did. Run the checks yourself.
- **`swiftstubs/typecheck.sh` fails on a Mac** (tried with Xcode 27.3): the stub modules clash with Apple's own types. It is meant for Linux.
- **`tools/gen_xcodeproj.py` is out of date** (see [Add a source file](#recipes-for-common-changes)).

## Where to tune

Constants and functions are in `CarnetCore.h` unless another file is named.

| What | Where |
|---|---|
| **Paper** | |
| Absorbency, surface tension, evaporation, tooth, relief, `mottle`, `feather`, `swirl` | `CarnetDefaultSurface()` in `CarnetTypes.h` |
| Relief lighting and gloss | `composite()` |
| **Ink** | |
| Deposit and hair marks | `inkBrushDeposit()`, `inkHairs()` |
| Dilution (Water slider) | `inkWaterMultiplier()`, `inkPigmentLoad()` |
| Flow, pooling, rims, drying | `INK_*`, `inkFaceFlux()`, `inkPin()`, `inkLocal()`, `inkCoarseFace()`, `inkMoisture()` |
| Still-wet merging, liftable tide lines | `INK_STAND_*`, `INK_REWET`, `INK_FIX_M` |
| Eddies where liquids meet | `INK_STIR_*`, `INK_SWIRL_*`, `inkStirs()`, `inkSwirlCorner()` |
| Fronts branching into water | `INK_INVADE_*`, `inkFibre()` |
| Wet brush blending and lifting | `INK_BRUSH_*`, `INK_LIFT`, `INK_DRAG_*`, `inkBrushMix()`, `inkBrushWork()` |
| Blotting with an empty, dry brush | `INK_BLOT_*`, `inkBlot()` |
| Dry time | `CarnetSurfaceDrying()` in `CarnetTypes.h`, `inkFrontRate()`, `dryingSeconds` in `Renderer.swift` |
| Simulation rates | `InkScheduler` in `CanvasTiles.swift` |
| **Paint** | |
| Deposit, pickup, refill, opacity, relief | `OIL_*`, `oilBristles()`, `oilRefill()` |
| Width with pressure | `oilFootprint()`, matched by `spacing(for:)` in `StrokeEngine.swift` |
| Colour-mixing weights | `pigmentConcentration()` |
| Ink with paint | `BRUSH_INK_*`, `INK_INTO_PAINT`, `INK_PAINT_*`, `INK_MIX_*`, `inkMixPaint()`, `inkOnCoat()` |
| Paint settling under ink | `PAINT_LEVEL`, `PAINT_BLEND`, `PAINT_SOAK`, `paintFace()` |
| **Pencil** | |
| Darkness, tooth response, colour | `GRAPHITE_*`, `pencilDab()`, `pencilDabGraded()`, `pencilCap()`, `leadMix()` |
| Water-soluble lead | `SOLUBLE_*`, `pencilDissolve()`, `pencilBrushDissolve()` |
| **Sponge** | |
| Face, streaks and outline | `SPONGE_FOAM_*`, `SPONGE_SEA_*`, `SPONGE_STREAK`, `spongeFace()`, `spongeQ()` |
| On ink / paint / pencil | `SPONGE_INK_*`, `SPONGE_LIFT_*` / `SPONGE_OIL_*` / `SPONGE_LEAD_*`, `leadLoose()` |
| What it holds between strokes | `SPONGE_SOAK_*`, `SPONGE_WICK`; `encodeSponge`, `rinseSponge` in `Renderer.swift` |
| **Other tools** | |
| Marker | `MARKER_*`, `markerCover()`, `markerTexture()`; feed and bleed in `StrokeEngine.swift` |
| Stamp print | `stampPrint()`; lean and colour in `encodeStamp` in `Renderer.swift` |
| Imported brushes | `BrushTip.swift`; `tipDab()`, `tipAmount()`, `tipShown()`, `tipLay()` |
| Brush form per stroke | `oilBristles()`, `inkHairs()`, `inkNibCoords()`, `noise1Morph()` |
| **Strokes and app** | |
| Pressure curve, spacing, load drain, tapers | `StrokeEngine.swift` |
| Brush sizes and presets | `BrushSize` in `ToolSidebar.swift`, `CanvasViewController.swift` |
| Canvas scales and memory limits | `scales`, `canvasFits()` in `CanvasViewController.swift`; `Renderer.canvasBytes()` |
| Redraw pacing, crop margin | `replayFrame`, `advanceReplay()` in `Renderer.swift`; `StrokeDocument.parts(of:near:size:)` |
| Guides | `Guides.swift`; the curve in `GuideGeometry.swift` |
| Reference images' size and opacity | `ReferenceImages` in `ReferenceImages.swift` |
| Notebook cover edge | `COVER_*`, `coverLip()`; width in `CanvasViewController.swift` |
| Signature layout | `SignatureOptions`, `SignatureLayout` in `Signatures.swift` |
| Night Mode darkness | `NightShade` in `NightMode.swift` |

## Known limits

Check this list before treating one of these as a bug.

**Drawing**
- Ink and oil lay nothing until the tip leaves a small dead zone, then open from zero width. This hides wobble as the Pencil lands.
- Forces are used as first reported, and predicted touches are ignored, because a wet dab can't be cheaply undone. Imported brushes are the exception: they wait for the measured force (`TouchdownForces`).
- The ink brush ignores tilt.
- A light marker can't cover darker ink that is already in the stain.
- Fully dried ink is nearly permanent; a wet brush lifts about 3% of it.
- Eddies top out at about 25 px/s, the fastest the grid can carry at 60 Hz.
- The sponge doesn't carry the opaque body of light inks, so it lifts white ink but can't print it.

**Editing**
- Moving the drawing dries it first. A placed image lands dry with no relief. Turned or scaled pieces soften slightly.
- The eyedropper reads the canvas, not the reference images over it.
- Choosing a canvas scale starts an empty canvas. Replay → Resize keeps the drawing.
- A redraw takes roughly as long as the drawing was being worked on, and longer at higher resolutions.
- A crop that keeps only nearby strokes leaves out paint or ink carried in from further away.
- Sponge strokes from before file version 19 redraw differently from how they first looked.

**Files**
- Drawings stay in the app; there is no iCloud or Files sync. The scratch paper isn't saved.
- Undo history isn't saved. A drawing opened from its saved canvas starts with none; one that had to be replayed can undo its last strokes.
- In layered scraps, PSD blend modes other than Normal become Normal, and masks are applied to the pixels.
- A transparent PNG is exact over white and approximate over other colours.
