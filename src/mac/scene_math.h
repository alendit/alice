#pragma once
// Small intersection of Apple SIMD used by geometry.h and fixtures.h. Clang
// vector expressions keep the same rounding, alignment and swizzle semantics
// in WASM; no Metal or platform frameworks in the portable collector.
#ifdef __EMSCRIPTEN__
#include <algorithm>
#include <cmath>
namespace simd {
using float3 = float __attribute__((ext_vector_type(3)));
using float4 = float __attribute__((ext_vector_type(4)));
using uint4 = unsigned __attribute__((ext_vector_type(4)));
inline float dot(float3 a,float3 b) { return a.x*b.x+a.y*b.y+a.z*b.z; }
inline float3 cross(float3 a,float3 b) { return a.yzx*b.zxy-a.zxy*b.yzx; }
inline float length(float3 a) { return std::sqrt(dot(a,a)); }
inline float distance(float3 a,float3 b) { return length(a-b); }
inline float distance_squared(float3 a,float3 b) { return dot(a-b,a-b); }
inline float3 simd_min(float3 a,float3 b) { return a<b?a:b; }
inline float3 simd_max(float3 a,float3 b) { return a>b?a:b; }
inline float simd_reduce_max(float3 a) { return std::max({a.x,a.y,a.z}); }
template<class T> bool simd_any(T a) { return a.x || a.y || a.z; }
}
#else
#include <simd/simd.h>
#endif
