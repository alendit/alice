// 4x student from train.py. Eight valid 3x3 convolutions require
// eight *source* texels of context. Look through tile boundaries into the
// original with its own address modes; never wrap or clamp a scratch tile.
@group(0) @binding(0) var original:texture_2d<f32>;
@group(0) @binding(1) var edge:sampler;
@group(0) @binding(2) var<storage,read> weights:array<vec2u>;
@group(0) @binding(3) var four:texture_storage_2d<rgba8unorm,write>;
@group(0) @binding(4) var two:texture_storage_2d<rgba8unorm,write>;
@group(0) @binding(5) var<uniform> tile:vec4u; // origin and interior extent
@group(0) @binding(6) var<storage,read> features:array<vec4f>;
@group(0) @binding(7) var<storage,read_write> result:array<vec4f>;

const channels=16u; // 64 features, packed four at a time
const stemBias=27u*channels;
const hiddenBase=stemBias+channels;
const hiddenSize=(9u*64u+1u)*channels;
const headBase=hiddenBase+6u*hiddenSize;
const headBias=headBase+9u*64u*12u;
override layer:u32=0u;

// Binary16 storage, float32 accumulation. No optional shader-f16 feature.
fn weight(i:u32)->vec4f {
  let bits=weights[i];
  return vec4f(unpack2x16float(bits.x),unpack2x16float(bits.y));
}
fn at(p:vec2u)->u32 {return (p.y*(tile.z+14u)+p.x)*channels;}
fn activate(z:vec4f)->vec4f {return max(z,.1*z);}

@compute @workgroup_size(8,8) fn stem(@builtin(global_invocation_id) id:vec3u) {
  if (any(id.xy>=tile.zw+14u)) {return;}
  let pixel=1./vec2f(textureDimensions(original));
  let uv=(vec2f(tile.xy+id.xy)-6.5)*pixel;
  let center=textureSampleLevel(original,edge,uv,0);
  var z:array<vec4f,16>;
  for (var k=0u;k<9u;k++) {
    let offset=vec2i(i32(k%3u),i32(k/3u))-1;
    let s=textureSampleLevel(original,edge,uv+vec2f(offset)*pixel,0);
    // The exported kernel is DC-free. Subtract the center explicitly so
    // invisible neighbours don't contribute arbitrary RGB at cutout edges.
    let delta=(s.rgb-center.rgb)*(8.*min(1.,8.*min(s.a,center.a)));
    for (var c=0u;c<3u;c++) {
      let w=(k*3u+c)*channels;
      for (var j=0u;j<channels;j++) {z[j]+=delta[c]*weight(w+j);}
    }
  }
  for (var j=0u;j<channels;j++) {result[at(id.xy)+j]=activate(z[j]+weight(stemBias+j));}
}

// Shrink the halo one texel per side per layer. Two scratch buffers suffice
// regardless of texture size; the CPU never maps intermediate feature maps.
@compute @workgroup_size(8,8) fn hidden(@builtin(global_invocation_id) id:vec3u) {
  if (any(id.xy>=tile.zw+(6u-layer)*2u)) {return;}
  // Each z-slice computes 32 output channels to limit register pressure.
  let slice=id.z*8u;
  let base=hiddenBase+layer*hiddenSize+slice;
  var z:array<vec4f,8>;
  for (var k=0u;k<9u;k++) {
    let p=at(id.xy+vec2u(k%3u,k/3u));
    for (var i=0u;i<channels;i++) {
      let v=features[p+i];
      let w=base+(k*channels+i)*4u*channels;
      for (var j=0u;j<8u;j++) {
        z[j]+=v.x*weight(w+j)+v.y*weight(w+j+16u)+v.z*weight(w+j+32u)+v.w*weight(w+j+48u);
      }
    }
  }
  let bias=base+hiddenSize-channels;
  for (var j=0u;j<8u;j++) {result[at(id.xy)+slice+j]=activate(z[j]+weight(bias+j));}
}

@compute @workgroup_size(8,8) fn reconstruct(@builtin(global_invocation_id) id:vec3u) {
  if (any(id.xy>=tile.zw)) {return;}
  let p=tile.xy+id.xy;
  let pixel=1./vec2f(textureDimensions(original));
  let uv=(vec2f(p)+.5)*pixel;
  let center=textureLoad(original,p,0);
  // 48 outputs in RGB, row, column order (PyTorch pixel shuffle).
  var rows:array<vec4f,12>;
  for (var k=0u;k<9u;k++) {
    let source=at(id.xy+vec2u(k%3u,k/3u));
    for (var i=0u;i<channels;i++) {
      let v=features[source+i];
      let w=headBase+(k*channels+i)*48u;
      for (var j=0u;j<12u;j++) {
        rows[j]+=v.x*weight(w+j)+v.y*weight(w+j+12u)+v.z*weight(w+j+24u)+v.w*weight(w+j+36u);
      }
    }
  }
  for (var j=0u;j<12u;j++) {rows[j]=(rows[j]+weight(headBias+j))*.125;}
  var mip:array<vec4f,4>;
  for (var k=0;k<16;k++) {
    let x=k%4; let y=k/4;
    let sub=uv+(.25*vec2f(f32(x),f32(y))-.375)*pixel;
    let raw=textureSampleLevel(original,edge,sub,0);
    let rgb=center.rgb+vec3f(rows[y][x],rows[y+4][x],rows[y+8][x]);
    let v=vec4f(mix(raw.rgb,clamp(rgb,vec3f(0),vec3f(1)),smoothstep(.15,.95,center.a)),raw.a);
    textureStore(four,vec2i(p)*4+vec2i(x,y),v);
    mip[x/2+2*(y/2)]+=.25*v;
  }
  for (var k=0;k<4;k++) {textureStore(two,vec2i(p)*2+vec2i(k%2,k/2),mip[k]);}
}
