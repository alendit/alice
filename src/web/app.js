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
let selected=null,storageWarning='';
// The launcher and the in-game shortcut share the same preference. The
// engine also reports changes from the original Settings menu and console.
function preference(id,shortcut,onChange) {
  const select=find('#'+id),key='alice.'+id;
  shortcut.replaceChildren(...Array.from(select.options,o=>o.cloneNode(true)));
  function show(index,remember=true) {
    const option=select.options[index];
    if (!option) return;
    select.selectedIndex=shortcut.selectedIndex=index;
    if (option.dataset.info) find('#'+id+'Info').textContent=option.dataset.info;
    if (remember) {
      try {localStorage.setItem(key,option.value);} catch {}
    }
  }
  try {
    const saved=localStorage.getItem(key);
    if (Array.from(select.options).some(o=>o.value===saved)) select.value=saved;
  } catch {}
  show(select.selectedIndex,false);
  select.onchange=()=>show(select.selectedIndex);
  shortcut.onchange=()=>onChange(shortcut.selectedIndex);
  return {select,show};
}
const {select:graphics,show:showGraphics}=preference('graphics',find('#gameGraphics'),chooseGraphics);
function chooseGraphics(index) {
  worker?.postMessage({graphics:index});
  if (!keys.open) canvas.focus();
}
// Mode -1 is Auto. Modes 0..3 follow g_ValidResolutions in platform.c.
const gameResolution=find('#gameResolution');
const {select:resolution,show:showResolution}=preference('resolution',gameResolution,
  index=>worker?.postMessage({resolution:index-1}));
let displayMode;
function measureDisplay() {
  // Use physical display pixels, not the current tab size. Going fullscreen
  // shouldn't need a different set of render targets on the same display.
  const height=Math.round(Math.min(screen.height,screen.width*9/16)*devicePixelRatio);
  const index=Math.max(1,Array.from(resolution.options).findLastIndex(o=>Number(o.value)<=height));
  if (displayMode===index-1) return;
  displayMode=index-1;
  resolution.options[0].textContent=gameResolution.options[0].textContent=`Auto · ${resolution.options[index].value}p`;
  worker?.postMessage({displayMode});
}
measureDisplay();
addEventListener('resize',measureDisplay);
screen.addEventListener('change',measureDisplay);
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
function showLocation() {
  find('#picker').hidden=find('.intro').hidden=!!selected;
  find('#selected').hidden=!selected;
  find('#sourceName').textContent=selected?.name||'';
  if (selected) find('#sourceKind').textContent=selected.kind==='directory'?'Game folder':'ZIP file';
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
  showLocation();
}
async function forgetFiles() {
  const id=++selection;
  // Don't offer a fresh picker until the old grant is actually gone. A
  // reload immediately after Change files must not bring it back.
  find('#choices').hidden=true;
  let message='';
  try {await saved(null);} catch {
    message='Couldn’t remove the saved choice from browser storage.';
  }
  if (id!==selection) return;
  selected=null;storageWarning='';showChoices(message);folder.focus();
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
  // Loading and playback belong to the game, not to the mouse-driven UI.
  // Releasing here would require another gesture when the scene ends.
  if ((mode==='menu' || mode==='console' || !focused) && document.pointerLockElement) document.exitPointerLock();
  const title=!!(state&32) && mode==='menu';
  options.hidden=mode!=='menu' || locked;
  skip.hidden=!canSkip();
  hint.hidden=locked || (!title && mode!=='play');
  hint.textContent=title?'Press Enter or click to start':'Click to look around · WASD move · Space jump · Esc menu';
}
function start(source) {
  caption.textContent=source instanceof Map?'Opening game files…':'Finding the game in the archive…';
  // Transferred canvases cannot be reused after a failed load or a quit.
  const next=canvas.cloneNode(false);canvas.replaceWith(next);canvas=next;
  let job;
  try {
    const surface=canvas.transferControlToOffscreen();
    job=worker=new Worker('game.js'+revision);
    job.postMessage({source,canvas:surface,graphics:graphics.selectedIndex,
      resolution:resolution.selectedIndex-1,displayMode},[surface]);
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
    if (data.resolution!==undefined) showResolution(data.resolution+1);
    if (data.paired!==undefined) screenArea.classList.toggle('paired',data.paired);
    if (data.error) return showChoices(data.error);
    if (data.quit) return data.forget?forgetFiles():cancelLoad();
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
// Selection never launches a worker. Persist the original handle (not a
// derived base directory); plain file inputs last only until the tab closes.
function choose() {
  caption.className='';caption.textContent='';cancel.hidden=true;
  return ++selection;
}
async function selectFiles(choice,id) {
  if (id!==selection) return;
  selected=choice;storageWarning='';
  if (choice.handle) {
    try {await saved(choice.handle);} catch {
      if (id!==selection) return;
      storageWarning='Allow site storage if you want this browser to remember your game files.';
    }
  } else {
    storageWarning='This browser only gave temporary access. You’ll need to choose your files again after reloading.';
  }
  if (id===selection) {showChoices(storageWarning);resume.focus();}
}
async function readGame(handle) {
  if (handle.kind==='file') return checkZip(await handle.getFile());
  const game=await findGame(handle);
  if (!game) throw Error(missing);
  return game;
}
async function selectHandle(handle,id) {
  if (id!==selection) return;
  caption.className='busy';caption.textContent='Checking the game files…';cancel.hidden=false;
  try {
    await readGame(handle);
    await selectFiles({name:handle.name,kind:handle.kind,handle},id);
  } catch (e) {if (id===selection) showChoices(e.message);}
}
folder.onclick=async()=>{
  const id=choose();
  if (!window.showDirectoryPicker) return folderFiles.click();
  try {await selectHandle(await window.showDirectoryPicker({mode:'read'}),id);}
  catch (e) {if (id===selection && e.name!=='AbortError') folderFiles.click();}
};
archive.onclick=async()=>{
  const id=choose();
  if (!window.showOpenFilePicker) return archiveFile.click();
  try {
    const [handle]=await window.showOpenFilePicker({multiple:false,excludeAcceptAllOption:true,
      types:[{description:'ZIP file',accept:{'application/zip':['.zip']}}]});
    await selectHandle(handle,id);
  } catch (e) {if (id===selection && e.name!=='AbortError') archiveFile.click();}
};
folderFiles.onchange=()=>{
  if (!folderFiles.files.length) return;
  const id=choose(),group=groupFiles(),name=folderFiles.files[0].webkitRelativePath.split('/')[0];
  for (const file of folderFiles.files) group.add(file.webkitRelativePath,file);
  folderFiles.value='';
  try {selectFiles({name,kind:'directory',source:group.select()},id);} catch(e) {showChoices(e.message);}
};
archiveFile.onchange=()=>{
  const [file]=archiveFile.files;
  archiveFile.value='';
  if (!file) return;
  const id=choose();
  try {selectFiles({name:file.name,kind:'file',source:checkZip(file)},id);} catch(e) {showChoices(e.message);}
};

// Restore only the location. Don't read the disk or prompt for permission
// until Play. A slow or blocked storage request must not lock out the picker.
async function restore(id) {
  const fallback=setTimeout(()=>{if (id===selection) showLocation();},400);
  try {
    const handle=await saved();
    if (!handle || id!==selection) return;
    if (handle.kind==='file' && !/\.zip$/i.test(handle.name)) {
      caption.textContent='Please unpack your previous archive and choose the game folder.';
      return;
    }
    selected={name:handle.name,kind:handle.kind,handle};
  } catch {
    if (id===selection) caption.textContent='Browser storage is unavailable. You can still choose your game files.';
  } finally {
    clearTimeout(fallback);
    if (id===selection) showLocation();
  }
}
resume.onclick=async()=>{
  if (!selected || worker) return;
  const {handle,source}=selected,id=choose();
  find('#choices').hidden=true;cancel.hidden=false;
  caption.className='busy';caption.textContent='Opening game files…';
  try {
    // Chrome requires a user gesture for expired grants. Refresh File objects
    // here so a folder can be reused even if its contents changed since quit.
    if (handle && await handle.requestPermission({mode:'read'})!=='granted')
      throw Error('Access wasn’t granted. Click Play to try again, or choose Change files.');
    if (id!==selection) return;
    const files=handle?await readGame(handle):source;
    if (id===selection) start(files);
  } catch (e) {
    if (id===selection) showChoices(e instanceof DOMException?'Can’t open these files. Choose Change files and select the game again.':e.message);
  }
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
  if (!focused) {
    if (document.pointerLockElement===canvas) document.exitPointerLock();
    dragging=false;down.clear();padKeys=[];axes=[];
  }
}
addEventListener('blur',()=>setFocus(false));
addEventListener('focus',()=>setFocus(true));
document.addEventListener('visibilitychange',()=>setFocus(!document.hidden));
function closeOptions() {
  keys.close();canvas.focus();setFocus(!document.hidden);
}
async function fullscreen() {
  closeOptions();sound.unlock();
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
// Chrome can dispatch another click before the dialog's queued close event.
// Resume the worker synchronously on Back; handle native Escape as well.
keys.onsubmit=e=>{e.preventDefault();closeOptions();};
keys.onclose=()=>{if (running && !focused) closeOptions();};
function captureMouse() {
  if (locked || document.pointerLockElement || !focused) return;
  try {canvas.requestPointerLock()?.catch(()=>{});} catch {document.onpointerlockerror();}
}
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
      // Space is a real user gesture. By the time the worker reports play,
      // the browser may no longer allow a pointer lock request.
      captureMouse();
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
    captureMouse();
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
  if (mode==='play' && (locked || dragging)) input(3,e.movementX,e.movementY);
  else if (e.target===canvas && (state&16)) absolute(e);
};
screenArea.oncontextmenu=e=>e.preventDefault();
screenArea.addEventListener('wheel',e=>{
  if (keys.open || !running) return;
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
document.onpointerlockerror=()=>{
  if (mode!=='play' || locked) return;
  hint.hidden=false;hint.textContent='Mouse capture blocked. Click again to retry, or drag to look.';
};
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
  find('#choices').hidden=false;
  restore(selection);
}
