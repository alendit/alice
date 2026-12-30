#!/usr/bin/env python3
"""Validate smoke-mac --surface-audit logs; report visible and off-camera materials separately."""
import argparse
from collections import Counter, defaultdict, namedtuple
import csv
import json
from zipfile import ZipFile
from pathlib import Path
import re

from alice_data import Assets, GAME, ROOT

Row = namedtuple('Row', 'route triangles area visible refined image filtered')
Shot = namedtuple('Shot', 'eye width height maps mib hits pixels rows tick flags')
ROUTES = ('bound', 'plane', 'normals', 'mesh', 'excluded', 'posed', 'miss')


def parse(text):
    """One audited frame. Never add native detail rays to lower-resolution lighting rays."""
    def one(pattern):
        matches = re.findall(pattern, text, re.M)
        if len(matches) != 1:
            raise ValueError(f'expected one {pattern.split(":")[0]} record, got {len(matches)}')
        return matches[0]

    eye, w, h = one(r'^Surface camera: ([.\d -]+), (\d+)x(\d+)$')
    maps, bounded, mib, over = one(r'^Metal relief: (\d+) maps, (\d+) bounded triangles, ([.\d]+) MiB, (\d+) over budget$')
    triangles = int(one(r'^Metal: (\d+) triangles, '))
    a, b, c, d = map(int, one(r'^Relief camera: (\d+)/(\d+) lighting rays, (\d+)/(\d+) detail rays$'))
    hits, pixels = (c, d) if d else (a, b)
    rows = []
    for line in text.splitlines():
        if not line.startswith('SURFACE '):
            continue
        _, route, n, area, seen, refined, image = line.split(maxsplit=6)
        filtered = 0  # Logs predating projected relief have no filtering counter.
        if image.startswith('filtered='):
            count, image = image.split(maxsplit=1)
            filtered = int(count.removeprefix('filtered='))
        row = Row(route, int(n), float(area), int(seen), int(refined), image.lower(), filtered)
        if (route not in ROUTES or min(row.refined, row.filtered) < 0 or row.refined + row.filtered > row.visible or
                (route != 'bound' and (row.refined or row.filtered)) or row.triangles < 0 or not row.area >= 0):
            raise ValueError(f'invalid surface row: {line}')
        rows.append(row)
    if (int(over) or sum(r.triangles for r in rows) != triangles or
            sum(r.triangles for r in rows if r.route == 'bound') != int(bounded)):
        raise ValueError('incomplete world geometry or over-budget relief atlas')
    if (not pixels or int(w)*int(h) != pixels or sum(r.visible for r in rows) != pixels or
            sum(r.refined for r in rows) != hits or any(sum(r.route == k for r in rows) != 1 for k in ('posed', 'miss'))):
        raise ValueError('incomplete or double-counted native camera rays')
    snapshots = re.findall(r'^Surface snapshot: tick (\d+), camera flags (-?\d+)$', text, re.M)
    if len(snapshots) > 1:
        raise ValueError('multiple camera snapshots')
    tick, flags = map(int, snapshots[0]) if snapshots else (None, None)
    return Shot(eye, int(w), int(h), int(maps), float(mib), hits, pixels, rows, tick, flags)


def candidates(shots, output):
    """Rank unbound plane images, weighting each view equally. The paint hint isn't an approval."""
    archive = GAME/'ultra/alice-paint.pk3'
    paint = {}
    if archive.is_file():
        with ZipFile(archive) as z:
            if 'alice-paint.json' in z.namelist():
                paint = json.loads(z.read('alice-paint.json'))['entries']
    views, score = defaultdict(list), Counter()
    for _, level, shot in shots:
        for row in shot.rows:
            if row.route == 'plane' and row.visible:
                pct = 100*row.visible/shot.pixels
                score[row.image] += pct
                views[row.image].append((pct, level))
    total = sum(score.values())
    with output.open('w', newline='') as f:
        w = csv.writer(f)
        w.writerow(['unbound plane for review', 'Ultra family if known', '% of unbound (equal views)',
                    'largest view %', 'views (map: %)'])
        for name, weight in score.most_common():
            examples = sorted(views[name], reverse=True)
            kind = paint.get(name.rsplit('.', 1)[0]+'.ftx', {}).get('kind', '-')
            w.writerow([name, kind, round(100*weight/total, 3), round(examples[0][0], 2),
                        '  '.join(f'{m}: {v:.2f}' for v, m in examples)])


def sheet(directory, shots, output):
    """Private local contact sheet; labels are before HUD, glass overlays and postprocessing."""
    from PIL import Image, ImageDraw, ImageFont
    columns = min(4, len(shots))
    width, height = 416, 309
    canvas = Image.new('RGB', (columns*width+16, 104+height*((len(shots)+columns-1)//columns)), '#101621')
    draw = ImageDraw.Draw(canvas)
    fonts = {n: ImageFont.truetype('/System/Library/Fonts/Supplemental/Arial.ttf', n) for n in (15, 17, 26)}
    cyan, amber, grey = '#66e2d4', '#ffbc68', '#78869c'
    draw.text((16, 10), 'Traced relief  /  camera coverage', font=fonts[26], fill='white')
    for i, (color, label) in enumerate(((cyan, 'Refined rays'), (amber, 'Unbound planes'), (grey, 'Other'))):
        draw.text((16+144*i, 47), label, font=fonts[17], fill=color)
    draw.text((16, 71), 'Largest unbound tile shown for review, not a defect count.', font=fonts[15], fill='#b9c9df')
    for i, (_, level, shot) in enumerate(sorted(shots, key=lambda x: x[2].hits/x[2].pixels)):
        x, y = 16+i%columns*width, 102+i//columns*height
        with Image.open(directory/(level+'.ppm')) as im:
            if im.size != (shot.width, shot.height):
                raise ValueError(f'{level}: screenshot dimensions differ from survey')
            im.thumbnail((400, 225), Image.Resampling.LANCZOS)
            canvas.paste(im, (x+(400-im.width)//2, y+28+(225-im.height)//2))
        planes = Counter()
        for r in shot.rows:
            if r.route == 'plane' and r.visible:
                planes[r.image] += r.visible
        a, b = shot.hits/shot.pixels, sum(planes.values())/shot.pixels
        draw.text((x, y), level, font=fonts[17], fill='white')
        draw.text((x+220, y), f'{a:.1%} traced', font=fonts[17], fill=cyan)
        draw.text((x+400, y), f'{b:.1%}', anchor='ra', font=fonts[17], fill=amber)
        for frac, color in [(1, grey), (a+b, amber), (a, cyan)]:
            if round(frac*400):
                draw.rectangle((x, y+257, x+round(frac*400)-1, y+262), fill=color)
        if planes:
            name, n = planes.most_common(1)[0]
            draw.text((x, y+268), f'{Path(name).stem}   {n/shot.pixels:.1%}', font=fonts[15], fill='#c4ccd9')
    canvas.save(output)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('logs', type=Path, nargs='+', help='one or more smoke-mac --surface-audit directories')
    p.add_argument('--sheet', action='store_true', help='private coverage.png contact sheet (Pillow, single directory)')
    p.add_argument('--campaign', action='store_true', help='require all installed maps in every directory')
    p.add_argument('--output', type=Path, default=ROOT/'build/coverage-audit')
    args = p.parse_args()
    if args.sheet and len(args.logs) != 1:
        p.error('--sheet takes one capture directory')
    args.output.mkdir(parents=True, exist_ok=True)
    maps = Assets().maps() if args.campaign else None
    shots = []
    for directory in args.logs:
        paths = [directory/f'{m}.log' for m in maps] if maps else sorted(directory.glob('*.log'))
        if not paths:
            p.error(f'no logs in {directory}')
        for path in paths:
            try:
                text = path.read_text(errors='replace')
                if (re.findall(r'^MAT_AUDIT world-end (\S+)', text, re.M) != [path.stem] or
                        'Metal: completed' not in text or 'ERROR:' in text):
                    raise ValueError('not a completed single-map survey')
                shots.append((directory.name, path.stem, parse(text)))
            except (OSError, ValueError) as e:
                p.error(f'{path}: {e}')
    with (args.output/'views.csv').open('w', newline='') as v, (args.output/'surfaces.csv').open('w', newline='') as t:
        views, tiles = csv.writer(v), csv.writer(t)
        views.writerow(['run', 'map', 'tick', 'camera_flags', 'eye', 'width', 'height', 'maps', 'MiB', 'pixels', 'refined',
                        'refined_pct', *ROUTES, 'largest_unbound_plane', 'its_pct'])
        tiles.writerow(['run', 'map', *Row._fields, 'visible_pct'])
        for run, level, shot in shots:
            counts, planes = Counter(), Counter()
            for row in shot.rows:
                tiles.writerow([run, level, *row, round(100*row.visible/shot.pixels, 4)])
                counts[row.route] += row.visible
                if row.visible and row.route == 'plane':
                    planes[row.image] += row.visible
            name, n = planes.most_common(1)[0] if planes else ('-', 0)
            views.writerow([run, level, shot.tick, shot.flags, shot.eye, shot.width, shot.height, shot.maps, shot.mib, shot.pixels,
                            shot.hits, round(100*shot.hits/shot.pixels, 4), *(counts[k] for k in ROUTES),
                            name, round(100*n/shot.pixels, 4)])
    print(f'{len(shots)} verified views, {len({s[1] for s in shots})} maps, {sum(not s.hits for _, _, s in shots)} zero-hit views')
    candidates(shots, args.output/'candidates.csv')
    if args.sheet:
        sheet(args.logs[0], shots, args.output/'coverage.png')
    print('Private report:', args.output)


if __name__ == '__main__':
    main()
