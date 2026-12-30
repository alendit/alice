
// Replacement renderer. Compiled with lighting.metal for the common scene ABI,
// cutout intersection and calibration code. No lightmap, light-grid, original
// framebuffer, or per-vertex lighting input is bound to the path integrator.
constant float PI=3.14159265359f;
constant uint MISS=0xffffffffu, SUN=0xfffffffeu;
struct Area { uint triangle; float cumulative; };
struct Surface {
    float3 p, ng, n, albedo, wo;
    float rough, metalness, ior, dielectricF0;
    uint id;
    bool pureSpecular;
    float coat; // fraction of surface carrying the GGX lobe
    float3 glow;
    float cavity, localColor;
    half4 fiber; // posed hair axis, portrait strength; zero for other materials
};
float luminance(float3 c) { return dot(c,float3(.2126f,.7152f,.0722f)); }
float uniform01(thread uint &rng) {
    rng=hash32(rng+0x9e3779b9u); return float(rng>>8)*(1.0f/16777216.0f);
}
float3 filmRay(constant Frame &f,float2 pixel,uint2 extent) {
    float2 ndc=2*pixel/float2(extent)-1;
    float4 w=f.inverse*float4(ndc,0,1);
    return normalize(w.xyz); // inverse projects relative to the camera
}
float3 primaryDirection(constant Frame &f,uint2 xy,float2 jitter) {
    return filmRay(f,float2(xy)+.5f+jitter,f.info.xy);
}
// Both base color and packed surface parameters have contiguous mip chains.
uint4 smaller(uint4 img) {
    if (any(img.yz>1u)) {
        img.x+=img.y*img.z;
        img.yz=max(uint2(1),img.yz/2u);
    }
    return img;
}
uint4 mipLevel(uint4 img,float lod) {
    for (uint level=0;level<uint(lod) && any(img.yz>1u);level++) img=smaller(img);
    return img;
}
float4 trilinear(Geometry g,uint4 level,float2 uv,float blend) {
    float4 c=textureRGBA(g.pixels,level,uv,true);
    if (blend==0 || all(level.yz==1u)) return c;
    return mix(c,textureRGBA(g.pixels,smaller(level),uv,true),blend);
}
float3 mipColor(Geometry g,uint4 img,float2 uv,float lod) {
    return trilinear(g,mipLevel(img,lod),uv,fract(lod)).rgb;
}
// Intersect the two neighboring film differentials with this triangle's
// tangent plane. Unlike screen-space finite differences this never sees the
// UV of another surface across a silhouette or a wrapping seam.
float4 cameraGradient(constant Frame &f,device const Vertex *a,float3 p,float3 direction,uint2 extent) {
    float3 e1=float3(a[1].p)-float3(a->p),e2=float3(a[2].p)-float3(a->p);
    float3 n=cross(e1,e2);
    float denom=dot(direction,n);
    if (abs(denom)<1e-10f) return 0;
    float2 du=float2(a[1].uv)-float2(a->uv),dv=float2(a[2].uv)-float2(a->uv);
    float3 u=cross(direction,e2)/denom,v=cross(e1,direction)/denom;
    // dot(cross(d,e2),dP) / -dot(d,n) gives the first barycentric change.
    float2 step=-2*(f.vp*float4(p,1)).w/float2(extent);
    float3 dx=f.inverse[0].xyz*step.x;
    float3 dy=f.inverse[1].xyz*step.y;
    return float4(du*dot(dx,u)+dv*dot(dx,v),du*dot(dy,u)+dv*dot(dy,v));
}
// Measure the undisplaced plane once. Both camera passes trace the same
// relief at display resolution, even when the lighting grid changes size.
// Along one ray the plane differential scales linearly with hit distance.
ReliefResult refineCameraHit(constant Frame &f,Geometry g,thread Hit &h,float3 d,uint2 extent,thread float4 &grad) {
    if (h.id==MISS) return NoRelief;
    float t=h.distance;
    grad=cameraGradient(f,g.vertices+3*h.id,f.eye.xyz+t*d,d,extent);
    float2 scale=float2(extent)/float2(f.viewport.zw);
    ReliefResult result=reliefHit(f,g,h,d,true,grad*scale.xyxy);
    if (result==TracedRelief) grad*=h.distance/max(t,1e-6f);
    return result;
}
// Keep the full UV differential until we know the texture and its transform.
// A scaled grain layer need not have the same major axis as its base paint.
float4 cameraColor(Geometry g,uint4 img,float2 uv,float4 grad) {
    float2 size=float2(img.yz);
    float2 x=size*grad.xy,y=size*grad.zw;
    TexelFootprint fp=texelFootprint(x,y);
    float xx=fp.xx,yy=fp.yy,xy=fp.xy,major2=fp.major2;
    if (major2<=1) return float4(textureRGB(g.pixels,img,uv,true),0);
    float major=sqrt(major2),minor=abs(x.x*y.y-y.x*x.y)/major;
    float width=max(1.0f,max(minor,major*.25f));
    float lod=clamp(log2(width),0.0f,15.0f);
    uint4 level=mipLevel(img,lod);
    // The mip already covers the short dimension. Integrate the remaining
    // extent continuously: no axis switch or jump from one tap to two.
    float2 axis=xx>=yy ? float2(major2-yy,xy) : float2(xy,major2-xx);
    float span=sqrt(max(0.0f,major2-width*width));
    float2 offset=axis*(span/max(length(axis),1e-8f))/size;
    float3 color;
    if (span<.05f*width) color=trilinear(g,level,uv,fract(lod)).rgb;
    else {
        float weight=smoothstep(1.25f,2.25f,major/width);
        float2 inner=offset*mix(.34f,1.0f/6.0f,weight);
        color=.5f*(trilinear(g,level,uv-inner,fract(lod)).rgb+trilinear(g,level,uv+inner,fract(lod)).rgb);
        if (weight>0) {
            float2 outer=.5f*offset;
            float3 pair=trilinear(g,level,uv-outer,fract(lod)).rgb+trilinear(g,level,uv+outer,fract(lod)).rgb;
            color=mix(color,.5f*pair,.4f*weight);
        }
    }
    // A single subsequent material lookup must cover the entire footprint,
    // not the narrower mip used with multiple taps above.
    return float4(color,min(15.0f,log2(major))/16);
}
float3 skyColor(Geometry g,uint layers,float2 uv,float time,float3 tex) {
    if (!layers) return tex;
    LayerSet l=g.layers[layers-1];
    for (int j=0;j<4;j++) if (l.image[j]) {
        float4 transform=l.transform[j];
        float4 c=textureRGBA(g.pixels,g.images[l.image[j]],uv*transform.xy+transform.zw*time,true);
        c.rgb*=l.weight[j];
        uint blend=l.blend[j];
        float3 src=(blend&15)==5 ? c.rgb*c.a : (blend&15)==3 ? c.rgb*tex : c.rgb;
        tex=src+tex*((blend&240)==32 ? 1.0f : (blend&240)==96 ? 1-c.a : 0.0f);
    }
    return tex;
}
float3 environment(instance_acceleration_structure scene,constant Frame &f,Geometry g,float3 d) {
    float3 sky=max(f.floor.rgb,f.ambient.rgb*f.ambient.rgb)+f.sun.rgb*.16f;
    if (f.portal.w) {
        float3 r=d.x*f.skyX.xyz+d.y*f.skyY.xyz+d.z*f.skyZ.xyz;
        if (dot(r,r)>.1f) {
            Hit h=closest(scene,f,g,f.portal.xyz,normalize(r),32768,true,true);
            if (h.id!=MISS) {
                device const Vertex *a=g.vertices+3*h.id;
                float2 uv=hitUV(a,h.w,f.eye.w);
                float3 tex=textureRGB(g.pixels,g.images[a->diffuse],uv,true);
                tex=skyColor(g,a->layers,uv,f.eye.w,tex);
                // Sky-camera meshes supply unlit environment radiance, not
                // a copy of the rasterized sky pass or its baked lighting.
                return tex*tex*(1+emission(a->emission));
            }
        }
    }
    if (f.clouds.x) {
        // Analytic form of R_InitSkyTexCoords: project the ray onto the
        // cloud shell around the 4096-unit world, then use angular UVs.
        float h=f.clouds.y, radius=4096.0f, z=d.z*radius;
        float travel=sqrt(z*z+h*(2*radius+h))-z;
        float2 uv=acos(clamp(d.xy*(travel/(radius+h)),-1.0f,1.0f));
        float3 tex=skyColor(g,uint(f.clouds.x),uv,f.eye.w,float3(0));
        return tex*tex;
    }
    if (f.fog.w>0 && !f.portal.w) return f.fog.rgb*f.fog.rgb;
    return max(sky,.025f)*(.75f+.45f*saturate(d.z));
}
// Split the ordered stage program into reflectance and self-visible radiance.
// A cover attenuates *both* channels; a reflection is never an area light.
// See compileLayers() for opcodes. Composition precedes the display->linear
// conversion, just as in the original stage iterator.
struct Paint { float3 albedo, glow; };
float3 coordinates(device const Vertex *a,float3 p) {
    float3 u=float3(a[1].p)-float3(a->p),v=float3(a[2].p)-float3(a->p),d=p-float3(a->p);
    float3 n=cross(u,v);
    float2 b=float2(dot(n,cross(d,v)),dot(n,cross(u,d)))/max(dot(n,n),1e-12f);
    return float3(1-b.x-b.y,b);
}
float2 turbulence(device const Vertex *a,float phase) {
    float2 p=(a->flags&512) ? float2(a->scroll) : float2(a->p.x+a->p.z,a->p.y)/1024.0f;
    return sin((p+phase)*6.283185307f);
}
Paint paintLayers(Geometry g,device const Vertex *a,float3 w,float3 n,float3 wo,float3 primary,float lod,float4 grad=0) {
    device const LayerSet &l=g.layers[(a->layers&~UNLIT_STACK)-1];
    float2 uv=hitUV(a,w),size=float2(g.images[a->diffuse].yz);
    float3 lit=1,glow=0;
    for (uint j=0;j<4 && l.image[j];j++) {
        uint bits=l.blend[j],op=bits&7u;
        float4 m=l.transform[j],o=l.offset[j];
        float2 st=uv;
        if (bits&16u) st=.5f+reflect(-wo,n).yz*float2(.5f,-.5f);
        st=float2(dot(m.xy,st),dot(m.zw,st))+o.xy;
        if (o.z!=0) st+=o.z*(w.x*turbulence(a,o.w)+w.y*turbulence(a+1,o.w)+w.z*turbulence(a+2,o.w));
        uint4 img=g.images[l.image[j]];
        float2 scale=float2(img.yz)*float2(length(m.xy/size),length(m.zw/size));
        float ml=clamp(lod+log2(max(.001f,max(scale.x,scale.y))),0.0f,15.0f);
        if (bits&256u) {
            // Single-paint GL_DST_COLOR / GL_SRC_COLOR detail. Integrate in
            // the layer's own texels, not a square as wide as the longest
            // base-paint differential. Secondary rays have only a scalar LOD.
            float3 grain;
            if (any(grad!=0)) {
                float4 step=float4(dot(m.xy,grad.xy),dot(m.zw,grad.xy),
                                   dot(m.xy,grad.zw),dot(m.zw,grad.zw));
                grain=cameraColor(g,img,st,step).rgb;
            } else grain=mipColor(g,img,st,ml);
            // Remove only the tile's DC offset. A local high-pass erases the
            // knots and long fibres. The final mip naturally becomes neutral.
            float3 mean=float3(g.pixels[mipLevel(img,15).x].rgb)/255.f;
            lit*=1+clamp(2*(grain-mean)*l.tint[j].rgb,-.60f,.60f);
            continue;
        }
        bool reuse=(bits&128u) && !(bits&16u) && all(m==float4(1,0,0,1)) && all(o.xyz==0);
        float4 tex;
        if (reuse && op!=2 && op!=5) tex=float4(primary,1);
        else {
            tex=trilinear(g,mipLevel(img,ml),st,fract(ml));
            if (reuse) tex.rgb=primary;
        }
        tex*=l.tint[j];
        if (bits&96u) {
            float d=saturate(dot(n,wo));
            if (bits&64u) d=(1-d)*(1-d);
            tex.a*=saturate(mix(l.range[j].x,l.range[j].y,d));
        }
        if (op==3 || op==4) {
            float3 factor=tex.rgb*(op==4 ? 2.0f : 1.0f);
            lit*=factor; glow*=factor;
        } else {
            float3 d=(bits&8u) ? float3(0) : tex.rgb;
            float3 e=(bits&8u) ? tex.rgb : float3(0);
            if (op==0 || !j) { lit=d; glow=e; }
            else if (op==2) { lit=mix(lit,d,tex.a); glow=mix(glow,e,tex.a); }
            else {
                float k=op==5 ? tex.a : 1;
                lit=saturate(lit+k*d); glow=saturate(glow+k*e);
            }
        }
    }
    lit=saturate(lit); glow=saturate(glow);
    float3 albedo=clamp(lit*lit,.003f,.96f);
    // LIGHTDEF supplies source power once. Decorative glow can be hit by a
    // BSDF path but doesn't also enter the explicit triangle proposal table.
    float3 self=1.72f*glow*glow;
    if (a->emission && !(a->layers&UNLIT_STACK)) self=emission(a->emission)*(.35f+2.65f*albedo);
    else if (a->emission) self*=emission(a->emission);
    return {albedo,self};
}
// Finite differences of tileable height in the triangle's UV basis. Degenerate
// UVs and silhouettes fall back to the geometric normal; offsets always use ng.
Surface materialAt(constant Frame &f,Geometry g,uint id,float3 p,float3 wo,float3 tex,float2 uv,float lod=0,
                   thread float3 *basePaint=nullptr,float4 uvGrad=0) {
    device const Vertex *a=g.vertices+3*id;
    uint flags=a->flags;
    float reflectivity=float((flags>>16)&255)/255;
    float ior=(flags&2048) ? 1.333f : (flags&4096) ? 1.52f : 0;
    float metalness=ior>0 ? 0 : smoothstep(.25f,.53f,reflectivity);
    float rough=max(.035f,float(flags>>24)/255);
    float3 ng=surfaceNormal(g.vertices,id,wo),n=ng;
    if (any(float3(a[0].normal)!=0)) {
        float3 e1=float3(a[1].p)-float3(a[0].p),e2=float3(a[2].p)-float3(a[0].p);
        float3 d=p-float3(a[0].p);
        float denom=dot(ng,cross(e1,e2));
        float u=dot(ng,cross(d,e2))/denom,v=dot(ng,cross(e1,d))/denom;
        float3 smooth=normalize((1-u-v)*float3(a[0].normal)+u*float3(a[1].normal)+v*float3(a[2].normal));
        if (dot(smooth,ng)<0) smooth=-smooth;
        if (dot(smooth,ng)>.55f && dot(smooth,wo)>.1f) n=smooth;
    }
    const float defaultF0=.04f;
    float cavity=1,dielectricF0=defaultF0,finish=rough;
    bool dryWorld=!(flags&0xffffu) && !a->emission && !(a->layers&UNLIT_STACK);
    if (flags&2048) {
        float2 wave=sin(p.xy*float2(.062f,.091f)+f.eye.w*float2(1.7f,-1.3f));
        n=normalize(ng+float3(wave*.045f,0));
    } else if (ior==0 && rough>.12f) {
        uint4 img=g.images[a->diffuse];
        bool calibrated=img.w && g.images[img.w].w!=0;
        float facing=dot(ng,wo);
        float2 a1=float2(a[1].uv)-float2(a[0].uv), a2=float2(a[2].uv)-float2(a[0].uv);
        float det=a1.x*a2.y-a1.y*a2.x;
        bool basis=abs(det)>1e-6f;
        if (calibrated || (basis && (a->relief || facing>.16f))) {
            float2 dh;
            float slopeLod=lod;
            if (img.w) {
                uint4 params=g.images[img.w];
                float2 scale=float2(params.yz)/float2(img.yz);
                float ml=max(0.0f,lod+log2(max(scale.x,scale.y)));
                // Paint can be 2–4x the resolution of the original material.
                // Attenuate slopes at their own footprint, not its.
                slopeLod=ml;
                float4 detail=trilinear(g,mipLevel(params,ml),uv,fract(ml));
                if (calibrated) {
                    // The new estimates replace the filename prior, including
                    // worn metal. Only relief fades at grazing incidence: never
                    // abruptly switch BRDFs at the old normal-map cutoff.
                    dh=(128.0f/255.0f-detail.xy)*4*smoothstep(.08f,.30f,facing);
                    rough=detail.z; metalness=detail.w;
                } else {
                    dh=(.5f-detail.xy)*4;
                    rough=mix(rough,detail.z,.7f); metalness=max(metalness,detail.w);
                }
            } else {
                // Estimate slopes within one filtered band. Comparing a raw
                // texel to anisotropically filtered color aliases into gloss.
                float2 dx=exp2(lod)/float2(img.yz);
                uint4 level=mipLevel(img,lod);
                float base=lod>0 ? luminance(trilinear(g,level,uv,fract(lod)).rgb) : luminance(tex);
                dh=float2(luminance(trilinear(g,level,uv+float2(dx.x,0),fract(lod)).rgb),
                          luminance(trilinear(g,level,uv+float2(0,dx.y),fract(lod)).rgb))-base;
            }
            // Use the material finish, not view-dependent slope or mip broadening,
            // to tell a rough surface from a smooth surface seen from afar.
            finish=rough;
            if (basis && a->relief) {
                ReliefFrame r=reliefFrame(g,a);
                float2 scale=float2(r.map.yz)/float2(img.yz);
                float ml=max(0.0f,lod+log2(max(scale.x,scale.y)));
                uint4 level=mipLevel(r.map,ml);
                float3 field=textureRGBA(g.relief,level,uv,true).xyz;
                if (fract(ml)>0) field=mix(field,textureRGBA(g.relief,smaller(level),uv,true).xyz,fract(ml));
                float2 deriv=(field.xy*255-128)/48;
                float units=float(r.map.w)*min(r.map.y,r.map.z)/65536;
                deriv*=float2(r.map.yz)*(r.depth/max(units,.0001f));
                float3 grad=deriv.x*r.du+deriv.y*r.dv;
                grad*=smoothstep(.055f,.30f,facing)*(1-smoothstep(3.6f,6.6f,ml));
                if (r.response==1) grad*=.46f; // polished facets, not a rippling water surface
                grad/=max(1.0f,length(grad)*.62f);
                // Ease steep back-facing slopes toward the plane, never pop
                // abruptly to a flat BRDF at the edge of a mortar groove.
                grad*=min(1.0f,.84f*facing/max(.0001f,dot(grad,wo)));
                n=normalize(n-grad);
                float joint=1-smoothstep(.17f,.71f,field.z);
                rough=clamp(rough+.16f*joint-.075f*saturate(length(grad))+.045f*smoothstep(1.5f,4.0f,ml),.21f,.98f);
                cavity=1-.48f*joint*(1-smoothstep(3.0f,6.0f,ml));
                // Explicit RL1 tags, not name or hue guesses. Only eligible
                // world bindings receive a response. Preserve the albedo.
                switch (r.response) {
                    case 1: { // solid ice over rock: dielectric, NOT a window through the BSP
                        dielectricF0=.018f; // ((1.31-1)/(1.31+1))^2
                        metalness=0;
                        float frost=max(joint,smoothstep(.12f,.62f,length(grad)));
                        rough=.26f+.26f*frost+.10f*smoothstep(1.0f,4.0f,ml);
                        cavity=mix(cavity,1.0f,.5f);
                        break;
                    }
                    case 2: metalness=0; rough=.78f+.15f*joint; break; // cloth
                    case 3: metalness=0; rough=.83f+.12f*joint; break; // charcoal
                    case 4: metalness=0; rough=.46f+.22f*joint+.10f*saturate(length(grad)); break; // bone
                    case 5: // wear polishes the raised lips; oxide stays in the cut
                        metalness=mix(max(.50f,metalness),.16f,joint);
                        rough=mix(clamp(rough,.32f,.53f),.71f,joint);
                        break;
                    case 6: metalness=0; rough=.62f+.19f*joint; break; // leaves
                }
                if (r.response) { finish=rough; dryWorld=false; }
                record(g,31);
            } else if (basis) {
                float3 e1=float3(a[1].p)-float3(a[0].p),e2=float3(a[2].p)-float3(a[0].p);
                float3 u=normalize(e1*a2.y-e2*a1.y), v=normalize(e2*a1.x-e1*a2.x);
                float detail=exp2(-slopeLod);
                n=normalize(n-sign(det)*(.38f*detail)*(u*dh.x+v*dh.y));
                rough=max(rough,.35f*(1-detail));
            }
        }
    }
    // Broadening a full dielectric lobe alone gives matte paint and porous
    // surfaces a uniform white veil. Mix in an uncoated diffuse component;
    // recessed areas see less of the light and less of the viewer. Respect
    // authored reflections, conductors, ice and the separate portrait BRDF.
    float coat=1, pigment=0;
    if (reflectivity==0 && dielectricF0==defaultF0 && !portraitSheet(a->fixture)) {
        float dry=localFocus(f)*(1-smoothstep(0.f,.09f,metalness));
        float matte=smoothstep(.53f,.78f,finish);
        float sheen=.10f*cavity*cavity;
        if (dryWorld) {
            // A smooth finish is not evidence of a clear coat. The peak of
            // GGX scales as 1/roughness^4: bound its height, not just its area.
            matte=smoothstep(.40f,.48f,finish);
            float w=min(1.f,rough/.78f);
            sheen*=w*w*w*w;
            pigment=dry*matte*(1-smoothstep(.55f,.70f,finish));
        }
        // Opaque matte wardrobe sheets have the same headroom for pale
        // pigment as painted surfaces. Exclude buckles, overlays and skin
        // portraits, which have their own response.
        if (wardrobe(a)) pigment=.72f*dry*matte;
        coat=mix(1.f,sheen,dry*matte);
    }
    float localColor=f.localColor;
    half4 fiber=0;
    if (f.portrait>0 && !ior) portraitMaterial(f.portrait,a,uv,tex,lod,n,rough,dielectricF0,localColor,fiber);
    if (dot(n,wo)<.05f || !all(isfinite(n))) n=ng;
    Paint paint={clamp(tex*tex,.003f,.96f),float3(0)};
    if (a->layers) paint=paintLayers(g,a,coordinates(a,p),n,wo,tex,lod,uvGrad);
    // Reconstruct the diffuse response of satin paint in linear light.
    // Let pale pigment carry the light without lifting dark markings or
    // clipping a saturated channel. Keep the unmodified paint for demodulation.
    if (basePaint) *basePaint=paint.albedo;
    if (pigment>0 && !any(paint.glow>0)) {
        float lift=.83f*pigment*smoothstep(.024f,.14f,luminance(paint.albedo));
        paint.albedo*=min(1+lift,.96f/peakRGB(paint.albedo));
    }
    return {p,ng,n,paint.albedo,wo,rough,metalness,ior,dielectricF0,id,false,coat,paint.glow,cavity,localColor,fiber};
}
Surface surfaceAtHit(constant Frame &f,Geometry g,Hit h,float3 p,float3 wo) {
    device const Vertex *a=g.vertices+3*h.id;
    float2 uv=hitUV(a,h.w,f.eye.w);
    uint4 img=g.images[a->diffuse];
    float lod=max(img.y,img.z)>512u ? 1 : 0;
    float3 tex=mipColor(g,img,uv,lod);
    return materialAt(f,g,h.id,p,wo,tex,uv,lod);
}
float fresnel5(float x) { float m=1-saturate(x),m2=m*m; return m2*m2*m; }
float geometry1(float cosTheta,float alpha2) {
    return 2*cosTheta/max(1e-5f,cosTheta+sqrt(alpha2+(1-alpha2)*cosTheta*cosTheta));
}
float specProbability(Surface s) {
    // Both fiber lobes are bounded multiples of cosine. Fade out the GGX
    // proposal in scatter() and its matching density in evaluate() together.
    float p=s.dielectricF0<.03f ? .16f+.48f*fresnel5(dot(s.n,s.wo)) :
            s.pureSpecular ? 1 : mix(.15f,.93f,s.metalness);
    return p*(1-float(s.fiber.w));
}
struct Response { float3 diffuse, specular; float pdf; };
// Lambert + Cook-Torrance GGX, including cos(theta_i). Evaluate both lobes
// and their mixture density regardless of which lobe proposed the direction.
Response evaluate(Surface s,float3 wi) {
    float ci=dot(s.n,wi),co=max(.001f,dot(s.n,s.wo));
    if (ci<=0 || dot(s.ng,wi)<=0) return {float3(0),float3(0),0};
    float3 h=normalize(wi+s.wo);
    float ch=saturate(dot(h,s.n)), oh=max(.001f,dot(s.wo,h));
    float alpha=max(.003f,s.rough*s.rough),a2=alpha*alpha;
    float d=ch*ch*(a2-1)+1;
    float D=a2/(PI*d*d);
    float3 f0=mix(float3(s.dielectricF0),s.albedo,s.metalness);
    float3 F=s.coat*mix(f0,float3(1),fresnel5(oh));
    float3 spec=F*D*geometry1(co,a2)*geometry1(ci,a2)/(4*co);
    float3 diffuse=s.albedo*(1-F)*(1-s.metalness)*(ci/PI);
    if (s.fiber.w>0) {
        // Half-vector Kajiya-Kay: a band across the locks instead of a
        // round GGX spot. A soft base keeps some light on the crown. At
        // full strength the cosine PDF cancels ci/pi, even at grazing.
        float th=dot(float3(s.fiber.xyz),h);
        float band=saturate(1-th*th);
        band*=band; band*=band; band*=band;
        float3 sheen=HAIR_TINT*s.dielectricF0*(.16f+.84f*band)*(.45f+1.35f*ch*ch);
        float amount=float(s.fiber.w);
        diffuse=mix(diffuse,s.albedo*(1-sheen)*(ci/PI),amount);
        spec=mix(spec,sheen*(ci/PI),amount);
    }
    return {diffuse,spec,mix(ci/PI,D*ch/(4*oh),specProbability(s))};
}
// Scrambled R3 sequence for the first continuation only: lobe/Fresnel,
// polar and azimuth. Increments are 2^32 times the first three powers
// of the reciprocal of the positive root of x^4=x+1. The light draw
// uses a different sequence.
float3 primarySample(uint pixel,uint index) {
    uint3 shift=uint3(hash32(pixel+873u),hash32(pixel+3417u),hash32(pixel+29817u));
    return float3((shift+index*uint3(3518319155u,2882110345u,2360945575u))>>8)/16777216.0f;
}
float3 scatter(Surface s,thread uint &rng,float3 xi,bool stratified) {
    bool diffuse=(stratified ? xi.x : uniform01(rng))>=specProbability(s);
    if (diffuse && !stratified) return cosineRay(s.n,rng);
    float u=stratified ? xi.y : uniform01(rng),phi=(stratified ? xi.z : uniform01(rng))*2*PI;
    float a=diffuse ? 1 : max(.003f,s.rough*s.rough), ct=sqrt((1-u)/(1+(a*a-1)*u));
    float3 t=normalize(cross(s.n,abs(s.n.z)<.95f ? float3(0,0,1) : float3(1,0,0)));
    float3 h=ct*s.n+sqrt(saturate(1-ct*ct))*(cos(phi)*t+sin(phi)*cross(s.n,t));
    return diffuse ? h : reflect(-s.wo,h);
}
struct Energy { float3 d,s; };
// Game dlights aren't BSP point lights. ProjectDlightTexture uses a linear
// disk (proj_lobe) and a separate fade along the receiving plane normal.
// Project into its tangent plane instead of switching axes at triangle seams.
float effectReach(float range) { return min(48.f,.25f*range); }
float3 effectLight(constant Frame &f,Light l,Surface s,float3 delta,float d2) {
    float range=l.position.w;
    if (d2>=range*range || (l.direction.z && s.id<f.counts.x)) return 0;
    float height=dot(delta,s.ng);
    float radial=sqrt(max(0.f,d2-height*height));
    float w=saturate(1-1.5f*radial/range)*saturate(1-abs(height)/range);
    float3 c=l.color.rgb*w;
    // Additive projection is in display RGB. Ordinary dlights instead
    // modulate the material, so keep their strength in the diffuse lobe.
    if (!l.direction.y) return c*(2+c);
    // The projected glow has volume. Fade away on the back of a receiver
    // once the whole emitting region is below the tangent plane.
    float reach=effectReach(range);
    return c*c*smoothstep(-reach,-.40f*reach,height);
}
struct Source { float3 wi,flux; float distance; Aperture aperture; float projection; };
// The game screens additive light onto dark paint. Keep the receiver's
// own diffuse response, but route the paint-independent part through the
// unmodulated channel, not a GGX highlight. A single visibility ray and
// the same response serve both light selection and the final shading.
Response sourceResponse(Surface s,Source l) {
    Response b=evaluate(s,l.wi);
    if (l.projection>0 && dot(s.ng,l.wi)>0 && dot(s.n,l.wi)>0)
        b.specular=mix(b.specular,(1-s.albedo)/PI,l.projection);
    return b;
}
Source sourceAt(constant Frame &f,Geometry g,Surface s,uint key) {
    if (key==SUN) {
        float3 color=f.gain.rgb*f.sun.rgb;
        if (f.localColor>.75f) color=mix(color,mapLight(f.sun.rgb,color),localFocus(f));
        return {f.direction.xyz,color*PI*(f.style.x ? moon(f) : float3(1)),32768};
    }
    Light l=g.lights[key];
    float3 delta=l.position.xyz-s.p;
    float cone=1,radius=l.direction.w;
    if (radius!=0) {
        float z=-dot(delta,l.direction.xyz);
        if (z<=0) return {s.n,float3(0),0};
        float3 offset=-delta-z*l.direction.xyz;
        float lateral=length(offset);
        if (radius<0) {
            delta+=offset*min(1.0f,-radius/max(lateral,.001f));
            lateral=max(0.0f,lateral+radius); radius=1.25f;
        }
        cone=1-smoothstep(z*radius*.8f,z*radius,lateral);
    }
    float d2=max(dot(delta,delta),1.0f),dist=sqrt(d2);
    float focus=key>=f.counts.y ? localFocus(f) : 0;
    float3 effect=0;
    if (focus>0) {
        effect=effectLight(f,l,s,delta,d2);
        if (l.direction.y && any(effect>0)) {
            // Some emitters sit flush with a floor. For grazing receivers
            // aim the same shadow ray at the exposed cap, not the buried
            // center. Keep the projection centered on the *original* point.
            float reach=effectReach(l.position.w);
            delta+=s.ng*(focus*reach*(1-smoothstep(0.f,reach,dot(delta,s.ng))));
            dist=max(1.f,length(delta));
        }
        if (focus>=1) return {delta/dist,PI*effect,dist,{},l.direction.y};
    }
    float value=abs(l.position.w)*30000/d2;
    if (l.color.w>0) value=min(value,l.color.w);
    float3 color=key<f.counts.y ? f.gain.rgb*l.color.rgb : l.color.rgb;
    if (f.style.x) color=keyLight(f,l,key,color,value/255,s.localColor,dot(s.ng,delta)/dist);
    // A nearby board resolves individual ribs. Far away, the extended panes
    // average their shadows over the aperture. Blend the two fluxes, not
    // the shadow distance: a separate blocker must stay opaque at any range.
    float casing=radius==0 && key<f.counts.y && f.localColor>.75f ? l.direction.x : 0;
    Aperture aperture={};
    if (casing>0) {
        float far=localFocus(f)*smoothstep(3.f*casing,7.f*casing,dist);
        float open=1-.21f*far;
        color*=open;
        if (far>0) aperture={casing,.79f*far/open,LAMP};
    } else if (f.localColor>.75f && key<f.counts.y && radius==0 && l.position.w>0 && l.color.w>0) {
        // Only a tagged luminous cap inside the point's falloff core may
        // transmit light. Its material and distance matter, not the hue.
        float core=sqrt(l.position.w*30000/l.color.w);
        aperture={.68f*core,.82f*localFocus(f),SPORE_CAP};
    }
    float3 flux=sign(l.position.w)*color*cone*min(value/255,4.0f);
    float projection=0;
    if (focus>0) {
        flux=mix(flux,effect,focus);
        // While blending from the old palette, only the new light's
        // share of the flux should enter the unmodulated channel.
        if (l.direction.y) projection=saturate(focus*luminance(effect)/max(1e-6f,luminance(flux)));
    }
    return {delta/dist,PI*flux,dist,aperture,projection};
}
uint sourceKey(constant Frame &f,Geometry g,uint id,uint i) {
    if (i<8) return g.lists[id].ids[i];
    if (i<8+f.counts.z) return f.counts.y+i-8;
    return any(f.sun.rgb>0) ? SUN : MISS;
}
// Piecewise homogeneous BSP fog. Integrate the segment *inside* each
// volume, including secondary rays and transmission to a sampled source.
float fogAlong(constant Frame &f,Geometry g,float3 p,float3 wi,float dist,thread float3 &inscatter) {
    inscatter=0;
    float tr=1;
    for (uint j=0;j<f.sequence.w;j++) {
        Medium m=g.volumes[j];
        float3 inv=1/select(wi,float3(.000001f),abs(wi)<.000001f);
        float3 a=(m.lo.xyz-p)*inv,b=(m.hi.xyz-p)*inv;
        float3 entry=min(a,b),exit=max(a,b);
        float len=min(dist,min3(exit.x,exit.y,exit.z))-max(0.0f,max3(entry.x,entry.y,entry.z));
        if (len<=0) continue;
        float t=exp(-len*m.fog.w);
        inscatter+=tr*(1-t)*m.fog.rgb*m.fog.rgb; tr*=t;
    }
    return tr;
}
float3 visibility(instance_acceleration_structure scene,constant Frame &f,Geometry g,Surface s,Source l,uint seed,thread bool *posed=nullptr) {
    float3 delta=l.wi*l.distance;
    if (seed) {
        if (f.style.x) {
            // Project a cosine hemisphere onto a disk perpendicular to the
            // incident direction. The old receiver-oriented offset displaced
            // the shadow center as the shading normal varied across stones.
            float3 disk=cosineRay(l.wi,seed);
            delta+=(disk-l.wi*dot(l.wi,disk))*min(4.0f,l.distance*.021f);
        } else delta+=cosineRay(s.n,seed)*min(2.5f,l.distance*.012f);
    }
    float3 p=s.p+.085f*s.ng;
    float micro=1;
    device const Vertex *a=g.vertices+3*s.id;
    if (a->relief && !(a->relief&NORMALS_ONLY)) {
        micro=reliefEscape(g,a,s.ng,s.p,l.wi,p);
        if (!micro) return 0;
        delta-=p-s.p;
    } else delta-=.085f*s.ng;
    Hit occluder=closest(scene,f,g,p,normalize(delta),length(delta)-.09f,false,false,l.aperture);
    if (occluder.id!=MISS) {
        if (occluder.id>=f.counts.x) { record(g,15); if (posed) *posed=true; }
        return 0;
    }
    float3 scatter;
    return micro*occluder.transmission*fogAlong(f,g,p,normalize(delta),length(delta),scatter);
}
// The proposal includes every local static light, the current dynamic set and
// the sun. Reservoir = (key+1, normalized weight, represented sets, target).
// SUN uses -1; zero is empty. IDs are floats, not NaN-encoded integer bits.
uint keyOf(float4 r) { return r.x<0 ? SUN : r.x>0 ? uint(r.x)-1 : MISS; }
float targetAt(constant Frame &f,Geometry g,Surface s,uint key) {
    Source l=sourceAt(f,g,s,key);
    float cosine=saturate(dot(s.n,l.wi));
    return max(0.000001f,luminance(abs(l.flux))*mix(cosine,1.f,l.projection));
}
float4 freshReservoir(constant Frame &f,Geometry g,Surface s,thread uint &rng) {
    float sum=0,chosen=0,key=0;
    for (uint i=0;i<9+f.counts.z;i++) {
        uint k=sourceKey(f,g,s.id,i);
        if (k==MISS) continue;
        float t=targetAt(f,g,s,k);
        sum+=t;
        if (uniform01(rng)*sum<t) { chosen=t; key=k==SUN ? -1.0f : float(k+1); }
    }
    return chosen>0 ? float4(key,sum/chosen,1,chosen) : float4(0);
}
// Give nearby pixels complementary phases, and rotate the phase by the
// golden ratio every path. Integer wrap avoids loss of precision in long runs.
float lightPhase(uint2 gid,uint sampleID) {
    uint rank=((gid.x&1)<<3)|(((gid.x^gid.y)&1)<<2)|(gid.x&2)|(((gid.x^gid.y)&2)>>1);
    uint tile=hash32((gid.x>>2)+(gid.y>>2)*65536u);
    return float((tile+(rank<<28)+sampleID*0x9e3779b9u)>>8)/16777216.0f;
}
bool stratify(constant Frame &f,uint id) {
    // Posed triangles also receive a complete local list every frame. In
    // local light, sample their own CDF rather than borrowing a neighbor's
    // lamp across a crease. Keep the one-shadow-ray budget in both cases.
    return f.info.w==10 && f.path.z && (id<f.counts.x || f.localColor>.75f);
}
// For these surfaces we know the entire local proposal, not just a sparse
// subset. Draw directly from its CDF. Mixing in another randomly chosen
// neighbor here would throw away the spatial and temporal stratification.
float unoccluded(constant Frame &f,Geometry g,Surface s,uint key) {
    Source l=sourceAt(f,g,s,key);
    if (all(l.flux==0)) return 0;
    Response b=sourceResponse(s,l);
    return luminance(abs(l.flux)*(b.diffuse+b.specular));
}
float4 stratifiedLight(constant Frame &f,Geometry g,Surface s,float xi) {
    float sum=0;
    // Cache the common case (eight static slots plus sun). Extra dynamic
    // slots are recomputed on demand, not truncated to the cache size.
    float masses[9];
    for (uint i=0;i<9+f.counts.z;i++) {
        uint key=sourceKey(f,g,s.id,i);
        float m=key==MISS ? 0 : unoccluded(f,g,s,key);
        if (i<9) masses[i]=m;
        sum+=m;
    }
    // A black set is a completed proposal (keyOf == MISS), not a request
    // to retry a random reservoir in walk().
    if (sum<=0) return float4(0,0,1,0);
    float x=xi*sum,cdf=0;
    for (uint i=0;i<9+f.counts.z;i++) {
        uint key=sourceKey(f,g,s.id,i);
        if (key==MISS) continue;
        float m=i<9 ? masses[i] : unoccluded(f,g,s,key);
        cdf+=m;
        if (x<cdf && m>0) return float4(key==SUN ? -1.0f : float(key+1),sum/m,1,m);
    }
    return 0;
}
void mergeReservoir(constant Frame &f,Geometry g,Surface s,thread float4 &r,float4 other,thread uint &rng) {
    uint k=keyOf(other);
    if (k==MISS || (k!=SUN && k>=f.counts.y+f.counts.z)) return;
    // Do not lock in a single unshadowed proposal for a dozen frames.
    // Visibility is tested only after reuse. Long runs of the same blocked
    // source followed by a rare high weight produced very visible speckles.
    float target=targetAt(f,g,s,k),m=min(other.z,1.0f);
    float incoming=target*other.y*m,sum=r.w*r.y*r.z+incoming;
    if (uniform01(rng)*sum<incoming) { r.x=other.x; r.w=target; }
    r.z+=m; r.y=sum/max(1e-7f,r.w*r.z);
}
Energy analytic(instance_acceleration_structure scene,constant Frame &f,Geometry g,Surface s,float4 reservoir,thread uint &rng,thread bool *posed=nullptr) {
    Energy out={float3(0),float3(0)};
    bool reuse=reservoir.z>0;
    for (uint i=0;i<(reuse ? 1 : 9+f.counts.z);i++) {
        uint k=reuse ? keyOf(reservoir) : sourceKey(f,g,s.id,i);
        if (k==MISS) continue;
        Source l=sourceAt(f,g,s,k);
        if (dot(s.n,l.wi)<=0 || !any(abs(l.flux)>.0001f)) continue;
        Response b=sourceResponse(s,l);
        rng=hash32(rng+11);
        float3 flux=l.flux*visibility(scene,f,g,s,l,rng,posed)*(reuse ? reservoir.y : 1);
        if (k!=SUN && f.style.x>=WONDERLAND && f.localColor<1 && any(abs(flux)>0)) {
            Light light=g.lights[k];
            float pattern=palettePattern(f,s.p-light.position.xyz,paletteGold(f,light,k));
            flux*=mix(pattern,1.f,localFocus(f));
        }
        if (k!=SUN && k>=f.counts.y && any(abs(flux)>0)) record(g,14);
        out.d+=b.diffuse*flux; out.s+=b.specular*flux;
    }
    return out;
}
float misPower(float a,float b) { return a*a/max(1e-16f,a*a+b*b); }
float3 emitted(constant Frame &f,Geometry g,Surface s) {
    device const Vertex *a=g.vertices+s.id*3;
    float3 e=a->layers ? s.glow : emission(a->emission)*(.35f+2.65f*s.albedo);
    return litEmission(f,a,e)+fixtureGlow(f,a,s.albedo);
}
// Hierarchical importance sampling. A sphere's projected importance is a
// proposal only; retain a power component for back-facing or near-field lights.
// This same branch law is evaluated bottom-up at independent BSDF hits.
float groupImportance(Fixture a,Surface s) {
    float3 d=a.sphere.xyz-s.p;
    float r=a.sphere.w,dist=max(length(d),.001f);
    float facing=saturate((dot(s.n,d)+r)/dist);
    return a.colorPower.w*(.06f+.94f*facing)/max(1.0f,dist*dist+r*r);
}
float leftProbability(Geometry g,Surface s,uint x,uint y) {
    Fixture a=g.tree[x-1],b=g.tree[y-1];
    float left=groupImportance(a,s),right=groupImportance(b,s);
    float prior=a.colorPower.w/max(.000001f,a.colorPower.w+b.colorPower.w);
    return clamp(mix(left/max(1e-20f,left+right),prior,.075f),.0001f,.9999f);
}
float fixtureDensity(constant Frame &f,Geometry g,Surface s,uint leaf) {
    float p=1/max(.000001f,g.tree[leaf-1].colorPower.w);
    uint ancestor=g.tree[leaf-1].links.z;
    while (ancestor) {
        uint4 links=g.tree[ancestor-1].links;
        float left=leftProbability(g,s,links.x,links.y);
        p*=links.x==leaf ? left : 1-left;
        leaf=ancestor; ancestor=links.z;
    }
    if (f.lighting.x && f.lighting.y) {
        float left=leftProbability(g,s,f.lighting.x,f.lighting.y);
        p*=leaf==f.lighting.x ? left : 1-left;
    }
    return p;
}
uint chooseFixture(constant Frame &f,Geometry g,Surface s,thread float &xi,thread float &probability) {
    uint2 children=f.lighting.xy;
    while (true) {
        uint id=max(children.x,children.y);
        if (all(children!=0)) {
            float p=leftProbability(g,s,children.x,children.y);
            bool left=xi<p;
            id=left ? children.x : children.y;
            probability*=left ? p : 1-p;
            xi=left ? xi/p : (xi-p)/(1-p);
        }
        uint4 links=g.tree[id-1].links;
        if (links.w) return id;
        children=links.xy;
    }
}
// Convert the area proposal to solid angle at the previous vertex. This same
// density is evaluated when a BSDF ray independently reaches an emitter.
float areaPdf(float3 e,float power,float d2,float cosine) {
    return luminance(e)*d2/max(.000001f,power*abs(cosine));
}
Energy directArea(instance_acceleration_structure scene,constant Frame &f,Geometry g,device const Area *areas,
                  Surface s,thread uint &rng,bool last) {
    Energy zero={float3(0),float3(0)};
    if (!f.path.w) return zero;
    float power=areas[f.path.w-1].cumulative;
    uint lo=0,hi=f.path.w-1;
    float xi=uniform01(rng),probability=1;
    if (f.style.x) {
        Fixture leaf=g.tree[chooseFixture(f,g,s,xi,probability)-1];
        lo=leaf.links.x; hi=lo+leaf.links.y-1; power=leaf.colorPower.w;
    }
    float x=power*xi;
    while (lo<hi) { uint mid=(lo+hi)/2; if (areas[mid].cumulative<x) lo=mid+1; else hi=mid; }
    uint id=areas[lo].triangle;
    device const Vertex *a=g.vertices+3*id;
    if (f.style.x && g.stats) {
        // Audit the sampled forward path against the independent reverse
        // walk through the selected triangle's actual parent pointers.
        float forward=probability/max(.000001f,power);
        float reverse=fixtureDensity(f,g,s,a->fixture);
        if (!isfinite(reverse) || abs(forward-reverse)>max(1e-12f,forward*.0001f)) record(g,33);
        record(g,34);
    }
    if (id==s.id) return zero;
    float u=sqrt(uniform01(rng)),v=uniform01(rng);
    float3 b=float3(1-u,u*(1-v),u*v);
    float3 delta=b.x*float3(a[0].p)+b.y*float3(a[1].p)+b.z*float3(a[2].p)-s.p;
    float dist=length(delta);
    if (dist<.25f || dot(s.n,delta)<=0) return zero;
    float3 wi=delta/dist;
    float4 tex=textureRGBA(g.pixels,g.images[a->diffuse],hitUV(a,b,f.eye.w),true);
    if (hole(tex.a,a->flags)) return zero;
    float3 e=emission(a->emission);
    float pdf=probability*areaPdf(e,power,dist*dist,dot(surfaceNormal(g.vertices,id,-wi),wi));
    Response brdf=evaluate(s,wi);
    float3 radiance=a->layers ? paintLayers(g,a,b,surfaceNormal(g.vertices,id,-wi),-wi,tex.rgb,0).glow :
                               e*(.35f+2.65f*clamp(tex.rgb*tex.rgb,.003f,.96f));
    Source l={wi,litEmission(f,a,radiance),dist};
    float3 energy=l.flux*visibility(scene,f,g,s,l,0)*(last ? 1 : misPower(pdf,brdf.pdf))/max(pdf,1e-8f);
    if (any(energy>0)) record(g,11);
    return {brdf.diffuse*energy,brdf.specular*energy};
}

// Short-lived world-space records at *secondary* diffuse receivers. There
// is no screen coordinate, albedo, baked input or final pixel color in a cell.
// A second independent payload describes a sampled continuation from that
// receiver to a third vertex (direction, proposal density, hit and radiance).
struct Cell {
    packed_float3 p;
    uint receiver;
    half4 irradiance, incoming;
    float4 rayPdf;
    uint endpoint, frame;
    float distance;
    uint normal;
};
static_assert(sizeof(Cell)==64,"radiance cell layout");
struct Cache {
    device const Cell *cells;
    device Cell *updates;
    device atomic_uint *owners;
    uint writer;
    device const Light *previous;
};
float lightChange(constant Frame &f,Geometry g,device const Light *before,Surface s);
// The two grids use disjoint slots. They elect from the same immutable
// candidates; the wide grid is a low-weight fallback, never a path source.
int3 voxel(float3 p,bool wide) { return int3(floor(p*(wide ? 1.f/24 : .125f))); }
uint cellSlot(Surface s,bool wide) {
    uint3 v=as_type<uint3>(voxel(s.p,wide));
    uint hash=hash32(s.id^(v.x*73856093u)^(v.y*19349663u)^(v.z*83492791u));
    return wide ? 65536u+(hash&16383u) : hash&65535u;
}
bool cacheable(constant Frame &f,Geometry g,Surface s) {
    device const Vertex *a=g.vertices+3*s.id;
    return s.id<f.counts.x && s.rough>.38f && s.metalness<.18f && !a->emission &&
           !(a->flags&(255|512|2048|4096|8192|16384|32768)) && !any(float2(a->scroll)!=0);
}
bool sameReceiver(constant Frame &f,Surface s,Cell c,bool wide) {
    if (c.receiver!=s.id+1 || f.info.z-c.frame>(f.recon.z ? 1u : wide ? 3u : 5u)) return false;
    if (!all(voxel(s.p,wide)==voxel(c.p,wide))) return false;
    float3 offset=s.p-float3(c.p);
    if (wide && abs(dot(offset,s.ng))>.32f) return false;
    return length(offset)<(wide ? 13 : 6) &&
           dot(s.n,unpack_unorm4x8_to_float(c.normal).xyz*2-1)>(wide ? .992f : .97f);
}
// Do not race a write against a lookup, or read a partly published path.
// Integrate elects one deterministic writer per slot. The subsequent dispatch
// is the *only* writer to the persistent table. Collisions just lose coverage.
kernel void publishCells(uint slot [[thread_position_in_grid]], device Cell *cells [[buffer(11)]],
    device const Cell *updates [[buffer(12)]],device atomic_uint *owners [[buffer(13)]]) {
    uint writer=atomic_load_explicit(owners+slot,memory_order_relaxed);
    if (writer!=MISS) cells[slot]=updates[writer];
}
// Replay the previous sampled direction, not the previous pixel. Check the
// complete segment in today's AS, including any newly interposed moving mesh.
// Keep the old proposal density but evaluate the receiving BRDF and fog here.
bool reconnect(instance_acceleration_structure scene,constant Frame &f,Geometry g,Surface s,Cell c,
               thread float3 &estimate) {
    if (!c.endpoint || f.info.z-c.frame>2u || distance(s.p,float3(c.p))>3 || c.rayPdf.w<1e-6f) return false;
    float3 wi=c.rayPdf.xyz;
    Response b=evaluate(s,wi);
    if (b.pdf<=0 || b.pdf>2*c.rayPdf.w) return false;
    float3 origin=s.p+.075f*s.ng;
    device const Vertex *a=g.vertices+3*s.id;
    float micro=1;
    if (a->relief && !(a->relief&NORMALS_ONLY)) micro=reliefEscape(g,a,s.ng,s.p,wi,origin);
    Hit h=closest(scene,f,g,origin,wi,c.distance+4,true);
    reliefHit(f,g,h,wi,false);
    if (h.id+1!=c.endpoint || abs(h.distance-c.distance)>3) return false;
    float3 scatter;
    float tr=fogAlong(f,g,origin,wi,h.distance,scatter);
    estimate=micro*tr*(b.diffuse+b.specular)*float3(c.incoming.rgb)/c.rayPdf.w;
    return true;
}
struct VirtualHit {
    float3 previous;
    float distance;
    uint key, oldKey;
};
// For a locally planar mirror the virtual image lies behind the primary on
// the view ray. Reflect *motion* of the secondary in that plane as well. A
// moving object has a different previous triangle even when the mirror does not.
VirtualHit reflectedHit(constant Frame &f,Geometry g,Surface s,Hit h,float3 endpoint,float3 origin) {
    float3 previous=origin-s.wo*h.distance,oldEnd=endpoint;
    uint key=h.id==MISS ? MISS : h.id+1,oldKey=key;
    if (h.id!=MISS && h.id>=f.counts.x && !f.options.z) {
        device const Vertex *a=g.vertices+3*h.id;
        float3 old=h.w.x*float3(a[0].previous)+h.w.y*float3(a[1].previous)+h.w.z*float3(a[2].previous);
        oldKey=a->previousID;
        oldEnd=old;
    }
    // Deforming water can itself be in the posed BLAS. Compute the motion
    // of the virtual image from the difference of two reflected segments,
    // including the previous wave normal. Do not follow GGX sampling jitter.
    float3 oldN=s.n;
    if (!f.options.z && (s.id>=f.counts.x || s.ior>0)) {
        device const Vertex *a=g.vertices+3*s.id;
        float3 n=cross(float3(a[1].previous)-float3(a->previous),float3(a[2].previous)-float3(a->previous));
        if (dot(n,n)>1e-8f) {
            oldN=normalize(n)*sign(dot(n,s.ng));
            if (a->flags&2048) {
                float2 wave=sin(origin.xy*float2(.062f,.091f)+f.lastEye.w*float2(1.7f,-1.3f));
                oldN=normalize(oldN+float3(wave*.045f,0));
            }
        } else oldKey=0;
    }
    previous+=reflect(oldEnd-origin,oldN)-reflect(endpoint-s.p,s.n);
    return {previous,h.distance,key,oldKey};
}
// Track contributions separated by the first scattering lobe. Diffuse history
// can then be demodulated by the primary albedo without blurring specular detail.
Energy walk(instance_acceleration_structure scene,constant Frame &f,Geometry g,device const Area *areas,
            Surface s,float4 reservoir,thread uint &rng,bool disoccluded,float3 xi,
            Cache cache,float3 oldPrimary,thread VirtualHit &image,thread uint &shadow) {
    Energy out={float3(0),float3(0)};
    float3 betaD=1,betaS=0;
    float hitWeight=1;
    bool inside=false,water=false;
    bool throughInterface=f.info.w==10 && f.path.z && s.ior>0;
    // Frosted ice still traces GGX reflection. Its broad dielectric lobe
    // uses receiver history: selecting a virtual mirror point only on the
    // occasional specular draw would repeatedly discard a valid history.
    bool mirror=f.recon.x && (s.ior>0 ? f.recon.y!=0 :
                s.metalness>.48f && s.rough<.32f && xi.x<specProbability(s));
    Cell update={};
    uint slot=MISS,coarse=MISS;
    bool reusePath=false;
    float3 replay=0,receiverD=0,receiverS=0;
    for (uint depth=0;depth<=f.path.x;depth++) {
        device const Vertex *source=g.vertices+3*s.id;
        // The live primary adds deterministic layer radiance *after* filtering.
        // Reference, reflected and indirect rays see it here, once per hit.
        bool defer=!depth && f.info.w!=11 && nativeGlow(source);
        if (source->layers&UNLIT_STACK) {
            float3 glow=defer ? float3(0) : litEmission(f,source,s.glow)*hitWeight;
            if (!depth) out.s+=glow;
            else { out.d+=betaD*glow; out.s+=betaS*glow; }
            break;
        }
        bool last=depth==f.path.x;
        bool first=!depth && f.info.w==10 && f.path.z;
        float3 wi;
        float pdf=0;
        if (s.ior>0) {
            if (last) break;
            // Treat a single water surface as an interface. Paired boundaries
            // restore the external IOR; a grazing internal ray reflects.
            float eta=inside ? s.ior : 1/s.ior;
            float r0=(s.ior-1)/(s.ior+1);
            float F=mix(r0*r0,1.0f,fresnel5(dot(s.wo,s.n)));
            wi=refract(-s.wo,s.n,eta);
            if (dot(wi,wi)<.5f || (first ? xi.x : uniform01(rng))<F) wi=reflect(-s.wo,s.n);
            else {
                if (!depth) mirror=false;
                float3 tint=mix(float3(.98f),sqrt(s.albedo),s.ior<1.4f ? .21f : .12f);
                betaS*=tint; betaD*=tint; inside=!inside; water=inside && s.ior<1.4f; record(g,10);
            }
            if (!depth) { betaS=betaD; betaD=0; }
        } else {
            // Realtime uses one shadow ray per resampled discrete light set.
            // Reference explicitly visits that set at every scattering event.
            // Seed a new view with the full local set on its first surface.
            // Newly uncovered pixels need the same clean initialization as
            // a camera cut. A reflection/refraction through a smooth first
            // interface also gets very little spatial filtering. Evaluate
            // the whole local set at that hit, not a random light behind glass.
            bool explicitSet=(!depth && f.path.z && f.options.x && disoccluded) || (depth==1 && throughInterface);
            float4 r=depth || explicitSet ? float4(0) : reservoir;
            if (f.path.y && !r.z && !explicitSet) r=freshReservoir(f,g,s,rng);
            bool posed=false;
            Energy directLight=analytic(scene,f,g,s,r,rng,&posed);
            // A change of *which light we sampled* is not a shadow event.
            // Keep a blocker bit only for a dominant discrete primary source.
            if (!depth && !mirror && f.recon.x && r.z && r.y<1.4f && keyOf(r)!=MISS)
                shadow=(keyOf(r)==SUN ? 0x7fffffffu : keyOf(r)+1)|(posed ? 0x80000000u : 0u);
            Energy area=directArea(scene,f,g,areas,s,rng,last);
            float3 self=defer ? float3(0) : emitted(f,g,s)*hitWeight;
            // Use the fitted residual to estimate what we did not trace.
            // Charging it at every hit duplicates light between bounces.
            float residual=last ? 1.f : 1-localFocus(f);
            float3 diffuse=directLight.d+area.d+s.albedo*(1-s.metalness)*indirectFloor(f)*(.8f*s.cavity*residual);
            float3 specular=directLight.s+area.s+self;
            if (!depth) lightCharacter(f,source,s.wo,s.n,s.albedo,diffuse,specular);
            if (depth==1 && f.recon.x && cacheable(f,g,s)) {
                slot=cellSlot(s,false);
                if (f.style.x) coarse=cellSlot(s,true);
                float3 fresh=max(float3(0),(directLight.d+area.d)/s.albedo);
                float3 mean=min(fresh,8.0f);
                float count=1;
                if (f.info.z && f.recon.z!=1) {
                    Cell old=cache.cells[slot];
                    bool wide=!sameReceiver(f,s,old,false);
                    if (wide && coarse!=MISS) old=cache.cells[coarse];
                    if (!wide || (coarse!=MISS && sameReceiver(f,s,old,true))) {
                        // Under motion require a fresh, locally consistent
                        // receiver. Don't replay an out-of-date third vertex.
                        float change=f.recon.z ? lightChange(f,g,cache.previous,s) : 0;
                        if (change<.14f) {
                            record(g,24);
                            if (wide) record(g,32);
                            count=min(wide ? 2.f : f.recon.z ? 4.f : 8.f,1+float(old.irradiance.w));
                            float3 prior=float3(old.irradiance.rgb);
                            if (wide) prior=min(prior,.16f+fresh*1.35f);
                            mean=mix(prior,mean,1/count);
                            diffuse+=(mean-fresh)*s.albedo*(wide ? .26f : .60f);
                            if (!last && !wide && !f.recon.z) reusePath=reconnect(scene,f,g,s,old,replay);
                        }
                    }
                }
                update.p=s.p; update.receiver=s.id+1; update.frame=f.info.z;
                update.normal=pack_float_to_unorm4x8(float4(s.n*.5f+.5f,1));
                update.irradiance=half4(float4(mean,count));
                receiverD=betaD; receiverS=betaS;
            }
            if (!depth) { out.d+=diffuse; out.s+=specular; }
            else {
                float3 light=diffuse+specular;
                float3 d=betaD*light,sp=betaS*light;
                if (depth==2 && slot!=MISS && cacheable(f,g,s)) {
                    update.endpoint=s.id+1; update.incoming=half4(float4(clamp(light,0.0f,8.0f),1));
                    // Replace a fraction of just this term, never add a second
                    // copy of the bounce. Still trace the full fresh tail.
                    if (reusePath) {
                        d=mix(d,receiverD*replay,.35f); sp=mix(sp,receiverS*replay,.35f);
                        record(g,25);
                    }
                }
                out.d+=d; out.s+=sp;
            }
            if (last) break;
            wi=scatter(s,rng,xi,first);
            Response b=evaluate(s,wi);
            pdf=b.pdf;
            if (pdf<1e-8f) break;
            if (!depth) { betaD=b.diffuse/pdf; betaS=b.specular/pdf; }
            else { float3 mult=(b.diffuse+b.specular)/pdf; betaD*=mult; betaS*=mult; }
        }
        if (depth>=2) {
            float p=clamp(max3((betaD+betaS).x,(betaD+betaS).y,(betaD+betaS).z),.08f,.95f);
            if (uniform01(rng)>=p) break;
            betaD/=p; betaS/=p;
        }
        float3 origin=s.p+sign(dot(wi,s.ng))*.075f*s.ng;
        if (source->relief && !(source->relief&NORMALS_ONLY)) {
            float micro=reliefEscape(g,source,s.ng,s.p,wi,origin);
            if (!micro) break;
            betaD*=micro; betaS*=micro;
        }
        Hit h=closest(scene,f,g,origin,wi,32768,true);
        reliefHit(f,g,h,wi,false);
        record(g,8); if (depth>0) record(g,9);
        if (!depth && mirror) image=reflectedHit(f,g,s,h,origin+h.distance*wi,oldPrimary);
        if (depth==1 && slot!=MISS) { update.rayPdf=float4(wi,pdf); update.distance=h.distance; }
        float3 scatter;
        float3 trans=fogAlong(f,g,origin,wi,h.distance,scatter);
        if (water) {
            float3 attenuation=exp(-float3(.004f,.0018f,.001f)*h.distance);
            scatter+=trans*(1-attenuation)*float3(.015f,.046f,.06f); trans*=attenuation;
        }
        out.d+=betaD*scatter; out.s+=betaS*scatter; betaD*=trans; betaS*=trans;
        if (h.id==MISS) {
            float3 sky=skylight(f,environment(scene,f,g,wi));
            out.d+=betaD*sky; out.s+=betaS*sky; break;
        }
        hitWeight=1;
        device const Vertex *endpoint=g.vertices+3*h.id;
        if (pdf>0 && endpoint->emission && f.path.w) {
            float density=f.style.x ? fixtureDensity(f,g,s,endpoint->fixture) : 1/areas[f.path.w-1].cumulative;
            float cosLight=abs(dot(surfaceNormal(g.vertices,h.id,-wi),wi));
            float3 segment=origin+h.distance*wi-s.p;
            float d2=f.style.x || source->relief ? dot(segment,segment) : h.distance*h.distance;
            float proposal=density*areaPdf(emission(endpoint->emission),1,d2,cosLight);
            hitWeight=misPower(pdf,proposal);
        }
        s=surfaceAtHit(f,g,h,origin+h.distance*wi,-wi);
    }
    if (slot!=MISS && cache.writer!=MISS) {
        cache.updates[cache.writer]=update;
        atomic_fetch_min_explicit(cache.owners+slot,cache.writer,memory_order_relaxed);
        if (coarse!=MISS) atomic_fetch_min_explicit(cache.owners+coarse,cache.writer,memory_order_relaxed);
    }
    return out;
}
// Only the opt-in headless survey compiles the per-triangle counters. The
// detail pass supersedes the smaller lighting grid, never count both grids.
void recordCamera(constant Frame &f,Geometry g,Hit h,ReliefResult result,bool detail) {
    if (result==TracedRelief) record(g,detail ? 36 : 35);
#ifdef ALICE_SURFACE_AUDIT
    if (g.stats && f.info.w==10 && (detail || all(f.info.xy==f.viewport.zw))) {
        uint face=h.id==MISS ? f.counts.x+1 : min(h.id,f.counts.x);
        record(g,37+3*face+uint(result));
    }
#endif
}
struct Primary { float4 position,base,motion; float2 uv; };
Primary camera(instance_acceleration_structure scene,constant Frame &f,Geometry g,float3 direction) {
    record(g,7);
    Hit h=closest(scene,f,g,f.eye.xyz,direction,32768,true);
    float4 grad;
    ReliefResult result=refineCameraHit(f,g,h,direction,f.info.xy,grad);
    recordCamera(f,g,h,result,false);
    if (h.id==MISS) return {float4(0),float4(0),float4(0),float2(0)};
    float3 p=f.eye.xyz+h.distance*direction;
    device const Vertex *a=g.vertices+3*h.id;
    float3 old=h.w.x*float3(a[0].previous)+h.w.y*float3(a[1].previous)+h.w.z*float3(a[2].previous);
    if (a->relief) old=p;
    float2 uv=hitUV(a,h.w,f.eye.w);
    float4 color=cameraColor(g,g.images[a->diffuse],uv,grad);
    return {float4(p,h.id+1),color,float4(old,(a->flags&512) ? a->previousID : h.id+1),fract(uv)};
}
// All writes for a pixel are local. Spatial reuse reads only *completed*
// proposals from this dispatch; temporal reuse reads the previous ping-pong.
kernel void preparePaths(uint2 gid [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    device const Vertex *v [[buffer(1)]],instance_acceleration_structure scene [[buffer(2)]],
    device const uint4 *images [[buffer(3)]],device const uchar4 *pixels [[buffer(4)]],
    device const Light *lights [[buffer(5)]],device const List *lists [[buffer(6)]],device atomic_uint *stats [[buffer(8)]],
    device const LayerSet *layers [[buffer(9)]],device const Medium *volumes [[buffer(10)]],
    device const uchar4 *relief [[buffer(15)]],
    texture2d<float,access::read_write> world [[texture(0)]],texture2d<float,access::read_write> base [[texture(2)]],
    texture2d<float,access::read_write> uv [[texture(3)]],texture2d<float,access::read_write> motion [[texture(6)]],
    texture2d<float,access::write> fresh [[texture(12)]]) {
    Geometry g={v,images,pixels,lights,lists,f.options.y ? stats : nullptr,layers,volumes,relief};
    Primary a;
    if (f.info.w==9) {
        a.position=world.read(gid); a.base=base.read(gid); a.uv=uv.read(gid).xy;
    } else {
        a=camera(scene,f,g,primaryDirection(f,gid,f.jitter.xy));
        world.write(a.position,gid); base.write(a.base,gid); motion.write(a.motion,gid);
        uv.write(float4(a.uv,0,1),gid);
    }
    float4 r=0;
    if (a.position.w && f.path.y) {
        uint rng=hash32(gid.x+gid.y*f.info.x+f.sequence.x*0xf0f0f0fu);
        Surface s=materialAt(f,g,uint(a.position.w)-1,a.position.xyz,normalize(f.eye.xyz-a.position.xyz),a.base.rgb,a.uv,f.info.w==9 ? 0 : a.base.w*16);
        if (!s.ior) r=stratify(f,s.id) ? stratifiedLight(f,g,s,lightPhase(gid,f.sequence.x))
                                       : freshReservoir(f,g,s,rng);
    }
    fresh.write(r,gid);
}
float2 project(float4 c) { return .5f*(c.xy/max(.00001f,c.w)+1); }
float3 bounded(float3 x,float limit) {
    if (!all(isfinite(x))) return 0;
    x=max(x,0.0f); return x*min(1.0f,limit/max(1e-6f,luminance(x)));
}
// A noisy sample is not a lighting event. Measure the change in incident
// illumination from the two actual source sets at this particular receiver.
float3 dynamicFlux(constant Frame &f,device const Light *lights,uint count,Surface s) {
    float3 sum=0;
    for (uint i=0;i<count;i++) {
        Light l=lights[i];
        float3 delta=l.position.xyz-s.p;
        float d2=max(dot(delta,delta),1.0f);
        float cosine=saturate(dot(s.n,delta)*rsqrt(d2));
        float3 energy=l.color.rgb*clamp(l.position.w*117.647f/d2,-4.0f,4.0f)*cosine;
        float focus=localFocus(f);
        if (focus>0) energy=mix(energy,effectLight(f,l,s,delta,d2)*mix(cosine,1.f,l.direction.y),focus);
        sum+=energy;
    }
    return sum;
}
float changedFixture(constant Frame &f,Geometry g,Surface s) {
    float influence=0;
    for (uint j=0;j<f.lighting.z;j++) {
        Change event=g.changes[j];
        float4 b=event.sphere;
        influence=max(influence,event.strength*(1-smoothstep(.15f,.95f,distance(b.xyz,s.p)/b.w)));
    }
    return influence;
}
float lightChange(constant Frame &f,Geometry g,device const Light *before,Surface s) {
    if (!f.info.z) return 0;
    float event=changedFixture(f,g,s);
    if (!f.recon.z || f.recon.z==3) return event;
    float3 a=dynamicFlux(f,before+f.counts.y,f.recon.w,s);
    float3 b=dynamicFlux(f,g.lights+f.counts.y,f.counts.z,s);
    float change=length(a-b)/(.07f+max(length(a),length(b)));
    return max(event,smoothstep(.025f,.38f,change));
}
float2 hitParams(uint2 guide) { return float2(as_type<half2>(guide.y)); }
// Gather the specular signal at its own previous location, not the primary
// surface's motion vector. Validate both the reflector and its virtual object.
float virtualHistory(constant Frame &f,VirtualHit hit,float receiver,texture2d<uint,access::read> hits,
                     texture2d<float,access::read> world,texture2d<float,access::read> spec,
                     texture2d<float,access::read> moments,thread float4 &past,thread float4 &stats) {
    past=0; stats.yw=0;
    float4 clip=f.previous*float4(hit.previous,1);
    if (!hit.oldKey || !receiver || clip.w<=0) return 0;
    float2 at=project(clip)*float2(f.info.xy)-.5f-f.jitter.zw;
    if (any(at < -1) || any(at>=float2(f.info.xy))) return 0;
    float2 sub=fract(at);
    float sum=0;
    for (int k=0;k<4;k++) {
        uint2 tap=uint2(int2(floor(at))+int2(k&1,k>>1));
        float w=(k&1 ? sub.x : 1-sub.x)*(k&2 ? sub.y : 1-sub.y);
        if (w<.001f || any(tap>=f.info.xy)) continue;
        uint2 prev=hits.read(tap).xy;
        if (world.read(tap).w!=receiver || prev.x!=hit.oldKey) continue;
        if (hitParams(prev).x<=0 || abs(hitParams(prev).x-hit.distance)>max(3.0f,.18f*hit.distance)) continue;
        past+=w*spec.read(tap); stats.yw+=w*moments.read(tap).yw; sum+=w;
    }
    return sum;
}
// Feed adaptive draws from a disjoint stream: enabling a second sample in
// one tile must not repeat tomorrow's base draw or shift the rest of the film.
bool additionalPath(constant Frame &f,uint2 gid,Surface s,float confidence,float4 moments,float change) {
    if (!f.recon.y || !f.path.x) return false;
    if (s.ior>0) return true;
    float2 variance=moments.zw/max(confidence,.001f);
    float2 mean=moments.xy/max(confidence,.001f);
    bool exposed=confidence<.5f || change>.25f;
    bool noisy=any(variance>6*(mean+float2(.08f,.012f))*(mean+float2(.08f,.012f)));
    // Spend one additional disjoint draw in a rotating subset of noisy
    // glossy tiles. Not a blanket spp increase, and never in fixed-spp runs.
    bool glossy=f.style.x && s.rough<.43f && variance.y>1.8f*(mean.y+.018f)*(mean.y+.018f);
    uint tile=hash32((gid.x>>2)+65536u*(gid.y>>2));
    if (glossy && ((tile+f.info.z)&3u)==0) return true;
    return (exposed || noisy) && ((tile+f.info.z)&(exposed ? 3u : 7u))==0;
}
kernel void integratePaths(uint2 gid [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    device const Vertex *v [[buffer(1)]],instance_acceleration_structure scene [[buffer(2)]],
    device const uint4 *images [[buffer(3)]],device const uchar4 *pixels [[buffer(4)]],
    device const Light *lights [[buffer(5)]],device const List *lists [[buffer(6)]],
    device const Area *areas [[buffer(7)]],device atomic_uint *stats [[buffer(8)]],
    device const LayerSet *layers [[buffer(9)]],device const Medium *volumes [[buffer(10)]],
    device const uchar4 *relief [[buffer(15)]],
    texture2d<float,access::read> world [[texture(0)]],texture2d<float,access::write> history [[texture(1)]],
    texture2d<float,access::read> base [[texture(2)]],texture2d<float,access::read> uv [[texture(3)]],
    texture2d<float,access::read> lastWorld [[texture(4)]],texture2d<float,access::read> lastLight [[texture(5)]],
    texture2d<float,access::read> motion [[texture(6)]],texture2d<float,access::read> lastMoments [[texture(7)]],
    texture2d<float,access::write> moments [[texture(8)]],texture2d<float,access::read> lastSpec [[texture(10)]],
    texture2d<float,access::write> specular [[texture(11)]],texture2d<float,access::read> fresh [[texture(12)]],
    texture2d<float,access::read> prior [[texture(13)]],texture2d<float,access::write> next [[texture(14)]],
    texture2d<uint,access::read> lastHits [[texture(22)]],texture2d<uint,access::write> hits [[texture(23)]],
    device const Cell *cells [[buffer(11)]],device Cell *updates [[buffer(12)]],device atomic_uint *owners [[buffer(13)]],
    device const Light *previousLights [[buffer(14)]],device const Fixture *tree [[buffer(16)]],
    device const Change *changes [[buffer(17)]]) {
    Geometry g={v,images,pixels,lights,lists,f.options.y ? stats : nullptr,layers,volumes,relief,tree,changes};
    bool reference=f.info.w==11;
    uint pixel=gid.x+gid.y*f.info.x;
    uint rng=hash32(pixel+f.sequence.x*0x85ebca6bu);
    Primary first={world.read(gid),base.read(gid),motion.read(gid),uv.read(gid).xy};
    // Held poses in the hidden noise replay have zero motion, including actors.
    float4 pos=first.position,old=f.options.z ? pos : first.motion;
    uint id=pos.w ? uint(pos.w)-1 : MISS;
    float4 r=fresh.read(gid),pastD=0,pastS=0,pastStats=0;
    float confidence=0,roughAgreement=1;
    uint oldShadow=0;
    float3 albedo=clamp(first.base.rgb*first.base.rgb,.003f,.96f);
    Surface surface={};
    if (id!=MISS) {
        surface=materialAt(f,g,id,pos.xyz,normalize(f.eye.xyz-pos.xyz),first.base.rgb,first.uv,f.info.w==9 ? 0 : first.base.w*16,&albedo,
                           reference ? cameraGradient(f,v+3*id,pos.xyz,normalize(pos.xyz-f.eye.xyz),f.info.xy) : float4(0));
        // GGX is the entire BRDF of a polished conductor: don't waste 7%
        // of its paths on a diffuse proposal and lose the reflected track.
        surface.pureSpecular=f.recon.x && surface.metalness==1 && surface.rough<.32f;
        float4 clip=f.previous*float4(old.xyz,1);
        if (!reference && f.info.z && f.options.x && old.w && clip.w>0 && (f.path.y || f.path.z)) {
            float2 at=project(clip)*float2(f.info.xy)-.5f-f.jitter.zw,sub=fract(at);
            float tolerance=clamp(2.5f*clip.w/float(f.info.y),1.0f,8.0f);
            // A subpixel offset can travel many units along a receding
            // plane. Expand the footprint only for an exact static triangle;
            // keep the pose checks and cap the admissible depth change.
            if (id<f.counts.x) {
                float incidence=abs(dot(surface.ng,surface.wo));
                tolerance=max(tolerance,min(.06f*clip.w,tolerance/max(.05f,incidence)));
            }
            float best=0; uint2 nearest=0;
            for (int k=0;k<4;k++) {
                uint2 tap=uint2(int2(floor(at))+int2(k&1,k>>1));
                float w=(k&1 ? sub.x : 1-sub.x)*(k&2 ? sub.y : 1-sub.y);
                if (w<.001f || any(tap>=f.info.xy)) continue;
                float4 before=lastWorld.read(tap);
                if (before.w!=old.w || distance(before.xyz,old.xyz)>tolerance) continue;
                pastD+=lastLight.read(tap)*w; pastS+=lastSpec.read(tap)*w; pastStats+=lastMoments.read(tap)*w;
                confidence+=w;
                if (best<w) { best=w; nearest=tap; }
            }
            if (f.recon.x && best>.25f) {
                uint2 guide=lastHits.read(nearest).xy;
                if (f.eye.w!=f.lastEye.w && hitParams(guide).x<0) oldShadow=guide.x;
                if (f.style.x) roughAgreement=1-smoothstep(.075f,.28f,abs(hitParams(guide).y-surface.rough));
            }
            if (confidence>.15f && r.z && f.sequence.z && !stratify(f,id)) {
                mergeReservoir(f,g,surface,r,prior.read(nearest),rng); record(g,12);
            }
        }
        if (r.z && !stratify(f,id)) {
            for (int j=0;j<3;j++) {
                uint2 tap=uint2(int2(gid)+int2(int(uniform01(rng)*9)-4,int(uniform01(rng)*9)-4));
                if (any(tap>=f.info.xy) || all(tap==gid)) continue;
                float4 other=world.read(tap);
                if (other.w!=pos.w || distance(other.xyz,pos.xyz)>18) continue;
                mergeReservoir(f,g,surface,r,fresh.read(tap),rng); record(g,13);
            }
        }
    }
    next.write(r,gid);
    float3 diffuse=0,spec=0;
    float visibleSource=0;
    float change=id==MISS ? 0 : lightChange(f,g,previousLights,surface);
    bool unlit=id!=MISS && (v[3*id].layers&UNLIT_STACK);
    bool extra=id!=MISS && !unlit && additionalPath(f,gid,surface,confidence,pastStats,change);
    bool split=extra && surface.ior>0;
    if (extra) record(g,26);
    uint samples=f.counts.w+uint(extra);
    VirtualHit image={};
    uint shadow=0;
    Cache cache={cells,updates,owners,MISS,previousLights};
    if (f.recon.x && (gid.x%2+2*(gid.y%2))==(f.info.z&3u))
        cache.writer=gid.x/2+(gid.y/2)*((f.info.x+1)/2);
    for (uint i=0;i<samples;i++) {
        // Sample numbers are independent of frame grouping in reference mode.
        uint index=f.sequence.x+(i==f.counts.w ? 0x7f4a7c15u : i);
        uint seed=hash32(pixel+0x9e3779b9u*(index+1));
        float2 offset=f.jitter.xy;
        if (reference) offset=fract(float2(.754877666f,.569840296f)*float((f.sequence.x+i)%65536u+1))-.5f;
        float3 dir=primaryDirection(f,gid,offset);
        Primary a=first;
        if (i && reference) a=camera(scene,f,g,dir);
        if (a.position.w) {
            Surface s=surface;
            if (i && reference) s=materialAt(f,g,uint(a.position.w)-1,a.position.xyz,-dir,a.base.rgb,a.uv,a.base.w*16,
                nullptr,cameraGradient(f,v+3*(uint(a.position.w)-1),a.position.xyz,dir,f.info.xy));
            float4 proposal=i ? float4(0) : r;
            if (i && f.path.y && !s.ior && stratify(f,s.id))
                proposal=stratifiedLight(f,g,s,lightPhase(gid,index));
            float3 xi=primarySample(pixel,index);
            float weight=1;
            if (split) {
                // Resolve both sides of the first smooth interface instead
                // of waiting dozens of frames for a rare Fresnel reflection.
                float r=(s.ior-1)/(s.ior+1);
                float F=mix(r*r,1.0f,fresnel5(dot(s.wo,s.n)));
                xi.x=i ? 1 : 0; weight=i ? 1-F : F;
            }
            VirtualHit hit={};
            uint blocker=0;
            if (i) cache.writer=MISS;
            Energy light=walk(scene,f,g,areas,s,proposal,seed,confidence<=.15f,xi,cache,old.xyz,hit,blocker);
            if (!i) { image=hit; shadow=blocker; }
            if (f.recon.x && s.ior>0) {
                // Use D for transmission on dielectrics. Never convolve the
                // reflection with the background visible through the sheet.
                float r=(s.ior-1)/(s.ior+1);
                if (xi.x>=mix(r*r,1.0f,fresnel5(dot(s.wo,s.n)))) {
                    light.d=light.s; light.s=0;
                }
            }
            float3 medium;
            float t=fogAlong(f,g,f.eye.xyz,dir,distance(a.position.xyz,f.eye.xyz),medium);
            float3 d=light.d*t,sp=light.s*t+medium;
            if (f.fog.w>0) {
                float x=distance(a.position.xyz,f.eye.xyz)/f.fog.w;
                float trans=exp(-2.2f*x*x);
                d*=trans; sp=sp*trans+(1-trans)*f.fog.rgb*f.fog.rgb;
            }
            if (reference && f.style.x) {
                float3 source=emitted(f,g,s)*t;
                visibleSource+=smoothstep(.12f,.96f,peakRGB(source));
            }
            diffuse+=weight*bounded(d,reference ? 65504.0f : 5.0f);
            spec+=weight*bounded(sp,reference ? 65504.0f : 6.0f);
        } else {
            float3 medium;
            float t=fogAlong(f,g,f.eye.xyz,dir,32768,medium);
            spec+=t*skylight(f,environment(scene,f,g,dir))+medium;
        }
    }
    if (!split) { diffuse/=float(samples); spec/=float(samples); }
    if (reference) {
        // Arithmetic mean in linear float32. Never reproject or spatially filter a reference.
        float4 value=float4(diffuse+spec,f.style.x ? visibleSource/float(samples) : 1);
        if (f.sequence.y) value=mix(value,lastLight.read(gid),float(f.sequence.y)/float(f.sequence.y+f.counts.w));
        history.write(value,gid); return;
    }
    if (!(f.recon.x && surface.ior>0)) diffuse/=albedo;
    float2 l=float2(luminance(diffuse),luminance(spec));
    float4 m=float4(l,0,0);
    float2 count=1;
    // Animated emission is already deterministic. Do not retain an old UV
    // phase in either temporal history or filter it into the metal frame.
    if (unlit) confidence=0;
    if (f.recon.x) {
        if (shadow && (shadow^oldShadow)==0x80000000u) {
            // Confirm a possible event without the soft-shadow random offset.
            // Otherwise a stationary penumbra would reset itself every frame.
            uint key=shadow&0x7fffffffu;
            Source l=sourceAt(f,g,surface,key==0x7fffffffu ? SUN : key-1);
            bool posed=false;
            visibility(scene,f,g,surface,l,0,&posed);
            shadow=key|(posed ? 0x80000000u : 0u);
            if (shadow!=oldShadow) { change=1; record(g,28); }
        }
        hits.write(uint4(shadow ? shadow : image.key,as_type<uint>(half2(shadow ? -1.0f : image.distance,surface.rough)),0,0),gid);
        float specConfidence=confidence;
        if (image.key && f.info.z) {
            specConfidence=virtualHistory(f,image,old.w,lastHits,lastWorld,lastSpec,lastMoments,pastS,pastStats);
            record(g,21);
            if (specConfidence>.15f) {
                record(g,20);
                if (image.key!=MISS && image.key>f.counts.x) record(g,22);
            }
        }
        float2 certainty=float2(confidence,specConfidence);
        float2 denom=max(certainty,.001f);
        pastD/=denom.x; pastS/=denom.y; pastStats/=denom.xyxy;
        float2 rel=pastStats.zw/(pastStats.xy*pastStats.xy+float2(.01f,.0002f));
        float2 cap=mix(float2(24,16),float2(56,40),saturate(rel));
        if (id>=f.counts.x) cap=min(cap,float2(9,6));
        if (surface.ior>0 && f.eye.w!=f.lastEye.w) cap=min(cap,float2(7,8));
        // Accumulate less at grazing view changes, on uncertain coverage,
        // and for old specular hits on animated meshes. Keep both lobe
        // counters independent even for a newly uncovered reflection.
        float travel=distance(f.eye.xyz,f.lastEye.xyz)/max(1.0f,distance(f.eye.xyz,pos.xyz));
        cap.y=mix(cap.y,6.0f,saturate(travel*(image.key ? 4 : 20)));
        // Mortar and glossy bevels can share an ID but not a highlight.
        cap.y=mix(1.f,cap.y,roughAgreement);
        if (image.key!=MISS && image.key>f.counts.x) cap.y=min(cap.y,10.0f);
        cap*=mix(.45f,1.0f,certainty);
        cap=1+(max(cap,1.0f)-1)*(1-change)*(1-change);
        if (change>.99f) record(g,23);
        count=select(float2(1),min(cap,float2(pastD.w,pastS.w)+1),certainty>.15f);
        float2 alpha=1/count,delta=l-pastStats.xy;
        m=float4(mix(pastStats.xy,l,alpha),(1-alpha)*(pastStats.zw+alpha*delta*delta));
        diffuse=mix(pastD.rgb,diffuse,alpha.x); spec=mix(pastS.rgb,spec,alpha.y);
    } else if (confidence>.15f && f.path.z) {
        pastD/=confidence; pastS/=confidence; pastStats/=confidence;
        // A single bright Monte Carlo draw is not evidence of disocclusion.
        // Resetting to two frames on every outlier both biased the running
        // mean and made specular glints crawl even on a stationary floor.
        float2 delta=l-pastStats.xy;
        float2 cap=float2(id>=f.counts.x ? 9 : 24, id>=f.counts.x ? 5 : 14);
        cap*=mix(.5f,1.0f,confidence);
        count=min(cap,float2(pastD.w,pastS.w)+1);
        float2 alpha=1/count;
        m=float4(pastStats.xy+alpha*delta,(1-alpha)*(pastStats.zw+alpha*delta*delta));
        diffuse=mix(pastD.rgb,diffuse,alpha.x); spec=mix(pastS.rgb,spec,alpha.y);
    }
    if (id!=MISS && f.options.y && !(gid.x%4) && !(gid.y%4)) {
        record(g,5);
        if (count.x>1) { record(g,4); if (id>=f.counts.x) record(g,6); }
    }
    history.write(float4(diffuse,count.x),gid); specular.write(float4(spec,count.y),gid);
    moments.write(m,gid);
}

// Spatial weights are computed in world space, not from final RGB. Adjacent
// triangles can share illumination on the same material, but silhouettes,
// creases, disjoint sheets and lighting across actor boundaries cannot.
struct Guide { float4 pos; float3 ng; float radius; uint material,flags,emitter; };
Guide guide(constant Frame &f,device const Vertex *v,float4 pos) {
    uint id=uint(pos.w)-1;
    float3 toEye=f.eye.xyz-pos.xyz;
    float r=max(.06f,2*length(toEye)/float(f.info.y));
    return {pos,surfaceNormal(v,id,toEye),r,v[3*id].diffuse,v[3*id].flags,v[3*id].emission};
}
float support(device const Vertex *v,Guide a,float4 other,float span) {
    if (!other.w) return 0;
    if (other.w==a.pos.w) {
        if (!v[3*(uint(a.pos.w)-1)].relief) return 1;
        // Don't average the entire joint and its raised lip into one flat color.
        float jump=abs(dot(a.ng,other.xyz-a.pos.xyz));
        // Bilateral reconstruction has only four light samples. Keep a
        // minimum coverage across a subpixel step, not a nearest-tap switch.
        float k=span==2.5f ? 1.6f : 5.f;
        return 1/(1+k*jump*jump/max(.06f,a.radius*a.radius));
    }
    uint j=uint(other.w)-1;
    device const Vertex *b=v+3*j;
    if (b->layers!=v[3*(uint(a.pos.w)-1)].layers || b->diffuse!=a.material || ((a.flags^b->flags)&(512|2048|4096)) || b->emission!=a.emitter) return 0;
    float3 d=other.xyz-a.pos.xyz;
    float dist=length(d);
    if (dist>span*a.radius || abs(dot(a.ng,d))>a.radius*.35f+.24f*dist) return 0;
    float cosTheta=abs(dot(a.ng,surfaceNormal(v,j,a.ng)));
    return smoothstep(.56f,.96f,cosTheta);
}
bool sharpLobe(Guide a) { return a.emitter || (a.flags&(2048|4096)) || (a.flags>>24)<72; }
// A virtual silhouette need not be a silhouette of the primary geometry.
// Compare the actual sampled roughness as well as virtual IDs and distances.
float lobeSupport(uint2 a,uint2 b) {
    float2 x=hitParams(a),y=hitParams(b);
    if (x.x<0) a.x=0;
    if (y.x<0) b.x=0;
    if (a.x && b.x && (a.x!=b.x || abs(x.x-y.x)>max(4.0f,.2f*x.x))) return 0;
    if (a.x!=b.x) return .15f;
    return 1-smoothstep(.04f,.28f,abs(x.y-y.y));
}
// First pass, compact 5x5 support. Average illumination before testing its
// contrast. Rejecting individual samples by their brightness preserves the
// very black/white salt-and-pepper noise we need to remove. The alpha channel
// estimates the residual uncertainty of each lobe for the second pass.
kernel void prefilterPaths(uint2 gid [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    device const Vertex *v [[buffer(1)]],texture2d<float,access::read> world [[texture(0)]],
    texture2d<float,access::read> history [[texture(1)]],texture2d<float,access::read> specular [[texture(11)]],
    texture2d<float,access::read> moments [[texture(8)]],texture2d<float,access::write> smoothD [[texture(3)]],
    texture2d<float,access::write> smoothS [[texture(12)]],texture2d<uint,access::read> hits [[texture(23)]]) {
    float4 pos=world.read(gid),h=history.read(gid),s=specular.read(gid);
    float3 d=h.rgb,sp=s.rgb;
    float2 variance=0;
    if (pos.w && !(v[3*(uint(pos.w)-1)].layers&UNLIT_STACK)) {
        Guide a=guide(f,v,pos);
        float2 sum=1;
        float2 center=moments.read(gid).xy;
        float2 mean=center,square=center*center;
        bool sharp=sharpLobe(a);
        uint2 hit=f.recon.x ? hits.read(gid).xy : uint2(0);
        for (int y=-2;y<=2;y++) for (int x=-2;x<=2;x++) {
            if (!x && !y) continue;
            uint2 tap=uint2(int2(gid)+int2(x,y));
            if (any(tap>=f.info.xy)) continue;
            float w=support(v,a,world.read(tap),4);
            if (!w) continue;
            float dist=float(x*x+y*y);
            float2 k=w/(1+float2(.26f,sharp ? 3.5f : .32f)*dist);
            if (f.recon.x) {
                if (a.flags&(2048|4096)) k.x=w/(1+2*dist);
                k.y*=lobeSupport(hit,hits.read(tap).xy);
            }
            float2 lum=moments.read(tap).xy;
            mean+=k*lum; square+=k*lum*lum; sum+=k;
            d+=k.x*history.read(tap).rgb; sp+=k.y*specular.read(tap).rgb;
        }
        mean/=sum;
        variance=max(float2(0),square/sum-mean*mean)/sum;
        d/=sum.x; sp/=sum.y;
    }
    smoothD.write(float4(d,variance.x),gid); smoothS.write(float4(sp,variance.y),gid);
}
// Second scale. New pixels have no reliable temporal moments. Reconstruct
// these preferentially from *mature* neighbors on the same surface; never
// write a spatially blurred estimate back into the temporal accumulator.
kernel void repairPaths(uint2 gid [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    device const Vertex *v [[buffer(1)]],device atomic_uint *stats [[buffer(8)]],
    texture2d<float,access::read> world [[texture(0)]],texture2d<float,access::read> history [[texture(1)]],
    texture2d<float,access::read> spec [[texture(11)]],texture2d<float,access::read> smoothD [[texture(3)]],
    texture2d<float,access::read> smoothS [[texture(12)]],texture2d<uint,access::read> hits [[texture(23)]],
    texture2d<float,access::write> waveD [[texture(24)]],texture2d<float,access::write> waveS [[texture(25)]]) {
    float4 pos=world.read(gid),d=smoothD.read(gid),sp=smoothS.read(gid);
    if (pos.w && !(v[3*(uint(pos.w)-1)].layers&UNLIT_STACK)) {
        Guide a=guide(f,v,pos);
        uint2 hit=hits.read(gid).xy;
        float2 n=float2(history.read(gid).w,spec.read(gid).w);
        float2 deficit=saturate((5-n)*.25f);
        float2 center=float2(luminance(d.rgb),luminance(sp.rgb));
        float2 sum=1,var=float2(d.w,sp.w);
        bool sheet=a.flags&(2048|4096);
        bool repaired=false;
        float2 radius=float2(sheet ? .06f : .52f,sharpLobe(a) ? .075f : .48f);
        for (int y=-1;y<=1;y++) for (int x=-1;x<=1;x++) {
            if (!x && !y) continue;
            uint2 tap=uint2(int2(gid)+int2(x,y)*2);
            if (any(tap>=f.info.xy)) continue;
            float w=support(v,a,world.read(tap),5);
            if (!w) continue;
            float4 b=smoothD.read(tap),c=smoothS.read(tap);
            float2 delta=float2(luminance(b.rgb),luminance(c.rgb))-center;
            float2 noise=float2(.0001f,.000006f)+4*(var+float2(b.w,c.w));
            float2 k=w*radius*noise/(noise+delta*delta)/(1+.3f*float(x*x+y*y));
            k.y*=lobeSupport(hit,hits.read(tap).xy);
            if (any(deficit>0)) {
                float2 trusted=saturate((float2(history.read(tap).w,spec.read(tap).w)-n)*.2f);
                repaired|=any(k*trusted*deficit>.01f);
                k*=1+3*deficit*trusted;
            }
            d.rgb+=k.x*b.rgb; sp.rgb+=k.y*c.rgb; sum+=k;
        }
        d.rgb/=sum.x; sp.rgb/=sum.y;
        d.w/=sqrt(sum.x); sp.w/=sqrt(sum.y);
        if (repaired && f.options.y) atomic_fetch_add_explicit(stats+27,1u,memory_order_relaxed);
    }
    waveD.write(d,gid); waveS.write(sp,gid);
}
float4 displayColor(float3 result) {
    result=max(result,0.0f);
    result=result*(1+result*.12f)/(1+result*.65f);
    return float4(sqrt(saturate(result)),1);
}
// Reconstruct only the unlit, static texture, never a delayed copy of
// lighting, actors, reflections or UI. A cubic footprint avoids the repeated
// bilinear softening of fine lines as the camera moves across the pixel grid.
float4 cubicWeights(float t) {
    float u=1-t;
    constexpr float slope=.70f;
    return float4(-slope*t*u*u,1-t*t*((3-slope)-(2-slope)*t),
                  1-u*u*((3-slope)-(2-slope)*u),-slope*u*t*t);
}
float3 stableTexture(constant Frame &f,device const Vertex *v,float4 pos,float3 tex,uint2 gid,
                     texture2d<uint,access::read> previous,texture2d<uint,access::write> current,
                     device atomic_uint *stats) {
    if (current.get_width()<=1) return tex;
    uint key=uint(pos.w);
    if (key && key<=f.counts.x) {
        device const Vertex *a=v+3*(key-1);
        if ((a->flags&(255|512|2048|4096|16384|32768)) || any(float2(a->scroll)!=0)) key=0;
    } else key=0;
    bool audit=f.options.y && !(gid.x%4) && !(gid.y%4);
    if (key && audit) atomic_fetch_add_explicit(stats+18,1u,memory_order_relaxed);
    if (key && f.info.z) {
        float4 clip=f.previous*float4(pos.xyz,1);
        float2 extent=float2(previous.get_width(),previous.get_height());
        float2 at=project(clip)*extent-.5f;
        if (clip.w>0 && all(abs(at-float2(gid))<=.01f)) {
            // Ease out when motion stops. Below half weight even a one-code
            // difference converges to the current texel after quantization.
            uint2 old=previous.read(gid).xy;
            if (old.y==key) tex=mix(tex,unpack_unorm4x8_to_float(old.x).rgb,.25f);
        } else if (clip.w>0 && all(at>=1) && all(at<extent-2)) {
            float4 wx=cubicWeights(fract(at.x)),wy=cubicWeights(fract(at.y));
            float3 prior=0;
            bool valid=true;
            // Reject the whole footprint at disocclusions, actor edges,
            // UV seams and triangle boundaries, including negative lobes.
            for (int j=0;j<4;j++) for (int i=0;i<4;i++) {
                uint2 tap=uint2(floor(at))+uint2(i,j)-1;
                uint2 old=previous.read(tap).xy;
                valid=valid && old.y==key;
                prior+=wx[i]*wy[j]*unpack_unorm4x8_to_float(old.x).rgb;
            }
            if (valid) {
                // Subpixel mortar may change coverage within a single plane.
                // A pure pan sees exactly the same ray after reprojection.
                // Permit a wider coverage range only there; a translating
                // eye can expose a different part of a relief cavity.
                bool turning=f.style.y==2 && v[3*(key-1)].relief && distance(f.lastEye.xyz,f.eye.xyz)<.015f;
                float range=turning ? .36f : .10f;
                tex=saturate(tex+(turning ? .78f : .70f)*clamp(prior-tex,-range,range));
                if (audit) atomic_fetch_add_explicit(stats+19,1u,memory_order_relaxed);
            }
        }
    }
    current.write(uint4(pack_float_to_unorm4x8(float4(tex,1)),key,0,0),gid);
    return tex;
}
// Filtering estimates illumination. Deterministic masks and alpha covers are
// evaluated at the actual visible hit, after reconstruction and before display.
float3 visibleGlow(constant Frame &f,Geometry g,float3 p,float3 glow) {
    float3 dir=p-f.eye.xyz,scatter;
    float d=length(dir),t=fogAlong(f,g,f.eye.xyz,dir/max(.0001f,d),d,scatter);
    if (f.fog.w>0) { float x=d/f.fog.w; t*=exp(-2.2f*x*x); }
    return glow*t;
}
// Store full scene radiance until the lens pass. Alpha is a deterministic,
// distance-attenuated visible-source mask, NOT brightness or a noisy path sample.
float4 cameraFilm(constant Frame &f,float3 radiance,float mask) {
    return f.style.x ? float4(clamp(radiance,0.f,65504.f),saturate(mask)) : displayColor(radiance);
}
float sourceMask(constant Frame &f,Geometry g,device const Vertex *a,float3 p,float3 albedo,float3 layer) {
    if (!f.style.x) return 0;
    float3 e=layer;
    if (!nativeGlow(a)) {
        if (!a->emission && a->fixture!=LAMP) return 0;
        e=litEmission(f,a,emission(a->emission)*(.35f+2.65f*albedo))+fixtureGlow(f,a,albedo);
    }
    if (!any(e>0)) return 0;
    return smoothstep(.12f,.96f,peakRGB(visibleGlow(f,g,p,e)));
}
kernel void filterPaths(uint2 gid [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    device const uint4 *images [[buffer(3)]],device const uchar4 *pixels [[buffer(4)]],
    device const LayerSet *layers [[buffer(9)]],device const Medium *volumes [[buffer(10)]],
    device const uchar4 *relief [[buffer(15)]],
    device const Vertex *v [[buffer(1)]],texture2d<float,access::read> world [[texture(0)]],
    texture2d<float,access::read> history [[texture(1)]],texture2d<float,access::read> base [[texture(2)]],
    texture2d<float,access::read> motion [[texture(6)]],texture2d<float,access::read> specular [[texture(11)]],
    texture2d<float,access::write> radiance [[texture(15)]],texture2d<float,access::write> depth [[texture(16)]],
    texture2d<float,access::write> velocity [[texture(17)]],texture2d<float,access::write> gloss [[texture(18)]],
    texture2d<uint,access::read> priorTex [[texture(20)]],texture2d<uint,access::write> nextTex [[texture(21)]],
    device atomic_uint *stats [[buffer(8)]],texture2d<uint,access::read> hits [[texture(23)]]) {
    float4 pos=world.read(gid),h=history.read(gid);
    float3 result=h.rgb;
    float mask=h.w;
    if (f.info.w!=11) {
        float4 s=specular.read(gid);
        float3 diffuse=h.rgb,spec=s.rgb;
        if (pos.w && f.path.z && !(v[3*(uint(pos.w)-1)].layers&UNLIT_STACK)) {
            Guide a=guide(f,v,pos);
            float2 center=float2(luminance(diffuse),luminance(spec));
            float2 total=1;
            bool sharp=sharpLobe(a);
            uint2 hit=f.recon.x ? hits.read(gid).xy : uint2(0);
            // Dilated taps of the already filtered estimate. At a real shadow
            // edge the difference is large compared to the residual variance.
            for (int y=-1;y<=1;y++) for (int x=-1;x<=1;x++) {
                if (!x && !y) continue;
                uint2 tap=uint2(int2(gid)+int2(x,y)*(f.recon.x ? 4 : 3));
                if (any(tap>=f.info.xy)) continue;
                float w=support(v,a,world.read(tap),6);
                if (!w) continue;
                float4 d=history.read(tap),sp=specular.read(tap);
                float2 delta=float2(luminance(d.rgb),luminance(sp.rgb))-center;
                float2 noise=float2(.0003f,.000012f)+6*float2(h.w+d.w,s.w+sp.w);
                float2 k=w*noise/(noise+delta*delta)/(1+.35f*float(x*x+y*y));
                if (sharp) k.y=0;
                else if (f.recon.x) k.y*=lobeSupport(hit,hits.read(tap).xy);
                if (f.recon.x && (a.flags&(2048|4096))) k.x=0;
                diffuse+=k.x*d.rgb; spec+=k.y*sp.rgb; total+=k;
            }
            diffuse/=total.x; spec/=total.y;
        }
        if (depth.get_width()!=f.info.x || depth.get_height()!=f.info.y) {
            radiance.write(float4(diffuse,1),gid); gloss.write(float4(spec,1),gid);
            return;
        }
        float3 tex=stableTexture(f,v,pos,base.read(gid).rgb,gid,priorTex,nextTex,stats);
        bool sheet=f.recon.x && pos.w && (v[3*(uint(pos.w)-1)].flags&(2048|4096));
        float3 albedo=clamp(tex*tex,.003f,.96f),glow=0;
        Geometry g={v,images,pixels,nullptr,nullptr,nullptr,layers,volumes,relief};
        if (pos.w) {
            uint id=uint(pos.w)-1;
            device const Vertex *a=v+3*id;
            if (a->layers) {
                float3 wo=normalize(f.eye.xyz-pos.xyz);
                float4 grad=cameraGradient(f,a,pos.xyz,-wo,f.info.xy);
                Paint paint=paintLayers(g,a,coordinates(a,pos.xyz),surfaceNormal(v,id,wo),wo,tex,
                                        f.info.w==9 ? 0 : base.read(gid).w*16,grad);
                albedo=paint.albedo;
                glow=litEmission(f,a,paint.glow);
            }
            if (nativeGlow(a)) glow+=fixtureGlow(f,a,albedo);
            mask=sourceMask(f,g,a,pos.xyz,albedo,glow);
        } else mask=0;
        if (any(glow>0)) glow=visibleGlow(f,g,pos.xyz,glow);
        result=diffuse*(sheet ? float3(1) : albedo)+spec+glow;
    }
    float z=1; float2 mv=0;
    if (pos.w) {
        float4 clip=f.vp*float4(pos.xyz,1);
        z=saturate(.5f+.5f*clip.z/max(clip.w,1e-6f));
        float4 old=motion.read(gid);
        float4 last=f.previous*float4(old.xyz,1);
        if (f.info.z && old.w && last.w>0) mv=(project(last)-project(clip))*float2(f.info.xy);
    }
    radiance.write(cameraFilm(f,result,mask),gid);
    depth.write(float4(z),gid); velocity.write(float4(mv,0,0),gid);
}
// Only multibounce lighting is allowed to be coarse. Trace an unjittered
// primary per drawable pixel for coverage, depth and albedo, then gather
// demodulated illumination from the low-rate path grid. No raster color or
// lightmaps are involved, including for hits absent from that grid.
kernel void resolveDetail(uint2 gid [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    device const Vertex *v [[buffer(1)]],instance_acceleration_structure scene [[buffer(2)]],
    device const uint4 *images [[buffer(3)]],device const uchar4 *pixels [[buffer(4)]],
    device const Light *lights [[buffer(5)]],device const List *lists [[buffer(6)]],device atomic_uint *stats [[buffer(8)]],
    device const LayerSet *layers [[buffer(9)]],device const Medium *volumes [[buffer(10)]],
    device const uchar4 *relief [[buffer(15)]],
    texture2d<float,access::read> world [[texture(0)]],texture2d<float,access::read> diffuse [[texture(15)]],
    texture2d<float,access::write> depth [[texture(16)]],texture2d<float,access::read> specular [[texture(18)]],
    texture2d<float,access::write> output [[texture(19)]],
    texture2d<uint,access::read> priorTex [[texture(20)]],texture2d<uint,access::write> nextTex [[texture(21)]]) {
    Geometry g={v,images,pixels,lights,lists,f.options.y ? stats : nullptr,layers,volumes,relief};
    record(g,16);
    float2 pixel=float2(gid)+.5f;
    float3 dir=filmRay(f,pixel,f.viewport.zw);
    Hit hit=closest(scene,f,g,f.eye.xyz,dir,32768,true);
    float4 grad;
    ReliefResult result=refineCameraHit(f,g,hit,dir,f.viewport.zw,grad);
    recordCamera(f,g,hit,result,true);
    float z=1,mask=0;
    float3 color;
    if (hit.id==MISS) {
        if (nextTex.get_width()>1) nextTex.write(uint4(0),gid);
        float3 medium;
        float t=fogAlong(f,g,f.eye.xyz,dir,32768,medium);
        color=t*skylight(f,environment(scene,f,g,dir))+medium;
    } else {
        device const Vertex *a=v+3*hit.id;
        float3 p=f.eye.xyz+dir*hit.distance;
        float4 clip=f.vp*float4(p,1);
        z=saturate(.5f+.5f*clip.z/max(clip.w,1e-6f));
        float2 uv=hitUV(a,hit.w,f.eye.w);
        float4 tex=cameraColor(g,g.images[a->diffuse],uv,grad);
        tex.rgb=stableTexture(f,v,float4(p,hit.id+1),tex.rgb,gid,priorTex,nextTex,stats);
        float3 albedo=clamp(tex.rgb*tex.rgb,.003f,.96f);
        Guide center=guide(f,v,float4(p,hit.id+1));
        float2 at=pixel*float2(f.info.xy)/float2(f.viewport.zw)-.5f;
        float2 frac=fract(at);
        float sum=0;
        float3 d=0,sp=0;
        for (int i=0;i<4;i++) {
            uint2 q=uint2(clamp(int2(floor(at))+int2(i&1,i>>1),int2(0),int2(f.info.xy)-1));
            float w=support(v,center,world.read(q),2.5f);
            w*=(i&1 ? frac.x : 1-frac.x)*(i&2 ? frac.y : 1-frac.y);
            d+=w*diffuse.read(q).rgb; sp+=w*specular.read(q).rgb; sum+=w;
        }
        bool sheet=f.recon.x && (a->flags&(2048|4096));
        bool unlit=a->layers&UNLIT_STACK;
        Paint paint={albedo,float3(0)};
        if (a->layers) paint=paintLayers(g,a,hit.w,center.ng,-dir,tex.rgb,tex.w*16,grad);
        paint.glow=litEmission(f,a,paint.glow)+fixtureGlow(f,a,paint.albedo);
        mask=sourceMask(f,g,a,p,paint.albedo,paint.glow);
        // A lantern strut may have just a sliver of support from a single
        // noisy light texel. Blend toward the same deterministic, shadowed
        // fallback as a missed strut instead of normalizing a near-zero tap.
        bool strut=f.style.x==WONDERLAND && a->fixture==LAMP && !a->layers && !a->emission;
        float supportWeight=unlit ? 0.f : strut ? smoothstep(.08f,.96f,sum) : float(sum>.001f);
        float3 filtered=0;
        if (supportWeight>0) {
            filtered=(d*(sheet ? float3(1) : paint.albedo)+sp)/sum;
            if (nativeGlow(a)) filtered+=visibleGlow(f,g,p,paint.glow);
        }
        color=filtered;
        if (supportWeight<1) {
            // A thin object may have no low-resolution sample at all. Give
            // it stable local direct light rather than bleeding a backdrop
            // into a face, an arm, a fence or a lamp.
            if (unlit) color=paint.glow;
            else {
                record(g,17);
                Surface s=materialAt(f,g,hit.id,p,-dir,tex.rgb,uv,tex.w*16,nullptr,grad);
                uint seed=hash32(hit.id+1);
                Energy directLight=analytic(scene,f,g,s,float4(0),seed);
                lightCharacter(f,a,s.wo,s.n,s.albedo,directLight.d,directLight.s);
                color=directLight.d+directLight.s+emitted(f,g,s)+s.albedo*(1-s.metalness)*indirectFloor(f)*(.8f*s.cavity);
            }
            float3 medium;
            float t=fogAlong(f,g,f.eye.xyz,dir,hit.distance,medium);
            color=color*t+medium;
            if (f.fog.w>0) {
                float x=hit.distance/f.fog.w;
                color=mix(f.fog.rgb*f.fog.rgb,color,exp(-2.2f*x*x));
            }
            color=mix(color,filtered,supportWeight);
        }
    }
    output.write(cameraFilm(f,color,mask),gid); depth.write(float4(z),gid);
}
struct Resolved { float4 color [[color(0)]]; float depth [[depth(any)]]; };
vertex float4 resolveVS(uint id [[vertex_id]]) {
    return float4(float2((id<<1)&2,id&2)*2-1,0,1);
}
// Use the already stabilized, *unlit* primary texture to distinguish fine
// material detail from fluctuations in indirect light. No new history, no
// negative mip bias and no sharpened values fed back into reconstruction.
struct MaterialDetail { float4 slope; float mean, detail; };
float paintY(texture2d<uint,access::read> base,uint2 q) {
    return luminance(unpack_unorm4x8_to_float(base.read(q).x).rgb);
}
MaterialDetail inspectMaterial(texture2d<uint,access::read> base,uint2 q,uint2 size) {
    uint2 lo=max(q,1u)-1,hi=min(q+1,size-1);
    float a=paintY(base,q);
    float4 slope=float4(paintY(base,uint2(lo.x,q.y)),paintY(base,uint2(hi.x,q.y)),
                        paintY(base,uint2(q.x,lo.y)),paintY(base,uint2(q.x,hi.y)))-a;
    lo=max(q,2u)-2; hi=min(q+2,size-1);
    float outer=.25f*(paintY(base,lo)+paintY(base,hi)+paintY(base,uint2(lo.x,hi.y))+paintY(base,uint2(hi.x,lo.y)));
    float nearMean=a+dot(slope,float4(.25f));
    return {slope,.5f*(a+nearMean),a-mix(nearMean,outer,.55f)};
}
// Display-referred luma only. Reuse the corner AA taps for illumination
// and to reject texture features hidden by fog, reflections or overlays.
float4 finishScene(texture2d<float> image,float2 uv,float2 stepUV,bool aa,float strength,MaterialDetail paint) {
    constexpr sampler linearFilter(coord::normalized,filter::linear,address::clamp_to_edge);
    float4 color=image.sample(linearFilter,uv);
    if (!aa && strength<=0) return color;
    float2 dx=float2(stepUV.x,0),dy=float2(0,stepUV.y);
    float3 l=image.sample(linearFilter,uv-dx).rgb,r=image.sample(linearFilter,uv+dx).rgb;
    float3 u=image.sample(linearFilter,uv-dy).rgb,d=image.sample(linearFilter,uv+dy).rgb;
    float y=luminance(color.rgb);
    float4 diff=float4(luminance(l),luminance(r),luminance(u),luminance(d))-y;
    float contrast=max(max(abs(diff.x),abs(diff.y)),max(abs(diff.z),abs(diff.w)));
    float blend=0;
    if (aa) {
        float2 bias=float2(diff.x+diff.y,diff.z+diff.w);
        float corner=saturate(min(abs(bias.x),abs(bias.y))/max(.001f,contrast));
        if (bias.x*bias.y>0) {
            blend=corner*smoothstep(.04f,.16f,contrast);
            color.rgb=mix(color.rgb,.25f*(l+r+u+d),.45f*blend);
        }
    }
    if (strength>0) {
        float detail,gate,limit;
        if (paint.mean>=0) {
            // Vary the boost with local illumination, not the instantaneous
            // lighting residual. Require the visible gradient to agree with
            // the paint. A specular glint over flat paint contributes nothing.
            float local=y+dot(diff,float4(.125f));
            float exposure=clamp(local/max(.16f,paint.mean),0.0f,1.20f);
            float energy=dot(paint.slope,paint.slope);
            float match=dot(diff,paint.slope)/(.00032f+exposure*energy);
            gate=.50f*smoothstep(.04f,.46f,match);
            detail=exposure*paint.detail;
            // A limit driven by the brightest *lit* neighbor flickers when
            // the stochastic light sample changes. Use material contrast.
            limit=min(.054f,.46f*exposure*sqrt(energy));
        } else {
            // No tracked paint (legacy enhanced, hybrid or scaled output).
            float2 a=1.5f*(dx+dy),b=1.5f*(dx-dy);
            float3 outer=image.sample(linearFilter,uv+a).rgb+image.sample(linearFilter,uv-a).rgb+
                         image.sample(linearFilter,uv+b).rgb+image.sample(linearFilter,uv-b).rgb;
            detail=mix(-dot(diff,float4(.25f)),y-.25f*luminance(outer),.60f);
            gate=.80f*smoothstep(.006f,.036f,contrast);
            limit=min(.054f,.72f*contrast);
        }
        // Bound both overshoot and undershoot; leave lamps, silhouettes
        // and antialiased stair steps alone.
        float gain=gate*(1-blend)*(1-smoothstep(.12f,.40f,contrast));
        float lift=strength*gain*clamp(.90f*detail,-limit,limit);
        color.rgb=saturate(color.rgb+lift);
    }
    return color;
}
kernel void sharpenPrimary(uint2 gid [[thread_position_in_grid]],constant uint4 &rect [[buffer(0)]],
                           constant float &strength [[buffer(1)]],texture2d<float> image [[texture(0)]],
                           texture2d<float,access::write> output [[texture(1)]]) {
    float2 stepUV=1.0f/float2(rect.zw);
    output.write(finishScene(image,(float2(gid)+.5f)*stepUV,stepUV,false,strength,MaterialDetail{0,-1,0}),gid+rect.xy);
}
fragment Resolved resolvePS(float4 p [[position]],constant Frame &f [[buffer(0)]],
                             constant float &strength [[buffer(1)]],texture2d<float> image [[texture(0)]],
                             texture2d<float> depth [[texture(1)]],texture2d<uint,access::read> base [[texture(2)]]) {
    constexpr sampler nearestFilter(coord::normalized,filter::nearest,address::clamp_to_edge);
    float2 uv=(p.xy-float2(f.viewport.xy))/float2(f.viewport.zw);
    bool aa=f.info.w==10 && f.path.z && image.get_width()==f.viewport.z &&
            image.get_height()==f.viewport.w && depth.get_width()==f.viewport.z;
    MaterialDetail paint={0,-1,0};
    if (strength>0 && base.get_width()>1 && base.get_width()==f.viewport.z && base.get_height()==f.viewport.w)
        paint=inspectMaterial(base,uint2(p.xy)-f.viewport.xy,f.viewport.zw);
    float4 color=finishScene(image,uv,1.0f/float2(f.viewport.zw),aa,strength,paint);
    return {color,depth.sample(nearestFilter,uv).r};
}
