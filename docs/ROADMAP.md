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
| A1 | MCP がヘッドレスで動かない | `zigmol mcp` は起動中のウィンドウへ中継するだけ（src/agent/mcp.zig） | `zigmol mcp --headless`: ウィンドウなしで同じツール表を実行し、描画は --render と同じオフスクリーン経路 | M8 |
| A2 | ツールが 6 個しかない | run_commands / get_scene / query / get_selection / capture_view / get_command_help | render_to_file（パス・サイズ・透過・supersample）、get_measurements（measure / hbonds / contacts / sasa を JSON）、get_view / set_view（カメラの数値の読み書き）、list_tabs / describe_model | M8 |
| A3 | 動画がトラジェクトリ再生だけ | `movie` は frame の連番と ffmpeg の mp4 | turntable、rock、カメラのキーフレーム補間、表示切替のフェード。GIF / APNG は自前で書き ffmpeg なしでも完結 | M9 |
| A4 | バッチ実行の作法が弱い | `--cmd` と `--render` のみ | `--script <file>`、標準入力からのコマンド、失敗時の終了コード、`--json` で結果を出す | M8 |
| A5 | エージェント向け文書がない | docs/commands.md は人間向け | AGENTS.md（または SKILL.md）に典型的な図のレシピ集（結合部位、B-factor 着色、重ね合わせ、配列差） | M9 |
| A6 | 取得元が RCSB だけ | src/io/fetch.zig | AlphaFold DB、PDBe、PubChem（SDF）、取得物のローカルキャッシュ | M9 |
| A7 | 人間側の仕上げ | Windows の文字が小さい、カスタム枠は実機未確認 | 既定フォントを 15 px 相当へ、Windows の文字拡大率を反映、ショートカット一覧 | M8 |

## ② 高速・低メモリで残っているもの

| # | 課題 | 現状 | やること | MS |
| --- | --- | --- | --- | --- |
| P1 | ヘッドレスでも GUI の資源を作る | --render でも ImGui・フォントアトラス（CJK 含む）・後処理パイプラインを作る | 描画だけの経路ではこれらを作らない（A1 と同じ作業の表裏） | M8 |
| P2 | 起動の小物 | CJK フォントの読み込み、後処理パイプラインの事前作成 | CJK を遅延読み込み（−50 ms）、後処理は初回使用時に作成（−30〜50 ms）。アイドル RSS の内訳（フォント・wgpu・WAMR）を測って削る | M8 |
| P3 | 原子あたりのバイト数 | serial u32、bfactor / occupancy f32、hetero bool | serial を捨てる、f16 に落とす、hetero をビットセットに。結合は標準残基のテンプレートで推定を 1/3 に | M10 |
| P4 | 巨大構造の cartoon | 3J3Q の cartoon 生成が約 3 s（読み込みより長い） | 静止時も再生用ワーカー（cartoon_jobs）で 1〜2 フレーム遅れの差し替えにし、残基数に応じた LOD を広げる | M10 |
| P5 | Windows の読み込み | mmap は POSIX のみ | CreateFileMapping で同じ経路に乗せる | M10 |
| P6 | 性能の回帰検知 | CI 停止中、手動で docs/bench.md と見比べる | `zig build bench` の結果を前回値と比較して閾値超えで失敗するスクリプト | M10 |

## ③ 美しい描画で足りないもの

| # | 課題 | 現状 | やること | MS |
| --- | --- | --- | --- | --- |
| R1 | `set shadows` が何もしない | **済（2026-12-02）**: 光源からの正射影シャドウマップ＋3×3 PCF（mol_renderer.drawShadow、post.wgsl） | — | M8 |
| R2 | 色空間が線形でない | **済（2026-12-02）**: sRGB の G バッファで線形光の照明、present で再エンコード。ゴールデン更新済み | — | M8 |
| R3 | 既定が効果オフ | AO・輪郭は `set` か preset 4 で明示的に入れる | 出版向け既定（白背景、弱い AO、細い輪郭、高 supersample）を preset に整え、ヘッドレス描画の既定にする | M9 |
| R4 | AO と輪郭の質 | 単純な SSAO と深度閾値の輪郭 | マルチスケール AO（ChimeraX / Mol* 相当）、法線も見る輪郭 | M9 |
| R5 | 透明度がない | surface は不透明のみ | surface の半透明（順序非依存の透明度、静止画は深度剥離） | M11 |
| R6 | 核酸の表現 | cartoon は C4' を通る筒だけ | 塩基の板（ラダー）、リン酸骨格のリボン | M11 |
| R7 | surface の着色と品質 | 原子色のみ | 静電・疎水性での着色、メッシュのスムージング、法線の品質 | M11 |
| R8 | 図の細部 | なし | bfactor / pLDDT の凡例、スケールバー、ラベルの縁取りと自動回避、色覚多様性に配慮したパレット | M11 |

## 着手順

1. R2 線形色空間と R1 shadows の整理（描画の土台。以後の見た目調整が正しく効く）
2. A1 MCP ヘッドレス化と P1 ヘッドレス時の軽量化（同じ作業の表裏）、A4 バッチ実行
3. A2 ツール追加（render_to_file、get_measurements、get_view / set_view）
4. A3 動画（turntable、キーフレーム）
5. R3 出版向け既定と R4 AO / 輪郭の改良
6. R5 透明度、R6 核酸ラダー
7. A5 エージェント向けレシピ文書、P3〜P6 のメモリと計測の細部

マイルストーンの完了条件は docs/SPEC.md §11（M8〜M11）にある。性能の数値は変更のたびに docs/bench.md へ記録する。
