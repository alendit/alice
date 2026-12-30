
// Replacement lighting palettes. Everything here operates in scene linear
// space, including secondary rays. These are not display color filters.
constant uint FILMIC=1, WONDERLAND=2, NIGHTMARE=3;
constant uint CHARACTER=0xfffffffeu;
constant uint FACE=0xfffffffdu, BLINK=0xfffffffcu, HAIR=0xfffffffbu;
float peakRGB(float3 c) { return max3(c.x,c.y,c.z); }
float energyRGB(float3 c) { return dot(c,float3(.2126f,.7152f,.0722f)); }
float3 paletteMoon(constant Frame &f) {
    if (f.style.x==FILMIC) return float3(.68f,.78f,1.04f);
    if (f.style.x==NIGHTMARE) return float3(.78f,.15f,.46f);
    switch (f.style.z) {
    case 1: return float3(.31f,.54f,1.13f); // chess
    case 2: return float3(.29f,.59f,1.02f); // gardens
    case 3: return float3(.54f,.41f,1.02f); // clockwork
    case 4: return float3(.52f,.33f,.92f);  // the keep
    default: return float3(.32f,.50f,1.04f);
    }
}
// Retain the region's light level, not a second blue cast on the sky,
// indirect floor and sun. Real colored sky, fog and bounce stay colored.
float3 moon(constant Frame &f) {
    float3 c=paletteMoon(f);
    return mix(c,energyRGB(c),f.localColor);
}
float3 lantern(constant Frame &f,bool gold) {
    if (f.style.x==FILMIC) return gold ? float3(1,.58f,.24f) : float3(1,.72f,.41f);
    if (f.style.x==NIGHTMARE) return gold ? float3(.39f,1,.045f) : float3(1,.033f,.11f);
    if (gold) return float3(1,.53f,.12f);
    if (f.style.z==3) return float3(.54f,.35f,1);
    if (f.style.z==4) return float3(.66f,.29f,1);
    return float3(.12f,.78f,1);
}
// The last quarter of local color brings the source itself back to the
// map's palette. Leave the 75 moonlight preset (and other looks) intact.
float localFocus(constant Frame &f) { return smoothstep(.75f,1.f,f.localColor); }
float lampChroma(float3 c) {
    return (peakRGB(c)-min3(c.x,c.y,c.z))/max(.001f,peakRGB(c));
}
float3 bulbTint(float chroma) {
    // Slight ivory at unit luminance for white bulbs, not a grade on ice,
    // colored glass or anything else the map already lights in color.
    return mix(float3(1.13f,.9815f,.80f),float3(1),smoothstep(.02f,.23f,chroma));
}
float3 fixtureTint(constant Frame &f,float3 source) {
    float3 legacy=lantern(f,false);
    if (f.localColor<=.75f) return legacy;
    float3 c=source*bulbTint(lampChroma(source));
    // Match the old brightness, limiting gain on saturated colors like blue.
    float scale=energyRGB(legacy)/max(.00001f,max(energyRGB(c),.5f*peakRGB(c)));
    return mix(legacy,c*scale,localFocus(f));
}
float3 skylight(constant Frame &f,float3 c) {
    if (!f.style.x) return c;
    float k=f.style.x==FILMIC ? .85f : .65f;
    return mix(energyRGB(c),c,k)*moon(f)+.015f*moon(f);
}
float3 indirectFloor(constant Frame &f) {
    // A sky pedestal under every indoor bounce puts a uniform wash over
    // occluded paint. Retain the fitted indirect floor, not the extra sky.
    return f.style.x ? skylight(f,f.floor.rgb)-.015f*localFocus(f)*moon(f) : f.floor.rgb;
}
// The fit measures a linear light budget, but the map specifies its hue
// in display RGB. Squaring the channels at a fixed peak loses luminance.
// Normalize the linear hue to the fitted luminance instead. One scalar
// preserves the channel ratios and leaves falloff and visibility separate.
float3 mapLight(float3 rgb,float3 fitted) {
    float3 linear=rgb*rgb;
    float y=energyRGB(linear);
    if (y<=0) return 0;
    return linear*(energyRGB(fitted)/y);
}
// Fade only weak tails, especially on grazing faces, without attenuating
// the core of a capped point. Signed lights still subtract; spots keep cones.
float pointFalloff(Light l,float strength,float incidence) {
    if (l.position.w<=0 || l.direction.w!=0) return 1;
    float full=l.color.w>0 ? min(.5f,l.color.w/255.f) : .5f;
    float tail=1-saturate(strength/full);
    return (1-tail*tail)*mix(1.f,saturate(incidence),tail*tail);
}
// Only the stylized looks assign a palette from color. This is not a
// fixture test. Ultra uses the map source and the actual housing geometry.
bool paletteGold(constant Frame &f,Light l,uint key) {
    return key>=f.counts.y || (l.color.r>1.3f*l.color.b && l.color.r>1.13f*l.color.g) ||
           (f.style.z==2 && l.position.w<32 && l.color.r>1.12f*l.color.g);
}
float3 paletteKey(constant Frame &f,Light l,uint key,float3 color,float strength,float localColor) {
    bool gold=paletteGold(f,l,key);
    float keep=smoothstep(.35f,.86f,lampChroma(l.color.rgb))*(gold ? .26f : .67f);
    float3 value=mix(energyRGB(color)*lantern(f,gold),color,keep);
    if (f.style.x==FILMIC) return mix(color,1.25f*value,.65f);
    if (gold) {
        float power=f.style.z==2 && key<f.counts.y && l.position.w<32 ? 3.9f : 2.45f;
        return value*(power+.09f*sin(f.eye.w*1.41f));
    }
    float3 styled=mix(color*paletteMoon(f),1.74f*value,.55f);
    if (localColor>0) {
        float3 base=color*(energyRGB(styled)/max(.00001f,energyRGB(color)));
        styled=mix(styled,base,localColor*(1-smoothstep(.20f,1.35f,strength)));
    }
    return styled;
}
float3 keyLight(constant Frame &f,Light l,uint key,float3 color,float strength,float localColor,float incidence) {
    // Moving lights have their own game-defined color and falloff in sourceAt.
    float focus=key<f.counts.y ? localFocus(f) : 0;
    if (focus<=0) return paletteKey(f,l,key,color,strength,localColor);
    float3 source=mapLight(l.color.rgb,color)*pointFalloff(l,strength,incidence);
    if (focus>=1) return source;
    return mix(paletteKey(f,l,key,color,strength,localColor),source,focus);
}
// Stylized projection, not a second light or a photon map. At full local
// color only the geometry in the visibility ray casts a pattern.
float palettePattern(constant Frame &f,float3 relative,bool gold) {
    if (f.style.x<WONDERLAND) return 1;
    float3 q=relative*rsqrt(1100+dot(relative,relative));
    float u=6*q.x+8*q.y,v=10*q.z+3*q.y-2*q.x;
    if (gold) {
        float phase=f.eye.w*.45f;
        float web=sin(u+.6f*sin(v+phase))+.56f*cos(1.7f*v-.8f*u-phase)+.29f*sin(v-2*u+.6f*phase);
        return .92f+.53f*exp(-19*(web-.53f)*(web-.53f));
    }
    float bars=cos(1.46f*u+.28f*v)*cos(v*.8f);
    return 1+.17f*bars;
}
float3 litEmission(constant Frame &f,device const Vertex *a,float3 e) {
    // Shader stages, including the backpack, already animate their own
    // linear emission. Do not recolor them or impose a second pulse in Ultra.
    if (!f.style.x || f.localColor>=1 || !any(e>0)) return e;
    bool gold=(a->flags&512) && a->emission && (a->layers&UNLIT_STACK);
    float peak=peakRGB(e);
    float3 hue=lantern(f,gold);
    float keep=gold ? .07f : .2f+.62f*smoothstep(.2f,.8f,1-energyRGB(e)/peak);
    float power=gold ? 1.83f+.09f*sin(f.eye.w*1.41f) : 1.34f;
    if (f.style.x==FILMIC) { power=1.18f; keep=max(.36f,keep); }
    return mix(mix(hue*peak,e,keep)*power,e,localFocus(f));
}
// Evaluate fine source markings on the camera grid, rather than filtering
// them as part of the lower-resolution specular signal. Secondary hits and
// reference samples always evaluate the full material at the hit.
bool nativeGlow(device const Vertex *a) { return a->layers || a->fixture==SPORE_CAP; }
// These fixtures have an existing point light, but no emissive texture stage.
// Represent its visible source, not a second light in the sampling table.
float3 fixtureGlow(constant Frame &f,device const Vertex *a,float3 albedo) {
    if (!f.style.x || a->emission || (a->layers&UNLIT_STACK)) return 0;
    if (a->fixture==SPORE_CAP && !a->layers && (a->flags&512)) {
        // The cap's bright radial paint and pale spots carry the glow. The
        // dark gills and the foot share the sheet and stay shaded.
        float cap=smoothstep(.15f,.60f,peakRGB(albedo));
        float spots=smoothstep(.24f,.64f,albedo.g);
        return localFocus(f)*cap*albedo*(.62f+.80f*spots);
    }
    if (a->fixture!=LAMP) return 0;
    float pane=smoothstep(.42f,.82f,energyRGB(albedo));
    return (f.style.x==FILMIC ? 1.1f : 2.45f)*pane*fixtureTint(f,float3(1));
}
bool wardrobe(device const Vertex *a) {
    // Plain posed paint only: no alpha test, transmission, authored reflection
    // or layered effect. High byte is the roughness, not a feature flag.
    return a->fixture==CHARACTER && (a->flags&0x00ffffffu)==512 && !a->layers;
}
bool portraitSheet(uint role) { return role==FACE || role==BLINK || role==HAIR; }
// The original hair bones run along texture V. Derive that axis from the
// posed triangle so it moves with the locks. The response is even in T:
// mirrored UVs need no handedness fix. A collapsed basis gets a soft,
// directionless sheen rather than an arbitrary tangent or a NaN.
half4 hairFiber(device const Vertex *a,float3 n,float amount) {
    float2 d1=float2(a[1].uv)-float2(a->uv), d2=float2(a[2].uv)-float2(a->uv);
    float3 e1=float3(a[1].p)-float3(a->p), e2=float3(a[2].p)-float3(a->p);
    float3 t=e2*d1.x-e1*d2.x;
    t-=n*dot(n,t);
    float len2=dot(t,t);
    if (abs(d1.x*d2.y-d1.y*d2.x)<1e-8f || len2<1e-12f) t=0;
    else t*=rsqrt(len2);
    return half4(half3(t),half(amount));
}
constant float3 HAIR_TINT=float3(1,.76f,.60f);
// Only the original, posed opaque sheets. The eyes are painted into the
// face, not separate meshes. Give the open eye a curved, wet response in
// its own UV basis (including the mirrored side). No painted glint, no
// new emitter. The blink sheet and distant mip levels stay matte.
void portraitMaterial(float amount,device const Vertex *a,float2 uv,float3 tex,float lod,
                      thread float3 &n,thread float &rough,thread float &f0,thread float &localColor,
                      thread half4 &fiber) {
    uint role=a->fixture;
    if (!portraitSheet(role) || !(a->flags&512) || a->layers) return;
    // Reduce only the broad key-light tint, not the painted albedo, sky or
    // lamp core. Keep the blink sheet in step with the open eyes. This takes
    // 75% to 93.75% at full portrait strength and keeps both endpoints fixed.
    if (role==FACE || role==BLINK) localColor+=amount*localColor*(1-localColor);
    float pigment=energyRGB(tex);
    float coverage=smoothstep(.07f,.47f,pigment);
    float gloss=mix(.003f,.025f,coverage);
    float matte=.69f;
    if (role==HAIR) {
        // Use the paint for sheen strength, not the width of the highlight.
        fiber=hairFiber(a,n,amount);
        gloss=mix(.0035f,.018f,smoothstep(.08f,.50f,tex.r));
        matte=.72f;
    } else if (role==FACE) {
        float2 q=(uv-float2(.66f,.377f))/float2(.094f,.049f);
        float eye=(1-smoothstep(.52f,1.05f,dot(q,q)))*(1-smoothstep(2.f,4.7f,lod));
        if (eye>0) {
            float2 d1=float2(a[1].uv)-float2(a->uv), d2=float2(a[2].uv)-float2(a->uv);
            float det=d1.x*d2.y-d1.y*d2.x;
            if (abs(det)>1e-6f) {
                float3 e1=float3(a[1].p)-float3(a->p),e2=float3(a[2].p)-float3(a->p);
                float3 u=normalize(e1*d2.y-e2*d1.y),v=normalize(e2*d1.x-e1*d2.x);
                n=normalize(n+amount*eye*sign(det)*(.47f*q.x*u+.26f*q.y*v));
            }
            matte=mix(matte,.32f,eye);
            gloss=mix(gloss,.022f,eye);
        }
    }
    rough=mix(rough,matte,amount);
    f0=mix(f0,gloss,amount);
}
void lightCharacter(constant Frame &f,device const Vertex *a,float3 wo,float3 normal,float3 albedo,
                    thread float3 &diffuse,thread float3 &specular) {
    if (!f.style.x || !(a->flags&512)) return;
    bool portrait=portraitSheet(a->fixture);
    if (!portrait && a->fixture!=CHARACTER) return;
    float rim=1-smoothstep(.05f,.79f,dot(wo,normal));
    float side=dot(normal,cross(wo,float3(0,0,1)));
    float3 split=mix(fixtureTint(f,float3(1)),lantern(f,true),smoothstep(-.44f,.56f,side));
    float strength=f.style.x==FILMIC ? .55f : 1;
    float3 fill=.010f*float3(.88f,.76f,.91f)*(.80f+.2f*normal.z);
    if (f.portrait>0 && portrait && !a->layers) {
        // A constant additive fill lifts black lashes to grey. Let the
        // paint modulate the fill and reserve edge light for the silhouette.
        fill*=mix(float3(1),min(2.f,4*albedo),f.portrait);
        // Don't put the hard, untinted outline back on top of the fibers.
        if (a->fixture==HAIR) split*=mix(float3(1),.29f*HAIR_TINT,f.portrait);
        else {
            split*=mix(1.f,.38f*rim,f.portrait);
            // Move the soft fill onto the same diffuse path on both face
            // sheets. Keep the eye response and the hair lobe independent.
            float amount=localFocus(f)*f.portrait;
            diffuse+=amount*albedo*(.11f+.04f*normal.z);
            fill*=1-amount;
        }
    }
    float edge=rim*rim*(.77f+.23f*normal.z);
    if (wardrobe(a)) {
        // The cloth fill is incident light. Carry it on the diffuse channel
        // so native paint, not the coarse lighting grid, resolves the folds,
        // dark trim and apron. Don't outline the whole figure in gray.
        float amount=localFocus(f);
        diffuse+=amount*albedo*(.14f*(1+.36f*normal.z)+.10f*split*edge);
        strength*=1-amount;
    }
    specular+=strength*(fill+split*.185f*edge);
}
