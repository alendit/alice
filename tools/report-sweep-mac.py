#!/usr/bin/env python3
"""Measure same-surface instability during the hidden --sweep pan (not the cut or hold)."""
import argparse
import re
from pathlib import Path

import numpy as np
from PIL import Image

# Static patches in the first 1280x720 view. Exclude actors, the HUD, scrolling
# sky, liquid and silhouettes. Test translation-free views only: a homography
# can map every depth under rotation, but not under camera translation.
PATCHES = {
    'wchess2': {'wall': (232, 161, 467, 414), 'floor': (708, 461, 805, 540),
                'brick': (981, 117, 1108, 460)},
    'wforest': {'bank': (53, 465, 208, 530), 'floor': (715, 453, 918, 652),
                'rock': (965, 60, 1100, 495)},
    'hatter1': {'left': (145, 189, 442, 490), 'right': (851, 199, 1100, 500)},
    'fortress1': {'wall': (858, 61, 1019, 464), 'floor': (460, 603, 555, 704)},
}


# Separate opt-in 1080p run, gvillage tick 1240. The lamp crops include
# animated light effects and silhouettes: report apparent changes, not a pure
# noise estimate. Use the same-motion wall and plank as stationary controls.
VILLAGE = {'leftLamp': (850, 565, 945, 662), 'rightLamp': (1020, 537, 1170, 662),
           'wall': (1330, 180, 1580, 755), 'plank': (590, 280, 1130, 383)}


def measure(folder, name):
    log = (folder / (name + '.log')).read_text()
    cameras = np.array([list(map(float, s.split())) for s in re.findall(r'Sweep camera: (.+)', log)])
    if cameras.shape != (20, 19) or np.any(np.ptp(cameras[:12, :3], axis=0) > .001):
        raise ValueError(f'{name}: expected a complete sweep with a fixed camera center')
    vp = cameras[:12, 3:].reshape(-1, 4, 4).transpose(0, 2, 1)
    width, height = (1920, 1080) if name == 'gvillage' else (1280, 720)
    # PPM rows run top-down. PIL transform evaluates inverse maps at pixel
    # centers. Use edge coordinates [0, width] and the GL clip-space far plane.
    ndc = np.array([[2/width, 0, -1], [0, -2/height, 1], [0, 0, 1]])
    rays = np.linalg.inv(vp[0]) @ ndc[[0, 1, 2, 2]]
    patches = VILLAGE if name == 'gvillage' else PATCHES[name]
    pixels = {key: [] for key in patches}
    for tick, view in enumerate(vp):
        transform = np.linalg.inv(ndc) @ view[[0, 1, 3]] @ rays
        with Image.open(folder / f'{name}-pan-{tick:02}.ppm') as image:
            if image.size != (width, height):
                raise ValueError(f'{name} needs {width}x{height} for the fixed patches')
            for key, (x, y, right, bottom) in patches.items():
                m = transform @ [[1, 0, x], [0, 1, y], [0, 0, 1]]
                tile = image.transform((right-x, bottom-y), Image.Transform.PERSPECTIVE,
                                       (m / m[2, 2]).ravel()[:8], Image.Resampling.BICUBIC)
                pixels[key].append(np.asarray(tile, dtype=np.float32))
    for key, frames in pixels.items():
        # Also report the aligned temporal mean's spatial contrast to detect
        # trivial reductions obtained by blurring the actual surface texture.
        change = np.abs(np.diff(frames, axis=0))
        avg = np.mean(frames, axis=0)
        contrast = np.mean([np.abs(np.diff(avg, axis=k)).mean() for k in (0, 1)])
        yield f'{name}/{key}', [change.mean(), np.percentile(change, 99), contrast, avg.mean()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folders', nargs='+', type=Path, help='build/smoke-*-sweep directories')
    parser.add_argument('--map', choices=[*PATCHES, 'gvillage'], action='append',
                        help='gvillage requires --resolution 5 --frames 1240; default: the four 720p scenes')
    args = parser.parse_args()
    for folder in args.folders:
        print(folder, '  (8-bit RGB, 11 aligned frame pairs)')
        print('patch                  MAE     p99    edge    mean')
        rows = []
        for name in args.map or PATCHES:
            for patch, metrics in measure(folder, name):
                print(f'{patch:19}', ''.join(f'{v:7.2f}' for v in metrics))
                rows.append(metrics)
        print('patch mean         ', ''.join(f'{v:7.2f}' for v in np.mean(rows, axis=0)))


if __name__ == '__main__':
    main()
