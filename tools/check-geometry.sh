#!/bin/bash
# Serial only. Uses the same private ALICE_HEADLESS test profile as smoke-mac.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/geometry
c++ -O3 -std=c++14 -Wall -Wextra -Isrc/mac tools/test-geometry.cpp src/mac/geometry.cpp -o build/test-geometry
build/test-geometry
exe=build/Alice.app/Contents/MacOS/alice
"$exe" --help | grep -q -- '--geometry'
invalid() {
    local rc=0
    "$exe" "$@" >build/geometry/invalid.log 2>&1 || rc=$?
    [[ $rc == 2 ]] && grep -q -- 'geometry' build/geometry/invalid.log
}
invalid --renderer pathtraced --geometry typo
invalid --renderer pathtraced --geometry
invalid --renderer pathtraced --geometry=original --geometry ultra
invalid --renderer pathtraced --geometry ultra +set r_ptGeometry cinematic
invalid --renderer metal --geometry cinematic
smoke() { python3 tools/smoke-mac.py --app --timeout 150 "$@"; }
for tier in original enhanced ultra cinematic; do
    args=(--metal 10 --ultra --geometry "$tier")
    smoke "${args[@]}" --map wchess2 --map gvillage --frames 180 --resolution 3 --profile --fixed-rt
    smoke "${args[@]}" --map wchess2 --frames 144 --material-preview alice --material-audit --resolution 3 --quality native
    smoke "${args[@]}" --map wchess2 --frames 144 --material-preview lamp_wall02 --material-audit
    smoke "${args[@]}" --map wchess2 --frames 144 --torch --verify-bake --material-audit
done
smoke --metal 10 --ultra --geometry ultra --map wchess2 --frames 144 --material-preview lamp_face02 --material-audit
smoke --metal 10 --ultra --geometry ultra --map wchess2 --frames 96 --stability
smoke --metal 10 --ultra --geometry ultra --map wchess2 --frames 96 --motion --verify-bake
smoke --metal 10 --ultra --geometry cinematic --map gvillage --frames 96 --motion --verify-bake
smoke --metal 10 --geometry cinematic --map wchess2 --frames 60 --verify-bake
smoke --metal 10 --ultra --geometry ultra --transition --frames 90
smoke --metal 9 --ultra --geometry ultra --map wchess2 --frames 144 --torch --verify-bake
smoke --metal 11 --ultra --geometry ultra --map wchess2 --frames 144 --torch --verify-bake --reference-spp 8 --scale 1
smoke --metal 10 --ultra --geometry cinematic --all --frames 40
python3 tools/geometry-report.py
