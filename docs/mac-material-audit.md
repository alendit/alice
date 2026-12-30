# Alice Mac — layered material translation and audit

In hybrid, pathtraced and reference mode, `src/mac/scene.c` now compiles supported surface stages into a shared program for the GPU. Native Metal stage rendering remains the independent visual control. The original issue was that the replacement paths took the first non-lightmap texture, even when it was detail, reflection or an animated underlay. Neither a constant emission flag, an existing map light nor more samples could reconstruct the missing pixels.

## What changed

- Select the painted base rather than a detail or reflection layer. Keep coverage on the alpha-tested base. Compile both bundles of collapsed stages, preserving the position of `$lightmap` as a lighting boundary, **not** a source of baked color. Ordinary base-plus-detail shaders keep their single-base fast path.
- Translate up to four texture layers with replace, additive, source-alpha additive, alpha-over, filter and double modulation. The program carries individual images, colors, wave timing, scrolling, scale, rotation, stretch, transforms, turbulence and view-dependent parameters. Refresh animated world programs without losing their cutout variant; evaluate posed programs per draw.
- `paintLayers` in `src/mac/path.metal` composes reflectance separately from visible radiance. Covers attenuate both. A later lighting boundary or an environment stage does not create an emitter. The live primary adds deterministic glow after filtering, including on the native detail grid. Reference and secondary rays evaluate the layers at the hit. Existing `LIGHTDEF` entries and the calibrated backpack source retain explicit sampling. Decorative glow can be reached by bounce rays but doesn't automatically enter the area-light table. `emission=none` is therefore compatible with visible glow.
- Water/glass transmission, sky, UI and transparent raster effects retain their own paths. This is not a general implementation of arbitrary shader scripts: unsupported blends and longer programs use a single-base fallback. Lighting and environment reproduction are approximations, not pixel parity with raster.

## Release regression results

On the stock 36-map sweep, **53/53 observed additive shaders** (68 in the review group) used a program, covering **2,946/2,946** static surfaces. The number of explicit static emitters in that group remained **33**. Detail selected as the base fell from **747 surfaces to zero**. Programs also handled 13/17 observed alpha stacks and 13/16 environment stacks. The four remaining alpha, three environment and four other stacks were liquids/glass. There was no general conversion of transparent effects to ray geometry.

Matched `wchess2` poses at tick 144, with the original Metal stage iterator as the control:

| Region and measurement, 8-bit channels | Native | Before | Repaired |
|---|---:|---:|---:|
| Wall bulb mean luma | 247.5 | 114.3 | 231.5 |
| Wall bulb pixels ≥200 / 3,248 | 3,248 | 0 | 3,236 |
| Face swirl blue minus green | 33.0 | −6.8 | 30.9 |
| Rage Box red core minus crossbar | 125.2 | −0.7 | 142.7 |

`--check` verifies stock coverage, shader source counts and posed programs. The torch control checks that the cage is non-emitting and the ball has its authored emission. Use `comparison.png` for visual review. The table above is historical, not a set of thresholds. See also the [selective texture overlay](mac-texture-augmentation.md).

## Reproduce

From the checkout, after the [Mac build and data setup](mac-roadmap.md):

```sh
python3 tools/test-material-audit.py                 # synthetic tests; no game data required
python3 tools/audit-materials.py --output build/material-audit/static  # installed assets only
bash tools/package-mac.sh
# Run one command at a time: the smoke tests share a temporary profile.
python3 tools/smoke-mac.py --app --metal 10 --material-audit --all --frames 40
python3 tools/smoke-mac.py --app --metal 10 --material-audit --map wchess2 --frames 144 --torch --verify-bake
python3 tools/audit-materials.py --logs build/smoke-app-10-material-audit \
  --control build/smoke-app-10-material-audit-torch-proof/wchess2.log --compare --app --check
open build/material-audit/comparison.png
```

`--compare` needs Pillow and runs six more short tests. Omit `--compare --app --check` to analyze existing map logs without launching anything. `review.csv` is the worklist: shader and source line, authored layer order, TIKIs, per-map BSP counts, actual chosen bases, translated programs and source flags. `inventory.json` includes every effective shader, shadowed source locations, blend, RGB, UV, animation and binding metadata, observations by map, ordered `MAT_TEXTURE` residency (including cutout copies and mip-chain bytes), summary and optional controls. `--logs` requires a complete single-map log for each installed level. The runner's diagnostic is enabled only with `ALICE_HEADLESS` and `ALICE_MATERIAL_AUDIT`. No interactive option is required.

## Original findings before the repair (historical baseline)

**Three fixed-pose reproductions.** On `wchess2` at tick 144, the runner uses the stock `viewspawn` command after 90 ticks. Native Metal stage rendering is the comparison, not the path tracer's high-sample reference mode, which shares this importer.

| Prop | Native stage behavior | Pathtraced observation |
|---|---|---|
| `lamp_wall02` | Lit shell plus separate additive glow mask | Only the painted shell; no material emission. A fixed 56×58 patch of the bulb has mean 8-bit luma 247.5 vs 114.3. Pixels ≥200: 3,248 vs 0. |
| `lamp_face02` | Bright accents and a moving two-layer swirl | Both submitted materials have two textures, but no material emission. The accents fade and the mouth changes from violet to green. |
| `w_ragebox` | Two animated glow stages behind an alpha-blended casing | Only the first glow image is used as albedo. The cage disappears. This is particularly close to the original backpack problem. |

The separate torch control reported textured emission on `torchgnome_ball` and none on `torchgnome_ballmetal`. The bake-independence check passed. The six staged captures and torch spawn are **not** added to the ordinary map sightings.

**Coverage.** 52 scripts, 2,162 definitions, 2,138 effective names after precedence. 800 TIKIs supplied 1,059 surface/skin bindings (450 resolve to explicit shader scripts). All 36 installed BSPs were indexed and all 36 pathtraced 40-tick boots passed. Of 221 effective stacks with at least two non-detail, non-lightmap layers:

| Review group | Shaders | Seen in 36 boots | Meaning |
|---|---:|---:|---|
| Additive | 68 | 53 | Independent later additive layer, not environment-generated; investigate loss, **not** a count of physical light sources |
| Alpha stack | 25 | 17 | Includes luminous underlays hidden by a shell as well as ordinary compositing |
| Environment | 30 | 16 | Reflection, specular or environment coordinates; do not convert highlights to emission |
| Other stacks | 4 | 4 | Mainly water and glass blending |
| Native overlay | 14 | 8 | Includes flame sprites and pickup fluids. Their stage iterator can still draw the effect. |
| Sky/UI | 8 | 0 | Separate rendering paths; no ordinary material sightings |
| No direct binding | 71 | 0 | No BSP surface, TIKI shader token or observed draw. Not evidence of dead assets. |
| Existing lamp control | 1 | 0 | Verified by the separate scripted spawn |

The CSV has 222 rows: these 221 stacks plus an unbound detail-first warning (`textures/floor/stn_flg01`) with only one non-detail layer.

The 53 additive shaders observed across 28 maps include 42 submitted on static world geometry and 15 on dynamic draws (some overlap). **2,946 static world surfaces** on 26 maps used these stacks. Only 33 had a nonzero emission flag, all with explicit `LIGHTDEF` sources on teleporters. They still lack the animated layer composition. The other 2,913 have no *material* emission; they may still be lit by other sources. Neither set should be promoted wholesale to area lights.

## Historical test cases and guardrails

1. **Fix base selection separately from emission.** On 747 static surfaces the measured base is a `detail` stage: 719 hedge posts, 24 bloody stone floor surfaces and 4 clock faces. `clockparts7_2sh` also selected detail on a posed draw. Preserve the real base UVs; detail is modulation. Environment-first materials need a separate rule: the Centipede uses reflection, lit skin, then glow; chess skins use reflection and skin without a glow mask.
2. **Restore masked, self-lit appearance.** Start with `lamp_wall01/02`, `lamp_hanging01`, `lamp_hanging02_bw` and the firefly. Also inspect the Boojum, Jabberwock and Centipede. Keep wave timing, coverage, cutouts, and shared dark materials. Compare `lantern3` and the giant mushroom in the alpha group; the lantern's glow precedes its lit cover. The lever already gets constant emission from a name heuristic, which is not the authored pulse.
3. **Support ordered animation and covers.** Use the Rage Box, face lamp and torch control. A single bright texture or an entity-wide boost cannot reproduce these. Check both direct visibility and secondary hits. For any proposed area emission, check for existing tagged or map lights first.
4. **Validate world families before scaling up.** Three charred floor/wood shaders account for 1,349 static surfaces in `jlair2` and `potears2`; five hedge-post shaders account for 962 across `hedge1–3` and `tower1–3` (overlaps the detail issue). Also check 93 chess windows and 99 keep windows. `alicewall` has a later lightmap; crystals have environment highlights and existing sources. These are not simple self-lit masks.

## What the counts mean

`tools/audit-materials.py` follows the shipped one-directive-per-line syntax, default multitexture/LOD conditions, shader lookup precedence, and TIKI filename-vs-global binding rules. It does not infer a light from a filename. It uses `Map.textures()` for BSP surface references, **not** just the shader-name table. Those references include brush models and may exceed the static-world counts. The diagnostic in `src/mac/scene.c` records the base selected by `material()`, counts both bundles after stage collapse, and distinguishes world source/emit flags from posed, deformed and overlay sightings. Posed sightings include secondary-only geometry; these are neither triangle counts nor proof of camera visibility.

The source-only route is an estimate. Actual draws override it; three `models/sky/` names also occurred on ordinary world surfaces, including one additive stack. The additive group includes some effects and a sky material. A `model-dlight` hint means a command somewhere in the TIKI, not that it is active or belongs to that surface. Positive `surfacelight` declarations are hints, not substitutes for runtime source measurements. Short boots do not exercise all events, skins, saves or view weapons. Modded scripts and loose overrides are outside this baseline. Re-run after material changes and compare the same poses; a passing boot proves stability, not visual parity.
