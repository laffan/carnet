// The sheet of scratch paper the imported brushes are drawn on in the
// sidebar (PaperStrip; Assets.xcassets/Paper): the scratch paper as the
// shaders draw it, a canvas pixel to a screen pixel, torn as the scratch
// paper is (TornPaper.mask). Writes, to the directory given as the first
// argument (topng.py makes them PNGs):
//   paper-strip.pam   the sheet with its right edge torn, which repeats
//                     down the sidebar without a seam. The left edge is
//                     whole: it runs off the screen's.
//   paper-top.pam, paper-bottom.pam   what the torn ends leave of it
//                     (alpha only)
// Built from paper_strip.cpp and engine.cpp with the Makefile's CXXFLAGS.
#include "engine.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <string>
#include <vector>

static bool write(const std::string& path, int w, int h, const std::vector<uint8_t>& rgba)
{
    FILE* f = std::fopen(path.c_str(), "wb");
    if (!f) return false;
    std::fprintf(f, "P7\nWIDTH %d\nHEIGHT %d\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n", w, h);
    std::fwrite(rgba.data(), 1, rgba.size(), f);
    std::fclose(f);
    return true;
}

int main(int argc, char** argv)
{
    const std::string dir = argc > 1 ? argv[1] : ".";
    // 80 points (the sidebar's width) at two pixels to a point, and 20 of
    // the dots' 5 mm rows, so the dots carry on where it repeats.
    const int W = 160, TALL = 1040, BLEND = 48, END = 64, SHEET = 6000;
    // A light tooth and a 5 mm dot grid (CanvasViewController.scratchPaper).
    const int kind = CARNET_SURFACE_CUSTOM_BIT | CARNET_SURFACE_FLAT | 24 << 6 | CARNET_PATTERN_DOT << 13 | 10 << 16;
    Engine e;
    e.init(W, SHEET, kind, 264.0f / 25.4f, 1.0f);
    std::vector<uint8_t> rgb;
    e.composite(rgb);
    // As the scratch paper's edges: pulls of a tear tool `r` pixels wide
    // just outside, the torn line wandering about `inset` pixels in.
    const float r = 24.0f, inset = 18.0f, past = r * 4.0f;
    const float far = W + r - inset;
    std::vector<float> left(size_t(W) * SHEET);
    std::vector<int> edge(SHEET, 0);
    for (int y = 0; y < SHEET; ++y) {
        for (int x = 0; x < W; ++x) {
            const float a = carnet::tearLeft(carnet::f2(x + 0.5f, y + 0.5f), carnet::f3(far, -past, r),
                                             carnet::f3(far, SHEET + past, r));
            left[size_t(y) * W + x] = a;
            if (a > 0.5f) edge[y] = x;
        }
    }
    // Where the torn line runs most alike a repeat further down.
    int at = BLEND, best = 1 << 30;
    for (int a = BLEND; a + TALL + BLEND <= SHEET; ++a) {
        int off = 0;
        for (int j = -BLEND; j < BLEND / 2; ++j) off += std::abs(edge[a + j] - edge[a + TALL + j]);
        if (off < best) { best = off; at = a; }
    }
    std::printf("repeats from row %d, the torn line %.2f px off on average\n", at, best / float(BLEND + BLEND / 2));
    std::vector<uint8_t> out(size_t(W) * TALL * 4);
    for (int y = 0; y < TALL; ++y) {
        // Its last rows turn into those above its first.
        const float u = std::max(0.0f, (y - (TALL - BLEND) + 0.5f) / BLEND), t = u * u * (3.0f - 2.0f * u);
        for (int x = 0; x < W; ++x) {
            const size_t a = size_t(at + y) * W + x, b = y >= TALL - BLEND ? size_t(at + y - TALL) * W + x : a;
            uint8_t* to = &out[(size_t(y) * W + x) * 4];
            for (int c = 0; c < 3; ++c) to[c] = uint8_t(rgb[a * 3 + c] * (1.0f - t) + rgb[b * 3 + c] * t + 0.5f);
            to[3] = uint8_t((left[a] * (1.0f - t) + left[b] * t) * 255.0f + 0.5f);
        }
    }
    if (!write(dir + "/paper-strip.pam", W, TALL, out)) return 1;
    for (int end = 0; end < 2; ++end) {
        // The two ends from different places, so they don't match.
        const float Y = end ? 2000.0f : 0.0f, line = end ? Y + END + r - inset : Y + inset - r;
        std::vector<uint8_t> mask(size_t(W) * END * 4, 255);
        for (int y = 0; y < END; ++y)
            for (int x = 0; x < W; ++x)
                mask[(size_t(y) * W + x) * 4 + 3] = uint8_t(255.0f * carnet::tearLeft(
                    carnet::f2(x + 0.5f, Y + y + 0.5f), carnet::f3(-past, line, r), carnet::f3(W + past, line, r)) + 0.5f);
        if (!write(dir + (end ? "/paper-bottom.pam" : "/paper-top.pam"), W, END, mask)) return 1;
    }
    return 0;
}
