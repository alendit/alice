#!/usr/bin/env python3
"""Build a private, optional relit overlay. Never modify originals or the Remacri cache."""
import argparse
import collections
import json
from pathlib import Path
import re
import shutil
import struct
import tempfile

import numpy as np
from PIL import Image, ImageFilter
from alice_data import Assets, GAME, Map


OUTPUT=GAME/'relit'


def atomic(path, data):
    path.parent.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        temp=Path(tmp)/'image'
        temp.write_bytes(data)
        temp.replace(path)


def material(raw, name, strength):
    w,h,alpha=struct.unpack_from('<3i',raw)
    if not (0<w<=4096 and 0<h<=4096 and alpha in (0,1) and len(raw)==12+4*w*h):
        raise ValueError(f'Unsupported FTX: {name}')
    # Work in perceptual space, preserving source alpha exactly. Only suppress a
    # bounded amount of low-frequency luminance; do not hallucinate new color.
    src=Image.frombytes('RGBA',(w,h),raw[12:]); tile=name.startswith('textures/')
    def lum(img):
        return np.asarray(img.convert('L'),dtype=np.float32)/255
    a=np.asarray(src).copy()
    if strength and not any(k in name for k in ('sky','glow','flame','lava','light','lamp','glass')):
        # Estimate illumination at low resolution, with a wrap/edge halo.
        small=src.copy(); small.thumbnail((192,192),Image.Resampling.BOX)
        light=small.convert('L'); pad=32
        padded=np.pad(np.asarray(light),pad,mode='wrap' if tile else 'edge')
        blurred=Image.fromarray(padded).filter(ImageFilter.GaussianBlur(max(2,min(light.size)/10)))
        low=blurred.crop((pad,pad,pad+light.width,pad+light.height))
        ratio=np.clip((np.mean(low)+16)/(np.asarray(low,dtype=np.float32)+16),.65,1.55)
        gain=Image.fromarray((ratio**strength).astype('float32')).resize((w,h),Image.Resampling.BILINEAR)
        a[:,:,:3]=np.clip(a[:,:,:3]*np.asarray(gain)[:,:,None]+.5,0,255)
    # Derive a tangent normal and spatially varying roughness from local
    # contrast. A fourth channel carries a soft metallic prior, not opacity.
    detail=src.copy(); detail.thumbnail((512,512),Image.Resampling.LANCZOS)
    y=lum(detail); b=np.pad(y,1,mode='wrap' if tile else 'edge')
    dx=(b[1:-1,2:]-b[1:-1,:-2])*.48
    dy=(b[2:,1:-1]-b[:-2,1:-1])*.48
    metal=any(k in name for k in ('/metal','bronze','brass','iron_','chrome','steel','copper'))
    rough=.36 if metal else .6 if 'wood' in name else .78
    variance=np.abs(y-lum(detail.filter(ImageFilter.GaussianBlur(2))))
    params=np.stack((.5-.5*dx,.5-.5*dy,rough+.55*variance-.16*(y-y.mean()),
                     np.full_like(y,.86 if metal else 0)),axis=-1)
    aux=np.uint8(np.clip(params*255+.5,0,255))
    return raw[:12]+a.tobytes(),struct.pack('<3i',*detail.size,1)+aux.tobytes()


def main():
    assets=Assets()
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--map',choices=assets.maps(),help='restrict to directly referenced BSP textures')
    p.add_argument('--models',action='store_true',help='also process model FTXs')
    p.add_argument('--remacri',action='store_true',help='prefer locally installed overrides when present')
    p.add_argument('--depaint',type=float,default=.35,help='amount of broad shading to neutralize (0..1)')
    p.add_argument('--limit',type=int)
    p.add_argument('--estimate',action='store_true')
    args=p.parse_args()
    if not 0<=args.depaint<=1 or (args.limit is not None and args.limit<1): p.error('invalid amount or limit')
    counts=collections.Counter()
    for level in [args.map] if args.map else assets.maps(): counts.update(Map(assets,level).textures())
    names=[n for n in assets.entries if (counts[n] or (args.models and n.startswith('models/')))
           and re.fullmatch(r'(?:textures|models)/(?:[a-z0-9_+ -]+/)*[a-z0-9_+ -][a-z0-9_+ .-]*\.ftx',n)]
    names.sort(key=lambda n:(-counts[n],n))
    total=0; report={}
    for n in names[:args.limit]:
        override=GAME/'remacri'/n
        use=args.remacri and override.is_file()
        raw=override.read_bytes() if use else assets.read(n)
        total+=len(raw)+min(len(raw),512*512*4+12)
        if not args.estimate:
            if shutil.disk_usage(GAME).free<2_000_000_000+len(raw)*2: raise SystemExit('Keeping 2 GB disk reserve')
            albedo,detail=material(raw,n,args.depaint)
            atomic(OUTPUT/n,albedo); atomic(OUTPUT/'pt'/n,detail)
        report[n]='remacri' if use else 'base'
    if not args.estimate:
        atomic(OUTPUT/'material-report.json',json.dumps(dict(depaint=args.depaint,source=report),indent=2).encode())
    print('Planned' if args.estimate else 'Generated',len(report),'material pairs, at most',total,'bytes,',
          sum(v=='remacri' for v in report.values()),'Remacri inputs')
    assets.close()


if __name__=='__main__':
    main()
