// Run on macOS with clang++ -std=c++17 -Isrc/mac tools/test-fixtures.cpp.
#include "fixtures.h"
#include <cassert>
#include <cmath>
#include <cstdio>
using namespace alicefx;
static void insert(std::vector<AliceVertex> &v,float x,unsigned key,float size=1) {
    AliceVertex a={}; a.p[0]=x; a.fixture=key; a.emission=0xffffff; a.diffuse=1;
    v.push_back(a); a.p[1]=size; v.push_back(a); a.p[1]=0; a.p[2]=2; v.push_back(a);
}
static void check(const Tree &tree,unsigned root,unsigned parent=0) {
    const auto &n=tree.nodes.at(root-1);
    assert(n.links.z==parent);
    if (n.links.w) {
        float c=0;
        for (unsigned j=0;j<n.links.y;j++) {
            float w=tree.areas.at(n.links.x+j).cumulative;
            assert(w>c); c=w;
        }
        assert(n.colorPower.w==c);
    } else {
        float w=0;
        for (int j=0;j<2;j++) {
            const auto &child=tree.nodes.at(n.links[j]-1);
            w+=child.colorPower.w;
            assert(distance(child.sphere.xyz,n.sphere.xyz)+child.sphere.w<=n.sphere.w+.001f);
            check(tree,n.links[j],root);
        }
        assert(fabsf(w-n.colorPower.w)<.001f);
    }
}
static void checkGlass() {
    // Two batches of the same pane, in world space well away from its pivot.
    LanternGlass pane;
    AliceVertex v[3]={};
    const float vertices[][3]={{92,20,30},{100,12,30},{100,20,36},
                               {108,20,30},{100,28,30},{100,20,24}};
    for (int j=0;j<6;j+=3) {
        for (int i=0;i<3;i++) std::copy_n(vertices[j+i],3,v[i].p);
        pane.include(v);
    }
    AliceLight lights[]={{{100,20,30},-1,{1,1,1}},{{100,20,30},30,{1,1,1}},
                         {{100,20,30},30,{0,0,0}},{{130,20,30},30,{1,1,1}},
                         {{100,20,20.6f},30,{1,1,0}},{{101,20,30},30,{1,1,0}}};
    lights[1].radius=.2f;
    float4 h;
    assert(pane.match(lights,4,h)==4); // no negative, spot, dark or distant light
    assert(pane.match(lights,5,h)==4); // source near the frame
    assert(pane.match(lights,6,h)==5); // only the nearest eligible one
    assert(distance(h.xyz,float3{100,20,30})<.001f && fabsf(h.w-sqrtf(164))<.001f);
    assert(lights[5].position[0]==101); // the real surface light hasn't moved
}
int main() {
    checkGlass();
    std::vector<AliceVertex> world;
    insert(world,-160,0); insert(world,0,0); insert(world,1,0,3); insert(world,400,0);
    Tree fixed; fixed.root=fixed.add(world,0); check(fixed,fixed.root);
    assert(fixed.order.size()==3 && fixed.areas.size()==4);
    assert(world[3].fixture==world[6].fixture && world[3].fixture!=world[0].fixture);
    auto group=fixed.nodes.at(world[3].fixture-1);
    assert(fabsf(fixed.areas[group.links.x].cumulative/group.colorPower.w-.25f)<.00001f);
    Events events;
    for (float x : {1200.f,1200.f,1201.f,1600.f}) {
        std::vector<AliceVertex> posed;
        insert(posed,x,9); insert(posed,x+1,9); insert(posed,x+2,9);
        Tree current=fixed;
        auto root=current.add(posed,(unsigned)world.size()/3);
        check(current,root); check(current,fixed.root);
        assert(current.order.size()==1 && current.nodes.at(root-1).links.w==9);
        assert(current.areas.back().triangle==6 && posed[0].fixture==posed[6].fixture);
        bool first=events.previous.empty();
        events.update(current,(unsigned)fixed.nodes.size());
        if (first) assert(events.bounds.size()==1 && events.bounds.front().strength==1);
        else if (x==1200) assert(events.bounds.empty());
        else if (x==1201) assert(events.bounds.size()==2 && events.bounds.front().strength<.5f &&
                                 events.bounds.front().strength==events.bounds.back().strength);
        else assert(events.bounds.size()==2 && events.bounds[1].strength==1);
    }
    events.update(fixed,(unsigned)fixed.nodes.size());
    assert(events.previous.empty() && events.bounds.size()==1);
    AliceLight a={{0,0,0},16,{1,1,1}},b=a;
    b.position[0]=3; assert(smallMotion({a},{b}));
    b.intensity=2; assert(!smallMotion({a},{b}) && !smallMotion({a},{}));
    puts("PASS lantern glass anchors, spatial groups, conditional power, stable posed identity, motion, step and removal");
}
