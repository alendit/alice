# Alice Mac — reconstructed materials and Ultra

Play the consolidated Mac preset from the checkout:

```sh
build/Alice.app/Contents/MacOS/alice --ultra
```

This selects the private 4× artwork, [Ultra geometry](mac-geometry.md), path tracing, [Looking Glass lighting and traced relief](mac-looking-glass.md). The two generated archives live together in `build/game/ultra/`, alongside the existing `base/` directory. They are not inside the app. No audit directory, network access or model inference is needed to play.

For a **paint-only** test use `--renderer pathtraced +set fs_game ultra` **instead of** `--ultra`. The original game files, default launch and saves are not replaced. As with other mods, configuration and save locations can differ. Keep images, archives, weights and captures private.

## Ultra coverage review

`tools/reconstruct.py --ultra --variants` now targets **947 original-to-4× pairs**
for the audited installation. The installed reviewed paint is 1,208,774,086 bytes.
The matching 466-tile relief library is 638,157,633 bytes;
no native pack is needed by [the browser viewer](../src/web/README.md).

- Of 1,078 distinct stock FTXs in the 36 ordinary map boots, 846 came from
  the earlier plan and **93 more** are reconstructed. **139** remain stock.
  The eight player power-up sheets, including the masked rage arm, were
  checked separately. This is measured residency, not a full playthrough.
- `python3 tools/reconstruct.py --ultra --variants --coverage` explains
  each decision outside the earlier plan. Direct BSP names with no resident
  ray texture are listed separately. `tools/ultra_coverage.py` checks live
  uses of the same image: an active mask or secondary effect still wins over
  paint, but a dormant test shader cannot veto a verified base. Other reasons
  include flat swatches, sky masks, animated frames, data ramps, renderer
  resampling and the current 2048-pixel paint limit. No atlas guard increase.
- The network predicts RGB only. A 4×4 block copies each original alpha
  sample exactly, including all-zero channels and masks used as data. This
  preserves texel coverage at every threshold; it does not invent fine mask
  edges. The existing renderer still corrects cutout mips. The 83 flagged
  textures comprise 55 varying masks and 28 constant channels. World halos
  wrap even for 64×8 trims. Model edges clamp. The lower tiers are unchanged.
- In `gvillage`, 68 of 70 matching static-world FTXs now have verified 4×
  paint and calibrated responses (previously 59). The nine additions cover
  625 BSP surfaces, not necessarily visible simultaneously. Black is a solid
  swatch; green slime is a turbulent overlay. Three other shader names have
  no same-name FTX. Neither a name match nor an audit counts pixels on screen.

The installed paint passed `tools/check-augment.py` against 36 native boots
plus tea, rage and a short blink sequence. The fixed-tick captures alone
missed `blinkface`; `--blink` adds the real pose log without bypassing any
binding checks. All 947 pairs were present with full mips. The observed
peak was 318.45 MiB of ray texture chains (rage), close to the 320 MiB
planning guard. This is not a bound for untested combinations or total VRAM.

To check the installed pack against the saved audit, if present:

```sh
r=build/ultra-audit/reviewed
python3 tools/check-augment.py --ultra \
  --active "$r/inventory.json" --powerups "$r/logs/tea.log" "$r/logs/rage.log" \
  --blink "$r/logs/blink-88.log"
python3 tools/test-relief.py --library build/game/ultra/alice-relief.pk3
```

## Earlier comparison packs

The table and original release measurements below predate that review.

| Overlay | Installed PK3 (bytes) | 4× / 2× paint | Maximum side | Response |
| --- | ---: | ---: | ---: | --- |
| [Augmented](mac-texture-augmentation.md) | 933,577,685 | 669 / 177 | 1024 | Source-gradient estimates blended with renderer defaults |
| Reconstructed | 925,036,349 | 675 / 178 | 1024 | Material-aware, including seven additional player sheets |
| Ultra | 1,091,718,967 | 853 / 0 | 2048 | Same reconstruction, plus live authored microtextures |

Each file is `build/game/<overlay>/alice-paint.pk3`. **2,950,333,001 bytes total** for all three comparison packs, not counting the base game, separate older caches, profiles, logs or captures. Only one pack needs to be present to play that tier. Keep the others for comparison or rebuilding. Ultra holds 1,943,260,778 uncompressed bytes including the manifest. Compression is lossless; it doesn't lower runtime resolution. The six sheets reaching 2048 are the player's blouse/boots, skirt, arm and rage face, the white rabbit and a Boojum skin. One original-size XY/roughness/coverage map accompanies each color image. Neither the file sizes nor the atlas counters measure total game memory or frame rate.

## What changes in the image

- **Light vs paint.** `tools/reflectance.py` smooths log luminance and chromaticity at a scale relative to the stock artwork. It downweights changes across color boundaries and large neutral steps, then fits a screened Poisson illumination field. Tiles wrap; model edges have zero normal flux. A material-dependent prior also softens plausible broad, less saturated painted highlights. The centered, bounded correction multiplies all RGB channels by the same factor (at most ±0.15 in log paint value, with highlight headroom). This is an estimate from one picture, not ground-truth albedo or a global exposure correction. It preserves painted motifs more often than an unrestricted blur division; it does not try to remove every artist-painted shadow.
- **Material selection.** The relevant compiled BSP material-type bits are unset. Instead, consider the authored detail family, surface motif and folder. Detail families are not physical labels: a chessboard can use `detail_metal03` without being metal. There are 19 response profiles, 32 reviewed environment overrides and 15 reviewed player sheets including alternate skins. Some mixed or unknown sheets deliberately keep their augmented color. The earlier comparison packs retained the original stage/effect and alpha exclusions. The helmet, arm and face of the tea form and the horns, claw, hair and face of the rage form were verified separately with real inventory use. The earlier pack omitted the alpha-bearing rage arm; the reviewed Ultra pack preserves its mask.
- **Surface response.** Recover a limited band of tangent relief and vary roughness by local texture. Reduce conductor coverage on oxide rather than making every brown metal tile a mirror. Fit soft UV masks to the supplied player's eyes, cuffs, apron, boots and buckles. The standard and blink face paint stays byte-for-byte identical to the augmented pack, with flat relief instead of embossed eyes. No normal is inferred from generated grain. In the reconstructed packs only, the Metal decoder replaces the filename prior with the calibrated values. Relief fades continuously at grazing angles; material coefficients no longer switch off with the old bump cutoff. The mip generator accounts for lost slope variance in the GGX roughness. Water, glass and mirrors retain their dedicated handling.
- **Ultra.** Run the original 4× network on stock images that were formerly reduced, rather than enlarging the 2× result. Reuse 4× augmented paint, apply the same material solver, and retain 2048-side chains in Metal. Before this tier the path fast path skipped ordinary one-paint-plus-detail materials. Ultra restores the artist's independent detail layer when it has a supported static double-multiply blend. Transform both camera UV differentials into the detail texture's own texels. This lets a grazing board filter along its grain without blurring across it. Use the same bounded anisotropic sampler as the base, keep the original repeat phase, and subtract only the whole-tile mean (the last mip), not a local blur. This preserves longer knots and fibres. Double the centered detail, limit modulation to ±60%, and let the mip chain converge to neutral. Secondary hits use a scalar footprint. No invented emitters, new masks, or high-frequency displacement. `r_detailtextures 0` before loading a map disables this extra layer. Existing mixed animated/glow stacks retain their previous path.
- **Limits.** Ultra's planning guard is 320 MiB for observed path texture chains. The engine starts preferring 512-side bases for later allocations at 352 MiB (256 MiB in older tiers), with the same 512 MiB hard cap. The stock plan cannot guarantee every possible late spawn. The checks include actual detail chains, duplicate uses, material decoder tags, and restored microtextures. Raster copies, geometry, working sets and render targets are separate. A 36-map boot audit plus two power-up probes is **not** a full playthrough. Larger textures won't fix tracing noise, undo an intentionally low lighting grid, or restore missing source art.

## Build and validate locally

Start with the complete stock `build/material-audit/inventory.json` and the [selective pack](mac-texture-augmentation.md#build-and-verify). The input is always the augmented pack plus local originals. No 5.52 GB loose cache is needed. The ordinary plan and base reconstruction need Python, NumPy and Pillow. Use the existing offline Remacri environment and verified weights for `--variants` or `--ultra` (`--variants` was used for both installed packs).

```sh
python3 tools/test-material-audit.py
python3 tools/test-augment.py
python3 tools/test-reconstruct.py
python3 tools/reconstruct.py --variants --ultra   # planning only
uv run --offline --script tools/reconstruct.py --build --variants --ultra
python3 tools/relief.py
python3 tools/test-relief.py --library build/game/ultra/alice-relief.pk3
bash tools/package-mac.sh
```

Existing outputs require `--replace`. This replaces **only the selected full output pack** after a staged CRC check. The build reserves 3 GiB beyond staging. Don't rebuild while playing from that pack. `--ultra` reads the augmented input directly, not the smaller reconstructed output. Only the historical comparison below needs the smaller reconstructed pack (`uv run --offline --script tools/reconstruct.py --build --variants`).

```sh
# Serial only. The temporary smoke profile must not be used by another process.
bash tools/check-material-tier.sh reconstructed
bash tools/check-material-tier.sh ultra
```

This runs native player previews, 720p Balanced pans, 36 map boots, torch, ordinary prop comparisons, `give`/`use` for both late player variants, pack checks, a stability sequence, and native/half-grid, hybrid and eight-sample reference torch proofs. The lightmap check compares binding states on the same captured world tick. `MAT_RESPONSE` marks an actual calibrated decoder binding, not just a successful archive read. `MAT_MICRO` identifies a static shader actually bound with an independent microtexture. The checker verifies the active inventory against the source hashes, pack dimensions, expected mip bytes and planning guard. Blink timing can change the number of duplicate resident copies without changing the set of unique images.

See `build/material-audit/<tier>/`: `in-game-comparison.png` is a same-pose crop sheet (previous tier on top); `player-comparison.png` is the matched native preview; `comparison.png` checks native prop stages against the path renderer. `responses.png` (Reconstructed) shows material maps and an amplified paint delta, not a render. `texture-comparison.png` (Ultra) is a 1:1 texture-space crop with the smaller 2× output enlarged by bicubic for comparison. Camera metrics live in `tier-sweep.txt`, pack verification in `verify.log`. The slope, roughness and coverage maps remain estimates even when these checks pass.

## Earlier release measurements on this Mac

26 synthetic tests passed (8 audit, 6 augmentation, 12 reconstruction). In the 36 ordinary release boots, all 846 common pairs were observed. The two additional probes brought the total to **853 distinct pairs and 1,924 resident copies** in this run, with the intended dimensions, full chains and calibrated decoder. Reconstructed peaked at **222.96 MiB** in `wforest`; Ultra at **289.26 MiB** in `gvillage`. Ultra attached original detail to **588 distinct static shaders**, with at least one on each of the 36 maps. This counts bindings, not guaranteed screen coverage. The wall lamp check retained 3,235 bright pixels against 3,248 native in both tiers. The face lamp, Rage Box, torch separation, and temporal stability probes passed.

Of the 846 common images, 667 had a bounded color correction, 179 kept identical paint. The average absolute per-channel change from Augmented to Reconstructed was 0.692/255 at paint resolution. This doesn't measure lighting quality. The largest visible change in the initial comparison was the reflected light on the chess floor, not a radical change to the character portrait.

| Balanced 720p pan | Aligned MAE | Mean of patch p99s | Edge contrast |
| --- | ---: | ---: | ---: |
| Stock | 0.62 | 2.80 | 3.34 |
| Augmented | 0.64 | 3.10 | 3.56 |
| Reconstructed | 0.64 | 3.10 | 3.57 |
| Ultra | 0.65 | 3.10 | 3.58 |

Four matched rotations (`wchess2`, `wforest`, `hatter1`, `fortress1`), 10 fixed surface patches, 11 aligned pairs per patch. The stock and augmented controls are in `build/material-audit/reconstructed/controls.txt`; the final same-build tier pair is in `build/material-audit/ultra/tier-sweep.txt`. Ultra improves fine details in close crops; at these gameplay distances the change is small, including a small **increase** in mean motion error. No claim of less noise or equal FPS. This is why the lower tier remains selectable.
