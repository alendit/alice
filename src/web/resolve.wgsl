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

// The adaptive ray grid can skip many world units between adjacent taps,
// especially looking along a wall or under a beam. Each display hit needs
// its own visibility cell. Batch just the visible part of each map triangle
// into a temporary grid, in a basis that doesn't move with the camera.
const SHADOW_STEP=3.;
struct Plane {u:vec3f,v:vec3f,n:vec3f};
fn shadowPlane(t:Tri)->Plane {
  let n=ngAt(t,cam.eye.xyz-t.a);
  let u=unit(cross(n,select(vec3f(1,0,0),vec3f(0,0,1),abs(n.z)<.95)));
  return Plane(u,cross(n,u),n);
}
fn shadowUV(plane:Plane,p:vec3f)->vec2f {
  return vec2f(dot(p,plane.u),dot(p,plane.v))/SHADOW_STEP;
}
fn corner(plane:Plane,t:Tri,xy:vec2i,key:u32)->u32 {
  var s:Surface;s.ng=plane.n;
  let p=vec2f(xy)*SHADOW_STEP;
  s.p=plane.n*dot(t.a,plane.n)+p.x*plane.u+p.y*plane.v;
  let l=sourceAt(s,t,key);if (dot(s.ng,l.wi)<=0.) {return 0u;}
  return encode4(vec4f(visibility(s,t,l,false),0));
}
fn mapSlot(t:Tri,i:u32)->u32 {return slot(t,select(i,8u+cam.counts.w,i==8u));}
struct Extent {left:atomic<i32>,top:atomic<i32>,right:atomic<i32>,bottom:atomic<i32>};
struct Grid {lo:vec2i,size:vec2u,mask:u32,base:u32};
struct Tile {id:u32,key:u32,start:u32};
struct Batch {count:atomic<u32>,written:atomic<u32>,tiles:array<Tile>};
@group(0) @binding(22) var<storage,read_write> extents:array<Extent>;
@group(0) @binding(23) var<storage,read_write> grids:array<Grid>;
@group(0) @binding(24) var<storage,read_write> batch:Batch;
@group(0) @binding(25) var<storage,read_write> samples:array<u32>;
// Zero marks an empty extent. These coarse bounds only determine which
// values to precompute, never which shadow is returned for a pixel.
const EXTENT_BIAS=1048576;
@compute @workgroup_size(8,8) fn mark(@builtin(global_invocation_id) id:vec3u) {
  // One representative per 8x8 block of the full-resolution G-buffer.
  let p=8u*id.xy+4u;if (any(p>=cam.film.xy)) {return;}
  let hit=textureLoad(surfaces,p,0).x;if (hit==0u || hit>cam.world.x) {return;}
  let i=hit-1u;let t=tris[i];if ((t.flags&(16384u|6144u))!=0u || (t.layers&UNLIT)!=0u) {return;}
  let cell=vec2i(floor(shadowUV(shadowPlane(t),textureLoad(positions,p,0).xyz+cam.eye.xyz)));
  atomicMax(&extents[i].left,EXTENT_BIAS-cell.x);atomicMax(&extents[i].top,EXTENT_BIAS-cell.y);
  atomicMax(&extents[i].right,EXTENT_BIAS+cell.x);atomicMax(&extents[i].bottom,EXTENT_BIAS+cell.y);
}
// Can any point in this rectangle reach the same incident energy cutoff
// as anchoredShare? Bound unattenuated colour, light distance and cosine
// conservatively, including the relief envelope and any spot aperture.
fn reaches(t:Tri,a:Plane,mid:vec2f,radius:vec2f,key:u32)->bool {
  if (key==SUN) {return peak(mapLight(cam.sun.rgb))*cam.sun.w*dot(a.n,cam.direction.xyz)>=ANCHOR_MIN;}
  let l=lights[key];let p=l.pos.xyz;let z=dot(p-t.a,a.n);let extra=max(0.,-l.spot.w);
  let height=z+MAX_RELIEF+extra;if (height<=0.) {return false;}
  let v=max(vec2f(0),abs(vec2f(dot(p,a.u),dot(p,a.v))-mid)-radius);
  let dist=max(1.,sqrt(dot(v,v)+sq(max(0.,z)))-extra-.1);
  let strength=abs(l.pos.w)*30000./255.;let cosine=min(1.,height/dist);
  return strength*cosine*peak(abs(mapLight(l.rgb.rgb)))>=ANCHOR_MIN*dist*dist;
}
fn candidates(t:Tri,a:Plane,lo:vec2i,size:vec2u)->u32 {
  let radius=.5*(vec2f(size)-1.)*SHADOW_STEP;let mid=vec2f(lo)*SHADOW_STEP+radius;
  var mask=0u;
  for (var i=0u;i<9u;i++) {
    let key=mapSlot(t,i);
    if (key!=MISS && reaches(t,a,mid,radius,key)) {mask|=1u<<i;}
  }
  return mask;
}
fn tileCount(size:vec2u)->u32 {return (size.x*size.y+63u)/64u;}
@compute @workgroup_size(64) fn schedule(@builtin(global_invocation_id) index:vec3u) {
  let id=index.x;if (id>=cam.world.x) {return;}
  let left=atomicLoad(&extents[id].left);
  if (left==0) {grids[id]=Grid();return;}
  // Pad both sides by one cell, plus the upper vertex of the last cell.
  let lo=vec2i(EXTENT_BIAS-1)-vec2i(left,atomicLoad(&extents[id].top));
  let hi=vec2i(atomicLoad(&extents[id].right),atomicLoad(&extents[id].bottom))-vec2i(EXTENT_BIAS-2);
  let size=vec2u(hi-lo+1);let t=tris[id];var mask=candidates(t,shadowPlane(t),lo,size);
  grids[id]=Grid(lo,size,mask,MISS);
  let limit=arrayLength(&batch.tiles);
  if (mask==0u || size.y>64u*limit/size.x) {return;}
  // One row-major grid per light, aligned to whole 64-lane jobs. Only
  // publish complete grids; the queue may fill before all receivers fit.
  let per=tileCount(size);let count=per*countOneBits(mask);
  if (count>limit || atomicLoad(&batch.count)>=limit) {return;}
  var tile=atomicAdd(&batch.count,count);if (tile+count>limit) {return;}
  atomicMax(&batch.written,tile+count);grids[id].base=64u*tile;
  while (mask!=0u) {
    let key=mapSlot(t,firstTrailingBit(mask));mask&=mask-1u;
    for (var j=0u;j<per;j++) {batch.tiles[tile]=Tile(id,key,64u*j);tile++;}
  }
}
@compute @workgroup_size(64) fn shadows(@builtin(workgroup_id) group:vec3u,@builtin(local_invocation_index) lane:u32) {
  if (group.x>=atomicLoad(&batch.written)) {return;}
  let tile=batch.tiles[group.x];let g=grids[tile.id];let i=tile.start+lane;
  if (i>=g.size.x*g.size.y) {return;}
  let xy=g.lo+vec2i(vec2u(i%g.size.x,i/g.size.x));let t=tris[tile.id];
  let a=shadowPlane(t);var v=0u;
  if (reaches(t,a,vec2f(xy)*SHADOW_STEP,vec2f(SHADOW_STEP),tile.key)) {v=corner(a,t,xy,tile.key);}
  samples[64u*group.x+lane]=v;
}
@group(0) @binding(26) var<storage,read> visible:array<Grid>;
@group(0) @binding(27) var<storage,read> field:array<u32>;
// Cache visibility only. Evaluate falloff, relief and both material lobes
// at the real display hit. An unmarked sliver, a hit beyond the rectangle
// or a full queue uses exactly the same four world points on demand.
fn incident(s:Surface,t:Tri)->Energy {
  var result=Energy();let g=visible[t.ordinal];let a=shadowPlane(t);let uv=shadowUV(a,s.p);
  let cell=vec2i(floor(uv));let xy=vec2u(cell-g.lo);let f=fract(uv);
  let inside=all(cell>=g.lo) && all(xy+1u<g.size);
  var mask=select(511u,g.mask,inside);let stride=64u*tileCount(g.size);
  var base=g.base+xy.x+xy.y*g.size.x;
  while (mask!=0u) {
    let key=mapSlot(t,firstTrailingBit(mask));mask&=mask-1u;
    let offset=base;base+=stride;if (key==MISS) {continue;}
    let l=sourceAt(s,t,key);let share=anchoredShare(s,l);
    if (share<=0. || dot(s.n,l.wi)<=0.) {continue;}
    var vis=vec3f(0);
    for (var k=0;k<4;k++) {
      let b=vec2i(k&1,k>>1);var v=0u;
      if (inside && g.base!=MISS) {v=field[offset+u32(b.x)+u32(b.y)*g.size.x];}
      else {v=corner(a,t,cell+b,key);}
      let w=mix(1.-f,f,vec2f(b));vis+=unpack4x8unorm(v).rgb*w.x*w.y;
    }
    let b=sourceResponse(s,t,l);let flux=l.flux*share*escape(s,t,l.wi,.085).w*vis;
    result.d+=b.d*flux/s.albedo;result.s+=b.s*flux;
  }
  return result;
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
  return Pair(vec4f(d/sum.x,change),vec4f(s/sum.y,0));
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
  if (r.id==0u || any(at<vec2f(1)) || any(at>=vec2f(cam.film.xy)-2.)) {return c;}
  let onMap=r.id<=cam.world.x;
  if (r.motion<.01) {
    // Ease back to current paint on stop. Keep less than half the history
    // so the last 8-bit step rounds back to the current value.
    if (!onMap) {return c;}
    let t=textureLoad(prior,vec2i(round(at)),0);
    if ((t.y>>11u)!=r.id || (t.y&2047u)!=key) {return c;}
    return mix(c,unpack4x8unorm(t.x).rgb,.42);
  }
  let wx=cubic(fract(at.x));let wy=cubic(fract(at.y));var sum=vec3f(0);
  for (var y=0;y<4;y++) { for (var x=0;x<4;x++) {
    let t=textureLoad(prior,vec2i(at)+vec2i(x-1,y-1),0);
    // At grazing angles even adjacent pixels on the same static triangle
    // can span a large depth range. Only other taps need the range test.
    let sameFace=onMap && (t.y>>11u)==r.id;
    if ((t.y&2047u)!=key || (!sameFace && abs(unpack2x16float(t.w).y-r.range)>r.tol)) {return c;}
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
  for (var k=0;k<4;k++) {
    let b=vec2i(k&1,k>>1);let q=clamp(start+b,vec2i(0),vec2i(size)-1);
    let h=textureLoad(hits,q,0);let w=support(a,t,h,2.5);if (w==0.) {continue;}
    let f=mix(1.-frac,frac,vec2f(b));let weights=w*f.x*f.y*vec2f(1.,.04+.96*lobe(a,h));
    sum+=weights;d+=textureLoad(smoothD,q,0)*weights.x;sp+=textureLoad(smoothS,q,0).rgb*weights.y;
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
      d+=textureLoad(smoothD,q,0)*w;sp+=textureLoad(smoothS,q,0).rgb*w;sum+=vec2f(w);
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
  let anchored=m.x<=cam.world.x && (t.flags&6144u)==0u && (t.layers&UNLIT)==0u;
  if (supportWeight<1. && (t.layers&UNLIT)==0u) {
    // No reliable ray texel for this sliver of a character, rail or lamp.
    // Restore contact shadows using deterministic direct illumination.
    var s=surfaceAt(t,here,m);s.p+=n*(dot(t.a-s.p,n)-s.inset);
    let lit=direct(s,t,0.,true,false,anchored);let actor=character(s,t);
    let floor=mix(vec3f(energy(cam.floorLight.rgb)),cam.floorLight.rgb,.65)*cam.sun.w;
    let local=(lit.d+actor.d)/s.albedo+(1.-s.metal)*floor*(.8*s.cavity);
    d=vec4f(mix(local,d.rgb,supportWeight),d.w);sp=mix(lit.s+actor.s,sp,supportWeight);
  }
  if (anchored) {
    var s=surfaceAt(t,here,m);s.p+=n*(dot(t.a-s.p,n)-s.inset);
    let lit=incident(s,t);d+=vec4f(lit.d,0);sp+=bounded(lit.s,6.);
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
