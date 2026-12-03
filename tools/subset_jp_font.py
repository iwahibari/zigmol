#!/usr/bin/env python3
"""Build the bundled UI font: Noto Sans JP Regular cut down to JIS X 0208 (kana, symbols, JIS
level 1 and 2 kanji), half-width katakana, the full-width forms, and the Latin / Greek /
punctuation / symbol blocks the UI needs (it is the only UI font).

    python3 tools/subset_jp_font.py 'NotoSansJP[wght].ttf' assets/fonts/NotoSansJP-Regular-jis.ttf

Needs fonttools (pip install fonttools). The source is Google Fonts' variable font
(https://github.com/google/fonts/tree/main/ofl/notosansjp); a static font works too. The
Regular instance is taken, layout tables and hinting are dropped (ImGui's stb_truetype uses
neither). The vertical metrics are set to Inter's (ascent 0.969 em, descent 0.242 em) so the
UI's line heights are what they were with Inter.
"""
import sys

from fontTools import subset
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer


def jis_codepoints():
    cps = set()
    # JIS X 0208 = everything ISO-2022-JP can encode beyond ASCII (6,879 characters)
    for cp in range(0x80, 0x10000):
        ch = chr(cp)
        if 0xD800 <= cp <= 0xDFFF:
            continue
        try:
            ch.encode("iso2022_jp")
        except UnicodeEncodeError:
            continue
        cps.add(cp)
    # Latin, Greek, Cyrillic, punctuation, arrows, math and shapes: the UI font is this one
    # font alone (Inter / JetBrains Mono are gone), so the ASCII and symbol blocks come too
    cps.update(range(0x20, 0x7F))  # ASCII
    cps.update(range(0xA0, 0x180))  # Latin-1 Supplement, Latin Extended-A (Å, °, ×, é, ő, …)
    cps.update(range(0x370, 0x400))  # Greek (α-helix, β-strand)
    cps.update(range(0x2000, 0x2070))  # general punctuation (– — … ‘ ’ “ ”)
    cps.update(range(0x20A0, 0x20D0))  # currency
    cps.update(range(0x2100, 0x2150))  # letterlike (Å as U+212B, ℃, №)
    cps.update(range(0x2190, 0x2200))  # arrows
    cps.update(range(0x2200, 0x2300))  # mathematical operators (≤ ≥ ≈ ∞ ∑)
    cps.update(range(0x2500, 0x2600))  # box drawing, blocks, geometric shapes (▸ ▾ ● ■)
    cps.update(range(0x2600, 0x2700))  # misc symbols (★ ☐ ☑ ⚠)
    cps.update(range(0x2700, 0x27C0))  # dingbats (✓ ✗ ➜)
    cps.update(range(0x3000, 0x3040))  # CJK punctuation
    cps.update(range(0x3040, 0x3100))  # hiragana, katakana
    cps.update(range(0xFF00, 0xFFF0))  # full-width forms, half-width katakana
    cps.update([0x00A5, 0x203E, 0x2015, 0x2225, 0xFF5E, 0x301C, 0x2212])  # yen, overline, dash, ∥, ～, 〜, minus
    return sorted(cps)


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        sys.exit(2)
    src, dst = sys.argv[1], sys.argv[2]
    font = TTFont(src)
    if "fvar" in font:
        font = instancer.instantiateVariableFont(font, {"wght": 400})
    cps = jis_codepoints()
    options = subset.Options()
    options.layout_features = []
    options.hinting = False
    options.notdef_outline = True
    options.name_IDs = [0, 1, 2, 3, 4, 5, 6, 13, 14]
    options.drop_tables += ["BASE", "vhea", "vmtx", "VORG", "meta", "DSIG", "GSUB", "GPOS"]
    options.recalc_bounds = True
    options.glyph_names = False  # post format 3: no glyph names (ImGui looks glyphs up by code point)
    sub = subset.Subsetter(options)
    sub.populate(unicodes=cps)
    sub.subset(font)
    upm = font["head"].unitsPerEm
    for tbl, asc, desc in (("hhea", "ascent", "descent"), ("OS/2", "sTypoAscender", "sTypoDescender")):
        setattr(font[tbl], asc, round(0.96875 * upm))
        setattr(font[tbl], desc, -round(0.2421875 * upm))
    font["hhea"].lineGap = 0
    font["OS/2"].sTypoLineGap = 0
    font["OS/2"].usWinAscent = round(1.16 * upm)
    font["OS/2"].usWinDescent = round(0.288 * upm)
    font.save(dst)
    out = TTFont(dst)
    print(f"{dst}: {len(out.getGlyphOrder())} glyphs for {len(cps)} code points")


if __name__ == "__main__":
    main()
