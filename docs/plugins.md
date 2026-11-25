# プラグイン（M5）

zigmol のプラグインは **WASM モジュール 1 本 + `plugin.toml`** で、本体が用意したホスト関数
（API v1、インポートモジュール名 `zigmol`）だけを呼べる。プラグインは WAMR のインタプリタで
動き、クラッシュ（trap）や無限ループ（命令数上限）を起こしても本体は落ちない。

## 配置と読み込み

| 場所 | 扱い |
| --- | --- |
| Linux `~/.config/zigmol/plugins/<name>/`、Windows `%APPDATA%\zigmol\plugins\<name>\` | 起動時に自動検出。宣言した権限を plugin タブで **allow** するまで動かない（承認は `plugins.approved` 設定に記憶される） |
| `zigmol --plugin-dir <dir>` | `<dir>/*/plugin.toml` を権限承認済みとして読み込む（スクリプトや CI 用） |
| `plugin load <dir>` | 1 つのプラグインディレクトリを読み込む（承認は plugin タブ か `plugin approve <name>`） |

その他のコマンド: `plugin list` / `plugin rescan` / `plugin reload <name>` / `plugin unload <name>` /
`plugin approve <name>` / `plugin deny <name>`（docs/commands.md）。

### plugin.toml

```toml
name = "contact-map"           # 英数字と - _ のみ。コマンド名などの接頭辞になる
version = "0.1.0"
description = "..."
entry = "plugin.wasm"          # 省略時 plugin.wasm
api = 1                        # ホスト API のバージョン。違うと読み込まない
permissions = ["read_atoms", "write_colors", "add_geometry", "panel", "run_command"]
memory_limit_mb = 64           # 線形メモリの上限（省略時 64）
```

| 権限 | 使えるホスト関数 |
| --- | --- |
| `read_atoms` | `zm_atom_count` `zm_residue_count` `zm_read_coords` `zm_read_atom_info` `zm_read_selection` |
| `write_colors` | `zm_write_colors` |
| `write_selection` | `zm_write_selection` |
| `run_command` | `zm_run_command` |
| `add_geometry` | `zm_add_geometry` `zm_clear_geometry` |
| `panel` | `zm_panel_*` |
| `file` / `network` | v1 では提供しない（宣言しても使えない） |

`zm_log` `zm_register_command` `zm_api_version` は権限なしで使える。権限のない関数は -1 を返し、log に理由が出る。

## プラグイン側の約束（エクスポート）

| エクスポート | 役割 |
| --- | --- |
| `i32 zm_init()` | 読み込み直後に 1 回。コマンド登録とパネル構築をここで行う |
| `i32 zm_run(i32 cmd, const u8* args, i32 len)` | `zm_register_command` で登録したコマンドが実行されたとき。`cmd` は登録時に返った番号、`args` は引数文字列 |
| `i32 zm_event(i32 id, f32 value)` | パネルのボタン（value 0）やスライダー（value = 値）が操作されたとき（任意） |

登録したコマンドは `help` の末尾に並び、command タブ・チャット・MCP から同じように使える（undo はできない）。
プラグインのコードは **専用ワーカースレッド** で動き、ホスト関数はメインスレッドに橋渡しされてから
シーンに触るので、描画を止めない。1 回の呼び出しは 20 億命令で打ち切られる。

## ホスト API v1

ポインタ引数は WAMR が境界検査する。バッファ長はバイト数で渡し、戻り値は書き込んだ要素数（エラーは -1）。

| 関数 | 内容 |
| --- | --- |
| `zm_log(level, msg, len)` | log タブへ出力（0 info / 1 warn / 2 error） |
| `zm_register_command(name, nlen, desc, dlen) -> idx` | コマンド登録。既存コマンドと同名は不可 |
| `zm_api_version() -> 1` | |
| `zm_atom_count()` / `zm_residue_count()` | モデル #1 の原子数・残基数 |
| `zm_read_coords(f32* out, cap_bytes) -> n` | x,y,z を原子順に |
| `zm_read_atom_info(field, out, cap_bytes) -> n` | 0 element(u8) 1 residue_index(u32) 2 chain_index(u32) 3 bfactor(f32) 4 residue_seq(i32) 5 hetero(u8) 6 atom_name([4]u8) 7 residue_name([6]u8) 8 secondary_structure(u8: 0 coil 1 helix 2 strand) |
| `zm_read_selection(u8* out, cap) -> n` | 原子ごとに 0/1 |
| `zm_write_colors(u32* rgba, cap_bytes) -> n` | 原子色を 0xAABBGGRR（リトルエンディアン RGBA）で |
| `zm_write_selection(u8* flags, cap) -> n` | 選択を置き換える |
| `zm_run_command(cmd, len) -> count` | zigmol のコマンドを実行（log には `[plug]` として残る） |
| `zm_add_geometry(kind, f32* data, cap_bytes, rgba) -> n` | 0 lines（x0 y0 z0 x1 y1 z1 …）1 spheres（x y z r …）2 triangles（9 floats …）。G バッファに描かれるので AO・輪郭線が効く |
| `zm_clear_geometry()` | そのプラグインの追加ジオメトリを消す |
| `zm_panel_clear()` `zm_panel_label(text,len)` `zm_panel_button(id,text,len)` `zm_panel_slider(id,text,len,min,max,value)` `zm_panel_table(text,len)` | plugin タブのパネル（表は行 `\n`・列 `\t` 区切り） |

## SDK とサンプル

- Zig: `sdk/zig/zigmol.zig`（extern 宣言とスライス版ヘルパー）。`wasm32-freestanding` でビルドし、
  エントリなし・`rdynamic` でエクスポートする（build.zig の `plugins` ステップ参照）。
- C: `sdk/c/zigmol.h`。`clang --target=wasm32 -nostdlib -Wl,--no-entry -Wl,--export=zm_init -Wl,--export=zm_run`。
- サンプル（`zig build plugins` → `zig-out/plugins/`）
  - `plugins/hello`: `hello` コマンド、ボタン・スライダー・表のパネル、`hello crash`（trap）と `hello hang`（命令数上限）でサンドボックスを確認できる
  - `plugins/contact-map`: `contactmap [cutoff]` が CA 間距離で残基を青→赤に塗り、接触線を描く。スライダーで再計算

試す:

```sh
zig build && zig build plugins
zigmol tests/fixtures/1crn.pdb --plugin-dir zig-out/plugins --cmd "contactmap 8; hello crash"
```

`ZIGMOL_PLUGIN_LOG=warning|verbose` で WAMR 自身のログを増やせる。
