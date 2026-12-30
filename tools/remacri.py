#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = ["torch>=2.6", "numpy", "pillow>=10.1", "spandrel==0.4.2"]
# ///
"""Offline Remacri 4x texture planning and optional overrides. Enable with +set fs_game remacri."""
import argparse
from collections import Counter
import os
import hashlib
import json
from pathlib import Path
import re
import shutil
import struct
import tempfile

from alice_data import Assets, GAME, Map

# Verify the local 4x_foolhardy_Remacri checkpoint before loading it.
SHA = 'e1a73bd89c2da1ae494774746398689048b5a892bd9653e146713f9df8bca86a'
# Honor existing installations, but don't depend on another project's cache.
_default = GAME.parent / 'models/remacri.pth'
_legacy = Path.home() / 'Library/Caches/openregent/upscale/models/remacri.pth'
WEIGHTS = Path(os.environ.get('ALICE_REMACRI_WEIGHTS') or (
    _legacy if _legacy.is_file() and not _default.exists() else _default)).expanduser()
TILE, PAD = 192, 24
RECIPE = f'remacri4-{SHA}-wrap{PAD}-tile{TILE}-alpha-bicubic-v1'
OUTPUT = GAME / 'remacri'


def load_model(path):
    import spandrel
    import torch
    if hashlib.sha256(path.read_bytes()).hexdigest() != SHA:
        raise ValueError(f'Unexpected Remacri weights: {path}')
    model = spandrel.ModelLoader().load_from_file(str(path)).eval()
    if model.scale != 4:
        raise ValueError('Expected 4x Remacri')
    if torch.backends.mps.is_available():
        model.to('mps')
        if model.supports_half:
            model.half()
    print('Remacri 4x', model.device, model.dtype, flush=True)
    return model


def render(raw, w, h, alpha, model, border):
    import numpy as np
    from PIL import Image
    import torch
    rgba = np.frombuffer(raw, np.uint8, offset=12).reshape(h, w, 4)
    # Filter RGB only. Tiles have a wrapped context halo, cropped before stitching.
    src = np.pad(rgba[:, :, :3], ((PAD, PAD), (PAD, PAD), (0, 0)), mode=border)
    out = np.empty((h*4, w*4, 4), dtype=np.uint8)
    with torch.inference_mode():
        for y in range(0, h, TILE):
            for x in range(0, w, TILE):
                a, b = min(y+TILE, h), min(x+TILE, w)
                patch = src[y:a+2*PAD, x:b+2*PAD]
                rgb = torch.from_numpy(patch).permute(2, 0, 1).unsqueeze(0)/255
                pred = model.model(rgb.to(device=model.device, dtype=model.dtype))
                inner = pred[0, :, PAD*4:-PAD*4, PAD*4:-PAD*4]
                pixels = inner.clamp(0, 1).mul(255).round().byte().permute(1, 2, 0).cpu().numpy()
                out[4*y:4*a, 4*x:4*b, :3] = pixels
    # Do not let a color model hallucinate transparency or change the alpha flag.
    if alpha:
        mask = Image.fromarray(np.pad(rgba[:, :, 3], 2, mode=border))
        out[:, :, 3] = np.asarray(mask.resize(((w+4)*4, (h+4)*4), Image.Resampling.BICUBIC))[8:-8,8:-8]
    else:
        out[:, :, 3] = 255
    return struct.pack('<3i', w*4, h*4, alpha) + out.tobytes()


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(data)
    Path(f.name).replace(path)


SCOPES = {'world': ('textures/',), 'models': ('models/',), 'sprites': ('sprites/',),
          'art': ('textures/', 'models/'), 'all': ('textures/', 'models/', 'sprites/')}


def plan(assets, args):
    counts = Counter()
    for level in ([args.map] if args.scope == 'map' else assets.maps()):
        counts.update(Map(assets,level).textures())
    selected = 0
    for name in sorted(assets.entries, key=lambda n: (-counts[n], n)):
        if not re.fullmatch(r'(?:textures|sprites|models)/(?:[a-z0-9_+ -]+/)*[a-z0-9_+ -][a-z0-9_.+ -]*\.ftx', name):
            continue
        if args.scope in SCOPES:
            if not name.startswith(SCOPES[args.scope]):
                continue
        elif not counts[name]:
            continue
        if args.match.lower() not in name:
            continue
        raw = assets.read(name)
        w, h, alpha = struct.unpack_from('<3i', raw)
        if min(w,h) <= 0 or max(w,h)>1024 or len(raw) != 12+w*h*4 or alpha not in (0,1):
            raise ValueError(f'Unsupported FTX: {name}')
        border = 'wrap' if name.startswith('textures/') else 'edge'
        path = OUTPUT/name
        meta = path.with_suffix('.ftx.json')
        key = dict(recipe=RECIPE.replace('wrap',border), source=hashlib.sha256(raw).hexdigest())
        size = 12+w*h*64
        try:
            hit = path.stat().st_size == size and json.loads(meta.read_text()) == key
        except (OSError, ValueError):
            hit = False
        yield name, w, h, alpha, border, key, size, hit, counts[name]
        selected += 1
        if selected == args.limit:
            return


def main():
    assets = Assets()
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--map', default='gvillage', choices=assets.maps())
    p.add_argument('--scope', default='map', choices=['map','maps',*SCOPES],
                   help='map/maps: direct references; world: all textures/; art: world+models; all: also sprites')
    p.add_argument('--match', default='', help='substring of texture path')
    p.add_argument('--weights', type=Path, default=WEIGHTS)
    p.add_argument('--limit', type=int, default=1, help='top N references including hits; 0 = full scope')
    p.add_argument('--dry-run', action='store_true')
    p.add_argument('--estimate', action='store_true', help='entire scope, summary only, no writes or model')
    p.add_argument('--reserve-gib', type=float, default=3, help='space to keep free (minimum 1 GiB)')
    args = p.parse_args()
    if args.limit < 0 or not 1 <= args.reserve_gib <= 100000:
        p.error('invalid limit or free space reserve')
    if args.estimate:
        args.limit = 0
    jobs = list(plan(assets,args))
    total = sum(row[6] for row in jobs)
    extra = sum(row[6] for row in jobs if not row[7])
    remaining = sum(not row[7] for row in jobs)
    print(f'{args.scope}: {len(jobs)} FTXs ({remaining} new), {total:,} bytes output; '
          f'{extra:,} bytes additional ({extra/1e9:.3f} GB / {extra/2**30:.3f} GiB) before filesystem overhead')
    # Charge all missing outputs in the free-space check. Even if identical
    # inputs normally share storage, another volume can require separate copies.
    reserve = args.reserve_gib*2**30
    required = reserve + extra + remaining*16384
    rendered = {(key['source'], border): OUTPUT/name
                for name,_,_,_,border,key,_,hit,_ in jobs if hit}
    if args.estimate:
        for category in ('textures', 'models', 'sprites'):
            entries = [r for r in jobs if r[0].startswith(category + '/')]
            if entries:
                missing = [r[6] for r in entries if not r[7]]
                print(f'  {category}: {len(entries)} assets; {len(missing)} new; {sum(missing):,} additional bytes')
        unique = {(key['source'],border): size for _,_,_,_,border,key,size,hit,_ in jobs
                  if not hit and (key['source'],border) not in rendered}
        print(f'{len(unique)} unique new images; {sum(unique.values()):,} bytes additional if duplicates are linked')
        if remaining:
            print(f'Conservative free space required: {required/1e9:.3f} GB '
                  f'(includes metadata allowance and {args.reserve_gib:g} GiB reserve)')
        assets.close()
        return
    if not args.dry_run and extra and shutil.disk_usage(GAME).free < required:
        raise SystemExit('Not enough space for this set plus reserve; reduce --limit or --scope')
    model = None
    for name,w,h,alpha,border,key,size,hit,uses in jobs:
        path = OUTPUT/name
        print('cached' if hit else 'generate',name,f'{w}x{h} -> {4*w}x{4*h}',uses,'surfaces',flush=True)
        if args.dry_run:
            continue
        token = (key['source'],border)
        if not hit:
            if shutil.disk_usage(GAME).free < size + reserve:
                raise SystemExit('Stopping to keep the disk reserve')
            # Atomically publish duplicates without a second inference. Cache
            # replacements always use rename, never mutate shared data in place.
            if token in rendered:
                path.parent.mkdir(parents=True,exist_ok=True)
                with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
                    temp = Path(tmp)/'copy'
                    try:
                        os.link(rendered[token],temp)
                    except OSError:
                        shutil.copyfile(rendered[token],temp)
                    temp.replace(path)
            else:
                if model is None:
                    model = load_model(args.weights)
                write(path,render(assets.read(name),w,h,alpha,model,border))
            write(path.with_suffix('.ftx.json'),json.dumps(key,sort_keys=True).encode())
        rendered[token] = path
    assets.close()


if __name__ == '__main__':
    main()
