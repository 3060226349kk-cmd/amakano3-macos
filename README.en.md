# Amakano 3 · Native macOS Port

[简体中文](README.md) | [日本語](README.ja.md) | **English**

A native Apple Silicon macOS port of Azarashi Soft's *Amakano 3* (*アマカノ3* / *甜蜜女友3*, Artemis Engine): native `arm64` code, OpenGL ES rendered on Metal through ANGLE, and CoreAudio AudioUnit output — without Wine, CrossOver, or Rosetta.

The runtime core builds on [SIRENA-Core/artemis-compat](https://github.com/SIRENA-Core/artemis-compat). This repository adds 4K (`3840×2160`) stage and large E-mote atlas support, PC D3D9/DX11 shader translation, read-only `.xp3` patch overlay mounting, and a native Objective-C++/AppKit macOS shell (Simplified Chinese menus, 60 fps pacing on ProMotion displays, notch-safe fullscreen, automatic ZIP save backups, and whitelist-only full-CG unlock import).

This repository **contains no game files**. Please purchase a legitimate copy of the game. Both building and running read your existing game folder in place without modifying it or copying game archives into the `.app`.

> Unofficial port, not affiliated with or endorsed by Azarashi Soft / NEXTON.

## How it works

- `artemis_core`, Lua 5.1.5, and a minimal FFmpeg 7.1.1 build (retaining only the decoders the game needs: WMV, WMA Lossless, Ogg Theora, Vorbis, Opus, etc.) are compiled from verified upstream source into static `arm64` archives and linked into a single Mach-O executable with zero `/opt/homebrew` or `/usr/local` dylib dependencies.
- OpenGL ES is backed by Google ANGLE's Metal backend. During staging, `scripts/stage_angle.sh` extracts `arm64` `libEGL.dylib` and `libGLESv2.dylib` (BSD license) from an installed Chrome, Edge, or Electron app and signs them inside the bundle.
- Game archives (`Amakano3.pfs` + `.000`–`.097` volumes, plus optional `Amakano3_chs.xp3` overlay) are mounted read-only in place. Saves, settings, backups, and logs live under `~/Library/Application Support/Amakano3/`.

## Tested environment

| Component | Version |
|---|---|
| Mac | Apple M1 Pro (MacBook Pro 16-inch) |
| OS | macOS 27.2.1 (26B131) |
| Xcode | 27.2 (27B52), Apple clang 21.0.0 |
| Homebrew (build tools only) | cmake 4.5.1, ninja 1.13.2 |

**Requirements**: Apple Silicon Mac with Xcode (or Command Line Tools). Built and verified in the environment above; `LSMinimumSystemVersion` is set to macOS 14.0, though older macOS releases have not been tested.

## Tested game edition

*Amakano 3* Simplified Chinese patch edition (`[Can/need]` v1.0 on Ver1.02, `3840×2160` 4K stage with `Amakano3_chs.xp3`). Unpatched Japanese installations using `Amakano3.pfs` directly follow the same archive path but have not been separately playtested end-to-end.

| File | SHA-256 |
|---|---|
| `Amakano3.exe` | `5132eed8c2e4a7d0ec4d853cd2b8247f3a0641c4a3825a8210fd435530e7d716` |
| `Amakano3.pfs` | `97db5f37110c53e34aec6bc76304e15ac296b4427a99f2b452ff014d6c05632e` |
| `Amakano3_chs.xp3` | `d1117b413c009c1fb33248b33d9490e82226f9814782b97954c9c26055347896` |

Different hashes do not necessarily mean incompatibility — only that the edition has not been tested.

## Dependencies

- Xcode (or Xcode Command Line Tools, providing `clang++`, `python3`, `iconutil`, `codesign`)
- Homebrew: `brew install cmake ninja`
- Any ANGLE-embedding app in `/Applications`: Google Chrome, Microsoft Edge, or an Electron app (Visual Studio Code, Discord, Slack, etc.), or set `ANGLE_LIB_DIR` to a directory containing `libEGL.dylib` and `libGLESv2.dylib` (`ANGLE_RESTAGE=1` forces re-extraction).
- Network access on the first build to fetch `ffmpeg-7.1.1.tar.xz` (SHA-256 verified) and official Khronos GLES/EGL headers.

## Building

```sh
GAME_DIR="/path/to/AMAKANO3" ./build_app.sh
```

- Produces `~/Applications/甜蜜女友3.app` (moving any existing bundle of the same name to `~/.Trash` for rollback). Override the destination with `APP_OUT_DIR`.
- The first build downloads and compiles static FFmpeg 7.1.1 and `artemis_core`, taking a few minutes; subsequent runs reuse `stage/`.
- Flags:
  - `./build_app.sh --rebuild-native`: rebuild `artemis_core` and the AppKit host from scratch
  - `./build_app.sh --with-tests`: run all 39 synthetic test suites, offscreen ANGLE Metal regressions, and the read-only real-asset audit across every shader, all 132 E-mote `.psb` models, and 4K video tracks in `GAME_DIR`
- `GAME_DIR` is used to extract the high-resolution icon from `Amakano3.exe` and, if `全CG存档/amakano3/saveg.dat` is present, bundle a whitelist `saveg.dat`-only archive for one-click full-CG unlock. You can also build without `GAME_DIR` (using a generated fallback icon) and select the game folder on first launch.

## Running

- On first launch, if `~/Projects/Gal/Amakano3/game` is not present, an open panel prompts for the directory containing `Amakano3.pfs` and remembers your choice.
- Saves, settings, backups, and logs: `~/Library/Application Support/Amakano3/` (`SaveData/`, `Backups/`, `Logs/engine.log`).
- Locked to a steady 60 fps by default on >60 Hz ProMotion panels.
- Shortcuts & menus (Simplified Chinese UI):
  - Fullscreen toggle (`⌃⌘F`), 60 fps cap toggle, 4K (`3840×2160`) / 1080p stage switch, window size presets, lossless PNG screenshots (`⌘S` → `~/Pictures/甜蜜女友3/`), PC save import, and backup-protected `g.script`-whitelist full-CG unlock
  - In-game keys match the `MANUAL` screen: Left Click / Return / `Z` (advance), Right Click / `Space` / `Esc` / `F10` (hide message window), Mouse Wheel / two-finger trackpad scroll (open/scroll backlog & advance), `Ctrl` (skip), and `F1`–`F11`.

## Differences from upstream

The initial commit imports the files used by the macOS build from `SIRENA-Core/artemis-compat` `f5b0c73` unmodified (omitting upstream screenshots and CI config). Subsequent commits contain this port's work:

- Added `host/`: native AppKit + ANGLE Metal shell (`AmakanoApp.mm`) and offscreen real-asset Metal auditor (`audit_amakano3_assets.cpp`), including offscreen Metal pbuffer QA mode, background/focus/modal suspend guards, bidirectional in-game fullscreen/minimize sync, graceful `SIGTERM`/`⌘Q` save flush, and UTF-8 half-width-safe name truncation
- Added `build_app.sh` and `scripts/`: ANGLE staging, SHA-256 verified static FFmpeg 7.1.1 build, engine source-tree SHA freshness checks, and checkpointed build/verification scripts
- Extended `engine/`: read-only `.xp3` overlay reader, `.pfs.000`–`.999` volume scanning, `16384` texture & `512 MiB` 4K E-mote atlas support, render-only 1080p FBO scaling (keeping logical stage at 3840×2160), `highp float` compositor shaders, D3D9 FX / scalar-to-vector shader translation, sandboxed `[file command="delete"]`, 0-byte Theora repeat-frame handling + `_m.ogv` alpha-mask video compositing, RFT3 gaiji bitmap font support, `AsbRunner::Jump` wait-state cleanup, alpha `clickablethreshold` hit-testing, atomic saves, CoreAudio wake recovery, native Artemis unassigned-variable (`"0"`) semantics, and `ImportUnlockGallery`

Inspect all changes with: `git diff $(git rev-list --max-parents=0 HEAD) HEAD`

## Notes for AI agents

If you are an agent building this port for a player:

1. Ask the player for their game folder path first. Never copy or commit game archives, saves, or extracted game icons into the repository.
2. Check the SHA-256 table above; if hashes differ, let the player know their edition is untested before proceeding.
3. Run `GAME_DIR=… ./build_app.sh` (confirm before replacing an existing `甜蜜女友3.app`).
4. Check script output, `state/pipeline.log`, and `~/Library/Application Support/Amakano3/Logs/engine.log` when diagnosing issues.

## Layout

| Path | Contents |
|---|---|
| `build_app.sh` | Top-level build & install entry point for `甜蜜女友3.app` |
| `host/AmakanoApp.mm` | Native AppKit + ANGLE Metal macOS shell |
| `host/audit_amakano3_assets.cpp` | Offscreen ANGLE Metal auditor for shaders, E-mote PSB models, and 4K video |
| `scripts/stage_angle.sh` | Extracts arm64 ANGLE Metal dylibs and fetches Khronos headers |
| `scripts/build_ffmpeg_static.sh` | Downloads, verifies, and statically builds minimal arm64 FFmpeg 7.1.1 |
| `scripts/extract_exe_icon.py` | Extracts `.icns` from `Amakano3.exe` (with generated fallback icon) |
| `scripts/pipeline.sh` & helpers | Checkpointed 5-stage build, test, and verification pipeline |
| `engine/` | Cross-platform Artemis runtime core & test suite (with macOS/4K extensions) |

## Credits

- [SIRENA-Core/artemis-compat](https://github.com/SIRENA-Core/artemis-compat), the open-source Artemis runtime this port builds upon
- `[Can/need]` localization group, for the Simplified Chinese patch used in testing
- ANGLE (Google), FFmpeg, Lua 5.1 (PUC-Rio), stb (Sean Barrett), bc7enc/bc7decomp (Richard Geldreich, Jr.)

## License

[GPL-3.0-or-later](LICENSE), matching upstream. Third-party notices are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). The license does not cover the game itself or its assets.
