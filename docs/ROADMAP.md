# zigmol ロードマップ

2026-12-02 時点の棚卸し。コンセプトは次の 3 つで、M7 までの成果をこれに照らして「足りないもの」を挙げ、
M8 以降のマイルストーン（docs/SPEC.md §11）に割り当てる。

1. **AI 用のビューア**（Claude Code などがフローの中で自由に画像・動画を作れる）を、人間も使えるようにする
2. **高速・低メモリ**
3. **美しい描画**

## 到達点（SPEC §10 の目標との対比、docs/bench.md 2026-12-01）

| 指標 | 目標 | 実測 | 判定 |
| --- | --- | --- | --- |
| 起動（空ウィンドウ） | 0.5 s 未満 | 0.23 s | 達成 |
| 10 万原子の表示 | 0.5 s 未満 | 3J3Q（240 万原子）0.70 s | 達成 |
| アイドル RSS | 100 MB 未満 | 94 MB | ぎりぎり |
| 10 万原子の RSS | 200 MB 未満 | 1AON（5.9 万原子）99 MB | 達成 |
| 描画 | 10 万原子 60 fps（内蔵 GPU） | 1AON 282〜358 fps | 達成 |
| 配布物 | 25 MB 未満 | .deb 4.2 MB / setup.exe 5.0 MB | 達成 |

数値はほぼ達成している。残る課題は「AI が自律的に使い切れるか」と「絵の質」に寄っている。

## ① AI 用ビューアとしての不足

| # | 課題 | 現状 | やること | MS |
| --- | --- | --- | --- | --- |
| A1 | MCP がヘッドレスで動かない | **済（2026-12-02）**: `zigmol mcp --headless`（窓が無ければ自動）。app.serveMcp がプロセス内でツールを実行 | — | M8 |
| A2 | ツールが 6 個しかない | **済（2026-12-02）**: render_to_file、get_measurements、get_view / set_view（`camera` コマンド）、list_tabs、describe_model を追加（12 ツール） | — | M8 |
| A3 | 動画がトラジェクトリ再生だけ | **済（2026-12-02）**: `movie` に turntable / rock / keyframes（`camera keyframe add`、slerp＋ease）と frames N、.gif / .apng の自前エンコーダ。表示切替のフェードは見送り（表現の切替は `movie` を分けて並べる） | — | M9 |
| A4 | バッチ実行の作法が弱い | **済（2026-12-02）**: `--headless`、`--script <file|->`、`--json`、失敗時は終了コード 1 | — | M8 |
| A5 | エージェント向け文書がない | **済（2026-12-02）**: AGENTS.md（セットアップ、ツール表、指定子、結合部位 / pLDDT / 重ね合わせ / 半透明 surface / 核酸 / 動画のレシピ、ターンを減らす習慣） | — | M9 |
| A6 | 取得元が RCSB だけ | **済（2026-12-02）**: `open pdbe:ID` / `open af:ACC`・`AF-ACC-F1`（API で最新版の cif URL を解決）/ `open pubchem:name|cid`（3-D SDF）。すべて ~/.cache/zigmol/pdb にキャッシュ（fetch.parseRemote / remoteEntry） | — | M9 |
| A7 | 人間側の仕上げ | **一部済（2026-12-02）**: Windows の既定フォントを 15 px に、「テキストのサイズ」（TextScaleFactor）を content scale に掛ける（zm_win32_text_scale）。実機未検証。ショートカット一覧は未着手 | 実機確認 | M8 |

## ② 高速・低メモリで残っているもの

| # | 課題 | 現状 | やること | MS |
| --- | --- | --- | --- | --- |
| P1 | ヘッドレスでも GUI の資源を作る | ImGui とフォントは既に作らない。計測（2026-12-02、1CRN）: ヘッドレス 0.18 s / 84 MB、GUI 0.23 s / 92 MB | 残りは P2（パイプラインの遅延作成）で | M8 |
| P2 | 起動の小物 | **済（2026-12-02）**: 計測すると CJK は mmap 済みで 0 ms、パイプラインは 10 ms、ラベルの SDF アトラス生成が 146 ms だった。アトラスをワーカースレッドで作り初回使用時に GPU へ載せる（labels.ensureAtlas）。最初のフレームまで 230 → 90 ms | — | M8 |
| P3 | 原子あたりのバイト数 | **済（2026-12-02）**: serial を保持しない、bfactor / occupancy を f16（−8 B/原子）。3J3Q のピーク RSS 528 → 510 MB。テンプレート結合は並列化で 220 ms まで下がったので見送り | — | M10 |
| P4 | 巨大構造の cartoon | **済（2026-12-02）**: 5,000 残基以上は uploadModel が cartoon を飛ばし、cartoon_jobs が作って差し替える（Model.cartoon_deferred、ヘッドレスは waitCartoons）。1AON の cartoon 285 ms が表示を止めない。--bench は従来どおり同期 | — | M10 |
| P5 | Windows の読み込み | **済（2026-12-02）**: CreateFileMappingW / MapViewOfFile で同じ経路（loader.win）。クロスコンパイルで確認、実機未検証 | — | M10 |
| P6 | 性能の回帰検知 | **済（2026-12-02）**: tools/bench_check.py が bench を回して docs/bench_baseline.json と比較（起動 +40 %、読み込み・フレーム +30 %、RSS +20 % で失敗）。`--update` で基準を更新 | — | M10 |

## ③ 美しい描画で足りないもの

| # | 課題 | 現状 | やること | MS |
| --- | --- | --- | --- | --- |
| R1 | `set shadows` が何もしない | **済（2026-12-02）**: 光源からの正射影シャドウマップ＋3×3 PCF（mol_renderer.drawShadow、post.wgsl） | — | M8 |
| R2 | 色空間が線形でない | **済（2026-12-02）**: sRGB の G バッファで線形光の照明、present で再エンコード。ゴールデン更新済み | — | M8 |
| R3 | 既定が効果オフ | **済（2026-12-02）**: ヘッドレス実行（--render / --headless / mcp --headless）は白背景・輪郭・AO・影・quality high で始まり、--render は 2× supersample（AppOptions.figure_defaults）。GUI とゴールデンは従来どおり | — | M9 |
| R4 | AO と輪郭の質 | **済（2026-12-02）**: AO は半径 0.3r と r の 2 スケールの積、輪郭は 8 近傍で深度差に応じて滑らかに立ち上がり、法線の折れも拾う。5F2B（AO＋輪郭）0.94 → 1.10 ms | — | M9 |
| R5 | 透明度がない | **済（2026-12-02）**: `transparency [spec] <0-100>` が原子色の α を設定し、α < 255 の surface は合成後に背面→前面の 2 パスでブレンド（mol_renderer.drawTransparent）。色付けは α を保つ | — | M11 |
| R6 | 核酸の表現 | **済（2026-12-02）**: 塩基ごとに環の平面に沿った板（cartoon.addBaseSlab、骨格から環の遠端まで、幅は環の 75%）。骨格は従来の筒。フィクスチャ 1BNA とゴールデン bna_cartoon | — | M11 |
| R7 | surface の着色と品質 | **済（2026-12-02）**: 静電・疎水性の着色は `color electrostatic|hydrophobic` が surface にも効く（頂点が原子色を持つ）。スムージングと解析的法線は surface.zig に既にあった。メッシュの頂点色を flat から補間に変え、surface の色境界と cartoon の rainbow が滑らかになった | — | M11 |
| R9 | グロー（発光） | **済（2026-12-02）**: `glow [spec] [0-100|off]` と `set glow <0-3>`。G バッファの法線 α → 半解像度のぼかし 2 回 → 背景に応じたハロー色へのブレンド。リガンドだけ光らせる図に | — | M11 |
| R8 | 図の細部 | **済（2026-12-02）**: `set legend on`（最後の勾配配色の色帯と値、labels.drawHud）、`set scalebar on`（Å のスケールバー）、`setting render.palette okabe-ito|tol`（色覚多様性対応の鎖パレット）。ラベルの縁取りは既存。ラベルの自動回避は見送り | — | M11 |

## ① の追加整備（2026-12-02、6EID の動画作成で詰まった点から）

| # | 課題 | 現状 |
| --- | --- | --- |
| A8 | GUI チャットのシステムプロンプトが古く AGENTS.md と二重管理 | **済**: AGENTS.md をビルド時に埋め込み（guide.zig）、chat のプロンプトと MCP の `instructions` が同じ文面。tools/list に readOnlyHint / destructiveHint |
| A9 | レシピが動く保証がない | **済**: tools/check_recipes.py が AGENTS.md の全レシピを --headless --script で流す。初回で `#` コメントの剥がし方（`#2`・`#7b74f0` を壊す）を発見して修正 |
| A10 | 構図の確認が画像頼み | **済**: check_framing（画面内の原子数、バウンディングボックス、被覆率、中心が見える割合、隠している残基、提案） |
| A11 | 原子レベルのデータが取れない | **済**: get_atoms |
| A12 | 字幕・タイトルが外部ツール頼み | 見送り: 一度 `text` コマンドを入れたが、ラベルのフォントが Latin-1 のみで日本語が出ず、図の注釈は後工程で入れるのが普通なので外した。字幕は ffmpeg drawtext（docs/examples/6eid_movie.sh） |
| A13 | シーンをコマンド列として書き出せない | **済**: セッションのジャーナル（全ソース、undo 反映）から `save x.zmc` / export_script、`open x.zmc` で再生 |
| A14 | GUI 操作をエージェントが知れない | **済**: get_log |
| A15 | 1 行に複数ショットを書けない | **済**: `save` / `movie` は文の直後に描画（engine.flush_hook） |
| A16 | 動画の進捗、途中停止 | **済**: MCP の notifications/progress（`_meta.progressToken`）、`--strict` |
| A17 | MCP が tools だけ | **済**: prompts（5 レシピ）と resources（scene / log / script / view / guide） |
| A18 | render_to_file の結果確認に 1 ターン余計 | **済**: `thumbnail: true` |

見送り: 動画の非同期ジョブ化（GPU はメインスレッドのみ。進捗通知で代替）、表示切替のフェード。

## 着手順

1. R2 線形色空間と R1 shadows の整理（描画の土台。以後の見た目調整が正しく効く）
2. A1 MCP ヘッドレス化と P1 ヘッドレス時の軽量化（同じ作業の表裏）、A4 バッチ実行
3. A2 ツール追加（render_to_file、get_measurements、get_view / set_view）
4. A3 動画（turntable、キーフレーム）
5. R3 出版向け既定と R4 AO / 輪郭の改良
6. R5 透明度、R6 核酸ラダー
7. A5 エージェント向けレシピ文書、P3〜P6 のメモリと計測の細部

マイルストーンの完了条件は docs/SPEC.md §11（M8〜M11）にある。性能の数値は変更のたびに docs/bench.md へ記録する。
