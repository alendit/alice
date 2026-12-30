#!/bin/bash
# Release comparison, private prepared data only. Uses one shared test profile:
# do NOT overlap any other smoke jobs, package builds, or pack generation.
set -euo pipefail
cd "$(dirname "$0")/.."
case ${1-} in
  reconstructed) tier=reconstructed; previous=augmented; sheet=responses ;;
  ultra) tier=ultra; previous=reconstructed; sheet=texture-comparison ;;
  *) echo "usage: bash tools/check-material-tier.sh reconstructed|ultra" >&2; exit 2 ;;
esac
for pack in augmented "$previous" "$tier"; do
  test -s "build/game/$pack/alice-paint.pk3" || { echo "Missing $pack pack" >&2; exit 1; }
done
root=build/material-audit/$tier
base=build/smoke-app-10-material-audit
mkdir -p "$root"
run() { python3 tools/smoke-mac.py --app --metal 10 "--$tier" "$@"; }
for overlay in "$previous" "$tier"; do
  python3 tools/smoke-mac.py --app --metal 10 --material-audit "--$overlay" --map wchess2 --map wforest \
    --map hatter1 --map fortress1 --resolution 3 --frames 96 --sweep --quality balanced --verify-bake
  python3 tools/smoke-mac.py --app --metal 10 --material-audit "--$overlay" --map wchess2 --frames 144 \
    --material-preview alice --resolution 3 --quality native
done
before=$base-$previous-balanced-proof-sweep
after=$base-$tier-balanced-proof-sweep
python3 tools/report-sweep-mac.py "$before" "$after" | tee "$root/tier-sweep.txt"
run --material-audit --all --frames 40
run --material-audit --map wchess2 --frames 144 --torch --verify-bake
for power in tea rage; do run --material-audit --powerup "$power" --map wchess2 --frames 300; done
python3 tools/audit-materials.py --logs "$base-$tier" --control "$base-$tier-torch-proof/wchess2.log" \
  --compare --app "--$tier" --check --output "$root"
python3 tools/check-augment.py "--$tier" --active "$root/inventory.json" \
  --powerups "$base-powerup-tea-$tier/wchess2.log" "$base-powerup-rage-$tier/wchess2.log" \
  --players "$base-preview-alice-$previous-native" "$base-preview-alice-$tier-native" \
  --comparison "$root/$sheet.png" --sweeps "$before" "$after" | tee "$root/verify.log"
run --map wchess2 --frames 96 --stability
run --map wchess2 --frames 144 --torch --verify-bake --quality native
run --map wchess2 --frames 144 --torch --verify-bake --scale .5
for mode in 9 11; do
  params=()
  if [[ $mode == 11 ]]; then params=(--reference-spp 8 --scale 1); fi
  python3 tools/smoke-mac.py --app --metal "$mode" "--$tier" --map wchess2 --frames 144 --torch --verify-bake ${params[@]+"${params[@]}"}
done
