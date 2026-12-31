"""Export renderer metadata for the browser's local processing worker."""
from dataclasses import astuple
import json
from pathlib import Path
import sys

import surface_profiles as p


def export():
    relief = {}
    for path, kind in p.materials():
        leaf = Path(path).stem
        repeats = 2 if leaf.startswith('checkerbrd') else p.REPEATS.get(leaf, 0)
        depth = round(65536 * p.RECIPES[kind]) | (p.campaign.RESPONSE.get(kind, 0) << 16)
        relief[path[:-4]] = [kind, depth, repeats]
    return dict(profiles={k: astuple(v) for k, v in p.PROFILES.items()},
                hero=p.HERO, review=p.REVIEW, hints=p.HINTS, motifs=p.MOTIFS,
                protect=p.PROTECTED, relief=relief)


if __name__ == '__main__':
    Path(sys.argv[1]).write_text('const recipes=' + json.dumps(export(), separators=(',', ':')) + ';\n')
