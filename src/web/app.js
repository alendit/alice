'use strict';
// The picker does not depend on WebGPU, a module import or storage access.
const revision=new URL(document.currentScript.src).search;
const find=q=>document.querySelector(q);
const folder=find('#open'),archive=find('#archive'),resume=find('#resume');
const folderFiles=find('#folderFiles'),archiveFile=find('#archiveFile');
const caption=find('#status'),cancel=find('#cancel'),screenArea=find('#game');
const keys=find('#keys'),options=find('#options'),skip=find('#skip'),hint=find('#hint'),warning=find('#warning');
const sound=soundOutput();
let canvas=find('canvas'), worker,selection=0,running=false,mode='',state=0,locked=false,focused=true;
let remembered,storageWarning='';
const graphics=find('#graphics'),gameGraphics=find('#gameGraphics');
gameGraphics.replaceChildren(...Array.from(graphics.options,o=>o.cloneNode(true)));
// Index matches r_webUltra. Store the stable name, not a file handle or a
// second copy of the player's profile. Storage is optional for both pickers.
function showGraphics(index,remember=true) {
  const option=graphics.options[index];
  if (!option) return;
  graphics.selectedIndex=gameGraphics.selectedIndex=index;
  find('#graphicsInfo').textContent=option.dataset.info;
  if (remember) {
    try {localStorage.setItem('alice.graphics',option.value);} catch {}
  }
}
try {
  const savedMode=localStorage.getItem('alice.graphics');
  if (Array.from(graphics.options).some(o=>o.value===savedMode)) graphics.value=savedMode;
} catch {}
showGraphics(graphics.selectedIndex,false);
graphics.onchange=()=>showGraphics(graphics.selectedIndex);
function chooseGraphics(index) {
  worker?.postMessage({graphics:index});
  if (!keys.open) canvas.focus();
}
gameGraphics.onchange=()=>chooseGraphics(gameGraphics.selectedIndex);
// Keep the original key so previous directory grants still work. Save only
// a handle, never a File or game bytes; null explicitly forgets the choice.
async function saved(handle) {
  const db=await new Promise((ok,no)=>{
    const r=indexedDB.open('alice-web',1);
    r.onupgradeneeded=()=>r.result.createObjectStore('local');
    r.onblocked=()=>no(Error('Storage blocked'));
    r.onerror=()=>no(r.error); r.onsuccess=()=>ok(r.result);
  });
  try {
    return await new Promise((ok,no)=>{
      const tx=db.transaction('local',handle===undefined?'readonly':'readwrite');
      const store=tx.objectStore('local');
      const r=handle===undefined?store.get('base'):handle?store.put(handle,'base'):store.delete('base');
      tx.oncomplete=()=>ok(r.result); tx.onabort=()=>no(tx.error);
    });
  } finally {db.close();}
}
function offerSaved() {
  resume.hidden=find('#forget').hidden=!remembered;
  if (remembered) resume.textContent=`Play from ${remembered.name}`;
}
function showChoices(text='') {
  running=false;mode='';state=0;locked=false;dragging=false;
  down.clear();padKeys=[];axes=[];
  if (document.pointerLockElement) document.exitPointerLock();
  if (document.fullscreenElement) document.exitFullscreen().catch(()=>{});
  worker?.terminate();worker=null;
  keys.close();sound.reset();
  screenArea.hidden=true;screenArea.classList.remove('paired');warning.hidden=true;
  find('main').hidden=false;find('#choices').hidden=false;
  caption.className='';caption.textContent=text;cancel.hidden=true;
  offerSaved();
}
async function forgetFiles() {
  const id=++selection;
  remembered=null;storageWarning='';showChoices();folder.focus();
  try {await saved(null);} catch {
    if (selection===id) caption.textContent='Couldn’t remove the saved choice from browser storage.';
  }
}
find('#forget').onclick=forgetFiles;
function cancelLoad() {selection++;showChoices();}
cancel.onclick=cancelLoad;
function warn(text) {warning.textContent=text;warning.hidden=false;}
function canSkip() {return mode==='movie' || mode==='cutscene';}
function updateMode(next) {
  state=next;
  mode=state&2?'console':state&1?'menu':state&64?'movie':state&8?'cutscene':state&4?'play':'loading';
  canvas.dataset.mode=mode;
  if (mode!=='play' && document.pointerLockElement) document.exitPointerLock();
  const title=!!(state&32) && mode==='menu';
  options.hidden=mode!=='menu' || locked;
  skip.hidden=!canSkip();
  hint.hidden=locked || (!title && mode!=='play');
  hint.textContent=title?'Press Enter or click to start':'Click to look around · WASD move · Space jump · Esc menu';
}
function start(source,handle) {
  if (!handle) storageWarning='This browser only gave temporary access. Open this page directly in desktop Chrome to remember your files.';
  resume.hidden=true;find('#choices').hidden=true;
  caption.className='busy';cancel.hidden=false;
  caption.textContent=source instanceof Map?'Opening game files…':'Finding the game in the archive…';
  // Transferred canvases cannot be reused after a failed load or a quit.
  const next=canvas.cloneNode(false);canvas.replaceWith(next);canvas=next;
  let job;
  try {
    const surface=canvas.transferControlToOffscreen();
    job=worker=new Worker('game.js'+revision);
    job.postMessage({source,canvas:surface,graphics:graphics.selectedIndex},[surface]);
  } catch {return showChoices('Open the game in a current desktop Chrome browser on HTTPS or localhost.');}
  job.onerror=e=>{if(worker===job) showChoices(e.message||'The game stopped. Choose your files again.');};
  job.onmessage=({data})=>{
    if (worker!==job) return;
    if (data.progress) {caption.textContent=data.progress;return;}
    if (data.warning) return warn(data.warning);
    if (data.graphics!==undefined) {
      showGraphics(data.graphics);
      canvas.dataset.graphics=graphics.value;
    }
    if (data.paired!==undefined) screenArea.classList.toggle('paired',data.paired);
    if (data.error) return showChoices(data.error);
    if (data.quit) return data.forget?forgetFiles():cancelLoad();
    if (data.archiveReady && handle) remember(handle,selection);
    if (data.sound) return sound.message(data,job);
    if (data.size) {canvas.dataset.width=data.size[0];canvas.dataset.height=data.size[1];}
    if (data.state!==undefined) {
      if (!running) {
        running=true;
        if (storageWarning) warn(storageWarning);
        screenArea.hidden=false;find('main').hidden=true;cancel.hidden=true;
        canvas.focus();setFocus(!document.hidden);
        requestAnimationFrame(()=>pollPad(job));
      }
      updateMode(data.state);
    }
  };
}
// Check the selected directory itself and known installation layouts only.
async function findGame(dir,children=['base','bin','alice1']) {
  const entries=new Map();
  for await (const h of dir.values()) entries.set(h.name.toLowerCase(),h);
  if (entries.has('pak0.pk3')) {
    const group=groupFiles(),lang=new Map(),int=entries.get('int');
    if (int?.kind==='directory') for await (const h of int.values()) lang.set(h.name.toLowerCase(),h);
    for (const name of gameFiles) {
      const h=name.startsWith('INT/')?lang.get(name.slice(4).toLowerCase()):entries.get(name.toLowerCase());
      if (h?.kind==='file') group.add(name,await h.getFile());
    }
    return group.select();
  }
  for (const name of children) {
    const child=entries.get(name);
    if (child?.kind!=='directory') continue;
    const found=await findGame(child,name==='alice1'?['bin','base']:name==='bin'?['base']:[]);
    if (found) return found;
  }
}
// A fresh choice takes precedence over any pending restore, permission check,
// or slow directory scan. Never disable both ways to choose a different source.
function choose() {
  caption.className='';caption.textContent='';cancel.hidden=true;offerSaved();
  return ++selection;
}
// Persist the exact handle selected in the picker. A derived 'base' directory
// may not carry the same grant on a later visit. Keep the existing IDB key.
async function remember(handle,id) {
  if (id!==selection || remembered===handle) return;
  remembered=handle;storageWarning='';
  try {await saved(handle);} catch {
    if (remembered!==handle) return;
    storageWarning='This browser couldn’t remember your game files. Allow site storage to keep this choice.';
    if (running) warn(storageWarning);
  }
}
async function openHandle(handle,id) {
  if (id!==selection) return;
  resume.hidden=find('#forget').hidden=true;cancel.hidden=false;
  caption.className='busy'; caption.textContent='Checking the game files…';
  try {
    if (handle.kind==='file') {
      const file=await handle.getFile();
      if (id===selection) start(file,handle);
      return;
    }
    const game=await findGame(handle);
    if (id!==selection) return;
    if (!game) return showChoices(missing);
    // Commit before starting the worker, including on an immediate reload.
    await remember(handle,id);
    if (id===selection) start(game,handle);
  } catch (e) {
    if (id===selection) showChoices(e.message===missing?missing:'The selected files are no longer available. Choose your game files again.');
  }
}
folder.onclick=async()=>{
  const id=choose();
  if (!window.showDirectoryPicker) return folderFiles.click();
  try {await openHandle(await window.showDirectoryPicker({mode:'read'}),id);}
  catch (e) {if (id===selection && e.name!=='AbortError') folderFiles.click();}
};
archive.onclick=async()=>{
  const id=choose();
  if (!window.showOpenFilePicker) return archiveFile.click();
  try {
    const [handle]=await window.showOpenFilePicker({multiple:false,types:[{
      description:'Game archive',accept:{'application/zip':['.zip'],'application/x-7z-compressed':['.7z']}
    }]});
    await openHandle(handle,id);
  } catch (e) {if (id===selection && e.name!=='AbortError') archiveFile.click();}
};
folderFiles.onchange=()=>{
  choose();
  const group=groupFiles();
  for (const file of folderFiles.files) group.add(file.webkitRelativePath,file);
  folderFiles.value='';
  try {start(group.select());} catch(e) {showChoices(e.message);}
};
archiveFile.onchange=()=>{
  const [file]=archiveFile.files;
  archiveFile.value='';
  if (file) {choose(); start(file);}
};

// Never request permission without a gesture. A lapsed grant must not block
// selecting a different file or folder, even if the user declines access.
async function restore(id) {
  let handle;
  try {handle=await saved();} catch {
    if (id===selection) caption.textContent='Browser storage is unavailable. You can still choose your game files below.';
    return;
  }
  if (!handle || id!==selection) return;
  remembered=handle;
  let permission;
  try {permission=await handle.queryPermission({mode:'read'});} catch {}
  if (id!==selection) return;
  if (permission==='granted') return openHandle(handle,id);
  offerSaved();
  caption.textContent='Your game location is saved. Click Play to allow access. If offered, choose “Allow on every visit” to skip this step next time.';
}
resume.onclick=async()=>{
  const handle=remembered,id=choose();
  if (!handle) return;
  // Call synchronously inside the click: Chrome requires user activation.
  try {
    if (await handle.requestPermission({mode:'read'})==='granted') return openHandle(handle,id);
  } catch {}
  if (id===selection) showChoices('Access wasn’t granted. Allow file access in your browser’s site settings, or choose other files.');
};
// SE_KEY / SE_CHAR / SE_MOUSE / SE_JOYSTICK_AXIS are engine events, not
// simulated movement. Key numbers follow qcommon/keycodes.h (ASCII first).
const special={Tab:9,Enter:13,NumpadEnter:13,Escape:27,Space:32,Backspace:127,Pause:131,
  ArrowUp:132,ArrowDown:133,ArrowLeft:134,ArrowRight:135,AltLeft:136,AltRight:136,
  ControlLeft:137,ControlRight:137,ShiftLeft:138,ShiftRight:138,Insert:139,Delete:140,
  PageDown:141,PageUp:142,Home:143,End:144,Backquote:96};
function keyNumber(e) {
  if (special[e.code]) return special[e.code];
  if (/^F([1-9]|1[0-5])$/.test(e.code)) return 144+Number(e.code.slice(1));
  if (/^Key[A-Z]$|^Digit[0-9]$/.test(e.code)) return e.code.at(-1).toLowerCase().charCodeAt(0);
  return e.key.length===1 && e.key.charCodeAt(0)<127?e.key.toLowerCase().charCodeAt(0):0;
}
function input(type,a=0,b=0) {if (running) worker.postMessage({input:[type,a,b]});}
function tap(k) {input(1,k,1);input(1,k,0);}
function setFocus(on) {
  focused=on && !keys.open;
  sound.focus(focused);
  if (running) worker.postMessage({active:focused});
  if (!focused) {dragging=false;down.clear();padKeys=[];axes=[];}
}
addEventListener('blur',()=>setFocus(false));
addEventListener('focus',()=>setFocus(true));
document.addEventListener('visibilitychange',()=>setFocus(!document.hidden));
async function fullscreen() {
  keys.close();canvas.focus();setFocus(true);sound.unlock();
  try {
    if (document.fullscreenElement) await document.exitFullscreen();
    else await screenArea.requestFullscreen({navigationUI:'hide'});
  } catch {warn('Fullscreen isn’t available here. Open the game in its own tab.');}
}
document.onfullscreenchange=()=>{find('#full').textContent=document.fullscreenElement?'Exit fullscreen':'Fullscreen';};
find('#full').onclick=fullscreen;
find('#mute').onclick=e=>{e.currentTarget.textContent=sound.mute()?'Unmute':'Mute';};
find('#switch').onclick=()=>{
  if (state&4 && !confirm('Leave this game and choose different files? Unsaved progress will be lost.')) return;
  worker?.postMessage({quit:true,forget:true});
};
options.onclick=()=>{keys.showModal();setFocus(false);};
keys.onclose=()=>{if (running && !focused) {canvas.focus();setFocus(!document.hidden);}};
const down=new Map();
function keyboard(e) {
  const press=e.type==='keydown';
  if (!running) {if (press && e.key==='Escape' && !cancel.hidden) cancelLoad();return;}
  if (keys.open || e.metaKey || e.isComposing) return;
  if (e.code==='F8') {
    e.preventDefault();
    const current=graphics.selectedIndex;
    if (press && !e.repeat) chooseGraphics(e.shiftKey?(current===2?1:2):(current===0?1:0));
    return;
  }
  if (e.altKey && e.code==='Enter') {e.preventDefault();if(press && !e.repeat) fullscreen();return;}
  if (e.target instanceof HTMLButtonElement && ['Enter','Space'].includes(e.code)) return;
  // Consume the entire physical press, including repeats and keyup after a
  // transition. If Space was already held to jump, release its original bind.
  if (e.code==='Space' && (down.get(e.code)===0 || (!down.has(e.code) && canSkip()))) {
    e.preventDefault();
    if (!press) down.delete(e.code);
    else if (!e.repeat && focused) {
      down.set(e.code,0);
      sound.unlock();
      input(6,state&(8|64));
    }
    return;
  }
  const k=down.get(e.code)||keyNumber(e);
  if (!k || !focused) return;
  e.preventDefault();
  if (press) {
    if (!e.repeat) {sound.unlock();down.set(e.code,k);input(1,k,1);}
    else if (mode==='console' || mode==='menu') input(1,k,1);
    if (e.key.length===1 && k!==96 && e.key.charCodeAt(0)<256 && !e.ctrlKey && !e.altKey && (state&3)) input(2,e.key.charCodeAt(0));
  } else {
    down.delete(e.code);
    if (![...down.values()].includes(k)) input(1,k,0);
  }
}
addEventListener('keydown',keyboard);addEventListener('keyup',keyboard);
const buttons=[178,180,179,181,182];
let dragging=false;
function absolute(e) {
  const r=canvas.getBoundingClientRect();
  input(5,Math.round((e.clientX-r.left)*canvas.dataset.width/r.width),Math.round((e.clientY-r.top)*canvas.dataset.height/r.height));
}
screenArea.onmousedown=e=>{
  if (e.target!==canvas || !running || keys.open) return;
  e.preventDefault();canvas.focus();sound.unlock();
  if (mode==='play' && !locked) {
    // Never fire a weapon on the click that captures the mouse.
    dragging=true;
    try {canvas.requestPointerLock()?.catch(()=>{});} catch {document.onpointerlockerror();}
    return;
  }
  if (state&16) absolute(e);
  if (buttons[e.button]) input(1,buttons[e.button],1);
};
addEventListener('mouseup',e=>{
  if (!running || keys.open) return;
  if (dragging) {dragging=false;return;}
  if (buttons[e.button]) input(1,buttons[e.button],0);
});
screenArea.onmousemove=e=>{
  if (!running || keys.open || !focused) return;
  if (locked || dragging) input(3,e.movementX,e.movementY);
  else if (e.target===canvas && (state&16)) absolute(e);
};
screenArea.oncontextmenu=e=>e.preventDefault();
screenArea.addEventListener('wheel',e=>{
  if (keys.open || !running || e.target===gameGraphics) return;
  e.preventDefault();if(e.deltaY)tap(e.deltaY<0?184:183);
},{passive:false});
document.onpointerlockchange=()=>{
  const was=locked;locked=document.pointerLockElement===canvas;
  if (!running) return;
  if (was && !locked) {
    dragging=false;down.clear();input(0);
    if (mode==='play' && focused) tap(27);
  }
  updateMode(state);
};
document.onpointerlockerror=()=>{hint.hidden=false;hint.textContent='Mouse capture blocked. Click again to retry, or drag to look.';};
// W3C standard layout -> original JOY binds. Remember the binding selected
// on press: a menu appearing should not swallow a trigger or stick release.
let padKeys=[],axes=[];
const padPlay=[199,198,197,200,195,196,193,194,185,188,186,187,189,190,191,192];
const padMenu=[13,27,0,0,0,0,0,0,0,27,0,0,132,133,134,135];
function pollPad(job) {
  if (job!==worker || !running) return;
  if (focused && navigator.getGamepads) {
    let pad;
    try {pad=Array.from(navigator.getGamepads()).find(p=>p?.mapping==='standard');} catch {}
    if (pad || padKeys.length) {
      for (let i=0;i<16;i++) {
        const pressed=pad?.buttons[i]?.pressed;
        if (pressed && !padKeys[i]) {
          padKeys[i]=(state&3?padMenu:padPlay)[i];
          if (padKeys[i]) input(1,padKeys[i],1);
        } else if (!pressed && padKeys[i]) {input(1,padKeys[i],0);padKeys[i]=0;}
      }
      for (let i=0;i<4;i++) {
        const a=state&3?0:pad?.axes[i]||0;
        const v=Math.round(Math.sign(a)*Math.max(0,Math.abs(a)-.18)*32767/.82);
        if (axes[i]!==v) {input(4,i,v);axes[i]=v;}
      }
      if (!pad) {padKeys=[];axes=[];}
    }
  }
  requestAnimationFrame(()=>pollPad(job));
}
if (location.protocol!=='file:') {
  find('#startup').hidden=true;
  showChoices();
  restore(selection);
}
