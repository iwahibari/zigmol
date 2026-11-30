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
  最後の画面を PPM に書き出す）。`--ui view|sequence|command|terminal|analysis|plugin|chat|chat-model|docks-closed|tabs|settings|picker` は画面確認用の初期状態。
- `--render out.png`（ウィンドウなし、`--size` の大きさ）で画像だけを書き出せる。アプリ内では
  `save figure.png width 3000 transparent supersample 2` のように任意サイズ・透過・スーパーサンプリングで保存できる
  （4096 px ごとのタイル分割で大判に対応）。
- 描画: カートゥーン（ファイルの HELIX/SHEET がなければ DSSP 相当で判定）、インポスター球・棒、SSAO、輪郭線、
  深度キュー、FXAA、SDF ラベル。`set ao|outline|depthcue on|off`、`set quality low|medium|high`、
  `set lighting full|soft|flat`、`preset 1-4` で切り替える。カートゥーンの断面は `set cartoon xsection rounded|oval|barbell`
  （既定は角を丸めた平板 rounded）、太さは `set cartoon width|thickness|pipe <倍率>` で変えられる。
- `zig build golden` はヘッドレスで tests/golden/cases.txt を描画して参照 PNG と比較する（`zig build golden-update` で更新）。
- `--bench` は 300 フレーム回転させて読み込み・描画の計測値を JSON で出力する。
  `zig build bench -Doptimize=ReleaseFast` で 1CRN / 4HHB / 1AON / 3J3Q を順に計測する（docs/bench.md）。
- `zig build docs` がコマンドレジストリから docs/commands.md を再生成する。

## チャットと MCP（M4）

LLM は画面を直接触らず、6 つのツール（run_commands / get_scene / query / get_selection / capture_view /
get_command_help）を通してコマンドを発行する。ツール定義は `src/agent/tools.zig` の 1 か所にあり、
アプリ内チャットと MCP サーバーの両方が同じものを使う。LLM が実行したコマンドは chat タブと log に残り、
1 ターン分まとめて `undo`（chat タブの「undo turn」）できる。

- **chat タブ（Claude サブスクリプション）**: Log in で「Claude subscription」を選び **Log in with Claude** を押すと、
  ブラウザが開いて OAuth ログインが始まる（裏で Claude Code CLI の `claude auth login` を動かし、表示された URL を開く。
  ブラウザからコードを求められたときは chat タブの欄に貼る）。完了すると自動で確認され、以後の chat は Claude Code CLI を
  非対話モードで起動して行う。zigmol はトークンに触れず、CLI が `zigmol mcp` 経由でこのウィンドウに接続してコマンドを実行する
  （SPEC §8 の方式）。Claude Code CLI のインストールが必要（`setting agent.claude_command` で実行ファイルを指定可、
  `agent.claude_model` でモデル指定）。
- **chat タブ（GitHub Copilot）**: 「GitHub Copilot」を選び **Log in with GitHub** を押すと、GitHub のデバイスログインが始まる。
  chat タブに 8 桁のコードが出て、開いた github.com/login/device のページにそのコードを入れると承認される。
  以後の chat は Copilot の API（OpenAI 互換、`agent.copilot_model` 既定 gpt-4.1）で動く。GitHub のトークンは `credentials.json`
  に保存され、**Log out** で消える。Copilot のサブスクリプションがあるアカウントが必要。
- コマンドからも操作できる: `chat status` / `chat login [key]` / `chat code <code>` / `chat logout` / `chat cancel`。
- **chat タブ（API キー直結）**: chat タブの **Log in** でプロバイダを選び API キーを入力する。「Remember on this computer」を
  付けると setting.json とは別の `credentials.json`（権限 0600）に保存され、次回も使える（**Log out** で消える）。
  環境変数 `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` や、`setting agent.api_key_command "secret-tool lookup service zigmol"` の
  ようにキーを出力するコマンド（OS の資格情報ストア経由）も引き続き使える。キーは setting.json やログには書かない。
  `setting agent.endpoint http://localhost:11434/v1` のように OpenAI 互換エンドポイント（ローカル LLM）も使える。
- **Claude Code から**: `claude mcp add zigmol -- /path/to/zigmol mcp` を一度登録すると、起動中の zigmol の
  ウィンドウを Claude Code から操作できる（`zigmol mcp` は stdio の MCP サーバーで、ローカルソケット
  `$XDG_RUNTIME_DIR/zigmol.sock`（Windows は `%TEMP%\zigmol-<user>.sock`）経由で GUI に中継する）。
  `setting agent.mcp_enabled false` で受け付けを止められる。
- 元に戻せない操作（`save` の上書き、`close`、`quit`）は LLM からは確認なしに実行できない（`confirm` 付きで再要求される）。
- テスト: `tests/agent/fake_llm.py` は OpenAI 互換の偽サーバーで、`zigmol 4hhb --ask "…"` と組み合わせると
  チャット経路を自動で検証できる。

## プラグイン（M5）

WASM モジュール + `plugin.toml` を `~/.config/zigmol/plugins/<name>/` に置くと起動時に読み込まれ、
plugin タブで宣言された権限を **allow** すると動き出す。プラグインは WAMR のサンドボックス内の専用スレッドで動き、
trap や無限ループ（命令数上限）を起こしても本体は落ちない。ホスト API v1（コマンド登録、原子データの読み出し、
色・選択の書き込み、コマンド実行、線・球・メッシュの追加、パネル UI）と Zig / C の SDK、サンプル 2 本
（`hello`、`contact-map`）は docs/plugins.md を参照。

```sh
zig build plugins                      # サンプルを zig-out/plugins/ にビルド
zigmol 1crn --plugin-dir zig-out/plugins --cmd "contactmap 8"
```

## ウィンドウ

OS のタイトルバーは出さず、モックどおりメニューバーがタイトルバーを兼ねる（右端に最小化・最大化・閉じる、空き部分の
ドラッグで移動、ダブルクリックで最大化、窓の縁 6 px のドラッグでサイズ変更）。`setting window.decorations true` で OS の
タイトルバーに戻せる。Wayland では移動・サイズ変更をコンポジタに委ねる（xdg_toplevel の move / resize。GLFW に公開 API が
ないので src/platform/glfw_wl.c が GLFW の内部構造体経由で呼ぶ）。`ZIGMOL_DEBUG_WINDOW=1` で起動時にその可否を log に出す。

## ファイルダイアログ

File > Open… と Save > Image… / Session… は OS のファイル選択画面を開く（Ubuntu などの GNOME は zenity、KDE は kdialog、
Windows は共通ダイアログ。別スレッドで待つので描画は止まらない）。どちらも無い環境では zigmol 内蔵のブラウザ
（パス欄に PDB ID も打てる）に切り替わる。`setting files.dialog builtin` で内蔵の方を既定にできる。
ボタンのラベルは先頭を大文字にそろえている。

## 解析・保存・terminal（M6）

- **analysis タブ / コマンド**: `measure distance|angle|dihedral <spec>`、`measure sasa [spec]`、`hbonds [spec] [cutoff Å]`、
  `contacts [spec] [cutoff Å]`、`align #2 #1`（CA の Kabsch 重ね合わせ、RMSD、undo 可）。結果は analysis タブの表に出て、
  行をクリックすると 3D ビューが移動する。距離・角度は破線と値ラベル、水素結合は破線で描かれる（`measure clear`、`hbonds clear`）。
- **surface**: `show [spec] surface` でガウス分子表面（ワーカースレッドで生成、原子の色・ピッキングに追従）。preset 3 は surface + electrostatic。
- **トラジェクトリ**: `open run.xtc`（DCD・XTC・NetCDF）を構造に付けて、`frame 120` / `play fps 30 interpolate on` で再生、`movie out.mp4` で動画（ffmpeg が必要。`movie frames/` なら連番 PNG）。
- **デスクトップ登録（Linux）**: `zig build desktop`（または `zigmol --install-desktop`）で ~/.local/share に .desktop とアイコンを置く。Dock や Alt-Tab、ファイルマネージャに zigmol の名前とアイコンが出て、PDB / mmCIF / SDF / MOL2 を「アプリで開く」の候補になる。外すのは `zigmol --uninstall-desktop`。
- **Web ページ**: `save view.html` で今の表示を 1 ファイルの HTML（WebGL2）に書き出す。ブラウザで開くだけで回転・移動・ズームできる（効果は含まない）。
- **セッション**: `save session.zms` / `open session.zms`。元ファイルを読み直し、表示・色・ラベル・選択・カメラ・設定・計測を復元する。
- **SDF / MOL2**: `open ligand.sdf`、`open ligand.mol2`（結合はファイルの結合ブロック、MOL2 の部分電荷は b-factor 列）。
- **terminal タブ**: OS 既定のシェル（`setting terminal.shell` で上書き）を最後に開いたファイルのフォルダで起動する端末。
  256 色・true color、スクロールバック、ドラッグ選択と Ctrl+Shift+C / Ctrl+Shift+V。端末内で `zigmol open model.cif` と打つと
  起動中のウィンドウで開く（MCP と同じ IPC）。LLM とプラグインは端末に入力できない。

## 進捗

- [x] M0 基盤: ウィンドウ（GLFW 3.4）、wgpu-native（Vulkan / D3D12）、Dear ImGui、モックどおりの画面枠、CI、GPU層スパイク
- [x] M1 ビューア核: PDB / mmCIF 読み込み、結合推定、インポスター球・棒・GPU ライン、カメラ、ピッキング、ベンチ
- [x] M2 コマンドと選択: 指定子パーサ、コマンドレジストリと undo/redo、select/show/hide/color/label/view ほか、
      command・log タブ、sequence パネルと選択同期、クイックバー、setting.json と setting 画面の双方向同期、カラーピッカー
- [x] M3 美しい描画: cartoon、二次構造（DSSP 相当）、SSAO、輪郭線、深度キュー、FXAA、配色スキーム、Preset 確定、
      SDF ラベル、画像出力（任意解像度・透過・タイル分割）、ヘッドレス描画とゴールデン画像テスト
- [x] M4 チャットとMCP: 共通ツール定義、APIキー直結チャット（Anthropic / OpenAI 互換、ストリーミング）、`zigmol mcp`、ローカル IPC、ターン単位の undo
- [x] M5 プラグイン: WAMR 組み込み、ホスト API v1、権限承認、plugin タブ（パネル UI）、Zig / C SDK、サンプル 2 本
- [x] M6 解析と保存: surface、距離・角度・水素結合・接触・SASA、Kabsch 重ね合わせ、セッション保存/復元、SDF/MOL2、terminal タブ（PTY/ConPTY + 自前端末エミュレータ）
- [ ] M7 トラジェクトリ
