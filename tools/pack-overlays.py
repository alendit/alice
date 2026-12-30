#!/usr/bin/env python3
"""Package the two source overlays, independently of any private installation."""
from pathlib import Path
import sys
import tempfile
from zipfile import ZipFile, ZIP_DEFLATED


def pack(destination):
    root = Path(__file__).resolve().parents[1] / 'paks'
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination) as tmp:
        for name in ('pak6_fixes', 'pak7_extra'):
            src = root / name
            files = sorted(p for p in src.rglob('*') if p.is_file() and not p.is_symlink()
                           and not any(part.startswith('.') for part in p.relative_to(src).parts))
            if not files:
                raise SystemExit(f'Missing source files under {src}')
            archive = Path(tmp) / (name + '.pk3')
            with ZipFile(archive, 'w', ZIP_DEFLATED) as z:
                for path in files:
                    z.write(path, path.relative_to(src))
            archive.replace(destination / archive.name)


if __name__ == '__main__':
    if len(sys.argv) != 2:
        raise SystemExit('usage: python3 tools/pack-overlays.py DESTINATION')
    pack(Path(sys.argv[1]))
