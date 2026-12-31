'use strict';
const revision=self.location.search;
importScripts(...['files.js','ultra.js','gpu.js','alice.js'].map(n=>n+revision));
let game,failed=false,active=true,started=false,previous=-1,shutdown=false;
const progress=text=>postMessage({progress:text});
function fail(error) {
  if (failed) return;
  failed=true;
  console.error(error?.stack||error);
  postMessage({error:error?.message||String(error)});
}
self.onunhandledrejection=e=>fail(e.reason);
// Read-ahead for musl's many tiny directory lookups. Each selected file is
// immutable. Multiple independent FILE* cursors can share the same block.
function localFile(fs,path,file,blockSize=65536) {
  const node=fs.create(path,0o444),reader=new FileReaderSync();
  node.usedBytes=file.size;
  let start=-1, block=new Uint8Array();
  node.stream_ops={...node.stream_ops,read(stream,out,offset,length,at) {
    const n=Math.min(length,Math.max(0,file.size-at));
    if (file.bytes instanceof Uint8Array) {out.set(file.bytes.subarray(at,at+n),offset);return n;}
    let done=0;
    while (done<n) {
      if (at<start || at>=start+block.length) {
        start=at;
        block=new Uint8Array(reader.readAsArrayBuffer(file.slice(at,at+Math.max(n-done,blockSize))));
        if (!block.length) throw Error('The game files changed. Choose your files again.');
      }
      const take=Math.min(n-done,start+block.length-at);
      out.set(block.subarray(at-start,at-start+take),offset+done); done+=take; at+=take;
    }
    return n;
  }};
}
async function unpack(file) {
  checkZip(file);
  importScripts('paks.js'+revision);
  const w=await AlicePaks({locateFile:n=>n+revision}), group=groupFiles();
  w.FS.mkdir('/input'); localFile(w.FS,'/input/archive',file,262144);
  w.addMember=(id,path,size)=>group.add(path,{id,size});
  function check(result) {
    if (result<0) throw Error('Couldn’t read this archive. Choose the unpacked folder or a complete, unencrypted ZIP.');
    return result;
  }
  check(w._listZip());
  const files=group.select(), chunk=256*1024, ptr=w._malloc(chunk);
  if (!ptr) throw Error('Not enough memory. Choose the unpacked folder.');
  // Stored entries remain File slices.
  // Compressed PK3s need random access for the entire campaign, so retain
  // their still-packed bytes in worker memory only, never in site storage.
  const total=[...files.values()].reduce((s,f)=>s+f.size,0);
  let read=0,last=-1;
  for (const [name,{id,size}] of files) {
    const offset=check(w._openZip(id));
    if (offset) {
      if (offset+size>file.size) throw Error(missing);
      files.set(name,file.slice(offset,offset+size)); read+=size;
    } else {
      const bytes=new Uint8Array(size);
      for (let pos=0;pos<size;pos+=chunk) {
        const n=Math.min(chunk,size-pos);
        check(w._readZip(ptr,n)); bytes.set(w.HEAPU8.subarray(ptr,ptr+n),pos); read+=n;
        const percent=Math.floor(100*read/total);
        if (percent!==last) {progress(`Opening game archive… ${percent}%`);last=percent;}
      }
      files.set(name,{bytes,size});
    }
  }
  return files;
}
function mount(fs,files) {
  for (const dir of ['/game','/game/base','/game/base/INT','/game/base/maps']) fs.mkdirTree(dir);
  for (const [name,file] of files) localFile(fs,'/game/base/'+name,file);
  // Case-insensitive lookups for the loose PC files, not for saves or packs.
  for (const path of ['/game/base','/game/base/INT']) {
    const dir=fs.lookupPath(path).node;
    const names=new Map(Object.keys(dir.contents).map(n=>[n.toLowerCase(),n]));
    dir.node_ops={...dir.node_ops,lookup(parent,name) {
      const real=names.get(name.toLowerCase());
      if (real && parent.contents[real]) return parent.contents[real];
      throw new fs.ErrnoError(44);
    }};
  }
}
let persistent=false;
async function profile() {
  const fs=game.FS;
  fs.mkdir('/profile');
  try {
    fs.mount(game.IDBFS,{autoPersist:true},'/profile');
    const sync=game.IDBFS.syncfs;
    game.IDBFS.syncfs=(mount,populate,done)=>sync(mount,populate,error=>{
      if (error && !populate) postMessage({warning:'Browser storage failed. Your latest changes may not be saved.'});
      done(error);
    });
    await new Promise((ok,no)=>{
      const t=setTimeout(()=>no(Error('Browser storage timed out.')),4000);
      fs.syncfs(true,e=>{clearTimeout(t);e?no(e):ok();});
    });
    persistent=true;
  } catch (e) {
    console.warn(e);
    try {fs.unmount('/profile');} catch {}
    postMessage({warning:'Browser storage unavailable. Saves and settings will last only until you leave.'});
  }
}
async function quit(forget=false) {
  if (shutdown) return;
  shutdown=true;
  await game.gpu.captured();
  if (persistent) await new Promise(ok=>game.FS.syncfs(false,e=>{if(e) console.warn(e);ok();}));
  postMessage({quit:true,forget});
}
let graphics=-1;
function syncGraphics(value=-1) {
  const selected=game._WebUltra(value);
  if (selected===graphics) return;
  graphics=selected;
  game.gpu.compare(graphics===2);
  postMessage({graphics});
}
let resolution,displayMode;
function syncResolution(value=-2) {
  // -2 reads the current choice, -1 selects Auto, 0..3 select a fixed size.
  const selected=game._WebResolution(value,displayMode);
  if (selected===resolution) return;
  resolution=selected;
  postMessage({resolution});
}
async function boot({source,canvas,graphics:initial,resolution:choice}) {
  const files=source instanceof Map?source:await unpack(source);
  progress('Starting Alice…');
  const gpu=await createGPU(canvas,revision,fail);
  game=await AliceGame({gpu,locateFile:name=>name+revision,onAbort:fail,
    print:msg=>console.debug(msg),printErr:msg=>console.warn(msg),
    mix:(values,pause)=>postMessage({sound:'mix',values:values.slice(),pause})});
  mount(game.FS,files);
  await profile();
  game._WebStart(choice,displayMode);syncGraphics(initial);syncResolution();started=true;
  if (!active) game._WebFocus(0);
  let pending=0;
  function frame() {
    if (failed || shutdown) return;
    try {
      if (active && pending<2) {
        const state=game._WebFrame();
        if (state<0) return quit();
        syncGraphics();syncResolution(); // Include Settings and console changes.
        if (state!==previous) {postMessage({state});previous=state;}
        const sample=gpu.timing();
        pending++;gpu.drain().then(()=>{pending--;sample?.(game._WebPace);}).catch(fail);
      }
      requestAnimationFrame(frame);
    } catch (e) {fail(e);}
  }
  requestAnimationFrame(frame);
}
self.onmessage=({data})=>{
  if (data.displayMode!==undefined) displayMode=data.displayMode;
  if (data.canvas) {boot(data).catch(fail);return;}
  if (data.active!==undefined) {active=data.active;if(started) game._WebFocus(+active);return;}
  if (!started || failed || shutdown) return;
  if (data.graphics!==undefined) syncGraphics(data.graphics);
  else if (data.resolution!==undefined || data.displayMode!==undefined) syncResolution(data.resolution);
  else if (data.quit) quit(!!data.forget);
  else if (data.ended) game._WebEnded(...data.ended);
  else if (data.input) game._WebInput(...data.input);
};
