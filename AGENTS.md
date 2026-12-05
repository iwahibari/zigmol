# zigmol for AI agents

How to drive zigmol from Claude Code, another agent, or a script. The same commands work in
the GUI's command field, so a recipe an agent found can be pasted by a person and vice versa.

## Set up

```sh
claude mcp add zigmol -- zigmol mcp --headless      # Claude Code: tools without a window
zigmol mcp --headless                              # any MCP client, stdio JSON-RPC
zigmol 4hhb --headless --cmd "…" --render out.png  # one-shot figure, no MCP needed
```

`zigmol mcp` (without `--headless`) relays to a running zigmol window, so the person sees what
the agent does; without a window it serves from its own process. Headless runs start from the
figure look: white background, outline, ambient occlusion, shadows, quality high.

## Tools

| Tool | Use it for |
| --- | --- |
| `run_commands` | Everything that changes the scene (`open`, `select`, `show`, `color`, `view`, `set`, `movie`, …). Returns ok / atom count / message per command. `close`, `quit` and a `save` to a path with a folder need `confirm: true` after asking the user. |
| `get_scene` | What is open: chains, ligands, representations, selection size. Call it first. |
| `describe_model` | Sequence and secondary structure per chain, ligands, numbering, B-factor range. |
| `query` | Residues matched by a specifier (check a selection before acting on it). |
| `get_measurements` | Distances / angles / hydrogen bonds drawn in the view and the analysis tables as rows. |
| `get_view` / `set_view` | Camera as numbers (target, distance, rotation, fov). `get_view.command` is a `camera …` line that reproduces the view exactly. In the window every camera change (`view`, `turn`, `zoom`, `move`, `camera`, set_view) eases from the current view; files and get_view always see the destination. |
| `render_to_file` | The figure itself: PNG at any size, transparent background, supersampling. Refuses to overwrite unless `overwrite: true`; `thumbnail: true` returns a small preview inline. |

Where files go: when zigmol has a window, `save x.png`, `movie x.gif` and `render_to_file` with a
bare file name open a save dialog, the person picks the folder, and the file is written then (the
result says "asking the user where to save"; nothing is on disk yet, so do not report the file as
written). Use a bare name unless the person named a folder; a path with a folder is written as
given. Headless runs write at once.
| `capture_view` | A small PNG returned inline so you can look at the result before rendering. |
| `check_framing` | Numbers instead of a look: atoms on screen, bounding box and coverage of the view, how many atom centres are visible, which residues hide them, and a suggested fix. Call it after `view` / `turn` / `zoom`. |
| `get_atoms` | Per-atom chain, residue, name, element, coordinates, B-factor (for distances, closest residues, numeric cameras). |
| `get_log` | What was run in this tab so far, from every source (the person's clicks included) and whether undo reverted it. Call it when the person says "what I just did". |
| `export_script` | The commands that rebuild the scene plus the exact camera; `save figure.zmc` writes the same file, `open figure.zmc` replays it. |
| `list_tabs` | Tabs are independent sessions; commands act on the active one (`tab <n>`). |
| `get_command_help` | Exact syntax of any command (the registry is the source of truth). |

MCP clients also get **prompts** (`binding_site_figure`, `confidence_figure`, `superposition`,
`turntable_movie`, `flythrough_movie`, `explain_structure`: Claude Code lists them as slash commands) and **resources**
(`zigmol://scene`, `zigmol://log`, `zigmol://script`, `zigmol://view`, `zigmol://guide`). A
`run_commands` call that renders a movie reports its frames as `notifications/progress` when the
request carries `_meta.progressToken`.

## Specifiers

`#1` model, `/A` chain, `:10-50` residues, `@CA` atoms; keywords `protein ligand solvent ions
helix strand nucleic sel`; operators `&` `|` `~`; zones `ligand :< 5` (residues within 5 Å).
Examples: `/A:10-50@CA`, `ligand & ~solvent`, `(ligand :< 5) & protein`.

## Recipes

Binding site figure:

```
open 4hhb
preset 2                               # cartoon context, ligand + residues within 5 Å as sticks
hide solvent
color protein lightgray; color ligand byelement
label ligand residues
glow ligand                            # soft halo around the ligand (set glow 2 for more; `glow … cartoon|surface` lights one representation)
view ligand
```
then `check_framing {"spec": "ligand"}` (fix with `view` / `zoom` / `turn` / `hide` until most of
it is visible) and `render_to_file {"path": "site.png", "width": 1600, "transparent": true}`.

Confidence (AlphaFold) or B-factor:

```
open af:P69905                         # AlphaFold model by UniProt accession
color plddt                            # or: color bfactor
set lighting soft
```

Superposition:

```
open 1crn; open 1crn            # or two different entries
align #2 #1                      # Cα RMSD in the message and the analysis table
color #1 cornflowerblue; color #2 salmon
```

Surface with a ligand inside:

```
open 4hhb; hide solvent
show protein surface; transparency protein 60
show ligand sticks; color ligand byelement
view ligand
```

Nucleic acids: `open 1bna` draws base slabs automatically; `color bychain` separates the strands.

Trajectory movie or a simple camera animation:

```
open tests/fixtures/ala2.pdb; open tests/fixtures/ala2.xtc    # topology, then its trajectory
movie run.gif from 1 to 300 step 3 fps 30 width 320          # .mp4 needs ffmpeg; GIF / APNG need no tool
movie turn.gif turntable frames 72
```

Camera moves: `turn y 90` (screen axis), `zoom 1.5`, `move x 5` (slide the camera, Å, screen axes),
`view ligand`, `camera …` (numbers). A complex move or a flythrough is a **camera path**: timed
segments, each starting where the previous one ended; the moves of one segment happen together,
relative moves (turn / zoom / move) keep their direction and size (so `turn y 360` is a full turn),
absolute ones (view / here / target …) are eased toward. `movie … path` renders it from the current
camera (duration × fps frames), `camera path play` previews it in the window:

```
open tests/fixtures/1crn.pdb; preset 1
camera path view over 0                          # start framed on everything (over 0 = a jump)
camera path turn y 180 zoom 1.4 over 4 linear    # half a turn while zooming in, at constant speed
camera path view :1-10 move x 3 over 2           # ease onto residues 1-10 while sliding right
camera path hold over 1
camera path list                                 # the segments and the total time
movie fly.gif path fps 30 width 640              # 7 s × 30 fps = 210 frames; `frames N` overrides
camera path play
camera path clear
```

`camera keyframe add` is the shorthand `camera path here` (the first one starts the path, later
ones take 2 s each).

Several shots in one line are fine: `save` and `movie` render at their place in the line, so
`movie a.gif turntable; color /A red; movie b.gif rock` gives two different shots. Captions and
titles are added afterwards with ffmpeg's drawtext, as in docs/examples/6eid_movie.sh (five shots,
captions, concatenation).

Small molecule: `open pubchem:aspirin` (3-D SDF from PubChem) then `show ballstick; color byelement`.

## Habits that save turns

- Start with `get_scene`; after a change, `capture_view` at 400×300 to check, `render_to_file`
  only when it looks right.
- Prefer `preset 1-4` and one or two `color` / `show` commands over many small steps.
- `color` takes a representation last: `color protein lightgray cartoon` colors only the
  cartoon, `color ligand byelement atom` only spheres / sticks / lines, `color sel white labels`
  the label text (`auto` makes a layer follow the atom colors again). Without one, atom,
  cartoon and surface change together.
- Keep the `camera …` line from `get_view` in your notes so a figure can be regenerated.
- A command that fails returns a suggestion ("did you mean …"); fix and retry.
- Everything an agent runs is in the log and undoable in one step per turn (`undo`).
- `--headless --json` gives one JSON line per command and exit status 1 on failure, for scripts;
  `--strict` stops at the first failure. `python3 tools/check_recipes.py` runs every recipe in
  this file, so they are known to work.
- Save what you built as `save figure.zmc` (or export_script): a person can replay or edit it,
  and `open figure.zmc` brings it back in a later session.
