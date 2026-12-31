# American McGee’s Alice in the browser

[Play online](https://alendit.github.io/alice/) in current desktop Chrome with
WebGPU and hardware acceleration. You can also [download a local build](../../docs/hosting.md#local-preview).
If you [build from source](#build-and-check), serve only the generated site:

```sh
python3 -m http.server 8417 --bind 127.0.0.1 --directory build/web/site
```

For the local build, open <http://127.0.0.1:8417/>.

## Choose the game files

Use the English 2011 PC re-release of
*American McGee’s Alice* included with *Alice: Madness Returns*, not the sequel’s
installation data. Choose either:

* **Choose game folder** (recommended): select the installation, its `bin` folder, or `base`
  (the folder containing six original `.pk3` files, `bind_pc.scr`, and `INT`).
* **Choose ZIP file**: select a trusted, unencrypted ZIP containing
  that installation. It can include enclosing folders. No manual extraction.

Once the location appears, click **Play**. Neither selecting files nor
returning to the page starts the game. You can choose **Graphics** and
**Resolution** before starting or change them in **Settings → Video** in the
main or pause menu. Use the arrows, then **Apply**. The game keeps running
at your new settings without restarting the level. **Cancel** discards your
changes. The launcher and the **Options** shortcut at the bottom right stay
in sync.

**Resolution** defaults to **Auto**. It picks the largest supported 16:9 size
that fits the display in physical pixels, up to 1920 × 1080. It follows the
display, not the size of the browser window. You can also pick 960 × 540,
1280 × 720, 1600 × 900 or 1920 × 1080. Try 1280 × 720 for smoother play on
slower GPUs. In Side-by-Side, the resolution applies to each view.

**Graphics**:

* **Original** — the game's textures and stage lighting, rendered with WebGPU.
* **Enhanced** (default) — the browser Ultra renderer, with reconstructed
  textures, ray-traced lighting, reflections and HDR glow.
* **Side-by-Side** — Original on the left, Enhanced on the right. One game,
  camera, clock and set of controls. Both panes show the full camera view;
  menus, the console and movies stay full-size. This mode costs more GPU
  work. The `screenshot` command captures both panes; save thumbnails stay
  single-view.

Press **Enter** or click at the title. Choose **New Game**, then a difficulty.
Use **Options → Fullscreen** or **Alt+Enter**. Press **Space** to skip a video
or cutscene without leaving fullscreen. The prompt fades after a few seconds,
but Space still works. Release it and press again to jump once play resumes.

Skipping with **Space** captures the mouse. If you already have mouse control,
it stays captured through cutscenes. If you see the cursor in the world, click
once to capture it; that click does not fire. **Esc** releases the mouse and
opens the menu. Your browser can also exit fullscreen on Escape. If capture is
blocked, try clicking again or drag to look. Leaving the tab suspends game time
and audio.

| Action | Default |
| --- | --- |
| Move, look | WASD, mouse |
| Skip video or cutscene | Space |
| Jump, crouch, use | Space, F, Enter |
| Attack, alternate attack | Left, right mouse |
| Select weapon | Wheel or number keys |
| Cheshire Cat | C |
| Quicksave, quickload while playing | F4, F1 |
| Switch Original / Enhanced | F8 |
| Toggle Side-by-Side / Enhanced | Shift + F8 |
| Toggle game console | Backquote |

**Options** shows the defaults and lets you mute audio or change game files.
Use the game's Controls menu to rebind gameplay keys.
A standard browser gamepad uses the sticks for movement/look, A to jump,
B to use/crouch, triggers to attack, bumpers to cycle weapons and Start for
the menu. Keyboard and mouse are the primary desktop controls.

### Saves and local files

* Nothing is uploaded. The site supplies the engine, shaders and reconstruction model, not game data. The picker reads an
  allowlist of matching files. No native executable, user config, extra mod,
  or existing save from the selected directory is mounted.
* Open the same address (including the port) in the same Chrome profile.
  With the File System Access API, the site remembers a **read-only handle**
  to the folder or archive you selected. Quitting the game keeps the choice.
  On your next visit you’ll see your selected location, graphics settings
  and **Play** instead of the file picker. If Chrome needs permission again, it
  will ask when you click **Play**. Choose **Allow on every visit** if offered.
  **Change files** removes the saved choice, not your progress. Keep the
  originals in place. Browsers offering only the plain file-input fallback
  require reselection because there is no reusable handle.
* The separate IndexedDB `/profile` contains settings and saves, including
  thumbnails. **Load/Save** lists manual and automatic saves; the quicksave
  is separate. Clearing site data also deletes progress. Storage failures
  show a warning. Different hosts, ports and browser profiles do not share saves.
* Folders and stored archive entries are read on demand. A compressed outer
  archive needs to be decompressed again when reopened. Its selected files
  stay in worker RAM during play (roughly 630 MiB for the tested compressed
  install, **in addition to** engine and graphics memory), not in a persistent
  asset cache. A folder avoids that decompression and memory overhead.
* Archive support: one unambiguous installation, single volume under 2 GiB,
  conventional ZIP (stored/Deflate, no ZIP64). For other formats, choose the extracted
  folder. See `files.js` for exact paths and safety limits.

## Build and check

Run from the repository root with CMake 3.22+, Python 3, Node.js and the
[Emscripten SDK](https://emscripten.org/docs/getting_started/downloads.html).
Install and activate **4.0.23** in the SDK directory and source `emsdk_env.sh`
in your shell. CI uses the same SDK version. The optional ZIP loader reuses
the engine’s PK3 reader. No third-party runtime fetches are needed.

```sh
emcmake cmake -S src/web -B build/web -DCMAKE_BUILD_TYPE=Release
cmake --build build/web --parallel 4
(cd build/web && node module_check.js)
node src/web/site-check.cjs
```

Optional end-to-end checks need installed Google Chrome, the Node `playwright`
package and **your own local game files**. Each input uses a fresh browser
profile, not your personal saves. Supply one or more paths:

```sh
node src/web/game-check.cjs /path/to/base
node src/web/game-check.cjs /path/to/your.zip
```

The module check validates the ABI, not gameplay. `site-check.cjs` checks
that the upload directory contains exactly the expected runtime files,
license and page. `game-check.cjs` serves those files at a project subpath
with only allowlisted GETs, supplies a real local handle and uses a simulated
standard gamepad at the title. It verifies the Play step, Auto resolution,
Apply and Cancel in the game’s Video menu and a live resize while paused.
It visits Controls, starts a game, skips both the video and the scripted intro
with Space in fullscreen, checks mouse capture without a click, graphics
switching, audio, movement and quicksave/quickload, then refreshes without a picker,
clicks Play again and loads an autosave through the original UI.
With a folder it also switches to two other campaign maps in the same worker.
It does not certify every level, a physical controller, or a full playthrough.

## Runtime

`game.js` owns the dedicated worker, local file reads, profile and animation
loop. `platform.c` drives `Com_Init` / `Com_Frame` and loopback single-player
networking. `alice.wasm` links the actual client, server, UI, renderer and
shared engine. `fgame.wasm` and `cgame.wasm` have separate C++ registries but
share the main module's memory. They stay resident: release per-level pointers
before freeing tagged memory and keep constructor-registered event definitions.
The build embeds the port's PC binding and control definitions, not an original
PK3 or an installation. `audio.c` and `audio.js` send voices, music and movie
sound to Web Audio. This is not the native reverb implementation.

## Browser Ultra

**Original** renders the game’s own stages on WebGPU (`raster.cpp`, `gpu.js`,
`stages.wgsl`). **Enhanced** uses the same scene compiler, geometry refinement,
light tree and frame-budget controller as [Ultra on Mac](../../docs/mac-path-tracing.md).
It replaces the 3D world pass, not the UI, video player or game simulation.
The console variable `r_webUltra` selects Original (`0`), Enhanced (`1`), or
Side-by-Side (`2`). No native packs, Python environment or training step are
needed to play.

* **Local 4× neural reconstruction.** `reconstruct.wgsl` runs an eight-layer RGB
  student trained against 4× Remacri. The 251,056 weights in `sr.bin` occupy
  502,112 bytes (little-endian binary16). WebGPU unpacks them and computes
  in float32; no optional shader features are required. The file contains no
  texture pack. The full Remacri model does **not** run in
  the browser. The student approximates its output; fine lettering, hair and
  irregular surface detail can still differ.

  Ultra draws the original immediately, then processes visible world and model
  textures on the GPU. It uses up to 128×128 source texels per frame, reading
  eight extra source texels around tiles with the texture's real repeat/clamp
  modes. Two shared scratch buffers use about 9.85 MiB. Only a completed image
  replaces the original. The network predicts RGB, not transparency. The new
  4× and 2× levels use filtered source alpha; native and lower mips are copied
  unchanged. UI, movies, lightmaps, constant swatches, images over 1024 on
  either side and extra effect passes aren't fed to the network.
  The current level's additional textures have a 256 MiB GPU residency budget,
  not an upfront reservation, download or disk cache. Inactive textures can
  be evicted. If all slots are in use the remaining draws keep native textures.
* **Materials and relief.** A second worker (`materials.js`, `intrinsic.cpp`)
  estimates illumination, slopes, roughness and metal coverage from original
  pixels, not sharpened artwork. It uses the same surface profiles as the
  offline tools, exported at build time from `tools/surface_profiles.py`.
  Structural recipes add height fields for eligible materials. The worker
  builds one sheet at a time; the renderer swaps in a complete set of maps
  between frames. These are transient work buffers, not another installation.
* **Geometry.** The shared `src/mac/scene.c` and `geometry.cpp` compile material
  layers and refine meshes in WebAssembly. `rays.cpp` builds a static tree once
  and rebuilds a linear tree for posed geometry, including off-camera shadow
  casters. `primary.wgsl` rasterizes camera hits at display resolution, traces
  relief through eligible surfaces and evaluates the material with `paint.wgsl`.
* **Lighting.** `direct.wgsl` and `lighting.wgsl` trace up to two bounces,
  including direct and indirect light, emissive geometry, reflections,
  transmission through water and glass, and participating media. Original
  lightmaps calibrate six scene-wide values once. They are **not** added to
  the traced image. Fences, lamp struts and other details without a usable
  lighting sample get a direct shadow test instead of the background color.
* **Reconstruction and Looking Glass.** Diffuse and glossy light keep separate
  histories. Reprojection uses the display pixels actually sampled by the
  previous lighting grid, even when its size changes. `resolve.wgsl` also
  keeps a short, display-resolution history of diffuse illumination. A thin
  surface can move between rays without losing its light. Reuse requires a
  matching triangle and depth in the previous pose, and falls off when a
  light or shadow changes. Texture detail, reflections and glow stay out of
  this extra history. `lens.wgsl` combines local scattering, glass, sparks
  and bloom before the camera response and HUD. Newly revealed surfaces,
  camera cuts and fast motion can still show noise or changes in detail.

### Where the browser differs

WebGPU uses a software ray tree, not Metal’s hardware ray queries. To keep the
controls responsive, the browser adjusts the number of lighting samples to
recent frame times, not the strength of the lights or the resolution of the
camera, textures or HUD. At 16:9 the lighting grid ranges from 160×90 to
320×180. Frame rates vary by scene, GPU and browser. The browser uses compact
64×64 tiles for secondary rays, a smaller reconstruction network and lighter
height generation (up to 512 pixels per axis) rather than the offline Ultra
packs. Fine texture detail, reflections and noise can differ from Metal.

### Optional: retrain the browser student

This is a developer workflow, **not** part of building or playing. It needs the
original game in `build/game/base`, `uv`, and the local Remacri checkpoint
verified by `tools/remacri.py`. From the repository root:

```sh
uv run src/web/teacher.py --weights /path/to/remacri.pth
uv run src/web/train.py
# Review build/sr-student.bin before replacing src/web/sr.bin and rebuilding.
```

`teacher.py` makes 416 paired crops from distinct opaque textures with real
context at the crop boundaries. The held-out texture families in `HOLDOUT`
and identical RGB copies are excluded. The private pair cache (`build/sr-pairs`,
about 187 MiB) can be removed after training. Never serve this directory.

`train.py` uses 384 training textures and reserves 32 for validation. It fits
RGB residuals, edge positions and local texture energy, then uses a training-only
patch discriminator to recover fine detail. The exported student uses eight
3×3 convolutions at source resolution, with 64 features and 48 final channels
(RGB × 16 subpixels). No training script, source texture, target image,
discriminator or teacher checkpoint is copied to the browser site.
