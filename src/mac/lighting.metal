#include <metal_stdlib>
#include <metal_raytracing>
using namespace metal;
using namespace raytracing;

constant uint UNLIT_STACK=0x80000000u; // ALICE_UNLIT_STACK in metal.h
constant uint LAMP=0xffffffffu, SPORE_CAP=0xfffffffau; // fixture roles in metal.mm
struct Vertex {
    packed_float3 p;
    packed_float2 uv, lightUV;
    uint diffuse, lightmap;
    packed_float3 previous;
    uint emission, flags, previousID;
    packed_float3 normal;
    packed_float2 scroll;
    uint layers, relief, fixture;
};
struct Frame {
    float4x4 vp, previous;
    float4 eye, effects;
    uint4 info, viewport, counts, options;
    float4 sun, direction, ambient, gain, floor, cell;
    float4x4 inverse;
    uint4 path; // max scattering events, reuse, denoise, emitter count
    float4 jitter, fog, portal, skyX, skyY, skyZ, clouds;
    uint4 sequence; // first sample, previous spp, camera flags, medium count
    uint4 recon; // reconstruction, auto samples, light event (1 cut, 2 motion, 3 recent), prior dynamic count
    float4 lastEye;
    uint4 style; // lighting, material tier, region, bloom enabled
    uint4 lighting; // static/dynamic light tree roots, changed fixture count, scattering lights
    float localColor; // 0: classic Looking Glass, 1: neutral base and local accents
    float portrait;   // response of the designated face and hair sheets
};
struct Light { float4 position, color, direction; };
struct Raster {
    float4 clip [[position]];
    float3 world;
    float2 uv, lightUV;
    uint4 ids [[flat]];
    float3 previous;
    uint previousID [[flat]];
};
struct GBuffer {
    float4 world [[color(0)]];
    float4 albedo [[color(1)]];
    float4 baked [[color(2)]];
    float4 motion [[color(3)]];
};
vertex Raster worldVS(uint id [[vertex_id]],device const Vertex *v [[buffer(0)]],constant Frame &f [[buffer(1)]]) {
    Vertex a=v[id];
    float4 clip=((a.flags&1024) || (f.info.w<9 && (a.flags&16384))) ? float4(3,3,3,1) : f.vp*float4(float3(a.p),1);
    // Convert GL clip depth. Flip Y to match the native raster viewport.
    clip.y=-clip.y; clip.z=0.5f*(clip.z+clip.w);
    return {clip,a.p,float2(a.uv)+((a.layers) ? float2(0) : f.eye.w*float2(a.scroll)),a.lightUV,uint4(id/3+1,a.diffuse,a.lightmap,a.flags),a.previous,(a.flags&512) ? a.previousID : id/3+1};
}
float4 texel(device const uchar4 *pixels, uint4 img, int2 p, bool repeat) {
    int2 dim=int2(img.yz);
    p=repeat ? (p+dim)%dim : clamp(p,int2(0),dim-1);
    return float4(pixels[img.x+uint(p.y*dim.x+p.x)])/255.0f;
}
float4 textureRGBA(device const uchar4 *pixels,uint4 img,float2 uv,bool repeat) {
    float2 p=(repeat ? fract(uv) : saturate(uv))*float2(img.yz)-0.5f;
    int2 i=int2(floor(p)); float2 t=fract(p);
    return mix(mix(texel(pixels,img,i,repeat),texel(pixels,img,i+int2(1,0),repeat),t.x),
               mix(texel(pixels,img,i+int2(0,1),repeat),texel(pixels,img,i+1,repeat),t.x),t.y);
}
float3 textureRGB(device const uchar4 *pixels,uint4 img,float2 uv,bool repeat) {
    return textureRGBA(pixels,img,uv,repeat).rgb;
}
bool hole(float alpha,uint flags) {
    if (!(flags&255)) return false;
    float cutoff=(flags&255)==1 ? 0.00001f : float(flags&255)/256.0f;
    return (alpha<cutoff) != bool(flags&256);
}
fragment GBuffer worldPS(Raster a [[stage_in]], device const uint4 *images [[buffer(0)]],
                         device const uchar4 *pixels [[buffer(1)]],constant Frame &f [[buffer(2)]]) {
    if (a.ids.w&16384) return {float4(0),float4(0),float4(0),float4(0)};
    uint4 mat=images[a.ids.y];
    float4 albedo=textureRGBA(pixels,mat,a.uv,true);
    if (hole(albedo.a,a.ids.w)) discard_fragment();
    float3 lm=f.info.w>=9 ? float3(fract(a.uv),0) : textureRGB(pixels,images[a.ids.z],a.lightUV,false);
    // Baked alpha carries receiver type, including objects lit by the native
    // per-vertex path which have no lightmap to subtract from the primary.
    float kind=(a.ids.w&2048) ? 0.25f : (a.ids.w&4096) ? 0.5f : a.ids.z ? 1.0f : 0.75f;
    return {float4(a.world,float(a.ids.x)),float4(albedo.rgb,float((a.ids.w>>16)&255)/255),
            float4(lm,kind),float4(a.previous,float(a.previousID))};
}
float3 surfaceNormal(device const Vertex *v,uint id,float3 towardEye) {
    v+=3*id;
    float3 e1=float3(v[1].p)-float3(v[0].p), e2=float3(v[2].p)-float3(v[0].p);
    float3 n=normalize(cross(e1,e2));
    return dot(n,towardEye)<0 ? -n : n;
}
uint hash32(uint x) {
    x^=x>>16; x*=0x7feb352du; x^=x>>15; x*=0x846ca68bu; return x^(x>>16);
}
float3 cosineRay(float3 n,uint seed) {
    float u=float(hash32(seed)>>8)/16777216.0f;
    float theta=float(hash32(seed+123u)>>8)*(6.2831853f/16777216.0f);
    float3 t=normalize(cross(n,abs(n.z)<0.95f ? float3(0,0,1) : float3(1,0,0)));
    return sqrt(u)*(cos(theta)*t+sin(theta)*cross(n,t))+sqrt(1-u)*n;
}
// Independently scrambled low-discrepancy sequence per pixel. Successive
// frames and additional samples fill different parts of the hemisphere.
float3 diffuseDirection(float3 n,uint pixel,uint index) {
    float2 shift=float2(hash32(pixel)>>8,hash32(pixel+937u)>>8)/16777216.0f;
    float2 xi=fract(shift+float(index%8192u)*float2(0.754877666f,0.569840296f));
    float3 t=normalize(cross(n,abs(n.z)<0.95f ? float3(0,0,1) : float3(1,0,0)));
    float theta=6.2831853f*xi.y;
    return sqrt(xi.x)*(cos(theta)*t+sin(theta)*cross(n,t))+sqrt(1-xi.x)*n;
}
struct Hit { uint id; float distance; float3 w, transmission; };
struct List { uint ids[8]; };
struct Sample { float4 direct, baked; };
struct LayerSet { uint4 image,blend; float4 transform[4],weight,offset[4],tint[4]; float2 range[4]; };
static_assert(sizeof(LayerSet)==272,"material layer ABI");
struct Medium { float4 lo,hi,fog; };
struct Fixture { float4 sphere,colorPower; uint4 links; };
struct Change { float4 sphere; float strength; };
struct Geometry {
    device const Vertex *vertices;
    device const uint4 *images;
    device const uchar4 *pixels;
    device const Light *lights;
    device const List *lists;
    device atomic_uint *stats;
    device const LayerSet *layers;
    device const Medium *volumes;
    device const uchar4 *relief;
    device const Fixture *tree;
    device const Change *changes;
};
void record(Geometry g,uint index) {
    if (g.stats) atomic_fetch_add_explicit(g.stats+index,1u,memory_order_relaxed);
}
float2 hitUV(device const Vertex *v,float3 w,float time=0) {
    float2 scroll=(v->layers) ? float2(0) : time*float2(v->scroll);
    return scroll+w.x*float2(v[0].uv)+w.y*float2(v[1].uv)+w.z*float2(v[2].uv);
}
float3 emission(uint rgb) { return float3(rgb&255,(rgb>>8)&255,(rgb>>16)&255)/255.0f; }
// Only the matching material in the source's immediate vicinity may pass
// a shadow ray. An empty aperture is the normal, opaque case.
struct Aperture { float radius,transmission; uint fixture; };
// Continue through punched-out texels, with a bound on pathological stacks.
Hit closest(instance_acceleration_structure scene,constant Frame &f,Geometry g,
            float3 p,float3 direction,float limit,bool sheets=false,bool sky=false,Aperture aperture={}) {
    intersector<triangle_data,instancing> query;
    query.assume_geometry_type(geometry_type::triangle);
    float start=0.035f, lastSheet=-1;
    float3 transmission=1;
    for (uint i=0;i<8 && start<limit;i++) {
        auto h=query.intersect(ray(p,direction,start,limit),scene,0xff);
        if (h.type==intersection_type::none) break;
        uint id=h.primitive_id+(h.instance_id ? f.counts.x : 0);
        device const Vertex *v=g.vertices+id*3;
        // Charge the loss once even when both faces of the same fixture
        // are hit. Keep walking so a board or actor can still block it.
        if (aperture.radius>0 && limit-h.distance<=aperture.radius && v->fixture==aperture.fixture) {
            transmission*=aperture.transmission; aperture.transmission=1;
            start=h.distance+.02f; continue;
        }
        if ((v->flags&8192) && !sky) { start=h.distance+.02f; continue; }
        if (v->flags&16384) {
            if (f.info.w>=9 && !sky) break;
            start=h.distance+.02f; continue;
        }
        float2 b=h.triangle_barycentric_coord;
        float3 w=float3(1-b.x-b.y,b.x,b.y);
        if (!(v->flags&(255|2048|4096))) {
            if ((v->flags&1024) && !sky) record(g,0);
            if (v->emission) record(g,3);
            return {id,h.distance,w,transmission};
        }
        float4 tex=textureRGBA(g.pixels,g.images[v->diffuse],hitUV(v,w,f.eye.w),true);
        if (!hole(tex.a,v->flags)) {
            if (sheets || !(v->flags&(2048|4096))) {
                if ((v->flags&1024) && !sky) record(g,0);
                if (v->emission) record(g,3);
                return {id,h.distance,w,transmission};
            }
            // Single-sheet transmission: skip duplicate, near-coplanar back faces.
            if (h.distance-lastSheet>0.25f) {
                transmission*=(v->flags&2048) ? float3(0.76f,0.86f,0.9f) :
                    mix(float3(0.96f),0.72f+0.18f*tex.rgb,tex.a);
                lastSheet=h.distance; record(g,2);
            }
        } else record(g,1);
        start=h.distance+0.02f;
    }
    return {0xffffffffu,limit,float3(0),transmission};
}
// Signed sphere lights and projected spot disks follow tr_sphere_shade.cpp.
float3 direct(instance_acceleration_structure scene,constant Frame &f,Geometry g,uint id,
              float3 p,float3 n,uint seed,thread float &visibility) {
    float3 sum=0;
    float total=0, clear=0;
    float3 jitter=seed ? cosineRay(n,seed) : float3(0);
    for (uint i=0;i<8+f.counts.z;i++) {
        bool moving=i>=8;
        uint index=moving ? f.counts.y+i-8 : g.lists[id].ids[i];
        if (index==0xffffffffu) continue;
        Light l=g.lights[index];
        float3 delta=l.position.xyz-p;
        float radius=l.direction.w, cone=1;
        if (radius!=0) {
            float z=-dot(delta,l.direction.xyz);
            if (z<=0) continue;
            float3 offset=-delta-z*l.direction.xyz;
            float lateral=length(offset);
            if (radius<0) {
                delta+=offset*min(1.0f,-radius/max(lateral,0.001f));
                lateral=max(0.0f,lateral+radius); radius=1.25f;
            }
            cone=1-smoothstep(z*radius*0.8f,z*radius,lateral);
        }
        float d2=max(dot(delta,delta),1.0f), d=sqrt(d2);
        float falloff=abs(l.position.w)*30000.0f/d2;
        if (falloff<1.0f) continue;
        if (l.color.w>0) falloff=min(falloff,l.color.w);
        float weight=saturate(dot(n,delta/d))*cone*min(falloff/255.0f,4.0f);
        if (weight<0.003f) continue;
        total+=weight;
        float3 soft=delta+jitter*min(2.5f,d*0.02f);
        Hit shadow=closest(scene,f,g,p,normalize(soft),length(soft)-0.1f);
        if (shadow.id==0xffffffffu) {
            clear+=weight*shadow.transmission.g;
            sum+=weight*l.color.xyz*sign(l.position.w)*shadow.transmission;
        }
    }
    float sun=max(dot(n,f.direction.xyz),0.0f);
    if (sun>0 && any(f.sun.xyz>0)) {
        total+=sun;
        Hit shadow=closest(scene,f,g,p,normalize(f.direction.xyz+0.003f*jitter),16384);
        if (shadow.id==0xffffffffu) {
            clear+=sun*shadow.transmission.g; sum+=sun*f.sun.xyz*shadow.transmission;
        }
    }
    visibility=total>0 ? clear/total : 1;
    return saturate(sum)*saturate(sum);
}
// Once per map: pair visible source energy with actual baked samples. Use the
// brighter side because winding is not uniform across BSP faces and patches.
kernel void measure(uint id [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    device const Vertex *v [[buffer(1)]],instance_acceleration_structure scene [[buffer(2)]],
    device const uint4 *images [[buffer(3)]],device const uchar4 *pixels [[buffer(4)]],
    device const Light *lights [[buffer(5)]],device const List *lists [[buffer(6)]],device Sample *out [[buffer(7)]]) {
    Geometry g={v,images,pixels,lights,lists,nullptr};
    device const Vertex *a=v+3*id;
    out[id]={float4(0),float4(0)};
    if (!a->lightmap || a->emission || (a->flags&(2048|4096))) return;
    float3 p=(float3(a[0].p)+float3(a[1].p)+float3(a[2].p))/3;
    float2 uv=(float2(a[0].lightUV)+float2(a[1].lightUV)+float2(a[2].lightUV))/3;
    float3 n=surfaceNormal(v,id,float3(0,0,1));
    float visibility;
    float3 pos=direct(scene,f,g,id,p+n*0.15f,n,0,visibility);
    float3 neg=direct(scene,f,g,id,p-n*0.15f,-n,0,visibility);
    float3 lm=textureRGB(pixels,images[a->lightmap],uv,false);
    out[id]={float4(max(pos,neg),1),float4(lm*lm,1)};
}
float3 ambientAt(texture3d<float> probes,constant Frame &f,float3 p) {
    constexpr sampler linearFilter(coord::normalized,filter::linear,address::clamp_to_edge);
    float3 dims=float3(probes.get_width(),probes.get_height(),probes.get_depth());
    return probes.sample(linearFilter,((p-f.cell.xyz)*f.cell.w+0.5f)/dims,level(0)).rgb;
}
// A real diffuse bounce: trace to another surface, evaluate its material,
// emission and shadowed direct illumination. No hit lightmap lookup here.
float3 incoming(instance_acceleration_structure scene,constant Frame &f,Geometry g,texture3d<float> probes,
                float3 p,float3 direction,uint seed,thread float &distance) {
    Hit h=closest(scene,f,g,p,direction,8192);
    distance=h.distance;
    if (h.id==0xffffffffu) return h.transmission*(f.ambient.rgb*f.ambient.rgb+f.sun.rgb*0.06f*max(0.0f,direction.z));
    device const Vertex *v=g.vertices+3*h.id;
    float3 n=surfaceNormal(g.vertices,h.id,-direction);
    float3 base=textureRGB(g.pixels,g.images[v->diffuse],hitUV(v,h.w,f.eye.w),true);
    float visibility;
    float3 d=direct(scene,f,g,h.id,p+direction*h.distance+n*0.15f,n,seed,visibility);
    float3 indirect=ambientAt(probes,f,p+direction*h.distance);
    return h.transmission*base*base*min(2.0f,indirect+f.gain.rgb*d+emission(v->emission));
}

kernel void traceLighting(uint2 gid [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    device const Vertex *v [[buffer(1)]],instance_acceleration_structure scene [[buffer(2)]],
    device const uint4 *images [[buffer(3)]],device const uchar4 *pixels [[buffer(4)]],
    device const Light *lights [[buffer(5)]],device const List *lists [[buffer(6)]],
    texture2d<float,access::read> world [[texture(0)]],texture2d<float,access::write> history [[texture(1)]],
    texture2d<float,access::read> base [[texture(2)]],texture2d<float,access::read> baked [[texture(3)]],
    texture2d<float,access::read> lastWorld [[texture(4)]],texture2d<float,access::read> lastLight [[texture(5)]],
    texture2d<float,access::read> motion [[texture(6)]],
    texture2d<float,access::read> lastMoments [[texture(7)]],texture2d<float,access::write> moments [[texture(8)]],
    texture3d<float> probes [[texture(9)]],device atomic_uint *counters [[buffer(8)]]) {
    float4 pos=world.read(gid);
    if (pos.w==0) { history.write(float4(0),gid); moments.write(float4(0),gid); return; }
    Geometry g={v,images,pixels,lights,lists,f.options.y ? counters : nullptr};
    uint id=uint(pos.w)-1, mode=f.info.w;
    uint seed=gid.x+gid.y*f.info.x+f.info.z*0x9e3779b9u+1;
    float3 view=normalize(f.eye.xyz-pos.xyz);
    float3 n=surfaceNormal(v,id,view), p=pos.xyz+n*0.15f;
    float4 diffuse=base.read(gid);
    float4 receiver=baked.read(gid);
    bool thin=receiver.a<0.6f;
    float3 lm=receiver.rgb;
    float3 albedo=diffuse.rgb*diffuse.rgb;
    float3 reference=albedo*lm*lm;
    float3 irradiance=0, reflection=0, sun=0;
    float ao=1, visibility=1;
    float4 effects=saturate(f.effects);
    if ((mode==1 && !thin && (effects.x>0 || effects.w>0)) || mode==3 || mode==6) {
        // One sample for play; allow higher-quality reference captures. AO
        // uses the same visibility sample even when GI contribution is zero.
        ao=0;
        for (uint j=0;j<f.counts.w;j++) {
            float d;
            uint sampleSeed=seed+0x85ebca6bu*j;
            float3 rayDir=diffuseDirection(n,gid.x+gid.y*f.info.x,f.info.z*f.counts.w+j);
            if (mode==6 || (mode==1 && effects.x==0)) d=closest(scene,f,g,p,rayDir,100).distance;
            else irradiance+=incoming(scene,f,g,probes,p,rayDir,sampleSeed+7,d);
            ao+=smoothstep(0.5f,100.0f,d);
        }
        ao/=float(f.counts.w); irradiance/=float(f.counts.w);
    }
    if ((mode==1 && !thin && effects.y>0) || mode==4 || mode==7 || mode==8)
        sun=f.gain.rgb*direct(scene,f,g,id,p,n,seed,visibility);
    if (mode==5 || (mode==1 && diffuse.a>0 && effects.z>0)) {
        float d;
        float3 specNormal=n;
        if (receiver.a<0.4f && mode==1) {
            float2 waves=sin(pos.xy*float2(0.062f,0.091f)+f.eye.w*float2(1.7f,-1.3f));
            specNormal=normalize(n+float3(waves*0.025f,0));
        }
        float3 reflected=reflect(-view,specNormal);
        if (dot(reflected,n)<=0) reflected=reflect(-view,n);
        float roughness=mode==5 ? 0 : (1-diffuse.a)*0.25f;
        reflection=incoming(scene,f,g,probes,p,normalize(mix(reflected,cosineRay(n,seed+51),roughness)),seed+9,d);
    }
    // Replace a bounded fraction of the corresponding bake, preserving residuals
    // and the original high-frequency primary texture. Never add a full relight.
    float3 ambient=ambientAt(probes,f,pos.xyz);
    float3 expected=receiver.a>0.9f ? lm*lm : ambient;
    float3 signal=albedo*(sun+ambient-expected)*0.24f*effects.y;
    signal+=albedo*(irradiance-0.18f*expected)*0.35f*effects.x;
    signal-=albedo*expected*(1-ao)*0.14f*effects.w;
    float grazing=pow(1-saturate(dot(view,n)),5.0f);
    if (thin) signal=reflection*effects.z*diffuse.a*(0.04f+0.45f*grazing);
    else signal+=(reflection-albedo*expected)*effects.z*diffuse.a*(0.14f+0.36f*grazing);
    if (mode==2) signal=reference;
    if (mode==3) signal=albedo*irradiance;
    if (mode==4) signal=float3(visibility);
    if (mode==5) signal=reflection;
    if (mode==6) signal=float3(ao);
    if (mode==7) signal=albedo*sun;
    if (mode==8) signal=abs(reference-albedo*(sun+ambient));
    // Online luminance mean and central variance. Reproject only after
    // validating the material/normal on the CPU and old surface here.
    float count=1;
    float luma=dot(signal,float3(0.2126f,0.7152f,0.0722f));
    float2 stats=float2(luma,0);
    if (f.options.x && f.info.z && mode!=2) {
        float4 old=motion.read(gid);
        float4 clip=f.previous*float4(old.xyz,1);
        float2 uv=0.5f*(clip.xy/max(clip.w,0.00001f)+1);
        if (old.w>0 && clip.w>0 && all(uv>=0) && all(uv<1)) {
            // Gather only matching history taps. A filtered read without
            // testing each ID would mix the background through a thin edge.
            float2 at=uv*float2(f.info.xy)-0.5f, frac=fract(at);
            int2 origin=int2(floor(at));
            float4 h=0; float2 prior=0; float weight=0;
            float tolerance=clamp(2.0f*clip.w/float(f.info.y),1.0f,6.0f);
            for (int k=0;k<4;k++) {
                float w=(k&1 ? frac.x : 1-frac.x)*(k&2 ? frac.y : 1-frac.y);
                uint2 tap=uint2(origin+int2(k&1,k>>1));
                if (w<0.001f || any(tap>=f.info.xy)) continue;
                float4 last=lastWorld.read(tap);
                if (last.w!=old.w || distance(last.xyz,old.xyz)>tolerance) continue;
                h+=lastLight.read(tap)*w; prior+=lastMoments.read(tap).rg*w; weight+=w;
            }
            if (weight>0.15f) {
                h/=weight; prior/=weight;
                float delta=max(0.0f,length(signal-h.rgb)-2.0f*sqrt(max(0.0f,prior.y)));
                float cap=thin ? 4.0f : id>=f.counts.x ? 6.0f : 24.0f;
                cap*=mix(0.5f,1.0f,weight);
                count=min(mix(cap,2.0f,smoothstep(0.15f,0.65f,delta)),h.w+1);
                float alpha=1.0f/count, diff=luma-prior.x;
                stats=float2(prior.x+alpha*diff,(1-alpha)*(prior.y+alpha*diff*diff));
                signal=mix(h.rgb,signal,alpha);
            }
        }
    }
    if (f.options.y && (gid.x%4==0) && (gid.y%4==0)) {
        record(g,5);
        if (count>1) { record(g,4); if (id>=f.counts.x) record(g,6); }
    }
    history.write(float4(signal,count),gid);
    moments.write(float4(stats,0,0),gid);
}

kernel void composite(uint2 gid [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    texture2d<float,access::read> world [[texture(0)]],texture2d<float,access::read> history [[texture(1)]],
    texture2d<float,access::read_write> color [[texture(2)]],depth2d<float,access::read> primary [[texture(3)]],
    depth2d<float,access::read> depth [[texture(4)]],texture2d<float,access::read> moments [[texture(5)]],
    texture2d<float,access::read> baked [[texture(6)]]) {
    uint2 pixel=gid+f.viewport.xy;
    float2 uv=(float2(gid)+0.5f)*float2(f.info.xy)/float2(f.viewport.zw);
    uint2 q=min(uint2(uv),f.info.xy-1);
    bool debug=f.info.w!=1;
    float4 pos=world.read(q);
    float z=primary.read(pixel),dz=depth.read(q);
    // Retain sky, foreground and post effects from the native primary pass.
    float tolerance=max(0.00002f,(1-z)*0.015f);
    // Translucent stages may not write primary depth. Keep the primary color
    // behind them, but never let reflection leak across a nearer opaque edge.
    bool thin=baked.read(q).a<0.6f;
    bool hidden=thin ? z+tolerance<dz : z>=1 || abs(z-dz)>tolerance;
    if (pos.w==0 || (!debug && hidden)) {
        if (debug) color.write(float4(0,0,0,1),pixel);
        return;
    }
    float3 signal=history.read(q).rgb;
    if (f.info.w!=2) {
        float2 center=moments.read(q).rg;
        float sum=1;
        for (int y=-1;y<=1;y++) for (int x=-1;x<=1;x++) {
            if (x==0 && y==0) continue;
            uint2 t=uint2(int2(q)+int2(x,y));
            if (any(t>=f.info.xy)) continue;
            float4 neighbor=world.read(t);
            if (neighbor.w!=pos.w) continue;
            float weight=1.0f/(1.0f+0.08f*distance(neighbor.xyz,pos.xyz)+distance(uv,float2(t)+0.5f));
            // Smooth noisy areas, retain stable edges inside one triangle.
            float2 other=moments.read(t).rg;
            float noise=0.0001f+center.y+other.y;
            float difference=center.x-other.x;
            weight*=noise/(noise+difference*difference);
            signal+=history.read(t).rgb*weight; sum+=weight;
        }
        signal/=sum;
    }
    float4 src=color.read(pixel);
    float3 result=debug ? signal : src.rgb*src.rgb+max(signal,-0.65f*src.rgb*src.rgb);
    color.write(float4(sqrt(saturate(result)),src.a),pixel);
}
