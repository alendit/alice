// A threaded triangle tree. Static geometry is uploaded once per level;
// rebuilding just the moving tree keeps the cost proportional to visible poses.
#include "scene.h"
#include <emscripten/emscripten.h>
#include <algorithm>
#include <cmath>
#include <vector>
namespace {
struct Node { float lo[3]; int first; float hi[3]; int end; };
struct Tri { float a[3]; unsigned id; float u[3],s,v[3],t,uv[4]; };
static_assert(sizeof(Node)==32 && sizeof(Tri)==64 && sizeof(WebLight)==48,"ray buffers");
std::vector<Node> nodes;
std::vector<Tri> tris;
float center(const Tri &t,int i) {return t.a[i]+(t.u[i]+t.v[i])/3;}
void build(int start,int end,int depth=0) {
    Node box={{1e30f,1e30f,1e30f},start,{-1e30f,-1e30f,-1e30f},start-end};
    float length=-1; int axis=0;
    for (int d=0;d<3;d++) {
        for (int j=start;j<end;j++) {
            auto &t=tris[j];
            box.lo[d]=std::min(box.lo[d],t.a[d]+std::min(0.f,std::min(t.u[d],t.v[d])));
            box.hi[d]=std::max(box.hi[d],t.a[d]+std::max(0.f,std::max(t.u[d],t.v[d])));
        }
        if (box.hi[d]-box.lo[d]>length) {length=box.hi[d]-box.lo[d];axis=d;}
        box.lo[d]-=.01f; box.hi[d]+=.01f;
    }
    auto index=nodes.size(); nodes.push_back(box);
    if (end-start<=5) return;
    float mid=.5f*(box.lo[axis]+box.hi[axis]);
    auto first=tris.begin()+start,last=tris.begin()+end;
    auto split=std::partition(first,last,[=](const Tri &t){return center(t,axis)<mid;});
    if (split==first || split==last || depth>=24) {
        split=first+(end-start)/2;
        std::nth_element(first,split,last,[=](const Tri &a,const Tri &b){return center(a,axis)<center(b,axis);});
    }
    int k=split-tris.begin();
    build(start,k,depth+1); build(k,end,depth+1);
    nodes[index].end=nodes.size(); // skip the entire subtree on a box miss
}
struct Cell { unsigned id[8]; };
std::vector<Cell> grid;
// Rank actual map sources in world cells. Dynamic lights bypass this static
// shortlist. Visibility and signed/spot falloff are evaluated at the hit.
void cluster(const WebLight *lights,int count,float *info) {
    Node box=nodes[0]; int n[3]; float step=96;
    for (;;) {
        for (int d=0;d<3;d++) n[d]=std::max(1,int(std::ceil((box.hi[d]-box.lo[d])/step)));
        if (double(n[0])*n[1]*n[2]<=65536) break;
        step*=1.25f;
    }
    for (int d=0;d<3;d++) {info[d]=box.lo[d];info[4+d]=n[d];}
    info[3]=step; info[7]=count;
    grid.resize(n[0]*n[1]*n[2]);
    for (int k=0;k<(int)grid.size();k++) {
        auto &c=grid[k]; c={}; float score[8]={};
        float x=info[0]+(k%n[0]+.5f)*step,y=info[1]+(k/n[0]%n[1]+.5f)*step,
              z=info[2]+(k/(n[0]*n[1])+.5f)*step;
        for (int j=0;j<count;j++) {
            auto &l=lights[j];
            float a=x-l.pos[0],b=y-l.pos[1],d=z-l.pos[2];
            if (l.spot[3]>0 && a*l.spot[0]+b*l.spot[1]+d*l.spot[2]<-step) continue;
            float w=std::abs(l.pos[3])*30000/(a*a+b*b+d*d+16);
            if (w<.25f || w<=score[7]) continue;
            int i=7;
            while (i && w>score[i-1]) {score[i]=score[i-1];c.id[i]=c.id[i-1];i--;}
            c.id[i]=j+1; score[i]=w;
        }
    }
}
}
void WebBeginRays() { nodes.clear(); tris.clear(); }
void WebTriangle(const float *a,const float *b,const float *c,
                 const float *ta,const float *tb,const float *tc,unsigned image,unsigned flags) {
    Tri t;
    for (int d=0;d<3;d++) {t.a[d]=a[d];t.u[d]=b[d]-a[d];t.v[d]=c[d]-a[d];}
    for (int d=0;d<2;d++) {t.uv[d]=tb[d]-ta[d];t.uv[2+d]=tc[d]-ta[d];}
    // 11-bit image slot, alpha threshold + sense, 4 bits per emission channel.
    t.id=((image-1024)&2047)|((flags&511)<<11);
    for (int i=0;i<3;i++) t.id|=((flags>>(12+i*7))&15)<<(20+4*i);
    t.s=ta[0]; t.t=ta[1]; tris.push_back(t);
}
void WebStatic(const WebLight *lights,int count) {
    if (!tris.empty()) build(0,tris.size());
    float info[8]={}; grid.clear();
    if (!nodes.empty()) cluster(lights,count,info);
    EM_ASM({Module.gpu.world(HEAPU8,$0,$1,$2,$3,$4,$5,$6,$7,$8);},nodes.data(),nodes.size(),
           tris.data(),tris.size(),lights,count,grid.data(),grid.size(),info);
}
void WebMoving(const WebLight *lights,int count,const float *view,const float *projection,
               const float *eye,float time) {
    if (!tris.empty()) build(0,tris.size());
    EM_ASM({Module.gpu.resolve(HEAPU8,$0,$1,$2,$3,$4,$5,$6,$7,$8,$9);},nodes.data(),nodes.size(),
           tris.data(),tris.size(),lights,count,view,projection,eye,time);
}
