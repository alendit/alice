#!/usr/bin/env python3
"""Verify private paint, stock-scale detail, and actual Metal residency. No inference."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import zipfile

import numpy as np
from PIL import Image, ImageDraw

import augment as a
import reconstruct as rc
import reflectance as r
from alice_data import resident


def verify_pack(assets, stock, archive, baseline=None, ultra=False):
    entries = json.loads(archive.read(a.MANIFEST))['entries']
    additions = set()
    if ultra:
        if any(e['recipe'] == rc.COVERAGE_RECIPE for e in entries.values()):
            approved = {j.name for j in a.eligible(assets, stock, None)[0]}
            additions, skipped = rc.ultra_coverage.review(assets, stock, approved)
            if entries.keys() & rc.EXTRA:
                additions.add(rc.RAGE_ARM)
            if {n for n, e in entries.items() if e['recipe'] == rc.COVERAGE_RECIPE} != additions:
                raise ValueError('Ultra coverage does not match the reviewed stock inventory')
            print(f'{len(additions)} reviewed additions; {len(skipped)} stock exceptions')
        else:
            print('Legacy Ultra pack (before the coverage review)')
    if not entries or (set(entries) - additions) & a.protected(stock['shaders']):
        raise ValueError('Empty pack or override of a protected stage')
    expected = [a.MANIFEST, *entries, *('pt/'+n for n in entries)]
    if sorted(archive.namelist()) != sorted(expected):
        raise ValueError('Unexpected pack contents')
    dims = {}
    recipe = rc.ULTRA_RECIPE if ultra else a.RECIPE if baseline is None else rc.RECIPE
    full = enlarged_count = 0
    changed, unchanged, total, delta = 0, 0, 0, 0
    if baseline is not None:
        previous = json.loads(baseline.read(a.MANIFEST))['entries']
        hints = r.detail_hints(stock['shaders'])
        extras = {n for n, k in entries.items() if k['extra']}
        if not additions <= extras or (extras-additions not in (set(), rc.EXTRA)) or set(entries)-extras != set(previous):
            raise ValueError('Not the expected augmented selection plus reviewed skins')
    error, samples = 0, 0
    for name, key in entries.items():
        raw = assets.read(name)
        w, h, alpha = struct.unpack_from('<3i', raw)
        f = key['scale']
        expected_recipe = rc.COVERAGE_RECIPE if name in additions else recipe
        if ((alpha and name not in additions) or f not in (2, 4) or
                max(w, h)*f > (2048 if ultra else 1024) or key['recipe'] != expected_recipe or
                key['source'] != hashlib.sha256(raw).hexdigest()):
            raise ValueError(f'{name}: stale recipe, wrong source or unsupported dimensions/alpha')
        paint, detail = archive.read(name), archive.read('pt/'+name)
        if (len(detail) != len(raw) or struct.unpack_from('<3i', detail) != (w, h, 1) or
                len(paint) != 12 + w*h*f*f*4 or struct.unpack_from('<3i', paint) != (w*f, h*f, alpha)):
            raise ValueError(f'{name}: wrong material dimensions or flags')
        # Block-average back to source size, in perceptual 8-bit RGB. Fidelity
        # check only: this doesn't prove the model invented the right details.
        original = np.frombuffer(raw, np.uint8, offset=12).reshape(h, w, 4)
        enlarged = np.frombuffer(paint, np.uint8, offset=12).reshape(h, f, w, f, 4)
        if np.any(enlarged[..., 3] != (original[:, None, :, None, 3] if alpha else 255)):
            raise ValueError(f'{name}: unexpected transparency')
        if baseline is not None:
            kind, reason = r.profile(name, hints.get(name, []))
            aux = np.frombuffer(detail, np.uint8, offset=12).reshape(-1, 4)
            if ((kind, reason) != (key['kind'], key['reason']) or key['hints'] != hints.get(name, []) or
                    aux[:, 2].min() < 84 or aux[:, 2].max() > 243 or aux[:, 3].max() > 204 or
                    aux[:, :2].min() < 106 or aux[:, :2].max() > 150):
                raise ValueError(f'{name}: profile, hints or material range mismatch')
            rebuilt = not key['extra'] and previous[name]['scale'] != f
            if ultra:
                if f != 4 or key['infer'] != (rebuilt or key['extra']):
                    raise ValueError(f'{name}: expected original-to-4x recipe')
                full += max(w, h)*f == 2048
                enlarged_count += rebuilt or (key['extra'] and max(w, h) == 512)
            if not (key['extra'] or rebuilt):
                before = baseline.read(name)
                if previous[name]['scale'] != f or key['input'] != rc.digest(before):
                    raise ValueError(f'{name}: wrong input paint')
                if before == paint:
                    unchanged += 1
                else:
                    changed += 1
                    if not r.PROFILES[kind].light:
                        raise ValueError(f'{name}: protected paint changed')
                    src = np.frombuffer(before, np.uint8, offset=12).reshape(-1, 4)[:, :3]
                    out = enlarged.reshape(-1, 4)[:, :3]
                    if (np.any(out < src*.8607-.51) or np.any(out > src*1.1619+.51)):
                        raise ValueError(f'{name}: illumination gain exceeded limits')
                    delta += int(np.abs(out.astype(np.int16)-src).sum())
                total += w*h*f*f*3
        error += np.abs(enlarged[..., :3].mean(axis=(1, 3))-original[..., :3]).sum()
        samples += w*h*3
        dims[name] = (w*f, h*f, a.chain(w*f, h*f)+a.chain(w, h))
    print(f'{len(dims)} pairs, {Path(archive.filename).stat().st_size:,} bytes on disk; source-size RGB MAE {error/samples:.3f}/255')
    if ultra:
        print(f'All 4x; {full} at 2048; {enlarged_count} promoted sheets, {len(extras & (rc.EXTRA | {rc.RAGE_ARM}))} late skins, {len(additions-{rc.RAGE_ARM})} resident additions')
    elif baseline is not None:
        print(f'{changed} changed, {unchanged} unchanged paint images vs augmented; RGB MAE {delta/total:.3f}/255; {len(extras)} late skins')
    return dims


def verify_runtime(stock, active, dims, calibrated=False, powerups=None, ultra=False, blink=None):
    base, live = stock['resident'], active['resident']
    if not base or base.keys() != live.keys() or not all(live.values()):
        raise ValueError('Need complete --material-audit --all runs before and after')
    loaded, totals, count = set(), {}, 0
    extra = dict(powerups or {})
    if blink is not None:
        if not any(a.ftx(r['image']) == 'models/alice/blinkface.ftx' for r in blink):
            raise ValueError('Pose log does not contain a blink')
        extra['blink'] = blink
    for level, rows in {**live, **extra}.items():
        totals[level] = 4+sum(row['bytes'] for row in rows)
        for row in rows:
            name = a.ftx(row['image'])
            if bool(row.get('response')) != (calibrated and name in dims):
                raise ValueError(f'{level}: {name} has wrong decoder')
            if name in dims:
                observed = (row['tw'], row['th'], row['bytes'])
                if observed != dims[name] or (row['w'], row['h']) != observed[:2]:
                    raise ValueError(f'{level}: {name} lost paint or detail: {observed} vs {dims[name]}')
                count += 1
                loaded.add(name)
    if dims.keys() - loaded:
        raise ValueError(f'No runtime evidence for: {sorted(dims.keys()-loaded)}')
    peak = max(totals, key=totals.get)
    print(f'{len(live)} maps + {len(extra)} additional probes; {len(loaded)} distinct pairs; {count} resident copies; peak {totals[peak]/a.MIB:.2f} MiB ({peak})')
    if ultra:
        layers = active.get('microtextures', {})
        tagged = {shader for names in layers.values() for shader in names}
        if set(layers) != set(live) or not tagged:
            raise ValueError('Need complete Ultra audit with live microtextures')
        print(f'{len(tagged)} distinct static shaders bound original microtextures; {sum(map(bool, layers.values()))} maps')
    if totals[peak] > (rc.ULTRA_ATLAS if ultra else a.ATLAS):
        raise ValueError('Observed atlas exceeded planning guard')


def comparison(assets, archive, path):
    # Texture-space crops at 1:1, not a render comparison. Keep under build/.
    names = ('textures/chess/bw_brick5_4.ftx', 'textures/natural/cave_01.ftx', 'textures/wood/rwood1_7.ftx')
    names = [name for name in names if name in archive.namelist()]
    if not names:
        raise ValueError('No matching world textures for the comparison')
    sheet = Image.new('RGB', (32+352*len(names), 570), '#151922')
    draw = ImageDraw.Draw(sheet)
    for i, name in enumerate(names):
        raw = assets.read(name)
        w, h, _ = struct.unpack_from('<3i', raw)
        paint = archive.read(name)
        x, y, _ = struct.unpack_from('<3i', paint)
        source = Image.frombytes('RGBA', (w, h), raw[12:]).convert('RGB')
        before = source.resize((x, y), Image.Resampling.BICUBIC)
        after = Image.frombytes('RGBA', (x, y), paint[12:]).convert('RGB')
        for j, image in enumerate((before, after)):
            left, top = 20 + i*352, 12 + j*280
            label = 'Source · bicubic' if not j else f'Augmented · {x//w}x'
            draw.text((left, top), f'{label}    {Path(name).stem}', fill='white', font_size=16)
            sheet.paste(image.crop((x//2-168, y//2-120, x//2+168, y//2+120)), (left, top+24))
    path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(path)


def ultra_crops(baseline, archive, path):
    # Compare exactly the same design coordinates at Ultra texel size. The
    # input is a real 2x pack member, not the low resolution stock source.
    regions = [('models/alice/body.ftx', .17, .18), ('models/alice/body2.ftx', .73, .37),
               ('textures/queen/keep_brick2_4sh.ftx', .5, .5)]
    regions = [(n, x, y) for n, x, y in regions if n in archive.namelist() and n in baseline.namelist()]
    if not regions:
        raise ValueError('No matching Ultra crops')
    sheet = Image.new('RGB', (32+352*len(regions), 570), '#151922')
    draw = ImageDraw.Draw(sheet)
    for i, (name, u, v) in enumerate(regions):
        size = struct.unpack_from('<2i', archive.read(name))
        x, y = round(size[0]*u), round(size[1]*v)
        for j, pack in enumerate((baseline, archive)):
            raw = pack.read(name)
            dims = struct.unpack_from('<2i', raw)
            if not j and tuple(2*t for t in dims) != size:
                raise ValueError(f'{name}: not a matching 2x/4x pair')
            img = Image.frombytes('RGBA', dims, raw[12:]).convert('RGB')
            img = img.resize(size, Image.Resampling.BICUBIC)
            left, top = 20+i*352, 12+j*280
            label = 'Ultra 4x' if j else 'Reconstructed 2x · bicubic'
            draw.text((left, top), f'{label}   {Path(name).stem}', fill='white', font_size=15)
            sheet.paste(img.crop((x-168, y-120, x+168, y+120)), (left, top+24))
    path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(path)


def player(folders, path):
    sheet = Image.new('RGB', (664, 438), '#151922')
    draw = ImageDraw.Draw(sheet)
    for j, folder in enumerate(folders):
        suffix = folder.name.split('-preview-alice-')[-1]
        if suffix not in ('augmented-native', 'reconstructed-native', 'ultra-native'):
            raise ValueError(f'{folder}: expected native player preview')
        with Image.open(folder/'wchess2.ppm') as img:
            if img.size != (1280, 720):
                raise ValueError('Expected native 720p player previews')
            sheet.paste(img.crop((480, 16, 800, 412)), (8+j*328, 34))
            label = suffix.split('-')[0].capitalize()
            draw.text((12+j*328, 9), label+'   |   Native 720p', fill='white', font_size=15)
    sheet.save(path)


def responses(baseline, archive, path):
    # Source-aligned offline inspection, not a render. White = rough or metal.
    names = ('models/alice/body', 'models/alice/body3', 'textures/wall/brmetal1_2',
             'textures/metal/bras_old03', 'textures/natural/cave_01', 'textures/wood/rwood1_7')
    names = [name+'.ftx' for name in names if name+'.ftx' in archive.namelist()]
    if not names:
        raise ValueError('No matching textures for the material sheet')
    sheet = Image.new('RGB', (1100, 50+180*len(names)), '#151922')
    draw = ImageDraw.Draw(sheet)
    for i, label in enumerate(('Augmented', 'Reconstructed', 'RGB delta x8 + 128', 'Roughness', 'Metal coverage')):
        draw.text((138+i*192, 12), label, fill='white', font_size=16)
    for j, name in enumerate(names):
        def read(pack, n):
            data = pack.read(n)
            return Image.frombytes('RGBA', struct.unpack_from('<2i', data), data[12:])
        old, new = read(baseline, name), read(archive, name)
        aux = read(archive, 'pt/'+name)
        delta = 128+8*(np.asarray(new, np.int16)-np.asarray(old, np.int16))
        delta = Image.fromarray(np.uint8(np.clip(delta[:, :, :3], 0, 255)))
        top = 44+180*j
        draw.text((12, top+72), Path(name).stem, fill='white', font_size=15)
        for i, image in enumerate((old, new, delta, aux.getchannel(2), aux.getchannel(3))):
            image = image.convert('RGB')
            f = min(174/image.width, 174/image.height)
            image = image.resize((round(image.width*f), round(image.height*f)), Image.Resampling.LANCZOS)
            sheet.paste(image, (138+i*192+(174-image.width)//2, top+(174-image.height)//2))
    path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(path)


def rendered(folders, path, labels=('Stock', 'Augmented')):
    # The first camera pose of the calibrated sweep. Use identical crop bounds
    # on the actual 720p drawables, no sharpening or exposure normalization.
    regions = [('wchess2', (195, 160, 515, 380)), ('wforest', (650, 442, 970, 662)),
               ('fortress1', (350, 500, 670, 720))]
    if labels[1] == 'Reconstructed':
        regions = [('wchess2', (510, 458, 830, 678)), ('hatter1', (476, 276, 796, 496)),
                   ('fortress1', (196, 500, 516, 720))]
    if labels[1] == 'Ultra':
        # Near surfaces with recognizable authored detail, not the HUD or actors.
        regions = [('wchess2', (75, 500, 395, 720)), ('wforest', (875, 200, 1195, 420)),
                   ('hatter1', (525, 0, 845, 220))]
    sheet = Image.new('RGB', (1024, 540), '#151922')
    draw = ImageDraw.Draw(sheet)
    for i, (name, box) in enumerate(regions):
        cameras = []
        for j, folder in enumerate(folders):
            lines = (folder/(name+'.log')).read_text().splitlines()
            cameras.append(next(line for line in lines if line.startswith('Sweep camera: ')))
            left, top = 16+i*336, 12+j*264
            label = labels[j]
            draw.text((left, top), f'{label}    {name}', fill='white', font_size=16)
            with Image.open(folder/(name+'-pan-00.ppm')) as image:
                if image.size != (1280, 720):
                    raise ValueError(f'{name}: expected 720p sweep capture')
                sheet.paste(image.crop(box), (left, top+24))
        if cameras[0] != cameras[1]:
            raise ValueError(f'{name}: sweep poses do not match')
    path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(path)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--stock', type=Path, default=a.ROOT/'build/material-audit/inventory.json')
    p.add_argument('--active', type=Path, help='inventory.json from the selected overlay run')
    mode = p.add_mutually_exclusive_group()
    mode.add_argument('--reconstructed', action='store_true', help='check reconstructed instead of augmented')
    mode.add_argument('--ultra', action='store_true', help='check Ultra 4x and microtexture bindings')
    p.add_argument('--ultra-pack', type=Path, help='verify a staged Ultra PK3 instead of the installed one')
    p.add_argument('--blink', type=Path, help='additional material audit log for a blink missed by single-frame boots')
    p.add_argument('--players', nargs=2, type=Path, metavar=('BEFORE', 'AFTER'), help='pair two native 720p player previews')
    p.add_argument('--powerups', type=Path, nargs=2, metavar=('TEA_LOG', 'RAGE_LOG'),
                   help='additional --material-audit logs for --variants residency')
    p.add_argument('--comparison', type=Path, help='save local world texture crops to this PNG')
    p.add_argument('--sweeps', nargs=2, type=Path, metavar=('BEFORE', 'AFTER'),
                   help='also write in-game-comparison.png next to --comparison using these 720p sweep folders')
    args = p.parse_args()
    calibrated = args.reconstructed or args.ultra
    if args.ultra_pack and not args.ultra:
        p.error('--ultra-pack requires --ultra')
    if args.blink and not args.active:
        p.error('--blink requires --active')
    if args.powerups and not (calibrated and args.active):
        p.error('--powerups requires a calibrated pack and --active')
    if (args.sweeps or args.players) and not args.comparison:
        p.error('sweeps and player captures require --comparison')
    assets = a.Assets()
    try:
        stock = json.loads(args.stock.read_text())
        pack = (args.ultra_pack or rc.ULTRA) if args.ultra else rc.PACK if args.reconstructed else a.PACK
        with zipfile.ZipFile(pack) as archive:
            if calibrated:
                with zipfile.ZipFile(a.PACK) as baseline:
                    dims = verify_pack(assets, stock, archive, baseline, args.ultra)
                    if args.comparison and args.reconstructed:
                        responses(baseline, archive, args.comparison)
                if args.comparison and args.ultra:
                    with zipfile.ZipFile(rc.PACK) as smaller:
                        ultra_crops(smaller, archive, args.comparison)
            else:
                dims = verify_pack(assets, stock, archive)
                if args.comparison:
                    comparison(assets, archive, args.comparison)
            if args.active:
                extra = {}
                for key, path in zip(rc.VARIANTS, args.powerups or []):
                    rows = resident(path)
                    seen = {a.ftx(t['image']) for t in rows}
                    if any('models/alice/'+stem+'.ftx' not in seen for stem in rc.VARIANTS[key]):
                        raise ValueError(f'{path}: wrong {key} probe')
                    extra[key] = rows
                blink = resident(args.blink) if args.blink else None
                verify_runtime(stock, json.loads(args.active.read_text()), dims, calibrated, extra, args.ultra, blink)
            if args.players:
                player(args.players, args.comparison.with_name('player-comparison.png'))
            if args.sweeps:
                labels = ('Augmented', 'Reconstructed') if args.reconstructed else ('Stock', 'Augmented')
                if args.ultra:
                    labels = ('Reconstructed', 'Ultra')
                rendered(args.sweeps, args.comparison.with_name('in-game-comparison.png'), labels)
    finally:
        assets.close()


if __name__ == '__main__':
    main()
