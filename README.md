# zigmol

A light, fast molecular structure viewer written in Zig.

日本語版: [README_jp.md](README_jp.md)

## Concept

1. **A structure viewer for AI.** Agents (Claude Code, an MCP client, a script) drive it the same
   way a person does: one command layer behind the GUI, the chat and the MCP server, a headless
   mode for figures and movies, and a guide written for agents. Humans get the same viewer.
2. **Fast and low on memory.** Starts in under a second, opens a 2.4-million-atom capsid in about
   a second, idles under 100 MB, and the installers are about 5 MB.
3. **Beautiful rendering.** Cartoons, surfaces, ambient occlusion, shadows, outlines and a glow
   for the part you want to point at.

## Features

- Opens PDB / mmCIF / SDF / MOL2 / GRO files; fetches PDB IDs (RCSB, PDBe), AlphaFold models and
  PubChem compounds by name
- Cartoon, sticks, spheres, ball-and-stick, lines, surfaces (transparent too), color schemes,
  labels, effects
- Selection-centred editing: `select`, then `color` / `show` / `label` act on it
- Analysis: distances, angles, hydrogen bonds, contacts, superposition, SASA
- Trajectories (DCD, XTC, NetCDF) with playback
- Camera paths: timed segments of combined turn / zoom / move / view, rendered to movies or played in the window; every camera command eases from the current view
- Export: images, GIF / APNG / MP4 movies, interactive HTML, sessions, command scripts
- Chat with Claude, OpenAI-compatible endpoints, GitHub Copilot or Claude Code; MCP server for agents
- Themes as JSON files (every UI color, chain and gradient palettes, fonts): dark, light, or your own in the config folder ([docs/themes.md](docs/themes.md))
- WASM plugins

## Install

Download from [Releases](https://github.com/iwahibari/zigmol/releases).

- **Ubuntu / Debian**: `sudo apt install ./zigmol_0.5.6_amd64.deb`
- **Windows**: run `zigmol-0.5.6-setup.exe` (installs for the current user, no administrator rights needed; not code-signed: choose "More info" → "Run anyway" at the SmartScreen prompt)

To build from source you need Zig 0.17.1: `zig build` then `zig-out/bin/zigmol`.

## Usage

```sh
zigmol 1crn.pdb                 # open a file (several files open into one tab)
zigmol 4hhb                     # fetch a PDB ID and open it
zigmol af:P69905                # an AlphaFold model
```

- **Mouse**: left drag rotates, middle drag pans, wheel zooms, click selects, double click centres.
- **View panel** (left): select, show / hide representations, colors, labels, effects.
- **Command field** (bottom): type commands; Tab completes, `help` lists them
  ([docs/commands.md](docs/commands.md)). `undo` reverts anything, clicks included.
- **Chat** (right): ask in plain language; the agent runs the same commands.

```
select /A:10-50          # residues 10–50 of chain A
color sel red
show ligand sticks
hbonds
save figure.png
```

For scripts and AI agents zigmol also runs without a window:

```sh
zigmol 4hhb --headless --cmd "preset 2; set shadows on" --render fig.png --size 1600x1200
zigmol mcp --headless                                  # MCP server on stdio
claude mcp add zigmol -- zigmol mcp --headless         # register it with Claude Code
```

The agent guide is [AGENTS.md](AGENTS.md).

## Documentation

[docs/commands.md](docs/commands.md) (commands) · [AGENTS.md](AGENTS.md) (agents) ·
[docs/plugins.md](docs/plugins.md) (plugins) · [docs/themes.md](docs/themes.md) (themes, Japanese) · [docs/SPEC.md](docs/SPEC.md) (specification, Japanese) ·
[docs/bench.md](docs/bench.md) (benchmarks)

## License

MIT ([LICENSE.md](LICENSE.md)). Dependencies: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
