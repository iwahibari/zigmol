# zigmol

Zig製の軽量・高速な分子立体構造ビューア。仕様は docs/SPEC.md、UIは docs/mock/ を正とする。

## コマンド
- ビルド: zig build
- 実行: zig build run -- tests/fixtures/1crn.pdb
- テスト: zig build test
- ベンチ: zig build bench -Doptimize=ReleaseFast（1crn/4hhb/1aon/3j3q を RCSB から取得して計測。結果は docs/bench.md に記録）。
  回帰検知: python3 tools/bench_check.py（docs/bench_baseline.json と比較、閾値超えで終了コード 1。性能を意図して変えたら --update）
- 単体テスト用フィクスチャは tests/fixtures/fixtures.zig 経由で @import("fixtures")（@embedFile はモジュール外を参照できない）
- 画面確認: zigmol <file> --frames 10 --screenshot out.ppm（GPU 読み戻し）。ピッキング確認: --pick x,y、ID バッファのダンプは環境変数 ZIGMOL_DEBUG_PICK=out.pgm。
  ドラッグ確認: --drag x0,y0,x1,y1（論理 px、フレーム 3〜23 で左ドラッグを合成し、終了後にドック幅をログに出す）
- コマンド確認: zigmol <file> --cmd "select :1-10; color sel red" --frames 6 --ui command --screenshot out.ppm
  （--ui は view|view-menu|view-fx|view-color|sequence|command|terminal|analysis|plugin|chat|chat-model|docks-closed|tabs|tab-menu|tab-rename|settings|theme|picker|open|open-native|open-traj）。
  テスト中は ZIGMOL_NO_SETTINGS=1 か XDG_CONFIG_HOME を一時ディレクトリにして、実際の setting.json を汚さない。
- docs/commands.md の再生成: zig build docs（レジストリ src/cmd/commands.zig から生成。手で編集しない）
- ゴールデン画像テスト: zig build golden（tests/golden/cases.txt をヘッドレスで描画し参照 PNG と比較。描画結果は zig-out/golden/）。
  描画を意図して変えたら zig build golden-update で参照を更新し、差分を報告する。各ケースは `close` と scene.view のリセット
  （対話時の既定: 黒背景・効果オフ）から始まり、前のケースの `set` は引き継がない。
- ヘッドレス描画: zigmol <file> --cmd "…" --render out.png --size WxH（ウィンドウ不要。CI の lavapipe でも動く）。
  ヘッドレスではコマンドの結果も log に出る（surface の生成完了を待ってから描画する）。
- 解析（M6）: measure / hbonds / contacts / align は src/core/analysis.zig の純関数を src/cmd/commands.zig から呼ぶ
  （SASA だけは src/core/sasa.zig 経由で zsasa）。
  結果表は解析ページ engine.s.pages（AnalysisPage の一覧。analysis パネルのクリックは毎回 openPage で新しいタブを開き、
  同種が複数あればタブ名に (2) を付ける。Run は run_page を立てて実行し、その表はそのページへ。コマンドから実行した表は
  同種の最新ページ、無ければ新しいページへ。layout.drawAnalysisPage がパラメータ・Run・表を描く）。中央のタブは
  w.tab の kind_icon で種類を示す（molecule＝構造、chart_doc＝解析、sliders＝設定）、描画される計測は scene.measures（app.syncMeasures が破線とラベルに変換）。
- トラジェクトリ（M7）: src/io/trajectory.zig（dcd.zig / xtc.zig / netcdf.zig、Reader からフレームごとに読む、Å）。
  `open x.xtc|.dcd|.nc` は最後のモデルに付く（原子数一致、structure.traj = trajectory.Lazy: ファイルを開いたまま索引を持ち、
  frameCoords(k) が位置指定読み＋LRU キャッシュで返す。coords() はその現在フレーム。frames.len ではなく frameCount() を使う）。
  cartoon は再生中はワーカー（render/cartoon_jobs.zig、cartoon.Source のスナップショット。座標は表示中の補間済み lerp_buf を渡す：
  フレームの座標を渡すと原子は滑らかなのに cartoon だけフレーム単位で跳ぶ。1 構造につき app.cartoon_parallel 本＝コア数 − 2（最大 6、
  ZIGMOL_CARTOON_JOBS=N で上書き）を同時に走らせ、Completed.seq の順に適用して古い結果は捨てる（cartoon_applied）。再生中の精度は
  残基数で 8/16 → 6/12 → 4/10 → 3/8（samples/ring）。再生を止めると「playback: N frames drawn, cartoon rebuilt M times …」を log に出す
  （ZIGMOL_DEBUG_WINDOW=1 なら 120 フレームごとにも）。Debug ビルドは 1 回の構築が ReleaseFast の 4〜5 倍かかるので、再生の確認は
  `zig build run -Doptimize=ReleaseFast` で）で作り 1〜2 フレーム遅れで差し替え、
  停止時は同期で元の精度に戻す。静止時も 5,000 残基以上（MolRenderer.defer_cartoon_from）は uploadModel が cartoon を飛ばして
  Model.cartoon_deferred を立て、app.syncRenderer がジョブを出し collectCartoons が差し替える（非アクティブなタブに届いたら
  dirty.geometry で作り直し）。画像出力は waitCartoons で待つ。--bench は同期のまま。フレームが変わると scene.refreshMeasures が計測値を計算し直す。`frame`・`play`・
  `movie` は undo 対象外。再生は engine.tickPlayback（app.frame が毎フレーム呼ぶ）、補間は app.lerp_buf（確保は 1 回）、
  座標が変わると renderer.updateCoords（位置と cartoon メッシュ）。surface は再生中は作り直さない。movie は SaveRequest.frame
  付きの連番 PNG、.mp4 なら ffmpeg を起動（engine.pending_movies → app.encodeMovie）。UI は layout.drawTransport（情報行の右）。
  カメラの動画（`movie out.gif turntable [deg] | rock [deg] | path [frames N]`）は SaveRequest.camera に 1 フレームずつ
  カメラを積み、app.flushSaves が描画後に元のカメラへ戻す。`save` / `movie` を積んだ文の直後に engine.flush_hook（app.flushSaves）が
  呼ばれるので、1 行の後の文は前の出力に混ざらない（`movie a.gif turntable; color red; movie b.gif rock` で別の絵になる。
  テストはフックを付けず pending_saves を見る）。カメラパス（src/cmd/camera_path.zig、engine.s.path）は `camera path <moves…>
  [over 秒] [linear]` で 1 区間ずつ積む: 区間は前の区間の終わりから始まり、絶対的な目標（view / here / target …）へ
  lerp・対数 lerp・slerp で寄せた上に相対移動（turn / zoom / move）を進捗に比例して重ねる（turn y 360 が一周になる）。
  `movie … path` は duration × fps 枚（frames N で上書き）、`camera path play` は窓で再生、`camera keyframe add` は
  `camera path here` の別名（最初は over 0 のジャンプ）。.gif / .apng は外部ツールなしで
  src/io/gif.zig（フレームごとの median cut 256 色＋LZW）/ src/io/apng.zig（IDAT＋fdAT）が組み立てる（SaveRequest.movie が
  pending_movies の添字。1 行に最大 8 本）。トラジェクトリの from/to と組み合わせると再生しながらカメラが動く。
  フィクスチャは tests/fixtures/ala2.*（mdtraj の 22 原子 × 501 フレーム）。ベンチは `--bench --bench-frames 100`。
- Web 書き出し: save view.html（src/io/html_export.zig + src/io/view_template.html）。球・棒・線のインスタンス列挙は
  src/render/geometry.zig（mol_renderer と共用、wgpu 非依存）、計測・欠損の破線は overlay.addMeasures / addGaps（app と共用）、
  cartoon は cartoon.Options.fromView、surface は同期的に surface.build。色は scene.displayColors（選択のティント込み）。
  ページの JS は WebGL2 で同じインポスター（球・円柱）と照明式を持つ。効果・プラグイン描画は含まない。確認は CI の m6.log。
- 読み込みの高速化: 1 MB 以上のファイルは mmap（loader.readText / FileText。Windows は CreateFileMappingW の読み取り専用ビュー、
  復号済みページの破棄は POSIX のみ）。原子の bfactor / occupancy は f16、ファイルの serial は保持しない。mmCIF の atom_site は
  4 MB 以上・1 行 1 原子・単一モデルなら全コアで復号（mmcif.parseAtomsParallel: 行境界で分割、pass A で行数、pass B で
  原子配列へ直接書き、Builder.groupAtom で鎖・残基をまとめる。前提が崩れたら従来の逐次パス）。結合推定は 5 万原子以上で
  原子範囲を並列に探索し（bonds.Part）、候補を逐次の順でマージするので結果は逐次と同じ。性能の数値は docs/bench.md。
- PDB の鎖 ID が空なら（CHARMM-GUI / NAMD の MD 入力）73–76 列のセグメント ID（PROA / MEMB / TIP3 …）を鎖にする（pdb.zig）。
  水の残基名は structure.isWater（HOH / WAT のほか TIP3 / SOL / SPC / T3P / OPC …）で、solvent / ligand / ions の判定が使う。
  力場のプロトン化名（HSD / HSE / HSP / HID / HIE / HIP / CYX / ASH / GLH / LYN）は amino_acids にあり、1 文字コードは元の残基。
  GROMACS の .gro は src/io/gro.zig（固定列、nm → Å、座標の幅は最初の原子行の小数点から。鎖は無いので残基番号が下がる所で A, B, … AA … と切る。
  速度と 2 フレーム目以降は読まない）。結合は PDB と同じく推定。
- `open` の取得元（src/io/fetch.zig parseRemote / remoteEntry）: 4 文字 ID は RCSB、`pdbe:ID` は PDBe の updated cif、
  `af:ACC` / `AF-ACC-F1` は AlphaFold DB（/api/prediction で cifUrl を引く。ファイル名は af-acc-f1.cif で schemes.isAlphaFoldModel が
  pLDDT 配色に使う）、`pubchem:name|cid` は PubChem の 3-D SDF。キャッシュは cache_dir（~/.cache/zigmol/pdb）。
- 対話的な `open <file>`（GUI・ステータスバーからの単独の文）は engine.pending_opens に積まれ、app.startLoads が
  スレッドで loader.open を走らせ、collectLoads が完了時にモデルを足す（タブに「名前 …」、ビューに
  layout.drawLoading の進捗バー。loader.Progress をパーサ（pdb/mmcif の 2 パス）・bonds.inferWith・ss が更新し、
  段階の重み read 5 / parse 65 / bonds 25 / ss 5 % で 1 本の割合にする。読み出し中など割合が無い間は掃引）。
  起動時のファイルも対話起動（--frames / --cmd / --screenshot なし）なら同じ経路で裏読みする。20 万原子以上
  （loader.defer_bonds_from）は結合推定を待たずに表示し（LoadJob.ready）、ワーカーが座標と元素のスナップショット
  （loader.DeferredBonds）から bonds.inferFrom で求めた結合を collectLoads が後から差し込む（LoadJob.shown、
  dirty.geometry）。閉じられていたらポインタが一致せず捨てる。`open a; show b` の
  ように複数文のとき、スクリプト、LLM/MCP、ヘッドレス、テスト用の起動は従来どおり同期。閉じたタブの読み込み中ジョブは app.orphan_loads で完了を待って捨てる。
- セッション: save x.zms / open x.zms（src/io/session.zig、JSON + RLE）。terminal タブ: src/terminal/（pty / vt / terminal）。
  端末内から `zigmol open <file>` で起動中のウィンドウに開かせる（IPC）。
- チャット経路の確認: python3 tests/agent/fake_llm.py 8765 を起動し、zigmol 4hhb --cmd "setting agent.provider openai; setting agent.endpoint http://127.0.0.1:8765/v1" --ask "リガンド周辺をスティック表示して" --frames 2000（ターン終了後に transcript を出力して終了）。
  MCP 経路: GUI を起動したまま printf '<JSON-RPC 行>' | zigmol mcp（ZIGMOL_SOCKET でソケットを指定できる）。
  ウィンドウ不要の経路: zigmol mcp --headless（窓が無ければ `zigmol mcp` も自動でこちら。app.serveMcp がツールを同じスレッドで
  同期実行し、画像はオフスクリーン描画）。バッチ: --headless --cmd/--script <file|-> [--json] [--strict]（1 文ごとに JSON 1 行を
  stdout、失敗があれば終了コード 1、--strict は最初の失敗で止まる。app.runStartupLine / runScriptFile）。CI の mcp-headless.log /
  script.log を参照。スクリプトのコメントは engine.stripComment（行頭か空白の後の `#` で、後ろが空白か行末のときだけ。`#2` や
  `#7b74f0` は残る）。
  エージェント向けガイド AGENTS.md はビルド時に埋め込まれ（build.zig の agents_doc モジュール、src/agent/guide.zig）、chat の
  システムプロンプト（chat.buildSystemPrompt: ガイドの "## Tools" 以降＋レジストリの help）と MCP の initialize の
  `instructions` が同じ文面を使う。手で書いたプロンプトを増やさない。AGENTS.md のレシピ（言語タグ無しのコードブロック）は
  python3 tools/check_recipes.py が --headless --script --json で全部流して失敗を報告する（ドキュメントを変えたら回す）。
  MCP は tools のほかに prompts（mcp.prompts: レシピのテンプレート、`{name}` を引数で埋める）と resources（mcp.resources:
  zigmol://scene|log|script|view はツール経由、zigmol://guide は AGENTS.md）を出し、tools/call に `_meta.progressToken` が
  あれば app.flushSaves が動画の 1 フレームごとに notifications/progress を書く（mcp.progress）。
  ツールの annotations（Tool.read_only / destructive）は tools/list に readOnlyHint / destructiveHint として出る。
- 単体テストの絞り込み: zig build test -Dtest-filter="テスト名の一部"
- GPU層スパイク（M0）: zig build spike → zig-out/bin/spike-wgpu, spike-sokol
- プラグイン（M5）: zig build plugins でサンプル（plugins/hello, plugins/contact-map）を zig-out/plugins/ にビルド。
  zigmol <file> --plugin-dir zig-out/plugins --cmd "contactmap 8; hello crash" で権限承認なしに試せる。仕様は docs/plugins.md。
  WAMR 自身のログは ZIGMOL_PLUGIN_LOG=warning|verbose。
- Windows向けクロスビルド確認: zig build check -Dtarget=x86_64-windows-gnu（Windows の exe は GUI サブシステム＋アイコン
  リソース assets/icons/zigmol.rc。main が AttachConsole で親のコンソールに付く）
- 配布物: sh packaging/release.sh が dist/ に .deb（packaging/deb、dpkg-deb）と Windows の setup.exe（packaging/windows/zigmol.nsi、
  NSIS。手元は conda 環境 zigmol-pack の makensis、MAKENSIS=path で指定）を作る。Windows はユーザー単位のインストール
  （RequestExecutionLevel user、%LOCALAPPDATA%\Programs\zigmol、関連付け・Apps & features は HKCU）で管理者権限不要。バージョンは build.zig.zon と build.zig の 2 か所。
  タグ v* の push で .github/workflows/release.yml が同じものを Release に添付する。
- Zigのバージョンは build.zig.zon の minimum_zig_version に固定。勝手に上げない。
  （開発機では ~/.local/opt/zig-x86_64-linux-0.17.1 を ~/.local/bin/zig にリンクしている）

## 依存ライブラリ（build.zig.zon でハッシュ固定）
- glfw 3.4、imgui 1.93.0-docking + cimgui（C API）、wgpu-native v29.0.1.1（プリビルト、OS別に lazy 取得）、sokol（スパイク専用、lazy）、
  zsasa 0.14.0（MIT、Zig パッケージ。`measure sasa` の計算: src/core/sasa.zig が ProtOr 半径＋Shrake–Rupley を呼ぶ。
  ビルド時に ztraj も取得されるがリンクはされない。analysis パネルと SASA ページのリンクアイコンがリポジトリを開く）、
  WAMR 2.4.1（ソースから静的ライブラリ化。クラシックインタプリタ、命令数メータリング、ソフトウェア境界検査。build.zig の buildWamr）
- Linux の X11/Wayland/GL ヘッダは vendor/linux-sdk/include に同梱（-dev パッケージ不要）。
  Wayland プロトコル生成物は vendor/glfw-wayland に同梱。
- C API は src/platform/c.h を translate-c した `@import("c")` モジュール経由で使う。@cImport は使わない（Zig 0.17 では廃止）。
- ImGuiIO と ImGuiInputTextCallbackData は ImGuiContext* を含むため Zig から直接触れない。src/ui/imgui_io.c の zm_* 関数経由で読む。
- ImGui で SetCursorScreenPos を使って領域を広げた後は必ず Dummy() などのアイテムを置く（デバッグビルドで assert）。
- ボタン類（w.button / chip / menuItem / outlineButton / tab）のラベルは widgets.zig が先頭を大文字にして描く。
  ラベルは小文字で書いてよい（"OpenAI" のように固有の大文字はそのまま）。
- タブ＝セッション（src/app.zig の Session）。各タブは独自の Scene・undo・コマンド転記・結果・プリセットを持ち、
  コマンドも GUI も chat も「今のタブ」に対して効く。Engine は共有で、engine.attach(scene, &state) でタブを切り替える
  （セッション固有の状態は engine.s: *SessionState）。GPU バッファ（renderer.models / labels.models）はタブごとに
  Session に退避・復帰するので切り替えで再アップロードしない。`tab new | tab <n> | tab close [n]` は engine.tab_hook
  経由で同期的に切り替わる（`tab new; open 4hhb` が新しいタブで開く）。File > Open in new tab は現在のタブが空でなければ新しいタブに開き、scene.addModel は 2 つ目以降のモデルでも fitCamera する（camera.scene_radius が全モデルを覆わないと near / far 面で切れる。裏読みの追加は app.collectLoads が engine.beginCameraChange / endCameraChange で `run` と同じ遷移にする）。起動引数のファイルは複数可（Options.more_files、同じタブに順に開く）。File > Open in this tab（file_dialog.into_new_tab = false）とタブの右クリックメニュー（layout.drawTabMenu: open file in this tab… / rename… / reload。`tab rename [n] <name>` は Session.title、`reload` は commands.cmdReload が session.capture → restoreSession で全ファイルを読み直し、原子数が同じならスタイル・選択・カメラ・計測を戻す。確認は --ui tab-menu / tab-rename）は今のタブに足す（file_dialog.confirm は `tab new` と `open` を別々に run する。1 行にまとめると
  単独文でなくなり同期読み込みになって進捗バーが出ない）。
  確認: --ui tabs（2 タブで起動）、ヘッドレスは CI の tabs.log を参照。
- 色は原子ごとに表現別の層を持つ（structure.Layer: atom / cartoon / surface / labels）。atom_color が基本で、cartoon_color /
  surface_color / label_color は `color … cartoon` などで初めて確保される（null = 原子の色に従う。labels は alpha 0 = 背景に応じた
  自動色）。`color [spec] <色|配色|auto> [層]`（commands.colorLayer、EditKind cartoon_colors / surface_colors / label_colors。層省略時は
  atom と独自の色を持つ層）。描画は scene.displayColors(layer) → renderer.updateColors(atom, cartoon, surface)（cartoon_bind_group /
  surf_bind_group は binding 1 だけ違う）、ラベルは頂点の color（0 = uniform の自動色）。セッションは cartoon_colors … を省略可で持つ。
- 3D ビューのホバーはピック（renderer.pick、ポインタが動いたときだけ）で残基・原子名をツールチップに出す。
  リボン表示（cartoon のみ）の原子をクリックすると残基全体を選択する（app.cartoonOnly）。選択色は scene.accent /
  theme.selection（ビビッドな緑）。効果（AO・輪郭・深度キュー）は既定でオフで、セッション限定（`set`）。setting.json には
  持たない（render.ambient_occlusion / render.outline は廃止）。欠損残基（structure.chainGaps：残基番号の飛び、または
  CA 間 4.5 Å 超）はオーバーレイ slot 2 のグレーの細い破線（半径 0.15、コイルの半分）でつなぐ（app.syncGaps）。破線・計測線・プラグインの線は両端にフタのある閉じた
  筒（overlay.addTube。オーバーレイは背面カリングなしなので、開いた筒だと中が見える）。
- view パネル（layout.drawViewPanel、docs/mock/View.html が正）: Selection / Representations / Scene の 3 節（見出しは sectionTitle の
  小さな大文字）。Selection は選択の要約カード（原子数、× = `select clear`）、ピル（pillStyle、折り返し）、chain ▾ のポップアップ、
  指定子の欄。Representations は structure.Layer ごとの 1 行（reprRow: 名前・色見本・show / hide の目・⋯）。色見本は対象
  （targetAtom: 選択の最初の原子、無ければ原子 0）のその層の色で、クリックで st.picker.showLayer（prefix "color "、suffix
  " <層>"、with_alpha = labels 以外の不透明度バー、with_schemes = Colored by のチップ列。チップは runScheme が
  `color <scheme|auto> <層>` を即実行して閉じる。不透明度はコマンドの hex を `#rrggbbaa` にして 1 コマンドのまま）。目は動作
  ボタンで状態を示さない（Atom は State.atom_style で `show <style>` / `hide atoms`、Labels は State.label_mode で
  `label <mode>` / `label [sel] off`）。⋯ は全行（drawReprMenu: State.repr_menu、subMenuRow で Atom は atom style ▸ と
  glow ▸ と outline ▸、Cartoon / Surface は glow ▸ = `glow <0|25|50|75|100> <層>` と outline ▸ off / on = `outline <on|off> <層>`
  （✓ は targetAttrPercent）、Labels は label ▸ / size ▸ = `setting render.label_size`）。Scene は Background（スウォッチ＋hex）、Effects
  （fxRow: 1 行に 1 効果 AO / Outline / Depth cue / Shadows / Glow。名前（ツールチップが説明）、w.toggle のスイッチ＝
  `set <効果> on|off`（Glow は `glow` / `glow off`）、⋯ = drawFxMenu（State.fx_menu）: AO は strength ▸ / radius ▸、Outline は
  width ▸ / color ▸（black / gray / white / custom… = ピッカーに prefix "set outline color "）、Depth cue / Shadows / Glow は
  strength ▸。どれも `set` を 1 つ実行し、✓ は scene.view の値）、Camera（perspective / orthographic）。Quality はパネルに無く設定画面の
  render.quality。確認は --ui view / --ui view-menu（Atom 行のメニュー）/ --ui view-fx（AO 行のメニュー）/ --ui view-color（Atom 行のピッカー）。
- 半透明: 色の α < 255 の原子（球・棒）・cartoon の残基・surface は G バッファに描かず（mol.wgsl の is_opaque で discard、影も落とさない）、
  合成後の drawTransparent で alpha_sphere / alpha_cyl / alpha_cartoon_back|front / alpha_mesh_back|front がブレンドする
  （Model.atom_alpha / cartoon_alpha / surf_alpha）。`transparency [spec] <pct> [surface|cartoon|atom]` は既定で surface 層の α。
- ラベルの文字サイズは setting render.label_size（px、8–48、既定 18）。app.label_px → syncRenderer が labels.style.px_height に
  写し、全タブの dirty.labels を立てる（アトラスはそのサイズで作り直し。凡例・スケールバーの文字も同じアトラス）。
- sequence パネル（src/ui/sequence.zig）: 鎖ごとに見出し（折りたたみの山形＝配列だけ畳む、三値チェックボックス＝
  `select add|subtract #n/X`、色の見本、名前、残基数、右端の目＝`hide #n/X` / `show #n/X <repr>`。隠す前の表示法は
  State.remembered に覚え、無ければ cartoon か sticks）。ポリマー残基は 1 文字のマスで二次構造を背景色に、行頭の
  溝に先頭の残基番号。非ポリマー（リガンド・イオン、水以外）は行の後に「HEM 201」のチップ（クリックで select）。
  3D で隠しても配列は消えない。見出しの −/＋ は `renumber #n/X ±1`（Shift で ±10。EditKind.numbering が残基表を丸ごと
  スナップショットして undo）。上端の検索欄（layout.drawSearchBar、虫眼鏡）は 1 文字コードのパターン（X・.・? は任意）で
  一致した残基を黄色にし、Enter で一致をまとめて select する（sequence.matchesAt）。確認は --ui sequence と --drag（座標は論理 px、ImGui px = 論理 px × ui.scale）。
- 二次構造は src/core/ss.zig: ファイルの記述がなければ DSSP（橋→はしご・バルジ→E/B、n ターン→H/G/I、T、S）。
  residue.ss_code に文字、residue.ss は描画用（H/G/I→helix、E→strand）。cartoon は既定で Cα を通る
  （`set cartoon trace off` で従来の平滑化）。cartoon の断面頂点（cartoon.resample）は弧長＋曲がり角（turn_weight）で配り、
  丸い縁に頂点を集める。既定は残基あたり 16 サンプル × 断面 32 頂点（2,000 残基超から段階的に落とす、Options.forResidueCount）。
  核酸は C4'（無ければ P）を通る筒に、塩基ごとの板（cartoon.addBaseSlab: 環原子の平面法線、骨格点から環の遠端＋0.2 Å、
  幅は環の 75%、厚さ Options.ladder_thickness、頂点の atom は C1'）を足す。Options.ladders で切れる。フィクスチャは 1BNA。
- ラベルのグリフアトラス（UI フォント＝Noto Sans JP、表示サイズ＝18 px × UI スケールの整数 px、余白 2 px の被覆ビットマップ。sdf_font.zig / .c の
  名前は歴史的なもので距離場ではない）は Labels.init がスレッドで作り、最初のラベル／描画で ensureAtlas(px) が待ってテクスチャを
  作る。サイズが変わる（表示スケール、supersample 保存は app.scale_mul）と作り直す。1 テクセル＝1 画素で、3D ラベルのアンカーは
  整数ピクセルにスナップ（vs_label）、グリフの送りも整数に丸めるので UI の文字と同じ鮮明さになる。labels.wgsl は被覆に
  コントラストの持ち上げ（ヒントなしの縦線が 2 列の 60 % に割れるのを実線に見せる）と、近傍 8 テクセルを広げた背景色のハローを
  掛ける。距離場（stb の SDF は 18 px で輪郭に斑点が出る）やミップマップは使わない。
- 凡例とスケールバー（`set legend on` / `set scalebar on`、ViewSettings.legend / scale_bar）: labels.drawHud が同じラベル
  パイプラインの画面モード（uniform params.z = 1、anchor が NDC）で色帯・枠・文字を描く。無地の四角は uv.y = −1 で
  uv.x に rgb を詰める。凡例の内容は scene.legend（schemes.apply が返す LegendInfo、最後の勾配配色）。スケールバーの px/Å は
  カメラの target での値（app.hudFor）。ヘッドレスは 1 タイル（4096 px 以下）のときだけ描く。
  鎖パレットは `setting render.palette`（schemes.palette: default / okabe_ito / tol）。
- アイコンのツールチップは w.itemTooltip（0.5 s の遅延、style.HoverDelayNormal）。遅延中は ctx.keep_awake で描画を続ける。
- Setting メニューはドロップダウン（theme ▸ サブメニュー: dark / light / themes フォルダのファイル / ＋ new theme…、
  themes フォルダと setting.json のパスをコピー、Open settings）。設定画面は中央のタブ（layout.State.settings_tab /
  settings_active、SettingsWindow.drawInline）。テーマ編集画面も中央のタブ（layout.State.theme_tab / theme_active、
  src/ui/theme_editor.zig: 名前欄・Save・Revert と全値の行。各コントロールは `theme set <key> <value>` を run し
  （色の見本はピッカーに prefix "theme set <key> " を渡す）、Save は `theme save <name>`、Revert は `theme reload`。
  確認は --ui theme）。
- テーマ（docs/themes.md）: 配色・構造の色分け・フォントは JSON ファイル。組み込みの dark / light は assets/themes/*.json
  （埋め込み。dark.json は theme.zig のコンパイル時既定値と同じで、テストが一致を確認する）、カスタムは
  `<設定ディレクトリ>/themes/<名前>.json`。src/ui/theme_file.zig が読み（`base` で欠けたキーを補う、不正な値は警告して
  読み飛ばす）、apply が src/ui/theme.zig の実行時変数（Palette: すべての色、font_* のサイズ、font_*_data）、
  schemes の chain_palette / 勾配 / plddt_bands、scene.accent に書く。`setting appearance.theme` は choice で、
  themes フォルダのファイル名は settings_mod.extra_choices（app が theme_file.extraChoices を登録、設定の読み込み前に
  scan）で受け付ける。app.applySettings が名前の変化で theme_file.select、heartbeat で theme_file.poll（ファイルの mtime
  変化で再読み込み）と scan、変化後は app.themeChanged（ui.applyTheme と全タブの dirty.colors）。`theme [list|save|reload]`
  コマンド（engine.theme_changed）。フォントファイルは起動時だけ（Ui.init と sdf_font.font_data）。構造体のデフォルト値に
  theme の色は書けない（ButtonStyle / IconStyle は null = テーマ既定）。
- 画面構成（docs/mock、Zed 風。寸法はモックより大きく、Chrome 程度: ヘッダー theme.menubar_h 36 px、タブとドックのヘッダー tab_h / dock_bar_h 34 px、UI フォント theme.font_ui 15.5 px、ターミナル・コマンドログ・コマンド入力・チャットのコマンドカードは font_code 16 px、チャットの本文と入力欄は font_chat 16 px。チャットの入力欄は折り返す複数行（zm_input_text_multiline ＋ WordWrap、Enter で送信・Ctrl+Enter で改行）で、composer の高さは layout.composerHeight が文の折り返し行数から出す（最大 6 行、それ以上はスクロール））: ヘッダー / 左ドック（アイコンバーで view・sequence・command・terminal・
  analysis・plugin を切替、layout.State.panel。既定幅 300 / 右 340。閉じたドックは幅 0 で何も描かず、開閉ボタンだけが
  中央のタブ列の端に出る）/ 中央（モデルのタブ、3D ビュー、その下端にモデル情報の行 layout.drawModelInfo：名前・
  鎖数・残基数・原子数。モデルが無く読み込み中でもないタブは layout.drawEmptyView がテーマの panel_bg で塗った上にロゴ・「No structure open」・
  1 行の案内・Open file… ボタン（File > Open と同じ @open）を描く（3D ビューの背景色は使わない）。ビューの入力を取る InvisibleButton より先に出す。セッションがその
  空のもの 1 つだけのとき（layout.blankOnly: モデル無し・読み込み無し・解析ページ無し）はタブ列に何も出さず、モデル情報の行も
  描かない＝「タブを開いていない」見た目。起動直後と最後のタブを閉じた後がこれで、＋はそのセッションに Open ダイアログを
  開く。セッション自体は app.sessions に残るので `open` と list_tabs はそれを使う）/ 右ドック（chat）/ ステータスバー（左にコマンド入力行
  layout.drawCommandField（Enter で送信、↑↓履歴、Tab 補完）、右にメモリ・MCP・GPU バックエンド。fps は出さない）。
  command パネルはログ（コマンド・結果・メッセージ）を上端のフィルタ付きで表示し、入力行は持たない（--ui command は
  ステータスバーの入力にフォーカスする。--ui log は command の別名）。アイコンは 15 px、色は text_soft（選択中は text）。
  色と寸法は src/ui/theme.zig にモックの CSS 値をそのまま置く。ボタン・チップ・タブ・アイコンは src/ui/widgets.zig が描く。
  説明文はUIに置かない（ツールチップまで）。仕切り（splitterHit）は重なる要素より先に出す：ImGui は同じ位置では先に出した
  要素がホバーを取る。ドックの子ウィンドウは仕切りの帯の分だけ内側で終える。
- デスクトップ統合（Linux）: 窓の app id / WM_CLASS は "zigmol"（window.zig の GLFW ヒント）。`zigmol --install-desktop`
  （src/desktop.zig、`zig build desktop`）が ~/.local/share に zigmol.desktop と hicolor アイコン（assets/icons、ロゴ SVG から
  ImageMagick で生成）を書く。X11 / Windows は glfwSetWindowIcon（assets/icons/zigmol-64.rgba）、Wayland は .desktop のアイコン。
- ウィンドウは既定で OS 装飾なし（GLFW_DECORATED false、setting window.decorations）。Wayland の libdecor（GTK プラグインが
  起動の 4 割を食う）は window.decorations が on のときだけ読み込む（app.zig の Window.init 呼び出し）。ヘッダー右端の窓ボタン・
  ドラッグ移動・縁のリサイズは layout.zig が Context に出力し、app.applyWindowControls が GLFW に適用する。
  Windows は通常のウィンドウスタイル（WS_CAPTION｜WS_THICKFRAME：スナップ・影・システムメニューが効く）のまま、
  src/platform/win32_frame.c が GLFW のウィンドウプロシージャをサブクラス化して WM_NCCALCSIZE で OS のタイトルバーを消し、
  WM_NCHITTEST でヘッダーの空き部分（layout が ctx.caption で毎フレーム渡す）を HTCAPTION、外周 6 px を枠と答える。
  移動・リサイズ・ダブルクリック最大化は OS が行い、ImGui にはその部分のクリックが届かない。Windows のサイズ変更・移動は
  glfwPollEvents の中のモーダルループで回るので、Window.resize_hook（app.resizeHookRun）がフレームバッファサイズの
  コールバックからその場で 1 フレーム描く（最大化した窓をドラッグで復元したときに前の画像が引き伸ばされたままにならない）。
  frame の再入は app.in_frame で防ぐ。
  Windows の文字: theme.font_ui は Windows で 15 px（他は 13.5）、window.contentScale は DPI に「アクセシビリティ > テキストの
  サイズ」（レジストリ TextScaleFactor、zm_win32_text_scale、advapi32）を掛ける。Wayland は xdg_toplevel.move、
  X11 は自前。自前の移動・リサイズは押した時点のカーソルの
  スクリーン座標を基準に計算する（毎フレームの差分だと窓が動いた分だけ次の差分がずれて震える）。
- フォント: UI の文字（メニュー・パネル・チャット）と 3D ラベルは assets/fonts/NotoSansJP-Regular-jis.ttf（Noto Sans JP Regular を
  Latin・ギリシャ・記号・JIS X 0208・半角カナに絞った 2.2 MB のサブセット。縦のメトリクスは Inter と同じ 0.969 / −0.242 em に
  書き換えてあり、行の高さは以前の Inter のまま。tools/subset_jp_font.py で Google Fonts の可変フォントから生成）。
  配列・コマンド・ログ・ターミナルは等幅の JetBrains Mono に同じ Noto Sans JP を合成。両方の後ろにシステムの CJK フォント
  （imgui.zig の cjk_candidates）を JIS 外の字（髙・﨑、中国語・韓国語）の予備として合成する。ZIGMOL_NO_CJK=1 はシステム側だけを外す。
  3D ラベルのアトラスは Latin-1 の範囲のみ。
- アイコン: すべて Google Fonts の Material Icons（Two Tone）。assets/fonts/MaterialIconsTwoTone-zigmol.otf は使う 31 個だけに絞った
  フォントで、2 トーンの各層（30 % と 100 %）が別のグリフ（私用領域 U+E000〜）になっている。widgets.icon がその層を順にテキストとして
  描く（widgets.icon_font_ptr、表は生成物 src/ui/icon_font.zig）。アイコンを足す・替えるときは tools/subset_icon_font.py の ICONS に
  Material の名前を書いて再生成する（元のフォントと codepoints は github.com/google/material-design-icons の font/）。
  手描きのアイコンは置かない（ロゴだけは widgets.logo）。
- 日本語入力（IME）: Wayland では GLFW に IME 対応がないため、src/platform/glfw_wl.c が zwp_text_input_v3 を自前で
  話す（プロトコル表は手書き、wayland-scanner 不要）。確定文字列は GLFW の char コールバックへ、変換中の文字列は
  layout.drawPreedit がキャレット位置に描く（ImGui の Platform_SetImeDataFn で位置を受ける）。
  ZIGMOL_DEBUG_WINDOW=1 で enter/enabled/commit をログに出す。コンポジタが text-input を出さない場合は
  --platform x11（GLFW の XIM、ibus-x11 / fcitx が必要）。X11 は GLFW 任せ。Windows は GLFW が IME の窓を置かないので、
  毎フレーム app.frame が zm_win32_ime_position（imm32: ImmSetCompositionWindow / ImmSetCandidateWindow）で
  ImGui のキャレット位置へ動かす（変換中の文字列は IME の窓がその場に出す）。
- ファイル選択は OS のダイアログ（src/platform/native_dialog.zig: zenity / kdialog / comdlg32、別スレッド）を優先し、
  無ければ src/ui/file_dialog.zig の内蔵ブラウザ。OS のダイアログはメインウィンドウに対してモーダル（native_dialog.Owner を
  window.dialogOwner が渡す）: Windows は hwndOwner で OS が窓を無効化し、窓をクリックするとダイアログが点滅する。X11 は
  kdialog / zenity 3 の --attach（zenity 4 は無視）。どの OS でも app.frame がダイアログ中は zm_io_clear_input で入力を捨て、
  閉じたら window.focus で戻す。Wayland は窓の紐付けができないので入力を捨てるだけ。--ui open は内蔵ブラウザ、--ui open-native は OS 側（テストは PATH に偽 zenity）、
  --ui open-traj は File > Open trajectory…（src/ui/trajectory_dialog.zig: Topology と Trajectory の 2 欄＋Browse…。Browse… は
  file_dialog.showPick（Verb.pick: 選んだパスを欄のバッファに書くだけ）で native_dialog.Mode.open / open_trajectory（.xtc / .dcd / .nc の
  フィルタ。Mode.isOpen が open 系をまとめる）を開く。Open は TrajectoryDialog.plan: トラジェクトリだけなら `open x.xtc`、トポロジーが今の
  構造と違えば `tab new`（今のタブが空でなければ）→ `open topo` → 裏読みなら OpenRequest.setThen で `open x.xtc` を積み、app.collectLoads が
  （.cif / .pdb の複数モデル＝フレーム（mmcif.zig / pdb.zig が frames に読む）は selfContained: トポロジー欄を無視して `open` だけ）
  モデルを足した直後に run する（LoadJob.then。タブが非アクティブなら警告して捨てる）。同期読みならその場で続けて run）。
  エージェント（source .chat: チャットと MCP 接続）の `save x.png` / `movie x.gif` / render_to_file は、窓があり（engine.prompt_saves）
  ファイル名にフォルダが無ければ書かずに engine.pending_prompts（SavePrompt: verb・名前・残りの引数）に積み、file_dialog.draw が
  1 件ずつ showPrompt で保存ダイアログ（提案名＝その名前、.gif なら save_movie、.zmc なら save_script）を開く。確定で
  `save|movie "<選んだパス>" <残りの引数>` を .gui で実行し、キャンセルは log に出す。フォルダ付きのパスは従来どおり直接書く
  （run_commands の confirm 要求はその場合だけ）。ヘッドレスは常に直接書く。確認は偽 zenity を PATH に置き MCP ソケットから送る。
- chat の接続先チップ（右ドックのヘッダー、layout.drawModelChip）はモデルメニュー（layout.drawModelMenu、チップの下に開く）: provider ごとの候補は src/agent/chat.zig の
  modelChoices、保存先キーは chat.modelKey（agent.model / agent.copilot_model / agent.claude_model）。確認は --ui chat-model。
  anthropic / openai（互換エンドポイント含む）はメニューを開いたときに `/v1/models` を裏で 1 回取得し（chat.requestModels、
  llm.listModels、結果は chat.fetched_models）、候補の下に足す。設定変更・ログインで取り直す。Claude Code と Copilot は静的のまま。
  fake_llm.py は /v1/models に 2 件返す（CI は "2 models listed" を確認）。
- chat の API キーは chat タブの Log in から入力し、記憶する場合は設定ディレクトリの credentials.json（0600）に書く。
  setting.json とログには決して書かない。
- サブスクリプション経路（agent.provider = claude-code、src/agent/claude_code.zig）: ログインは Claude Code CLI の
  `claude auth login` を隠し pty で動かし、出力の URL をブラウザで開く（OAuth は CLI 任せ、コード入力は chat タブの欄）。
  GitHub Copilot（agent.provider = copilot、src/agent/copilot.zig）は GitHub のデバイスフロー（client_id は GitHub が
  エディタ連携向けに公開しているもの）→ copilot_internal/v2/token でトークン交換 → OpenAI 互換 chat/completions。
  テストでは ZIGMOL_GITHUB_URL / ZIGMOL_GITHUB_API_URL を tests/agent/fake_llm.py に向け、ZIGMOL_NO_BROWSER=1 を付ける。ターンは `claude -p --output-format stream-json`
  を起動し、--mcp-config で `zigmol mcp` だけをツールとして渡す。テストは tests/agent/fake_claude.py
  （`setting agent.claude_command <path>`）で CLI なしに通せる。

## 設計ルール
- 状態変更は必ずコマンド層(src/cmd)を通す。UI・チャット・プラグインからシーン状態を直接書き換えない。
  UI は `engine.run(.gui, "コマンド文字列")` を呼ぶ。カラーピッカーのプレビューだけは engine.preview/commitPreview を使う（確定時に 1 コマンド）。
- コマンドの実装は src/cmd/commands.zig の `all` テーブルに追加する（name, usage, args, examples, run）。
  undo は ctx.beginEdit/beginSelection/beginCamera/beginView/beginSetting を変更前に呼ぶだけでエンジンが差分を記録する。
- 新しいコマンドはレジストリに登録し、引数スキーマ・説明・undoを必ず付ける。
- 原子データはSoA。原子ごとの構造体やポインタの木を作らない。
- アロケータは引数で渡す。フレームごとのヒープ確保は禁止。構造ごとにアリーナを使う。
- シーン状態を書くのはメインスレッドのみ。他スレッドはキューでコマンドを渡す。
- LLM・MCP のツールは src/agent/tools.zig の表に足す（名前・説明・JSON Schema・実行・read_only / destructive）。今あるもの:
  run_commands / get_scene / describe_model（配列・二次構造文字列・リガンド）/ query / get_selection / get_atoms（原子ごとの
  鎖・残基・名前・元素・座標・B 因子）/ get_measurements（scene.measures と解析ページの表）/ get_view / set_view（`camera`
  コマンド経由で undo 可）/ check_framing（Host.framing → app.framingForTools: renderer.pickAll で ID バッファを読み戻し、
  指定子の原子を射影して画面内の数・バウンディングボックス・被覆率・中心が見えている割合・隠している残基・提案を返す。
  半透明 surface は ID に描かない）/ render_to_file（Host.render_file → app.saveImage、既存ファイルは overwrite=true が
  無ければ拒否、thumbnail=true で 400 px のプレビューを同梱）/ capture_view / get_log（engine.s.journal: 全ソースの実行文、
  undo で戻した印付き）/ export_script（commands.writeScript = journal の再生可能な成功文＋正確な camera 行。`save x.zmc` と
  同じ文面、`open x.zmc` / --script で再生）/ list_tabs（Host.tabs）/ get_command_help。ツールはメインスレッドでだけ実行され、
  ワーカースレッド（チャット、IPC 接続）は src/agent/bridge.zig 経由で依頼する。LLM の 1 ターンは engine.beginTurn/endTurn で 1 つの undo にまとまる。
- プラグイン（src/plugin）: wasm_* 呼び出しは src/plugin/runtime.zig の中だけ。ホスト関数は src/plugin/host.zig の表（WAMR の
  シグネチャ文字列 `(i*~f)i`: `*` はポインタ（WAMR が境界検査してネイティブポインタに変換して渡す）、`~` はその長さ）。
  各プラグインは専用ワーカースレッドで動き、ホスト関数は bridge.runOnMain でメインスレッドに橋渡ししてからシーンに触る。
  プラグインのコマンドは engine.addDynamic で登録され、undo の対象外。ホスト API を増やしたら sdk/zig, sdk/c, docs/plugins.md も更新する。
- GPU呼び出しは src/render の中だけ。他モジュールからwgpuを直接呼ばない。
  描画の流れ: mol_renderer（ジオメトリ → G バッファ）→ post（AO・影・輪郭線・深度キュー・合成・FXAA）→ labels（文字）。
  新しい表示要素は G バッファ（色＋法線＋深度）に描けば後処理が自動で効く。
  色は線形光で計算する: 原子色は sRGB のバイト、シェーダが srgb_to_linear で線形にして照明し、G バッファと final は
  RGBA8UnormSrgb（書き込みで自動エンコード、読み出しで自動デコード）。present はスワップチェーンが UNORM なら
  fs_present_encode で sRGB に戻す。ラベル色・輪郭色・背景も線形に変換して渡す。ambient は線形光の割合（app.applyLighting）。
  影（`set shadows on`）: mol_renderer.drawShadow が光源（view 空間で固定の Style.light_dir）から正射影で深度だけを
  2048²（quality medium は 1024²）の Depth32Float に描き（球・円柱は fs_*_shadow、メッシュはフラグメント無し、線と
  オーバーレイは落とさない）、post.wgsl の合成が比較サンプラの 3×3 PCF で「遮られた分だけ ambient に戻す」。錐台は
  app.sceneBounds（座標が変わるまでキャッシュ）の外接球。5F2B で 0.62 → 1.00 ms/フレーム。
  AO は 2 スケール（post.wgsl occlusion_at: 半径 0.3r と r、各 count サンプル）の積、輪郭は 8 近傍の深度差を smoothstep で
  立ち上げ（閾値 outline_depth_threshold）、同じ深さで法線が折れた所を弱い線にする。効果のパラメータは ViewSettings
  （`set ao strength <0-2> | radius <Å>`、`set outline width <px> | color <色>`、`set depthcue strength <0-1>`、
  `set shadows strength <0-1>`。commands.cmdSet の opts 表）で、app.postParams が post.Params に写し、uniform の params と
  line（rgb = 輪郭色の線形値、w = 影の強さ）に載る。
  ヘッドレス（--render / --headless / mcp --headless）は AppOptions.figure_defaults で白背景・輪郭・AO・影・quality high から
  始まる（app.applyViewSettings）。ゴールデンと GUI は従来の既定のまま。
  surface は src/render/surface.zig（CPU、ガウス密度 + surface nets）を src/render/surface_jobs.zig のワーカーで作り、
  app.requestSurfaces/collectSurfaces が世代を照合してアップロードする。
  グロー: `glow [spec] [0-100|off] [atom|cartoon|surface]` が Structure.atom_glow（EditKind.glow、dirty.colors）を書き、
  cartoon_glow / surface_glow は色の層と同じく `glow … cartoon` で初めて確保される（null = 原子の glow に従う。層省略時は
  atom と独自の glow を持つ層。EditKind cartoon_glow / surface_glow、layerGlow / ensureGlowLayer。labels は光らない）。
  renderer.updateEffects(s) がモデルのバインド 7（u32/原子 = glow | outline << 8）に載せ、cartoon_bind_group / surf_bind_group は
  独自の色・glow・outline のどれかがあるときだけ作る（refreshLayerGroup）。セッションは glow / cartoon_glow / surface_glow /
  outline / … を省略可で持つ。Structure.Attr（glow / outline）で layerAttr / layerAttrOwn / ensureAttrLayer が両方を扱う。
  原子ごとの輪郭線: `outline [spec] [on|off|0-100] [atom|cartoon|surface]`（commands.runAttr が glow と共通、EditKind outline /
  cartoon_outline / surface_outline）。mol.wgsl は fx_of(atom).y を G バッファの色の α に書き（オーバーレイは 0）、post.wgsl の
  合成は `want = set outline on ? 1 : α` でその画素の輪郭を描く（手前の画素にだけ線が乗るので、輪郭なしの物の手前には出ない）。
  半透明の表現には掛からない。mol.wgsl は光る原子を自己発光（shade_glow: 陰影を明るい原子色へ寄せる）で描き、
  G バッファの法線 α にグローを書く。post は半解像度で抽出（fs_glow_extract: 原子の色相を最大輝度にしたもの×グロー と被覆）→
  9 タップのガウス縦横（bloom_t: 近傍の強い光）→ もう 1 回（bloom_a: 広い光）→ 合成で、暗い背景では光として加算
  （1 − (1 − col)·e^(−light) で飽和しない）、白背景では色相のオーラへブレンド（背景輝度で補間）。強さは `set glow <0-3>`、
  quality low では無効。ぼかしのパスは対象テクスチャを同じパスで読めないので、bg_glow_* は書き先以外を束ねる。
  半透明: `transparency [spec] <0-100>` が atom_color の α を書く（schemes の色付けは α を保つ）。α < 255 の原子を含む
  モデルの surface（Model.surf_alpha、updateColors で判定）は G バッファに描かず、合成後のオーバーレイパスで
  mol_renderer.drawTransparent が背面（cull front）→前面（cull back）の順に fs_mesh_alpha でブレンドする（深度書き込みなし、
  AO・輪郭・影は掛からない）。球・棒は不透明のまま。
- カメラの遷移: コマンドは常に論理カメラ（scene.camera）を書く。窓があるとき（engine.animate_camera、--frames / --ask / --bench では
  off）engine.run が文ごとに settleCamera を呼び、カメラが変わっていれば表示中のカメラから新しいカメラへの 1 区間
  （camera_path.transitionDuration、`turn` は anim_hint で角度どおり、`camera path play` はパス全体）を engine.s.anim に置き、
  scene.camera を表示中の値に戻す。app.frame の engine.tickCamera が毎フレーム補間値を書き、終わると論理カメラに戻る。
  文の実行中・save / movie の描画中・ツール（get_view / render_to_file / capture_view / check_framing、engine.logicalCamera）は
  論理カメラを見る。マウス操作は cancelCameraAnim で遷移を止める（表示中のカメラが論理カメラになる）。
- terminal タブのシェルに入力できるのはユーザーのキー入力だけ（LLM・プラグイン・コマンドからは書き込まない）。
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
