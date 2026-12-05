# テーマ

画面の配色・構造の色分け・フォントは 1 つの JSON ファイルで決まる。組み込みの `dark` と `light` は
[assets/themes/dark.json](../assets/themes/dark.json) / [light.json](../assets/themes/light.json)
（実行ファイルに埋め込み）。自分のテーマは設定ディレクトリの `themes/` フォルダに置く:

- Linux: `~/.config/zigmol/themes/<名前>.json`
- Windows: `%APPDATA%\zigmol\themes\<名前>.json`

フォルダにあるファイルは `setting appearance.theme <名前>`、設定画面の appearance.theme、ヘッダーの
Setting メニューに並ぶ。選択中のテーマのファイルを編集して保存すると、窓は 1 秒以内に追従する
（フォントファイルの差し替えだけは次回起動から）。

## 作り方

1. ヘッダーの Setting > theme > ＋ new theme… で中央のタブにテーマ編集画面が開く。名前を入れ、各色の
   見本をクリックしてピッカーで選ぶ（窓はその場で色が変わる）、フォントのサイズはスライダー、鎖パレットは
   ＋ / − で増減。Save で `themes/<名前>.json` に書かれ、そのテーマに切り替わる（Revert は未保存の変更を捨てる）。
   コマンドなら `theme set <キー> <値>`（例 `theme set ui.accent #5bd1ff`）と `theme save <名前>`（名前省略で
   `custom`）。今のテーマが全キー入りで書かれる。
2. ファイルを編集する。書かなかったキーは `base`（`"dark"` か `"light"`、省略時 dark）の値のまま。
   変えたい色だけ書いた短いファイルでもよい。
3. `theme` で現在のテーマとフォルダ、`theme list` で一覧、`theme reload` で手動再読み込み。

```json
{
  "base": "dark",
  "ui": { "app_bg": "#14243a", "panel_bg": "#0f1c2e", "accent": "#5bd1ff" },
  "structure": { "chains": ["#ff7f50", "#40e0d0", "#ffd700"] },
  "fonts": { "size_ui": 17 }
}
```

色は `#rrggbb`、`#rgb`、または色名（`red`、`cornflowerblue` など `color` コマンドと同じ）。知らないキーや
不正な値は警告をログに出して読み飛ばす（他のキーは効く）。JSON として壊れていると前のテーマのまま。

## `ui` — パネルと文字の色

| キー | 使われる場所 |
| --- | --- |
| `app_bg` | ドックと窓の背景 |
| `panel_bg` | ヘッダー、ドックのヘッダー、タブ列、チャットの発言バブル |
| `field_bg` | 入力欄、コマンドログ、ターミナル、チャットの入力欄 |
| `border` / `border_active` / `border_soft` / `border_mid` | 1 px の境界 / ドラッグ中の仕切り / 行の区切り / カードの枠 |
| `text` / `text_strong` / `text_soft` / `text_muted` / `text_dim` | 文字（通常 / 強調 / 控えめ / 補助 / 無効） |
| `hover_bg` / `row_hover_bg` | ホバー時の背景（メニュー項目 / 行） |
| `chip_on_bg` / `chip_on_border` | 選択中のチップ |
| `field_border` | 入力欄の枠 |
| `btn_hover_bg` / `btn_hover_border` | ボタンのホバー |
| `icon_hover_bg` / `icon_on_bg` | アイコンボタンのホバー / 選択中 |
| `tab_on_bg` | アクティブなタブ（3D ビューにつながる） |
| `swatch_border` | 色見本の枠 |
| `scrollbar` | スクロールバー |
| `accent` / `accent_text` | 強調色（主ボタン、フォルダ名、検索の一致）と その上の文字 |
| `ok_green` / `err_red` / `warn_yellow` | 状態の緑 / 赤 / 黄（接続の点、エラー文、確認待ち） |
| `cmd_green` / `pre_text` | チャットのコマンドカードの文字 |
| `link_blue` | リンク、テキスト選択の背景 |
| `logo_gray` / `logo_ink` | ロゴ |
| `selection` / `selection_text` | UI 側の選択色（配列パネルのマス、ステータスバー）とその上の文字 |
| `helix` / `strand` | 配列パネルの二次構造の背景 |
| `axis_x` / `axis_y` / `axis_z` | 座標軸の三色 |
| `view_text_on_light` | 3D ビューの背景が明るいときにその上に描く文字（スケールバー、読み込みバー） |

## `structure` — 構造の色分け

| キー | 内容 |
| --- | --- |
| `selection` | 3D ビューの選択ハイライト（原子色に混ぜる色） |
| `chains` | `color bychain` の鎖パレット（1〜16 色、鎖の順に巡回）。`setting render.palette` が default のときに使う（okabe-ito / tol は固定） |
| `bfactor` | `color bfactor` の勾配 [低, 中, 高] |
| `hydrophobic` | `color hydrophobic` の勾配 [親水, 中, 疎水] |
| `electrostatic` | `color electrostatic` の勾配 [負, 中, 正] |
| `plddt` | `color plddt` の 4 帯 [> 90, > 70, > 50, それ以下] |

元素色（`color byelement`）と rainbow はテーマに含まれない。3D ビューの背景は `set bg` /
`setting render.background`。

## `fonts` — フォント

| キー | 内容 |
| --- | --- |
| `ui` / `mono` | フォントファイル（.ttf / .otf）のパス。テーマファイルからの相対か絶対。空なら同梱の Noto Sans JP / JetBrains Mono。次回起動から効く。3D ラベルも `ui` のフォントを使う |
| `size_ui` / `size_ui_windows` | UI の基本サイズ（px、Windows は別の値） |
| `size_mono` | 配列パネルなどの等幅 |
| `size_code` | ターミナル、コマンドログ、コマンド入力、チャットのコマンドカード |
| `size_chat` | チャットの本文と入力欄 |
| `size_small` / `size_tooltip` / `size_tiny` | 補助文字 / ツールチップ / 配列の残基番号 |

サイズは 6〜48 px。表示スケール（`appearance.ui_scale` とモニタの倍率）はこの上に掛かる。
