# ベンチマーク

## cartoon の分割数を上げた後（2026-11-28）

- 断面頂点を曲率で配り、既定を残基あたり 16 サンプル × 32 頂点にした（2,000 残基以下。以前は 10 × 24）。
  同じ機械で変更前→後: 1CRN 34→24 ms / 2,013→1,666 fps、4HHB 70→92 ms / 1,180→700 fps、
  1AON 179→166 ms / 381→358 fps（段階が変わらない）、3J3Q 3.18→2.98 s / 42.5→41.6 fps。
  2,000 残基以下では cartoon の頂点数が約 2.1 倍になり、4HHB の描画が目に見えて重くなるがまだ数百 fps。RSS はほぼ同じ。

## M6 時点の補足

- 解析・surface・セッション・terminal を足した後の再計測。同じ負荷状態で M5 のコミットと交互に測ると
  1CRN 1,020〜1,130 fps / 1AON 266〜288 fps の範囲で両者が入れ替わり、描画コストの差はノイズ以下
  （計測機は別プロセスの負荷で ±10% ほど揺れる。`zig build bench` 一式は 1CRN 924 fps / 4HHB 569 / 1AON 243 / 3J3Q 28.7 fps、
  3J3Q の parse が M5 の 1,888 ms → 2,198 ms と CPU のみの処理も遅くなっていたので、この回は機械側が遅い）。
- surface（ガウス密度 + surface nets、ワーカースレッド）: 1CRN 18.8k 頂点 0.19 秒、5F2B 46k 頂点 0.3 秒、
  1AON 478k 頂点 2.3 秒（格子 0.7 Å）。生成中も描画は止まらない。
- 計測の破線と値ラベルは三角形メッシュ 1 本と SDF ラベル 1 セットにまとめてアップロードされ、無ければコストはゼロ。
- terminal タブはシェルを起動するまでプロセスもメモリも使わない。読み取りスレッドは出力があるときだけ起きる。

## M5 時点の補足

- プラグイン層（WAMR ランタイム初期化、オーバーレイ用パイプライン 1 本）を足した後の再計測。描画・読み込みは M4 と同じ
  （1CRN 29 ms / 1,352 fps、4HHB 60 ms / 774 fps、1AON 185 ms / 326 fps、3J3Q 2.9 s / 32.8 fps）。
  RSS は 1CRN で 96 MB（M4: 92 MB、WAMR の静的リンク分）。プラグインのジオメトリは三角形メッシュとして
  1 回アップロードされ、無ければ描画コストはゼロ。
- プラグインの 1 呼び出しは 20 億命令で打ち切られ、無限ループは約 7 秒（Debug ビルド）で `instruction limit exceeded` になる。

## M4 時点の補足

- リリースビルド（`-Doptimize=ReleaseFast`）はデバッグ情報を落とすようにし、配布物は 10.9 MB（M3 まで 31.6 MB）。
- 日本語表示のためシステムの Noto Sans CJK（約 20 MB の .ttc）を ImGui に合成する。ファイルは読み込まず mmap するので
  RSS 増は約 2 MB（読み込むと +40 MB）。起動は約 70 ms 増える（`ZIGMOL_NO_CJK=1` で無効化、1AON で 350 → 280 ms）。
- IPC（`zigmol mcp` 用のソケット待受）とチャットはアイドル時にメモリも CPU も使わない。空シーンの RSS は 90 MB、
  1AON 表示で 98 MB。

## M3 時点（G バッファ＋SSAO＋輪郭線＋FXAA あり、quality high）

`zig build bench -Doptimize=ReleaseFast`、同じ測定機（Intel Iris Xe 内蔵GPU）、3D ビュー約 740x740 px。
M3 で描画は「ジオメトリ → AO（16 サンプル）→ ブラー → 合成 → FXAA」の 5 パスになった。

| 構造 | 原子数 | open→frame | 既定表示（cartoon） | sticks | spheres | lines | RSS |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1CRN | 327 | 30 ms | 1,375 fps | — | — | — | 92 MB |
| 4HHB | 4,779 | 54 ms | 766 fps | — | — | — | 92 MB |
| 1AON | 58,870 | 194 ms | 320 fps（quality low: 492） | 276 fps | 208 fps | — | 95 MB |
| 3J3Q | 2,440,800 | 2,859 ms | — | — | — | 32.7 fps | 244 MB |

- open→frame の増分（1AON 90 → 194 ms）はカートゥーンのメッシュ生成（約 7,300 残基、残基あたり 6 サンプル × 16 頂点、小さい構造は 10 × 24）で、
  現状はメインスレッドで同期生成している（SPEC §10 のワーカースレッド化は M7 までの課題）。
- 後処理（AO＋輪郭線＋FXAA）のコストは 1AON spheres で 329 → 208 fps、sticks で 375 → 276 fps。
  `set quality low` で後処理を切ると M1 相当に戻る。
- 3J3Q（244 万原子、lines）は 34 → 32.7 fps で、後処理は解像度依存のため大規模構造ではほぼ無視できる。

## M1 時点（後処理なし。M2 のコマンド層追加後も 1AON 377 fps / 4HHB 1,626 fps で変化なし）

`zig build bench -Doptimize=ReleaseFast` の結果。各構造を `zigmol <id> --bench --no-libdecor` で開き、
300 フレーム回転させて計測した（vsync なし）。数値は docs/SPEC.md §10 の目標と比較するための実測値。

- 測定機: Ubuntu 26.04, GNOME (Wayland), Intel Iris Xe (Alder Lake-P, 内蔵GPU), 16 コア, Mesa 26.0
- ウィンドウ 1280x800、3D ビュー約 740x740 px
- 起動 = プロセス開始から最初のフレームまで（ファイル読み込みを含む）
- open→frame = ファイル読み込み開始から最初のフレームまで（読み込み＋パース＋結合推定＋GPU 転送）

## 読み込み

| 構造 | 原子数 | ファイル | 読み込み | パース | 結合推定 | GPU転送 | open→frame | RSS |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1CRN（クランビン） | 327 | 70 KB cif | 0 ms | 0.5 ms | 0.1 ms | 0.4 ms | 22 ms | 93 MB |
| 4HHB（ヘモグロビン） | 4,779 | 770 KB cif | 0.3 ms | 6.6 ms | 1.3 ms | 0.4 ms | 30 ms | 93 MB |
| 1AON（GroEL-GroES） | 58,870 | 6.3 MB cif | 2.5 ms | 48 ms | 17 ms | 0.9 ms | 90 ms | 98 MB |
| 3J3Q（HIV-1 カプシド） | 2,440,800 | 242 MB cif | 80 ms | 1,834 ms | 785 ms | 39 ms | 2,787 ms | 249 MB |

- mmCIF パーサは約 130 MB/s（1.3M 原子/s）。目標「10 万原子を 0.5 秒未満で表示」は 1AON（5.9 万原子、90 ms）
  からの外挿で約 150 ms と、余裕を持って満たす。
- 3J3Q は 244 万原子で 2.8 秒。パースと結合推定は単一スレッドなので、M7 までに並列化の余地がある。
- RSS は Vulkan ローダが全 ICD を読む分（約 45 MB、docs/spike-gpu.md）を含む。3J3Q（244 万原子）で 249 MB。
  目標「10 万原子で 200 MB 未満」は 1AON の 98 MB から満たす。

## 描画（回転中の平均フレーム時間、内蔵GPU）

| 構造 | 原子数 | sticks | spheres | lines |
| --- | --- | --- | --- | --- |
| 1CRN | 327 | 0.28 ms (3,570 fps) | — | — |
| 4HHB | 4,779 | 0.58 ms (1,725 fps) | — | — |
| 1AON | 58,870 | 2.6 ms (375 fps) | 3.0 ms (329 fps) | — |
| 3J3Q | 2,440,800 | 91 ms (11 fps) | 63 ms (16 fps) | 29 ms (34 fps) |

- 目標「10 万原子を内蔵GPUで 60 fps」: 1AON（5.9 万原子）で 329〜375 fps なので 10 万原子でも余裕がある。
- 目標「100 万原子を単体GPUで 60 fps」: 単体GPUは未測定。内蔵GPUでは 244 万原子の spheres が 16 fps
  （100 万原子換算で約 40 fps 相当）。M3 の描画最適化（視錐台カリング、LOD、インポスターの画面占有削減）で詰める。
- アイドル時（操作なし）は再描画しないため GPU/CPU 使用率はほぼゼロ（M0 で計測済み）。

## 再現

```sh
zig build bench -Doptimize=ReleaseFast                     # 4 構造を順に計測
zig-out/bin/zigmol 1aon --bench --no-libdecor --repr spheres  # 個別
```
