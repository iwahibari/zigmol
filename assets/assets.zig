//! Embedded assets (fonts, icons). Imported as `@import("assets")`.
pub const font_jetbrains_mono = @embedFile("fonts/JetBrainsMono-Regular.ttf");
/// The UI font: Noto Sans JP Regular cut to Latin / Greek / symbols + JIS X 0208 + half-width katakana
/// (tools/subset_jp_font.py), with Inter's vertical metrics. Also the 3D label atlas. A system CJK
/// font is merged after it for what it lacks (Chinese, Korean, kanji outside JIS level 1-2).
pub const font_noto_jp = @embedFile("fonts/NotoSansJP-Regular-jis.ttf");
/// The UI icons: Material Icons Two Tone cut to the icons zigmol uses, one glyph per tone
/// (tools/subset_icon_font.py; the table is src/ui/icon_font.zig).
pub const font_material_icons = @embedFile("fonts/MaterialIconsTwoTone-zigmol.otf");
/// The built-in themes (src/ui/theme_file.zig parses them; dark.json equals theme.zig's defaults).
pub const theme_dark = @embedFile("themes/dark.json");
pub const theme_light = @embedFile("themes/light.json");
/// App icons rendered from assets/logo/zigmol-symbol-black-bg.svg (desktop entry, window icon).
pub const icon_16 = @embedFile("icons/zigmol-16.png");
pub const icon_24 = @embedFile("icons/zigmol-24.png");
pub const icon_32 = @embedFile("icons/zigmol-32.png");
pub const icon_48 = @embedFile("icons/zigmol-48.png");
pub const icon_64 = @embedFile("icons/zigmol-64.png");
pub const icon_128 = @embedFile("icons/zigmol-128.png");
pub const icon_256 = @embedFile("icons/zigmol-256.png");
pub const icon_512 = @embedFile("icons/zigmol-512.png");
/// 64×64 RGBA of the same icon (X11 / Windows window icon; Wayland takes it from the entry).
pub const icon_64_rgba = @embedFile("icons/zigmol-64.rgba");
