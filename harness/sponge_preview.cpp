// The sponge on each medium, as test sheets: dabs lifting wet ink and
// printing it again, a drag through wet ink, dabs and drags through wet
// paint, marker lines, and pencil at several grades. Dabs are laid as
// StrokeEngine lays them (120 Hz frames; a held sponge drinks each frame).
//
// Usage: sponge_preview <dir> [surface] [scale] [scene ...]
//   Scenes: dab, wipe, oil, marker, pencil (default: all). Writes PPMs.
#include "engine.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <string>
#include <vector>

using namespace carnet;

namespace {

float gScale = 1;
unsigned gSeed = 20231u;
float nextSeed() { gSeed = gSeed * 1664525u + 1013904223u; return float(gSeed >> 8) / 16777216.0f; }

const simd_float4 kInk{.012f, .02f, .06f, 1}, kBlue{.02f, .09f, .45f, 1}, kRed{.62f, .04f, .03f, 1},
    kYellow{.85f, .55f, .02f, 1}, kLead{.004f, .0043f, .0052f, 1};

struct Page {
    Engine e;
    double t = 0;
    int surface;
    void init(int w, int h, int sf)
    {
        surface = sf;
        e.init(int(w * gScale), int(h * gScale), sf, 264.0f / 25.4f * gScale, gScale);
    }
    void frame() { t += 1.0 / 120; e.inkFrame(t); }
    void wait(float s) { for (int i = 0; i < int(s * 120); ++i) frame(); }
    void dry() { e.dryAll(); }

    void tool(int kind, float radius, simd_float4 color, float load, float water = 0, float presence = .5f)
    {
        CarnetToolParams& T = e.U.tool;
        T.kind = kind;
        T.radius = radius * gScale;
        T.color = color;
        T.load = load;
        T.water = water;
        T.presence = presence;
        T.paintDensity = .5f;
        T.shape = 0;
        T.erase = 0;
        T.chisel = 0;
        T.hardness = 0;
        T.bristles = std::max(16.0f, std::min(radius * .5f, 80.0f));
    }

    float spacing(float p) const
    {
        const CarnetToolParams& T = e.U.tool;
        float R = T.radius;
        switch (T.kind) {
        case CARNET_TOOL_PENCIL: return std::max(.5f, .52f * R * (.52f + .48f * p));
        case CARNET_TOOL_INK: return std::max(.5f, .34f * std::max(R * (.07f + .93f * p * (.75f + .25f * p)), .8f));
        case CARNET_TOOL_OIL: return std::max(1.0f, .09f * R * std::max(p * (.75f + .25f * p), .02f));
        case CARNET_TOOL_SPONGE: return std::max(.5f, .1f * R);
        default: return std::max(.5f, .25f * R);
        }
    }

    void lay(const std::vector<CarnetDab>& dabs, bool first)
    {
        if (dabs.empty()) return;
        int kind = e.U.tool.kind;
        if (kind == CARNET_TOOL_PENCIL) { e.pencil(dabs); return; }
        if (kind == CARNET_TOOL_MARKER) { e.marker(dabs); return; }
        if (kind == CARNET_TOOL_INK) {
            if (first) e.beginInkStroke(t);
            e.inkDeposit(dabs, t);
            return;
        }
        if (kind == CARNET_TOOL_OIL) {
            if (first) e.oilBrushLoad(dabs[0], e.U.tool.load);
            for (auto& d : dabs) e.oilDab(d, t);
            return;
        }
        if (first) e.spongeSoak();
        for (auto& d : dabs) e.spongeDab(d, t);
    }

    // A stroke along path(u), u 0..1, in reference pixels, `speed` px / s.
    void stroke(std::function<float2(float)> path, std::function<float(float)> pressure, float speed = 500,
                float seed = -1, float altitude = 1.25f)
    {
        if (seed < 0) seed = nextSeed();
        float len = 0;
        float2 prev = path(0);
        for (int i = 1; i <= 400; ++i) { float2 q = path(i / 400.0f); len += length(q - prev); prev = q; }
        int frames = std::max(1, int(std::ceil(len / speed * 120)));
        prev = path(0) * gScale;
        float carry = 0, travel = 0;
        bool first = true;
        double lastDab = t;
        for (int f = 0; f < frames; ++f) {
            std::vector<CarnetDab> dabs;
            const int sub = 40;
            for (int k = 1; k <= sub; ++k) {
                float u = (f + float(k) / sub) / frames;
                float2 q = path(u) * gScale;
                float seg = length(q - prev);
                if (seg <= 0) continue;
                carry += seg;
                travel += seg;
                float p = pressure(u);
                double now = t + double(k) / sub / 120;
                if (carry >= spacing(p)) {
                    CarnetDab d{};
                    d.pos = q;
                    d.dir = (q - prev) / seg;
                    d.azimuth = float2{.6f, .8f};
                    d.pressure = p;
                    d.altitude = altitude;
                    d.ds = carry;
                    d.dt = float(now - lastDab);
                    d.speed = speed * gScale;
                    d.reservoir = 1;
                    if (e.U.tool.kind == CARNET_TOOL_OIL || e.U.tool.kind == CARNET_TOOL_INK)
                        d.reservoir = std::max(0.0f, e.U.tool.load * (1.0f - .15f * travel / (30 * e.U.tool.radius)));
                    d.seed = seed;
                    d.travel = travel;
                    d.strokeTime = float(u * len / speed);
                    dabs.push_back(d);
                    carry = 0;
                    lastDab = now;
                }
                prev = q;
            }
            if (!dabs.empty()) { lay(dabs, first); first = false; }
            frame();
        }
    }
    void line(float x0, float y0, float x1, float y1, float p, float speed = 500, float seed = -1)
    {
        stroke([=](float u) { return float2{x0 + (x1 - x0) * u, y0 + (y1 - y0) * u}; },
               [=](float u) { return p * std::min(1.0f, std::min(u, 1 - u) * 12 + .35f); }, speed, seed);
    }
    // Pressed and lifted: `hold` seconds, pressure rising and falling.
    void press(float x, float y, float p, float hold = .16f, float seed = -1)
    {
        if (seed < 0) seed = nextSeed();
        int n = std::max(1, int(hold * 120));
        for (int i = 0; i < n; ++i) {
            float u = (i + .5f) / n;
            CarnetDab d{};
            d.pos = float2{x, y} * gScale;
            d.dir = float2{1, 0};
            d.azimuth = float2{.6f, .8f};
            d.pressure = p * std::min(1.0f, std::min(u, 1 - u) * 5);
            d.altitude = 1.25f;
            d.dt = 1.0f / 120;
            d.reservoir = 1;
            d.seed = seed;
            lay({d}, i == 0);
            frame();
        }
    }

    void sponge(float radius, float softness, float shape = 0, float absorb = .8f)
    {
        tool(CARNET_TOOL_SPONGE, radius, simd_float4{0, 0, 0, 1}, absorb);
        e.U.tool.paintDensity = softness;
        e.U.tool.shape = shape;
        e.spongeRinse();   // a clean sponge; what it takes up stays in it
    }

    void save(const std::string& path)
    {
        std::vector<uint8_t> rgb;
        e.composite(rgb);
        FILE* f = std::fopen(path.c_str(), "wb");
        if (!f) return;
        std::fprintf(f, "P6\n%d %d\n255\n", e.W, e.H);
        std::fwrite(rgb.data(), 1, rgb.size(), f);
        std::fclose(f);
    }
};

// Dabs along a wet stroke, then on clean paper: one row per sponge.
void dab(const std::string& out, int sf)
{
    Page p;
    p.init(620, 420, sf);
    struct Row { float soft, shape; simd_float4 c; };
    std::vector<Row> rows = {{1, 0, kInk}, {.7f, 1, kBlue}, {0, 0, kInk}, {.3f, 2, kRed}};
    for (size_t i = 0; i < rows.size(); ++i) {
        float y = 55 + 103 * float(i);
        p.tool(CARNET_TOOL_INK, 30, rows[i].c, .7f, .5f);
        p.line(20, y, 230, y, .9f, 600);
        p.sponge(34, rows[i].soft, rows[i].shape);
        p.press(170, y, .75f);
        p.wait(.12f);
        for (int k = 0; k < 4; ++k) { p.press(285 + 84 * float(k), y, .75f); p.wait(.1f); }
    }
    p.save(out + "_wet.ppm");
    p.wait(2.5f);
    p.dry();
    p.save(out + "_dry.ppm");
}

// Dragged across wet strokes.
void wipe(const std::string& out, int sf)
{
    Page p;
    p.init(620, 420, sf);
    float softs[4] = {1, .7f, .3f, 0}, shapes[4] = {0, 1, 2, 0};
    for (int i = 0; i < 4; ++i) {
        float x = 78 + 155 * float(i);
        p.tool(CARNET_TOOL_INK, 24, i % 2 ? kBlue : kInk, .7f, .5f);
        p.line(x - 65, 60, x + 65, 60, .9f, 600);
        p.tool(CARNET_TOOL_INK, 24, i % 2 ? kRed : kBlue, .7f, .5f);
        p.line(x - 65, 125, x + 65, 125, .9f, 600);
        p.sponge(32, softs[i], shapes[i]);
        p.stroke([=](float u) { return float2{x + 10 * std::sin(u * 4), 22 + 370 * u}; },
                 [](float u) { return .75f * std::min(1.0f, std::min(u, 1 - u) * 10 + .3f); }, 700);
    }
    p.save(out + "_wet.ppm");
    p.wait(2.5f);
    p.dry();
    p.save(out + "_dry.ppm");
}

// Wet paint: pressed (left), dragged (right).
void oil(const std::string& out, int sf)
{
    Page p;
    p.init(760, 420, sf);
    simd_float4 c[3] = {kRed, kBlue, kYellow};
    for (int i = 0; i < 3; ++i) {
        p.tool(CARNET_TOOL_OIL, 34, c[i], .8f);
        p.line(20, 55 + 72 * float(i), 270, 55 + 72 * float(i), .95f, 420);
        p.tool(CARNET_TOOL_OIL, 34, c[i], .8f);
        p.line(320, 55 + 72 * float(i), 740, 55 + 72 * float(i), .95f, 420);
    }
    p.sponge(34, 1);
    p.press(75, 70, .8f); p.press(75, 340, .8f);
    p.sponge(34, 0);
    p.press(160, 110, .8f); p.press(160, 340, .8f);
    p.sponge(34, .5f, 2);
    p.press(235, 180, .8f); p.press(235, 340, .8f);
    float softs[4] = {1, .7f, .3f, 0}, shapes[4] = {0, 1, 2, 0};
    for (int i = 0; i < 4; ++i) {
        float x = 370 + 105 * float(i);
        p.sponge(34, softs[i], shapes[i]);
        p.stroke([=](float u) { return float2{x + 8 * std::sin(u * 4), 18 + 375 * u}; },
                 [](float u) { return .75f * std::min(1.0f, std::min(u, 1 - u) * 10 + .3f); }, 600);
    }
    p.save(out + ".ppm");
}

// Marker lines, dry sponge across them; then with wet ink over the marker,
// and paint beside it.
void marker(const std::string& out, int sf)
{
    Page p;
    p.init(620, 260, sf);
    for (int i = 0; i < 4; ++i) {
        p.tool(CARNET_TOOL_MARKER, 9, i % 2 ? kRed : kInk, .85f);
        p.line(20, 40 + 55 * float(i), 600, 44 + 55 * float(i), .8f, 500);
    }
    p.sponge(30, .7f);
    p.line(70, 15, 70, 245, .9f, 500);
    p.sponge(30, 0);
    p.line(170, 15, 170, 245, .9f, 500);
    // A blue wash over the marker, then wiped and dabbed.
    p.tool(CARNET_TOOL_INK, 30, kBlue, .5f, .7f);
    p.line(270, 60, 420, 60, .9f, 600);
    p.line(270, 110, 420, 110, .9f, 600);
    p.line(270, 170, 420, 170, .9f, 600);
    p.sponge(30, .5f);
    p.line(310, 15, 310, 245, .9f, 500);
    p.press(385, 90, .9f);
    // Yellow paint, dragged onto the marker.
    p.tool(CARNET_TOOL_OIL, 24, kYellow, .8f);
    p.line(470, 68, 590, 68, .9f, 400);
    p.sponge(28, .5f);
    p.line(530, 40, 530, 245, .85f, 500);
    p.wait(2);
    p.dry();
    p.save(out + ".ppm");
}

// Pencil of several grades, a soft sponge across the upper half and a hard
// one across the lower.
void pencil(const std::string& out, int sf)
{
    Page p;
    float grades[6] = {0, 4.0f / 15, 6.0f / 15, 8.0f / 15, 11.0f / 15, 1};
    p.init(720, 420, sf);
    for (int g = 0; g < 6; ++g) {
        float x0 = 12 + 118 * float(g);
        p.tool(CARNET_TOOL_PENCIL, 4, kLead, 1);
        p.e.U.tool.hardness = grades[g];
        for (int row = 0; row < 2; ++row) {
            float y0 = 20 + 200 * float(row);
            for (int i = 0; i < 16; ++i) {
                float y = y0 + 6 * float(i);
                p.stroke([=](float u) { return float2{x0 + 78 * u, y + 5 - 10 * u}; }, [](float) { return .75f; }, 2500);
            }
            p.line(x0, y0 + 130, x0 + 78, y0 + 124, .85f, 1500);
            p.line(x0, y0 + 145, x0 + 78, y0 + 139, .85f, 1500);
        }
    }
    for (int row = 0; row < 2; ++row)
        for (int g = 0; g < 6; ++g) {
            float x = 12 + 118 * float(g), y = 20 + 200 * float(row);
            p.sponge(20, row ? 0 : 1);
            p.line(x + 28, y + 40, x + 114, y + 40, .8f, 500);
            p.stroke([=](float u) { return float2{x + 40 + 8 * std::sin(u * 12.6f), y + 78 + 100 * u}; },
                     [](float u) { return .8f * std::min(1.0f, std::min(u, 1 - u) * 8 + .3f); }, 500);
        }
    p.save(out + ".ppm");
}

}  // namespace

int main(int argc, char** argv)
{
    std::string dir = argc > 1 ? argv[1] : ".";
    int sf = argc > 2 ? std::atoi(argv[2]) : CARNET_SURFACE_WATERCOLOR;
    gScale = argc > 3 ? float(std::atof(argv[3])) : 1;
    std::vector<std::pair<std::string, void (*)(const std::string&, int)>> all = {
        {"dab", dab}, {"wipe", wipe}, {"oil", oil}, {"marker", marker}, {"pencil", pencil}};
    for (auto& s : all) {
        bool on = argc <= 4;
        for (int i = 4; i < argc; ++i) on |= s.first == argv[i];
        if (on) s.second(dir + "/sponge_" + s.first + "_s" + std::to_string(sf), sf);
    }
    return 0;
}
