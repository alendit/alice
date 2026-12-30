"""Decisions for stock-resident FTXs the cheaper paint plan did not select."""
from collections import defaultdict
import re
import struct

import augment as a


# Direct BSP paint with no scripted base observations. The only other references
# are the unused test/glass01..03 environment stages. A live conflict still wins.
DIRECT = {'textures/flat/cla_red.ftx'}
DATA = {
    'models/fx/fx_caps/cap01.ftx': 'effect cap shared across actors, not a skin',
    'models/fx/waterfall_face/skin02.ftx': 'waterfall effect, no verified solid stage',
    'models/sky/checkalpha.ftx': 'scrolling chess-sky coverage mask',
    'textures/effects/starfield_03.ftx': 'starshooter backdrop, not a lit wall',
    **{f'models/sky/timepieces/clockworks/skin0{i}.ftx': 'clockwork sky prop, no verified solid stage'
       for i in (1, 2, 3)},
    'textures/common/pathguide01.ftx': 'red-only path guide, not surface colour',
    'textures/common/gray-01fade.ftx': 'authored fade ramp',
    'textures/special/mcloud9.ftx': 'cloud layer, not a solid surface',
    'textures/glass/camstained.ftx': 'unresolved stained-glass overlay',
}


def stage_conflict(shader, stage, name):
    """An FTX is global. One *live* non-paint use overrides a base use."""
    if shader['route'] != 'ray' or stage['detail']:
        return 'overlay, sky or detail layer'
    if stage['tcgen'] != 'base':
        return 'non-base texture coordinates'
    if stage['frames'] > 1 or stage['rgb'].startswith('wave '):
        return 'animated stage'
    if any(not mod.startswith(('scale ', 'scroll ')) for mod in stage['mods']):
        return 'distorted stage coordinates'
    if stage['blend'] not in ('replace', 'filter', 'blend'):
        return 'additive or special blend'
    bases = [o for o in shader['observations'] if 'base' in o and a.ftx(o['base']) == name]
    if not bases:
        return 'secondary layer, not observed base'
    if any(o.get('lit') or o.get('emission', 'none') != 'none' or o.get('program') == 'unlit' for o in bases):
        return 'emissive or unlit base'
    return None


def decide(name, raw, sizes, stages):
    if len(name)+3 >= 64 or not re.fullmatch(r'(?:textures|models)/(?:[a-z0-9_+ -]+/)*[a-z0-9_+ -][a-z0-9_.+ -]*\.ftx', name):
        return 'unsafe or long game path'
    w, h, alpha = struct.unpack_from('<3i', raw)
    if alpha not in (0, 1) or len(raw) != 12+4*w*h or min(w, h) <= 0:
        raise ValueError(f'{name}: invalid stock FTX')
    if max(w, h) > 512:
        return '4x would exceed 2048 paint / 512 response limits'
    if sizes != {(w, h)} or w & (w-1) or h & (h-1):
        return 'renderer resamples stock dimensions before upload'
    if raw[12:16]*(w*h) == raw[12:]:
        return 'constant swatch'
    if name in DATA:
        return DATA[name]
    live = [(s, t) for s, t in stages if s['observations']]
    if stages and not live and name not in DIRECT:
        return 'only scripted references, no confirmed base: ' + stages[0][0]['name']
    for s, t in live:
        reason = stage_conflict(s, t, name)
        if reason:
            return f"{reason}: {s['name']}"
    return None


def world_only(assets, stock):
    """Explain direct BSP matches absent from the *entire* ray inventory.

    A shader name matching an FTX is not evidence that the game actually
    sampled it as paint. Report separately; don't silently turn it into one.
    """
    resident = {a.ftx(r['image']) for rows in stock['resident'].values() for r in rows}
    shaders = {a.ftx(s['name']): s for s in stock['shaders'].values()}
    found = defaultdict(list)
    for level in sorted(stock['resident']):
        bsp = a.Map(assets, level)
        first, count = struct.unpack_from('<ii', bsp.lumps[13], 24)
        faces = struct.iter_unpack('<12i12f2if', bsp.lumps[3])
        names = {bsp.shaders[f[0]]+'.ftx' for i, f in enumerate(faces) if first <= i < first+count and f[2] != 4}
        for name in (names & assets.entries.keys()) - resident:
            found[name].append(level)
    for name in sorted(found):
        route = shaders.get(name, {}).get('route', 'no script')
        yield name, f'{route}; no observed ray texture binding ({", ".join(found[name])})'


def review(assets, stock, approved):
    """Return additions and named exceptions; never promote an arbitrary ZIP member."""
    sizes, stages = defaultdict(set), defaultdict(list)
    for rows in stock['resident'].values():
        for row in rows:
            name = a.ftx(row['image'])
            if name not in approved and name in assets.entries:
                sizes[name].add((row['w'], row['h']))
    for shader in stock['shaders'].values():
        for stage in shader['stages']:
            for image in stage['images']:
                stages[a.ftx(image)].append((shader, stage))
    added, exceptions = set(), {}
    for name in sorted(sizes):
        reason = decide(name, assets.read(name), sizes[name], stages[name])
        if reason:
            exceptions[name] = reason
        else:
            added.add(name)
    return added, exceptions
