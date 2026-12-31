// Run with Node, Playwright, desktop Chrome and the player's local files.
// A fresh context per source keeps test saves separate from personal ones.
const {chromium}=require('playwright');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const site=path.resolve(__dirname,'../../build/web/site');
const {files,checkSite}=require('./site-check.cjs');
// Serve the production bundle at a project path, as on GitHub Pages.
// Chrome's nested dedicated worker fetches bypass Playwright interception.
// Route normal page/game GETs below; expose only these worker files on the
// loopback interface, never the project directory or a player's game files.
const http=require('node:http');
async function workerServer(requests) {
  const allowed=new Set(['materials.js','profiles.js','intrinsic.js','intrinsic.wasm']);
  const server=http.createServer((req,res)=>{
    const name=req.url.split('?')[0].replace(/^\/alice\//,'');
    if (req.method!=='GET'||!allowed.has(name)||!files.has(name)) {res.writeHead(404);res.end();return;}
    requests.add(name);
    res.writeHead(200,{'Content-Type':name.endsWith('.js')?'application/javascript':'application/wasm'});
    res.end(fs.readFileSync(path.join(site,name)));
  });
  await new Promise((ok,no)=>server.once('error',no).listen(0,'127.0.0.1',ok));
  return server;
}

// Chromium exposes a real FileSystemHandle through drag and drop. Substitute
// only the first OS picker, never the permission, read, save, or restore APIs.
async function grant(page,file) {
  const directory=fs.statSync(file).isDirectory();
  await page.evaluate(()=>{
    addEventListener('dragover',e=>e.preventDefault());
    addEventListener('drop',e=>{e.preventDefault();window.given=e.dataTransfer.items[0].getAsFileSystemHandle();});
  });
  const session=await page.context().newCDPSession(page);
  const data={items:[],files:[file],dragOperationsMask:1};
  for (const type of ['dragEnter','dragOver','drop']) await session.send('Input.dispatchDragEvent',{type,x:30,y:30,data});
  await session.detach();
  await page.evaluate(async directory=>{
    const handle=await window.given;
    if (directory) window.showDirectoryPicker=async()=>handle;
    else window.showOpenFilePicker=async()=>[handle];
  },directory);
  await page.click(directory?'#open':'#archive');
}
async function profile() {
  const read=r=>new Promise((resolve,reject)=>{r.onsuccess=()=>resolve(r.result);r.onerror=()=>reject(r.error);});
  const db=await read(indexedDB.open('/profile'));
  try {return await read(db.transaction('FILE_DATA').objectStore('FILE_DATA').getAllKeys());}
  finally {db.close();}
}
async function play(browser,file) {
  const folder=fs.statSync(file).isDirectory();
  const viewport={width:1280,height:720};
  const page=await browser.newPage({viewport,screen:folder?{width:2560,height:1440}:viewport});
  const wait=t=>page.waitForTimeout(t), press=k=>page.keyboard.press(k);
  const mode=()=>page.locator('canvas').getAttribute('data-mode');
  const until=m=>page.waitForFunction(m=>document.querySelector('canvas').dataset.mode===m && !document.querySelector('#game').hidden,m,{timeout:60000});
  const click=async(x,y)=>{await page.mouse.click(x,y);await wait(1300);};
  const size=(width,height)=>page.waitForFunction(([w,h])=>{
    const canvas=document.querySelector('canvas');
    return +canvas.dataset.width===w && +canvas.dataset.height===h;
  },[width,height]);
  const captured=()=>page.evaluate(()=>document.pointerLockElement===document.querySelector('canvas'));
  async function ready() {
    await page.locator('#resume').waitFor({state:'visible'});
    assert.equal(await page.locator('#sourceName').textContent(),path.basename(file));
    assert(await page.locator('#picker').isHidden());
    assert(await page.locator('#graphics').isVisible());
    assert(await page.locator('#resolution').isVisible());
    assert(await page.locator('#game').isHidden());
    assert.equal(page.workers().length,0);
  }
  const errors=[],log=[],requests=new Set();
  const server=await workerServer(requests),base='http://127.0.0.1:'+server.address().port+'/alice/';
  page.on('pageerror',e=>errors.push(e.message));
  page.on('console',m=>{if(m.type()==='error')errors.push(m.text());else log.push(m.text());});
  await page.route('**/*',route=>{
    const u=new URL(route.request().url()), name=u.pathname.slice(new URL(base).pathname.length)||'index.html';
    if (route.request().method()!=='GET'||!u.href.startsWith(base)||!files.has(name)) {
      errors.push('Unexpected request: '+u.origin+u.pathname);return route.abort();
    }
    requests.add(name);
    return route.fulfill({path:path.join(site,name)});
  });
  try {
    await page.goto(base);
    await page.evaluate(()=>{
      window.voices=0;
      const start=AudioBufferSourceNode.prototype.start;
      AudioBufferSourceNode.prototype.start=function(...args){window.voices++;return start.apply(this,args);};
      window.pad={mapping:'standard',axes:[0,0,0,0],buttons:Array.from({length:16},()=>({pressed:false}))};
      navigator.getGamepads=()=>[window.pad];
    });
    const graphics=label=>page.waitForFunction(label=>document.querySelector('canvas').dataset.graphics===label,label);
    await grant(page,file);await ready();
    assert.equal(await page.inputValue('#resolution'),'auto');
    await page.selectOption('#graphics','enhanced');
    assert(!requests.has('game.js') && !requests.has('alice.wasm') && !requests.has('paks.wasm'));
    await page.click('#resume');await until('menu');await wait(500);
    await graphics('enhanced');
    if (folder) await size(1920,1080);else await size(1280,720);
    await page.click('#options');await page.click('#full');
    await page.waitForFunction(()=>!!document.fullscreenElement);
    await page.locator('#keys').waitFor({state:'hidden'});
    // Use standard gamepad A at the title, then ordinary, zero-delay clicks.
    await page.evaluate(()=>window.pad.buttons[0].pressed=true);await wait(180);
    await page.evaluate(()=>window.pad.buttons[0].pressed=false);await wait(950);
    // Use the original Settings → Video lists, not the browser dialog.
    // Changes are staged until Apply, then update both the engine and page.
    await click(407,273);await click(385,245);
    await click(443,209);await click(442,322);
    assert.equal(await page.inputValue('#graphics'),'enhanced');
    assert.equal(await page.inputValue('#resolution'),'auto');
    await click(302,626);await graphics('side-by-side');await size(960,540);
    assert.equal(await page.inputValue('#resolution'),'540');
    // Hit testing must still work at the new size. Cancel a second change.
    await click(385,245);await click(442,322);await click(520,625);
    assert.equal(await page.inputValue('#resolution'),'540');
    await click(513,309);
    assert(await page.locator('#game').isVisible());
    await click(302,626);await click(220,697);
    await page.click('#options');await page.selectOption('#gameResolution','720');await size(1280,720);
    await page.click('#back');
    await click(445,58);await click(650,270);
    // Space skips both the video and the scripted intro without sending a
    // physical Escape to the browser. Hold it across the transition to play.
    await until('movie');await press('Space');
    await until('cutscene');await wait(1200);
    assert(await captured(),'Lost mouse capture between video and cutscene');
    if (!folder) {
      // A standalone scripted scene may also start without a prior lock.
      await page.evaluate(()=>document.exitPointerLock());
      await page.waitForFunction(()=>!document.pointerLockElement);
    }
    await page.keyboard.down('Space');
    await until('play');await page.keyboard.down('Space');await page.keyboard.up('Space');
    assert(await page.evaluate(()=>!!document.fullscreenElement));
    assert(log.some(t=>t.includes('Server: gvillage')));
    assert(await captured(),'Space skip required an extra click to look around');
    await page.locator('#game.paired').waitFor();
    await press('F8');await graphics('original');await page.locator('#game:not(.paired)').waitFor();
    await press('F8');await graphics('enhanced');
    await press('Shift+F8');await graphics('side-by-side');await page.locator('#game.paired').waitFor();
    assert(await page.evaluate(()=>!!document.pointerLockElement));
    await page.mouse.move(670,358,{steps:5});await page.keyboard.down('w');await wait(500);await press('Space');
    await wait(650);await page.keyboard.up('w');await page.mouse.click(650,350,{delay:120});
    await page.mouse.wheel(0,100);await wait(600);
    assert(await page.evaluate(()=>window.voices>0),'No Web Audio sources played');
    await press('F4');await wait(1800);
    const saves=await page.evaluate(profile);
    for (const ext of ['sav','ssv','tga']) assert(saves.includes('/profile/save/quicksave.'+ext));
    assert(saves.some(p=>/\/gvillage\d+\.ssv$/.test(p)));
    await press('F1');await wait(3600);await until('play');
    assert(log.some(t=>t.includes('Loading game...quicksave')));
    await page.evaluate(()=>document.exitPointerLock());await until('menu');await wait(1000);
    // Change the drawing buffer through the pause menu without vid_restart.
    const loads=log.filter(t=>t.includes('CL_InitCGame:')).length;
    await click(407,273);await click(385,245);await click(442,322);await click(302,626);
    await size(1600,900);await click(220,697);await click(220,697);await until('play');
    assert.equal(log.filter(t=>t.includes('CL_InitCGame:')).length,loads);
    console.log(path.basename(file),'Auto, Settings, live resize, fullscreen skips with mouse lock, Village, graphics, audio and quicksave/load');
    // No picker override after reload. The original slot browser shows
    // autosaves and manual saves, not the separate F4 quicksave.
    await page.reload();await ready();await page.click('#resume');await until('menu');await wait(550);
    await graphics('side-by-side');await size(1600,900);
    assert.equal(await page.inputValue('#resolution'),'900');
    await page.click('#options');await page.selectOption('#gameGraphics','enhanced');await graphics('enhanced');
    await page.click('#back');
    assert.deepEqual(await page.evaluate(profile),saves);
    await press('Enter');await wait(950);await click(445,165);await click(275,164);await click(760,625);
    await until('play');assert(log.some(t=>t.includes('Loading game...gvillage')));
    assert(requests.has('fgame.wasm') && requests.has('cgame.wasm'));
    for (const f of ['scene.wgsl','paint.wgsl','primary.wgsl','lighting.wgsl','resolve.wgsl','lens.wgsl',
                     'materials.js','profiles.js','intrinsic.wasm','reconstruct.wgsl','sr.bin']) assert(requests.has(f),f);
    assert(!log.some(t=>t.startsWith('Material worker stopped')));
    assert.equal(requests.has('paks.wasm'),!folder);
    console.log('Reopened with the saved grant, loaded Village through Load/Save. Only site GETs.');
    // Unlike native DLLs the WASM modules stay resident. A single level or a
    // same-level quickload does not exercise the lifetime of those objects.
    if (folder) {
      for (const map of ['skool1','wchess1']) {
        await press('Backquote');await until('console');
        const ready=page.waitForEvent('console',{predicate:m=>m.text().includes('CL_InitCGame:') || m.type()==='error'});
        await page.keyboard.type('map '+map);await press('Enter');
        assert.notEqual((await ready).type(),'error');
        assert(log.some(t=>t.includes('Server: '+map)));
        await wait(600);if(await mode()==='console') await press('Backquote');
        await wait(750);
        if (await mode()==='cutscene') await press('Space');
        await until('play');await wait(800);
        assert(await page.locator('#game').isVisible());
      }
      console.log('Changed levels twice in the same worker.');
      // A regular engine quit must not act like the Change files command.
      await press('Backquote');await until('console');
      await page.keyboard.type('quit');await press('Enter');
      await page.locator('#resume').waitFor({state:'visible'});
      await page.reload();await ready();await page.click('#resume');await until('menu');
      assert((await page.evaluate(profile)).includes('/profile/save/quicksave.sav'));
      await page.click('#options');await page.click('#switch');
      await page.locator('#picker').waitFor({state:'visible'});
      assert(await page.locator('#resume').isHidden());
      console.log('Quit kept the folder through reload; Change files returned to the picker.');
    }
    assert.deepEqual(errors,[]);
  } catch(e) {
    console.error(await mode(),await page.locator('#status').textContent(),errors,log.slice(-4));throw e;
  } finally {await page.context().close();server.close();}
}
(async()=>{
  checkSite(site);
  const browser=await chromium.launch({channel:'chrome',headless:true,chromiumSandbox:true});
  try {
    const sources=process.argv.slice(2);
    if (!sources.length) sources.push('build/game/base');
    for (const source of sources) await play(browser,path.resolve(source));
  } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
