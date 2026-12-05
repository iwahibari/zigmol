# zigmol

Zig 製の軽量・高速な分子立体構造ビューアです。

English: [README.md](README.md)

## コンセプト

1. **AI のための構造ビューア。** エージェント（Claude Code、MCP クライアント、スクリプト）が人と同じように操作できます。
   GUI・チャット・MCP サーバーの裏にあるコマンド層はひとつ、図や動画のためのヘッドレスモード、エージェント向けの手引き。
   人も同じビューアを使います。
2. **高速・低メモリ。** 起動は 1 秒未満、240 万原子のカプシドも約 1 秒で表示、待機中は 100 MB 未満、インストーラーは約 5 MB。
3. **きれいな描画。** カートゥーン、分子表面、環境光遮蔽、影、輪郭線、注目部位を光らせるグロー。

## 機能

- PDB / mmCIF / SDF / MOL2 の読み込み。PDB ID（RCSB、PDBe）、AlphaFold モデル、PubChem の化合物を名前で取得
- cartoon・sticks・spheres・ballstick・lines・surface（半透明可）、配色、ラベル、効果
- 選択中心の操作: `select` してから `color` / `show` / `label`
- 解析: 距離・角度、水素結合、接触、重ね合わせ、SASA
- トラジェクトリ（DCD・XTC・NetCDF）の再生
- カメラパス: 回転・ズーム・移動・view を組み合わせた時間付きの区間を積んで動画にする・窓で再生する。カメラ操作はいつも今の構図からなめらかに動く
- 書き出し: 画像、GIF / APNG / MP4 の動画、対話的な HTML、セッション、コマンドスクリプト
- チャット（Claude、OpenAI 互換、GitHub Copilot、Claude Code）とエージェント向け MCP サーバー
- テーマは JSON ファイル（画面の全色・鎖と勾配のパレット・フォント）: dark / light のほか、設定フォルダに置いた自作のもの（[docs/themes.md](docs/themes.md)）
- WASM プラグイン

## インストール

[Releases](https://github.com/iwahibari/zigmol/releases) からダウンロードします。

- **Ubuntu / Debian**: `sudo apt install ./zigmol_0.5.6_amd64.deb`
- **Windows**: `zigmol-0.5.6-setup.exe` を実行（ユーザー単位のインストールで管理者権限は不要。署名なしのため SmartScreen の警告が出ます。「詳細情報」→「実行」）

ソースから作る場合は Zig 0.17.1 で `zig build`、実行ファイルは `zig-out/bin/zigmol` です。

## 使い方

```sh
zigmol 1crn.pdb                 # ファイルを開く（複数なら同じタブに並べて開く）
zigmol 4hhb                     # PDB ID で取得して開く
zigmol af:P69905                # AlphaFold モデル
```

- **マウス**: 左ドラッグで回転、中ドラッグで移動、ホイールでズーム、クリックで選択、ダブルクリックで中心に。
- **view パネル**（左）: 選択、表現の表示・非表示、色、ラベル、効果。
- **コマンド欄**（下）: コマンドを打ちます。Tab で補完、`help` で一覧
  （[docs/commands.md](docs/commands.md)）。クリック操作も含めて `undo` で戻せます。
- **チャット**（右）: 言葉で頼むと、エージェントが同じコマンドを実行します。

```
select /A:10-50          # 鎖 A の 10〜50 残基
color sel red
show ligand sticks
hbonds
save figure.png
```

スクリプトや AI エージェントからはウィンドウなしでも動きます。

```sh
zigmol 4hhb --headless --cmd "preset 2; set shadows on" --render fig.png --size 1600x1200
zigmol mcp --headless                                  # stdio の MCP サーバー
claude mcp add zigmol -- zigmol mcp --headless         # Claude Code に登録
```

エージェント向けの手引きは [AGENTS.md](AGENTS.md)（英語）です。

## ドキュメント

[docs/commands.md](docs/commands.md)（コマンド一覧）· [AGENTS.md](AGENTS.md)（エージェント）·
[docs/plugins.md](docs/plugins.md)（プラグイン）· [docs/themes.md](docs/themes.md)（テーマ）· [docs/SPEC.md](docs/SPEC.md)（仕様）·
[docs/bench.md](docs/bench.md)（ベンチマーク）

## ライセンス

MIT（[LICENSE.md](LICENSE.md)）。依存ライブラリは [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
