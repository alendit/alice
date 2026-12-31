// Two-bounce Ultra integrator. Only the lighting grid is decimated: the
// material, source response, UV coverage and deterministic glow are not.
struct Fixture {sphere:vec4f,power:vec4f,links:vec4u};
struct Area {triangle:u32,cdf:f32};
@group(0) @binding(6) var<storage,read> tree:array<Fixture>;
@group(0) @binding(7) var<storage,read> areas:array<Area>;
fn primarySample(pixel:u32,i:u32)->vec3f {
  let shift=vec3u(hash32(pixel+873u),hash32(pixel+3417u),hash32(pixel+29817u));
  return vec3f((shift+i*vec3u(3518319155u,2882110345u,2360945575u))>>vec3u(8))/16777216.;
}
fn phase(p:vec2u,i:u32)->f32 {
  let xy=p.x^p.y;
  let rank=((p.x&1u)<<3u)|((xy&1u)<<2u)|(p.x&2u)|((xy&2u)>>1u);
  return f32((hash32((p.x>>2u)+(p.y>>2u)*65536u)+(rank<<28u)+i*0x9e3779b9u)>>8u)/16777216.;
}
fn layerSample(slot:u32,id:u32,at:vec2f,dx:vec2f,dy:vec2f)->vec4f {return tileColor(id,at,0u);}
// Same top-eight ranking and tie order as AliceLightList in scene.c. The
// centroid and leaf are computed by the engine, but sorting for all posed
// triangles runs concurrently here, not on the single simulation thread.
@group(0) @binding(22) var<storage,read_write> ranked:array<Tri>;
@group(0) @binding(23) var<storage,read> cells:array<u32>;
@compute @workgroup_size(64) fn rankLights(@builtin(global_invocation_id) index:vec3u) {
  if (index.x>=cam.world.y) {return;}
  let at=cam.world.x+index.x;let info=ranked[at].list;let p=bitcast<vec3f>(info.yzw);
  let start=cells[info.x];let count=cells[info.x+1u]-start;
  var weights:array<f32,8>;var ids:array<u32,8>;
  for (var k=0u;k<8u;k++) {ids[k]=65535u;}
  for (var i=0u;i<select(count,cam.counts.z,count==0u);i++) {
    var key=i;if (count>0u) {key=cells[start+i];}
    let l=lights[key];let d=p-l.pos.xyz;let w=abs(l.pos.w)*30000./max(16.,dot(d,d));
    if (w<1. || w<=weights[7] || (l.spot.w!=0. && dot(d,l.spot.xyz)<=0.)) {continue;}
    var j=7u;
    while (j>0u && w>weights[j-1u]) {weights[j]=weights[j-1u];ids[j]=ids[j-1u];j--;}
    weights[j]=w;ids[j]=key;
  }
  for (var i=0u;i<4u;i++) {ranked[at].list[i]=ids[2u*i]|(ids[2u*i+1u]<<16u);}
}
// One-time map calibration. The output is reduced to six scalars, never
// sampled at a path hit. The static scene alone participates in this fit.
struct Pair {direct:vec4f,baked:vec4f};
@group(0) @binding(8) var<storage,read> samples:array<vec4f>;
@group(0) @binding(9) var<storage,read_write> pairs:array<Pair>;
fn reference(t:Tri,p:vec3f,n:vec3f)->vec3f {
  var sum=vec3f(0);
  for (var i=0u;i<9u;i++) {
    if (i==8u) {
      let cosine=dot(n,cam.direction.xyz);
      if (cosine>0. && peak(cam.sun.rgb)>0.) {
        let h=trace(p,cam.direction.xyz,16384.,true,Aperture(),true);
        if (h.id==0u) {sum+=cosine*cam.sun.rgb*h.trans;}
      }
      continue;
    }
    let key=slot(t,i);if (key==MISS) {continue;}
    let l=lights[key];let d=projectSpot(l,l.pos.xyz-p);let dist=max(1.,length(d.xyz));
    if (abs(l.pos.w)*30000.<dist*dist) {continue;}
    let w=saturate(dot(n,d.xyz)/dist)*d.w*min(4.,power(l,dist*dist)/255.);
    if (w<.003) {continue;}
    let h=trace(p,d.xyz/dist,dist-.1,true,Aperture(),true);
    if (h.id==0u) {sum+=w*l.rgb.rgb*sign(l.pos.w)*h.trans;}
  }
  return saturate(sum)*saturate(sum);
}
@compute @workgroup_size(64) fn measure(@builtin(global_invocation_id) index:vec3u) {
  let i=index.x;if (i>=cam.world.x) {return;}
  pairs[i]=Pair();let lm=samples[i];let t=tris[i];
  if (lm.w==0. || t.emission!=0u || (t.flags&6144u)!=0u || i%5u==0u) {return;}
  let p=t.a+(t.u+t.v)/3.;let n=unit(cross(t.u,t.v));let color=lm.rgb;
  let d=max(reference(t,p+n*.15,n),reference(t,p-n*.15,-n));
  pairs[i]=Pair(vec4f(d,1),vec4f(color*color,1));
}
fn importance(f:Fixture,s:Surface)->f32 {
  let d=f.sphere.xyz-s.p;let r=f.sphere.w;let dist=max(length(d),.001);
  return f.power.w*(.06+.94*saturate((dot(s.n,d)+r)/dist))/max(1.,dist*dist+r*r);
}
fn branch(children:vec2u,s:Surface)->f32 {
  let a=tree[children.x-1u];let b=tree[children.y-1u];let l=importance(a,s);let r=importance(b,s);
  return clamp(mix(l/max(1e-20,l+r),a.power.w/max(1e-6,a.power.w+b.power.w),.075),.0001,.9999);
}
fn density(s:Surface,node:u32)->f32 {
  var id=node;var pdf=1./max(1e-6,tree[id-1u].power.w);
  for (var j=0;j<32;j++) {
    let up=tree[id-1u].links.z;
    var pair=cam.extras.zw;if (up!=0u) {pair=tree[up-1u].links.xy;}
    if (all(pair!=vec2u(0))) {let q=branch(pair,s);pdf*=select(1.-q,q,id==pair.x);}
    if (up==0u) {break;}id=up;
  }
  return pdf;
}
fn mis(a:f32,b:f32)->f32 {return a*a/max(1e-16,a*a+b*b);}
fn areaPdf(t:Tri,wi:vec3f,dist:f32)->f32 {
  return energy(emitter(t))*sq(dist)/max(.000001,abs(dot(ngAt(t,-wi),wi)));
}
fn directArea(s:Surface,t:Tri,last:bool)->Energy {
  var children=cam.extras.zw;if (all(children==vec2u(0))) {return Energy();}
  var xi=rand();var probability=1.;var leaf:Fixture;
  for (var j=0;j<32;j++) {
    var id=max(children.x,children.y);
    if (all(children!=vec2u(0))) {
      let q=branch(children,s);let left=xi<q;
      id=select(children.y,children.x,left);probability*=select(1.-q,q,left);
      xi=select((xi-q)/(1.-q),xi/q,left);
    }
    leaf=tree[id-1u];if (leaf.links.w!=0u) {break;}children=leaf.links.xy;
  }
  var lo=leaf.links.x;var hi=lo+leaf.links.y-1u;let x=leaf.power.w*xi;
  while (lo<hi) {let mid=(lo+hi)>>1u;if (areas[mid].cdf<x) {lo=mid+1u;} else {hi=mid;}}
  let id=areas[lo].triangle;if (id+1u==s.id) {return Energy();}
  let a=tris[id];let u=sqrt(rand());let v=rand();let bc=u*vec2f(1.-v,v);
  let p=a.a+a.u*bc.x+a.v*bc.y;let delta=p-s.p;let dist=length(delta);
  if (dist<.25 || dot(s.n,delta)<=0.) {return Energy();}
  let wi=delta/dist;let uv=stAt(a,bc);let tex=tileColor(imageId(a.image),uv,0u);
  if (hole(a.flags,tex.a)) {return Energy();}
  let pdf=probability*areaPdf(a,wi,dist)/max(.000001,leaf.power.w);
  let b=evaluate(s,t,wi);
  let e=paintLayers(a,uv,startSurface(a,p,-wi,vec3f(0)),tex,vec4f(0),vec2f(0)).glow;
  let l=Source(wi,e,dist,Aperture(),0.);
  let flux=e*visibility(s,t,l,false)*select(mis(pdf,b.pdf),1.,last)/max(pdf,1e-8);
  return Energy(b.d*flux,b.s*flux);
}
fn bounceSurface(h:Hit,t:Tri,p:vec3f,d:vec3f)->Surface {
  let image=imageId(t.image);let frame=reliefFrame(t,image);var uv=stAt(t,h.bc);
  var s=startSurface(t,p,-d,vec3f(0));let ci=dot(s.ng,-d);
  if (t.relief==2u && frame.depth>.018 && ci>.075) {
    let travel=frame.depth*smoothstep(.075,.58,ci)*(1.-smoothstep(.6,2.1,.22/frame.depth))/ci;
    let shift=offset(frame,d)*travel;var lo=0.;var hi=0.;
    let step=1./clamp(4.+length(shift)*28.8,5.,14.);
    for (var k=0;k<15;k++) {
      if (hi>=1. || tileColor(image,uv+shift*hi,2u).b>=1.-hi) {break;}
      lo=hi;hi+=step;
    }
    for (var k=0;k<2;k++) {
      let m=.5*(lo+hi);if (tileColor(image,uv+shift*m,2u).b>=1.-m) {hi=m;} else {lo=m;}
    }
    uv+=shift*hi;s.p+=d*travel*hi;s.inset=ci*travel*hi;
  }
  let tex=tileColor(image,uv,0u);var mat=vec4f(0);var field=vec3f(0);
  if ((stateOf(image)&1u)!=0u) {mat=tileColor(image,uv,1u);}
  if (frame.depth>0.) {field=tileColor(image,uv,2u).xyz;}
  return finishMaterial(t,s,uv,tex,mat,1.,0.,frame,field,2.,vec2f(64),vec4f(0),vec2f(p.x+p.z,p.y)/1024.);
}
struct VirtualHit {p:vec3f,key:u32,prior:u32,dist:f32};
var<private> reflection:VirtualHit;
// Move the secondary endpoint in the mirror's previous plane, not in
// screen space. A posed object can change IDs even on a static reflector.
fn reflectHit(s:Surface,h:Hit,p:vec3f,old:vec3f)->VirtualHit {
  var endpoint=Previous(p,MISS);var key=MISS;
  if (h.id!=0u) {endpoint=oldSurface(tris[h.id-1u],h.bc,p);key=h.id;}
  var n=s.n;
  if (s.id>cam.world.x) {
    let i=3u*(s.id-1u);let a=attrs[i].prev;
    n=unit(cross(attrs[i+1u].prev-a,attrs[i+2u].prev-a));
    n*=sign(dot(n,s.ng));if (dot(n,n)<.5) {endpoint.id=0u;}
  }
  if ((tris[s.id-1u].flags&2048u)!=0u) {
    let wave=sin(old.xy*vec2f(.062,.091)+cam.oldEye.w*vec2f(1.7,-1.3));
    n=unit(s.ng+vec3f(wave*.045,0));
  }
  let motion=reflect(endpoint.p-old,n)-reflect(p-s.p,s.n);
  return VirtualHit(old-s.wo*h.distance+motion,key,endpoint.id,h.distance);
}
fn walk(initial:Surface,xi:vec3f,lightPhase:f32,old:vec3f,exposed:bool)->Energy {
  var result=Energy();var s=initial;var betaD=vec3f(1);var betaS=vec3f(0);
  var inside=false;var water=false;var hitWeight=1.;
  let sheet=(tris[s.id-1u].flags&6144u)!=0u;
  var mirror=sheet || (s.metal>.48 && s.rough<.32 && xi.x<specChance(s,tris[s.id-1u]));
  for (var depth=0u;depth<=2u;depth++) {
    let t=tris[s.id-1u];let last=depth==2u;let first=depth==0u;
    if ((t.layers&UNLIT)!=0u) {
      if (!first) {result.d+=betaD*s.glow*hitWeight;result.s+=betaS*s.glow*hitWeight;}
      break;
    }
    var wi=vec3f(0);var pdf=0.;
    if ((t.flags&6144u)!=0u) {
      if (last) {break;}
      let ior=select(1.52,1.333,(t.flags&2048u)!=0u);
      let F=mix(sq((ior-1.)/(ior+1.)),1.,fresnel(dot(s.wo,s.n)));
      wi=refract(-s.wo,s.n,select(1./ior,ior,inside));
      let reflectRay=dot(wi,wi)<.5 || select(rand(),xi.x,first)<F;
      if (reflectRay) {wi=reflect(-s.wo,s.n);}
      else {
        if (first) {mirror=false;}
        let tint=mix(vec3f(.98),sqrt(s.albedo),select(.12,.21,ior<1.4));
        betaD*=tint;betaS*=tint;inside=!inside;water=inside && ior<1.4;
      }
      if (first && reflectRay) {betaS=betaD;betaD=vec3f(0);}
    } else {
      let full=(first && exposed) || (depth==1u && sheet);
      // Only the first opaque map hit has a matching receiver-space pass.
      let anchored=first && s.id<=cam.world.x;
      let lit=direct(s,t,select(rand(),lightPhase,first),full,first && !mirror,anchored);
      let area=directArea(s,t,last);
      var diffuse=lit.d+area.d;var spec=lit.s+area.s;
      if (last) {
        let floorRGB=mix(vec3f(energy(cam.floorLight.rgb)),cam.floorLight.rgb,.65)*cam.sun.w;
        diffuse+=s.albedo*(1.-s.metal)*floorRGB*(.8*s.cavity);
      }
      if (first) {
        let actor=character(s,t);result.d+=diffuse+actor.d;result.s+=spec+actor.s;
      } else {
        let light=diffuse+spec+s.glow*hitWeight;result.d+=betaD*light;result.s+=betaS*light;
      }
      if (last) {break;}
      wi=scatter(s,t,select(vec3f(rand(),rand(),rand()),xi,first));let b=evaluate(s,t,wi);pdf=b.pdf;
      if (pdf<1e-8) {break;}
      if (first) {betaD=b.d/pdf;betaS=b.s/pdf;}
      else {let m=(b.d+b.s)/pdf;betaD*=m;betaS*=m;}
    }
    let start=escape(s,t,wi,.075);if (start.w<=0.) {break;}
    betaD*=start.w;betaS*=start.w;
    let h=trace(start.xyz,wi,32768.,false,Aperture(),false);
    if (first && mirror) {reflection=reflectHit(s,h,start.xyz+h.distance*wi,old);}
    let fog=fogAlong(start.xyz,wi,h.distance);var air=fog.rgb;var trans=vec3f(fog.w);
    if (water) {
      let a=exp(-vec3f(.004,.0018,.001)*h.distance);air+=trans*(1.-a)*vec3f(.015,.046,.06);trans*=a;
    }
    result.d+=betaD*air;result.s+=betaS*air;betaD*=trans;betaS*=trans;
    if (h.id==0u) {let c=sky(wi);result.d+=betaD*c;result.s+=betaS*c;break;}
    let next=tris[h.id-1u];hitWeight=1.;
    if (pdf>0. && next.emission!=0u && next.fixture!=0u) {
      hitWeight=mis(pdf,density(s,next.fixture)*areaPdf(next,wi,h.distance));
    }
    s=bounceSurface(h,next,start.xyz+h.distance*wi,wi);
  }
  return result;
}

@group(0) @binding(11) var positions:texture_2d<f32>;
@group(0) @binding(12) var surfaces:texture_2d<u32>;
@group(0) @binding(13) var lastD:texture_2d<f32>;
@group(0) @binding(14) var lastS:texture_2d<f32>;
@group(0) @binding(15) var lastHit:texture_2d<u32>;
@group(0) @binding(16) var lastStats:texture_2d<f32>;
@group(0) @binding(17) var diffuseOut:texture_storage_2d<rgba16float,write>;
@group(0) @binding(18) var specOut:texture_storage_2d<rgba16float,write>;
@group(0) @binding(19) var hitOut:texture_storage_2d<rgba32uint,write>;
@group(0) @binding(20) var statsOut:texture_storage_2d<rgba16float,write>;
@group(0) @binding(21) var airOut:texture_storage_2d<rgba16float,write>;
// Trace each half chord independently. Foreground geometry stops a shaft;
// a player standing inside a lamp never sees an all-screen coloured wash.
@compute @workgroup_size(8,8) fn scatterAir(@builtin(global_invocation_id) id:vec3u) {
  let size=textureDimensions(airOut);if (any(id.xy>=size)) {return;}
  let q=vec2u(rayPixel(vec2f(id.xy),size));
  let v=textureLoad(positions,q,0).xyz;let stop=length(v);let d=unit(v);var air=vec3f(0);
  for (var j=0u;j<cam.extras.x;j++) {
    let a=cam.accents[j];let delta=a.sphere.xyz-cam.eye.xyz;let t=dot(d,delta);let r=a.sphere.w*.85;
    let tangent=delta-t*d;let slab=r*r-dot(tangent,tangent);
    if (slab<=0. || t+r<=0. || t-r>=stop) {continue;}
    let reach=sqrt(slab);let lo=max(.5,t-reach);let hi=min(stop,t+reach);if (hi<=lo) {continue;}
    let span=.5*(hi-lo);let effect=a.params.z<0.;let casing=a.source.w;
    let tint=a.source.rgb/max(.001,peak(a.source.rgb));var strength=select(.011*.46,.026,effect);
    if (!effect && casing==0.) {strength*=smoothstep(.25,.60,1.+peak(-tint));}
    strength*=smoothstep(0.,1.,dot(delta,delta)/(r*r));if (strength<=0.) {continue;}
    for (var k=0;k<2;k++) {
      let dir=delta-d*(lo+span*(.5+f32(k)));
      let stopShort=select(select(4.,11.,a.params.w>0.),0.,casing>0.);
      let h=trace(a.sphere.xyz-dir,unit(dir),length(dir)-stopShort,true,Aperture(casing,1.,LAMP),false);
      if (h.id!=0u) {continue;}
      var mass=0.;
      for (var i=0;i<3;i++) {
        let rel=d*(lo+span*(f32(k)+(f32(i)+.5)/3.))-delta;
        let q2=dot(rel,rel)/(r*r);var density=sq(saturate(1.-q2))/(.069+q2);
        if (casing>0.) {
          let axis=rel*inverseSqrt(5.+dot(rel,rel));let x=.5+.5*cos(17.*axis.x+12.*axis.y+a.params.x);
          density*=.62+1.52*smoothstep(.42,.96,-axis.z)*(.3+x*x);
        }
        mass+=density;
      }
      air+=h.trans*tint*tint*(strength*a.params.y*mass*(span/(3.*r)));
    }
  }
  textureStore(airOut,id.xy,vec4f(min(vec3f(.34),air),stop));
}
// Measure a lighting change at the receiver. Neither a different random
// draw nor the mere presence of a moving light implies an exposure cut.
fn incident(s:Surface,t:Tri,start:u32,n:u32)->vec3f {
  var sum=vec3f(0);
  for (var i=0u;i<n;i++) {
    let l=sourceAt(s,t,start+i);sum+=l.flux*mix(saturate(dot(s.n,l.wi)),1.,l.projection);
  }
  return sum/PI;
}
fn lightChange(s:Surface,t:Tri)->f32 {
  let end=cam.counts.z+cam.counts.w;
  let a=incident(s,t,cam.counts.z,cam.counts.w);let b=incident(s,t,end,cam.world.z);
  var delta=smoothstep(.025,.38,length(a-b)/(.07+max(length(a),length(b))));
  for (var i=0u;i<cam.world.w;i++) {
    let e=lights[end+cam.world.z+i];
    delta=max(delta,e.rgb.x*(1.-smoothstep(.15,.95,distance(s.p,e.pos.xyz)/e.pos.w)));
  }
  return delta;
}
struct History {d:vec4f,s:vec4f,stats:vec4f,weight:vec2f,rough:f32,shadow:u32};
fn reproject(s:Surface,t:Tri,old:Previous,pixel:vec2f)->History {
  var past=History();past.rough=s.rough;
  if (cam.film.w==0u || old.id==0u || (t.flags&32768u)!=0u || any(t.scroll!=vec2f(0))) {return past;}
  let dim=textureDimensions(lastHit);
  let clip=cam.previous*vec4f(old.p,1);if (clip.w<=0.) {return past;}
  // Project motion, not the half-float hit itself. With no motion we
  // must return to the exact same sample, even on a distant surface.
  let shift=(.5+vec2f(.5,-.5)*clip.xy/clip.w-project(s.p))*vec2f(cam.film.xy);
  let at=rayCoord(pixel+shift,dim);
  var tol=clamp(2.5*clip.w/f32(dim.y),1.,8.);
  if (s.id<=cam.world.x) {tol=max(tol,min(.06*clip.w,tol/max(.05,abs(dot(s.ng,s.wo)))));}
  let f=fract(at);var best=.25;
  for (var k=0;k<4;k++) {
    let b=vec2i(k&1,k>>1);let q=vec2i(floor(at))+b;
    if (any(q<vec2i(0)) || any(q>=vec2i(dim))) {continue;}
    let g=textureLoad(lastHit,q,0);if (g.x!=old.id) {continue;}
    let d=location(g)+cam.oldEye.xyz-old.p;
    if (length(d)>tol || abs(dot(s.ng,d))>.42*tol) {continue;}
    let w=mix(1.-f,f,vec2f(b));let a=w.x*w.y;
    past.d+=a*textureLoad(lastD,q,0);past.s+=a*textureLoad(lastS,q,0);
    past.stats+=a*textureLoad(lastStats,q,0);past.weight+=vec2f(a);
    if (a>best) {
      best=a;past.rough=unpack4x8unorm(g.w).w;
      past.shadow=select(0u,g.w&TRACK_MASK,virtualDepth(g)<0. && cam.eye.w!=cam.oldEye.w);
    }
  }
  return past;
}
fn virtualHistory(old:History,hit:VirtualHit,receiver:u32)->History {
  var past=old;past.s=vec4f(0);past.stats.y=0.;past.stats.w=0.;past.weight.y=0.;
  let dim=textureDimensions(lastHit);let clip=cam.previous*vec4f(hit.p,1);
  if (receiver==0u || hit.prior==0u || clip.w<=0.) {return past;}
  let at=rayCoord((.5+vec2f(.5,-.5)*clip.xy/clip.w)*vec2f(cam.film.xy),dim);let f=fract(at);
  for (var k=0;k<4;k++) {
    let b=vec2i(k&1,k>>1);let q=vec2i(floor(at))+b;
    if (any(q<vec2i(0)) || any(q>=vec2i(dim))) {continue;}
    let g=textureLoad(lastHit,q,0);let depth=virtualDepth(g);
    if (g.x!=receiver || ((g.w^hit.prior)&TRACK_MASK)!=0u || depth<=0. || abs(depth-hit.dist)>max(3.,.18*hit.dist)) {continue;}
    let w=mix(1.-f,f,vec2f(b));let a=w.x*w.y;
    past.s+=a*textureLoad(lastS,q,0);past.weight.y+=a;
    let m=textureLoad(lastStats,q,0);past.stats.y+=a*m.y;past.stats.w+=a*m.w;
  }
  return past;
}
fn additionalDraw(p:vec2u,s:Surface,h:History,change:f32)->bool {
  let m=h.stats/max(.001,h.weight.x);let u=m.xy+vec2f(.08,.012);
  let noisy=any(m.zw>6.*u*u);let glossy=s.rough<.43 && m.w>1.8*sq(m.y+.018);
  let tile=hash32((p.x>>2u)+65536u*(p.y>>2u))+cam.film.z;
  if (glossy && (tile&3u)==0u) {return true;}
  let exposed=h.weight.x<.5 || change>.25;
  return (exposed || noisy) && (tile&select(7u,3u,exposed))==0u;
}
@compute @workgroup_size(8,8) fn integrate(@builtin(global_invocation_id) id:vec3u) {
  let size=textureDimensions(diffuseOut);if (any(id.xy>=size)) {return;}
  let q=vec2u(rayPixel(vec2f(id.xy),size));
  let pos=textureLoad(positions,q,0);let m=textureLoad(surfaces,q,0);
  if (m.x==0u || (tris[m.x-1u].flags&16384u)!=0u || (tris[m.x-1u].layers&UNLIT)!=0u) {
    textureStore(hitOut,id.xy,guideAt(pos,m,0.,0u));
    textureStore(diffuseOut,id.xy,vec4f(0));textureStore(specOut,id.xy,vec4f(0));
    textureStore(statsOut,id.xy,vec4f(0));return;
  }
  let pixel=id.y*size.x+id.x;let frame=cam.film.z;
  let t=tris[m.x-1u];var s=surfaceAt(t,pos,m);
  // Project fp16 position error back onto the correct triangle plane. Avoid
  // a depth-dependent bias (which makes distant props lose contact shadows).
  s.p+=s.ng*(dot(t.a-s.p,s.ng)-s.inset);
  let prior=oldSurface(t,coordinates(t,s.p),s.p);var past=reproject(s,t,prior,vec2f(q)+.5);
  var change=lightChange(s,t);let split=(t.flags&6144u)!=0u;
  let samples=select(1u,2u,split || additionalDraw(id.xy,s,past,change));
  var diffuse=vec3f(0);var spec=vec3f(0);var hit=VirtualHit();var blocker=0u;
  for (var i=0u;i<samples;i++) {
    let index=frame+i*0x7f4a7c15u;seed=hash32(pixel+index*2654435761u);
    var xi=primarySample(pixel,index);var weight=1./f32(samples);
    if (split) {
      // Trace *both* sides of smooth glass. The visible reflection should
      // not flash once every few dozen frames with a Fresnel coin toss.
      let ior=select(1.52,1.333,(t.flags&2048u)!=0u);
      let F=mix(sq((ior-1.)/(ior+1.)),1.,fresnel(dot(s.wo,s.n)));
      xi.x=f32(i);weight=select(F,1.-F,i!=0u);
    }
    let lit=walk(s,xi,phase(id.xy,index),prior.p,past.weight.x<=.15);
    if (i==0u) {hit=reflection;blocker=shadow;}
    diffuse+=weight*bounded(lit.d,5.);spec+=weight*bounded(lit.s,6.);
  }
  if (!split) {diffuse/=s.albedo;}
  if (blocker!=0u && (blocker^past.shadow)==BLOCKED) {
    // Confirm without light jitter, or a stationary penumbra would reset
    // both histories every time a soft shadow sample crossed the edge.
    let key=blocker&SUN_KEY;let l=sourceAt(s,t,select(key-1u,SUN,key==SUN_KEY));
    _=visibility(s,t,l,false);blocker=key|select(0u,BLOCKED,posedBlocker);
    if (blocker!=past.shadow) {change=1.;}
  }
  // Forward confirmed lighting changes to the display reconstruction too.
  // Positive depth belongs to a reflected hit and must not be overwritten.
  let event=blocker!=0u || (hit.key==0u && change>0.);
  let depth=select(hit.dist,-1.-change,event);
  textureStore(hitOut,id.xy,guideAt(pos,m,depth,select(hit.key,blocker,blocker!=0u)));
  if (hit.key!=0u && cam.film.w!=0u) {past=virtualHistory(past,hit,prior.id);}
  let l=vec2f(energy(diffuse),energy(spec));let denom=max(past.weight,vec2f(.001));
  let d=past.d/denom.x;let sp=past.s/denom.y;let old=past.stats/denom.xyxy;
  let rel=old.zw/(old.xy*old.xy+vec2f(.01,.0002));
  var cap=mix(vec2f(24,16),vec2f(56,40),saturate(rel));
  if (s.id>cam.world.x) {cap=min(cap,vec2f(9,6));}
  if (split && cam.eye.w!=cam.oldEye.w) {cap=min(cap,vec2f(7,8));}
  let travel=distance(cam.oldEye.xyz,cam.eye.xyz)/max(1.,length(pos.xyz));
  cap.y=mix(cap.y,6.,saturate(travel*select(20.,4.,hit.key!=0u)));
  cap.y=mix(cap.y,1.,smoothstep(.075,.28,abs(past.rough-s.rough)));
  if (hit.key!=MISS && hit.key>cam.world.x) {cap.y=min(cap.y,10.);}
  cap*=mix(vec2f(.45),vec2f(1),past.weight);
  cap=1.+(max(cap,vec2f(1))-1.)*sq(1.-change);
  let count=select(vec2f(1),min(cap,vec2f(d.w,sp.w)+1.),past.weight>vec2f(.15));
  let alpha=1./count;let delta=l-old.xy;
  let stats=vec4f(old.xy+alpha*delta,(1.-alpha)*(old.zw+alpha*delta*delta));
  diffuse=mix(d.rgb,diffuse,alpha.x);spec=mix(sp.rgb,spec,alpha.y);
  textureStore(diffuseOut,id.xy,vec4f(diffuse,count.x));textureStore(specOut,id.xy,vec4f(spec,count.y));
  textureStore(statsOut,id.xy,min(stats,vec4f(65000.)));
}
