//! Built-in commands (docs/SPEC.md §6 MVP). Each entry carries its argument
//! schema, description and examples; help, completion and docs/commands.md are
//! generated from this table. Undo is recorded by the engine from the
//! `begin*` calls made here.
const std = @import("std");
const registry = @import("registry.zig");
const Command = registry.Command;
const Context = registry.Context;
const Args = registry.Args;
const Result = registry.Result;
const RunError = registry.RunError;
const spec = @import("spec.zig");
const Camera = @import("../render/camera.zig").Camera;
const color = @import("color.zig");
const schemes = @import("../core/schemes.zig");
const structure = @import("../core/structure.zig");
const Repr = structure.Repr;
const scene_mod = @import("../core/scene.zig");
const settings_mod = @import("../platform/settings.zig");
const loader = @import("../io/loader.zig");
const math = @import("../render/math.zig");
const camera_path = @import("camera_path.zig");
const theme_file = @import("../ui/theme_file.zig");
const log = @import("../log.zig");

pub const all = [_]Command{
    .{
        .name = "open",
        .summary = "Open a structure file (PDB / mmCIF / SDF / MOL2), or fetch one: a PDB id (RCSB, or pdbe:ID), an AlphaFold model (AF-P69905-F1 or af:P69905), or a PubChem compound (pubchem:aspirin, pubchem:2244) as a new model",
        .usage = "open <file|PDB id|pdbe:ID|AF-ACC-F1|af:ACC|pubchem:NAME|CID|session.zms|script.zmc>",
        .args = &.{.{ .name = "file", .kind = .path, .desc = "path, 4-character PDB id, pdbe:ID, AlphaFold accession (AF-…-F1 / af:…) or pubchem:name|cid; downloads are cached in ~/.cache/zigmol/pdb. A .zms session or a .zmc script (saved with `save`) is replayed" }},
        .examples = &.{ "open 1crn", "open ./model.cif", "open af:P69905", "open pubchem:aspirin" },
        .undoable = false,
        .run = cmdOpen,
    },
    .{
        .name = "close",
        .summary = "Close models (all when no specifier is given)",
        .usage = "close [spec]",
        .args = &.{.{ .name = "spec", .kind = .spec, .optional = true, .desc = "models to close, e.g. #2" }},
        .examples = &.{ "close", "close #2" },
        .undoable = false,
        .run = cmdClose,
    },
    .{
        .name = "select",
        .summary = "Replace, extend, reduce or clear the selection shared by the 3D view, the sequence panel and `sel`",
        .usage = "select [add|subtract|clear] [spec]",
        .args = &.{
            .{ .name = "mode", .kind = .choice, .optional = true, .choices = &.{ "add", "subtract", "clear" }, .desc = "add to / subtract from / clear the selection" },
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "atoms to select (reports the current selection when omitted)" },
        },
        .examples = &.{ "select /A:10-50", "select add ligand", "select clear" },
        .run = cmdSelect,
    },
    .{
        .name = "show",
        .summary = "Show atoms in a representation",
        .usage = "show [spec] [sticks|spheres|ballstick|lines|cartoon|surface]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "target (selection or everything when omitted)" },
            .{ .name = "repr", .kind = .repr, .optional = true, .choices = &registry.repr_names, .desc = "representation (default sticks)" },
        },
        .examples = &.{ "show ligand sticks", "show spheres" },
        .run = cmdShow,
    },
    .{
        .name = "hide",
        .summary = "Hide a representation (all representations when none is given)",
        .usage = "hide [spec] [repr|atoms]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "target (selection or everything when omitted)" },
            .{ .name = "repr", .kind = .repr, .optional = true, .choices = &registry.repr_names, .desc = "representation to hide; `atoms` = every atom style (sticks, spheres, ballstick, lines) at once" },
        },
        .examples = &.{ "hide solvent", "hide /B spheres", "hide sel atoms" },
        .run = cmdHide,
    },
    .{
        .name = "color",
        .summary = "Color atoms with a single color or a scheme, for every representation or one of them",
        .usage = "color [spec] <color|scheme|auto> [atom|cartoon|surface|labels]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "target (selection or everything when omitted)" },
            .{ .name = "color", .kind = .color_or_scheme, .choices = &schemes.scheme_names, .desc = "color name, #rrggbb (#rrggbbaa sets the transparency too), a scheme, or `auto` (a layer follows the atom colors again; labels: text color from the background)" },
            .{ .name = "layer", .kind = .choice, .optional = true, .choices = &structure.layer_names, .desc = "which representation's colors: atom (spheres, sticks, ball & stick, lines), cartoon, surface or labels. Omitted: atom, cartoon and surface (labels keep theirs)" },
        },
        .examples = &.{ "color /A red", "color sel #ffaa00", "color bychain", "color ligand :< 5 byhetero", "color protein lightgray cartoon", "color sel white labels" },
        .run = cmdColor,
    },
    .{
        .name = "glow",
        .summary = "Make atoms glow with a soft halo (figures: highlight a ligand or a site); `glow off` clears it",
        .usage = "glow [spec] [<0-100>|off] [atom|cartoon|surface]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "atoms (default: the selection, else all)" },
            .{ .name = "strength", .kind = .text, .optional = true, .desc = "0-100 (default 100) or off; `set glow <factor>` scales the halo" },
            .{ .name = "layer", .kind = .choice, .choices = &.{ "atom", "cartoon", "surface" }, .optional = true, .desc = "the representation that glows (default: atoms, plus the cartoon / surface layers that already glow on their own)" },
        },
        .examples = &.{ "glow ligand", "glow /A:50-60 60", "glow off", "glow sel cartoon", "glow sel 40 surface", "glow off cartoon" },
        .run = cmdGlow,
    },
    .{
        .name = "outline",
        .summary = "Draw a silhouette around atoms of one representation while `set outline` is off; `outline off` clears it",
        .usage = "outline [spec] [on|off|<0-100>] [atom|cartoon|surface]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "atoms (default: the selection, else all)" },
            .{ .name = "strength", .kind = .text, .optional = true, .desc = "on (default), off or 0-100 (line darkness); `set outline on` outlines everything" },
            .{ .name = "layer", .kind = .choice, .choices = &.{ "atom", "cartoon", "surface" }, .optional = true, .desc = "the representation outlined (default: atoms, plus the cartoon / surface layers that already have their own)" },
        },
        .examples = &.{ "outline ligand", "outline sel on cartoon", "outline protein 50 surface", "outline off", "outline off cartoon" },
        .run = cmdOutline,
    },
    .{
        .name = "transparency",
        .summary = "Make a representation of atoms see-through (0 = opaque, 100 = invisible); colors keep it",
        .usage = "transparency [spec] <percent> [surface|cartoon|atom]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "atoms (default: the selection, else all)" },
            .{ .name = "percent", .kind = .number, .desc = "0-100" },
            .{ .name = "layer", .kind = .choice, .optional = true, .choices = &.{ "surface", "cartoon", "atom" }, .desc = "which representation (default surface); atom = spheres, sticks and ball & stick" },
        },
        .examples = &.{ "show surface; transparency 60", "transparency /A 50", "transparency ligand :< 5 70 cartoon", "transparency 0" },
        .run = cmdTransparency,
    },
    .{
        .name = "renumber",
        .summary = "Shift the residue numbers of the chains touched by spec (+n / -n), or start them at N",
        .usage = "renumber <spec> <+n|-n|start N>",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .desc = "atoms whose chains are renumbered (whole chains)" },
            .{ .name = "how", .kind = .text, .desc = "+n or -n to shift, or 'start N' to make the first residue N" },
        },
        .examples = &.{ "renumber /A +10", "renumber #1 -1", "renumber /B start 1" },
        .run = cmdRenumber,
    },
    .{
        .name = "label",
        .summary = "Show residue or atom labels, or remove labels",
        .usage = "label [spec] [residues|atoms|off|text <string>]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "target (selection or everything when omitted; `label off` alone clears all, text labels included)" },
            .{ .name = "mode", .kind = .choice, .optional = true, .choices = &.{ "residues", "atoms", "off", "text" }, .desc = "what to label (default residues); `text` places the rest of the line at the target's center" },
        },
        .examples = &.{ "label sel residues", "label ligand atoms", "label off", "label ligand text \"heme\"" },
        .run = cmdLabel,
    },
    .{
        .name = "view",
        .summary = "Fit the view to atoms, or move the center of rotation to them",
        .usage = "view [center] [spec]",
        .args = &.{
            .{ .name = "center", .kind = .choice, .optional = true, .choices = &.{"center"}, .desc = "only move the target point (keeps the zoom)" },
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "atoms to look at (everything when omitted)" },
        },
        .examples = &.{ "view", "view ligand", "view center #1/A:44@CZ" },
        .run = cmdView,
    },
    .{
        .name = "turn",
        .summary = "Rotate the view about a screen axis",
        .usage = "turn <x|y|z> [degrees]",
        .args = &.{
            .{ .name = "axis", .kind = .choice, .choices = &.{ "x", "y", "z" }, .desc = "screen axis" },
            .{ .name = "degrees", .kind = .number, .optional = true, .desc = "angle (default 90)" },
        },
        .examples = &.{ "turn y 90", "turn x -30" },
        .run = cmdTurn,
    },
    .{
        .name = "camera",
        .summary = "Print or set the camera numerically, or build a camera path: timed segments of combined moves (turn, zoom, move, view, numeric camera) for `movie … path` and `camera path play`",
        .usage = "camera [target X Y Z] [distance D] [rotation X Y Z W] [fov DEG] | camera path <moves…> [over SEC] [linear] | camera path play|list|clear | camera keyframe add|clear|list",
        .args = &.{
            .{ .name = "key", .kind = .choice, .optional = true, .choices = &.{ "target", "distance", "rotation", "fov", "path", "keyframe" }, .desc = "what to set (repeatable); with no arguments the current values are printed in the same form. `path` appends one segment: any of turn <x|y|z> DEG, zoom F, move <x|y|z> Å, view [center] [spec], here, target/distance/rotation/fov …, hold, then over SEC (default 2; 0 = jump) and linear (default eased). The moves of one segment happen together, from where the previous segment ended; `play` previews the path in the window, `list` / `clear` manage it. keyframe add = `path here`" },
            .{ .name = "value", .kind = .number, .optional = true, .desc = "numbers for that key: 3 for target (Å), 1 for distance (Å), 4 for rotation (x y z w), 1 for fov (degrees)" },
        },
        .examples = &.{ "camera", "camera target 10.5 3.2 -4.0 distance 60", "camera rotation 0 0.7071 0 0.7071 fov 30", "camera path clear; camera path turn y 360 over 6 linear", "camera path view ligand zoom 1.3 over 3", "camera path turn x 20 move x 5 over 2; camera path hold over 1", "camera path play", "camera keyframe add" },
        .run = cmdCamera,
    },
    .{
        .name = "move",
        .summary = "Slide the camera along a screen axis by a distance in Å (x right, y up, z toward the viewer); the structure appears to move the other way",
        .usage = "move <x|y|z> <angstroms>",
        .args = &.{
            .{ .name = "axis", .kind = .choice, .choices = &.{ "x", "y", "z" }, .desc = "screen axis" },
            .{ .name = "distance", .kind = .number, .desc = "Å (negative for the other way)" },
        },
        .examples = &.{ "move x 5", "move y -3" },
        .run = cmdMove,
    },
    .{
        .name = "zoom",
        .summary = "Zoom by a factor (> 1 zooms in)",
        .usage = "zoom <factor>",
        .args = &.{.{ .name = "factor", .kind = .number, .desc = "e.g. 1.5 or 0.5" }},
        .examples = &.{"zoom 1.5"},
        .run = cmdZoom,
    },
    .{
        .name = "set",
        .summary = "Change a view setting for this session (not saved; use `setting` to persist)",
        .usage = "set <key> <value>",
        .args = &.{
            .{ .name = "key", .kind = .choice, .choices = &.{ "bg", "projection", "outline", "ao", "depthcue", "shadows", "legend", "scalebar", "glow", "quality", "lighting", "cartoon" }, .desc = "see the `set` key table" },
            .{ .name = "value", .kind = .text, .desc = "color, on/off, perspective/orthographic, low/medium/high, full/soft/flat; ao: strength|radius <value>; outline: width|color <value>; depthcue / shadows: strength <value>; cartoon: xsection|width|thickness|pipe|trace <value>" },
        },
        .examples = &.{ "set bg white", "set projection orthographic", "set outline on", "set outline width 2", "set outline color #404040", "set ao strength 1.5", "set depthcue strength 0.8", "set cartoon xsection barbell", "set cartoon width 1.3", "set cartoon trace off" },
        .run = cmdSet,
    },
    .{
        .name = "theme",
        .summary = "Themes: every UI color, the structure palettes and the fonts as a JSON file; show the current one, list them, save the current theme as a file to edit, or reload it",
        .usage = "theme [list | save [name] | reload | set <key> <value>]",
        .args = &.{
            .{ .name = "action", .kind = .choice, .optional = true, .choices = &.{ "list", "save", "reload", "set" }, .desc = "list the built-in and custom themes; save writes <config dir>/themes/<name>.json from the current theme and switches to it (the window follows edits to the file); reload re-reads the current file (a built-in drops unsaved edits); set changes one value in memory until save (the theme editor uses it)" },
            .{ .name = "name", .kind = .text, .optional = true, .desc = "file name for save (letters, digits, - and _; default: the current custom theme, else `custom`); for set: the key (ui.<color>, structure.selection, structure.chains, structure.chains.<i>, structure.<bfactor|hydrophobic|electrostatic|plddt>.<i>, fonts.size_*, fonts.ui|mono) then the value" },
        },
        .examples = &.{ "theme", "theme list", "theme set ui.accent #5bd1ff", "theme set structure.chains \"#ff7f50 #40e0d0 #ffd700\"", "theme save my-theme", "theme reload" },
        .undoable = false,
        .run = cmdTheme,
    },
    .{
        .name = "setting",
        .summary = "Show or change persistent settings (setting.json); the setting screen issues this command",
        .usage = "setting [key [value]]",
        .args = &.{
            .{ .name = "key", .kind = .setting_key, .optional = true, .desc = "dotted key, e.g. render.background" },
            .{ .name = "value", .kind = .text, .optional = true, .desc = "new value (validated against the schema)" },
        },
        .examples = &.{ "setting", "setting mouse.zoom_invert on", "setting render.background #1a2b3c" },
        .run = cmdSetting,
    },
    .{
        .name = "preset",
        .summary = "Apply a display preset: 1 cartoon + chain colors, 2 ligand site, 3 surface + electrostatic, 4 publication figure",
        .usage = "preset <1-4>",
        .args = &.{.{ .name = "number", .kind = .choice, .choices = &.{ "1", "2", "3", "4" }, .desc = "preset number" }},
        .examples = &.{"preset 2"},
        .run = cmdPreset,
    },
    .{
        .name = "save",
        .summary = "Save the 3D view as an image (.png or .ppm) at any size, as an interactive web page (.html), the session (.zms), or the commands that built the scene as a script (.zmc)",
        .usage = "save <file.png|.html|.zms|.zmc> [width W] [height H] [transparent] [supersample N]",
        .args = &.{
            .{ .name = "file", .kind = .path, .desc = "output path (.png, .ppm, .html, .zms, or .zmc = replayable command script with the exact camera at the end)" },
            .{ .name = "width", .kind = .number, .optional = true, .desc = "image width in pixels (default: the view's size)" },
            .{ .name = "height", .kind = .number, .optional = true, .desc = "image height (default: keeps the view's aspect)" },
            .{ .name = "transparent", .kind = .choice, .optional = true, .choices = &.{"transparent"}, .desc = "transparent background (PNG)" },
            .{ .name = "supersample", .kind = .number, .optional = true, .desc = "render at N× and downsample (1-4, default 1)" },
        },
        .examples = &.{ "save figure.png width 3000 transparent", "save view.png supersample 2", "save view.html", "save figure.zmc" },
        .undoable = false,
        .run = cmdSave,
    },
    .{
        .name = "frame",
        .summary = "Show a trajectory frame (1-based), or step through the frames",
        .usage = "frame [<n>|first|last|next|prev]",
        .args = &.{
            .{ .name = "which", .kind = .text, .optional = true, .desc = "frame number (1-based) or first / last / next / prev; nothing reports the current frame" },
        },
        .examples = &.{ "frame 120", "frame next", "frame last" },
        .undoable = false,
        .run = cmdFrame,
    },
    .{
        .name = "play",
        .summary = "Play the trajectory (frames per second, looping, interpolation), or stop",
        .usage = "play [fps N] [loop on|off] [interpolate on|off] | play stop | play toggle",
        .args = &.{
            .{ .name = "options", .kind = .text, .optional = true, .desc = "fps N, loop on|off, interpolate on|off; or stop / toggle" },
        },
        .examples = &.{ "play", "play fps 10 loop off", "play interpolate on", "play stop" },
        .undoable = false,
        .run = cmdPlay,
    },
    .{
        .name = "movie",
        .summary = "Render an animation: trajectory frames and/or a camera move (turntable, rock, or the camera path built with `camera path …`) to a .gif, .apng (no external tools), .mp4 (needs ffmpeg) or numbered PNGs",
        .usage = "movie <out.gif|out.apng|out.mp4|dir> [turntable [DEG]] [rock [DEG]] [path] [frames N] [from A] [to B] [step S] [fps F] [width W] [height H]",
        .args = &.{
            .{ .name = "out", .kind = .path, .desc = "output: .gif or .apng (built in), .mp4 (ffmpeg), or a directory for frame_0001.png …" },
            .{ .name = "options", .kind = .text, .optional = true, .desc = "turntable [degrees, default 360] rotates about the screen's vertical axis; rock [degrees, default 30] swings back and forth; path plays the camera path from the current camera (its duration × fps frames; `keyframes` is the same); frames N overrides the count (default 72 / 48); from / to / step play trajectory frames (1-based); fps (default 30); width / height" },
        },
        .examples = &.{ "movie turn.gif turntable", "movie rock.apng rock 40 frames 60", "camera path view ligand zoom 1.4 over 3; camera path turn y 180 over 4; movie fly.mp4 path fps 30 width 1280", "movie run.mp4 from 1 to 100 step 2", "movie frames/" },
        .undoable = false,
        .run = cmdMovie,
    },
    .{
        .name = "undo",
        .summary = "Undo the last command",
        .usage = "undo",
        .undoable = false,
        .run = cmdUndo,
    },
    .{
        .name = "redo",
        .summary = "Redo the last undone command",
        .usage = "redo",
        .undoable = false,
        .run = cmdRedo,
    },
    .{
        .name = "help",
        .summary = "List commands, or show the syntax of one command",
        .usage = "help [command]",
        .args = &.{.{ .name = "command", .kind = .command, .optional = true, .desc = "command name" }},
        .examples = &.{ "help", "help color" },
        .undoable = false,
        .run = cmdHelp,
    },
    .{
        .name = "run",
        .summary = "Run the commands in a script file, one per line (# starts a comment)",
        .usage = "run <file>",
        .args = &.{.{ .name = "file", .kind = .path, .desc = "script path (.zmol)" }},
        .examples = &.{"run setup.zmol"},
        .undoable = false,
        .run = cmdRun,
    },
    .{
        .name = "measure",
        .summary = "Measure a distance, angle or dihedral between atoms, per-residue SASA, or clear measurements",
        .usage = "measure distance|angle|dihedral <spec> | measure sasa [spec] | measure clear | measure list",
        .args = &.{
            .{ .name = "what", .kind = .choice, .choices = &.{ "distance", "angle", "dihedral", "sasa", "clear", "list" }, .desc = "distance needs 2 atoms, angle 3, dihedral 4 (use @ specifiers); sasa reports Å² per residue" },
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "atoms (the selection when omitted)" },
        },
        .examples = &.{ "measure distance :10@CA | :20@CA", "measure angle sel", "measure sasa ligand", "measure clear" },
        .undoable = false,
        .run = cmdMeasure,
    },
    .{
        .name = "hbonds",
        .summary = "Find hydrogen bonds (N/O donor–acceptor pairs) and draw them as dashes",
        .usage = "hbonds [spec] [cutoff <Å>] | hbonds clear",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "atoms involved (the selection, or everything when nothing is selected)" },
            .{ .name = "cutoff", .kind = .number, .optional = true, .desc = "donor–acceptor distance limit in Å (default 3.5)" },
        },
        .examples = &.{ "hbonds", "hbonds ligand cutoff 3.3", "hbonds clear" },
        .undoable = false,
        .run = cmdHbonds,
    },
    .{
        .name = "contacts",
        .summary = "List residues in contact with the given atoms (closest atom pair per residue pair)",
        .usage = "contacts [spec] [cutoff <Å>]",
        .args = &.{
            .{ .name = "spec", .kind = .spec, .optional = true, .desc = "atoms to look around (the selection, or everything when nothing is selected)" },
            .{ .name = "cutoff", .kind = .number, .optional = true, .desc = "atom–atom distance limit in Å (default 4.0)" },
        },
        .examples = &.{ "contacts ligand", "contacts /A:50 cutoff 5" },
        .undoable = false,
        .run = cmdContacts,
    },
    .{
        .name = "align",
        .summary = "Superpose a model onto a reference model by CA atoms (Kabsch) and report the RMSD",
        .usage = "align <model> [to] <reference>",
        .args = &.{
            .{ .name = "model", .kind = .spec, .desc = "the model that moves, e.g. #2" },
            .{ .name = "reference", .kind = .spec, .desc = "the model that stays, e.g. #1" },
        },
        .examples = &.{ "align #2 #1", "align #2 to #1" },
        .run = cmdAlign,
    },
    .{
        .name = "chat",
        .summary = "Chat tab account: log in (Claude subscription / GitHub Copilot / API key), log out, or show the status",
        .usage = "chat login [key] | chat code <code> | chat logout | chat status | chat cancel",
        .args = &.{
            .{ .name = "what", .kind = .choice, .choices = &.{ "login", "code", "logout", "status", "cancel" }, .desc = "login starts the provider's login (an API key may follow for anthropic/openai); code pastes the browser's code into a Claude login; cancel stops a login in progress" },
        },
        .examples = &.{ "chat status", "chat login", "chat logout" },
        .undoable = false,
        .run = cmdChat,
    },
    .{
        .name = "plugin",
        .summary = "List, load, unload, reload, approve or deny WASM plugins",
        .usage = "plugin list | plugin rescan | plugin load <dir> | plugin unload <name> | plugin reload <name> | plugin approve <name> | plugin deny <name>",
        .undoable = false,
        .run = cmdPlugin,
    },
    .{
        .name = "tab",
        .summary = "Tabs are independent sessions (structures, camera, selection, undo, results); switch, open, close or rename one",
        .usage = "tab <n> | tab new | tab close [n] | tab rename [n] <name>",
        .args = &.{
            .{ .name = "what", .kind = .choice, .choices = &.{ "new", "close", "rename" }, .optional = true, .desc = "new opens an empty tab and switches to it; close closes tab n (the current one without n); rename sets the title of tab n (the current one without n; an empty name restores the file name); a number alone switches" },
            .{ .name = "n", .kind = .number, .optional = true, .desc = "tab number, 1-based, as shown in the tab strip" },
            .{ .name = "name", .kind = .text, .optional = true, .desc = "the title shown in the tab strip (quote it if it has spaces)" },
        },
        .examples = &.{ "tab 2", "tab new; open 4hhb", "tab close", "tab rename \"apo form\"" },
        .undoable = false,
        .run = cmdTab,
    },
    .{
        .name = "reload",
        .summary = "Re-read every open file of this tab from disk, keeping the style, selection, camera, measurements and labels where the atom count still matches",
        .usage = "reload",
        .examples = &.{"reload"},
        .undoable = false,
        .run = cmdReload,
    },
    .{
        .name = "quit",
        .summary = "Exit zigmol",
        .usage = "quit",
        .undoable = false,
        .run = cmdQuit,
    },
};

// ---------------------------------------------------------------- helpers

fn parseRepr(name: []const u8) ?Repr {
    if (std.mem.eql(u8, name, "sticks")) return .{ .sticks = true };
    if (std.mem.eql(u8, name, "spheres")) return .{ .spheres = true };
    if (std.mem.eql(u8, name, "ballstick")) return .{ .ballstick = true };
    if (std.mem.eql(u8, name, "lines")) return .{ .lines = true };
    if (std.mem.eql(u8, name, "cartoon")) return .{ .cartoon = true };
    if (std.mem.eql(u8, name, "surface")) return .{ .surface = true };
    return null;
}

fn reprNote(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "surface")) return " (surface is computed in the background)";
    return "";
}

fn parseBool(text: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(text, "on") or std.ascii.eqlIgnoreCase(text, "true") or std.ascii.eqlIgnoreCase(text, "yes") or std.mem.eql(u8, text, "1")) return true;
    if (std.ascii.eqlIgnoreCase(text, "off") or std.ascii.eqlIgnoreCase(text, "false") or std.ascii.eqlIgnoreCase(text, "no") or std.mem.eql(u8, text, "0")) return false;
    return null;
}

/// Centroid and radius of the atoms in `set` (null when empty).
fn setBounds(ctx: *Context, set: spec.Set) ?struct { center: math.Vec3, radius: f32 } {
    var sum: math.Vec3 = .{ 0, 0, 0 };
    var n: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        var it = set.masks[mi].iterator(.{});
        while (it.next()) |i| {
            const p = m.atomPos(i);
            sum += math.Vec3{ p[0], p[1], p[2] };
            n += 1;
        }
    }
    if (n == 0) return null;
    const center = sum / @as(math.Vec3, @splat(@floatFromInt(n)));
    var r2: f32 = 0;
    for (ctx.models(), 0..) |m, mi| {
        var it = set.masks[mi].iterator(.{});
        while (it.next()) |i| {
            const p = m.atomPos(i);
            const d = math.Vec3{ p[0], p[1], p[2] } - center;
            r2 = @max(r2, math.dot(d, d));
        }
    }
    return .{ .center = center, .radius = @sqrt(r2) };
}

// ---------------------------------------------------------------- commands

fn cmdOpen(ctx: *Context, args: *Args) RunError!Result {
    const tok = args.next() orelse return ctx.fail(null, "usage: open <file|PDB id|session.zms>", .{});
    try ctx.rejectExtra(args);
    const eng = ctx.engine;
    if (std.ascii.eqlIgnoreCase(std.fs.path.extension(tok.text), ".zms")) return openSession(ctx, tok);
    if (trajectory.detect(tok.text)) |fmt| return openTrajectory(ctx, tok, fmt);
    // interactive, lone `open`: load on a thread so the window keeps responding (the app finishes it)
    if (eng.async_open and eng.single_statement and (ctx.source == .gui or ctx.source == .cmd) and tok.text.len < 1024) {
        var req: @import("engine.zig").OpenRequest = .{};
        @memcpy(req.path_buf[0..tok.text.len], tok.text);
        req.path_len = tok.text.len;
        eng.pending_opens.append(eng.gpa, req) catch return error.OutOfMemory;
        return ctx.ok(0, "loading {s} …", .{tok.text});
    }
    var timing: loader.Timing = .{};
    const s = loader.open(eng.gpa, eng.io, tok.text, eng.cache_dir, &timing) catch |e| {
        return ctx.fail(tok.pos, "cannot open '{s}': {s}", .{ tok.text, @errorName(e) });
    };
    const index = eng.scene.addModel(s) catch |e| {
        s.deinit();
        eng.gpa.destroy(s);
        return ctx.fail(null, "cannot add model: {s}", .{@errorName(e)});
    };
    eng.s.last_timing = timing;
    eng.clearHistory();
    eng.models_changed = true;
    if (std.fs.path.dirname(s.source)) |dir| {
        if (eng.last_opened_dir) |d| eng.gpa.free(d);
        eng.last_opened_dir = eng.gpa.dupe(u8, dir) catch null;
    }
    // startup.preset (setting.json) is applied to the first model; preset 1 is the default style itself
    const startup = eng.settings.getKey("startup.preset").?.integer;
    if (startup > 1 and startup <= presets.len and eng.scene.models.items.len == 1) {
        applyPreset(ctx, @intCast(startup)) catch |e| if (e == error.OutOfMemory) return e;
        eng.clearHistory();
    }
    log.info("open {s}: read {d:.0} ms, parse {d:.0} ms, bonds {d:.0} ms", .{ tok.text, timing.read_ms, timing.parse_ms, timing.bonds_ms });
    return ctx.ok(s.atomCount(), "#{d} {s}: {d} atoms, {d} residues, {d} chains, {d} bonds, {d} frame(s)", .{
        index + 1, s.name, s.atomCount(), s.residues.len, s.chains.len, s.bonds.len, s.frameCount(),
    });
}

const session = @import("../io/session.zig");
const html_export = @import("../io/html_export.zig");
const trajectory = @import("../io/trajectory.zig");
const sasa_mod = @import("../core/sasa.zig");

/// `open file.zms`: replace the scene with the saved one (sources are re-read).
fn openSession(ctx: *Context, tok: @import("engine.zig").Token) RunError!Result {
    const eng = ctx.engine;
    const text = std.Io.Dir.cwd().readFileAlloc(eng.io, tok.text, ctx.arena, .limited(64 << 20)) catch |e| return ctx.fail(tok.pos, "cannot read '{s}': {s}", .{ tok.text, @errorName(e) });
    const sess = session.parse(ctx.arena, text) catch |e| return ctx.fail(tok.pos, "'{s}' is not a zigmol session: {s}", .{ tok.text, @errorName(e) });
    return restoreSession(ctx, sess, "restored session", tok.text);
}

/// `reload`: snapshot the scene as a session (strings copied, the models are about to go),
/// then re-open every source and put the style back.
fn cmdReload(ctx: *Context, args: *Args) RunError!Result {
    try ctx.rejectExtra(args);
    try ctx.requireModels();
    const eng = ctx.engine;
    var sess = session.capture(ctx.arena, eng.scene) catch return error.OutOfMemory;
    const models = ctx.arena.dupe(session.ModelState, sess.models) catch return error.OutOfMemory;
    for (models) |*ms| {
        ms.source = ctx.arena.dupe(u8, ms.source) catch return error.OutOfMemory;
        ms.name = ctx.arena.dupe(u8, ms.name) catch return error.OutOfMemory;
        ms.trajectory = ctx.arena.dupe(u8, ms.trajectory) catch return error.OutOfMemory;
    }
    sess.models = models;
    const texts = ctx.arena.dupe(session.TextState, sess.texts) catch return error.OutOfMemory;
    for (texts) |*ts| ts.text = ctx.arena.dupe(u8, ts.text) catch return error.OutOfMemory;
    sess.texts = texts;
    return restoreSession(ctx, sess, "reloaded", "");
}

/// Replace the scene with `sess`: every model is read from its source again and gets its
/// saved style when the atom count still matches; then camera, view, measurements and labels.
fn restoreSession(ctx: *Context, sess: session.Session, what: []const u8, label: []const u8) RunError!Result {
    const eng = ctx.engine;
    eng.scene.closeAll();
    eng.s.clearResults(eng.gpa);
    var restyled: usize = 0;
    for (sess.models) |ms| {
        var timing: loader.Timing = .{};
        const s = loader.open(eng.gpa, eng.io, ms.source, eng.cache_dir, &timing) catch |e| blk: {
            // fetched entries may live in another cache: retry by name (PDB id)
            if (ms.name.len > 0 and !std.mem.eql(u8, ms.name, ms.source)) {
                break :blk loader.open(eng.gpa, eng.io, ms.name, eng.cache_dir, &timing) catch |e2| return ctx.fail(null, "session: cannot open '{s}': {s}", .{ ms.source, @errorName(e2) });
            }
            return ctx.fail(null, "session: cannot open '{s}': {s}", .{ ms.source, @errorName(e) });
        };
        _ = eng.scene.addModel(s) catch |e| {
            s.deinit();
            eng.gpa.destroy(s);
            return ctx.fail(null, "cannot add model: {s}", .{@errorName(e)});
        };
        if (session.applyModel(ms, s)) restyled += 1 else log.warn("session: {s} has {d} atoms now, {d} when saved — default style applied", .{ ms.source, s.atomCount(), ms.atoms });
        if (ms.trajectory.len > 0) {
            if (trajectory.detect(ms.trajectory)) |fmt| {
                if (trajectory.Lazy.open(eng.gpa, eng.io, ms.trajectory, fmt, s.atomCount(), .{})) |lz| {
                    trajectory.attachLazy(s, lz) catch lz.deinit();
                    s.trajectory_source = s.allocator().dupe(u8, ms.trajectory) catch "";
                    s.current_frame = @min(ms.frame, @as(u32, @intCast(s.frameCount() - 1)));
                } else |e| log.warn("session: cannot read trajectory '{s}': {s}", .{ ms.trajectory, @errorName(e) });
            }
        }
    }
    session.applyScene(sess, eng.scene) catch return error.OutOfMemory;
    eng.clearHistory();
    eng.models_changed = true;
    eng.needs_redraw = true;
    return ctx.ok(eng.scene.atomCount(), "{s}{s}{s}: {d} model(s), {d} measurement(s)", .{ what, if (label.len > 0) " " else "", label, sess.models.len, sess.measures.len });
}

/// `open x.xtc|.dcd|.nc`: attach the frames to the last model (same atom count required).
fn openTrajectory(ctx: *Context, tok: @import("engine.zig").Token, fmt: trajectory.Format) RunError!Result {
    const eng = ctx.engine;
    try ctx.requireModels();
    const s = eng.scene.models.items[eng.scene.models.items.len - 1];
    const lz = trajectory.Lazy.open(eng.gpa, eng.io, tok.text, fmt, s.atomCount(), .{}) catch |e| {
        if (e == error.AtomCountMismatch) return ctx.fail(tok.pos, "'{s}' has a different atom count than #{d} ({d} atoms)", .{ tok.text, eng.scene.models.items.len, s.atomCount() });
        return ctx.fail(tok.pos, "cannot read '{s}': {s}", .{ tok.text, @errorName(e) });
    };
    trajectory.attachLazy(s, lz) catch |e| {
        lz.deinit();
        return ctx.fail(null, "cannot attach: {s}", .{@errorName(e)});
    };
    s.trajectory_source = s.allocator().dupe(u8, tok.text) catch return error.OutOfMemory;
    eng.s.playback.pos = 0;
    eng.s.playback.playing = false;
    eng.setFrame(0);
    eng.clearHistory();
    eng.models_changed = true;
    return ctx.ok(s.atomCount(), "trajectory {s}: {d} frames for #{d} ({d} atoms, {d} MB cached)", .{ tok.text, s.frameCount(), eng.scene.models.items.len, s.atomCount(), lz.memoryBytes() >> 20 });
}

fn cmdRenumber(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const set = (try ctx.parseSpec(args)) orelse return ctx.fail(args.i, "expected a specifier (e.g. /A) before the offset", .{});
    const tok = args.next() orelse return ctx.fail(args.i, "expected +n, -n or 'start N'", .{});
    var offset: ?i32 = null;
    var start: ?i32 = null;
    if (std.mem.eql(u8, tok.text, "start")) {
        const v = args.next() orelse return ctx.fail(args.i, "expected a number after 'start'", .{});
        start = std.fmt.parseInt(i32, v.text, 10) catch return ctx.fail(v.pos, "expected an integer, got '{s}'", .{v.text});
    } else {
        offset = std.fmt.parseInt(i32, tok.text, 10) catch return ctx.fail(tok.pos, "expected +n, -n or 'start N', got '{s}'", .{tok.text});
    }
    try ctx.rejectExtra(args);
    var chains: usize = 0;
    var residues: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        if (set.masks[mi].count() == 0) continue;
        var touched = false;
        for (m.chains) |*ch| {
            if (ch.residue_count == 0) continue;
            const r0 = m.residues[ch.residue_start];
            const r1 = m.residues[ch.residue_start + ch.residue_count - 1];
            var hit = false;
            for (r0.atom_start..r1.atom_start + r1.atom_count) |i| if (set.masks[mi].isSet(i)) {
                hit = true;
                break;
            };
            if (!hit) continue;
            if (!touched) {
                try ctx.beginEdit(mi, .numbering);
                touched = true;
            }
            const delta: i32 = offset orelse @truncate(@as(i64, start.?) - r0.seq);
            for (m.residues[ch.residue_start .. ch.residue_start + ch.residue_count]) |*r| r.seq +%= delta;
            chains += 1;
            residues += ch.residue_count;
        }
        if (touched) ctx.engine.markDirtyPublic(.numbering);
    }
    if (chains == 0) return ctx.fail(null, "no atoms match", .{});
    if (offset) |d| return ctx.ok(residues, "renumbered {d} chain(s) by {s}{d} ({d} residues)", .{ chains, if (d >= 0) "+" else "", d, residues });
    return ctx.ok(residues, "renumbered {d} chain(s) to start at {d} ({d} residues)", .{ chains, start.?, residues });
}

fn cmdFrame(ctx: *Context, args: *Args) RunError!Result {
    const eng = ctx.engine;
    try ctx.requireModels();
    const n = eng.frameCount();
    const cur = eng.currentFrame();
    const tok = args.next() orelse return ctx.ok(0, "frame {d} / {d}", .{ cur + 1, n });
    try ctx.rejectExtra(args);
    var target: usize = cur;
    if (std.mem.eql(u8, tok.text, "first")) {
        target = 0;
    } else if (std.mem.eql(u8, tok.text, "last")) {
        target = n - 1;
    } else if (std.mem.eql(u8, tok.text, "next")) {
        target = if (cur + 1 < n) cur + 1 else if (eng.s.playback.loop) 0 else cur;
    } else if (std.mem.eql(u8, tok.text, "prev")) {
        target = if (cur > 0) cur - 1 else if (eng.s.playback.loop) n - 1 else 0;
    } else {
        const v = std.fmt.parseInt(usize, tok.text, 10) catch return ctx.failUnknown(tok, "frame", spec.closest(tok.text, &.{ "first", "last", "next", "prev" }, 2));
        if (v < 1 or v > n) return ctx.fail(tok.pos, "frame must be 1-{d}", .{n});
        target = v - 1;
    }
    eng.s.playback.pos = @floatFromInt(target);
    eng.setFrame(target);
    return ctx.ok(0, "frame {d} / {d}", .{ target + 1, n });
}

fn parseOnOff(ctx: *Context, args: *Args, what: []const u8) RunError!bool {
    const v = args.next() orelse return ctx.fail(args.i, "expected on or off after '{s}'", .{what});
    if (std.mem.eql(u8, v.text, "on")) return true;
    if (std.mem.eql(u8, v.text, "off")) return false;
    return ctx.failUnknown(v, what, spec.closest(v.text, &.{ "on", "off" }, 1));
}

fn cmdPlay(ctx: *Context, args: *Args) RunError!Result {
    const eng = ctx.engine;
    try ctx.requireModels();
    const pb = &eng.s.playback;
    var start = true;
    while (args.next()) |tok| {
        if (std.mem.eql(u8, tok.text, "stop")) {
            start = false;
        } else if (std.mem.eql(u8, tok.text, "toggle")) {
            start = !pb.playing;
        } else if (std.mem.eql(u8, tok.text, "fps")) {
            const v = args.next() orelse return ctx.fail(args.i, "expected a number after 'fps'", .{});
            const f = std.fmt.parseFloat(f32, v.text) catch return ctx.fail(v.pos, "expected a number, got '{s}'", .{v.text});
            if (!(f > 0 and f <= 1000)) return ctx.fail(v.pos, "fps must be between 0 and 1000", .{});
            pb.fps = f;
        } else if (std.mem.eql(u8, tok.text, "loop")) {
            pb.loop = try parseOnOff(ctx, args, "loop");
        } else if (std.mem.eql(u8, tok.text, "interpolate")) {
            pb.interpolate = try parseOnOff(ctx, args, "interpolate");
        } else {
            return ctx.failUnknown(tok, "play option", spec.closest(tok.text, &.{ "stop", "toggle", "fps", "loop", "interpolate" }, 2));
        }
    }
    const n = eng.frameCount();
    if (start and n < 2) return ctx.fail(null, "no trajectory loaded (open a .xtc / .dcd / .nc file, or a multi-model .cif / .pdb, first)", .{});
    if (start) {
        pb.pos = @floatFromInt(eng.currentFrame());
        pb.playing = true;
        eng.needs_redraw = true;
        return ctx.ok(0, "playing {d} frames at {d:.0} fps{s}{s}", .{ n, pb.fps, if (pb.loop) ", looping" else "", if (pb.interpolate) ", interpolated" else "" });
    }
    pb.playing = false;
    eng.setFrame(eng.currentFrame());
    return ctx.ok(0, "stopped at frame {d} / {d}", .{ eng.currentFrame() + 1, n });
}

fn cmdMovie(ctx: *Context, args: *Args) RunError!Result {
    const eng = ctx.engine;
    try ctx.requireModels();
    const usage_text = "usage: movie <out.gif|out.apng|out.mp4|dir> [turntable [DEG]] [rock [DEG]] [path] [frames N] [from A] [to B] [step S] [fps F] [width W] [height H]";
    const out = args.next() orelse return ctx.fail(null, "{s}", .{usage_text});
    if (out.text.len >= 400) return ctx.fail(out.pos, "path too long", .{});
    const extra = std.mem.trim(u8, args.line[args.i..], " \t");
    const n = eng.frameCount();
    var from: usize = 0;
    var to: usize = 0;
    var step: usize = 1;
    var fps: u32 = 30;
    var width: u32 = 0;
    var height: u32 = 0;
    var frames: usize = 0;
    const Anim = enum { none, turntable, rock, path };
    var anim: Anim = .none;
    var degrees: f32 = 360;
    while (args.next()) |tok| {
        if (std.mem.eql(u8, tok.text, "path") or std.mem.eql(u8, tok.text, "keyframes")) {
            anim = .path;
            continue;
        }
        if (std.mem.eql(u8, tok.text, "turntable") or std.mem.eql(u8, tok.text, "rock")) {
            anim = if (tok.text[0] == 't') .turntable else .rock;
            degrees = if (anim == .turntable) 360 else 30;
            if (args.peek()) |p| if (std.fmt.parseFloat(f32, p.text)) |d| {
                if (!(d > 0 and d <= 3600)) return ctx.fail(p.pos, "{s}: degrees must be between 0 and 3600", .{tok.text});
                degrees = d;
                _ = args.next();
            } else |_| {};
            continue;
        }
        const v = args.next() orelse return ctx.fail(args.i, "expected a number after '{s}'", .{tok.text});
        const num = std.fmt.parseInt(u32, v.text, 10) catch return ctx.fail(v.pos, "expected an integer, got '{s}'", .{v.text});
        if (std.mem.eql(u8, tok.text, "from")) {
            from = num;
        } else if (std.mem.eql(u8, tok.text, "to")) {
            to = num;
        } else if (std.mem.eql(u8, tok.text, "step")) {
            step = num;
        } else if (std.mem.eql(u8, tok.text, "fps")) {
            fps = num;
        } else if (std.mem.eql(u8, tok.text, "width")) {
            width = num;
        } else if (std.mem.eql(u8, tok.text, "height")) {
            height = num;
        } else if (std.mem.eql(u8, tok.text, "frames")) {
            frames = num;
        } else {
            return ctx.failUnknown(tok, "movie option", spec.closest(tok.text, &.{ "turntable", "rock", "path", "frames", "from", "to", "step", "fps", "width", "height" }, 2));
        }
    }
    const traj = from != 0 or to != 0 or (anim == .none and n > 1);
    if (traj) {
        if (from == 0) from = 1;
        if (to == 0) to = n;
        if (from < 1 or to > n or from > to) return ctx.fail(null, "frames must satisfy 1 <= from <= to <= {d}", .{n});
        if (step < 1) return ctx.fail(null, "step must be at least 1", .{});
    } else if (anim == .none) {
        return ctx.fail(null, "nothing to animate: the model has one frame; add turntable, rock or path", .{});
    }
    if (fps < 1 or fps > 240) return ctx.fail(null, "fps must be between 1 and 240", .{});
    const path = eng.s.path.items;
    const path_secs = camera_path.duration(path);
    if (anim == .path) {
        if (path.len == 0) return ctx.fail(null, "the camera path is empty: add segments with `camera path …` (or `camera keyframe add`)", .{});
        if (!(path_secs > 0)) return ctx.fail(null, "the camera path has no duration (every segment is a jump): give a segment `over <seconds>`", .{});
    }
    var count: usize = if (traj) (to - from) / step + 1 else if (frames > 0) frames else switch (anim) {
        .turntable => 72,
        .rock => 48,
        .path => @max(2, @as(usize, @intFromFloat(@round(path_secs * @as(f32, @floatFromInt(fps)))))),
        .none => 60,
    };
    if (traj and frames > 0) count = @min(count, frames);
    if (count < 1 or count > 100_000) return ctx.fail(null, "frames must be between 1 and 100000", .{});

    const ext = std.fs.path.extension(out.text);
    const Format = @import("engine.zig").MovieRequest.Format;
    const format: ?Format = if (std.ascii.eqlIgnoreCase(ext, ".mp4")) .mp4 else if (std.ascii.eqlIgnoreCase(ext, ".gif")) .gif else if (std.ascii.eqlIgnoreCase(ext, ".apng") or std.ascii.eqlIgnoreCase(ext, ".png")) .apng else null;
    const to_encoder = format == .gif or format == .apng;
    const movie_index: u32 = @intCast(eng.pending_movies.items.len);
    var dir_buf: [512]u8 = undefined;
    const dir: []const u8 = if (format == .mp4)
        std.fmt.bufPrint(&dir_buf, "{s}/movie-frames/{d}", .{ eng.cache_dir, movie_index }) catch return ctx.fail(out.pos, "path too long", .{})
    else if (format == null)
        std.mem.trimEnd(u8, out.text, "/\\")
    else
        "";
    if (eng.wantsSavePrompt(ctx.source, out.text)) return deferToDialog(ctx, .movie, out, extra);
    if (!to_encoder) std.Io.Dir.cwd().createDirPath(eng.io, dir) catch |e| return ctx.fail(out.pos, "cannot create '{s}': {s}", .{ dir, @errorName(e) });

    const base = ctx.scene().camera;
    for (0..count) |i| {
        var req: @import("engine.zig").SaveRequest = .{ .width = width, .height = height, .movie = if (to_encoder) movie_index else null };
        if (traj) req.frame = @intCast(from - 1 + i * step);
        const fi: f32 = @floatFromInt(i);
        const fc: f32 = @floatFromInt(count);
        switch (anim) {
            .none => {},
            .turntable => {
                var c = base;
                c.turn(1, std.math.degreesToRadians(degrees * fi / fc));
                req.camera = c;
            },
            .rock => {
                var c = base;
                c.turn(1, std.math.degreesToRadians(degrees / 2 * @sin(2 * std.math.pi * fi / fc)));
                req.camera = c;
            },
            .path => req.camera = camera_path.sample(path, base, if (count > 1) path_secs * fi / (fc - 1) else path_secs),
        }
        if (!to_encoder) {
            const p = std.fmt.bufPrint(&req.path_buf, "{s}/frame_{d:0>4}.png", .{ dir, i + 1 }) catch return ctx.fail(out.pos, "path too long", .{});
            req.path_len = p.len;
        }
        eng.pending_saves.append(eng.gpa, req) catch return error.OutOfMemory;
    }
    if (format) |f| {
        var mr: @import("engine.zig").MovieRequest = .{ .fps = fps, .count = @intCast(count), .format = f };
        @memcpy(mr.out_buf[0..out.text.len], out.text);
        mr.out_len = out.text.len;
        @memcpy(mr.dir_buf[0..dir.len], dir);
        mr.dir_len = dir.len;
        eng.pending_movies.append(eng.gpa, mr) catch return error.OutOfMemory;
        return ctx.ok(0, "rendering {d} frames for {s} ({d} fps)", .{ count, out.text, fps });
    }
    return ctx.ok(0, "rendering {d} frames to {s}/frame_0001.png …", .{ count, dir });
}

fn cmdClose(ctx: *Context, args: *Args) RunError!Result {
    const eng = ctx.engine;
    if (eng.scene.models.items.len == 0) return ctx.ok(0, "no models open", .{});
    const set = try ctx.parseSpec(args);
    try ctx.rejectExtra(args);
    var closed: usize = 0;
    var i = eng.scene.models.items.len;
    while (i > 0) {
        i -= 1;
        const hit = if (set) |s| s.masks[i].count() > 0 else true;
        if (!hit) continue;
        eng.scene.removeModel(i);
        closed += 1;
    }
    if (closed == 0) return ctx.fail(null, "no model matches", .{});
    eng.clearHistory();
    eng.models_changed = true;
    eng.needs_redraw = true;
    return ctx.ok(closed, "closed {d} model(s)", .{closed});
}

fn cmdSelect(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const models = ctx.models();
    const Mode = enum { replace, add, subtract, clear };
    var mode: Mode = .replace;
    if (args.peek()) |tok| {
        if (std.mem.eql(u8, tok.text, "add")) mode = .add else if (std.mem.eql(u8, tok.text, "subtract")) mode = .subtract else if (std.mem.eql(u8, tok.text, "clear")) mode = .clear;
        if (mode != .replace) _ = args.next();
    }
    if (mode == .clear) {
        try ctx.rejectExtra(args);
        try ctx.beginSelection();
        for (models) |m| m.selected.unsetAll();
        ctx.scene().dirty.colors = true;
        return ctx.ok(0, "selection cleared", .{});
    }
    const set = (try ctx.parseSpec(args)) orelse {
        if (mode != .replace) return ctx.fail(args.i, "expected an atom specifier after '{s}'", .{@tagName(mode)});
        if (args.peek()) |tok| return ctx.failUnknown(tok, "keyword", spec.suggestKeyword(tok.text));
        const n = ctx.scene().selectedCount();
        const sel = try spec.Set.fromSelection(ctx.arena, models);
        return ctx.ok(n, "{d} atoms in {d} residues selected", .{ n, sel.residueCount(models) });
    };
    try ctx.rejectExtra(args);
    try ctx.beginSelection();
    for (models, 0..) |m, i| {
        switch (mode) {
            .replace => {
                m.selected.unsetAll();
                m.selected.setUnion(set.masks[i]);
            },
            .add => m.selected.setUnion(set.masks[i]),
            .subtract => {
                var inv = set.masks[i];
                inv.toggleAll();
                m.selected.setIntersection(inv);
            },
            .clear => unreachable,
        }
    }
    ctx.scene().dirty.colors = true;
    const n = ctx.scene().selectedCount();
    const sel = try spec.Set.fromSelection(ctx.arena, models);
    return ctx.ok(n, "{d} atoms in {d} residues selected", .{ n, sel.residueCount(models) });
}

fn applyRepr(ctx: *Context, set: spec.Set, repr: ?Repr, show: bool) RunError!usize {
    var n: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        if (set.masks[mi].count() == 0) continue;
        try ctx.beginEdit(mi, .repr);
        var it = set.masks[mi].iterator(.{});
        while (it.next()) |i| {
            if (repr) |r| {
                const bits: u8 = @bitCast(r);
                const cur: u8 = @bitCast(m.atom_repr[i]);
                m.atom_repr[i] = @bitCast(if (show) cur | bits else cur & ~bits);
            } else {
                m.atom_repr[i] = Repr.none;
            }
            n += 1;
        }
    }
    ctx.scene().dirty.geometry = true;
    return n;
}

fn cmdShow(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const set = try ctx.target(args);
    var name: []const u8 = "sticks";
    if (args.next()) |tok| {
        if (parseRepr(tok.text) == null) return ctx.failUnknown(tok, "representation", spec.closest(tok.text, &registry.repr_names, 2));
        name = tok.text;
    }
    try ctx.rejectExtra(args);
    const repr = parseRepr(name).?;
    const n = try applyRepr(ctx, set, repr, true);
    return ctx.ok(n, "{d} atoms shown as {s}{s}", .{ n, name, reprNote(name) });
}

fn cmdHide(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const set = try ctx.target(args);
    var repr: ?Repr = null;
    var name: []const u8 = "all representations";
    if (args.next()) |tok| {
        repr = if (std.mem.eql(u8, tok.text, "atoms"))
            Repr{ .sticks = true, .spheres = true, .ballstick = true, .lines = true }
        else
            parseRepr(tok.text) orelse return ctx.failUnknown(tok, "representation", spec.closest(tok.text, &registry.repr_names, 2));
        name = tok.text;
    }
    try ctx.rejectExtra(args);
    const n = try applyRepr(ctx, set, repr, false);
    return ctx.ok(n, "{d} atoms hidden ({s})", .{ n, name });
}

const glow_layer_names = [_][]const u8{ "atom", "cartoon", "surface" };

fn parseGlowLayer(ctx: *Context, tok: @import("engine.zig").Token) RunError!structure.Layer {
    const layer = parseLayer(tok.text) orelse return ctx.failUnknown(tok, "representation", spec.closest(tok.text, &glow_layer_names, 2));
    if (layer == .labels) return ctx.fail(tok.pos, "labels have no {s}: atom, cartoon or surface", .{"glow or outline"});
    return layer;
}

const Attr = structure.Structure.Attr;

fn attrEditKind(attr: Attr, layer: structure.Layer) @import("engine.zig").EditKind {
    return switch (attr) {
        .glow => switch (layer) {
            .atom => .glow,
            .cartoon => .cartoon_glow,
            .surface => .surface_glow,
            .labels => unreachable,
        },
        .outline => switch (layer) {
            .atom => .outline,
            .cartoon => .cartoon_outline,
            .surface => .surface_outline,
            .labels => unreachable,
        },
    };
}

/// Write `value` into one glow / outline layer of model `mi` for the masked atoms (undo recorded).
fn attrLayer(ctx: *Context, m: *structure.Structure, mi: usize, attr: Attr, layer: structure.Layer, mask: *const std.DynamicBitSetUnmanaged, value: u8) RunError!void {
    const arr = m.ensureAttrLayer(attr, layer) catch return error.OutOfMemory;
    try ctx.beginEdit(mi, attrEditKind(attr, layer));
    var it = mask.iterator(.{});
    while (it.next()) |i| arr[i] = value;
}

/// `glow` and `outline`: `<cmd> [spec] [on|off|<0-100>] [atom|cartoon|surface]`.
fn runAttr(ctx: *Context, args: *Args, attr: Attr) RunError!Result {
    try ctx.requireModels();
    // `<cmd> off [layer]` alone clears every atom
    if (args.peek()) |tok| if (std.mem.eql(u8, tok.text, "off")) {
        _ = args.next();
        var only: ?structure.Layer = null;
        if (args.next()) |lt| only = try parseGlowLayer(ctx, lt);
        try ctx.rejectExtra(args);
        var n: usize = 0;
        for (ctx.models(), 0..) |m, mi| {
            inline for (.{ structure.Layer.atom, structure.Layer.cartoon, structure.Layer.surface }) |layer| {
                if ((only orelse layer) == layer) if (m.layerAttrOwn(attr, layer)) |own| {
                    try ctx.beginEdit(mi, attrEditKind(attr, layer));
                    @memset(own, 0);
                };
            }
            n += m.atomCount();
        }
        ctx.scene().dirty.colors = true;
        return ctx.ok(n, "{s} off ({s})", .{ attr.name(), if (only) |l| l.name() else "all representations" });
    };
    const set = try ctx.target(args);
    var strength: f32 = 100;
    var layer: ?structure.Layer = null;
    if (args.next()) |tok| {
        if (parseLayer(tok.text) != null) {
            layer = try parseGlowLayer(ctx, tok);
        } else {
            if (std.mem.eql(u8, tok.text, "off")) {
                strength = 0;
            } else if (std.mem.eql(u8, tok.text, "on")) {
                strength = 100;
            } else {
                strength = std.fmt.parseFloat(f32, tok.text) catch return ctx.fail(tok.pos, "expected a strength 0-100, on or off, got '{s}'", .{tok.text});
                if (!(strength >= 0 and strength <= 100)) return ctx.fail(tok.pos, "strength must be between 0 and 100", .{});
            }
            if (args.next()) |lt| layer = try parseGlowLayer(ctx, lt);
        }
    }
    try ctx.rejectExtra(args);
    const value: u8 = @intFromFloat(@round(255.0 * strength / 100.0));
    var n: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        if (set.masks[mi].count() == 0) continue;
        const mask = &set.masks[mi];
        if (layer) |l| {
            try attrLayer(ctx, m, mi, attr, l, mask, value);
        } else {
            // the atoms, and the layers that have their own
            try attrLayer(ctx, m, mi, attr, .atom, mask, value);
            inline for (.{ structure.Layer.cartoon, structure.Layer.surface }) |l| {
                if (m.layerAttrOwn(attr, l) != null) try attrLayer(ctx, m, mi, attr, l, mask, value);
            }
        }
        n += mask.count();
    }
    ctx.scene().dirty.colors = true;
    const where = if (layer) |l| l.name() else "all representations";
    return switch (attr) {
        .glow => ctx.ok(n, "{d} atoms glow {d:.0}% ({s})", .{ n, strength, where }),
        .outline => ctx.ok(n, "{d} atoms outlined {d:.0}% ({s})", .{ n, strength, where }),
    };
}

fn cmdGlow(ctx: *Context, args: *Args) RunError!Result {
    return runAttr(ctx, args, .glow);
}

fn cmdOutline(ctx: *Context, args: *Args) RunError!Result {
    return runAttr(ctx, args, .outline);
}

fn cmdTransparency(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const set = try ctx.target(args);
    const tok = args.next() orelse return ctx.fail(args.i, "expected a percentage (0-100)", .{});
    const pct = std.fmt.parseFloat(f32, tok.text) catch return ctx.fail(tok.pos, "expected a percentage, got '{s}'", .{tok.text});
    if (!(pct >= 0 and pct <= 100)) return ctx.fail(tok.pos, "percentage must be between 0 and 100", .{});
    var layer: structure.Layer = .surface;
    if (args.next()) |lt| {
        layer = parseLayer(lt.text) orelse return ctx.failUnknown(lt, "representation", spec.closest(lt.text, &.{ "surface", "cartoon", "atom" }, 2));
        if (layer == .labels) return ctx.fail(lt.pos, "labels have no transparency", .{});
    }
    try ctx.rejectExtra(args);
    const alpha: u8 = @intFromFloat(@round(255.0 * (1.0 - pct / 100.0)));
    var n: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        if (set.masks[mi].count() == 0) continue;
        // the alpha lives in the layer's colors (the surface layer gets its own array here)
        const colors = m.ensureLayer(layer) catch return error.OutOfMemory;
        try ctx.beginEdit(mi, editKindOf(layer));
        var it = set.masks[mi].iterator(.{});
        while (it.next()) |i| colors[i][3] = alpha;
        n += set.masks[mi].count();
    }
    ctx.scene().dirty.colors = true;
    return ctx.ok(n, "{d} atoms {d:.0}% transparent ({s})", .{ n, pct, layer.name() });
}

fn parseLayer(name: []const u8) ?structure.Layer {
    for (structure.layer_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @enumFromInt(i);
    return null;
}

fn editKindOf(layer: structure.Layer) @import("engine.zig").EditKind {
    return switch (layer) {
        .atom => .colors,
        .cartoon => .cartoon_colors,
        .surface => .surface_colors,
        .labels => .label_colors,
    };
}

const ColorValue = union(enum) { scheme: schemes.Scheme, rgb: color.Rgba, auto };

/// Write `value` into one color layer of model `mi` for the masked atoms (undo recorded).
fn colorLayer(ctx: *Context, m: *structure.Structure, mi: usize, layer: structure.Layer, mask: *const std.DynamicBitSetUnmanaged, value: ColorValue) RunError!void {
    const colors = m.ensureLayer(layer) catch return error.OutOfMemory;
    try ctx.beginEdit(mi, editKindOf(layer));
    switch (value) {
        .scheme => |sc| if (schemes.applyTo(m, colors, mask, sc)) |info| {
            ctx.scene().legend = info;
        },
        .rgb => |rgba| {
            schemes.fillTo(colors, mask, rgba.rgb);
            // `#rrggbbaa` sets the transparency too (labels have none)
            if (rgba.alpha) |a| if (layer != .labels) {
                var it = mask.iterator(.{});
                while (it.next()) |i| colors[i][3] = a;
            };
        },
        .auto => {
            var it = mask.iterator(.{});
            while (it.next()) |i| colors[i] = if (layer == .labels) .{ 0, 0, 0, structure.label_auto_alpha } else m.atom_color[i];
            return;
        },
    }
    if (layer == .labels) {
        // an explicit label color replaces the automatic one
        var it = mask.iterator(.{});
        while (it.next()) |i| colors[i][3] = 255;
    }
}

fn cmdColor(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const set = try ctx.target(args);
    const tok = args.next() orelse return ctx.fail(args.i, "expected a color or scheme", .{});
    var layer: ?structure.Layer = null;
    if (args.next()) |lt| {
        layer = parseLayer(lt.text) orelse return ctx.failUnknown(lt, "representation", spec.closest(lt.text, &structure.layer_names, 2));
    }
    try ctx.rejectExtra(args);
    const value: ColorValue = if (std.meta.stringToEnum(schemes.Scheme, tok.text)) |sc|
        .{ .scheme = sc }
    else if (std.mem.eql(u8, tok.text, "auto"))
        .auto
    else
        .{ .rgb = color.parseRgba(tok.text) orelse {
            const suggestion = color.suggest(tok.text) orelse spec.closest(tok.text, &schemes.scheme_names, 2);
            return ctx.failUnknown(tok, "color", suggestion);
        } };
    if (value == .auto and (layer == null or layer == .atom)) return ctx.fail(tok.pos, "auto applies to one layer: cartoon, surface or labels", .{});
    var n: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        if (set.masks[mi].count() == 0) continue;
        const mask = &set.masks[mi];
        if (layer) |l| {
            try colorLayer(ctx, m, mi, l, mask, value);
        } else {
            // every drawn representation: the atom colors, and the layers that have their own
            try colorLayer(ctx, m, mi, .atom, mask, value);
            if (m.cartoon_color != null) try colorLayer(ctx, m, mi, .cartoon, mask, value);
            if (m.surface_color != null) try colorLayer(ctx, m, mi, .surface, mask, value);
        }
        n += mask.count();
    }
    if (layer == .labels) {
        ctx.scene().dirty.labels = true;
        ctx.redraw();
    } else ctx.scene().dirty.colors = true;
    var hb: [9]u8 = undefined;
    const what: []const u8 = switch (value) {
        .scheme => tok.text,
        .rgb => |rgba| if (rgba.alpha) |a| color.hexRgba(&hb, rgba.rgb, a) else color.describe(hb[0..7], rgba.rgb),
        .auto => "auto",
    };
    if (layer) |l| return ctx.ok(n, "{d} atoms colored {s} ({s})", .{ n, what, l.name() });
    return ctx.ok(n, "{d} atoms colored {s}", .{ n, what });
}

fn cmdLabel(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const explicit = try ctx.parseSpec(args);
    const Mode = enum { residues, atoms, off, text };
    var mode: Mode = .residues;
    if (args.next()) |tok| {
        mode = std.meta.stringToEnum(Mode, tok.text) orelse return ctx.failUnknown(tok, "label mode", spec.closest(tok.text, &.{ "residues", "atoms", "off", "text" }, 2));
    }
    // `label [spec] text <words…>`: one free label at the center of the target (quotes optional)
    if (mode == .text) {
        var text = std.mem.trim(u8, args.rest(), " \t");
        if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') text = text[1 .. text.len - 1];
        if (text.len == 0) return ctx.fail(null, "label text: nothing to write", .{});
        const set = explicit orelse blk: {
            const sel = try spec.Set.fromSelection(ctx.arena, ctx.models());
            break :blk if (sel.isEmpty()) try spec.Set.initFull(ctx.arena, ctx.models()) else sel;
        };
        const b = setBounds(ctx, set) orelse return ctx.fail(null, "no atoms match", .{});
        ctx.scene().addText(.{ b.center[0], b.center[1], b.center[2] }, text) catch return error.OutOfMemory;
        ctx.redraw();
        return ctx.ok(1, "label \"{s}\" at {d:.1} {d:.1} {d:.1}", .{ text, b.center[0], b.center[1], b.center[2] });
    }
    try ctx.rejectExtra(args);
    const set = explicit orelse if (mode == .off) try spec.Set.initFull(ctx.arena, ctx.models()) else blk: {
        const sel = try spec.Set.fromSelection(ctx.arena, ctx.models());
        break :blk if (sel.isEmpty()) try spec.Set.initFull(ctx.arena, ctx.models()) else sel;
    };
    // `label off` with no target also removes the free text labels
    const texts_removed = if (mode == .off and explicit == null) ctx.scene().clearTexts() else 0;
    var n: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        const mask = &set.masks[mi];
        if (mask.count() == 0) continue;
        try ctx.beginEdit(mi, .labels);
        switch (mode) {
            .text => unreachable,
            .off => {
                var it = mask.iterator(.{});
                while (it.next()) |i| m.atom_label[i] = .none;
            },
            .atoms => {
                var it = mask.iterator(.{});
                while (it.next()) |i| {
                    m.atom_label[i] = .atom;
                    n += 1;
                }
            },
            .residues => for (m.residues) |r| {
                // one label per residue on its representative atom (CA / C1' / first atom)
                var rep: ?usize = null;
                var any = false;
                for (r.atom_start..r.atom_start + r.atom_count) |i| {
                    if (!mask.isSet(i)) continue;
                    any = true;
                    const nm = m.atomName(i);
                    if (rep == null or std.mem.eql(u8, nm, "CA") or std.mem.eql(u8, nm, "C1'")) rep = i;
                    if (std.mem.eql(u8, nm, "CA")) break;
                }
                if (!any) continue;
                for (r.atom_start..r.atom_start + r.atom_count) |i| if (mask.isSet(i)) {
                    m.atom_label[i] = .none;
                };
                m.atom_label[rep.?] = .residue;
                n += 1;
            },
        }
    }
    ctx.scene().dirty.labels = true;
    ctx.redraw();
    return switch (mode) {
        .off => if (texts_removed > 0) ctx.ok(0, "labels removed ({d} text labels)", .{texts_removed}) else ctx.ok(0, "labels removed", .{}),
        .atoms => ctx.ok(n, "{d} atom labels", .{n}),
        .residues => ctx.ok(n, "{d} residue labels", .{n}),
        .text => unreachable,
    };
}

fn cmdView(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    var center_only = false;
    if (args.peek()) |tok| if (std.mem.eql(u8, tok.text, "center")) {
        center_only = true;
        _ = args.next();
    };
    const set = (try ctx.parseSpec(args)) orelse try spec.Set.initFull(ctx.arena, ctx.models());
    try ctx.rejectExtra(args);
    const b = setBounds(ctx, set) orelse return ctx.fail(null, "no atoms match", .{});
    ctx.beginCamera();
    const cam = &ctx.scene().camera;
    if (center_only) {
        cam.target = b.center;
    } else {
        const whole = ctx.scene().boundingSphere();
        cam.fit(b.center, @max(b.radius, 2.0));
        // keep the clip planes wide enough for the rest of the scene
        cam.scene_radius = @max(cam.scene_radius, whole.radius + math.length(whole.center - b.center));
    }
    ctx.redraw();
    return ctx.ok(set.count(), "{s} {d} atoms", .{ if (center_only) "centered on" else "viewing", set.count() });
}

fn cmdTurn(ctx: *Context, args: *Args) RunError!Result {
    const axis_tok = args.next() orelse return ctx.fail(null, "usage: turn <x|y|z> [degrees]", .{});
    const axis: u2 = if (std.mem.eql(u8, axis_tok.text, "x")) 0 else if (std.mem.eql(u8, axis_tok.text, "y")) 1 else if (std.mem.eql(u8, axis_tok.text, "z")) 2 else return ctx.fail(axis_tok.pos, "axis must be x, y or z", .{});
    var deg: f32 = 90;
    if (args.next()) |tok| deg = std.fmt.parseFloat(f32, tok.text) catch return ctx.fail(tok.pos, "expected an angle in degrees, got '{s}'", .{tok.text});
    try ctx.rejectExtra(args);
    ctx.beginCamera();
    const rad = std.math.degreesToRadians(deg);
    ctx.scene().camera.turn(axis, rad);
    ctx.engine.anim_hint = .{ .turn = .{ .axis = axis, .angle = rad } }; // the window turns the long way too
    ctx.redraw();
    return ctx.ok(0, "turned {s} {d:.0}°", .{ axis_tok.text, deg });
}

const max_path_segments = 64;

/// `camera path …`: append a segment, or play / list / clear the path. A segment's absolute
/// part (view, here, target …) is computed from where the path ends so far, so segments chain.
fn cmdCameraPath(ctx: *Context, args: *Args) RunError!Result {
    const eng = ctx.engine;
    const path = &eng.s.path;
    const cam = ctx.scene().camera;
    if (args.peek()) |tok| {
        if (std.mem.eql(u8, tok.text, "clear")) {
            _ = args.next();
            try ctx.rejectExtra(args);
            path.clearRetainingCapacity();
            return ctx.ok(0, "camera path cleared", .{});
        }
        if (std.mem.eql(u8, tok.text, "list")) {
            _ = args.next();
            try ctx.rejectExtra(args);
            var aw: std.Io.Writer.Allocating = .init(ctx.arena);
            aw.writer.print("camera path: {d} segment(s), {d:.1} s", .{ path.items.len, camera_path.duration(path.items) }) catch return error.OutOfMemory;
            for (path.items, 0..) |*seg, i| {
                aw.writer.print("\n{d}:", .{i + 1}) catch return error.OutOfMemory;
                camera_path.Describe.write(&aw.writer, seg) catch return error.OutOfMemory;
            }
            return .{ .message = aw.written() };
        }
        if (std.mem.eql(u8, tok.text, "play")) {
            _ = args.next();
            try ctx.rejectExtra(args);
            if (path.items.len == 0) return ctx.fail(tok.pos, "the camera path is empty: add segments with `camera path …`", .{});
            ctx.beginCamera();
            ctx.scene().camera = camera_path.endCamera(path.items, cam);
            eng.anim_hint = .path;
            ctx.redraw();
            const secs = camera_path.duration(path.items);
            if (eng.animate_camera) return ctx.ok(0, "playing the camera path ({d:.1} s)", .{secs});
            return ctx.ok(0, "camera moved to the end of the path ({d:.1} s; the window plays it when one is open)", .{secs});
        }
    }
    if (path.items.len >= max_path_segments) return ctx.fail(null, "at most {d} path segments", .{max_path_segments});
    // the segment starts where the path ends (from the current camera)
    const start = camera_path.endCamera(path.items, cam);
    var seg: camera_path.Segment = .{};
    var goal: ?Camera = null;
    var over: ?f32 = null;
    var hold = false;
    const words = &.{ "turn", "zoom", "move", "view", "here", "target", "distance", "rotation", "fov", "hold", "over", "linear", "smooth", "play", "list", "clear" };
    while (args.next()) |tok| {
        const t = tok.text;
        if (std.mem.eql(u8, t, "over")) {
            const v = args.next() orelse return ctx.fail(args.i, "expected seconds after 'over'", .{});
            const secs = std.fmt.parseFloat(f32, v.text) catch return ctx.fail(v.pos, "expected seconds, got '{s}'", .{v.text});
            if (!(secs >= 0 and secs <= 600)) return ctx.fail(v.pos, "over: seconds must be between 0 and 600", .{});
            over = secs;
        } else if (std.mem.eql(u8, t, "linear")) {
            seg.ease = .linear;
        } else if (std.mem.eql(u8, t, "smooth")) {
            seg.ease = .smooth;
        } else if (std.mem.eql(u8, t, "hold")) {
            hold = true;
        } else if (std.mem.eql(u8, t, "here")) {
            goal = cam;
        } else if (std.mem.eql(u8, t, "turn") or std.mem.eql(u8, t, "move")) {
            const ax = args.next() orelse return ctx.fail(args.i, "{s}: expected an axis (x, y or z)", .{t});
            const axis: u2 = if (std.mem.eql(u8, ax.text, "x")) 0 else if (std.mem.eql(u8, ax.text, "y")) 1 else if (std.mem.eql(u8, ax.text, "z")) 2 else return ctx.fail(ax.pos, "{s}: axis must be x, y or z", .{t});
            const v = args.next() orelse return ctx.fail(args.i, "{s} {s}: expected a number", .{ t, ax.text });
            const num = std.fmt.parseFloat(f32, v.text) catch return ctx.fail(v.pos, "expected a number, got '{s}'", .{v.text});
            if (!std.math.isFinite(num)) return ctx.fail(v.pos, "{s}: not a finite number", .{t});
            const mv: camera_path.Move = if (t[0] == 't') .{ .turn = .{ .axis = axis, .angle = std.math.degreesToRadians(num) } } else .{ .move = .{ .axis = axis, .dist = num } };
            if (!seg.addMove(mv)) return ctx.fail(tok.pos, "at most {d} moves in one segment", .{camera_path.max_moves});
        } else if (std.mem.eql(u8, t, "zoom")) {
            const v = args.next() orelse return ctx.fail(args.i, "zoom: expected a factor", .{});
            const f = std.fmt.parseFloat(f32, v.text) catch return ctx.fail(v.pos, "expected a zoom factor, got '{s}'", .{v.text});
            if (!(f > 0 and std.math.isFinite(f))) return ctx.fail(v.pos, "zoom factor must be positive", .{});
            if (!seg.addMove(.{ .zoom = f })) return ctx.fail(tok.pos, "at most {d} moves in one segment", .{camera_path.max_moves});
        } else if (std.mem.eql(u8, t, "view")) {
            try ctx.requireModels();
            var center_only = false;
            if (args.peek()) |nt| if (std.mem.eql(u8, nt.text, "center")) {
                center_only = true;
                _ = args.next();
            };
            const set = (try ctx.parseSpec(args)) orelse try spec.Set.initFull(ctx.arena, ctx.models());
            const b = setBounds(ctx, set) orelse return ctx.fail(tok.pos, "view: no atoms match", .{});
            var g = goal orelse start;
            if (center_only) {
                g.target = b.center;
            } else {
                const whole = ctx.scene().boundingSphere();
                g.fit(b.center, @max(b.radius, 2.0));
                g.scene_radius = @max(g.scene_radius, whole.radius + math.length(whole.center - b.center));
            }
            goal = g;
        } else if (std.mem.eql(u8, t, "target") or std.mem.eql(u8, t, "distance") or std.mem.eql(u8, t, "rotation") or std.mem.eql(u8, t, "fov")) {
            var g = goal orelse start;
            const n: usize = if (t[0] == 't') 3 else if (t[0] == 'r') 4 else 1;
            var vals: [4]f32 = undefined;
            for (vals[0..n]) |*v| {
                const nt = args.next() orelse return ctx.fail(args.i, "{s}: expected {d} number(s)", .{ t, n });
                v.* = std.fmt.parseFloat(f32, nt.text) catch return ctx.fail(nt.pos, "expected a number, got '{s}'", .{nt.text});
                if (!std.math.isFinite(v.*)) return ctx.fail(nt.pos, "{s}: not a finite number", .{t});
            }
            if (t[0] == 't') {
                g.target = .{ vals[0], vals[1], vals[2] };
            } else if (t[0] == 'd') {
                if (!(vals[0] > 0)) return ctx.fail(tok.pos, "distance must be positive", .{});
                g.distance = vals[0];
            } else if (t[0] == 'r') {
                const len = @sqrt(vals[0] * vals[0] + vals[1] * vals[1] + vals[2] * vals[2] + vals[3] * vals[3]);
                if (!(len > 1e-6)) return ctx.fail(tok.pos, "rotation: the quaternion must not be zero", .{});
                g.rot = (math.Quat{ .x = vals[0], .y = vals[1], .z = vals[2], .w = vals[3] }).normalized();
            } else {
                if (!(vals[0] > 0 and vals[0] < 179)) return ctx.fail(tok.pos, "fov must be between 0 and 179 degrees", .{});
                g.fov_y = std.math.degreesToRadians(vals[0]);
            }
            goal = g;
        } else {
            return ctx.failUnknown(tok, "camera path word", spec.closest(t, words, 2));
        }
    }
    seg.goal = goal;
    if (seg.isHold() and !hold and over == null) return ctx.fail(null, "camera path: nothing to do — add turn / zoom / move / view / here / target …, or `hold over <seconds>`", .{});
    // a lone absolute camera at the start of the path is where the movie begins: a jump
    const first_key = path.items.len == 0 and goal != null and seg.n_moves == 0;
    seg.duration = over orelse (if (first_key) 0 else 2);
    path.append(eng.gpa, seg) catch return error.OutOfMemory;
    var aw: std.Io.Writer.Allocating = .init(ctx.arena);
    aw.writer.print("camera path segment {d}:", .{path.items.len}) catch return error.OutOfMemory;
    camera_path.Describe.write(&aw.writer, &seg) catch return error.OutOfMemory;
    aw.writer.print(" (path {d:.1} s)", .{camera_path.duration(path.items)}) catch return error.OutOfMemory;
    return .{ .message = aw.written() };
}

fn cmdCamera(ctx: *Context, args: *Args) RunError!Result {
    const cam = &ctx.scene().camera;
    if (args.peek()) |tok| if (std.mem.eql(u8, tok.text, "path")) {
        _ = args.next();
        return cmdCameraPath(ctx, args);
    };
    if (args.peek()) |tok| if (std.mem.eql(u8, tok.text, "keyframe")) {
        _ = args.next();
        const sub = args.next() orelse return ctx.fail(args.i, "usage: camera keyframe add|clear|list", .{});
        try ctx.rejectExtra(args);
        if (std.mem.eql(u8, sub.text, "add")) {
            var sub_args: Args = .{ .line = "here", .i = 0 };
            return cmdCameraPath(ctx, &sub_args);
        }
        if (std.mem.eql(u8, sub.text, "clear") or std.mem.eql(u8, sub.text, "list")) {
            var sub_args: Args = .{ .line = sub.text, .i = 0 };
            return cmdCameraPath(ctx, &sub_args);
        }
        return ctx.failUnknown(sub, "camera keyframe subcommand", spec.closest(sub.text, &.{ "add", "clear", "list" }, 2));
    };
    if (args.atEnd()) {
        return ctx.ok(0, "camera target {d:.3} {d:.3} {d:.3} distance {d:.3} rotation {d:.5} {d:.5} {d:.5} {d:.5} fov {d:.2} ({s})", .{
            cam.target[0], cam.target[1], cam.target[2], cam.distance, cam.rot.x, cam.rot.y, cam.rot.z, cam.rot.w, std.math.radiansToDegrees(cam.fov_y), if (cam.ortho) "orthographic" else "perspective",
        });
    }
    ctx.beginCamera();
    while (args.next()) |key| {
        const n: usize = if (std.mem.eql(u8, key.text, "target")) 3 else if (std.mem.eql(u8, key.text, "distance")) 1 else if (std.mem.eql(u8, key.text, "rotation")) 4 else if (std.mem.eql(u8, key.text, "fov")) 1 else return ctx.failUnknown(key, "camera key", spec.closest(key.text, &.{ "target", "distance", "rotation", "fov", "path", "keyframe" }, 2));
        var vals: [4]f32 = undefined;
        for (vals[0..n]) |*v| {
            const t = args.next() orelse return ctx.fail(args.i, "camera {s}: expected {d} number(s)", .{ key.text, n });
            v.* = std.fmt.parseFloat(f32, t.text) catch return ctx.fail(t.pos, "expected a number, got '{s}'", .{t.text});
            if (!std.math.isFinite(v.*)) return ctx.fail(t.pos, "camera {s}: not a finite number", .{key.text});
        }
        if (std.mem.eql(u8, key.text, "target")) {
            cam.target = .{ vals[0], vals[1], vals[2] };
        } else if (std.mem.eql(u8, key.text, "distance")) {
            if (!(vals[0] > 0)) return ctx.fail(key.pos, "camera distance must be positive", .{});
            cam.distance = vals[0];
        } else if (std.mem.eql(u8, key.text, "rotation")) {
            const len = @sqrt(vals[0] * vals[0] + vals[1] * vals[1] + vals[2] * vals[2] + vals[3] * vals[3]);
            if (!(len > 1e-6)) return ctx.fail(key.pos, "camera rotation: the quaternion must not be zero", .{});
            cam.rot = (math.Quat{ .x = vals[0], .y = vals[1], .z = vals[2], .w = vals[3] }).normalized();
        } else {
            if (!(vals[0] > 0 and vals[0] < 179)) return ctx.fail(key.pos, "camera fov must be between 0 and 179 degrees", .{});
            cam.fov_y = std.math.degreesToRadians(vals[0]);
        }
    }
    ctx.redraw();
    return ctx.ok(0, "camera set", .{});
}

fn cmdZoom(ctx: *Context, args: *Args) RunError!Result {
    const tok = args.next() orelse return ctx.fail(null, "usage: zoom <factor>", .{});
    const f = std.fmt.parseFloat(f32, tok.text) catch return ctx.fail(tok.pos, "expected a zoom factor, got '{s}'", .{tok.text});
    if (!(f > 0)) return ctx.fail(tok.pos, "zoom factor must be positive", .{});
    try ctx.rejectExtra(args);
    ctx.beginCamera();
    ctx.scene().camera.zoom(1.0 / f);
    ctx.redraw();
    return ctx.ok(0, "zoom ×{d}", .{f});
}

fn cmdMove(ctx: *Context, args: *Args) RunError!Result {
    const axis_tok = args.next() orelse return ctx.fail(null, "usage: move <x|y|z> <angstroms>", .{});
    const axis: u2 = if (std.mem.eql(u8, axis_tok.text, "x")) 0 else if (std.mem.eql(u8, axis_tok.text, "y")) 1 else if (std.mem.eql(u8, axis_tok.text, "z")) 2 else return ctx.fail(axis_tok.pos, "axis must be x, y or z", .{});
    const tok = args.next() orelse return ctx.fail(args.i, "move {s}: expected a distance in Å", .{axis_tok.text});
    const dist = std.fmt.parseFloat(f32, tok.text) catch return ctx.fail(tok.pos, "expected a distance, got '{s}'", .{tok.text});
    if (!std.math.isFinite(dist)) return ctx.fail(tok.pos, "move: not a finite number", .{});
    try ctx.rejectExtra(args);
    ctx.beginCamera();
    var seg: camera_path.Segment = .{};
    _ = seg.addMove(.{ .move = .{ .axis = axis, .dist = dist } });
    ctx.scene().camera = seg.end(ctx.scene().camera);
    ctx.redraw();
    return ctx.ok(0, "moved {s} {d:.1} Å", .{ axis_tok.text, dist });
}

fn cmdSet(ctx: *Context, args: *Args) RunError!Result {
    const key = args.next() orelse return ctx.fail(null, "usage: set <key> <value>", .{});
    const val = args.next() orelse return ctx.fail(args.i, "expected a value for '{s}'", .{key.text});
    const sc = ctx.scene();
    const k = key.text;
    const fx_keys = [_][]const u8{ "ao", "outline", "depthcue", "shadows" };
    const is_fx = for (fx_keys) |f| {
        if (std.mem.eql(u8, k, f)) break true;
    } else false;
    if (!std.mem.eql(u8, k, "cartoon") and !is_fx) try ctx.rejectExtra(args);
    if (std.mem.eql(u8, k, "bg") or std.mem.eql(u8, k, "background")) {
        const rgb = color.parse(val.text) orelse return ctx.failUnknown(val, "color", color.suggest(val.text));
        ctx.beginView();
        sc.view.bg = rgb;
        ctx.redraw();
        var hb: [7]u8 = undefined;
        return ctx.ok(0, "background {s}", .{color.describe(&hb, rgb)});
    }
    if (std.mem.eql(u8, k, "projection")) {
        const ortho = if (std.mem.eql(u8, val.text, "orthographic") or std.mem.eql(u8, val.text, "ortho")) true else if (std.mem.eql(u8, val.text, "perspective")) false else return ctx.fail(val.pos, "projection must be perspective or orthographic", .{});
        ctx.beginCamera();
        sc.camera.ortho = ortho;
        ctx.redraw();
        return ctx.ok(0, "projection {s}", .{val.text});
    }
    if (std.mem.eql(u8, k, "cartoon")) {
        // set cartoon xsection rounded|oval|barbell | width F | thickness F | pipe F | trace on|off
        const what = val;
        const v2 = args.next() orelse return ctx.fail(args.i, "usage: set cartoon xsection|width|thickness|pipe|trace <value>", .{});
        try ctx.rejectExtra(args);
        ctx.beginView();
        if (std.mem.eql(u8, what.text, "trace")) {
            sc.view.cartoon_trace = if (std.mem.eql(u8, v2.text, "on")) true else if (std.mem.eql(u8, v2.text, "off")) false else return ctx.fail(v2.pos, "trace must be on or off", .{});
            sc.dirty.geometry = true;
            ctx.redraw();
            return ctx.ok(0, "cartoon trace {s}", .{v2.text});
        }
        if (std.mem.eql(u8, what.text, "xsection")) {
            sc.view.cartoon_xsection = std.meta.stringToEnum(@import("../render/cartoon.zig").Xsection, v2.text) orelse return ctx.fail(v2.pos, "xsection must be rounded, oval or barbell", .{});
        } else {
            const f = std.fmt.parseFloat(f32, v2.text) catch return ctx.fail(v2.pos, "expected a number, got '{s}'", .{v2.text});
            if (!(f > 0.05 and f < 10)) return ctx.fail(v2.pos, "value must be between 0.05 and 10", .{});
            if (std.mem.eql(u8, what.text, "width")) sc.view.cartoon_width = f else if (std.mem.eql(u8, what.text, "thickness")) sc.view.cartoon_thickness = f else if (std.mem.eql(u8, what.text, "pipe")) sc.view.cartoon_pipe = f else return ctx.fail(what.pos, "cartoon option must be xsection, width, thickness, pipe or trace", .{});
        }
        sc.dirty.geometry = true;
        ctx.redraw();
        return ctx.ok(0, "cartoon {s} {s}", .{ what.text, v2.text });
    }
    if (std.mem.eql(u8, k, "glow")) {
        try ctx.rejectExtra(args);
        const f = if (std.mem.eql(u8, val.text, "off")) 0 else if (std.mem.eql(u8, val.text, "on")) 1 else std.fmt.parseFloat(f32, val.text) catch return ctx.fail(val.pos, "expected a glow factor (0-3) or on/off, got '{s}'", .{val.text});
        if (!(f >= 0 and f <= 3)) return ctx.fail(val.pos, "glow factor must be between 0 and 3", .{});
        ctx.beginView();
        sc.view.glow_strength = f;
        ctx.redraw();
        return ctx.ok(0, "glow {d:.2}", .{f});
    }
    if (std.mem.eql(u8, k, "lighting")) {
        const l = std.meta.stringToEnum(scene_mod.Lighting, val.text) orelse return ctx.fail(val.pos, "lighting must be full, soft or flat", .{});
        ctx.beginView();
        sc.view.lighting = l;
        ctx.redraw();
        return ctx.ok(0, "lighting {s}", .{val.text});
    }
    if (std.mem.eql(u8, k, "quality")) {
        const q = std.meta.stringToEnum(scene_mod.Quality, val.text) orelse return ctx.fail(val.pos, "quality must be low, medium or high", .{});
        ctx.beginView();
        sc.view.quality = q;
        ctx.redraw();
        return ctx.ok(0, "quality {s}", .{val.text});
    }
    if (is_fx and parseBool(val.text) == null) {
        // set ao strength F | radius F; set outline width F | color C; set depthcue strength F; set shadows strength F
        const v2 = args.next() orelse return ctx.fail(args.i, "usage: set {s} on|off, or set {s} {s} <value>", .{ k, k, fxOptionNames(k) });
        try ctx.rejectExtra(args);
        const opt = val.text;
        if (std.mem.eql(u8, k, "outline") and std.mem.eql(u8, opt, "color")) {
            const rgb = color.parse(v2.text) orelse return ctx.failUnknown(v2, "color", color.suggest(v2.text));
            ctx.beginView();
            sc.view.outline_color = rgb;
            ctx.redraw();
            var hb: [7]u8 = undefined;
            return ctx.ok(0, "outline color {s}", .{color.describe(&hb, rgb)});
        }
        const f = std.fmt.parseFloat(f32, v2.text) catch return ctx.fail(v2.pos, "expected a number, got '{s}'", .{v2.text});
        const Opt = struct { key: []const u8, opt: []const u8, field: []const u8, min: f32, max: f32 };
        const opts = [_]Opt{
            .{ .key = "ao", .opt = "strength", .field = "ao_strength", .min = 0, .max = 2 },
            .{ .key = "ao", .opt = "radius", .field = "ao_radius", .min = 0.5, .max = 30 },
            .{ .key = "outline", .opt = "width", .field = "outline_width", .min = 0.5, .max = 6 },
            .{ .key = "depthcue", .opt = "strength", .field = "depth_cue_strength", .min = 0, .max = 1 },
            .{ .key = "shadows", .opt = "strength", .field = "shadow_strength", .min = 0, .max = 1 },
        };
        inline for (opts) |o| {
            if (std.mem.eql(u8, k, o.key) and std.mem.eql(u8, opt, o.opt)) {
                if (!(f >= o.min and f <= o.max)) return ctx.fail(v2.pos, "{s} {s} must be between {d} and {d}", .{ o.key, o.opt, o.min, o.max });
                ctx.beginView();
                @field(sc.view, o.field) = f;
                ctx.redraw();
                return ctx.ok(0, "{s} {s} {d}", .{ o.key, o.opt, f });
            }
        }
        return ctx.fail(val.pos, "{s} option must be on, off or {s}", .{ k, fxOptionNames(k) });
    }
    const flags = [_]struct { key: []const u8, field: []const u8 }{
        .{ .key = "outline", .field = "outline" },
        .{ .key = "ao", .field = "ambient_occlusion" },
        .{ .key = "depthcue", .field = "depth_cue" },
        .{ .key = "shadows", .field = "shadows" },
        .{ .key = "legend", .field = "legend" },
        .{ .key = "scalebar", .field = "scale_bar" },
    };
    inline for (flags) |f| {
        if (std.mem.eql(u8, k, f.key)) {
            const on = parseBool(val.text) orelse return ctx.fail(val.pos, "{s} must be on or off", .{f.key});
            try ctx.rejectExtra(args);
            ctx.beginView();
            @field(sc.view, f.field) = on;
            ctx.redraw();
            return ctx.ok(0, "{s} {s}", .{ f.key, if (on) "on" else "off" });
        }
    }
    var kb: [16][]const u8 = undefined;
    return ctx.failUnknown(key, "set key", spec.closest(k, registry.setKeyList(&kb), 2));
}

/// The parameters a `set <effect>` key takes besides on / off (for messages).
fn fxOptionNames(key: []const u8) []const u8 {
    if (std.mem.eql(u8, key, "ao")) return "strength <0-2> | radius <Å>";
    if (std.mem.eql(u8, key, "outline")) return "width <px> | color <color>";
    return "strength <0-1>";
}

fn cmdTheme(ctx: *Context, args: *Args) RunError!Result {
    const eng = ctx.engine;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const dir = theme_file.themesDir(&db, eng.settings.path);
    const sub = args.next() orelse {
        var aw: std.Io.Writer.Allocating = .init(ctx.arena);
        const path = theme_file.currentPath();
        aw.writer.print("theme: {s} ({s})", .{ theme_file.currentName(), if (path.len > 0) path else "built-in" }) catch return error.OutOfMemory;
        aw.writer.print("\nthemes: dark light", .{}) catch return error.OutOfMemory;
        for (theme_file.customNames()) |n| aw.writer.print(" {s}", .{n}) catch return error.OutOfMemory;
        aw.writer.print("\nfolder: {s}", .{dir orelse "(no config directory)"}) catch return error.OutOfMemory;
        return .{ .message = aw.written() };
    };
    if (std.mem.eql(u8, sub.text, "list")) {
        try ctx.rejectExtra(args);
        var aw: std.Io.Writer.Allocating = .init(ctx.arena);
        aw.writer.print("dark light", .{}) catch return error.OutOfMemory;
        for (theme_file.customNames()) |n| aw.writer.print(" {s}", .{n}) catch return error.OutOfMemory;
        return .{ .message = aw.written() };
    }
    if (std.mem.eql(u8, sub.text, "reload")) {
        try ctx.rejectExtra(args);
        const path = theme_file.currentPath();
        if (!theme_file.reload(eng.gpa, eng.io)) return ctx.fail(sub.pos, "theme {s} could not be reloaded (see the log)", .{theme_file.currentName()});
        eng.theme_changed = true;
        if (path.len == 0) return ctx.ok(0, "theme {s} restored (built in)", .{theme_file.currentName()});
        return ctx.ok(0, "theme reloaded from {s}", .{path});
    }
    if (std.mem.eql(u8, sub.text, "set")) {
        const key = args.next() orelse return ctx.fail(args.i, "usage: theme set <key> <value>", .{});
        const value = args.rest();
        if (value.len == 0) return ctx.fail(args.i, "theme set {s}: expected a value", .{key.text});
        var err_buf: [256]u8 = @splat(0);
        theme_file.setValue(eng.gpa, eng.io, key.text, value, &err_buf) catch return ctx.fail(key.pos, "{s}", .{std.mem.sliceTo(&err_buf, 0)});
        eng.theme_changed = true;
        return ctx.ok(0, "theme {s} = {s} (unsaved: theme save <name> writes it)", .{ key.text, std.mem.trim(u8, value, "\"") });
    }
    if (std.mem.eql(u8, sub.text, "save")) {
        const d = dir orelse return ctx.fail(sub.pos, "no config directory: themes cannot be saved", .{});
        var nb: [theme_file.max_name]u8 = undefined;
        var name: []const u8 = undefined;
        if (args.next()) |tok| {
            try ctx.rejectExtra(args);
            if (!theme_file.validName(tok.text)) return ctx.fail(tok.pos, "theme name: letters, digits, - and _ only (at most {d} characters)", .{theme_file.max_name - 1});
            name = tok.text;
        } else {
            // the current custom theme, else `custom`, `custom-2`, … whichever is free
            const cur = theme_file.currentName();
            if (!theme_file.isBuiltin(cur)) {
                name = cur;
            } else {
                name = "custom";
                var k: usize = 2;
                var pb: [std.fs.max_path_bytes]u8 = undefined;
                while (k < 100) : (k += 1) {
                    const probe = std.fmt.bufPrint(&pb, "{s}{c}{s}.json", .{ d, std.fs.path.sep, name }) catch break;
                    std.Io.Dir.cwd().access(eng.io, probe, .{}) catch break; // free
                    name = std.fmt.bufPrint(&nb, "custom-{d}", .{k}) catch break;
                }
            }
        }
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const path = theme_file.save(eng.gpa, eng.io, d, name, &pb) catch |e| return ctx.fail(sub.pos, "cannot write the theme to {s}: {s}", .{ d, @errorName(e) });
        // switch to the file so edits to it show up live
        const index = settings_mod.indexOf("appearance.theme").?;
        var err_buf: [256]u8 = @splat(0);
        eng.settings.setFromText(index, name, &err_buf) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidValue => return ctx.fail(sub.pos, "{s}", .{std.mem.sliceTo(&err_buf, 0)}),
        };
        // apply it now (headless runs do not poll settings) and let the window restyle itself
        theme_file.select(eng.gpa, eng.io, name, d, &err_buf) catch return ctx.fail(sub.pos, "{s}", .{std.mem.sliceTo(&err_buf, 0)});
        eng.theme_changed = true;
        return ctx.ok(0, "theme saved to {s} and selected; edit the file and the window follows", .{path});
    }
    return ctx.failUnknown(sub, "theme action", spec.closest(sub.text, &.{ "list", "save", "reload", "set" }, 2));
}

fn cmdSetting(ctx: *Context, args: *Args) RunError!Result {
    const st = ctx.engine.settings;
    const key = args.next() orelse {
        var aw: std.Io.Writer.Allocating = .init(ctx.arena);
        st.list(&aw.writer) catch return error.OutOfMemory;
        if (st.error_text) |e| aw.writer.print("\n{s}", .{e}) catch {};
        return .{ .message = std.mem.trimEnd(u8, aw.written(), "\n") };
    };
    const index = settings_mod.indexOf(key.text) orelse {
        var kb: [settings_mod.schema.len][]const u8 = undefined;
        return ctx.failUnknown(key, "setting", spec.closest(key.text, settings_mod.keyList(&kb), 3));
    };
    if (args.atEnd()) return ctx.ok(0, "{s} = {f}", .{ key.text, st.get(index) });
    const value = args.rest();
    try ctx.beginSetting(index);
    var err_buf: [256]u8 = @splat(0);
    st.setFromText(index, value, &err_buf) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidValue => return ctx.fail(args.i, "{s}", .{std.mem.sliceTo(&err_buf, 0)}),
    };
    ctx.engine.settings_changed = true;
    return ctx.ok(0, "{s} = {f} (saved to {s})", .{ key.text, st.get(index), if (st.path.len > 0) st.path else "memory" });
}

pub const presets = [_][]const []const u8{
    // 1: cartoon + chain colors (the default look of a freshly opened model)
    &.{ "hide all", "show protein|nucleic cartoon", "show ligand|ions sticks", "color bychain", "color byhetero", "set lighting full" },
    // 2: ligand binding site: thin context cartoon, ligand and residues within 5 Å as sticks
    &.{ "hide all", "show protein|nucleic cartoon", "show ligand sticks", "show (ligand :< 5) & ~solvent sticks", "color bychain", "color byhetero", "view ligand" },
    // 3: molecular surface colored by electrostatics
    &.{ "hide all", "show all & ~solvent surface", "color electrostatic", "set lighting soft" },
    // 4: publication figure: white background, outlines, flat shading
    &.{ "set bg white", "set outline on", "set ao on", "set lighting flat", "hide all", "show protein|nucleic cartoon", "show ligand|ions sticks", "color bychain", "color byhetero" },
};

fn cmdPreset(ctx: *Context, args: *Args) RunError!Result {
    const tok = args.next() orelse return ctx.fail(null, "usage: preset <1-4>", .{});
    const n = std.fmt.parseInt(usize, tok.text, 10) catch 0;
    if (n < 1 or n > presets.len) return ctx.fail(tok.pos, "preset number must be 1..{d}", .{presets.len});
    try ctx.rejectExtra(args);
    try ctx.requireModels();
    try applyPreset(ctx, n);
    return ctx.ok(0, "preset {d} applied ({d} steps)", .{ n, presets[n - 1].len });
}

/// Run a preset's commands in the current context (one undo step).
fn applyPreset(ctx: *Context, n: usize) RunError!void {
    for (presets[n - 1]) |line| {
        var sub: Args = .{ .line = line, .i = 0 };
        const name = sub.next().?;
        const cmd = ctx.engine.registry.find(name.text).?;
        _ = cmd.run(ctx, &sub) catch |e| switch (e) {
            error.CommandFailed => {
                // e.g. `view ligand` with no ligand: skip the step, keep the preset
                log.warn("preset {d}: '{s}' skipped: {s}", .{ n, line, ctx.engine.err_text });
            },
            else => return e,
        };
    }
    ctx.engine.s.preset = @intCast(n);
}

/// An agent's `save` / `movie` with a bare file name while a window is open: the file dialog
/// asks the person where to put it and runs the statement again with the chosen path.
fn deferToDialog(ctx: *Context, verb: @import("engine.zig").SavePrompt.Verb, file: @import("engine.zig").Token, extra: []const u8) RunError!Result {
    ctx.engine.queueSavePrompt(verb, file.text, extra) catch |e| switch (e) {
        error.NameTooLong => return ctx.fail(file.pos, "path too long", .{}),
        error.OutOfMemory => return error.OutOfMemory,
    };
    return ctx.ok(0, "asking the user where to save {s} (a file dialog is open; the file is written once they pick a folder)", .{file.text});
}

fn cmdSave(ctx: *Context, args: *Args) RunError!Result {
    const file = args.next() orelse return ctx.fail(null, "usage: save <file.png|.html|.zms> [width W] [height H] [transparent] [supersample N]", .{});
    // the options as typed, for the file dialog (which runs the statement again with the chosen path)
    const extra = std.mem.trim(u8, args.line[args.i..], " \t");
    const ask = ctx.engine.wantsSavePrompt(ctx.source, file.text);
    const ext = std.fs.path.extension(file.text);
    if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) {
        try ctx.rejectExtra(args);
        try ctx.requireModels();
        if (ask) return deferToDialog(ctx, .save, file, extra);
        var aw: std.Io.Writer.Allocating = .init(ctx.arena);
        const stats = html_export.write(ctx.arena, &aw.writer, ctx.scene()) catch |e| return ctx.fail(file.pos, "cannot build the page: {s}", .{@errorName(e)});
        std.Io.Dir.cwd().writeFile(ctx.engine.io, .{ .sub_path = file.text, .data = aw.written() }) catch |e| return ctx.fail(file.pos, "cannot write '{s}': {s}", .{ file.text, @errorName(e) });
        return ctx.ok(0, "saved page {s} ({d} KB: {d} spheres, {d} sticks, {d} triangles, {d} labels)", .{ file.text, aw.written().len / 1024, stats.spheres, stats.sticks, stats.mesh_tris, stats.labels });
    }
    if (std.ascii.eqlIgnoreCase(ext, ".zmc")) {
        try ctx.rejectExtra(args);
        if (ask) return deferToDialog(ctx, .save, file, extra);
        var aw: std.Io.Writer.Allocating = .init(ctx.arena);
        const n = writeScript(ctx, &aw.writer) catch return error.OutOfMemory;
        std.Io.Dir.cwd().writeFile(ctx.engine.io, .{ .sub_path = file.text, .data = aw.written() }) catch |e| return ctx.fail(file.pos, "cannot write '{s}': {s}", .{ file.text, @errorName(e) });
        return ctx.ok(0, "saved script {s} ({d} commands; replay with `open {s}` or --script)", .{ file.text, n, file.text });
    }
    if (std.ascii.eqlIgnoreCase(ext, ".zms")) {
        try ctx.rejectExtra(args);
        try ctx.requireModels();
        if (ask) return deferToDialog(ctx, .save, file, extra);
        const sess = session.capture(ctx.arena, ctx.scene()) catch return error.OutOfMemory;
        var aw: std.Io.Writer.Allocating = .init(ctx.arena);
        session.write(&aw.writer, sess) catch return error.OutOfMemory;
        std.Io.Dir.cwd().writeFile(ctx.engine.io, .{ .sub_path = file.text, .data = aw.written() }) catch |e| return ctx.fail(file.pos, "cannot write '{s}': {s}", .{ file.text, @errorName(e) });
        return ctx.ok(0, "saved session {s} ({d} model(s), {d} measurement(s))", .{ file.text, sess.models.len, sess.measures.len });
    }
    if (!std.ascii.eqlIgnoreCase(ext, ".png") and !std.ascii.eqlIgnoreCase(ext, ".ppm")) return ctx.fail(file.pos, "image format must be .png or .ppm", .{});
    if (file.text.len >= 512) return ctx.fail(file.pos, "path too long", .{});
    var req: @import("engine.zig").SaveRequest = .{};
    @memcpy(req.path_buf[0..file.text.len], file.text);
    req.path_len = file.text.len;
    while (args.next()) |tok| {
        if (std.mem.eql(u8, tok.text, "transparent")) {
            req.transparent = true;
        } else if (std.mem.eql(u8, tok.text, "width") or std.mem.eql(u8, tok.text, "height") or std.mem.eql(u8, tok.text, "supersample")) {
            const v = args.next() orelse return ctx.fail(args.i, "expected a number after '{s}'", .{tok.text});
            const n = std.fmt.parseInt(u32, v.text, 10) catch return ctx.fail(v.pos, "expected an integer, got '{s}'", .{v.text});
            if (std.mem.eql(u8, tok.text, "width")) req.width = n else if (std.mem.eql(u8, tok.text, "height")) req.height = n else req.supersample = n;
        } else {
            return ctx.failUnknown(tok, "save option", spec.closest(tok.text, &.{ "width", "height", "transparent", "supersample" }, 2));
        }
    }
    if (req.width > 16384 or req.height > 16384) return ctx.fail(null, "image size must be at most 16384 pixels", .{});
    if (req.supersample < 1 or req.supersample > 4) return ctx.fail(null, "supersample must be 1..4", .{});
    try ctx.requireModels();
    if (ask) return deferToDialog(ctx, .save, file, extra);
    try ctx.engine.pending_saves.append(ctx.engine.gpa, req);
    return ctx.ok(0, "rendering {s}…", .{file.text});
}

/// The session as a replayable script: a header, the journal (successful, not undone,
/// replayable commands), then the exact camera so the view matches whatever window size
/// produced it. Shared by `save x.zmc` and the export_script tool.
pub fn writeScript(ctx: *Context, w: *std.Io.Writer) !usize {
    const eng = ctx.engine;
    try w.writeAll("# zigmol script (replay: zigmol --headless --script this_file, or `open this_file`)\n");
    const n = try eng.writeScript(w);
    if (eng.scene.models.items.len > 0) {
        const cam = eng.logicalCamera();
        try w.print("camera target {d:.3} {d:.3} {d:.3} distance {d:.3} rotation {d:.5} {d:.5} {d:.5} {d:.5} fov {d:.2}\n", .{ cam.target[0], cam.target[1], cam.target[2], cam.distance, cam.rot.x, cam.rot.y, cam.rot.z, cam.rot.w, std.math.radiansToDegrees(cam.fov_y) });
        if (cam.ortho) try w.writeAll("set projection orthographic\n");
    }
    return n;
}

fn cmdUndo(ctx: *Context, args: *Args) RunError!Result {
    try ctx.rejectExtra(args);
    const text = ctx.engine.undo() orelse return ctx.fail(null, "nothing to undo", .{});
    return ctx.ok(0, "undo: {s}", .{text});
}

fn cmdRedo(ctx: *Context, args: *Args) RunError!Result {
    try ctx.rejectExtra(args);
    const text = (try ctx.engine.redo(ctx.source)) orelse return ctx.fail(null, "nothing to redo", .{});
    return ctx.ok(0, "redo: {s}", .{text});
}

fn cmdHelp(ctx: *Context, args: *Args) RunError!Result {
    const name = if (args.next()) |t| t.text else null;
    try ctx.rejectExtra(args);
    var aw: std.Io.Writer.Allocating = .init(ctx.arena);
    ctx.engine.help(&aw.writer, name) catch return error.OutOfMemory;
    return .{ .message = aw.written() };
}

fn cmdRun(ctx: *Context, args: *Args) RunError!Result {
    // Scripts are executed by Engine.run (it needs to re-enter the engine per line).
    _ = args;
    return ctx.fail(null, "run: internal error (script execution bypassed the engine)", .{});
}

// ---------------------------------------------------------------- analysis (M6)

const analysis = @import("../core/analysis.zig");

/// The atoms of `set` in index order as (model, atom) refs, at most `max`.
fn collectAtoms(ctx: *Context, set: spec.Set, max: usize) RunError![]scene_mod.AtomRef {
    var list: std.ArrayList(scene_mod.AtomRef) = .empty;
    for (ctx.models(), 0..) |_, mi| {
        var it = set.masks[mi].iterator(.{});
        while (it.next()) |i| {
            if (list.items.len >= max) return list.toOwnedSlice(ctx.arena);
            try list.append(ctx.arena, .{ .model = @intCast(mi), .atom = @intCast(i) });
        }
    }
    return list.toOwnedSlice(ctx.arena);
}

fn refPos(ctx: *Context, r: scene_mod.AtomRef) @Vector(3, f32) {
    const p = ctx.models()[r.model].atomPos(r.atom);
    return .{ p[0], p[1], p[2] };
}

fn specOrSelection(ctx: *Context, args: *Args) RunError!spec.Set {
    if (try ctx.parseSpec(args)) |set| return set;
    if (ctx.scene().selectedCount() > 0) return spec.Set.fromSelection(ctx.arena, ctx.models());
    return spec.Set.initFull(ctx.arena, ctx.models());
}

/// Optional `cutoff <Å>` after the specifier.
fn parseCutoff(ctx: *Context, args: *Args, default: f32) RunError!f32 {
    if (args.peek()) |tok| if (std.mem.eql(u8, tok.text, "cutoff")) {
        _ = args.next();
        const v = args.next() orelse return ctx.fail(args.i, "expected a distance after 'cutoff'", .{});
        const f = std.fmt.parseFloat(f32, v.text) catch return ctx.fail(v.pos, "expected a distance in Å, got '{s}'", .{v.text});
        if (!(f > 0 and f < 50)) return ctx.fail(v.pos, "cutoff must be between 0 and 50 Å", .{});
        return f;
    };
    return default;
}

/// `spec` may end with `cutoff N`: parse the specifier text before it.
fn splitCutoff(args: *Args) ?usize {
    return std.mem.indexOf(u8, args.line[args.i..], " cutoff ");
}

fn cmdMeasure(ctx: *Context, args: *Args) RunError!Result {
    const what_tok = args.next() orelse return ctx.fail(null, "usage: measure distance|angle|dihedral <spec> | measure sasa [spec] | measure clear", .{});
    const what = what_tok.text;
    const sc = ctx.scene();
    if (std.mem.eql(u8, what, "clear")) {
        try ctx.rejectExtra(args);
        const n = sc.clearMeasures(null);
        ctx.redraw();
        return ctx.ok(0, "cleared {d} measurement(s)", .{n});
    }
    if (std.mem.eql(u8, what, "list")) {
        try ctx.rejectExtra(args);
        var aw: std.Io.Writer.Allocating = .init(ctx.arena);
        var buf: [64]u8 = undefined;
        for (sc.measures.items) |m| {
            if (m.kind == .hbond) continue;
            aw.writer.print("{s} ", .{@tagName(m.kind)}) catch return error.OutOfMemory;
            for (m.atoms[0..m.n]) |a| aw.writer.print("{s} ", .{spec.atomSpec(&buf, a.model, ctx.models()[a.model], a.atom)}) catch return error.OutOfMemory;
            aw.writer.print("= {d:.2}{s}\n", .{ m.value, if (m.kind == .distance) " Å" else "°" }) catch return error.OutOfMemory;
        }
        return .{ .message = std.mem.trimEnd(u8, aw.written(), "\n") };
    }
    try ctx.requireModels();
    if (std.mem.eql(u8, what, "sasa")) return measureSasa(ctx, args);
    const need: usize = if (std.mem.eql(u8, what, "distance")) 2 else if (std.mem.eql(u8, what, "angle")) 3 else if (std.mem.eql(u8, what, "dihedral")) 4 else return ctx.failUnknown(what_tok, "measurement", spec.closest(what, &.{ "distance", "angle", "dihedral", "sasa", "clear", "list" }, 2));
    const set = try specOrSelection(ctx, args);
    try ctx.rejectExtra(args);
    const atoms = try collectAtoms(ctx, set, need + 1);
    if (atoms.len != need) return ctx.fail(null, "measure {s} needs exactly {d} atoms, got {d} (name them with @, e.g. :10@CA | :20@CA)", .{ what, need, if (set.count() > need + 1) set.count() else atoms.len });
    var m: scene_mod.Measure = .{ .kind = undefined, .atoms = undefined, .n = @intCast(need), .value = 0 };
    for (atoms, 0..) |a, i| m.atoms[i] = a;
    var sb: [4][48]u8 = undefined;
    var names: [4][]const u8 = undefined;
    for (atoms, 0..) |a, i| names[i] = spec.atomSpec(&sb[i], a.model, ctx.models()[a.model], a.atom);
    switch (need) {
        2 => {
            m.kind = .distance;
            m.value = analysis.distance(refPos(ctx, atoms[0]), refPos(ctx, atoms[1]));
            try sc.addMeasure(m);
            const res = try ctx.engine.s.newResults(ctx.engine.gpa, .measure, "distance", &.{ "atom", "atom", "distance" }, ctx.engine.cur_line);
            var vb: [24]u8 = undefined;
            const v = std.fmt.bufPrint(&vb, "{d:.2} Å", .{m.value}) catch "";
            try res.add(ctx.engine.gpa, &.{ names[0], names[1], v }, try std.fmt.allocPrint(ctx.arena, "{s} | {s}", .{ names[0], names[1] }));
            ctx.redraw();
            return ctx.ok(2, "{s} – {s}: {d:.2} Å", .{ names[0], names[1], m.value });
        },
        3 => {
            m.kind = .angle;
            m.value = analysis.angle(refPos(ctx, atoms[0]), refPos(ctx, atoms[1]), refPos(ctx, atoms[2]));
            try sc.addMeasure(m);
            ctx.redraw();
            return ctx.ok(3, "{s} – {s} – {s}: {d:.1}°", .{ names[0], names[1], names[2], m.value });
        },
        else => {
            m.kind = .dihedral;
            m.value = analysis.dihedral(refPos(ctx, atoms[0]), refPos(ctx, atoms[1]), refPos(ctx, atoms[2]), refPos(ctx, atoms[3]));
            try sc.addMeasure(m);
            ctx.redraw();
            return ctx.ok(4, "{s} – {s} – {s} – {s}: {d:.1}°", .{ names[0], names[1], names[2], names[3], m.value });
        },
    }
}

fn measureSasa(ctx: *Context, args: *Args) RunError!Result {
    const set = try specOrSelection(ctx, args);
    try ctx.rejectExtra(args);
    const eng = ctx.engine;
    const res = try eng.s.newResults(eng.gpa, .sasa, "SASA (zsasa, ProtOr radii, probe 1.4 Å)", &.{ "residue", "area Å²", "atoms" }, eng.cur_line);
    var total: f64 = 0;
    var natoms: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        if (set.masks[mi].count() == 0) continue;
        const per_atom = try ctx.arena.alloc(f32, m.atomCount());
        // every atom of the model occludes; the selection decides what is summed and listed
        _ = sasa_mod.perAtom(eng.gpa, m, .{}, per_atom) catch |e| return ctx.fail(null, "sasa: {s}", .{@errorName(e)});
        for (0..m.atomCount()) |i| if (set.masks[mi].isSet(i)) {
            total += per_atom[i];
        };
        // per residue
        var ri: usize = 0;
        while (ri < m.residues.len) : (ri += 1) {
            const r = m.residues[ri];
            var area: f32 = 0;
            var count: usize = 0;
            for (r.atom_start..r.atom_start + r.atom_count) |i| if (set.masks[mi].isSet(i)) {
                area += per_atom[i];
                count += 1;
            };
            if (count == 0) continue;
            natoms += count;
            var rb: [32]u8 = undefined;
            var nb: [48]u8 = undefined;
            var ab: [24]u8 = undefined;
            var cb: [16]u8 = undefined;
            const rs = spec.residueSpec(&rb, mi, m, ri);
            try res.add(eng.gpa, &.{
                std.fmt.bufPrint(&nb, "{s} {s}", .{ r.compId(), rs }) catch "",
                std.fmt.bufPrint(&ab, "{d:.1}", .{area}) catch "",
                std.fmt.bufPrint(&cb, "{d}", .{count}) catch "",
            }, rs);
        }
    }
    return ctx.ok(natoms, "SASA of {d} atoms: {d:.0} Å² ({d} residues in the results tab)", .{ natoms, total, res.rows.items.len });
}

fn cmdHbonds(ctx: *Context, args: *Args) RunError!Result {
    const sc = ctx.scene();
    if (args.peek()) |tok| if (std.mem.eql(u8, tok.text, "clear")) {
        _ = args.next();
        try ctx.rejectExtra(args);
        const n = sc.clearMeasures(.hbond);
        ctx.redraw();
        return ctx.ok(0, "removed {d} hydrogen bond(s)", .{n});
    };
    try ctx.requireModels();
    // `cutoff N` may follow the specifier: parse the spec on the text before it
    var cutoff: f32 = 3.5;
    var set: spec.Set = undefined;
    if (args.peek()) |tok| if (std.mem.eql(u8, tok.text, "cutoff")) {
        cutoff = try parseCutoff(ctx, args, 3.5);
        try ctx.rejectExtra(args);
        set = try specOrSelection(ctx, args);
        return hbondsRun(ctx, set, cutoff);
    };
    if (splitCutoff(args)) |rel| {
        var sub: Args = .{ .line = args.line[0 .. args.i + rel], .i = args.i };
        set = try specOrSelection(ctx, &sub);
        try ctx.rejectExtra(&sub);
        args.i += rel + 1;
        cutoff = try parseCutoff(ctx, args, 3.5);
        try ctx.rejectExtra(args);
    } else {
        set = try specOrSelection(ctx, args);
        try ctx.rejectExtra(args);
    }
    return hbondsRun(ctx, set, cutoff);
}

fn hbondsRun(ctx: *Context, set: spec.Set, cutoff: f32) RunError!Result {
    const sc = ctx.scene();
    const eng = ctx.engine;
    _ = sc.clearMeasures(.hbond);
    const res = try eng.s.newResults(eng.gpa, .hbonds, "hydrogen bonds", &.{ "donor", "acceptor", "distance" }, eng.cur_line);
    var total: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        if (set.masks[mi].count() == 0) continue;
        const whole = set.masks[mi].count() == m.atomCount();
        const list = analysis.hbonds(eng.gpa, m, if (whole) null else &set.masks[mi], cutoff) catch |e| return ctx.fail(null, "hbonds: {s}", .{@errorName(e)});
        defer eng.gpa.free(list);
        for (list) |hb| {
            try sc.addMeasure(.{ .kind = .hbond, .atoms = .{ .{ .model = @intCast(mi), .atom = hb.donor }, .{ .model = @intCast(mi), .atom = hb.acceptor }, undefined, undefined }, .n = 2, .value = hb.dist });
            var db: [48]u8 = undefined;
            var ab: [48]u8 = undefined;
            var vb: [24]u8 = undefined;
            const d = spec.atomSpec(&db, mi, m, hb.donor);
            const a = spec.atomSpec(&ab, mi, m, hb.acceptor);
            try res.add(eng.gpa, &.{ d, a, std.fmt.bufPrint(&vb, "{d:.2} Å", .{hb.dist}) catch "" }, try std.fmt.allocPrint(ctx.arena, "{s} | {s}", .{ d, a }));
            total += 1;
        }
    }
    ctx.redraw();
    return ctx.ok(total, "{d} hydrogen bond(s) within {d:.1} Å (listed in the analysis tab)", .{ total, cutoff });
}

fn cmdContacts(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    var cutoff: f32 = 4.0;
    var set: spec.Set = undefined;
    if (args.peek()) |tok| if (std.mem.eql(u8, tok.text, "cutoff")) {
        cutoff = try parseCutoff(ctx, args, 4.0);
        try ctx.rejectExtra(args);
        set = try specOrSelection(ctx, args);
        return contactsRun(ctx, set, cutoff);
    };
    if (splitCutoff(args)) |rel| {
        var sub: Args = .{ .line = args.line[0 .. args.i + rel], .i = args.i };
        set = try specOrSelection(ctx, &sub);
        try ctx.rejectExtra(&sub);
        args.i += rel + 1;
        cutoff = try parseCutoff(ctx, args, 4.0);
        try ctx.rejectExtra(args);
    } else {
        set = try specOrSelection(ctx, args);
        try ctx.rejectExtra(args);
    }
    return contactsRun(ctx, set, cutoff);
}

fn contactsRun(ctx: *Context, set: spec.Set, cutoff: f32) RunError!Result {
    const eng = ctx.engine;
    const res = try eng.s.newResults(eng.gpa, .contacts, "contacts", &.{ "residue", "contact residue", "closest atoms", "distance" }, eng.cur_line);
    var total: usize = 0;
    for (ctx.models(), 0..) |m, mi| {
        if (set.masks[mi].count() == 0) continue;
        const whole = set.masks[mi].count() == m.atomCount();
        const list = analysis.contacts(eng.gpa, m, if (whole) null else &set.masks[mi], cutoff) catch |e| return ctx.fail(null, "contacts: {s}", .{@errorName(e)});
        defer eng.gpa.free(list);
        for (list) |ct| {
            // list the residue inside the set first
            const inside_a = whole or set.masks[mi].isSet(ct.atom_a);
            const ra: usize = if (inside_a) ct.res_a else ct.res_b;
            const rb: usize = if (inside_a) ct.res_b else ct.res_a;
            const aa: usize = if (inside_a) ct.atom_a else ct.atom_b;
            const ab: usize = if (inside_a) ct.atom_b else ct.atom_a;
            var b1: [48]u8 = undefined;
            var b2: [48]u8 = undefined;
            var b3: [32]u8 = undefined;
            var b4: [24]u8 = undefined;
            var r1: [32]u8 = undefined;
            var r2: [32]u8 = undefined;
            const s1 = spec.residueSpec(&r1, mi, m, ra);
            const s2 = spec.residueSpec(&r2, mi, m, rb);
            try res.add(eng.gpa, &.{
                std.fmt.bufPrint(&b1, "{s} {s}", .{ m.residues[ra].compId(), s1 }) catch "",
                std.fmt.bufPrint(&b2, "{s} {s}", .{ m.residues[rb].compId(), s2 }) catch "",
                std.fmt.bufPrint(&b3, "{s}–{s}", .{ m.atomName(aa), m.atomName(ab) }) catch "",
                std.fmt.bufPrint(&b4, "{d:.2} Å", .{ct.dist}) catch "",
            }, try std.fmt.allocPrint(ctx.arena, "{s} | {s}", .{ s1, s2 }));
            total += 1;
        }
    }
    return ctx.ok(total, "{d} residue contact(s) within {d:.1} Å (in the results tab)", .{ total, cutoff });
}

fn cmdAlign(ctx: *Context, args: *Args) RunError!Result {
    try ctx.requireModels();
    const mob_tok = args.next() orelse return ctx.fail(null, "usage: align <model> [to] <reference>", .{});
    if (args.peek()) |t| if (std.mem.eql(u8, t.text, "to")) {
        _ = args.next();
    };
    const ref_tok = args.next() orelse return ctx.fail(args.i, "align: expected the reference model (e.g. #1)", .{});
    try ctx.rejectExtra(args);
    const mob = parseModelRef(ctx, mob_tok) orelse return ctx.fail(mob_tok.pos, "align: expected a model like #2, got '{s}'", .{mob_tok.text});
    const ref = parseModelRef(ctx, ref_tok) orelse return ctx.fail(ref_tok.pos, "align: expected a model like #1, got '{s}'", .{ref_tok.text});
    if (mob == ref) return ctx.fail(null, "align: the two models must differ", .{});
    const eng = ctx.engine;
    const ms = ctx.models()[mob];
    const rs = ctx.models()[ref];
    // the move is recorded against one coordinate array; a trajectory would lose it on the next frame
    if (ms.frameCount() > 1) return ctx.fail(null, "align: #{d} has {d} frames; align works on single-frame models", .{ mob + 1, ms.frameCount() });
    const pairs = analysis.pairCA(eng.gpa, ms, rs) catch |e| return ctx.fail(null, "align: {s}", .{@errorName(e)});
    defer eng.gpa.free(pairs.a);
    defer eng.gpa.free(pairs.b);
    if (pairs.a.len < 3) return ctx.fail(null, "align: fewer than 3 CA pairs match by chain and residue number", .{});
    const pa = try ctx.arena.alloc(@Vector(3, f32), pairs.a.len);
    const pb = try ctx.arena.alloc(@Vector(3, f32), pairs.a.len);
    for (pairs.a, pairs.b, 0..) |ia, ib, k| {
        const qa = ms.atomPos(ia);
        const qb = rs.atomPos(ib);
        pa[k] = .{ qa[0], qa[1], qa[2] };
        pb[k] = .{ qb[0], qb[1], qb[2] };
    }
    const sp = analysis.kabsch(pa, pb) orelse return ctx.fail(null, "align: superposition failed", .{});
    try ctx.beginEdit(mob, .coords);
    const coords = ms.coords();
    var i: usize = 0;
    while (i + 2 < coords.len) : (i += 3) {
        const q = sp.apply(.{ coords[i], coords[i + 1], coords[i + 2] });
        coords[i] = q[0];
        coords[i + 1] = q[1];
        coords[i + 2] = q[2];
    }
    eng.markDirtyPublic(.coords);
    const res = try eng.s.newResults(eng.gpa, .superpose, "align", &.{ "model", "reference", "CA pairs", "RMSD" }, eng.cur_line);
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    var b4: [24]u8 = undefined;
    try res.add(eng.gpa, &.{
        std.fmt.bufPrint(&b1, "#{d}", .{mob + 1}) catch "",
        std.fmt.bufPrint(&b2, "#{d}", .{ref + 1}) catch "",
        std.fmt.bufPrint(&b3, "{d}", .{sp.pairs}) catch "",
        std.fmt.bufPrint(&b4, "{d:.2} Å", .{sp.rmsd}) catch "",
    }, try std.fmt.allocPrint(ctx.arena, "#{d} | #{d}", .{ mob + 1, ref + 1 }));
    return ctx.ok(ms.atomCount(), "aligned #{d} onto #{d}: {d} CA pairs, RMSD {d:.2} Å", .{ mob + 1, ref + 1, sp.pairs, sp.rmsd });
}

fn parseModelRef(ctx: *Context, tok: @import("engine.zig").Token) ?usize {
    const t = if (tok.text.len > 0 and tok.text[0] == '#') tok.text[1..] else tok.text;
    const n = std.fmt.parseInt(usize, t, 10) catch return null;
    if (n == 0 or n > ctx.models().len) return null;
    return n - 1;
}

fn cmdChat(ctx: *Context, args: *Args) RunError!Result {
    const sub_tok = args.next() orelse return ctx.fail(null, "usage: chat login [key] | chat code <code> | chat logout | chat status | chat cancel", .{});
    const arg = args.rest();
    const known = [_][]const u8{ "login", "code", "logout", "status", "cancel" };
    var ok = false;
    for (known) |k| ok = ok or std.mem.eql(u8, k, sub_tok.text);
    if (!ok) return ctx.failUnknown(sub_tok, "chat subcommand", spec.closest(sub_tok.text, &known, 2));
    const hook = ctx.engine.chat_hook orelse return ctx.fail(null, "chat: not available in this session", .{});
    const msg = hook.run(hook.ctx, ctx.arena, sub_tok.text, arg) catch |e| return ctx.fail(null, "chat {s}: {s}", .{ sub_tok.text, @errorName(e) });
    return .{ .message = msg };
}

fn cmdPlugin(ctx: *Context, args: *Args) RunError!Result {
    const sub_tok = args.next() orelse return ctx.fail(null, "plugin: expected list, rescan, load, unload, reload, approve or deny", .{});
    const sub = sub_tok.text;
    const known = [_][]const u8{ "list", "rescan", "load", "unload", "reload", "approve", "deny" };
    var ok = false;
    for (known) |k| ok = ok or std.mem.eql(u8, k, sub);
    if (!ok) return ctx.fail(sub_tok.pos, "plugin: unknown subcommand '{s}'", .{sub});
    const arg: []const u8 = if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "rescan")) blk: {
        try ctx.rejectExtra(args);
        break :blk "";
    } else blk: {
        const t = args.next() orelse return ctx.fail(null, "plugin {s}: expected a {s}", .{ sub, if (std.mem.eql(u8, sub, "load")) "directory" else "plugin name" });
        try ctx.rejectExtra(args);
        break :blk t.text;
    };
    const hook = ctx.engine.plugin_hook orelse return ctx.fail(null, "plugin: plugins are not available in this session", .{});
    const msg = hook.run(hook.ctx, ctx.arena, sub, arg) catch |e| return ctx.fail(null, "plugin {s}: {s}", .{ sub, @errorName(e) });
    return .{ .message = msg };
}

/// `tab`: the app's hook creates / selects / closes sessions synchronously, so the rest of the
/// line already runs in the new tab (`tab new; open 4hhb`).
fn cmdTab(ctx: *Context, args: *Args) RunError!Result {
    const tok = args.next() orelse return ctx.fail(null, "usage: tab <n> | tab new | tab close [n]", .{});
    const hook = ctx.engine.tab_hook orelse return ctx.fail(null, "tab: not available in this session", .{});
    var sub: []const u8 = tok.text;
    var arg: []const u8 = "";
    if (std.mem.eql(u8, tok.text, "new")) {
        try ctx.rejectExtra(args);
    } else if (std.mem.eql(u8, tok.text, "close")) {
        if (args.next()) |n| {
            _ = std.fmt.parseInt(usize, n.text, 10) catch return ctx.fail(n.pos, "tab close: expected a tab number, got '{s}'", .{n.text});
            arg = n.text;
        }
        try ctx.rejectExtra(args);
    } else if (std.mem.eql(u8, tok.text, "rename")) {
        // `tab rename [n] <name>`: the hook gets "<n> <name>" (n = 0 for the current tab)
        const first = args.next() orelse return ctx.fail(args.i, "tab rename: expected a name", .{});
        var n: usize = 0;
        var name = first.text;
        if (std.fmt.parseInt(usize, first.text, 10)) |v| {
            if (args.next()) |second| {
                n = v;
                name = second.text;
            }
        } else |_| {}
        try ctx.rejectExtra(args);
        if (name.len > 64) return ctx.fail(first.pos, "tab rename: the name is longer than 64 bytes", .{});
        arg = std.fmt.allocPrint(ctx.arena, "{d} {s}", .{ n, name }) catch return error.OutOfMemory;
    } else {
        _ = std.fmt.parseInt(usize, tok.text, 10) catch return ctx.failUnknown(tok, "tab subcommand", spec.closest(tok.text, &.{ "new", "close", "rename" }, 2));
        try ctx.rejectExtra(args);
        sub = "select";
        arg = tok.text;
    }
    const msg = hook.run(hook.ctx, ctx.arena, sub, arg) catch |e| return ctx.fail(null, "tab {s}: {s}", .{ tok.text, @errorName(e) });
    return .{ .message = msg };
}

fn cmdQuit(ctx: *Context, args: *Args) RunError!Result {
    try ctx.rejectExtra(args);
    ctx.engine.quit_requested = true;
    return ctx.ok(0, "bye", .{});
}
