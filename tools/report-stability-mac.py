#!/usr/bin/env python3
"""Score private Metal stability runs against same-tick 8 spp, no-history captures."""
import argparse
import re
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw


# The image contains HUD at the outside edges. All patches are interior,
# in 640x480 pixel coordinates. Unlike a rotational pan, parallax and a
# moving target are intentional. Never subtract consecutive images here.
REGIONS = {
    'sideways mirror': (range(3, 11), (25, 144, 278, 336)),
    'moving reflection': (range(12, 23), (25, 144, 278, 336)),
    'uncovered wall': ([17], (425, 110, 532, 354)),
    'light on': ([25], (390, 135, 600, 345)),
    'light off': ([32], (390, 135, 600, 345)),
}


def frame(folder, tick):
    name = f'wchess2-pan-{tick:02}.ppm' if tick < 39 else 'wchess2.ppm'
    with Image.open(folder / name) as im:
        if im.size != (640, 480) or im.mode != 'RGB':
            raise ValueError(f'Unexpected image format {folder / name}')
        return im.copy()


def check_audit(folder):
    text = (folder / 'wchess2.log').read_text(errors='replace')
    audit = [tuple(map(int, row)) for row in re.findall(
        r'Reconstruction: frame (\d+), virtual (\d+)/(\d+) \(posed (\d+)\), light resets (\d+), '
        r'cells (\d+), paths (\d+), extra (\d+), repaired (\d+), shadow changes (\d+)', text)]
    if len(audit) != 40 or any(b[0] != a[0]+1 for a, b in zip(audit, audit[1:])):
        raise ValueError('Need a complete, uncut 40-frame reconstructed fixture')
    if not all(0 < used <= traced and 0 < posed <= used for _, used, traced, posed, *_ in audit):
        raise ValueError('Missing secondary motion or invalid hit counts')
    if not all(audit[i][4] and not any(audit[i][5:7]) for i in (25, 32)):
        raise ValueError('Stale cells or missing anti-lag at the light step')
    if not all(audit[17][7:10]) or not all(audit[10][5:7]):
        raise ValueError('Missing adaptive paths, repair, shadow detection or indirect reuse')


def compare(folders, output):
    check_audit(folders[1])
    print('RGB MAE vs same-tick 8 spp without history (0-255), lower is better')
    print('                      prior   current')
    failed = []
    for name, (ticks, box) in REGIONS.items():
        errors = []
        for t in ticks:
            a, b, goal = (np.asarray(frame(f, t).crop(box), np.float32) for f in folders)
            errors.append([np.abs(x-goal).mean() for x in (a, b)])
        old, new = np.mean(errors, axis=0)
        print(f'{name:20s} {old:6.2f} {new:8.2f}')
        # Allow sampling variation and differing GPUs. The fixture has large
        # motion/light signals: matching a blank or frozen image must fail.
        if new > .8*old or new > 12:
            failed.append(name)
    if output:
        sheet = Image.new('RGB', (3*322, 3*240+28), '#18222c')
        draw = ImageDraw.Draw(sheet)
        for i, (folder, title) in enumerate(zip(folders, ('Prior', 'Reconstructed', '8 spp, no history'))):
            draw.text((i*322+8, 7), title, fill='white')
            for j, t in enumerate((9, 17, 25)):
                image = frame(folder, t).resize((320, 240), Image.Resampling.LANCZOS)
                sheet.paste(image, (i*322, 28+j*240))
        output.parent.mkdir(exist_ok=True, parents=True)
        sheet.save(output)
        print('Sideways / reflected motion + reveal / lamp on:', output)
    if failed:
        raise SystemExit('Motion or lighting regression: ' + ', '.join(failed))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--prefix', default='build/smoke-app-10', help='use build/smoke-10 for development runs')
    p.add_argument('--variant', default='', help='suffix after stability, e.g. --variant=-light-wonderland-relief-traced')
    p.add_argument('--output', type=Path, help='optional private comparison sheet')
    args = p.parse_args()
    suffix = '-stability' + args.variant
    compare([Path(args.prefix + tag) for tag in ('-legacy' + suffix, suffix, suffix + '-8spp-no-history')],
            args.output)


if __name__ == '__main__':
    main()
