// The lip of a notebook's cover round its open pages, as f_display shows it
// (Kernels.metal), with the shaders' own coverLip(): writes one PPM per
// background to the directory given as the first argument. The second is the
// lip in points (default 10), at two pixels a point.
#include "engine.h"
#include <cstdio>
#include <cstdlib>
#include <string>

int main(int argc, char** argv)
{
    std::string dir = argc > 1 ? argv[1] : ".";
    float lip = 2.0f * (argc > 2 ? float(std::atof(argv[2])) : 10.0f);
    struct Ground { const char* name; float grey; float turn; };
    const Ground grounds[] = {{"light", 0.88f, 0.0f}, {"dark", 0.17f, 0.0f}, {"turned", 0.88f, 0.12f}};
    const int W = 1240, H = 860;
    const float2 page = carnet::f2(1100.0f, 740.0f), middle = carnet::f2(W * 0.5f, H * 0.5f);
    for (const Ground& g : grounds) {
        FILE* f = std::fopen((dir + "/cover_" + g.name + ".ppm").c_str(), "wb");
        std::fprintf(f, "P6 %d %d 255\n", W, H);
        for (int y = 0; y < H; ++y) {
            for (int x = 0; x < W; ++x) {
                float2 q = carnet::f2(x + 0.5f, y + 0.5f) - middle;
                float c = carnet::cos(g.turn), s = carnet::sin(g.turn);
                float2 p = carnet::f2(c * q.x + s * q.y, -s * q.x + c * q.y);
                float d = carnet::roundedRectDistance(p, page * 0.5f, 24.0f);
                float3 past = carnet::f3(g.grey, g.grey, g.grey);
                if (d <= lip + 0.5f) {
                    float4 l = carnet::coverLip(p, d, lip, page.x * 0.5f);
                    past = carnet::lerp(past, carnet::f3(l.x, l.y, l.z), l.w);
                }
                // The page and its fold, as f_display draws them.
                float a = 0.5f * carnet::saturate(1.75f - carnet::abs(p.x));
                float3 paper = carnet::lerp(carnet::f3(0.97f, 0.965f, 0.95f), carnet::f3(0.45f, 0.45f, 0.45f), a);
                float3 rgb = carnet::lerp(paper, past, carnet::saturate(d + 0.5f));
                for (float v : {rgb.x, rgb.y, rgb.z}) std::fputc(int(carnet::saturate(v) * 255.0f + 0.5f), f);
            }
        }
        std::fclose(f);
    }
    return 0;
}
