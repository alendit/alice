#!/usr/bin/env python3
"""Verify live geometry counters and assemble private same-tick comparisons after check-geometry.sh."""
from pathlib import Path
import re
from PIL import Image, ImageDraw, ImageFont
from alice_data import Assets, ROOT

BUILD = ROOT/'build'
OUT = BUILD/'geometry'
TIERS = ('original', 'enhanced', 'ultra', 'cinematic')


def require(condition, what):
    if not condition:
        raise ValueError(what)


def last(pattern, text):
    matches = re.findall(pattern, text)
    require(matches, 'Missing measurement for '+pattern)
    return matches[-1]


def log(folder, name='wchess2'):
    return (folder/(name+'.log')).read_text(errors='replace')


def run(tier, suffix='', audit=''):
    return BUILD/f'smoke-app-10-{audit}ultra-geo-{tier}{suffix}'


def preview(tier, model):
    if model=='torch':
        return run(tier, '-torch-proof', 'material-audit-')
    return run(tier, '-native' if model=='alice' else '', f'material-audit-preview-{model}-')


def stats(text, group):
    row = last(r'Geometry '+group+r': (\d+) triangles, PN (\d+) -> (\d+) \(max ([.\d]+)\), '
               r'relief (\d+) -> (\d+) \(max ([.\d]+)\), limited (\d+), matched (\d+), BLAS ([.\d]+) MiB', text)
    return dict(zip(('tri','pn','curved','offset','planes','relief','height','limited','matched','blas'),
                    (float(v) if '.' in v else int(v) for v in row)))


def model_stats(tier, model, shader):
    src, dst, seams = map(int, last(r'GEO_MODEL '+re.escape(shader)+r' (\d+) -> (\d+), seams (\d+)',log(preview(tier, model))))
    require(dst>src, f'{tier}: {shader} has not been refined')
    if shader in ('models/obj/lamp_wall02/skin01', 'models/alice/body'):
        require(seams>0, f'{tier}: {shader} has lost smooth seam matching')
    return f'{tier} {shader}: {src} -> {dst}, {seams} shared UV seams'


def comparison():
    # No per-panel exposure compensation or resampling between tiers.
    out = Image.new('RGB', (4*284, 765), '#141519')
    draw = ImageDraw.Draw(out)
    try:
        font=ImageFont.truetype('/System/Library/Fonts/Supplemental/Arial Bold.ttf', 20)
    except OSError:
        font=ImageFont.load_default()
    for i, tier in enumerate(TIERS):
        x=i*284+6
        draw.text((x+4,10),tier.title(),font=font,fill='#faf4ec')
        for model, rect, scale, y in (('lamp_wall02',(252,300,388,445),2,44), ('alice',(508,20,780,432),1,342)):
            with Image.open(preview(tier, model)/'wchess2.ppm') as frame:
                region=frame.crop(rect)
                if scale>1:
                    region=region.resize((region.width*scale,region.height*scale),Image.Resampling.NEAREST)
                out.paste(region,(x,y))
    out.save(OUT/'comparison.png')


def main():
    lines=['Release / Ultra paint / Balanced fixed 960x540 -> 1280x720. Final 60-frame window, including waits.',
           'map tier static posed static-MiB posed-MiB frame-p50-ms frame-p95-ms gpu-interval-p50-ms']
    for name in ('wchess2','gvillage'):
        counts=[]
        for tier in TIERS:
            text=log(run(tier,'-profile'),name)
            require('Metal path: 960x540 -> 1280x720,' in text, 'lighting grid changed')
            world, posed=stats(text, 'static'), stats(text, 'frame')
            require(posed['matched']>0, 'No matched prior pose: '+tier)
            if tier!='original':
                require(posed['offset']>0 and posed['curved']>posed['pn']>0, 'No curvature: '+tier)
            if tier=='cinematic':
                require(world['height']>0 and world['relief']>world['planes']>0, 'Missing relief: '+name)
            counts.append(world['tri'])
            frame,tail=last(r'Alice frame: ([.\d]+) ms p50 ([.\d]+) ms p95',text)
            interval=last(r'Metal interval: ([.\d]+) ms p50',text)
            lines.append(f"{name} {tier} {world['tri']} {posed['tri']} {world['blas']} {posed['blas']} {frame} {tail} {interval}")
        require(all(a<b for a,b in zip(counts,counts[1:])), 'No static progression: '+name)
    for tier in TIERS[1:]:
        lines.append(model_stats(tier, 'lamp_wall02', 'models/obj/lamp_wall02/skin01'))
        lines.append(model_stats(tier, 'torch', 'torchgnome_ball'))
        lines.append(model_stats(tier, 'alice', 'models/alice/body'))
    lines.append(model_stats('ultra', 'lamp_face02', 'models/lamp_face02/skin01'))
    for tier in TIERS:
        scene=stats(log(preview(tier,'alice')),'frame')
        lines.append(f"{tier} posed preview: {scene['tri']} triangles, {scene['matched']} matched prior poses")
    require(not stats(log(BUILD/'smoke-app-10-geo-cinematic-proof'),'static')['relief'], 'displaced stock paint')
    maps=Assets().maps()
    worlds,models=[],[]
    require(len(maps)==36, 'Expected the original 36 maps')
    for name in maps:
        text=log(run('cinematic'),name)
        try:
            worlds.append(stats(text,'static'))
            models.append(stats(text,'frame'))
        except ValueError as exc:
            raise ValueError(f'Incomplete Cinematic log for {name}: {exc}') from exc
        if worlds[-1]['limited'] or models[-1]['limited']:
            lines.append(f"{name} limited draws: {worlds[-1]['limited']} static / {models[-1]['limited']} posed")
    lines.append(f"{len(worlds)} maps: {sum(w['height']>0 for w in worlds)} with relief; "
                 f"peak {max(w['tri'] for w in worlds)} static, {max(m['tri'] for m in models)} posed; "
                 f"PN budget limited on {sum(bool(w['limited'] or m['limited']) for w,m in zip(worlds,models))} maps")
    OUT.mkdir(exist_ok=True)
    comparison()
    print('\n'.join(lines))
    (OUT/'report.txt').write_text('\n'.join(lines)+'\n')


if __name__ == '__main__':
    main()
