#!/bin/bash
# Materialize only the private files used by the port. Never run the supplied exe.
set -euo pipefail
cd "$(dirname "$0")/.."
archive=${1:-Alice1_2011_vanilla.7z}
out=build/game
mkdir -p "$out"
[[ -f $archive ]] || { echo "Missing archive: $archive" >&2; exit 1; }
prepare=false
for file in pak0.pk3 pak1_large.pk3 pak2.pk3 pak3.pk3 pak4_english.pk3 pak5_mod.pk3 bind_pc.scr title_bg.tga INT/legalplate.tga INT/main2.urc INT/newgame2.urc; do
    [[ -s $out/base/$file ]] || prepare=true
done
if $prepare || [[ $archive -nt $out/base/pak0.pk3 ]]; then
    tmp=$(mktemp -d build/prepare.XXXXXX)
    trap 'rm -rf "$tmp"' EXIT
    tar -xf "$archive" -C "$tmp" 'Alice1/bin/base/pak*.pk3' \
        Alice1/bin/base/bind_pc.scr 'Alice1/bin/base/*.tga' Alice1/bin/base/INT/
    mkdir -p "$out/base/INT"
    cp "$tmp"/Alice1/bin/base/INT/* "$out/base/INT/"
    mv "$tmp"/Alice1/bin/base/{pak*.pk3,bind_pc.scr,*.tga} "$out/base/"
    touch "$out/base/pak0.pk3"
fi
# The decomp loads controls_pc_int.urc, default_pc.cfg etc. from its source fixes.
# Don't assume optional VorpalFix artwork is installed or repackage vanilla paks.
python3 tools/pack-overlays.py "$out/base"
