'use strict';
// Dedicated worker renderer. Draw and State layouts live in raster.cpp.
async function createGPU(canvas,revision,fail) {
  const adapter=await navigator.gpu?.requestAdapter({powerPreference:'high-performance'});
  if (!adapter) throw Error('WebGPU isn’t available. Use a current version of Chrome with hardware acceleration, on HTTPS or localhost.');
  const device=await adapter.requestDevice(), queue=device.queue;
  device.lost.then(info=>fail(Error('WebGPU device lost. '+info.message)));
  device.onuncapturederror=e=>fail(e.error);
  const context=canvas.getContext('webgpu'), format=navigator.gpu.getPreferredCanvasFormat();
  const module=device.createShaderModule({code:await (await fetch('stages.wgsl'+revision)).text()});
  const errors=(await module.getCompilationInfo()).messages.filter(m=>m.type==='error');
  if (errors.length) throw Error(errors.map(e=>e.lineNum+': '+e.message).join('\n'));
  const ultra=await createUltra(device,format,revision);
  const imageLayout=device.createBindGroupLayout({entries:[
    {binding:0,visibility:2,texture:{}},{binding:1,visibility:2,sampler:{}},{binding:2,visibility:2,texture:{}}]});
  const stateLayout=device.createBindGroupLayout({entries:[{binding:0,visibility:3,
    buffer:{type:'uniform',hasDynamicOffset:true,minBindingSize:256}}]});
  const layout=device.createPipelineLayout({bindGroupLayouts:[stateLayout,imageLayout,imageLayout]});
  const images=new Map(), pipelines=new Map(), samplers=new Map();
  const depthFormat='depth24plus-stencil8';
  let color,depth,width,height,vertices,states,uniform;
  let comparing=false,original,originalDepth,paired=false,worldDrawn=false;
  function compare(on) {
    ultra.invalidate();
    comparing=on;
    if (!on || original?.width!==width || original?.height!==height) {
      original?.destroy();originalDepth?.destroy();original=originalDepth=null;
    }
    if (on && width && !original) {
      const size=[width,height];
      original=device.createTexture({size,format,usage:GPUTextureUsage.RENDER_ATTACHMENT|GPUTextureUsage.COPY_SRC});
      originalDepth=device.createTexture({size,format:depthFormat,usage:GPUTextureUsage.RENDER_ATTACHMENT});
    }
  }
  function output(pair) {
    if (pair===paired && canvas.width===width*(pair?2:1) && canvas.height===height) return;
    paired=pair;
    canvas.width=width*(pair?2:1);canvas.height=height;
    postMessage({paired});
  }
  function size(w,h) {
    if (w===width && h===height) return;
    width=w;height=h;output(false);compare(comparing);
    context.configure({device,format,alphaMode:'opaque',usage:GPUTextureUsage.COPY_DST|GPUTextureUsage.RENDER_ATTACHMENT});
    color?.destroy(); depth?.destroy();
    const size=[w,h];
    color=device.createTexture({size,format,usage:GPUTextureUsage.RENDER_ATTACHMENT|GPUTextureUsage.COPY_SRC|GPUTextureUsage.TEXTURE_BINDING});
    ultra.resize(w,h);
    depth=device.createTexture({size,format:depthFormat,usage:GPUTextureUsage.RENDER_ATTACHMENT});
    postMessage({size});
  }
  function remove(id) {const t=images.get(id);if (t) {ultra.drop(t);t.texture?.destroy();images.delete(id);}}
  function reset() { ultra.reset();for (const id of images.keys()) if (id) remove(id); }
  function image(id) {
    if (!images.has(id)) images.set(id,{bits:0});
    return images.get(id);
  }
  function parameter(id,k,v) {
    let bit,on;
    switch (k) {
      case 0x2802: bit=1;on=v!==0x2901;break;
      case 0x2803: bit=2;on=v!==0x2901;break;
      case 0x2800: bit=4;on=v===0x2600;break;
      case 0x2801: bit=8;on=v!==0x2600 && v!==0x2601;break;
      default:return;
    }
    const t=image(id); t.bits=on?t.bits|bit:t.bits&~bit; t.group=t.hiGroup=null;
  }
  function upload(heap,id,level,w,h,p,opaque) {
    const t=image(id);
    if (!level) {
      ultra.drop(t);
      const mipLevelCount=1+Math.floor(Math.log2(Math.max(w,h)));
      if (t.texture?.width!==w || t.texture.height!==h) {
        t.texture?.destroy();
        t.texture=device.createTexture({size:[w,h],format:'rgba8unorm',mipLevelCount,
          usage:GPUTextureUsage.TEXTURE_BINDING|GPUTextureUsage.COPY_DST|GPUTextureUsage.COPY_SRC});
        t.group=null;
      }
    }
    if (!t.texture || level>=t.texture.mipLevelCount) return;
    let pixels=heap.subarray(p,p+w*h*4);
    if (opaque) {
      pixels=pixels.slice(); const words=new Uint32Array(pixels.buffer);
      for (let i=0;i<words.length;i++) words[i]|=0xff000000;
    }
    if (!level) ultra.upload(id,w,h,pixels);
    queue.writeTexture({texture:t.texture,mipLevel:level},pixels,{bytesPerRow:w*4},[w,h]);
  }
  upload(new Uint8Array([255,255,255,255]),0,0,1,1,0,0);
  function bind(id,high=false) {
    const t=images.get(id)?.texture?images.get(id):images.get(0);
    const key=high?'hiGroup':'group';
    if (!t[key]) {
      const b=t.bits, filter=b&4?'nearest':'linear';
      if (!samplers.has(b)) samplers.set(b,device.createSampler({addressModeU:b&1?'clamp-to-edge':'repeat',
        addressModeV:b&2?'clamp-to-edge':'repeat',magFilter:filter,minFilter:filter,mipmapFilter:filter,
        lodMaxClamp:b&8?32:0,maxAnisotropy:(b&12)===8?4:1}));
      t[key]=device.createBindGroup({layout:imageLayout,entries:[
        {binding:0,resource:(high?t.hi:t.texture).createView()},{binding:1,resource:samplers.get(b)},{binding:2,resource:t.texture.createView()}]});
    }
    return t[key];
  }
  const cmp=['never','less','equal','less-equal','greater','not-equal','greater-equal','always'];
  const factors=['src','one-minus-src','src-alpha','one-minus-src-alpha','dst-alpha','one-minus-dst-alpha',
    'dst','one-minus-dst','src-alpha-saturated'];
  const factor=v=>v<2?(v?'one':'zero'):factors[v-0x300];
  const op=v=>({0:'zero',0x1e01:'replace',0x1e02:'increment-clamp',0x1e03:'decrement-clamp',0x150a:'invert'})[v]||'keep';
  // GL_DST_COLOR / GL_SRC_COLOR: modulate the underlying surface, not a
  // second coat of paint. Use the same classification for blending and LOD.
  function detail(u,k) {return !u[k+6] && u[k+2]===0x306 && u[k+3]===0x300;}
  function pipeline(u,f,k,scene) {
    const key=(scene?'u':'r')+u.subarray(k,k+15).join(':');
    let result=pipelines.get(key);
    if (result) return result;
    const topology=['point-list','line-list',null,'line-strip','triangle-list','triangle-strip'][u[k]];
    const cullMode=!u[k+4]?'none':u[k+4]===0x405?'back':'front';
    const mask=u[k+1],writeMask=(mask&1)*8+(mask&2)*2+(mask&4)/2+(mask&8)/8;
    const blend={srcFactor:factor(u[k+2]),dstFactor:factor(u[k+3])};
    const depthStencil={format:depthFormat,depthCompare:cmp[u[k+5]&7],depthWriteEnabled:!!u[k+6],
      depthBiasSlopeScale:f[k+13],depthBias:f[k+14]};
    if (u[k+7]) {
      const face={compare:cmp[u[k+7]&7],failOp:op(u[k+10]),depthFailOp:op(u[k+11]),passOp:op(u[k+12])};
      Object.assign(depthStencil,{stencilFront:face,stencilBack:face,stencilReadMask:u[k+8],stencilWriteMask:u[k+9]});
    }
    const targets=[{format,writeMask,blend:{color:blend,alpha:blend}}];
    if (scene) {
      // Multipass lightmaps and transparent sprites affect colour, never
      // overwrite the primary surface that the rays must leave from.
      const solid=u[k+6] && writeMask===15 && u[k+2]===1 && u[k+3]===0;
      for (const format of ultra.targets) targets.push({format,writeMask:solid?15:0});
      // Alice's detail stages modulate the underlying reflectance as
      // dst*src + src*dst. Carry their detail into ray lighting as well as
      // the original colour, without touching coverage, metal or normals.
      if (detail(u,k) && writeMask===15) {
        targets[3]={format:ultra.targets[2],writeMask:7,blend:{color:blend,alpha:{}}};
      }
    }
    result=device.createRenderPipeline({layout,primitive:{topology,cullMode},depthStencil,
      vertex:{module,entryPoint:'vs',buffers:[{arrayStride:32,attributes:[
        {shaderLocation:0,offset:0,format:'float32x3'},{shaderLocation:1,offset:12,format:'float32x4'},
        {shaderLocation:2,offset:28,format:'unorm8x4'}]}]},
      fragment:{module,entryPoint:scene?'scene':'fs',targets}});
    pipelines.set(key,result); return result;
  }
  function buffer(old,n,usage) {
    if (old && old.size>=n) return old;
    old?.destroy();
    return device.createBuffer({size:2**Math.ceil(Math.log2(Math.max(4096,n))),usage:usage|GPUBufferUsage.COPY_DST});
  }
  function submit(heap,vp,n,sp,dp,count) {
    vertices=buffer(vertices,n*32,GPUBufferUsage.VERTEX);
    const next=buffer(states,count*256,GPUBufferUsage.UNIFORM);
    if (next!==states) {
      states=next;
      uniform=device.createBindGroup({layout:stateLayout,entries:[{binding:0,resource:{buffer:states,size:256}}]});
    }
    if (n) queue.writeBuffer(vertices,0,heap,vp,n*32);
    const u=new Uint32Array(heap.buffer,dp,count*32), f=new Float32Array(heap.buffer,dp,count*32);
    const s=new Float32Array(heap.buffer,sp,count*64);
    if (ultra.glow && !ultra.active && s[15]!==0) color=ultra.bloom(color);
    if (ultra.active) for (let i=0;i<count;i++) {
      const k=i*32,idx=i*64+63,id=s[idx];
      if (!id) continue;
      const slot=u[k+17]===id?1:u[k+18]===id?2:0;
      if (!slot) {
        // Slot 3 marks an independently tiled detail pass with real mips.
        s[idx]=detail(u,k) && (images.get(u[k+17])?.bits&8)?3:0;
        continue;
      }
      s[idx]=ultra.request(images.get(id))?-slot:slot;
    }
    queue.writeBuffer(states,0,heap,sp,count*256);
    // Replay the exact same posed vertices, camera, textures, animation time
    // and HUD. The left pass never requests a reconstruction or writes to
    // Enhanced's depth, G-buffer or temporal history.
    const encoder=device.createCommandEncoder();
    if (original) draw(encoder,original,originalDepth,false,heap,sp,u,f,s,count);
    draw(encoder,color,depth,ultra.active,heap,sp,u,f,s,count);
    queue.submit([encoder.finish()]);
  }
  function draw(encoder,target,z,scene,heap,sp,u,f,s,count) {
    const view=target.createView(), depthView=z.createView();
    let pass,previous;
    for (let i=0;i<count;i++) {
      const k=i*32,clear=u[k+15];
      if (!pass || clear) {
        pass?.end(); previous=null;
        pass=encoder.beginRenderPass({colorAttachments:[{view,storeOp:'store',loadOp:clear&0x4000?'clear':'load',
          clearValue:new Float32Array(heap.buffer,sp+i*256+128,4)},...(scene?ultra.attachments():[])],depthStencilAttachment:{view:depthView,
          depthLoadOp:clear&256?'clear':'load',depthStoreOp:'store',depthClearValue:f[k+25],
          stencilLoadOp:clear&1024?'clear':'load',stencilStoreOp:'store',stencilClearValue:u[k+16]}});
        pass.setVertexBuffer(0,vertices);
        if (clear) continue;
      }
      let x=u[k+27]|0,y=u[k+28]|0;
      const right=Math.min(width,x+(u[k+29]|0)),top=Math.min(height,y+(u[k+30]|0));
      x=Math.max(0,x); y=Math.max(0,y);
      if (right<=x || top<=y) continue;
      const p=pipeline(u,f,k,scene);
      if (p!==previous) { pass.setPipeline(p); previous=p; }
      pass.setViewport(f[k+21],height-f[k+22]-f[k+24],f[k+23],f[k+24],f[k+25],f[k+26]);
      pass.setScissorRect(x,height-top,right-x,top-y);
      pass.setStencilReference(u[k+16]);
      pass.setBindGroup(0,uniform,[i*256]);
      const slot=scene?s[i*64+63]:0;
      pass.setBindGroup(1,bind(u[k+17],slot===-1)); pass.setBindGroup(2,bind(u[k+18],slot===-2));
      pass.draw(u[k+20],1,u[k+19]);
    }
    pass.end();
  }
  function resolve(...args) {
    worldDrawn=true;
    color=ultra.finish(color,depth,...args);
  }
  function present(gameplay) {
    color=ultra.bloom(color);
    output(!!(original && gameplay && worldDrawn));
    worldDrawn=false;
    const encoder=device.createCommandEncoder(),texture=context.getCurrentTexture();
    if (paired) encoder.copyTextureToTexture({texture:original},{texture},[width,height]);
    encoder.copyTextureToTexture({texture:color},{texture,origin:[paired?width:0,0]},[width,height]);
    queue.submit([encoder.finish()]);
  }
  // Save shots are taken from the UI-free render, before presentation. Copy
  // only on request, and let the next frame run while the GPU returns it.
  const captures=new Set();
  async function snapshot(fs,file,w,h) {
    if (!/^(save|screenshots)\/[\w .-]+\.tga$/i.test(file)) return;
    color=ultra.bloom(color);
    // A regular comparison screenshot includes both complete views. Keep
    // save-slot previews single-view so their 4:3 crop stays on the player.
    const slot=file.startsWith('save/'),pair=!slot && !!original;
    const sw=pair?2*width:width, sh=height;
    if (!slot) {w=sw;h=sh;}
    if (w<1 || h<1 || w>sw || h>sh) return;
    const stride=Math.ceil(sw/64)*256;
    const target=device.createBuffer({size:stride*sh,usage:GPUBufferUsage.MAP_READ|GPUBufferUsage.COPY_DST});
    try {
      const encoder=device.createCommandEncoder();
      if (pair) encoder.copyTextureToBuffer({texture:original},{buffer:target,bytesPerRow:stride},[width,sh]);
      encoder.copyTextureToBuffer({texture:color},{buffer:target,bytesPerRow:stride,offset:pair?width*4:0},[width,sh]);
      queue.submit([encoder.finish()]);
      await target.mapAsync(GPUMapMode.READ);
      const src=new Uint8Array(target.getMappedRange()), out=new Uint8Array(18+3*w*h);
      out.set([2],2);out.set([w&255,w>>8,h&255,h>>8,24],12);
      // TGA stores BGR, bottom row first. Match the menu's 4:3 crop and
      // monochrome preview; ordinary screenshots keep full colour.
      const crop=slot?Math.floor(sh*4/3):sw, left=(sw-crop)>>1, b=format==='bgra8unorm'?0:2;
      for (let y=0,d=18;y<h;y++) for (let x=0;x<w;x++,d+=3) {
        const x0=Math.floor(x*crop/w),x1=Math.ceil((x+1)*crop/w);
        const y0=Math.floor(y*sh/h),y1=Math.ceil((y+1)*sh/h);
        let red=0,green=0,blue=0;
        for (let j=y0;j<y1;j++) for (let i=x0;i<x1;i++) {
          const p=(sh-1-j)*stride+(left+i)*4;
          red+=src[p+2-b];green+=src[p+1];blue+=src[p+b];
        }
        if (slot) {
          out[d]=out[d+1]=out[d+2]=Math.min(255,2.55*Math.max(red,green,blue)/((x1-x0)*(y1-y0)));
        } else {out[d]=blue;out[d+1]=green;out[d+2]=red;}
      }
      if (!slot) fs.mkdirTree('/game/base/screenshots');
      fs.writeFile((slot?'/profile/':'/game/base/')+file,out);
    } finally {target.destroy();}
  }
  function capture(...args) {
    const p=snapshot(...args).catch(e=>console.warn('Could not save screenshot:',e.message));
    captures.add(p);p.finally(()=>captures.delete(p));
  }
  return {size,compare,reset,remove,upload,parameter,submit,present,capture,world:ultra.world,begin:ultra.begin,accents:ultra.accents,resolve,captured:()=>Promise.all(captures),
    drain:()=>queue.onSubmittedWorkDone()};
}
