# Apple Silicon: replacement lighting and path tracing

Use the [local app and game data](mac-roadmap.md) from this checkout. Launch **one** of these commands. No Shift key, picker or saved renderer preference is involved.

```sh
alice=./build/Alice.app/Contents/MacOS/alice
"$alice" --renderer pathtraced +set r_ptQuality balanced
"$alice" --renderer pathtraced +set r_mode 5 +set r_fullscreen 0 +set r_ptQuality performance
"$alice" --renderer pathtraced +set r_ptQuality balanced +set fs_game relit +map wforest
"$alice" --renderer pathtraced +set r_ptQuality native +set fs_game relit +map wforest
"$alice" --renderer hybrid +map hatter1
"$alice" --renderer reference +set r_mode 3 +set r_fullscreen 0 +set r_ptBounces 8 +set r_ptFreeze 1 +map hatter1
```

`pathtraced` is the real-time camera-ray mode. The standalone renderer starts at **balanced**; the complete `--ultra` preset uses [adaptive performance](#adaptive-ultra). Try **performance** for more headroom. Both trace visibility at the output size. `hybrid` shares the light transport but rasterizes the first surface. `reference` is for stationary work, not normal play. An ordinary double-click still uses `enhanced`, the existing correction pass. `metal` and `gl` use the original lighting. The game falls back to native raster if hardware ray tracing or the lighting pass is unavailable; check the terminal for `Metal path:` and the actual configuration. Numeric `+set r_metal 9`, `10` or `11` selects hybrid, pathtraced or reference respectively **instead of** `--renderer`.

**Same-tick side-by-side:** Add `--compare original` to a Metal launch to put the original Metal stage renderer, base paint and patch grids on the left and the configured renderer on the right. [Window sizes, launch command and 36-view regression](mac-comparison.md).

**Live lighting A/B:** Start the map in your normal `pathtraced` configuration. In the console `set r_metal 0` uses the original stage lighting on native Metal, and `set r_metal 10` goes back to path tracing with the current map's look. No `vid_restart` or map reload. For quick comparisons, if the keys are free, enter `bind F7 "set r_metal 0"` and `bind F8 "set r_metal 10"` separately. `toggle r_metal` only selects 0/1, not 0/10. The switch leaves the mounted paint pack and map tessellation intact. Return to 10 before loading another map so the path-only settings are picked up. True OpenGL requires a separate launch (`--renderer gl` without an overlay).

For the optional moonlit style and ray-intersected stone, see [Looking Glass and surface relief](mac-looking-glass.md). Both are off by default.

## Live console and captures

Quit an older build first. From the checkout, launch once, then use the helper while the game runs:

```sh
open -n build/Alice.app --args --renderer pathtraced --control +set ui_console 1 +set fs_game relit
tools/alice-ctl status
tools/alice-ctl timings
tools/alice-ctl get r_ptSamples
tools/alice-ctl shot build/view.png
tools/alice-ctl compare build/wall
tools/alice-ctl compare --fresh build/wall-fresh
```

Omit `+set fs_game relit` for original materials. `--control` and `+set ui_console 1` are independent. There is no need to open the console or pause before using the helper. Add `--pid NUMBER` **before** the subcommand when more than one session is running. An older process or one started without `--control` can't accept requests. The helper uses only Python 3's standard library. Replies are JSON. Image names are local to the caller; omit them for timestamped output, or use a new name each time.

- **In-game console:** press the backtick key (`` ` ``) with Console enabled in Controls or via `+set ui_console 1`. Type `set r_pt` and press **Tab** for sorted suggestions and the common prefix. Further Tab / Shift+Tab cycle forward / backward. Backspace undoes completion. Command names, aliases and variables match without regard to case. It understands variable arguments to `set`, `seta`, `setu`, `sets`, `toggle`, `reset`, `add`, `subtract`, `scale`, and the values of `r_ptQuality` and `r_ptUpscaler`. **⌘V** or **Ctrl+V** inserts at the caret; press **Enter** to run. Paste accepts a single printable ASCII command, converts tabs to spaces, ignores trailing line breaks and rejects multiple lines, semicolons and overlong input rather than running or truncating it.
- **`timings`** is a rolling snapshot, not a capture. Play through the hitch and query immediately, without taking a screenshot first. It reports up to 300 intervals per series (about five seconds at 60 Hz), in milliseconds: `p50`, `p95`, `p99`, `max`, counts over 20/25/33 ms and `samples`. `frameMS` is start-to-start including waits; `gpuIntervalMS` is the completed GPU work interval, excluding overlap and idle gaps; `presentMS` is measured between Metal drawable presentation timestamps. The windows are asynchronous; don't subtract their percentiles. Hidden runs have zero presentation samples. On a 60 Hz display, repeated ~33 ms presentations interspersed with ~16.7 ms are visible missed refreshes even if the 16-frame FPS counter looks good. ProMotion/VRR may use other intervals. `lastLightingGrid` is not the final visibility resolution.
- **`shot`** saves the complete game frame including any visible UI. **`compare build/wall`** saves `build/wall-1.png` and `build/wall-8.png` before HUD/overlays. Both passes use the same pathtraced scene, pose, camera, sample-sequence start, lighting grid and prior history. The reply includes game time, start sequence, output dimensions and actual lighting grid. `--fresh` suppresses previous-frame reuse for both images, **not** spatial denoising. The two images within each pair are synchronized; different calls can be different ticks. The normal live pass runs last and advances history once. No temporary cvar changes or save/load. Extra tracing and readback can cause a brief hitch. Requires an active `pathtraced` world without an active temporal MetalFX scaler; use `r_ptUpscaler detail` or `spatial`. Captures are limited to 16,777,216 pixels each.
- **`get` / `set`** operate only on the renderer variables listed by `status`, e.g. `tools/alice-ctl set r_ptSamples 8`. These are real changes, not temporary overrides. Record prior values before changing them. Samples `0` means preset, `1`–`16` explicit; bounces `0`–`12`; budget `0`–`80` integer ms; scale `0` or `0.25`–`1`. Quality/upscaler choices are described below. Other controls accept `0`/`1`. Some apply only to a particular renderer. Use `compare` instead of consecutive `set` and `shot` calls to isolate sample count.
- The listener is **off by default**. With `--control`, same-user processes can access this session through a private local Unix socket until the game exits. No network service, arbitrary command execution, clipboard access, or game-side output filenames. The CLI writes PNGs and won't overwrite existing images.

Regression: `python3 tools/test-mac-control.py --app --materials --map wforest` runs a bounded hidden instance with the test profile (requires Pillow and installed game data). Do not overlap with `smoke-mac.py`. It exercises the real CLI and uses synthetic SDL events and a clipboard fixture, not the system pasteboard. Inspect the pairs in `build/control-app/`.

## Controls

Use `+set NAME VALUE` on launch. For pathtraced gameplay, the default `r_ptUpscaler detail` decouples **camera detail** from **lighting**. A line like `Metal path: 960x540 -> 1920x1080, ... native detail` means rays for multibounce lighting on the smaller grid, **and** a camera ray for every 1920×1080 drawable pixel. If both sizes match (`native`), one grid supplies both. Only a matching grid (`native`) traces the full multibounce workload at output size.

| `r_ptQuality` | Lighting ceiling at 16:9 | Base paths per pixel | Secondary bounce limit | Default GPU budget |
| --- | ---: | ---: | ---: | ---: |
| performance | 640×360 | 1 | 2 | 16.67 ms standalone; 15 ms with `--ultra` |
| balanced | 960×540 | 1 | 3 | 30 ms |
| quality | 1280×720 | 1 | 4 | 45 ms |
| native | output size | 1 | 3 | fixed |
| reference (separate renderer) | output size | 4 | 8 | fixed |

### Adaptive Ultra

`build/Alice.app/Contents/MacOS/alice --ultra` targets 60 fps, leaving some of the 16.67 ms frame for other work. It doesn't cap the game or lower camera resolution. Lighting can lose fine detail in motion. `+set r_ptQuality balanced` restores the former Ultra sampling and budget. `+set r_ptBounces N` changes just the bounce limit. `+set r_rtBudgetMS N` changes the GPU target in milliseconds (25 means preset default, 0 fixes the ceiling); positive `r_rtScale` locks a fraction of the output instead. Fixed runs bypass learning.

The controller starts below the maximum on large displays. It measures incremental GPU completion times, ignoring the first few frames after history resets. Every eight samples it drops the extremes and checks the rest. A substantial overload lowers the grid immediately; a marginal miss needs two windows. Increasing quality takes sustained headroom, with a cooldown after reductions. Compatible changes keep the output-sized buffers and reproject only the unlit, triangle-checked static paint. Indirect lighting history resets, including on camera cuts.

After a stable run the renderer remembers a starting grid for that map, GPU, output size and sampling settings. These are small, optional `lighting/*-pacing.plist` files in the profile, written at scene teardown or quit, never in the render loop. With Alice closed you can remove just these hints to retest cold starts. Hidden tests use their own `test-profile`.

### Rendering controls

- **Sharpness:** `r_ptSharpness` is a live integer from `0` (previous image) to `100` (strongest), default `50`. Try `set r_ptSharpness 75` in the console, `tools/alice-ctl set r_ptSharpness 75` with `--control`, or `+set r_ptSharpness 75` at launch. No restart or new texture pack required. This is separate from the lighting resolution and does not reset accumulation. Very high settings can emphasize grain; compare while panning, not just at rest.
- The native-detail path uses the stabilized primary texture to restore local contrast in the final world image only where the visible gradient agrees. It limits the effect around bright lights, hard edges and antialiased corners. The result never enters temporal history. For `enhanced`, `hybrid` and scaled outputs without matching material data, the filter uses a bounded screen-space alternative. `reference`, original Metal, GL, debug views, raw paths (`r_ptDenoiser 0`), the comparison's original pane and UI are not sharpened.
- **1:1 diagnostic:** `+set r_ptQuality native` selects the same live integrator, sample count, bounce limit and denoising as Balanced, but locks the lighting grid to the drawable. No upscaling or automatic reduction. It takes precedence over `r_rtScale` without changing that setting. Reference is a different renderer, not this preset. For a matched test, use the same camera and materials and switch between `set r_ptQuality balanced` and `set r_ptQuality native` in the console. Wait for the lighting history to settle after each switch. At 1080p, look for `1920x1080 -> 1920x1080` in the terminal. This costs substantially more time and memory, especially on Retina; try a 1280×720 window first.
- **Output size:** `+set r_fullscreen 0 +set r_mode 3` requests a 1280×720 window; `r_mode 5` requests 1920×1080. Desktop fullscreen instead follows the display. `+set r_macHiDPI 1` requests a high-density Metal drawable. On a 2× display this costs four times as many visibility pixels for the same window. The default is off. Read `Alice display:` for actual drawable dimensions, not necessarily the panel’s physical resolution.
- **Lighting size:** the automatic budget adjusts this grid, never the default pathtraced silhouette, textures, depth, UI or simulation. At 1080p, Quality can step down to 960×540 but no lower; it no longer trades below Balanced’s ceiling for a second sample. Budget overruns are possible. Use `r_rtScale 0.25` through `1` for a fixed fraction of each dimension. `r_rtScale 1` traces all paths at output size and is expensive. `r_rtBudgetMS 0` locks the preset ceiling; the normal value `25` selects the preset's time budget. `ALICE_PROFILE=1` enables separate game and GPU timings.
- `r_ptBounces 0` and `r_ptSamples 0` select the defaults. Override with 1–12 bounces and 1–16 paths per pixel (up to 64 per frame in reference). The real-time paths share the first hit. `r_rtGI 0` is a direct-only diagnostic; it stops **all** continuation, including transmission. The Enhanced effect strength knobs do not tune the replacement BSDF.
- **Reconstruction:** default `r_ptReconstruction 1` for `pathtraced` with history and denoising. `+set r_ptReconstruction 0` restores the previous temporal/spatial pipeline and sampling policy in the same build. Both are full lighting replacement; neither selects `hybrid`. Changing this setting discards prior lighting state.
- **Extra paths:** with reconstruction and preset samples (`r_ptSamples 0`), `r_ptAdaptive 1` permits **one** additional path at selected pixels. This is separate from changing resolution. First-hit water/glass resolves both Fresnel branches with explicit weights. Elsewhere a rotating tile mask allocates extra work to poorly covered, relit or unusually noisy pixels. Stable pixels keep their normal sample; every pixel still gets a base path. Set `r_ptAdaptive 0` or any explicit `r_ptSamples 1`–`16` to lock the path count. In this case water/glass uses stochastic Fresnel selection, not the two-branch virtual reflection track. CLI `compare` always traces exactly 1 and 8, not adaptive extras. Both toggles work in the console and with `tools/alice-ctl set`. Use `r_rtBudgetMS 0` as well to hold the lighting grid fixed for comparisons.
- `r_ptReSTIR 0` evaluates the local discrete light set explicitly. `r_ptDenoiser 0` disables radiance reconstruction. `r_rtHistory 0` disables inter-frame reuse. `r_rtOffscreen 0` removes the supplemental culled-model/brush queue, not the full static world. `r_ptUpscaler metalfx` requests temporal reconstruction of a **lower-resolution image** instead of the native-detail path when available with history and denoising; `spatial` stretches the low-resolution image with a linear resolve. These alternatives are for comparison or to save the extra rays. The terminal reports the actual choice. Hybrid uses a spatial resolve.
- Reference uses independent jittered camera samples, an arithmetic mean in linear float32 and no direct-light reservoirs, temporal reprojection, denoising or MetalFX. Changes to the camera, poses, lights or time-dependent materials interrupt accumulation. `r_ptFreeze 1` holds the renderer's world snapshot once the camera settles, until the view changes. **It does not pause the game, UI or effects.** Watch for `Metal reference: ... accumulated spp` in the terminal. Use a stationary view and an affordable resolution.
- `r_ptStripBake 1` clears lightmap IDs and coordinates after calibration. It does not erase the calibration or alter the installed game data. For an exact same-tick test use the hidden harness below.

## What the camera sees

The main-view backend collects geometry without drawing a lit world underneath it. `src/mac/scene.c` submits the static BSP independent of the visible leaf set, posed and deformed geometry, moving brushes and a supplementary queue of culled actors. `src/mac/metal.mm` builds static and per-frame acceleration structures and tracks corresponding triangles. The path-traced world is **not** screen-space. Rays see geometry outside the view; objects omitted by the game's client snapshot cannot be recovered. The supplementary queue is bounded.

In hybrid mode the first pass supplies position, material, UV and motion, not baked shading. In pathtraced and reference modes camera rays generate those attributes. `src/mac/path.metal` uses the same material and lighting functions for the world and animated actors. It resolves color and depth before the native overlay pass for decals, sprites, particles, some blends, view effects and UI. These artistic layers are not general path-traced objects. The path tracer handles cutouts, material-dependent gloss, emissive triangles, selected glass/water interfaces, sky-camera geometry, scrolling layers and analytic cloud domes. It does not translate every arbitrary legacy shader program.

For `detail`, a scaled grid supplies separate diffuse illumination and specular radiance. Stable output-size camera rays select the visible surface, full-size depth and texture footprint. A material/normal/plane check prevents lighting from a different object being interpolated onto a silhouette. A thin hit without compatible taps gets local direct light, emission, ambient and fog rather than the background’s lighting; it lacks the full indirect/refraction solution. Sky rays sample the environment directly. Camera rays are generated relative to the eye. Texture filtering uses the principal axes of the projected texel footprint, with up to four trilinear taps along the long axis. Slopes, roughness and metallic parameters have their own mip chains, and online slope estimates use filtered samples. The shared atlas stores mip chains, usually up to a 1024-pixel longest side (512 after 256 MiB of texels); it does not promise every 4× source at full size. The final pass lightly smooths high-contrast stair steps, not the whole scene. This is not supersampled coverage.

With denoising and history enabled, real-time path tracing also reprojects **unlit texture color** for static opaque surfaces. A cubic 4×4 footprint must match the same triangle on every tap. Animated or scrolling textures, cutouts, moving models, water, glass, sky and the UI are excluded. The renderer does not blend previous lit frames into the current one. The default resolve tracks this at drawable size, even with a smaller lighting grid. MetalFX has its own reconstruction. The new history costs 16 bytes per tracked pixel (about 32 MiB at 1080p). The lighting filter separately allows longer reprojection distances along receding static triangles. New pixels without usable lighting history get an explicit local-light evaluation, as they do on cuts.

The shared map fit measures lighting from the original data. The replacement integrator uses a per-map gain and ambient floor, not the local baked lightmaps, light grid, per-vertex lighting, spatial residual probes or an already-lit framebuffer. The original lighting can influence **calibration** and shading can remain painted into albedo. Removing runtime bindings is not the same as recovering the artists' original light rig.

At full Looking Glass local color (Ultra), the fitted floor estimates light beyond the selected bounce limit. Only a diffuse surface at that limit receives it; the contribution reaches the camera through the path's actual materials and visibility. At zero bounces, or for a direct-only fallback, the first surface is the last one. Turning off bounces alone therefore does **not** isolate direct lighting. For a diagnostic comparison, isolate both the bounce count and the floor. At local color 75 and below, the earlier per-hit treatment is unchanged.

The integrator mixes Lambert and GGX sampling, explicit light sampling, power-weighted emissive triangle sampling with MIS, and Russian roulette on longer paths. The local light set contains up to eight ranked static sources per triangle, current dynamic lights and sun. With `r_ptReSTIR 1` and denoising enabled, pathtraced static first hits use a stratified draw from that complete local set. Selection is weighted by the unshadowed **diffuse plus specular** response, not just incidence and source brightness. Each 4×4 block spreads its phases across the distribution, rotating on every sample. Replacing those draws with arbitrary neighboring light IDs would undo this spacing. Posed primary hits and hybrid still combine fresh reservoirs with validated temporal and neighboring proposals. Later bounces normally sample a fresh reservoir. At the first bounce behind a smooth water/glass interface the live denoised path evaluates the full local set, which can add shadow rays. The first lobe/Fresnel and scattering directions use a separate scrambled low-discrepancy sequence. No previous frame is frozen in play. The earlier reconstruction used reprojected pixel estimates, a 5×5 surface-aware pass and one dilated variance-weighted pass. See below for the current pipeline. Adjacent triangles may share lighting on compatible surfaces. Single outliers do not reset history. A hard cut rejects stale data and seeds the first visible surface with an explicit local-light evaluation. The real-time path bounds bright outliers. Both renderers approximate fog with extinction and prescribed in-scattering, and approximate transmission with Fresnel interfaces, tinted shadow rays and water absorption rather than a nested volumetric simulation. The independent reference **shares those scene and transport assumptions**. It measures sampling and reconstruction differences, not physical ground truth.

### Real-time reconstruction on Metal

- **Motion:** project a locally planar virtual image through the reflector using the first specular hit distance. Carry previous triangle IDs and barycentric poses of the reflected object, and compensate for motion of the reflector (including changing wave normals). Check both IDs and hit range in the previous frame before accumulating. Rough surfaces fall back to surface motion. Transmission and reflection have separate histories, with transmission occupying the otherwise unused diffuse channel of a dielectric. Wave curvature, layered glass and multi-mirror paths are still approximations.
- **Response:** each lobe adapts its history length using coverage, moments, animation and camera travel. The renderer compares old and new dynamic-light flux at the receiver rather than treating a bright Monte Carlo draw as a light change. For dominant sampled lights, a posed shadow change must match the light ID and survive a non-jittered visibility check. This does not detect every indirect change. A 5×5 prefilter, stride-two repair using better-established neighbors and a stride-four variance pass work on separate illumination channels before the primary texture is applied. They check surface compatibility and virtual discontinuities. The spatial output is not written back as next frame’s temporal estimate.
- **Beyond screen history:** a GPU table of 65,536 world-space cells learns demodulated diffuse illumination at static secondary receivers from **freshly traced** lighting. Validate triangle, 8-unit voxel, proximity, normal and age (at most five frames). Separately retain a sampled continuation direction, PDF, static third hit, distance and incoming radiance. For at most two frames, retrace the connection in the current scene and check its endpoint, then reevaluate the BRDF and fog. A valid replay replaces 35% of the corresponding fresh contribution, never an additional copy of the bounce. Still trace the rest of the fresh path. This is bounded, **biased** sharing, not full ReSTIR PT, a learned denoiser, or a cache of the original game lighting. Only eligible diffuse receivers participate. Highly dynamic views can have no cache hits at all.
- **Lifetime:** elect one deterministic update per slot from rotating 2×2 groups. Publish only after all lookups finish. Light-set changes clear the cells; cuts, resize and incompatible configuration changes invalidate the histories too. A diagnostic replay may populate scratch but cannot advance the live cache. Reference, hybrid, raw and no-history paths bypass this pipeline. Extra storage is about 48 bytes per lighting pixel plus 4.25 MiB. In hidden audits, `Reconstruction:` reports virtual reuse/attempts, posed hits, resets, cell reads, accepted continuations, extra paths, repaired pixels and shadow changes. `Path audit: ... spp` is the base count.

### Layered surfaces and torch-gnome lights

The village backpack lamp uses the authored `torchgnome_ball` shader: a turbulent base, scrolling additive swirl and alpha cover. The carrier, band and locks are separate materials, even where they share a texture. The animated lamp is an area emitter, visible to camera and bounce rays in addition to the model’s existing tagged light. The deterministic visible surface bypasses temporal smoothing and retains full drawable detail. This is not a blanket brightness boost or support for every multi-stage shader.

The [shared layer translator and regression audit](mac-material-audit.md) also handles ordered glow, covers, animated texture coordinates and reflection inputs on world and actor materials. All 53 additive shaders encountered in 36 stock boots use the translator. Decorative radiance is visible without also registering a new area source for every mask. Water and glass transmission and native overlays are separate.

Regression: `python3 tools/smoke-mac.py --app --metal 10 --map wchess2 --frames 144 --torch --verify-bake`. The private runner uses the stock `actor c_torchgnome` command to get a reproducible view without a save. Inspect the resulting lamp and band in the saved capture; the test checks rendering and bake independence. Repeat with `--scale .5` for native detail, or `--metal 0` instead of `--metal 10 --verify-bake` for the original material.

## Optional offline materials

**Selective high-resolution pack:** see [texture augmentation](mac-texture-augmentation.md). Launch with `+set fs_game augmented` if installed. It keeps physical detail at original resolution; slope attenuation follows the detail map's own mip footprint, not the enlarged paint. The following **relit** workflow remains a separate alternative. Use one `fs_game` at a time.

```sh
python3 tools/materials.py --remacri --models --estimate
python3 tools/materials.py --remacri --models
open -n build/Alice.app --args --renderer pathtraced +set fs_game relit
```

The worker needs NumPy, Pillow and `build/game`. Use that same game folder in the app. It writes only a local `build/game/relit/` overlay and manifest. `--remacri` prefers **already cached** outputs from the [separate upscaler](mac-roadmap.md#offline-remacri-4); it does not fetch models or start inference. Without that flag originals are used. `--map NAME` limits direct BSP textures; `--models` adds model textures. `--depaint` from 0 to 1 (default 0.35) controls bounded broad shading removal while preserving alpha. The `pt/` maps pack tangent slopes, roughness and a metallic prior using local contrast and classification. This is heuristic, not learned inverse rendering. Omit `+set fs_game relit` to use the originals and online material estimates. Do not redistribute private data, captures, generated assets or weights.

## Reproducing the checks

Use a current Release app, the supplied 36 maps and a separate instrumented `build/asan` for `debug`. Run sequentially, since the hidden processes share `build/game/test-profile`. With Pillow and NumPy installed:

```sh
bash tools/validate-path-mac.sh                # main stages, including debug (excludes noise/sweep/stability)
# Or run in stages, omitting debug if the instrumented build isn't installed:
for part in maps compare profile regression controls report; do
    bash tools/validate-path-mac.sh "$part" || break
done
python3 tools/report-path-mac.py --maps-only   # only needs the maps stage
bash tools/validate-path-mac.sh sweep          # separate 720p moving-camera test (~425 MiB)
bash tools/validate-path-mac.sh noise          # fixed-scene sampling test (~21 MiB)
bash tools/validate-path-mac.sh stability      # mirror, target, occluder and lamp (~106 MiB)
```

`stability` uses the real Metal path pass with a deterministic test-only room in the isolated hidden runner. `wchess2` supplies a boot context, **not** the test geometry. A mirror sees a red target behind the camera. Translate the eye sideways, move only the target, remove a green blocker, then turn a light on and off. Compare 640×480 old/new renders to **same-tick**, eight-path, no-history shots in fixed regions excluding the HUD. `tools/report-stability-mac.py` checks the motion/reuse counters and errors and writes `build/reconstruction/stability.png`. Low error does not mean an exact physical solution: the target has finite samples and spatial filtering. Other smoke tests accept `--legacy` and `--no-adaptive` for matched comparisons.

`noise` isolates sampling fluctuation from simulation or camera motion. On the final hidden tick the renderer replays the same acceleration structure, posed geometry, camera, textures, animation time and lights. It starts with empty history and zero motion even for posed surfaces. After 32 settling frames it reads 64 consecutive **pre-overlay** frames, advancing path seeds and reusing history normally. `Path noise` reports the square root of the mean of per-pixel, per-channel temporal population variances, in 8-bit RGB levels. The score uses unrounded statistics; the private `-mean.ppm` and `-sigma.ppm` images show the temporal mean and 16× standard deviation (clipped for display). This measures stability, not accuracy or responsiveness to changes. The extra passes and synchronous readbacks are for testing only, not profiling. This is separate from the live same-tick one-versus-eight `compare` control.

For one map, use `python3 tools/smoke-mac.py --app --metal 10 --quality balanced --materials --noise --frames 96 --map wchess2` (omit `--materials` without `relit`). Repeat with `--no-gi`, `--no-restir` or `--samples 8` to isolate continuation, discrete light selection or sample count. Use `--timeout 150` for expensive tests. Do not mix with `--motion`, `--verify-bake`, `--profile` or `--metalfx`. The script saves separate `build/smoke-*-noise` folders by settings; move old results aside before repeating identical settings, including when only changing resolution.

`sweep` captures 12 consecutive steps of a 0.43°/frame yaw, followed by cut/return and held-frame checks. It runs Balanced and Native on `wchess2`, `wforest`, `hatter1` and `fortress1`, using the optional `relit` overlay if its manifest exists. `tools/report-sweep-mac.py` maps 10 static wall and floor patches through the logged projection matrices onto the same first-frame rays, excluding actors and UI. It rejects camera translation. MAE and p99 measure absolute changes in 8-bit RGB over 11 **moving** frame pairs per patch. `edge` is the mean absolute neighbor contrast in each aligned temporal mean, a check against merely blurring the texture. Lower MAE is steadier, not necessarily more accurate: reprojection interpolation, highlights and genuine lighting changes also contribute. Cut and held frames are not part of this score.

The full release report reads existing local logs and captures into `build/path-report.json`. `--maps-only` writes `build/path-maps.json`. Run the other stages to create the inputs, not concurrently. `report` is not a substitute for running `regression` or `debug`. The profile stage enables the ray audit on the final capture only. It can affect the last timing window. A missing command completion, replacement fallback, missing ray counts or mismatched paired world fails the smoke check.

## Local results — Apple M3 Pro

### Reflection-aware reconstruction (current)

Release, Balanced with `relit`. At 640×480 the unweighted mean of the eight per-map temporal RMS scores fell from **0.3389 to 0.2582** (24%); every tested map improved. Chess-floor and water patches defined below went from 0.377 to 0.248 and 0.877 to 0.443. Frame-mean edge contrast changed by −0.09% to −1.56% across maps. The 720p ten-patch rotation test stayed at 0.62 aligned MAE and 3.34 edge contrast. Static noise improvement is not a blanket claim about motion.

| Controlled fixture, mean absolute RGB error (0–255) | Previous | Current |
| --- | ---: | ---: |
| Sideways motion in mirror | 11.99 | 3.70 |
| Moving object in reflection | 23.94 | 7.07 |
| Newly uncovered wall and shadow | 11.24 | 1.35 |
| Lamp on, first frame | 81.68 | 0.96 |
| Lamp off, first frame | 40.08 | 1.47 |

Fixed 960×540 lighting, 1280×720 output, 241 frames, median of post-warmup `Alice frame` p50 windows (ms, including waits). `--legacy` restores the old algorithm but still uses the new compiled shader. The earlier package is a separate baseline. These are short local measurements, not guaranteed frame rates. Under the normal adaptive-resolution budget, expensive scenes can still step the lighting grid down.

| Map | Earlier package | Current `--legacy` | Current default |
| --- | ---: | ---: | ---: |
| wchess2 | 25.54 | 27.36 | 30.39 |
| fortress1 | 24.60 | 26.88 | 28.54 |
| potears2 | 28.53 | 30.61 | 35.52 |

The measurements below are earlier milestones, not a rerun of every map and preset with this reconstruction.

### Fixed-scene lighting stability (prior sampler)

Balanced, 640×480 (matching path grid), 1 spp, 3 bounces, `relit`. Same hidden replay on the old sampler and the updated packaged app. Lower indicates less temporal noise, **not** necessarily a closer match to reference. Each row is whole-view temporal RGB RMS in 8-bit levels, averaged equally across maps in the final row.

| View | Before | After |
| --- | ---: | ---: |
| wchess2 | 0.633 | 0.361 |
| wforest | 0.315 | 0.247 |
| utemple | 0.230 | 0.158 |
| potears1 | 0.142 | 0.094 |
| fortress1 | 0.542 | 0.346 |
| hatter1 | 0.617 | 0.392 |
| gvillage | 1.062 | 0.732 |
| potears2 | 0.708 | 0.381 |
| Mean | 0.531 | 0.339 |

Before the change, `wchess2` scored 0.657 without continuation, 0.251 with all discrete lights evaluated, and 0.276 at 8 spp. Thus light selection was a major contributor, not just indirect light or pixel count. For the chess floor `(365,313)–(452,355)` and `potears2` water `(25,328)–(107,427)` (top-left inclusive, bottom-right exclusive) the RMS estimated from the quantized sigma images fell from 1.05 to 0.38 and 1.79 to 0.88 respectively. Rare glossy hits, secondary transport, actor edges and water remain noisy. Time-varying scene content is **not** measured here.

The matched 720p pan across 10 patches changed from 0.64 to 0.62 MAE for both Balanced and Native. Aligned edge contrast went from 3.35 to 3.34 and 3.34 to 3.34 respectively. The Balanced chess floor changed from 0.66 to 0.56. Do not expect a 36% reduction in all changes during motion. In short 241-frame fixed-grid 720p profiles (960×540 lighting) under this session’s conditions, the median of the GPU p50 windows went from 76.3 to 75.6 ms on `wchess2` and 71.9 to 70.4 ms on `fortress1`. These were slow runs even before the change, not comparable to the historical profiles below. No measured slowdown on those views is not a guarantee of performance elsewhere, especially on water.

### Moving-camera texture stability

Fixed 1280×720, 1 spp, 3 bounces, `relit`, matched slow pans before and after the footprint and texture-history change. Equal-weight means across the 10 patches; p99 is averaged across the per-patch percentiles. Values are 8-bit channel levels.

| Preset | Moving MAE before → after | p99 before → after | Aligned edge contrast before → after |
| --- | ---: | ---: | ---: |
| Balanced | 0.94 → 0.64 | 4.50 → 2.80 | 3.39 → 3.35 |
| Native | 0.95 → 0.64 | 4.50 → 2.80 | 3.38 → 3.34 |

On the `wforest` floor, Balanced dropped from 1.36 to 0.76. With original textures, the new Balanced run averaged 0.64. No old texture samples were counted on the 24 cut/return frames in these three packaged runs. At a fixed 960×540 lighting grid and 1080p output with `relit`, median game-frame time in the two 360-frame startup profiles changed from 27.7 to 29.1 ms (`wchess2`) and 27.7 to 29.0 ms (`fortress1`), excluding the first two 60-frame windows. These timings are **not** sustained panning benchmarks. Tests isolate static texture shimmer, not all aliasing on foliage, animated materials or thin geometry.

The broader measurements below are from earlier builds, before this camera-motion change. The updated build was rechecked with targeted scaled and native lightmap proofs (40 comparisons, no differing pixels), hybrid, reference, alternate upscalers, history/denoiser off and two instrumented motion runs.

### Coverage

- **36/36 maps in each replacement visibility mode.** Scripted pans with two abrupt turns in pathtraced mode, ten checked frames per map, plus one hybrid check per map. `--verify-bake` repeats the same world pose, inputs and sampling sequence with lightmap bindings removed after fitting, before overlays and without external temporal scaling. **0 changed output pixels across 396 comparisons** at 640×480. Pathtraced counted 307,200 first rays per audited frame; hybrid counted zero. The test does not remove painted texture shading.
- **72 cut/return frames:** no old radiance or temporal light reuse. All 36 maps recovered reuse; median sampled acceptance during the final four captures was 98.92%. This is a history test, not a guarantee of invisible ghosting. The script changes the view; gameplay, effects and cinematics keep running.
- **10,184 source lights** across the 36 maps. The 360 audited camera-ray frames counted 110,592,000 primaries, 183,351,195 continuation rays including 86,929,240 past the first continuation, 2,284,033 refractions and 2,448,507 visible area-light samples. Subsequent bounces, posed shadow blockers and supplementary geometry registered on 36 maps, dynamic-light contributions on 24, area samples on 21, alpha holes on 19 and refraction on 6. These are counts in the sampled views, not claims about every material or every level event.
- The native comparison exposed a flat fallback instead of the scrolling sky on `grounds1`. The replacement now projects rays onto the authored cloud shell, applies the animated texture scales, scrolls and sine modulation, and uses the result on camera and indirect paths. `grounds1`, `grounds2`, `keep`, `qlair`, `tower1` and `tower3` all registered the two cloud stages. `wforest` uses a different sky-camera model.
- **1,648 optional material pairs** generated locally, using two cached 4× inputs. The app loaded 61 detail maps on `wforest`, 69 on `gvillage` and 45 on `hatter1`. No bulk neural conversion.
- The instrumented build passed the scripted path-traced motion checks on all 36 maps. The Release app passed the map transition, video restart, fresh-process save/load, title, muted decoding, simulated input, Enhanced, native Metal and GL checks. These are bounded tests, not a start-to-finish playthrough.

### Independent samples

Separate launches, same scripted 96-frame clock and view, fixed 640×480. The reference capture traces a fresh 32 paths per pixel on the chosen tick, six bounces, no prior history. The real-time runs use one path and three bounces. `raw` disables the denoiser but keeps direct-light sampling. Mean absolute differences use 8-bit RGB in the central 75% × 80% crop. The direct-only change is between real-time GI on and off, not a reference error. Poses, effects and timing can still differ between processes.

| Map | Raw vs reference | Filtered vs reference | Filtered PSNR (dB) | Direct-only change |
| --- | ---: | ---: | ---: | ---: |
| hatter1 | 22.11 | 1.93 | 37.27 | 5.93 |
| wchess2 | 17.09 | 1.49 | 40.19 | 2.97 |
| wforest | 4.30 | 0.87 | 39.66 | 1.46 |
| potears1 | 1.90 | 4.03 | 31.66 | 1.19 |
| fortress1 | 9.16 | 1.55 | 37.10 | 2.58 |
| skool1 | 4.62 | 0.96 | 42.21 | 1.97 |

Mean error fell from **9.86 to 1.80**. `potears1` is an exception: filtered error increased around the bright water effect. Low-sample noise, lag on changing lighting and small bright surfaces remain limitations. The separate held `hatter1` test accumulated **288 spp** at half scale with eight bounces.

### Clarity during gameplay

The old adaptive mode reduced the primary image and the lighting together. On the old build, a full-rate grid brought back more texture and silhouette detail, but conspicuous speckling remained. In the 720p `relit` motion track, at exactly the same half-scale setting, switching builds reduced successive-frame mean absolute RGB change in the actor crop from **1.81 to 0.49** (`wchess2`) and **0.96 to 0.33** (`wforest`). On the chess floor, the difference between the first frame back after a cut and the settled view fell from **16.77 to 1.67**. These are local before/after observations; the previous build is not needed by the ongoing test suite.

The `controls` and `report` stages compare the following **current build** alternatives with original materials. All variants output 1280×720. The half-rate configurations integrate paths on 640×360. Each value is an 8-bit RGB mean absolute difference. Native error compares Alice's fixed crop at tick 39 with a 1280×720 path grid, **not** with a noise-free reference. Held change is the mean over the three successive frame pairs from ticks 36 to 39. This includes any real actor movement or lighting changes; it is not a direct camera-shake measurement.

| Map | Resolve | Actor error vs 1× | Actor held change | Floor held change |
| --- | --- | ---: | ---: | ---: |
| wchess2 | MetalFX temporal | 4.74 | 2.08 | 2.81 |
| wchess2 | spatial | 3.25 | 0.48 | 0.33 |
| wchess2 | **native detail** | **1.87** | **0.50** | **0.33** |
| wchess2 | 1× | — | 0.49 | 0.37 |
| wforest | MetalFX temporal | 3.71 | 0.77 | 0.20 |
| wforest | spatial | 2.80 | 0.30 | 0.06 |
| wforest | **native detail** | **0.84** | **0.33** | **0.06** |
| wforest | 1× | — | 0.29 | 0.06 |

Each `native detail` check reported **921,600** output visibility rays **in addition to** the 230,400 primary hits/misses for the lighting grid. At most 0.14% of output pixels needed the thin-surface fallback on these 20 frames. The 2× drawable check at `r_mode 0` produced 1280×960 with 1,228,800 visibility rays and zero changed pre-overlay pixels in the paired lightmap test. The tests use hidden windows, not a physical display or an interactive playthrough.

### Original look and motion controls

Across all 36 maps on the final tick, median crop luma was **32.07** with native Metal and **43.09** with replacement paths on the 0–255 display scale. Median per-map RGB MAE was **13.15**. The largest differences were `gvillage` (29.00), `potears3` (27.21) and `grounds2` (25.01). This check includes scripted cameras, fog, bloom-like effects, texture differences and moving poses, not just direct light. The replacement is generally brighter. It does not reconstruct the exact original contrast, sky or color grade.

On `wchess2` and `wforest` separately, disabling history eliminated temporal reuse, disabling ReSTIR eliminated both kinds of reservoir reuse, and disabling the supplementary queue eliminated its hits. All four scaled and full-rate test configurations recovered reuse after the cuts. These controls check that the switches affect the intended paths, not that every motion vector or disocclusion is correct.

### Sustained performance at 1920×1080 output

Apple M3 Pro, packaged app, hidden window, fixed-time game clock, default native-detail resolve. Six separate **1,200-frame** runs. Each checked output had 2,073,600 visibility rays in addition to the multibounce path grid. The lighting grid stayed at its ceiling on both test maps for all three presets.

The controller previously used start-to-end GPU command-buffer latency, which can include overlapping work from up to three in-flight frames. That counted time more than once. For example, on an earlier run of the detail build both Balanced grids fell to 480×270. The new path controller measures `end − max(start, previous frame end)` for completed frames, excluding idle gaps and non-frame submissions. `ALICE_PROFILE=1` reports **Metal interval** (the controller input), **Metal GPU** (the latency diagnostic) and **Alice frame** (game frame including waits). These numbers overlap. Do not add them, or infer displayed FPS or input lag from command-buffer latency.

Times below are medians of the p50 and p95 from 60-sample windows after skipping two warm-up windows. The worst interval is the slowest remaining window p95. All times in milliseconds.

| Preset | Map | Lighting grid | Interval p50 / p95 | Worst interval p95 | Buffer latency p50 | Game p50 / p95 |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| performance | wchess2 | 640×360 | 13.86 / 14.23 | 14.51 | 40.44 | 13.82 / 14.26 |
| performance | fortress1 | 640×360 | 15.64 / 16.04 | 16.55 | 42.91 | 15.54 / 16.23 |
| balanced | wchess2 | 960×540 | 27.88 / 28.71 | 29.19 | 81.90 | 27.91 / 28.62 |
| balanced | fortress1 | 960×540 | 28.33 / 28.94 | 29.63 | 81.97 | 28.24 / 29.09 |
| quality | wchess2 | 1280×720 | 46.32 / 47.25 | 48.06 | 137.90 | 46.33 / 47.23 |
| quality | fortress1 | 1280×720 | 45.07 / 46.16 | 46.87 | 132.09 | 45.00 / 46.18 |

Use Performance for faster motion, Balanced for more lighting detail. Quality favors extra light samples across the screen and a fourth bounce over frame rate; it can exceed its 45 ms budget. These are measurements on one device, not guaranteed displayed FPS, native 1080p multibounce tracing, physical Retina presentation, or a full thermal endurance test.
