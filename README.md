# 甜蜜女友3 · Mac 原生移植

**简体中文** | [日本語](README.ja.md) | [English](README.en.md)

把あざらしそふと（Azarashi Soft）《甜蜜女友3》（日文原名『アマカノ3』，Artemis 引擎）做成在 Apple Silicon 上原生运行的 macOS 应用：arm64 指令，OpenGL ES 经 ANGLE 转到 Metal，音频走 CoreAudio AudioUnit，不经过 Wine、CrossOver 或 Rosetta。

引擎底座来自 [SIRENA-Core/artemis-compat](https://github.com/SIRENA-Core/artemis-compat)。本仓库在其上补齐了 4K（3840×2160）舞台与 E-mote 大图集支持、PC 版 D3D9/DX11 着色器转译、汉化版 `.xp3` 覆盖包只读挂载，以及原生 Objective-C++/AppKit 外壳（简体中文菜单、ProMotion 60 帧节拍、刘海屏全屏避让、存档备份与全 CG 解锁白名单导入）。

本仓库**不含任何游戏文件**，请自行购买正版游戏。构建和运行时只原位读取您自己的游戏目录，不会修改原目录，也不会把游戏资源包复制进应用。

> 这是非官方移植，与あざらしそふと（Azarashi Soft / NEXTON）无关。

## 原理

- `artemis_core`、Lua 5.1.5 和最小化裁剪的 FFmpeg 7.1.1（仅保留游戏用到的 WMV / WMA Lossless / Ogg Theora / Vorbis / Opus 等解码器）在构建期从官方源码静态编译成 arm64，链接进同一个原生 Mach-O 可执行文件，不链接 `/opt/homebrew` 或 `/usr/local` 下的动态库。
- OpenGL ES 由 ANGLE 的 Metal 后端提供。构建脚本从本机已安装的 Chrome、Edge 或任一 Electron 应用里提取 arm64 版的 `libEGL.dylib` 和 `libGLESv2.dylib`（BSD 许可证）放入应用包内签名。
- 应用原位只读挂载游戏的 `Amakano3.pfs`（及 `.000`–`.097` 分卷）与汉化覆盖包 `Amakano3_chs.xp3`。存档、设置、备份和日志统一放在 `~/Library/Application Support/Amakano3/`。

## 测试环境

| 项目 | 版本 |
|---|---|
| 机型 | Apple M1 Pro（MacBook Pro 16 英寸） |
| 系统 | macOS 27.2.1（26B131） |
| Xcode | 27.2（27B52），Apple clang 21.0.0 |
| Homebrew（仅构建工具） | cmake 4.5.1、ninja 1.13.2 |

**系统要求**：Apple Silicon Mac，Xcode 命令行工具或完整 Xcode。只在上述环境中完整构建和测试过；生成的应用声明最低系统为 macOS 14.0，但在更早系统上未实测。

## 已测试的游戏版本

《甜蜜女友3》`[Can/need]` 简体中文汉化补丁版（v1.0，基于 Ver1.02，内部 3840×2160 4K 分辨率，外挂 `Amakano3_chs.xp3`）。日文原版理论可直接挂载 `Amakano3.pfs` 运行，但尚未单独实机跑完流程。

| 文件 | SHA-256 |
|---|---|
| `Amakano3.exe` | `5132eed8c2e4a7d0ec4d853cd2b8247f3a0641c4a3825a8210fd435530e7d716` |
| `Amakano3.pfs` | `97db5f37110c53e34aec6bc76304e15ac296b4427a99f2b452ff014d6c05632e` |
| `Amakano3_chs.xp3` | `d1117b413c009c1fb33248b33d9490e82226f9814782b97954c9c26055347896` |

哈希对不上不代表不能用，只说明那个版本没有测试过。

## 依赖

- Xcode（或 Xcode Command Line Tools，自带 `clang++`、`python3`、`iconutil`、`codesign`）
- Homebrew：`brew install cmake ninja`
- `/Applications` 下装有任一内置 ANGLE 的应用：Google Chrome、Microsoft Edge，或 Electron 应用（如 Visual Studio Code、Discord、Slack）。也可以手动设置 `ANGLE_LIB_DIR` 指向含 `libEGL.dylib` 和 `libGLESv2.dylib` 的目录。提取一次后会缓存在 `stage/angle/`，传 `ANGLE_RESTAGE=1` 可重新提取。
- 网络：首次构建会下载 FFmpeg 7.1.1 官方源码包（校验 SHA-256）和 Khronos GLES/EGL 头文件。

## 构建

```sh
GAME_DIR="/path/to/AMAKANO3" ./build_app.sh
```

- 默认生成 `~/Applications/甜蜜女友3.app`（若已有同名应用，会先移入废纸篓留作回滚副本，再放入新包）。想改输出目录可设置 `APP_OUT_DIR`。
- 首次构建会下载并静态编译 FFmpeg 7.1.1 与引擎核心，耗时数分钟；后续重跑会复用 `stage/` 下的静态库缓存。
- 附加参数：
  - `./build_app.sh --rebuild-native`：强制重新编译 `artemis_core` 与外壳；
  - `./build_app.sh --with-tests`：一并运行 39 项合成回归测试、离屏 ANGLE Metal 渲染回归，以及对 `GAME_DIR` 内全部着色器、132 个 E-mote `.psb` 模型和 4K 视频的只读实包审计（也可直接运行带断点续跑的 `./scripts/pipeline.sh`）。
- `GAME_DIR` 用于从 `Amakano3.exe` 提取高清应用图标，以及在存在 `全CG存档/amakano3/saveg.dat` 时按白名单仅打包 `saveg.dat` 供菜单一键解锁全 CG。不传 `GAME_DIR` 也能完成编译（使用内置生成的替用图标），首次打开应用时会弹出文件夹选择框。

## 运行

- 首次启动若未在默认路径（`~/Projects/Gal/Amakano3/game`）找到游戏，会弹出中文面板让您选择含 `Amakano3.pfs` 的游戏目录，之后自动记住位置。
- 存档、设置、自动备份与日志：`~/Library/Application Support/Amakano3/`（`SaveData/`、`Backups/`、`Logs/engine.log`）。
- 高刷新率屏幕（如 120 Hz ProMotion）默认锁稳 60 FPS，60 Hz 屏幕走硬件垂直同步。
- 菜单栏（简体中文）：
  - 「甜蜜女友3」：导入 PC 存档目录、一键解锁全 CG（自动先将当前 `SaveData` 备份为 ZIP，且仅合并 `g.script` 图鉴记录，不覆盖现有存档槽与语言设置）、备份当前存档、打开存档目录、查看电子说明书、查看运行日志、重新选择游戏目录
  - 「编辑」：标准撤销/剪切/拷贝/粘贴/全选（支持起名与存档备注弹窗内 `⌘V` 粘贴）
  - 「显示」：进入/退出全屏幕（`⌃⌘F`）、限 60 帧开关、4K 原生渲染（3840×2160）与 1080p 轻量渲染切换、多档窗口尺寸预设（960×540 至 1920×1080 及屏幕最大 16:9 适配）、无损截图（`⌘S`，存至 `~/Pictures/甜蜜女友3/`）
- 局内快捷键与原版 `MANUAL` 一致：鼠标左键/回车/`Z` 确认与下一句、右键/`Space`/`Esc`/`F10` 隐藏文本框、滚轮或触控板双指上下滚动打开/翻阅文本履历与推进台词、`Ctrl` 强制快进、`F1`–`F11` 对应语音重放、自动、快进、快存、快读、存档、读档、履历、设置、隐藏窗口与返回标题。

## 与上游的差异

本仓库首个提交完整导入 `SIRENA-Core/artemis-compat` 的 `f5b0c73` 核心源码（不含上游截图目录与 CI 配置）。后续提交是本移植的全部改动：

- 新增 `host/`：macOS 原生 AppKit + ANGLE Metal 宿主 `AmakanoApp.mm` 与离屏实包审计器 `audit_amakano3_assets.cpp`（含 `AMAKANO3_QA_OFFSCREEN=1` 离屏 Metal Pbuffer 隔离测试模式、实包审计突变自测、失焦/切后台帧循环与音频挂起、模态弹窗脚本时钟暂停、游戏内全屏/最小化双向同步、`SIGTERM`/`⌘Q` 自动刷盘、姓名弹窗半角宽度 UTF-8 安全截断）
- 新增 `build_app.sh` 与 `scripts/`：ANGLE 提取、FFmpeg 7.1.1 源码校验静态构建、源码树 SHA 新鲜度校验、断点续跑流水线与自包含打包验签脚本
- 修改与扩展 `engine/`：
  - 新增 `xp3_reader.{h,cpp}` 只读挂载汉化 `.xp3` 覆盖层，并将 `.pfs` 分卷扫描上限扩展至 `.000`–`.999`
  - 将 Metal 纹理与 4K E-mote 图集上限放宽至 `16384`（`512 MiB` 图集缓存），合成器切换 `highp float`；1080p 轻量渲染档位仅缩放渲染 FBO，保持逻辑舞台恒为 3840×2160 避免 4K 按钮裁出屏外
  - 扩展 `hlsl_glsl.cpp` 与 `layer_shader.cpp` 支持 PC 版 D3D9 FX `technique` 剥离与标量赋 `vec2/vec3/vec4` 改写
  - 新增 `[file command="delete"]`（仅限 `SaveData` 沙箱内删除，根治中断存档 `save9999.dat` 自动读档循环）、Theora 0 字节重复帧空包容错与双解码器 `_m.ogv` 灰度遮罩合成、RFT3 外字点阵字体支持、`AsbRunner::Jump/JumpTo` 等待态清理、`com="mark"` / `clickablethreshold` 透明像素命中校验、以及原子写盘与 CoreAudio 唤醒重建
  - 对齐原版 Artemis 未赋值持久化变量返回值（`g.*` / `st.*` / `f.*` 默认 `"0"`），修复启动期隐藏弹窗锁死 `MANUAL` 与正篇点击的问题，并新增白名单全 CG 导入接口 `ImportUnlockGallery`

查看全部改动：`git diff $(git rev-list --max-parents=0 HEAD) HEAD`

## 给 AI agent 的说明

如果您是替玩家构建本项目的 agent：

1. 先向玩家询问正版游戏目录路径。严禁把任何游戏文件、存档或提取出的游戏图标提交进仓库。
2. 用上面的 SHA-256 核对版本；不一致时先告知玩家该版本未经实测，再继续。
3. 运行 `GAME_DIR=… ./build_app.sh`（若 `APP_OUT_DIR` 下已有 `甜蜜女友3.app`，脚本会把旧包移入 `~/.Trash`）。
4. 出错时先看终端输出与 `state/pipeline.log`，运行时问题查看 `~/Library/Application Support/Amakano3/Logs/engine.log`。

## 目录

| 路径 | 内容 |
|---|---|
| `build_app.sh` | 一键构建入口：环境校验、静态编译依赖与引擎、组装并签名 `甜蜜女友3.app` |
| `host/AmakanoApp.mm` | macOS 原生外壳：ANGLE Metal 视图、ProMotion 60 FPS 节拍器、刘海全屏避让、简体中文菜单与存档管理 |
| `host/audit_amakano3_assets.cpp` | 离屏 ANGLE Metal 实包审计器（全量编译着色器、实例化全部 E-mote 模型、解码 4K 视频） |
| `scripts/stage_angle.sh` | 从本机浏览器/Electron 提取 arm64 ANGLE 动态库并获取 Khronos 头文件 |
| `scripts/build_ffmpeg_static.sh` | 下载、SHA-256 校验并静态编译最小化 arm64 FFmpeg 7.1.1 |
| `scripts/extract_exe_icon.py` | 从 `Amakano3.exe` 提取最高分辨率图标生成 `AppIcon.icns`（无 exe 时生成替用图标） |
| `scripts/pipeline.sh` 等 | 支持断点续跑的五阶段构建、回归测试与产物验签流水线 |
| `engine/` | 基于 `SIRENA-Core/artemis-compat` 扩展的跨平台 Artemis 兼容引擎核心与回归测试集 |

## 致谢

- [SIRENA-Core/artemis-compat](https://github.com/SIRENA-Core/artemis-compat)：本移植所基于的开源 Artemis 引擎运行时实现
- `[Can/need]` 汉化组：测试所用的简体中文汉化补丁
- ANGLE（Google）、FFmpeg、Lua 5.1（PUC-Rio）、stb（Sean Barrett）、bc7enc/bc7decomp（Richard Geldreich, Jr.）

## 许可证

[GPL-3.0-or-later](LICENSE)，与上游一致。第三方组件见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。许可证不涵盖游戏本身。
