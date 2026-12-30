#include <metal_stdlib>
using namespace metal;

// The engine already evaluates animation, tcMods, lighting styles and per-vertex
// colors. Both immediate vertices (UI, sky) and indexed batches share this format.
struct Vertex { packed_float3 p; packed_float2 st, light; uchar4 color; };
struct State {
    float4x4 projection, model;
    float4 fog, clip;
    float4 params; // fog end, alpha threshold, line stipple repeat, pattern
    uint4 flags; // texenv 0, texenv 1, alpha function, combine operation
};
struct Raster {
    float4 position [[position]];
    float4 uv, color;
    float distance;
    float clip [[clip_distance]];
#if ALICE_COMPARE
    uint slice [[render_target_array_index]];
#endif
};
vertex Raster stageVS(uint i [[vertex_id]],uint instance [[instance_id]],device const Vertex *v [[buffer(0)]],constant State &s [[buffer(1)]]) {
    Vertex a=v[i];
    float4 eye=s.model*float4(float3(a.p),1);
    float4 p=s.projection*eye;
    // Keep the frontend's bottom-left convention through all offscreen passes.
    p.y=-p.y; p.z=0.5f*(p.z+p.w);
    return {p,float4(float2(a.st),float2(a.light)),float4(a.color)/255,abs(eye.z),dot(s.clip,eye)
#if ALICE_COMPARE
            ,instance // broadcast immediate UI once; world passes bind a single slice
#endif
    };
}
float4 combine(uint mode,float4 c,float4 primary,float4 tex) {
    switch (mode) {
        case 0: return c;
        case 0x1e01: return tex; // REPLACE
        case 0x0104: return float4(saturate(c.rgb+tex.rgb),c.a*tex.a); // ADD
        case 0x2101: return float4(mix(c.rgb,tex.rgb,tex.a),c.a); // DECAL
        case 0x8570: return float4(mix(tex.rgb,primary.rgb,primary.a),c.a*tex.a);
        default: return c*tex; // MODULATE
    }
}
fragment float4 stagePS(Raster a [[stage_in]],constant State &s [[buffer(1)]],
                        texture2d<float> t0 [[texture(0)]],texture2d<float> t1 [[texture(1)]],
                        sampler s0 [[sampler(0)]],sampler s1 [[sampler(1)]]) {
    float4 b=s.flags.x ? t0.sample(s0,a.uv.xy) : float4(1);
    float4 l=s.flags.y ? t1.sample(s1,a.uv.zw) : float4(1);
    float4 c=combine(s.flags.x,a.color,a.color,b);
    if (s.flags.x==0x8503) {
        float3 rgb=s.flags.w==0x0104 ? saturate(b.rgb+l.rgb) : b.rgb*l.rgb;
        c=float4(mix(rgb,a.color.rgb,a.color.a),b.a*l.a*a.color.a);
    } else c=combine(s.flags.y,c,a.color,l);
    float ref=s.params.y;
    switch (s.flags.z) {
        case 0x200: discard_fragment(); break;
        case 0x201: if (c.a>=ref) discard_fragment(); break;
        case 0x202: if (c.a!=ref) discard_fragment(); break;
        case 0x203: if (c.a>ref) discard_fragment(); break;
        case 0x204: if (c.a<=ref) discard_fragment(); break;
        case 0x205: if (c.a==ref) discard_fragment(); break;
        case 0x206: if (c.a<ref) discard_fragment(); break;
    }
    if (s.params.z>0 && !(uint(s.params.w)&(1u<<(uint((a.position.x+a.position.y)/s.params.z)&15)))) discard_fragment();
    if (s.params.x>0) c.rgb=mix(c.rgb,s.fog.rgb,saturate(a.distance/s.params.x));
    return c;
}
struct Present { float4 position [[position]]; float2 uv; };
vertex Present screenVS(uint i [[vertex_id]]) {
    float2 uv=float2((i<<1)&2,i&2);
    return {float4(uv*2-1,0,1),uv};
}
fragment float4 screenPS(Present a [[stage_in]],texture2d<float> color [[texture(0)]]) {
    constexpr sampler linearFilter(coord::normalized,filter::linear,address::clamp_to_edge);
    return float4(color.sample(linearFilter,a.uv).rgb,1);
}
