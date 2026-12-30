# Synchronized comparison and campaign regression (Apple Silicon)

## Play once, see both renderers

Quit the previous game. From this checkout with the private Ultra files installed:

```sh
open -n build/Alice.app --args --ultra --compare original --control \
  +set r_fullscreen 0 +set r_mode 5 \
  +set r_ptQuality performance +set r_ptBounces 1 +set ui_console 1 +set fps 1
```

* **Left:** original stage lighting on native Metal, original base-game paint for overridden FTX images, and the original patch tessellation. This is the Mac `metal` reference, **not** a second GL context. To check the actual OpenGL backend separately use `--renderer gl` without an overlay or `--compare`.
* **Right:** the requested Metal configuration. Above: [Looking Glass](mac-looking-glass.md) with local color and portraits, Ultra paint and geometry, traced relief, one bounce. Append `+map garden4` for ice, `+map hatter1` for quilted walls, or `+map wchess2` for masonry. For a paint-only comparison, use `--renderer metal --compare original +set fs_game ultra` without the geometry, light and relief flags.
* **Shared:** one process, input, game tick, pose, animation, visibility list and camera. World draws are replayed into independent color/depth/stencil targets. The original does not advance ray history. The HUD, menus and console appear on both sides. One window, not two games, two clocks or two save directories. This compares render paths; arbitrary mod scripts, models, world data and UI replacements are **not** independently undone on the left. The loader logs an override that has no original FTX.
* `--compare-layout side-by-side` is optional and is the only supported layout. Without `--compare original` the ordinary single-view path is used. Pairing is launch-only. `set r_metal 0` / `set r_metal 10` in the console still change the **right** renderer; they are not a way to remove the overlay.

While comparing, try `set r_ptSharpness 0` and `set r_ptSharpness 75` in the console to isolate the [sharpness adjustment](mac-path-tracing.md). Default `50`, maximum `100`. It affects the enhanced right-hand world only, not the HUD or original left pane. It does not change the number of pixels available per pane.

Ultra uses `r_ptLocalColor 100` for warm-white bulbs, tighter bloom, softer mist, less sheen on dry surfaces and shadows without the added blue tint, and `r_ptPortrait 100` for Alice’s face and hair. Try `set r_ptLocalColor 75` for the previous cyan lamps and distant moonlight look; `set r_ptLocalColor 100` restores the default. Both controls default to 0 when using `--lighting wonderland` separately; see [the live controls](mac-looking-glass.md#local-color-and-portraits-live-optional). Unlike sharpness, a lighting or material change restarts accumulation.

Each pane gets the whole camera frustum. `r_mode` picks the combined window width for widescreen modes, not the width of each view. At normal pixel density:

| `r_mode` | Window | Each view |
| --- | --- | --- |
| 0 | 1280×480 | 640×480 |
| 3 | 1280×360 | 640×360 |
| 5 | 1920×540 | 960×540 |
| 6 | 2560×720 | 1280×720 |

Use mode 3 if mode 5 is too wide. Fullscreen fits the pair without stretching, leaving bars above and below on a typical monitor. Retina rendering can increase actual pixels. FPS is for the **whole pair**, not two independent measurements. Play full-screen single-view to measure normal display cadence.

`tools/alice-ctl shot build/pair.png` (with `--control`) and `screenshot` in the console save both panes, without the window bars. Use a new filename for each CLI capture. In contrast, `tools/alice-ctl compare build/samples` still produces [matched 1- and 8-sample captures](mac-path-tracing.md) of the configured scene **only**, before overlays.

## Repeatable checks

Use the source-built app and private installed game data, including [Ultra paint](mac-reconstruction.md) and the [relief library](mac-looking-glass.md). Requires Python, NumPy, Pillow and OpenCV. Quit the interactive game; never run two checks at once. The shared hidden test profile is separate from the player's. No game images or packs belong in git.

```sh
bash tools/package-mac.sh
bash tools/validate-path-mac.sh panes
bash tools/validate-path-mac.sh campaign
```

Both stages also run in `all` when the private relief archive is present. `panes` checks invalid flags, two aspect ratios, both halves against independent Metal and pathtraced launches, the actual display compositor (including letterbox and orientation on a hidden target), level change, `vid_restart`, console TGA and CLI shot dimensions, and configured-only 1/8-sample captures. It enables Metal validation for the independent render comparisons. Check `build/compare-app/` and `build/control-app-pair/`. The White Chess checks vary sharpening, light and portrait settings while verifying the original pane stays unchanged. `build/compare-app/wchess2-portrait-*.ppm` shows a staged pose, not a gameplay camera.

**Test behavior, not art direction.** Never require a particular color, brightness, contrast, reflection, highlight, or other artistic outcome in automated tests. Review matched captures by eye. Use pixel comparisons for functional invariants such as an unchanged original pane, agreement with standalone rendering, or temporal stability under the same settings.

`campaign` validates the library and runs **every** reviewed camera at the unchanged default palette, then checks Hatter 2 with `--look depth` and Red Chess 1 with `--look local` in separate `build/campaign-spot-*` directories. It saves logs, captures, pre-HUD means and deviation images under `build/campaign-check/shots/`, `results.json` with failures and raw metrics, and the annotated `coverage.png`, `views.csv`, `surfaces.csv` and `candidates.csv`. For faster iteration:

```sh
# Use the packaged game. Omit --app to test build/mac/alice instead.
python3 tools/campaign.py --app --map garden4 --map hatter1 --output build/campaign-small
# Test either alternate palette. Drop --map and its value to check all 36.
python3 tools/campaign.py --app --look depth --map hatter2
python3 tools/campaign.py --app --look local --map rchess1
# Re-score retained full-run data without launching anything.
python3 tools/campaign.py --logs build/campaign-check/shots --output build/campaign-rescore
# Numerical negative tests, no renderer or game files needed.
python3 tools/test-campaign.py
```

`--look` selects **campaign test settings**, not an additional renderer. `classic` (default) sets neither live option. `depth` tests 75 local color and 100 portrait; `local` tests 100/100. The latter runs go into `build/campaign-check-depth/` and `build/campaign-check-local/` by default. Supply the same `--look` when using `--logs`. Missing, duplicate or wrong setting changes are rejected. All three use the same camera, workload, performance, material and stability checks. No target images or color signatures are stored.

## What the camera fixture proves

`tools/fixtures/campaign.json` records one original surveyed gameplay tick per installed map, not 36 map-load cinematics. It preserves the original coverage counts for provenance; the regression targets are the **new** reviewed results. The engine advances in fixed 60 ms game steps and seeds gameplay only in the special hidden fixtures. We request the same intro skip and **require** the recorded tick, normal camera flags, eye position and full view-projection matrix. We do not seek a nearby frame if one fails. Twenty-six views use tick 300; the other ten follow longer introductions.

* **Identical workload:** pathtraced, Performance, one bounce, ReSTIR, denoiser and adaptive extra samples, Looking Glass, Ultra geometry/paint, traced relief. Native 1920×1080 camera rays. The original per-view lighting grid is pinned (320–640 pixels wide) throughout the run so adaptation cannot conceal a slowdown. These are isolated single-view checks, not split-screen FPS.
* **Coverage:** count successful depth refinements out of 2,073,600 native rays, not bound textures or coarse lighting hits. Report angle- or footprint-filtered rays separately, globally and per image. Those rays keep the material’s normal response but are **not** traced hits. Only eligible height fields explicitly faded by the shader enter the filtered counter, not missing maps, invalid UVs or arbitrary unrefined pixels. Track non-planar normal coverage separately. Validate the 128 MiB per-map limit. Sky, posed actors, fades, excluded shaders and intentional flat artwork are not missing height maps.
* **Performance:** measure the last 59 ordinary frames before the terminal capture; include renderer waits but exclude the synchronous replay, screenshots, map load and startup. Record median, p95, worst frame and count over 33⅓ ms. No physical display timing in a hidden run. Use `tools/alice-ctl timings` during play to check actual presentation hitches.
* **Stationary noise:** freeze one world tick but advance the ray sequence. Discard 32 settling renders, accumulate 64 more. Measure RGB RMS in 0–255 units and the 99.9th percentile of the noisiest channel per pixel from the ×16 deviation image. Cross-check the image against the unquantized log. Reject a missing, malformed or uniform mean capture.
* **Motion shimmer:** on the same frozen scene, move the film window five native pixels per frame, six steps out and six back. This changes lighting sample phase while keeping exact ray correspondence at every depth. Update projection, inverse and previous matrices and advance temporal history normally. Exclude a 32-pixel rim, undo the known offset and compare adjacent RGB values (mean absolute error and p99.9 of peak channel difference). Require a smaller error than **without** alignment. This checks reprojection and sub-grid instability, not disocclusion, actor motion or display stutter. Use the existing [pan and cut tests](mac-looking-glass.md) for complementary evidence.

`compare()` and `aggregate()` in `tools/campaign.py` are the thresholds. For the material-loss check, coverage is traced rays plus explicitly filtered rays. Older logs and fixtures have only traced rays. Losing more than 1% of this coverage (2,000-ray minimum allowance) fails, as does losing over 10% of any single material covering at least 1% of the view. A view with no real intersections fails. The reported traced percentage and `hits` always exclude filtered rays. Local timing and noise limits allow measurement jitter. Over all 36 views the median paired ratios may not rise more than 10% for frame median, 15% for p95, or 12% for stationary RMS or motion error. A lone scheduling interruption is recorded, not enough to fail. The reference timings are local to an M3 Pro; repeat failures on a quiet machine before diagnosing GPU cost. A different machine can supply its own reviewed `--baseline`. The runner never blesses results or rewrites the fixture. Review camera identity, per-image coverage, timing outliers and visual changes before deliberately updating numerical targets.
