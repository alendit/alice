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
@group(2) @binding(2) var original1:texture_2d<f32>;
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
// Keep the GPU's anisotropic footprint for the centre. Sample the same
// footprint one pixel either side. An edge has two neighbours along it;
// an isolated bright/dark fleck has none. Don't boost noise in the latter.
fn restore(image:texture_2d<f32>,samp:sampler,uv:vec2f,source:vec4f) -> vec4f {
  let x=dpdx(uv);let y=dpdy(uv);
  let c=textureSampleGrad(image,samp,uv,x,y).rgb;
  let l=textureSampleGrad(image,samp,uv-x,x,y).rgb;
  let r=textureSampleGrad(image,samp,uv+x,x,y).rgb;
  let u=textureSampleGrad(image,samp,uv-y,x,y).rgb;
  let d=textureSampleGrad(image,samp,uv+y,x,y).rgb;
  let wx=1./(.004+dot(l-c,l-c)+dot(r-c,r-c));
  let wy=1./(.004+dot(u-c,u-c)+dot(d-c,d-c));
  let mean=.5*((l+r)*wx+(u+d)*wy)/(wx+wy);
  let detail=mean-c;
  let amount=.66*(1.-smoothstep(.08,.24,length(detail)));
  return vec4f(mix(source.rgb,c+amount*detail,.84),source.a);
}
// The engine multiplies by twice the detail sample. Centre on the tile's
// own average so the final mip is neutral. Filter in the layer's UVs (often
// several times the frequency of the base), not the neural texture's UVs.
fn grain(uv:vec2f,raw:vec4f) -> vec4f {
  let mean=textureLoad(original,vec2i(0),i32(textureNumLevels(original))-1).rgb;
  let wide=textureSampleGrad(original,f0,uv,2.*dpdx(uv),2.*dpdy(uv)).rgb;
  let value=mix(raw.rgb,wide,.68)-mean;
  return vec4f(.5+clamp(value,vec3f(-.30),vec3f(.30)),raw.a);
}
// Bounded cubic magnification on perspective surfaces. Keep the original
// coverage and anisotropic mip sampling for minification, UI and lightmaps.
fn base(uv:vec2f,enhanced:bool) -> vec4f {
  let raw=textureSample(original,f0,uv);
  let size=vec2f(textureDimensions(original));
  let dx=dpdx(uv)*size; let dy=dpdy(uv)*size;
  let weight=1.-smoothstep(.2,1.,max(dot(dx,dx),dot(dy,dy)));
  if (enhanced && s.paint.w == 3.) {return grain(uv,raw);}
  if (enhanced && s.paint.w == -1.) {return restore(t0,f0,uv,raw);}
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
  let b=base(i.uv.xy,true); var l=textureSample(original1,f1,i.uv.zw);
  if (s.paint.w == -2.) {l=restore(t1,f1,i.uv.zw,l);}
  let dx=dpdx(i.relative); let dy=dpdy(i.relative);
  let face=unit(cross(dx,dy));
  let n=select(face,-face,dot(face,i.relative)>0);
  let second=abs(s.paint.w)==2.;
  let rgb=select(b.rgb,l.rgb,second);
  // Fade normal perturbation independently of the visible paint. One normal
  // must represent the long axis of the entire footprint at grazing angles.
  let uv=select(i.uv.xy,i.uv.zw,second);
  let size=vec2f(select(textureDimensions(original),textureDimensions(original1),second));
  let x=dpdx(uv)*size; let y=dpdy(uv)*size;
  let xx=dot(x,x);let yy=dot(y,y);
  let major=sqrt(.5*(xx+yy+length(vec2f(xx-yy,2.*dot(x,y)))));
  let relief=(1.-smoothstep(.65,3.,major))*smoothstep(.075,.58,abs(dot(n,unit(i.relative))));
  let gray=log(.065+dot(rgb,vec3f(.299,.587,.114)));
  let gx=dpdx(gray); let gy=dpdy(gray);
  // Surface gradient of band-limited log reflectance. Do not turn baked
  // lighting, broad painted gradients or distant subpixel detail into relief.
  let a=cross(dy,n); let d=cross(n,dx);
  let scale=dot(dx,a);
  let gradient=(a*gx+d*gy)*sign(scale)/max(.00001,abs(scale));
  let response=select(.16,.035,s.paint.x==2)*relief;
  let slope=gradient*response*inverseSqrt(1.+dot(gradient,gradient)*.65);
  let mapped=unit(n-slope);
  var c=stage(i,b,l);
  if (s.paint.x<0.) {c=vec4f(c.rgb*vec3f(1.72,1.64,1.34),c.a);}
  let rough=min(1.,s.paint.y+.08*relief*min(1.,abs(gx)+abs(gy)));
  let layer=select(rgb,c.rgb,s.paint.w==0. || s.paint.w==3.);
  // Never reuse paint from a frame before its reconstruction was ready.
  let key=select(s.paint.x,1.,s.paint.x>=3. && s.paint.w>=0.);
  return GBuffer(c,vec4f(i.relative,key),vec4f(.5+.5*mapped,rough),vec4f(layer,s.paint.z));
}
