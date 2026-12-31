#pragma once
// CPU light tree. Links use 1-based node indices; a nonzero key is a leaf.
// A leaf owns a conditional triangle CDF, not a proxy point light. Only its
// proposal changes: the selected point still sees the real mask and geometry.
#include "scene_math.h"
#include <algorithm>
#include <map>
#include <unordered_map>
#include <vector>
#include "metal.h"

namespace alicefx {
using namespace simd;
struct Area { unsigned triangle; float cumulative; };
struct Node { float4 sphere,colorPower; uint4 links; };
static_assert(sizeof(Node)==48);
inline float3 position(const float *p) { return {p[0],p[1],p[2]}; }
// A lantern's additive panes aren't part of the ray-traced solid mesh. Use
// their posed bounds for the mist, not the model origin (on the wall bracket).
struct LanternGlass {
    float3 lo={INFINITY,INFINITY,INFINITY},hi=-lo;
    void include(const AliceVertex v[3]) {
        for (int i=0;i<3;i++) {
            float3 p=position(v[i].p);
            lo=simd_min(lo,p); hi=simd_max(hi,p);
        }
    }
    // The circumscribed sphere includes the narrow ribs around the panes.
    // Bind only the nearest positive point source inside it, never a spot.
    unsigned match(const AliceLight *lights,unsigned count,float4 &housing) const {
        float3 center=.5f*(lo+hi);
        float radius=.5f*distance(lo,hi);
        housing={center.x,center.y,center.z,radius};
        float best=radius*radius;
        unsigned found=count;
        for (unsigned i=0;i<count;i++) {
            auto &l=lights[i];
            if (l.intensity<=0 || l.radius!=0 || simd_reduce_max(position(l.color))<.035f) continue;
            float d=distance_squared(position(l.position),center);
            if (d<best) { best=d; found=i; }
        }
        return found;
    }
};
inline unsigned cellKey(float3 p,unsigned image) {
    // Static emitters may be many BSP faces. Partition by material and a fixed
    // world grid, not camera visibility. Posed lamps use entity+shader instead.
    unsigned key=image+17;
    for (int j=0;j<3;j++) key=(key^unsigned(int(floorf((p[j]+64)/128))))*16777619u;
    return key ? key : 1;
}
struct Tree {
    std::vector<Node> nodes;
    std::vector<Area> areas;
    std::vector<unsigned> order;
    unsigned root=0;
    unsigned split(size_t from,size_t to) {
        if (to-from==1) return order[from];
        float3 lo=nodes[order[from]-1].sphere.xyz,hi=lo;
        for (size_t j=from+1;j<to;j++) {
            float3 p=nodes[order[j]-1].sphere.xyz;
            lo=simd_min(lo,p); hi=simd_max(hi,p);
        }
        float3 extent=hi-lo;
        int axis=extent.x>extent.y ? 0 : 1;
        if (extent.z>extent[axis]) axis=2;
        size_t mid=(from+to)/2;
        std::nth_element(order.begin()+from,order.begin()+mid,order.begin()+to,[&](unsigned a,unsigned b){
            float x=nodes[a-1].sphere[axis],y=nodes[b-1].sphere[axis]; return x==y ? a<b : x<y;
        });
        unsigned a=split(from,mid),b=split(mid,to),id=unsigned(nodes.size()+1);
        auto &x=nodes[a-1],&y=nodes[b-1];
        x.links.z=y.links.z=id;
        float3 p=.5f*(x.sphere.xyz+y.sphere.xyz);
        float r=.5f*distance(x.sphere.xyz,y.sphere.xyz)+std::max(x.sphere.w,y.sphere.w);
        float4 power=x.colorPower+y.colorPower;
        nodes.push_back({{p.x,p.y,p.z,r},power,{a,b,0,0}});
        return id;
    }
    unsigned add(std::vector<AliceVertex> &vertices,unsigned offset) {
        struct Group {
            float3 lo,hi,power;
            std::vector<Area> members;
        };
        std::map<unsigned,Group> groups;
        for (unsigned i=0;i<vertices.size();i+=3) {
            auto v=vertices.data()+i;
            if (!v->emission) continue;
            float3 a=position(v->p),b=position(v[1].p),c=position(v[2].p);
            unsigned rgb=v->emission;
            float3 e=float3{float(rgb&255),float((rgb>>8)&255),float((rgb>>16)&255)}/255.f;
            float area=.5f*length(cross(b-a,c-a));
            unsigned key=offset && v->fixture ? v->fixture : cellKey((a+b+c)/3.f,v->diffuse);
            auto &g=groups[key];
            if (g.members.empty()) { g.lo=g.hi=a; g.power={}; }
            g.lo=simd_min(g.lo,simd_min(a,simd_min(b,c)));
            g.hi=simd_max(g.hi,simd_max(a,simd_max(b,c)));
            g.power+=area*e;
            float energy=dot(g.power,float3{.2126f,.7152f,.0722f});
            g.members.push_back({offset+i/3,energy});
        }
        order.clear();
        for (auto &[key,g]:groups) {
            unsigned id=unsigned(nodes.size()+1),first=unsigned(areas.size());
            float3 p=(g.lo+g.hi)*.5f;
            float r=std::max(1.f,.5f*distance(g.hi,g.lo));
            nodes.push_back({{p.x,p.y,p.z,r},{g.power.x,g.power.y,g.power.z,g.members.back().cumulative},
                             {first,unsigned(g.members.size()),0,key}});
            order.push_back(id);
            for (auto m:g.members) {
                vertices[3*(m.triangle-offset)].fixture=id;
                areas.push_back(m);
            }
        }
        return order.empty() ? 0 : split(0,order.size());
    }
};
// Mark the old AND new influence volumes of moved, created or lost fixtures.
// Neither a regrouped tree nor a changing triangle count is a reason to clear
// illumination history on the other side of a map.
struct Change { float4 sphere; float strength; };
static_assert(sizeof(Change)==32);
// A moving point light and a cut to a different light set are different
// events. Compare records on the CPU, not an in-flight appended GPU buffer.
inline bool smallMotion(const std::vector<AliceLight> &a,const std::vector<AliceLight> &b) {
    if (a.size()!=b.size()) return false;
    for (size_t i=0;i<a.size();i++) {
        const auto &x=a[i], &y=b[i];
        if (x.radius || y.radius || x.direction[1]!=y.direction[1] || x.direction[2]!=y.direction[2] ||
            x.falloff!=y.falloff || distance(position(x.position),position(y.position))>8 ||
            fabsf(x.intensity-y.intensity)>.08f*fabsf(x.intensity) ||
            distance(position(x.color),position(y.color))>.08f*length(position(x.color))) return false;
    }
    return true;
}
struct Events {
    std::unordered_map<unsigned,float4> previous;
    std::vector<Change> bounds;
    void update(const Tree &tree,unsigned first) {
        bounds.clear();
        std::unordered_map<unsigned,float4> next;
        for (size_t i=first;i<tree.nodes.size();i++) {
            auto &n=tree.nodes[i];
            if (!n.links.w) continue;
            float4 b=n.sphere; b.w+=std::clamp(3.f*sqrtf(n.colorPower.w),12.f,240.f);
            next[n.links.w]=b;
            auto it=previous.find(n.links.w);
            if (it==previous.end()) bounds.push_back({b,1});
            else {
                auto old=it->second;
                float travel=distance(old.xyz,b.xyz);
                // Sub-unit pose updates are normal, not repeated light cuts.
                float amount=std::min(1.f,(travel+2*fabsf(old.w-b.w))/std::clamp(.09f*b.w,3.f,16.f));
                if (amount>.01f) {
                    bounds.push_back({old,amount});
                    if (travel>.05f*b.w) bounds.push_back({b,amount});
                }
                previous.erase(it);
            }
        }
        for (auto &entry:previous) bounds.push_back({entry.second,1});
        previous.swap(next);
    }
};
}
