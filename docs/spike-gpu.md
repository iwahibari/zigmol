# M0 GPU層スパイク: wgpu-native vs sokol_gfx

docs/SPEC.md §3 / §11 の「GPU層のスパイク」の結果。両方とも「ウィンドウを開き、画面をクリアして
present するだけ」の最小プログラム（`bench/spike/`）で、起動時間・常駐メモリ・バイナリサイズを比較した。

- 測定機: Ubuntu 26.04, GNOME (Wayland), Intel Iris Xe (Alder Lake-P), Mesa 26.0, Zig 0.17.1
- ビルド: `zig build spike -Doptimize=ReleaseFast`、ウィンドウ 1280x800、120 フレーム
- 起動時間 = プロセス開始から最初の present まで（/proc の starttime 基準、分解能 10 ms）
- RSS = 最初のフレーム直後の常駐メモリ
- 各 3〜5 回計測の典型値

## 結果

| 構成 | 起動 | RSS | バイナリ（strip後） | 備考 |
| --- | --- | --- | --- | --- |
| sokol_app + sokol_gfx（OpenGL, GLX） | 70 ms | 68 MB | 0.7 MB | vsync 有効だと XWayland 上で swap が永久待ちになるため `vblank_mode=0` で計測 |
| wgpu-native + GLFW（Vulkan）素のまま | 250 ms | 141 MB | 6.4 MB | GLFW が libdecor 経由で GTK を読み込む／wgpu が GL バックエンドも初期化 |
| 〃 libdecor 無効 | 85 ms | 92 MB | 6.4 MB | `--no-libdecor`（GNOME ではウィンドウ装飾が消える） |
| 〃 libdecor 無効 + Vulkan/DX12 バックエンドのみ | 75 ms | 80 MB | 6.4 MB | `WGPUInstanceExtras.backends` で GL を除外（Mesa/EGL スタックを読まない） |
| 〃 さらに Vulkan ICD を Intel だけに限定 | 65 ms | 31 MB | 6.4 MB | `VK_DRIVER_FILES` で lavapipe 等を除外（参考値。ローダが全 ICD を読むと LLVM 43 MB が乗る） |

zigmol 本体（GLFW + wgpu-native + Dear ImGui、画面枠のみ）:

| 構成 | 起動 | RSS | バイナリ（strip後） |
| --- | --- | --- | --- |
| 既定（libdecor 有効） | 240 ms | 137 MB | 9.9 MB |
| `--no-libdecor` | 90 ms | 88 MB | 9.9 MB |
| `--no-libdecor` + Intel ICD のみ | 70 ms | 42 MB | 9.9 MB |

フレーム時間はどちらも vsync で 16 ms（描画負荷ゼロなので差は出ない）。

## 内訳（RSS）

`/proc/<pid>/smaps` の集計:

- libLLVM 43 MB: Vulkan ローダが lavapipe（`lvp_icd.json`）を含む全 ICD を読み込むため。sokol（GL）側も
  Mesa 経由で同じ libLLVM を読む。GPU 層の選択とは無関係に乗る。
- GTK / libdecor 約 45 MB + 150 ms: GLFW の Wayland 装飾プラグイン（libdecor-gtk）。モックはメニューバーに
  自前のウィンドウ操作ボタンを持つので、M2 で自前装飾（CSD）を描いて libdecor を外す前提。
- Mesa GL スタック 約 12 MB: wgpu が GL バックエンドも列挙するため。`backends = Vulkan | DX12` で回避済み
  （src/render/gpu.zig）。
- wgpu-native 自体: ヒープ約 15 MB + コード 4 MB。

## 判断

**wgpu-native を採用する**（SPEC §3 の推奨どおり）。

- 起動・メモリの差は wgpu 自体ではなく周辺（libdecor、GL 列挙、ICD ローダ）に由来し、設定で取り除ける。
  取り除いた状態では起動 65–75 ms、RSS 31–80 MB で、§10 の目標（起動 0.5 秒未満、アイドル 100 MB 未満）に収まる。
- バイナリは 6–10 MB で目標 25 MB の範囲内。
- sokol_gfx は軽いが、コンピュートシェーダが使えず（GL 4.1 相当）、WGSL でシェーダを 1 本に
  できない。XWayland 上の GLX vsync ハングのように GL スタック側の問題も抱える。
- 描画コードは `src/render/gpu.zig` の薄い層の向こうに置いてあり、万一の切り替えは可能。

## 残課題（M1 以降）

- アイドル時の描画抑制は M0 で対応済み（入力・リサイズ・露出のときだけ描画、1 秒ごとの HUD 更新のみ）。
  Wayland で起動後 8 秒放置したときの累積 CPU 時間は 0.97 s → 0.32 s（うち起動分が約 0.25 s）に減った。
- libdecor を外すための自前ウィンドウ装飾（M2、モックのメニューバー右端の最小化／最大化／閉じる）。
- Windows の実機計測（CI の windows-latest で D3D12 を確認）。
