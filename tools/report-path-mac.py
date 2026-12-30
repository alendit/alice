#!/usr/bin/env python3
"""Check paired-world proofs, ray counters and fixed-tick private captures; emit JSON, not images."""
import argparse
import json
from math import log10
from pathlib import Path
import re
from statistics import median, mean

import numpy as np
from PIL import Image
from alice_data import Assets, Map, ROOT

BUILD=ROOT/'build'
COMPARE='hatter1 wchess2 wforest potears1 fortress1 skool1'.split()
COUNTERS='primary secondary deeper refracted area temporal spatial spp'.split()
PATH=re.compile('Path audit: '+', '.join(k+r' (\d+)' for k in COUNTERS))
HISTORY=re.compile(r'Metal audit: frame (\d+), offscreen (\d+), holes (\d+), sheets (\d+), emitters (\d+), history (\d+)/(\d+), posed (\d+)')


def require(ok,message):
    if not ok: raise ValueError(message)


def folder(mode):
    return BUILD/('smoke-app-'+mode)


def text(mode,name):
    log=folder(mode)/(name+'.log')
    s=log.read_text(errors='replace')
    require('Metal: completed' in s and not any(k in s for k in ['ERROR:','RT unavailable:', 'lighting unavailable:', 'limit reached']),str(log))
    return s


def world(mode,name,frames):
    s=text(mode,name)
    proof=re.findall(r'Path bake check: (\d+)/(\d+) pixels changed before overlays',s)
    require('post-fit lightmaps stripped' in s and len(proof)==frames and all(a=='0' and int(b)==640*480 for a,b in proof),name+': paired world mismatch')
    paths=[list(map(int,p)) for p in PATH.findall(s)]
    history=[list(map(int,p)) for p in HISTORY.findall(s)]
    require(len(paths)==len(history)==frames,name+': incomplete capture sequence')
    require(all(p[0]==(640*480 if mode.startswith('10') else 0) for p in paths),name+': wrong primary mode')
    require(all(not h[5] and not p[5] for h,p in zip(history,paths) if h[0]==0),name+': reused history after cut')
    if frames>1:
        require(s.count('history reset on camera cut')>=2 and sum(h[0]==0 for h in history)>=2,name+': no cuts')
        require(any(h[5] for h in history[-4:]),name+': no reuse on hold')
    dynamic=re.findall(r'Path lighting: dynamic (\d+), posed shadows (\d+)',s)
    require(len(dynamic)==frames,name+': missing visibility measurements')
    values={k:sum(p[i] for p in paths) for i,k in enumerate(COUNTERS[:-1])}
    values.update(dynamic=sum(int(p[0]) for p in dynamic),posed_shadows=sum(int(p[1]) for p in dynamic),
                  posed=sum(p[-1] for p in history),holes=sum(p[2] for p in history),offscreen=sum(p[1] for p in history))
    source=re.search(r'Metal sources: (\d+) lights',s)
    require(source and 'Metal fit:' in s,name+': no reconstructed lighting')
    hold=history[-4:]
    return dict(counters=values,lights=int(source[1]),proofs=frames,
                reuse=sum(h[5] for h in hold)/max(1,sum(h[6] for h in hold)))


def image(mode,name):
    with Image.open(folder(mode)/(name+'.ppm')) as im:
        require(im.size==(640,480),name+': mismatched resolution')
        # Same central 75% x 80% region; omit side HUDs and title-safe borders.
        return np.asarray(im.crop((80,48,560,432)),dtype=np.float32)


def difference(a,b):
    d=np.abs(a-b); mse=float((d*d).mean())
    return dict(mae=float(d.mean()),p95=float(np.percentile(d,95)),psnr=10*log10(255**2/mse) if mse else None)


def comparison(name):
    reference='11-ref32-6b'
    samples=PATH.findall(text(reference,name))
    require(len(samples)==1 and int(samples[0][0])==32*640*480 and samples[0][-3:]==('0','0','32'),name+': not a fresh 32-spp reference')
    ref=image(reference,name); live=image('10',name)
    require(int(PATH.findall(text('10',name))[-1][2])>0,name+': no secondary bounce')
    require(not int(PATH.findall(text('10-no-gi',name))[-1][1]),name+': direct-only control traced bounces')
    return dict(live=difference(live,ref),raw=difference(image('10-raw',name),ref),
                indirect_change=difference(live,image('10-no-gi',name)))


def original(name):
    # These are independent launches of the same script. Include every map,
    # even if it starts in a cinematic; don't use the differences as a pixel gate.
    s=(folder('0')/(name+'.log')).read_text(errors='replace')
    require('native stage renderer' in s and 'Metal: completed' not in s and 'ERROR:' not in s,
            name+': invalid native-lighting control')
    raster=image('0',name); live=image('10-proof-motion',name)
    def luma(x): return float(x.mean(axis=(0,1)) @ [.2126,.7152,.0722])
    return dict(raster_luma=luma(raster),path_luma=luma(live),**difference(live,raster))


def stability(name):
    """Fixed 720p pan, cut, return and hold; no image files leave build/.

    Compare identical ticks against a native-rate grid, not against a
    downsampled thumbnail. Temporal deltas include animation/game effects.
    """
    def crop(mode,frame):
        suffix=f'-pan-{frame:02d}' if frame<39 else ''
        with Image.open(folder('10-'+mode+'-motion')/(name+suffix+'.ppm')) as im:
            require(im.size==(1280,720),name+': expected 720p test frame')
            return np.asarray(im,dtype=np.float32)
    def mae(a,b): return float(np.mean(np.abs(a-b)))
    # Fixed rectangles in the two scripted starts. The floor is to the right
    # of Alice. Only compare the actor on the returned view, not mid-turn.
    regions={'actor':np.s_[430:705,576:706],'floor':np.s_[456:653,718:874]}
    native=crop('x1',39)
    result={}
    for tag in ('x0.5','x0.5-metalfx','x0.5-spatial','x1'):
        frames=[crop(tag,n) for n in (19,36,37,38,39)]
        row={}
        for region,box in regions.items():
            a=[im[box] for im in frames]
            row[region]=dict(native_mae=mae(a[-1],native[box]),return_mae=mae(a[0],a[-1]),
                             held_mae=mean(mae(x,y) for x,y in zip(a[1:],a[2:])))
        result[tag]=row
    require(result['x0.5']['actor']['native_mae']<result['x0.5-spatial']['actor']['native_mae'],
            name+': the new resolve does not retain more actor detail than a stretched grid')
    return result


def controls(name):
    result={}
    for tag in ('no-history','no-restir','no-offscreen','x0.5','x0.5-spatial','x0.5-metalfx','x1'):
        mode='10-'+tag+'-motion'
        s=text(mode,name)
        rays=[list(map(int,p)) for p in PATH.findall(s)]
        states=[list(map(int,h)) for h in HISTORY.findall(s)]
        require(len(states)==len(rays)==10 and s.count('history reset on camera cut')>=2,name+' '+tag+': incomplete motion')
        require(all(not h[5] and not p[5] for h,p in zip(states,rays) if not h[0]),name+' '+tag+': stale history')
        if tag=='no-restir':
            require(not any(p[5] or p[6] for p in rays),name+': reservoirs still used')
        elif tag=='no-history':
            require(not any(p[5] for p in rays) and not any(h[5] for h in states),name+': temporal reuse still on')
        elif tag=='no-offscreen':
            require(not any(h[1] for h in states),name+': offscreen queue still in use')
        else:
            expected=1280*720 if tag=='x1' else 640*360
            require(' -> 1280x720' in s and all(p[0]==expected for p in rays),name+': wrong path grid')
            require(any(h[5] for h in states[-4:]),name+': scaled history did not recover')
            detail=re.findall(r'Path detail: (\d+) visibility rays, (\d+) uncovered hits',s)
            if tag=='x0.5':
                require('native detail' in s and len(detail)==10 and all(int(n)==1280*720 for n,_ in detail),
                        name+': missing full-resolution visibility rays')
                result['max_uncovered_fraction']=max(int(m)/int(n) for n,m in detail)
            else:
                require(not detail,name+': unexpected second visibility pass')
                if tag=='x0.5-metalfx':
                    result['external']='MetalFX temporal' if 'MetalFX temporal' in s else 'spatial fallback'
            continue
        result[tag]=difference(image(mode,name),image('10-proof-motion',name))
    result['stability']=stability(name)
    return result


def profile(mode,name):
    s=text(mode+'-profile',name)
    sizes=re.findall(r'Metal path: (\d+x\d+) -> 1920x1080, (.*)',s)
    require(sizes,name+': missing 1080p output')
    preset={'10-performance':'2 bounces, 1 spp','10-balanced':'3 bounces, 1 spp',
            '10-quality':'4 bounces, 1 spp'}[mode]
    require(all('camera ray visibility, '+preset+', ReSTIR 1, denoiser 1' in config for _,config in sizes),
            name+': wrong path-tracing preset')
    require(all('native detail' in config for _,config in sizes) and 'Path detail: 2073600 visibility rays' in s,
            name+': expected native visibility even on adaptive grids')
    if mode=='10-quality':
        require(all(int(size.split('x')[0])>=960 for size,_ in sizes),name+': quality lost the balanced ceiling')
    def windows(label):
        all_values=re.findall(label+r': ([.\d]+) ms p50 ([.\d]+) ms p95',s)
        require(len(all_values)>=18,name+': fewer than 18 timing windows')
        steady=all_values[2:]
        return dict(windows=len(all_values),p50=median(float(a) for a,b in steady),p95=median(float(b) for a,b in steady),
                    worst_p95=max(float(b) for a,b in steady))
    latency=windows('Metal GPU')
    interval=windows('Metal interval')
    require(latency['windows']==interval['windows'] and 0<interval['p50']<=latency['p50'] and
            0<interval['p95']<=latency['p95'],name+': invalid overlap accounting')
    return dict(gpu=latency,interval=interval,game=windows('Alice frame'),
                grids=[grid for grid,_ in sizes],last_resolution=sizes[-1][0],settings=sizes[-1][1])


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--maps-only',action='store_true'); args=p.parse_args()
    assets=Assets()
    try:
        names=assets.maps(); require(len(names)==36,'unexpected map set')
        expected={n:Map(assets,n).audit()['lights'] for n in names}
    finally:
        assets.close()
    path={n:world('10-proof-motion',n,10) for n in names}
    hybrid={n:world('9-proof',n,1) for n in names}
    for name in names:
        require(path[name]['lights']==hybrid[name]['lights']==expected[name],name+': source inventory mismatch')
    totals={k:sum(row['counters'][k] for row in path.values()) for k in path[names[0]]['counters']}
    require(all(totals.values()),'no campaign coverage for '+str([k for k,v in totals.items() if not v]))
    summary=dict(maps=len(names),lights=sum(row['lights'] for row in path.values()),ray_totals=totals,
                 proofs=sum(row['proofs'] for row in [*path.values(),*hybrid.values()]),
                 hold_reuse_median=median(row['reuse'] for row in path.values()),
                 coverage={k:sum(row['counters'][k]>0 for row in path.values()) for k in totals})
    report=dict(summary=summary,paths=path,hybrid=hybrid)
    if not args.maps_only:
        rows={n:comparison(n) for n in COMPARE}
        report['comparison']=rows
        summary['mean_mae']={k:mean(r[k]['mae'] for r in rows.values()) for k in ('live','raw','indirect_change')}
        require(summary['mean_mae']['live']<summary['mean_mae']['raw'],'filter not improving mean error')
        summary['reference_spp']=int(PATH.findall(text('11-8b-x0.5-freeze-4spp','hatter1'))[-1][-1])
        require(summary['reference_spp']>=64,'no stationary progression')
        for name in COMPARE:
            require('6 bounces' in text('11-ref32-6b',name),name+': wrong reference depth')
            require('denoiser 0' in text('10-raw',name),name+': raw control used filter')
        report['original']={n:original(n) for n in names}
        summary['original_medians']={k:median(r[k] for r in report['original'].values())
                                      for k in ('raster_luma','path_luma','mae')}
        report['controls']={n:controls(n) for n in ('wchess2','wforest')}
        report['profiles']={mode:{n:profile(mode,n) for n in ('wchess2','fortress1')}
            for mode in ('10-performance','10-balanced','10-quality')}
    out=BUILD/('path-maps.json' if args.maps_only else 'path-report.json')
    out.write_text(json.dumps(report,indent=2,allow_nan=False)+'\n')
    print(json.dumps(summary,indent=2)); print(out)


if __name__=='__main__':
    main()
