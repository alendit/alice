
// A flat, opaque world face is the OUTSIDE of a bounded material volume.
// This refines ray distance inside it; it does not extend an object's outline,
// change BSP collision, or push a wall through a decal. Curves use normals only.
constant uint NORMALS_ONLY=0x80000000u;
struct ReliefFrame {
    uint4 map;
    float3 du,dv; // gradients of the affine UVs in world space (also for mirrors/shear)
    float depth;
    uint response;
};
ReliefFrame reliefFrame(Geometry g,device const Vertex *a) {
    uint4 map=g.images[a->relief&~NORMALS_ONLY];
    uint response=map.w>>16;
    map.w&=65535u; // depth only; profile bits must never affect intersection distance
    float3 x=float3(a[1].p)-float3(a->p),y=float3(a[2].p)-float3(a->p);
    float3 n=cross(x,y);
    n/=max(1e-12f,dot(n,n));
    float3 i=cross(y,n),j=cross(n,x);
    float2 s=float2(a[1].uv)-float2(a->uv),t=float2(a[2].uv)-float2(a->uv);
    float3 du=i*s.x+j*t.x,dv=i*s.y+j*t.y;
    float rate=max(length(du),length(dv));
    float depth=abs(s.x*t.y-s.y*t.x)>1.e-8f && rate>1.e-7f ? min(3.5f,float(map.w)/(65536*rate)) : 0;
    return {map,du,dv,depth,response};
}
float2 reliefUV(ReliefFrame r,float3 v) { return float2(dot(r.du,v),dot(r.dv,v)); }
float heightAt(Geometry g,uint4 map,float2 uv) {
    // Only the relief library has guaranteed power-of-two dimensions.
    // Wrap the four scalar height taps directly, including negative UVs.
    float2 p=fract(uv)*float2(map.yz)-.5f;
    int2 i=int2(floor(p)),mask=int2(map.yz)-1;
    uint2 lo=uint2(i&mask),hi=uint2((i+1)&mask);
    uint a=map.x+lo.y*map.y,b=map.x+hi.y*map.y;
    float2 t=fract(p);
    return mix(mix(float(g.relief[a+lo.x].b),float(g.relief[a+hi.x].b),t.x),
               mix(float(g.relief[b+lo.x].b),float(g.relief[b+hi.x].b),t.x),t.y)/255.f;
}
// The long axis of a projected pixel in the chosen texture, independent of
// camera roll. dx and dy can be almost parallel on a receding surface.
struct TexelFootprint { float xx,yy,xy,major2; };
TexelFootprint texelFootprint(float2 x,float2 y) {
    float xx=x.x*x.x+y.x*y.x, yy=x.y*x.y+y.y*y.y, xy=x.x*x.y+y.x*y.y;
    return {xx,yy,xy,.5f*(xx+yy+length(float2(xx-yy,2*xy)))};
}
// Per-face counter order in reportSurfaces. Filtered rays never count as hits.
enum ReliefResult : uint { NoRelief, TracedRelief, FilteredRelief };
// Refine the first crossing rather than offsetting UV by the height at the
// original point. A conservative, wrapped 13x13 peak allows empty strides of
// five texels incl. the bilinear footprint. Bound the work also for edge-on rays.
ReliefResult reliefHit(constant Frame &f,Geometry g,thread Hit &h,float3 d,bool camera,float4 uvPerPixel=0) {
    if (h.id==0xffffffffu || f.style.y!=2) return NoRelief;
    device const Vertex *a=g.vertices+3*h.id;
    if (!a->relief || (a->relief&NORMALS_ONLY)) return NoRelief;
    float3 ng=surfaceNormal(g.vertices,h.id,-d);
    float incidence=-dot(ng,d);
    if (incidence<.075f) return NoRelief;
    ReliefFrame r=reliefFrame(g,a);
    // Limit parallax before dividing by incidence. Keep the existing thin-layer
    // fade for secondary rays, which don't have a camera pixel differential.
    float footprint=camera ? h.distance/float(f.viewport.w) : .22f;
    float thin=smoothstep(.6f,2.1f,footprint/max(r.depth,.01f));
    float fade=thin;
    if (camera) {
        float2 size=float2(r.map.yz);
        float span=sqrt(texelFootprint(uvPerPixel.xy*size,uvPerPixel.zw*size).major2);
        // RL1 feature widths scale with the short edge (tools/relief.py).
        // Fade the height trace, not the independently mipmapped slopes.
        float scale=max(.25f,min(size.x,size.y)/1024.f);
        fade=max(fade,smoothstep(max(1.f,2*scale),8*scale,span));
    }
    float depth=r.depth*smoothstep(.075f,.58f,incidence)*(1-fade);
    if (depth<.018f) return camera && r.depth*(1-thin)>=.018f ? FilteredRelief : NoRelief;
    float travel=depth/incidence;
    float2 uv=hitUV(a,h.w),shift=reliefUV(r,d)*travel;
    float span=length(shift*float2(r.map.yz));
    float step=1/clamp(4+span*(camera ? .78f : .45f),5.0f,camera ? 28.0f : 14.0f);
    float skip=5/max(.01f,span),lo=0,hi=0;
    for (uint j=0;j<30;j++) {
        float2 at=uv+hi*shift;
        if (hi>=1 || heightAt(g,r.map,at)>=1-hi) break;
        lo=hi;
        float stride=step;
        if (skip>step*1.25f) {
            uint2 cell=uint2(fract(at)*float2(r.map.yz))&(r.map.yz-1u);
            float peak=float(g.relief[r.map.x+cell.y*r.map.y+cell.x].w)/255.f;
            stride=max(step,min(skip,1-peak-hi));
        }
        hi=min(1.0f,hi+stride);
    }
    for (int j=0;j<(camera ? 4 : 2);j++) {
        float mid=(lo+hi)*.5f;
        if (heightAt(g,r.map,uv+mid*shift)>=1-mid) hi=mid; else lo=mid;
    }
    // Shift barycentrics on the same tiled plane. Both triangles of a BSP quad
    // must continue across their diagonal; clamping each triangle makes a seam.
    float3 dp=d*(travel*hi);
    float3 x=float3(a[1].p)-float3(a->p),y=float3(a[2].p)-float3(a->p),n=cross(x,y);
    float2 b=float2(dot(n,cross(dp,y)),dot(n,cross(x,dp)))/max(dot(n,n),1.e-12f);
    h.w+=float3(-b.x-b.y,b);
    h.distance+=travel*hi;
    record(g,29);
    return TracedRelief;
}
// Start a hardware ray *outside* the relief envelope, after checking the
// local height field toward the light. Otherwise the BSP plane self-occludes.
float reliefEscape(Geometry g,device const Vertex *a,float3 ng,float3 p,float3 wi,thread float3 &exit) {
    float ci=dot(ng,wi);
    float inset=dot(float3(a->p)-p,ng);
    if (inset<.012f || ci<=0) return 1;
    ReliefFrame r=reliefFrame(g,a);
    float2 uv=float2(a->uv)+reliefUV(r,p-float3(a->p));
    float3 delta=wi*(inset/max(.045f,ci));
    exit+=delta+ng*max(0.f,inset-dot(delta,ng));
    float2 shift=reliefUV(r,delta);
    float start=heightAt(g,r.map,uv);
    if (start>=.965f) return 1;
    float span=length(shift*float2(r.map.yz));
    uint count=uint(clamp(2+span*.43f,3.0f,10.0f));
    float visibility=1;
    for (uint k=1;k<count;k++) {
        float t=float(k)/count;
        float diff=heightAt(g,r.map,uv+t*shift)-mix(start,1.0f,t);
        visibility=min(visibility,1-smoothstep(.025f,.09f+.12f*t,diff));
        if (!visibility) break;
    }
    record(g,30);
    return visibility;
}
