// Exact display-resolution camera hits on the same refined triangles used
// for secondary visibility. Hardware rasterization replaces Metal primary
// traversal, not the material, UV differential or surface-depth calculation.
@group(1) @binding(0) var paint:texture_2d<f32>;
@group(1) @binding(1) var params:texture_2d<f32>;
@group(1) @binding(2) var field:texture_2d<f32>;
@group(1) @binding(3) var gain:texture_2d<f32>;
@group(1) @binding(4) var layer0:texture_2d<f32>;
@group(1) @binding(5) var layer1:texture_2d<f32>;
@group(1) @binding(6) var layer2:texture_2d<f32>;
@group(1) @binding(7) var layer3:texture_2d<f32>;
@group(1) @binding(8) var edge:sampler;
@group(1) @binding(9) var repeatUV:sampler;
@group(1) @binding(10) var heightFilter:sampler;
fn layerSample(slot:u32,id:u32,at:vec2f,dx:vec2f,dy:vec2f)->vec4f {
  switch slot {
    case 0u: {return textureSampleGrad(layer0,repeatUV,at,dx,dy);}
    case 1u: {return textureSampleGrad(layer1,repeatUV,at,dx,dy);}
    case 2u: {return textureSampleGrad(layer2,repeatUV,at,dx,dy);}
    default: {return textureSampleGrad(layer3,repeatUV,at,dx,dy);}
  }
}
struct Film {
  @builtin(position) clip:vec4f,
  @location(0) relative:vec3f,@location(1) uv:vec2f,@location(2) n:vec3f,
  @location(3) @interpolate(flat) id:u32,@location(4) wave:vec2f,
};
@vertex fn vertex(@builtin(vertex_index) j:u32)->Film {
  let t=tris[j/3u];let a=attrs[j];let k=j%3u;
  let bc=vec2f(f32(k==1u),f32(k==2u));let p=t.a+t.u*bc.x+t.v*bc.y;
  let q=cam.vp*vec4f(p,1.);let clip=vec4f(q.xy,.5*(q.z+q.w),q.w);
  var wave=vec2f(p.x+p.z,p.y)/1024.;
  if (moving(t) && t.layers!=0u) {wave=unpack2x16unorm(a.wave);}
  return Film(clip,p-cam.eye.xyz,stAt(t,bc),a.n,j/3u,wave);
}
// Find the first crossing of a bounded, inward-facing height field. Use
// the UV Jacobian of the actual plane, including shear and mirrored axes.
// Never clamp to the current triangle: that would expose the quad diagonal.
fn reliefTravel(r:Basis,uv:vec2f,d:vec3f,facing:f32,range:f32,size:vec2f,span:f32)->f32 {
  if (facing<.075 || r.depth<=0.) {return 0.;}
  let thin=smoothstep(.6,2.1,range/(f32(cam.film.y)*max(.01,r.depth)));
  let scale=max(.25,min(size.x,size.y)/1024.);
  let fade=max(thin,smoothstep(max(1.,2.*scale),8.*scale,span));
  let depth=r.depth*smoothstep(.075,.58,facing)*(1.-fade);
  if (depth<.018) {return 0.;}
  let travel=depth/facing;let shift=offset(r,d)*travel;let width=length(shift*size);
  let step=1./clamp(4.+width*.78,5.,28.);let skip=5./max(.01,width);
  var lo=0.;var hi=0.;
  for (var j=0;j<30;j++) {
    let at=uv+hi*shift;
    if (hi>=1. || textureSampleLevel(field,heightFilter,at,0).b>=1.-hi) {break;}
    lo=hi;var stride=step;
    if (skip>step*1.25) {
      let bound=textureLoad(field,vec2i(fract(at)*size),0).a;
      stride=max(step,min(skip,1.-bound-hi));
    }
    hi=min(1.,hi+stride);
  }
  for (var j=0;j<4;j++) {
    let mid=.5*(lo+hi);
    if (textureSampleLevel(field,heightFilter,uv+mid*shift,0).b>=1.-mid) {hi=mid;} else {lo=mid;}
  }
  return hi*travel;
}
struct GBuffer {
  @location(0) relative:vec4f,@location(1) packed:vec4u,@location(2) glow:vec4f,
};
@fragment fn primary(i:Film)->GBuffer {
  let dx=dpdx(i.uv);let dy=dpdy(i.uv);
  let t=tris[i.id];let index=imageId(t.image);let dir=unit(i.relative);
  let size=vec2f(textureDimensions(field));let span=major(size*dx,size*dy);
  let r=reliefFrame(t,index);let facing=abs(dot(ngAt(t,-dir),dir));
  var travel=0.;
  if (t.relief==2u) {travel=reliefTravel(r,i.uv,dir,facing,length(i.relative),size,span);}
  let uv=i.uv+offset(r,dir)*travel;let p=i.relative+dir*travel;
  var tex=textureSampleGrad(paint,edge,uv,dx,dy);
  let cut=t.flags&255u;
  if (cut!=0u && (tex.a<f32(cut)/255.)!=((t.flags&256u)!=0u)) {discard;}
  let width=vec2f(textureDimensions(paint));let dims=vec2f(textureDimensions(params));
  let lod=max(0.,log2(major(width*dx,width*dy)));let ml=max(0.,log2(major(dims*dx,dims*dy)));
  let rl=max(0.,log2(span));
  var detail=vec4f(0);var shape=vec3f(0);
  if ((stateOf(index)&1u)!=0u) {
    detail=textureSampleLevel(params,edge,uv,ml);
    let exposure=textureSampleLevel(gain,edge,uv,ml).r;
    tex=vec4f(tex.rgb*min(exp((exposure*255.-128.)*(.15/127.)),1./max(.001,peak(tex.rgb))),tex.a);
    if (r.depth>0.) {shape=textureSampleLevel(field,heightFilter,uv,rl).xyz;}
  }
  let start=startSurface(t,cam.eye.xyz+p,-dir,i.n);
  let s=finishMaterial(t,start,uv,tex,detail,lod,ml,r,shape,rl,size,vec4f(dx,dy),i.wave);
  let packed=vec4u(s.id,encode4(vec4f(.5+.5*s.n,s.rough)),encode4(vec4f(sqrt(s.albedo),s.metal)),
                   encode4(vec4f(s.coat,10.*s.f0,s.cavity,0)));
  return GBuffer(vec4f(p,travel*facing),packed,vec4f(s.glow,0));
}
