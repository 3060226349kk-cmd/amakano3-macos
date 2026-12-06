# アマカノ3 · Mac ネイティブ移植

[简体中文](README.md) | **日本語** | [English](README.en.md)

あざらしそふと『アマカノ3』（Artemis Engine）を、Apple Silicon でネイティブ動作する macOS アプリにする移植です。arm64 命令で動作し、OpenGL ES は ANGLE を通じて Metal で描画、音声は CoreAudio AudioUnit で出力します。Wine・CrossOver・Rosetta は使いません。

エンジン基盤は [SIRENA-Core/artemis-compat](https://github.com/SIRENA-Core/artemis-compat) です。このリポジトリでは、4K（3840×2160）ステージと大型 E-mote アトラスへの対応、PC 版 D3D9/DX11 シェーダーの変換、`.xp3` パッチアーカイブのオーバーレイマウントに加え、Objective-C++/AppKit によるネイティブシェル（メニューバー、ProMotion 60fps 固定、ノッチ回避フルスクリーン、セーブバックアップ・全 CG 解放インポート）を実装しています。

このリポジトリには**ゲームファイルは一切含まれていません**。ゲームはご自身で正規に購入してください。ビルドと実行の際はお手元のゲームフォルダを読み取るだけで、元のファイルを書き換えたりアプリ内にコピーしたりすることはありません。

> 非公式の移植です。あざらしそふと（Azarashi Soft / NEXTON）とは関係ありません。

## しくみ

- `artemis_core`、Lua 5.1.5、最小構成の FFmpeg 7.1.1（WMV / WMA Lossless / Ogg Theora / Vorbis / Opus など必要なデコーダのみ）を公式ソースから arm64 向けに静的ビルドし、単一のネイティブ実行ファイルにリンクします。`/opt/homebrew` や `/usr/local` の動的ライブラリには依存しません。
- OpenGL ES は ANGLE の Metal バックエンドが担当します。ビルドスクリプトが、インストール済みの Chrome・Edge・Electron アプリのいずれかから arm64 版の `libEGL.dylib` と `libGLESv2.dylib`（BSD ライセンス）を取り出してバンドルに同梱・署名します。
- ゲーム本体の `Amakano3.pfs`（および `.000`–`.097` 分割アーカイブ）や `.xp3` オーバーレイは元の場所から読み取り専用でマウントします。セーブ・設定・バックアップ・ログは `~/Library/Application Support/Amakano3/` に保存されます。

## テスト環境

| 項目 | バージョン |
|---|---|
| 機種 | Apple M1 Pro（MacBook Pro 16 インチ） |
| OS | macOS 27.2.1（26B131） |
| Xcode | 27.2（27B52）、Apple clang 21.0.0 |
| Homebrew（ビルドツールのみ） | cmake 4.5.1、ninja 1.13.2 |

**動作要件**：Apple Silicon Mac、Xcode（または Command Line Tools）。ビルドと動作確認は上記環境で行っています。アプリの最小 OS 指定は macOS 14.0 ですが、それ以前の環境では未検証です。

## テスト済みのゲーム

『アマカノ3』簡体字中国語パッチ適用版（`[Can/need]` v1.0、Ver1.02 ベース、3840×2160 4K、`Amakano3_chs.xp3` 同梱）。日本語オリジナル版も `Amakano3.pfs` をそのままマウントできる設計ですが、通しプレイでの確認はまだ行っていません。

| ファイル | SHA-256 |
|---|---|
| `Amakano3.exe` | `5132eed8c2e4a7d0ec4d853cd2b8247f3a0641c4a3825a8210fd435530e7d716` |
| `Amakano3.pfs` | `97db5f37110c53e34aec6bc76304e15ac296b4427a99f2b452ff014d6c05632e` |
| `Amakano3_chs.xp3` | `d1117b413c009c1fb33248b33d9490e82226f9814782b97954c9c26055347896` |

ハッシュが一致しなくても動作しないとは限りません。未テストの版であるという目安です。

## 必要なもの

- Xcode（または Xcode Command Line Tools）
- Homebrew：`brew install cmake ninja`
- `/Applications` に ANGLE 内蔵アプリがあること：Google Chrome、Microsoft Edge、または Electron アプリ（Visual Studio Code、Discord、Slack など）。`ANGLE_LIB_DIR` で直接指定することもできます（再抽出は `ANGLE_RESTAGE=1`）。
- ネットワーク：初回ビルド時に FFmpeg 7.1.1 公式アーカイブ（SHA-256 検証付き）と Khronos の GLES/EGL ヘッダーを取得します。

## ビルド

```sh
GAME_DIR="/path/to/AMAKANO3" ./build_app.sh
```

- デフォルトで `~/Applications/甜蜜女友3.app` を生成します（同名アプリがある場合はロールバック用にゴミ箱へ移動してから配置します）。出力先は `APP_OUT_DIR` で変更できます。
- 初回は FFmpeg とエンジン本体の静的ビルドを行うため数分かかります。2 回目以降は `stage/` のキャッシュを再利用します。
- オプション：
  - `./build_app.sh --rebuild-native`：エンジン本体とシェルを最初から再ビルド
  - `./build_app.sh --with-tests`：39 個の回帰テスト、ANGLE Metal オフスクリーン回帰テスト、および実ゲームアーカイブのシェーダー・全 132 個の E-mote `.psb` モデル・4K 動画デコード監査を実行
- `GAME_DIR` を指定すると `Amakano3.exe` から高解像度アイコンを抽出します。未指定でも代替アイコンでビルドでき、初回起動時にゲームフォルダを選択できます。

## 実行

- 初回起動時、`~/Projects/Gal/Amakano3/game` にゲームが見つからなければフォルダ選択ダイアログが開きます（選択後は記憶されます）。
- セーブ・設定・バックアップ・ログ：`~/Library/Application Support/Amakano3/`。
- ProMotion（120Hz）ディスプレイではデフォルトで 60fps に固定されます。
- ショートカット：フルスクリーン切替（`⌃⌘F`）、ロスレススクリーンショット（`⌘S`、`~/Pictures/甜蜜女友3/` に保存）、ゲーム内操作は原作の `MANUAL` 画面に準拠（左クリック/Enter/`Z`、右クリック/`Space`/`Esc`、ホイール・トラックパッドスクロール、`Ctrl` スキップ、`F1`–`F11`）。

## 上流との差分

最初のコミットは `SIRENA-Core/artemis-compat` の `f5b0c73`（スクリーンショットと CI 設定を除く）を無改変で取り込んだものです。以降のコミットが本移植の変更点です：

- `host/` を追加：macOS ネイティブ AppKit + ANGLE Metal シェル `AmakanoApp.mm`、実アセット監査ツール `audit_amakano3_assets.cpp`（オフスクリーン Metal Pbuffer 検証、バックグラウンド/モーダル時の一時停止、ゲーム内フルスクリーン・最小化同期、`SIGTERM`/`⌘Q` 終了時セーブフラッシュ、UTF-8 半角幅境界での安全な名前入力切り詰めを含む）
- `build_app.sh`・`scripts/` を追加：ANGLE 抽出、FFmpeg 7.1.1 静的ビルド、ソースツリー SHA 鮮度検証、チェックポイント再開対応パイプライン
- `engine/` の変更：`.xp3` オーバーレイリーダー、`.pfs.000`–`.999` 走査、16384 テクスチャ＆4K E-mote アトラス対応、論理ステージ 4K 維持のまま 1080p FBO 縮小描画、D3D9 FX / スカラー初期化シェーダー変換、サンドボックス化された `[file command="delete"]`、0 バイト Theora 繰り返しパケット耐性＆`_m.ogv` アルファマスク合成、RFT3 外字フォント対応、`AsbRunner::Jump` 待機状態クリア、`clickablethreshold` 透過判定、アトミックセーブと CoreAudio 復帰、`e:var` 初期値の原作互換修正、全 CG 白リスト解放など

全差分の確認：`git diff $(git rev-list --max-parents=0 HEAD) HEAD`

## AI エージェント向けの注意

プレイヤーの代わりにビルドするエージェント向け：

1. まずプレイヤーにゲームフォルダのパスを確認してください。ゲームファイルやセーブ、抽出したゲームアイコンをリポジトリにコピー・コミットしないでください。
2. 上の SHA-256 で版を確認し、異なる場合は未テストの版であることを伝えてから続行してください。
3. `GAME_DIR=… ./build_app.sh` を実行します。エラー時は端末出力、`state/pipeline.log`、および `~/Library/Application Support/Amakano3/Logs/engine.log` を確認してください。

## クレジット

- [SIRENA-Core/artemis-compat](https://github.com/SIRENA-Core/artemis-compat)：ベースとなったオープンソース Artemis エンジン実装
- `[Can/need]`：動作確認に使用した簡体字中国語パッチ
- ANGLE（Google）、FFmpeg、Lua 5.1（PUC-Rio）、stb（Sean Barrett）、bc7enc/bc7decomp（Richard Geldreich, Jr.）

## ライセンス

上流と同じく [GPL-3.0-or-later](LICENSE) です。サードパーティ製コンポーネントについては [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) を参照してください。ゲーム自体の権利は含まれません。
