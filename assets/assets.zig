//! Embedded assets (fonts, icons). Imported as `@import("assets")`.
pub const font_inter = @embedFile("fonts/Inter-Regular.ttf");
pub const font_jetbrains_mono = @embedFile("fonts/JetBrainsMono-Regular.ttf");
/// Noto Sans JP Regular cut to JIS X 0208 + half-width katakana (tools/subset_jp_font.py): Japanese
/// looks the same on every OS; a system CJK font is merged after it for the rest (Chinese, rare kanji).
pub const font_noto_jp = @embedFile("fonts/NotoSansJP-Regular-jis.ttf");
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
