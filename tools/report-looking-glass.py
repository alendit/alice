#!/usr/bin/env python3
"""Lay out ungraded packaged Mac captures from docs/mac-looking-glass.md; private output only."""
import argparse
from pathlib import Path
import re

from PIL import Image, ImageDraw, ImageFont

BUILD = Path(__file__).resolve().parents[1] / 'build'
OUT = BUILD / 'looking-glass'
PREFIX = 'smoke-app-10-ultra-geo-ultra'


def capture(name, scene, size):
    path = BUILD / f'{PREFIX}-{name}-proof' / scene
    log = path.with_suffix('.log').read_text(errors='replace')
    if f'Path bake check: 0/{size[0]*size[1]} pixels changed' not in log:
        raise ValueError(f'No matching lightmap proof for {path}')
    with Image.open(path.with_suffix('.ppm')) as im:
        if im.size != size or im.mode != 'RGB':
            raise ValueError(f'Unexpected format for {path}')
        return im.copy()


def sheet(name, title, labels, columns, caption):
    w, h = columns[0][0].size
    gap = 12
    bottom = 88 + (gap+h)*len(columns[0])
    output = Image.new('RGB', (gap+(w+gap)*len(columns), bottom+35), '#10141b')
    draw = ImageDraw.Draw(output)
    def text(x, y, value, pt, color):
        font = ImageFont.truetype('/System/Library/Fonts/Supplemental/Arial.ttf', pt)
        draw.text((x, y), value, font=font, fill=color)
    text(gap, 12, title, 26, '#ffdc9c')
    for i, (label, images) in enumerate(zip(labels, columns)):
        x = gap+i*(w+gap)
        text(x, 54, label, 20, '#ededef')
        for j, im in enumerate(images):
            output.paste(im, (x, 88+j*(gap+h)))
    text(gap, bottom+2, caption, 16, '#b7c8db')
    output.save(OUT / name)
    print(OUT / name)


def campaign():
    """Require every stock map to bind eligible faces; out-of-view faces need not be hit."""
    from alice_data import Assets
    path = BUILD / f'{PREFIX}-balanced-light-wonderland-relief-traced-proof'
    maps = Assets().maps()
    sizes, hits, draws = [], 0, 0
    for name in maps:
        text = (path / f'{name}.log').read_text(errors='replace')
        match = re.search(r'Metal relief: (\d+) maps, (\d+) bounded triangles, ([.\d]+) MiB, (\d+) over budget', text)
        if not match or not int(match[1]) or not int(match[2]) or int(match[4]):
            raise ValueError(f'{name}: missing, unbound or over-budget surface library')
        sizes.append((float(match[3]), name))
        proofs = re.findall(r'Path bake check: (\d+)/(\d+) pixels changed', text)
        if proofs != [('0', '307200')]:
            raise ValueError(f'{name}: expected exact 640x480 replay, got {proofs}')
        hits += sum(map(int, re.findall(r'Relief audit: (\d+) intersections', text)))
        for bad, n in re.findall(r'Fixture PDF: (\d+) mismatches / (\d+) draws', text):
            if int(bad):
                raise ValueError(f'{name}: fixture probability mismatch')
            draws += int(n)
    if not hits or not draws:
        raise ValueError('Missing actual relief or fixture sampling counters')
    size, name = max(sizes)
    print(f'{len(maps)} maps with relief and identical replays. Peak: {size:g} MiB ({name}).')
    print(f'{hits:,} refined ray hits, 0 probability mismatches in {draws:,} fixture draws.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--campaign', action='store_true', help='audit all map logs instead of making sheets')
    if parser.parse_args().campaign:
        campaign()
        return
    OUT.mkdir(exist_ok=True)
    views = []
    for look in ('light-original-relief-original', 'light-wonderland-relief-traced'):
        views.append([capture(look+'-torch', 'wchess2', (640, 480)), capture(look, 'hedge2', (640, 480))])
    sheet('lighting.png', 'Looking Glass   /   White Chess and the garden gate',
          ['Original path tracing', 'Looking Glass + traced relief'], views,
          'Packaged game   /   640 x 480   /   Ultra geometry and paint   /   frame 144   /   original pixels, no grading')
    views = []
    for tier in ('original', 'normals', 'traced'):
        im = capture('native-light-wonderland-relief-'+tier, 'wchess2', (1280, 720))
        # An oblique wall and a front-facing lamp. Nearest-neighbor only; no sharpening.
        views.append([im.crop(box).resize((488, 428), Image.Resampling.NEAREST)
                      for box in ((211, 176, 455, 390), (593, 196, 837, 410))])
    sheet('stone.png', 'White Chess   /   same light, same wall, three surfaces',
          ['Original Ultra material', 'Reconstructed normals', 'Traced height field'], views,
          'Looking Glass   /   1280 x 720 native lighting   /   frame 96   /   matched 2x crops, no smoothing')


if __name__ == '__main__':
    main()
