# Third-party notices

zigmol itself is distributed under the MIT License (see LICENSE.md). The binary and the
repository contain the following third-party components. Their licenses are all
permissive and compatible with MIT distribution; the notices below satisfy their
attribution requirements. Keep this file with any redistribution.

## Compiled into the zigmol binary

| Component | Version | License | Notes |
| --- | --- | --- | --- |
| GLFW | 3.4 | zlib/libpng | Window / input. Unmodified sources; `src/platform/glfw_wl.c` is zigmol's own file compiled next to it. |
| Dear ImGui (docking) + backends | 1.93 (6d32174) | MIT | UI. Includes `imstb_truetype.h` (stb_truetype, public domain / MIT), also used by `src/render/sdf_font.c`. |
| cimgui | c4461a7 | MIT | C bindings for Dear ImGui. |
| wgpu-native | v29.0.1.1 | MIT OR Apache-2.0 | GPU layer (prebuilt static library). Statically links the Rust crates wgpu, naga and their dependencies (MIT / Apache-2.0 / BSD / ISC / Unicode permissive licenses; see the wgpu-native repository's Cargo.lock for the full list). The `webgpu.h` header is BSD-3-Clause, Copyright 2019-2023 WebGPU-Native developers. |
| WebAssembly Micro Runtime (WAMR) | 2.4.1 | Apache-2.0 with LLVM exception | Plugin sandbox (classic interpreter only). Unmodified. |
| Zig standard library | 0.17.1 | MIT | Copyright (c) Zig contributors. |
| zsasa | 0.14.0 | MIT | Solvent accessible surface area (`measure sasa`): Shrake–Rupley with ProtOr radii. Copyright (c) 2025 N283T. https://github.com/N283T/zsasa — the zsasa name and logo are not covered by its MIT license (see its TRADEMARKS.md); zigmol only names it. |
| ztraj | 0.10.0 | MIT | Fetched as zsasa's build dependency (its I/O module); nothing from it is linked into zigmol. Copyright (c) 2026 N283T. |
| JetBrains Mono | 2.x | SIL Open Font License 1.1 | Embedded monospace font. Copyright 2020 The JetBrains Mono Project Authors. `assets/fonts/JetBrainsMono-OFL.txt` |
| Noto Sans JP | 2.004 (Google Fonts) | SIL Open Font License 1.1 | Embedded UI font (menus, panels, chat, 3D labels): the Regular instance subset to Latin, Greek, symbols, JIS X 0208 and half-width katakana (`tools/subset_jp_font.py`). Copyright 2014-2021 Adobe, with Reserved Font Name 'Source'. `assets/fonts/NotoSansJP-OFL.txt` |
| Material Icons | 4.0.0 (Two Tone) | Apache License 2.0 | Embedded icon font: the Two Tone icons zigmol's UI uses, each tone as its own glyph (`tools/subset_icon_font.py`). Copyright Google LLC. `assets/fonts/MaterialIcons-LICENSE.txt` |
| Wayland protocols (xdg-shell, xdg-decoration, pointer-constraints, relative-pointer, idle-inhibit, viewporter, fractional-scale, xdg-activation, text-input-v3) | — | MIT | Generated client code in `vendor/glfw-wayland/`; the text-input-v3 tables in `src/platform/glfw_wl.c` are hand-written from the protocol specification (Copyright © 2012, 2013 Intel Corporation; 2015, 2016 Jan Arne Petersen; 2017, 2018 Red Hat, Inc.; 2018 Purism SPC). |

System CJK fonts (Noto Sans CJK, Yu Gothic, Meiryo, …) are read from the user's system at run
time, after the bundled Noto Sans JP subset, and are not distributed with zigmol.

## Test data (not distributed with the binary)

| Files | Source | License |
| --- | --- | --- |
| `tests/fixtures/ala2.pdb`, `ala2.xtc`, `ala2.dcd`, `ala2.nc` | mdtraj test data (`tests/data/frame0.*`): alanine dipeptide, 501 frames | LGPL-2.1 (test fixtures only; nothing from mdtraj is compiled in) |

## Headers used at build time only (`vendor/linux-sdk/include`)

| Headers | License |
| --- | --- |
| X11 (`X.h`, keysym headers) | MIT / X Consortium (The Open Group) |
| Wayland client/server (`wayland-*.h`) | MIT (Kristian Høgsberg and others) |
| xkbcommon | MIT (The Open Group, Dan Nicholson, Silicon Graphics, …) |
| Mesa `GL/gl.h`, `GL/glx.h` | MIT (Brian Paul, VMware) |
| Khronos `EGL/*.h` | Apache-2.0 |
| Khronos `KHR/khrplatform.h` | MIT |

## Not part of the binary

| Component | License | Where |
| --- | --- | --- |
| sokol | zlib/libpng | `zig build spike` only (GPU layer experiment). |
| React, React DOM (production builds) | MIT (Meta Platforms) | `docs/mock/vendor/`, used only to view the UI mockup in a browser. |
| Design-tool runtime `docs/mock/support.js` | not stated by its generator | Only renders the mockup page; exclude it from binary distributions. |
| Test structures 1CRN, 5F2B (`tests/fixtures`) | CC0 (wwPDB data) | Unit tests and golden images. |

## License texts

- MIT: see LICENSE (zigmol), and the LICENSE files of Dear ImGui, cimgui and Zig.
- zlib/libpng (GLFW): https://www.glfw.org/license.html
- Apache License 2.0 (WAMR, wgpu-native option, Khronos EGL headers): https://www.apache.org/licenses/LICENSE-2.0
- SIL Open Font License 1.1: `assets/fonts/JetBrainsMono-OFL.txt`, `assets/fonts/NotoSansJP-OFL.txt`
- Apache License 2.0 (Material Icons): `assets/fonts/MaterialIcons-LICENSE.txt`
- BSD-3-Clause (`webgpu.h`): https://github.com/webgpu-native/webgpu-headers/blob/main/LICENSE
