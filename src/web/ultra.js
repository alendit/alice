'use strict';
// All resources are owned by the live game worker. No persistent asset cache,
// no native overrides, no second renderer ticking another copy of the game.
async function createUltra(device,format,revision) {
  const {queue}=device, T=GPUTextureUsage, B=GPUBufferUsage;
  async function shader(file) {
    const response=await fetch(file+'.wgsl'+revision);
    if (!response.ok) throw Error('Could not load '+file+'.wgsl');
    const module=device.createShaderModule({label:file,code:await response.text()});
    const errors=(await module.getCompilationInfo()).messages.filter(m=>m.type==='error');
    if (errors.length) throw Error(errors.map(e=>`${file}:${e.lineNum} ${e.message}`).join('\n'));
    return module;
  }
  const [sr,rt,post,model]=await Promise.all([shader('reconstruct'),shader('lighting'),shader('resolve'),
    fetch('sr.bin'+revision).then(r=>{
      if (!r.ok) throw Error('Could not load sr.bin');
      return r.arrayBuffer();
    })]);
  // 251,056 little-endian binary16 values. Reject infinities and NaNs.
  if (model.byteLength!==502112 || new Uint16Array(model).some(v=>(v&0x7c00)===0x7c00))
    throw Error('Invalid 4× model');
  const compute=(module,entryPoint,constants={})=>device.createComputePipelineAsync({layout:'auto',compute:{module,entryPoint,constants}});
  const render=(entryPoint,...formats)=>device.createRenderPipelineAsync({layout:'auto',
    vertex:{module:post,entryPoint:'screen'},fragment:{module:post,entryPoint,targets:formats.map(format=>({format}))}});
  const [stem,hidden,reconstruct,integrate,denoise,resolve,extract,lens]=await Promise.all([compute(sr,'stem'),
    Promise.all([0,1,2,3,4,5].map(layer=>compute(sr,'hidden',{layer}))),compute(sr,'reconstruct'),compute(rt,'integrate'),
    render('denoise','rgba16float'),render('resolve',format,'rg32uint'),render('extract','rgba8unorm'),render('lens',format)]);
  const add={srcFactor:'one',dstFactor:'one'};
  const motes=await device.createRenderPipelineAsync({layout:'auto',primitive:{topology:'triangle-strip'},
    vertex:{module:rt,entryPoint:'mote'},depthStencil:{format:'depth24plus-stencil8',depthWriteEnabled:false,depthCompare:'less-equal'},
    fragment:{module:rt,entryPoint:'glow',targets:[{format,blend:{color:add,alpha:add}}]}});
  const storage=size=>device.createBuffer({size,usage:B.STORAGE|B.COPY_DST});
  const weights=storage(model.byteLength),atlas=storage(1536*4096);
  queue.writeBuffer(weights,0,model);
  const linear=device.createSampler({magFilter:'linear',minFilter:'linear'});
  const edges=Array.from({length:4},(_,i)=>device.createSampler({magFilter:'linear',minFilter:'linear',
    addressModeU:i&1?'clamp-to-edge':'repeat',addressModeV:i&2?'clamp-to-edge':'repeat'}));
  function bindings(pipe,resources) {
    return device.createBindGroup({layout:pipe.getBindGroupLayout(0),entries:resources.flatMap((resource,binding)=>
      resource?[{binding,resource}]:[])});
  }
  function dispatch(encoder,pipe,resources,w,h,groups=1) {
    const pass=encoder.beginComputePass();pass.setPipeline(pipe);pass.setBindGroup(0,bindings(pipe,resources));
    pass.dispatchWorkgroups(Math.ceil(w/8),Math.ceil(h/8),groups);pass.end();
  }
  function draw(encoder,pipe,view,resources,extra) {
    const colorAttachments=[{view,loadOp:'clear',storeOp:'store'}];
    if (extra) colorAttachments.push({view:extra,loadOp:'clear',storeOp:'store'});
    const pass=encoder.beginRenderPass({colorAttachments});
    pass.setPipeline(pipe);pass.setBindGroup(0,bindings(pipe,resources));pass.draw(3);pass.end();
  }
  // Small, fixed secondary-ray atlas. Main visibility never samples this.
  const tile=new Uint8Array(4096);
  function upload(id,w,h,pixels) {
    if (id<1024 || id>=1024+1536) return;
    for (let y=0,d=0;y<32;y++) for (let x=0;x<32;x++) {
      let p=(Math.floor((y+.5)*h/32)*w+Math.floor((x+.5)*w/32))*4;
      tile[d++]=pixels[p++];tile[d++]=pixels[p++];tile[d++]=pixels[p++];tile[d++]=pixels[p];
    }
    queue.writeBuffer(atlas,(id-1024)*4096,tile);
  }
  // Bound first-use work independently of source image size. Include the
  // seven intermediate halos in scratch, not in the visible 4x or 2x mips.
  const side=128, maxTiles=4, stride=Math.max(16,device.limits.minUniformBufferOffsetAlignment);
  const tiles=device.createBuffer({size:stride*maxTiles,usage:B.UNIFORM|B.COPY_DST});
  const scratch=Array.from({length:2},()=>({buffer:storage((side+14)**2*64*4)}));
  const net={buffer:weights};
  function refineTile(encoder,t,slot,x,y,w,h) {
    const area={buffer:tiles,offset:slot*stride,size:16};
    queue.writeBuffer(tiles,area.offset,new Uint32Array([x,y,w,h]));
    const src=t.texture.createView(), sampler=edges[t.bits&3];
    dispatch(encoder,stem,[src,sampler,net,,,area,,scratch[0]],w+14,h+14);
    for (let i=0;i<hidden.length;i++) {
      const halo=12-2*i;
      dispatch(encoder,hidden[i],[,,net,,,area,scratch[i&1],scratch[1-(i&1)]],w+halo,h+halo,2);
    }
    const level=baseMipLevel=>t.building.createView({baseMipLevel,mipLevelCount:1});
    dispatch(encoder,reconstruct,[src,sampler,net,level(0),level(1),area,scratch[0]],w,h);
  }
  let tick=0,resident=0;
  const pending=new Set(), residentImages=new Set(), budget=256*1024*1024;
  function drop(t) {
    pending.delete(t);
    if (!residentImages.delete(t)) return;
    resident-=t.bytes;(t.hi||t.building).destroy();t.hi=t.hiGroup=t.building=null;
  }
  function request(t) {
    if (!t?.texture) return false;
    t.seen=tick;
    if (t.hi) return true;
    const w=t.texture.width,h=t.texture.height;
    if (w*h>1 && Math.max(w,h)<=1024) pending.add(t);
    return false;
  }
  function allocate(t) {
    const src=t.texture,w=src.width,h=src.height;
    let bytes=w*h*(16+4)*4;
    for (let i=0;i<src.mipLevelCount;i++) bytes+=4*Math.max(1,w>>i)*Math.max(1,h>>i);
    if (resident+bytes>budget) for (const old of residentImages) {
      if (old.seen<tick-3) drop(old);
      if (resident+bytes<=budget) break;
    }
    if (resident+bytes>budget) return false;
    t.building=device.createTexture({size:[4*w,4*h],format:'rgba8unorm',mipLevelCount:src.mipLevelCount+2,
      usage:T.COPY_DST|T.STORAGE_BINDING|T.TEXTURE_BINDING});
    t.x=t.y=0;t.bytes=bytes;resident+=bytes;residentImages.add(t);
    return true;
  }
  function refine(encoder) {
    let work=0,slots=0;
    for (const t of pending) {
      if (t.seen!==tick) {pending.delete(t);continue;}
      const src=t.texture,w=src.width,h=src.height;
      if (!t.building) {
        // Don't allocate or evict an image until its first tile can run.
        if (slots===maxTiles || work+Math.min(side,w)*Math.min(side,h)>side*side) return;
        if (!allocate(t)) {pending.delete(t);continue;}
      }
      while (t.y<h) {
        const tw=Math.min(side,w-t.x),th=Math.min(side,h-t.y);
        if (slots===maxTiles || work+tw*th>side*side) return;
        refineTile(encoder,t,slots++,t.x,t.y,tw,th);
        work+=tw*th;t.x+=tw;
        if (t.x===w) {t.x=0;t.y+=th;}
      }
      // Publish only a complete image. Preserve the original pixels from native
      // size down, including 1xN mip tails. No GPU readback or CPU pixels.
      for (let i=0;i<src.mipLevelCount;i++) encoder.copyTextureToTexture({texture:src,mipLevel:i},
        {texture:t.building,mipLevel:i+2},[Math.max(1,w>>i),Math.max(1,h>>i)]);
      t.hi=t.building;t.building=null;pending.delete(t);
    }
  }

  const volumes=storage(640);
  const camera=device.createBuffer({size:224,usage:B.UNIFORM|B.COPY_DST});
  const uniforms=new Float32Array(56),counts=new Uint32Array(uniforms.buffer,48,4);
  const buffers=[];
  function fill(i,heap,at,bytes,min=bytes) {
    if (!buffers[i] || buffers[i].size<min) {
      buffers[i]?.destroy();buffers[i]=storage(Math.max(64,2**Math.ceil(Math.log2(min))));
    }
    if (bytes) queue.writeBuffer(buffers[i],0,heap,at,bytes);
  }
  let previous=false,collecting=false,glow=false,clear=false;
  function reset() {
    previous=collecting=glow=false;counts.fill(0);
    for (const b of buffers) b?.destroy();buffers.length=0;
    for (const t of residentImages) drop(t);pending.clear();
  }
  function world(heap,np,nn,tp,nt,lp,nl,gp,ng,info) {
    reset();if (!nn) return;
    fill(0,heap,np,nn*32);fill(1,heap,tp,nt*64);
    fill(4,heap,lp,nl*48,(nl+256)*48);fill(5,heap,gp,ng*32);
    uniforms.set(new Float32Array(heap.buffer,info,8),4);counts[0]=nn;
    console.info('WebGPU scene:',nt,'world triangles,',nl,'lights,',ng,'light cells');
  }
  let g=[],history=[],hits=[],paintHistory=[],images=[],spare,bright,air,filtered,width,height,rw,rh;
  const targets=['rgba16float','rgba8unorm','rgba8unorm'];
  function resize(w,h) {
    for (const t of images) t.destroy();images=[];
    spare?.destroy();previous=glow=false;
    width=w;height=h;
    const scale=Math.max(2,Math.ceil(w/360));
    rw=Math.ceil(w/scale);rh=Math.ceil(h/scale);
    function image(format,size,usage=T.RENDER_ATTACHMENT) {
      const t=device.createTexture({size,format,usage:T.TEXTURE_BINDING|usage});
      images.push(t);return t.createView();
    }
    g=targets.map(f=>image(f,[w,h]));
    const pair=()=>[0,1].map(()=>image('rgba16float',[rw,rh],T.STORAGE_BINDING));
    history=pair();hits=pair();
    paintHistory=[0,1].map(()=>image('rg32uint',[w,h]));
    air=image('rgba8unorm',[rw,rh],T.STORAGE_BINDING);
    filtered=image('rgba16float',[rw,rh]);
    bright=image('rgba8unorm',[Math.ceil(w/4),Math.ceil(h/4)]);
    spare=device.createTexture({size:[w,h],format,usage:T.TEXTURE_BINDING|T.RENDER_ATTACHMENT|T.COPY_SRC});
  }
  function begin() {
    collecting=!!counts[0];clear=true;tick++;
  }
  function attachments() {
    const loadOp=clear?'clear':'load';clear=false;
    return g.map(view=>({view,loadOp,storeOp:'store'}));
  }
  function accents(heap,ptr,n) {
    if (n) queue.writeBuffer(volumes,0,heap,ptr,n*64);
    uniforms[54]=n;
  }
  function finish(color,depth,heap,np,nn,tp,nt,lp,nl,vp,pp,ep,time) {
    if (!collecting) return color;
    collecting=false;
    fill(2,heap,np,nn*32);fill(3,heap,tp,nt*64);
    if (nl) queue.writeBuffer(buffers[4],uniforms[11]*48,heap,lp,nl*48);
    const view=new Float32Array(heap.buffer,vp,16),projection=new Float32Array(heap.buffer,pp,16);
    uniforms.set(new Float32Array(heap.buffer,ep,3));uniforms[3]=time;
    counts[1]=nn;counts[2]=nl;counts[3]=tick;
    const dt=time-uniforms[55];
    const travel=Math.hypot(uniforms[0]-uniforms[32],uniforms[1]-uniforms[33],uniforms[2]-uniforms[34]);
    uniforms[35]=previous && dt>=0 && dt<.15 && travel<96?1:0;uniforms[55]=time;
    uniforms[52]=width;uniforms[53]=height;
    for (let i=0;i<16;i++) {
      let sum=0;for (let k=0;k<4;k++) sum+=projection[k*4+(i&3)]*view[(i&12)+k];
      uniforms[i+36]=sum;
    }
    queue.writeBuffer(camera,0,uniforms);
    uniforms.copyWithin(16,36,52);uniforms.copyWithin(32,0,3);previous=true;
    const encoder=device.createCommandEncoder();
    dispatch(encoder,integrate,[{buffer:camera},...buffers.map(buffer=>({buffer})),{buffer:atlas},...g,
      history[0],hits[0],history[1],hits[1],{buffer:volumes},air],rw,rh);
    draw(encoder,denoise,filtered,[,,g[1],,history[1],hits[1]]);
    draw(encoder,resolve,spare.createView(),[color.createView(),...g,filtered,hits[1],null,linear,air,
      {buffer:camera},paintHistory[0]],paintHistory[1]);
    if (uniforms[54]) {
      const pass=encoder.beginRenderPass({colorAttachments:[{view:spare.createView(),loadOp:'load',storeOp:'store'}],
        depthStencilAttachment:{view:depth.createView(),depthReadOnly:true,stencilReadOnly:true}});
      pass.setPipeline(motes);
      const args=[{buffer:camera}];args[15]={buffer:volumes};
      pass.setBindGroup(0,bindings(motes,args));pass.draw(4,4*uniforms[54]);pass.end();
    }
    history.reverse();hits.reverse();paintHistory.reverse();
    refine(encoder);queue.submit([encoder.finish()]);
    const result=spare;spare=color;glow=true;return result;
  }
  function bloom(color) {
    if (!glow) return color;
    glow=false;
    const encoder=device.createCommandEncoder(),src=color.createView();
    draw(encoder,extract,bright,[src,,,,,,,linear]);
    draw(encoder,lens,spare.createView(),[src,,,,,,bright,linear]);
    queue.submit([encoder.finish()]);
    const result=spare;spare=color;return result;
  }
  return {world,reset,resize,begin,accents,finish,attachments,targets,upload,drop,request,bloom,
    invalidate(){previous=false;},get active(){return collecting;},get glow(){return glow;}};
}
