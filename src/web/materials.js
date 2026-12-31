'use strict';
// Nested worker: a single bounded solve at a time, independent of input,
// simulation and the GPU queue. No filesystem, profile, or network assets.
const revision=self.location.search;
importScripts('profiles.js'+revision,'intrinsic.js'+revision);
const builder=SurfaceBuilder({locateFile:n=>n+revision});
const protect=new RegExp(recipes.protect);
const motifs=recipes.motifs.map(([p,k])=>[new RegExp(p),k]);
const shapes=['','granite','brick','pale','cobble','plank','bark','iron','weave','earth','rock',
              'padding','tile','ice','char','bone','mechanism','hedge'];
const sheets=['','body3','blinkface','body','body2','r_arm','g_arm','ragehair'];
// Same precedence as tools/reflectance.py: a reviewed material or a specific
// paint motif beats a generic detail stage (e.g. "metal" on a chessboard).
function profile(name,hint) {
  const [root,family]=name.split('/'),stem=name.split('/').pop();
  if (root==='models') {
    const hero=family==='alice' && recipes.hero[name.slice(13)];
    if (hero) return hero;
    if (family.startsWith('banner')) return 'fabric';
    if (['barrel','table','chair02','wheelbarrow'].includes(family)) return 'wood';
    if (/^(giant$|mushroom|vine|kelp)/.test(family)) return 'organic';
    return 'art';
  }
  const reviewed=recipes.review[name.slice(9)];
  if (reviewed) return reviewed;
  if (protect.test(stem)) return 'art';
  for (const [pattern,kind] of motifs) if (pattern.test(stem)) return kind;
  if (family==='metal') return 'weathered';
  if (family==='wood') return 'wood';
  return recipes.hints[hint] || (Object.hasOwn(recipes.profiles,hint)?hint:'paint');
}
// The Metal material mip generator transfers the footprint's unresolved
// slope variance to GGX alpha squared. Heights and illumination correction
// are scalar fields and must not be interpreted as surface parameters.
function mipChain(width,height,channels,src,material=false) {
  const levels=[src];let w=width,h=height;
  const scale=(4*.38/255)**2;
  while (w>1 || h>1) {
    const x2=Math.max(1,w>>1),y2=Math.max(1,h>>1),next=new Uint8Array(x2*y2*channels);
    const right=w>1?channels:0,below=h>1?w*channels:0;
    for (let y=0,d=0;y<y2;y++) for (let x=0;x<x2;x++) {
      const p=channels*2*(y*w+x);let variance=0;
      for (let c=0;c<channels;c++) {
        const a=src[p+c],b=src[p+right+c],l=src[p+below+c],r=src[p+right+below+c];
        const sum=a+b+l+r;
        if (channels===4 && c<2) {
          if (material) variance+=.25*(a*a+b*b+l*l+r*r)-.0625*sum*sum;
          next[d++]=(sum+(sum<512?1:2))>>2;
        } else if (material && c===2) {
          const alpha2=(a**4+b**4+l**4+r**4)*(.25/255**4)+.5*scale*variance;
          next[d++]=Math.min(255,Math.round(255*Math.sqrt(Math.sqrt(alpha2))));
        } else next[d++]=(sum+2)>>2;
      }
    }
    levels.push(next);src=next;w=x2;h=y2;
  }
  return levels;
}
function chains(w,h,depth,factor,data) {
  const n=w*h;
  return {detail:mipChain(w,h,4,data.slice(0,4*n),true),gain:mipChain(w,h,1,data.slice(4*n,5*n)),
          relief:depth?mipChain(w*factor,h*factor,4,data.slice(5*n)):[]};
}
async function processImage({id,epoch,name,hint,w,h,src}) {
  const mod=await builder,kind=profile(name,hint),tile=name.startsWith('textures/');
  const sheet=name.startsWith('models/alice/')?Math.max(0,sheets.indexOf(name.slice(13))):0;
  const [shape='',depth=0,repeats=0]=recipes.relief[name]||[];
  const recipe=shapes.indexOf(shape),factor=recipe && Math.max(w,h)<=256?2:1;
  const n=w*h,bytes=5*n+(recipe?4*n*factor*factor:0);
  const p=mod._malloc(4*n+bytes),out=p+4*n;
  if (!p) throw Error('Not enough memory to build material');
  try {
    mod.HEAPU8.set(src,p);
    const type=kind==='weathered'?1:kind==='art'||kind==='skin'?2:0;
    const grid=name==='textures/chess/bw_brick4_1'?-1:repeats;
    if (recipe<0 || !mod._BuildMaterial(p,out,w,h,+tile,type,sheet,...recipes.profiles[kind],recipe,grid,depth,factor))
      throw Error('Unsupported surface dimensions');
    return {id,epoch,w,h,depth,factor,data:mod.HEAPU8.slice(out,out+bytes)};
  } finally {mod._free(p);}
}
self.onmessage=async({data})=>{
  try {
    const result=await processImage(data);
    const {w,h,depth,factor,data:bytes,...info}=result;
    const maps=chains(w,h,depth,factor,bytes);
    self.postMessage({...info,w,h,depth,factor,...maps},Object.values(maps).flat().map(x=>x.buffer));
  } catch (e) {self.postMessage({id:data.id,epoch:data.epoch,error:String(e)});}
};
