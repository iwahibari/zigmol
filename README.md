# zigmol

A light, fast molecular structure viewer written in Zig. It starts in under a second, stays small in
memory, draws cartoons and molecular surfaces well, and is driven the same way from the GUI, from
commands and from an LLM chat, all of which go through one command layer.

日本語版: [README_jp.md](README_jp.md)

## Features

- Opens PDB / mmCIF / SDF / MOL2, or fetches: a PDB ID from RCSB or PDBe (`zigmol 4hhb`,
  `open pdbe:4hhb`), an AlphaFold model (`open af:P69905`), a PubChem compound (`open pubchem:aspirin`)
- cartoon, sticks, spheres, ballstick, lines and surface representations (surfaces can be
  transparent), color schemes, labels, effects (ambient occlusion, outlines, shadows, depth cueing,
  a glow halo for a ligand or a site)
- Selection-centred workflow: `select` then `color` / `show` / `label`, with the sequence panel and
  the 3D view selecting each other
- Analysis: distances, angles, dihedrals, hydrogen bonds, contacts, superposition (RMSD), and SASA
  via [zsasa](https://github.com/N283T/zsasa)
- Trajectories (DCD, XTC, NetCDF) with playback and movie export
- Saves images (any size, transparent, with a color legend, scale bar and captions), animated
  GIF / APNG / MP4 movies (turntable, rock, keyframes, trajectories), interactive HTML pages,
  sessions and replayable command scripts
- Chat (Claude, OpenAI-compatible endpoints, GitHub Copilot, Claude Code) and an MCP server (`zigmol mcp`)
- WASM plugins (sandboxed, permission-gated)

## Install

Download from [Releases](https://github.com/iwahibari/zigmol/releases).

- **Ubuntu / Debian**: `sudo apt install ./zigmol_0.5.5_amd64.deb`. This also registers zigmol with
  the dock and the file manager. Remove with `sudo apt remove zigmol`.
- **Windows**: run `zigmol-0.5.5-setup.exe`. The installer is not code-signed, so SmartScreen warns
  on first launch; choose "More info" then "Run anyway".

Both packages are built with `sh packaging/release.sh` (on Linux; the Windows installer needs NSIS's
`makensis`).

## Build and run

Zig 0.17.1 is required. The first `zig build` fetches the dependencies.

```sh
zig build                                   # zig-out/bin/zigmol
zig build run -- tests/fixtures/1crn.pdb    # run
zig build test                              # unit tests
zig build desktop                           # Linux: register with the dock and file manager
```

At runtime Linux needs a Vulkan driver and X11 or Wayland. Windows uses D3D12 / Vulkan.

```sh
zigmol 1crn.pdb                 # open a file
zigmol 4hhb                     # fetch a PDB ID and open it
zigmol 4hhb --cmd "select ligand; show sel sticks; color sel byelement"
```

## Usage

- **Mouse**: left drag rotates, middle drag (or Shift + left) pans, wheel zooms, click selects,
  Ctrl + click adds to / removes from the selection, double click centres on that atom
- **Commands**: type into the field at the bottom of the window (Tab completion, up/down history,
  `;` separators, `help`). The full list is in [docs/commands.md](docs/commands.md). Every GUI action
  is recorded as a command too, so `undo` reverts it.
- **Left dock**: view (display settings), sequence, command (log), terminal, analysis, plugin
- **Right dock**: chat. Pick the backend from the chip in its header.
- **Settings**: `~/.config/zigmol/setting.json` (`%APPDATA%\zigmol\setting.json` on Windows), kept in
  sync with the settings tab in both directions.

```
select /A:10-50          # residues 10–50 of chain A
color sel red            # paint the selection red
show ligand sticks       # ligands as sticks
hbonds                   # hydrogen bonds as dashes, listed in a results tab
open run.xtc; play       # attach a trajectory and play it
save view.html           # write a rotatable HTML page
```

## Headless use and AI agents

zigmol runs without a window, so an agent (Claude Code, a CI job, a script) can drive it the same
way the GUI does:

```sh
zigmol mcp --headless                                  # MCP server on stdio, no window needed
claude mcp add zigmol -- zigmol mcp --headless         # register it with Claude Code
zigmol 4hhb --headless --cmd "preset 2; set shadows on" --render fig.png --size 1600x1200
zigmol 4hhb --headless --cmd "preset 2; movie turn.gif turntable frames 72" --size 800x600   # GIF/APNG need no ffmpeg
zigmol --headless --script figure.txt --json           # one JSON line per command; exit status 1 on failure (--strict stops there)
printf 'open 1crn.pdb\ncolor rainbow\nsave view.png\n' | zigmol --headless --script -
zigmol 4hhb --headless --cmd "preset 2; save fig.zmc"   # .zmc = the commands that rebuild the scene; `open fig.zmc` replays it
```

`zigmol mcp` relays to a running window when one is open and otherwise serves from its own process.
The MCP tools: run_commands, get_scene, describe_model, query, get_selection, get_atoms,
get_measurements, get_view / set_view (numeric camera, also the `camera` command), check_framing
(is the target on screen, how big, what hides it), render_to_file, capture_view, get_log,
export_script, list_tabs and get_command_help; plus prompts (figure and movie recipes) and
resources (scene, log, script, guide). The in-app chat uses the same tools and the same guide
([AGENTS.md](AGENTS.md)).

## Documentation

- [docs/SPEC.md](docs/SPEC.md): specification and milestones (Japanese)
- [docs/commands.md](docs/commands.md): command reference (generated by `zig build docs`)
- [docs/plugins.md](docs/plugins.md): writing plugins
- [docs/bench.md](docs/bench.md): benchmarks
- [docs/ROADMAP.md](docs/ROADMAP.md): roadmap (Japanese)
- [AGENTS.md](AGENTS.md): recipes for AI agents (tools, specifiers, figure and movie recipes)
- [CLAUDE.md](CLAUDE.md): development conventions
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md): licenses of the dependencies

## License

MIT ([LICENSE.md](LICENSE.md), Copyright (c) 2026 iwahibari). See THIRD_PARTY_NOTICES.md for the dependencies.
