#!/bin/bash
# Real movement and BSP collision, without the renderer, shared profile or distribution of map data.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d build/movement.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
python3 - "$tmp/gvillage.bsp" <<'PY'
from pathlib import Path
import sys
from tools.alice_data import Assets
assets = Assets()
Path(sys.argv[1]).write_bytes(assets.read('maps/gvillage.bsp'))
assets.close()
PY
clang -std=gnu11 -O2 -fms-extensions -fno-strict-aliasing -Wno-deprecated-non-prototype \
    -include src/mac/portable.h -Isrc -Isrc/qcommon -Isrc/fgame -Isrc/common -Isrc/renderer \
    tools/test-movement.c src/fgame/{bg_pmove,q_math,q_mathsys}.c \
    src/qcommon/{cm_load,cm_trace,cm_test,cm_patch,cm_polylib,q_shared}.c \
    -Wl,-dead_strip -o "$tmp/test-movement"
"$tmp/test-movement" "$tmp/gvillage.bsp"
