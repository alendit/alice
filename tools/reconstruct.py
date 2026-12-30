#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = ["torch>=2.6", "numpy", "pillow>=10.1", "spandrel==0.4.2"]
# ///
"""Plan or publish a private reconstructed material pack. Never replace the augmented input.

Python + NumPy/Pillow suffice for the base pack. Use the existing offline
Remacri environment for --variants (seven late skins) and/or --ultra (true
4x including 2048-side sheets; never enlarge the reduced 2x output).
"""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import shutil
import struct
import tempfile
import zipfile

import augment as a
import reflectance as r
import ultra_coverage

PACK = a.GAME/'reconstructed'/'alice-paint.pk3'
RECIPE = a.RECIPE+'-intrinsic-1'
ULTRA = a.GAME/'ultra'/PACK.name
ULTRA_ATLAS = 320*a.MIB
ULTRA_RECIPE = RECIPE+'-ultra-1'
COVERAGE_RECIPE = ULTRA_RECIPE+'-source-alpha-1'
VARIANTS = {'tea': ('g_face', 'g_arm', 'grasshoppertea/headgear/skin01'),
            'rage': ('rage_face', 'ragehair', 'backhorns', 'rage_claw')}
EXTRA = {'models/alice/'+stem+'.ftx' for rows in VARIANTS.values() for stem in rows}
# Observed only in the rage give/use run, not the 36 ordinary map boots.
RAGE_ARM = 'models/alice/rage_arm.ftx'


def digest(data):
    return hashlib.sha256(data).hexdigest()


def selection(assets, stock, archive, variants, ultra=False, coverage=False):
    source = json.loads(archive.read(a.MANIFEST))['entries']
    resident = stock.get('resident', {})
    if not source or not resident or not all(resident.values()) or set(resident) != set(assets.maps()):
        raise ValueError('Need a complete stock inventory and an augmented pack')
    # Reuse the stock planner's protection, role and size gates even if a
    # private input pack is stale. Never inherit names from an arbitrary ZIP.
    approved = {j.name for j in a.eligible(assets, stock, None)[0]}
    if source.keys()-approved:
        raise ValueError('Input contains unapproved textures; rebuild the stock plan')
    protected = a.protected(stock['shaders'])
    hints = r.detail_hints(stock['shaders'])
    entries, required = {}, 0
    additions = set()
    if ultra:
        if source.keys() != approved:
            raise ValueError('Ultra needs the complete stock augmented selection')
        additions, skipped = ultra_coverage.review(assets, stock, approved)
        print(f'Ultra review: {len(additions)} additional paints; {len(skipped)} stock exceptions')
        if variants:
            if RAGE_ARM in protected or struct.unpack_from('<3i', assets.read(RAGE_ARM)) != (128, 128, 1):
                raise ValueError('Unexpected rage arm stage or source')
            additions.add(RAGE_ARM)
        if coverage:
            for name in sorted(additions | skipped.keys()):
                print(name, skipped.get(name, 'reconstruct 4x'))
            for name, why in ultra_coverage.world_only(assets, stock):
                print(name, why)
    for n in sorted(source.keys() | additions | (EXTRA if variants else set())):
        raw = assets.read(n)
        w, h, alpha = struct.unpack_from('<3i', raw)
        if ((n not in additions and (n in protected or alpha or min(w, h) < 16)) or
                max(w, h) > 512 or w & (w-1) or h & (h-1)
                or len(raw) != 12+4*w*h or len(n)+3 >= 64):
            raise ValueError(f'{n}: protected or unsupported texture')
        key = source.get(n, dict(recipe=a.RECIPE, scale=min(4, 1024//max(w, h)), source=digest(raw), strength=.7))
        scale = key['scale']
        if (key['source'] != digest(raw) or key['recipe'] != a.RECIPE or scale not in (2, 4) or
                max(w, h)*scale > 1024 or not 0 <= key['strength'] <= 1):
            raise ValueError(f'{n}: stale or unsupported augmented member')
        tags = hints.get(n, [])
        kind, reason = r.profile(n, tags)
        if ultra:
            scale = 4
        recipe = COVERAGE_RECIPE if n in additions else ULTRA_RECIPE if ultra else RECIPE
        entries[n] = dict(key, recipe=recipe, kind=kind, reason=reason,
                          hints=tags, extra=n not in source, scale=scale, infer=n not in source or scale != key['scale'])
        required += 4096+24+4*w*h*(scale*scale+1)
    peak = 0
    for level, rows in resident.items():
        total = 4+sum(row['bytes'] for row in rows)
        for row in rows:
            if (n := a.ftx(row['image'])) in entries:
                scale = entries[n]['scale']
                total += a.chain(row['w']*scale, row['h']*scale)
        peak = max(peak, total)
        if total > (ULTRA_ATLAS if ultra else a.ATLAS):
            raise ValueError(f'{level}: pack exceeds observed atlas guard')
    print(f'Peak before microdetail and later spawns: {peak/a.MIB:.2f} MiB')
    print(len(entries), 'pairs;', dict(Counter(e['scale'] for e in entries.values())), 'by scale;',
          len(entries.keys() & (EXTRA | {RAGE_ARM})), 'new power-up skins')
    for field in ('reason', 'kind'):
        print(field, dict(Counter(e[field] for e in entries.values())), flush=True)
    return entries, required


def anchored_paint(raw, job, predicted, strength):
    # The network and colour anchor see only RGB. Replicating the *original*
    # channel preserves every threshold's coverage, even for packed data or
    # all-zero channels. Two 2x box reductions yield the original mask exactly.
    import numpy as np
    paint, _ = a.augment(raw, job, predicted, strength)
    if not struct.unpack_from('<i', raw, 8)[0]:
        return paint
    w, h, f = job.w, job.h, job.scale
    rgba = np.frombuffer(paint, np.uint8, offset=12).reshape(h, f, w, f, 4).copy()
    alpha = np.frombuffer(raw, np.uint8, offset=12).reshape(h, w, 4)[..., 3]
    rgba[..., 3] = alpha[:, None, :, None]
    return struct.pack('<3i', w*f, h*f, 1) + rgba.tobytes()


def build(assets, entries, required, archive, replace, pack=PACK):
    if pack.exists() and not replace:
        raise SystemExit('Target material pack exists. Use --replace for an intentional full rebuild.')
    if pack.resolve() == a.PACK.resolve() or (pack == ULTRA and pack.resolve() == PACK.resolve()):
        raise ValueError('Input and output must be separate')
    reserve = 3072*a.MIB
    if shutil.disk_usage(a.GAME).free < reserve+required:
        raise SystemExit('Need room for staging and a 3 GiB reserve')
    pack.parent.mkdir(exist_ok=True)
    model = None
    with tempfile.TemporaryDirectory(dir=pack.parent) as tmp:
        path = Path(tmp)/pack.name
        with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=3, allowZip64=False) as out:
            for i, (n, entry) in enumerate(entries.items(), 1):
                if shutil.disk_usage(a.GAME).free < reserve+8*a.MIB:
                    raise SystemExit('Stopping to keep the disk reserve')
                raw = assets.read(n)
                w, h, alpha = struct.unpack_from('<3i', raw)
                scale = entry['scale']
                if entry['infer']:
                    if model is None:
                        model = a.remacri.load_model(a.remacri.WEIGHTS)
                    border = 'wrap' if n.startswith('textures/') else 'edge'
                    predicted = a.remacri.render(raw, w, h, 0, model, border)
                    job = a.Paint(n, w, h, Counter(), 0, scale)
                    paint = anchored_paint(raw, job, predicted, entry['strength'])
                else:
                    paint = archive.read(n)
                if (struct.unpack_from('<3i', paint) != (w*scale, h*scale, alpha) or
                        (not alpha and paint[15::4].count(255) != w*h*scale*scale)):
                    raise ValueError(f'{n}: bad source dimensions or transparency')
                entry['input'] = digest(paint)
                paint, detail, gain = r.reconstruct(raw, paint, n, entry['kind'])
                entry['gain_rms'] = round(float((gain**2).mean()**.5), 6)
                out.writestr(n, paint)
                out.writestr('pt/'+n, detail)
                if i % 100 == 0 or entry['extra']:
                    print(i, n, flush=True)
            out.writestr(a.MANIFEST, json.dumps(dict(entries=entries), sort_keys=True))
        with zipfile.ZipFile(path) as check:
            if check.testzip() is not None or len(check.namelist()) != 2*len(entries)+1:
                raise ValueError('Bad staged pack')
        path.replace(pack)
    print(pack, f'{pack.stat().st_size:,} bytes')


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--stock', type=Path, default=a.ROOT/'build/material-audit/inventory.json')
    p.add_argument('--variants', action='store_true', help='also reconstruct the reviewed tea and rage player skins')
    p.add_argument('--ultra', action='store_true', help='publish separate all-4x fs_game ultra pack')
    p.add_argument('--coverage', action='store_true', help='list decisions for each resident FTX outside the stock planner')
    p.add_argument('--build', action='store_true', help='publish; default is a read-only plan')
    p.add_argument('--replace', action='store_true', help='replace ONLY the selected output pack')
    args = p.parse_args()
    if args.coverage and not args.ultra:
        p.error('--coverage requires --ultra')
    if args.replace and not args.build:
        p.error('--replace requires --build')
    assets = a.Assets()
    try:
        with zipfile.ZipFile(a.PACK) as archive:
            entries, required = selection(assets, json.loads(args.stock.read_text()), archive, args.variants, args.ultra, args.coverage)
            if args.build:
                build(assets, entries, required, archive, args.replace, ULTRA if args.ultra else PACK)
    finally:
        assets.close()


if __name__ == '__main__':
    main()
