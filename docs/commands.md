# zigmol コマンド一覧

このファイルはコマンドレジストリ（src/cmd/commands.zig）から `zig build docs` で生成する。手で編集しない。

コマンドは「動詞 ＋ 対象指定子 ＋ 引数」の 1 行。指定子を省略すると現在の選択（なければ全体）が対象になる。
`;` で区切って 1 行に複数のコマンドを書ける。GUI 操作はすべてコマンドに変換して実行され、log タブに
`[gui ]` として残る。

## コマンド

| コマンド | 書式 | 働き | Undo |
| --- | --- | --- | --- |
| `open` | `open <file|PDB id>` | Open a structure file (PDB / mmCIF) or fetch a PDB id from RCSB as a new model | — |
| `close` | `close [spec]` | Close models (all when no specifier is given) | — |
| `select` | `select [add|subtract|clear] [spec]` | Replace, extend, reduce or clear the selection shared by the 3D view, the sequence panel and `sel` | ○ |
| `show` | `show [spec] [sticks|spheres|ballstick|lines|cartoon|surface]` | Show atoms in a representation | ○ |
| `hide` | `hide [spec] [repr]` | Hide a representation (all representations when none is given) | ○ |
| `color` | `color [spec] <color|scheme>` | Color atoms with a single color or a scheme | ○ |
| `label` | `label [spec] [residues|atoms|off]` | Show residue or atom labels, or remove labels | ○ |
| `view` | `view [center] [spec]` | Fit the view to atoms, or move the center of rotation to them | ○ |
| `turn` | `turn <x|y|z> [degrees]` | Rotate the view about a screen axis | ○ |
| `zoom` | `zoom <factor>` | Zoom by a factor (> 1 zooms in) | ○ |
| `set` | `set <key> <value>` | Change a view setting for this session (not saved; use `setting` to persist) | ○ |
| `setting` | `setting [key [value]]` | Show or change persistent settings (setting.json); the setting screen issues this command | ○ |
| `preset` | `preset <1-4>` | Apply a display preset (1 cartoon+chain, 2 ligand site, 3 surface+electrostatic, 4 publication); provisional until M3 | ○ |
| `undo` | `undo` | Undo the last command | — |
| `redo` | `redo` | Redo the last undone command | — |
| `help` | `help [command]` | List commands, or show the syntax of one command | — |
| `run` | `run <file>` | Run the commands in a script file, one per line (# starts a comment) | — |
| `quit` | `quit` | Exit zigmol | — |

## 各コマンド

### open

`open <file|PDB id>`

Open a structure file (PDB / mmCIF) or fetch a PDB id from RCSB as a new model

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `file` | path | path or 4-character PDB id |

例:

```
open 1crn
open ./model.cif
```

### close

`close [spec]`

Close models (all when no specifier is given)

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | models to close, e.g. #2 |

例:

```
close
close #2
```

### select

`select [add|subtract|clear] [spec]`

Replace, extend, reduce or clear the selection shared by the 3D view, the sequence panel and `sel`

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `mode`（省略可） | choice: `add` / `subtract` / `clear` | add to / subtract from / clear the selection |
| `spec`（省略可） | spec | atoms to select (reports the current selection when omitted) |

例:

```
select /A:10-50
select add ligand
select clear
```

### show

`show [spec] [sticks|spheres|ballstick|lines|cartoon|surface]`

Show atoms in a representation

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | target (selection or everything when omitted) |
| `repr`（省略可） | repr: `sticks` / `spheres` / `ballstick` / `lines` / `cartoon` / `surface` | representation (default sticks; cartoon arrives in M3, surface in M6) |

例:

```
show ligand sticks
show spheres
```

### hide

`hide [spec] [repr]`

Hide a representation (all representations when none is given)

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | target (selection or everything when omitted) |
| `repr`（省略可） | repr: `sticks` / `spheres` / `ballstick` / `lines` / `cartoon` / `surface` | representation to hide |

例:

```
hide solvent
hide /B spheres
```

### color

`color [spec] <color|scheme>`

Color atoms with a single color or a scheme

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | target (selection or everything when omitted) |
| `color` | color_or_scheme: `bychain` / `byelement` / `byhetero` / `bfactor` / `rainbow` / `hydrophobic` / `electrostatic` | color name, #rrggbb, or a scheme |

例:

```
color /A red
color sel #ffaa00
color bychain
color ligand :< 5 byhetero
```

### label

`label [spec] [residues|atoms|off]`

Show residue or atom labels, or remove labels

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | target (selection or everything when omitted; `label off` alone clears all) |
| `mode`（省略可） | choice: `residues` / `atoms` / `off` | what to label (default residues) |

例:

```
label sel residues
label ligand atoms
label off
```

### view

`view [center] [spec]`

Fit the view to atoms, or move the center of rotation to them

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `center`（省略可） | choice: `center` | only move the target point (keeps the zoom) |
| `spec`（省略可） | spec | atoms to look at (everything when omitted) |

例:

```
view
view ligand
view center #1/A:44@CZ
```

### turn

`turn <x|y|z> [degrees]`

Rotate the view about a screen axis

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `axis` | choice: `x` / `y` / `z` | screen axis |
| `degrees`（省略可） | number | angle (default 90) |

例:

```
turn y 90
turn x -30
```

### zoom

`zoom <factor>`

Zoom by a factor (> 1 zooms in)

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `factor` | number | e.g. 1.5 or 0.5 |

例:

```
zoom 1.5
```

### set

`set <key> <value>`

Change a view setting for this session (not saved; use `setting` to persist)

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `key` | choice: `bg` / `projection` / `outline` / `ao` / `depthcue` / `shadows` / `quality` | see the `set` key table |
| `value` | text | color, on/off, perspective/orthographic, low/medium/high |

例:

```
set bg white
set projection orthographic
set outline on
```

### setting

`setting [key [value]]`

Show or change persistent settings (setting.json); the setting screen issues this command

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `key`（省略可） | setting_key | dotted key, e.g. render.background |
| `value`（省略可） | text | new value (validated against the schema) |

例:

```
setting
setting mouse.zoom_invert on
setting render.background #1a2b3c
```

### preset

`preset <1-4>`

Apply a display preset (1 cartoon+chain, 2 ligand site, 3 surface+electrostatic, 4 publication); provisional until M3

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `number` | choice: `1` / `2` / `3` / `4` | preset number |

例:

```
preset 2
```

### undo

`undo`

Undo the last command

### redo

`redo`

Redo the last undone command

### help

`help [command]`

List commands, or show the syntax of one command

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `command`（省略可） | command | command name |

例:

```
help
help color
```

### run

`run <file>`

Run the commands in a script file, one per line (# starts a comment)

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `file` | path | script path (.zmol) |

例:

```
run setup.zmol
```

### quit

`quit`

Exit zigmol

## 指定子（atom spec）

| 書き方 | 意味 |
| --- | --- |
| `#1`, `#1-3`, `#1,3` | モデル |
| `/A`, `/A,B` | 鎖 |
| `:10-50`, `:HEM`, `:52A`, `:-5-10` | 残基番号の範囲・残基名・挿入コード付き番号（負の番号も可） |
| `@CA`, `@C*` | 原子名（末尾 `*` は前方一致） |
| `#1/A:10-50@CA` | 上記の組み合わせ（大文字小文字は区別しない） |
| `A & B`, `A \| B`, `~A`, `(A)` | 積、和、否定、括弧。空白で並べたものは和 |
| `A :< 5` | A から 5 Å 以内に原子を持つ残基（`@<` 原子、`/<` 鎖、`#<` モデル） |

組み込みキーワード:

| キーワード | 意味 |
| --- | --- |
| `all` | every atom |
| `sel` | the current selection |
| `protein` | standard amino-acid residues |
| `nucleic` | standard nucleotide residues |
| `ligand` | non-polymer residues with more than one atom (not water) |
| `solvent` | water |
| `water` | water |
| `ions` | single-atom non-polymer residues |
| `helix` | residues in a helix |
| `strand` | residues in a β-strand |
| `coil` | polymer residues that are neither helix nor strand |
| `backbone` | polymer backbone atoms (N CA C O / P ... O3') |
| `sidechain` | polymer atoms that are not backbone |
| `hydrogen` | hydrogen atoms |

## 配色スキーム（`color`）

| 名前 | 意味 |
| --- | --- |
| `bychain` | one color per chain from the chain palette |
| `byelement` | element colors (Jmol) |
| `byhetero` | element colors for non-carbon atoms; carbons keep their color |
| `bfactor` | blue → white → red by B-factor (pLDDT for AlphaFold models, M3) |
| `rainbow` | blue → red along each chain |
| `hydrophobic` | Kyte-Doolittle hydrophobicity: blue (hydrophilic) → white → orange |
| `electrostatic` | residue charge: red (−) → white → blue (+); simple approximation |

色は `#rrggbb` / `#rgb` または次の名前: `black`, `white`, `red`, `green`, `blue`, `yellow`, `cyan`, `magenta`, `orange`, `purple`, `pink`, `brown`, `gray`, `grey`, `lightgray`, `darkgray`, `dimgray`, `silver`, `salmon`, `coral`, `tomato`, `orangered`, `crimson`, `firebrick`, `darkred`, `maroon`, `gold`, `goldenrod`, `khaki`, `tan`, `wheat`, `beige`, `ivory`, `lime`, `limegreen`, `chartreuse`, `lightgreen`, `forestgreen`, `seagreen`, `darkgreen`, `olive`, `teal`, `aquamarine`, `turquoise`, `lightblue`, `skyblue`, `deepskyblue`, `dodgerblue`, `cornflowerblue`, `steelblue`, `royalblue`, `navy`, `darkblue`, `slategray`, `indigo`, `violet`, `orchid`, `plum`, `lavender`, `hotpink`, `deeppink`, `lightyellow`, `sandybrown`, `chocolate`, `sienna`

## `set` のキー（セッション限り）

| キー | 値 | 説明 |
| --- | --- | --- |
| `bg` | `<color>` | background color (alias: background) |
| `projection` | `perspective|orthographic` | camera projection |
| `outline` | `on|off` | silhouette outlines（M3 で有効） |
| `ao` | `on|off` | ambient occlusion（M3 で有効） |
| `depthcue` | `on|off` | fade distant atoms toward the background（M3 で有効） |
| `shadows` | `on|off` | shadows（M3 で有効） |
| `quality` | `low|medium|high` | rendering quality（M3 で有効） |

## `setting` のキー（setting.json に保存）

| キー | 型 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `appearance.theme` | `dark` / `light` | `dark` | UI color theme（M3 で有効） |
| `appearance.ui_scale` | float 0.8..1.5 | `1` | UI scale multiplier (on top of the monitor's scale) |
| `render.background` | color | `#000000` | Background color of the 3D view |
| `render.ambient_occlusion` | bool | `true` | Screen-space ambient occlusion（M3 で有効） |
| `render.outline` | bool | `true` | Silhouette outlines（M3 で有効） |
| `render.quality` | `low` / `medium` / `high` | `high` | Rendering quality preset（M3 で有効） |
| `mouse.zoom_invert` | bool | `false` | Invert the wheel zoom direction |
| `agent.provider` | `anthropic` / `openai` | `anthropic` | LLM API provider for the chat tab（M4 で有効） |
| `agent.mcp_enabled` | bool | `true` | Accept connections from `zigmol mcp`（M4 で有効） |
| `startup.preset` | int 1..4 | `1` | Preset applied when a structure is opened（M3 で有効） |
| `terminal.shell` | string | `` | Shell for the terminal tab (empty = OS default)（M6 で有効） |
