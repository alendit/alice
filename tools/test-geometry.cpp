// Standalone on Mac: c++ -std=c++14 -O2 -Isrc/mac tools/test-geometry.cpp \
//     src/mac/geometry.cpp -o build/test-geometry && build/test-geometry
#include "geometry.h"
#include <array>
#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdio>
#include <map>
#include <set>
using namespace alicegeo;
using namespace simd;
using Vertex=AliceVertex;
using Position=std::array<float,3>;
struct Draw { Vertex v[3]; unsigned id; };
static std::vector<Draw> tris;
static void record(const Vertex *v,unsigned entity,unsigned id) {
    assert(entity==0 || entity==42);
    tris.push_back({{v[0],v[1],v[2]},id});
}
static Vertex vertex(float x,float y,float nx,float nz) {
    Vertex v={};
    v.normal[0]=nx; v.normal[2]=nz;
    v.p[0]=v.previous[0]=x; v.p[1]=v.previous[1]=y;
    v.uv[0]=x; v.uv[1]=y;
    v.lightUV[0]=x+1; v.lightUV[1]=y-2;
    v.scroll[0]=y; v.scroll[1]=x;
    v.flags=512; v.diffuse=7; v.layers=3; v.lightmap=11;
    return v;
}
static Position pos(const Vertex &v) { return {v.p[0],v.p[1],v.p[2]}; }
// Every generated interior segment must occur *bit identically*, in opposite
// directions, even across a UV seam. No new vertices on an open boundary.
static void checkEdges(unsigned boundary) {
    std::map<std::pair<Position,Position>,unsigned> edges;
    for (auto &t:tris) for (int i=0;i<3;i++) {
        auto a=pos(t.v[i]), b=pos(t.v[(i+1)%3]);
        assert(a!=b);
        ++edges[{a,b}];
    }
    unsigned open=0;
    for (auto &e:edges) {
        assert(e.second==1);
        open+=!edges.count({e.first.second,e.first.first});
    }
    if (open!=boundary) {
        std::fprintf(stderr,"%zu tris: %u unmatched edges, expected %u\n",tris.size(),open,boundary);
        int shown=0;
        for (auto &e:edges) if (!edges.count({e.first.second,e.first.first}) && shown++<8) {
            auto a=e.first.first, b=e.first.second;
            std::fprintf(stderr,"(%.10g %.10g %.10g) -> (%.10g %.10g %.10g)\n",a[0],a[1],a[2],b[0],b[1],b[2]);
        }
    }
    assert(open==boundary);
}
static std::set<unsigned> ids() {
    std::set<unsigned> result;
    for (auto &d:tris) assert(result.insert(d.id).second);
    return result;
}
static Refiner patch(int tier) {
    Refiner g; g.tier=tier; g.eye={0,0,20}; g.focal=500;
    g.vertices={vertex(-3,0,-.6f,.8f),vertex(3,0,.6f,.8f),vertex(0,5,0,1),vertex(0,-5,0,1)};
    return g;
}
static void pair(Refiner &g,bool seam=false) {
    unsigned idx[]={0,1,2,seam ? 5u : 1u,seam ? 4u : 0u,3};
    tris.clear(); g.submit(idx,6,42,nullptr,nullptr,record);
}
static void tiers() {
    unsigned last=0;
    for (int level=0;level<=3;level++) {
        auto g=patch(level); pair(g); checkEdges(4);
        assert(tris.size()>=last); last=tris.size();
        assert((level==0)==(tris.size()==2));
        if (level) assert(g.stats.maxCurve>.1f && g.stats.maxCurve<1);
        for (auto &t:tris) for (auto &v:t.v) {
            assert(v.flags==512 && v.diffuse==7 && v.lightmap==11 && v.layers==3);
            assert(v.p[2]>=0 && v.previous[2]==v.p[2] && !v.previousID);
            assert(v.lightUV[0]==v.uv[0]+1 && v.lightUV[1]==v.uv[1]-2);
            assert(v.scroll[0]==v.uv[1] && v.scroll[1]==v.uv[0]);
        }
        auto a=ids();
        for (auto &v:g.vertices) v.p[1]+=1;
        g.eye.y+=1; pair(g);
        assert(a==ids()); // pose translation, stable child tags
    }
    auto g=patch(ALICE_ULTRA); pair(g); auto near=ids();
    g.focal=10; pair(g); auto far=ids();
    assert(near.size()>far.size());
    for (auto i:near) assert(!far.count(i));
    for (auto &v:g.vertices) v.emission=0xffffff;
    pair(g); auto glow=ids(); g.focal=1000; pair(g);
    assert(ids()==glow);
}
static void constraints() {
    auto g=patch(ALICE_ULTRA);
    for (int i:{0,1}) { Vertex v=g.vertices[i]; v.uv[0]+=10; g.vertices.push_back(v); }
    pair(g,true); checkEdges(4); assert(g.stats.seams==1);
    std::set<float> uv;
    for (auto &t:tris) for (auto &v:t.v) if (!v.p[0] && !v.p[1]) uv.insert(v.uv[0]);
    assert(uv==std::set<float>({0,10}));
    g.vertices[4].normal[0]*=-1; pair(g,true); assert(tris.size()==2);
    g=patch(ALICE_CINEMATIC);
    g.vertices[3].p[1]=0; g.vertices[3].p[2]=5; pair(g); assert(tris.size()==2); // 90 degree crease
    g=patch(ALICE_CINEMATIC);
    unsigned nonmanifold[]={0,1,2,1,0,3,0,1,3};
    tris.clear(); g.submit(nonmanifold,9,42,nullptr,nullptr,record); assert(tris.size()==3);
    for (auto &v:g.vertices) v.normal[0]=v.normal[2]=0;
    pair(g); assert(tris.size()==2);
    g=patch(ALICE_CINEMATIC); g.stats.children=80000;
    pair(g); assert(g.stats.limited && tris.size()==2);
}
static void cylinder() {
    for (unsigned sides:{5u,7u,12u}) {
        Refiner g; g.tier=ALICE_ULTRA; g.focal=600;
        std::vector<unsigned> idx;
        for (int j=0;j<4;j++) for (unsigned i=0;i<=sides;i++) {
            float phi=(i%sides)*6.283185307f/sides;
            float x=std::cos(phi),y=std::sin(phi);
            auto v=vertex(2300.f+10*x,-141.f+10*y,x,0);
            v.p[2]=float(j)*8+7.13f; v.normal[1]=y; v.uv[0]=float(i)/sides;
            unsigned a=g.vertices.size(),b=a+sides+1;
            if (i<sides && j<3) idx.insert(idx.end(),{a,a+1,b,b,a+1,b+1});
            g.vertices.push_back(v);
        }
        for (float distance:{40.f,180.f,450.f,850.f,3000.f}) {
            g.eye={2300.f-distance,-141.f,5.f}; g.stats={};
            tris.clear(); g.submit(idx.data(),idx.size(),42,nullptr,nullptr,record);
            checkEdges(2*sides); ids();
            if (distance<100) assert(g.stats.maxCurve>.08f);
            for (auto &t:tris) {
                auto p=[](Vertex v)->float3 { return {v.p[0],v.p[1],v.p[2]}; };
                auto a=p(t.v[0]),b=p(t.v[1]),c=p(t.v[2]);
                assert(dot(cross(b-a,c-a),a-float3{2300,-141,a.z})>0);
            }
        }
    }
}
static void displacement() {
    Height height; unsigned data[64];
    for (int i=0;i<64;i++) data[i]=0x8080u;
    height.recover(data,8,8); assert(!height.sample(-1,2));
    for (int i=0;i<64;i++) data[i]+=int(14*std::sin((i%8)*.7854f));
    height.recover(data,8,8);
    assert(height.sample(-.25f,2)==height.sample(.75f,1));
    auto g=patch(ALICE_CINEMATIC);
    g.vertices={vertex(-64,0,0,0),vertex(64,0,0,0),vertex(0,128,0,0)};
    for (auto &v:g.vertices) { v.uv[0]/=128; v.uv[1]/=128; }
    float plane[]={0,0,1}; unsigned idx[]={0,1,2};
    tris.clear(); g.submit(idx,3,0,plane,nullptr,record); assert(tris.size()==1);
    tris.clear(); g.submit(idx,3,0,plane,&height,record); g.finishWorld(record);
    checkEdges(3); assert(g.stats.maxRelief>0 && g.stats.maxRelief<=.35f && tris.size()==129);
    tris.clear(); g.stats={};
    for (int i=0;i<900;i++) g.submit(idx,3,0,plane,&height,record);
    g.finishWorld(record);
    assert(g.stats.reduced && g.stats.relief==900 && tris.size()<=96900);
}
int main() {
    tiers(); constraints(); cylinder(); displacement();
    puts("PASS geometry: tiers, identities, UV seams, creases, budgets, 15 cylinder views, relief");
}
