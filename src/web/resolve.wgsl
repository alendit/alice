// Work on lighting only. Original animated stage colour and high-frequency
// reconstructed paint stay at display resolution throughout.
@group(0) @binding(0) var source:texture_2d<f32>;
@group(0) @binding(1) var positions:texture_2d<f32>;
@group(0) @binding(2) var surfaces:texture_2d<f32>;
@group(0) @binding(3) var paint:texture_2d<f32>;
@group(0) @binding(4) var lighting:texture_2d<f32>;
@group(0) @binding(5) var hits:texture_2d<f32>;
@group(0) @binding(6) var bright:texture_2d<f32>;
@group(0) @binding(7) var linear:sampler;
@group(0) @binding(8) var air:texture_2d<f32>;
@vertex fn screen(@builtin(vertex_index) id:u32)->@builtin(position) vec4f {
  return vec4f(f32(id&1u)*4.-1.,f32(id&2u)*2.-1.,0.,1.);
}
fn peak(c:vec3f)->f32 {return max(c.x,max(c.y,c.z));}
fn film(c:vec3f)->vec3f {
  let v=max(.00001,peak(c));
  let mapped=select(.49+.51*(1.-exp(-max(0.,v-.49)/.51)),v,v<=.49);
  let white=.72*smoothstep(1.1,4.7,v);
  let rgb=sqrt(saturate(mix(c*(mapped/v),vec3f(mapped),white)));
  return saturate(mix(vec3f(dot(rgb,vec3f(.2126,.7152,.0722))),rgb,1.07));
}
// Filter the noisy path estimate on the ray grid before upsampling. This
// estimate is for display only, never fed back into the temporal average.
// A fresh sample needs more help than a well-established shadow edge.
@fragment fn denoise(@builtin(position) pos:vec4f)->@location(0) vec4f {
  let p=vec2i(pos.xy);let h=textureLoad(hits,p,0);
  let center=textureLoad(lighting,p,0);
  if (center.w<1.) {return center;}
  let size=vec2f(textureDimensions(hits));
  let xy=vec2i(pos.xy*vec2f(textureDimensions(surfaces))/size);
  let material=textureLoad(surfaces,xy,0);
  let n=material.rgb*2.-1.;
  let tolerance=.35+length(h.xyz)*.55/size.y;
  let noise=(.25+.35*peak(abs(center.rgb)))*inverseSqrt(center.w);
  var sum=center.rgb;var total=1.;
  for (var y=-1;y<=1;y++) { for (var x=-1;x<=1;x++) {
    if (x==0 && y==0) {continue;}
    let q=p+vec2i(x,y);
    if (any(q<vec2i(0)) || any(q>=vec2i(size))) {continue;}
    let tap=textureLoad(hits,q,0);
    if (tap.w!=h.w) {continue;}
    let d=tap.xyz-h.xyz;let plane=dot(n,d)/tolerance;
    let sample=textureLoad(lighting,q,0).rgb;
    let difference=(sample-center.rgb)/noise;
    let w=1./(1.+.42*f32(x*x+y*y)+plane*plane+dot(d,d)*.02/(tolerance*tolerance)+dot(difference,difference));
    sum+=w*sample;total+=w;
  }}
  let blend=smoothstep(.15,.55,material.a);
  return vec4f(mix(center.rgb,sum/total,blend),center.w);
}
// Same camera layout as lighting.wgsl. Static paint has its own full-size
// history; don't reproject a lit frame or any UI, glow or moving model.
struct Camera {
  eye:vec4f, grid:vec4f, dim:vec4f, counts:vec4u,
  previous:mat4x4f, oldEye:vec4f, vp:mat4x4f, film:vec4f,
};
@group(0) @binding(9) var<uniform> cam:Camera;
@group(0) @binding(10) var prior:texture_2d<u32>;
struct Result { @location(0) color:vec4f, @location(1) history:vec2u };
fn cubic(t:f32)->vec4f {
  let u=1.-t;
  return vec4f(-.7*t*u*u,1.-t*t*(2.3-1.3*t),1.-u*u*(2.3-1.3*u),-.7*u*t*t);
}
fn stablePaint(p:vec2i,hit:vec4f,c:vec3f)->vec3f {
  if (cam.oldEye.w==0.) {return c;}
  let world=vec4f(hit.xyz+cam.eye.xyz,1.);
  let old=cam.previous*world; let now=cam.vp*world;
  if (old.w<=0. || now.w<=0.) {return c;}
  // Project a displacement rather than an absolute position. This cancels
  // the half-precision position error when the camera is stationary.
  let size=vec2f(textureDimensions(prior));
  let shift=(old.xy/old.w-now.xy/now.w)*vec2f(.5,-.5)*size;
  let at=vec2f(p)+shift;
  if (all(abs(shift)<vec2f(.01)) || any(at<vec2f(1)) || any(at>=size-2.)) {return c;}
  let range=length(world.xyz-cam.oldEye.xyz);
  let tolerance=max(.5,6.*range/size.y);
  let wx=cubic(fract(at.x));let wy=cubic(fract(at.y));
  var sum=vec3f(0);
  for (var y=0;y<4;y++) { for (var x=0;x<4;x++) {
    let t=textureLoad(prior,vec2i(at)+vec2i(x-1,y-1),0).xy;
    let guide=unpack2x16float(t.y);
    // Reject the whole footprint at a silhouette or material change,
    // including the negative lobes. Never mix across a disocclusion.
    if (guide.x!=hit.w || abs(guide.y-range)>tolerance) {return c;}
    sum+=unpack4x8unorm(t.x).rgb*wx[x]*wy[y];
  }}
  return saturate(c+.70*clamp(sum-c,vec3f(-.10),vec3f(.10)));
}
@fragment fn resolve(@builtin(position) pos:vec4f)->Result {
  let p=vec2i(pos.xy); let raw=textureLoad(source,p,0);
  let here=textureLoad(positions,p,0);
  if (here.w<.5) {return Result(raw,vec2u(0));}
  let n=textureLoad(surfaces,p,0).xyz*2.-1.;
  let size=vec2f(textureDimensions(lighting));
  let at=pos.xy*size/vec2f(textureDimensions(source));
  let tol=.45+length(here.xyz)*.55/size.y;
  var sum=vec3f(0);var total=0.;
  for (var y=-1;y<=1;y++) { for (var x=-1;x<=1;x++) {
    let q=clamp(vec2i(at)+vec2i(x,y),vec2i(0),vec2i(size)-1);
    let h=textureLoad(hits,q,0);
    let delta=h.xyz-here.xyz; let dist=vec2f(q)+.5-at;
    let plane=dot(n,delta)/tol;
    let weight=select(0.,1./(1.+dot(dist,dist)*1.6+plane*plane+dot(delta,delta)*.007/(tol*tol)),h.w==here.w);
    sum+=textureLoad(lighting,q,0).rgb*weight;total+=weight;
  }}
  if (total<.005) {return Result(raw,vec2u(0));}
  let light=sum/total;
  let base=textureLoad(paint,p,0);
  var albedo=base.rgb;var saved=vec2u(0);
  if (here.w>=3.) {
    albedo=stablePaint(p,here,base.rgb);
    saved=vec2u(pack4x8unorm(vec4f(albedo,1)),pack2x16float(vec2f(here.w,length(here.xyz))));
  }
  // Baked light remains the low-frequency fill (and carries authored fog,
  // animation and local colour). Don't light it again as if it were paint.
  let fill=raw.rgb+(albedo-base.rgb)*min(vec3f(1.3),raw.rgb/max(base.rgb,vec3f(.04)));
  let rgb=fill*fill;
  let reflectance=mix(albedo*albedo,albedo,.27*base.a);
  let actor=here.w==2.;
  let mist=textureSampleLevel(air,linear,pos.xy/vec2f(textureDimensions(source)),0).rgb;
  let lit=rgb*select(.84,1.06,actor)+reflectance*light*select(1.38,.58,actor)+mist;
  let out=film(max(vec3f(0),lit)*exp2(-.45));
  return Result(vec4f(mix(raw.rgb,out,smoothstep(.005,.25,total)),raw.a),saved);
}
// Bloom comes *after* the actual particle/sprite draws, *before* 2D. Keep a
// small source footprint; never blur a UI, movie, or the whole world colour.
@fragment fn extract(@builtin(position) pos:vec4f)->@location(0) vec4f {
  let scale=1./vec2f(textureDimensions(source));
  var value=vec3f(0);
  for (var i=0;i<4;i++) {
    let uv=(floor(pos.xy)*4.+vec2f(f32(i&1),f32(i>>1))*2.+1.)*scale;
    let c=textureSampleLevel(source,linear,uv,0).rgb;
    value+=c*c*smoothstep(.71,1.,peak(c));
  }
  return vec4f(.25*value,1.);
}
@fragment fn lens(@builtin(position) pos:vec4f)->@location(0) vec4f {
  let raw=textureLoad(source,vec2i(pos.xy),0);
  let uv=pos.xy/vec2f(textureDimensions(source));
  let step=1.6/vec2f(textureDimensions(bright));
  var light=vec3f(0);
  for (var y=-1;y<=1;y++) {for (var x=-1;x<=1;x++) {
    let d=vec2f(f32(x),f32(y));
    light+=textureSampleLevel(bright,linear,uv+d*step,0).rgb/(1.+dot(d,d));
  }}
  return vec4f(raw.rgb+.063*light*(1.-raw.rgb),raw.a);
}
