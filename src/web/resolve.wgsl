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
@fragment fn resolve(@builtin(position) pos:vec4f)->@location(0) vec4f {
  let p=vec2i(pos.xy); let raw=textureLoad(source,p,0);
  let here=textureLoad(positions,p,0);
  if (here.w<.5) {return raw;}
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
  if (total<.005) {return raw;}
  let light=sum/total;
  let base=textureLoad(paint,p,0);
  // Baked light remains the low-frequency fill (and carries authored fog,
  // animation and local colour). Don't light it again as if it were paint.
  let rgb=raw.rgb*raw.rgb;
  let reflectance=mix(base.rgb*base.rgb,base.rgb,.27*base.a);
  let actor=here.w>1.5;
  let mist=textureSampleLevel(air,linear,pos.xy/vec2f(textureDimensions(source)),0).rgb;
  let lit=rgb*select(.84,1.06,actor)+reflectance*light*select(1.38,.58,actor)+mist;
  let out=film(max(vec3f(0),lit)*exp2(-.45));
  return vec4f(mix(raw.rgb,out,smoothstep(.005,.25,total)),raw.a);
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
