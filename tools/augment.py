#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = ["torch>=2.6", "numpy", "pillow>=10.1", "spandrel==0.4.2"]
# ///
"""Plan or build a private, source-anchored texture overlay from a stock material audit.

Default: report only, no Torch, network access or writes. --build uses the same
local 4x weights as remacri.py. Select with +set fs_game augmented.
"""
import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re
import shutil
import struct
import tempfile
import zipfile

from alice_data import Assets, GAME, ROOT, Map
import remacri

MIB = 1 << 20
PACK = GAME/'augmented'/'alice-paint.pk3'
MANIFEST = 'alice-paint.json'
RECIPE = remacri.RECIPE + '-anchored-1-pt-source-1'
# The renderer starts dropping 1024 chains at 256 MiB. Keep a margin for later
# spawns and unobserved animation frames; this is not a GPU memory budget.
ATLAS = 224 * MIB


def ftx(name):
    name = name.lower().replace('\\', '/').lstrip('/')
    return name.rsplit('.', 1)[0] + '.ftx'


def protected(shaders):
    """An FTX override affects *all* uses. A mask wins over a paint use."""
    result = set()
    for s in shaders.values():
        stages = [t for t in s['stages'] if not t['image'].startswith('$')]
        result.update(ftx(o['base']) for o in s['observations'] if 'base' in o and
                      (o.get('lit') or o.get('emission', 'none') != 'none'))
        bases = {ftx(o['base']) for o in s['observations'] if 'base' in o and o.get('program') != 'unlit'}
        for t in stages:
            name = ftx(t['image'])
            if (s['route'] in ('sky/ui', 'overlay') or t['detail'] or t['cutout'] or t['frames'] > 1 or
                    t['tcgen'] != 'base' or t['blend'] not in ('replace', 'filter') or
                    t['rgb'].startswith('wave ') or t['mods'] or
                    (len(stages) > 1 and name not in bases and t['rgb'] != 'lightingdiffuse') or
                    any(o.get('program') == 'unlit' for o in s['observations'])):
                result.update(ftx(n) for n in t['images'])
    return result


def chain(w, h):
    total = 0
    while True:
        total += 4*w*h
        if w == h == 1:
            return total
        w, h = max(1, w//2), max(1, h//2)


@dataclass
class Paint:
    name: str
    w: int
    h: int
    copies: Counter
    uses: int
    scale: int = 1

    def size(self, factor):
        return 0 if factor == 1 else 24 + 4*self.w*self.h*(factor*factor+1)

    def cost(self, factor):
        # Delta above resident base. Auxiliary map stays at the original size.
        return 0 if factor == 1 else chain(self.w*factor, self.h*factor)

    def priority(self):
        # Recurring actors first, then surface count. A sighting is evidence of
        # residency, not a measurement of screen area or time in view.
        return (-(len(self.copies)*100 + min(self.uses, 2000)), -self.uses, self.name)


def allocate(candidates, totals, budget, limit=0):
    jobs = sorted(candidates, key=Paint.priority)
    if limit:
        jobs = jobs[:limit]
    for scale in (2, 4):
        for job in jobs:
            if job.scale*2 != scale or max(job.w, job.h)*scale > 1024:
                continue
            size = job.size(scale) - job.size(job.scale)
            delta = job.cost(scale) - job.cost(job.scale)
            if size > budget or any(totals[level]+n*delta > ATLAS for level, n in job.copies.items()):
                continue
            budget -= size
            for level, n in job.copies.items():
                totals[level] += n*delta
            job.scale = scale
    return [job for job in jobs if job.scale > 1]


def eligible(assets, report, levels):
    resident = report.get('resident', {})
    if set(resident) != set(assets.maps()) or not all(resident.values()):
        raise ValueError('Need a complete stock --material-audit --all inventory with MAT_TEXTURE telemetry')
    copies, sizes = defaultdict(Counter), defaultdict(set)
    totals = Counter()
    for level, rows in resident.items():
        totals[level] = 4  # white texel
        for row in rows:
            name = ftx(row['image'])
            w, h = row['w'], row['h']
            if min(w, h) <= 0 or row['bytes'] != chain(w, h) or (w, h) != (row['tw'], row['th']):
                raise ValueError(f'{level}: use stock textures without overlays or atlas reductions')
            totals[level] += row['bytes']
            if name in assets.entries:
                copies[name][level] += 1
                sizes[name].add((w, h))
    protected_names = protected(report['shaders'])
    uses = Counter()
    for level in (levels or resident):
        uses.update(Map(assets, level).textures())
    for s in report['shaders'].values():
        for o in s['observations']:
            if o['kind'] == 'world' and (not levels or o['map'] in levels) and ftx(o['base']) != ftx(s['name']):
                uses[ftx(o['base'])] += o['surfaces']
    candidates, skipped = [], Counter()
    for name, count in copies.items():
        if levels and not any(level in count for level in levels):
            continue
        # Never pass names from a log to the filesystem. Only existing stock
        # artwork at safe game paths can become members of this private PK3.
        if (len(name)+3 >= 64 or not re.fullmatch(r'(?:textures|models)/(?:[a-z0-9_+ -]+/)*[a-z0-9_+ -][a-z0-9_.+ -]*\.ftx', name)
                or name in protected_names or name.startswith(('models/fx/', 'models/sky/', 'models/ui/',
                'textures/common/', 'textures/testliq/', 'textures/effects/', 'textures/sky/', 'textures/liquid/',
                'textures/glass/', 'textures/detail_shader/'))):
            skipped['stage/effect'] += 1
            continue
        raw = assets.read(name)
        w, h, alpha = struct.unpack_from('<3i', raw)
        if alpha:
            skipped['alpha'] += 1
        elif (min(w, h) < 16 or max(w, h) > 512 or w & (w-1) or h & (h-1) or
              len(raw) != 12+4*w*h or sizes[name] != {(w, h)}):
            skipped['dimensions'] += 1
        else:
            candidates.append(Paint(name, w, h, count, uses[name]))
    print(f'{len(copies)} distinct resident FTXs across {len(resident)} maps; eligible in scope: {len(candidates)}; skipped: {dict(skipped)}')
    return candidates, totals


def plan(assets, report, levels, budget, limit):
    candidates, totals = eligible(assets, report, levels)
    before = max(totals.values())
    jobs = allocate(candidates, totals, budget, limit)
    peak = max(totals, key=totals.get)
    print(f'{len(jobs)} pairs: {sum(j.scale==2 for j in jobs)} at 2x, {sum(j.scale==4 for j in jobs)} at 4x; '
          f'{sum(j.size(j.scale) for j in jobs):,} bytes incl. source-size detail before ZIP compression')
    print(f'Peak observed ray atlas: {before/MIB:.1f} -> {totals[peak]/MIB:.1f} MiB ({peak}, estimated with full mip chains)')
    return jobs


def anchor(source, predicted, scale, border, strength):
    """Retain fine detail, correct broad color toward original art in source space."""
    import numpy as np
    from PIL import Image
    h, w, _ = source.shape
    def up(rgb):
        # A two-texel halo keeps the correction continuous across a tiled seam.
        pad = np.pad(rgb, ((2, 2), (2, 2), (0, 0)), mode=border)
        size = ((w+4)*scale, (h+4)*scale)
        image = Image.fromarray(pad).resize(size, Image.Resampling.BICUBIC)
        return np.asarray(image, dtype=np.float32)[2*scale:-2*scale, 2*scale:-2*scale]
    def reduce(rgb, n):
        return rgb.reshape(h, n, w, n, 3).mean(axis=(1, 3))
    base = up(source)
    factor = 4//scale
    pred = predicted.astype(np.float32).reshape(h*scale, factor, w*scale, factor, 3).mean(axis=(1, 3))
    # Remove low-frequency model changes before blending. Never feed learned
    # highlights into the material solver or amplify them as surface relief.
    error = reduce(pred, scale) - source
    correction = up(np.uint8(np.clip(error+128.5, 0, 255)))-128
    result = np.clip(base + strength*np.clip(pred-correction-base, -40, 40), 0, 255)
    return np.uint8(result+.5)


def augment(raw, job, enhanced, strength):
    import numpy as np
    import materials
    w, h, scale = job.w, job.h, job.scale
    if (len(enhanced) != 12+64*w*h or struct.unpack_from('<3i', enhanced) != (w*4, h*4, 0)):
        raise ValueError(f'Unexpected model output for {job.name}')
    src = np.frombuffer(raw, np.uint8, offset=12).reshape(h, w, 4)[:, :, :3]
    pred = np.frombuffer(enhanced, np.uint8, offset=12).reshape(4*h, 4*w, 4)[:, :, :3]
    rgba = np.full((h*scale, w*scale, 4), 255, np.uint8)
    rgba[:, :, :3] = anchor(src, pred, scale, 'wrap' if job.name.startswith('textures/') else 'edge', strength)
    _, aux = materials.material(raw, job.name, 0)
    return struct.pack('<3i', w*scale, h*scale, 0) + rgba.tobytes(), aux


def build(assets, jobs, args):
    if not jobs:
        raise SystemExit('Nothing eligible; not changing the overlay')
    required = sum(j.size(j.scale)+4096 for j in jobs)
    reserve = 3*1024*MIB
    if shutil.disk_usage(GAME).free < reserve + required:
        raise SystemExit('Not enough space for staging and 3 GiB reserve; reduce the budget')
    PACK.parent.mkdir(parents=True, exist_ok=True)
    if PACK.exists() and not args.replace:
        raise SystemExit('Pack exists. Use --replace to rebuild the selection, reusing matching members.')
    model = None
    entries = {}
    with tempfile.TemporaryDirectory(dir=PACK.parent) as tmp:
        output = Path(tmp)/PACK.name
        old = zipfile.ZipFile(PACK) if PACK.exists() else None
        try:
            cached = json.loads(old.read(MANIFEST))['entries'] if old else {}
            with zipfile.ZipFile(output, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=3, allowZip64=False) as archive:
                for i, job in enumerate(jobs):
                    if shutil.disk_usage(GAME).free < reserve + job.size(job.scale):
                        raise SystemExit('Stopping to keep the disk reserve')
                    name = job.name
                    raw = assets.read(name)
                    digest = hashlib.sha256(raw).hexdigest()
                    key = dict(source=digest, recipe=RECIPE, scale=job.scale, strength=args.strength)
                    border = 'wrap' if name.startswith('textures/') else 'edge'
                    if cached.get(name) == key:
                        paint, detail = old.read(name), old.read('pt/'+name)
                        origin = 'reuse pack'
                    else:
                        path = remacri.OUTPUT/name
                        try:
                            valid = (json.loads(path.with_suffix('.ftx.json').read_text()) ==
                                     dict(source=digest, recipe=remacri.RECIPE.replace('wrap', border)))
                        except (OSError, ValueError):
                            valid = False
                        if valid and path.is_file():
                            enhanced, origin = path.read_bytes(), 'reuse Remacri'
                        else:
                            if model is None:
                                model = remacri.load_model(args.weights)
                            enhanced = remacri.render(raw, job.w, job.h, 0, model, border)
                            origin = 'inference'
                        paint, detail = augment(raw, job, enhanced, args.strength)
                    if len(paint)+len(detail) != job.size(job.scale):
                        raise ValueError(f'Unexpected material size for {name}')
                    archive.writestr(name, paint)
                    archive.writestr('pt/'+name, detail)
                    entries[name] = key
                    print(f'{i+1}/{len(jobs)} {origin}: {job.scale}x {name}', flush=True)
                archive.writestr(MANIFEST, json.dumps(dict(entries=entries), sort_keys=True))
        finally:
            if old:
                old.close()
        with zipfile.ZipFile(output) as archive:
            if archive.testzip() is not None:
                raise ValueError('Staging archive failed CRC validation')
        output.replace(PACK)
    print(f'{PACK}: {PACK.stat().st_size:,} bytes. Enable with +set fs_game augmented')


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--inventory', type=Path, default=ROOT/'build/material-audit/inventory.json')
    p.add_argument('--map', action='append', help='limit to resident assets of these map boots (repeatable)')
    p.add_argument('--budget-mib', type=int, default=1536, help='uncompressed albedo plus material budget (1..1792)')
    p.add_argument('--strength', type=float, default=.7, help='fraction of the bounded learned residual (0..1)')
    p.add_argument('--limit', type=int, default=0, help='top N candidates only; 0 = full scope')
    p.add_argument('--weights', type=Path, default=remacri.WEIGHTS)
    p.add_argument('--build', action='store_true', help='publish the pack; otherwise report only')
    p.add_argument('--replace', action='store_true', help='rebuild existing pack; omitted entries will no longer be active')
    args = p.parse_args()
    if not 1 <= args.budget_mib <= 1792 or not 0 <= args.strength <= 1 or args.limit < 0:
        p.error('invalid budget, strength or limit')
    assets = Assets()
    try:
        if args.map and not set(args.map) <= set(assets.maps()):
            p.error('unknown map')
        jobs = plan(assets, json.loads(args.inventory.read_text()), set(args.map or ()), args.budget_mib*MIB, args.limit)
        if args.build:
            build(assets, jobs, args)
    finally:
        assets.close()


if __name__ == '__main__':
    main()
