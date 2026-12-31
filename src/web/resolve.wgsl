// Two-scale lighting reconstruction. Material identity and the geometric
// plane, not the colour of the final pixel, govern cross-triangle support.
@group(0) @binding(11) var positions:texture_2d<f32>;
@group(0) @binding(12) var surfaces:texture_2d<u32>;
@group(0) @binding(13) var historyD:texture_2d<f32>;
@group(0) @binding(14) var historyS:texture_2d<f32>;
@group(0) @binding(15) var hits:texture_2d<u32>;
@group(0) @binding(16) var stats:texture_2d<f32>;
@group(0) @binding(17) var smoothD:texture_2d<f32>;
@group(0) @binding(18) var smoothS:texture_2d<f32>;
@group(0) @binding(19) var glow:texture_2d<f32>;
@group(0) @binding(20) var prior:texture_2d<u32>;
@group(0) @binding(21) var background:texture_2d<f32>;
@group(0) @binding(22) var directR:texture_2d<f32>;
@group(0) @binding(23) var directG:texture_2d<f32>;
@group(0) @binding(24) var directB:texture_2d<f32>;
@group(0) @binding(25) var directS:texture_2d<f32>;
@vertex fn screen(@builtin(vertex_index) id:u32)->@builtin(position) vec4f {
  return vec4f(f32(id&1u)*4.-1.,f32(id&2u)*2.-1.,0.,1.);
}
struct Pair { @location(0) d:vec4f, @location(1) s:vec4f };

// A fixed spacing in map units, independent of the screen and adaptive
// ray grid. Coplanar triangles use the same origin even across UV seams.
const SHADOW_STEP=6.;
struct Plane {u:vec3f,v:vec3f};
fn shadowPlane(n:vec3f)->Plane {
  let u=unit(cross(n,select(vec3f(1,0,0),vec3f(0,0,1),abs(n.z)<.95)));
  return Plane(u,cross(n,u));
}
fn shadowUV(plane:Plane,p:vec3f)->vec2f {
  return vec2f(dot(p,plane.u),dot(p,plane.v))/SHADOW_STEP;
}
// Four corners per colour channel. Do not average the corners until the
// display pixel is known: several neighbouring rays can see the same cell.
struct Corners {@location(0) r:vec4f,@location(1) g:vec4f,@location(2) b:vec4f,@location(3) s:vec4f};
@fragment fn illuminate(@builtin(position) pos:vec4f)->Corners {
  let q=vec2u(rayPixel(floor(pos.xy),textureDimensions(hits)));
  let m=textureLoad(surfaces,q,0);if (m.x==0u || m.x>cam.world.x) {return Corners();}
  let t=tris[m.x-1u];if ((t.flags&(16384u|6144u))!=0u || (t.layers&UNLIT)!=0u) {return Corners();}
  var s=surfaceAt(t,textureLoad(positions,q,0),m);
  let plane=shadowPlane(s.ng);let uv=shadowUV(plane,s.p);let f=fract(uv);
  let origin=s.ng*dot(t.a,s.ng);
  s.p+=s.ng*(dot(t.a-s.p,s.ng)-s.inset);
  var result=Corners();var spec=vec3f(0);var hasField=0.;
  // Only map sources and the sun. Trace against *both* acceleration
  // structures this frame: actors and moving props still cast shadows.
  for (var i=0u;i<9u;i++) {
    let key=slot(t,select(i,8u+cam.counts.w,i==8u));if (key==MISS) {continue;}
    let l=sourceAt(s,t,key);let share=anchoredShare(s,l);
    if (share<=0. || dot(s.n,l.wi)<=0.) {continue;}
    // Material response and height-field occlusion belong to the hit.
    // Only the visibility through the scene belongs to the plane corners.
    let brdf=sourceResponse(s,t,l);let flux=l.flux*share*escape(s,t,l.wi,.085).w;
    var a=s;a.inset=0.;hasField=1.;
    for (var k=0;k<4;k++) {
      let b=vec2f(f32(k&1),f32(k>>1));let xy=(floor(uv)+b)*SHADOW_STEP;
      a.p=origin+xy.x*plane.u+xy.y*plane.v;
      let light=sourceAt(a,t,key);if (dot(s.ng,light.wi)<=0.) {continue;}
      let power=flux*visibility(a,t,light,false);let d=brdf.d*power/s.albedo;
      result.r[k]+=d.r;result.g[k]+=d.g;result.b[k]+=d.b;
      let w=mix(1.-f,f,b);spec+=brdf.s*power*w.x*w.y;
    }
  }
  result.s=vec4f(bounded(spec,6.),hasField);return result;
}

struct Guide {p:vec3f,n:vec3f,id:u32,r:f32,rough:f32};
fn guide(id:u32,p:vec3f,n:vec3f,rough:f32)->Guide {
  return Guide(p,n,id,max(.24,1.35*length(p)/f32(textureDimensions(hits).y)),rough);
}
fn support(a:Guide,t:Tri,b:vec4u,span:f32)->f32 {
  if (b.x==0u) {return 0.;}
  let delta=location(b)-a.p;let jump=abs(dot(a.n,delta));
  if (a.id==b.x) {
    if (t.relief==0u) {return 1.;}
    return 1./(1.+select(5.,1.6,span==2.5)*sq(jump/a.r));
  }
  let other=tris[b.x-1u];
  if (t.image!=other.image || t.layers!=other.layers || t.emission!=other.emission ||
      ((t.flags^other.flags)&6656u)!=0u) {return 0.;}
  let dist=length(delta);if (dist>span*a.r || jump>a.r*.35+.24*dist) {return 0.;}
  return smoothstep(.56,.96,abs(dot(a.n,unit(cross(other.u,other.v)))));
}
fn lobe(a:Guide,b:vec4u)->f32 {return 1.-smoothstep(.04,.28,abs(a.rough-unpack4x8unorm(b.w).w));}
fn specSupport(a:Guide,h:vec4u,b:vec4u)->f32 {
  let x=virtualDepth(h);let y=virtualDepth(b);
  if (x>0. && y>0.) {
    if (((h.w^b.w)&TRACK_MASK)!=0u || abs(x-y)>max(4.,.20*x)) {return 0.;}
  } else if (x>0. || y>0.) {return .15;}
  return lobe(a,b);
}
fn sharp(t:Tri)->bool {return t.emission!=0u || (t.flags&6144u)!=0u || (t.flags>>24u)<72u;}
@fragment fn prefilter(@builtin(position) pos:vec4f)->Pair {
  let p=vec2i(pos.xy);let h=textureLoad(hits,p,0);let size=vec2i(textureDimensions(hits));
  if (h.x==0u) {return Pair();}
  let t=tris[h.x-1u];let a=guide(h.x,location(h),ngAt(t,-location(h)),unpack4x8unorm(h.w).w);
  let radius=vec2f(select(.26,2.,(t.flags&6144u)!=0u),select(.32,3.5,sharp(t)));
  var sum=vec2f(0);var mean=vec2f(0);var square=vec2f(0);var d=vec3f(0);var s=vec3f(0);
  for (var y=-2;y<=2;y++) { for (var x=-2;x<=2;x++) {
    let q=p+vec2i(x,y);if (any(q<vec2i(0)) || any(q>=size)) {continue;}
    let b=textureLoad(hits,q,0);let w=support(a,t,b,4.);if (w==0.) {continue;}
    let k=vec2f(w,w*specSupport(a,h,b))/(1.+radius*f32(x*x+y*y));
    let l=textureLoad(stats,q,0).xy;mean+=l*k;square+=l*l*k;sum+=k;
    d+=k.x*textureLoad(historyD,q,0).rgb;s+=k.y*textureLoad(historyS,q,0).rgb;
  }}
  mean/=sum;let variance=max(vec2f(0),square/sum-mean*mean)/sum;
  return Pair(vec4f(d/sum.x,variance.x),vec4f(s/sum.y,variance.y));
}
@fragment fn repair(@builtin(position) pos:vec4f)->Pair {
  let p=vec2i(pos.xy);let h=textureLoad(hits,p,0);let size=vec2i(textureDimensions(hits));
  if (h.x==0u) {return Pair();}
  let t=tris[h.x-1u];let a=guide(h.x,location(h),ngAt(t,-location(h)),unpack4x8unorm(h.w).w);
  let c=textureLoad(smoothD,p,0);let r=textureLoad(smoothS,p,0);
  let center=vec2f(energy(c.rgb),energy(r.rgb));let v=vec2f(c.w,r.w);
  let n=vec2f(textureLoad(historyD,p,0).w,textureLoad(historyS,p,0).w);
  let deficit=saturate((5.-n)*.25);let radius=vec2f(select(.52,.06,(t.flags&6144u)!=0u),select(.48,.075,sharp(t)));
  var d=c.rgb;var s=r.rgb;var sum=vec2f(1);
  for (var y=-1;y<=1;y++) { for (var x=-1;x<=1;x++) {
    if (x==0 && y==0) {continue;}
    let q=p+vec2i(x,y)*2;if (any(q<vec2i(0)) || any(q>=size)) {continue;}
    let b=textureLoad(hits,q,0);let w=support(a,t,b,5.);if (w==0.) {continue;}
    let td=textureLoad(smoothD,q,0);let ts=textureLoad(smoothS,q,0);
    let delta=vec2f(energy(td.rgb),energy(ts.rgb))-center;
    let confidence=vec2f(textureLoad(historyD,q,0).w,textureLoad(historyS,q,0).w);
    let noise=.00004+3.*(v+vec2f(td.w,ts.w))+.026*deficit;
    let k=radius*vec2f(w,w*specSupport(a,h,b))*(1.+3.*deficit*saturate((confidence-1.)*.2))/(f32(x*x+y*y)+delta*delta/noise);
    d+=td.rgb*k.x;s+=ts.rgb*k.y;sum+=k;
  }}
  let change=saturate(-1.-virtualDepth(h));
  let local=textureLoad(directS,p,0);
  return Pair(vec4f(d/sum.x,change),vec4f(s/sum.y+local.rgb,local.w));
}
struct Result { @location(0) color:vec4f,@location(1) memory:vec4u };
fn cubic(t:f32)->vec4f {
  let u=1.-t;
  return vec4f(-.7*t*u*u,1.-t*t*(2.3-1.3*t),1.-u*u*(2.3-1.3*u),-.7*u*t*t);
}
// Keep a short display-resolution lighting history as well as the ray
// histories. A moving receiver can disappear between the sparse rays yet
// still be visible at this pixel. Match its *previous* triangle and depth.
// Memory: RGBA8 paint, 21-bit triangle + 11-bit paint key, half RGB + range.
struct Track { at:vec2f, id:u32, range:f32, tol:f32, motion:f32 };
fn track(p:vec2i,t:Tri,relative:vec3f)->Track {
  if (cam.film.w==0u) {return Track();}
  let world=relative+cam.eye.xyz;let old=oldSurface(t,coordinates(t,world),world);
  let clip=cam.previous*vec4f(old.p,1);
  if (old.id==0u || clip.w<=0.) {return Track();}
  let size=vec2f(cam.film.xy);let shift=(.5+vec2f(.5,-.5)*clip.xy/clip.w-project(world))*size;
  let at=vec2f(p)+shift;
  if (any(at<vec2f(0)) || any(at>=size-1.)) {return Track();}
  let range=distance(old.p,cam.oldEye.xyz);
  return Track(at,old.id,range,max(.5,6.*range/size.y),length(shift));
}
fn stablePaint(r:Track,c:vec3f,key:u32)->vec3f {
  let at=r.at;
  if (r.id==0u || r.motion<.01 || any(at<vec2f(1)) || any(at>=vec2f(cam.film.xy)-2.)) {return c;}
  let wx=cubic(fract(at.x));let wy=cubic(fract(at.y));var sum=vec3f(0);
  for (var y=0;y<4;y++) { for (var x=0;x<4;x++) {
    let t=textureLoad(prior,vec2i(at)+vec2i(x-1,y-1),0);
    if ((t.y&2047u)!=key || abs(unpack2x16float(t.w).y-r.range)>r.tol) {return c;}
    sum+=unpack4x8unorm(t.x).rgb*wx[x]*wy[y];
  }}
  return saturate(c+.70*clamp(sum-c,vec3f(-.10),vec3f(.10)));
}
fn stableLight(r:Track,current:vec3f,change:f32)->vec3f {
  if (r.id==0u || change>=1.) {return current;}
  var sum=vec3f(0);var weight=0.;let f=fract(r.at);
  for (var k=0;k<4;k++) {
    let b=vec2i(k&1,k>>1);let t=textureLoad(prior,vec2i(r.at)+b,0);
    let z=unpack2x16float(t.w);
    if ((t.y>>11u)!=r.id || abs(z.y-r.range)>r.tol) {continue;}
    let w=mix(1.-f,f,vec2f(b));let a=w.x*w.y;
    sum+=vec3f(unpack2x16float(t.z),z.x)*a;weight+=a;
  }
  if (weight<.2) {return current;}
  let old=sum/weight;
  // Drain the extra history when motion stops. Reduce it immediately on
  // a light/shadow event, weak coverage or a large radiance change.
  let delta=length(old-current)/(.045+max(length(old),length(current)));
  let limit=select(.77,.88,r.id<=cam.world.x);
  let keep=mix(.40,limit,smoothstep(0.,.6,r.motion))*smoothstep(.15,.80,weight);
  return mix(current,old,keep*(1.-smoothstep(.42,.91,delta))*sq(1.-change));
}
// A neighbour can lie across a crease. Interpret its corners in its own
// basis and extend the outer edge only as far as the existing support tap.
fn shadowAt(q:vec2i,h:vec4u,a:Guide,plane:Plane)->vec3f {
  var basis=plane;
  if (a.id!=h.x) {basis=shadowPlane(ngAt(tris[h.x-1u],-location(h)));}
  let cell=floor(shadowUV(basis,location(h)+cam.eye.xyz));
  let f=saturate(shadowUV(basis,a.p+cam.eye.xyz)-cell);
  let w=vec4f(1.-f.x,f.x,1.-f.x,f.x)*vec4f(1.-f.y,1.-f.y,f.y,f.y);
  return vec3f(dot(textureLoad(directR,q,0),w),dot(textureLoad(directG,q,0),w),dot(textureLoad(directB,q,0),w));
}
fn lightingAt(q:vec2i,h:vec4u,a:Guide,plane:Plane)->Pair {
  var d=textureLoad(smoothD,q,0);let s=textureLoad(smoothS,q,0);
  if (s.w>0.) {d+=vec4f(shadowAt(q,h,a,plane),0);}
  return Pair(d,s);
}
@fragment fn resolve(@builtin(position) pos:vec4f)->Result {
  let p=vec2i(pos.xy);let m=textureLoad(surfaces,p,0);let here=textureLoad(positions,p,0);
  if (m.x==0u || (tris[m.x-1u].flags&16384u)!=0u) {
    let bg=textureLoad(background,p,0).rgb;
    let env=select(sky(unit(here.xyz)),(mix(vec3f(energy(bg*bg)),bg*bg,.65)+.015)*cam.sun.w,cam.sky.x!=0.);
    return Result(vec4f(env,0),vec4u(0));
  }
  let t=tris[m.x-1u];let n=ngAt(t,-here.xyz);let mat=unpack4x8unorm(m.y);
  let a=guide(m.x,here.xyz,n,mat.w);let size=vec2f(textureDimensions(hits));
  let at=rayCoord(pos.xy,textureDimensions(hits));let start=vec2i(floor(at));let frac=fract(at);
  var d=vec4f(0);var sp=vec3f(0);var sum=vec2f(0);
  let plane=shadowPlane(n);
  for (var k=0;k<4;k++) {
    let b=vec2i(k&1,k>>1);let q=clamp(start+b,vec2i(0),vec2i(size)-1);
    let h=textureLoad(hits,q,0);let w=support(a,t,h,2.5);if (w==0.) {continue;}
    let f=mix(1.-frac,frac,vec2f(b));let weights=w*f.x*f.y*vec2f(1.,.04+.96*lobe(a,h));
    let lit=lightingAt(q,h,a,plane);sum+=weights;d+=lit.d*weights.x;sp+=lit.s.rgb*weights.y;
  }
  // Open the wider footprint continuously as a thin receiver slips between
  // the four samples. Taper at its outer edge as well as at the centre.
  if (sum.x<.125 && (t.layers&UNLIT)==0u) {
    let reach=1.-smoothstep(0.,.125,sum.x);
    for (var y=-1;y<=2;y++) {for (var x=-1;x<=2;x++) {
      let q=clamp(start+vec2i(x,y),vec2i(0),vec2i(size)-1);let h=textureLoad(hits,q,0);
      if (h.x==0u) {continue;}
      let tent=saturate(1.-.5*abs(vec2f(q)-at));
      let w=reach*tent.x*tent.y*support(a,t,h,4.);if (w<=0.) {continue;}
      let lit=lightingAt(q,h,a,plane);d+=lit.d*w;sp+=lit.s.rgb*w;sum+=vec2f(w);
    }}
  }
  let reuse=(t.flags&(32768u|6144u))==0u && (t.layers&UNLIT)==0u && t.emission==0u && all(t.scroll==vec2f(0));
  var memory=vec4u(0);var rgb=unpack4x8unorm(m.z).rgb;var r=Track();
  let paintable=stable(t) && t.image<=1536u && (stateOf(t.image)&2u)!=0u;
  if (reuse || paintable) {r=track(p,t,here.xyz);}
  if (paintable) {
    rgb=stablePaint(r,rgb,t.image);
    memory.x=encode4(vec4f(rgb,1.));memory.y=t.image;
  }
  let base=select(remap(rgb*rgb),vec3f(1),(t.flags&6144u)!=0u);
  d/=max(.00001,sum.x);sp/=max(.00001,sum.y);
  let strut=t.fixture==LAMP && t.emission==0u && t.layers==0u;
  let supportWeight=select(smoothstep(0.,.125,sum.x),smoothstep(.08,.96,sum.x),strut);
  if (supportWeight<1. && (t.layers&UNLIT)==0u) {
    // No reliable ray texel for this sliver of a character, rail or lamp.
    // Restore contact shadows using deterministic direct illumination.
    var s=surfaceAt(t,here,m);s.p+=n*(dot(t.a-s.p,n)-s.inset);
    let lit=direct(s,t,0.,true,false,false);let actor=character(s,t);
    let floor=mix(vec3f(energy(cam.floorLight.rgb)),cam.floorLight.rgb,.65)*cam.sun.w;
    let local=(lit.d+actor.d)/s.albedo+(1.-s.metal)*floor*(.8*s.cavity);
    d=vec4f(mix(local,d.rgb,supportWeight),d.w);sp=mix(lit.s+actor.s,sp,supportWeight);
  }
  let range=length(here.xyz);
  if (reuse) {
    // Keep detail and reflections out of this history. A highlight has
    // its own virtual motion, not necessarily that of the receiver.
    d=vec4f(stableLight(r,d.rgb,d.w),d.w);
    memory.y|=m.x<<11u;memory.z=pack2x16float(d.xy);
  }
  if (reuse || paintable) {memory.w=pack2x16float(vec2f(d.z,range));}
  var light=d.rgb*base+sp;
  let medium=fogAlong(cam.eye.xyz,unit(here.xyz),range);
  let fade=select(1.,exp(-2.2*sq(range/max(1.,cam.fog.w))),cam.fog.w>0.);
  let source=textureLoad(glow,p,0).rgb*medium.w*fade;
  light=(light*medium.w+medium.rgb)*fade+(1.-fade)*cam.fog.rgb*cam.fog.rgb+source;
  return Result(vec4f(clamp(light,vec3f(0),vec3f(65000)),smoothstep(.12,.96,peak(source))),memory);
}
