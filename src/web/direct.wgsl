// Direct lighting and visibility shared between path samples and tiny
// silhouettes that fall between them. Use the same BRDF and ray scene.
struct Node {lo:vec3f,count:u32,hi:vec3f,end:u32,ids:vec4u};
struct Light {pos:vec4f,rgb:vec4f,spot:vec4f};
@group(0) @binding(4) var<storage,read> nodes:array<Node>;
@group(0) @binding(5) var<storage,read> lights:array<Light>;
const MISS=0xffffffffu;
const SUN=0xfffffffeu;
var<private> seed:u32;
var<private> posedBlocker:bool;
var<private> shadow:u32;
fn hash32(x:u32)->u32 {
  var v=(x^(x>>16u))*0x7feb352du;v=(v^(v>>15u))*0x846ca68bu;return v^(v>>16u);
}
fn rand()->f32 {seed=hash32(seed+0x9e3779b9u);return f32(seed>>8u)/16777216.;}
fn hole(flags:u32,alpha:f32)->bool {
  let threshold=flags&255u;return threshold!=0u && (alpha<f32(threshold)/255.)!=((flags&256u)!=0u);
}
struct Aperture {radius:f32,loss:f32,role:u32};
struct Hit {id:u32,distance:f32,bc:vec2f,trans:vec3f};
fn trace(p:vec3f,dir:vec3f,limit:f32,shadow:bool,ap:Aperture,worldOnly:bool)->Hit {
  var h=Hit(0u,limit,vec2f(0),vec3f(1));
  let inv=select(vec3f(1e20),vec3f(1)/dir,abs(dir)>vec3f(1e-10));
  var last=-1.;var loss=ap.loss;
  for (var k=0u;k<select(2u,1u,worldOnly);k++) {
    var i=0u;let base=select(0u,cam.counts.x,k!=0u);
    while (i<cam.counts[k]) {
      let b=nodes[base+i];let a=(b.lo-p)*inv;let z=(b.hi-p)*inv;
      let lo=min(a,z);let hi=max(a,z);
      if (max(.035,peak(lo))>min(h.distance,-peak(-hi))) {i=b.end;continue;}
      i++;
      for (var j=0u;j<b.count;j++) {
        let id=b.ids[j];let t=tris[id];
        let v=cross(dir,t.v);let det=dot(t.u,v);
        if (abs(det)<1e-7) {continue;}
        let s=p-t.a;let u=cross(s,t.u);
        let bc=vec3f(dot(s,v),dot(u,dir),dot(u,t.v))/det;
        if (min(bc.x,bc.y)<-.000001 || bc.x+bc.y>1.000001 || bc.z<=.035 || bc.z>=h.distance) {continue;}
        if (ap.radius>0. && limit-bc.z<=ap.radius && t.fixture==ap.role) {h.trans*=loss;loss=1.;continue;}
        if ((t.flags&16384u)!=0u) {continue;}
        if ((t.flags&6399u)!=0u) {
          let c=tileColor(imageId(t.image),stAt(t,bc.xy),0u);
          if (hole(t.flags,c.a)) {continue;}
          if (shadow && (t.flags&6144u)!=0u) {
            if (abs(last-bc.z)>.25) {
              h.trans*=select(mix(vec3f(.96),.72+.18*c.rgb,c.a),vec3f(.76,.86,.90),(t.flags&2048u)!=0u);
              last=bc.z;
            }
            continue;
          }
        }
        h.id=id+1u;h.distance=bc.z;h.bc=bc.xy;
        if (shadow) {return h;}
      }
    }
  }
  return h;
}
fn slot(t:Tri,i:u32)->u32 {
  if (i>=8u) {
    if (i<8u+cam.counts.w) {return cam.counts.z+i-8u;}
    return select(MISS,SUN,peak(cam.sun.rgb)>0.);
  }
  let id=(t.list[i>>1u]>>((i&1u)*16u))&65535u;
  return select(id,MISS,id==65535u);
}
fn projectSpot(l:Light,delta:vec3f)->vec4f {
  var r=l.spot.w;if (r==0.) {return vec4f(delta,1.);}
  let z=-dot(delta,l.spot.xyz);if (z<=0.) {return vec4f(delta,0.);}
  let off=-delta-z*l.spot.xyz;var lateral=length(off);var d=delta;
  if (r<0.) {d+=off*min(1.,-r/max(lateral,.001));lateral=max(0.,lateral+r);r=1.25;}
  return vec4f(d,1.-smoothstep(.8*z*r,z*r,lateral));
}
fn power(l:Light,d2:f32)->f32 {
  let v=abs(l.pos.w)*30000./d2;return select(v,min(v,l.rgb.w),l.rgb.w>0.);
}
// Matched Cook-Torrance sampling and evaluation. Both lobes are evaluated
// for every direction, including the strand-aligned hair response.
fn fresnel(x:f32)->f32 {let m=1.-saturate(x);return sq(sq(m))*m;}
fn geometry(c:f32,a2:f32)->f32 {return 2.*c/max(.00001,c+sqrt(a2+(1.-a2)*c*c));}
fn specChance(s:Surface,t:Tri)->f32 {
  if (t.fixture==HAIR && t.layers==0u) {return 0.;}
  if (s.metal==1. && s.rough<.32) {return 1.;}
  if (s.f0<.03) {return .16+.48*fresnel(dot(s.n,s.wo));}
  return mix(.15,.93,s.metal);
}
struct Response {d:vec3f,s:vec3f,pdf:f32};
fn evaluate(s:Surface,t:Tri,wi:vec3f)->Response {
  let ci=dot(s.n,wi);let co=max(.001,dot(s.n,s.wo));
  if (ci<=0. || dot(s.ng,wi)<=0.) {return Response();}
  let h=unit(wi+s.wo);let ch=saturate(dot(h,s.n));let oh=max(.001,dot(s.wo,h));
  if (t.fixture==HAIR && t.layers==0u) {
    let axis=tangent(t,true);let strand=unit(axis-s.n*dot(s.n,axis));
    let band=saturate(1.-sq(dot(strand,h)));
    let sheen=TINT*s.f0*(.16+.84*sq(sq(sq(band))))*(.45+1.35*ch*ch);
    return Response(s.albedo*(1.-sheen)*(ci/PI),sheen*(ci/PI),ci/PI);
  }
  let a2=sq(max(.003,sq(s.rough)));let D=a2/(PI*sq(ch*ch*(a2-1.)+1.));
  let f0=mix(vec3f(s.f0),s.albedo,s.metal);let F=s.coat*mix(f0,vec3f(1),fresnel(oh));
  let spec=F*D*geometry(co,a2)*geometry(ci,a2)/(4.*co);
  let diffuse=s.albedo*(1.-F)*(1.-s.metal)*(ci/PI);
  return Response(diffuse,spec,mix(ci/PI,D*ch/(4.*oh),specChance(s,t)));
}
fn tangentFrame(n:vec3f,phi:f32)->vec3f {
  let t=unit(cross(n,select(vec3f(1,0,0),vec3f(0,0,1),abs(n.z)<.95)));
  return cos(phi)*t+sin(phi)*cross(n,t);
}
fn scatter(s:Surface,t:Tri,xi:vec3f)->vec3f {
  let diffuse=xi.x>=specChance(s,t);let a=select(max(.003,sq(s.rough)),1.,diffuse);
  let ct=sqrt((1.-xi.y)/(1.+(a*a-1.)*xi.y));
  let h=ct*s.n+sqrt(saturate(1.-ct*ct))*tangentFrame(s.n,2.*PI*xi.z);
  return select(reflect(-s.wo,h),h,diffuse);
}
struct Source {wi:vec3f,flux:vec3f,dist:f32,ap:Aperture,projection:f32};
fn mapLight(c:vec3f)->vec3f {return c*c*(energy(cam.gain.rgb*c)/max(1e-7,energy(c*c)));}
fn sourceAt(s:Surface,t:Tri,key:u32)->Source {
  if (key==SUN) {return Source(cam.direction.xyz,PI*mapLight(cam.sun.rgb)*cam.sun.w,32768.,Aperture(),0.);}
  let l=lights[key];var delta=l.pos.xyz-s.p;
  if (key>=cam.counts.z) {
    let range=l.pos.w;let d2=dot(delta,delta);
    if (d2>=range*range || (l.spot.z!=0. && !moving(t))) {return Source();}
    let height=dot(delta,s.ng);let radial=sqrt(max(0.,d2-height*height));
    let c=l.rgb.rgb*saturate(1.-1.5*radial/range)*saturate(1.-abs(height)/range);
    var flux=c*(2.+c);
    if (l.spot.y!=0.) {
      let reach=min(48.,.25*range);
      flux=c*c*smoothstep(-reach,-.40*reach,height);
      delta+=s.ng*(reach*(1.-smoothstep(0.,reach,height)));
    }
    let dist=max(1.,length(delta));return Source(delta/dist,PI*flux,dist,Aperture(),l.spot.y);
  }
  let spot=projectSpot(l,delta);delta=spot.xyz;
  let d2=max(dot(delta,delta),1.);let dist=sqrt(d2);let strength=power(l,d2)/255.;
  var color=mapLight(l.rgb.rgb);var ap=Aperture();
  if (l.pos.w>0. && l.spot.w==0.) {
    let full=select(.5,min(.5,l.rgb.w/255.),l.rgb.w>0.);
    let tail=sq(1.-saturate(strength/full));
    color*=(1.-tail)*mix(1.,saturate(dot(s.ng,delta)/dist),tail);
    let casing=l.spot.x;
    if (casing>0.) {
      let far=smoothstep(3.*casing,7.*casing,dist);let open=1.-.21*far;
      color*=open;if (far>0.) {ap=Aperture(casing,.79*far/open,LAMP);}
    } else if (l.rgb.w>0.) {ap=Aperture(.68*sqrt(l.pos.w*30000./l.rgb.w),.82,SPORE);}
  }
  let flux=sign(l.pos.w)*color*spot.w*min(4.,strength);
  return Source(delta/dist,PI*flux,dist,ap,0.);
}
fn sourceResponse(s:Surface,t:Tri,l:Source)->Response {
  var b=evaluate(s,t,l.wi);
  if (l.projection>0. && dot(s.ng,l.wi)>0. && dot(s.n,l.wi)>0.) {b.s=mix(b.s,(1.-s.albedo)/PI,l.projection);}
  return b;
}

// Test a light ray against the local height field, then move its origin
// outside the envelope. A ray started under the BSP plane self-occludes.
fn escape(s:Surface,t:Tri,wi:vec3f,bias:f32)->vec4f {
  var p=s.p+s.ng*select(-bias,bias,dot(wi,s.ng)>=0.);let ci=dot(s.ng,wi);
  if (s.inset<.012 || ci<=0.) {return vec4f(p,1);}
  let id=imageId(t.image);let r=reliefFrame(t,id);
  let delta=wi*(s.inset/max(.045,ci));p+=delta+s.ng*max(0.,s.inset-dot(delta,s.ng));
  let uv=t.st+offset(r,s.p-t.a);let shift=offset(r,delta);
  let start=tileColor(id,uv,2u).b;
  let count=u32(clamp(2.+length(shift)*64.*.43,3.,10.));var micro=1.;
  for (var k=1u;k<count;k++) {
    let x=f32(k)/f32(count);let diff=tileColor(id,uv+x*shift,2u).b-mix(start,1.,x);
    micro=min(micro,1.-smoothstep(.025,.09+.12*x,diff));
  }
  return vec4f(p,micro);
}
fn visibility(s:Surface,t:Tri,l:Source,jitter:bool)->vec3f {
  posedBlocker=false;var delta=l.wi*l.dist;
  if (jitter) {delta+=tangentFrame(l.wi,2.*PI*rand())*sqrt(rand())*min(4.,l.dist*.021);}
  let start=escape(s,t,l.wi,.085);delta-=start.xyz-s.p;
  if (start.w<=0.) {return vec3f(0);}
  let d=unit(delta);let limit=length(delta);
  let h=trace(start.xyz,d,limit-.09,true,l.ap,false);
  posedBlocker=h.id>cam.world.x;
  if (h.id!=0u) {return vec3f(0);}
  return h.trans*start.w*fogAlong(start.xyz,d,limit).w;
}
struct Energy {d:vec3f,s:vec3f};
// Keep high-contrast map shadows out of the diffuse path denoiser. This
// is a partition of energy, not a light cutoff: the path estimator still
// receives the complement, including the entire contribution of dim lights.
// Use the geometric normal so normal-map detail cannot switch methods.
const ANCHOR_MIN=.22;
fn anchoredShare(s:Surface,l:Source)->f32 {
  let incident=peak(l.flux)*saturate(dot(s.ng,l.wi))/PI;
  return smoothstep(ANCHOR_MIN,.55,incident);
}
fn pathSource(s:Surface,t:Tri,key:u32,anchored:bool)->Source {
  var l=sourceAt(s,t,key);
  if (anchored && (key<cam.counts.z || key==SUN)) {l.flux*=1.-anchoredShare(s,l);}
  return l;
}
// Complete light proposal per receiver. Draw the primary from a stratified
// CDF, not a random neighbouring surface's list. Dynamic slots are unbounded
// by the eight static BSP candidates. Only the chosen source needs a shadow.
fn direct(s:Surface,t:Tri,x:f32,full:bool,track:bool,anchored:bool)->Energy {
  var sum=0.;var mass:array<f32,9>;var result=Energy();
  for (var i=0u;i<9u+cam.counts.w;i++) {
    let key=slot(t,i);if (key==MISS) {continue;}
    let l=pathSource(s,t,key,anchored);
    if (dot(l.wi,s.n)<=0. || peak(abs(l.flux))<=.0001) {continue;}
    let b=sourceResponse(s,t,l);let m=energy(abs(l.flux)*(b.d+b.s));
    if (full) {
      let flux=l.flux*visibility(s,t,l,false);
      result.d+=b.d*flux;result.s+=b.s*flux;continue;
    }
    if (i<9u) {mass[i]=m;}sum+=m;
  }
  if (full || sum<=0.) {return result;}
  var at=x*sum;
  for (var i=0u;i<9u+cam.counts.w;i++) {
    if (i<9u && at>=mass[i]) {at-=mass[i];continue;}
    let key=slot(t,i);if (key==MISS) {continue;}
    let l=pathSource(s,t,key,anchored);let b=sourceResponse(s,t,l);
    let m=energy(abs(l.flux)*(b.d+b.s));
    if (at>=m || m<=0.) {at-=m;continue;}
    let flux=l.flux*visibility(s,t,l,true)*(sum/m);
    if (track && sum<1.4*m) {
      shadow=select(key+1u,SUN_KEY,key==SUN)|select(0u,BLOCKED,posedBlocker);
    }
    return Energy(b.d*flux,b.s*flux);
  }
  return Energy();
}
fn character(s:Surface,t:Tri)->Energy {
  if (!moving(t) || (!portrait(t) && t.fixture!=CHARACTER)) {return Energy();}
  let rim=1.-smoothstep(.05,.79,dot(s.wo,s.n));let side=dot(s.n,cross(s.wo,vec3f(0,0,1)));
  var split=mix(lampTint(),vec3f(1,.53,.12),smoothstep(-.44,.56,side));
  var fill=.010*vec3f(.88,.76,.91)*(.80+.2*s.n.z);var diffuse=vec3f(0);
  if (portrait(t) && t.layers==0u) {
    fill*=min(vec3f(2),4.*s.albedo);
    if (t.fixture==HAIR) {split*=.29*TINT;}
    else {split*=.38*rim;diffuse+=s.albedo*(.11+.04*s.n.z);fill=vec3f(0);}
  }
  let edge=rim*rim*(.77+.23*s.n.z);
  if (wardrobe(t)) {return Energy(s.albedo*(.14*(1.+.36*s.n.z)+.10*split*edge),vec3f(0));}
  return Energy(diffuse,fill+.185*split*edge);
}
