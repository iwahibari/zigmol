# zigmol 開発指示書・プラン

Nov 20, 2026 · @iwahibari

## 1. 概要とゴール

zigmolは、Zigで書く軽量・高速な分子立体構造ビューアで、PyMOL/ChimeraXの日常的な可視化作業を「起動1秒未満・低メモリ・美しい描画」で置き換えることを目指す。操作は「選択したものに対して色・表示・ラベルを与える」というChimeraX流のモデルに統一し、GUI・コマンド・チャット（LLM）の3経路がすべて同じコマンド層を通る。

**ゴール**

- 低メモリ・高速：10万原子の構造を1秒以内に開き、60 fps以上で回せる（数値目標は10章）。
- 美しい描画：インポスター球、滑らかなカートゥーン、アンビエントオクルージョン、輪郭線を標準装備。
- 選択中心の操作：`select` → `color` / `show` / `label` の一貫した文法。
- チャット操作：自然文をコマンド列に変換して実行。自分のClaude契約（APIキーまたはClaude Code等からのMCP接続）を使う。
- プラグイン：WASMで機能追加でき、本体を落とさない。
- 将来：MDトラジェクトリ（XTC/DCD等）を軽く再生する。データモデルは最初からフレーム配列を前提にする。

**非ゴール（v1.0まで）**

- 構造編集・モデリング、密度マップ、ドッキング等の計算機能（プラグイン側の領域とする）。
- PyMOL/ChimeraXのセッションファイルやスクリプトの完全互換。
- macOS対応（設計上は妨げないが、検証対象外）。

## 2. 確定した前提

以下はヒアリングで確定した事項で、以降の章はすべてこれを前提にしている。

| 項目 | 決定 | 設計への影響 |
| --- | --- | --- |
| 対応OS | Windows 10/11、Linux（ともにx86\_64） | GPUはVulkan / D3D12。macOSは検証対象外 |
| LLM接続 | 両対応：APIキー直結のアプリ内チャット＋MCPサーバー | ツール定義を1か所に置き、両経路で共有する |
| プラグイン | WASM（サンドボックス） | ホストAPIをC ABI相当の関数群として定義する |
| コマンド体系 | ChimeraX寄り（指定子＋動詞） | `#model/chain:residue@atom` の指定子パーサが中核 |
| 画面構成 | 添付pptxのモックを踏襲 | 左に3Dビュー、右にクイックバー＋上下2段のタブパネル |

## 3. 技術スタック

推奨構成は「Zig本体＋wgpu-native＋Dear ImGui＋WAMR」で、依存はこの4つに絞る。GPU層とUI層は代替案があるため、M0で小さな検証（スパイク）を行ってから確定する。

| 層 | 推奨 | 理由 | 代替案 |
| --- | --- | --- | --- |
| 言語 | Zig 0.17.1（2026-11-02時点の最新安定版、[ziglang.org](https://ziglang.org/download/)）を `build.zig.zon` で固定 | Zigは破壊的変更が多い。バージョンを固定し、更新は明示的な作業として行う | — |
| GPU | wgpu-native（WebGPU API、シェーダはWGSL） | WindowsはD3D12/Vulkan、LinuxはVulkanを1つのAPIで扱える。コンピュートシェーダが使え、将来のWeb版にも道が残る | sokol\_gfx（より軽量、GL/D3D11）、Vulkan直書き |
| ウィンドウ・入力 | GLFW 3.4 | 小さく、WindowsとLinux（X11/Wayland）をカバー | SDL3 |
| UI | Dear ImGui（C API経由）＋独自テーマ | 即時モードで高速。モックの等幅フォント基調の画面と相性が良く、ドッキングやタブが最初からある | 独自の即時モードUI（依存ゼロだが工数大） |
| WASMランタイム | WAMR（wasm-micro-runtime） | C製で小さく、インタプリタとAOTの両方を持つ。メモリ上限を設定できる | wasm3（最小）、wasmtime（高速だが大きい） |
| HTTP・JSON | Zig標準ライブラリ（`std.http`、`std.json`） | LLM APIとRCSBからの取得に外部依存が要らない | libcurl |
| フォント | 等幅フォントを同梱＋OSの日本語フォントにフォールバック | チャットの日本語表示に必要。CJKフォントは同梱するとバイナリが肥大する | — |

wgpu-nativeのZigバインディングは複数存在するが（例：[wgpu-zig](https://codeberg.org/shahwali/wgpu-zig)）、小規模な個人メンテが多い。バインディングには依存せず、公式の `webgpu.h` / `wgpu.h` を `@cImport` で直接使う方針とする。

**読み込み形式の優先順位**：PDB、mmCIF（M1）→ SDF/MOL2（M6）→ BinaryCIF、XTC/DCD/TRR（M7）→ GRO（GROMACS の座標。.xtc の相手）。すべて自前パーサで書く。

## 4. アーキテクチャ

GUI・コマンド入力・チャット・プラグインの4経路は、すべてコマンド層を通ってシーン状態を変更する。これによりUndo・ログ・スクリプト化・LLM操作が1つの仕組みで成立する。

&#91;embedded content: アーキテクチャ · 4つの入力経路、1つのコマンド層\]

レンダラとUIはシーン状態を読むだけで、IOワーカーは読み込んだ結果をシーン状態に渡す。

**ディレクトリ構成**

| パス | 責務 |
| --- | --- |
| `src/core/` | 構造データ（SoA）、結合・二次構造、選択ビットセット、指定子の評価 |
| `src/io/` | PDB・mmCIFパーサ、RCSBからの取得、トラジェクトリ読み込み |
| `src/cmd/` | コマンドパーサ、レジストリ、実行、Undoスタック、スクリプト |
| `src/render/` | wgpu初期化、各描画パス、シェーダ（WGSL）、ピッキング、画像出力 |
| `src/ui/` | レイアウト、メニュー、クイックバー、各タブパネル |
| `src/agent/` | LLMクライアント、ツール定義、MCPサーバー、IPC |
| `src/plugin/` | WASMホスト、ホストAPI、権限管理 |
| `src/platform/` | ウィンドウ、入力、ファイルダイアログ、設定の保存場所 |
| `tests/` 、 `bench/` | フィクスチャ構造、ゴールデン画像、ベンチマーク |

**データモデル**

- 階層は モデル → 鎖 → 残基 → 原子。各階層は「子の範囲（開始・個数）」を持つだけで、ポインタは持たない。
- 原子の不変データ：元素、原子名、所属残基、B因子、占有率。
- 原子の表示データ：色（RGBA 4バイト）、表示形式のビットマスク（1バイト）、ラベル有無。
- 座標はフレームごとの `f32` 配列。静的構造はフレーム数1のトラジェクトリとして扱い、将来のMD再生で構造を変えない。

**スレッド**：メイン（UIと描画）、IO・メッシュ生成用ワーカープール、ネットワーク（LLM・MCP）の3系統。シーン状態を書き換えるのはメインスレッドだけで、他スレッドはキュー経由でコマンドを渡す。

## 5. UI仕様

画面は docs/mock/Main.dc.html（Zed 風のドック構成）を正とする。22 px のヘッダー、左ドック（アイコンバーでパネルを切り替え）、中央（開いているモデルのタブ＋3Dビュー）、右ドック（chat）、22 px のステータスバー。ドックは境界のドラッグで幅を変え、ヘッダー端のボタンで閉じる（閉じたドックは消え、開くボタンだけが中央のタブ列の端に残る）。影や角丸カードは使わず、1 px の境界線（#bdbdbd）で領域を区切る。配色は灰色基調（#333333 / #2b2b2b / #1e1e1e、アクセント #e5c07b）、書体は Noto Sans JP と JetBrains Mono、アイコンは Google Fonts の Material Icons（Two Tone）。

| 領域 | 内容 | 動作 |
| --- | --- | --- |
| ヘッダー | ロゴ、File（open in new tab… / open in this tab… / open trajectory…（トポロジー＝構造ファイルとトラジェクトリ .xtc / .dcd / .nc の 2 欄のフォーム。各欄に Browse…。トポロジーは今のタブの構造があらかじめ入り、そのままなら `open x.xtc` でその構造に付ける。別のファイルなら File > Open と同じく新しいタブに開いてからトラジェクトリを付ける。複数モデルの .cif / .pdb はそれ自体がフレームを持つのでトポロジー無しで開く）/ close all / quit）/ Select / Actions / Save（image… / web page… / session… は OS のダイアログで保存先を選ぶ）/ Tools / Setting / Help、右端に窓の操作（OS装飾なしのとき） | 各項目は対応するコマンドを発行するだけ。独自の状態を持たない。Setting はドロップダウン（theme ▸ のサブメニューに dark / light / themes フォルダのファイル / ＋ new theme…。＋ は中央のタブにテーマ編集画面を開き、名前と各値を設定して Save できる。ほかに themes フォルダと setting.json のパスのコピー、Open settings で設定画面を中央のタブに開く）。空き領域のドラッグで窓を移動 |
| 左ドック | アイコンバー：view / sequence / command / terminal / analysis / plugin。既定幅 300 px | view（docs/mock/View.html）：Selection（今の選択の原子数と × = `select clear`、all / protein / ligand / nucleic / solvent / chain ▾ のピル、指定子の欄）、Representations（Atom / Cartoon / Surface / Labels の 4 行。各行は色見本＝その表現の色（クリックでその層のピッカー: 色相・彩度、不透明度バー（labels 以外。`#rrggbbaa` で 1 コマンド）、hex、パレット、Colored by のチップ chain / element / hetero / rainbow / B-factor / hydrophobic / charge / follow atoms（`color <scheme|auto> <層>` を即実行して閉じる））、表示 / 非表示の目（動作ボタン。Atom は選んだ atom style で `show`、`hide atoms`。Labels は `label residues|atoms` / `label off`）、各行に ⋯ のオプションメニュー：Atom 行は Atom style ▸ sticks / spheres / ball & stick / lines（選ぶと `hide atoms; show <style>`）と Glow ▸、Cartoon / Surface 行は Glow ▸ off / 25 / 50 / 75 / 100 %（`glow <pct> <層>`。グローは表現ごとに持てる）と Outline ▸ off / on（`outline <on|off> <層>`。Scene の Outline が off でも、その表現のその原子にだけ輪郭線を描く）、Labels 行は Label ▸ residues / atoms、Size ▸ 12–32 px（`setting render.label_size`））、Scene（Background の色見本と hex、Effects は 1 行に 1 効果 AO / Outline / Depth cue / Shadows / Glow（名前、on / off のスイッチ＝`set <効果> on|off`、Glow は `glow` / `glow off`、右端の ⋯ にその効果のパラメータ：AO は Strength ▸ 25–200 % = `set ao strength` と Radius ▸ 2–12 Å = `set ao radius`、Outline は Width ▸ 0.5–3 px = `set outline width` と Color ▸ black / gray / white / custom… = `set outline color`、Depth cue / Shadows は Strength ▸ = `set depthcue|shadows strength`、Glow は Strength ▸ = `set glow`。✓ が今の値）、Camera の perspective / orthographic）。表現の行は状態を表示しない（目は押すとそのコマンドを実行する）が、Effects のスイッチと Camera は現在の状態を示す。対象は選択があれば選択、無ければ全体。画質は設定画面の render.quality（既定 high）。sequence：上端に検索欄（1 文字コードのパターン、X は任意。一致を黄色で示し、Enter でまとめて選択）。鎖ごとのブロック。見出しは折りたたみ（配列だけ畳む）、色、名前、残基数、残基番号の −/＋（`renumber` で鎖全体を ±1、Shift で ±10）、右端に鎖全体の選択チェックボックス（全部・一部・なしの三値）、配列のコピー（1 文字コードをクリップボードへ）、3D の表示切替の目（隠しても配列は残る）。ポリマー残基は 1 文字のマス（マスの大きさは一定で、幅に応じて 1 行の残基数が変わる。二次構造で背景色分け、行頭に残基番号）、リガンドやイオンは名前付きのチップ。クリックやドラッグで3Dと双方向に選択同期（選択済みの残基をクリックすると解除）。command：ログ（コマンドとその結果、読み込みやエラーの記録）と上端のフィルタ（虫眼鏡）。入力行はステータスバーで、command を選ぶとそこにフォーカスが移る。terminal：OS既定のシェル。analysis：Measure / Hydrogen bonds / Contacts / Align / SASA の一覧。選ぶたびに中央にその解析のページ（タブ。同種が複数なら「Contacts (2)」）が開き、そこでパラメータ（対象の指定子、カットオフ、モデルの組）を決めて Run し、結果の表もそのページに出る（行クリックで `view`、Copy で TSV）。コマンドから実行した結果も同じページに入る。plugin：導入済みプラグインの一覧とそのパネル |
| 中央 | セッションごとのタブ（1crn.pdb、5f2b.cif +1 …。タブ名の左に種類のアイコン：分子＝構造、グラフ＝解析、スライダー＝設定。読み込み中は「名前 …」）と＋、その下に3Dビュー（起動直後や最後のタブを閉じた後はタブが無く、中央にロゴと「No structure open」、1 行の案内（PDB / mmCIF / SDF / MOL2 / GRO を開くか `open 1crn` のようなコマンド）、Open file… ボタン＝File > Open。＋もファイルを開く。ファイルを開くとタブが現れる。読み込み中は「Loading 名前 — parsing 62%」と進捗バー。解析・結合推定が位置を報告し、割合が無い読み出し中は掃引。GUI やコマンド入力からの `open` と対話起動時のファイルはスレッドで読み、画面は応答し続ける）、ビューの下端にモデル情報の行（モデル名、鎖数・残基数・原子数。トラジェクトリがあるときは右側に |◀ ◀ ▶ ▶ ▶| とフレームのスライダー、k / N）。右下に軸ギズモ | タブ＝独立したセッション（構造・カメラ・表示設定・選択・undo・結果・コマンド転記）。コマンドも GUI も chat も今のタブにだけ効く。クリックで切替（`tab N`）、中クリックで閉じる（`tab close N`）、＋で新しいタブを作って File > Open。File > Open in new tab は今のタブが空でなければ新しいタブに開き、File > Open in this tab と `open` コマンドは今のタブに追加する。タブの右クリックでメニュー（このタブにファイルを開く / 名前を変更 `tab rename` / 再読み込み `reload`：全ファイルを読み直し、原子数が同じならスタイル・選択・カメラ・計測を保つ）。左ドラッグ＝回転、中ドラッグ＝平行移動、ホイール＝ズーム、クリック＝選択、Ctrl+クリック＝選択に追加、ダブルクリック＝そこを中心に |
| 右ドック | chat。ヘッダーに接続先チップ（provider: model）、新規スレッドと「…」メニュー（ログイン/ログアウト、undo、クリア）、本文に会話、下端に入力欄（長い文は折り返して入力欄が最大 6 行まで伸びる。Enter で送信、Ctrl+Enter で改行）と送信ボタン。既定幅 340 px | ユーザーの発言は枠付きの吹き出し、エージェントが実行したコマンドはカード（copy / undo 付き）、応答はそのままの文。接続先チップ（provider: model）をクリックすると今の provider のモデル一覧（✓ が現在値）と任意の id の入力欄、「Provider and login…」が出る（`setting agent.model` などを実行）。Anthropic と OpenAI 互換エンドポイントでは provider の `/v1/models` を裏で取得して候補の下に足す（ローカル LLM のモデルもここに出る）。ログインは本文上部のボックスから（設定画面ではない） |
| ステータスバー | 左：コマンド入力行（`>` プロンプト）。右：メモリ、MCP 接続、GPU バックエンド | 入力行は Enter で送信、↑↓で履歴、Tab で補完。command パネルのアイコンを押すとここにフォーカスが移る |

**UIの原則**

- GUI操作は必ずコマンド文字列に変換して実行し、logタブに残す。ユーザーはGUI操作からコマンドを学べる。
- 選択状態は3D・sequence・コマンド（`sel`）で3者共通の1つだけを持つ。
- 配色はダークを既定とする。UI の書体は Noto Sans JP（同梱サブセット、Latin も同じ書体）、配列・コマンド・ログ・ターミナルは等幅（JetBrains Mono）。
- 描画は変化があったときだけ行う（静止中はGPUを使わない）。

### 設定（setting.json と setting画面）

設定の実体は `setting.json` の1ファイルだけで、メニューの setting から開くsetting画面はその内容を表示・編集する窓口とする。ファイルを直接編集しても、setting画面で変更しても、もう一方に即座に反映される。

**配置**：Linuxは `~/.config/zigmol/setting.json` 、Windowsは `%APPDATA%\zigmol\setting.json` 。
テーマ（画面の全色・構造の色分け・フォント）は同じディレクトリの `themes/<名前>.json`（docs/themes.md）。組み込みの dark / light も同じ形式のファイルで、`theme save` が今のテーマをカスタムの出発点として書き出す。

**setting.jsonの例**

```json
{
  "version": 1,
  "appearance": { "theme": "dark", "ui_scale": 1.0 },
  "render": {
    "background": "black",
    "quality": "high"
  },
  "mouse": { "zoom_invert": false },
  "agent": { "provider": "anthropic", "mcp_enabled": true },
  "startup": { "preset": 1 }
}
```

**同期のルール**

| 変更元 | 動作 |
| --- | --- |
| setting画面で変更 | `setting <キー> <値>` コマンドを発行する。メモリ上の設定を更新して即時反映し、`setting.json` へ書き出す |
| `setting.json` を外部エディタで編集 | ファイル監視で変更を検知して再読み込みし、アプリとsetting画面に即時反映する。再起動は不要 |
| コマンド・チャットから `setting ...` | setting画面での変更と同じ経路を通る |

**実装上の要件**

- 設定項目はスキーマ（キー、型、既定値、許容範囲、説明）を1か所に定義する。setting画面の部品、検証、既定値、ドキュメントはこのスキーマから生成し、項目を足すときに画面を手で書き足さない。
- ファイルが無ければ既定値で作成する。書かれていないキーは既定値で補う。
- JSONが壊れている、または値が不正な場合は、最後に有効だった設定を維持し、エラー箇所（行・キー）をlogタブとsetting画面に表示する。壊れたファイルをアプリ側から上書きしない。
- 未知のキーは警告を出すが削除せず、書き戻すときも保持する（プラグインや新旧バージョンの設定を壊さないため）。
- 書き出しは一時ファイルに書いてから置き換える（途中で落ちてもファイルが壊れない）。書き出す直前にファイルを読み直し、外部での編集を取り込んでから変更したキーだけを差し替える。
- アプリ自身の書き出しでファイル監視が反応しても、内容が同じなら再読み込みしない（同期のループを防ぐ）。
- 形式はコメントなしの標準JSON、インデント2スペース、キー順は固定。`version` で将来の形式変更に備える。
- APIキーは `setting.json` に書かない（8章のとおりOSの資格情報ストアまたは環境変数）。
- `set` コマンド（例：`set bg white`）は現在のセッションだけに効き、`setting.json` は変えない。永続化するのは `setting` コマンドだけとする。

実装時期はM2。スキーマと読み書きは `src/platform/` 、setting画面は `src/ui/` に置く。

### terminalタブ

terminalタブはOS既定のシェルを読み込んだ端末とする。zigmol独自のコマンドはcommandタブ、OSの操作はterminalタブ、と役割を分ける。

| 項目 | 仕様 |
| --- | --- |
| 起動するシェル | Linux：環境変数 `SHELL`（無ければ `/bin/sh`）。Windows：PowerShell（無ければ `COMSPEC` の `cmd.exe`）。`setting.json` の `terminal.shell` で上書き可 |
| 接続方式 | Linuxは擬似端末（PTY）、WindowsはConPTY。シェルの設定ファイル（`.bashrc` やPowerShellプロファイル）は通常どおり読み込まれる |
| 起動タイミング | terminalタブを初めて開いたとき。開かなければプロセスもメモリも使わない |
| 作業ディレクトリ | 最後に開いた構造ファイルのフォルダ。なければホーム |
| 表示 | 等幅グリッド、ANSIカラー（256色）、カーソル移動、スクロールバック、コピー＆ペースト、パネルサイズ変更への追従 |
| zigmolとの連携 | 端末内で `zigmol open model.cif` を実行すると、新しいウィンドウではなく起動中の画面で開く（MCPと同じIPCを使う） |

- LLMとプラグインはterminalに入力できない。シェルを操作できるのはユーザーのキー入力だけとする。
- 端末エミュレーションは自前実装とし、まずシェルの対話操作に必要な範囲に絞る。vimなど全画面アプリの完全対応はv1.0の対象外。
- コードは `src/terminal/` に置く。実装時期はM6。

### カラーピッカー

色を表示している四角（スウォッチ）はすべてボタンであり、クリックするとその場にカラーピッカーがポップアップする。対象は、クイックバーのBackground、sequenceパネルの鎖の色、setting画面の色項目、今後追加する色指定のすべて。

- 構成：彩度・明度の面、色相スライダー、16進（`#rrggbb`）入力、よく使う色のパレット、最近使った色。
- ドラッグ中は3Dビューに即時プレビューする。確定時にコマンドを1つだけ発行する（例：`set bg #1a2b3c` 、 `color /A #f08a7e`）。これでUndoは1回で元に戻る。
- Escまたは外側クリックで閉じる。Escは変更を取り消して開く前の色に戻す。
- setting画面の色項目で確定した場合は `setting` コマンドを発行し、`setting.json` に書き出す。
- ピッカーは1つの共通部品として `src/ui/` に実装し、スウォッチごとに作り分けない。実装時期はM2。

## 6. コマンド仕様

コマンドは「動詞＋対象指定子＋引数」の1行で、指定子を省略すると現在の選択（なければ全体）が対象になる。ChimeraXの文法に寄せるが、完全互換は目指さない。

**指定子（atom spec）**

| 書き方 | 意味 |
| --- | --- |
| `#1` | モデル1 |
| `/A` 、 `/A,B` | 鎖A、鎖AとB |
| `:10-50` 、 `:HEM` | 残基番号10–50、残基名HEM |
| `@CA` | 原子名CA |
| `#1/A:10-50@CA` | 上記の組み合わせ |
| `protein` `ligand` `solvent` `ions` `helix` `strand` `sel` | 組み込みキーワード（`sel` は現在の選択） |
| `A & B` 、 `A \| B` 、 `~A` | 積、和、否定 |
| `ligand :< 5` | リガンドから5 Å以内に原子を持つ残基（`@<` は原子単位、`/<` は鎖単位） |

**MVPのコマンド**

| コマンド | 例 | 働き |
| --- | --- | --- |
| `open` / `close` | `open 1abc` 、 `open ./model.cif` | ファイルまたはPDB ID（RCSBから取得）を開く・閉じる |
| `select` | `select /A:10-50` 、 `select add ligand` 、 `select clear` | 選択の置換・追加・解除 |
| `show` / `hide` | `show ligand sticks` 、 `hide solvent` | 表示形式（cartoon / sticks / spheres / ballstick / lines / surface）の表示切替 |
| `color` | `color /A red` 、 `color sel #ffaa00` 、 `color bychain` 、 `color bfactor` 、 `color protein gray cartoon` | 単色または配色スキーム（bychain / byhetero / bfactor / hydrophobic / electrostatic / rainbow）。末尾に `atom` / `cartoon` / `surface` / `labels` を付けるとその表現の色だけを変える（原子は表現ごとに色を持つ。省略時は atom と、独自の色を持つ cartoon / surface。`auto` でその層を原子の色に戻す。labels は指定するまで背景に応じた自動色）。`#rrggbbaa` は透明度も設定する（カラーピッカーの不透明度バーが出す形）。`transparency [spec] <0-100> [surface|cartoon|atom]` は層の α だけを変える（既定 surface）。α < 1 の原子・cartoon・surface は G バッファに描かず、合成後にブレンドする（AO・輪郭・影なし） |
| `label` | `label sel residues` 、 `label off` | 残基・原子ラベル |
| `renumber` | `renumber /A +10` 、 `renumber /B start 1` | 鎖単位で残基番号をずらす・起点を指定する（undo 可） |
| `view` / `turn` / `zoom` / `move` / `camera` | `view ligand` 、 `turn y 90` 、 `move x 5` 、 `camera path turn y 180 zoom 1.4 over 4` | カメラ操作。窓では現在の構図からなめらかに遷移する。`camera path` は回転・ズーム・移動・view を組み合わせた時間付きの区間を積み、`movie … path` で録画、`camera path play` で再生 |
| `preset` | `preset 2` 、 `preset save 5` | 表示プリセットの適用・保存 |
| `set` | `set bg white` 、 `set outline on` | 背景や描画設定 |
| `measure` | `measure distance @CA@CB` 、 `measure sasa ligand` | 距離・角度、SASA（zsasa ライブラリ: ProtOr 半径の Shrake–Rupley、探針 1.4 Å）（M6） |
| `open x.xtc` / `frame` / `play` / `movie` | `open run.xtc` 、 `frame 120` 、 `play fps 30 loop on interpolate on` 、 `movie out.mp4 fps 24` | トラジェクトリ（DCD・XTC・NetCDF）を最後のモデルに付け、フレーム移動・再生（補間あり）・連番 PNG か ffmpeg 経由の MP4 書き出し（M7） |
| `save` | `save image.png width 3000 transparent` 、 `save view.html` 、 `save session.zms` | 画像・対話的な Web ページ・セッション保存。`.html` は今の表示（球・棒・線・cartoon・surface・計測と欠損の破線・ラベル・カメラ・背景・照明）を 1 ファイルの WebGL2 ページに書き出す（回転・移動・ズームができる。効果とプラグインの描画は含まない） |
| `undo` / `redo` | `undo` | 直前のコマンドを取り消す |
| `run` | `run setup.zmol` | コマンドを並べたスクリプトを実行 |

**実装上の要件**

- コマンドはレジストリに登録する（名前、引数スキーマ、説明、実行関数、undo関数）。このレジストリから補完、`help`、LLM用ツール説明、ドキュメントを自動生成する。
- パーサのエラーは位置と候補を返す（例：`unknown keyword 'ligad' — did you mean 'ligand'?`）。LLMが自己修正できるようにするためでもある。
- すべてのコマンドは結果を構造化データ（対象原子数など）で返す。

## 7. レンダリング仕様

球と棒はポリゴンではなく「インポスター」（板ポリゴン上でシェーダが球・円柱を計算する方式）で描く。頂点数が原子あたり4で済み、拡大しても輪郭が滑らかなため、速度と美しさの両方に効く。

| 要素 | 方式 | 時期 |
| --- | --- | --- |
| spheres / sticks / ballstick | インポスター（インスタンス描画、深度をシェーダで補正） | M1 |
| lines | GPUライン（太さ指定可） | M1 |
| ピッキング | 原子IDを別バッファに描き、カーソル位置の1ピクセルを読む | M1 |
| cartoon | Cαトレースのスプラインからメッシュ生成。ヘリックスはリボン、ストランドは矢印、ループはチューブ | M3 |
| 二次構造 | ファイルの記述（HELIX/SHEET、struct_conf/struct_sheet_range）を優先し、なければ DSSP（Kabsch & Sander 1983）を自前計算。H/G/I/E/B/T/S を残基ごとに持ち、cartoon は H/G/I をヘリックス、E をストランドとして描く | M3 |
| アンビエントオクルージョン | 画面空間AO（深度から計算）。奥行き感の主役 | M3 |
| 輪郭線 | 深度と法線の不連続から検出。太さと色を設定可 | M3 |
| アンチエイリアス・深度キュー | MSAAまたはFXAA、遠方を背景色へフェード | M3 |
| ラベル | 表示サイズで描いたグリフアトラス（UI フォント Noto Sans JP）。画素に揃えて置くので UI の文字と同じ鮮明さ。背景色のハロー付き | M3 |
| 画像出力 | オフスクリーンで任意解像度、背景透過、タイル分割で大判対応 | M3 |
| surface | 分子表面メッシュ（まずガウス表面、次にSES）。生成はワーカースレッド | M6 |

**配色スキーム**

- chain：鎖ごとにパレットから割り当て。
- heteroatom：炭素は現在の色を維持し、N/O/Sなどを元素色に。
- b-factor：青→白→赤の連続スケール（AlphaFoldモデルではpLDDT配色に切替）。
- hydrophobic：残基の痎水性スケール（Kyte-Doolittle）。
- electrostatic：v1では残基電荷に基づく簡易クーロン近似。厳密な静電ポテンシャル（APBS等）はプラグインで対応する案（13章で確認）。

**Preset**：表示形式・配色・ライティングをまとめたコマンド列として保存する。初期値の案は、1＝カートゥーン＋鎖別色、2＝リガンド結合部位（リガンドと周辺残基をスティック）、3＝表面＋静電配色、4＝論文図向け（白背景・輪郭線・フラットシェーディング）。

## 8. チャット・LLM連携

LLMは画面を直接操作せず、「ツール」を通じてコマンドを発行する。ツール定義は1か所に置き、アプリ内チャットとMCPサーバーの両方から同じものを公開する。

**接続経路**

| 経路 | 使う契約 | 仕組み |
| --- | --- | --- |
| A. アプリ内チャット（APIキー直結） | Anthropic APIなどの従量課金キー | chatタブからMessages APIを直接呼ぶ。応答はストリーミング表示。OpenAI互換エンドポイント（ローカルLLM含む）も設定可 |
| B. MCPサーバー | Claude CodeやClaudeデスクトップアプリのサブスクリプション | `zigmol mcp` がstdioのMCPサーバーとして起動し、ローカルIPC（LinuxはUnixソケット、Windowsは名前付きパイプ）で起動中のGUIに中継する |

注意：ClaudeのサブスクリプションはAPIキーとは別契約のため、経路Aでは使えない。サブスクリプションだけでアプリ内のchatタブも使いたい場合は、chatタブが裏でClaude Codeを非対話モードで起動し、経路Bで自分自身に接続させる方式が取れる（13章で要否を確認）。

**ツール（両経路共通）**

| ツール | 引数 | 返り値 |
| --- | --- | --- |
| `run_commands` | コマンド文字列の配列 | 各コマンドの成否、対象原子数、エラー文 |
| `get_scene` | なし | 開いているモデル、鎖、残基数、リガンド一覧、現在の表示状態の要約 |
| `query` | 指定子 | 該当する残基・原子の一覧（上限付き） |
| `get_selection` | なし | 現在の選択内容 |
| `capture_view` | 解像度 | 現在のビューのPNG。LLMが結果を目で確認するため |
| `get_command_help` | コマンド名（省略可） | レジストリから生成した文法説明 |

**ルール**

- LLMが実行したコマンドは必ずchatタブに表示し、1ターン分をまとめてUndoできる。
- ファイルの上書き保存など元に戻せない操作は、実行前にユーザーの確認を取る。
- APIキーはOSの資格情報ストア（または環境変数）から読み、設定ファイルやログに書かない。
- MCPのIPCはローカルユーザーのみ接続可能な権限で作る。ネットワークには公開しない。
- ネットワーク処理は専用スレッドで行い、応答待ちでも描画を止めない。

## 9. WASMプラグイン仕様

プラグインは `.wasm` ファイル＋ `plugin.toml` の2ファイルで、本体が用意したホスト関数だけを呼べる。プラグインがクラッシュや無限ループを起こしても本体は落ちない。

**配置**：Linuxは `~/.config/zigmol/plugins/<name>/` 、Windowsは `%APPDATA%\zigmol\plugins\<name>\` 。

**plugin.tomlの例**

```toml
name = "contact-map"
version = "0.1.0"
entry = "contact_map.wasm"
api = 1
permissions = ["read_atoms", "write_colors", "add_geometry", "panel"]
memory_limit_mb = 64
```

**ホストAPI（v1案）**

| 分類 | 関数 | 内容 |
| --- | --- | --- |
| 登録 | `register_command` | プラグイン独自のコマンドを追加。チャットやMCPからも自動的に使える |
| 読み取り | `atom_count` 、 `read_coords` 、 `read_atom_info` 、 `read_selection` | 原子データをプラグイン側メモリへコピー |
| 書き込み | `write_colors` 、 `write_selection` 、 `run_command` | 色・選択の変更、既存コマンドの実行 |
| 描画 | `add_geometry` | 線・球・メッシュなどの追加オブジェクト |
| UI | `panel_*` | pluginタブに出す簡易ウィジェット（ラベル、ボタン、スライダー、表） |
| その他 | `log` | logタブへの出力 |

**制約**

- ファイル・ネットワークへのアクセスは既定で不可。必要なら `permissions` に宣言し、初回読み込み時にユーザーが許可する。
- メモリ上限と実行時間上限を設け、超過した呼び出しは中断する。
- プラグインの呼び出しは描画スレッドを止めない（ワーカーで実行し、結果をコマンドとして適用）。
- SDKはまずZig用とCヘッダを提供する。`api` 番号で互換性を管理する。

## 10. 性能目標

以下は提案値で、M1完了時に実測して見直す。測定は `zig build bench` で自動化し、CIで前回比の劣化を検出する。

| 指標 | 目標（提案） | 測り方 |
| --- | --- | --- |
| 起動時間 | ウィンドウ表示まで0.5秒未満 | プロセス開始から最初のフレームまで |
| 読み込み | 10万原子のmmCIFを0.5秒未満で表示 | `open` から最初の描画まで |
| 描画速度 | 10万原子を内蔵GPUで60 fps、100万原子を単体GPUで60 fps | spheres表示で回転中のフレーム時間 |
| メモリ | アイドル時100 MB未満、10万原子で200 MB未満 | 常駐メモリ（RSS） |
| バイナリ | 25 MB未満（wgpu-native込み） | リリースビルドの配布物 |
| アイドル負荷 | 静止中のGPU・CPU使用率ほぼゼロ | 操作なし10秒間 |

**ベンチマーク用の構造**：小＝1CRN（クランビン）、中＝4HHB（ヘモグロビン）、大＝1AON（GroEL-GroES複合体）、特大＝3J3Q（HIV-1カプシド、mmCIFのみ）。

**設計上の約束**

- 原子データは「構造体の配列」ではなく「配列の構造体」（SoA）で持ち、座標配列はそのままGPUへ転送できる形にする。
- フレームごとのヒープ確保をしない。構造ごとにアリーナを持ち、閉じるときに一括解放する。
- 選択はビットセットで持つ（10万原子で約12.5 KB）。
- ファイル読み込み、カートゥーンや表面のメッシュ生成はワーカースレッドで行う。
- トラジェクトリはファイルを開いたまま索引（フレームのオフセット）だけを持ち、表示するフレームを位置指定読みで取り出して小さなキャッシュ（最大 64 フレーム・256 MB）に展開する。メモリはファイルの長さによらず数フレーム分で済む（mmap ではなく位置指定読みなので Windows でも同じ）。

## 11. 開発プラン

M0からM3までで「コマンドで操作できる美しいビューア」が完成し、M4以降でチャット・プラグイン・解析・トラジェクトリを足す。各マイルストーンは完了条件を満たしてから次へ進む。

| # | 内容 | 完了条件 |
| --- | --- | --- |
| M0 基盤 | `build.zig`、ウィンドウ、wgpu初期化、ImGui表示、WindowsとLinuxのCI。GPU層のスパイク（wgpu-nativeとsokol\_gfxの起動時間・メモリ・バイナリサイズ比較） | 両OSで空のビューとパネル枠が表示され、CIが通る。GPU層を確定 |
| M1 ビューア核 | PDB・mmCIF読み込み、結合推定、spheres/sticks/lines、カメラ操作、ピッキング、ベンチマーク | 4つのベンチ構造が開け、10章の読み込み・描画目標を実測できる |
| M2 コマンドと選択 | 指定子パーサ、レジストリ、select/show/hide/color/label/view、Undo、command・logタブ、sequenceパネルと選択同期、クイックバー、setting.jsonとsetting画面の双方向同期、カラーピッカー | 6章のMVPコマンドが動き、GUI操作がすべてログにコマンドとして残る |
| M3 美しい描画 | cartoon、二次構造、AO、輪郭線、アンチエイリアス、配色スキーム、Preset、ラベル、画像出力 | 添付モックと同等の絵が出せ、ゴールデン画像テストが通る |
| M4 チャットとMCP | ツール定義、APIキー直結チャット、`zigmol mcp`、IPC | chatタブとClaude Codeの両方から「リガンド周辺をスティック表示して」が通る |
| M5 プラグイン | WAMR組み込み、ホストAPI v1、権限、pluginタブ、Zig用SDK、サンプル2本 | サンプルプラグインが色変更と独自コマンド追加を行え、異常終了しても本体が落ちない |
| M6 解析と保存 | surface、距離・水素結合・接触、重ね合わせ、セッション保存、SDF/MOL2、terminalタブ（OS既定シェル） | analysisタブの各機能が動き、セッションを保存・復元できる |
| M7 トラジェクトリ | XTC/DCD/TRR、再生コントロール、フレーム補間、動画出力 | 10万原子のトラジェクトリを60 fpsで再生できる |

M7 までで 10 章の性能目標はほぼ達成した（docs/bench.md）。M8 以降は docs/ROADMAP.md の棚卸し（① AI 用ビューア、② 高速・低メモリ、
③ 美しい描画）を順に埋める。表の番号（A1 / P1 / R1 …）は ROADMAP の項目で、各項目の進捗は ROADMAP の表に書く
（2026-12-02 時点で M8〜M11 の項目はすべて着手済み。残りは A7 の Windows 実機確認とショートカット一覧、R8 のラベル自動回避、
A3 の表示切替フェード）。

| # | 内容 | 完了条件 |
| --- | --- | --- |
| M8 ヘッドレスと描画の土台 | 線形色空間（R2）、shadows の実装か削除（R1）、`zigmol mcp --headless`（A1）と描画専用経路の軽量化（P1、P2）、`--script` / 標準入力 / 終了コード / `--json`（A4）、ツール追加 render_to_file・get_measurements・get_view / set_view・list_tabs / describe_model（A2）、Windows の文字サイズ（A7） | ウィンドウのない環境で Claude Code が `zigmol mcp --headless` だけで構造を開き、計測し、PNG をファイルに書ける。同じコマンド列と view 値から同じ画像が出る（ゴールデン）。--render の起動が GUI 起動より速く RSS が小さい |
| M9 動画と既定の絵 | turntable / rock / キーフレーム補間 / フェード、ffmpeg なしの GIF・APNG（A3）、出版向け preset とヘッドレスの既定（R3）、マルチスケール AO と法線輪郭（R4）、AGENTS.md のレシピ集（A5）、AlphaFold DB / PDBe / PubChem の取得とキャッシュ（A6） | LLM が「この結合部位を回転する動画にして」を 1 ターンで mp4 または GIF にできる。無指定のヘッドレス描画が preset 4 相当の絵になる |
| M10 メモリと計測 | 原子あたりのバイト数削減とテンプレート結合（P3）、巨大構造の cartoon をワーカー化・LOD（P4）、Windows の mmap（P5）、ベンチの回帰検知（P6） | 3J3Q のピーク RSS が 350 MB 未満、cartoon 込みの表示まで 1.5 s 未満、Windows の 3J3Q 読み込みが Linux の 1.5 倍以内。bench の閾値超えがスクリプトで検出される |
| M11 描画の仕上げ | surface の半透明（R5）、核酸のラダーと骨格リボン（R6）、surface の性質着色とスムージング（R7）、凡例・スケールバー・ラベルの縁取りと自動回避・色覚配慮パレット（R8） | 核酸を含む複合体（例 1KX5）と半透明 surface 付きの結合部位がゴールデン画像にあり、ChimeraX の既定表示と並べて遜色ない |

**リスクと対策**

- Zigの破壊的変更：バージョンを固定し、更新はマイルストーンの境目でだけ行う。
- wgpu-nativeのメモリ・サイズ：M0のスパイクで実測し、目標に届かなければsokol\_gfxへ切り替える。描画コードは薄い抽象層の向こうに置く。
- LLMが誤ったコマンドを出す：エラー文に候補を含めて自己修正させ、ターン単位のUndoを用意する。
- 描画の回帰：ヘッドレス描画によるゴールデン画像テストをM3で導入する。

## 12. Claude Code向け指示

以下をリポジトリ直下の `CLAUDE.md` として置き、この指示書を `docs/SPEC.md` として保存する。Claude Codeには1回の依頼で1マイルストーン（またはその一部）だけを渡す。

```markdown
# zigmol

Zig製の軽量・高速な分子立体構造ビューア。仕様は docs/SPEC.md、UIは docs/mock/ を正とする。

## コマンド
- ビルド: zig build
- 実行: zig build run -- tests/fixtures/1crn.pdb
- テスト: zig build test
- ベンチ: zig build bench
- Zigのバージョンは build.zig.zon の minimum_zig_version に固定。勝手に上げない。

## 設計ルール
- 状態変更は必ずコマンド層(src/cmd)を通す。UI・チャット・プラグインからシーン状態を直接書き換えない。
- 新しいコマンドはレジストリに登録し、引数スキーマ・説明・undoを必ず付ける。
- 原子データはSoA。原子ごとの構造体やポインタの木を作らない。
- アロケータは引数で渡す。フレームごとのヒープ確保は禁止。構造ごとにアリーナを使う。
- シーン状態を書くのはメインスレッドのみ。他スレッドはキューでコマンドを渡す。
- GPU呼び出しは src/render の中だけ。他モジュールからwgpuを直接呼ばない。
- 依存ライブラリを追加する前に必ず確認を取る。

## テスト
- パーサ(PDB/mmCIF/指定子/コマンド)は tests/fixtures を使った単体テストを必ず書く。
- 描画の変更はゴールデン画像テストで確認する。
- 性能に関わる変更は zig build bench の前後の数値を報告する。

## 進め方
- docs/SPEC.md のマイルストーンを1つずつ。完了条件を満たすまで次に進まない。
- 仕様にない判断が必要なときは、実装せずに質問する。
- コマンドを追加・変更したら docs/commands.md を更新する。
- 設定項目を追加するときは設定スキーマに足す。setting画面を手で書き足さない。
- コミットは小さく、ビルドとテストが通る単位で。
```

**最初の依頼文の例**

```text
docs/SPEC.md を読んで、M0（基盤）を実装してください。
まず実装計画を箇条書きで示し、承認後に着手してください。
完了条件: WindowsとLinuxで空の3Dビューと右パネルの枠が表示され、zig build test が通ること。
GPU層は wgpu-native と sokol_gfx の両方で最小サンプルを作り、起動時間・メモリ・バイナリサイズを表で報告してください。
```

## 13. 未決事項

以下は仮置きで進めている点で、回答に応じて該当章を更新する。

- [x] **terminalタブの役割**：決定済み。OS既定のシェルを読み込む（5章「terminalタブ」）。
- [ ] **サブスクリプションでのアプリ内チャット**：chatタブからClaude Codeを裏で呼ぶ方式（8章）を入れるか。仮置きではM4の追加項目。
- [ ] **electrostatic配色の精度**：簡易クーロン近似でよいか、APBS相当が必要か。
- [ ] **Preset 1–4の中身**：7章の案でよいか。
- [ ] **対象ハードウェアの下限**：内蔵GPUのノートPCや、Vulkan非対応の古いPCまで含めるか。
- [ ] **優先するデータ**：AlphaFoldモデル（pLDDT）、クライオ電顕の密度マップ、低分子（SDF/MOL2）の優先度。
- [ ] **扱うトラジェクトリ形式**：GROMACS（XTC/TRR）、AMBER（NetCDF）、NAMD/CHARMM（DCD）のどれを最初に対応するか。
- [ ] **公開方針とライセンス**：OSSとして公開するか。依存ライブラリのライセンス確認に影響する。
- [ ] **UIの言語**：メニューは英語のみでよいか、日本語切替が必要か。
- [ ] **工期の目安**：開発に使える時間（週あたり）と、最初に使いたい時期。マイルストーンに日付を入れるために必要。

## Sources

- [Zig Download](https://ziglang.org/download/) — 最新安定版の確認
- [wgpu-zig](https://codeberg.org/shahwali/wgpu-zig) — wgpu-nativeのZigバインディング例（検索結果で確認）
- 添付 `zigmol.pptx` — UIモックの元図
