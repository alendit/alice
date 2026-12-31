// Shared scene contract for the primary, path and reconstruction programs.
// Host layouts: rays.cpp and ../mac/metal.h. Zero is the empty hit; actual
// triangle IDs and layer handles start at one.
struct Accent {sphere:vec4f, params:vec4f, source:vec4f, pixie:vec4f};
struct Medium {lo:vec4f,hi:vec4f,fog:vec4f};
struct Camera {
  eye:vec4f, counts:vec4u, film:vec4u, oldEye:vec4f,
  vp:mat4x4f, previous:mat4x4f,
  sun:vec4f, direction:vec4f, ambient:vec4f, fog:vec4f,
  extras:vec4u, sky:vec4f, world:vec4u,
  gain:vec4f, floorLight:vec4f,
  accents:array<Accent,10>, media:array<Medium,64>,
};
struct Tri {
  a:vec3f, image:u32, u:vec3f, flags:u32, v:vec3f, layers:u32,
  uv:vec4f, st:vec2f, emission:u32, fixture:u32,
  list:vec4u, scroll:vec2f, relief:u32, ordinal:u32,
};
struct Attr {n:vec3f, prior:u32, prev:vec3f, wave:u32};
struct Program {
  image:vec4u, blend:vec4u, transform:array<vec4f,4>, weight:vec4f,
  offset:array<vec4f,4>, tint:array<vec4f,4>, limits:array<vec2f,4>,
};
@group(0) @binding(0) var<uniform> cam:Camera;
@group(0) @binding(1) var<storage,read> tris:array<Tri>;
@group(0) @binding(2) var<storage,read> programs:array<Program>;
@group(0) @binding(3) var<storage,read> atlas:array<u32>;
@group(0) @binding(10) var<storage,read> attrs:array<Attr>;
const PI=3.14159265359;
const UNLIT=0x80000000u;
const LAMP=0xffffffffu;
const CHARACTER=0xfffffffeu;
const FACE=0xfffffffdu;
const BLINK=0xfffffffcu;
const HAIR=0xfffffffbu;
const SPORE=0xfffffffau;
const TINT=vec3f(1,.76,.60);
fn unit(v:vec3f)->vec3f {return v*inverseSqrt(max(1e-20,dot(v,v)));}
fn peak(c:vec3f)->f32 {return max(c.x,max(c.y,c.z));}
fn energy(c:vec3f)->f32 {return dot(c,vec3f(.2126,.7152,.0722));}
fn sq(x:f32)->f32 {return x*x;}
// Store each byte explicitly. In a multiple-output fragment shader some
// Metal-backed browsers drop channels of adjacent pack4x8unorm results.
fn encode4(values:vec4f)->u32 {
  let t=vec4u(saturate(values)*255.+.5);
  return t.r|(t.g<<8u)|(t.b<<16u)|(t.a<<24u);
}
fn remap(c:vec3f)->vec3f {return clamp(c,vec3f(.003),vec3f(.96));}
fn emitter(t:Tri)->vec3f {return unpack4x8unorm(t.emission).rgb;}
fn portrait(t:Tri)->bool {return t.fixture==FACE || t.fixture==BLINK || t.fixture==HAIR;}
fn wardrobe(t:Tri)->bool {return t.fixture==CHARACTER && (t.flags&0xffffffu)==512u && t.layers==0u;}
fn ngAt(t:Tri,wo:vec3f)->vec3f {
  let n=unit(cross(t.u,t.v));return select(n,-n,dot(n,wo)<0.);
}
fn coordinates(t:Tri,p:vec3f)->vec2f {
  let ng=cross(t.u,t.v);let w=ng/max(1e-15,dot(ng,ng));
  return vec2f(dot(cross(t.v,w),p-t.a),dot(cross(w,t.u),p-t.a));
}
fn stAt(t:Tri,bc:vec2f)->vec2f {return t.st+bc.x*t.uv.xy+bc.y*t.uv.zw+t.scroll*cam.eye.w;}
fn moving(t:Tri)->bool {return (t.flags&512u)!=0u;}
fn stable(t:Tri)->bool {return (t.flags&65535u)==0u && all(t.scroll==vec2f(0)) && t.emission==0u;}
fn imageId(i:u32)->u32 {
  if (i<=1536u) {return i;}
  return atlas[6148u+i-1537u];
}
fn imageSize(i:u32)->vec2f {
  let size=atlas[4u*i];return vec2f(vec2u(size&65535u,size>>16u));
}
fn stateOf(i:u32)->u32 {return atlas[4u*i+2u];}
fn tilePixel(i:u32,p:vec2u,plane:u32)->vec4f {
  return unpack4x8unorm(atlas[8192u+4096u*(i*3u+plane)+64u*(p.y&63u)+(p.x&63u)]);
}
fn tileColor(i:u32,uv:vec2f,plane:u32)->vec4f {
  let p=fract(uv)*64.+63.5;let a=vec2u(p);let f=fract(p);
  return mix(mix(tilePixel(i,a,plane),tilePixel(i,a+vec2u(1,0),plane),f.x),
             mix(tilePixel(i,a+vec2u(0,1),plane),tilePixel(i,a+1u,plane),f.x),f.y);
}
fn lampTint()->vec3f {
  let c=vec3f(1.13,.9815,.80);
  return c*(cam.direction.w/energy(c));
}
fn fixture(t:Tri,albedo:vec3f)->vec3f {
  if (t.emission!=0u || (t.layers&UNLIT)!=0u) {return vec3f(0);}
  if (t.fixture==SPORE && t.layers==0u && moving(t)) {
    return smoothstep(.15,.60,peak(albedo))*albedo*(.62+.80*smoothstep(.24,.64,albedo.g));
  }
  if (t.fixture==LAMP) {return 2.45*smoothstep(.42,.82,energy(albedo))*lampTint();}
  return vec3f(0);
}
fn tangent(t:Tri,second:bool)->vec3f {
  let det=t.uv.x*t.uv.w-t.uv.y*t.uv.z;
  return sign(det)*unit(select(t.u*t.uv.w-t.v*t.uv.y,t.v*t.uv.x-t.u*t.uv.z,second));
}
struct Basis {du:vec3f,dv:vec3f,depth:f32,units:f32,response:u32};
const MAX_RELIEF=3.5;
fn reliefFrame(t:Tri,index:u32)->Basis {
  var r:Basis;
  if (t.relief==0u) {return r;}
  let code=atlas[4u*index+1u];let depth=f32(code&65535u)/65536.;
  if (depth==0. || abs(t.uv.x*t.uv.w-t.uv.y*t.uv.z)<1e-8) {return r;}
  let n=cross(t.u,t.v);let w=n/max(1e-12,dot(n,n));
  let i=cross(t.v,w);let j=cross(w,t.u);
  r.du=t.uv.x*i+t.uv.z*j;r.dv=t.uv.y*i+t.uv.w*j;
  let rate=max(length(r.du),length(r.dv));
  if (rate>1e-7) {r.depth=min(MAX_RELIEF,depth/rate);r.units=depth;r.response=code>>16u;}
  return r;
}
fn offset(r:Basis,v:vec3f)->vec2f {return vec2f(dot(r.du,v),dot(r.dv,v));}
fn major(x:vec2f,y:vec2f)->f32 {
  let xx=dot(x,x);let yy=dot(y,y);
  return sqrt(max(1e-8,.5*(xx+yy+length(vec2f(xx-yy,2.*dot(x,y))))));
}
struct Surface {
  p:vec3f,ng:vec3f,n:vec3f,wo:vec3f,albedo:vec3f,glow:vec3f,
  rough:f32,metal:f32,coat:f32,f0:f32,cavity:f32,inset:f32,id:u32,
};
fn startSurface(t:Tri,p:vec3f,wo:vec3f,normal:vec3f)->Surface {
  var s:Surface;s.id=t.ordinal+1u;s.p=p;s.wo=wo;s.ng=ngAt(t,wo);s.n=s.ng;
  let n=unit(normal)*sign(dot(normal,s.ng));
  if (dot(n,s.ng)>.55 && dot(n,wo)>.1) {s.n=n;}
  s.rough=max(.035,f32(t.flags>>24u)/255.);s.f0=.04;s.cavity=1.;s.coat=1.;
  if ((t.flags&6144u)==0u) {s.metal=smoothstep(.25,.53,f32((t.flags>>16u)&255u)/255.);}
  if ((t.flags&2048u)!=0u) {
    let wave=sin(p.xy*vec2f(.062,.091)+cam.eye.w*vec2f(1.7,-1.3));s.n=unit(s.ng+vec3f(wave*.045,0));
  }
  return s;
}
struct Previous {p:vec3f,id:u32};
fn oldSurface(t:Tri,bc:vec2f,p:vec3f)->Previous {
  if (t.ordinal<cam.world.x) {return Previous(p,t.ordinal+1u);}
  let i=3u*t.ordinal;let a=attrs[i];
  return Previous(a.prev+(attrs[i+1u].prev-a.prev)*bc.x+(attrs[i+2u].prev-a.prev)*bc.y,a.prior);
}
fn project(p:vec3f)->vec2f {
  let q=cam.vp*vec4f(p,1);return .5+vec2f(.5,-.5)*q.xy/max(.0001,q.w);
}
// Rays read a whole display pixel, not the mathematical centre of a grid
// cell. Invert that same rounding for both history and reconstruction. The
// spacing can alternate by a pixel when the frame budget changes the grid.
fn rayPixel(q:vec2f,grid:vec2u)->vec2f {
  return floor((q+.5)*vec2f(cam.film.xy)/vec2f(grid));
}
fn rayCoord(pixel:vec2f,grid:vec2u)->vec2f {
  let left=ceil(floor(pixel+.5)*vec2f(grid)/vec2f(cam.film.xy)-.5)-1.;
  let a=rayPixel(left,grid);let b=rayPixel(left+1.,grid);
  return left+(pixel-.5-a)/(b-a);
}
fn surfaceAt(t:Tri,pos:vec4f,packed:vec4u)->Surface {
  let mat=unpack4x8unorm(packed.y);let base=unpack4x8unorm(packed.z);let finish=unpack4x8unorm(packed.w);
  let wo=unit(-pos.xyz);
  return Surface(pos.xyz+cam.eye.xyz,ngAt(t,wo),unit(mat.xyz*2.-1.),wo,remap(base.rgb*base.rgb),vec3f(0),
                 mat.w,base.w,finish.x,.10*finish.y,finish.z,pos.w,packed.x);
}

fn fogAlong(p:vec3f,dir:vec3f,dist:f32)->vec4f {
  var fog=vec4f(0,0,0,1);let inv=1./select(dir,vec3f(.000001),abs(dir)<vec3f(.000001));
  for (var i=0u;i<cam.extras.y;i++) {
    let m=cam.media[i];let a=(m.lo.xyz-p)*inv;let b=(m.hi.xyz-p)*inv;
    let lengthIn=min(dist,-peak(-max(a,b)))-max(0.,peak(min(a,b)));
    if (lengthIn<=0.) {continue;}
    let t=exp(-lengthIn*m.fog.w);
    fog=vec4f(fog.rgb+fog.w*(1.-t)*m.fog.rgb*m.fog.rgb,fog.w*t);
  }
  return fog;
}
fn sky(dir:vec3f)->vec3f {
  var env=max(cam.floorLight.rgb,cam.ambient.rgb*cam.ambient.rgb)+cam.sun.rgb*.16;
  env=max(env,vec3f(.025))*(.75+.45*saturate(dir.z));
  if (cam.sky.y>0.) {
    let h=cam.sky.z;let z=dir.z*4096.;let d=sqrt(z*z+h*(8192.+h))-z;
    let uv=acos(clamp(dir.xy*d/(4096.+h),vec2f(-1),vec2f(1)));
    let program=programs[u32(cam.sky.y)-1u];var c=vec3f(0);
    for (var j=0u;j<4u;j++) {
      let id=program.image[j];if (id==0u) {continue;}
      let m=program.transform[j];let a=tileColor(id,uv*m.xy+m.zw*cam.eye.w,0u);
      let blend=program.blend[j];let src=blend&15u;let dst=blend&240u;
      c=a.rgb*program.weight[j]*select(select(vec3f(1),c,src==3u),vec3f(a.a),src==5u)+
        c*select(select(0.,1.-a.a,dst==96u),1.,dst==32u);
    }
    env=c*c;
  } else if (cam.fog.w>0. && cam.sky.x==0.) {env=cam.fog.rgb*cam.fog.rgb;}
  return (mix(vec3f(energy(env)),env,.65)+.015)*cam.sun.w;
}

// Keep the full identity while storing the same camera-relative half-float
// coordinates as the G-buffer. Distances are compared in world units.
fn location(g:vec4u)->vec3f {return vec3f(unpack2x16float(g.y),unpack2x16float(g.z).x);}
// Positive depth tracks a reflected hit. Negative values encode a shadow
// key (zero if absent) and change strength as -(1 + change). The 24 low
// bits are sufficient: the triangle binding holds under 1.2M IDs.
const TRACK_MASK=0xffffffu;
const BLOCKED=0x800000u;
const SUN_KEY=0x7fffffu;
fn guideAt(pos:vec4f,m:vec4u,depth:f32,key:u32)->vec4u {
  return vec4u(m.x,pack2x16float(pos.xy),pack2x16float(vec2f(pos.z,depth)),(m.y&0xff000000u)|(key&TRACK_MASK));
}
fn virtualDepth(g:vec4u)->f32 {return unpack2x16float(g.z).y;}
fn bounded(c:vec3f,k:f32)->vec3f {
  let rgb=max(c,vec3f(0));return rgb*min(1.,k/max(.00001,energy(rgb)));
}
