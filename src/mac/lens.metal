
// Deterministic local single scattering, not screen-space rays pointed at
// bright pixels. Integrate clipped chords in world units. Test a representative
// light segment in each half against both BLASes, including animated blockers.
struct Accent { float4 sphere,params,source,pixie; };
float rangeAt(constant Frame &f,float2 uv,float z) {
    if (z>=1) return 32768;
    float4 p=f.inverse*float4(uv*2-1,2*z-1,1);
    return min(32768.0f,length(p.xyz)/max(1e-6f,p.w));
}
kernel void scatterAir(uint2 gid [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    device const Vertex *v [[buffer(1)]],instance_acceleration_structure scene [[buffer(2)]],
    device const uint4 *images [[buffer(3)]],device const uchar4 *pixels [[buffer(4)]],
    device const Accent *accents [[buffer(18)]],texture2d<float,access::read> depth [[texture(0)]],
    texture2d<float,access::write> air [[texture(1)]]) {
    uint2 size=uint2(depth.get_width(),depth.get_height());
    uint2 sample=min(gid*3+1,size-1);
    float2 uv=(float2(sample)+.5f)/float2(size);
    float3 d=filmRay(f,float2(sample)+.5f,size);
    float stop=rangeAt(f,uv,depth.read(sample).x);
    Geometry g={v,images,pixels,nullptr,nullptr,nullptr};
    float3 l=0;
    float focus=localFocus(f);
    for (uint j=0;j<f.lighting.w;j++) {
        Accent a=accents[j];
        float3 delta=a.sphere.xyz-f.eye.xyz;
        float t=dot(d,delta),r=a.sphere.w*mix(1.f,.85f,focus);
        float slab=r*r-dot(delta-t*d,delta-t*d);
        if (slab<=0 || t+r<=0 || t-r>=stop) continue;
        float reach=sqrt(slab),lo=max(.5f,t-reach),hi=min(stop,t+reach);
        if (hi<=lo) continue;
        float span=.5f*(hi-lo);
        bool effect=a.params.z<0;
        bool gold=a.params.z>0;
        // Negative marks a game effect, never a lantern. Only a positive
        // housing radius identifies real glass. Share the surface light's hue.
        // The atmospheric pass has its own power in params.y. It needs
        // only the unit-peak hue, not a second application of map energy.
        float3 tint=a.source.rgb/max(.001f,peakRGB(a.source.rgb));
        tint*=tint;
        float power=effect ? .026f : .011f*.46f;
        if (!effect && a.source.w==0) {
            // Neutral fill points light the room without a luminous fog bank.
            power*=smoothstep(.25f,.60f,lampChroma(a.source.rgb));
        }
        if (focus<1) {
            bool warm=gold || effect;
            tint=mix(lantern(f,warm),tint,focus);
            power=mix(f.style.z==2 && !warm ? .021f : .011f,power,focus);
        }
        if (power==0) continue;
        // A camera inside a lamp's scattering sphere otherwise sees a veil
        // across the whole frame. Fade only that lamp's air, not its light.
        power*=mix(1.f,smoothstep(0.f,1.f,dot(delta,delta)/(r*r)),focus);
        for (int k=0;k<2;k++) {
            float3 dir=delta-d*(lo+span*(.5f+k));
            float len=length(dir);
            // One blocked sample shadows half the chord. A lantern's thin
            // ribs must not project that hard silhouette through the mist.
            float stopShort=a.source.w>0 ? 0 : (a.params.w>0 ? 11 : 4);
            Hit blocker=closest(scene,f,g,a.sphere.xyz-dir,dir/max(.001f,len),
                                len-stopShort,false,false,{a.source.w,1,LAMP});
            if (blocker.id!=MISS) continue;
            float m=0;
            for (int i=0;i<3;i++) {
                float3 rel=-delta+d*(lo+span*(k+(i+.5f)/3));
                float3 q=rel/r;
                float r2=dot(q,q),h=saturate(1-r2);
                float density=h*h/(.069f+r2);
                if (effect || (focus>=1 && a.source.w==0)) { m+=density; continue; }
                float3 axis=rel*rsqrt(5+dot(rel,rel));
                float strands=.5f+.5f*cos(17*axis.x+12*axis.y+a.params.x);
                float shaft=smoothstep(.42f,.96f,-axis.z)*(.3f+strands*strands);
                float housing=.62f+shaft*1.52f;
                float shape=a.source.w>0 ? housing : 1.f;
                if (focus<1) shape=mix(housing*palettePattern(f,rel,gold),shape,focus);
                m+=density*shape;
            }
            l+=blocker.transmission*tint*(power*a.params.y*m*(span/(3*r)));
        }
    }
    air.write(float4(min(.34f,l)*(f.style.x==FILMIC ? .43f : 1.f),stop),gid);
}
// Fireflies move in world space around the lantern glass. They
// continue while off screen and freeze with Reference's scene clock. Depth test
// against the native ray hit, not the low-resolution illumination grid.
struct Mote { float4 clip [[position]]; float4 color; float2 st, glyph; };
float phaseOf(uint k) { return float(hash32(k)>>8)/16777216.0f; }
// Common projected diameter and power for the moving spark and the patch of
// glass it colors. Work in viewport pixels even with a smaller film target.
float2 pixieProfile(constant Frame &f,Accent a,float z) {
    float diameter=clamp(2800.f/max(1.f,z),2.f,80.f)*float(f.viewport.w)/640;
    float power=localFocus(f)*a.params.y*(1-smoothstep(380.f,700.f,z));
    return float2(diameter,power);
}
vertex Mote moteVS(uint corner [[vertex_id]],uint i [[instance_id]],
                   constant Frame &f [[buffer(0)]],device const Accent &a [[buffer(1)]]) {
    float t=f.eye.w,phase=a.params.x;
    float2 uv=float2((0x32u>>corner)&1u,(0x2cu>>corner)&1u)*2-1;
    if (a.params.w<0) {
        // Garden seal only. No orbital track around a lamp or a character.
        float3 p=a.sphere.xyz+64*float3(uv.x,0,uv.y);
        float4 clip=f.vp*float4(p,1);
        clip.y=-clip.y; clip.z=.5f*(clip.z+clip.w);
        float z=(f.vp*float4(a.sphere.xyz,1)).w;
        float fade=smoothstep(48.f,120.f,z)*(1-smoothstep(570.f,920.f,z));
        float strength=-a.params.w*a.params.y*.31f*fade;
        return {clip,float4(lantern(f,true)*strength,strength),uv,float2(-1,phase+t*.38f)};
    }
    float scale=float(f.viewport.w)/640;
    if (a.pixie.w>0 && i==0) {
        // The game adds the sharp sprite after the lens. Give that same
        // moving source a compact pink halo in HDR, not a second point light.
        float4 clip=f.vp*float4(a.pixie.xyz,1);
        float2 spark=pixieProfile(f,a,clip.w);
        float intensity=spark.y;
        clip.y=-clip.y; clip.z=.5f*(clip.z+clip.w);
        clip.xy+=uv*clip.w*spark.x/float2(f.viewport.zw);
        return {clip,float4(float3(1,.006f,.70f)*intensity,intensity),uv,float2(1,0)};
    }
    // Use stable indices even if the lantern's original pixie expires.
    // Three independent slow drifts, not one rotating formation.
    uint fly=i-uint(a.pixie.w>0);
    float seed=phaseOf(fly+15),rot=phaseOf(fly+54);
    float angle=phase+float(fly)*2.0944f+t*(.24f+.19f*seed)+.28f*sin(t*.71f+rot*11);
    float radius=a.source.w*(1.34f+.21f*sin(t*.57f+rot*15));
    float3 offset=radius*float3(cos(angle),sin(angle),.66f*sin(t*(.48f+rot*.33f)+seed*14+phase));
    float4 clip=f.vp*float4(a.sphere.xyz+offset,1);
    float twinkle=.63f+.37f*sin(phase+rot*42+t*(1.1f+.54f*seed));
    float size=clamp(280/max(1.0f,clip.w),.36f,1.3f)*(.58f+.73f*rot);
    float fade=smoothstep(16.0f,90.0f,clip.w)*(1-smoothstep(315.f,570.f,clip.w));
    float intensity=twinkle*fade*a.params.y*1.35f*sqrt(size);
    // Metal rasterization inverts Y relative to our linear camera image.
    clip.y=-clip.y; clip.z=.5f*(clip.z+clip.w);
    clip.xy+=uv*clip.w*max(8.f,8.5f*size*scale)/float2(f.viewport.zw);
    return {clip,float4(lantern(f,true)*intensity,intensity),uv,float2(0)};
}
fragment float4 motePS(Mote m [[stage_in]],texture2d<float,access::read> depth [[texture(0)]]) {
    if (m.clip.z>depth.read(uint2(m.clip.xy)).x) discard_fragment();
    if (m.glyph.x>0) {
        float r=dot(m.st,m.st);
        float halo=1.32f*exp(-6*r),spark=1.5f*exp(-106*r);
        return float4(m.color.rgb*halo+m.color.a*spark,m.color.a*(halo+spark));
    }
    if (m.glyph.x<0) {
        float r=length(m.st),w=max(.008f,fwidth(r));
        float a=atan2(m.st.y,m.st.x)+m.glyph.y;
        float line=1-smoothstep(0.f,w,abs(r-.805f));
        float second=1-smoothstep(0.f,w,abs(r-.687f-.029f*sin(a*5)));
        float cuts=smoothstep(-.5f,.5f,cos(a*3+1.6f)+.6f*cos(a*7));
        float ticks=smoothstep(.66f,.98f,cos(a*28))*(1-smoothstep(.018f,.018f+w,abs(r-.87f)));
        return m.color*(.24f+.76f*cuts)*(line+.38f*second+.57f*ticks)*min(1.f,.032f/w);
    }
    float r=dot(m.st,m.st);
    float core=exp(-22*r),halo=.10f*exp(-5*r);
    float3 c=mix(m.color.rgb,float3(m.color.a),.32f);
    return float4(c*core+m.color.rgb*halo,m.color.a*(core+halo));
}
// Four fixed subpixel positions, only for the additive lantern mesh. Sample
// the existing scene depth so front struts and nearby walls still occlude it.
// No new opaque geometry, second light source, or full-frame MSAA target.
struct Pane { float4 clip [[position]]; float2 uv; uint image [[flat]]; float4 spark [[flat]]; };
vertex Pane paneVS(uint id [[vertex_id]],uint sample [[instance_id]],constant Frame &f [[buffer(0)]],
                   device const Vertex *v [[buffer(1)]],constant uint2 &size [[buffer(2)]],
                   device const Accent *accents [[buffer(3)]]) {
    float4 clip=f.vp*float4(v[id].p,1);
    clip.y=-clip.y; clip.z=.5f*(clip.z+clip.w);
    const float2 offsets[4]={float2(-1,-3),float2(3,-1),float2(-3,1),float2(1,3)};
    clip.xy+=offsets[sample]*(.25f*clip.w)/float2(size);
    // The glass bounds enclose all its vertices. Only tint the panes of
    // the actual occupied housing, never a second lamp aligned behind it.
    float4 spark=0;
    for (uint j=0;j<f.lighting.w;j++) {
        Accent a=accents[j];
        if (!a.pixie.w || distance(float3(v[id].p),a.sphere.xyz)>a.source.w+.01f) continue;
        float4 p=f.vp*float4(a.pixie.xyz,1);
        if (p.w<=0) continue;
        float2 profile=pixieProfile(f,a,p.w);
        spark=float4((.5f+.5f*p.xy/p.w)*float2(size),2.f*f.viewport.w/(size.y*profile.x),saturate(profile.y));
        break;
    }
    return {clip,v[id].uv,v[id].diffuse,spark};
}
fragment float4 panePS(Pane a [[stage_in]],texture2d<float,access::read> depth [[texture(0)]],
                       device const uint4 *images [[buffer(0)]],device const uchar4 *pixels [[buffer(1)]]) {
    uint4 img=images[a.image];
    float2 at=a.uv*float2(img.yz);
    float lod=clamp(log2(max(.01f,max(length(dfdx(at)),length(dfdy(at))))),0.f,15.f);
    if (a.clip.z>depth.read(uint2(a.clip.xy)).x) discard_fragment();
    Geometry g={nullptr,images,pixels,nullptr,nullptr,nullptr};
    float3 c=mipColor(g,img,a.uv,lod);
    // Each face adds to the world rather than replacing it. The mask seeds
    // bloom from that same coverage, not from arbitrary bright scene pixels.
    // Retain full pane radiance except for the tiny footprint of the gem.
    // Limit competing yellow there so its pink survives the film shoulder.
    float2 d=(a.clip.xy-a.spark.xy)*a.spark.z;
    float focus=a.spark.w*(1-smoothstep(.015f,.29f,dot(d,d)));
    float3 pane=3.5f*c*c*mix(float3(1),float3(.39f,.08f,.52f),focus);
    return .25f*float4(pane,smoothstep(.03f,.36f,peakRGB(c)));
}
// An RGB-only brightness threshold blooms white cloth and random highlights.
// Seed only visible, authored emission. Neither HUD nor temporal history is
// attached to this pyramid. Filter the first footprint before downsampling.
kernel void extractSources(uint2 p [[thread_position_in_grid]],texture2d<float,access::read> film [[texture(0)]],
                           texture2d<float,access::write> out [[texture(1)]]) {
    uint2 limit=uint2(film.get_width(),film.get_height())-1;
    float3 sum=0;
    for (uint j=0;j<4;j++) {
        float4 tex=film.read(min(limit,p*2+uint2(j&1,j>>1)));
        sum+=min(tex.rgb,4.f)*saturate(tex.w);
    }
    out.write(float4(sum*.25f,1),p);
}
constexpr sampler lensFilter(coord::normalized,filter::linear,address::clamp_to_edge);
kernel void shrinkGlow(uint2 p [[thread_position_in_grid]],texture2d<float> img [[texture(0)]],
                       texture2d<float,access::write> out [[texture(1)]]) {
    float2 uv=(float2(p)+.5f)/float2(out.get_width(),out.get_height());
    float2 dx=1.0f/float2(img.get_width(),img.get_height());
    float3 result=0;
    for (int j=-1;j<=1;j++) for (int i=-1;i<=1;i++) {
        float w=(i ? .25f:.5f)*(j ? .25f:.5f);
        result+=w*img.sample(lensFilter,uv+float2(i,j)*dx*1.5f).rgb;
    }
    out.write(float4(result,1),p);
}
float3 halo(texture2d<float> img,float2 uv) {
    float2 t=.76f/float2(img.get_width(),img.get_height()),s=float2(t.x,-t.y);
    return .25f*(img.sample(lensFilter,uv+t).rgb+img.sample(lensFilter,uv-t).rgb+
                 img.sample(lensFilter,uv+s).rgb+img.sample(lensFilter,uv-s).rgb);
}
float3 filmic(float3 radiance) {
    float3 c=max(radiance,0.f);
    float peak=max(.00001f,peakRGB(c));
    float knee=.49f;
    float mapped=peak<=knee ? peak : knee+(1-knee)*(1-exp(-(peak-knee)/(1-knee)));
    float3 rgb=c*(mapped/peak);
    float white=.72f*smoothstep(1.1f,4.7f,peak);
    return sqrt(saturate(mix(rgb,float3(mapped),white)));
}
kernel void developFilm(uint2 p [[thread_position_in_grid]],constant Frame &f [[buffer(0)]],
    texture2d<float,access::read> img [[texture(0)]],texture2d<float,access::read> air [[texture(1)]],
    texture2d<float,access::read> depth [[texture(2)]],texture2d<float> b1 [[texture(3)]],
    texture2d<float> b2 [[texture(4)]],texture2d<float> b3 [[texture(5)]],texture2d<float> b4 [[texture(6)]],
    texture2d<float> b5 [[texture(7)]],texture2d<float,access::write> out [[texture(8)]]) {
    float2 uv=(float2(p)+.5f)/float2(img.get_width(),img.get_height());
    float4 original=img.read(p);
    float3 c=original.rgb;
    float stop=rangeAt(f,uv,depth.read(p).x);
    float2 at=(float2(p)-1)/3,frac=fract(at);
    float3 mist=0;
    float sum=0;
    for (int i=0;i<4;i++) {
        int2 off=int2(i&1,i>>1);
        uint2 tap=uint2(clamp(int2(floor(at))+off,int2(0),int2(air.get_width(),air.get_height())-1));
        float4 a=air.read(tap);
        float w=(off.x ? frac.x : 1-frac.x)*(off.y ? frac.y : 1-frac.y);
        w/=1+abs(a.w-stop)/max(3.f,.012f*stop);
        sum+=w; mist+=w*a.rgb;
    }
    // Bilateral reconstruction stops a shaft along the foreground silhouette.
    mist/=max(.15f,sum);
    float3 glow=0;
    if (f.style.w) {
        // Keep a bright edge on the glass without spreading the same light
        // across the wall. The two coarsest levels carry only a soft tail.
        float focus=localFocus(f);
        float4 w=mix(float4(.076f,.138f,.20f,.27f),float4(.11f,.19f,.23f,.13f),focus);
        glow=w.x*halo(b1,uv)+w.y*halo(b2,uv)+w.z*halo(b3,uv)+w.w*halo(b4,uv)
             +mix(.36f,.04f,focus)*halo(b5,uv);
        // Faint diffraction for hot cores only, measured in image space.
        for (int j=-3;j<=3;j++) if (j) {
            float3 core=b1.sample(lensFilter,uv+float2(j*mix(.0095f,.006f,focus),0)).rgb;
            glow+=max(core-1.6f,0.f)*(.013f/abs(float(j)));
        }
        if (f.style.x==FILMIC) glow*=.58f;
    }
    float2 delta=(uv-.5f)*2;
    float vignette=1-(f.style.x==FILMIC ? .12f : .26f)*smoothstep(.24f,1.7f,dot(delta,delta));
    // A black metal cage shouldn't turn into one luminous disk. The tight
    // lens component gets a stronger toe than the depth-tested atmosphere.
    float gate=.115f+.885f*smoothstep(.018f,.105f,energyRGB(c));
    c=vignette*c+gate*glow+mix(mix(.48f,.15f,localFocus(f)),1.f,gate)*mist;
    if (f.style.x==WONDERLAND) {
        // Let nearby paint lose the indigo first, keeping a moonlit backdrop
        // at intermediate settings. Use distance to this ray's first hit, not
        // a blurred depth or a screen-space mask. Both endpoints are uniform.
        float x=f.localColor;
        float foreground=1-smoothstep(0.f,.75f,x);
        float backdrop=1-x*x*x;
        float indigo=mix(foreground,backdrop,smoothstep(128.f,560.f,stop));
        float k=indigo*(1-smoothstep(.025f,.23f,energyRGB(c)));
        float3 cool=mix(c,energyRGB(c),.13f)*float3(.97f,1.04f,1.28f);
        c=mix(c,cool+float3(.0019f,.0011f,.0047f),k);
    }
    // Camera response only: expose the complete HDR scene, including bloom
    // and mist. Add saturation after the film curve, before drawing the HUD.
    // Fade in with Ultra, preserving the 75 preset and other looks.
    float amount=localFocus(f);
    float3 image=filmic(c*exp2(-.45f*amount));
    image+=.07f*amount*(image-energyRGB(image));
    out.write(float4(saturate(image),1),p);
}
