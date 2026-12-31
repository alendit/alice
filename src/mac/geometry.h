#pragma once
#include "scene_math.h"
#include <vector>
#include "metal.h"

// Renderer-only: one indexed draw, already posed and in world space. Share
// positions across proven UV seams, never attributes or materials. No engine tess buffer is expanded.
namespace alicegeo {
struct Height {
    unsigned width=0, height=0;
    std::vector<float> z;
    void recover(const unsigned *slopes,unsigned w,unsigned h);
    float sample(float u,float v) const;
};
struct Stats {
    unsigned parents=0,children=0,seams=0,relief=0,displaced=0,limited=0,reduced=0;
    float maxCurve=0, maxRelief=0;
};
using Sink=void (*)(const AliceVertex *,unsigned entity,unsigned triangle);
struct Refiner {
    int tier=ALICE_ORIGINAL;
    simd::float3 eye={};
    float focal=0;
    std::vector<AliceVertex> vertices;
    Stats stats;
    void submit(const unsigned *indices,unsigned count,unsigned entity,const float *plane,
                const Height *height,Sink sink);
    // Queue plane interiors until the complete map's relief demand is known.
    // Height references remain owned by the caller through finishWorld().
    void finishWorld(Sink sink);
private:
    struct Tile {
        AliceVertex v[3];
        const Height *height;
        simd::float3 normal;
        float area,altitude;
        int depth;
    };
    std::vector<Tile> tiles;
    struct Face { simd::float3 normal; float altitude; };
    struct Edge { simd::float3 a,b; float second; bool shared; };
    std::vector<Face> faces;
    std::vector<Edge> edges;
    std::vector<int> head,next,twin;
    std::vector<unsigned> order,canonical;
    void adjacency(const unsigned *indices,unsigned count);
    bool curves(const unsigned *indices,unsigned count,unsigned entity,unsigned budget,Sink sink);
    void queue(const unsigned *indices,unsigned count,const float *plane,const Height &height,Sink sink);
};
}
