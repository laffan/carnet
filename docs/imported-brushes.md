# Imported brushes (Procreate `.brush`): handoff

Status as of the commit that added this file. The engine side works and is
tested on Linux. The app side (library, menu, import paths) is not written
yet. This is a plan for the next session, which will have the Procreate
library images the attached brushes refer to. The Allscreen port has not
started; see [Allscreen](#allscreen) at the end.

The request was: a new brush menu, **Imported**, that sits above the scratch
paper and imports Procreate brushes, so the user can move between the two
apps smoothly. Do this in both Carnet and Allscreen.

## What is done (Carnet)

| Piece | File | State |
|---|---|---|
| Tool kind `CARNET_TOOL_IMPORTED` (5), `CarnetTipParams` (96 bytes), `BUF_TIP` 10, `TEX_TIP_SHAPE` 26, `TEX_TIP_GRAIN` 27 | `Carnet/Shaders/CarnetTypes.h` | done |
| `TipFrame`, `tipFrame`, `tipLocal`, `tipGrainUV`, `tipStandInGrain`, `tipCover`, `tipEraseKeep` | `Carnet/Shaders/CarnetCore.h` (before "The inverted tool") | done |
| `k_tip` kernel; `k_invert` uses the tip for an imported brush | `Carnet/Shaders/Kernels.metal` | done, mock-compiled only |
| Zip + bplist reader for `.brush` and `.brushset` | `Carnet/Engine/BrushCodec.c/.h` (in the bridging header and the Xcode project) | done, tested |
| `BrushTip` (settings → engine terms, clamping, file numbers), `BrushSetting`, `TipImage` | `Carnet/Engine/BrushTip.swift` | done, tested |
| `ToolKind.imported`, spacing / reach / first-contact dab | `Carnet/Engine/StrokeEngine.swift`, `CanvasTiles.swift` | done |
| Stroke files version 18: tool kind 5 writes the brush id, name and tip numbers after the flags | `Carnet/Engine/StrokeDocument.swift` | done, tested |
| `ToolState.tip`, `brushConfig`, `recorded`; `bindTip`, tip texture cache, `Renderer.tipImages` hook, `forgetTip`, `k_tip` dispatch | `Carnet/Engine/Renderer.swift` | done, type-checked |
| Exhaustive switches in the sidebar (no preset or picture yet) | `Carnet/App/ToolSidebar.swift` | stubs |
| CPU mirror (`Engine::tip`, imported case in `Engine::invert`), `tip_test`, `brush_test` | `harness/` | done |

How a dab is drawn (see the comment above `TipFrame` in `CarnetCore.h`):
- The shape image is stamped in a square of the tip's size.
- It is turned by `angle`, plus `rotation` × the stroke's heading, or the
  Pencil's lean when `azimuth` is set, plus `scatter` at random.
- The grain image multiplies it, with `grainDepth`. The grain either lies on
  the paper (`grainMovement` 0) or rolls with the tip (1).
- Opacity and size follow pressure.
- The ink goes into the stain already dry, with `markerStain`. Where strokes
  cross, the denser one is kept, so a stroke never builds up past its
  opacity.
- With no shape image the tip is round (`hardness` 0.8). With no grain image
  a noise stand-in is used.

![Tip sheet](harness/imported.png)

The sheet above, top to bottom and left to right:
1. A round tip.
2. A bar shape following the stroke.
3. Grain lying on the paper.
4. Grain rolling with the tip.
5. The stand-in grain.
6. Size and opacity from pressure.

To regenerate it, run `harness/build/tip_test <dir>`, then
`python3 harness/topng.py <dir>`.

## The Procreate library (the next session's first job)

Brushes built into Procreate (Platypus is one) hold no images. Brush.archive
only names them:

```
bundledShapePath = "Procreate_Library/Platypus_Shape.png"
bundledGrainPath = "Procreate_Library/Sandpiper_Grain.png"
```

Brushes the user made in Procreate carry `Shape.png` and `Grain.png` in the
zip, and `BrushCodec` already reads those. `make brush BRUSHES=...` prints
every setting a file holds. The attached Platypus.brush gives 208 settings
(of 242 keys; the rest are objects or empty) and no images.

**Licensing.** Do not commit the library to either repository, and do not
copy it into the app bundle, without the user deciding to. The images are
Savage Interactive's, and redistributing them in an app may not be
permitted. The safe default is to read them from a folder the user supplies:
- At runtime, an "Add Procreate Library…" item opens a folder picker. The
  folder is copied to `Application Support/ProcreateLibrary/`.
- For development, a git-ignored local path.

`.gitignore` already ignores `ProcreateLibrary/` and `Procreate_Library/`.

How to resolve a bundled path:
1. Strip a leading `Procreate_Library/`. Match the file name without regard
   to case against the files in the library folder; search its subfolders
   too, since the user's extraction may be nested.
2. If found, treat the bytes exactly like a `Shape.png` or `Grain.png` from
   the zip: set `hasShape` / `hasGrain` to true and store the PNG with the
   brush.
3. Resolve when the brush is imported, and again when a library is added
   later, so brushes imported before it gain their images. On re-resolve,
   call `renderer.forgetTip(id)` so the cached textures are dropped.
4. If not found, keep `hasShape` / `hasGrain` false; the round tip and the
   stand-in grain are drawn. Say so in the menu (see below).

Platypus's dual brush (`Sub01`, `dualBlendMode`) also names
`Platypus_Secondary_Grain.png`. Dual brushes are not drawn (see the last
section), so the secondary grain is not needed yet.

Check the images once the library is here:
- **Polarity.** The convention reported by other readers is that white is
  the paint in both shape and grain, with `shapeInverted` / `textureInverted`
  flipping it. Platypus has `shapeInverted = true`, so its shape PNG should
  be dark on light. If it is not, the reading is wrong; fix it in
  `BrushTip`, not in the kernel.
- **Alpha.** Some PNGs may carry alpha rather than grey. Decode as grey over
  black (transparent = no paint) unless inverted. Compare a few against
  Procreate's own preview (`QuickLook/Thumbnail.png`).
- **Grain size.** `textureScale / 8` reference pixels per grain pixel is a
  guess (the field's units are not documented). With Sandpiper_Grain.png
  loaded, draw a stroke and compare it with the thumbnail. Adjust the
  divisor in `BrushTip.init(id:settings:hasShape:hasGrain:)` and the matching
  `style_test` check (`grainScale - 0.72`). `textureZoom` (Procreate's grain
  Zoom: Cropped .. Follow Size) is not used yet.

## Still to write (Carnet)

### 1. `Carnet/App/ImportedBrushes.swift`: the library

Storage: `Application Support/Brushes/<uuid>/`, holding:
- `brush.json`: `BrushTip` is Codable. Also keep the raw settings, the
  source file name, the bundled paths, and `dual`.
- `shape.png`, `grain.png`, `thumbnail.png`.
- An `order.json` beside the folders for the menu's order.

The API to provide:
- `import(_ url: URL) throws -> [BrushTip]`. Read the bytes and call
  `brush_read_all`; one file can hold several brushes in a `.brushset`.
  Build `[String: BrushSetting]` from each `brush_value`:
  `BRUSH_VALUE_NUMBER` → `.number`, `_BOOL` → `.flag`, `_TEXT` → `.text`.
  Resolve bundled images, write the folder, and free with `brush_free_all`.
- `all() -> [BrushTip]`, `delete(id)`, `rename(id, to:)`.
- `images(id) -> (shape: TipImage?, grain: TipImage?)`. Decode the PNG with
  ImageIO into a `CGContext` of `CGColorSpaceCreateDeviceGray()`, 8 bits, no
  alpha, filled black first. Downscale the shape to at most 1024 px on its
  long side. Keep the grain up to 2048, and keep it square if Procreate
  tiles it square. `Renderer.stampFaceTexture` is a model for the decode.
- At launch (`viewDidLoad` of `CanvasViewController`, before the first
  stroke): `Renderer.tipImages = { ImportedBrushes.shared.images($0) }`.
  The hook is static, so the scratch paper's renderer gets it too.

### 2. The Imported panel, above the scratch paper

The sidebar is built in `CanvasViewController` (search for
`let sidebar = UIStackView(arrangedSubviews: [palette, presetsPanel] + (scratchView...`).
Insert an `importedPanel` between `presetsPanel` and the scratch view, styled
like `presetsPanel`. Its parts:
- **A pull-down `UIButton`** (`showsMenuAsPrimaryAction`). Its title is
  "Imported", or the chosen brush's name with its thumbnail. The thumbnail is
  white on clear, LA format, 1060×324 for Platypus; tint it.
- **The menu.** Each brush with its thumbnail, with a checkmark on the
  current one, which selects it. Then "Import Brush…" (a document picker for
  `.brush` and `.brushset`), "Add Procreate Library…", and a "Delete" submenu.
  Mark a brush whose shape or grain could not be found, for example "Drawn
  with a round tip: Procreate's shape not found".
- **Selecting a brush:**
  - Set `currentImportedTip` and call `selectTool(.imported)`.
  - Add `.imported` to `prefs`, with a radius from `BrushSize`. The default
    case in `diameters` gives 20 to 150 px; consider a finer list for
    imported tips. Add it to `toolNames` ("Imported brush") and to
    `eraseName`.
  - In `pushTool`, set `t.tip = currentImportedTip` when
    `currentTool == .imported`.
  - Do not add `.imported` to `toolOrder`. It has no button in the tool
    column.
- **The settings tray.** `placeTray` puts `toolTray` under
  `paletteButtons[currentTool]`. For `.imported`, put it in the Imported
  panel's stack instead.
  - `showOptions(for: .imported)` shows the size scrub, plus the load scrub
    titled "Opacity".
  - In `Renderer.bindTip`, multiply `p.opacity` by `t.load`; it ignores load
    now.
  - Hide `addPresetButton` until presets can hold a tip. That needs
    `ToolPreset` to gain `tipID: String?`; the preset `summary` stub in
    `ToolSidebar` is already there.
- **Tool art.** `refreshToolArt` draws the tools' pictures. The imported tool
  has no picture; skip it there.
- **The scratch paper.** `scratchRenderer?.tool = t` already passes the tip,
  so the scratch paper draws with the imported brush too.
- **Saved settings.** Persist the chosen brush id the way the tool settings
  are saved (`ToolSettings`).

### 3. Opening `.brush` files from other apps (Files, AirDrop, the share sheet)

In `Carnet/Info.plist`:
- Add `UTImportedTypeDeclarations` for the extensions `brush` and `brushset`,
  conforming to `public.data` and `public.zip-archive`. Look up Procreate's
  own type identifiers on a device, from a shared file's `typeIdentifier`; if
  they are exported, use those.
- Add a `CFBundleDocumentTypes` entry, Viewer role, rank Alternate.

`IncomingFiles.receive` (`Carnet/App/CarnetApp.swift`) gives every copy a
`.psd` extension. Change it to keep the item's own extension. Then, wherever
items are taken (`IncomingFiles.take()`; follow the `arrived` notification to
its handler), send `brush` and `brushset` to `ImportedBrushes.import`, select
the first brush imported, and show a short confirmation.

### 4. On a device (not verifiable on Linux)

- **Metal compile.** The mock compile does not check Metal-only rules. In
  `Kernels.metal`, check `static float tipDabCover(... thread carnet::TipFrame& f)`:
  a `constant CarnetTipParams&` is copied to a thread-space local, and the
  samplers are constructed with `(filter, address)`. The same function is
  used by `k_invert`.
- **Performance.** `tipFrame` (atan2, cos, sin, hashes) runs per pixel per
  dab, and a tiny spacing (Platypus: 4.1%, so 1 px at a radius of 12) means
  many dabs. If strokes lag, compute the frames once per dab on the CPU. Pass
  them in a buffer at a new `BUF_` index, or in the dab's spare fields
  (`pad1` is the marker's bleed, so it is not spare for markers). Also
  consider raising the minimum spacing in `StrokeEngine.spacing` for
  `.imported`.
- **Picture checks.** Draw Platypus with the library present, and compare it
  with Procreate at the same size and pressure.

### 5. Docs

Once the menu exists, add a README section in the voice of the existing
ones:
- What is read and what is not (below).
- Where brushes are kept.
- That a drawing refers to its brushes by id, so a deleted brush redraws
  with a round tip.
- The library folder.

Also add `make brush` and `tip_test` to the harness notes in the README.

## Settings: read, guessed, not drawn

Read (see the header comment of `BrushTip.swift`):
- `plotSpacing`: spacing is its square root. Other readers of the format do
  the same: "a 5% brush stores 0.0025", from the
  [Artsy PR](https://github.com/detherington/Artsy/pull/23).
- `shapeRotation`: −100% .. Follow Stroke, per the
  [Procreate Handbook](https://help.procreate.com/procreate/handbook/brushes/brush-studio-settings).
  Azimuth overrides it for the Pencil.
- Also read: `shapeAngle`, `shapeAzimuth`, `shapeScatter`, `shapeRoundness`,
  `shapeInverted`, `plotJitter`, `paintOpacity` (between `minOpacity` and
  `maxOpacity`), `dynamicsPressureSize`, `dynamicsPressureOpacity`,
  `grainDepth`, `textureMovement`, `textureScale` (guessed, see above),
  `textureInverted`.

Not used:
- The brush's own size (`paintSize`, `minSize`, `maxSize`). The tip comes in
  the app's six sizes.

Not drawn:
- Wet mix (`dynamicsMix`, `dynamicsLoad`, ...).
- Wet and burnt edges.
- Dual brushes (`Sub01`, `dualBlendMode`).
- Tapers (`pencilTaper*`, `taper*`).
- Smoothing (`plotSmoothing`, ...).
- Colour dynamics.
- Grain brightness and contrast (`textureBrightness`, `textureContrast`),
  grain zoom and rotation (`textureZoom`, `textureRotation`), and grain and
  shape blend modes.
- `shapeCount`, `shapeRandomise`, the flip jitters.
- Tilt and roll dynamics, speed dynamics.

`CarnetTipParams` has `flipX`, `flipY` and `minSize` fields that nothing sets
yet.

## Checks

From `harness/`:
- C++ tests: `make check`, `make build/tip_test build/erase_test build/place_test`,
  then run each.
- Swift tests: `make build/style_test build/stroke_test SWIFTC=...`, then run
  each.
- Readers: `make brush BRUSHES=/path/to/a.brush` and `make psd`.
- Type check: `SWIFTC=... sh swiftstubs/typecheck.sh`.
- Project file: `python3 tools/check_pbxproj.py`, run from the repository root.

The C++ tests use OpenMP. Where libomp is missing, build with
`CXXFLAGS='-std=c++17 -O2 -fopenmp=libgomp -DCARNET_HARNESS -flax-vector-conversions=none -Wall -Wextra -Wno-unused-parameter -I. -I../Carnet/Shaders'`.

## Allscreen

Nothing is ported yet. Port this commit's engine changes file by file. The
two apps share their structure, but Allscreen's copies have drifted, so do
not copy whole files. Differences to watch:

- **`CarnetTypes.h`.** Slots 26 and 27 are free in kernels that bind neither
  the piece mask nor the piece image, as in Carnet. `TEX_LAYER_INK` 10 and
  `TEX_LAYER_CLIP` 24 are Allscreen's own; check that `k_tip` and `k_invert`
  bind neither. `BUF_TIP` 10 is free.
- **The marker's ink is different.** Allscreen's marker is a flat, opaque
  line: `k_marker` writes `markerPrintDensity(markerDensity(color), m)` into
  `stain.xyz` and keeps `stain.w`. Make `k_tip` (and `Engine::tip` in the
  harness) do the same, not `markerStain`.
- **`StrokeDocument.swift`.** Allscreen is at file version 18 already, so
  imported strokes make version 19. Write the comment accordingly.
- **The sidebar.** Allscreen removed the scratch paper. Put the Imported
  panel where the scratch paper would be, under the presets panel, and say
  so in the README.
- **Layers.** Drawing goes into the open layer as every tool's does; there
  is nothing to change for layers. The hex-colour group colours do not apply
  to brushes.
- **Harness.** Allscreen's harness files have the same names (`engine.h`,
  `engine.cpp`, `Makefile`, `style_test`). `make projectfiles` is an extra
  test there, and `docs/ENGINE.md` is where the engine notes live.

## State on 2026-12-20, and what real brushes showed

This section corrects the guesses above where they differ. Measured on 630
`.brush` files and Procreate's own brush library images (neither is in this
repository; never commit or bundle them).

- **Names to files:** 862 of 863 shape/grain names are exact paths relative to
  the library folder (`Procreate_Library/X.png`, or a bare name at its top).
  `Dry-Acrylic-Wash` has no extension (the file is a .jpg). Three `Wilsonia_*`
  names are in two folders with different contents, so the folder decides.
- **Polarity:** white is paint for shapes and grains; the invert flags flip it.
  Subtract (`grainBlendMode` 7) grains came out reversed. Alpha hardly matters.
- **Movement was backwards above:** `textureApplication` 1 is Texturized (grain
  still on the paper); 0 is Moving, where `textureMovement` 1 is paper-still.
- **Grain scale:** Texturized is textureScale/√2 px per grain px. Moving is
  a tile of 256√2·textureScale px × (tip diameter/264)^(1−textureZoom).
  Fitted to the previews; Moving with movement 0 is not explained.
- **`Reset/`** in a file is its author's reset point, not another brush.
- **Procreate's own UTIs are not known.** Info.plist declares ours, by
  extension; the share sheet may need Procreate's identifiers added.

Done in Carnet: engine, reader, brush library, Imported panel, opacity, file
opening. Both the device and the simulator build.

Open:
- Opening a .brush in the simulator imports and saves it, but the "Importing"
  card stays up at "Copying the file 0%". Cause not found.
- The panel, its menu, the pickers, Add Procreate Library and a stroke have not
  been tried in the running app. `make tips` draws strokes with the real
  renderer; Platypus comes out paler and more broken up than its preview.
- README section, `swiftstubs` additions, and the whole Allscreen port.
- `harness/metal_check` trapped ("undo B failed to preserve A") before this work.
