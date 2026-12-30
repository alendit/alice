'use strict';
// Only look at known original game files. Never create a path from user
// input, mount executables, or import someone else's profile or config.
const packs=['pak0.pk3','pak1_large.pk3','pak2.pk3','pak3.pk3','pak4_english.pk3','pak5_mod.pk3'];
const required=[...packs,'bind_pc.scr','title_bg.tga','INT/main2.urc','INT/newgame2.urc'];
const gameFiles=[...required,'border1_left.tga','controls_pc.tga','highlight.tga','loadbg.tga',
  'notification_dialog.tga','quitbg.tga',...Array.from({length:9},(_,i)=>`Zone${i}.tga`),
  ...['audio_video.tga','controls2.urc','credits2.urc','legalplate.tga','loadsave2.urc','quit2.urc','title.urc'].map(n=>'INT/'+n)];
const missing='Choose the complete English installation of American McGee’s Alice, including its base folder with the six .pk3 files and the INT folder.';
function checkZip(file) {
  if (!/\.zip$/i.test(file.name) || !file.size || file.size>=2**31)
    throw Error('Choose an unencrypted ZIP under 2 GB or the unpacked game folder.');
  return file;
}
function groupFiles() {
  const groups=new Map(), names=new Map(gameFiles.map(n=>[n.toLowerCase(),n]));
  return {
    add(path,item) {
      const parts=path.replaceAll('\\','/').replace(/^(\.\/)+/,'').split('/');
      let leaf=parts.pop().toLowerCase();
      if (parts.at(-1)?.toLowerCase()==='int') {parts.pop();leaf='int/'+leaf;}
      const name=names.get(leaf);
      if (!name || parts.some(p=>!p || p==='.' || p==='..' || /[:\0\uFFFD]/.test(p))) return;
      const parent=parts.join('/');
      if (!groups.has(parent)) groups.set(parent,new Map());
      const entries=groups.get(parent);
      if (entries.has(name)) entries.duplicate=true;
      entries.set(name,item);
    },
    select() {
      const found=[...groups.values()].filter(g=>required.every(n=>g.has(n)));
      if (!found.length) throw Error(missing);
      if (found.length!==1 || found[0].duplicate) throw Error('More than one copy of the game found. Choose just one base folder.');
      let total=0;
      for (const [name,{size}] of found[0]) {
        total+=size;
        if (size<1 || size>(packs.includes(name)?384:16)*1024*1024 || total>768*1024*1024) throw Error(missing);
      }
      return found[0];
    }
  };
}
