// Hybrid path lighting for the playable game. Primary hits come from the live
// rasterizer. Secondary hits are real triangles, including off-screen BSP.
struct Camera {
  eye:vec4f, grid:vec4f, dim:vec4f, counts:vec4u,
  previous:mat4x4f, oldEye:vec4f, vp:mat4x4f, film:vec4f,
};
struct Tri { a:vec3f, id:u32, u:vec3f, s:f32, v:vec3f, t:f32, uv:vec4f };
struct Node { lo:vec3f, first:i32, hi:vec3f, end:i32 };
struct Light { pos:vec4f, rgb:vec4f, spot:vec4f };
struct Cell { ids:array<u32,8> };
@group(0) @binding(0) var<uniform> cam:Camera;
@group(0) @binding(1) var<storage,read> nodes:array<Node>;
@group(0) @binding(2) var<storage,read> triangles:array<Tri>;
@group(0) @binding(3) var<storage,read> moving:array<Node>;
@group(0) @binding(4) var<storage,read> poses:array<Tri>;
@group(0) @binding(5) var<storage,read> lights:array<Light>;
@group(0) @binding(6) var<storage,read> cells:array<Cell>;
@group(0) @binding(7) var<storage,read> pixels:array<u32>;
@group(0) @binding(8) var positions:texture_2d<f32>;
@group(0) @binding(9) var surfaces:texture_2d<f32>;
@group(0) @binding(10) var paint:texture_2d<f32>;
@group(0) @binding(11) var history:texture_2d<f32>;
@group(0) @binding(12) var previous:texture_2d<f32>;
@group(0) @binding(13) var lighting:texture_storage_2d<rgba16float,write>;
@group(0) @binding(14) var current:texture_storage_2d<rgba16float,write>;
struct Accent { sphere:vec4f, color:vec4f, params:vec4f, pixie:vec4f };
@group(0) @binding(15) var<storage,read> accents:array<Accent>;
@group(0) @binding(16) var air:texture_storage_2d<rgba8unorm,write>;
fn unit(v:vec3f)->vec3f {return v*inverseSqrt(max(1e-16,dot(v,v)));}
fn peak(c:vec3f)->f32 {return max(c.x,max(c.y,c.z));}
fn energy(c:vec3f)->f32 {return dot(c,vec3f(.2126,.7152,.0722));}
var<private> seed:u32;
fn rand()->f32 {
  seed=seed*747796405u+2891336453u;
  let a=((seed>>((seed>>28u)+4u))^seed)*277803737u;
  return f32((a>>22u)^a)*(1./4294967296.);
}
fn sphere()->vec3f {
  let z=2.*rand()-1.; let a=6.283185*rand();
  return vec3f(sqrt(max(0.,1.-z*z))*vec2f(cos(a),sin(a)),z);
}
struct Hit { distance:f32, color:vec3f, n:vec3f, glow:vec3f };
fn texel(t:Tri,bc:vec2f)->vec4f {
  let uv=vec2f(t.s,t.t)+t.uv.xy*bc.x+t.uv.zw*bc.y;
  let xy=vec2u(fract(uv)*32.);
  return unpack4x8unorm(pixels[(t.id&2047u)*1024u+32u*xy.y+xy.x]);
}
fn trace(p:vec3f,dir:vec3f,limit:f32,shadow:bool)->Hit {
  var hit=Hit(limit,vec3f(0),vec3f(0),vec3f(0));
  let inv=select(vec3f(1e20),vec3f(1)/dir,abs(dir)>vec3f(1e-10));
  for (var tree=0u;tree<2u;tree++) {
    var i=0;
    while (i<i32(cam.counts[tree])) {
      var box:Node;
      if (tree==0u) {box=nodes[i];} else {box=moving[i];}
      let a=(box.lo-p)*inv; let b=(box.hi-p)*inv;
      let lo=min(a,b); let hi=max(a,b);
      if (max(max(lo.x,lo.y),max(lo.z,.065))>min(min(hi.x,hi.y),min(hi.z,hit.distance))) {
        i=select(i+1,box.end,box.end>0);continue;
      }
      i++;
      for (var k=box.first;k<box.first-box.end;k++) {
        var t:Tri;
        if (tree==0u) {t=triangles[k];} else {t=poses[k];}
        let crossV=cross(dir,t.v); let det=dot(t.u,crossV);
        if (abs(det)<1e-7) {continue;}
        let offset=p-t.a; let crossU=cross(offset,t.u);
        let bc=vec3f(dot(offset,crossV),dot(crossU,dir),dot(crossU,t.v))/det;
        if (min(bc.x,bc.y)<-.000001 || bc.x+bc.y>1.000001 || bc.z<=.065 || bc.z>=hit.distance) {continue;}
        let cut=(t.id>>11u)&255u;
        if (cut!=0u && (texel(t,bc.xy).a<f32(cut)/255.)!=((t.id&0x80000u)!=0u)) {continue;}
        hit.distance=bc.z;
        if (shadow) {return hit;}
        let color=texel(t,bc.xy).rgb;
        hit.color=color*color;
        hit.n=unit(cross(t.u,t.v))*sign(det);
        hit.glow=vec3f((vec3u(t.id)>>vec3u(20,24,28))&vec3u(15))/15.;
      }
    }
  }
  return hit;
}
fn cell(p:vec3f)->u32 {
  let a=vec3u(clamp(floor((p-cam.grid.xyz)/cam.grid.w),vec3f(0),cam.dim.xyz-1.));
  return a.x+u32(cam.dim.x)*(a.y+u32(cam.dim.y)*a.z);
}
// Match native Ultra's fixed-energy map hue, not a red/blue fixture test.
fn mapLight(l:Light,strength:f32,incidence:f32)->vec3f {
  let c=l.rgb.rgb; let linear=c*c;
  let source=linear*(energy(c)/max(1e-6,energy(linear)));
  if (l.pos.w<=0 || l.spot.w!=0) {return source;}
  let full=select(.5,min(.5,l.rgb.w/255.),l.rgb.w>0);
  let tail=1.-saturate(strength/full);
  return source*(1.-tail*tail)*mix(1.,saturate(incidence),tail*tail);
}
// A dynamic light elsewhere on the map shouldn't shorten all history.
// Set this only if this path actually has a dynamic light candidate.
var<private> dynamicLight:bool;
// Importance resample at the actual surface. One visibility ray, including
// for a large overlapping set of lights, with inverse probability weighting.
fn direct(p:vec3f,n:vec3f,view:vec3f,rough:f32,metal:f32,actor:bool)->vec3f {
  var total=0.; var contribution=vec3f(0); var targetPos=vec3f(0);
  let index=cell(p); let count=u32(cam.dim.w);
  let exponent=clamp(2./(rough*rough*rough*rough)-2.,1.,100.);
  for (var j=0u;j<8u+cam.counts.z;j++) {
    let dynamic=j>=8u;
    var id=count+j-8u;
    if (!dynamic) {
      let key=cells[index].ids[j];
      if (key==0u) {j=7u;continue;}
      id=key-1u;
    }
    let l=lights[id]; let to=l.pos.xyz-p;
    let d2=max(1.,dot(to,to)); let d=sqrt(d2); let cosine=dot(to,n)/d;
    if (cosine<=0.) {continue;}
    var radiance:vec3f;
    if (dynamic) {
      if (d>=l.pos.w || (l.spot.z>0 && !actor)) {continue;}
      radiance=l.rgb.rgb*(1.-d/l.pos.w)*select(1.,1.4,l.spot.y>0);
    } else {
      var power=abs(l.pos.w)*30000./d2;
      if (l.rgb.w>0.) {power=min(power,l.rgb.w);}
      if (l.spot.w>0.) {
        let z=dot(-to,l.spot.xyz); if (z<=0.) {continue;}
        power*=1.-smoothstep(z*l.spot.w*.8,z*l.spot.w,length(to+z*l.spot.xyz));
      }
      let strength=min(power/255.,4.);
      radiance=mapLight(l,strength,cosine)*sign(l.pos.w)*strength;
    }
    // Broad matte highlights, with a tighter lobe only on authored gloss.
    let h=unit(to/d+view);
    let spec=(.018+metal*.36)*min(2.,(exponent+2.)*.125*pow(saturate(dot(n,h)),exponent));
    let value=radiance*cosine*(1.+spec);
    let weight=peak(abs(value));
    if (weight<.002) {continue;}
    dynamicLight=dynamicLight || dynamic;
    total+=weight;
    if (rand()*total<weight) {contribution=value/weight;targetPos=l.pos.xyz;}
  }
  if (total==0.) {return vec3f(0);}
  let dir=targetPos-p+sphere()*1.4; let limit=length(dir)-.35;
  if (trace(p,unit(dir),limit,true).distance<limit) {return vec3f(0);}
  return contribution*total;
}
fn path(p:vec3f,n:vec3f,eye:vec3f,rough:f32,metal:f32,actor:bool)->vec3f {
  let lit=direct(p,n,eye,rough,metal,actor);
  let glossy=metal>0. && rand()<metal;
  let diffuse=unit(n+sphere());
  var dir=diffuse;
  if (glossy) {dir=unit(mix(reflect(-eye,n),diffuse,rough*rough));}
  let h=trace(p,dir,560.,false);
  var bounce=vec3f(.11,.12,.13)*(.7+.3*dir.z);
  var ao=1.;
  if (h.distance<560.) {
    let q=p+h.distance*dir+.12*h.n;
    let indirect=direct(q,h.n,-dir,1.,0.,false);
    bounce=h.color*(.09+max(indirect,vec3f(0)))+h.glow;
    ao=smoothstep(0.,42.,h.distance);
  }
  return clamp(lit+min(bounce,vec3f(1.6))*select(.52,1.1,glossy)-.18*(1.-ao),vec3f(-.5),vec3f(4));
}
// Integrate only the visible chord of a local light volume. Shadow it at the
// midpoint, stop at the hit and fade out when the eye is inside the source.
fn scatter(v:vec3f)->vec3f {
  let stop=length(v); let d=unit(v); var light=vec3f(0);
  for (var i=0u;i<u32(cam.film.z);i++) {
    let a=accents[i];let delta=a.sphere.xyz-cam.eye.xyz;
    let t=dot(d,delta);let r=a.sphere.w;let tangent=delta-t*d;
    let slab=r*r-dot(tangent,tangent);
    if (slab<=0. || t+r<=0. || t-r>=stop) {continue;}
    let reach=sqrt(slab);let lo=max(.5,t-reach);let hi=min(stop,t+reach);
    if (hi<=lo) {continue;}
    let dir=delta-.5*(lo+hi)*d;
    let limit=length(dir)-max(3.,a.color.w);
    if (limit>.1 && trace(a.sphere.xyz-dir,unit(dir),limit,true).distance<limit) {continue;}
    var density=0.;
    for (var j=0;j<6;j++) {
      let q=(delta-d*mix(lo,hi,(f32(j)+.5)/6.))/r;let q2=dot(q,q);
      let h=saturate(1.-q2);density+=h*h/(.069+q2);
    }
    let power=select(.0024,.014,a.params.y>0.)*a.params.x*smoothstep(0.,1.,dot(delta,delta)/(r*r));
    light+=a.color.rgb*a.color.rgb*power*density*((hi-lo)/(6.*r));
  }
  return min(vec3f(.28),light);
}
@compute @workgroup_size(8,8) fn integrate(@builtin(global_invocation_id) id:vec3u) {
  let dim=textureDimensions(lighting);
  if (any(id.xy>=dim)) {return;}
  let xy=vec2u((vec2f(id.xy)+.5)*vec2f(textureDimensions(positions))/vec2f(dim));
  let v=textureLoad(positions,xy,0);
  textureStore(current,id.xy,v);
  textureStore(air,id.xy,vec4f(scatter(v.xyz),1.));
  if (v.w<.5) {textureStore(lighting,id.xy,vec4f(0));return;}
  seed=(id.y*dim.x+id.x)*134775813u+cam.counts.w*2654435761u;
  let surface=textureLoad(surfaces,xy,0); let n=unit(2.*surface.rgb-1.);
  let p=v.xyz+cam.eye.xyz;
  let bias=clamp(length(v.xyz)*.00075,.10,.9);
  let actor=v.w==2.;
  var value=path(p+n*bias,n,unit(-v.xyz),surface.a,textureLoad(paint,xy,0).w,actor);
  var weight=1.;
  // Reproject only matching surfaces. Cap history on moving characters and
  // near dynamic lighting, and invalidate it on cuts, size and mode changes.
  let q=cam.previous*vec4f(p,1.);
  if (cam.oldEye.w>0. && q.w>0.) {
    let uv=q.xy/q.w*vec2f(.5,-.5)+.5;
    let old=vec2i(uv*vec2f(dim));
    if (all(uv>=vec2f(0)) && all(uv<vec2f(1))) {
      let prev=textureLoad(previous,old,0);
      let delta=prev.xyz+cam.oldEye.xyz-p;
      let tol=max(.8,2.4*length(v.xyz)/f32(dim.y));
      if (prev.w==v.w && length(delta)<tol && abs(dot(n,delta))<.32*tol) {
        let h=textureLoad(history,old,0);
        weight=1.+min(h.w,select(18.,4.,actor || dynamicLight || v.w==1.));
        value=mix(h.rgb,value,1./weight);
      }
    }
  }
  textureStore(lighting,id.xy,vec4f(value,weight));
}
// World-space motes, projected and depth-tested at display resolution. The
// fourth quad follows the original animated spark only while it exists.
struct Particle { @builtin(position) clip:vec4f, @location(0) st:vec2f, @location(1) color:vec4f };
@vertex fn mote(@builtin(instance_index) index:u32,@builtin(vertex_index) vertex:u32)->Particle {
  let a=accents[index/4u];let fly=index%4u;let spark=fly==3u;
  if (a.color.w<=0. || (spark && a.pixie.w==0.)) {return Particle(vec4f(2,2,2,1),vec2f(0),vec4f(0));}
  let t=cam.eye.w;let phase=a.params.z+f32(fly)*2.0944;
  let angle=phase+t*(.24+.07*f32(fly))+.28*sin(.71*t+phase);
  let offset=vec3f(cos(angle),sin(angle),.66*sin(.56*t+phase*2.7));
  let radius=a.color.w*(1.34+.21*sin(.57*t+phase));
  let p=select(a.sphere.xyz+offset*radius,a.pixie.xyz,spark);
  let uv=vec2f(f32(vertex&1u),f32(vertex>>1u))*2.-1.;
  var clip=cam.vp*vec4f(p,1.);let z=max(1.,clip.w);
  let scale=cam.film.y/640.;
  let size=select(clamp(1900./z,5.,12.)*scale,clamp(2800./z,2.,80.)*scale,spark);
  let power=select(.65+.35*sin(t*1.6+phase),1.,spark)*a.params.x*(1.-smoothstep(335.,650.,z));
  clip=vec4f(clip.xy+uv*size*clip.w/cam.film.xy,.5*(clip.z+clip.w),clip.w);
  return Particle(clip,uv,vec4f(power*select(vec3f(1,.72,.34),vec3f(1,.006,.70),spark),f32(fly)));
}
@fragment fn glow(i:Particle)->@location(0) vec4f {
  let r=dot(i.st,i.st);
  if (i.color.a>2.5) {return vec4f(i.color.rgb*exp(-6.*r)+i.color.r*exp(-105.*r),0.);}
  return vec4f(i.color.rgb*(exp(-22.*r)+.10*exp(-5.*r)),0.);
}
