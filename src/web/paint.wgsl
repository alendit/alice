// Ordered, evaluated programs compiled once by the shared scene translator.
// Layers contribute either reflectance or radiance, not a second lightmap.
// layerSample reads the real texture for primary rays, the atlas for bounces.
struct Paint { albedo:vec3f, glow:vec3f };
fn paintLayers(t:Tri,uv:vec2f,s:Surface,tex:vec4f,grad:vec4f,wave:vec2f)->Paint {
  if (t.layers==0u) {
    let base=remap(tex.rgb*tex.rgb);
    return Paint(base,emitter(t)*(.35+2.65*base)+fixture(t,base));
  }
  var lit=vec3f(1);var glow=vec3f(0);let ix=(t.layers&~UNLIT)-1u;
  for (var j=0u;j<4u;j++) {
    let id=programs[ix].image[j];if (id==0u) {break;}
    let bits=programs[ix].blend[j];let op=bits&7u;
    let m=programs[ix].transform[j];let o=programs[ix].offset[j];let tint=programs[ix].tint[j];
    let env=(bits&16u)!=0u;
    let st=select(uv,.5+reflect(-s.wo,s.n).yz*vec2f(.5,-.5),env);
    var at=vec2f(dot(m.xy,st),dot(m.zw,st))+o.xy;
    if (o.z!=0.) {at+=o.z*sin(2.*PI*(wave+o.w));}
    let dx=vec2f(dot(m.xy,grad.xy),dot(m.zw,grad.xy));
    let dy=vec2f(dot(m.xy,grad.zw),dot(m.zw,grad.zw));
    let reuse=(bits&128u)!=0u && !env && all(m==vec4f(1,0,0,1)) && all(o.xyz==vec3f(0));
    var c=tex;
    if (!reuse) {c=layerSample(j,id,at,dx,dy);}
    if ((bits&256u)!=0u) {
      let mean=unpack4x8unorm(atlas[4u*id+3u]).rgb;
      lit*=1.+clamp(2.*(c.rgb-mean)*tint.rgb,vec3f(-.60),vec3f(.60));continue;
    }
    c*=tint;
    if ((bits&96u)!=0u) {
      let range=programs[ix].limits[j];let d=saturate(dot(s.n,s.wo));
      c.a*=saturate(mix(range.x,range.y,select(d,sq(1.-d),(bits&64u)!=0u)));
    }
    if (op==3u || op==4u) {
      let factor=c.rgb*select(1.,2.,op==4u);lit*=factor;glow*=factor;
    } else {
      let add=(bits&8u)!=0u;let d=select(c.rgb,vec3f(0),add);let e=select(vec3f(0),c.rgb,add);
      if (op==0u || j==0u) {lit=d;glow=e;}
      else if (op==2u) {lit=mix(lit,d,c.a);glow=mix(glow,e,c.a);}
      else {let a=select(1.,c.a,op==5u);lit=saturate(lit+a*d);glow=saturate(glow+a*e);}
    }
  }
  let albedo=remap(saturate(lit)*saturate(lit));var radiance=1.72*saturate(glow)*saturate(glow);
  if (t.emission!=0u) {radiance=emitter(t)*select(.35+2.65*albedo,radiance,(t.layers&UNLIT)!=0u);}
  return Paint(albedo,radiance+fixture(t,albedo));
}
// All look decisions here are the full local-colour/portrait Ultra preset.
// Mip broadening must not be used to decide whether a material is coated.
fn finishMaterial(t:Tri,hit:Surface,uv:vec2f,tex:vec4f,detail:vec4f,lod:f32,ml:f32,
                  r:Basis,field:vec3f,rl:f32,fieldSize:vec2f,grad:vec4f,wave:vec2f)->Surface {
  var s=hit;var finish=s.rough;let facing=dot(s.wo,s.ng);
  var dry=stable(t) && (t.layers&UNLIT)==0u;
  let basis=abs(t.uv.x*t.uv.w-t.uv.y*t.uv.z)>1e-6;
  if ((t.flags&6144u)==0u && s.rough>.12) {
    if (detail.z>0.) {s.rough=detail.z;s.metal=detail.w;}
    finish=s.rough;
    if (r.depth>0. && basis) {
      let deriv=(field.xy*255.-128.)/48.*fieldSize*(r.depth/max(.0001,r.units*min(fieldSize.x,fieldSize.y)));
      var slope=(deriv.x*r.du+deriv.y*r.dv)*smoothstep(.055,.30,facing)*(1.-smoothstep(3.6,6.6,rl));
      if (r.response==1u) {slope*=.46;}
      slope/=max(1.,length(slope)*.62);slope*=min(1.,.84*facing/max(.0001,dot(slope,s.wo)));
      s.n=unit(s.n-slope);let joint=1.-smoothstep(.17,.71,field.z);
      s.rough=clamp(s.rough+.16*joint-.075*saturate(length(slope))+.045*smoothstep(1.5,4.,rl),.21,.98);
      s.cavity=1.-.48*joint*(1.-smoothstep(3.,6.,rl));
      switch r.response {
        case 1u: {
          s.f0=.018;s.metal=0.;s.rough=.26+.26*max(joint,smoothstep(.12,.62,length(slope)))+.10*smoothstep(1.,4.,rl);
          s.cavity=mix(s.cavity,1.,.5);
        }
        case 2u: {s.metal=0.;s.rough=.78+.15*joint;}
        case 3u: {s.metal=0.;s.rough=.83+.12*joint;}
        case 4u: {s.metal=0.;s.rough=.46+.22*joint+.10*saturate(length(slope));}
        case 5u: {s.metal=mix(max(.50,s.metal),.16,joint);s.rough=mix(clamp(s.rough,.32,.53),.71,joint);}
        case 6u: {s.metal=0.;s.rough=.62+.19*joint;}
        default: {}
      }
      if (r.response!=0u) {finish=s.rough;dry=false;}
    } else if (basis && detail.z>0.) {
      let dh=(128./255.-detail.xy)*4.*smoothstep(.08,.30,facing);
      let level=exp2(-ml);
      s.n=unit(s.n-.38*level*(tangent(t,false)*dh.x+tangent(t,true)*dh.y));
      s.rough=max(s.rough,.35*(1.-level));
    }
  }
  var pigment=0.;
  if ((t.flags&0xff0000u)==0u && s.f0==.04 && !portrait(t)) {
    let dielectric=1.-smoothstep(0.,.09,s.metal);var matte=smoothstep(.53,.78,finish);
    var sheen=.10*sq(s.cavity);
    if (dry) {
      matte=smoothstep(.40,.48,finish);sheen*=sq(sq(min(1.,s.rough/.78)));
      pigment=dielectric*matte*(1.-smoothstep(.55,.70,finish));
    }
    if (wardrobe(t)) {pigment=.72*dielectric*matte;}
    s.coat=mix(1.,sheen,dielectric*matte);
  }
  if (portrait(t) && moving(t) && t.layers==0u && (t.flags&6144u)==0u) {
    s.rough=.69;s.f0=mix(.003,.025,smoothstep(.07,.47,energy(tex.rgb)));
    if (t.fixture==HAIR) {s.rough=.72;s.f0=mix(.0035,.018,smoothstep(.08,.50,tex.r));}
    if (t.fixture==FACE) {
      let q=(uv-vec2f(.66,.377))/vec2f(.094,.049);
      let eye=(1.-smoothstep(.52,1.05,dot(q,q)))*(1.-smoothstep(2.,4.7,lod));
      if (basis) {s.n=unit(s.n+eye*(.47*q.x*tangent(t,false)+.26*q.y*tangent(t,true)));}
      s.rough=mix(s.rough,.32,eye);s.f0=mix(s.f0,.022,eye);
    }
  }
  if (dot(s.n,s.wo)<.05) {s.n=s.ng;}
  let result=paintLayers(t,uv,s,tex,grad,wave);s.albedo=result.albedo;s.glow=result.glow;
  if (pigment>0. && peak(s.glow)==0.) {
    s.albedo*=min(1.+.83*pigment*smoothstep(.024,.14,energy(s.albedo)),.96/peak(s.albedo));
  }
  return s;
}
