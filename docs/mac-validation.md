# Alice Metal renderer: local validation

For the current synchronized original/relit pairs and full 36-camera coverage, frame time and temporal checks, see [campaign validation](mac-comparison.md#repeatable-checks).

For the newer ordered shader programs and the optional compressed texture pack, see the [material regressions](mac-material-audit.md) and [measured augmentation comparison](mac-texture-augmentation.md#measured-release-results-on-this-install). The older checks below used separate renderer/cache configurations.


**Scope:** These earlier results cover the Enhanced baked-base composite. For the camera-ray, progressive and fully relit hybrid modes, including the independent lightmap check, see [path tracing and validation](mac-path-tracing.md).

This measures the source-built Apple Silicon port on one M3 Pro with the supplied game data. The [roadmap](mac-roadmap.md) gives launch options, build instructions and the test protocol. Run `bash tools/validate-render-mac.sh` from the checkout to repeat the packaged checks. `build/mac-report.json` holds the detailed local results, not the private images. Numbers here are one local run, not cross-machine thresholds.

## Gameplay, movement and materials

- **36/36 maps:** each saved and loaded in a fresh packaged process. Every restored map selected the same solver key and reported a cache hit. The `gvillage` → `wchess1` transition plus video restart passed. The title menu, muted decode, A/D press, repeat and release, and simulated controller checks passed. The optional texture run read both cached 4× FTX overrides. No bulk upscaling was performed.
- **36/36 scripted camera paths:** 96 frames at 640×480 with fixed lighting resolution, ten sampled frames per map. A pan, hard cut and return exercise the renderer, not player navigation. On all **72** cut/return frames, measured history reuse was zero. In the last four held frames, the median map reused 98.84% of eligible sampled positions. The instrumented source build also passed all 36 motion paths, the transition/restart and a separate save/load. These are bounded map tests, not an end-to-end playthrough.
- **Real intersections:** GPU counters saw secondary-only geometry on 36 maps, cutout holes on 18, transmission on 6 and emissive hits on 7. Posed history was reused on 35; no posed reuse was observed on `funhouse` in this view. The offscreen-disabled controls had zero secondary-only hits. A lack of hits in ten frames is not proof that a map lacks a material.
- **Static inventory:** 33,094 cutout, 2,008 water, 104 glass and 102,940 reflective triangles across maps. Categories overlap. The original 10,184 point/spot lights matched runtime counts. Of 1,164 positive source definitions, 730 belong to the static world, 221 were eligible nonzero radiating world surfaces. This is not a claim that every definition is a physical emitter.
- **Cutout mip coverage:** weighted by mip level over the save runs, mean absolute coverage error fell from 25.71 to 7.19 percentage points for `GT0` (253 levels) and from 10.71 to 6.39 for the 128 threshold (235 levels). These counts include repeated texture uploads between maps. Tiny mips and equal alpha values prevent exact coverage in general. Ordinary blends do not use the cutout variant.

## Lighting and temporal controls

On **108,626 withheld triangles**, the global fit's mean absolute linear RGB error was (0.1221, 0.1105, 0.1089). Adding the training-only spatial field yielded (0.1108, 0.0992, 0.0974), a **9.98%** reduction in channel-average error. The mean improved on each of 36 maps. `jlair2` retained the largest absolute error. This measures the fitted lighting estimate, not the final image or an independent path-traced ground truth.

Matched camera paths, central 80% in each dimension, mean absolute RGB differences in 8-bit values:

| Comparison | hatter1 | wforest |
| --- | ---: | ---: |
| OpenGL → native raster | 0.033 | 3.830 |
| Native raster → enhanced | 3.938 | 2.853 |
| Enhanced GI off → on | 1.345 | 0.730 |
| One-sample raw bounce → eight-sample filtered bounce | 7.281 | 1.747 |
| One-sample filtered bounce → eight-sample filtered bounce | 0.795 | 0.363 |
| Adjacent held frames, raw bounce | 8.09 | 2.40 |
| Adjacent held frames, filtered bounce | 0.34 | 0.12 |

The eight-sample render is a lower-noise comparison, not a reference for physical accuracy. Motion, particles and sampling can vary between launches. The outdoor `wforest` raster comparison still differs visibly from GL, particularly on the floor. Diagnostic modes 2, 4, 5, 6, 7 and 8 completed separately on `fortress2`; mode 3 is the bounce comparison above.

## Adaptive Ultra checks

Use `clang++ -std=c++17 -Isrc/mac tools/test-pacing.cpp -o build/test-pacing && build/test-pacing` for the controller-only test. This needs no game data. For the [full preset](mac-path-tracing.md#adaptive-ultra), quit any running game and use an isolated data root containing `base/` and `ultra/` with both packs. For example, from the checkout:

```sh
export ALICE_DATA="$PWD/build/game"
ALICE_HEADLESS=1 ALICE_PROFILE=1 ALICE_FRAMES=780 \
  build/Alice.app/Contents/MacOS/alice --ultra \
  +set r_mode 4 +set r_fullscreen 0 +set fixedtime 20 +map gvillage
```

Run twice. The console reports the budget and cold or warm starting step. The second launch should reuse a hint if the scene settled for at least 48 measured frames. Changing the drawable size or bounce count should not reuse the previous configuration. Check `+set r_ptQuality balanced` for three bounces, `+set r_rtBudgetMS 0` for a fixed ceiling and `+set r_rtScale 0.29` for a fixed fraction. None of these should train the adaptive Ultra controller.

Concatenate the ordered `Alice intervals (ms)` lines. Compute steady-state throughput as 1000 divided by the mean interval, and p95/p99 and maximum from those intervals, not from per-window medians. Skip the first 120 frames for steady state; inspect frames 40–119 separately to catch startup overshoot. Omit synchronous screenshots. `fixedtime` advances the simulation deterministically; it is not an FPS cap. Hidden runs don't measure display presentation. Compare `Metal interval` rather than the overlapping command-buffer latency reported as `Metal GPU`.

For **separate diagnostic runs** add `ALICE_PROFILE_STAGES=1`. On supported devices `Metal stages (ms)` prints a submission number, then timings for prepare, integrate, publish, prefilter, repair, filter, full-resolution detail, mist, bloom and final film. Skipped passes are zero. Metal resolves timestamps at completion without a new render-thread wait. Passes may overlap and sampling can change that overlap. Don't add these values to estimate FPS or mix instrumented and normal runs.

### Local check: M3 Pro, packaged Release

Hidden runs with the profile above and an isolated copy of the `gvillage0024` save for the stationary view. These are throughputs after warm-up, **not** presented FPS. `--ultra` alone selected two bounces and a 15 ms budget. `+set r_ptQuality balanced` restored the three-bounce controller. No stage sampling in these runs.

| View | Output | Measured frames | FPS | p99 ms | Worst ms |
| --- | --- | ---: | ---: | ---: | ---: |
| Village save, Balanced | 1440×900 | 119 | 30.8 | 34.6 | 35.0 |
| Village save, first launch | 1440×900 | 299 | 64.5 | 17.9 | 20.4 |
| Village save, repeat | 1440×900 | 299 | 65.7 | 16.3 | 19.1 |
| Village intro | 1440×900 | 1319 | 65.5 | 19.3 | 22.9 |
| `wchess2` | 1440×900 | 419 | 64.0 | 16.8 | 27.6 |
| Village save | 1920×1080 | 299 | 54.8 | 21.3 | 23.0 |

In frames 40–119 of the stationary view, the worst interval was 45.6 ms on the previous controller set to Performance and 15 ms, 18.0 ms with the new cold start, and 16.7 ms on the repeat. The first run started at 379×237 and learned 342×213. The repeat started directly at 342×213. These short tests don't guarantee a sustained frame rate across maps, effects, displays or thermal conditions.

## 1080p GPU timing

Two runs per map (raster and enhanced), each 1,200 frames at a 1920×1080 primary resolution, fixed-time game clock, no audit counters. GPU times below are **medians of the p50 and p95 measurements from 60-frame windows** after discarding the first two windows. They are not frame rates, aggregate percentiles, or a long thermal endurance test.

| Map | Raster p50 / p95 | Enhanced p50 / p95 | Enhanced worst window p95 | Final secondary resolution |
| --- | ---: | ---: | ---: | ---: |
| `wchess2` | 0.82 / 1.37 ms | 11.06 / 11.74 ms | 33.08 ms | 672×378 |
| `fortress1` | 1.20 / 2.26 ms | 10.65 / 10.91 ms | 34.41 ms | 576×324 |

An initial long run revealed repeated growth back to a recently over-budget resolution. After adding a temporary ceiling, the observed number of secondary resolution changes dropped from 11 to 4 on `wchess2` and from 11 to 5 on `fortress1`. The median window p95 dropped from 12.84 and 14.39 ms respectively. Individual slow windows still occur. These figures are for adaptive lighting, **not** full-resolution ray tracing. The controller-only change was retested on these two extended profiles, the map transition, video restart and save/load. Fixed-scale comparisons and the motion sweep have adaptation disabled.
