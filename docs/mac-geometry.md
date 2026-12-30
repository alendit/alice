# Alice Mac — automatic geometry refinement

For the complete preset, use `build/Alice.app/Contents/MacOS/alice --ultra`. It includes **Ultra geometry**, which rounds eligible models and fixtures and adds detail to the map’s curves. To isolate geometry and paint without the lighting treatment or traced relief, use this instead:

```sh
open -n build/Alice.app --args --renderer pathtraced --geometry ultra +set fs_game ultra +set fps 1
```

The two `ultra` settings do different jobs. `--geometry` changes the mesh. `+set fs_game ultra` picks an optional [paint and material pack](mac-reconstruction.md); remove it for stock textures. Neither setting changes the lighting resolution (`r_ptQuality`) or samples per pixel. To compare silhouettes with the same paint, replace only `--geometry ultra` with `--geometry original`.

| `--geometry` | Map patch error cap | Model and indexed world triangles | Extra posed triangles per frame |
| --- | ---: | --- | ---: |
| `original` (default) | unchanged | No new refinement | 0 |
| `enhanced` | 2 | One conservative smoothing pass | 16,000 |
| `ultra` | 1 | Stronger curvature, up to two adaptive passes | 40,000 |
| `cinematic` | 0.5 | Finer second pass, plus selected wall and floor relief | 80,000 |

Use `--renderer pathtraced`, `reference` or `hybrid`. The default **Enhanced renderer** is different from the **Enhanced geometry** preset. The engine reads `r_ptGeometry` at map load; `+set r_ptGeometry ultra` is an alternative to the flag, not an additional switch. It is not archived. The patch cap tightens the base `r_subdivisions` error only if needed (default 4, smaller is finer), without overwriting the archived value. The renderer retains the map’s individual patch factors and stitching. Leave the old `r_skelsubdivision` at zero; an explicit override disables new posed refinement to avoid a second tessellator.

For recessed mortar, surface normals and ray-traced depth without tessellating whole walls, see [Looking Glass and surface relief](mac-looking-glass.md). These are separate from the geometry tier.

## What gets rounded

* `src/mac/scene.c` submits eligible indexed map meshes and already animated TIKI/MD3 models, including those collected for off-camera rays. `src/mac/geometry.cpp` builds a cubic point-normal patch from the supplied surface normals, not just smaller flat triangles. A triangle can produce up to 16 children. The same geometry feeds primary visibility, traced shadows, reflections and emitter areas. Nothing is written to model files, collision, saves or gameplay state.
* Paired edges share positions, even at matching split UV seams, while texture coordinates remain distinct. Open edges, incompatible normals, ambiguous adjacency and material boundaries are pinned. The curvature fades at sharp creases and is bounded on thin triangles. Sky, cutouts, transmissive sheets, moving brushes and procedural deformations are not rounded as ordinary models. This can round a sleeve or lamp, not reconstruct missing fingers or infer curvature on a flat-shaded box.
* The second level on moving non-emissive models tracks projected curvature. It fades toward the coarser surface before disappearing. Static meshes and emissive draws use camera-independent criteria. Motion history keys include the split pattern, so a new child does not borrow motion from a different child. Whole draws lose a pass or remain original if a budget is exhausted. Indexed static curvature has its own 64,000-extra-triangle limit, separate from patch grids and displacement.
* **Cinematic** also uses a low-resolution integration of calibrated source gradients from Reconstructed or Ultra, not color or learned paint detail. Selected opaque masonry, rock and bark faces receive at most ±0.35 game units of relief. Original triangle borders stay fixed. Up to 96,000 additional triangles are distributed by area across the map, independent of model budgets. Stock textures still get the curved meshes, not invented height data. No new asset pack is required.

## Compare and reproduce

With the local app packaged, the private Ultra overlay installed and Python Pillow and NumPy available, run **serially** (shared smoke profile):

```sh
bash tools/check-geometry.sh
open build/geometry/comparison.png
cat build/geometry/report.txt
# Recheck existing captures without launching the game:
python3 tools/geometry-report.py
```

The comparison uses identical crops at tick 144 within each row: wall lamp (2× nearest) and character preview (native 720p). Logs under `build/smoke-app-*-geo-*` include static and final-frame triangle counts and bottom-level acceleration structure (BLAS) allocations. `--material-audit` adds `GEO_MODEL` per draw. `limited` counts curvature draws that could not receive the requested pass; `reduced` counts skipped levels of wall relief. Generated captures are private, not part of the app.

### Local release measurements

Ultra paint, pathtraced, fixed 960×540 lighting and 1280×720 output, 3 bounces, 1 sample/pixel. Median frame time includes waits over the last 60 frames of each 180-frame run. Geometry counts are static / final-frame posed, not unique source meshes. These short tests compare the same views, not expected FPS for an entire level.

| Geometry | White Chess (`wchess2`) triangles | Median | Village (`gvillage`) triangles | Median |
| --- | ---: | ---: | ---: | ---: |
| Original | 26,475 / 1,145 | 36.99 ms | 14,172 / 5,301 | 51.09 ms |
| Enhanced | 32,519 / 4,155 | 37.64 ms | 15,205 / 17,715 | 52.32 ms |
| Ultra | 49,551 / 6,675 | 38.98 ms | 22,727 / 25,838 | 53.98 ms |
| Cinematic | 152,019 / 13,539 | 45.39 ms | 124,815 / 47,019 | 66.17 ms |

The wall lamp’s `skin01` draw went from 208 to 808 / 2,228 / 2,792 triangles. The torch globe went from 80 to 272 / 1,040 / 1,040; the bright band remained visible at every tier. The final Village static + posed BLAS allocations totaled 1.54 MiB on Original, 3.83 MiB on Ultra and 13.55 MiB on Cinematic. This excludes geometry buffers, scratch space, textures and other GPU resources. See the report for separate allocations, timing tails and GPU intervals (not isolated build cost).

The packaged Cinematic run with Ultra paint booted all 36 maps for 40 frames apiece. All received some surface relief; peak static and posed counts were 218,565 and 54,655 respectively. The static curvature cap reduced or skipped passes on `skool1`, `skool2` and `utemple`; no sampled posed draw hit its cap. Additional checks covered the stock fallback, camera motion and cuts, a map change and video restart, and the same glowing fixture in Hybrid and Reference. These are boot and targeted rendering tests, not complete playthroughs.
