#!/usr/bin/env python3
"""Reproduce the 36 reviewed gameplay cameras. Private images stay under build/."""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

import numpy as np
from PIL import Image

from alice_data import Assets, ROOT
from surface_audit import parse

FIXTURE = Path(__file__).with_name('fixtures') / 'campaign.json'
SMOKE = Path(__file__).with_name('smoke-mac.py')
LOOKS = {'classic': (0, 0), 'local': (100, 100), 'depth': (75, 100)}  # local color, portrait


def validate_look(text, strengths):
    # The renderer logs only effective changes from its startup state (0,0).
    # Require the selected look throughout, not a switch just before capture.
    rows = re.findall(r'^Metal Looking Glass: (.*)$', text, re.M)
    expected = [] if strengths == (0, 0) else ['local color %d, portrait %d' % strengths]
    if rows != expected:
        raise ValueError(f'wrong or changing color/portrait settings: {rows}, expected {expected}')


def capture(name, spec, directory, app, strengths=(0, 0)):
    if subprocess.run(['pgrep', '-ix', 'alice'], stdout=subprocess.DEVNULL).returncode != 1:
        raise RuntimeError('Quit the game before running a campaign check')
    cmd = [sys.executable, str(SMOKE), '--map', name, '--frames', str(spec['tick']),
           '--camera-grid', str(spec['grid'][0]), '--surface-audit', '--skip-intro', '--resolution', '5',
           '--quality', 'performance', '--bounces', '1', '--metal', '10', '--ultra', '--geometry', 'ultra',
           '--lighting', 'wonderland', '--relief', 'traced', '--timeout', '140']
    if app:
        cmd.append('--app')
    if strengths != (0, 0):
        cmd.extend(['--local-color', str(strengths[0]), '--portrait', str(strengths[1])])
    proc = subprocess.run(cmd, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if proc.returncode:
        raise RuntimeError(proc.stdout.strip())
    src = Path(proc.stdout.split('Logs and captures: ')[-1].strip())
    for suffix in ('.log', '.ppm', '-mean.ppm', '-sigma.ppm'):
        shutil.copyfile(src/(name+suffix), directory/(name+suffix))


def validate_pose(name, spec, text):
    if text.count('Camera fixture: game seed 1001\n') != 1:
        raise ValueError('missing or ambiguous camera fixture seed')
    shot = parse(text)
    if (f'Server: {name}\n' not in text or shot.tick != spec['tick'] or shot.flags != 0 or
            shot.eye != spec['eye'] or (shot.width, shot.height) != (1920, 1080)):
        raise ValueError(f'wrong gameplay camera: {shot.tick} flags {shot.flags} at {shot.eye}')
    grids = re.findall(r'^Metal path: (\d+)x(\d+) -> 1920x1080, camera ray visibility, 1 bounces, 1 spp, ReSTIR 1, denoiser 1, native detail$', text, re.M)
    if len(grids) != 1 or list(map(int, grids[0])) != spec['grid']:
        raise ValueError(f'unexpected lighting grids: {grids}')
    if not np.allclose(pose(text), spec['pose'], atol=1e-5, rtol=2e-6):
        raise ValueError('view-projection or camera origin changed')
    return shot


def pose(text):
    rows = re.findall(r'^Sweep camera: (.+)$', text, re.M)
    if len(rows) != 1:
        raise ValueError('missing or ambiguous camera transform')
    values = list(map(float, rows[0].split()))
    if len(values) != 19 or not np.isfinite(values).all():
        raise ValueError('invalid camera transform')
    return values


def timing(text, tick):
    # The last 59 normal ticks precede the terminal capture. The ten maps
    # with extended introductions have only 60 confirmed gameplay ticks.
    raw = re.findall(r'^Alice intervals \(ms\): (.+)$', text, re.M)
    intervals = np.array([float(t) for row in raw for t in row.split()])
    if len(intervals) != tick-1 or not np.isfinite(intervals).all() or intervals.min() <= 0:
        raise ValueError(f'expected {tick-1} ordinary frame intervals, got {len(intervals)}')
    tail = intervals[-59:]
    p50,p95 = np.percentile(tail, (50,95))
    return {'p50_ms': round(float(p50), 3), 'p95_ms': round(float(p95), 3),
            'peak_ms': round(float(tail.max()), 3), 'over33': int((tail > 1000/30).sum())}


def motion(text):
    rows = re.findall(r'^Film shift: 12 x 5 px, ([.\d]+) aligned RGB MAE, ([.\d]+) unaligned, (\d+) peak p99\.9$', text, re.M)
    if len(rows) != 1:
        raise ValueError('missing or ambiguous film shift measurement')
    matched, raw, tail = map(float, rows[0])
    # Deliberately keep the unregistered control. Repeating the same image,
    # moving in the wrong direction or not moving the rays must not pass.
    if not 0 < matched < raw < 255 or not 0 < tail <= 255:
        raise ValueError('motion probe did not register corresponding rays')
    return {'motion_mae': matched, 'motion_raw': raw, 'motion999': int(tail)}


def read_frame(path):
    with Image.open(path) as im:
        if im.size != (1920,1080) or im.mode != 'RGB':
            raise ValueError(f'{path.name}: wrong capture size or format')
        return np.array(im)


def measure(name, spec, directory, strengths=(0, 0)):
    text = (directory/(name+'.log')).read_text(errors='replace')
    validate_look(text, strengths)
    shot = validate_pose(name, spec, text)
    if ('Metal look: lighting wonderland, relief traced, bloom 1' not in text or
            'Metal geometry: ultra, patch error 1' not in text or
            'Metal reconstruction: virtual hits, radiance cells, adaptive 1' not in text or
            'ERROR:' in text or 'recursive error' in text or shot.mib > 128):
        raise ValueError('wrong material, geometry or temporal settings, budget or renderer error')
    rms = re.findall(r'^Path noise: 32 settling \+ 64 fixed-scene frames, ([.\d]+) RGB RMS, sigma x16$', text, re.M)
    if len(rms) != 1 or not 0 < float(rms[0]) < 128:
        raise ValueError('missing or invalid fixed-scene temporal measurement')
    sigma = read_frame(directory/(name+'-sigma.ppm'))
    # Quantized log cross-check: a missing/blank replay must not look quiet.
    sampled = np.sqrt(np.mean(np.square(sigma, dtype=np.float32)))/16
    if not 0 < sampled <= float(rms[0])+.032 or sampled < .40*float(rms[0]):
        raise ValueError('sigma image does not match temporal measurement')
    # Track local instability in addition to global RMS. Max channel per
    # pixel keeps a noisy colored lamp from disappearing into a gray mean.
    local = np.percentile(sigma.max(axis=2), 99.9)/16
    mean = read_frame(directory/(name+'-mean.ppm'))
    if not np.any(mean != mean[0,0]):
        raise ValueError('uniform mean capture')
    # Include near-threshold rows in results to avoid treating a tiny dip
    # below 1% as the loss of the entire material.
    materials = {row.image: row.refined for row in shot.rows if row.refined+row.filtered>=shot.pixels*.005}
    filtered = {row.image: row.filtered for row in shot.rows if row.filtered}
    return {'hits': shot.hits, 'maps': shot.maps, 'MiB': shot.mib,
            'filtered': sum(filtered.values()), 'filtered_materials': filtered,
            'normals': sum(r.visible for r in shot.rows if r.route=='normals'),
            'rms': float(rms[0]), 'sigma999': round(float(local),3), **timing(text,shot.tick), **motion(text),
            'materials': materials}


def compare(expected, now):
    errors = []
    # Compare coverage at the same stage: a valid trace deliberately faded
    # to normals is not a missing material. Only explicit shader decisions
    # qualify, not all rays on a bound face. Still require real intersections.
    def coverage(row, key=None):
        if key is None:
            return row['hits'] + row.get('filtered', 0)
        return row['materials'].get(key, 0) + row.get('filtered_materials', {}).get(key, 0)

    baseline = coverage(expected)
    if not now['hits'] or coverage(now) < baseline-max(2000,.01*baseline):
        errors.append('traced coverage')
    if now['normals'] < expected['normals']-max(4000,.05*expected['normals']):
        errors.append('non-planar normal coverage')
    for key in expected['materials']:
        prior = coverage(expected, key)
        if prior>=20736 and coverage(now, key) < .9*prior:
            errors.append('lost '+key)
    for field, ratio, slack in (('p50_ms', .22, 2), ('p95_ms', .32, 3),
                                ('rms', .24, .06), ('sigma999', .32, .75),
                                ('motion_mae', .22, .08), ('motion999', .32, 2)):
        limit = expected[field]+max(slack, expected[field]*ratio)
        if not 0 <= now[field] <= limit:
            errors.append(f'{field} {now[field]:.3f} > {limit:.3f}')
    # Do not fail on one scheduling interruption; repeated hitches matter.
    if now['over33'] > expected['over33']+4:
        errors.append('more than four additional >33ms intervals')
    return errors


def aggregate(specs, results):
    errors = []
    for field, tolerance in (('p50_ms', .10), ('p95_ms', .15), ('rms', .12), ('motion_mae', .12)):
        ratios = [row[field]/specs[name]['baseline'][field] for name,row in results.items()]
        if np.median(ratios)>1+tolerance:
            errors.append(f'campaign median {field} ratio {np.median(ratios):.3f} > {1+tolerance}')
    return errors


def main():
    p = argparse.ArgumentParser(description=__doc__)
    source = p.add_mutually_exclusive_group()
    source.add_argument('--app', action='store_true', help='test packaged game instead of the development build')
    source.add_argument('--logs', type=Path, help='recheck a previously captured shots directory, without launching')
    p.add_argument('--output', type=Path, help='default: build/campaign-check with a suffix for other looks')
    p.add_argument('--look', choices=LOOKS, default='classic',
                   help='Looking Glass color/portrait: classic 0/0, local 100/100, depth 75/100')
    p.add_argument('--baseline', type=Path, default=FIXTURE, help='reviewed fixture, never overwritten')
    p.add_argument('--map', action='append', help='limit to one camera, repeatable; default: all 36')
    args = p.parse_args()
    specs = json.loads(args.baseline.read_text())
    if len(specs)!=36 or (not args.logs and sorted(specs)!=Assets().maps()):
        p.error('camera manifest must cover the exact 36 installed campaign maps')
    if any('baseline' not in spec or 'motion_mae' not in spec['baseline'] for spec in specs.values()):
        p.error('incomplete baseline: each camera needs reviewed timing, coverage and temporal results')
    strengths = LOOKS[args.look]
    if args.output is None:
        suffix = '' if args.look == 'classic' else '-'+args.look
        args.output = ROOT/'build'/('campaign-check'+suffix)
    names = args.map or sorted(specs)
    if set(names)-specs.keys() or len(set(names)) != len(names):
        p.error('unknown or duplicate camera')
    directory = args.logs or args.output/'shots'
    args.output.mkdir(parents=True,exist_ok=True)
    if not args.logs:
        directory.mkdir(parents=True,exist_ok=True)
    results, errors = {}, []
    for name in names:
        spec = specs[name]
        try:
            if not args.logs:
                capture(name, spec, directory, args.app, strengths)
            row = results[name] = measure(name, spec, directory, strengths)
            issues = compare(spec['baseline'],row)
            print(f'{name:14s} {100*row["hits"]/2073600:5.1f}% traced  {100*row["filtered"]/2073600:5.1f}% filtered  '
                  f'{row["p50_ms"]:5.2f}/{row["p95_ms"]:5.2f} ms  '
                  f'RMS {row["rms"]:.3f}  motion {row["motion_mae"]:.3f}  '+('; '.join(issues) or 'PASS'), flush=True)
            errors.extend(f'{name}: {issue}' for issue in issues)
        except (RuntimeError, ValueError, OSError) as exc:
            errors.append(f'{name}: {exc}')
            print('FAIL',errors[-1],flush=True)
    if len(results)==len(specs):
        errors.extend(aggregate(specs,results))
    report = args.output/'results.json'
    report.write_text(json.dumps({'look':args.look,'views':results,'failures':errors},indent=2,allow_nan=False)+'\n')
    print(f'{len(results)}/{len(names)} requested cameras measured; {report}',flush=True)
    if results:
        hits = sum(row['hits'] for row in results.values())
        print(f'{100*hits/(len(results)*2073600):.2f}% traced. Medians (current / baseline):')
        for field in ('p50_ms','p95_ms','rms','motion_mae'):
            now = np.median([row[field] for row in results.values()])
            base = np.median([specs[name]['baseline'][field] for name in results])
            print(f'  {field}: {now:.4f} / {base:.4f}')
    if errors:
        raise SystemExit('Regression check failed:\n'+'\n'.join(errors))
    print('PASS all requested cameras')


if __name__ == '__main__':
    main()
