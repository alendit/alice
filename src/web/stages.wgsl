// Same stage inputs as the native rasterizer. The engine has already posed
// meshes, evaluated shader animation, light styles and texture transforms.
struct State {
  projection: mat4x4f, model: mat4x4f,
  fog: vec4f, clip: vec4f, params: vec4f, flags: vec4u,
  basis: array<vec4f,3>, paint: vec4f,
};
@group(0) @binding(0) var<uniform> s: State;
@group(1) @binding(0) var t0: texture_2d<f32>;
@group(1) @binding(1) var f0: sampler;
@group(1) @binding(2) var original:texture_2d<f32>;
@group(2) @binding(0) var t1: texture_2d<f32>;
@group(2) @binding(1) var f1: sampler;
struct Raster {
  @builtin(position) position: vec4f,
  @location(0) uv: vec4f, @location(1) color: vec4f,
  @location(2) eye: vec2f, @location(3) relative: vec3f,
};
@vertex fn vs(@location(0) p: vec3f, @location(1) uv: vec4f, @location(2) c: vec4f) -> Raster {
  let eye=s.model*vec4f(p,1);
  let q=s.projection*eye;
  let relative=vec3f(dot(s.basis[0].xyz,eye.xyz),dot(s.basis[1].xyz,eye.xyz),dot(s.basis[2].xyz,eye.xyz));
  return Raster(vec4f(q.xy,.5*(q.z+q.w),q.w),uv,c,vec2f(abs(eye.z),dot(s.clip,eye)),relative);
}
fn combine(mode:u32, c:vec4f, primary:vec4f, tex:vec4f) -> vec4f {
  switch mode {
    case 0u: { return c; }
    case 0x1e01u: { return tex; }
    case 0x0104u: { return vec4f(saturate(c.rgb+tex.rgb),c.a*tex.a); }
    case 0x2101u: { return vec4f(mix(c.rgb,tex.rgb,tex.a),c.a); }
    case 0x8570u: { return vec4f(mix(tex.rgb,primary.rgb,primary.a),c.a*tex.a); }
    default: { return c*tex; }
  }
}
// Bounded cubic magnification on perspective surfaces. Keep the original
// coverage and anisotropic mip sampling for minification, UI and lightmaps.
fn base(uv:vec2f,enhanced:bool) -> vec4f {
  let raw=textureSample(original,f0,uv);
  let size=vec2f(textureDimensions(original));
  let dx=dpdx(uv)*size; let dy=dpdy(uv)*size;
  let weight=1.-smoothstep(.2,1.,max(dot(dx,dx),dot(dy,dy)));
  if (enhanced && s.paint.w == -1.) {
    // Keep fine original grain where 4x mips meet native texel density.
    // Coverage comes from exactly the same samples as the raster path.
    let prediction=textureSampleBias(t0,f0,uv,-.55).rgb;
    let broad=textureSampleBias(original,f0,uv,1.15).rgb;
    let contrast=clamp(raw.rgb-broad,vec3f(-.055),vec3f(.055));
    return vec4f(saturate(mix(raw.rgb,prediction,.78)+.64*contrast),raw.a);
  }
  if (weight<=0 || s.projection[3].w!=0 || s.flags.x==0u) { return raw; }
  let p=uv*size-.5; let t=fract(p); let u=1.-t;
  let a=-.5*t*u*u; let d=-.5*u*t*t;
  let b=1.-2.5*t*t+1.5*t*t*t; let c=1.-a-b-d;
  let center=b+c;
  let mid=floor(p)+.5;
  let l=(mid-1.)/size; let r=(mid+2.)/size; let m=(mid+c/center)/size;
  let middle=textureSampleLevel(t0,f0,m,0).rgb;
  let row=textureSampleLevel(t0,f0,vec2f(l.x,m.y),0).rgb*a.x+middle*center.x+
          textureSampleLevel(t0,f0,vec2f(r.x,m.y),0).rgb*d.x;
  let val=row*center.y+center.x*(a.y*textureSampleLevel(t0,f0,vec2f(m.x,l.y),0).rgb+
          d.y*textureSampleLevel(t0,f0,vec2f(m.x,r.y),0).rgb)+(a.x+d.x)*(a.y+d.y)*middle;
  return vec4f(mix(raw.rgb,clamp(val,raw.rgb-.08,raw.rgb+.08),weight),raw.a);
}
fn stage(i:Raster,b:vec4f,l:vec4f) -> vec4f {
  var c=combine(s.flags.x,i.color,i.color,b);
  if (s.flags.x==0x8503u) {
    let rgb=select(b.rgb*l.rgb,saturate(b.rgb+l.rgb),s.flags.w==0x0104u);
    c=vec4f(mix(rgb,i.color.rgb,i.color.a),b.a*l.a*i.color.a);
  } else { c=combine(s.flags.y,c,i.color,l); }
  if (i.eye.y<0) { discard; }
  let cutoff=s.params.y;
  switch s.flags.z {
    case 0x200u: {discard;}
    case 0x201u: {if (c.a>=cutoff) {discard;}}
    case 0x202u: {if (c.a!=cutoff) {discard;}}
    case 0x203u: {if (c.a>cutoff) {discard;}}
    case 0x204u: {if (c.a<=cutoff) {discard;}}
    case 0x205u: {if (c.a==cutoff) {discard;}}
    case 0x206u: {if (c.a<cutoff) {discard;}}
    default: {}
  }
  if (s.params.z>0 && (u32(s.params.w)&(1u<<(u32((i.position.x+i.position.y)/s.params.z)&15u)))==0u) {discard;}
  if (s.params.x>0) { c=vec4f(mix(c.rgb,s.fog.rgb,saturate(i.eye.x/s.params.x)),c.a); }
  return c;
}
@fragment fn fs(i:Raster) -> @location(0) vec4f {
  return stage(i,base(i.uv.xy,false),textureSample(t1,f1,i.uv.zw));
}
struct GBuffer {
  @location(0) color: vec4f, @location(1) relative: vec4f,
  @location(2) surface: vec4f, @location(3) albedo: vec4f,
};
fn unit(v:vec3f)->vec3f {return v*inverseSqrt(max(1e-16,dot(v,v)));}
@fragment fn scene(i:Raster) -> GBuffer {
  let b=base(i.uv.xy,true); let l=textureSample(t1,f1,i.uv.zw);
  let dx=dpdx(i.relative); let dy=dpdy(i.relative);
  let face=unit(cross(dx,dy));
  let n=select(face,-face,dot(face,i.relative)>0);
  let rgb=select(b.rgb,l.rgb,abs(s.paint.w)==2);
  let gray=log(.065+dot(rgb,vec3f(.299,.587,.114)));
  let gx=dpdx(gray); let gy=dpdy(gray);
  // Surface gradient of band-limited log reflectance. Do not turn baked
  // lighting, broad painted gradients or distant subpixel detail into relief.
  let a=cross(dy,n); let d=cross(n,dx);
  let scale=dot(dx,a);
  let gradient=(a*gx+d*gy)*sign(scale)/max(.00001,abs(scale));
  let response=select(.16,.035,s.paint.x==2)*smoothstep(.06,.36,abs(dot(n,unit(i.relative))));
  let slope=gradient*response*inverseSqrt(1.+dot(gradient,gradient)*.65);
  let mapped=unit(n-slope);
  var c=stage(i,b,l);
  if (s.paint.x<0.) {c=vec4f(c.rgb*vec3f(1.72,1.64,1.34),c.a);}
  let rough=min(1.,s.paint.y+.08*min(1.,abs(gx)+abs(gy)));
  let layer=select(rgb,c.rgb,s.paint.w==0.);
  return GBuffer(c,vec4f(i.relative,s.paint.x),vec4f(.5+.5*mapped,rough),vec4f(layer,s.paint.z));
}
