'use strict';
// One scene/pose submission, multiple visibility backends. All resources are
// private to the game worker; only asset-free shader code and model weights
// are fetched. Never persist reconstructed content in the user's profile.
async function createUltra(device,format,revision,images) {
  const {queue}=device,T=GPUTextureUsage,B=GPUBufferUsage;
  async function load(name) {
    const response=await fetch(name+revision);
    if (!response.ok) throw Error('Could not load '+name);
    return response;
  }
  const parts=new Map();
  async function shader(file,...includes) {
    const code=(await Promise.all([...includes,file].map(n=>{
      if (!parts.has(n)) parts.set(n,load(n+'.wgsl').then(r=>r.text()));
      return parts.get(n);
    }))).join('\n');
    const module=device.createShaderModule({label:file,code});
    const errors=(await module.getCompilationInfo()).messages.filter(m=>m.type==='error');
    if (errors.length) throw Error(errors.map(e=>`${file}:${e.lineNum} ${e.message}`).join('\n'));
    return module;
  }
  const [sr,primary,rt,post,glass,model]=await Promise.all([shader('reconstruct'),
    shader('primary','scene','paint'),shader('lighting','scene','paint','direct'),shader('resolve','scene','direct'),
    shader('lens','scene'),load('sr.bin').then(r=>r.arrayBuffer())]);
  if (model.byteLength!==502112 || new Uint16Array(model).some(v=>(v&0x7c00)===0x7c00)) throw Error('Invalid 4× model');
  const compute=(module,entryPoint,constants={})=>device.createComputePipelineAsync({layout:'auto',compute:{module,entryPoint,constants}});
  const hdr='rgba16float',guide='rgba32uint',zFormat='depth24plus-stencil8';
  const render=(module,entryPoint,targets=[hdr],vertex='screen',options={})=>device.createRenderPipelineAsync({layout:'auto',
    vertex:{module,entryPoint:vertex},fragment:{module,entryPoint,targets:targets.map(f=>typeof f==='string'?{format:f}:f)},...options});
  const add={srcFactor:'one',dstFactor:'one'},blend={color:add,alpha:add};
  const overlay=(entryPoint,vertex,topology,buffers=[])=>render(glass,entryPoint,[{format:hdr,blend}],vertex,
    {vertex:{module:glass,entryPoint:vertex,buffers},primitive:{topology},
     depthStencil:{format:zFormat,depthWriteEnabled:false,depthCompare:'less-equal'}});
  const [stem,hidden,reconstruct,cameraPass,rankLights,measure,integrate,scatter,mark,schedule,shadows,
         prefilter,repair,resolve,extract,shrink,lens,motes,panesPass]=
    await Promise.all([compute(sr,'stem'),Promise.all([0,1,2,3,4,5].map(layer=>compute(sr,'hidden',{layer}))),compute(sr,'reconstruct'),
      render(primary,'primary',[hdr,guide,hdr],'vertex',{depthStencil:{format:zFormat,depthWriteEnabled:true,depthCompare:'less'}}),
      compute(rt,'rankLights'),compute(rt,'measure'),compute(rt,'integrate'),compute(rt,'scatterAir'),
      compute(post,'mark'),compute(post,'schedule'),compute(post,'shadows'),
      render(post,'prefilter',[hdr,hdr]),render(post,'repair',[hdr,hdr]),
      render(post,'resolve',[hdr,guide]),render(glass,'extract'),render(glass,'shrink'),render(glass,'develop',[format]),
      overlay('glow','mote','triangle-strip'),overlay('glass','pane','triangle-list',[{arrayStride:24,attributes:[
        {shaderLocation:0,offset:0,format:'float32x3'},{shaderLocation:1,offset:12,format:'uint32'},{shaderLocation:2,offset:16,format:'float32x2'}]}])]);
  const storage=size=>device.createBuffer({size,usage:B.STORAGE|B.COPY_DST});
  const weights=storage(model.byteLength);queue.writeBuffer(weights,0,model);
  const linear=device.createSampler({magFilter:'linear',minFilter:'linear'});
  function samplers(aniso) {
    return Array.from({length:4},(_,i)=>device.createSampler({magFilter:'linear',minFilter:'linear',mipmapFilter:'linear',
      maxAnisotropy:aniso,addressModeU:i&1?'clamp-to-edge':'repeat',addressModeV:i&2?'clamp-to-edge':'repeat'}));
  }
  const edges=samplers(1),paintFilters=samplers(8);
  function bindings(pipe,resources,group=0) {
    return device.createBindGroup({layout:pipe.getBindGroupLayout(group),entries:Object.entries(resources)
      .filter(([,v])=>v).map(([binding,resource])=>({binding:+binding,resource}))});
  }
  function workgroups(encoder,pipe,resources,x,y=1,z=1) {
    const pass=encoder.beginComputePass();pass.setPipeline(pipe);pass.setBindGroup(0,bindings(pipe,resources));
    pass.dispatchWorkgroups(x,y,z);pass.end();
  }
  function dispatch(encoder,pipe,resources,w,h,groups=1) {
    workgroups(encoder,pipe,resources,Math.ceil(w/8),Math.ceil(h/8),groups);
  }
  const attachment=view=>({view,loadOp:'clear',storeOp:'store'});
  function draw(encoder,pipe,resources,...outputs) {
    const pass=encoder.beginRenderPass({colorAttachments:outputs.map(attachment)});
    pass.setPipeline(pipe);pass.setBindGroup(0,bindings(pipe,resources));pass.draw(3);pass.end();
  }
  // Atlas for secondary hits. One metadata page and three 64² planes per
  // addressable engine texture. Full-resolution camera textures are separate.
  const meta=new Uint32Array(8192),tile=new Uint8Array(64*64*4);
  let atlas,version=0,epoch=0,worker,busy,completed,unavailable=false;
  const jobs=new Set();
  function sampleTile(pixels,w,h) {
    let r=0,g=0,b=0;
    for (let y=0,d=0;y<64;y++) for (let x=0;x<64;x++) {
      let i=(Math.floor((y+.5)*h/64)*w+Math.floor((x+.5)*w/64))*4;
      r+=tile[d++]=pixels[i++];g+=tile[d++]=pixels[i++];b+=tile[d++]=pixels[i++];tile[d++]=pixels[i];
    }
    return (r>>12)|((g>>12)<<8)|((b>>12)<<16);
  }
  const tileOffset=(i,plane)=>meta.byteLength+tile.length*(3*i+plane);
  function upload(t,id,w,h,pixels) {
    if (id<1024 || id>=1024+1536) return;
    t.id=id;t.slot=id-1023;t.name='';t.hint='';
    const p=t.slot*4;meta[p]=w|(h<<16);meta[p+1]=meta[p+2]=0;
    meta[p+3]=sampleTile(pixels,w,h);t.tile=tile.slice();
    if (atlas) queue.writeBuffer(atlas,tileOffset(t.slot,0),tile);
  }
  function material(id,name) {
    const t=images.get(id);if (!t) return;
    t.name=name.toLowerCase().replace(/\\/g,'/').replace(/\.[^./]+$/,'');
  }
  function prepare(t) {
    if (unavailable || !t?.source || !t.name || t.maps || busy?.target===t || t.failed) return;
    if (/^(textures|models)\//.test(t.name)) jobs.add(t);
  }
  // The solve and mip construction run off the game thread. Publish at most
  // one complete material between frames, never a partial set of planes.
  function processOne() {
    if (completed) {
      const data=completed,t=busy?.target;completed=busy=null;
      if (t && t.id===data.id && images.get(t.id)===t && epoch===data.epoch) {
        if (data.error) {t.failed=true;console.warn('Material unavailable:',data.error);}
        else install(t,data);
      }
    }
    if (busy || !jobs.size) return;
    if (!worker) {
      const active=worker=new Worker('materials.js'+revision);
      active.onmessage=e=>{if (active===worker) completed=e.data;};
      active.onerror=e=>{
        if (active!==worker) return;
        console.warn('Material worker stopped:',e.message||'could not load');
        unavailable=true;active.terminate();worker=busy=completed=null;jobs.clear();
      };
    }
    let selected;
    for (const t of jobs) if (!selected || (t.seen===tick && (selected.seen!==tick || t.priority>selected.priority))) selected=t;
    jobs.delete(selected);busy={target:selected};
    const {id,hint,name,source:{w,h,src}}=selected;
    worker.postMessage({id,epoch,name,hint,w,h,src});
  }
  function install(t,{w,h,depth,factor,detail,gain,relief}) {
    function chain(w,h,levels,channels,plane) {
      const texture=device.createTexture({size:[w,h],format:channels===1?'r8unorm':'rgba8unorm',mipLevelCount:levels.length,
        usage:T.COPY_DST|T.TEXTURE_BINDING});
      for (let i=0;i<levels.length;i++) {
        const x=Math.max(1,w>>i),y=Math.max(1,h>>i);
        queue.writeTexture({texture,mipLevel:i},levels[i],{bytesPerRow:channels*x},[x,y]);
        if (plane && Math.max(x,y)<=64) {
          sampleTile(levels[i],x,y);queue.writeBuffer(atlas,tileOffset(t.slot,plane),tile);plane=0;
        }
      }
      return texture;
    }
    t.maps={detail:chain(w,h,detail,4,1),gain:chain(w,h,gain,1,0)};
    if (depth) t.maps.relief=chain(w*factor,h*factor,relief,4,2);
    meta[t.slot*4+1]=depth;meta[t.slot*4+2]|=1;t.version=++version;
  }
  function remove(t) {
    // The engine can replace a texture in place. Drain an in-flight solve
    // before submitting another, but never install it on the new pixels.
    if (busy?.target===t) busy.target=null;
    jobs.delete(t);
    if (t.maps) {for (const m of Object.values(t.maps)) m.destroy();t.maps=null;}
    t.version=++version;t.failed=false;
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
  function evict(t) {
    pending.delete(t);
    if (!residentImages.delete(t)) return;
    meta[t.slot*4+2]&=~2;t.version=++version;
    resident-=t.bytes;(t.hi||t.building).destroy();t.hi=t.hiGroup=t.building=null;
  }
  function request(t) {
    if (!t?.texture) return false;
    t.seen=tick;prepare(t);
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
      if (old.seen<tick-3) evict(old);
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
      t.version=++version;meta[t.slot*4+2]|=2;
      t.hi=t.building;t.building=null;pending.delete(t);
    }
  }


  const film=new Float32Array(84+10*16+64*12),ints=new Uint32Array(film.buffer);
  const camera=device.createBuffer({size:film.byteLength,usage:B.UNIFORM|B.COPY_DST});
  const buffers=[],batches=[[],[]],groups=new Map();
  let staticIndices=0,layerWords,aliases,paneCount=0,previous=false,calibration;
  const tri=1,program=2,node=4,lights=5,tree=6,areas=7,attr=10,index=11,pane=12;
  function resource(i) {return {buffer:i===0?camera:i===3?atlas:buffers[i]};}
  function scene(...slots) {return Object.fromEntries(slots.map(i=>[i,resource(i)]));}
  function fill(i,heap,at,bytes,offset=0) {
    const old=buffers[i],min=Math.max(offset+bytes,512);
    if (!old || old.size<min) {
      const usage=i===index?B.INDEX:i===pane?B.VERTEX:B.STORAGE;
      const buffer=device.createBuffer({size:2**Math.ceil(Math.log2(min)),usage:usage|B.COPY_DST|B.COPY_SRC});
      if (old && offset) {
        const e=device.createCommandEncoder();e.copyBufferToBuffer(old,0,buffer,0,offset);queue.submit([e.finish()]);
      }
      old?.destroy();buffers[i]=buffer;
    }
    if (bytes) queue.writeBuffer(buffers[i],offset,heap,at,bytes);
  }
  function resetWorld() {
    previous=false;epoch++;level=16;settled=0;stamp=0;unavailable=false;worker?.terminate();worker=busy=completed=null;jobs.clear();
    groups.clear();calibration=null;ints.fill(0);
    for (const b of buffers) b?.destroy();buffers.length=0;atlas?.destroy();atlas=null;
    for (const t of residentImages) evict(t);pending.clear();
    for (const t of images.values()) {
      remove(t);if (t.slot) {meta[4*t.slot+1]=meta[4*t.slot+2]=0;t.hint='';}
    }
  }
  function mesh(heap,fixed,tp,nt,np,nn,ap,bp,nb,ip,ni) {
    const prefix=fixed?0:ints[72];
    fill(tri,heap,tp,nt*112,prefix*112);fill(node,heap,np,nn*48,fixed?0:ints[4]*48);
    fill(attr,heap,ap,nt*96,prefix*96);fill(index,heap,ip,ni*4,fixed?0:staticIndices*4);
    const n=fixed?0:1;ints[4+n]=nn;ints[72+n]=nt;
    // Never retain a view onto a growable Emscripten heap across callbacks.
    const words=new Uint32Array(heap.buffer,bp,10*nb),bounds=new Float32Array(heap.buffer,bp,10*nb);
    const rows=batches[n];rows.length=0;
    for (let i=0;i<nb;i++) {
      const k=i*10;
      rows.push({image:words[k],layer:words[k+1]&0x7fffffff,first:words[k+2]+(fixed?0:staticIndices),count:words[k+3],
        x:.5*(bounds[k+4]+bounds[k+7]),y:.5*(bounds[k+5]+bounds[k+8]),z:.5*(bounds[k+6]+bounds[k+9]),
        radius:.5*Math.hypot(bounds[k+4]-bounds[k+7],bounds[k+5]-bounds[k+8],bounds[k+6]-bounds[k+9])});
    }
    if (fixed) staticIndices=ni;
  }
  // Sample the original, clamped lightmap at the actual triangle centroid.
  // The repeated 64x64 secondary-ray tile would move thin lit edges. Keep
  // only this one RGB observation per triangle until the fit is complete.
  function observations(heap,address,count) {
    const words=new Uint32Array(heap.buffer,address,count*4);
    const pairs=new Float32Array(heap.buffer,address,count*4);
    for (let i=0;i<words.length;i+=4) {
      const image=words[i+2],map=image && images.get(1023+image)?.source;
      if (!map) {pairs.fill(0,i,i+4);continue;}
      const {w,h,src}=map;
      const u=Math.max(0,Math.min(w-1,pairs[i]*w-.5));
      const v=Math.max(0,Math.min(h-1,pairs[i+1]*h-.5));
      const x=Math.floor(u),y=Math.floor(v),fx=u-x,fy=v-y;
      const a=4*(x+y*w),b=x<w-1?a+4:a,row=y<h-1?4*w:0;
      for (let k=0;k<3;k++) {
        const top=(1-fx)*src[a+k]+fx*src[b+k];
        const bottom=(1-fx)*src[a+row+k]+fx*src[b+row+k];
        pairs[i+k]=((1-fy)*top+fy*bottom)/255;
      }
      pairs[i+3]=1;
    }
    fill(8,heap,address,count*16);
  }
  // resolve.wgsl: one Extent and Grid per map triangle. Batch has two
  // counters followed by 12-byte jobs. Each job traces 64 RGB samples.
  // Reset with the world, not when the adaptive path resolution changes.
  const extents=24,grids=25,batch=26,visibility=27,shadowTiles=8192;
  function world(heap,ep,samples,cp,nl,vp,nv,root,name,nc) {
    const n=Math.max(ints[72],1);
    buffers[extents]=storage(n*16);buffers[grids]=storage(n*24);
    buffers[batch]=storage(8+shadowTiles*12);buffers[visibility]=storage(shadowTiles*64*4);
    fill(23,heap,cp,nc*4);
    atlas=storage(meta.byteLength+1537*tile.length*3);
    for (const t of images.values()) if (t.tile) queue.writeBuffer(atlas,tileOffset(t.slot,0),t.tile);
    observations(heap,samples,ints[72]);
    const env=new Float32Array(heap.buffer,ep,12);
    film.set(env.subarray(0,3),48);film.set(env.subarray(3,6),52);film.set(env.subarray(6,9),56);
    film.set([1,1,1],76);film.set([.025,.025,.025],80);
    const region=/chess/i.test(name)?1:/hedge|garden|forest/i.test(name)?2:/hatter|tower|facade/i.test(name)?3:/keep|lair|fortress/i.test(name)?4:0;
    const y=([r,g,b])=>.2126*r+.7152*g+.0722*b;
    film[51]=y([[.32,.50,1.04],[.31,.54,1.13],[.29,.59,1.02],[.54,.41,1.02],[.52,.33,.92]][region]);
    film[55]=y(region===3?[.54,.35,1]:region===4?[.66,.29,1]:[.12,.78,1]);
    ints[6]=nl;ints[65]=Math.min(64,nv);ints[66]=root;
    film.set(new Float32Array(heap.buffer,vp,ints[65]*12),84+10*16);
    calibration={epoch};
    console.info('WebGPU scene:',ints[72],'world triangles,',nl,'lights,',nv,'fog volumes');
  }
  function panes(heap,ptr,count) {paneCount=count;if (count) fill(pane,heap,ptr,count*24);}
  function sources(heap,lp,nl,pp,np,tp,nt,ap,na,root,sp,ns,alias,nAlias,lastCount,eventCount) {
    ints[74]=lastCount;ints[75]=eventCount;
    fill(lights,heap,lp,(nl+lastCount+eventCount)*48);fill(program,heap,pp,np*272);fill(tree,heap,tp,nt*48);fill(areas,heap,ap,na*8);
    ints[7]=nl-ints[6];ints[64]=ns;ints[67]=root;
    film.set(new Float32Array(heap.buffer,sp,ns*16),84);
    aliases=new Uint32Array(heap.buffer,alias+4,nAlias).slice();meta.set(aliases,6148);
    layerWords=new Uint32Array(heap.buffer,pp,np*68).slice();
    for (let k=0;k<layerWords.length;k+=68) if (layerWords[k+5]&256) {
      const t=images.get(1023+layerWords[k]),detail=images.get(1023+layerWords[k+1]);
      const hint=detail?.name?.match(/\/detail_([a-z]+)\d+$/)?.[1];
      if (t && hint) t.hint=t.hint && hint!==t.hint?'-':hint;
    }
  }
  // Fit only global gain and residual floor to paired, visible, two-sided
  // samples. No lightmap lookup in the integrator or in the display pass.
  function calibrate() {
    const fit=calibration;calibration=null;
    const n=ints[72],size=n*32,output=device.createBuffer({size,usage:B.STORAGE|B.COPY_SRC});
    const read=device.createBuffer({size,usage:B.COPY_DST|B.MAP_READ});
    const encoder=device.createCommandEncoder(),pass=encoder.beginComputePass();
    pass.setPipeline(measure);pass.setBindGroup(0,bindings(measure,{...scene(0,1,3,4,5,8),9:{buffer:output}}));
    pass.dispatchWorkgroups(Math.ceil(n/64));pass.end();
    encoder.copyBufferToBuffer(output,0,read,0,size);queue.submit([encoder.finish()]);output.destroy();
    buffers[8].destroy();buffers[8]=null;
    read.mapAsync(GPUMapMode.READ).then(()=>{
      if (fit.epoch!==epoch) return;
      const p=new Float32Array(read.getMappedRange());
      for (let c=0;c<3;c++) {
        let gain=1,offset=film[56+c]**2;
        for (let iter=0;iter<4;iter++) {
          let xx=1,xy=1,x=0,y=offset*2,n=2;
          for (let i=0;i<p.length;i+=8) {
            if (!p[i+7]) continue;
            const a=p[i+c],b=p[i+4+c],w=Math.min(1,.12/(.000001+Math.abs(b-offset-gain*a)));
            xx+=a*a*w;xy+=a*b*w;x+=a*w;y+=b*w;n+=w;
          }
          gain=Math.min(3,Math.max(.05,(xy-x*y/n)/Math.max(.001,xx-x*x/n)));
          offset=Math.min(.7,Math.max(0,(y-x*gain)/n));
        }
        film[76+c]=gain;film[80+c]=offset;
      }
      previous=false;
    }).catch(e=>{
      if (fit.epoch===epoch) console.warn('Using default scene calibration:',e.message);
    }).finally(()=>read.destroy());
  }
  function drawBatches(pass,fixed) {
    const fallback=images.get(0);
    for (const b of batches[fixed?0:1]) {
      const z=film[19]*b.x+film[23]*b.y+film[27]*b.z+film[31];
      const x=film[16]*b.x+film[20]*b.y+film[24]*b.z+film[28];
      const y=film[17]*b.x+film[21]*b.y+film[25]*b.z+film[29];
      if (z<-b.radius || Math.max(Math.abs(x),Math.abs(y))>z+film[71]*b.radius) continue;
      const id=b.image>1536?aliases[b.image-1537]:b.image;
      const t=images.get(id+1023)||fallback;
      if (id && t!==fallback) {
        t.priority=(fixed?0:1)+Math.min(1,b.radius/Math.max(1,z));request(t);
      }
      const k=(b.layer-1)*68;
      const maps=[0,1,2,3].map(i=>b.layer && layerWords[k+i]?images.get(layerWords[k+i]+1023)||fallback:fallback);
      const key=[id,t.version,t.bits,...maps.map(m=>m.version)].join(':');
      let g=groups.get(key);
      if (!g) {
        const base=t.hi||t.texture||fallback.texture;
        const textures=[base,t.maps?.detail,t.maps?.relief,t.maps?.gain,...maps.map(m=>m.texture)];
        g={group:bindings(cameraPass,[...textures.map(m=>(m||fallback.texture).createView()),
          paintFilters[t.bits&3],paintFilters[0],edges[0]],1)};
        groups.set(key,g);
      }
      g.seen=tick;pass.setBindGroup(1,g.group);pass.drawIndexed(b.count,1,b.first);
    }
  }
  let g=[],history=[],displayHistory=[],scratchD,filtered,air,bright,filmView,spare,width,height,rw,rh;
  const targets=[],rays=[];
  let stamp=0,lastDone=0,level=16,activeLevel=0,settled=0;
  // Use the frame loop's existing fence. Subtract time queued behind the
  // previous frame; ignore warm-up, stale submissions, menus and Original.
  function timing() {
    if (!stamp) return;
    const start=stamp,map=epoch,scale=activeLevel;stamp=0;
    return observe=>{
      const end=performance.now(),ms=end-Math.max(lastDone,start);lastDone=end;
      if (map===epoch && level===scale && ++settled>5) level=observe(scale,ms)||scale;
    };
  }
  function image(list,format,x=width,y=height,usage=T.RENDER_ATTACHMENT) {
    const t=device.createTexture({size:[x,y],format,usage:T.TEXTURE_BINDING|usage});
    list.push(t);return t.createView();
  }
  function resize(w,h) {
    for (const t of targets) t.destroy();targets.length=0;spare?.destroy();previous=false;
    width=w;height=h;activeLevel=0;
    g=[image(targets,hdr),image(targets,guide),image(targets,hdr)];filmView=image(targets,hdr);
    displayHistory=[0,1].map(()=>image(targets,guide));
    bright=[2,4,8,16,32].map(s=>image(targets,hdr,Math.ceil(w/s),Math.ceil(h/s)));
    spare=device.createTexture({size:[w,h],format,usage:T.TEXTURE_BINDING|T.RENDER_ATTACHMENT|T.COPY_SRC});
  }
  // Same hysteresis as Metal. Change only ray density. Reproject from
  // the old dimensions once, then release them after the submission.
  function grid() {
    if (activeLevel===level) return null;
    const retired=rays.splice(0);activeLevel=level;settled=0;
    const scale=Math.min(1,level*Math.sqrt(225/(width*height)));
    rw=Math.ceil(width*scale);rh=Math.ceil(height*scale);
    const plane=f=>image(rays,f,rw,rh,T.STORAGE_BINDING);
    const pair=()=>[image(rays,hdr,rw,rh),image(rays,hdr,rw,rh)];
    const last=history[0];
    history=[0,1].map(()=>[hdr,hdr,guide,hdr].map(plane));
    scratchD=pair();filtered=pair();air=plane(hdr);
    return {last,retired};
  }
  function finish(color,depth,heap,vp,pp,ep,time,fog,portal,clouds,cloudHeight,reuse) {
    tick++;
    const change=grid(),last=change?.last || history[0];
    const view=new Float32Array(heap.buffer,vp,16),projection=new Float32Array(heap.buffer,pp,16);
    const dt=time-film[3];film[15]=film[3];film.set(new Float32Array(heap.buffer,ep,3));film[3]=time;
    const travel=Math.hypot(film[0]-film[12],film[1]-film[13],film[2]-film[14]);
    ints[8]=width;ints[9]=height;ints[10]=tick;ints[11]=+(reuse && previous && dt>=0 && dt<.15 && travel<96);
    film.set(new Float32Array(heap.buffer,fog,4),60);
    film.set([portal,clouds,cloudHeight,Math.hypot(1,Math.max(Math.abs(projection[0]),Math.abs(projection[5])))],68);
    for (let i=0;i<16;i++) {
      let sum=0;for (let k=0;k<4;k++) sum+=projection[k*4+(i&3)]*view[(i&12)+k];
      film[i+16]=sum;
    }
    processOne();queue.writeBuffer(camera,0,film);queue.writeBuffer(atlas,0,meta);
    if (calibration) calibrate();
    const encoder=device.createCommandEncoder();
    if (ints[73]) {
      const rank=encoder.beginComputePass();rank.setPipeline(rankLights);
      rank.setBindGroup(0,bindings(rankLights,{...scene(0,5,23),22:resource(tri)}));
      rank.dispatchWorkgroups(Math.ceil(ints[73]/64));rank.end();
    }
    const depthView=depth.createView();
    const pass=encoder.beginRenderPass({colorAttachments:g.map(attachment),depthStencilAttachment:{view:depthView,
      depthLoadOp:'clear',depthStoreOp:'store',depthClearValue:1,stencilLoadOp:'clear',stencilStoreOp:'store'}});
    pass.setPipeline(cameraPass);pass.setBindGroup(0,bindings(cameraPass,scene(0,1,2,3,10)));
    pass.setIndexBuffer(buffers[index],'uint32');drawBatches(pass,false);drawBatches(pass,true);pass.end();
    for (const [k,v] of groups) if (v.seen<tick-3) groups.delete(k);
    const [d,s,h,m]=history[1];
    dispatch(encoder,integrate,{...scene(0,1,2,3,4,5,6,7,10),11:g[0],12:g[1],13:last[0],14:last[1],
      15:last[2],16:last[3],17:d,18:s,19:h,20:m},rw,rh);
    dispatch(encoder,scatter,{...scene(0,1,3,4),11:g[0],21:air},rw,rh);
    // A missed receiver or full batch changes work, not the sampled shadow.
    encoder.clearBuffer(buffers[extents]);encoder.clearBuffer(buffers[batch],0,8);
    dispatch(encoder,mark,{...scene(0,1),11:g[0],12:g[1],22:resource(extents)},width/8,height/8);
    workgroups(encoder,schedule,{...scene(0,1,5),22:resource(extents),23:resource(grids),24:resource(batch)},Math.ceil(ints[72]/64));
    workgroups(encoder,shadows,{...scene(0,1,3,4,5),23:resource(grids),24:resource(batch),25:resource(visibility)},shadowTiles);
    const common={...scene(1),13:d,14:s,15:h};
    draw(encoder,prefilter,{...common,16:m},...scratchD);
    draw(encoder,repair,{...common,17:scratchD[0],18:scratchD[1]},...filtered);
    draw(encoder,resolve,{...scene(0,1,2,3,4,5,10),11:g[0],12:g[1],15:h,17:filtered[0],18:filtered[1],19:g[2],
      20:displayHistory[0],21:color.createView(),26:resource(grids),27:resource(visibility)},filmView,displayHistory[1]);
    if (paneCount || ints[64]) {
      const fx=encoder.beginRenderPass({colorAttachments:[{view:filmView,loadOp:'load',storeOp:'store'}],
        depthStencilAttachment:{view:depthView,depthReadOnly:true,stencilReadOnly:true}});
      if (paneCount) {
        fx.setPipeline(panesPass);fx.setBindGroup(0,bindings(panesPass,scene(0,3)));
        fx.setVertexBuffer(0,buffers[pane]);fx.draw(paneCount,4);
      }
      if (ints[64]) {fx.setPipeline(motes);fx.setBindGroup(0,bindings(motes,scene(0)));fx.draw(4,4*ints[64]);}
      fx.end();
    }
    draw(encoder,extract,{11:filmView},bright[0]);
    for (let i=1;i<bright.length;i++) draw(encoder,shrink,{11:bright[i-1],14:linear},bright[i]);
    draw(encoder,lens,{0:resource(0),11:filmView,12:air,13:g[0],14:linear,15:bright[0],16:bright[1],17:bright[2],
      18:bright[3],19:bright[4]},spare.createView());
    history.reverse();displayHistory.reverse();film.copyWithin(32,16,32);film.copyWithin(12,0,3);previous=true;
    refine(encoder);stamp=performance.now();queue.submit([encoder.finish()]);
    if (change) for (const texture of change.retired) texture.destroy();
    const result=spare;spare=color;return result;
  }
  return {mesh,world,material,panes,sources,resize,finish,upload,resetWorld,timing,reset:resetWorld,
    drop(t){evict(t);remove(t);},invalidate(){previous=false;}};
}
