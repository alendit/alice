#include "geometry.h"
#include <algorithm>
#include <cmath>
#include <numeric>

// Shared edges are evaluated in opposite directions. Fusing only one of
// a*w + b*(1-w) into the add makes 1/4 and 3/4 samples disagree by an ULP
// on Apple Silicon. Keep both products equally rounded, including PN terms.
#pragma clang fp contract(off)
namespace alicegeo {
using namespace simd;
namespace {
float3 xyz(const float *p) { return {p[0],p[1],p[2]}; }
void store(float *p,float3 x) { p[0]=x.x; p[1]=x.y; p[2]=x.z; }
float3 unit(float3 v) {
    float d=dot(v,v);
    return d>1e-12f ? v/std::sqrt(d) : float3{};
}
float fade(float a,float b,float x) {
    float t=std::min(1.f,std::max(0.f,(x-a)/(b-a)));
    return t*t*(3-2*t);
}
unsigned following(unsigned i) { return i%3==2 ? i-2 : i+1; }
struct Point { float3 w,offset; };
const Point corners[]={{{1,0,0},{}},{{0,1,0},{}},{{0,0,1},{}}};
struct Triangle {
    const AliceVertex *v[3];
    AliceVertex at(Point p) const {
        float3 w=p.w;
        for (int i=0;i<3;i++) if (w[i]==1) return *v[i];
        const auto &a=*v[0], &b=*v[1], &c=*v[2];
        AliceVertex out=a;
        float3 pos=w.x*xyz(a.p)+w.y*xyz(b.p)+w.z*xyz(c.p)+p.offset;
        store(out.p,pos); store(out.previous,pos); out.previousID=0;
        store(out.normal,unit(w.x*xyz(a.normal)+w.y*xyz(b.normal)+w.z*xyz(c.normal)));
        for (unsigned j=0;j<2;j++) {
            out.uv[j]=w.x*a.uv[j]+w.y*b.uv[j]+w.z*c.uv[j];
            out.lightUV[j]=w.x*a.lightUV[j]+w.y*b.lightUV[j]+w.z*c.lightUV[j];
            out.scroll[j]=w.x*a.scroll[j]+w.y*b.scroll[j]+w.z*c.scroll[j];
        }
        return out;
    }
    void emit(Point a,Point b,Point c,unsigned entity,unsigned key,Sink sink) const {
        AliceVertex tri[]={at(a),at(b),at(c)};
        sink(tri,entity,key);
    }
};
// Red/green templates. An edge is split iff *both* incident faces ask for
// the same midpoint. The one- and two-split variants leave other edges intact.
template<class Midpoint,class Emit>
void split(Point a,Point b,Point c,unsigned mask,Midpoint mid,Emit emit) {
    if (!mask) { emit(a,b,c); return; }
    if (mask==7) {
        Point x=mid(a,b), y=mid(b,c), z=mid(c,a);
        emit(a,x,z); emit(x,b,y); emit(z,y,c); emit(x,y,z);
        return;
    }
    while (mask!=1 && mask!=3) {
        Point t=a; a=b; b=c; c=t;
        mask=(mask>>1)|((mask&1)<<2);
    }
    Point x=mid(a,b);
    emit(a,x,c);
    if (mask==1) emit(x,b,c);
    else { Point y=mid(b,c); emit(x,b,y); emit(x,y,c); }
}
// Which original edge contains this segment? -1 denotes a new interior edge.
int side(float3 w) { return !w.z ? 0 : !w.x ? 1 : !w.y ? 2 : -1; }
}

// Within one draw, only pair exactly coincident, oppositely wound edges.
// A UV split can use two indices at the same position; never average the UVs.
// Three or more faces, hard normals and inconsistent winding stay pinned.
void Refiner::adjacency(const unsigned *idx,unsigned n) {
    order.resize(vertices.size()); canonical.resize(vertices.size());
    std::iota(order.begin(),order.end(),0u);
    std::sort(order.begin(),order.end(),[&](unsigned i,unsigned j) {
        auto a=vertices[i].p, b=vertices[j].p;
        for (int k=0;k<3;k++) if (a[k]!=b[k]) return a[k]<b[k];
        return i<j;
    });
    unsigned rep=order.front();
    for (unsigned i:order) {
        if (simd_any(xyz(vertices[i].p)!=xyz(vertices[rep].p))) rep=i;
        canonical[i]=rep;
    }
    head.assign(vertices.size(),-1); next.resize(n); twin.assign(n,-1);
    for (unsigned i=0;i<n;i++) {
        unsigned a=canonical[idx[i]], b=canonical[idx[following(i)]], lo=std::min(a,b);
        int j=head[lo];
        for (;j>=0;j=next[j]) {
            unsigned c=canonical[idx[j]], d=canonical[idx[following(j)]];
            if (std::max(c,d)!=std::max(a,b)) continue;
            if (twin[j]==-1 && a==d && b==c && a!=b) { twin[j]=int(i); twin[i]=j; }
            else {
                if (twin[j]>=0) twin[twin[j]]=-2;
                twin[i]=twin[j]=-2;
            }
            break;
        }
        if (j<0) { next[i]=head[lo]; head[lo]=int(i); }
    }
}

bool Refiner::curves(const unsigned *idx,unsigned n,unsigned entity,unsigned budget,Sink sink) {
    faces.resize(n/3); edges.assign(n,{});
    for (unsigned i=0;i<n;i+=3) {
        float3 a=xyz(vertices[idx[i]].p), b=xyz(vertices[idx[i+1]].p), c=xyz(vertices[idx[i+2]].p);
        float3 normal=cross(b-a,c-a);
        float longest=std::max({length(b-a),length(c-a),length(c-b),.0001f});
        faces[i/3]={unit(normal),length(normal)/longest};
    }
    // Cubic PN controls expressed as offsets from the original plane. Clamp
    // against *both* altitudes so a long diagonal cannot fold a thin strip.
    bool curved=false;
    const bool lamp=vertices[idx[0]].emission!=0;
    const float strength=tier==ALICE_ENHANCED ? .55f : tier==ALICE_ULTRA ? .87f : 1.f;
    for (unsigned i=0;i<n;i++) {
        if (twin[i]<0 || unsigned(twin[i])<i) continue;
        unsigned j=twin[i];
        auto &f=faces[i/3], &g=faces[j/3];
        float height=std::min(f.altitude,g.altitude);
        if (height<.001f) continue;
        auto &a=vertices[idx[i]], &b=vertices[idx[j]];
        float3 A=xyz(a.p), B=xyz(b.p), u=unit(xyz(a.normal)), v=unit(xyz(b.normal));
        if (idx[i]!=idx[following(j)] || idx[j]!=idx[following(i)]) {
            float3 u2=unit(xyz(vertices[idx[following(j)]].normal));
            float3 v2=unit(xyz(vertices[idx[following(i)]].normal));
            if (dot(u,u2)<.97f || dot(v,v2)<.97f) continue;
            u=unit(u+u2); v=unit(v+v2);
            stats.seams++;
        }
        edges[i].shared=edges[j].shared=true;
        float crease=fade(.10f,.32f,dot(f.normal,g.normal));
        if (!crease) continue;
        float agreement=dot(u,v);
        if (agreement<=.06f || agreement>=.99999f) continue;
        float3 x=-u*dot(B-A,u), y=v*dot(B-A,v);
        float weight=strength*crease*fade(.06f,.32f,agreement);
        weight=std::min(weight,.55f*height/std::max(.0001f,std::max(length(x),length(y))));
        // Approximate projected chord error. Static meshes are view independent.
        // Fade out curvature and morph the second level back onto its first-
        // level chords before dropping it, rather than snapping at an LOD cut.
        float scale=entity && !lamp ? focal/std::max(8.f,distance(eye,(A+B)*.5f)) : 8.f;
        float error=scale*weight*length(x+y)*.125f;
        weight*=fade(.025f,.18f,error);
        if (!weight) continue;
        float second=tier==ALICE_ENHANCED ? 0 : tier==ALICE_ULTRA ? fade(.55f,1.35f,error) : fade(.09f,.35f,error);
        edges[i]={x*weight,y*weight,second,true};
        edges[j]={y*weight,x*weight,second,true};
        curved=true;
    }
    if (!curved) return false;
    // Area-light counts are part of the reservoir identity. A view-dependent
    // split on a moving emitter would reset history for the entire picture.
    if (lamp && tier>=ALICE_ULTRA) for (auto &edge:edges) if (edge.shared) edge.second=1;
    // Select whole draws, never half a seam. The bound includes all green
    // transitions. Prefer one consistent pass to dropping a large draw.
    unsigned extra=0,base=0;
    for (unsigned i=0;i<n;i+=3) {
        auto e=&edges[i];
        unsigned first=e[0].shared+e[1].shared+e[2].shared;
        base+=first;
        extra+=(e[0].second || e[1].second || e[2].second) ? 4*(1+first)-1 : first;
    }
    if (base>budget) { stats.limited++; return false; }
    bool two=extra<=budget;
    if (!two) stats.limited++;
    for (unsigned i=0;i<n;i+=3) {
        auto e=&edges[i];
        Triangle tri={{&vertices[idx[i]],&vertices[idx[i+1]],&vertices[idx[i+2]]}};
        unsigned mask=0,fine=0;
        float interior=0;
        for (int k=0;k<3;k++) {
            if (e[k].shared) mask|=1u<<k;
            if (two && e[k].second) { fine|=1u<<k; interior=std::max(interior,e[k].second); }
        }
        if (!mask) { tri.emit(corners[0],corners[1],corners[2],entity,i/3,sink); continue; }
        // Child identity is parent + both templates + ordinal, not the global
        // emission order. A changed split must not inherit another child's hit.
        unsigned key=i/3 | (mask|(fine<<3))<<16, child=0;
        auto emit=[&](Point a,Point b,Point c) { tri.emit(a,b,c,entity,key|(child++<<24),sink); };
        auto midpoint=[&](Point a,Point b) {
            float3 w=(a.w+b.w)*.5f;
            int edge=side(w);
            float3 d={};
            // PN center = E + (E-V)/2. Working relative to the affine patch
            // keeps small offsets precise far from the map origin.
            for (int k=0;k<3;k++) {
                float u=w[k],v=w[(k+1)%3],h=.5f*w[(k+2)%3];
                d+=u*v*((u+h)*e[k].a+(v+h)*e[k].b);
            }
            float t=edge<0 ? interior : e[edge].second;
            if (edge<0 || w[edge]!=.5f) d=t*d+(.5f*(1-t))*(a.offset+b.offset);
            stats.maxCurve=std::max(stats.maxCurve,length(d));
            return Point{w,d};
        };
        auto refine=[&](Point a,Point b,Point c) {
            if (!fine) { emit(a,b,c); return; }
            auto active=[&](Point p,Point q) { int k=side(p.w+q.w); return k<0 || (fine&(1u<<k)); };
            unsigned m=active(a,b)|(active(b,c)<<1)|(active(c,a)<<2);
            split(a,b,c,m,midpoint,emit);
        };
        split(corners[0],corners[1],corners[2],mask,midpoint,refine);
        stats.parents++; stats.children+=child;
    }
    return true;
}

// A screened, periodic integration of the calibrated source gradients. This
// does not read learned paint, roughness, metallic, baked light or detail noise.
void Height::recover(const unsigned *slopes,unsigned w,unsigned h) {
    width=w; height=h;
    unsigned n=w*h;
    z.assign(n,0);
    std::vector<float> rhs(n),scratch(n);
    for (unsigned y=0;y<h;y++) for (unsigned x=0;x<w;x++) {
        unsigned l=y*w+(x+w-1)%w,r=y*w+(x+1)%w,t=((y+h-1)%h)*w+x,b=((y+1)%h)*w+x;
        int dx=int(slopes[r]&255)-int(slopes[l]&255);
        int dy=int((slopes[b]>>8)&255)-int((slopes[t]>>8)&255);
        rhs[y*w+x]=float(dx+dy)/127.5f;
    }
    for (int pass=0;pass<20;pass++) {
        for (unsigned y=0;y<h;y++) for (unsigned x=0;x<w;x++) {
            unsigned i=y*w+x;
            scratch[i]=(rhs[i]+z[y*w+(x+w-1)%w]+z[y*w+(x+1)%w]+
                        z[((y+h-1)%h)*w+x]+z[((y+1)%h)*w+x])/4.12f;
        }
        z.swap(scratch);
    }
    for (float &v:z) v=.35f*std::tanh(v*6.f);
}
float Height::sample(float u,float v) const {
    float x=(u-std::floor(u))*width-.5f,y=(v-std::floor(v))*height-.5f;
    unsigned a=unsigned(int(std::floor(x))+int(width))%width,b=(a+1)%width;
    unsigned c=unsigned(int(std::floor(y))+int(height))%height,d=(c+1)%height;
    x-=std::floor(x); y-=std::floor(y);
    return (1-y)*((1-x)*z[c*width+a]+x*z[c*width+b])+y*((1-x)*z[d*width+a]+x*z[d*width+b]);
}

void Refiner::queue(const unsigned *idx,unsigned n,const float *plane,const Height &height,Sink sink) {
    float3 normal=unit(xyz(plane));
    for (unsigned i=0;i<n;i+=3) {
        Tile tile={{vertices[idx[i]],vertices[idx[i+1]],vertices[idx[i+2]]},&height,normal,0,0,0};
        float3 a=xyz(tile.v[0].p), b=xyz(tile.v[1].p), c=xyz(tile.v[2].p);
        tile.area=length(cross(b-a,c-a))*.5f;
        tile.altitude=2*tile.area/std::max({length(b-a),length(c-a),length(c-b),.0001f});
        if (tile.area<240 || tile.altitude<10 || !dot(normal,normal)) sink(tile.v,0,0);
        else tiles.push_back(tile);
    }
}
void Refiner::finishWorld(Sink sink) {
    // Assign subdivisions globally by area per new triangle. BSP ordering must
    // not decide which wall gets relief. Each level adds 8, 24 or 96 triangles.
    struct Choice { float priority; unsigned index; int level; };
    std::vector<Choice> choices;
    for (unsigned i=0;i<tiles.size();i++) {
        float area=tiles[i].area;
        choices.push_back({area,i,1});
        if (area>=1100) choices.push_back({area*.25f,i,2});
        if (area>=6500) choices.push_back({area*.0625f,i,3});
    }
    std::stable_sort(choices.begin(),choices.end(),[](Choice a,Choice b) { return a.priority>b.priority; });
    unsigned budget=96000;
    const unsigned cost[]={0,8,24,96};
    for (const Choice &c:choices) {
        if (cost[c.level]>budget) { stats.reduced++; continue; }
        tiles[c.index].depth=c.level;
        budget-=cost[c.level];
    }
    // Seed the interior, then split only interior edges. Even a BSP T-junction
    // keeps its original position and topology. Fade the last few units to flat.
    for (const auto &tile:tiles) {
        if (!tile.depth) { sink(tile.v,0,0); continue; }
        Triangle tri={{tile.v,tile.v+1,tile.v+2}};
        auto sample=[&](float3 w) {
            auto v=tri.at({w,{}});
            float dist=tile.altitude*std::min({w.x,w.y,w.z});
            float d=tile.height->sample(v.uv[0],v.uv[1])*fade(0,5,dist);
            stats.maxRelief=std::max(stats.maxRelief,std::abs(d));
            return Point{w,d*tile.normal};
        };
        auto mid=[&](Point x,Point y) { return sample((x.w+y.w)*.5f); };
        unsigned children=0;
        auto recurse=[&](auto &self,Point x,Point y,Point z,int level)->void {
            if (!level) { tri.emit(x,y,z,0,0,sink); children++; return; }
            unsigned mask=(side(x.w+y.w)<0)|((side(y.w+z.w)<0)<<1)|((side(z.w+x.w)<0)<<2);
            split(x,y,z,mask,mid,[&](Point p,Point q,Point r) { self(self,p,q,r,level-1); });
        };
        Point center=sample(float3{1,1,1}/3.f);
        for (int k=0;k<3;k++) recurse(recurse,corners[k],corners[(k+1)%3],center,tile.depth);
        stats.relief++; stats.displaced+=children;
    }
    std::vector<Tile>().swap(tiles);
}

void Refiner::submit(const unsigned *idx,unsigned count,unsigned entity,const float *plane,const Height *height,Sink sink) {
    unsigned n=count-count%3;
    if (!n) return;
    for (unsigned i=0;i<n;i++) if (idx[i]>=vertices.size()) return;
    const unsigned limit=entity ? (tier==ALICE_CINEMATIC ? 80000 : tier==ALICE_ULTRA ? 40000 : 16000) : 64000;
    unsigned used=stats.children-stats.parents;
    unsigned budget=limit-std::min(limit,used);
    if (tier==ALICE_CINEMATIC && !entity && plane && height && !height->z.empty()) {
        queue(idx,n,plane,*height,sink);
        return;
    }
    if (tier && !plane && n>3) {
        adjacency(idx,n);
        if (curves(idx,n,entity,budget,sink)) return;
    }
    for (unsigned i=0;i<n;i+=3) {
        AliceVertex tri[]={vertices[idx[i]],vertices[idx[i+1]],vertices[idx[i+2]]};
        sink(tri,entity,i/3);
    }
}
}
