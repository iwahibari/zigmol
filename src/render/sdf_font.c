/* Runtime SDF glyph atlas builder (SPEC §7 "ラベル: SDFフォントアトラス").
 * Rasterizes ASCII 32..126 from a TTF into an 8-bit signed-distance-field
 * atlas with stb_truetype. The implementation is compiled here with
 * STBTT_STATIC so its symbols stay file-local; the ImGui library compiles
 * its own copy inside a C++ namespace, so the two never clash. */
#define STBTT_STATIC
#define STB_TRUETYPE_IMPLEMENTATION
#include "imstb_truetype.h"

#include <string.h>

typedef struct {
    int x0, y0, x1, y1; /* glyph box in atlas pixels (exclusive max) */
    float xoff, yoff;   /* offset of the box's top-left from the pen position (baseline, in pixels; y down) */
    float advance;      /* horizontal advance in pixels */
} zm_glyph;

#define ZM_FIRST_CP 32
#define ZM_LAST_CP 255
#define ZM_GUTTER 1

/* Rasterize SDF glyphs for codepoints 32..255 (ASCII + Latin-1: Å, °, µ…) at `pixel_height` px with `padding` px of distance range
 * into an atlas of atlas_w x atlas_h (8-bit, 128 = on the outline, >128 inside) using row packing.
 * Fills glyphs[224] (the C1 control range 127..159 gets empty boxes). Returns 0 on success, -1 if the font fails to load, -2 if the atlas is too small. */
int zm_sdf_atlas_build(const unsigned char* ttf, int ttf_len, float pixel_height, int padding,
                       unsigned char* atlas, int atlas_w, int atlas_h, zm_glyph* glyphs,
                       float* ascent_px, float* descent_px, float* line_gap_px) {
    (void)ttf_len; /* stb_truetype trusts the buffer; the font is embedded and known-good */
    stbtt_fontinfo font;
    int offset = stbtt_GetFontOffsetForIndex(ttf, 0);
    if (offset < 0 || !stbtt_InitFont(&font, ttf, offset)) return -1;

    float scale = stbtt_ScaleForPixelHeight(&font, pixel_height);
    int ascent, descent, line_gap;
    stbtt_GetFontVMetrics(&font, &ascent, &descent, &line_gap);
    *ascent_px = (float)ascent * scale;
    *descent_px = (float)descent * scale;
    *line_gap_px = (float)line_gap * scale;

    memset(atlas, 0, (size_t)atlas_w * (size_t)atlas_h);
    memset(glyphs, 0, sizeof(zm_glyph) * (ZM_LAST_CP - ZM_FIRST_CP + 1));

    /* Row packing: glyphs are placed left to right; when one does not fit the
     * row, a new row starts below the tallest glyph of the previous row. */
    int pen_x = ZM_GUTTER, pen_y = ZM_GUTTER, row_h = 0;
    for (int cp = ZM_FIRST_CP; cp <= ZM_LAST_CP; cp++) {
        zm_glyph* g = &glyphs[cp - ZM_FIRST_CP];
        int adv, lsb;
        stbtt_GetCodepointHMetrics(&font, cp, &adv, &lsb);
        g->advance = (float)adv * scale;

        int w = 0, h = 0, xoff = 0, yoff = 0;
        unsigned char* bmp = stbtt_GetCodepointSDF(&font, scale, cp, padding, 128, 128.0f / (float)padding,
                                                   &w, &h, &xoff, &yoff);
        if (bmp == NULL || w <= 0 || h <= 0) {
            /* No outline (space): zero-size box, advance only. */
            if (bmp) stbtt_FreeSDF(bmp, NULL);
            continue;
        }
        if (w + 2 * ZM_GUTTER > atlas_w || h + 2 * ZM_GUTTER > atlas_h) {
            stbtt_FreeSDF(bmp, NULL);
            return -2;
        }
        if (pen_x + w + ZM_GUTTER > atlas_w) {
            pen_x = ZM_GUTTER;
            pen_y += row_h + ZM_GUTTER;
            row_h = 0;
        }
        if (pen_y + h + ZM_GUTTER > atlas_h) {
            stbtt_FreeSDF(bmp, NULL);
            return -2;
        }
        for (int y = 0; y < h; y++)
            memcpy(atlas + (size_t)(pen_y + y) * (size_t)atlas_w + (size_t)pen_x, bmp + (size_t)y * (size_t)w, (size_t)w);
        stbtt_FreeSDF(bmp, NULL);

        g->x0 = pen_x;
        g->y0 = pen_y;
        g->x1 = pen_x + w;
        g->y1 = pen_y + h;
        g->xoff = (float)xoff;
        g->yoff = (float)yoff;

        pen_x += w + ZM_GUTTER;
        if (h > row_h) row_h = h;
    }
    return 0;
}
