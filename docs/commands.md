# zigmol コマンド一覧

このファイルはコマンドレジストリ（src/cmd/commands.zig）から `zig build docs` で生成する。手で編集しない。

コマンドは「動詞 ＋ 対象指定子 ＋ 引数」の 1 行。指定子を省略すると現在の選択（なければ全体）が対象になる。
`;` で区切って 1 行に複数のコマンドを書ける。GUI 操作はすべてコマンドに変換して実行され、log タブに
`[gui ]` として残る。

## コマンド

| コマンド | 書式 | 働き | Undo |
| --- | --- | --- | --- |
| `open` | `open <file|PDB id|pdbe:ID|AF-ACC-F1|af:ACC|pubchem:NAME|CID|session.zms|script.zmc>` | Open a structure file (PDB / mmCIF / SDF / MOL2), or fetch one: a PDB id (RCSB, or pdbe:ID), an AlphaFold model (AF-P69905-F1 or af:P69905), or a PubChem compound (pubchem:aspirin, pubchem:2244) as a new model | — |
| `close` | `close [spec]` | Close models (all when no specifier is given) | — |
| `select` | `select [add|subtract|clear] [spec]` | Replace, extend, reduce or clear the selection shared by the 3D view, the sequence panel and `sel` | ○ |
| `show` | `show [spec] [sticks|spheres|ballstick|lines|cartoon|surface]` | Show atoms in a representation | ○ |
| `hide` | `hide [spec] [repr|atoms]` | Hide a representation (all representations when none is given) | ○ |
| `color` | `color [spec] <color|scheme|auto> [atom|cartoon|surface|labels]` | Color atoms with a single color or a scheme, for every representation or one of them | ○ |
| `glow` | `glow [spec] [<0-100>|off] [atom|cartoon|surface]` | Make atoms glow with a soft halo (figures: highlight a ligand or a site); `glow off` clears it | ○ |
| `outline` | `outline [spec] [on|off|<0-100>] [atom|cartoon|surface]` | Draw a silhouette around atoms of one representation while `set outline` is off; `outline off` clears it | ○ |
| `transparency` | `transparency [spec] <percent> [surface|cartoon|atom]` | Make a representation of atoms see-through (0 = opaque, 100 = invisible); colors keep it | ○ |
| `renumber` | `renumber <spec> <+n|-n|start N>` | Shift the residue numbers of the chains touched by spec (+n / -n), or start them at N | ○ |
| `label` | `label [spec] [residues|atoms|off|text <string>]` | Show residue or atom labels, or remove labels | ○ |
| `view` | `view [center] [spec]` | Fit the view to atoms, or move the center of rotation to them | ○ |
| `turn` | `turn <x|y|z> [degrees]` | Rotate the view about a screen axis | ○ |
| `camera` | `camera [target X Y Z] [distance D] [rotation X Y Z W] [fov DEG] | camera path <moves…> [over SEC] [linear] | camera path play|list|clear | camera keyframe add|clear|list` | Print or set the camera numerically, or build a camera path: timed segments of combined moves (turn, zoom, move, view, numeric camera) for `movie … path` and `camera path play` | ○ |
| `move` | `move <x|y|z> <angstroms>` | Slide the camera along a screen axis by a distance in Å (x right, y up, z toward the viewer); the structure appears to move the other way | ○ |
| `zoom` | `zoom <factor>` | Zoom by a factor (> 1 zooms in) | ○ |
| `set` | `set <key> <value>` | Change a view setting for this session (not saved; use `setting` to persist) | ○ |
| `theme` | `theme [list | save [name] | reload | set <key> <value>]` | Themes: every UI color, the structure palettes and the fonts as a JSON file; show the current one, list them, save the current theme as a file to edit, or reload it | — |
| `setting` | `setting [key [value]]` | Show or change persistent settings (setting.json); the setting screen issues this command | ○ |
| `preset` | `preset <1-4>` | Apply a display preset: 1 cartoon + chain colors, 2 ligand site, 3 surface + electrostatic, 4 publication figure | ○ |
| `save` | `save <file.png|.html|.zms|.zmc> [width W] [height H] [transparent] [supersample N]` | Save the 3D view as an image (.png or .ppm) at any size, as an interactive web page (.html), the session (.zms), or the commands that built the scene as a script (.zmc) | — |
| `frame` | `frame [<n>|first|last|next|prev]` | Show a trajectory frame (1-based), or step through the frames | — |
| `play` | `play [fps N] [loop on|off] [interpolate on|off] | play stop | play toggle` | Play the trajectory (frames per second, looping, interpolation), or stop | — |
| `movie` | `movie <out.gif|out.apng|out.mp4|dir> [turntable [DEG]] [rock [DEG]] [path] [frames N] [from A] [to B] [step S] [fps F] [width W] [height H]` | Render an animation: trajectory frames and/or a camera move (turntable, rock, or the camera path built with `camera path …`) to a .gif, .apng (no external tools), .mp4 (needs ffmpeg) or numbered PNGs | — |
| `undo` | `undo` | Undo the last command | — |
| `redo` | `redo` | Redo the last undone command | — |
| `help` | `help [command]` | List commands, or show the syntax of one command | — |
| `run` | `run <file>` | Run the commands in a script file, one per line (# starts a comment) | — |
| `measure` | `measure distance|angle|dihedral <spec> | measure sasa [spec] | measure clear | measure list` | Measure a distance, angle or dihedral between atoms, per-residue SASA, or clear measurements | — |
| `hbonds` | `hbonds [spec] [cutoff <Å>] | hbonds clear` | Find hydrogen bonds (N/O donor–acceptor pairs) and draw them as dashes | — |
| `contacts` | `contacts [spec] [cutoff <Å>]` | List residues in contact with the given atoms (closest atom pair per residue pair) | — |
| `align` | `align <model> [to] <reference>` | Superpose a model onto a reference model by CA atoms (Kabsch) and report the RMSD | ○ |
| `chat` | `chat login [key] | chat code <code> | chat logout | chat status | chat cancel` | Chat tab account: log in (Claude subscription / GitHub Copilot / API key), log out, or show the status | — |
| `plugin` | `plugin list | plugin rescan | plugin load <dir> | plugin unload <name> | plugin reload <name> | plugin approve <name> | plugin deny <name>` | List, load, unload, reload, approve or deny WASM plugins | — |
| `tab` | `tab <n> | tab new | tab close [n] | tab rename [n] <name>` | Tabs are independent sessions (structures, camera, selection, undo, results); switch, open, close or rename one | — |
| `reload` | `reload` | Re-read every open file of this tab from disk, keeping the style, selection, camera, measurements and labels where the atom count still matches | — |
| `quit` | `quit` | Exit zigmol | — |

## 各コマンド

### open

`open <file|PDB id|pdbe:ID|AF-ACC-F1|af:ACC|pubchem:NAME|CID|session.zms|script.zmc>`

Open a structure file (PDB / mmCIF / SDF / MOL2), or fetch one: a PDB id (RCSB, or pdbe:ID), an AlphaFold model (AF-P69905-F1 or af:P69905), or a PubChem compound (pubchem:aspirin, pubchem:2244) as a new model

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `file` | path | path, 4-character PDB id, pdbe:ID, AlphaFold accession (AF-…-F1 / af:…) or pubchem:name|cid; downloads are cached in ~/.cache/zigmol/pdb. A .zms session or a .zmc script (saved with `save`) is replayed |

例:

```
open 1crn
open ./model.cif
open af:P69905
open pubchem:aspirin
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
| `repr`（省略可） | repr: `sticks` / `spheres` / `ballstick` / `lines` / `cartoon` / `surface` | representation (default sticks) |

例:

```
show ligand sticks
show spheres
```

### hide

`hide [spec] [repr|atoms]`

Hide a representation (all representations when none is given)

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | target (selection or everything when omitted) |
| `repr`（省略可） | repr: `sticks` / `spheres` / `ballstick` / `lines` / `cartoon` / `surface` | representation to hide; `atoms` = every atom style (sticks, spheres, ballstick, lines) at once |

例:

```
hide solvent
hide /B spheres
hide sel atoms
```

### color

`color [spec] <color|scheme|auto> [atom|cartoon|surface|labels]`

Color atoms with a single color or a scheme, for every representation or one of them

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | target (selection or everything when omitted) |
| `color` | color_or_scheme: `bychain` / `byelement` / `byhetero` / `bfactor` / `rainbow` / `hydrophobic` / `electrostatic` / `plddt` | color name, #rrggbb (#rrggbbaa sets the transparency too), a scheme, or `auto` (a layer follows the atom colors again; labels: text color from the background) |
| `layer`（省略可） | choice: `atom` / `cartoon` / `surface` / `labels` | which representation's colors: atom (spheres, sticks, ball & stick, lines), cartoon, surface or labels. Omitted: atom, cartoon and surface (labels keep theirs) |

例:

```
color /A red
color sel #ffaa00
color bychain
color ligand :< 5 byhetero
color protein lightgray cartoon
color sel white labels
```

### glow

`glow [spec] [<0-100>|off] [atom|cartoon|surface]`

Make atoms glow with a soft halo (figures: highlight a ligand or a site); `glow off` clears it

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | atoms (default: the selection, else all) |
| `strength`（省略可） | text | 0-100 (default 100) or off; `set glow <factor>` scales the halo |
| `layer`（省略可） | choice: `atom` / `cartoon` / `surface` | the representation that glows (default: atoms, plus the cartoon / surface layers that already glow on their own) |

例:

```
glow ligand
glow /A:50-60 60
glow off
glow sel cartoon
glow sel 40 surface
glow off cartoon
```

### outline

`outline [spec] [on|off|<0-100>] [atom|cartoon|surface]`

Draw a silhouette around atoms of one representation while `set outline` is off; `outline off` clears it

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | atoms (default: the selection, else all) |
| `strength`（省略可） | text | on (default), off or 0-100 (line darkness); `set outline on` outlines everything |
| `layer`（省略可） | choice: `atom` / `cartoon` / `surface` | the representation outlined (default: atoms, plus the cartoon / surface layers that already have their own) |

例:

```
outline ligand
outline sel on cartoon
outline protein 50 surface
outline off
outline off cartoon
```

### transparency

`transparency [spec] <percent> [surface|cartoon|atom]`

Make a representation of atoms see-through (0 = opaque, 100 = invisible); colors keep it

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | atoms (default: the selection, else all) |
| `percent` | number | 0-100 |
| `layer`（省略可） | choice: `surface` / `cartoon` / `atom` | which representation (default surface); atom = spheres, sticks and ball & stick |

例:

```
show surface; transparency 60
transparency /A 50
transparency ligand :< 5 70 cartoon
transparency 0
```

### renumber

`renumber <spec> <+n|-n|start N>`

Shift the residue numbers of the chains touched by spec (+n / -n), or start them at N

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec` | spec | atoms whose chains are renumbered (whole chains) |
| `how` | text | +n or -n to shift, or 'start N' to make the first residue N |

例:

```
renumber /A +10
renumber #1 -1
renumber /B start 1
```

### label

`label [spec] [residues|atoms|off|text <string>]`

Show residue or atom labels, or remove labels

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | target (selection or everything when omitted; `label off` alone clears all, text labels included) |
| `mode`（省略可） | choice: `residues` / `atoms` / `off` / `text` | what to label (default residues); `text` places the rest of the line at the target's center |

例:

```
label sel residues
label ligand atoms
label off
label ligand text "heme"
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

### camera

`camera [target X Y Z] [distance D] [rotation X Y Z W] [fov DEG] | camera path <moves…> [over SEC] [linear] | camera path play|list|clear | camera keyframe add|clear|list`

Print or set the camera numerically, or build a camera path: timed segments of combined moves (turn, zoom, move, view, numeric camera) for `movie … path` and `camera path play`

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `key`（省略可） | choice: `target` / `distance` / `rotation` / `fov` / `path` / `keyframe` | what to set (repeatable); with no arguments the current values are printed in the same form. `path` appends one segment: any of turn <x|y|z> DEG, zoom F, move <x|y|z> Å, view [center] [spec], here, target/distance/rotation/fov …, hold, then over SEC (default 2; 0 = jump) and linear (default eased). The moves of one segment happen together, from where the previous segment ended; `play` previews the path in the window, `list` / `clear` manage it. keyframe add = `path here` |
| `value`（省略可） | number | numbers for that key: 3 for target (Å), 1 for distance (Å), 4 for rotation (x y z w), 1 for fov (degrees) |

例:

```
camera
camera target 10.5 3.2 -4.0 distance 60
camera rotation 0 0.7071 0 0.7071 fov 30
camera path clear; camera path turn y 360 over 6 linear
camera path view ligand zoom 1.3 over 3
camera path turn x 20 move x 5 over 2; camera path hold over 1
camera path play
camera keyframe add
```

### move

`move <x|y|z> <angstroms>`

Slide the camera along a screen axis by a distance in Å (x right, y up, z toward the viewer); the structure appears to move the other way

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `axis` | choice: `x` / `y` / `z` | screen axis |
| `distance` | number | Å (negative for the other way) |

例:

```
move x 5
move y -3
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
| `key` | choice: `bg` / `projection` / `outline` / `ao` / `depthcue` / `shadows` / `legend` / `scalebar` / `glow` / `quality` / `lighting` / `cartoon` | see the `set` key table |
| `value` | text | color, on/off, perspective/orthographic, low/medium/high, full/soft/flat; ao: strength|radius <value>; outline: width|color <value>; depthcue / shadows: strength <value>; cartoon: xsection|width|thickness|pipe|trace <value> |

例:

```
set bg white
set projection orthographic
set outline on
set outline width 2
set outline color #404040
set ao strength 1.5
set depthcue strength 0.8
set cartoon xsection barbell
set cartoon width 1.3
set cartoon trace off
```

### theme

`theme [list | save [name] | reload | set <key> <value>]`

Themes: every UI color, the structure palettes and the fonts as a JSON file; show the current one, list them, save the current theme as a file to edit, or reload it

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `action`（省略可） | choice: `list` / `save` / `reload` / `set` | list the built-in and custom themes; save writes <config dir>/themes/<name>.json from the current theme and switches to it (the window follows edits to the file); reload re-reads the current file (a built-in drops unsaved edits); set changes one value in memory until save (the theme editor uses it) |
| `name`（省略可） | text | file name for save (letters, digits, - and _; default: the current custom theme, else `custom`); for set: the key (ui.<color>, structure.selection, structure.chains, structure.chains.<i>, structure.<bfactor|hydrophobic|electrostatic|plddt>.<i>, fonts.size_*, fonts.ui|mono) then the value |

例:

```
theme
theme list
theme set ui.accent #5bd1ff
theme set structure.chains "#ff7f50 #40e0d0 #ffd700"
theme save my-theme
theme reload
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

Apply a display preset: 1 cartoon + chain colors, 2 ligand site, 3 surface + electrostatic, 4 publication figure

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `number` | choice: `1` / `2` / `3` / `4` | preset number |

例:

```
preset 2
```

### save

`save <file.png|.html|.zms|.zmc> [width W] [height H] [transparent] [supersample N]`

Save the 3D view as an image (.png or .ppm) at any size, as an interactive web page (.html), the session (.zms), or the commands that built the scene as a script (.zmc)

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `file` | path | output path (.png, .ppm, .html, .zms, or .zmc = replayable command script with the exact camera at the end) |
| `width`（省略可） | number | image width in pixels (default: the view's size) |
| `height`（省略可） | number | image height (default: keeps the view's aspect) |
| `transparent`（省略可） | choice: `transparent` | transparent background (PNG) |
| `supersample`（省略可） | number | render at N× and downsample (1-4, default 1) |

例:

```
save figure.png width 3000 transparent
save view.png supersample 2
save view.html
save figure.zmc
```

### frame

`frame [<n>|first|last|next|prev]`

Show a trajectory frame (1-based), or step through the frames

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `which`（省略可） | text | frame number (1-based) or first / last / next / prev; nothing reports the current frame |

例:

```
frame 120
frame next
frame last
```

### play

`play [fps N] [loop on|off] [interpolate on|off] | play stop | play toggle`

Play the trajectory (frames per second, looping, interpolation), or stop

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `options`（省略可） | text | fps N, loop on|off, interpolate on|off; or stop / toggle |

例:

```
play
play fps 10 loop off
play interpolate on
play stop
```

### movie

`movie <out.gif|out.apng|out.mp4|dir> [turntable [DEG]] [rock [DEG]] [path] [frames N] [from A] [to B] [step S] [fps F] [width W] [height H]`

Render an animation: trajectory frames and/or a camera move (turntable, rock, or the camera path built with `camera path …`) to a .gif, .apng (no external tools), .mp4 (needs ffmpeg) or numbered PNGs

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `out` | path | output: .gif or .apng (built in), .mp4 (ffmpeg), or a directory for frame_0001.png … |
| `options`（省略可） | text | turntable [degrees, default 360] rotates about the screen's vertical axis; rock [degrees, default 30] swings back and forth; path plays the camera path from the current camera (its duration × fps frames; `keyframes` is the same); frames N overrides the count (default 72 / 48); from / to / step play trajectory frames (1-based); fps (default 30); width / height |

例:

```
movie turn.gif turntable
movie rock.apng rock 40 frames 60
camera path view ligand zoom 1.4 over 3; camera path turn y 180 over 4; movie fly.mp4 path fps 30 width 1280
movie run.mp4 from 1 to 100 step 2
movie frames/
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

### measure

`measure distance|angle|dihedral <spec> | measure sasa [spec] | measure clear | measure list`

Measure a distance, angle or dihedral between atoms, per-residue SASA, or clear measurements

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `what` | choice: `distance` / `angle` / `dihedral` / `sasa` / `clear` / `list` | distance needs 2 atoms, angle 3, dihedral 4 (use @ specifiers); sasa reports Å² per residue |
| `spec`（省略可） | spec | atoms (the selection when omitted) |

例:

```
measure distance :10@CA | :20@CA
measure angle sel
measure sasa ligand
measure clear
```

### hbonds

`hbonds [spec] [cutoff <Å>] | hbonds clear`

Find hydrogen bonds (N/O donor–acceptor pairs) and draw them as dashes

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | atoms involved (the selection, or everything when nothing is selected) |
| `cutoff`（省略可） | number | donor–acceptor distance limit in Å (default 3.5) |

例:

```
hbonds
hbonds ligand cutoff 3.3
hbonds clear
```

### contacts

`contacts [spec] [cutoff <Å>]`

List residues in contact with the given atoms (closest atom pair per residue pair)

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `spec`（省略可） | spec | atoms to look around (the selection, or everything when nothing is selected) |
| `cutoff`（省略可） | number | atom–atom distance limit in Å (default 4.0) |

例:

```
contacts ligand
contacts /A:50 cutoff 5
```

### align

`align <model> [to] <reference>`

Superpose a model onto a reference model by CA atoms (Kabsch) and report the RMSD

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `model` | spec | the model that moves, e.g. #2 |
| `reference` | spec | the model that stays, e.g. #1 |

例:

```
align #2 #1
align #2 to #1
```

### chat

`chat login [key] | chat code <code> | chat logout | chat status | chat cancel`

Chat tab account: log in (Claude subscription / GitHub Copilot / API key), log out, or show the status

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `what` | choice: `login` / `code` / `logout` / `status` / `cancel` | login starts the provider's login (an API key may follow for anthropic/openai); code pastes the browser's code into a Claude login; cancel stops a login in progress |

例:

```
chat status
chat login
chat logout
```

### plugin

`plugin list | plugin rescan | plugin load <dir> | plugin unload <name> | plugin reload <name> | plugin approve <name> | plugin deny <name>`

List, load, unload, reload, approve or deny WASM plugins

### tab

`tab <n> | tab new | tab close [n] | tab rename [n] <name>`

Tabs are independent sessions (structures, camera, selection, undo, results); switch, open, close or rename one

| 引数 | 種類 | 説明 |
| --- | --- | --- |
| `what`（省略可） | choice: `new` / `close` / `rename` | new opens an empty tab and switches to it; close closes tab n (the current one without n); rename sets the title of tab n (the current one without n; an empty name restores the file name); a number alone switches |
| `n`（省略可） | number | tab number, 1-based, as shown in the tab strip |
| `name`（省略可） | text | the title shown in the tab strip (quote it if it has spaces) |

例:

```
tab 2
tab new; open 4hhb
tab close
tab rename "apo form"
```

### reload

`reload`

Re-read every open file of this tab from disk, keeping the style, selection, camera, measurements and labels where the atom count still matches

例:

```
reload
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
| `bfactor` | blue → white → red by B-factor (AlphaFold models whose name starts with AF- use plddt) |
| `rainbow` | blue → red along each chain |
| `hydrophobic` | Kyte-Doolittle hydrophobicity: blue (hydrophilic) → white → orange |
| `electrostatic` | residue charge: red (−) → white → blue (+); simple approximation |
| `plddt` | AlphaFold confidence bands: > 90 blue, 70–90 cyan, 50–70 yellow, < 50 orange |

色は `#rrggbb` / `#rgb` または次の名前: `black`, `white`, `red`, `green`, `blue`, `yellow`, `cyan`, `magenta`, `orange`, `purple`, `pink`, `brown`, `gray`, `grey`, `lightgray`, `darkgray`, `dimgray`, `silver`, `salmon`, `coral`, `tomato`, `orangered`, `crimson`, `firebrick`, `darkred`, `maroon`, `gold`, `goldenrod`, `khaki`, `tan`, `wheat`, `beige`, `ivory`, `lime`, `limegreen`, `chartreuse`, `lightgreen`, `forestgreen`, `seagreen`, `darkgreen`, `olive`, `teal`, `aquamarine`, `turquoise`, `lightblue`, `skyblue`, `deepskyblue`, `dodgerblue`, `cornflowerblue`, `steelblue`, `royalblue`, `navy`, `darkblue`, `slategray`, `indigo`, `violet`, `orchid`, `plum`, `lavender`, `hotpink`, `deeppink`, `lightyellow`, `sandybrown`, `chocolate`, `sienna`

## `set` のキー（セッション限り）

| キー | 値 | 説明 |
| --- | --- | --- |
| `bg` | `<color>` | background color (alias: background) |
| `projection` | `perspective|orthographic` | camera projection |
| `outline` | `on|off, width <0.5-6>, color <color>` | silhouette outlines around everything (the `outline` command marks atoms individually); line width in px (default 1) and color (default near-black #0a0b0d) |
| `ao` | `on|off, strength <0-2>, radius <0.5-30>` | screen-space ambient occlusion; strength = how dark the crevices get (default 1), radius in Å = how far the occlusion reaches (default 5) |
| `depthcue` | `on|off, strength <0-1>` | fade distant atoms toward the background; strength = how much the far end fades (default 0.5) |
| `shadows` | `on|off, strength <0-1>` | shadow map from the light (soft, off at quality low); strength = how dark the shadow is (default 1) |
| `legend` | `on|off` | color bar for the last gradient scheme (bfactor, plddt, rainbow, hydrophobic, electrostatic) at the right edge |
| `scalebar` | `on|off` | scale bar in Å at the bottom left |
| `glow` | `<0-3>|on|off` | strength of the halo around atoms marked with the `glow` command (default 1) |
| `quality` | `low|medium|high` | rendering quality: low = no AO/FXAA, medium = 8 AO samples, high = 16 |
| `lighting` | `full|soft|flat` | lighting model (flat suits publication figures) |
| `cartoon` | `xsection rounded|oval|barbell, width F, thickness F, pipe F, trace on|off` | cartoon cross-section style, scale factors (1 = default) and whether coils and helices pass through the Cα atoms (default on; strands are always smoothed) |

## `setting` のキー（setting.json に保存）

| キー | 型 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `appearance.theme` | `dark` / `light` | `dark` | Theme: dark, light, or a custom file <config dir>/themes/<name>.json (colors, structure palettes, fonts; `theme save <name>` writes one to edit)（M3 で有効） |
| `appearance.ui_scale` | float 0.8..1.5 | `1` | UI scale multiplier (on top of the monitor's scale) |
| `render.background` | color | `#000000` | Background color of the 3D view |
| `render.quality` | `low` / `medium` / `high` | `high` | Rendering quality preset |
| `render.label_size` | int 8..48 | `18` | Label text size (px, times the UI scale): residue / atom labels and measurement values |
| `render.palette` | `default` / `okabe-ito` / `tol` | `default` | Chain colors (color bychain, sequence panel): default, Okabe-Ito or Tol bright (color-blind safe); takes effect on the next color bychain |
| `files.dialog` | `native` / `builtin` | `native` | File chooser: the OS dialog (zenity/kdialog on Linux, the Windows common dialog) or zigmol's built-in browser |
| `window.decorations` | bool | `false` | Show the OS title bar (off: the menu bar holds the window controls and can drag the window). On Wayland this takes effect at the next start |
| `mouse.zoom_invert` | bool | `false` | Invert the wheel zoom direction |
| `agent.provider` | `anthropic` / `openai` / `claude-code` / `copilot` | `anthropic` | Chat route: Anthropic Messages API, an OpenAI-compatible endpoint, the Claude Code CLI (Claude subscription login), or GitHub Copilot (GitHub login) |
| `agent.copilot_model` | string | `gpt-4.1` | Model requested from GitHub Copilot |
| `agent.claude_command` | string | `claude` | Claude Code CLI used by the claude-code provider |
| `agent.claude_model` | string | `` | Model passed to Claude Code (empty = its default) |
| `agent.model` | string | `claude-sonnet-5-5` | Model id sent to the API |
| `agent.endpoint` | string | `` | Base URL for an OpenAI-compatible server (empty = api.anthropic.com / api.openai.com) |
| `agent.api_key_command` | string | `` | Shell-free command whose stdout is the API key (e.g. `secret-tool lookup service zigmol`); empty = ANTHROPIC_API_KEY / OPENAI_API_KEY |
| `agent.mcp_enabled` | bool | `true` | Listen on the local socket for `zigmol mcp` (takes effect at startup) |
| `startup.preset` | int 1..4 | `1` | Preset applied when a structure is opened |
| `terminal.shell` | string | `` | Shell for the terminal tab (empty = OS default)（M6 で有効） |
| `plugins.approved` | string | `` | Plugins whose permissions were approved (name@permissions entries separated by ';'); managed by the plugin tab |
