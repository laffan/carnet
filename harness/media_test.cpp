// Small deterministic swatches through the CPU mirror of the Metal kernels.
#include "engine.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <future>

namespace {

int failures = 0;

void check(bool passes, const char* message)
{
    if (passes) return;
    std::fprintf(stderr, "FAIL: %s\n", message);
    ++failures;
}

CarnetDab contact(float x, float y, float pressure, float seed = 0.271f)
{
    CarnetDab d{};
    d.pos = {x, y};
    d.dir = {1, 0};
    d.azimuth = {0, 1};
    d.altitude = 1.45f;
    d.pressure = pressure;
    d.reservoir = 1;
    d.seed = seed;
    return d;
}

struct PencilReading { double mean, deviation; };

PencilReading pencilLine(float pressure)
{
    Engine e;
    e.init(96, 40, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
    e.U.tool.kind = CARNET_TOOL_PENCIL;
    e.U.tool.radius = 4;
    e.U.tool.load = 1;
    std::vector<CarnetDab> line;
    for (int x = 10; x <= 85; ++x) {
        auto d = contact(float(x), 20, pressure);
        d.ds = 1;
        d.dt = 1.0f / 300;
        d.speed = 300;
        line.push_back(d);
        if (line.size() == 3) {
            e.pencil(line);
            line.clear();
        }
    }
    e.pencil(line);
    std::vector<uint8_t> image;
    e.composite(image);
    double sum = 0, squares = 0;
    int n = 0;
    for (int x = 18; x < 78; ++x) {
        for (int y : {19, 20}) {
            double gray = image[(y * e.W + x) * 3 + 1];
            sum += gray;
            squares += gray * gray;
            ++n;
        }
    }
    double mean = sum / n;
    return {mean, std::sqrt(squares / n - mean * mean)};
}

struct InkReading { double water, pigment, outside, filmLifetime; };

// Verify both the mobile and fixed pigment on every solver step. A clamp
// hiding a negative flux at one edge should show up as a mass gain here.
bool conserved(const Engine& e, const double (&deposited)[3])
{
    double mass[3]{};
    for (size_t i = 0; i < e.ink.d.size(); ++i) {
        float4 ink = e.ink.d[i], stain = e.stain.d[i];
        if (!(ink.w >= 0 && std::isfinite(ink.w))) return false;
        for (int c = 0; c < 3; ++c) {
            if (!(ink[c] >= 0 && stain[c] >= 0)) return false;
            mass[c] += ink[c] + stain[c];
        }
    }
    for (float4 m : e.cField.d)
        if (!(m.z >= 0 && m.z <= 1.00001f && std::isfinite(m.x) && std::isfinite(m.y))) return false;
    for (int c = 0; c < 3; ++c)
        if (!(std::abs(mass[c] - deposited[c]) <= .005 * deposited[c] + .00001)) return false;
    return true;
}

InkReading inkSpot(int surface, float water, float pressure, float dt, bool dropFrames = false, bool corner = false)
{
    Engine e;
    e.init(64, 64, surface, 264.0f / 25.4f);
    e.U.tool.kind = CARNET_TOOL_INK;
    e.U.tool.radius = 10;
    e.U.tool.load = 1;
    e.U.tool.water = water;
    e.U.tool.color = {.04f, .13f, .4f, 1};
    auto d = contact(corner ? 0.5f : 32.0f, corner ? 63.5f : 32.0f, pressure);
    d.dt = 1.0f / 60;
    e.inkDeposit({d, d, d});   // 50 ms of contact at the same spot
    auto initial = e.ink.d;
    InkReading result{};
    double deposited[3]{};
    for (auto pixel : initial) {
        for (int c = 0; c < 3; ++c) deposited[c] += pixel[c];
        result.water += pixel.w;
        result.pigment += pixel.x;
    }
    check(result.water > 0 && result.pigment > 0, "the brush deposited water and pigment");
    // Water in the fibres can outlast the surface film. Time the film itself.
    for (int step = 0; step < 30 / dt; ++step) {
        float interval = dropFrames && step % 6 == 0 ? 3 * dt : dt;
        // A missed refresh is one longer step: transport is bounded per step.
        e.inkSimStep(interval);
        check(conserved(e, deposited), "pigment conserved, fields finite and nonnegative through drying");
        result.filmLifetime += interval;
        if (std::none_of(e.ink.d.begin(), e.ink.d.end(), [](float4 px){ return px.w > 0; })) break;
    }
    double dryPigment = 0;
    bool valid = true;
    for (size_t i = 0; i < initial.size(); ++i) {
        auto st = e.stain.d[i];
        valid &= std::isfinite(st.x) && st.x >= 0 && e.ink.d[i].w == 0;
        dryPigment += st.x;
        if (initial[i].w == 0) result.outside += st.x;
    }
    check(valid, "surface film dries naturally, leaving finite nonnegative stain");
    check(std::abs(dryPigment - result.pigment) < result.pigment * .005,
          "flow, settling and drying conserve deposited pigment within 0.5%");
    result.outside /= result.pigment;
    std::printf("surface %d, water %.2f, pressure %.2f, %.0f Hz: %6.2f film, %6.2f pigment, %.1f%% moved beyond nib, %.2f s to dry\n",
                surface, water, pressure, 1 / dt, result.water, result.pigment, result.outside * 100, result.filmLifetime);
    return result;
}

// Track the red absorption channel of a blue touch independently of the
// pale band beneath it. Measure displacement *within* the original band.
void wetInWet(bool dryFirst)
{
    Engine e;
    e.init(96, 48, CARNET_SURFACE_WATERCOLOR, 264.0f / 25.4f);
    e.U.tool.kind = CARNET_TOOL_INK;
    e.U.tool.radius = 11;
    e.U.tool.load = 1;
    e.U.tool.water = 1;
    e.U.tool.color = {1, .92f, .65f, 1};
    std::vector<CarnetDab> band;
    for (int x = 10; x < 84; x += 2) {
        auto d = contact(x, 24, .72f);
        d.dt = 1.0f / 100;
        d.ds = 2;
        d.speed = 200;
        band.push_back(d);
    }
    e.inkDeposit(band);
    auto wash = e.ink.d;
    if (dryFirst) e.dryAll();
    auto oldStain = e.stain.d;
    e.U.tool.radius = 5;
    e.U.tool.water = .50f;
    e.U.tool.color = {.03f, .12f, 1, 1};
    auto d = contact(28, 24, .8f);
    d.dt = 1.0f / 50;
    e.beginInkStroke(0);   // a second stroke, into the band
    e.inkDeposit({d, d, d});
    auto initial = e.ink.d;

    double total = 0;
    for (auto pixel : initial) total += pixel.x;
    for (int step = 1; step <= 60; ++step) {
        e.inkSimStep(1.0f / 60);
        if (step != 15 && step != 60) continue;
        double inside = 0, outside = 0;
        bool glazeIntact = true;
        for (size_t i = 0; i < initial.size(); ++i) {
            if (initial[i].x == 0) {
                double blue = e.ink.d[i].x + e.stain.d[i].x;
                if (wash[i].w > 0) inside += blue;
                else outside += blue;
            }
            if (dryFirst && e.stain.d[i].z != oldStain[i].z) glazeIntact = false;
        }
        std::printf("%s band at %.2f s: %.1f%% of tracer moved within band, %.1f%% outside\n",
                    dryFirst ? "Dry" : "Wet", step / 60.0, inside * 100 / total, outside * 100 / total);
        if (!dryFirst) check(inside > .04 * total && inside > outside, "colour front travels within the wet stroke after lift");
        check(glazeIntact, "a crossing leaves the dry underlying glaze fixed");
    }
}

// Cross-section of a long, uniformly loaded wash. Compare its dry rim to
// the centre and look for more trapped pigment in the cold-press hollows.
void dryProfile(int surface)
{
    Engine e;
    e.init(96, 56, surface, 264.0f / 25.4f);
    e.U.tool.kind = CARNET_TOOL_INK;
    e.U.tool.radius = 12;
    e.U.tool.load = 1;
    e.U.tool.water = .8f;
    e.U.tool.color = {.04f, .15f, .30f, 1};
    for (int x = 10; x < 86; x += 2) {
        auto d = contact(x, 28, .8f);
        d.ds = 2;
        d.dt = .008f;
        e.inkDeposit({d});
    }
    for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
    double row[56]{}, meanHeight = 0, meanDensity = 0, product = 0;
    int count = 0;
    for (int y = 0; y < e.H; ++y) for (int x = 26; x < 70; ++x) {
        float density = e.stain.read(x, y).x, height = e.paper.read(x, y).x;
        row[y] += density / 44;
        if (std::abs(y - 28) < 5) {
            meanHeight += height;
            meanDensity += density;
            product += height * density;
            ++count;
        }
    }
    double core = (row[27] + row[28]) / 2;
    double rim = *std::max_element(row + 37, row + 49);
    double covariance = product / count - meanDensity / count * meanHeight / count;
    std::printf("Surface %d dry profile: rim/core %.2f, height-density covariance %.5f\n", surface, rim / core, covariance);
    if (surface == CARNET_SURFACE_WATERCOLOR)
        check(covariance < 0, "cold-press hollows trap more pigment");
    if (surface == CARNET_SURFACE_FLAT)
        check(rim > core, "the drying wash leaves a tide mark on Bristol");
}

// A short horizontal ink stroke at y, dabs every 2 px.
std::vector<CarnetDab> inkLine(float x0, float x1, float y, float pressure)
{
    std::vector<CarnetDab> dabs;
    for (float x = x0; x <= x1; x += 2) {
        auto d = contact(x, y, pressure);
        d.ds = 2;
        d.dt = 1.0f / 120;
        d.speed = 240;
        dabs.push_back(d);
    }
    return dabs;
}

// The paper is a separate layer: switching it keeps every mark, and
// switching back restores the identical image.
void paperSwitch()
{
    Engine e;
    e.init(96, 48, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
    e.U.tool.kind = CARNET_TOOL_PENCIL;
    e.U.tool.radius = 3;
    e.U.tool.load = 1;
    e.U.tool.color = {.004f, .0043f, .0052f, 1};
    auto pencilDabs = inkLine(8, 88, 12, .7f);
    e.pencil(pencilDabs);
    e.U.tool.kind = CARNET_TOOL_INK;
    e.U.tool.radius = 8;
    e.U.tool.water = .4f;
    e.U.tool.color = {.05f, .1f, .5f, 1};
    e.inkDeposit(inkLine(8, 88, 34, .7f));
    for (int i = 0; i < 30; ++i) e.inkSimStep(1.0f / 60);
    e.dryAll();
    std::vector<uint8_t> flat, graph, back;
    e.composite(flat);
    auto layers = e.stain.d;
    auto pencilLayer = e.surf.d;
    e.setSurface(CARNET_SURFACE_GRAPH);
    e.composite(graph);
    e.setSurface(CARNET_SURFACE_FLAT);
    e.composite(back);
    bool kept = true;
    for (size_t i = 0; i < layers.size(); ++i)
        kept &= layers[i].x == e.stain.d[i].x && pencilLayer[i].x == e.surf.d[i].x;
    check(kept, "changing the paper leaves ink and pencil untouched");
    check(graph != flat, "changing the paper changes the image");
    check(back == flat, "switching the paper back restores the identical image");
}

// Transparent export: nothing where nothing was drawn, a glaze keeps its
// colour over white, and white paint stays opaque.
void transparentExport()
{
    Engine e;
    e.init(96, 48, CARNET_SURFACE_WATERCOLOR, 264.0f / 25.4f);
    std::vector<uint8_t> rgba, view;
    e.compositeClear(rgba);
    bool empty = true;
    for (size_t i = 0; i < rgba.size(); i += 4) empty &= rgba[i + 3] == 0;
    check(empty, "an empty canvas exports fully transparent");

    e.U.tool.kind = CARNET_TOOL_INK;
    e.U.tool.radius = 8;
    e.U.tool.load = 1;
    e.U.tool.water = .5f;
    e.U.tool.color = {.9f, .5f, .02f, 1};
    e.inkDeposit(inkLine(8, 44, 24, .7f));
    for (int i = 0; i < 600 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
    e.U.tool.kind = CARNET_TOOL_OIL;
    e.U.tool.radius = 10;
    e.U.tool.color = {.95f, .95f, .94f, 1};
    e.U.tool.bristles = 16;
    auto oilDabs = inkLine(58, 88, 24, .8f);
    e.oilBrushLoad(oilDabs[0], 1);
    for (auto& d : oilDabs) e.oilDab(d);
    e.compositeClear(rgba);
    std::vector<uint8_t> white;
    e.compositeRGBA(white, true);
    // Over white, the export reproduces the flat-white composite.
    int worst = 0;
    for (size_t i = 0; i < rgba.size(); i += 4)
        for (int c = 0; c < 3; ++c)
            worst = std::max(worst, std::abs(int(rgba[i + c]) + 255 - int(rgba[i + 3]) - int(white[i + c])));
    check(worst <= 1, "the transparent export over white matches the flat-white composite");
    auto alphaAt = [&](int x, int y) { return int(rgba[(size_t(y) * e.W + x) * 4 + 3]); };
    check(alphaAt(26, 24) > 30 && alphaAt(26, 24) < 250, "ink exports as a partly transparent glaze");
    check(alphaAt(73, 24) > 240, "white paint exports opaque");
    std::printf("export alpha: ink %d, white paint %d\n", alphaAt(26, 24), alphaAt(73, 24));
}

// Pencil takes the tool colour; graphite stays neutral.
void pencilColour()
{
    auto core = [](float3 colour) {
        Engine e;
        e.init(96, 40, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = CARNET_TOOL_PENCIL;
        e.U.tool.radius = 4;
        e.U.tool.load = 1;
        e.U.tool.color = carnet::f4(colour, 1);
        e.pencil(inkLine(10, 85, 20, .9f));
        std::vector<uint8_t> img;
        e.composite(img);
        double sum[3]{};
        for (int x = 20; x < 76; ++x)
            for (int c = 0; c < 3; ++c) sum[c] += img[(20 * e.W + x) * 3 + c] / 56.0;
        return carnet::f3(float(sum[0]), float(sum[1]), float(sum[2]));
    };
    float3 red = core(carnet::f3(.75f, .03f, .02f)), graphite = core(carnet::f3(.004f, .0043f, .0052f));
    std::printf("pencil core sRGB: red %.0f %.0f %.0f, graphite %.0f %.0f %.0f\n",
                red.x, red.y, red.z, graphite.x, graphite.y, graphite.z);
    check(red.x > red.y + 60 && red.x > red.z + 60, "a red pencil lays red");
    check(std::abs(graphite.x - graphite.z) < 12 && graphite.y < 60, "graphite stays dark and neutral");
}

// Brush presence: the hairs leave lines along the stroke. Measured as the
// spread of dried density across the stroke after smoothing along it.
double hairLines(float presence, float water)
{
    Engine e;
    e.init(120, 48, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
    e.U.tool.kind = CARNET_TOOL_INK;
    e.U.tool.radius = 14;
    e.U.tool.load = 1;
    e.U.tool.water = water;
    e.U.tool.presence = presence;
    e.U.tool.color = {.05f, .1f, .4f, 1};
    e.inkDeposit(inkLine(10, 110, 24, .8f));
    for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
    e.dryAll();
    // Mean density per row over the middle of the stroke, then the mean
    // absolute second difference across rows (line contrast), relative.
    double row[48]{};
    for (int y = 0; y < 48; ++y)
        for (int x = 30; x < 90; ++x) row[y] += e.stain.read(x, y).x / 60;
    double lines = 0, level = 0;
    for (int y = 16; y < 32; ++y) {
        lines += std::abs(row[y - 1] - 2 * row[y] + row[y + 1]);
        level += row[y];
    }
    return lines / level;
}

// A clean wet brush (no ink, all water) through a wet stroke carries its
// colour along; through a dried stroke it changes nothing.
void waterBlend()
{
    for (bool dried : {false, true}) {
        Engine e;
        e.init(80, 96, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.radius = 10;
        e.U.tool.load = 1;
        e.U.tool.water = .3f;
        e.U.tool.color = {.05f, .1f, .5f, 1};
        e.inkDeposit(inkLine(10, 70, 30, .8f), 0);
        for (int i = 0; i < 12; ++i) e.inkSimStep(1.0f / 60);
        if (dried) e.dryAll();
        double before = 0;
        for (size_t i = 0; i < e.ink.d.size(); ++i) before += e.ink.d[i].x + e.stain.d[i].x;
        auto oldStain = e.stain.d;
        // The water brush, top to bottom across the stroke.
        e.U.tool.load = 0;
        e.U.tool.water = 1;
        e.U.tool.radius = 12;
        std::vector<CarnetDab> down;
        for (float y = 8; y <= 88; y += 3) {
            auto d = contact(40, y, .7f);
            d.dir = {0, 1};
            d.ds = 3;
            d.dt = 1.0f / 120;
            d.speed = 360;
            d.reservoir = 1;
            down.push_back(d);
        }
        e.oilBrushLoad(down[0], 0, CARNET_EXCHANGE_INK);
        e.beginInkStroke(.1);
        for (auto& d : down) {
            e.inkDeposit({d}, .1);
            e.brushDab(d, CARNET_EXCHANGE_INK, .1);
        }
        for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        double after = 0, carried = 0, underBrush = 0, stainLost = 0;
        bool fixed = true;
        for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) {
            size_t i = size_t(y) * e.W + x;
            double m = e.ink.d[i].x + e.stain.d[i].x;
            after += m;
            if (y > 45) carried += m;
            if (std::abs(x - 40) > 20) fixed &= e.stain.d[i].x >= oldStain[i].x - 1e-4f;
            else { underBrush += oldStain[i].x; stainLost += oldStain[i].x - e.stain.d[i].x; }
        }
        if (dried) {
            double lifted = stainLost / std::max(underBrush, 1e-9);
            std::printf("water brush over dried ink: %.1f%% of the stain under it lifted\n", lifted * 100);
            check(fixed, "a water brush leaves dried ink away from it alone");
            check(lifted < .001, "a water brush does not lift dried ink");
        } else {
            std::printf("water brush: %.1f%% of the stroke's pigment carried below it, %.2f%% change in total\n",
                        carried / before * 100, (after - before) / before * 100);
            check(carried > .05 * before, "a clean wet brush pushes wet ink along its path");
            // It lets the ink go again within a few dabs: pushed, not taken.
            check(after < before * 1.001 && after > before * .95, "a wet brush pushes wet ink without taking it away");
        }
    }
}

// A sponge held on a wet wash drinks the water under it within a fraction
// of a second, with the pigment suspended in it, and wet ink around it runs
// in toward it; dried ink is left alone.
void sponge()
{
    for (bool dried : {false, true}) {
        Engine e;
        e.init(96, 64, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.radius = 22;
        e.U.tool.load = 1;
        e.U.tool.water = 1;
        e.U.tool.color = {.05f, .1f, .5f, 1};
        e.inkDeposit(inkLine(10, 86, 32, .9f), 0);
        for (int i = 0; i < 6; ++i) e.inkSimStep(1.0f / 60);
        if (dried) e.dryAll();
        auto sum = [&](bool water, float r) {
            double s = 0;
            for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) {
                if (std::hypot(x + .5f - 48, y + .5f - 32) > r) continue;
                float4 v = e.ink.read(x, y);
                s += water ? v.w : v.x + v.y + v.z + e.stain.read(x, y).x;
            }
            return s;
        };
        double water0 = sum(true, 6), pigment0 = sum(false, 1e9);
        auto stain0 = e.stain.d;
        e.U.tool.kind = CARNET_TOOL_SPONGE;
        e.U.tool.radius = 12;
        e.U.tool.load = .8f;
        // Held still for a quarter of a second.
        for (int i = 0; i < 30; ++i) {
            auto d = contact(48, 32, .7f);
            d.dt = 1.0f / 120;
            e.spongeDab(d, .1);
            if (i % 2) e.inkSimStep(1.0f / 60);
        }
        double water1 = sum(true, 6), pigment1 = sum(false, 1e9);
        if (dried) {
            bool same = true;
            for (size_t i = 0; i < stain0.size(); ++i) same &= e.stain.d[i].x == stain0[i].x;
            check(same && water1 == 0, "a sponge leaves dried ink alone");
        } else {
            std::printf("sponge, 0.25 s: water under it %.2f -> %.2f, %.1f%% of the wash's pigment taken\n",
                        water0, water1, (pigment0 - pigment1) / pigment0 * 100);
            check(water1 < water0 * .25, "a sponge drinks the water under it within a quarter second");
            check(pigment1 < pigment0 && pigment1 > pigment0 * .5, "a sponge takes suspended pigment with the water, not the wash");
        }
    }
}

// The sponge dragged through each medium: it smears wet ink, smears and
// mixes wet paint, smudges pencil, and leaves dried ink alone. An ink brush
// with neither ink nor water blots wet ink up without smearing it.
void spongeSmears()
{
    auto drag = [](Engine& e, bool sponge, float x0, float x1, float y, float radius) {
        std::vector<CarnetDab> path;
        for (float x = x0; x <= x1; x += 3) {
            auto d = contact(x, y, .8f);
            d.ds = 3;
            d.dt = 1.0f / 120;
            d.speed = 360;
            d.reservoir = 1;
            path.push_back(d);
        }
        e.U.tool.radius = radius;
        e.U.tool.kind = sponge ? CARNET_TOOL_SPONGE : CARNET_TOOL_INK;
        if (sponge) e.spongeRinse();
        else e.oilBrushLoad(path[0], e.U.tool.load, CARNET_EXCHANGE_INK);
        e.beginInkStroke(.1);
        for (auto& d : path) {
            if (sponge) { e.spongeDab(d, .1); continue; }
            e.inkDeposit({d}, .1);
            e.brushDab(d, CARNET_EXCHANGE_INK, .1);
        }
    };
    // Region sums: inside the original mark (x < 50) and beyond it.
    auto split = [](const Engine& e, auto value, double& in, double& beyond) {
        in = beyond = 0;
        for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) (x < 50 ? in : beyond) += value(x, y);
    };

    {   // Pencil: graphite wiped along onto clean paper.
        Engine e;
        e.init(100, 48, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = CARNET_TOOL_PENCIL;
        e.U.tool.radius = 4;
        e.U.tool.load = 1;
        e.U.tool.color = {.004f, .0043f, .0052f, 1};
        for (int row = 16; row <= 32; row += 3) e.pencil(inkLine(8, 46, float(row), 1));
        auto g = [&](int x, int y) { return double(e.surf.read(x, y).x); };
        double in0, beyond0, in1, beyond1;
        split(e, g, in0, beyond0);
        e.U.tool.load = .8f;
        drag(e, true, 20, 80, 24, 12);
        split(e, g, in1, beyond1);
        std::printf("sponge on pencil: graphite beyond the hatching %.1f -> %.1f, in it %.1f -> %.1f\n",
                    beyond0, beyond1, in0, in1);
        check(beyond1 > .03 * in0 && in1 < in0, "a sponge smudges graphite along the stroke");
        check(in1 + beyond1 <= in0 + beyond0 + 1e-3, "a smudge creates no graphite");
    }
    {   // Oil: paint picked up and laid further on, two colours mixed.
        Engine e;
        e.init(100, 48, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = CARNET_TOOL_OIL;
        e.U.tool.radius = 10;
        e.U.tool.load = 1;
        e.U.tool.bristles = 30;
        for (int c = 0; c < 2; ++c) {
            e.U.tool.color = c ? carnet::f4(.6f, .05f, .03f, 1) : carnet::f4(.04f, .1f, .55f, 1);
            std::vector<CarnetDab> stroke;
            for (float x = 8; x <= 46; x += 2) {
                auto d = contact(x, c ? 30.0f : 18.0f, .9f);
                d.ds = 2;
                d.dt = 1.0f / 120;
                d.reservoir = 1;
                stroke.push_back(d);
            }
            e.oilBrushLoad(stroke[0], 1);
            for (auto& d : stroke) e.oilDab(d);
        }
        auto v = [&](int x, int y) { return double(e.oil.read(x, y).w); };
        double in0, beyond0, in1, beyond1;
        split(e, v, in0, beyond0);
        e.U.tool.load = .8f;
        drag(e, true, 20, 80, 24, 14);
        split(e, v, in1, beyond1);
        // Mixed: the smear beyond holds both the blue and the red.
        double red = 0, blue = 0;
        for (int y = 0; y < e.H; ++y) for (int x = 56; x < e.W; ++x) {
            float4 o = e.oil.read(x, y);
            red += o.w * o.x;
            blue += o.w * o.z;
        }
        std::printf("sponge on wet paint: volume beyond %.1f -> %.1f, in the strokes %.1f -> %.1f, red %.2f blue %.2f beyond\n",
                    beyond0, beyond1, in0, in1, red, blue);
        check(beyond1 > .02 * in0, "a sponge smears wet paint along the stroke");
        check(red > .1 * blue && blue > .1 * red, "a sponge drags two wet colours together");
        check(in1 + beyond1 <= in0 + beyond0 + 1e-3, "a smear creates no paint");
    }
    {   // Its face: a sponge pressed into wet paint prints its holes,
        // fine for a soft kitchen sponge, coarse for a hard sea sponge.
        double lag[2]{}, spread[2]{};
        const int prints = 6;
        for (int k = 0; k < 2 * prints; ++k) {
            int hard = k % 2;
            Engine e;
            e.init(96, 96, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
            e.U.tool.kind = CARNET_TOOL_OIL;
            e.U.tool.radius = 30;
            e.U.tool.load = 1;
            e.U.tool.bristles = 30;
            e.U.tool.color = carnet::f4(.6f, .05f, .03f, 1);
            std::vector<CarnetDab> stroke;
            for (float x = 10; x <= 86; x += 2) {
                auto d = contact(x, 48, .9f);
                d.ds = 2;
                d.dt = 1.0f / 120;
                d.reservoir = 1;
                stroke.push_back(d);
            }
            e.oilBrushLoad(stroke[0], 1);
            for (auto& d : stroke) e.oilDab(d);
            e.U.tool.kind = CARNET_TOOL_SPONGE;
            e.U.tool.radius = 24;
            e.U.tool.load = .8f;
            e.U.tool.paintDensity = hard ? 0.0f : 1.0f;
            auto d = contact(48, 48, .8f);
            d.dt = 1.0f / 120;
            d.seed = .07f + .15f * float(k / 2);
            e.spongeRinse();
            for (int i = 0; i < 12; ++i) e.spongeDab(d, .1);
            // Paint left in the middle of the print: its spread, and how alike
            // neighbours 2 px apart are (high when the holes are large).
            double n = 0, m = 0, m2 = 0, c = 0;
            for (int y = 36; y < 60; ++y) for (int x = 36; x < 56; ++x) {
                double a = e.oil.read(x, y).w, b = e.oil.read(x + 2, y).w;
                n++; m += a; m2 += a * a; c += a * b;
            }
            m /= n;
            double var = m2 / n - m * m;
            spread[hard] += std::sqrt(std::max(var, 0.0)) / std::max(m, 1e-6) / prints;
            lag[hard] += (var > 0 ? (c / n - m * m) / var : 0) / prints;
        }
        std::printf("sponge print in wet paint: spread %.2f soft, %.2f hard; likeness 2 px apart %.2f soft, %.2f hard\n",
                    spread[0], spread[1], lag[0], lag[1]);
        check(spread[0] > .1 && spread[1] > .1, "a sponge's face prints a texture into wet paint");
        check(lag[1] > lag[0] + .2, "a hard sea sponge prints coarser than a soft kitchen sponge");
    }
    for (bool sponge : {true, false}) {
        // Wet ink: the sponge smears it on; an empty dry brush lifts it.
        Engine e;
        e.init(100, 48, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.radius = 14;
        e.U.tool.load = 1;
        e.U.tool.water = .6f;
        e.U.tool.color = {.05f, .1f, .5f, 1};
        e.inkDeposit(inkLine(8, 44, 24, .9f), 0);
        for (int i = 0; i < 6; ++i) e.inkSimStep(1.0f / 60);
        auto m = [&](int x, int y) { return double(e.ink.read(x, y).x + e.stain.read(x, y).x); };
        double in0, beyond0, in1, beyond1;
        split(e, m, in0, beyond0);
        e.U.tool.load = sponge ? .8f : 0.0f;
        e.U.tool.water = 0;
        drag(e, sponge, 14, 80, 24, 10);
        for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        split(e, m, in1, beyond1);
        if (sponge) {
            std::printf("sponge through wet ink: pigment beyond %.2f -> %.2f, in the stroke %.2f -> %.2f\n",
                        beyond0, beyond1, in0, in1);
            check(beyond1 > beyond0 + .03 * in0, "a sponge smears wet ink along the stroke");
        } else {
            std::printf("empty dry ink brush through wet ink: pigment beyond %.2f -> %.2f, in the stroke %.2f -> %.2f\n",
                        beyond0, beyond1, in0, in1);
            check(in1 < in0 * .9, "an empty dry ink brush lifts wet ink");
            check(beyond1 < beyond0 + .01 * in0, "an empty dry ink brush does not smear what it lifts");
        }
    }
}

// What a sponge holds, summed over it, in canvas pixels' worth: channel 0
// pigment (all three), 3 water; paint and graphite amounts.
double held(const Tex4& t, float radius, int channel)
{
    double s = 0;
    for (const float4& v : t.d) s += channel == 3 ? v.w : v.x + v.y + v.z;
    return s * 4 * radius * radius / double(t.d.size());
}

// A sponge pressed for a sixth of a second at (x, y).
void press(Engine& e, float x, float y, float seed, float& t, float pressure = .75f)
{
    e.spongeSoak();
    for (int i = 0; i < 20; ++i) {
        auto d = contact(x, y, pressure * std::min(1.0f, std::min(i + .5f, 19.5f - i) / 4));
        d.dt = 1.0f / 120;
        d.seed = seed;
        e.spongeDab(d, t);
        t += 1.0f / 120;
        e.inkFrame(t);
    }
}

// Dabbing wet ink: some of its colour comes off and stays in the sponge,
// none is lost, and it prints on clean paper, paler each time, until the
// sponge is rinsed.
void spongeHolds()
{
    for (int surface : {CARNET_SURFACE_FLAT, CARNET_SURFACE_WATERCOLOR}) {
        Engine e;
        e.init(420, 70, surface, 264.0f / 25.4f);
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.radius = 22;
        e.U.tool.load = .7f;
        e.U.tool.water = .5f;
        e.U.tool.color = {.012f, .02f, .06f, 1};
        float t = 0;
        e.inkDeposit(inkLine(14, 100, 35, .9f), 0);
        for (int i = 0; i < 24; ++i) { t += 1.0f / 120; e.inkFrame(t); }
        auto pigment = [&](int x0, int x1) {
            double s = 0;
            for (int y = 0; y < e.H; ++y) for (int x = x0; x < x1; ++x) {
                float4 a = e.ink.read(x, y), b = e.stain.read(x, y);
                s += a.x + a.y + a.z + b.x + b.y + b.z;
            }
            return s;
        };
        double all0 = pigment(0, e.W), under0 = pigment(44, 72);
        e.U.tool.kind = CARNET_TOOL_SPONGE;
        e.U.tool.radius = 20;
        e.U.tool.load = .8f;
        e.U.tool.paintDensity = .7f;
        e.spongeRinse();
        press(e, 58, 35, .37f, t);
        double under1 = pigment(44, 72), inSponge = held(e.spongeInkA, 20, 0);
        double all1 = pigment(0, e.W) + inSponge;
        // The same face each time (Keep Pattern): another touches more of
        // the paper, or less.
        double print[3];
        for (int k = 0; k < 3; ++k) {
            float x = 180 + 70 * float(k);
            press(e, x, 35, .11f, t);
            print[k] = pigment(int(x) - 30, int(x) + 30);
        }
        double all2 = pigment(0, e.W) + held(e.spongeInkA, 20, 0);
        e.spongeRinse();
        press(e, 390, 35, .5f, t);
        double rinsed = pigment(360, e.W);
        std::printf("sponge dabbed on wet ink, surface %d: colour under it %.0f -> %.0f, %.0f in the sponge; "
                    "prints %.0f, %.0f, %.0f, rinsed %.0f; all ink %.0f -> %.0f -> %.0f\n",
                    surface, under0, under1, inSponge, print[0], print[1], print[2], rinsed, all0, all1, all2);
        check(under1 < under0 * .8 && under1 > under0 * .2, "a dab lifts some of a wet stroke's colour, not all");
        check(inSponge > (under0 - under1) * .5, "the colour a dab lifts stays in the sponge");
        check(print[0] > .1 * inSponge && print[0] > print[1] * 1.1 && print[1] > print[2] * 1.1 && print[2] > 0,
              "the sponge prints what it holds, paler each time");
        check(rinsed == 0, "a rinsed sponge prints nothing");
        check(std::abs(all1 - all0) < .02 * all0 && std::abs(all2 - all0) < .03 * all0,
              "ink the sponge moves is neither made nor lost");
    }
}

// Marker lines, and ink that has dried, under a wet wash: the sponge takes
// the wash and leaves them.
void spongeLeavesDryMarks()
{
    for (bool marker : {true, false}) {
        double left[2][2];
        for (bool wash : {false, true}) {
            Engine e;
            e.init(130, 80, CARNET_SURFACE_WATERCOLOR, 264.0f / 25.4f);
            e.U.tool.color = {.45f, .02f, .02f, 1};
            if (marker) {
                e.U.tool.kind = CARNET_TOOL_MARKER;
                e.U.tool.radius = 7;
                e.U.tool.load = .85f;
                std::vector<CarnetDab> line;
                for (float y = 5; y <= 75; y += 1.5f) {
                    auto d = contact(65, y, .8f, .5f);
                    d.dir = carnet::f2(0, 1);
                    d.ds = 1.5f;
                    d.travel = y - 5;
                    line.push_back(d);
                }
                e.marker(line);
            } else {
                e.U.tool.kind = CARNET_TOOL_INK;
                e.U.tool.radius = 7;
                e.U.tool.load = 1;
                e.U.tool.water = .2f;
                e.inkDeposit(inkLine(20, 110, 40, .9f), 0);
                for (int i = 0; i < 30; ++i) e.inkSimStep(1.0f / 60);
                e.dryAll();
            }
            auto stain0 = e.stain.d;
            float t = 0;
            if (wash) {
                e.U.tool.kind = CARNET_TOOL_INK;
                e.U.tool.radius = 26;
                e.U.tool.load = .4f;
                e.U.tool.water = .8f;
                e.U.tool.color = {.02f, .09f, .45f, 1};
                e.inkDeposit(inkLine(20, 110, 40, .9f), 0);
                for (int i = 0; i < 60; ++i) { t += 1.0f / 120; e.inkFrame(t); }
            }
            e.U.tool.kind = CARNET_TOOL_SPONGE;
            e.U.tool.radius = 18;
            e.U.tool.load = 1;
            e.U.tool.paintDensity = .7f;
            e.spongeRinse();
            for (int pass = 0; pass < 3; ++pass) {
                e.spongeSoak();
                for (float x = 20; x <= 110; x += 2) {
                    auto d = contact(x, 40, .9f, .3f);
                    d.ds = 2;
                    d.dt = 1.0f / 240;
                    d.travel = x - 20;
                    e.spongeDab(d, t);
                    t += 1.0f / 240;
                    e.inkFrame(t);
                }
            }
            // The mark is red: its density in green and blue less any wash's.
            double was = 0, now = 0;
            for (size_t i = 0; i < stain0.size(); ++i) {
                if (stain0[i].y < .5f) continue;
                was += stain0[i].y;
                now += std::min(e.stain.d[i].y, stain0[i].y);
            }
            left[wash][0] = was;
            left[wash][1] = now;
        }
        std::printf("sponge over %s: %.1f%% of it left dry, %.1f%% scrubbed under a wet wash\n",
                    marker ? "marker" : "dried ink", left[0][1] / left[0][0] * 100, left[1][1] / left[1][0] * 100);
        check(left[0][1] == left[0][0], marker ? "a sponge leaves marker alone" : "a sponge leaves dry ink alone");
        check(left[1][1] > .97 * left[1][0], marker ? "a sponge lifting a wash off marker leaves the marker"
                                                    : "a sponge lifting a wash off dried ink leaves the dried ink");
    }
}

// Pencil by grade and by sponge: soft leads smudge, hard ones hardly do; a
// soft sponge smudges evenly, a hard one in streaks. Nothing is made or lost.
void spongeOnGrades()
{
    const char* names[3] = {"8B", "HB", "6H"};
    float grades[3] = {0, 8.0f / 15, 1};
    double beyond[2][3], streaks[2]{};
    for (int hard = 0; hard < 2; ++hard) {
        for (int g = 0; g < 3; ++g) {
            Engine e;
            e.init(110, 60, CARNET_SURFACE_GRAPH, 264.0f / 25.4f);
            e.U.tool.kind = CARNET_TOOL_PENCIL;
            e.U.tool.radius = 4;
            e.U.tool.load = 1;
            e.U.tool.hardness = grades[g];
            e.U.tool.color = {.004f, .0043f, .0052f, 1};
            for (int row = 10; row <= 50; row += 4) e.pencil(inkLine(8, 50, float(row), .75f));
            e.U.tool.hardness = 0;
            double all = 0, past = 0, sponge = 0;
            for (const float4& v : e.surf.d) all += v.x;
            e.U.tool.kind = CARNET_TOOL_SPONGE;
            e.U.tool.radius = 18;
            e.U.tool.load = .8f;
            e.U.tool.paintDensity = hard ? 0.0f : 1.0f;
            e.spongeRinse();
            for (float x = 24; x <= 82; x += 1.8f) {
                auto d = contact(x, 30, .8f, .3f);
                d.ds = 1.8f;
                d.dt = 1.0f / 240;
                d.travel = x - 24;
                e.spongeDab(d, 0);
            }
            double after = 0;
            for (int y = 0; y < e.H; ++y) for (int x = 0; x < e.W; ++x) {
                double v = e.surf.read(x, y).x;
                after += v;
                if (x >= 58) past += v;
            }
            for (const float4& v : e.spongeLeadA.d) sponge += v.w;
            sponge *= 4 * 18.0 * 18.0 / double(e.spongeLeadA.d.size());
            beyond[hard][g] = past / all;
            check(std::abs(after + sponge - all) < .02 * all, "a smudge makes no graphite and loses none");
            if (g == 0) {
                // Unevenness across the smudge, averaged along it.
                double m = 0, m2 = 0;
                int n = 0;
                for (int y = 22; y < 38; ++y, ++n) {
                    double r = 0;
                    for (int x = 60; x < 78; ++x) r += e.surf.read(x, y).x;
                    m += r; m2 += r * r;
                }
                m /= n;
                streaks[hard] = std::sqrt(std::max(m2 / n - m * m, 0.0)) / std::max(m, 1e-9);
            }
        }
        std::printf("%s sponge on pencil, share of the graphite smudged past the hatching: %s %.2f%%, %s %.2f%%, %s %.2f%%\n",
                    hard ? "hard" : "soft", names[0], beyond[hard][0] * 100, names[1], beyond[hard][1] * 100,
                    names[2], beyond[hard][2] * 100);
        check(beyond[hard][0] > 1.5 * beyond[hard][1] && beyond[hard][1] > 3 * beyond[hard][2],
              "a soft lead smudges more than HB, and HB far more than a hard lead");
    }
    std::printf("unevenness across an 8B smudge: %.2f soft sponge, %.2f hard\n", streaks[0], streaks[1]);
    check(streaks[1] > 1.5 * streaks[0], "a hard sponge smudges in streaks, a soft one evenly");
}

// Wet paint: smeared, not blurred. Past the stroke it stays opaque where it
// is laid, in streaks; all of it is on the canvas or in the sponge, and the
// sponge prints it on the next press.
void spongeSmearsOil()
{
    Engine e;
    e.init(200, 80, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
    e.U.tool.kind = CARNET_TOOL_OIL;
    e.U.tool.radius = 26;
    e.U.tool.load = 1;
    e.U.tool.bristles = 30;
    e.U.tool.color = carnet::f4(.6f, .05f, .03f, 1);
    std::vector<CarnetDab> stroke;
    for (float x = 14; x <= 54; x += 2) {
        auto d = contact(x, 40, .9f);
        d.ds = 2;
        d.dt = 1.0f / 120;
        d.reservoir = 1;
        stroke.push_back(d);
    }
    e.oilBrushLoad(stroke[0], 1);
    for (auto& d : stroke) e.oilDab(d);
    double all = 0;
    for (const float4& v : e.oil.d) all += v.w;
    e.U.tool.kind = CARNET_TOOL_SPONGE;
    e.U.tool.radius = 20;
    e.U.tool.load = .8f;
    e.U.tool.paintDensity = .7f;
    e.spongeRinse();
    for (float x = 40; x <= 130; x += 2) {
        auto d = contact(x, 40, .8f, .3f);
        d.ds = 2;
        d.dt = 1.0f / 240;
        d.travel = x - 40;
        e.spongeDab(d, 0);
    }
    double after = 0, most = 0, least = 1, sponge = 0;
    for (const float4& v : e.oil.d) after += v.w;
    for (const float4& v : e.spongeA.d) sponge += v.w;
    sponge *= 4 * 20.0 * 20.0 / double(e.spongeA.d.size());
    for (int y = 28; y < 52; ++y) {
        double c = 0;
        for (int x = 90; x < 102; ++x) c += carnet::oilCoverage(e.oil.read(x, y).w) / 12;
        most = std::max(most, c);
        least = std::min(least, c);
    }
    float t = 0;
    auto wet0 = e.oil.d;
    press(e, 175, 40, .6f, t);
    double printed = 0;
    for (int y = 0; y < e.H; ++y) for (int x = 154; x < e.W; ++x) printed += e.oil.read(x, y).w - wet0[size_t(y * e.W + x)].w;
    std::printf("sponge smearing paint: %.0f on the canvas -> %.0f and %.0f in the sponge; a radius past the stroke "
                "its streaks cover %.0f%% to %.0f%%; %.1f printed by the next press\n",
                all, after, sponge, least * 100, most * 100, printed);
    check(std::abs(after + sponge - all) < .02 * all, "smeared paint is neither made nor lost");
    check(most > .6 && least < most * .6, "a smear lays opaque streaks, not a haze");
    check(printed > 1, "the sponge prints the paint it holds");
}

// Soft and stiff paint keep their relief in the sponge: where it is smeared
// past its edge, and where the next stroke prints it. Left at the default,
// it steps at the paint's old edge, and the light draws a line there.
struct SpongedRelief {
    double laid;       // relief of the paint on the bar
    double smear;      // furthest the smear's is from it
    double print;      // and the next stroke's print's
    double line;       // brightest thin line about the bar's old edge, where the smear covers the paper
};

SpongedRelief spongedRelief(float density)
{
    Engine e;
    e.init(220, 80, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
    e.U.tool.kind = CARNET_TOOL_OIL;
    e.U.tool.radius = 26;
    e.U.tool.load = 1;
    e.U.tool.bristles = 30;
    e.U.tool.paintDensity = density;
    e.U.tool.color = carnet::f4(.4f, .02f, .01f, 1);
    for (float y = 0; y <= 80; y += 2) {
        auto d = contact(40, y, .9f);
        d.dir = {0, 1};
        d.azimuth = {1, 0};
        d.ds = 2;
        d.dt = 1.0f / 120;
        d.reservoir = 1;
        if (y == 0) e.oilBrushLoad(d, 1);
        e.oilDab(d);
    }
    e.U.tool.kind = CARNET_TOOL_SPONGE;
    e.U.tool.radius = 20;
    e.U.tool.load = .8f;
    e.U.tool.paintDensity = .7f;
    e.spongeRinse();
    for (float x = 40; x <= 120; x += 2) {
        auto d = contact(x, 40, .8f, .3f);
        d.ds = 2;
        d.dt = 1.0f / 240;
        d.travel = x - 40;
        e.spongeDab(d, 0);
    }
    e.spongeSoak();
    float t = 0;
    press(e, 190, 40, .7f, t);
    SpongedRelief o{};
    o.laid = e.surf.read(40, 6).w;
    for (int y = 0; y < e.H; ++y) for (int x = 70; x < e.W; ++x) {
        if (e.oil.read(x, y).w < .02f) continue;
        double& far = x < 150 ? o.smear : o.print;
        far = std::max(far, std::abs(e.surf.read(x, y).w - o.laid));
    }
    std::vector<uint8_t> image;
    e.composite(image);
    auto lit = [&](int x, int y) {
        const uint8_t* c = &image[size_t(y * e.W + x) * 3];
        return (c[0] + c[1] + c[2]) / 3.0;
    };
    // A line is brighter than the paint to either side of it (the shoulder
    // of the bar, further in, is lit too, but falls into shade at the edge).
    for (int x = 60; x < 70; ++x) {
        double line = 0;
        int rows = 0;
        for (int y = 26; y < 54; ++y) {
            bool covered = true;
            for (int k = -3; k <= 3; ++k) covered = covered && carnet::oilCoverage(e.oil.read(x + k, y).w) > .95f;
            if (!covered) continue;
            line += lit(x, y) - std::max(lit(x - 3, y), lit(x + 3, y));
            ++rows;
        }
        if (rows >= 4) o.line = std::max(o.line, line / rows);
    }
    return o;
}

void spongeKeepsRelief()
{
    const float densities[3] = {.15f, .5f, .9f};
    SpongedRelief r[3];
    for (int i = 0; i < 3; ++i) {
        r[i] = spongedRelief(densities[i]);
        std::printf("sponge through paint of density %.2f: relief %.2f, off by %.3f in the smear and %.3f in the next print; "
                    "line at the old edge %.1f levels\n", densities[i], r[i].laid, r[i].smear, r[i].print, r[i].line);
        check(r[i].smear < .02 && r[i].print < .02, "a sponge carries paint with its relief");
    }
    check(r[0].line < 5, "no bright line is left at the old edge of soft paint");
    check(std::abs(r[0].laid) > .4 && std::abs(r[2].laid) > .4, "soft and stiff paint differ in relief");
}

// Ink over, in and under paint. Pigment of the paint's own colour changes
// nothing, whether the paint is wet or dried, whichever is laid first and
// where the brush drags the paint out thin; black still darkens every
// colour, and a deep ink tints white paint about as much as white paper.
struct InkOnPaint { double bare[3], crossed[3], darkest; };

// paint.w 0: no paint, the ink alone on the paper.
InkOnPaint inkOnPaint(float4 paint, float4 ink, bool dried, bool inkFirst)
{
    Engine e;
    e.init(110, 120, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
    double now = 0;
    auto run = [&](int frames) {
        for (int i = 0; i < frames; ++i) e.inkSimStep(1.0f / 60);
        now += frames / 60.0;
    };
    auto layPaint = [&] {
        if (paint.w <= 0) return;
        e.U.tool.kind = CARNET_TOOL_OIL;
        e.U.tool.radius = 26;
        e.U.tool.load = 1;
        e.U.tool.bristles = 30;
        e.U.tool.color = paint;
        for (float x = 26; x <= 84; x += 2) {
            auto d = contact(x, 45, .85f);
            d.ds = 2;
            d.dt = 1.0f / 120;
            if (x == 26) e.oilBrushLoad(d, 1);
            e.oilDab(d, now);
        }
    };
    auto layInk = [&] {
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.radius = 11;
        e.U.tool.load = .75f;
        e.U.tool.water = .6f;
        e.U.tool.color = ink;
        for (float y = 8; y <= 108; y += 2) {
            auto d = contact(40, y, .7f);
            d.dir = {0, 1};
            d.azimuth = {1, 0};
            d.ds = 2;
            d.dt = 1.0f / 120;
            if (y == 8) e.oilBrushLoad(d, .75f, CARNET_EXCHANGE_INK);
            e.inkDeposit({d}, now);
            if (!inkFirst && y > 20) e.inkBrushDab(d, now, true);
            if (int(y) % 4 == 0) run(1);
        }
    };
    if (inkFirst) { layInk(); layPaint(); }
    else { layPaint(); if (dried) e.dryAll(); layInk(); }
    for (int i = 0; i < 16 && e.inkActive(); ++i) run(30);
    std::vector<uint8_t> image;
    e.composite(image);
    InkOnPaint r{};
    auto mean = [&](int x0, int y0, double (&c)[3]) {
        for (int y = y0 - 4; y <= y0 + 4; ++y) for (int x = x0 - 3; x <= x0 + 3; ++x)
            for (int i = 0; i < 3; ++i) c[i] += image[size_t(y * e.W + x) * 3 + size_t(i)] / 63.0;
    };
    mean(72, 45, r.bare);
    mean(40, 45, r.crossed);
    // Along the middle of the ink's path, on the paint and past it.
    r.darkest = 255;
    for (int y = 35; y < 105; y += 5) {
        double c[3]{};
        mean(40, y, c);
        r.darkest = std::min(r.darkest, .213 * c[0] + .715 * c[1] + .072 * c[2]);
    }
    return r;
}

void inkOnOwnColour()
{
    auto srgb = [](float r, float g, float b) {
        return carnet::f4(carnet::srgbToLinear(carnet::f3(r / 255, g / 255, b / 255)), 1.0f);
    };
    struct { const char* name; float4 c; } colours[] = {
        {"red", srgb(150, 40, 28)}, {"blue", srgb(40, 80, 170)}, {"grey", srgb(128, 128, 128)},
        {"pink", srgb(240, 170, 180)}, {"green", srgb(110, 150, 70)}, {"brown", srgb(92, 52, 22)}};
    const char* ways[] = {"over wet paint", "over dried paint", "under wet paint"};
    const float4 black = srgb(13, 14, 17), deepBlue = srgb(30, 60, 180), white = srgb(250, 250, 248);
    auto luma = [](const double (&c)[3]) { return .213 * c[0] + .715 * c[1] + .072 * c[2]; };
    // Each on a canvas of its own, so they can run side by side.
    std::vector<std::future<InkOnPaint>> own, dark;
    auto start = [](float4 paint, float4 ink, int way) {
        return std::async(std::launch::async, inkOnPaint, paint, ink, way == 1, way == 2);
    };
    for (auto& k : colours) {
        for (int way = 0; way < 3; ++way) own.push_back(start(k.c, k.c, way));
        for (int way = 0; way < 2; ++way) dark.push_back(start(k.c, black, way));
    }
    auto blueOnWhite = start(white, deepBlue, 0), blueOnPaper = start(float4(0.0f), deepBlue, 0);
    for (size_t i = 0; i < own.size(); ++i) {
        InkOnPaint r = own[i].get();
        double off = 0;
        for (int c = 0; c < 3; ++c) off = std::max(off, r.bare[c] - r.crossed[c]);
        std::printf("%s ink %s of its colour: %.0f %.0f %.0f where they cross, %.0f %.0f %.0f beside; darkest %.0f\n",
                    colours[i / 3].name, ways[i % 3], r.crossed[0], r.crossed[1], r.crossed[2],
                    r.bare[0], r.bare[1], r.bare[2], r.darkest);
        check(off < 6, "ink on paint of its own colour does not darken it");
        // Wet paint has a sheen that makes a coat paler than its pigment; the
        // thin paint past the coat's edge has less of it.
        const float3 own3 = carnet::linearToSrgb(carnet::f3(colours[i / 3].c.x, colours[i / 3].c.y, colours[i / 3].c.z)) * 255.0f;
        const double pigment[3] = {own3.x, own3.y, own3.z};
        check(r.darkest > std::min(luma(r.bare), luma(pigment)) - 6, "nor where the paint is dragged out thin");
    }
    for (size_t i = 0; i < dark.size(); ++i) {
        InkOnPaint r = dark[i].get();
        std::printf("black ink %s %s paint: luma %.0f, %.0f beside\n", i % 2 ? "over dried" : "over wet",
                    colours[i / 2].name, luma(r.crossed), luma(r.bare));
        check(luma(r.crossed) < luma(r.bare) * .9, "black ink darkens paint of any colour");
    }
    InkOnPaint onPaint = blueOnWhite.get(), onPaper = blueOnPaper.get();
    std::printf("blue ink over wet white paint: %.0f %.0f %.0f, on the paper: %.0f %.0f %.0f\n",
                onPaint.crossed[0], onPaint.crossed[1], onPaint.crossed[2],
                onPaper.crossed[0], onPaper.crossed[1], onPaper.crossed[2]);
    double tint = luma(onPaint.bare) - luma(onPaint.crossed), wash = luma(onPaper.bare) - luma(onPaper.crossed);
    check(tint > wash * .6 && tint < wash * 1.6, "a deep ink tints white paint about as much as white paper");
}

// An ink brush drawn through a bar of wet red paint, its dabs as far apart
// as the app's: it works the paint (the bar's edge gives way, paint is
// carried on and left without a mark per dab), the ink's pigment mixes with
// the paint's, and what stays wet settles without making or losing paint.
struct InkThroughPaint {
    double ridge[2];      // steepest step of the paint across the bar's far edge: in the ink's path, beside it
    double carried;       // paint a radius past the edge, against the bar's own
    double ripple;        // how much the carried paint varies from row to row at the dabs' pitch, of its mean
    double settled;       // paint after drying, of the paint when the stroke ended
    double line;          // strongest thin line the light draws across the ink's path about the bar's old edge, dried
    double colour[3], paint[3];   // sRGB where they cross, and of the paint alone
};

InkThroughPaint inkThroughPaint(float4 ink, float load, float density)
{
    const float r = 20;
    Engine e;
    e.init(120, 160, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
    e.U.tool.kind = CARNET_TOOL_OIL;
    e.U.tool.radius = 24;
    e.U.tool.load = 1;
    e.U.tool.bristles = 30;
    e.U.tool.paintDensity = density;
    e.U.tool.color = carnet::f4(carnet::srgbToLinear(carnet::f3(168, 36, 22) / 255.0f), 1.0f);
    for (float x = 20; x <= 100; x += 2) {
        auto d = contact(x, 50, .85f);
        d.ds = 2;
        d.dt = 1.0f / 120;
        if (x == 20) e.oilBrushLoad(d, 1);
        e.oilDab(d, 0);
    }
    e.U.tool.kind = CARNET_TOOL_INK;
    e.U.tool.radius = r;
    e.U.tool.load = load;
    e.U.tool.water = .6f;
    e.U.tool.presence = .6f;
    e.U.tool.color = ink;
    const float p = .85f, wide = r * (.07f + .93f * p * (.75f + .25f * p)), step = .34f * wide;
    double now = 0;
    for (float y = 14; y <= 140; y += step) {
        auto d = contact(60, y, p);
        d.dir = {0, 1};
        d.azimuth = {1, 0};
        d.ds = step;
        d.dt = step / 600;
        d.speed = 600;
        d.travel = y - 14;
        if (y == 14) e.oilBrushLoad(d, load, CARNET_EXCHANGE_INK);
        e.inkDeposit({d}, now);
        e.inkBrushDab(d, now, true);
        e.inkSimStep(d.dt);
        now += d.dt;
    }
    InkThroughPaint o{};
    auto volume = [&] {
        double v = 0;
        for (const float4& t : e.oil.d) v += t.w;
        return v;
    };
    auto row = [&](int y) {
        double v = 0;
        for (int x = 56; x < 64; ++x) v += e.oil.read(x, y).w / 8;
        return v;
    };
    // Ripple of the fresh smear, before anything has settled: each row
    // against the mean over one pitch around it.
    int pitch = int(step + .5f);
    double off = 0, mean = 0;
    for (int y = 90; y < 118; ++y) {
        double around = 0;
        for (int k = -pitch / 2; k < pitch - pitch / 2; ++k) around += row(y + k) / pitch;
        off += (row(y) - around) * (row(y) - around) / 28;
        mean += around / 28;
    }
    o.ripple = std::sqrt(off) / std::max(mean, 1e-6);
    double wet = volume();
    for (int i = 0; i < 40 && e.inkActive(); ++i) for (int k = 0; k < 30; ++k) e.inkSimStep(1.0f / 60);
    o.settled = volume() / wet;
    for (int side = 0; side < 2; ++side) {
        int x0 = side == 0 ? 56 : 90;
        for (int y = 60; y < 84; ++y) {
            double drop = 0;
            for (int x = x0; x < x0 + 8; ++x) drop += (e.oil.read(x, y - 1).w - e.oil.read(x, y + 1).w) / 16;
            o.ridge[side] = std::max(o.ridge[side], drop);
        }
    }
    o.carried = row(90) / std::max(row(50), 1e-6);
    std::vector<uint8_t> image;
    e.composite(image);
    for (int y = 46; y < 54; ++y) for (int x = 0; x < 8; ++x) for (int c = 0; c < 3; ++c) {
        o.colour[c] += image[size_t(y * e.W + 56 + x) * 3 + size_t(c)] / 64.0;
        o.paint[c] += image[size_t(y * e.W + 94 + x) * 3 + size_t(c)] / 64.0;
    }
    auto lit = [&](int y) {
        double v = 0;
        for (int x = 56; x < 64; ++x) for (int c = 0; c < 3; ++c) v += image[size_t(y * e.W + x) * 3 + size_t(c)] / 24.0;
        return v;
    };
    for (int y = 60; y < 84; ++y) o.line = std::max(o.line, std::abs(lit(y) - (lit(y - 3) + lit(y + 3)) / 2));
    return o;
}

void inkBrushInPaint()
{
    auto srgb = [](float r, float g, float b) {
        return carnet::f4(carnet::srgbToLinear(carnet::f3(r, g, b) / 255.0f), 1.0f);
    };
    struct { const char* name; float4 c; float load; } inks[] = {
        {"water", srgb(255, 255, 255), 0}, {"red", srgb(168, 36, 22), .75f},
        {"green", srgb(0, 150, 40), .75f}, {"yellow", srgb(255, 255, 0), .75f}};
    std::future<InkThroughPaint> runs[4];
    for (int i = 0; i < 4; ++i) runs[i] = std::async(std::launch::async, inkThroughPaint, inks[i].c, inks[i].load, .5f);
    InkThroughPaint r[4];
    for (int i = 0; i < 4; ++i) {
        r[i] = runs[i].get();
        std::printf("%s through wet red paint: its edge drops %.3f a px (%.3f beside), %.0f%% carried a radius on, "
                    "ripple %.1f%%, %.1f%% left when dry; %.0f %.0f %.0f where they cross (paint %.0f %.0f %.0f)\n",
                    inks[i].name, r[i].ridge[0], r[i].ridge[1], r[i].carried * 100, r[i].ripple * 100, r[i].settled * 100,
                    r[i].colour[0], r[i].colour[1], r[i].colour[2], r[i].paint[0], r[i].paint[1], r[i].paint[2]);
        check(r[i].ridge[0] < r[i].ridge[1] * .2, "an ink brush smears the edge of wet paint it crosses");
        check(r[i].carried > .05, "and carries paint on with it");
        check(r[i].ripple < .02, "the smear shows no mark of each dab");
    }
    // Soft and stiff paint keep their relief as the brush carries them: left
    // at the default instead, it steps at the bar's old edge, and the light
    // draws a line there however level the paint lies.
    std::future<InkThroughPaint> soft = std::async(std::launch::async, inkThroughPaint, inks[1].c, .75f, .15f),
                                 stiff = std::async(std::launch::async, inkThroughPaint, inks[1].c, .75f, .9f);
    const double lines[3] = {soft.get().line, r[1].line, stiff.get().line};
    std::printf("line left at the old edge of soft, default and stiff paint: %.1f, %.1f, %.1f levels\n", lines[0], lines[1], lines[2]);
    for (double l : lines) check(l < 4, "no line is left where the edge of the paint was, whatever its density");
    check(std::abs(r[0].settled - 1) < .01, "paint settling under water is neither made nor lost");
    const double* red = r[1].colour;
    const double* green = r[2].colour;
    const double* yellow = r[3].colour;
    // Against the paint crossed with plain water: as wet, and as level.
    const double* water = r[0].colour;
    check(std::abs(red[0] - water[0]) + std::abs(red[1] - water[1]) + std::abs(red[2] - water[2]) < 8,
          "red ink worked into the same red leaves it that red");
    check(green[0] > 55 && green[1] > 55 && green[1] < 130, "green ink in red paint makes a brown green, not black");
    check(yellow[0] > 185 && yellow[1] > 75 && yellow[1] < 175 && yellow[2] < 90, "yellow ink in red paint makes orange");
}

// Soft paint beside stiff, equally deep, under water for five seconds: the
// step in their relief, which the light would draw as a line, spreads out,
// and the relief of the whole is kept.
void paintReliefSettles()
{
    CarnetSurfaceParams S = CarnetDefaultSurface(CARNET_SURFACE_FLAT);
    S.resScale = 1;
    const int n = 48;
    std::vector<carnet::PaintCell> row(n);
    for (int i = 0; i < n; ++i) {
        row[size_t(i)].oil = carnet::f4(carnet::f3(.4f, .02f, .01f), .8f);
        row[size_t(i)].fluid = 1;
        row[size_t(i)].dt = 1.0f / 60;
        row[size_t(i)].dryH = 0;
        row[size_t(i)].relief = carnet::oilReliefOf(i < n / 2 ? .15f : .9f) - 1;
    }
    auto step = [&] {
        double most = 0;
        for (int i = 1; i < n; ++i) most = std::max(most, double(std::abs(row[size_t(i)].relief - row[size_t(i - 1)].relief)));
        return most;
    };
    auto held = [&] {
        double all = 0;
        for (const auto& c : row) all += c.relief * c.oil.w;
        return all;
    };
    const double sharp = step(), before = held();
    for (int k = 0; k < 300; ++k) {
        std::vector<carnet::PaintCell> old = row;
        for (int i = 0; i < n; ++i) {
            carnet::PaintCell wall = old[size_t(i)];
            wall.dt = 0;
            auto o = carnet::paintSettle(old[size_t(i)], i > 0 ? old[size_t(i - 1)] : wall, i + 1 < n ? old[size_t(i + 1)] : wall, wall, wall, S);
            row[size_t(i)].oil = o.oil;
            row[size_t(i)].relief = o.relief;
        }
    }
    std::printf("soft paint beside stiff under water: relief steps %.2f a px, then %.2f; %.1f%% of it kept\n",
                sharp, step(), 100 * held() / before);
    check(step() < sharp * .15, "soft and stiff paint work into each other under water");
    check(std::abs(held() - before) < .01 * n, "and their relief is kept");
}

// Dry time: slower drying keeps a stroke wet for longer.
void dryTime()
{
    double life[3]{};
    float rates[3] = {4, 1, .25f};
    for (int i = 0; i < 3; ++i) {
        Engine e;
        e.init(96, 48, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.surface = CarnetSurfaceDrying(e.U.surface, rates[i]);
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.radius = 15;
        e.U.tool.load = .7f;
        e.U.tool.water = .5f;
        e.U.tool.color = {.02f, .02f, .03f, 1};
        e.inkDeposit(inkLine(16, 80, 24, .7f), 0);
        while (life[i] < 120 && std::any_of(e.ink.d.begin(), e.ink.d.end(), [](float4 p) { return p.w > 0; })) {
            e.inkSimStep(1.0f / 60);
            life[i] += 1.0 / 60;
        }
    }
    std::printf("dry time: stroke wet for %.1f s (4x faster drying), %.1f s, %.1f s (4x slower)\n", life[0], life[1], life[2]);
    check(life[0] < life[1] * .6 && life[2] > life[1] * 1.8, "the dry time setting changes how long a stroke stays wet");

    // A broad water stroke kept wet 20x longer: its wet area may grow
    // somewhat past the natural one, but it must not creep across the paper.
    int peak[2]{};
    float slow[2] = {1, .05f};
    for (int i = 0; i < 2; ++i) {
        Engine e;
        e.init(200, 120, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
        e.U.surface = CarnetSurfaceDrying(e.U.surface, slow[i]);
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.radius = 30;
        e.U.tool.load = 0;
        e.U.tool.water = 1;
        e.U.tool.color = {.02f, .02f, .03f, 1};
        e.inkDeposit(inkLine(50, 150, 60, .7f), 0);
        for (int s = 0; s < 60 * 30; ++s) {
            e.inkSimStep(1.0f / 60);
            if (s % 30 != 0) continue;
            int wet = int(std::count_if(e.ink.d.begin(), e.ink.d.end(), [](float4 p) { return p.w > carnet::INK_HWET; }));
            peak[i] = std::max(peak[i], wet);
        }
    }
    std::printf("dry time: widest wet area of a water stroke %d px natural, %d px kept wet 20x longer\n", peak[0], peak[1]);
    check(peak[1] < peak[0] * 1.6, "a slowly drying wash does not creep across the paper");
}

// Uneven sizing: a dried wash varies more at a few millimetres than the
// same wash on evenly sized paper.
void mottling()
{
    double spread[2]{};
    for (int k = 0; k < 2; ++k) {
        Engine e;
        e.init(160, 64, CARNET_SURFACE_FLAT, 264.0f / 25.4f);
        if (k == 0) e.U.surface.mottle = 0;
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.radius = 22;
        e.U.tool.load = 1;
        e.U.tool.water = .6f;
        e.U.tool.color = {.05f, .1f, .4f, 1};
        e.inkDeposit(inkLine(10, 150, 32, .9f));
        for (int i = 0; i < 2400 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        e.dryAll();
        // 8 x 8 block means inside the stroke.
        std::vector<double> blocks;
        for (int by = 24; by + 8 <= 40; by += 8)
            for (int bx = 24; bx + 8 <= 136; bx += 8) {
                double m = 0;
                for (int y = by; y < by + 8; ++y) for (int x = bx; x < bx + 8; ++x) m += e.stain.read(x, y).x / 64;
                blocks.push_back(m);
            }
        double mean = 0, var = 0;
        for (double b : blocks) mean += b / blocks.size();
        for (double b : blocks) var += (b - mean) * (b - mean) / blocks.size();
        spread[k] = std::sqrt(var) / mean;
    }
    std::printf("dried wash, millimetre-scale variation: %.3f even sizing, %.3f uneven\n", spread[0], spread[1]);
    check(spread[1] > spread[0] * 1.3, "uneven sizing mottles a drying wash");
}

// Resolution independence: the same ink stroke on a canvas twice as dense
// (positions, sizes and speeds doubled, physics with resScale 2) dries to
// the same picture: equal pigment per physical area and, after a 2 x 2
// average, a similar density field.
void resolutionMatch()
{
    std::vector<float4> fields[2];
    double total[2]{};
    for (int k = 0; k < 2; ++k) {
        float s = k == 0 ? 1.0f : 2.0f;
        Engine e;
        e.init(int(120 * s), int(56 * s), CARNET_SURFACE_FLAT, 264.0f / 25.4f * s, s);
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.radius = 14 * s;
        e.U.tool.load = 1;
        e.U.tool.water = .5f;
        e.U.tool.presence = .5f;
        e.U.tool.color = {.05f, .1f, .4f, 1};
        std::vector<CarnetDab> dabs;
        float travel = 0;
        for (float x = 12; x <= 108; x += 2) {
            auto d = contact(x * s, 28 * s, .8f);
            d.ds = 2 * s;
            d.dt = 1.0f / 120;
            d.speed = 240 * s;
            travel += d.ds;
            d.travel = travel;
            dabs.push_back(d);
        }
        e.inkDeposit(dabs);
        for (int i = 0; i < 2400 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        e.dryAll();
        fields[k].assign(120 * 56, float4(0.0f));
        for (int y = 0; y < 56; ++y)
            for (int x = 0; x < 120; ++x) {
                float4 m = float4(0.0f);
                for (int j = 0; j < int(s); ++j)
                    for (int i = 0; i < int(s); ++i) m += e.stain.read(x * int(s) + i, y * int(s) + j) / (s * s);
                fields[k][size_t(y) * 120 + x] = m;
                total[k] += m.x;
            }
    }
    double diff = 0, level = 0;
    for (size_t i = 0; i < fields[0].size(); ++i) {
        diff += std::abs(fields[0][i].x - fields[1][i].x);
        level += fields[0][i].x;
    }
    std::printf("2x canvas vs 1x: pigment per area %+.1f%%, field difference %.1f%% of density\n",
                (total[1] / total[0] - 1) * 100, diff / level * 100);
    check(std::abs(total[1] / total[0] - 1) < .03, "a denser canvas holds the same pigment per area");
    check(diff / level < .25, "a denser canvas dries to a similar density field");
}

} // namespace


// Water-soluble pencil: a clean water brush across hatching dissolves a
// soluble lead's marks into the water, where they dry as a wash; an
// ordinary lead's marks stay as they were.
void solublePencil()
{
    double kept[2], washed[2];
    for (int soluble = 0; soluble < 2; ++soluble) {
        Engine e;
        e.init(100, 64, CARNET_SURFACE_WATERCOLOR, 264.0f / 25.4f);
        e.U.tool.kind = CARNET_TOOL_PENCIL;
        e.U.tool.radius = 3;
        e.U.tool.load = 1;
        e.U.tool.water = float(soluble);
        e.U.tool.color = {.6f, .04f, .03f, 1};
        for (float x = 14; x <= 86; x += 8) {
            std::vector<CarnetDab> line;
            for (float y = 8; y <= 56; y += 2) {
                auto d = contact(x, y, .8f);
                d.dir = {0, 1};
                d.ds = 2;
                d.dt = 1.0f / 240;
                line.push_back(d);
            }
            e.pencil(line);
        }
        double g0 = 0;
        for (auto& v : e.surf.d) g0 += v.x;
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.load = 0;
        e.U.tool.water = 1;
        e.U.tool.radius = 10;
        e.U.tool.color = {.005f, .005f, .006f, 1};
        std::vector<CarnetDab> across;
        for (float x = 4; x <= 96; x += 3) {
            auto d = contact(x, 32, .75f);
            d.ds = 3;
            d.dt = 1.0f / 120;
            d.speed = 360;
            across.push_back(d);
        }
        e.oilBrushLoad(across[0], 0, CARNET_EXCHANGE_INK);
        e.beginInkStroke(.1);
        for (auto& d : across) {
            e.inkDeposit({d}, .1);
            e.brushDab(d, CARNET_EXCHANGE_INK, .1);
        }
        for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        double g1 = 0, stainG = 0;
        for (size_t i = 0; i < e.surf.d.size(); ++i) { g1 += e.surf.d[i].x; stainG += e.stain.d[i].y; }
        kept[soluble] = g1 / std::max(g0, 1e-9);
        washed[soluble] = stainG;
    }
    std::printf("water over hatching: pencil kept %.0f%% ordinary, %.0f%% soluble; dried wash (green density) %.1f, %.1f\n",
                kept[0] * 100, kept[1] * 100, washed[0], washed[1]);
    check(kept[0] > .999, "water leaves an ordinary pencil's marks alone");
    check(kept[1] < .85, "water dissolves a soluble pencil's marks under it");
    check(washed[1] > washed[0] + 20, "a soluble pencil's colour dries in the water as a wash");
}

// A water brush through soluble hatching carries the dissolved colour along
// its stroke, more the more brush presence it has: past the last line the
// dried wash is stronger at presence 1 than at presence 0.
void solubleDrag()
{
    double trail[2];
    for (int hi = 0; hi < 2; ++hi) {
        Engine e;
        e.init(140, 64, CARNET_SURFACE_WATERCOLOR, 264.0f / 25.4f);
        e.U.tool.kind = CARNET_TOOL_PENCIL;
        e.U.tool.radius = 3;
        e.U.tool.load = 1;
        e.U.tool.water = 1;
        e.U.tool.color = {.6f, .04f, .03f, 1};
        for (float x = 14; x <= 86; x += 8) {
            std::vector<CarnetDab> line;
            for (float y = 8; y <= 56; y += 2) {
                auto d = contact(x, y, .8f);
                d.dir = {0, 1};
                d.ds = 2;
                d.dt = 1.0f / 240;
                line.push_back(d);
            }
            e.pencil(line);
        }
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.load = 0;
        e.U.tool.water = 1;
        e.U.tool.presence = float(hi);
        e.U.tool.radius = 10;
        e.U.tool.color = {.005f, .005f, .006f, 1};
        std::vector<CarnetDab> across;
        for (float x = 4; x <= 132; x += 3) {
            auto d = contact(x, 32, .75f);
            d.ds = 3;
            d.dt = 1.0f / 120;
            d.speed = 360;
            across.push_back(d);
        }
        e.oilBrushLoad(across[0], 0, CARNET_EXCHANGE_INK);
        e.beginInkStroke(.1);
        for (auto& d : across) {
            e.inkDeposit({d}, .1);
            e.brushDab(d, CARNET_EXCHANGE_INK, .1);
        }
        for (int i = 0; i < 1800 && e.inkActive(); ++i) e.inkSimStep(1.0f / 60);
        double past = 0;
        for (int y = 24; y < 40; ++y)
            for (int x = 94; x < 130; ++x) past += e.stain.read(x, y).y;
        trail[hi] = past;
    }
    std::printf("water brush through soluble hatching: dried wash past the lines %.1f at presence 0, %.1f at 1\n",
                trail[0], trail[1]);
    check(trail[1] > trail[0] * 1.3 + 5, "more brush presence drags more dissolved pencil along the stroke");
}

// The move tool: a drawing of wet ink over pencil and oil, moved by
// (30, 12) px. Every dry layer lands exactly where it should, the strip it
// uncovers is bare paper, and the preview shown while dragging (marks on
// white over the paper) is close to the result on light and dark paper.
void moveTool()
{
    for (int kind : {CARNET_SURFACE_WATERCOLOR, CARNET_SURFACE_GRAPH | CARNET_SURFACE_DARK_BIT}) {
        Engine e;
        e.init(160, 96, kind, 264.0f / 25.4f);
        e.U.tool.kind = CARNET_TOOL_PENCIL;
        e.U.tool.radius = 3;
        e.U.tool.load = 1;
        e.U.tool.water = 1;
        e.U.tool.color = {.6f, .04f, .03f, 1};
        for (float x = 30; x <= 110; x += 10) {
            std::vector<CarnetDab> line;
            for (float y = 14; y <= 70; y += 2) {
                auto d = contact(x, y, .8f);
                d.dir = {0, 1};
                d.ds = 2;
                d.dt = 1.0f / 240;
                line.push_back(d);
            }
            e.pencil(line);
        }
        e.U.tool.kind = CARNET_TOOL_OIL;
        e.U.tool.radius = 7;
        e.U.tool.load = 1;
        e.U.tool.paintDensity = .5f;
        e.U.tool.color = {.95f, .8f, .1f, 1};
        std::vector<CarnetDab> oil;
        for (float x = 24; x <= 120; x += 1.5f) {
            auto d = contact(x, 60, .7f);
            d.ds = 1.5f;
            d.dt = 1.0f / 240;
            d.speed = 360;
            d.travel = x - 24;
            oil.push_back(d);
        }
        e.oilBrushLoad(oil[0], 1);
        for (auto& d : oil) e.oilDab(d);
        e.U.tool.kind = CARNET_TOOL_INK;
        e.U.tool.load = .8f;
        e.U.tool.water = .4f;
        e.U.tool.radius = 8;
        e.U.tool.color = {.02f, .05f, .3f, 1};
        std::vector<CarnetDab> across;
        for (float x = 20; x <= 120; x += 3) {
            auto d = contact(x, 34, .7f);
            d.ds = 3;
            d.dt = 1.0f / 120;
            d.speed = 360;
            across.push_back(d);
        }
        e.oilBrushLoad(across[0], 0, CARNET_EXCHANGE_INK);
        e.beginInkStroke(.1);
        for (auto& d : across) {
            e.inkDeposit({d}, .1);
            e.brushDab(d, CARNET_EXCHANGE_INK, .1);
        }
        for (int i = 0; i < 20; ++i) e.inkSimStep(1.0f / 60);

        const int dx = 30, dy = 12;
        Engine dried = e;
        dried.dryAll();
        std::vector<uint8_t> preview;
        e.movePreview(dx, dy, preview);
        e.moveMarks(dx, dy);
        bool exact = true, bare = true;
        for (int y = 0; y < e.H; ++y)
            for (int x = 0; x < e.W; ++x) {
                int qx = x - dx, qy = y - dy;
                for (Tex4 Engine::*t : {&Engine::base, &Engine::surf, &Engine::stain, &Engine::lead, &Engine::soluble}) {
                    float4 v = (e.*t).read(x, y);
                    float4 want = qx >= 0 && qy >= 0 ? (dried.*t).read(qx, qy)
                                                     : (t == &Engine::base ? float4(1.0f) : float4(0.0f));
                    if (v.x != want.x || v.y != want.y || v.z != want.z || v.w != want.w)
                        (qx >= 0 && qy >= 0 ? exact : bare) = false;
                }
            }
        std::vector<uint8_t> moved;
        e.composite(moved);
        double diff = 0, worst = 0;
        for (size_t i = 0; i < moved.size(); ++i) {
            double d = std::abs(int(moved[i]) - int(preview[i]));
            diff += d;
            worst = std::max(worst, d);
        }
        diff /= double(moved.size());
        std::printf("move tool (%s): preview differs from the moved drawing by %.2f/255 on average (largest %.0f)\n",
                    kind == CARNET_SURFACE_WATERCOLOR ? "watercolour" : "dark graph", diff, worst);
        check(exact, "moving the drawing carries every dry layer by the drag");
        check(bare, "the strip a move uncovers is bare paper");
        // The preview slides the drawing wet and the move dries it, so they
        // differ by the look of wet paint (2.3 and 6.1 as the paint is now).
        check(diff < 7, "the move preview looks like the moved drawing");
    }
}

int main()
{
    auto light = pencilLine(.2f), medium = pencilLine(.50f), heavy = pencilLine(1.0f);
    std::printf("pencil, centre sRGB (mean ± SD): %.1f ± %.1f, %.1f ± %.1f, %.1f ± %.1f\n",
                light.mean, light.deviation, medium.mean, medium.deviation, heavy.mean, heavy.deviation);
    check(light.mean > medium.mean + 20 && medium.mean > heavy.mean + 20, "pressure produces distinct pencil values");
    check(heavy.mean < 50, "firm graphite reaches near-black in one pass");
    check(medium.deviation > 5, "the middle of a pencil stroke has visible tonal variation");

    wetInWet(false);
    wetInWet(true);
    InkReading wash[3];
    for (int s = 0; s < 3; ++s) {
        auto neat = inkSpot(s, 0, .65f, 1.0f / 60);
        auto middle = inkSpot(s, .5f, .65f, 1.0f / 60);
        wash[s] = inkSpot(s, 1, .65f, 1.0f / 60);
        dryProfile(s);
        check(wash[s].water > middle.water && middle.water > neat.water &&
              wash[s].pigment < middle.pigment && middle.pigment < neat.pigment, "adding water dilutes the deposited film");
        check(wash[s].filmLifetime > middle.filmLifetime && middle.filmLifetime > neat.filmLifetime, "a wash stays wet longer than straight ink");
        check(wash[s].outside > middle.outside && middle.outside > neat.outside + .01, "more of the pigment moves beyond the initial dab in a wash");
    }
    check(wash[CARNET_SURFACE_GRAPH].filmLifetime < wash[CARNET_SURFACE_FLAT].filmLifetime,
          "uncoated graph paper soaks up a wash sooner than sized Bristol");
    auto lightInk = inkSpot(CARNET_SURFACE_FLAT, 1, .2f, 1.0f / 60);
    check(lightInk.water < wash[0].water * .5, "pressing opens the ink brush belly and delivers more fluid");
    auto highRate = inkSpot(CARNET_SURFACE_FLAT, 1, .65f, 1.0f / 120);
    check(std::abs(highRate.outside - wash[0].outside) < .06 && std::abs(highRate.filmLifetime - wash[0].filmLifetime) < .3,
          "ink spread and drying time are similar at 60 and 120 Hz");
    auto dropped = inkSpot(CARNET_SURFACE_FLAT, 1, .65f, 1.0f / 60, true);
    check(std::abs(dropped.filmLifetime - wash[0].filmLifetime) < .1 * wash[0].filmLifetime,
          "intermittent dropped frames preserve drying time within ten percent");
    inkSpot(CARNET_SURFACE_WATERCOLOR, .8f, .9f, 1.0f / 60, false, true);

    paperSwitch();
    transparentExport();
    pencilColour();
    solublePencil();
    solubleDrag();
    moveTool();
    double smooth = hairLines(0, .3f), marked = hairLines(1, .3f), washed = hairLines(1, 1);
    std::printf("hair lines across the stroke: presence 0 %.4f, presence 1 %.4f, presence 1 in a wash %.4f\n",
                smooth, marked, washed);
    check(marked > smooth * 2, "brush presence leaves lines along the stroke");
    check(washed < marked, "more water softens the hair lines");
    waterBlend();
    sponge();
    spongeSmears();
    spongeHolds();
    spongeLeavesDryMarks();
    spongeOnGrades();
    spongeSmearsOil();
    spongeKeepsRelief();
    inkOnOwnColour();
    inkBrushInPaint();
    paintReliefSettles();
    dryTime();
    mottling();
    resolutionMatch();
    return failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
