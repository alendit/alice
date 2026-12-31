# Alice on Apple Silicon

The native app uses Metal, SDL3 and OpenAL on Apple Silicon. You need the English 2011 PC release of *American McGee’s Alice* included with *Alice: Madness Returns*. Prefer to open an unmodified folder or ZIP directly? Use the [browser port](../src/web/README.md).

## Install the Mac release

1. On **Apple Silicon with macOS 13 or later**, download the ZIP ending in `macOS-arm64.zip` from [Releases](https://github.com/alendit/alice/releases/latest), not the source archive. Unzip it and move **Alice.app** to Applications. No Xcode or Homebrew is required.
2. Open **Alice**. The app is ad-hoc signed, **not notarized by Apple**. If macOS cannot verify the developer, check that you downloaded it from this repository. Only if you trust the download, follow [Apple’s instructions](https://support.apple.com/en-us/102445) for **System Settings → Privacy & Security → Open Anyway**. Do not disable Gatekeeper.
3. Choose a trusted `.7z` archive containing `Alice1/bin/base/` or a prepared `base` folder. For an existing PC installation, copy `Alice1/bin/base` into a separate `game` folder. In Finder, right-click **Alice.app → Show Package Contents** and copy `pak6_fixes.pk3` and `pak7_extra.pk3` from `Contents/Resources` into that **copy** of `base`. Choose it in Alice. Leave the originals in place.

The app remembers your choice. Hold **Option** when opening it to choose another location.

## Run the local app

On first launch, select a trusted 7z archive containing `Alice1/bin/base/` or a prepared installation. To prepare a local game folder from that archive instead, run `tools/prepare-mac.sh /path/to/your.7z` before opening the app. It creates `build/game/base/` with the two Mac overlays alongside the original packs. The app remembers the data location; it also checks `game/` beside the app and then `Game/` in your profile. The default renderer is **Enhanced**. Press Enter at the title screen.

To play **Ultra**, quit the previous instance and run this from the checkout:

```sh
build/Alice.app/Contents/MacOS/alice --ultra
```

This selects path tracing, [4× artwork](mac-reconstruction.md), [Ultra geometry](mac-geometry.md), [Looking Glass](mac-looking-glass.md) with local color and Alice’s portrait lighting, and traced relief. It needs the two generated files `ultra/alice-paint.pk3` and `ultra/alice-relief.pk3` beside `base/`, not a second copy of the game. A remembered stock installation won't hide a complete Ultra installation beside the app. No `ALICE_DATA` override is needed here. Double-clicking still starts Enhanced.

**Ultra targets 60 fps** by adjusting indirect-light resolution. Camera detail, the 4× artwork, geometry and traced relief stay enabled. This is a target, not a frame cap. For the on-screen counter add `+set fps 1`. To return to the former three-bounce, 30 ms lighting preset, add `+set r_ptQuality balanced`. See [adaptive Ultra](mac-path-tracing.md#adaptive-ultra) for controls and cache details.

For **individual renderer tests** use one of the alternatives below *instead of* `--ultra`.

```sh
alice=./build/Alice.app/Contents/MacOS/alice
"$alice" --help
"$alice" --renderer pathtraced +set r_ptQuality balanced     # output-size camera rays
"$alice" --renderer reference +set r_ptFreeze 1               # progressive, hold world until view changes
"$alice" --renderer hybrid                    # raster visibility, replacement lighting
"$alice" --renderer enhanced                  # default: Metal plus RT when available
"$alice" --renderer metal                     # native Metal; no ray tracing
"$alice" --renderer gl                        # original OpenGL reference
"$alice" --renderer enhanced +set r_rtGI 0 +map gvillage  # leave all other effects on
"$alice" +set r_metal 3 +map gvillage         # indirect diffuse diagnostic
```

`open -n build/Alice.app --args --renderer metal` also works. Use either `--renderer` or numeric `+set r_metal`, not both. The explicit `--renderer` flag overrides the legacy `ALICE_GL` environment setting. For a paint-only test add `+set fs_game ultra` to a renderer command. Omit it for original textures. No inference runs in the app.

- **Hold Option at launch** to choose data. Choose a prepared `game/` folder, its `base/` child, or a 7z archive containing `Alice1/bin/base/`. The importer stages only PK3s and loose game data, adds the two source overlays, and moves the result to `Game/` in the profile. It does not replace an existing import. Allow about 700 MB of disk space in the profile for an archive import. Only use trusted data.
- Profile: `~/Library/Application Support/Alice1/Alice/`. Includes `config.cfg`, `save/`, `DataPath.txt` when selected, and `lighting/`. `ALICE_DATA=/absolute/path/to/game` overrides selection for that launch.
- Movement keys are down/up pairs. SDL text composition is off during play and on for menu, console and chat. The press-and-hold accent setting is disabled only for this process. No change to macOS keyboard preferences is necessary. Focus loss clears keys and controller axes and releases mouse capture.
- The sound layer decodes WAV effects and streams MP3 tracks through AudioToolbox and OpenAL. It supports spatial voices, tracked loops, music transitions, pause/resume and available room effects. `ALICE_MUTE=1` skips the output device. A missing device doesn't block play.

### Console and live diagnostics

Add `+set ui_console 1` and press the backtick key to open the console. Tab suggests commands and variables, Shift+Tab cycles backward, and ⌘V or Ctrl+V inserts one command without running it. For same-user access from another terminal, opt in with `--control` and run `tools/alice-ctl status`. See [live controls and same-tick 1/8-sample captures](mac-path-tracing.md#live-console-and-captures).

## Engine-upgrade status

The [replacement renderer](mac-path-tracing.md) has three modes. **Pathtraced** and **Reference** use camera rays for world visibility. **Hybrid** uses a material-only raster pass. All three light the world and posed models with the same path integrator. Calibration uses original measurements, but these modes do not composite lighting onto a baked primary frame. HUD and selected effects are still drawn natively. Choose a mode explicitly; the original **Enhanced** default and its [separate validation](mac-validation.md) remain available for comparison.

| Area | Implemented and exercised | Limits of the checks |
| --- | --- | --- |
| Native engine | ARM64, SDL3, Alice gameplay and saves; all 36 maps started, saved and restored in fresh processes | Not every script, death/checkpoint, Windows save, controller or localization path |
| Audio | OpenAL spatial voices and streamed AudioToolbox music; muted WAV/MP3 checks | Listening tests, device swaps and cinematic synchronization |
| Metal primary | Native Metal without a GL context, separately selectable GL reference | Outdoor scenes still differ from the GL comparison |
| Reconstructed lighting | Calibrated direct and emissive sources, diffuse and glossy paths, water/glass interfaces, off-camera posed actors and brushes. Paired lightmap checks across 36 maps | Limited by supplied geometry and textures, approximate material classification, lighting fit and media; not a match to every original cue |
| [Looking Glass](mac-looking-glass.md) | Selective HDR glow, local mist, fixture lighting and optional ray-intersected material depth | Replacement modes; traced depth requires camera rays and the private Ultra relief overlay |
| [Geometry](mac-geometry.md) | Four launch presets for map curves, pose-aware model smoothing and selective surface relief | Replacement modes only; original by default. Cannot recreate absent detail or change collision |
| Reconstruction | Output-size camera rays, filtered lighting and independent color/depth resolve; optional MetalFX | Noise and temporal lag remain; scripted cuts are not an exhaustive motion test |
| Offline materials | Selective 2×/4× compressed pack with stock-scale relief, plus standalone Remacri and relit tools | Boot-based selection, not every asset or hand-authored PBR |
| Performance and release | Local app and 1,200-frame M3 Pro profiles at 1080p with adaptive secondary resolution | No cross-device thermal, fresh-machine installation, signing or notarization certification |

## Build

Use Apple Silicon macOS with Command Line Tools, CMake 3.22+ and Python 3 (3.11+ for the optional upscaler). Metal shaders are embedded from source and compiled by the device at runtime. No separate shader compiler, Rosetta, Windows runtime, or executable asset extraction is required.

```sh
# Local release: no private data needed to build.
tools/package-mac.sh
open build/Alice.app

# Optional: prepare this checkout's own game folder, also used by the tools.
tools/prepare-mac.sh                       # or pass the path to your original archive

# Faster development build, using an installed SDL3 (e.g. brew install sdl3).
cmake -S . -B build/mac -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_OSX_ARCHITECTURES=arm64
cmake --build build/mac --parallel 8
(cd build/game && ../mac/alice +set r_mode 3 +map gvillage)
```

`package-mac.sh` builds the ARM64 Release targets in `build/standalone`, with SDL 3.4.22 linked statically from a pinned, hash-checked source release. The first build fetches that release; for an offline build pass `-DFETCHCONTENT_SOURCE_DIR_SDL3=/absolute/path/to/SDL3-source`. The packaged engine locates `fgame.so` and `cgame.so` beside itself, independently of the data directory. `tools/pack-overlays.py` builds `pak6_fixes.pk3` and `pak7_extra.pk3` from the repository both for development and packaging. Only these overlays and license notices go into Resources. Keep original game files, captures, checkpoints, weights and generated textures private. The packaging script ad-hoc signs the modules and app, then verifies the bundle. This is not Apple notarization.

### Publish a Mac release

An ordinary push to `main` updates the browser only. To publish the same revision for Mac, start from a clean, pushed commit and check its build number against the [live footer](https://alendit.github.io/alice/):

```sh
tag=$(python3 tools/build-id.py)
git tag -a "$tag" -m "Alice for Mac $tag" HEAD
git push origin "refs/tags/$tag"
```

The [Mac workflow](../.github/workflows/mac.yml) accepts a newly pushed 12-digit tag only when it matches the commit’s UTC timestamp (`YYYYMMDDhhmm`). It builds from source, checks the standalone app, verifies the extracted ZIP and publishes it with a SHA-256 checksum. Never move a published tag. If two commits share a minute, release just one of them.

## Rendering controls

Primary Metal rendering does not require OpenGL or hardware ray tracing. It translates Alice's texture stages, animated coordinates, per-vertex colors, fog, depth, cutouts, blending, stencil, UI and other draw calls to a `CAMetalLayer`. Unsupported RT or a failed secondary pass leaves native raster active. If Metal itself cannot initialize, the reference path is available (`ALICE_GL=1`). `r_mode` values 0–6 select 640×480, 800×600, 1024×768, 1280×720, 1440×900, 1920×1080 and 2560×1440. These are **windowed** sizes. Desktop fullscreen uses the display size. `+set r_macHiDPI 1` requests a high-density Metal drawable (twice the dimensions on a 2× Retina display); check `Alice display:` in the terminal. Game settings use `+set NAME VALUE` on launch or `set NAME VALUE` in the console.

| `r_metal` | Image |
| --- | --- |
| 0 | Native Metal with original lighting, no ray pass |
| 1 | Enhanced play, preserving the original art and adding bounded lighting corrections |
| 2 | Secondary scene's material × original lightmap |
| 3 | Indirect diffuse bounce only |
| 4 | Light visibility |
| 5 | Mirror-ray diagnostic, including surfaces not reflective in play |
| 6 | Ambient occlusion |
| 7 | Evaluated direct lighting |
| 8 | Absolute difference between the reference bake and estimated direct light plus floor |
| 9 | Hybrid: rasterized geometry buffer with replacement transport |
| 10 | Pathtraced: camera rays, adaptive internal resolution, temporal reconstruction |
| 11 | Reference: progressive camera rays, no reservoir reuse or denoiser |

See [path-tracing controls and validation](mac-path-tracing.md) for modes 9–11. The following settings and lighting notes describe **Enhanced and its diagnostics**.

`r_rtGI`, `r_rtShadows`, `r_rtReflections`, `r_rtAO` independently control the effects in mode 1 (0–1, default 1). `r_rtSamples` sets 1–16 diffuse samples per pixel per frame, default 1. The higher settings are for comparisons. `r_rtScale 0` starts with up to 768×432 worth of secondary pixels at the viewport's aspect ratio. In enhanced mode a 25 ms target (`r_rtBudgetMS`) adjusts the secondary resolution using completed GPU timings, with slower increases than decreases. A failed resolution increase sets a temporary ceiling to avoid repeatedly discarding history at the same performance cliff. Zero budget disables adaptation. Explicit `r_rtScale` from 0.25 to 1 overrides both. The primary framebuffer, UI, and simulation do not scale down. `ALICE_PROFILE=1` logs median and 95th-percentile GPU and whole game-frame times in 60-sample windows, including waits in the latter. These series can overlap; do not sum them.

### Enhanced lighting implementation and limits

The static world has its own acceleration structure. A second one holds moving brushes, deformed geometry and posed entities. After visible models take priority in the pose cache, the frontend collects culled TIKI/MD3 actors and brush faces into an independent 4,096-surface queue. They participate in secondary intersections, not primary draws. Sky portals keep their raster pass without overwriting gameplay lighting history. `+set r_rtOffscreen 0` disables the extra queue for comparisons. Models outside the actual client snapshot are not guessed or synthesized.

Alpha-test draws use a separate Metal mip chain for `GT0` and `GE128`/`LT128`. Each level minimizes its coverage error against the uploaded base image, retaining equal-alpha ties. Ordinary blends keep the original chain. Rays bilinearly sample holes and continue through up to eight intersections, including thin tinted water and glass sheets. Environment mapping, surface flags and material names guide reflectivity per shader, not per shared image. Water adds a moving normal for the reflection. The native shader still controls blended color and animation; there is no volumetric refraction. Sprites and general additive effects stay on the raster path.

`python3 tools/alice_data.py` inventories the supplied FAKK v42 maps. Eight ranked lights per triangle from leaf visibility where available are evaluated alongside dynamic lights and sun. Sphere and spot contributions are signed. Positive surface-light definitions are candidates, not additional point lights. The report distinguishes BSP candidates, static world candidates, nonzero radiating world surfaces and observed ray hits. Sky portals, deformed, invisible, zero-color and blend-only surfaces do not automatically become solid light sources.

Solver v4 uses GPU visibility measurements at baked triangle samples. It fits a robust per-channel response and splats bounded residuals into a coarse 3D ambient field (initial spacing 256 world units). Sparse cells fall back toward the global fit. Every fifth triangle is withheld from **both** steps. The cache in `lighting/` includes the response, field, sun, ambient, grid mean, residual and both errors, keyed to scene inputs and shader source. The error concerns this approximation, not final image parity. On a cache hit the field is restored without re-fitting.

GI traces a cosine-weighted, low-discrepancy diffuse direction to a second surface and evaluates its material, emission, calibrated ambient and shadowed lighting, or sky on misses. It is not AO or a lookup of the hit lightmap. Primary illumination gets a bounded correction, not a second full relight. Motion history checks each reprojected tap against the prior triangle and position and rejects ambiguous poses and material or normal changes. Large camera rotations/translations, lighting-setting changes and resolution changes clear history. Variance guides spatial filtering. `+set r_rtHistory 0` removes temporal reuse without freezing the sampling sequence.

## Offline Remacri 4×

The 5.52 GB figure below describes **uniform, uncompressed** 4× output for every image. For gameplay, use the [selective overlay](mac-texture-augmentation.md) instead. It uses this same local model but does not require the raw 4× cache or a second set of relit albedos.

```sh
python3 tools/remacri.py --scope all --estimate  # read only, no Torch or model required
uv run --offline --script tools/remacri.py --map gvillage --limit 1
# Optional full run; --limit 0 explicitly opts into all selected images:
uv run --offline --script tools/remacri.py --scope all --limit 0
(cd build/game && ../mac/alice +set fs_game remacri +map gvillage)
```

The worker reads the prepared `build/game` and writes only the separate `build/game/remacri/` override tree. Select that prepared game folder in the app to use the same cache. Put `4x_foolhardy_Remacri` at `build/models/remacri.pth`, set `ALICE_REMACRI_WEIGHTS` to its absolute path, or supply `--weights PATH` to this tool. It checks SHA-256 `e1a73bd89c2da1ae494774746398689048b5a892bd9653e146713f9df8bca86a` and does not fetch weights. `uv --offline` needs the declared packages already cached. Inference uses Spandrel 0.4.2 and Torch, MPS where supported, CPU otherwise. It wraps world texture tiles, extends non-tiling edges, handles alpha separately, checks source and recipe hashes, and reuses duplicate results. Disable the override to fall back to original data. No original archives are modified.

**Measured full inventory** with two outputs already cached. The 4× dimensions give 16× the pixel count; uncompressed output is `12 + 64 × original_width × original_height` bytes per FTX. Runtime mipmaps are not additional offline files.

| Scope | FTXs | Additional bytes before metadata |
| --- | ---: | ---: |
| World `textures/` | 2,093 | 3,924,562,884 |
| Models | 786 | 1,574,271,448 |
| Sprites | 74 | 14,139,704 |
| **All** | **2,953** | **5,512,974,036 (5.513 GB / 5.134 GiB)** |

A completely empty cache needs 5,518,216,940 bytes. With the two existing outputs, 2,951 remain; hard links where supported lower the estimate to 5,360,433,592 bytes for 2,842 unique misses. Allow **about 9 GB free**: the conservative guard includes 16 KiB per missing asset for overhead and a 3 GiB reserve. `--scope art` excludes sprites. `--scope maps` means direct BSP references only (895 in this data set), not the full game. The full generation is opt-in; the measurements do not imply it has run.

## Repeatable checks

Use the prepared folder. Tests launch hidden, use `build/game/test-profile` instead of the interactive profile, and keep logs and captures under `build/smoke-*`. Run these **sequentially**: they share one temporary save slot and capture. `--app` starts outside the data folder to exercise the app's sibling lookup. Omit it for `build/mac`; `--asan` selects a separately configured debug build in `build/asan`.

```sh
# Path-tracing checks (Pillow + NumPy). The debug stage requires build/asan.
bash tools/validate-path-mac.sh                # maps, compare, profile, regression, controls, debug, report
bash tools/validate-path-mac.sh report         # recheck release captures only
bash tools/check-geometry.sh                    # geometry A/B and regressions; requires local Ultra pack
# Enhanced checks (Pillow). Builds are separate; see above.
bash tools/validate-render-mac.sh               # maps, compare, profile, report
bash tools/validate-render-mac.sh report        # repeat checks using existing local logs
# Optional cached art and instrumented source checks:
python3 tools/smoke-mac.py --app --audio --input --remacri --frames 96
python3 tools/smoke-mac.py --asan --motion --all --frames 96
python3 tools/smoke-mac.py --asan --transition --save-load --frames 75
```

The Enhanced script writes `build/mac-report.json` only if verification succeeds. The `maps`, `compare` and `profile` stages can also be run separately in that order. `--motion` rotates the hidden test camera, makes two abrupt view changes, then holds the view. Ten captures per map include GPU counters for ray hits and sampled history reuse; this instrumentation is off during profiling and normal play. The comparison stage uses the enhanced motion captures from `maps`, adds GL, raster, GI-off, culled-geometry-off and 1/8-sample bounce comparisons and exercises all diagnostic modes. `--profile` stores separate timing logs. `tools/report-mac.py --app --roundtrip --motion --compare hatter1 --compare wforest --verify` checks the exact cache keys from the save/load pair, BSP counts, cutout coverage, history, control captures and profiling windows. Without `--roundtrip`, the newest local v4 cache per map is selected, including any override variants.

The transition test changes maps then restarts video. Input tests use SDL events and check press/hold/release, the effective Cocoa preference, composition state and simulated controller events. Audio checks decode a track and effects at zero listener gain. Optional VorpalFix artwork and some original shader references can still produce missing-image warnings. Captures are private local checks, not redistribution assets.
