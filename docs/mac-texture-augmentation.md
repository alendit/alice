# Alice Mac — selective texture augmentation

This is a **private optional mod**, not a change to the original archives, default renderer, saves or existing `relit` / `remacri` folders. Select the same prepared `build/game` data directory as the stock install. To enable it, launch a new process:

```sh
open -n build/Alice.app --args --renderer pathtraced +set fs_game augmented
```

Omit `+set fs_game augmented` to return to stock. Use just one `fs_game` value. Mods have separate configuration and save locations. No model is loaded during gameplay. Don't distribute the local pack, images, captures, original archives or weights.

For the higher-quality alternatives and release checks, see [Reconstructed materials and Ultra](mac-reconstruction.md). This page describes the smaller, source-anchored **input** pack.

## What the budget buys

The [uniform 4× estimate](mac-roadmap.md#offline-remacri-4) is 5,518,216,940 bytes for 2,953 uncompressed FTXs **without** material maps. 4× width and height costs 16× the pixels. It includes sprites, masks, frames of animated effects and some images too large for the ray atlas. It is not the size of the installed cache. The older `--remacri --models` materials workflow would additionally write a second set of albedos and packed parameters for its selection.

The new workflow measures which textures are actually loaded, including secondary-only models, and cross-checks the authored stages. On this 36-map stock sample it found 1,078 distinct resident FTX paths. It set aside 187 stage/effect inputs, 36 further alpha-bearing textures and nine unsuitable dimensions. **846 eligible pairs** fit in 1,610,589,008 uncompressed bytes (669 at 4× and 177 at 2×). This includes one original-size parameter image per upgraded color image. A single DEFLATE-compressed PK3 is loaded directly by the engine; it does not allocate another 4× cache.

- A single path may serve different shaders. Protect it globally if a recorded use is a glow, coverage mask, animated input, reflection, detail layer or explicit emitter. Treat a painted lamp shell independently of its glow. Do not generate color for transparency, HUD, sprites or special effects. The filter is intentionally conservative, not a proof of every possible runtime binding.
- Try 2× first, then upgrade to 4× in order of map frequency and BSP surface count. This is a proxy for visual importance, not measured screen coverage. Enforce the budget on **uncompressed pairs** and constrain each observed map, even with `--map`. Account for full mip chains and cutout duplicates. Avoid going above 1024 on either axis and aim below 224 MiB per observed ray texture atlas. The GPU begins preferring 512-side bases at 256 MiB; the hard cap is 512 MiB. This count excludes raster copies, scene geometry and render targets. Compression saves disk, not GPU memory.
- Use the existing offline Remacri 4× model on RGB with wrapped context on world tiles and edge extension on model skins. Resolve to the chosen scale, remove broad model color changes against the source, then add a bounded fraction (`--strength .7`) of the residual to bicubic paint. These are **inferred details**, not restored source artwork. Characteristic brushwork can change. Downsampling error measures coarse color consistency, not subjective quality or temporal stability.
- Estimate slope, roughness and metallic parameters from the **original**, not learned grain. No broad depainting. The shader uses the actual parameter mip footprint. This avoids turning every invented highlight into a bump. These parameters are heuristic, not artist-supplied physical measurements.
- Only 40-tick boots were used to choose candidates. A future late-game actor or skin may remain at original resolution; fallbacks are intentional. The atlas margin is for later spawns, not a guarantee of peak memory over a playthrough. Larger packs can cost load time and bandwidth. Lower the budget or use stock to isolate them. Smaller file budgets do not proportionately reduce inference time: the checkpoint itself is 4×.

## Build and verify

1. Run the stock [release material audit](mac-material-audit.md#reproduce) to obtain `build/material-audit/inventory.json`. Use unmodified base textures, not logs from an overlay. A complete audit with `MAT_TEXTURE` records is required. Estimates need only Python 3.11+. The image checks and synthetic tests use NumPy and Pillow. Use the same offline environment and verified local weights as [Remacri](mac-roadmap.md#offline-remacri-4). The worker does not download weights.

```sh
python3 tools/test-augment.py
python3 tools/augment.py                         # full plan; no writes or model
python3 tools/augment.py --map gvillage --map wchess2 --limit 20
python3 tools/augment.py --budget-mib 768         # smaller uncompressed target
uv run --offline --script tools/augment.py --build
```

`--build` publishes `build/game/augmented/alice-paint.pk3` only after a staged archive passes CRC checks. Keep at least the full raw budget plus 3 GiB free for generation. With an existing pack, `--replace` is required. It reuses matching images (source hash, recipe, scale, strength) and **replaces the full selection**, not a patch. An interrupted normal build leaves the previous pack in place. Do not rebuild while the game is using it. Existing loose Remacri results with matching recipe and source are read, never mutated.

2. Run the following sequentially with the packaged build. Keep the two inventories separate. `--augmented` checks a real paint read from the archive and loaded parameter maps. The final verifier compares resident dimensions and total bytes, including the complete detail chain, with the pack entries. A subset pack need only be tested on its target maps; the all-map checks below are for the complete selection.

```sh
python3 tools/smoke-mac.py --app --metal 10 --material-audit --augmented --all --frames 40
python3 tools/smoke-mac.py --app --metal 10 --material-audit --augmented --map wchess2 --frames 144 --torch --verify-bake
python3 tools/audit-materials.py --logs build/smoke-app-10-material-audit-augmented \
  --control build/smoke-app-10-material-audit-augmented-torch-proof/wchess2.log \
  --compare --app --augmented --check --output build/material-audit/augmented
python3 tools/check-augment.py --active build/material-audit/augmented/inventory.json \
  --comparison build/material-audit/augmented/texture-comparison.png
```

`comparison.png` contains paired prop captures (stock native stages versus augmented pathtraced). `texture-comparison.png` is a separate same-size texture-space comparison of bicubic paint with the pack, **not** an in-game screenshot. `tools/check-augment.py` without `--active` still checks the pack, source hashes and downsampled RGB error.

## Measured release results on this install

- **933,577,685 bytes on disk** for all 846 pairs. The full offline build took about nine minutes on this Mac with the pilot cache. The normal cache and `relit` were not regenerated. For a smaller build, `--budget-mib 768` planned 127 at 4× and 719 at 2×, 805,282,640 bytes before compression. That alternative was planned, not installed or benchmarked.
- 36/36 stock and 36/36 augmented 40-tick boots passed. **All 846 pairs** appeared at the intended dimensions with complete detail chains across 1,768 resident copies. Peak observed atlas rose from 28.7 to **222.96 MiB** (augmented peak `wforest`). Source-sized RGB mean absolute error averaged 0.707/255 over all pixels/channels after box reduction.
- Stock and augmented runs passed the [paired prop checks](mac-material-audit.md), including 3,235 bright wall-bulb pixels in augmented mode against 3,248 native. Augmented torch checks passed at native resolution (214 bright pixels, dark band 45.6), half grid (218, 42.3), hybrid (229, 43.7) and 8-sample reference (238, 52.6). The `wchess2` stability sequence also passed.
- Four 1280×720 Balanced camera pans, ten fixed regions, 11 aligned frame pairs per region. Patch-mean edge contrast increased from **3.34 to 3.56**, while motion-aligned MAE increased from **0.62 to 0.64** on the 0–255 scale. Mean of patch p99s rose from 2.80 to 3.10. This is a small increase in variation, not a reduction in flicker or proof of stability at every angle. Static close crops show stronger texture changes than many gameplay views. No FPS claim is implied.

To reproduce the camera comparison (allow space for uncompressed capture sequences):

```sh
for overlay in '' '--augmented'; do
  python3 tools/smoke-mac.py --app --metal 10 --map wchess2 --map wforest --map hatter1 --map fortress1 \
    --resolution 3 --frames 96 --sweep --quality balanced --verify-bake $overlay
done
stock=build/smoke-app-10-balanced-proof-sweep
paint=build/smoke-app-10-augmented-balanced-proof-sweep
python3 tools/report-sweep-mac.py "$stock" "$paint"
python3 tools/check-augment.py --active build/material-audit/augmented/inventory.json \
  --comparison build/material-audit/augmented/texture-comparison.png --sweeps "$stock" "$paint"
open build/material-audit/augmented/in-game-comparison.png
```

The in-game sheet uses unaltered crops of the matching first poses, not a simulated upscale of the stock render. Keep captures local.
