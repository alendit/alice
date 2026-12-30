#!/usr/bin/env python3
"""Summarize measured macOS renderer results without copying game assets."""
import argparse
import json
import re
from statistics import mean, median

from alice_data import Assets, GAME, Map, ROOT


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def read(path):
    require(path.is_file(), f'Missing {path}')
    return path.read_text(errors='replace')


def numbers(pattern, text, label):
    match = re.search(pattern, text)
    require(match, f'No {label} in log')
    return tuple(map(int, match.groups()))


def scene(assets, name, folder):
    saved, loaded = [read(folder/f'{name}-{phase}.log') for phase in ('save','load')]
    pattern = rf'Metal fit: {re.escape(name)} .*?({re.escape(name)}-[0-9a-f]{{16}}\.json)'
    files = [re.findall(pattern, text) for text in (saved,loaded)]
    require(files[0] and files[0]==files[1] and f'Metal fit: {name} cache hit' in loaded,
            f'{name}: saved and restored lighting cache keys differ')
    require('Metal: completed' in saved and 'Metal: completed' in loaded and 'G_ArchiveLevel:' in loaded,
            f'{name}: missing restored lighting or gameplay')
    audit = Map(assets,name).audit()
    lights, candidates, emitters = numbers(r'Metal sources: (\d+) lights, (\d+) static candidates, (\d+) radiating',saved,name)
    require(lights==audit['lights'] and emitters<=candidates<=audit['candidates'], f'{name}: BSP source count mismatch')
    material = numbers(r'Metal materials: (\d+) cutout, (\d+) water, (\d+) glass, (\d+) reflective, (\d+) emissive',saved,name)
    coverage = [(int(t),int(n),float(x),float(y)) for t,n,x,y in
                re.findall(r'Metal cutout: threshold (\d+), (\d+) mips, coverage MAE ([\d.]+) -> ([\d.]+)',saved)]
    require(all(y<=x for _,_,x,y in coverage),f'{name}: cutout coverage regression')
    counts = dict(lights=lights, bsp_candidates=audit['candidates'], world_candidates=candidates,
                  radiating_world_surfaces=emitters, cutout_triangles=material[0], water_triangles=material[1],
                  glass_triangles=material[2], reflective_triangles=material[3], emissive_triangles=material[4])
    return files[0][0],counts,coverage


def calibration(assets, folder, matched):
    base = GAME/'test-profile/lighting'
    rows, counts, coverage = {}, {}, []
    for name in assets.maps():
        if matched:
            filename, counts[name], samples = scene(assets,name,folder)
            coverage.extend(samples)
            files = [base/filename]
        else:
            files = sorted(base.glob(name+'-*.json'),key=lambda p:p.stat().st_mtime,reverse=True)
        for path in files:
            row = json.loads(read(path))
            if row.get('map')==name and row.get('solver')==4:
                rows[name] = dict(file=path.name, probe_count=len(row.pop('probes')), **row)
                break
        require(name in rows, f'Missing solver v4 for {name}')
    total = sum(row['held_out'] for row in rows.values())
    require(total,'No held-out light samples')
    def errors(key):
        return [sum(r['held_out']*r[key][i] for r in rows.values())/total for i in range(3)]
    result = dict(map_count=len(rows), held_out_triangles=total, weighted_linear_mae=errors('held_out_mae'),
                  global_linear_mae=errors('global_mae'),
                  worst_by_mean_mae=max(rows, key=lambda n: mean(rows[n]['held_out_mae'])),
                  selection='matched save/restore keys' if matched else 'newest local v4, including texture variants',maps=rows)
    if counts:
        result['totals'] = {key:sum(row[key] for row in counts.values()) for key in next(iter(counts.values()))}
        result['scenes'] = counts
        result['mip_coverage'] = {}
        for threshold in sorted({s[0] for s in coverage}):
            group = [s for s in coverage if s[0]==threshold]
            levels = sum(s[1] for s in group)
            result['mip_coverage'][threshold] = dict(uploads=len(group), levels=levels,
                original_mae=sum(n*x for _,n,x,_ in group)/levels, corrected_mae=sum(n*y for _,n,_,y in group)/levels)
    return result


def timings(folder):
    rows = {}
    for path in sorted(folder.glob('*.log')):
        text = read(path)
        def windows(label):
            return [dict(p50=float(p50),p95=float(p95)) for p50,p95 in
                    re.findall(rf'^{label}: ([\d.]+) ms p50 ([\d.]+) ms p95',text,re.M)]
        gpu, frame = windows('Metal GPU'),windows('Alice frame')
        if gpu and frame:
            def summary(data):
                # Logs have window quantiles, not raw samples. Never call this an overall percentile.
                steady = data[2:] or data
                return dict(windows=len(data), median_window_p50=median(w['p50'] for w in steady),
                            median_window_p95=median(w['p95'] for w in steady), worst_window_p95=max(w['p95'] for w in steady))
            rows[path.stem] = dict(gpu_ms=summary(gpu),game_frame_ms=summary(frame),
                                   rt_sizes=re.findall(r'Metal: completed (\d+x\d+)',text),gpu_windows=gpu,frame_windows=frame)
    return rows


def motion(folder, maps):
    rows = {}
    for name in maps:
        text = read(folder/(name+'.log'))
        audit = [tuple(map(int,row)) for row in re.findall(
            r'Metal audit: frame (\d+), offscreen (\d+), holes (\d+), sheets (\d+), emitters (\d+), '
            r'history (\d+)/(\d+), posed (\d+)',text)]
        require(len(audit)==10 and text.count('history reset on camera cut')>=2, f'{name}: incomplete motion sequence')
        require(all(a[0]==a[5]==0 for a in audit[3:5]),f'{name}: stale history on cut or return')
        require(all(a[5]<=a[6] and a[7]<=a[5] for a in audit),f'{name}: invalid reuse counts')
        hold = audit[-4:]
        reused = sum(a[5] for a in hold)
        tested = sum(a[6] for a in hold)
        require(reused>0, f'{name}: no temporal reuse after cuts')
        rows[name] = dict(offscreen_hits=sum(a[1] for a in audit),holes=sum(a[2] for a in audit),
                          transmissions=sum(a[3] for a in audit),emitter_hits=sum(a[4] for a in audit),
                          posed_reused=sum(a[7] for a in audit),hold_reuse_fraction=reused/tested)
    return dict(map_count=len(rows), measured_cuts=2*len(rows),
                median_hold_reuse_fraction=median(r['hold_reuse_fraction'] for r in rows.values()),
                maps_with={key:sum(bool(row[key]) for row in rows.values()) for key in next(iter(rows.values()))},maps=rows)


def compare(base, name, moving):
    from PIL import Image, ImageChops, ImageStat
    def image(mode, suffix=''):
        folder = base.parent/(base.name+mode+('-motion' if moving else ''))
        path = folder/(name+suffix+'.ppm')
        require(path.is_file(),f'No capture: {path}')
        with Image.open(path) as src:
            w,h = src.size
            return src.convert('RGB').crop((w//10,h//10,w*9//10,h*9//10))
    def difference(a,b):
        require(a.size==b.size, f'{name}: mismatched resolutions')
        diff = ImageChops.difference(a,b)
        return dict(rgb_mae_8bit=ImageStat.Stat(diff).mean,
                    changed_pixels_fraction=1-diff.convert('L').histogram()[0]/(diff.width*diff.height))
    def pair(a,b):
        return difference(image(a),image(b))
    result = dict(reference_to_raster=pair('gl','0'),raster_to_enhanced=pair('0','1'),
                  gi_toggle=pair('1-no-gi','1'),bounce_1_vs_8_samples=pair('3','3-8spp'))
    if moving:
        result['bounce_raw_vs_8_samples']=pair('3-no-history','3-8spp')
        result['offscreen_toggle']=pair('1-no-offscreen','1')
        result['hold_frame_delta_8bit']={}
        for mode in ('0','1','3','3-no-history','3-8spp'):
            frames = [image(mode,suffix) for suffix in ('-pan-36','-pan-37','-pan-38','')]
            result['hold_frame_delta_8bit'][mode] = mean(mean(difference(a,b)['rgb_mae_8bit'])
                                                       for a,b in zip(frames,frames[1:]))
    return result


def verify(report):
    """Acceptance checks for validate-render-mac.sh, not a visual parity test."""
    fit = report['calibration']
    require(all(x<y for x,y in zip(fit['weighted_linear_mae'],fit['global_linear_mae'])),
            'Local response failed to improve a held-out channel')
    require(set(fit['mip_coverage'])=={1,128}, 'Missing a cutout threshold')
    require(all(s['corrected_mae']<s['original_mae'] for s in fit['mip_coverage'].values()),
            'Coverage did not improve at both tested cutoffs')
    require(all(report['motion']['maps_with'].values()), 'Some GPU paths had no observed samples')
    for name in ('hatter1','wforest'):
        require(name in report['comparisons'],f'Missing control sequence: {name}')
        data = report['comparisons'][name]
        hold = data['hold_frame_delta_8bit']
        require(hold['3']<hold['3-no-history'], f'{name}: higher GI noise with history')
        require(mean(data['bounce_1_vs_8_samples']['rgb_mae_8bit'])<mean(data['bounce_raw_vs_8_samples']['rgb_mae_8bit']),
                f'{name}: temporal bounce further from eight-sample capture than raw bounce')
        require(data['gi_toggle']['changed_pixels_fraction']>0, f'{name}: no difference with GI enabled')
    for label,rows in report['timings'].items():
        for name in ('wchess2','fortress1'):
            require(name in rows, f'Missing {label} profile for {name}')
            row = rows[name]
            require(row['gpu_ms']['windows']>=19 and row['game_frame_ms']['windows']>=20,
                    f'{name}: incomplete {label} timing run')
            require(bool(row['rt_sizes'])==(label=='enhanced'), f'{name}: wrong profile renderer')
    report['verification']='passed'


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--app',action='store_true',help='use packaged app logs instead of the development build')
    p.add_argument('--roundtrip',action='store_true',help='require exact fit keys, light counts and coverage checks for all map saves/loads')
    p.add_argument('--motion',action='store_true',help='verify GPU audits for every map and compare matched camera paths')
    p.add_argument('--compare',action='append',default=[],metavar='MAP',help='compare matched captures; requires Pillow')
    p.add_argument('--verify',action='store_true',help='check paired campaign, motion, GI and profile acceptance criteria')
    args = p.parse_args()
    if args.verify and not (args.roundtrip and args.motion):
        p.error('--verify requires --roundtrip and --motion')
    base = ROOT/'build'/('smoke-app-' if args.app else 'smoke-')
    def folder(suffix):
        return base.parent/(base.name+suffix)
    assets = Assets()
    try:
        report = dict(calibration=calibration(assets,folder('1'),args.roundtrip),
                      timings={label:timings(folder(mode+'-profile')) or timings(folder(mode))
                               for label,mode in [('raster','0'),('enhanced','1')]},
                      comparisons={m:compare(base,m,args.motion) for m in args.compare})
        if args.motion:
            report['motion'] = motion(folder('1-motion'),assets.maps())
        if args.verify:
            verify(report)
        print(json.dumps(report,indent=2,allow_nan=False))
    finally:
        assets.close()


if __name__ == '__main__':
    main()
