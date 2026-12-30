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

Once the location appears, choose **Graphics** and click **Play**. Neither
selecting files nor returning to the page starts the game. Change graphics
later in **Options** at the bottom right of the title or pause menu.

* **Original** — the game's textures and stage lighting, rendered with WebGPU.
* **Enhanced** (default) — the browser Ultra renderer, with reconstructed
  textures and hybrid ray lighting.
* **Side-by-Side** — Original on the left, Enhanced on the right. One game,
  camera, clock and set of controls. Both panes show the full camera view;
  menus, the console and movies stay full-size. This mode costs more GPU
  work. The `screenshot` command captures both panes; save thumbnails stay
  single-view.

Press **Enter** or click at the title. Choose **New Game**, then a difficulty.
Use **Options → Fullscreen** or **Alt+Enter**. Press **Space** to skip a video
or cutscene without leaving fullscreen. The prompt fades after a few seconds,
but Space still works. Release it and press again to jump once play resumes.

In the world, click once to capture the mouse; that click does not fire.
Use **Esc** to release it and open the menu. Your browser can also exit
fullscreen on Escape. If mouse capture is blocked, try clicking again or drag
to look. Leaving the tab suspends game time and audio.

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

* Nothing is uploaded. Only the site code is fetched. The picker reads an
  allowlist of matching files. No native executable, user config, extra mod,
  or existing save from the selected directory is mounted.
* Open the same address (including the port) in the same Chrome profile.
  With the File System Access API, the site remembers a **read-only handle**
  to the folder or archive you selected. Quitting the game keeps the choice.
  On your next visit you’ll see your selected location, **Graphics** and
  **Play** instead of the file picker. If Chrome needs permission again, it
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

Run from the repository root with CMake 3.22+, Node.js and the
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
standard gamepad at the title. It verifies the Play step, visits the game’s
Settings and Controls menus, starts a game, skips both the video and the
scripted intro with Space in fullscreen, checks graphics switching, pointer
lock, audio, movement and quicksave/quickload, then refreshes without a picker,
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

`raster.cpp`, `gpu.js` and `stages.wgsl` render the running game's posed
actors, animated stages, effects, cinematics and HUD. **Original** keeps that
WebGPU raster path with the game's lighting, anisotropic filtering and cubic
magnification. **Enhanced** (`r_webUltra 1`, `0` for Original, `2` for Side-by-Side) adds:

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
* **Material filtering.** Both texture slots use the original alpha coverage
  and anisotropic mip sampling. Directional filtering reduces isolated specks
  without sharpening distant mips. The game’s separate grain layer is filtered
  in its own coordinates. Normal perturbations fade as the pixel footprint grows.
  During movement the renderer reprojects only unlit, static world paint at
  display resolution. The 4×4 cubic footprint must match material and depth;
  actors, animated surfaces, cutouts, glow and UI never enter that history.
  Its two buffers use 16 bytes per display pixel (about 14 MiB at 720p).
* **Hybrid ray lighting.** `scene.c` takes the engine's loaded world, authored
  lights, materials and poses. `rays.cpp` builds a static triangle tree and
  a second tree of visible moving objects. World visibility and animation use
  the existing raster stages. `lighting.wgsl` traces shadows and a secondary
  diffuse or glossy ray, reprojects previous samples, and integrates local
  scattering. `resolve.wgsl` denoises the ray grid separately from the texture
  color, then combines lighting with the original baked fill
  and detail stages, exposure, highlight roll-off and saturation. Glow is
  applied before the HUD. A moving spark follows its original sprite, while
  the extra motes require a positive static light inside actual lamp glass.
* **Tradeoffs.** This is not the native Metal integrator. It uses a smaller
  lighting grid, one bounce, compact secondary-hit paint and a per-cell
  shortlist of static lights. Off-camera moving models aren't in the ray tree.
  The browser keeps the engine's own sky, portals and translucent effects;
  it doesn't trace transmitted rays, use native geometric displacement or
  reproduce every offline material. Fast movement may reveal noise or brief
  changes in detail. Frame rate depends on GPU, scene and resolution.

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
