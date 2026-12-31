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
@vertex fn screen(@builtin(vertex_index) id:u32)->@builtin(position) vec4f {
  return vec4f(f32(id&1u)*4.-1.,f32(id&2u)*2.-1.,0.,1.);
}
struct Pair { @location(0) d:vec4f, @location(1) s:vec4f };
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
  return Pair(vec4f(d/sum.x,c.w),vec4f(s/sum.y,r.w));
}
struct Result { @location(0) color:vec4f,@location(1) memory:vec2u };
fn cubic(t:f32)->vec4f {
  let u=1.-t;
  return vec4f(-.7*t*u*u,1.-t*t*(2.3-1.3*t),1.-u*u*(2.3-1.3*u),-.7*u*t*t);
}
fn stablePaint(p:vec2i,hit:vec3f,c:vec3f,key:f32)->vec3f {
  if (cam.film.w==0u) {return c;}
  let world=vec4f(hit+cam.eye.xyz,1.);let old=cam.previous*world;let now=cam.vp*world;
  if (old.w<=0. || now.w<=0.) {return c;}
  let size=vec2f(textureDimensions(prior));let shift=(old.xy/old.w-now.xy/now.w)*vec2f(.5,-.5)*size;
  let at=vec2f(p)+shift;
  if (all(abs(shift)<vec2f(.01)) || any(at<vec2f(1)) || any(at>=size-2.)) {return c;}
  let range=length(world.xyz-cam.oldEye.xyz);let tolerance=max(.5,6.*range/size.y);
  let wx=cubic(fract(at.x));let wy=cubic(fract(at.y));var sum=vec3f(0);
  for (var y=0;y<4;y++) { for (var x=0;x<4;x++) {
    let t=textureLoad(prior,vec2i(at)+vec2i(x-1,y-1),0).xy;
    let g=unpack2x16float(t.y);if (g.x!=key || abs(g.y-range)>tolerance) {return c;}
    sum+=unpack4x8unorm(t.x).rgb*wx[x]*wy[y];
  }}
  return saturate(c+.70*clamp(sum-c,vec3f(-.10),vec3f(.10)));
}
@fragment fn resolve(@builtin(position) pos:vec4f)->Result {
  let p=vec2i(pos.xy);let m=textureLoad(surfaces,p,0);let here=textureLoad(positions,p,0);
  if (m.x==0u || (tris[m.x-1u].flags&16384u)!=0u) {
    let bg=textureLoad(background,p,0).rgb;
    let env=select(sky(unit(here.xyz)),(mix(vec3f(energy(bg*bg)),bg*bg,.65)+.015)*cam.sun.w,cam.sky.x!=0.);
    return Result(vec4f(env,0),vec2u(0));
  }
  let t=tris[m.x-1u];let n=ngAt(t,-here.xyz);let mat=unpack4x8unorm(m.y);
  let a=guide(m.x,here.xyz,n,mat.w);let size=vec2f(textureDimensions(hits));
  let at=pos.xy*size/vec2f(cam.film.xy)-.5;let start=vec2i(floor(at));let frac=fract(at);
  var d=vec3f(0);var sp=vec3f(0);var sum=vec2f(0);
  for (var k=0;k<4;k++) {
    let b=vec2i(k&1,k>>1);let q=clamp(start+b,vec2i(0),vec2i(size)-1);
    let h=textureLoad(hits,q,0);let w=support(a,t,h,2.5);if (w==0.) {continue;}
    let f=mix(1.-frac,frac,vec2f(b));let weights=w*f.x*f.y*vec2f(1.,.04+.96*lobe(a,h));
    sum+=weights;d+=textureLoad(smoothD,q,0).rgb*weights.x;sp+=textureLoad(smoothS,q,0).rgb*weights.y;
  }
  // Sparse silhouettes can fall between all four ray samples. Seek the
  // nearest compatible hit, never blend in the old prelit colour buffer.
  if (sum.x<.025 && (t.layers&UNLIT)==0u) {
    for (var y=-1;y<=2;y++) {for (var x=-1;x<=2;x++) {
      let q=clamp(start+vec2i(x,y),vec2i(0),vec2i(size)-1);let h=textureLoad(hits,q,0);
      if (h.x==0u) {continue;}
      let delta=vec2f(q)-at;let kernel=1./(1.+dot(delta,delta));
      let w=kernel*support(a,t,h,4.);if (w<=0.) {continue;}
      d+=textureLoad(smoothD,q,0).rgb*w;sp+=textureLoad(smoothS,q,0).rgb*w;sum+=vec2f(w);
    }}
  }
  var memory=vec2u(0);var rgb=unpack4x8unorm(m.z).rgb;
  if (stable(t) && t.image<=1536u && (stateOf(t.image)&2u)!=0u) {
    let key=f32(t.image);rgb=stablePaint(p,here.xyz,rgb,key);
    memory=vec2u(encode4(vec4f(rgb,1.)),pack2x16float(vec2f(key,length(here.xyz))));
  }
  let base=select(remap(rgb*rgb),vec3f(1),(t.flags&6144u)!=0u);
  var light=d/max(.00001,sum.x)*base+sp/max(.00001,sum.y);
  let strut=t.fixture==LAMP && t.emission==0u && t.layers==0u;
  let supportWeight=select(f32(sum.x>.001),smoothstep(.08,.96,sum.x),strut);
  if (supportWeight<1. && (t.layers&UNLIT)==0u) {
    // No reliable ray texel for this sliver of a character, rail or lamp.
    // Restore contact shadows using deterministic direct illumination.
    var s=surfaceAt(t,here,m);s.p+=n*(dot(t.a-s.p,n)-s.inset);
    let lit=direct(s,t,0.,true,false);let actor=character(s,t);
    let floor=mix(vec3f(energy(cam.floorLight.rgb)),cam.floorLight.rgb,.65)*cam.sun.w;
    let local=lit.d+lit.s+actor.d+actor.s+s.albedo*(1.-s.metal)*floor*(.8*s.cavity);
    light=mix(local,light,supportWeight);
  }
  let range=length(here.xyz);let medium=fogAlong(cam.eye.xyz,unit(here.xyz),range);
  let fade=select(1.,exp(-2.2*sq(range/max(1.,cam.fog.w))),cam.fog.w>0.);
  let source=textureLoad(glow,p,0).rgb*medium.w*fade;
  light=(light*medium.w+medium.rgb)*fade+(1.-fade)*cam.fog.rgb*cam.fog.rgb+source;
  return Result(vec4f(clamp(light,vec3f(0),vec3f(65000)),smoothstep(.12,.96,peak(source))),memory);
}
