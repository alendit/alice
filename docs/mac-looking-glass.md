# Alice Mac — Looking Glass and surface relief

From the checkout, quit the previous game and start **Ultra**:

```sh
build/Alice.app/Contents/MacOS/alice --ultra
```

This uses the [installed private packs](mac-reconstruction.md), path tracing, Ultra geometry, Looking Glass lighting, local color (100), portrait lighting (100) and traced relief. No audit directory or saved preference is involved. Append `+map wchess2` for masonry or `+map hedge2` for the garden gate. Look beside a lamp: the joints should move relative to the faces as you sidestep. For [side-by-side comparison](mac-comparison.md) append `--compare original`.

Ultra now [targets 60 fps](mac-path-tracing.md#adaptive-ultra) with two bounces. Append `+set r_ptQuality balanced` for the previous three-bounce preset or `+set r_ptBounces 1` for faster lighting. For a 1:1 lighting test use `+set r_ptQuality native`. The adaptive presets keep full-resolution visibility, not full-resolution lighting.

### Individual controls

Use `--renderer pathtraced` and the separate geometry, lighting, relief and `fs_game` settings **instead of** `--ultra` for component tests. Color, portrait, bloom, motes and quality controls work with either form.

| At launch / map load | Choices |
| --- | --- |
| `--lighting` / `r_ptLighting` | `original` (default), `cinematic` (restrained), `wonderland` (moonlight and warm magic), `nightmare` (red/green) |
| `--relief` / `r_ptRelief` | `original` (default, existing material path), `normals` (new slopes and material response), `traced` (also height intersections and local self-shadowing) |
| `+set r_ptBloom 0` | Disable selective glow without removing the lighting or mist |
| `+set r_ptMotes 0` | Disable lantern fireflies and optional stylized garden seals; the original pink spark and the lights stay on |

Use either the named flag or its cvar, not both. The settings are independent of [geometry](mac-geometry.md) and [sampling](mac-path-tracing.md). To compare to the previous path tracer, leave everything else in place and use `--lighting original --relief original`. To isolate relief, hold the light fixed and vary **only** `--relief`. The default double-click renderer is unchanged. Styles work with `pathtraced`, `reference` and `hybrid`; the last only supports the normals tier. For a still in `reference`, add `+set r_ptFreeze 1`: animated lights otherwise prevent unlimited accumulation. Freeze holds the rendered snapshot, not game time.

## Local color and portraits (live, optional)

`tools/alice-look` uses `--ultra` with Performance quality, one bounce and live controls. See [lighting presets](mac-lighting-presets.md) for a one-command comparison and live switches.

With `--lighting wonderland`, try `+set r_ptLocalColor 75 +set r_ptPortrait 100` on the same launch line for warm foregrounds and a moonlit distance. Use `100` instead of `75` for fully local color. Both are **independent** live integers from 0 to 100. With the individual `--lighting wonderland` flag, both default to **0**. `--ultra` sets 100/100 unless you override them. The 75/100 combination restores the previous Ultra palette. They do not change the renderer, resolution, sharpness or texture pack. Change them in the console or via `--control` without reloading the map:

```text
set r_ptLocalColor 75
set r_ptPortrait 100
```

```sh
tools/alice-ctl set r_ptLocalColor 75
tools/alice-ctl set r_ptPortrait 100
```

* **Distant moonlight (75, optional)**: the lens no longer adds indigo to the nearest shadows. Between 128 and 560 game units it gradually brings back some moonlight. At and beyond 560 units it retains about 58% of the previous shadow treatment. The transition uses the first visible surface on each camera ray, not a screen gradient. An occluding character stays in front of this effect. Bright lamp cores remain protected. This is an artistic depth grade, **not** another scattering pass. This preset retains the stylized cyan/gold palette, stronger mist, projected patterns, garden seal and broader bloom.
* **Local color (100, Ultra default)**: the regional moonlight multiplier is neutral at its existing luminance. The lens no longer adds indigo to shadows. From 75 to 100 the stylized lighting fades out. At 100 static points, spots and sunlight use the map's RGB ratios converted from display to linear light. The map fit controls luminance, not hue. Keeping only the brightest channel while squaring RGB ratios discarded light, especially for saturated sources. Now one scalar rescales all three linear channels to the fitted luminance (Rec. 709 weights), before falloff and visibility. This changes neither exposure nor the separate mist and glass controls. Direct and bounced light use the same source. No hue or region earns an intensity multiplier, a pulse, a projected pattern, a garden seal or higher priority among the ten local scatterers. Emissive materials, including backpack lights, use their own shader colors and animation. Character edge lighting is separate.
* **Range and atmosphere**: weak spill from positive static points fades faster with distance, particularly where it skims the surface. The transition uses the geometric normal and respects the light's intensity cap. Bright cores, spotlights, subtractive lights and game effects bypass this adjustment. Local mist follows the light's color, with smaller, softer halos at full local color. Bare neutral fill points light the scene without a halo. Only matched lanterns get shafts. Actual map fog, blue sky and ice keep their own colors. Indirect fill applies at the bounce limit rather than at every surface. No extra sky pedestal is added indoors. Bloom favors the glass and its immediate surroundings instead of spreading across the room.
* **Game effects**: at full local color, pickups, altars and other dynamic lights use the game's RGB and range instead of a flickering gold lamp with an unlimited tail. A red pickup can cast blue light. Ordinary effects modulate the material. Additive effects can illuminate dark paint without adding a glossy highlight: Ultra projects the game's soft disk onto the receiving plane, fades it along the normal and converts its color to linear light. For light sources flush with a board, the existing shadow ray aims at the exposed part of the glow instead of the center buried in the board. Solid blockers can still cast shadows. Entity-only lights do not illuminate static map surfaces or mist. The localized air follows the source color without projecting a lantern pattern. Neither the effect nor its light depends on `r_ptMotes`. The original comparison pane and the 75 preset are unchanged.
* **Surface reflections**: the same 75–100 transition reduces the broad white sheen on dry surfaces. Ultra uses the roughness and metal estimates it already has, including the fallback for materials with no extra maps. A smooth dry surface is not automatically clear-coated. The renderer limits the peak of concentrated highlights as well as their total energy, including on patterned tiles. Pale paint on these surfaces carries more diffuse light while dark markings stay dark. It uses the original paint when reconstructing fine detail. Recesses in the relief catch less of the highlight. No texture names, new tags, extra rays or repacked assets are needed. Reflective shaders, water, glass, solid ice and portrait materials keep their own responses. As the camera moves inside a lamp’s glow, only that lamp’s mist fades out; it still lights the room.
* **Clothing**: at full local color, ordinary opaque character sheets receive diffuse fill instead of a gray additive rim. The full-resolution paint modulates the light, so pale cloth can pick it up without washing out dark folds. Matte pigment recovery excludes authored reflections, metal fittings, cutouts and layered effects. The face and blink sheets also move their soft fill to diffuse as portrait strength increases. Hair and eye highlights stay independent.
* **Portrait**: compare 0 and 100 at fixed local color. At intermediate settings, the broad tint from ordinary lamps recedes faster on the face and blink sheets. For local color `x` and portrait strength `p` normalized to 0–1, the face uses `x + p·x·(1−x)` for that source blend (93.75% at 75/100). The lamp core, magic, the regional moon and the lens still use the scene settings. Neither endpoint changes, and this is not a skin-color filter or a change to the texture. Alice's standard face and hair sheets use paint-dependent fill, narrower rims and separate gloss for skin, dark lines and locks. The open eye has a curved shading normal for actual reflections. The blink sheet has no extra eye lobe. These are painted eyes, not separate geometry; nothing adds a white dot or changes the art. Other characters, power-up variants and layered effects keep the old materials.

At full portrait strength, the standard hair uses a soft, directional sheen instead of the round highlight of a polished surface. Its axis follows the posed locks along texture V. A broad, warm rim keeps the silhouette legible without a white flash at grazing angles. Direct and bounced light use the same material; the sampler fades out the mirror proposal as the fiber response takes over. This adds no rays, texture pack or temporal blur. It does not change the face, clothing, power-up skins or scenery.

Changing either effective value starts a fresh lighting history, including reference accumulation. Give the temporal filters a moment to settle. Neither setting acts on the original comparison pane, UI or other lighting presets. To compare the scene treatment without changing Alice’s portrait shading, keep portrait at 0. `tools/smoke-mac.py` accepts `--local-color 100 --portrait 100` with `--lighting wonderland`; [the paired check](mac-comparison.md) includes a repeatable, staged front view as well as gameplay. The 36-camera regression checks settings, coverage, timing and stability, not the resulting palette. Use `tools/campaign.py --app --look depth` for 75/100 or `--look local` for 100/100. These are test profiles, not game launch flags.

## What the renderer changes

* The styled path samples area lights by fixture, then by triangle, with the same probabilities for reverse hits. Posed groups follow the entity/material instead of treating a subdivided lamp as hundreds of independent lamps. Small movements restrict history locally, while hard light steps reject stale indirect light. The coarser of two world-space radiance grids only supplies a fallback estimate, not a second path. The original lighting preset keeps the previous sampler.
* In the Ultra local-color range above 75, real-time path tracing stratifies the light choice on posed surfaces as well as fixed geometry. A moving sleeve or bow uses its own up-to-date light list rather than reusing a neighboring choice across the silhouette. This still samples one discrete source in the ordinary live path, not every light per pixel.
* Soft source shadows, character edge light and secondary illumination are evaluated in scene-linear light. The optional stylized palette varies by region and adds animated projections, **not** simulated refractive caustics. Local shadowed mist uses a lower-resolution integration near selected fixtures. Depth-tested motes and rings are decoration, not extra light sources. In Looking Glass, three fireflies drift independently around a hanging lantern when its glass encloses a static point light. Torch gnomes retain their animated backpack glow and lighting, but no fireflies or orbit ring. A bare point light does not spawn particles. The decorative garden seal is part of the stylized palette only.
* The lens pass selects visible emitters, not just bright pixels, for multi-scale bloom. At full local color the camera applies −0.45 EV to the HDR scene (including mist and bloom) before the film curve, then adds 7% saturation around display luma before the HUD. The adjustment fades in from 75 to 100. It does not limit light incident on a surface, modify the color of a light, or change the film curve. A bright piece of clothing or a white HUD element is not a light source.
* **Spotted violet mushrooms**: the six instances of the supplied `models/mushroom02/skin01` in Village form three groups, each paired with a violet point light. The model has no emissive stage. At full local color the renderer treats this one sheet as a visible fixture, using its painted bright areas for the cap and spots. It evaluates them once at display resolution on the live camera, and at the hit on reference and indirect rays. The original points still light the room. A nearby point can shine through this specific sheet inside its capped falloff region, regardless of hue, so the glowing cap no longer casts a solid black shadow from its own light onto the board and ground. Other blockers still occlude the light. There are no new point or sampled area lights. Other mushrooms and unrelated bright surfaces are not tagged.
* Looking Glass handles the hanging lantern's additive glass in the lens, before bloom. It tests four subpixel offsets against the scene depth without making the pane opaque or adding another light. At full local color the panes stay bright. Only the small patch around the original moving `sparkparticle` gives up some yellow light, so the pink highlight and its depth-tested halo remain visible without dimming the entire lantern. The spark is independent of decorative fireflies. `Metal lantern:` reports actual submitted triangles. `Metal lantern effects:` reports the matched sprites and submitted fireflies in audit captures. The same matched point lights the room. The metal ribs cast their full shadows on nearby beams and boards. Between three and seven housing radii the pattern softens into an average loss through the cage instead of projecting a giant cross onto the distant floor. Only the nearby lamp material may transmit those rays; other blockers still cast shadows. Sparse low-resolution samples on lamp frames blend toward shadow-tested direct lighting rather than brightening a bar from one barely supported sample. Other glass and the original style retain their previous behavior.
* The private relief pack has **466** reviewed world tiles, up from 166. It reconstructs height, slopes and conservative local maxima offline using the installed Ultra images. Fourteen tiles previously sourced from stock now use their reviewed 4× images. The default ceiling for new variants is 512²; ice and selected prominent variants retain up to 1024², as do the earlier maps. A companion packed normal texture is not required. These are estimates, not measured scans.
* Traced relief refines the camera and secondary-ray hit **inside** a planar BSP surface, with a depth cap of 3.5 game units and a shorter search on secondary hits. It checks the exit toward lights and continuation rays. It changes parallax, contact shadows and reflected surface detail, **not** collision or the outer silhouette. Eligible curves use normals only. Covered tiles are not displaced a second time by Cinematic geometry. Unsupported tiles retain the prior material.
* At shallow angles, raised detail can hide the surface behind it in regular rows. Displacement now fades gradually below about 35° above the plane. Camera rays also fade it when one display pixel spans several height samples along the most compressed direction. The native and reduced-resolution lighting passes use the same display footprint, so adapting the lighting grid doesn’t change the apparent depth. Filtered normal mapping remains independent. This works with the existing relief pack; no texture rebuild is needed.
* Each map has a separate 128 MiB relief atlas. Check `Metal look:`, `Metal relief: ... maps, ... bounded triangles, ... MiB, ... over budget` and `Relief audit:` in the logs. `Relief camera:` counts successful traced refinements separately for the lighting and detail rays on an audited frame. Atlas entries, secondary intersections and shaded normals alone do **not** show how much of the camera view has depth. An explicit `ALICE_DATA` selects a different installation for this launch only.

## Campaign materials

For [live original vs. upgraded views and the repeatable 36-camera test](mac-comparison.md), add `--compare original` or run `bash tools/validate-path-mac.sh campaign`, respectively. The 300 new entries in `tools/relief_campaign.py` include 74 rock, 50 planks, 30 iron, 25 earth, 14 brick, 12 woven, 7 bark, 6 cobbles, 3 pale masonry, plus these distinct reconstructions:

| Added surfaces | Reconstruction and response |
| --- | --- |
| 16 ice | Fissure and bright vein detection, rounded fracture shoulders, smoother intact facets. Frost broadens reflections. Dielectric reflectance about 1.8% at normal incidence, rising at grazing angles. Rough reflections reproject on the receiver, not an unstable mirror image. Solid ice, not transparent BSP walls. |
| 1 quilted wall | The actual tuft mask controls folds. Rounded panels, recessed seam crosses and deep pins, with a diffuse cloth finish. Stains do not become raised seams. |
| 3 charred timber | Infer grain direction, recess long splits and shorter cross-grain checks, and keep the remaining ash rough. |
| 6 bone | Rounded cortex, fine pores and worn fissures with a softer sheen on ridges. |
| 23 carved mechanisms | Recess actual engraving paths and lift the rounded lips. Polished metal above, rougher oxidized grooves below. |
| 4 hedge | Separate foliage clusters from the backing using chroma and shape, with broad leaf normals. |
| 26 tile floors | Fit grout to each regular checker lattice; bevel the edges without making light squares taller than dark ones. Irregular inlays follow the actual cut lines. |

Only reviewed base images on eligible surfaces bind relief. Cutouts, layered special effects and unsuitable meshes stay out of the depth path. The source loader rejects unexpected alpha, apart from explicit stock exceptions (unused zero alpha and the tuft layout). Older RL1 tiles use the original surface response: the new response code occupies the upper half of the depth word and never participates in displacement. Keep the prior pack until the new engine is built. No automatic application to portraits, labels, suit emblems, model skins or an entire texture folder.

## Local build and verification

Keep game files, generated archives and screenshots private. Build [Ultra paint](mac-reconstruction.md) first. `tools/relief.py` requires Python, NumPy and OpenCV, writes `build/game/ultra/alice-relief.pk3` by default (609 MiB with the reviewed paint), and replaces it only after generation. To stage a private archive first, use `--output build/staged/alice-relief.pk3` and check that path with `--library` before installing it. The app does not bundle this data. Run captures **serially**; the harness uses an isolated game profile. The sheet generator uses Pillow.

```sh
python3 tools/relief.py
python3 tools/test-relief.py --library build/game/ultra/alice-relief.pk3
mkdir -p build/looking-glass
clang++ -O2 -Wall -std=c++17 -Isrc/mac tools/test-fixtures.cpp -o build/looking-glass/test-fixtures
build/looking-glass/test-fixtures
bash tools/package-mac.sh
# Check the particle switch. Review rear, side, empty and Village captures by eye.
python3 tools/test-mac-fireflies.py --app
run() { python3 tools/smoke-mac.py --app --metal 10 --ultra --geometry ultra --fixed-rt --timeout 120 "$@"; }
pair() {
  run --lighting "$1" --relief "$2" --map wchess2 --frames 144 --torch --verify-bake
  run --lighting "$1" --relief "$2" --map hedge2 --frames 144 --verify-bake
  run --lighting "$1" --relief "$2" --map wchess2 --frames 96 --noise
}
pair original original
pair wonderland traced
for tier in original normals traced; do
  run --lighting wonderland --relief "$tier" --map wchess2 --frames 96 --quality native --resolution 3 --verify-bake
done
python3 tools/report-looking-glass.py
open build/looking-glass/lighting.png build/looking-glass/stone.png
run --lighting wonderland --relief traced --quality balanced --all --frames 40 --verify-bake
python3 tools/report-looking-glass.py --campaign
```

`lighting.png` compares both changes together; `stone.png` compares only the material at native resolution. No display filters are added to the captures. `--verify-bake` replays the **same** captured world with lightmap bindings removed *after fitting*, not a second simulation tick. The proof covers pre-overlay lighting, not the initial calibration.

```sh
stable() { run --lighting wonderland --relief traced --map wchess2 --frames 96 --stability "$@"; }
stable
stable --legacy
stable --samples 8 --no-history
python3 tools/report-stability-mac.py --prefix build/smoke-app-10-ultra-geo-ultra \
  --variant=-light-wonderland-relief-traced --output build/looking-glass/stability.png
run --lighting original --relief original --map wchess2 --frames 96 --resolution 3 --sweep
run --lighting wonderland --relief traced --map wchess2 --frames 96 --resolution 3 --sweep
run --lighting wonderland --relief traced --no-motes --map wchess2 --frames 96 --resolution 3 --sweep
python3 tools/report-sweep-mac.py --map wchess2 build/smoke-app-10-ultra-geo-ultra-light-{original-relief-original,wonderland-relief-traced,wonderland-relief-traced-no-motes}-sweep
```

The 40-tick stability fixture compares reconstruction on/off **within the selected look**, against a same-tick 8-sample no-history target. The sweep instead follows three stationary surface patches through a pan. Do not equate the two measurements.

## Village: check gameplay, not just map load

The opening cinematic is not the playable entrance view. Use [live timings](mac-path-tracing.md) with `--control` to see display intervals. To reproduce the isolated entrance measurements, run these **serially** (do not use `--fixed-rt` here):

```sh
village() {
  python3 tools/smoke-mac.py --app --metal 10 --map gvillage --resolution 5 --ultra \
    --geometry ultra --lighting wonderland --relief traced --quality performance \
    --min-detail-relief 0.8 --timeout 200 "$@"
}
village --frames 1500 --profile
village --frames 1500 --profile --bounces 1
village --frames 1200 --noise --settled-grid
village --frames 1240 --sweep --settled-grid
python3 tools/report-sweep-mac.py --map gvillage \
  build/smoke-app-10-ultra-geo-ultra-performance-light-wonderland-relief-traced-sweep-settled
```

`--min-detail-relief` fails if the final audited **detail** pass is absent or under the requested fraction. This threshold is specific to this view, not a campaign-wide expectation. `--settled-grid` leaves adaptation enabled in the noise and pan tests; otherwise their fixed grids can be much larger than during gameplay. Read the actual grid from `Metal path:`. The noise replay freezes one world tick. The pan includes moving effects, camera motion and original overlays. `Alice intervals (ms):` lines retain individual frame durations; omit the screenshot readback at the end of a profile. No hidden run measures display cadence.

## Campaign surface coverage (developer diagnostic)

Map boots test bindings. To check **what was in front of the camera**, rebuild `build/mac` and run the following serially with the game closed. Use `--app` only after repackaging. These are isolated headless tests, not settings for play.

```sh
cmake --build build/mac --parallel 5
python3 tools/test-surface-audit.py
survey() {
  python3 tools/smoke-mac.py --metal 10 --surface-audit --ultra --geometry ultra \
    --lighting wonderland --relief traced --timeout 140 "$@"
}
survey --all --frames 40 --quality balanced --fixed-rt
survey --all --resolution 5 --quality performance --bounces 1 --frames 2100 --skip-intro --wait-for-play
python3 tools/surface_audit.py --campaign --sheet --output build/coverage-audit \
  build/smoke-10-play-skip-surface-2100-r5-material-audit-ultra-1b-geo-ultra-performance-light-wonderland-relief-traced
open build/coverage-audit/coverage.png
```

`--skip-intro` requests the normal `skipcinematic` command after `+wait 90`. Not every script implements it. `--wait-for-play` uses `--frames` as an upper bound and requires 60 consecutive ordinary camera ticks, a minimum of 300 total ticks, and no cinematic or actor-camera flag at capture. An unskippable scene can time out. Without that option the test captures the specified tick, which might be a cutscene. `--surface-audit` includes `--material-audit`; its directory also works with `tools/audit-materials.py --logs ... --output ...`. Use `--map NAME` in place of `--all` and omit `--campaign` to inspect a subset.

The extra shader counters compile only for this opt-in headless audit. `views.csv` counts primary rays on the native detail grid **or** the native lighting grid, never both. `surfaces.csv` groups static triangle counts, area in squared game units, visible rays and refinements by actual base image and binding route, including off-camera surfaces. `bound` includes grazing/distant hits that faded out; `refined` counts only successful traced hits. `plane` means compatible flat base with no binding, **not** an instruction to displace it: check image role, alpha, tiling and source art first. `normals` and `mesh` are non-planar/triangle geometry with and without a relief map; `excluded` includes special shaders. Posed objects and misses are counted separately. Each report checks the native ray total, refinements, total static triangles, bounded triangles and budget against the existing independent counters. A blank camera flag means an older capture with no snapshot marker. `candidates.csv` ranks unbound planar images by equal-view share, with optional hints from the installed Ultra manifest. A hint is not an art review. The sheet needs Pillow; it shows the final captures but measures primary visibility **before** overlays or the HUD. Neither these percentages nor loaded material counts represent an entire playthrough.

## Campaign measurements after the expansion

36 original gameplay views, M3 Pro, development builds, 1920×1080 with a fixed **per-camera** Performance lighting grid and one bounce. These are isolated single-view timings, not two-pane or display FPS. Both runs passed the original eye and view-projection checks. The old run predates pinning the actor seed, so small changes in animated object placement are possible.

| Measure | 166 tiles | 466 tiles |
| --- | ---: | ---: |
| Native camera rays with traced relief | 29,056,160 / 74,649,600 (38.9%) | 56,087,377 / 74,649,600 (75.1%) |
| Views below 10% | 7 | 0 |
| Median of per-view frame medians | 18.23 ms | 18.76 ms |
| Median of per-view p95 frame times | 19.28 ms | 19.87 ms |
| Mean fixed-scene RGB RMS (0–255) | 0.3013 | 0.3007 |
| Peak per-map relief atlas | 86 MiB | 111.67 MiB |

35 cameras gained depth coverage. Village was already at 96.4% and did not lose hits. Garden 4 (ice) went from 0 to 97.3%, Hatter 1 (padding) from 9.8 to 92.3%, Funhouse from 10.5 to 85.0%, School 1 from 4.3 to 88.4%, Hedge 2 from 32.5 to 84.8%, and `jlair2` (charred floor) from 0 to 39.3%. The lowest new result was Keep, 32.4%; curved surfaces with normal detail alone do not count as traced planes. Traced coverage is not a measure of how tall the relief *looks* or a claim that every scene has that coverage.

The independently repeated run used for the [regression fixture](mac-comparison.md) produced identical hit counts and stationary RMS at logged precision in all 36 views. It also measured the new film-shift test (median aligned RGB MAE 0.135 vs 5.090 without registration). The unaligned value is a control for the measurement, **not** older renderer noise. Timings vary with scheduling; Village still has a roughly 64 ms scripted hitch in this sample.

## Earlier measurements (166-tile pack), not a frame-rate guarantee

**Village entrance, M3 Pro, packaged app.** The previous pack loaded 11 height maps here but no rays refined their hit in this 1080p Performance frame. The revised pack binds 27, and **1,997,573 / 2,073,600** native visibility rays refine depth at tick 1500. This is coverage, not an estimate of how strongly each pixel moves. At this viewpoint, watch the near cave wall and low stonework when sidestepping. The conservative displacement stays within the wall.

| Performance, same 320×180 lighting / 1920×1080 detail | median | p95 | p99 | worst |
| --- | ---: | ---: | ---: | ---: |
| 2 bounces (preset) | 17.52 | 20.54 | 28.01 | 54.58 |
| 1 bounce | 15.46 | 16.13 | 16.48 | 16.60 |

Times in ms for ticks 1202–1499, one final run each; the first row includes a non-repeating burst of long frames. Both use the same height hits; one bounce reduces indirect transport, not resolution. The final still differed by a mean **0.17/255** per channel between these runs; reflections and indirect light in other views can differ more. `tools/alice-ctl set r_ptBounces 1` is live; `0` restores the preset. The scripted intro (ticks 601–1020) was slower: p95 **22.73 / 20.37 ms**. Single-run tails can vary with other activity. The scripted save window still contained a 64–70 ms hitch. The renderer now stages only new texture chains: Alice's first blink appended **5,941,928 bytes** instead of re-uploading a **297.78 MiB** atlas. A capacity change may still blit the old prefix on the GPU. `Metal paint append:` logs these separately under `--profile`.

At the same entrance, before/after lamp handling with the revised materials, the 99th-percentile absolute change between aligned frames fell **42 → 35** (left lantern) and **27 → 21** (right); stationary wall/plank p99 remained **3 / 2**, spatial contrast **3.47 / 1.02** (8-bit RGB). The right lamp region in the fixed-tick replay went from **0.61 → 0.45** RGB RMS in the ×16 deviation captures. This is not a same-stage comparison of path noise alone: the old translucent glass was drawn *after* the replay capture. The pan includes the final glass in both versions.

White Chess, Apple M3 Pro, Ultra paint and geometry, 1280×720. Packaged Release build, last 60-frame median including waits: `--profile --resolution 3 --frames 180 --fixed-rt` at 960×540 lighting, three bounces, native visibility: original/original **44.69 ms**, Wonderland/normals **49.54 ms**, Wonderland/traced **66.23 ms**. With the full look and relief, `--profile --resolution 3 --frames 270` **without** `--fixed-rt` settled at **30.26 ms** balanced (600×338 lighting) and **17.48 ms** performance (440×248, two bounces). Other levels, window sizes and camera motion can differ substantially.

All 36 packaged campaign map boots had eligible traced surfaces, with a peak atlas of 86 MiB (Village, 128 MiB limit). In the 36 test frames the replay changed zero pixels, 9,904,591 ray hits were refined and 15,859,717 fixture draws produced zero probability mismatches. These are startup captures, not complete playthroughs.

The packaged 32+64 frame fixed-scene test measured **0.327 → 0.297** RGB RMS (0–255). In the development pan test, aligned absolute change was **0.56 → 0.59** (0.57 without motes). Mortar and moving light effects can still shimmer; the static result is not evidence that every moving surface is quieter.
