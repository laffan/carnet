# Carnet

A painting and sketchbook app for iPad and Apple Pencil, written in Swift and Metal. Ink, paint and pencil are simulated rather than stamped: ink pools, bleeds and dries with a darker rim, wet paint mixes and smears, and graphite catches on the grain of the paper.

![Wet paint dragged through ink, and ink brushes drawn through wet paint, before and after drying](docs/harness/ink-paint-interaction.jpg)

## What's in it

- **Tools:** ink brush, pencil (8B to 6H, optionally water-soluble), oil/acrylic, marker, sponge, and rubber stamps you draw yourself. A double tap on the Pencil turns any brush into an eraser.
- **Paper:** smooth, graph, dot and cold-press watercolor, light or dark. You can change the paper under a finished drawing.
- **Notebooks and scraps:** drawings live on a desk, either as pages in a notebook or as single sheets, and save themselves as you work.
- **Guides:** a ruler, circle, square and curve to draw against, moved and shaped with your fingers.
- **Reference images:** pictures laid over a page to look at or trace, which are never exported.
- **Editing:** cut, move, repeat, tear and paste pieces; up to 50 levels of undo; redraw a drawing at a higher resolution from its recorded strokes.
- **Import and export:** Procreate brushes, layered Photoshop files, JPEG, transparent PNG, and print-ready PDF signatures for binding a notebook.

## Requirements

- An iPad with iPadOS 17 or later and an Apple Pencil (fingers move the page; only the Pencil draws). Carnet is built for the M1 iPad Pro, and larger canvases need more memory.
- A Mac with Xcode 15 or later.

The Simulator isn't supported, because the engine needs GPU features it may not have.

## Install

You build Carnet yourself and put it on your iPad with Xcode.

1. Clone the repository and open the project:

   ```sh
   git clone https://github.com/laffan/carnet.git
   cd carnet
   open Carnet.xcodeproj
   ```

2. In Xcode, select the **Carnet** target, open **Signing & Capabilities**, and choose your own team. If Xcode says the bundle identifier is taken, change `io.natelaffan.carnetpaint` to something unique.
3. Connect your iPad and turn on **Settings → Privacy & Security → Developer Mode** if you haven't already.
4. Choose the iPad as the run destination and press **Run**.

With a free Apple ID, the app stops opening after 7 days until you run it from Xcode again.

Drawings are stored only on the iPad, inside the app. Deleting the app deletes them, so export anything you want to keep first.

## Working on the code

[README-TECHNICAL.md](README-TECHNICAL.md) covers the architecture, the rules to follow when changing it, the file formats and the tests. Start there if you're a developer or a coding agent.

Colour mixing uses data and methods from spectral.js; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
