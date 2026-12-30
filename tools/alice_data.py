#!/usr/bin/env python3
"""Read the original FAKK v42 map lighting inventory and rank referenced textures."""
import argparse
import collections
import json
from pathlib import Path
import struct
import zipfile

ROOT = Path(__file__).resolve().parents[1]
GAME = ROOT / 'build/game'


class Assets:
    """PK3 index in engine priority order. Never unpack arbitrary paths."""
    def __init__(self):
        self.entries = {}
        self.archives = {}
        for path in sorted((GAME/'base').glob('*.pk3')):
            with zipfile.ZipFile(path) as z:
                for name in z.namelist():
                    self.entries[name.replace('\\', '/').lower()] = (path, name)
        if not self.entries:
            raise SystemExit('Run tools/prepare-mac.sh first')

    def read(self, name):
        path, entry = self.entries[name]
        if path not in self.archives:
            self.archives[path] = zipfile.ZipFile(path)
        return self.archives[path].read(entry)

    def close(self):
        for z in self.archives.values():
            z.close()
        self.archives.clear()

    def maps(self):
        return sorted(k[5:-4] for k in self.entries if k.startswith('maps/') and k.endswith('.bsp'))


class Map:
    def __init__(self, assets, name):
        self.name = name
        data = assets.read(f'maps/{name}.bsp')
        if struct.unpack_from('<4sI', data) != (b'FAKK', 42):
            raise ValueError(f'{name}: not FAKK v42')
        self.lumps = []
        for off, length in struct.iter_unpack('<ii', data[12:172]):
            if min(off, length) < 0 or off + length > len(data):
                raise ValueError(f'{name}: invalid lump {len(self.lumps)}')
            self.lumps.append(memoryview(data)[off:off+length])
        self.shaders = [s.split(b'\0')[0].decode('latin1').lower().replace('\\', '/')
                        for s, *_ in struct.iter_unpack('<64s3i', self.lumps[0])]

    def textures(self):
        return collections.Counter(self.shaders[s] + '.ftx'
            for s, *_ in struct.iter_unpack('<12i12f2if', self.lumps[3]) if 0 <= s < len(self.shaders))

    def audit(self, detail=False):
        lights = list(struct.iter_unpack('<7f3i5f', self.lumps[17]))
        emitters = [i for i, d in enumerate(struct.iter_unpack('<5i7fi', self.lumps[19])) if d[0] > 0]
        n = len(self.lumps[19]) // 52
        if len(self.lumps[3]) != n*108:
            raise ValueError(f'{self.name}: unexpected LIGHTDEFS layout')
        spot = sum(bool(l[9]) for l in lights)
        stats = dict(map=self.name, lights=len(lights), point=len(lights)-spot, spot=spot,
                     surfaces=n, candidates=len(emitters), lightmap_bytes=len(self.lumps[2]),
                     grid_bytes=len(self.lumps[16]), lightvis_bytes=len(self.lumps[18]))
        if detail:
            stats.update(entities=self.lumps[14].tobytes().decode('latin1').split('}')[0]+'}',
                         emitter_surface_ids=emitters,
                         sources=[dict(position=l[:3], rgb=l[3:6], intensity=l[6], leaf=l[7],
                                       trace=l[8], spot=l[9], direction=l[10:13],
                                       radius_per_distance=l[13], falloff=l[14]) for l in lights])
        return stats


def resident(path):
    # Metal emits a line only for a newly allocated chain. Keep duplicate paths
    # (different cutout variants), lightmaps, and the actual image load order.
    result, response = [], None
    for line in path.read_text(errors='replace').splitlines():
        if line.startswith('MAT_RESPONSE '):
            response = line.split(' ', 1)[1]
        if line.startswith('MAT_TEXTURE '):
            _, w, h, tw, th, size, name = line.split(' ', 6)
            result.append(dict(image=name, w=int(w), h=int(h), tw=int(tw), th=int(th), bytes=int(size)))
            if response is not None:
                if response != name:
                    raise ValueError(f'{path}: response tag mismatch {response} vs {name}')
                result[-1]['response'] = True
                response = None
    if response is not None:
        raise ValueError(f'{path}: incomplete response tag')
    return result


def main():
    assets = Assets()
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--map', choices=assets.maps())
    p.add_argument('--detail', action='store_true', help='include source lights and worldspawn')
    args = p.parse_args()
    rows = [Map(assets, name).audit(args.detail) for name in ([args.map] if args.map else assets.maps())]
    totals = {k: sum(row[k] for row in rows) for k in ('lights','point','spot','surfaces','candidates')}
    print(json.dumps(dict(count=len(rows), totals=totals, maps=rows), indent=2))


if __name__ == '__main__':
    main()
