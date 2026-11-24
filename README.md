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
zigmol [file] [--platform any|x11|wayland|win32] [--frames N] [--no-vsync]
       [--size WxH] [--screenshot out.ppm]
```

`--frames` と `--screenshot` はテスト・CI 用（N フレーム描画して最後の画面を PPM に書き出す）。

## 進捗

- [x] M0 基盤: ウィンドウ（GLFW 3.4）、wgpu-native（Vulkan / D3D12）、Dear ImGui、モックどおりの画面枠、CI、GPU層スパイク
- [ ] M1 ビューア核
- [ ] M2 コマンドと選択
- [ ] M3 美しい描画
- [ ] M4 チャットとMCP
- [ ] M5 プラグイン
- [ ] M6 解析と保存
- [ ] M7 トラジェクトリ
