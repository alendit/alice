// Looking Glass, Ultra preset. Composite in scene-linear HDR. Only actual
// emitters write the bloom mask; white paint is not a light source.
@group(0) @binding(11) var film:texture_2d<f32>;
@group(0) @binding(12) var air:texture_2d<f32>;
@group(0) @binding(13) var positions:texture_2d<f32>;
@group(0) @binding(14) var linear:sampler;
@group(0) @binding(15) var b1:texture_2d<f32>;
@group(0) @binding(16) var b2:texture_2d<f32>;
@group(0) @binding(17) var b3:texture_2d<f32>;
@group(0) @binding(18) var b4:texture_2d<f32>;
@group(0) @binding(19) var b5:texture_2d<f32>;
@vertex fn screen(@builtin(vertex_index) id:u32)->@builtin(position) vec4f {
  return vec4f(f32(id&1u)*4.-1.,f32(id&2u)*2.-1.,0.,1.);
}
fn spark(a:Accent,z:f32)->vec2f {
  return vec2f(clamp(2800./max(1.,z),2.,80.)*f32(cam.film.y)/640.,a.params.y*(1.-smoothstep(380.,700.,z)));
}
struct Pane { @builtin(position) clip:vec4f, @location(0) uv:vec2f,
              @location(1) @interpolate(flat) image:u32,@location(2) @interpolate(flat) pixie:vec4f };
@vertex fn pane(@location(0) p:vec3f,@location(1) image:u32,@location(2) uv:vec2f,@builtin(instance_index) i:u32)->Pane {
  let q=cam.vp*vec4f(p,1);let size=vec2f(cam.film.xy);
  let shift=array<vec2f,4>(vec2f(-1,-3),vec2f(3,-1),vec2f(-3,1),vec2f(1,3));
  let clip=vec4f(q.xy+shift[i]*(.25*q.w)/size,.5*(q.z+q.w),q.w);var pixie=vec4f(0);
  for (var j=0u;j<cam.extras.x;j++) {
    let a=cam.accents[j];if (a.pixie.w==0. || distance(p,a.sphere.xyz)>a.source.w+.01) {continue;}
    let pos=cam.vp*vec4f(a.pixie.xyz,1);if (pos.w<=0.) {continue;}
    let shape=spark(a,pos.w);pixie=vec4f((.5+vec2f(.5,-.5)*pos.xy/pos.w)*size,2./shape.x,saturate(shape.y));break;
  }
  return Pane(clip,uv,image,pixie);
}
@fragment fn glass(i:Pane)->@location(0) vec4f {
  let c=tileColor(i.image,i.uv,0u).rgb;
  let d=(i.clip.xy-i.pixie.xy)*i.pixie.z;let k=i.pixie.w*(1.-smoothstep(.015,.29,dot(d,d)));
  return .25*vec4f(3.5*c*c*mix(vec3f(1),vec3f(.39,.08,.52),k),smoothstep(.03,.36,peak(c)));
}
struct Particle { @builtin(position) clip:vec4f, @location(0) st:vec2f,@location(1) color:vec4f,@location(2) glyph:f32 };
fn drift(k:u32)->f32 {
  var x=(k^(k>>16u))*0x7feb352du;x=(x^(x>>15u))*0x846ca68bu;return f32((x^(x>>16u))>>8u)/16777216.;
}
@vertex fn mote(@builtin(instance_index) index:u32,@builtin(vertex_index) vertex:u32)->Particle {
  let a=cam.accents[index/4u];let fly=index%4u;let gem=fly==3u;
  if (a.source.w<=0. || (gem && a.pixie.w==0.)) {return Particle(vec4f(2,2,2,1),vec2f(0),vec4f(0),0.);}
  let t=cam.eye.w;let phase=a.params.x;let seed=drift(fly+15u);let rot=drift(fly+54u);
  let angle=phase+f32(fly)*2.0944+t*(.24+.19*seed)+.28*sin(t*.71+rot*11.);
  let radius=a.source.w*(1.34+.21*sin(t*.57+rot*15.));
  let off=radius*vec3f(cos(angle),sin(angle),.66*sin(t*(.48+rot*.33)+seed*14.+phase));
  let p=select(a.sphere.xyz+off,a.pixie.xyz,gem);let q=cam.vp*vec4f(p,1);
  let uv=vec2f(f32(vertex&1u),f32(vertex>>1u))*2.-1.;let size=vec2f(cam.film.xy);
  let scale=clamp(280./max(1.,q.w),.36,1.3)*(.58+.73*rot);
  let b=spark(a,q.w);let diameter=select(max(8.,8.5*scale*size.y/640.),b.x,gem);
  let twinkle=.63+.37*sin(phase+rot*42.+t*(1.1+.54*seed));
  let fade=smoothstep(16.,90.,q.w)*(1.-smoothstep(315.,570.,q.w));
  let power=select(twinkle*fade*a.params.y*1.35*sqrt(scale),b.y,gem);
  let clip=vec4f(q.xy+uv*diameter*q.w/size,.5*(q.z+q.w),q.w);
  return Particle(clip,uv,power*vec4f(select(vec3f(1,.53,.12),vec3f(1,.006,.70),gem),1),f32(gem));
}
@fragment fn glow(i:Particle)->@location(0) vec4f {
  let r=dot(i.st,i.st);
  if (i.glyph>.5) {return i.color*1.32*exp(-6.*r)+vec4f(i.color.a*1.5*exp(-106.*r));}
  return mix(i.color,vec4f(i.color.a),.32)*exp(-22.*r)+i.color*.10*exp(-5.*r);
}
@fragment fn extract(@builtin(position) pos:vec4f)->@location(0) vec4f {
  var sum=vec3f(0);let last=vec2i(textureDimensions(film))-1;
  for (var j=0;j<4;j++) {
    let c=textureLoad(film,min(last,vec2i(pos.xy)*2+vec2i(j&1,j>>1)),0);
    sum+=min(c.rgb,vec3f(4))*saturate(c.a);
  }
  return vec4f(sum*.25,1.);
}
@fragment fn shrink(@builtin(position) pos:vec4f)->@location(0) vec4f {
  let size=vec2f(textureDimensions(film));let uv=pos.xy/ceil(.5*size);var sum=vec3f(0);
  for (var j=-1;j<=1;j++) {for (var i=-1;i<=1;i++) {
    let w=select(.25,.5,i==0)*select(.25,.5,j==0);
    sum+=w*textureSampleLevel(film,linear,uv+vec2f(vec2i(i,j))*1.5/size,0).rgb;
  }}
  return vec4f(sum,1);
}
fn halo(img:texture_2d<f32>,uv:vec2f)->vec3f {
  let t=.76/vec2f(textureDimensions(img));let s=t*vec2f(1,-1);
  return .25*(textureSampleLevel(img,linear,uv+t,0).rgb+textureSampleLevel(img,linear,uv-t,0).rgb+
             textureSampleLevel(img,linear,uv+s,0).rgb+textureSampleLevel(img,linear,uv-s,0).rgb);
}
fn filmic(c:vec3f)->vec3f {
  let k=max(.00001,peak(c));let mapped=select(.49+.51*(1.-exp(-max(0.,k-.49)/.51)),k,k<=.49);
  return sqrt(saturate(mix(c*(mapped/k),vec3f(mapped),.72*smoothstep(1.1,4.7,k))));
}
@fragment fn develop(@builtin(position) pos:vec4f)->@location(0) vec4f {
  let p=vec2i(pos.xy);let uv=pos.xy/vec2f(textureDimensions(film));let stop=length(textureLoad(positions,p,0).xyz);
  let c=textureLoad(film,p,0).rgb;let size=vec2i(textureDimensions(air));let at=rayCoord(pos.xy,textureDimensions(air));
  var mist=vec3f(0);var sum=0.;
  for (var k=0;k<4;k++) {
    let b=vec2i(k&1,k>>1);let tap=textureLoad(air,clamp(vec2i(floor(at))+b,vec2i(0),size-1),0);
    let f=mix(1.-fract(at),fract(at),vec2f(b));let w=f.x*f.y/(1.+abs(tap.w-stop)/max(3.,.012*stop));
    sum+=w;mist+=w*tap.rgb;
  }
  mist/=max(.15,sum);
  var light=.11*halo(b1,uv)+.19*halo(b2,uv)+.23*halo(b3,uv)+.13*halo(b4,uv)+.04*halo(b5,uv);
  for (var j=-3;j<=3;j++) {if (j!=0) {
    let core=textureSampleLevel(b1,linear,uv+vec2f(f32(j)*.006,0),0).rgb;
    light+=max(core-1.6,vec3f(0))*(.013/abs(f32(j)));
  }}
  let d=uv*2.-1.;let vignette=1.-.26*smoothstep(.24,1.7,dot(d,d));
  let gate=.115+.885*smoothstep(.018,.105,energy(c));
  let image=filmic((vignette*c+gate*light+mix(.15,1.,gate)*mist)*exp2(-.45));
  return vec4f(saturate(image+.07*(image-energy(image))),1.);
}
