# zigmol

Zig 製の軽量・高速な分子立体構造ビューア。起動 1 秒未満・低メモリで、カートゥーンや分子表面を美しく描き、
GUI・コマンド・チャット（LLM）のどこから操作しても同じコマンド層を通ります。

English: [README.md](README.md)

## できること

- PDB / mmCIF / SDF / MOL2 の読み込み、PDB ID から RCSB 取得（`zigmol 4hhb`）
- cartoon・sticks・spheres・ballstick・lines・surface（半透明可）、核酸の塩基ラダー、配色スキーム、ラベル、効果（AO・輪郭線・影・深度キュー・リガンドなどを光らせるグロー）
- 選択中心の操作: `select` → `color` / `show` / `label`、sequence パネルと 3D の双方向選択
- 解析: 距離・角度・二面角、水素結合、接触、重ね合わせ（RMSD）、SASA（[zsasa](https://github.com/N283T/zsasa)）
- トラジェクトリ（DCD・XTC・NetCDF）の再生と動画書き出し
- 画像（任意解像度・透過、凡例・スケールバー・キャプション付き）、動画（GIF / APNG / MP4。ターンテーブル・ロック・キーフレーム・トラジェクトリ）、対話的な HTML、セッション、再生できるコマンドスクリプト（.zmc）の保存
- チャット（Claude / OpenAI 互換 / GitHub Copilot / Claude Code）と MCP サーバー（`zigmol mcp`）
- WASM プラグイン（サンドボックス、権限承認）

## インストール

[Releases](https://github.com/iwahibari/zigmol/releases) からダウンロードします。

- **Ubuntu / Debian**: `sudo apt install ./zigmol_0.5.5_amd64.deb`（Dock・ファイルマネージャにも登録されます。アンインストールは `sudo apt remove zigmol`）
- **Windows**: `zigmol-0.5.5-setup.exe` を実行します。署名していないため初回に SmartScreen の警告が出ます。「詳細情報」→「実行」で進めてください。

パッケージは `sh packaging/release.sh` で作れます（Linux 上で両方。Windows 用は NSIS の `makensis` が必要）。

## ビルドと実行

Zig 0.17.1 が必要です。依存ライブラリは初回の `zig build` が取得します。

```sh
zig build                                   # zig-out/bin/zigmol
zig build run -- tests/fixtures/1crn.pdb    # 実行
zig build test                              # 単体テスト
zig build desktop                           # Linux: Dock やファイルマネージャに登録
```

実行時は Vulkan ドライバ（Linux）と X11 または Wayland が必要です。Windows は D3D12 / Vulkan で動きます。

```sh
zigmol 1crn.pdb                 # ファイルを開く
zigmol 4hhb                     # PDB ID で取得して開く
zigmol 4hhb --cmd "select ligand; show sel sticks; color sel byelement"
```

## 使い方

- **マウス**: 左ドラッグ＝回転、中ドラッグ（Shift+左）＝平行移動、ホイール＝ズーム、クリック＝選択、
  Ctrl+クリック＝選択に追加／除外、ダブルクリック＝その原子を回転中心に
- **コマンド**: 画面最下部の入力欄に打ちます（Tab 補完、↑↓ 履歴、`;` 区切り、`help`）。
  一覧は [docs/commands.md](docs/commands.md)。GUI の操作もすべてコマンドとして記録され、`undo` で戻せます。
- **左のパネル**: view（表示設定）、sequence（配列）、command（ログ）、terminal、analysis、plugin
- **右のパネル**: チャット。接続先はヘッダーのチップから選びます。
- **設定**: `~/.config/zigmol/setting.json`（Windows は `%APPDATA%\zigmol\setting.json`）。設定画面と双方向に同期します。

```
select /A:10-50          # 鎖 A の 10–50 残基を選択
color sel red            # 選択を赤に
show ligand sticks       # リガンドをスティック表示
hbonds                   # 水素結合を破線で表示し、結果タブに一覧
open run.xtc; play       # トラジェクトリを付けて再生
save view.html           # 回転できる HTML として書き出し
```

## ヘッドレス実行と AI エージェント

zigmol はウィンドウなしでも動くので、エージェント（Claude Code、CI、スクリプト）から GUI と同じ操作ができます。

```sh
zigmol mcp --headless                                  # ウィンドウ不要の MCP サーバー（stdio）
claude mcp add zigmol -- zigmol mcp --headless         # Claude Code に登録
zigmol 4hhb --headless --cmd "preset 2; set shadows on" --render fig.png --size 1600x1200
zigmol 4hhb --headless --cmd "preset 2; movie turn.gif turntable frames 72" --size 800x600   # GIF / APNG は ffmpeg 不要
zigmol --headless --script figure.txt --json           # コマンドごとに JSON 1 行。失敗があれば終了コード 1（--strict でそこで停止）
printf 'open 1crn.pdb\ncolor rainbow\nsave view.png\n' | zigmol --headless --script -
zigmol 4hhb --headless --cmd "preset 2; save fig.zmc"   # .zmc = シーンを組み立てたコマンド列。`open fig.zmc` で再生
```

`zigmol mcp` は起動中のウィンドウがあればそこへ中継し、なければ自分のプロセスで処理します。
MCP ツール: run_commands、get_scene、describe_model、query、get_selection、get_atoms、get_measurements、
get_view / set_view（数値でのカメラ指定。`camera` コマンドでも同じ）、check_framing（対象が画面に収まっているか、
大きさ、何に隠れているか）、render_to_file、capture_view、get_log、export_script、list_tabs、get_command_help。
加えてプロンプト（図と動画のレシピ）とリソース（シーン・ログ・スクリプト・ガイド）を公開します。
アプリ内チャットも同じツールと同じガイド（[AGENTS.md](AGENTS.md)）を使います。

## ドキュメント

- [docs/SPEC.md](docs/SPEC.md): 仕様とマイルストーン
- [docs/commands.md](docs/commands.md): コマンド一覧（`zig build docs` で生成）
- [docs/plugins.md](docs/plugins.md): プラグインの作り方
- [docs/bench.md](docs/bench.md): ベンチマーク
- [docs/ROADMAP.md](docs/ROADMAP.md): ロードマップ
- [AGENTS.md](AGENTS.md): AI エージェント向けの手引き（ツール、指定子、図と動画のレシピ。英語）
- [CLAUDE.md](CLAUDE.md): 開発の約束事
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md): 依存ライブラリのライセンス

## ライセンス

MIT（[LICENSE.md](LICENSE.md)、Copyright (c) 2026 iwahibari）。依存ライブラリは THIRD_PARTY_NOTICES.md を参照してください。
