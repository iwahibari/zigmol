# zigmol

A light, fast molecular structure viewer written in Zig.

日本語版: [README_jp.md](README_jp.md)

## Concept

- **One command layer.** The GUI, the command line, the in-app chat and the MCP server all issue
  the same commands, so anything you can click can be scripted, undone and driven by an AI agent.
- **Fast and small.** Starts in under a second, opens a 2.4-million-atom capsid in about a second,
  and the installers are about 5 MB.
- **Good pictures.** Cartoons, surfaces, ambient occlusion, shadows, outlines and a glow for the
  part you want to point at, from a window or headless.

## Features

- Opens PDB / mmCIF / SDF / MOL2 files; fetches PDB IDs (RCSB, PDBe), AlphaFold models and
  PubChem compounds by name
- Cartoon, sticks, spheres, ball-and-stick, lines, surfaces (transparent too), color schemes,
  labels, effects
- Selection-centred editing: `select`, then `color` / `show` / `label` act on it
- Analysis: distances, angles, hydrogen bonds, contacts, superposition, SASA
- Trajectories (DCD, XTC, NetCDF) with playback
- Export: images, GIF / APNG / MP4 movies, interactive HTML, sessions, command scripts
- Chat with Claude, OpenAI-compatible endpoints, GitHub Copilot or Claude Code; MCP server for agents
- WASM plugins

## Install

Download from [Releases](https://github.com/iwahibari/zigmol/releases).

- **Ubuntu / Debian**: `sudo apt install ./zigmol_0.5.6_amd64.deb`
- **Windows**: run `zigmol-0.5.6-setup.exe` (not code-signed: choose "More info" → "Run anyway" at the SmartScreen prompt)

To build from source you need Zig 0.17.1: `zig build` then `zig-out/bin/zigmol`.

## Usage

```sh
zigmol 1crn.pdb                 # open a file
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
[docs/plugins.md](docs/plugins.md) (plugins) · [docs/SPEC.md](docs/SPEC.md) (specification, Japanese) ·
[docs/bench.md](docs/bench.md) (benchmarks)

## License

MIT ([LICENSE.md](LICENSE.md)). Dependencies: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
