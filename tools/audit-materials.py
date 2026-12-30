#!/usr/bin/env python3
"""Inventory authored Alice material stacks and optionally join headless importer observations.

Uses the installed base PK3s, not an extracted copy of the user's art. Output is
private build data. A blend is evidence for review, not permission to emit light.
"""
import argparse
import csv
import json
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

from alice_data import Assets, Map, ROOT, resident


# The shipped scripts put one directive per line. Keep source locations, even
# across block comments, and don't interpret commented-out tcGen or bindings.
COMMENTS = re.compile(r'"[^"\n]*"|//[^\n]*|/\*.*?\*/', re.S)


def lines(raw):
    text = COMMENTS.sub(lambda m: m[0] if m[0].startswith('"') else ' ' + '\n' * m[0].count('\n'),
                        raw.decode('latin1'))
    for number, line in enumerate(text.splitlines(), 1):
        words = []
        for token in re.findall(r'"[^"\n]*"|[{}]|[^\s{}]+', line.lower().replace('\\', '/')):
            if token in ('{', '}'):
                if words:
                    yield number, words
                    words = []
                yield number, [token]
            else:
                words.append(token.strip('"'))
        if words:
            yield number, words


def condition(args):
    # tr_shader.c ParseShader, default Mac multitexture and r_shaderlod=1.
    if args[0] == 'shaderlod':
        return float(args[1]) < 1
    return {'mtex': True, 'no_mtex': False, '0': False, '1': True}[args[0]]


def stage(fields, location):
    images = [k for k in ('map', 'clampmap', 'animmap') if k in fields]
    if len(images) != 1:
        raise ValueError(f'{location}: expected exactly one map directive')
    source = images[0]
    frames = fields[source][-1].split()
    if source == 'animmap':
        frames = frames[1:]
    blend = fields.get('blendfunc', ['replace'])[-1]
    blend = {'gl_one gl_one': 'add', 'gl_one gl_zero': 'replace',
             'gl_src_alpha gl_one_minus_src_alpha': 'blend',
             'gl_dst_color gl_zero': 'filter', 'gl_zero gl_src_color': 'filter'}.get(blend, blend)
    return dict(line=location, image=frames[0], images=frames, frames=len(frames), blend=blend,
                rgb=fields.get('rgbgen', ['default'])[-1], alpha=fields.get('alphagen', ['default'])[-1],
                tcgen=fields.get('tcgen', ['base'])[-1], mods=fields.get('tcmod', []),
                detail='detail' in fields, cutout='alphafunc' in fields or 'alphatest' in fields,
                depth='depthwrite' in fields and 'nodepthtest' not in fields)


def definitions(raw, path):
    depth = 0
    enabled = [True]
    shader = None
    for number, (key, *args) in lines(raw):
        if key == 'if':
            enabled.append(enabled[-1] and condition(args))
        elif key == 'endif':
            if len(enabled) == 1:
                raise ValueError(f'{path}:{number}: unmatched endif')
            enabled.pop()
        elif not enabled[-1]:
            continue
        elif key == '{':
            depth += 1
            if depth == 2:
                fields, start = defaultdict(list), number
            if shader is None or depth > 2:
                raise ValueError(f'{path}:{number}: unexpected opening brace')
        elif key == '}':
            if depth == 2:
                shader['stages'].append(stage(fields, start))
            elif depth == 1:
                yield shader
                shader = None
            else:
                raise ValueError(f'{path}:{number}: unexpected closing brace')
            depth -= 1
        elif depth == 0:
            if shader is not None or args:
                raise ValueError(f'{path}:{number}: expected one shader name')
            shader = dict(name=key, source=f'{path}:{number}', properties=defaultdict(list), stages=[])
        else:
            (fields if depth == 2 else shader['properties'])[key].append(' '.join(args))
    if depth or shader or len(enabled) != 1:
        raise ValueError(f'{path}: incomplete definition')


def bindings(raw, path):
    # TIKI_ParseSetup prefixes *filename* tokens with path. Bare shader names
    # (including torchgnome_ball) are global. Preserve alternate skins.
    prefix = ''
    refs = []
    dlight = False
    for number, words in lines(raw):
        if words[0] == 'path':
            prefix = words[1].rstrip('/') + '/'
        elif words[0] == 'surface' and 'shader' in words[2:]:
            name = words[words.index('shader', 2) + 1]
            if '.' in name:
                name = prefix + name.rsplit('.', 1)[0]
            refs.append((name, dict(model=path, line=number, surface=words[1])))
        elif 'dlight' in words:
            dlight = True
    for name, ref in refs:
        yield name, dict(ref, model_has_dlight=dlight)


def inventory(assets):
    shaders, models, surfaces = {}, defaultdict(list), defaultdict(dict)
    files = [p for p in assets.entries if p.startswith('scripts/') and p.endswith('.shader')]
    # FS_ListFiles visits higher priority archives first in directory order.
    # ScanAndLoadShaderFiles reverses that list; shader hash insertion prepends.
    files.sort(key=lambda p: assets.entries[p][0].name, reverse=True)
    for path in reversed(files):
        for shader in definitions(assets.read(path), path):
            name = shader['name']
            old = shaders.get(name)
            shader['shadowed'] = old['shadowed'] + [old['source']] if old else []
            shaders[name] = shader
    scripts = sorted(p for p in assets.entries if p.endswith('.tik'))
    for path in scripts:
        for name, ref in bindings(assets.read(path), path):
            models[name].append(ref)
    for level in assets.maps():
        # Count actual BSP surface uses, not all entries in its shader table.
        for image, count in Map(assets, level).textures().items():
            surfaces[image.removesuffix('.ftx')][level] = count
    stats = dict(shader_files=len(files), definitions=len(shaders) + sum(len(s['shadowed']) for s in shaders.values()),
                 effective=len(shaders), tiki_files=len(scripts), bindings=sum(map(len, models.values())),
                 maps=len(assets.maps()), explicit_bindings=sum(len(models.get(n, [])) for n in shaders))
    for n, s in shaders.items():
        s.update(models=models.get(n, []), maps=surfaces.get(n, {}), observations=[])
    return shaders, stats


def read_log(path, level):
    text = path.read_text(errors='replace')
    if 'Metal: completed' not in text:
        raise ValueError(f'{path}: missing completed Metal frame')
    end, rows = [], []
    for line in text.splitlines():
        if not line.startswith('MAT_AUDIT '):
            continue
        _, kind, name, *args = line.lower().split()
        if kind == 'world-end':
            end.append(name)
        elif kind == 'overlay':
            rows.append((name, dict(map=level, kind=kind)))
        elif kind == 'program':
            if (not rows or rows[-1][0] != name or rows[-1][1]['kind'] == 'overlay' or
                    'program' in rows[-1][1] or len(args) != 1 or args[0] not in ('mixed', 'unlit', 'reflectance')):
                raise ValueError(f'{path}: unmatched layer program: {line}')
            rows[-1][1]['program'] = args[0]
        elif kind == 'emission':
            if not rows or rows[-1][0] != name or rows[-1][1]['kind'] not in ('posed', 'deform'):
                raise ValueError(f'{path}: unmatched emission: {line}')
            rows[-1][1]['emission'] = args[0]
        elif kind in ('world', 'posed', 'deform'):
            base, count, surfaces, defined, lit = args
            row = dict(map=level, kind=kind, base=base, textures=int(count))
            if kind == 'world':
                row.update(surfaces=int(surfaces), lightdefs=int(defined), lit=int(lit))
            rows.append((name, row))
        else:
            raise ValueError(f'{path}: unknown material event: {line}')
    if end != [level] or not any(r['kind'] == 'world' for _, r in rows):
        raise ValueError(f'{path}: need a complete single-map --material-audit log for {level}')
    if any(r['kind'] in ('posed', 'deform') and 'emission' not in r for _, r in rows):
        raise ValueError(f'{path}: incomplete posed/deform observations')
    return rows


def control(path):
    # Kept separate: the scripted spawn is not evidence for ordinary map usage.
    seen = {n: (r['textures'], r['emission']) for n, r in read_log(path, 'wchess2') if r['kind'] == 'posed'}
    if seen.get('torchgnome_ball') != (3, 'layered') or seen.get('torchgnome_ballmetal') != (1, 'none'):
        raise ValueError(f'{path}: expected layered ball and non-emitting cage')
    return 'layered ball, non-emitting cage'


def predicted_route(s):
    # Static triage only. The runner's actual decisions override this estimate.
    p, name = s['properties'], s['name']
    params = p.get('surfaceparm', [])
    if 'skyparms' in p or 'portalsky' in p or name.startswith(('models/sky/', 'ui/')):
        return 'sky/ui'
    if not s['stages'] or 'nodraw' in params:
        return 'no surface'
    first = s['stages'][0]
    sort = p.get('sort', [None])[-1]
    if not sort:
        if 'polygonoffset' in p:
            sort = 'decal'
        elif first['blend'] != 'replace':
            sort = 'seethrough' if first['depth'] else 'blend'
        else:
            sort = 'opaque'
    if sort == 'opaque' or (first['cutout'] and (sort == 'seethrough' or first['depth'])):
        return 'ray'
    if 'water' in params or (not first['cutout'] and ('/glass/' in name or 'glass_pane' in name)):
        return 'ray'
    return 'overlay'


def classify(s):
    obs = s['observations']
    ray = [o for o in obs if o['kind'] != 'overlay']
    route = 'ray' if ray else 'overlay' if obs else predicted_route(s)
    textures = [t for t in s['stages'] if t['image'] != '$lightmap']
    layers = [t for t in textures if not t['detail']]
    hints = []
    if textures and textures[0]['detail'] and layers:
        hints.append('detail-first')
        if any(o['base'] == textures[0]['image'] for o in ray):
            hints.append('detail-selected')
    if layers and layers[0]['tcgen'] == 'environment':
        hints.append('environment-first')
    if any(t['mods'] or t['frames'] > 1 or t['rgb'].startswith('wave ') for t in layers):
        hints.append('animated')
    if any(float(v) > 0 for k in ('surfacelight', 'q3map_surfacelight') for v in s['properties'].get(k, [])):
        hints.append('surface-light')
    if any(b['model_has_dlight'] for b in s['models']):
        hints.append('model-dlight')
    if any(o.get('lit') or o.get('emission') == 'constant' for o in ray):
        hints.append('constant-emission')
    independent_add = [t for t in layers[1:] if t['tcgen'] != 'environment' and
                       t['blend'] in ('add', 'gl_src_alpha gl_one', 'gl_one_minus_src_alpha gl_one')]
    if len(layers) < 2:
        signal = 'ordinary'
    elif independent_add:
        signal = 'additive'
        if any(t['image'] == '$lightmap' and t['line'] > independent_add[0]['line'] for t in s['stages']):
            hints.append('later-lightmap')
        if any(t['blend'] == 'blend' and t['line'] > independent_add[0]['line'] for t in layers):
            hints.append('alpha-cover')
    elif any(t['tcgen'] == 'environment' for t in layers):
        signal = 'environment'
    elif any(t['blend'] == 'blend' for t in layers[1:]):
        signal = 'alpha-stack'
    else:
        signal = 'other-stack'
    bound = bool(s['models'] or s['maps'] or obs)
    if (s['name'] == 'torchgnome_ball' and s['models'] and signal == 'additive' and
            [t['blend'] for t in textures] == ['replace', 'add', 'blend']):
        queue = 'lamp-control'
    elif not bound:
        queue = 'no-binding'
    elif route != 'ray':
        queue = route
    else:
        queue = signal
    s.update(route=route, observed=bool(obs), signal=signal, queue=queue, hints=hints)


def summary(shaders):
    stacks = [s for s in shaders if s['signal'] != 'ordinary']
    out = {}
    for category in sorted({s['queue'] for s in stacks}):
        rows = [s for s in stacks if s['queue'] == category]
        world = [o for s in rows for o in s['observations'] if o['kind'] == 'world']
        detail = sum(o.get('surfaces', 0) for s in rows if 'detail-selected' in s['hints']
                     for o in s['observations'] if o.get('base') in {t['image'] for t in s['stages'] if t['detail']})
        out[category] = dict(shaders=len(rows), observed=sum(s['observed'] for s in rows),
                             observed_maps=len({o['map'] for s in rows for o in s['observations']}),
                             translated=sum(any('program' in o for o in s['observations']) for s in rows),
                             translated_surfaces=sum(o['surfaces'] for o in world if 'program' in o),
                             static_detail_selected=detail,
                             tiki_bound=sum(bool(s['models']) for s in rows), bsp_bound=sum(bool(s['maps']) for s in rows),
                             **{k: sum(o[k] for o in world) for k in ('surfaces', 'lightdefs', 'lit')})
    return out


def write_review(path, shaders):
    with path.open('w', newline='') as f:
        w = csv.writer(f)
        w.writerow(('review', 'shader', 'source', 'signal', 'hints', 'stages in order', 'TIKIs', 'BSP uses',
                    'observed on', 'actual bases', 'programs', 'dynamic emission', 'static surfaces', 'LIGHTDEF', 'emitting'))
        for s in sorted(shaders, key=lambda x: (x['queue'], not x['observed'], x['name'])):
            if s['signal'] == 'ordinary' and 'detail-first' not in s['hints']:
                continue
            obs = s['observations']
            w.writerow([s['queue'], s['name'], s['source'], s['signal'], ' '.join(s['hints']),
                        ' | '.join(f"{t['blend']} {t['image']}" for t in s['stages']),
                        ' '.join(sorted({b['model'] for b in s['models']})),
                        ' '.join(f'{k}:{v}' for k, v in s['maps'].items()),
                        ' '.join(sorted({o['kind'] + ':' + o['map'] for o in obs})),
                        ' '.join(sorted({o['base'] for o in obs if 'base' in o})),
                        ' '.join(sorted({o['program'] for o in obs if 'program' in o})),
                        ' '.join(sorted({o['emission'] for o in obs if 'emission' in o})),
                        *(sum(o.get(k, 0) for o in obs) if obs else '' for k in ('surfaces', 'lightdefs', 'lit'))])


def check(report):
    errors = []
    stats = report['stacks']['additive']
    if stats['observed'] < 53 or stats['surfaces'] < 2946:
        errors.append('incomplete stock additive coverage')
    if stats['lightdefs'] != stats['lit'] or stats['lit'] != 33:
        errors.append('changed the set of emissive surfaces')
    for name, shader in report['shaders'].items():
        if 'detail-selected' in shader['hints']:
            errors.append(f'{name}: detail selected as paint')
        if shader['queue'] == 'additive':
            for row in shader['observations']:
                if row['kind'] != 'overlay' and not row.get('program'):
                    errors.append(f"{name} in {row['map']}: missing layer program")
                if row.get('lightdefs') != row.get('lit') or row.get('emission', 'none') != 'none':
                    errors.append(f"{name} in {row['map']}: unexpected source change")
    p = report['previews']
    for name, row in p.items():
        if name.startswith('models/'):
            expected = 'unlit' if name.endswith('/swirl') else 'mixed'
            if row.get('program') != expected or row['emission'] != 'none':
                errors.append(f'{name}: expected {expected} program without a new area source')
    if errors:
        raise ValueError('Material regression: ' + '; '.join(errors))


def compare(output, app=False, paint=None):
    # Use the same bounded runner and isolated profile as the map sweep, never
    # an interactive save. Do not mix staged model sightings into map counts.
    from PIL import Image, ImageDraw
    cases = [('lamp_wall02', 'Wall lamp', 185, ['models/obj/lamp_wall02/skin01']),
             ('lamp_face02', 'Face lamp', 167, ['models/lamp_face02/skin01', 'models/lamp_face02/swirl']),
             ('w_ragebox', 'Rage Box', 65, ['models/weapons/ragebox/skin01'])]
    result = {}
    sheet = Image.new('RGB', (640, 38 + 298*len(cases)), '#171b22')
    draw = ImageDraw.Draw(sheet)
    for i, (model, label, top, expected) in enumerate(cases):
        for j, (mode, title) in enumerate(((0, 'Native Metal stages'), (10, 'Path traced'))):
            cmd = [sys.executable, ROOT/'tools/smoke-mac.py', '--metal', str(mode), '--map', 'wchess2',
                   '--frames', '144', '--material-preview', model]
            if app:
                cmd.append('--app')
            if mode:
                cmd.append('--material-audit')
                if paint:
                    cmd.append('--'+paint)
            subprocess.run(cmd, check=True)
            suffix = '-material-audit' if mode else ''
            prefix = 'app-' if app else ''
            mod = '-'+paint if mode and paint else ''
            folder = ROOT/'build'/f'smoke-{prefix}{mode}{suffix}-preview-{model}{mod}'
            if mode:
                seen = {n: o for n, o in read_log(folder/'wchess2.log', 'wchess2') if o['kind'] == 'posed'}
                for name in expected:
                    if name not in seen:
                        raise ValueError(f'{model}: missing preview shader {name}')
                    result[name] = seen[name]
            with Image.open(folder/'wchess2.ppm') as image:
                if image.size != (640, 480):
                    raise ValueError('preview needs the default 640x480 drawable')
                crop = image.crop((176, top, 464, top+258))
                x, y = 16 + 320*j, 38 + 298*i
                if i == 0:
                    draw.text((x, 10), title, fill='white', font_size=17)
                draw.text((x, y), label, fill='#b4cfe4', font_size=14)
                sheet.paste(crop, (x, y+24))
    sheet.save(output/'comparison.png')
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--logs', type=Path, help='directory from smoke-mac.py --material-audit --all')
    parser.add_argument('--control', type=Path, help='separate --torch --material-audit wchess2.log')
    parser.add_argument('--compare', action='store_true', help='also run six serial fixed-pose captures (Mac, Pillow)')
    parser.add_argument('--check', action='store_true', help='verify stock coverage, emission and posed material programs')
    overlay = parser.add_mutually_exclusive_group()
    for mod in ('augmented', 'reconstructed', 'ultra'):
        overlay.add_argument('--'+mod, dest='paint', action='store_const', const=mod,
                             help=f'compare {mod} paths to stock native stages')
    parser.add_argument('--app', action='store_true', help='capture previews with build/Alice.app')
    parser.add_argument('--output', type=Path, default=ROOT/'build'/'material-audit')
    args = parser.parse_args()
    if args.check and not (args.logs and args.control and args.compare):
        parser.error('--check requires --logs, --control and --compare')
    if (args.app or args.paint) and not args.compare:
        parser.error('--app and paint overlays require --compare')
    assets = Assets()
    try:
        shaders, stats = inventory(assets)
        levels = assets.maps()
    finally:
        assets.close()
    if args.logs:
        for level in levels:
            for name, obs in read_log(args.logs / (level + '.log'), level):
                if name not in shaders:
                    raise ValueError(f'{level}: observed explicit shader {name!r} absent from scripts')
                shaders[name]['observations'].append(obs)
        stats['observed_maps'] = len(levels)
    if args.control:
        stats['control'] = control(args.control)
    for s in shaders.values():
        classify(s)
    totals = summary(shaders.values())
    args.output.mkdir(parents=True, exist_ok=True)
    report = dict(coverage=stats, stacks=totals, shaders=shaders)
    if args.logs:
        report['resident'] = {level: resident(args.logs/(level + '.log')) for level in levels}
        report['microtextures'] = {level: sorted({line.split(' ', 2)[1] for line in
            (args.logs/(level + '.log')).read_text(errors='replace').splitlines() if line.startswith('MAT_MICRO ')})
            for level in levels}
    if args.compare:
        report['previews'] = compare(args.output, args.app, args.paint)
    (args.output/'inventory.json').write_text(json.dumps(report, sort_keys=True) + '\n')
    write_review(args.output/'review.csv', shaders.values())
    print(json.dumps({k: v for k, v in report.items() if k not in ('shaders', 'resident', 'microtextures')}, indent=2))
    print('Private inventory and review:', args.output)
    if args.check:
        check(report)
        print('PASS stock material coverage, source separation and posed shader bindings')


if __name__ == '__main__':
    main()
