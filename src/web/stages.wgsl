// Same stage inputs as the native rasterizer. The engine has already posed
// meshes, evaluated shader animation, light styles and texture transforms.
struct State {
  projection: mat4x4f, model: mat4x4f,
  fog: vec4f, clip: vec4f, params: vec4f, flags: vec4u,
};
@group(0) @binding(0) var<uniform> s: State;
@group(1) @binding(0) var t0: texture_2d<f32>;
@group(1) @binding(1) var f0: sampler;
@group(2) @binding(0) var t1: texture_2d<f32>;
@group(2) @binding(1) var f1: sampler;
struct Raster {
  @builtin(position) position: vec4f,
  @location(0) uv: vec4f, @location(1) color: vec4f,
  @location(2) eye: vec2f,
};
@vertex fn vs(@location(0) p: vec3f, @location(1) uv: vec4f, @location(2) c: vec4f) -> Raster {
  let eye=s.model*vec4f(p,1);
  let q=s.projection*eye;
  return Raster(vec4f(q.xy,.5*(q.z+q.w),q.w),uv,c,vec2f(abs(eye.z),dot(s.clip,eye)));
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
fn base(uv:vec2f) -> vec4f {
  let raw=textureSample(t0,f0,uv);
  let size=vec2f(textureDimensions(t0));
  let dx=dpdx(uv)*size; let dy=dpdy(uv)*size;
  let weight=1.-smoothstep(.2,1.,max(dot(dx,dx),dot(dy,dy)));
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
  return stage(i,base(i.uv.xy),textureSample(t1,f1,i.uv.zw));
}
