# American McGee’s Alice

Play the original single-player game in **desktop Chrome** or **natively on Apple Silicon**. Keep the original textures and lighting, switch to enhanced graphics, or see both views respond to the same controls side by side.

This is an unofficial port of [Wemino’s reconstructed engine](https://github.com/Wemino/Alice1-decomp). **You need your own game files.** Use the English 2011 PC re-release of *American McGee’s Alice* included with *Alice: Madness Returns*. The sequel’s files and the original 2000 discs aren’t supported.

[Browser guide](src/web/README.md) · [Mac guide](docs/mac-roadmap.md) · [Windows build and upstream history](docs/windows.md) · [Hosting](docs/hosting.md)

## Play in the browser

Use current desktop Chrome with hardware acceleration and WebGPU. To get a runnable copy without a compiler, open [WebAssembly builds](https://github.com/alendit/alice/actions/workflows/web.yml), choose a successful **main** run and download **alice-web** under **Artifacts**. Sign in with an account that can read the repository.

Extract the download. From the directory containing `index.html`, run:

```sh
python3 -m http.server 8417 --bind 127.0.0.1
```

Open **[127.0.0.1:8417](http://127.0.0.1:8417/)**. Don’t double-click the HTML file or serve your game installation.

1. Choose **Original**, **Enhanced** or **Side-by-Side**.
2. Select your installation folder, its `base` folder, or a ZIP or 7z containing the installation. Look for six `.pk3` files and an `INT` folder. A folder starts faster and uses less memory.
3. Press **Enter** at the title, choose **New Game**, then click in the world to capture the mouse.

| While playing | Shortcut |
| --- | --- |
| Move and look | WASD and mouse |
| Jump · crouch · use | Space · F · Enter |
| Skip a video or cutscene without leaving fullscreen | Space |
| Fullscreen | Alt+Enter |
| Quicksave · quickload | F4 · F1 |
| Original ↔ Enhanced | F8 |
| Side-by-Side ↔ Enhanced | Shift+F8 |

**Options** in the title or pause menu holds graphics, fullscreen, audio and file settings. **Esc** releases the mouse and may also exit fullscreen.

### What stays on your computer?

The game reads your files locally. It doesn’t upload them or keep a second installation in browser storage. Chrome can remember a read-only file or folder handle; allow access on every visit if offered. Leave the originals in place. Compressed archives are unpacked into memory again on each launch.

Browser saves and settings live in site storage. Return to the **same host and port in the same browser profile** to resume. Clearing site data removes those saves. The browser and native app don’t share a profile.

### What changes in Enhanced?

**Original** uses the game’s textures and lighting on WebGPU. **Enhanced** starts with those textures, then reconstructs visible surfaces locally at 4× and adds ray-traced shadows, indirect light and reflections. A small network trained against 4× Remacri runs on the GPU; the browser doesn’t download the full teacher model or a texture pack. **Side-by-Side** draws both views of the same running game. It costs more GPU time.

The browser renderer and native Metal Ultra renderer are different. See [how the browser renderer works](src/web/README.md#browser-ultra) for limits and [the native rendering guide](docs/mac-path-tracing.md) for the Metal modes.

## Build from source

### WebAssembly

Use an activated [Emscripten SDK](https://emscripten.org/docs/getting_started/downloads.html) (tested with **4.0.23**), CMake 3.22+, Node.js and Python 3. The first configure downloads a checksum-pinned 7-Zip decoder. No game installation, model training or asset extraction is needed to build.

```sh
emcmake cmake -S src/web -B build/web -DCMAKE_BUILD_TYPE=Release
cmake --build build/web --parallel 4
(cd build/web && node module_check.js)
node src/web/site-check.cjs
python3 -m http.server 8417 --bind 127.0.0.1 --directory build/web/site
```

**Serve only `build/web/site/`.** [Hosting and release checks](docs/hosting.md) cover the GitHub Actions build and Pages opt-in. The [browser guide](src/web/README.md) explains how to test gameplay with your own local files.

### Apple Silicon

Install Xcode Command Line Tools, CMake and Python 3. The build fetches a pinned SDL3 release.

```sh
tools/package-mac.sh
open build/Alice.app
```

Choose a 7z containing `Alice1/bin/base/` or a [prepared Mac installation](docs/mac-roadmap.md). The default is Enhanced. Native Ultra requires separately generated local artwork and geometry packs. See the [Mac guide](docs/mac-roadmap.md) before launching with `--ultra`.

## Credits and license

This work builds on [Wemino/Alice1-decomp](https://github.com/Wemino/Alice1-decomp), [VorpalFix](https://github.com/Wemino/VorpalFix) and the [Quake III Arena source](https://github.com/id-Software/Quake-III-Arena). The [upstream notes](docs/windows.md) describe the reconstruction and credit its sources. Archive support uses Igor Pavlov’s public-domain [7-Zip](https://github.com/ip7z/7zip) decoder code.

The source follows upstream’s [GNU GPL v2](COPYING.txt). That license does not grant rights to the original game data or trademarks. This project is not affiliated with or endorsed by the game’s creators or publisher. Please don’t attach game archives, saves, commercial artwork or model checkpoints to bug reports.
