# zigmol

Zig製の軽量・高速な分子立体構造ビューア。PyMOL / ChimeraX の日常的な可視化作業を
「起動1秒未満・低メモリ・美しい描画」で置き換えることを目指す。

- 仕様: [docs/SPEC.md](docs/SPEC.md)（企画書: docs/kikakusho.pdf）
- UIモック: [docs/mock/](docs/mock/)
- 開発ルール: [CLAUDE.md](CLAUDE.md)
- コマンド一覧: [docs/commands.md](docs/commands.md)

## ビルド

Zig 0.17.1（`build.zig.zon` の `minimum_zig_version`）が必要。依存ライブラリは
`zig build` が自動で取得する（初回のみネットワークが必要）。

```sh
zig build                      # zig-out/bin/zigmol
zig build run                  # 実行
zig build test                 # 単体テスト
zig build -Doptimize=ReleaseSafe
zig build spike                # M0 GPU層スパイク（spike-wgpu / spike-sokol）
zig build check -Dtarget=x86_64-windows-gnu   # Windows向けクロスコンパイル確認
```

Linux では X11/Wayland のヘッダを同梱しているため -dev パッケージは不要。実行時は
Vulkan ドライバ（`libvulkan.so.1`）と、X11 または Wayland のクライアントライブラリが必要。

## 実行

```sh
zigmol [file|PDB-ID] [--repr spheres|sticks|ballstick|lines] [--cmd "select ligand; color sel red"]
       [--platform any|x11|wayland|win32] [--frames N] [--no-vsync] [--no-libdecor] [--size WxH]
       [--screenshot out.ppm] [--bench] [--render out.png]
```

- PDB ID（例 `zigmol 4hhb`）は RCSB から取得して `~/.cache/zigmol/pdb/` に保存する。
- マウス: 左ドラッグ＝回転、中ドラッグ（または Shift+左）＝平行移動、ホイール／右ドラッグ＝ズーム、
  クリック＝選択、Ctrl+クリック＝選択に追加／除外、ダブルクリック＝その原子を回転中心に。
  3D ビュー上で Ctrl+Z / Ctrl+Shift+Z が undo / redo。
- コマンドは command タブに入力する（Tab 補完、↑↓ 履歴、`help`、`;` 区切り）。一覧は
  [docs/commands.md](docs/commands.md)。GUI 操作（メニュー、クイックバー、sequence パネル、view タブ、
  カラーピッカー、setting 画面）はすべてコマンドに変換されて log タブに `[gui ]` として残り、`undo` で戻せる。
- 設定は `~/.config/zigmol/setting.json`（Windows は `%APPDATA%\zigmol\setting.json`）。setting 画面と
  ファイルは双方向に同期する（外部エディタでの編集は 1 秒以内に反映）。`set` はセッション限り、`setting` が永続。
- `--cmd` は起動後にコマンドを実行する。`--frames` と `--screenshot` はテスト・CI 用（N フレーム描画して
  最後の画面を PPM に書き出す）。`--ui command|log|view|settings|picker` は画面確認用の初期状態。
- `--render out.png`（ウィンドウなし、`--size` の大きさ）で画像だけを書き出せる。アプリ内では
  `save figure.png width 3000 transparent supersample 2` のように任意サイズ・透過・スーパーサンプリングで保存できる
  （4096 px ごとのタイル分割で大判に対応）。
- 描画: カートゥーン（ファイルの HELIX/SHEET がなければ DSSP 相当で判定）、インポスター球・棒、SSAO、輪郭線、
  深度キュー、FXAA、SDF ラベル。`set ao|outline|depthcue on|off`、`set quality low|medium|high`、
  `set lighting full|soft|flat`、`preset 1-4` で切り替える。カートゥーンの断面は `set cartoon xsection barbell|oval|rectangle`
  （既定は両縁がパイプ状の barbell）、太さは `set cartoon width|thickness|pipe <倍率>` で変えられる。
- `zig build golden` はヘッドレスで tests/golden/cases.txt を描画して参照 PNG と比較する（`zig build golden-update` で更新）。
- `--bench` は 300 フレーム回転させて読み込み・描画の計測値を JSON で出力する。
  `zig build bench -Doptimize=ReleaseFast` で 1CRN / 4HHB / 1AON / 3J3Q を順に計測する（docs/bench.md）。
- `zig build docs` がコマンドレジストリから docs/commands.md を再生成する。

## 進捗

- [x] M0 基盤: ウィンドウ（GLFW 3.4）、wgpu-native（Vulkan / D3D12）、Dear ImGui、モックどおりの画面枠、CI、GPU層スパイク
- [x] M1 ビューア核: PDB / mmCIF 読み込み、結合推定、インポスター球・棒・GPU ライン、カメラ、ピッキング、ベンチ
- [x] M2 コマンドと選択: 指定子パーサ、コマンドレジストリと undo/redo、select/show/hide/color/label/view ほか、
      command・log タブ、sequence パネルと選択同期、クイックバー、setting.json と setting 画面の双方向同期、カラーピッカー
- [x] M3 美しい描画: cartoon、二次構造（DSSP 相当）、SSAO、輪郭線、深度キュー、FXAA、配色スキーム、Preset 確定、
      SDF ラベル、画像出力（任意解像度・透過・タイル分割）、ヘッドレス描画とゴールデン画像テスト
- [ ] M4 チャットとMCP
- [ ] M5 プラグイン
- [ ] M6 解析と保存
- [ ] M7 トラジェクトリ
