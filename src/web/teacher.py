# /// script
# requires-python = ">=3.11"
# dependencies = ["torch>=2.6", "numpy", "pillow>=10.1", "spandrel==0.4.2"]
# ///
"""Make local Remacri training pairs from the owner's original game. Never deploy these."""
import argparse
import hashlib
import json
from pathlib import Path
import random
import struct
import sys
import time

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
import remacri
from alice_data import Assets

CACHE = ROOT / 'build' / 'sr-pairs'
SIDE = 96
# The comparison panel, including variants of the same art, is not training data.
HOLDOUT = ('models/alice/', 'cave_08', 'gry_wood', 'rock_wall1', 'brick1_2',
           'bookcase', 'clockface', 'sign_poppy')


def candidates(assets):
    seen = set()
    names = sorted(k for k in assets.entries if k.startswith(('textures/', 'models/'))
                   and k.endswith('.ftx'))
    # Visit reserved families first to exclude identical pixels under different names.
    rng = random.Random(2026)
    rng.shuffle(names)

    def reserved(k):
        return any(s in k for s in HOLDOUT)

    for key in sorted(names, key=lambda k: not reserved(k)):
        raw = assets.read(key)
        w, h, alpha = struct.unpack_from('<3I', raw)
        if len(raw) != 12 + w*h*4:
            raise ValueError(key)
        rgba = np.frombuffer(raw, np.uint8, offset=12).reshape(h, w, 4)
        rgb = rgba[:, :, :3]
        digest = hashlib.sha256(rgb.tobytes()).hexdigest()
        if digest in seen:
            continue
        seen.add(digest)
        if reserved(key) or alpha or min(w, h) < 64 or rgba[:, :, 3].min() < 255:
            continue
        if rgb.std(axis=(0, 1)).max() < 4:
            continue
        yield key, digest, rgba, rng.randrange(max(w-SIDE+1, 1)), rng.randrange(max(h-SIDE+1, 1))


def prepare(count, weights):
    if count <= 32:
        raise ValueError('Need more than the 32 validation images')
    CACHE.mkdir(parents=True, exist_ok=True)
    assets = Assets()
    net = None
    t0 = time.monotonic()
    records = []
    pad = remacri.PAD
    for key, digest, rgba, x, y in candidates(assets):
        border = 'wrap' if key.startswith('textures/') else 'edge'
        record = dict(key=key, rgb=digest, x=x, y=y, size=SIDE, border=border, recipe=remacri.RECIPE)
        name = hashlib.sha256(json.dumps(record, sort_keys=True).encode()).hexdigest() + '.npz'
        path = CACHE / name
        if not path.exists():
            if net is None:
                net = remacri.load_model(weights)
            # Include real neighbors around the entire crop; never use the artificial
            # boundary of a random patch as a training target.
            n = SIDE + pad*2
            src = np.pad(rgba, ((pad, n), (pad, n), (0, 0)), mode=border)[y:y+n, x:x+n]
            raw = struct.pack('<3I', n, n, 0) + src.tobytes()
            out = remacri.render(raw, n, n, 0, net, border)
            target = np.frombuffer(out, np.uint8, offset=12).reshape(n*4, n*4, 4)
            with path.with_suffix('.tmp').open('wb') as f:
                np.savez(f, lr=src[pad:-pad, pad:-pad, :3], hr=target[4*pad:-4*pad, 4*pad:-4*pad, :3])
            path.with_suffix('.tmp').replace(path)
        records.append(dict(path=name, **record))
        i = len(records)
        if i % 16 == 0 or i in (1, 4, count):
            print(f'{i}/{count} pairs in {time.monotonic()-t0:.1f}s', flush=True)
        if i == count:
            break
    assets.close()
    if len(records) != count:
        raise ValueError('Not enough distinct opaque textures')
    remacri.write(CACHE / 'index.json', json.dumps(records, indent=2).encode())


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--count', type=int, default=416)
    p.add_argument('--weights', type=Path, default=remacri.WEIGHTS)
    args = p.parse_args()
    prepare(args.count, args.weights)
