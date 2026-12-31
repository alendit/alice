# American McGee’s Alice

Play the original single-player game in **desktop Chrome** or **natively on Apple Silicon**. Keep the original textures and lighting, switch to enhanced graphics, or see both views respond to the same controls side by side.

This is an unofficial port of [Wemino’s reconstructed engine](https://github.com/Wemino/Alice1-decomp). **You need your own game files.** Use the English 2011 PC re-release of *American McGee’s Alice* included with *Alice: Madness Returns*. The sequel’s files and the original 2000 discs aren’t supported.

[Browser guide](src/web/README.md) · [Mac guide](docs/mac-roadmap.md) · [Windows build and upstream history](docs/windows.md) · [Hosting](docs/hosting.md)

## Play in the browser

**[Play in your browser →](https://alendit.github.io/alice/)**

Use current desktop Chrome with hardware acceleration and WebGPU. No installation or sign-in is needed. Prefer to host it yourself? [Download a build and run it locally](docs/hosting.md#local-preview).

1. Select the game folder, or its `base` folder with six `.pk3` files and an `INT` folder. A ZIP containing the installation also works, but a folder opens faster and uses less memory.
2. Choose **Original**, **Enhanced** or **Side-by-Side**, then click **Play**. **Auto** picks a resolution for your display, up to 1920 × 1080. Choosing files or reloading the page never starts the game.
3. Press **Enter** at the title, then choose **New Game**. Skipping with **Space** captures the mouse. If you see the cursor during play, click once to look around.

| While playing | Shortcut |
| --- | --- |
| Move and look | WASD and mouse |
| Jump · crouch · use | Space · F · Enter |
| Skip a video or cutscene without leaving fullscreen | Space |
| Fullscreen | Alt+Enter |
| Quicksave · quickload | F4 · F1 |
| Original ↔ Enhanced | F8 |
| Side-by-Side ↔ Enhanced | Shift+F8 |

Use **Settings → Video → Apply** to change graphics or resolution without restarting. The launcher remembers your choices. **Options** at the bottom right has quick access to both, fullscreen, mute and file selection. **Esc** releases the mouse and may also exit fullscreen.

### What stays on your computer?

The game reads your files locally. It doesn’t upload them or keep a second installation in browser storage. Chrome can remember a read-only file or folder handle; allow access on every visit if offered. Leave the originals in place. On your next visit you’ll see your selection and **Play**. Use **Change files** to pick another location without losing saves. Compressed ZIP entries are unpacked into memory again on each launch.

Browser saves and settings live in site storage. Return to the **same host and port in the same browser profile** to resume. Clearing site data removes those saves. The browser and native app don’t share a profile.

### What changes in Enhanced?

**Original** uses the game’s textures and lighting. **Enhanced** brings the Mac Ultra rendering pipeline to WebGPU: reconstructed surfaces, two-bounce lighting, traced shadows and reflections, and HDR glow. **Side-by-Side** draws both views of the same running game. It costs more GPU time.

You only need the original game files. Enhanced builds materials locally while you play, so fine detail settles in over the first few seconds. There’s no Ultra pack to download. The browser uses a smaller model trained on 4× Remacri output and adapts how many rays it traces, so it won’t match the Mac pixel for pixel. See [Browser Ultra](src/web/README.md#browser-ultra) and the [Metal rendering guide](docs/mac-path-tracing.md).

## Play on a Mac

**[Download the latest Mac release →](https://github.com/alendit/alice/releases/latest)** · Apple Silicon · macOS 13 or later

Download the `macOS-arm64.zip` asset, unzip it and move **Alice.app** to Applications. No developer tools are needed. The app is ad-hoc signed, not notarized by Apple. See [first launch and game setup](docs/mac-roadmap.md#install-the-mac-release) for the security prompt and how to use your own files. The app starts in Enhanced; native Ultra needs separately generated local packs.

## Build from source

### WebAssembly

Use an activated [Emscripten SDK](https://emscripten.org/docs/getting_started/downloads.html) (tested with **4.0.23**), CMake 3.22+, Node.js and Python 3. No game installation, model training or asset extraction is needed to build.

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

This work builds on [Wemino/Alice1-decomp](https://github.com/Wemino/Alice1-decomp), [VorpalFix](https://github.com/Wemino/VorpalFix) and the [Quake III Arena source](https://github.com/id-Software/Quake-III-Arena). The [upstream notes](docs/windows.md) describe the reconstruction and credit its sources.

The source follows upstream’s [GNU GPL v2](COPYING.txt). That license does not grant rights to the original game data or trademarks. This project is not affiliated with or endorsed by the game’s creators or publisher. Please don’t attach game archives, saves, commercial artwork or model checkpoints to bug reports.
