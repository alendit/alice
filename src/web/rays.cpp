// WebGPU backend for the same scene ABI that feeds Metal. Vertices come from
// the shared layer compiler and PN refiner, not a second reader of the BSP.
#include "scene.h"
#include "geometry.h"
#include "fixtures.h"
#include "surface.h"
#include "pacing.h"
#include <emscripten/emscripten.h>
#include <algorithm>
#include <cmath>
#include <numeric>
#include <unordered_map>
#include <vector>

namespace {
using namespace simd;
using alicefx::position;
constexpr unsigned MaxImages=1536, Limit=0xffffffffu;
// One triangle order for raster, secondary hits, motion and area sampling.
// A leaf owns up to four IDs. Miss links skip entire subtrees without a
// per-thread traversal stack or a fixed maximum tree depth in the shader.
struct Tri {
    float a[3]; unsigned image;
    float u[3]; unsigned flags;
    float v[3]; unsigned layers;
    float uv[4], st[2]; unsigned emission,fixture;
    unsigned lights[4]; float scroll[2]; unsigned relief,ordinal;
};
struct Node { float lo[3]; unsigned count; float hi[3]; unsigned end; unsigned ids[4]; };
struct Attr {float n[3];unsigned prior;float prev[3];unsigned wave;};
struct Sample { float uv[2];unsigned image,pad; };
struct Batch {unsigned image,layers,first,count;float lo[3],hi[3];};
struct Accent {float4 sphere,params,source,pixie;};
static_assert(sizeof(Tri)==112 && sizeof(Node)==48 && sizeof(Attr)==32 && sizeof(Batch)==40);
static_assert(sizeof(AliceLight)==48 && sizeof(AliceLayers)==272 && sizeof(AliceMedium)==48);
struct Mesh {
    std::vector<Tri> tris;
    std::vector<Node> nodes;
    std::vector<Attr> attributes;
    std::vector<Batch> batches;
    std::vector<unsigned> indices,order;
    void clear() {tris.clear(); nodes.clear(); attributes.clear(); batches.clear(); indices.clear();}
    float center(unsigned i,int axis) const {
        const auto &t=tris[i]; return t.a[axis]+(t.u[axis]+t.v[axis])/3;
    }
    // Minimise the expected surface area visited by shadow and bounce
    // rays once at map load. Posed meshes use a linear radix tree below.
    void chooseSplit(unsigned start,unsigned end,const Node &box,int &axis,float &mid) const {
        constexpr int bins=12;
        struct Bin {
            float lo[3]={INFINITY,INFINITY,INFINITY},hi[3]={-INFINITY,-INFINITY,-INFINITY};
            unsigned n=0;
            void add(const Bin &b) {
                for (int j=0;j<3;j++) {
                    lo[j]=std::min(lo[j],b.lo[j]);hi[j]=std::max(hi[j],b.hi[j]);
                }
                n+=b.n;
            }
            float cost() const {
                if (!n) return 0;
                const float x=hi[0]-lo[0],y=hi[1]-lo[1],z=hi[2]-lo[2];
                return (x*y+y*z+z*x)*n;
            }
        };
        float best=INFINITY;
        for (int d=0;d<3;d++) {
            const float width=box.hi[d]-box.lo[d];
            if (width<.03f) continue;
            Bin row[bins],a,b;
            for (unsigned j=start;j<end;j++) {
                unsigned i=order[j];const auto &t=tris[i];
                auto &bin=row[std::clamp(int(bins*(center(i,d)-box.lo[d])/width),0,bins-1)];
                for (int k=0;k<3;k++) {
                    bin.lo[k]=std::min(bin.lo[k],t.a[k]+std::min({0.f,t.u[k],t.v[k]}));
                    bin.hi[k]=std::max(bin.hi[k],t.a[k]+std::max({0.f,t.u[k],t.v[k]}));
                }
                bin.n++;
            }
            float prefix[bins];
            for (int j=0;j<bins-1;j++) {a.add(row[j]);prefix[j]=a.cost();}
            for (int j=bins-1;j>0;j--) {
                b.add(row[j]);const float cost=prefix[j-1]+b.cost();
                if (b.n && b.n<end-start && cost<best) {
                    best=cost;axis=d;mid=box.lo[d]+j*width/bins;
                }
            }
        }
    }
    void build(unsigned start,unsigned end,unsigned offset,int depth=0) {
        Node box={{1e30f,1e30f,1e30f},0,{-1e30f,-1e30f,-1e30f}};
        float length=-1; int axis=0;
        for (int d=0;d<3;d++) {
            for (unsigned j=start;j<end;j++) {
                auto &t=tris[order[j]];
                box.lo[d]=std::min(box.lo[d],t.a[d]+std::min(0.f,std::min(t.u[d],t.v[d])));
                box.hi[d]=std::max(box.hi[d],t.a[d]+std::max(0.f,std::max(t.u[d],t.v[d])));
            }
            if (box.hi[d]-box.lo[d]>length) {length=box.hi[d]-box.lo[d];axis=d;}
            box.lo[d]-=.01f; box.hi[d]+=.01f;
        }
        unsigned index=nodes.size();
        if (end-start<=4) {
            box.count=end-start;
            for (unsigned i=start;i<end;i++) box.ids[i-start]=offset+order[i];
            box.end=index+1; nodes.push_back(box);return;
        }
        nodes.push_back(box);
        float mid=.5f*(box.lo[axis]+box.hi[axis]);
        if (depth<24) chooseSplit(start,end,box,axis,mid);
        auto first=order.begin()+start,last=order.begin()+end;
        auto split=std::partition(first,last,[&](unsigned i){return center(i,axis)<mid;});
        if (split==first || split==last || depth>=24) {
            split=first+(end-start)/2;
            std::nth_element(first,split,last,[&](unsigned a,unsigned b){return center(a,axis)<center(b,axis);});
        }
        unsigned k=split-order.begin();
        build(start,k,offset,depth+1); build(k,end,offset,depth+1);
        nodes[index].end=nodes.size();
    }
    // Dynamic meshes are rebuilt every frame, including actors outside
    // the camera. Sort centroids with three linear radix passes, then
    // reduce exact leaf bounds up a radix tree. The Morton codes only
    // determine order, never visibility, geometry or temporal identity.
    struct Key {unsigned code,id;};
    std::vector<Key> codes,temp;
    static unsigned spread(unsigned v) {
        v=(v|(v<<16))&0x030000ff;
        v=(v|(v<<8))&0x0300f00f;
        v=(v|(v<<4))&0x030c30c3;
        return (v|(v<<2))&0x09249249;
    }
    void reduce(unsigned first,unsigned last,unsigned offset) {
        unsigned index=nodes.size();nodes.emplace_back();
        Node box={{1e30f,1e30f,1e30f},0,{-1e30f,-1e30f,-1e30f}};
        if (last-first<=4) {
            for (unsigned j=first;j<last;j++) {
                unsigned i=codes[j].id;box.ids[box.count++]=offset+i;
                const auto &t=tris[i];
                for (int d=0;d<3;d++) {
                    box.lo[d]=std::min(box.lo[d],t.a[d]+std::min({0.f,t.u[d],t.v[d]})-.01f);
                    box.hi[d]=std::max(box.hi[d],t.a[d]+std::max({0.f,t.u[d],t.v[d]})+.01f);
                }
            }
        } else {
            unsigned diff=codes[first].code^codes[last-1].code,split=(first+last)/2;
            if (diff) {
                unsigned bit=1u<<(31-__builtin_clz(diff));
                auto cut=std::partition_point(codes.begin()+first,codes.begin()+last,
                    [bit](Key a){return !(a.code&bit);});
                split=unsigned(cut-codes.begin());
            }
            reduce(first,split,offset);unsigned right=nodes.size();reduce(split,last,offset);
            for (int d=0;d<3;d++) {
                box.lo[d]=std::min(nodes[index+1].lo[d],nodes[right].lo[d]);
                box.hi[d]=std::max(nodes[index+1].hi[d],nodes[right].hi[d]);
            }
        }
        box.end=nodes.size();nodes[index]=box;
    }
    void posed(unsigned offset) {
        const unsigned n=tris.size();codes.resize(n);temp.resize(n);
        float lo[3],scale[3];
        for (int d=0;d<3;d++) {
            float low=1e30f,high=-1e30f;
            for (unsigned i=0;i<n;i++) {
                float c=center(i,d);low=std::min(low,c);high=std::max(high,c);
            }
            lo[d]=low;scale[d]=1023.f/std::max(.01f,high-low);
        }
        for (unsigned i=0;i<n;i++) {
            unsigned code=0;
            for (int d=0;d<3;d++) code|=spread(unsigned((center(i,d)-lo[d])*scale[d]))<<d;
            codes[i]={code,i};
        }
        for (int shift=0;shift<30;shift+=10) {
            unsigned counts[1024]={};
            for (Key a:codes) counts[(a.code>>shift)&1023]++;
            unsigned sum=0;
            for (unsigned &c:counts) {unsigned size=c;c=sum;sum+=size;}
            for (Key a:codes) temp[counts[(a.code>>shift)&1023]++]=a;
            temp.swap(codes);
        }
        reduce(0,n,offset);
    }
    void finish(unsigned offset) {
        if (tris.empty()) return;
        order.resize(tris.size());std::iota(order.begin(),order.end(),0u);
        if (offset) posed(offset);else build(0,tris.size(),0);
        // Static BSP surfaces arrive in spatial order, not material order.
        // Posed geometry is already batched by the live tessellator.
        if (!offset) std::sort(order.begin(),order.end(),[&](unsigned i,unsigned j){
            const auto &a=tris[i], &b=tris[j];
            return a.image!=b.image?a.image<b.image:a.layers!=b.layers?a.layers<b.layers:i<j;
        });
        for (unsigned i:order) {
            const auto &t=tris[i];
            if (t.flags&1024) continue; // offscreen shadow/reflection geometry only
            if (batches.empty() || batches.back().image!=t.image || batches.back().layers!=t.layers)
                batches.push_back({t.image,t.layers,(unsigned)indices.size(),0,{1e30f,1e30f,1e30f},{-1e30f,-1e30f,-1e30f}});
            auto &b=batches.back();b.count+=3;
            for (int d=0;d<3;d++) {
                b.lo[d]=std::min(b.lo[d],t.a[d]+std::min({0.f,t.u[d],t.v[d]}));
                b.hi[d]=std::max(b.hi[d],t.a[d]+std::max({0.f,t.u[d],t.v[d]}));
                indices.push_back(3*(offset+i)+d);
            }
        }
    }
};
alicegeo::Refiner geometry;
alicefx::Tree fixtures;
alicefx::Events events;
std::vector<AliceVertex> vertices,prior;
std::vector<Sample> samples;
std::vector<AliceLayers> layers;
std::vector<AliceLight> lights,lastLights;
std::vector<AliceMedium> volumes;
struct Pane {float p[3];unsigned image;float uv[2];};
std::vector<Pane> panes;
std::vector<float3> sparks;
std::unordered_map<unsigned,alicefx::LanternGlass> glass;
std::unordered_map<uint64_t,unsigned> pose,previous;
unsigned roles[MaxImages+1],aliases[MaxImages+1];
bool registered[MaxImages+1];
unsigned nAlias,nLayers,nStatic,nLights,nAreas,nNodes,root;
Mesh mesh;
alicept::Pacing clockBudget;
void append(const AliceVertex v[3],unsigned entity,unsigned child) {
    auto normal=cross(position(v[1].p)-position(v->p),position(v[2].p)-position(v->p));
    if (dot(normal,normal)<=1e-10f) return;
    unsigned start=vertices.size();vertices.insert(vertices.end(),v,v+3);
    auto &a=vertices[start];
    a.fixture=a.emission?entity:a.diffuse<=MaxImages?roles[a.diffuse]:0;
    a.relief=!entity && alicescene::reliefBase(a,layers.data(),layers.size())?(v->relief?2:1):0;
    if (!entity) return;
    const uint64_t key=uint64_t(entity)<<32|child;
    auto entry=pose.emplace(key,start);
    if (!entry.second) {
        unsigned &other=entry.first->second;
        if (other!=Limit) for (unsigned i=0;i<3;i++) vertices[other+i].previousID=0;
        other=Limit;return;
    }
    auto it=previous.find(key);
    if (it==previous.end() || it->second==Limit) return;
    auto p=prior.data()+it->second;
    auto last=cross(position(p[1].p)-position(p->p),position(p[2].p)-position(p->p));
    if (dot(last,normal)<.8f*length(last)*length(normal)) return;
    for (int i=0;i<3;i++) if (p[i].diffuse!=v[i].diffuse || p[i].flags!=v[i].flags ||
        distance(position(p[i].p),position(v[i].p))>=96 || fabsf(p[i].uv[0]-v[i].uv[0])>.001f ||
        fabsf(p[i].uv[1]-v[i].uv[1])>.001f) return;
    for (int i=0;i<3;i++) {
        auto &cur=vertices[start+i];memcpy(cur.previous,p[i].p,12);
        cur.previousID=nStatic+it->second/3+1;
    }
}
void pack(unsigned offset) {
    mesh.clear();
    for (unsigned j=0;j<vertices.size();j+=3) {
        auto v=vertices.data()+j;
        Tri t={}; t.image=v->diffuse;t.layers=v->layers;t.flags=v->flags;
        t.emission=v->emission; t.fixture=v->fixture;t.relief=v->relief; t.ordinal=offset+j/3;
        float mid[3];
        for (int i=0;i<3;i++) {
            t.a[i]=v->p[i];t.u[i]=v[1].p[i]-t.a[i];t.v[i]=v[2].p[i]-t.a[i];
            mid[i]=(v->p[i]+v[1].p[i]+v[2].p[i])/3;
            Attr a={};memcpy(a.n,v[i].normal,12);memcpy(a.prev,v[i].previous,12);
            a.prior=v[i].previousID;
            if (offset && t.layers) for (int k=0;k<2;k++) {
                float x=v[i].scroll[k];a.wave|=unsigned((x-floorf(x))*65535.f+.5f)<<(16*k);
            }
            mesh.attributes.push_back(a);
        }
        for (int d=0;d<2;d++) {
            t.st[d]=v->uv[d];t.uv[d]=v[1].uv[d]-t.st[d];t.uv[2+d]=v[2].uv[d]-t.st[d];
            if (!t.layers) t.scroll[d]=v->scroll[d];
        }
        if (offset) {
            t.lights[0]=WebLightCell(mid);
            memcpy(t.lights+1,mid,sizeof mid);
        } else {
            unsigned ids[8];AliceLightList(mid,ids);
            for (unsigned i=0;i<4;i++) t.lights[i]=(ids[2*i]&65535)|(ids[2*i+1]<<16);
            Sample s={};s.image=v->lightmap;
            for (int k=0;k<2;k++) s.uv[k]=(v->lightUV[k]+v[1].lightUV[k]+v[2].lightUV[k])/3;
            samples.push_back(s);
        }
        mesh.tris.push_back(t);
    }
    mesh.finish(offset);
}
void upload(bool fixed) {
    EM_ASM({Module.gpu.mesh(HEAPU8,$0,$1,$2,$3,$4,$5,$6,$7,$8,$9);},fixed,
        mesh.tris.data(),mesh.tris.size(),mesh.nodes.data(),mesh.nodes.size(),mesh.attributes.data(),
        mesh.batches.data(),mesh.batches.size(),mesh.indices.data(),mesh.indices.size());
}
// Posed glass, not a light's hue, qualifies for the lantern aperture and
// ornaments. A moving source can drive mist, but never acquires fireflies.
std::vector<Accent> accents(const AliceView &view) {
    std::unordered_map<unsigned,float4> casings;
    for (auto &item:glass) {
        float4 sphere;
        unsigned i=item.second.match(lights.data(),nLights,sphere);
        if (i<nLights) {casings[i]=sphere;lights[i].direction[0]=sphere.w;}
    }
    struct Candidate {float score;Accent a;};
    std::vector<Candidate> options;
    for (unsigned i=0;i<lights.size();i++) {
        auto &l=lights[i];bool moving=i>=nLights;
        float peak=simd_reduce_max(position(l.color));
        if (l.intensity<=0 || l.radius || peak<.035f || (moving && l.direction[2])) continue;
        float3 p=position(l.position);float casing=0;bool attached=false;unsigned key=i+1;
        if (moving) {
            float best=32;
            for (auto &e:events.previous) {
                float d=distance(e.second.xyz,position(l.position));
                if (d>=best) continue;
                best=d;attached=true;p=e.second.xyz;key=e.first;
            }
        } else if (casings.count(i)) {p=casings[i].xyz;casing=casings[i].w;}
        float radius=attached?90.f:std::clamp(14.f*sqrtf(l.intensity),48.f,172.f);
        if (moving) radius=std::min(radius,l.intensity*.70f);
        float dist=distance(position(view.eye),p);if (dist>1100+radius) continue;
        auto axis=[&](int k) {auto a=view.view+k;return a[0]*p.x+a[4]*p.y+a[8]*p.z+a[12];};
        float extra=std::max(fabsf(axis(0)*view.projection[0]),fabsf(axis(1)*view.projection[5]))+axis(2);
        float fade=std::clamp(1-extra/(1.6f*radius),0.f,1.f)*std::min(1.f,(1100+radius-dist)/480.f);
        float power=attached?1.25f:std::clamp(peak*sqrtf(l.intensity)*.14f,.22f,1.3f);
        if (moving && !attached) power=std::min(1.3f,peak*(l.direction[1]?1.6f:.65f));
        float score=(attached?4:1)*fade*power/(dist+160);if (score<=0) continue;
        float phase=float((key*2654435761u)>>16)*.000095874f;
        Accent a={{p.x,p.y,p.z,radius},{phase,power*fade,moving?-1.f:0.f,float(attached)},
                  {l.color[0],l.color[1],l.color[2],casing},{}};
        float best=casing;
        for (float3 x:sparks) if (distance(x,p)<best) {best=distance(x,p);a.pixie={x.x,x.y,x.z,1};}
        options.push_back({score,a});
    }
    std::sort(options.begin(),options.end(),[](auto &a,auto &b){return a.score>b.score;});
    float scores[10],cut=0;std::vector<Accent> picks;
    for (const auto &c:options) {
        if (std::any_of(picks.begin(),picks.end(),[&](auto &a){return distance(a.sphere.xyz,c.a.sphere.xyz)<39;})) continue;
        if (picks.size()==10) {cut=c.score;break;}
        scores[picks.size()]=c.score;picks.push_back(c.a);
    }
    for (unsigned i=0;i<picks.size();i++) picks[i].params.y*=std::min(1.f,(scores[i]-cut)/(.36f*scores[i]));
    return picks;
}
}

// Browser completions arrive asynchronously. Only use timings from the
// current grid. No query/timestamp feature or persistent device ID needed.
extern "C" EMSCRIPTEN_KEEPALIVE int WebPace(int level,float ms) {
    if (level && level==clockBudget.level) clockBudget.observe(ms,16.f);
    return clockBudget.level;
}
void AliceMetalReset() {
    clockBudget={};clockBudget.level=alicept::Pacing::high;
    nAlias=nLayers=nStatic=nLights=nAreas=nNodes=root=0;
    std::fill_n(registered,MaxImages+1,false);
    std::fill_n(roles,MaxImages+1,0);std::fill_n(aliases,MaxImages+1,0);
    geometry={};fixtures={};events={};mesh={};vertices.clear();prior.clear();
    panes.clear();samples.clear();pose.clear();previous.clear();layers.clear();lights.clear();lastLights.clear();volumes.clear();glass.clear();sparks.clear();
    EM_ASM({Module.gpu.resetWorld();});
}
int AliceMetalBegin(int,int tier,int,int,int,int) { geometry.tier=tier;return 1; }
unsigned AliceMetalImage(unsigned texture,unsigned w,unsigned h,unsigned,const char *name) {
    if (!w || !h || texture<1024 || texture>=1024+MaxImages) return 0;
    unsigned i=texture-1023;
    if (!registered[i]) {
        registered[i]=true;roles[i]=alicescene::role(name);
        EM_ASM({Module.gpu.material($0,UTF8ToString($1));},texture,name);
    }
    return i;
}
unsigned AliceMetalAlias(unsigned image) {
    if (nAlias==MaxImages) return image;
    aliases[++nAlias]=image;return MaxImages+nAlias;
}
void AliceMetalAnimate(unsigned alias,unsigned frame) { if (alias>MaxImages) aliases[alias-MaxImages]=frame; }
unsigned AliceMetalLayers(const AliceLayers *l) {layers.push_back(*l);return layers.size();}
void AliceMetalUpdateLayer(unsigned id,const AliceLayers *l) {layers.at(id-1)=*l;}
void AliceMetalFog(const AliceMedium *m) {volumes.push_back(*m);}
void AliceMetalLight(const AliceLight *l) {lights.push_back(*l);}
void AliceMetalPane(const AliceVertex v[3],unsigned entity) {
    glass[entity].include(v);
    for (int j=0;j<3;j++) {
        Pane p={};memcpy(p.p,v[j].p,12);p.image=v[j].diffuse;memcpy(p.uv,v[j].uv,8);
        panes.push_back(p);
    }
}
void AliceMetalPixie(const float *p) {sparks.push_back(position(p));}
void AliceMetalSkyStart() {} // Portal sky is rasterized before the main view.
void AliceMetalCamera(const float *eye,float focal) {geometry.eye=position(eye);geometry.focal=focal;}
AliceVertex *AliceMetalVertices(unsigned count) {geometry.vertices.resize(count);return geometry.vertices.data();}
void AliceMetalTriangle(const AliceVertex v[3],unsigned entity,unsigned child) {append(v,entity,child);}
void AliceMetalSurface(const unsigned *idx,unsigned count,unsigned entity,const float *plane,const char *) {
    geometry.submit(idx,count,entity,plane,nullptr,append);
}
int AliceMetalBuild(const AliceEnvironment *env,const char *map,const char *) {
    if (vertices.empty()) return 0;
    root=fixtures.add(vertices,0);nNodes=fixtures.nodes.size();nAreas=fixtures.areas.size();
    pack(0);upload(true);
    nStatic=mesh.tris.size();nLayers=layers.size();nLights=lights.size();
    std::vector<unsigned> cells(WebLightCells(nullptr));WebLightCells(cells.data());
    EM_ASM({Module.gpu.world(HEAPU8,$0,$1,$2,$3,$4,$5,$6,UTF8ToString($7),$8);},env,samples.data(),
           cells.data(),nLights,volumes.data(),volumes.size(),root,map,cells.size());
    geometry.stats={};mesh={};vertices={};samples={};
    return 1;
}
int AliceMetalDraw(const AliceView *v) {
    WebFlush();
    auto dynamicRoot=fixtures.add(vertices,nStatic);
    events.update(fixtures,nNodes);
    auto picks=accents(*v);
    EM_ASM({Module.gpu.panes(HEAPU8,$0,$1);},panes.data(),panes.size());
    panes.clear();
    pack(nStatic);upload(false);
    // Keep the previous dynamic lights and emitter change volumes in the
    // same binding. This fits WebGPU's base limit of eight storage buffers.
    unsigned current=lights.size(),old=lastLights.size();
    lights.insert(lights.end(),lastLights.begin(),lastLights.end());
    lastLights.assign(lights.begin()+nLights,lights.begin()+current);
    for (const auto &event:events.bounds) {
        auto b=event.sphere;
        lights.push_back({{b.x,b.y,b.z},b.w,{event.strength}});
    }
    EM_ASM({Module.gpu.sources(HEAPU8,$0,$1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14);},
           lights.data(),current,layers.data(),layers.size(),fixtures.nodes.data(),fixtures.nodes.size(),
           fixtures.areas.data(),fixtures.areas.size(),dynamicRoot,picks.data(),picks.size(),aliases,nAlias,old,events.bounds.size());
    EM_ASM({Module.gpu.resolve(HEAPU8,$0,$1,$2,$3,$4,$5,$6,$7,$8);},v->view,v->projection,v->eye,v->time,
           v->fog,v->portal[3],v->cloudLayers,v->cloudHeight,v->history);
    for (unsigned i=0;i<nLights;i++) if (!lights[i].radius) lights[i].direction[0]=0;
    lights.resize(nLights);layers.resize(nLayers);fixtures.areas.resize(nAreas);fixtures.nodes.resize(nNodes);
    geometry.stats={};glass.clear();sparks.clear();
    vertices.swap(prior);vertices.clear();pose.swap(previous);pose.clear();
    return 1;
}
