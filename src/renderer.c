#include <stdio.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <assert.h>
#include <math.h>
#include <string.h>
#include <limits.h>
#include <ft2build.h>
#include FT_FREETYPE_H
#include FT_LCD_FILTER_H
#include FT_OUTLINE_H
#include FT_COLOR_H
#include FT_TRUETYPE_IDS_H
#include FT_SFNT_NAMES_H
#include FT_SYSTEM_H
#include <hb.h>
#include <hb-ft.h>

#include "renderer.h"
#include "memory_stats.h"
#include "d3d11_backend.h"
#include "font_raster_internal.h"
#include "image_scale.h"
#include "mapped_file.h"
#include "renwindow.h"

// uncomment the line below for more debugging information through printf
// #define RENDERER_DEBUG

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static RenWindow **window_list = NULL;
static RenWindow *target_window = NULL;
static size_t window_count = 0;

// draw_rect_surface is used as a 1x1 surface to simplify ren_draw_rect with blending
static SDL_Surface *draw_rect_surface = NULL;
static FT_Library library = NULL;
static RenTextFrameStats g_text_frame_stats;
static RenTextFrameStats g_text_last_frame_stats;

static double renderer_perf_ms(uint64_t start, uint64_t end) {
  uint64_t freq = SDL_GetPerformanceFrequency();
  if (!freq) return 0.0;
  return ((double)(end - start) * 1000.0) / (double)freq;
}

void ren_text_stats_begin_frame(void) {
  memset(&g_text_frame_stats, 0, sizeof(g_text_frame_stats));
}

void ren_text_stats_end_frame(void) {
  g_text_last_frame_stats = g_text_frame_stats;
}

const RenTextFrameStats *ren_text_get_last_frame_stats(void) {
  return &g_text_last_frame_stats;
}

#define check_alloc(P) _check_alloc(P, __FILE__, __LINE__)
static void* _check_alloc(void *ptr, const char *const file, size_t ln) {
  if (!ptr) {
    fprintf(stderr, "%s:%zu: memory allocation failed\n", file, ln);
    exit(EXIT_FAILURE);
  }
  return ptr;
}

static uint32_t hash_bytes(const void *data, size_t size) {
  const unsigned char *p = data;
  uint32_t h = 2166136261u;
  while (size--) {
    h = (h ^ *p++) * 16777619u;
  }
  return h;
}

// getting freetype error messages (https://freetype.org/freetype2/docs/reference/ft2-error_enumerations.html)
static const char *const get_ft_error(FT_Error err) {
#undef FTERRORS_H_
#define FT_ERROR_START_LIST switch (FT_ERROR_BASE(err)) {
#define FT_ERRORDEF(e, v, s) case v: return s;
#define FT_ERROR_END_LIST }
#include FT_ERRORS_H
  return "unknown error";
}

// the parameters passed into freetype's scanline converter
typedef struct {
  SDL_Surface *surface;
  SDL_Rect clip;
  RenColor color;
  SDL_Window *window;
  bool failed;
} RenPolyParams;

/************************* Fonts *************************/

// approximate number of glyphs per atlas surface
#define GLYPHS_PER_ATLAS 96
// some padding to add to atlas surface to store more glyphs
#define FONT_HEIGHT_OVERFLOW_PX 0
#define FONT_WIDTH_OVERFLOW_PX 9

// maximum unicode codepoint supported (https://stackoverflow.com/a/52203901)
#define MAX_UNICODE 0x10FFFF
// number of rows and columns in the codepoint map
#define CHARMAP_ROW 128
#define CHARMAP_COL ((unsigned int)ceil((float)MAX_UNICODE / CHARMAP_ROW))

// the maximum number of glyphs for OpenType
#define MAX_GLYPHS 65535
// number of rows and columns in the glyph map
#define GLYPHMAP_ROW 128
#define GLYPHMAP_COL ((unsigned int)ceil((float)MAX_GLYPHS / GLYPHMAP_ROW))

// number of subpixel bitmaps
#define SUBPIXEL_BITMAPS_CACHED 3
_Static_assert(
  SUBPIXEL_BITMAPS_CACHED == ANVIL_FONT_SUBPIXEL_PHASES,
  "glyph cache and placement phase counts must match"
);
// bounded shaped working set; storage grows only when the font needs it
#define SHAPED_RUN_CACHE_MAX 4096
#define SHAPED_RUN_CACHE_BUCKETS 1024
_Static_assert(SHAPED_RUN_CACHE_MAX < UINT16_MAX, "shaped cache indices must fit");
// maximum shaped run byte length to retain
#define SHAPED_RUN_CACHE_MAX_TEXT 256

// the bitmap format of the glyph
typedef enum {
  EGlyphFormatGrayscale, // 8bit graysclae
  EGlyphFormatSubpixel,  // 24bit subpixel
  EGlyphFormatColor,     // 32bit BGRA color
  EGlyphFormatSize
} ERenGlyphFormat;

// extra flags to store glyph info
typedef enum {
  EGlyphNone = 0,             // glyph is not loaded
  EGlyphXAdvance = (1 << 0L), // xadvance is loaded
  EGlyphBitmap = (1 << 1L),   // bitmap is loaded
  EGlyphEmpty = (1 << 2L)     // glyph has no bitmap, such as a ligature spacer
} ERenGlyphFlags;

// metrics for a loaded glyph
typedef struct {
  float xadvance;
  unsigned short atlas_idx, surface_idx;
  int bitmap_left, bitmap_top;
  unsigned int x1, y0, y1;
  unsigned short flags;
  unsigned char format;
} GlyphMetric;

// maps codepoints -> glyph IDs
typedef struct {
  unsigned int *rows[CHARMAP_ROW];
} CharMap;

// a bitmap atlas with a fixed width, each surface acting as a bump allocator
typedef struct {
  SDL_Surface **surfaces;
  unsigned int width, nsurface;
} GlyphAtlas;

// maps glyph IDs -> glyph metrics
typedef struct {
  // accessed with metrics[bitmap_idx][glyph_id / nrow][glyph_id - (row * ncol)]
  GlyphMetric *metrics[SUBPIXEL_BITMAPS_CACHED][GLYPHMAP_ROW];
  // accessed by atlas[glyph_format][atlas_idx].surfaces[surface_idx]
  GlyphAtlas *atlas[EGlyphFormatSize];
  size_t natlas[EGlyphFormatSize];
  size_t bytesize;
} GlyphMap;

typedef struct {
  char *text;
  hb_glyph_info_t *glyph_infos;
  hb_glyph_position_t *glyph_positions;
  size_t len;
  unsigned int glyph_count;
  uint32_t hash;
  uint32_t generation;
  double width;
  int x_offset;
  bool has_x_offset;
  uint16_t hash_next; // entry index + 1; zero ends the bucket chain
  uint16_t lru_prev, lru_next;
} ShapedRunCacheEntry;

typedef struct {
  uint64_t font_ids[FONT_FALLBACK_MAX];
  uint32_t font_generations[FONT_FALLBACK_MAX];
  uint8_t *rows[CHARMAP_ROW];
} TextFontResolveCache;

typedef struct {
  FT_Int32 layout_load_flags;
  FT_Int32 bitmap_load_flags;
  FT_Render_Mode render_mode;
  bool uses_lcd_coverage;
} FontRasterPolicy;

typedef struct RenFont {
  FT_Face face;
  hb_font_t *hb_font;
  FT_Color *palette;
  FT_UShort palette_count;
  CharMap charmap;
  GlyphMap glyphs;
#if ANVIL_USE_SDL_RENDERER
  float scale;
#endif
  float size, space_advance, color_scale;
  unsigned short baseline, height, tab_size;
  unsigned short underline_thickness;
  ERenFontAntialiasing antialiasing;
  ERenFontHinting hinting;
  unsigned char style;
  bool ligatures;
  uint32_t generation;
  uint64_t instance_id;
  uint16_t shaped_run_head, shaped_run_tail;
  size_t shaped_run_count;
  size_t shaped_run_capacity;
  ShapedRunCacheEntry *shaped_run_cache;
  uint16_t shaped_run_buckets[SHAPED_RUN_CACHE_BUCKETS];
  TextFontResolveCache text_resolve_cache;
  FontRasterPolicy raster_policy;
  FT_F26Dot6 requested_size_26_6;
  unsigned short x_ppem, y_ppem;
  char path[];
} RenFont;

static uint64_t next_font_instance_id = 1;

#ifdef ANVIL_USE_SDL_RENDERER
void update_font_scale(RenWindow *window_renderer, RenFont **fonts) {
  if (window_renderer == NULL) return;
  const float surface_scale = rencache_get_surface(&window_renderer->cache).scale_x;
  for (int i = 0; i < FONT_FALLBACK_MAX && fonts[i]; ++i) {
    if (fonts[i]->scale != surface_scale) {
      ren_font_group_set_size(fonts, fonts[0]->size, surface_scale);
      return;
    }
  }
}
#endif

static const char* utf8_to_codepoint(const char *p, const char *endp, unsigned *dst) {
  const unsigned char *up = (unsigned char*)p;
  unsigned res, n;
  switch (*p & 0xf0) {
    case 0xf0 :  res = *up & 0x07;  n = 3;  break;
    case 0xe0 :  res = *up & 0x0f;  n = 2;  break;
    case 0xd0 :
    case 0xc0 :  res = *up & 0x1f;  n = 1;  break;
    default   :  res = *up;         n = 0;  break;
  }
  while (up < (const unsigned char *)endp && n--) {
    res = (res << 6) | (*(++up) & 0x3f);
  }
  *dst = res;
  return (const char*)up + 1;
}

static const char *utf8_to_codepoint_bounded(
  const char *p, const char *end, unsigned int *dst
) {
  const unsigned char *bytes = (const unsigned char *)p;
  size_t available = (size_t)(end - p);
  unsigned int codepoint;
  size_t length;

  if (bytes[0] < 0x80) {
    *dst = bytes[0];
    return p + 1;
  } else if (bytes[0] >= 0xc2 && bytes[0] <= 0xdf) {
    codepoint = bytes[0] & 0x1f;
    length = 2;
  } else if (bytes[0] >= 0xe0 && bytes[0] <= 0xef) {
    codepoint = bytes[0] & 0x0f;
    length = 3;
  } else if (bytes[0] >= 0xf0 && bytes[0] <= 0xf4) {
    codepoint = bytes[0] & 0x07;
    length = 4;
  } else {
    *dst = 0xfffd;
    return p + 1;
  }

  if (available < length) {
    *dst = 0xfffd;
    return p + 1;
  }
  for (size_t index = 1; index < length; index++) {
    if ((bytes[index] & 0xc0) != 0x80) {
      *dst = 0xfffd;
      return p + 1;
    }
    codepoint = (codepoint << 6) | (bytes[index] & 0x3f);
  }
  if ((length == 3 && (codepoint < 0x800
      || (codepoint >= 0xd800 && codepoint <= 0xdfff)))
    || (length == 4 && (codepoint < 0x10000 || codepoint > 0x10ffff))) {
    *dst = 0xfffd;
    return p + 1;
  }

  *dst = codepoint;
  return p + length;
}

static FontRasterPolicy font_build_raster_policy(
  ERenFontAntialiasing antialiasing, ERenFontHinting hinting, bool has_color
) {
  FontRasterPolicy policy = {
    .layout_load_flags = FT_LOAD_DEFAULT | FT_LOAD_NO_HINTING,
    .bitmap_load_flags = FT_LOAD_DEFAULT,
    .render_mode = FT_RENDER_MODE_NORMAL,
    .uses_lcd_coverage = false,
  };

  if (antialiasing == FONT_ANTIALIASING_NONE) {
    policy.bitmap_load_flags |= FT_LOAD_TARGET_MONO;
    policy.render_mode = FT_RENDER_MODE_MONO;
  } else if (antialiasing == FONT_ANTIALIASING_SUBPIXEL
      && hinting == FONT_HINTING_NONE) {
    policy.bitmap_load_flags |= FT_LOAD_TARGET_LCD;
  } else if (hinting == FONT_HINTING_SLIGHT) {
    policy.bitmap_load_flags |= FT_LOAD_TARGET_LIGHT;
  } else {
    policy.bitmap_load_flags |= FT_LOAD_TARGET_NORMAL;
  }
  if (hinting == FONT_HINTING_NONE)
    policy.bitmap_load_flags |= FT_LOAD_NO_HINTING | FT_LOAD_NO_AUTOHINT;

  if (antialiasing == FONT_ANTIALIASING_SUBPIXEL && !has_color) {
    policy.render_mode = FT_RENDER_MODE_LCD;
    policy.uses_lcd_coverage = true;
  }
  if (has_color) {
    policy.bitmap_load_flags |= FT_LOAD_COLOR;
    policy.render_mode = FT_RENDER_MODE_NORMAL;
  }
  return policy;
}

static int font_set_style(FT_Outline* outline, int x_translation, unsigned char style) {
  FT_Outline_Translate(outline, x_translation, 0 );
  if (style & FONT_STYLE_SMOOTH)
    FT_Outline_Embolden(outline, 1 << 5);
  if (style & FONT_STYLE_BOLD)
    FT_Outline_EmboldenXY(outline, 1 << 5, 0);
  if (style & FONT_STYLE_ITALIC) {
    FT_Matrix matrix = { 1 << 16, 1 << 14, 0, 1 << 16 };
    FT_Outline_Transform(outline, &matrix);
  }
  return 0;
}

static unsigned int font_get_glyph_id(RenFont *font, unsigned int codepoint) {
  if (codepoint > MAX_UNICODE) return 0;
  size_t row = codepoint / CHARMAP_COL;
  size_t col = codepoint - (row * CHARMAP_COL);
  if (!font->charmap.rows[row]) font->charmap.rows[row] = check_alloc(SDL_calloc(sizeof(unsigned int), CHARMAP_COL));
  if (font->charmap.rows[row][col] == 0) {
    unsigned int glyph_id = FT_Get_Char_Index(font->face, codepoint);
    // use -1 as a sentinel value for "glyph not available", a bit risky, but OpenType
    // uses uint16 to store glyph IDs. In theory this cannot ever be reached
    font->charmap.rows[row][col] = glyph_id ? glyph_id : (unsigned int) -1;
  }
  return font->charmap.rows[row][col] == (unsigned int) -1 ? 0 : font->charmap.rows[row][col];
}

#define FONT_IS_SUBPIXEL(F) ((F)->antialiasing == FONT_ANTIALIASING_SUBPIXEL)
#define FONT_BITMAP_COUNT(F) ((F)->antialiasing == FONT_ANTIALIASING_SUBPIXEL ? SUBPIXEL_BITMAPS_CACHED : 1)

static GlyphXPlacement font_quantize_glyph_x(const RenFont *font, double x) {
  return font_quantize_glyph_x_value(font->raster_policy.uses_lcd_coverage, x);
}

static inline ERenGlyphFormat bitmap_to_glyph_format(FT_Bitmap bitmap) {
  if (bitmap.pixel_mode == FT_PIXEL_MODE_BGRA)
    return EGlyphFormatColor;
  if (bitmap.pixel_mode == FT_PIXEL_MODE_LCD)
    return EGlyphFormatSubpixel;
  return EGlyphFormatGrayscale;
}

static inline int glyphformat_bytes_per_pixel(ERenGlyphFormat format) {
  switch (format) {
    case EGlyphFormatColor:     return 4;
    case EGlyphFormatSubpixel:  return 3;
    case EGlyphFormatGrayscale: return 1;
    default: return 0;
  }
}

static inline unsigned int scale_bitmap_dimension(unsigned int value, float scale) {
  if (scale == 1.0f)
    return value;
  int scaled = lroundf(value * scale);
  return scaled > 0 ? scaled : 1;
}

static inline int scale_bitmap_offset(int value, float scale) {
  if (scale == 1.0f)
    return value;
  return lroundf(value * scale);
}

typedef struct {
  SDL_Surface *surface;
  int x_min, y_max;
  FT_Matrix matrix;
  FT_Vector delta;
} ColrRenderContext;

typedef struct {
  double offset;
  RenColor color;
} ColrStop;

#define COLR_MAX_STOPS 32

static inline SDL_PixelFormat glyphformat_to_pixelformat(ERenGlyphFormat format, int *depth) {
  switch (format) {
    case EGlyphFormatColor:     *depth = 32; return SDL_PIXELFORMAT_BGRA32;
    case EGlyphFormatSubpixel:  *depth = 24; return SDL_PIXELFORMAT_RGB24;
    case EGlyphFormatGrayscale: *depth = 8;  return SDL_PIXELFORMAT_INDEX8;
    default: return SDL_PIXELFORMAT_UNKNOWN;
  }
}

static SDL_Surface *font_allocate_glyph_surface(RenFont *font, FT_GlyphSlot slot, int bitmap_idx, GlyphMetric *metric) {
  // get an atlas with the correct width
  ERenGlyphFormat glyph_format = metric->format;
  int atlas_idx = -1;
  for (int i = 0; i < font->glyphs.natlas[glyph_format]; i++) {
    if (font->glyphs.atlas[glyph_format][i].width >= metric->x1) {
      atlas_idx = i;
      break;
    }
  }
  if (atlas_idx < 0) {
    font->glyphs.atlas[glyph_format] = check_alloc(
      SDL_realloc(font->glyphs.atlas[glyph_format], sizeof(GlyphAtlas) * (font->glyphs.natlas[glyph_format] + 1))
    );
    font->glyphs.atlas[glyph_format][font->glyphs.natlas[glyph_format]] = (GlyphAtlas) {
      .width = metric->x1 + FONT_WIDTH_OVERFLOW_PX, .nsurface = 0,
      .surfaces = NULL,
    };
    font->glyphs.bytesize += sizeof(GlyphAtlas);
    anvil_memory_account(ANVIL_MEMORY_FONT_GLYPHS, sizeof(GlyphAtlas), font->glyphs.bytesize == sizeof(GlyphAtlas) ? 1 : 0);
    atlas_idx = font->glyphs.natlas[glyph_format]++;
  }
  metric->atlas_idx = atlas_idx;
  GlyphAtlas *atlas = &font->glyphs.atlas[glyph_format][atlas_idx];
  SDL_PropertiesID userdata;

  // find the surface with the minimum height that can fit the glyph (limited to last 100 surfaces)
  int surface_idx = -1, max_surface_idx = (int) atlas->nsurface - 100, min_waste = INT_MAX;
  for (int i = atlas->nsurface - 1; i >= 0 && i > max_surface_idx; i--) {
    userdata = SDL_GetSurfaceProperties(atlas->surfaces[i]);
    assert(SDL_HasProperty(userdata, "metric"));
    GlyphMetric *m = (GlyphMetric *) SDL_GetPointerProperty(userdata, "metric", NULL);
    int new_min_waste = (int) atlas->surfaces[i]->h - (int) m->y1;
    if (new_min_waste >= metric->y1 && new_min_waste < min_waste) {
      surface_idx = i;
      min_waste = new_min_waste;
    }
  }
  if (surface_idx < 0) {
    // allocate a new surface array, and a surface
    int h = FONT_HEIGHT_OVERFLOW_PX + (double) font->face->size->metrics.height / 64.0f;
    if (h <= FONT_HEIGHT_OVERFLOW_PX) h += slot->bitmap.rows;
    if (h <= FONT_HEIGHT_OVERFLOW_PX) h += font->size;
    int depth = 0;
    SDL_PixelFormat format = glyphformat_to_pixelformat(glyph_format, &depth);
    atlas->surfaces = check_alloc(SDL_realloc(atlas->surfaces, sizeof(SDL_Surface *) * (atlas->nsurface + 1)));
    atlas->surfaces[atlas->nsurface] = check_alloc(SDL_CreateSurface(atlas->width, GLYPHS_PER_ATLAS * h, format));
    userdata = SDL_GetSurfaceProperties(atlas->surfaces[atlas->nsurface]);
    SDL_SetPointerProperty(userdata, "metric", NULL);
    surface_idx = atlas->nsurface++;
    size_t bytes = sizeof(SDL_Surface *) + sizeof(SDL_Surface) + atlas->width * GLYPHS_PER_ATLAS * h * glyphformat_bytes_per_pixel(glyph_format);
    font->glyphs.bytesize += bytes;
    anvil_memory_account(ANVIL_MEMORY_FONT_GLYPHS, bytes, font->glyphs.bytesize == bytes ? 1 : 0);
  }
  metric->surface_idx = surface_idx;
  userdata = SDL_GetSurfaceProperties(atlas->surfaces[surface_idx]);
  if (SDL_HasProperty(userdata, "metric")) {
    GlyphMetric *last_metric = (GlyphMetric *) SDL_GetPointerProperty(userdata, "metric", NULL);
    metric->y0 = last_metric->y1; metric->y1 += last_metric->y1;
  }
  SDL_SetPointerProperty(userdata, "metric", (void *) metric);
  /* Atlas allocation only appends rows. Existing glyph pixels never change. */
  SDL_SetNumberProperty(userdata, "anvil_d3d11_glyph_rows", metric->y1);
  SDL_SetNumberProperty(userdata, "anvil_d3d11_generation",
                        SDL_GetNumberProperty(userdata, "anvil_d3d11_generation", 0) + 1);
  anvil_d3d11_note_surface_generation();
  return atlas->surfaces[surface_idx];
}

static inline double colr_fixed_to_pixels(RenFont *font, FT_Fixed value, bool y_axis) {
  FT_Size_Metrics *metrics = &font->face->size->metrics;
  double scale = (y_axis ? metrics->y_ppem : metrics->x_ppem) / (double) font->face->units_per_EM;
  return (value / 65536.0) * scale;
}

static inline FT_Pos colr_fixed_to_26_6(RenFont *font, FT_Fixed value, bool y_axis) {
  return lround(colr_fixed_to_pixels(font, value, y_axis) * 64.0);
}

static ColrRenderContext colr_context_transform(ColrRenderContext *ctx, FT_Matrix matrix, FT_Vector delta) {
  ColrRenderContext next = *ctx;
  next.matrix.xx = FT_MulFix(ctx->matrix.xx, matrix.xx) + FT_MulFix(ctx->matrix.xy, matrix.yx);
  next.matrix.xy = FT_MulFix(ctx->matrix.xx, matrix.xy) + FT_MulFix(ctx->matrix.xy, matrix.yy);
  next.matrix.yx = FT_MulFix(ctx->matrix.yx, matrix.xx) + FT_MulFix(ctx->matrix.yy, matrix.yx);
  next.matrix.yy = FT_MulFix(ctx->matrix.yx, matrix.xy) + FT_MulFix(ctx->matrix.yy, matrix.yy);
  next.delta.x = FT_MulFix(ctx->matrix.xx, delta.x) + FT_MulFix(ctx->matrix.xy, delta.y) + ctx->delta.x;
  next.delta.y = FT_MulFix(ctx->matrix.yx, delta.x) + FT_MulFix(ctx->matrix.yy, delta.y) + ctx->delta.y;
  return next;
}

static ColrRenderContext colr_context_affine_transform(RenFont *font, ColrRenderContext *ctx, FT_Affine23 affine) {
  FT_Matrix matrix = {
    .xx = affine.xx,
    .xy = affine.xy,
    .yx = affine.yx,
    .yy = affine.yy
  };
  FT_Vector delta = {
    .x = colr_fixed_to_26_6(font, affine.dx, false),
    .y = colr_fixed_to_26_6(font, affine.dy, true)
  };
  return colr_context_transform(ctx, matrix, delta);
}

static ColrRenderContext colr_context_translate(RenFont *font, ColrRenderContext *ctx, FT_Fixed dx, FT_Fixed dy) {
  FT_Matrix identity = { 0x10000L, 0, 0, 0x10000L };
  FT_Vector delta = {
    .x = colr_fixed_to_26_6(font, dx, false),
    .y = colr_fixed_to_26_6(font, dy, true)
  };
  return colr_context_transform(ctx, identity, delta);
}

static ColrRenderContext colr_context_scale(RenFont *font, ColrRenderContext *ctx, FT_Fixed scale_x, FT_Fixed scale_y, FT_Fixed center_x, FT_Fixed center_y) {
  FT_Matrix matrix = { scale_x, 0, 0, scale_y };
  FT_Vector center = {
    .x = colr_fixed_to_26_6(font, center_x, false),
    .y = colr_fixed_to_26_6(font, center_y, true)
  };
  FT_Vector delta = {
    .x = center.x - FT_MulFix(scale_x, center.x),
    .y = center.y - FT_MulFix(scale_y, center.y)
  };
  return colr_context_transform(ctx, matrix, delta);
}

static ColrRenderContext colr_context_rotate(RenFont *font, ColrRenderContext *ctx, FT_Fixed angle, FT_Fixed center_x, FT_Fixed center_y) {
  double radians = (angle / 65536.0) * M_PI;
  FT_Fixed cos_value = lround(cos(radians) * 65536.0);
  FT_Fixed sin_value = lround(sin(radians) * 65536.0);
  FT_Matrix matrix = { cos_value, -sin_value, sin_value, cos_value };
  FT_Vector center = {
    .x = colr_fixed_to_26_6(font, center_x, false),
    .y = colr_fixed_to_26_6(font, center_y, true)
  };
  FT_Vector delta = {
    .x = center.x - FT_MulFix(matrix.xx, center.x) - FT_MulFix(matrix.xy, center.y),
    .y = center.y - FT_MulFix(matrix.yx, center.x) - FT_MulFix(matrix.yy, center.y)
  };
  return colr_context_transform(ctx, matrix, delta);
}

static ColrRenderContext colr_context_skew(RenFont *font, ColrRenderContext *ctx, FT_Fixed x_angle, FT_Fixed y_angle, FT_Fixed center_x, FT_Fixed center_y) {
  double x_radians = (x_angle / 65536.0) * M_PI;
  double y_radians = (y_angle / 65536.0) * M_PI;
  FT_Matrix matrix = {
    .xx = 0x10000L,
    .xy = lround(tan(x_radians) * 65536.0),
    .yx = lround(tan(y_radians) * 65536.0),
    .yy = 0x10000L
  };
  FT_Vector center = {
    .x = colr_fixed_to_26_6(font, center_x, false),
    .y = colr_fixed_to_26_6(font, center_y, true)
  };
  FT_Vector delta = {
    .x = center.x - FT_MulFix(matrix.xx, center.x) - FT_MulFix(matrix.xy, center.y),
    .y = center.y - FT_MulFix(matrix.yx, center.x) - FT_MulFix(matrix.yy, center.y)
  };
  return colr_context_transform(ctx, matrix, delta);
}

static RenColor colr_palette_color(RenFont *font, FT_ColorIndex color_index) {
  RenColor color = { 0xff, 0xff, 0xff, 0xff };
  if (color_index.palette_index != 0xffff && color_index.palette_index < font->palette_count && font->palette) {
    FT_Color palette_color = font->palette[color_index.palette_index];
    color = (RenColor) { palette_color.blue, palette_color.green, palette_color.red, palette_color.alpha };
  }
  color.a = (color.a * color_index.alpha + (1 << 13)) >> 14;
  return color;
}

static void colr_blend_pixel(uint8_t *destination, RenColor color, unsigned int coverage) {
  unsigned int src_a = (color.a * coverage + 127) / 255;
  unsigned int inv_a = 255 - src_a;
  unsigned int src_b = (color.b * src_a + 127) / 255;
  unsigned int src_g = (color.g * src_a + 127) / 255;
  unsigned int src_r = (color.r * src_a + 127) / 255;

  destination[0] = src_b + (destination[0] * inv_a + 127) / 255;
  destination[1] = src_g + (destination[1] * inv_a + 127) / 255;
  destination[2] = src_r + (destination[2] * inv_a + 127) / 255;
  destination[3] = src_a + (destination[3] * inv_a + 127) / 255;
}

static void colr_src_over_premul_pixel(uint8_t *destination, const uint8_t *source) {
  unsigned int src_a = source[3];
  unsigned int inv_a = 255 - src_a;
  destination[0] = source[0] + (destination[0] * inv_a + 127) / 255;
  destination[1] = source[1] + (destination[1] * inv_a + 127) / 255;
  destination[2] = source[2] + (destination[2] * inv_a + 127) / 255;
  destination[3] = src_a + (destination[3] * inv_a + 127) / 255;
}

static inline double colr_unpremul_channel(uint8_t channel, uint8_t alpha) {
  return alpha ? fmin(1.0, (double)channel / alpha) : 0.0;
}

static inline double colr_soft_light_channel(double backdrop, double source) {
  if (source <= 0.5)
    return backdrop - (1.0 - 2.0 * source) * backdrop * (1.0 - backdrop);
  double d = backdrop <= 0.25 ? ((16.0 * backdrop - 12.0) * backdrop + 4.0) * backdrop : sqrt(backdrop);
  return backdrop + (2.0 * source - 1.0) * (d - backdrop);
}

static void colr_compose_pixel(uint8_t *destination, const uint8_t *backdrop, const uint8_t *source, FT_Composite_Mode mode) {
  uint8_t result[4] = { 0, 0, 0, 0 };
  unsigned int backdrop_a = backdrop[3];
  unsigned int source_a = source[3];

  switch (mode) {
    case FT_COLR_COMPOSITE_SRC_IN:
      result[0] = (source[0] * backdrop_a + 127) / 255;
      result[1] = (source[1] * backdrop_a + 127) / 255;
      result[2] = (source[2] * backdrop_a + 127) / 255;
      result[3] = (source_a * backdrop_a + 127) / 255;
      break;
    case FT_COLR_COMPOSITE_SOFT_LIGHT:
    {
      double ab = backdrop_a / 255.0;
      double as = source_a / 255.0;
      double alpha = as + ab - as * ab;
      for (int channel = 0; channel < 3; channel++) {
        double cb = colr_unpremul_channel(backdrop[channel], backdrop_a);
        double cs = colr_unpremul_channel(source[channel], source_a);
        double blended = colr_soft_light_channel(cb, cs);
        double premul = (1.0 - as) * backdrop[channel] / 255.0
          + (1.0 - ab) * source[channel] / 255.0
          + as * ab * blended;
        int value = lround(premul * 255.0);
        result[channel] = value < 0 ? 0 : (value > 255 ? 255 : value);
      }
      int value = lround(alpha * 255.0);
      result[3] = value < 0 ? 0 : (value > 255 ? 255 : value);
      break;
    }
    case FT_COLR_COMPOSITE_SRC:
      memcpy(result, source, sizeof(result));
      break;
    case FT_COLR_COMPOSITE_DEST:
      memcpy(result, backdrop, sizeof(result));
      break;
    case FT_COLR_COMPOSITE_SRC_OVER:
    default:
      memcpy(result, backdrop, sizeof(result));
      colr_src_over_premul_pixel(result, source);
      break;
  }

  colr_src_over_premul_pixel(destination, result);
}

static RenColor colr_lerp_color(RenColor a, RenColor b, double t) {
  if (t < 0.0) t = 0.0;
  if (t > 1.0) t = 1.0;
  return (RenColor) {
    a.b + (b.b - a.b) * t,
    a.g + (b.g - a.g) * t,
    a.r + (b.r - a.r) * t,
    a.a + (b.a - a.a) * t
  };
}

static int colr_load_stops(RenFont *font, FT_ColorLine *colorline, ColrStop stops[COLR_MAX_STOPS]) {
  int count = 0;
  FT_ColorStop stop;
  FT_ColorStopIterator iterator = colorline->color_stop_iterator;
  while (count < COLR_MAX_STOPS && FT_Get_Colorline_Stops(font->face, &stop, &iterator)) {
    stops[count++] = (ColrStop) {
      .offset = stop.stop_offset / 65536.0,
      .color = colr_palette_color(font, stop.color)
    };
  }
  return count;
}

static double colr_extend_gradient_t(double t, ColrStop *stops, int count, FT_PaintExtend extend) {
  switch (extend) {
    case FT_COLR_PAINT_EXTEND_REPEAT:
      return t - floor(t);
    case FT_COLR_PAINT_EXTEND_REFLECT:
      t = fabs(fmod(t, 2.0));
      return t > 1.0 ? 2.0 - t : t;
    case FT_COLR_PAINT_EXTEND_PAD:
    default:
      if (t < stops[0].offset) return stops[0].offset;
      if (t > stops[count - 1].offset) return stops[count - 1].offset;
      return t;
  }
}

static RenColor colr_stops_color_at(ColrStop *stops, int count, double t) {
  if (count == 0)
    return (RenColor) { 0, 0, 0, 0 };
  if (count == 1)
    return stops[0].color;

  for (int i = 1; i < count; i++) {
    if (t <= stops[i].offset) {
      double span = stops[i].offset - stops[i - 1].offset;
      return colr_lerp_color(stops[i - 1].color, stops[i].color, span <= 0.0 ? 0.0 : (t - stops[i - 1].offset) / span);
    }
  }
  return stops[count - 1].color;
}

static void colr_device_to_local_pixels(ColrRenderContext *ctx, int x, int y, double *local_x, double *local_y) {
  double device_x = ctx->x_min + x + 0.5;
  double device_y = ctx->y_max - y - 0.5;
  double dx = device_x - ctx->delta.x / 64.0;
  double dy = device_y - ctx->delta.y / 64.0;
  double xx = ctx->matrix.xx / 65536.0;
  double xy = ctx->matrix.xy / 65536.0;
  double yx = ctx->matrix.yx / 65536.0;
  double yy = ctx->matrix.yy / 65536.0;
  double det = xx * yy - xy * yx;
  if (fabs(det) < 0.000001) {
    *local_x = dx;
    *local_y = dy;
    return;
  }
  *local_x = (dx * yy - dy * xy) / det;
  *local_y = (dy * xx - dx * yx) / det;
}

static RenColor colr_solid_pixel(RenFont *font, FT_COLR_Paint *paint, int x, int y, ColrRenderContext *ctx) {
  (void) x; (void) y; (void) ctx;
  return colr_palette_color(font, paint->u.solid.color);
}

static RenColor colr_linear_gradient_pixel(RenFont *font, FT_COLR_Paint *paint, int x, int y, ColrRenderContext *ctx) {
  ColrStop stops[COLR_MAX_STOPS];
  int count = colr_load_stops(font, &paint->u.linear_gradient.colorline, stops);
  if (count < 2)
    return colr_stops_color_at(stops, count, 0.0);

  double local_x, local_y;
  colr_device_to_local_pixels(ctx, x, y, &local_x, &local_y);
  double x0 = colr_fixed_to_pixels(font, paint->u.linear_gradient.p0.x, false);
  double y0 = colr_fixed_to_pixels(font, paint->u.linear_gradient.p0.y, true);
  double x1 = colr_fixed_to_pixels(font, paint->u.linear_gradient.p1.x, false);
  double y1 = colr_fixed_to_pixels(font, paint->u.linear_gradient.p1.y, true);
  double dx = x1 - x0, dy = y1 - y0;
  double denom = dx * dx + dy * dy;
  double t = denom <= 0.0 ? 0.0 : ((local_x - x0) * dx + (local_y - y0) * dy) / denom;
  return colr_stops_color_at(stops, count, colr_extend_gradient_t(t, stops, count, paint->u.linear_gradient.colorline.extend));
}

static RenColor colr_radial_gradient_pixel(RenFont *font, FT_COLR_Paint *paint, int x, int y, ColrRenderContext *ctx) {
  ColrStop stops[COLR_MAX_STOPS];
  int count = colr_load_stops(font, &paint->u.radial_gradient.colorline, stops);
  if (count < 2)
    return colr_stops_color_at(stops, count, 0.0);

  double local_x, local_y;
  colr_device_to_local_pixels(ctx, x, y, &local_x, &local_y);
  double cx = colr_fixed_to_pixels(font, paint->u.radial_gradient.c1.x, false);
  double cy = colr_fixed_to_pixels(font, paint->u.radial_gradient.c1.y, true);
  double r0 = colr_fixed_to_pixels(font, paint->u.radial_gradient.r0, false);
  double r1 = colr_fixed_to_pixels(font, paint->u.radial_gradient.r1, false);
  double radius = r1 - r0;
  double dx = local_x - cx;
  double dy = local_y - cy;
  double t = radius <= 0.0 ? 0.0 : (sqrt(dx * dx + dy * dy) - r0) / radius;
  return colr_stops_color_at(stops, count, colr_extend_gradient_t(t, stops, count, paint->u.radial_gradient.colorline.extend));
}

static RenColor colr_sweep_gradient_pixel(RenFont *font, FT_COLR_Paint *paint, int x, int y, ColrRenderContext *ctx) {
  ColrStop stops[COLR_MAX_STOPS];
  int count = colr_load_stops(font, &paint->u.sweep_gradient.colorline, stops);
  if (count < 2)
    return colr_stops_color_at(stops, count, 0.0);

  double local_x, local_y;
  colr_device_to_local_pixels(ctx, x, y, &local_x, &local_y);
  double cx = colr_fixed_to_pixels(font, paint->u.sweep_gradient.center.x, false);
  double cy = colr_fixed_to_pixels(font, paint->u.sweep_gradient.center.y, true);
  double angle = atan2(-(local_x - cx), local_y - cy) / M_PI;
  if (angle < 0.0)
    angle += 2.0;
  double start = paint->u.sweep_gradient.start_angle / 65536.0;
  double end = paint->u.sweep_gradient.end_angle / 65536.0;
  double span = end - start;
  while (span <= 0.0) span += 2.0;
  double t = (angle - start) / span;
  return colr_stops_color_at(stops, count, colr_extend_gradient_t(t, stops, count, paint->u.sweep_gradient.colorline.extend));
}

static bool colr_paint_to_surface(RenFont *font, FT_OpaquePaint opaque, ColrRenderContext *ctx);

static SDL_Surface *colr_create_temp_surface(ColrRenderContext *ctx) {
  SDL_Surface *surface = SDL_CreateSurface(ctx->surface->w, ctx->surface->h, SDL_PIXELFORMAT_BGRA32);
  if (surface)
    SDL_FillSurfaceRect(surface, NULL, 0);
  return surface;
}

static bool colr_render_opaque_to_temp(RenFont *font, FT_OpaquePaint opaque, ColrRenderContext *ctx, SDL_Surface **surface) {
  *surface = colr_create_temp_surface(ctx);
  if (!*surface)
    return false;
  ColrRenderContext temp_ctx = *ctx;
  temp_ctx.surface = *surface;
  bool ok = colr_paint_to_surface(font, opaque, &temp_ctx);
  if (!ok) {
    SDL_DestroySurface(*surface);
    *surface = NULL;
  }
  return ok;
}

static RenColor colr_paint_pixel(RenFont *font, FT_COLR_Paint *paint, int x, int y, ColrRenderContext *ctx);

static RenColor colr_opaque_paint_pixel(RenFont *font, FT_OpaquePaint opaque, int x, int y, ColrRenderContext *ctx) {
  FT_COLR_Paint paint;
  if (!FT_Get_Paint(font->face, opaque, &paint))
    return (RenColor) { 0, 0, 0, 0 };
  return colr_paint_pixel(font, &paint, x, y, ctx);
}

static RenColor colr_paint_pixel(RenFont *font, FT_COLR_Paint *paint, int x, int y, ColrRenderContext *ctx) {
  switch (paint->format) {
    case FT_COLR_PAINTFORMAT_SOLID:
      return colr_solid_pixel(font, paint, x, y, ctx);
    case FT_COLR_PAINTFORMAT_LINEAR_GRADIENT:
      return colr_linear_gradient_pixel(font, paint, x, y, ctx);
    case FT_COLR_PAINTFORMAT_RADIAL_GRADIENT:
      return colr_radial_gradient_pixel(font, paint, x, y, ctx);
    case FT_COLR_PAINTFORMAT_SWEEP_GRADIENT:
      return colr_sweep_gradient_pixel(font, paint, x, y, ctx);
    case FT_COLR_PAINTFORMAT_TRANSFORM:
    {
      ColrRenderContext transformed = colr_context_affine_transform(font, ctx, paint->u.transform.affine);
      return colr_opaque_paint_pixel(font, paint->u.transform.paint, x, y, &transformed);
    }
    case FT_COLR_PAINTFORMAT_TRANSLATE:
    {
      ColrRenderContext transformed = colr_context_translate(font, ctx, paint->u.translate.dx, paint->u.translate.dy);
      return colr_opaque_paint_pixel(font, paint->u.translate.paint, x, y, &transformed);
    }
    case FT_COLR_PAINTFORMAT_SCALE:
    {
      ColrRenderContext transformed = colr_context_scale(font, ctx, paint->u.scale.scale_x, paint->u.scale.scale_y, paint->u.scale.center_x, paint->u.scale.center_y);
      return colr_opaque_paint_pixel(font, paint->u.scale.paint, x, y, &transformed);
    }
    case FT_COLR_PAINTFORMAT_ROTATE:
    {
      ColrRenderContext transformed = colr_context_rotate(font, ctx, paint->u.rotate.angle, paint->u.rotate.center_x, paint->u.rotate.center_y);
      return colr_opaque_paint_pixel(font, paint->u.rotate.paint, x, y, &transformed);
    }
    case FT_COLR_PAINTFORMAT_SKEW:
    {
      ColrRenderContext transformed = colr_context_skew(font, ctx, paint->u.skew.x_skew_angle, paint->u.skew.y_skew_angle, paint->u.skew.center_x, paint->u.skew.center_y);
      return colr_opaque_paint_pixel(font, paint->u.skew.paint, x, y, &transformed);
    }
    default:
      return (RenColor) { 0, 0, 0, 0 };
  }
}

static bool colr_paint_glyph_to_surface(RenFont *font, FT_PaintGlyph *glyph_paint, ColrRenderContext *ctx) {
  FT_COLR_Paint fill_paint;
  if (!FT_Get_Paint(font->face, glyph_paint->paint, &fill_paint))
    return false;

  /* COLR outline layers use the bitmap hint policy. They render grayscale
     masks because color composition consumes one coverage value per pixel. */
  int load_options = (font->raster_policy.bitmap_load_flags & ~FT_LOAD_COLOR) | FT_LOAD_NO_BITMAP;
  FT_Set_Transform(font->face, &ctx->matrix, &ctx->delta);
  if (FT_Load_Glyph(font->face, glyph_paint->glyphID, load_options) != 0 || FT_Render_Glyph(font->face->glyph, FT_RENDER_MODE_NORMAL) != 0)
    goto failure;
  FT_Set_Transform(font->face, NULL, NULL);

  FT_GlyphSlot slot = font->face->glyph;
  if (!slot->bitmap.width || !slot->bitmap.rows || !slot->bitmap.buffer || slot->bitmap.pixel_mode != FT_PIXEL_MODE_GRAY)
    return false;

  for (unsigned int row = 0; row < slot->bitmap.rows; row++) {
    int target_y = ctx->y_max - slot->bitmap_top + row;
    if (target_y < 0 || target_y >= ctx->surface->h)
      continue;
    for (unsigned int col = 0; col < slot->bitmap.width; col++) {
      int target_x = slot->bitmap_left - ctx->x_min + col;
      if (target_x < 0 || target_x >= ctx->surface->w)
        continue;
      unsigned int coverage = slot->bitmap.buffer[row * slot->bitmap.pitch + col];
      if (!coverage)
        continue;

      RenColor color = colr_paint_pixel(font, &fill_paint, target_x, target_y, ctx);
      if (color.a)
        colr_blend_pixel(&((uint8_t *)ctx->surface->pixels)[target_y * ctx->surface->pitch + target_x * glyphformat_bytes_per_pixel(EGlyphFormatColor)], color, coverage);
    }
  }
  return true;

failure:
  FT_Set_Transform(font->face, NULL, NULL);
  return false;
}

static bool colr_paint_to_surface(RenFont *font, FT_OpaquePaint opaque, ColrRenderContext *ctx) {
  FT_COLR_Paint paint;
  if (!FT_Get_Paint(font->face, opaque, &paint))
    return false;

  switch (paint.format) {
    case FT_COLR_PAINTFORMAT_COLR_LAYERS: {
      bool ok = true;
      FT_OpaquePaint layer = { 0 };
      FT_LayerIterator iterator = paint.u.colr_layers.layer_iterator;
      while (FT_Get_Paint_Layers(font->face, &iterator, &layer)) {
        ok = colr_paint_to_surface(font, layer, ctx) && ok;
      }
      return ok;
    }
    case FT_COLR_PAINTFORMAT_GLYPH:
      return colr_paint_glyph_to_surface(font, &paint.u.glyph, ctx);
    case FT_COLR_PAINTFORMAT_COMPOSITE:
    {
      SDL_Surface *backdrop = NULL;
      SDL_Surface *source = NULL;
      bool ok = colr_render_opaque_to_temp(font, paint.u.composite.backdrop_paint, ctx, &backdrop)
        && colr_render_opaque_to_temp(font, paint.u.composite.source_paint, ctx, &source);
      if (ok) {
        for (int y = 0; y < ctx->surface->h; y++) {
          for (int x = 0; x < ctx->surface->w; x++) {
            uint8_t *destination_pixel = &((uint8_t *)ctx->surface->pixels)[y * ctx->surface->pitch + x * glyphformat_bytes_per_pixel(EGlyphFormatColor)];
            uint8_t *backdrop_pixel = &((uint8_t *)backdrop->pixels)[y * backdrop->pitch + x * glyphformat_bytes_per_pixel(EGlyphFormatColor)];
            uint8_t *source_pixel = &((uint8_t *)source->pixels)[y * source->pitch + x * glyphformat_bytes_per_pixel(EGlyphFormatColor)];
            colr_compose_pixel(destination_pixel, backdrop_pixel, source_pixel, paint.u.composite.composite_mode);
          }
        }
      }
      SDL_DestroySurface(backdrop);
      SDL_DestroySurface(source);
      return ok;
    }
    case FT_COLR_PAINTFORMAT_COLR_GLYPH: {
      FT_OpaquePaint glyph = { 0 };
      if (!FT_Get_Color_Glyph_Paint(font->face, paint.u.colr_glyph.glyphID, FT_COLOR_NO_ROOT_TRANSFORM, &glyph))
        return false;
      return colr_paint_to_surface(font, glyph, ctx);
    }
    case FT_COLR_PAINTFORMAT_TRANSFORM:
    {
      ColrRenderContext transformed = colr_context_affine_transform(font, ctx, paint.u.transform.affine);
      return colr_paint_to_surface(font, paint.u.transform.paint, &transformed);
    }
    case FT_COLR_PAINTFORMAT_TRANSLATE:
    {
      ColrRenderContext transformed = colr_context_translate(font, ctx, paint.u.translate.dx, paint.u.translate.dy);
      return colr_paint_to_surface(font, paint.u.translate.paint, &transformed);
    }
    case FT_COLR_PAINTFORMAT_SCALE:
    {
      ColrRenderContext transformed = colr_context_scale(font, ctx, paint.u.scale.scale_x, paint.u.scale.scale_y, paint.u.scale.center_x, paint.u.scale.center_y);
      return colr_paint_to_surface(font, paint.u.scale.paint, &transformed);
    }
    case FT_COLR_PAINTFORMAT_ROTATE:
    {
      ColrRenderContext transformed = colr_context_rotate(font, ctx, paint.u.rotate.angle, paint.u.rotate.center_x, paint.u.rotate.center_y);
      return colr_paint_to_surface(font, paint.u.rotate.paint, &transformed);
    }
    case FT_COLR_PAINTFORMAT_SKEW:
    {
      ColrRenderContext transformed = colr_context_skew(font, ctx, paint.u.skew.x_skew_angle, paint.u.skew.y_skew_angle, paint.u.skew.center_x, paint.u.skew.center_y);
      return colr_paint_to_surface(font, paint.u.skew.paint, &transformed);
    }
    default:
      return false;
  }
}

static SDL_Surface *font_load_colr_bitmap(RenFont *font, unsigned int glyph_id, unsigned int bitmap_idx, GlyphMetric *metric, FT_OpaquePaint root_paint) {
  FT_ClipBox clip_box;
  if (!FT_Get_Color_Glyph_ClipBox(font->face, glyph_id, &clip_box))
    return NULL;

  FT_Pos x_min_26_6 = clip_box.bottom_left.x;
  FT_Pos x_max_26_6 = clip_box.top_right.x;
  FT_Pos y_min_26_6 = clip_box.bottom_left.y;
  FT_Pos y_max_26_6 = clip_box.top_right.y;
  int x_min = floor(x_min_26_6 / 64.0);
  int x_max = ceil(x_max_26_6 / 64.0);
  int y_min = floor(y_min_26_6 / 64.0);
  int y_max = ceil(y_max_26_6 / 64.0);
  if (x_max <= x_min || y_max <= y_min)
    return NULL;

  unsigned int width = x_max - x_min;
  unsigned int height = y_max - y_min;
  SDL_Surface *temp_surface = SDL_CreateSurface(width, height, SDL_PIXELFORMAT_BGRA32);
  if (!temp_surface)
    return NULL;
  SDL_FillSurfaceRect(temp_surface, NULL, 0);

  ColrRenderContext ctx = {
    .surface = temp_surface,
    .x_min = x_min,
    .y_max = y_max,
    .matrix = { 0x10000L, 0, 0, 0x10000L },
    .delta = { 0, 0 }
  };
  if (!colr_paint_to_surface(font, root_paint, &ctx)) {
    SDL_DestroySurface(temp_surface);
    return NULL;
  }

  metric->x1 = width;
  metric->y1 = height;
  metric->bitmap_left = x_min;
  metric->bitmap_top = y_max;
  metric->flags |= EGlyphBitmap;
  metric->format = EGlyphFormatColor;

  FT_GlyphSlot slot = font->face->glyph;
  SDL_Surface *surface = font_allocate_glyph_surface(font, slot, bitmap_idx, metric);
  int pixel_size = glyphformat_bytes_per_pixel(EGlyphFormatColor);
  for (unsigned int row = 0; row < height; row++) {
    memcpy(
      &((uint8_t *)surface->pixels)[surface->pitch * (metric->y0 + row)],
      &((uint8_t *)temp_surface->pixels)[temp_surface->pitch * row],
      width * pixel_size
    );
  }
  SDL_DestroySurface(temp_surface);
  return surface;
}

static GlyphMetric *font_load_glyph_metric(RenFont *font, unsigned int glyph_id, unsigned int bitmap_idx) {
  FT_Int32 load_option = font->raster_policy.layout_load_flags;
  int row = glyph_id / GLYPHMAP_COL, col = glyph_id - (row * GLYPHMAP_COL);
  // FreeType and HarfBuzz can return glyph IDs above 65535; the cache does not hold them
  if (row >= GLYPHMAP_ROW) return NULL;
  int bitmaps = FONT_BITMAP_COUNT(font);

  // we set all 3 subpixel bitmaps at once, so if either of them are missing we should load it with freetype
  if (!font->glyphs.metrics[0][row] || !(font->glyphs.metrics[0][row][col].flags & EGlyphXAdvance)) {
    // load the font without hinting to fix an issue with monospaced fonts,
    // because freetype doesn't report the correct LSB and RSB delta. Transformation & subpixel positioning don't affect
    // the xadvance, so we can save some time by not doing this step multiple times
    if (FT_Load_Glyph(font->face, glyph_id, load_option | FT_LOAD_BITMAP_METRICS_ONLY) != 0)
      return NULL;
    for (int i = 0; i < bitmaps; i++) {
      // save the metrics for all subpixel indexes
      if (!font->glyphs.metrics[i][row]) {
        font->glyphs.metrics[i][row] = check_alloc(SDL_calloc(sizeof(GlyphMetric), GLYPHMAP_COL));
        font->glyphs.bytesize += sizeof(GlyphMetric) * GLYPHMAP_COL;
        anvil_memory_account(ANVIL_MEMORY_FONT_GLYPHS, sizeof(GlyphMetric) * GLYPHMAP_COL,
          font->glyphs.bytesize == sizeof(GlyphMetric) * GLYPHMAP_COL ? 1 : 0);
      }
      GlyphMetric *metric = &font->glyphs.metrics[i][row][col];
      metric->flags |= EGlyphXAdvance;
      metric->xadvance = font->face->glyph->advance.x / 64.0f;
      if (FT_HAS_COLOR(font->face))
        metric->xadvance *= font->color_scale;
    }
  }
  return &font->glyphs.metrics[bitmap_idx][row][col];
}

static SDL_Surface *font_load_glyph_bitmap_impl(RenFont *font, unsigned int glyph_id, unsigned int bitmap_idx, GlyphMetric *metric) {
  if (metric->flags & EGlyphBitmap) return font->glyphs.atlas[metric->format][metric->atlas_idx].surfaces[metric->surface_idx];
  if (metric->flags & EGlyphEmpty) return NULL;

  // render the glyph for a bitmap_idx
  FT_Int32 load_option = font->raster_policy.bitmap_load_flags;
  FT_Render_Mode render_option = font->raster_policy.render_mode;
  FT_GlyphSlot slot = font->face->glyph;
  FT_OpaquePaint colr_paint = { 0 };
  if (FT_HAS_COLOR(font->face) && FT_Get_Color_Glyph_Paint(font->face, glyph_id, FT_COLOR_NO_ROOT_TRANSFORM, &colr_paint)) {
    SDL_Surface *colr_surface = font_load_colr_bitmap(font, glyph_id, bitmap_idx, metric, colr_paint);
    if (colr_surface)
      return colr_surface;
  }

  if (FT_Load_Glyph(font->face, glyph_id, load_option) != 0
      || (slot->format == FT_GLYPH_FORMAT_OUTLINE && font_set_style(&slot->outline, bitmap_idx * (64 / SUBPIXEL_BITMAPS_CACHED), font->style) != 0)
      || FT_Render_Glyph(slot, render_option) != 0)
    return NULL;

  // if this bitmap is empty, or has a format we don't support, just store the xadvance
  if (!slot->bitmap.width || !slot->bitmap.rows || !slot->bitmap.buffer ||
      (slot->bitmap.pixel_mode != FT_PIXEL_MODE_MONO
        && slot->bitmap.pixel_mode != FT_PIXEL_MODE_GRAY
        && slot->bitmap.pixel_mode != FT_PIXEL_MODE_LCD
        && slot->bitmap.pixel_mode != FT_PIXEL_MODE_BGRA)) {
    // remember the empty result so each redraw does not render the glyph again
    metric->flags |= EGlyphEmpty;
    return NULL;
  }

  float bitmap_scale = slot->bitmap.pixel_mode == FT_PIXEL_MODE_BGRA ? font->color_scale : 1.0f;
  unsigned int glyph_width = slot->bitmap.width;
  if (slot->bitmap.pixel_mode == FT_PIXEL_MODE_LCD)
    glyph_width /= FONT_BITMAP_COUNT(font);
  // FT_PIXEL_MODE_MONO uses 1 bit per pixel packed bitmap
  if (slot->bitmap.pixel_mode == FT_PIXEL_MODE_MONO) glyph_width *= 8;

  metric->x1 = scale_bitmap_dimension(glyph_width, bitmap_scale);
  metric->y1 = scale_bitmap_dimension(slot->bitmap.rows, bitmap_scale);
  metric->bitmap_left = scale_bitmap_offset(slot->bitmap_left, bitmap_scale);
  metric->bitmap_top = scale_bitmap_offset(slot->bitmap_top, bitmap_scale);
  metric->flags |= EGlyphBitmap;
  metric->format = bitmap_to_glyph_format(slot->bitmap);

  if (slot->bitmap.pixel_mode == FT_PIXEL_MODE_BGRA && bitmap_scale != 1.0f) {
    unsigned int target_rows = metric->y1;
    SDL_Surface *source_surface = SDL_CreateSurfaceFrom(
      glyph_width, slot->bitmap.rows, SDL_PIXELFORMAT_BGRA32, slot->bitmap.buffer, slot->bitmap.pitch
    );
    if (!source_surface) {
      metric->flags &= ~EGlyphBitmap;
      return NULL;
    }
    SDL_Surface *scaled_surface = SDL_CreateSurface(metric->x1, metric->y1, SDL_PIXELFORMAT_BGRA32);
    if (!scaled_surface) {
      SDL_DestroySurface(source_surface);
      metric->flags &= ~EGlyphBitmap;
      return NULL;
    }
    SDL_SetSurfaceBlendMode(source_surface, SDL_BLENDMODE_NONE);
    bool scaled = SDL_BlitSurfaceScaled(source_surface, NULL, scaled_surface, NULL, SDL_SCALEMODE_LINEAR);
    SDL_DestroySurface(source_surface);
    if (!scaled) {
      SDL_DestroySurface(scaled_surface);
      metric->flags &= ~EGlyphBitmap;
      return NULL;
    }

    SDL_Surface *surface = font_allocate_glyph_surface(font, slot, bitmap_idx, metric);
    int pixel_size = glyphformat_bytes_per_pixel(EGlyphFormatColor);
    for (unsigned int row = 0; row < target_rows; row++) {
      memcpy(
        &((uint8_t *)surface->pixels)[surface->pitch * (metric->y0 + row)],
        &((uint8_t *)scaled_surface->pixels)[scaled_surface->pitch * row],
        metric->x1 * pixel_size
      );
    }
    SDL_DestroySurface(scaled_surface);
    return surface;
  }

  // find the best surface to copy the glyph over, and copy it
  SDL_Surface *surface = font_allocate_glyph_surface(font, slot, bitmap_idx, metric);
  uint8_t* pixels = surface->pixels;
  unsigned int target_rows = metric->y1 - metric->y0;
  for (unsigned int line = 0; line < target_rows; ++line) {
    int target_offset = surface->pitch * (line + metric->y0); // x0 is always assumed to be 0
    if (slot->bitmap.pixel_mode == FT_PIXEL_MODE_MONO) {
      for (unsigned int column = 0; column < slot->bitmap.width; ++column) {
        int source_offset = line * slot->bitmap.pitch;
        int current_source_offset = source_offset + (column / 8);
        int source_pixel = slot->bitmap.buffer[current_source_offset];
        pixels[++target_offset] = ((source_pixel >> (7 - (column % 8))) & 0x1) * 0xFF;
      }
    } else {
      int source_offset = line * slot->bitmap.pitch;
      size_t source_bytes = slot->bitmap.width;
      if (slot->bitmap.pixel_mode == FT_PIXEL_MODE_BGRA)
        source_bytes *= glyphformat_bytes_per_pixel(EGlyphFormatColor);
      memcpy(&pixels[target_offset], &slot->bitmap.buffer[source_offset], source_bytes);
    }
  }
  return surface;
}

static SDL_Surface *font_load_glyph_bitmap(RenFont *font, unsigned int glyph_id,
                                            unsigned int bitmap_idx, GlyphMetric *metric) {
  if (metric->flags & (EGlyphBitmap | EGlyphEmpty)) {
    return font_load_glyph_bitmap_impl(font, glyph_id, bitmap_idx, metric);
  }
  uint64_t started = SDL_GetPerformanceCounter();
  SDL_Surface *surface = font_load_glyph_bitmap_impl(font, glyph_id, bitmap_idx, metric);
  g_text_frame_stats.render_glyph_bitmap_cache_misses++;
  g_text_frame_stats.render_glyph_bitmap_cache_miss_ms += renderer_perf_ms(
    started, SDL_GetPerformanceCounter()
  );
  return surface;
}

// https://en.wikipedia.org/wiki/Whitespace_character
static inline int is_whitespace(unsigned int codepoint) {
  switch (codepoint) {
    case 0x20: case 0x85: case 0xA0: case 0x1680: case 0x2028: case 0x2029: case 0x202F: case 0x205F: case 0x3000: return 1;
  }
  return (codepoint >= 0x9 && codepoint <= 0xD) || (codepoint >= 0x2000 && codepoint <= 0x200A);
}

static RenFont *font_group_get_glyph(RenFont **fonts, unsigned int codepoint, int subpixel_idx, SDL_Surface **surface, GlyphMetric **metric) {
  if (subpixel_idx < 0) subpixel_idx += SUBPIXEL_BITMAPS_CACHED;
  RenFont *font = NULL;
  unsigned int glyph_id = 0;
  bool white_space = is_whitespace(codepoint);
  for (int i = 0; i < FONT_FALLBACK_MAX && fonts[i]; i++) {
    font = fonts[i]; glyph_id = font_get_glyph_id(fonts[i], codepoint);
    // use the first font that has representation for the glyph ID, but for whitespaces always use the first font
    if (glyph_id || white_space) break;
  }
  // load the glyph if it is not loaded
  subpixel_idx = FONT_IS_SUBPIXEL(font) ? subpixel_idx : 0;
  GlyphMetric *m = font_load_glyph_metric(font, glyph_id, subpixel_idx);
  // try the box drawing character (0x25A1) if the requested codepoint is not a whitespace, and we cannot load the .notdef glyph
  if ((!m || !m->flags) && codepoint != 0x25A1 && !white_space)
    return font_group_get_glyph(fonts, 0x25A1, subpixel_idx, surface, metric);
  if (metric && m) *metric = m;
  // skip all white space since empty on most fonts causing redundant load tries
  // also we are already skipping them too on ren_draw_text
  if (surface && m && !white_space)
    *surface = font_load_glyph_bitmap(font, glyph_id, subpixel_idx, m);
  return font;
}

static RenFont *font_group_find_font(RenFont **fonts, unsigned int codepoint, unsigned int *glyph_id) {
  bool white_space = is_whitespace(codepoint);
  for (int i = 0; i < FONT_FALLBACK_MAX && fonts[i]; i++) {
    unsigned int gid = font_get_glyph_id(fonts[i], codepoint);
    if (gid || white_space) {
      if (glyph_id) *glyph_id = gid;
      return fonts[i];
    }
  }
  if (glyph_id) *glyph_id = 0;
  return fonts[0];
}

static RenFont *font_get_glyph_by_id(RenFont *font, unsigned int glyph_id, int subpixel_idx, SDL_Surface **surface, GlyphMetric **metric) {
  if (subpixel_idx < 0) subpixel_idx += SUBPIXEL_BITMAPS_CACHED;
  subpixel_idx = FONT_IS_SUBPIXEL(font) ? subpixel_idx : 0;
  GlyphMetric *m = font_load_glyph_metric(font, glyph_id, subpixel_idx);
  if (metric && m) *metric = m;
  if (surface && m)
    *surface = font_load_glyph_bitmap(font, glyph_id, subpixel_idx, m);
  return font;
}

static void font_clear_shaped_run_cache(RenFont *font) {
  for (size_t i = 0; i < font->shaped_run_count; i++) {
    SDL_free(font->shaped_run_cache[i].text);
    SDL_free(font->shaped_run_cache[i].glyph_infos);
    SDL_free(font->shaped_run_cache[i].glyph_positions);
  }
  font->shaped_run_count = 0;
  font->shaped_run_capacity = 0;
  font->shaped_run_head = font->shaped_run_tail = 0;
  SDL_free(font->shaped_run_cache);
  font->shaped_run_cache = NULL;
  memset(font->shaped_run_buckets, 0, sizeof(font->shaped_run_buckets));
}

static void font_free_text_resolve_cache(RenFont *font) {
  for (int row = 0; row < CHARMAP_ROW; row++) {
    SDL_free(font->text_resolve_cache.rows[row]);
    font->text_resolve_cache.rows[row] = NULL;
  }
}

static void font_unlink_shaped_run_cache(RenFont *font, uint16_t index) {
  ShapedRunCacheEntry *entry = &font->shaped_run_cache[index - 1];
  if (entry->lru_prev)
    font->shaped_run_cache[entry->lru_prev - 1].lru_next = entry->lru_next;
  else
    font->shaped_run_head = entry->lru_next;
  if (entry->lru_next)
    font->shaped_run_cache[entry->lru_next - 1].lru_prev = entry->lru_prev;
  else
    font->shaped_run_tail = entry->lru_prev;
}

static void font_link_shaped_run_cache(RenFont *font, uint16_t index) {
  ShapedRunCacheEntry *entry = &font->shaped_run_cache[index - 1];
  entry->lru_prev = 0;
  entry->lru_next = font->shaped_run_head;
  if (font->shaped_run_head)
    font->shaped_run_cache[font->shaped_run_head - 1].lru_prev = index;
  else
    font->shaped_run_tail = index;
  font->shaped_run_head = index;
}

static ShapedRunCacheEntry *font_lookup_shaped_run_cache(RenFont *font, const char *text, size_t len, uint32_t hash_value) {
  uint16_t index = font->shaped_run_buckets[hash_value % SHAPED_RUN_CACHE_BUCKETS];
  while (index) {
    ShapedRunCacheEntry *entry = &font->shaped_run_cache[index - 1];
    if (entry->generation == font->generation
        && entry->hash == hash_value
        && entry->len == len
        && memcmp(entry->text, text, len) == 0) {
      if (font->shaped_run_head != index) {
        font_unlink_shaped_run_cache(font, index);
        font_link_shaped_run_cache(font, index);
      }
      return entry;
    }
    index = entry->hash_next;
  }
  return NULL;
}

static void font_store_shaped_run_cache(
  RenFont *font, const char *text, size_t len, uint32_t hash_value,
  double width, int x_offset, bool has_x_offset,
  const hb_glyph_info_t *glyph_infos,
  const hb_glyph_position_t *glyph_positions,
  unsigned int glyph_count
) {
  size_t idx = font->shaped_run_count;
  if (idx < SHAPED_RUN_CACHE_MAX) {
    if (idx == font->shaped_run_capacity) {
      font->shaped_run_capacity = font->shaped_run_capacity
        ? font->shaped_run_capacity * 2 : 64;
      font->shaped_run_cache = check_alloc(SDL_realloc(
        font->shaped_run_cache,
        sizeof(*font->shaped_run_cache) * font->shaped_run_capacity
      ));
    }
    font->shaped_run_count++;
  } else {
    idx = font->shaped_run_tail - 1;
    font_unlink_shaped_run_cache(font, (uint16_t)(idx + 1));
    uint16_t *link = &font->shaped_run_buckets[
      font->shaped_run_cache[idx].hash % SHAPED_RUN_CACHE_BUCKETS
    ];
    while (*link != idx + 1) link = &font->shaped_run_cache[*link - 1].hash_next;
    *link = font->shaped_run_cache[idx].hash_next;
    SDL_free(font->shaped_run_cache[idx].text);
    SDL_free(font->shaped_run_cache[idx].glyph_infos);
    SDL_free(font->shaped_run_cache[idx].glyph_positions);
  }

  ShapedRunCacheEntry *entry = &font->shaped_run_cache[idx];
  entry->text = check_alloc(SDL_malloc(len));
  memcpy(entry->text, text, len);
  entry->glyph_infos = NULL;
  entry->glyph_positions = NULL;
  entry->glyph_count = 0;
  if (glyph_count > 0) {
    entry->glyph_infos = check_alloc(SDL_malloc(
      sizeof(*entry->glyph_infos) * (size_t)glyph_count
    ));
    entry->glyph_positions = check_alloc(SDL_malloc(
      sizeof(*entry->glyph_positions) * (size_t)glyph_count
    ));
    memcpy(
      entry->glyph_infos, glyph_infos,
      sizeof(*entry->glyph_infos) * (size_t)glyph_count
    );
    memcpy(
      entry->glyph_positions, glyph_positions,
      sizeof(*entry->glyph_positions) * (size_t)glyph_count
    );
    entry->glyph_count = glyph_count;
  }
  entry->len = len;
  entry->hash = hash_value;
  entry->generation = font->generation;
  entry->width = width;
  entry->x_offset = x_offset;
  entry->has_x_offset = has_x_offset;
  font_link_shaped_run_cache(font, (uint16_t)(idx + 1));
  size_t bucket = hash_value % SHAPED_RUN_CACHE_BUCKETS;
  entry->hash_next = font->shaped_run_buckets[bucket];
  font->shaped_run_buckets[bucket] = (uint16_t)(idx + 1);
}

static void font_clear_glyph_cache(RenFont* font) {
  font_clear_shaped_run_cache(font);
  font->generation++;
  for (int glyph_format_idx = 0; glyph_format_idx < EGlyphFormatSize; glyph_format_idx++) {
    for (int atlas_idx = 0; atlas_idx < font->glyphs.natlas[glyph_format_idx]; atlas_idx++) {
      GlyphAtlas *atlas = &font->glyphs.atlas[glyph_format_idx][atlas_idx];
      for (int surface_idx = 0; surface_idx < atlas->nsurface; surface_idx++) {
        anvil_d3d11_forget_surface(atlas->surfaces[surface_idx]);
        SDL_DestroySurface(atlas->surfaces[surface_idx]);
      }
      SDL_free(atlas->surfaces);
    }
    SDL_free(font->glyphs.atlas[glyph_format_idx]);
    font->glyphs.atlas[glyph_format_idx] = NULL;
    font->glyphs.natlas[glyph_format_idx] = 0;
  }
  // clear glyph metric
  for (int subpixel_idx = 0; subpixel_idx < FONT_BITMAP_COUNT(font); subpixel_idx++) {
    for (int glyphmap_row = 0; glyphmap_row < GLYPHMAP_ROW; glyphmap_row++) {
      SDL_free(font->glyphs.metrics[subpixel_idx][glyphmap_row]);
      font->glyphs.metrics[subpixel_idx][glyphmap_row] = NULL;
    }
  }
  anvil_memory_account(ANVIL_MEMORY_FONT_GLYPHS, -(int64_t)font->glyphs.bytesize, font->glyphs.bytesize ? -1 : 0);
  font->glyphs.bytesize = 0;
}

// A memory stream over the mapped font file. FreeType and HarfBuzz then read tables in place.
// A file stream made each font instance copy its tables, such as Segoe UI Emoji's 7 MB COLR table.
typedef struct {
  FT_StreamRec stream;
  AnvilMappedFile file;
} FontFileStream;

static void font_file_close(FT_Stream stream) {
  FontFileStream *font_stream = (FontFileStream *) stream;
  anvil_mapped_file_close(&font_stream->file);
  SDL_free(font_stream);
}

static int font_set_face_metrics(RenFont *font, FT_Face face) {
  FT_Error err;
  float pixel_size = font->size;
  #ifdef ANVIL_USE_SDL_RENDERER
  pixel_size *= font->scale;
  #endif
  font->face = face;
  font->raster_policy = font_build_raster_policy(
    font->antialiasing, font->hinting, FT_HAS_COLOR(face)
  );
  font->color_scale = 1.0f;
  font->requested_size_26_6 = 0;
  if (FT_HAS_COLOR(face) && FT_HAS_FIXED_SIZES(face) && face->num_fixed_sizes > 0) {
    FT_Pos target = (FT_Pos)(pixel_size * 64.0f);
    int best_match = 0;
    FT_Pos best_delta = labs(face->available_sizes[0].y_ppem - target);
    for (int i = 1; i < face->num_fixed_sizes; i++) {
      FT_Pos delta = labs(face->available_sizes[i].y_ppem - target);
      if (delta < best_delta) {
        best_match = i;
        best_delta = delta;
      }
    }
    err = FT_Select_Size(face, best_match);
    float selected_size = face->available_sizes[best_match].y_ppem / 64.0f;
    if (selected_size > 0.0f)
      font->color_scale = pixel_size / selected_size;
  } else {
    long rounded_26_6 = lroundf(pixel_size * 64.0f);
    FT_F26Dot6 requested_26_6 = (FT_F26Dot6)(rounded_26_6 < 64 ? 64 : rounded_26_6);
    font->requested_size_26_6 = requested_26_6;
    err = FT_Set_Char_Size(face, 0, requested_26_6, 72, 72);
    if (err != 0 && FT_HAS_FIXED_SIZES(face) && face->num_fixed_sizes > 0) {
      FT_Pos target = (FT_Pos)(pixel_size * 64.0f);
      int best_match = 0;
      FT_Pos best_delta = labs(face->available_sizes[0].y_ppem - target);
      for (int i = 1; i < face->num_fixed_sizes; i++) {
        FT_Pos delta = labs(face->available_sizes[i].y_ppem - target);
        if (delta < best_delta) {
          best_match = i;
          best_delta = delta;
        }
      }
      err = FT_Select_Size(face, best_match);
    }
  }
  if (err != 0)
    return err;

  font->x_ppem = face->size ? face->size->metrics.x_ppem : 0;
  font->y_ppem = face->size ? face->size->metrics.y_ppem : 0;

  font->palette = NULL;
  font->palette_count = 0;
  if (FT_HAS_COLOR(face)) {
    FT_Palette_Data palette_data;
    if (FT_Palette_Data_Get(face, &palette_data) == 0 && palette_data.num_palettes > 0) {
      FT_Color *palette = NULL;
      if (FT_Palette_Select(face, 0, &palette) == 0) {
        font->palette = palette;
        font->palette_count = palette_data.num_palette_entries;
      }
    }
  }
  if(FT_IS_SCALABLE(face)) {
    font->height = (short)((face->height / (float)face->units_per_EM) * font->size);
    font->baseline = (short)((face->ascender / (float)face->units_per_EM) * font->size);
    font->underline_thickness = (unsigned short)((face->underline_thickness / (float)face->units_per_EM) * font->size);
  } else {
    font->height = (short) font->face->size->metrics.height / 64.0f;
    font->baseline = (short) font->face->size->metrics.ascender / 64.0f;
  }
  if(!font->underline_thickness)
    font->underline_thickness = ceil((double) font->height / 14.0);

  if ((err = FT_Load_Char(
      face, ' ', font->raster_policy.layout_load_flags | FT_LOAD_BITMAP_METRICS_ONLY
    )) != 0)
    return err;
  font->space_advance = face->glyph->advance.x / 64.0f;

  if (font->hb_font)
    hb_font_destroy(font->hb_font);
  font->hb_font = hb_ft_font_create_referenced(face);
  if (font->hb_font)
    hb_ft_font_set_load_flags(font->hb_font, font->raster_policy.layout_load_flags);
  return 0;
}

RenFont* ren_font_load(const char* path, float size, ERenFontAntialiasing antialiasing, ERenFontHinting hinting, unsigned char style, bool ligatures) {
  FT_Error err = FT_Err_Ok;
  RenFont *font = NULL;
  FT_Face face = NULL;

  AnvilMappedFile file;
  if (!anvil_mapped_file_open(path, &file)) return NULL;
  if (file.size > ULONG_MAX) {
    anvil_mapped_file_close(&file);
    SDL_SetError("Font file is too large: %s", path);
    return NULL;
  }

  int len = strlen(path);
  font = check_alloc(SDL_calloc(1, sizeof(RenFont) + len + 1));
  font->instance_id = next_font_instance_id++;
  if (next_font_instance_id == 0) next_font_instance_id = 1;
  strcpy(font->path, path);
  font->size = size;
  font->antialiasing = antialiasing;
  font->hinting = hinting;
  font->style = style;
  font->ligatures = ligatures;
  font->tab_size = 2;
#ifdef ANVIL_USE_SDL_RENDERER
  font->scale = 1.0;
#endif

  FontFileStream *font_stream = check_alloc(SDL_calloc(1, sizeof(FontFileStream)));
  font_stream->file = file;
  font_stream->stream.base = (unsigned char *) file.data;
  font_stream->stream.size = (unsigned long) file.size;
  font_stream->stream.close = &font_file_close;

  // FreeType closes the stream when the face ends, also when FT_Open_Face fails.
  if ((err = FT_Open_Face(library, &(FT_Open_Args) { .flags = FT_OPEN_STREAM, .stream = &font_stream->stream }, 0, &face)) != 0)
    goto failure;
  if ((err = font_set_face_metrics(font, face)) != 0)
    goto failure;
  return font;

failure:
  if (err != FT_Err_Ok) SDL_SetError("%s", get_ft_error(err));
  if (face) FT_Done_Face(face);
  if (font) SDL_free(font);
  return NULL;
}

RenFont* ren_font_copy(RenFont* font, float size, ERenFontAntialiasing antialiasing, ERenFontHinting hinting, int style, int ligatures) {
  antialiasing = antialiasing == -1 ? font->antialiasing : antialiasing;
  hinting = hinting == -1 ? font->hinting : hinting;
  style = style == -1 ? font->style : style;
  ligatures = ligatures == -1 ? font->ligatures : ligatures;

  return ren_font_load(font->path, size, antialiasing, hinting, style, ligatures); // SDL_SetError() will be called appropriately
}

const char* ren_font_get_path(RenFont *font) {
  return font->path;
}

static uint32_t font_free_count = 0;

uint32_t ren_font_free_count(void) {
  return font_free_count;
}

void ren_font_free(RenFont* font) {
  font_free_count++;
  font_clear_glyph_cache(font);
  font_free_text_resolve_cache(font);
  // free codepoint cache as well
  for (int i = 0; i < CHARMAP_ROW; i++) {
    SDL_free(font->charmap.rows[i]);
  }
  if (font->hb_font)
    hb_font_destroy(font->hb_font);
  FT_Done_Face(font->face);
  SDL_free(font);
}

/**
 * Function adapted from https://github.com/GNOME/libxml2/blob/master/encoding.c
 */
static int UTF16BEToUTF8(
  unsigned char* out, int *outlen, const unsigned char* inb, int *inlenb
) {
  unsigned short int tst = 0x1234;
  unsigned char *ptr = (unsigned char *) &tst;

  bool little_endian = true;
  if (*ptr == 0x12) little_endian = false;
  else if (*ptr == 0x34) little_endian = true;

  unsigned char* outstart = out;
  const unsigned char* processed = inb;
  unsigned char* outend;
  unsigned short* in = (unsigned short*) inb;
  unsigned short* inend;
  unsigned int c, d, inlen;
  unsigned char *tmp;
  int bits;

  if (*outlen == 0) {
    *inlenb = 0;
    return(0);
  }

  outend = out + *outlen;
  if ((*inlenb % 2) == 1)
    (*inlenb)--;
  inlen = *inlenb / 2;
  inend= in + inlen;
  while ((in < inend) && (out - outstart + 5 < *outlen)) {
    if (little_endian) {
      tmp = (unsigned char *) in;
      c = *tmp++;
      c = (c << 8) | (unsigned int) *tmp;
      in++;
    } else {
      c= *in++;
    }
    if ((c & 0xFC00) == 0xD800) {    /* surrogates */
      if (in >= inend) {           /* handle split mutli-byte characters */
        break;
      }
      if (little_endian) {
        tmp = (unsigned char *) in;
        d = *tmp++;
        d = (d << 8) | (unsigned int) *tmp;
        in++;
      } else {
        d = *in++;
      }
      if ((d & 0xFC00) == 0xDC00) {
        c &= 0x03FF;
        c <<= 10;
        c |= d & 0x03FF;
        c += 0x10000;
      }
      else {
        *outlen = out - outstart;
        *inlenb = processed - inb;
        return(-2);
      }
    }

    /* assertion: c is a single UTF-4 value */
    if (out >= outend)
      break;

    if      (c <    0x80) {  *out++=  c;                bits= -6; }
    else if (c <   0x800) {  *out++= ((c >>  6) & 0x1F) | 0xC0;  bits=  0; }
    else if (c < 0x10000) {  *out++= ((c >> 12) & 0x0F) | 0xE0;  bits=  6; }
    else                  {  *out++= ((c >> 18) & 0x07) | 0xF0;  bits= 12; }

    for ( ; bits >= 0; bits-= 6) {
      if (out >= outend)
        break;
      *out++= ((c >> bits) & 0x3F) | 0x80;
    }
    processed = (const unsigned char*) in;
  }
  *outlen = out - outstart;
  *inlenb = processed - inb;
  return(*outlen);
}

int ren_font_get_metadata(
  const char *path, FontMetaData **data, int *count, bool *monospaced
) {
  *data = NULL;
  *count = 0;
  *monospaced = false;

  int found = 0;
  FT_Face face;
  int ret_code = 0;
  int error = FT_New_Face(library, path, 0, &face);

  if (error == 0 )
    found = FT_Get_Sfnt_Name_Count(face);

  if (found > 0) {
    int meta_count = 0;
    for (int i=0; i<found; i++) {
      FT_SfntName metaprop;
      FT_Get_Sfnt_Name(face, i, &metaprop);

      unsigned char *name = SDL_malloc(metaprop.string_len * 2);
      int outlen, inlen;
      outlen = metaprop.string_len * 2;
      inlen = metaprop.string_len;

      if (UTF16BEToUTF8(name, &outlen, metaprop.string, &inlen) == -2) {
        memcpy(name, metaprop.string, metaprop.string_len);
        outlen = metaprop.string_len;
      }

      int lang_id = metaprop.language_id;
      FontMetaData meta = { -1, NULL, 0 };

      if (
        lang_id == TT_MAC_LANGID_ENGLISH
        || lang_id == TT_MS_LANGID_ENGLISH_UNITED_STATES
        || lang_id == TT_MS_LANGID_ENGLISH_UNITED_KINGDOM
        || lang_id == TT_MS_LANGID_ENGLISH_AUSTRALIA
        || lang_id == TT_MS_LANGID_ENGLISH_CANADA
        || lang_id == TT_MS_LANGID_ENGLISH_NEW_ZEALAND
        || lang_id == TT_MS_LANGID_ENGLISH_IRELAND
        || lang_id == TT_MS_LANGID_ENGLISH_SOUTH_AFRICA
        || lang_id == TT_MS_LANGID_ENGLISH_JAMAICA
        || lang_id == TT_MS_LANGID_ENGLISH_CARIBBEAN
        || lang_id == TT_MS_LANGID_ENGLISH_BELIZE
        || lang_id == TT_MS_LANGID_ENGLISH_TRINIDAD
        || lang_id == TT_MS_LANGID_ENGLISH_ZIMBABWE
        || lang_id == TT_MS_LANGID_ENGLISH_PHILIPPINES
        || lang_id == TT_MS_LANGID_ENGLISH_INDIA
        || lang_id == TT_MS_LANGID_ENGLISH_MALAYSIA
        || lang_id == TT_MS_LANGID_ENGLISH_SINGAPORE
      ) {
        switch(metaprop.name_id) {
          case TT_NAME_ID_FONT_FAMILY:
            meta.tag = FONT_FAMILY;
            break;
          case TT_NAME_ID_FONT_SUBFAMILY:
            meta.tag = FONT_SUBFAMILY;
            break;
          case TT_NAME_ID_UNIQUE_ID:
            meta.tag = FONT_ID;
            break;
          case TT_NAME_ID_FULL_NAME:
            meta.tag = FONT_FULLNAME;
            break;
          case TT_NAME_ID_VERSION_STRING:
            meta.tag = FONT_VERSION;
            break;
          case TT_NAME_ID_PS_NAME:
            meta.tag = FONT_PSNAME;
            break;
          case TT_NAME_ID_TYPOGRAPHIC_FAMILY:
            meta.tag = FONT_TFAMILY;
            break;
          case TT_NAME_ID_TYPOGRAPHIC_SUBFAMILY:
            meta.tag = FONT_TSUBFAMILY;
            break;
          case TT_NAME_ID_WWS_FAMILY:
            meta.tag = FONT_WWSFAMILY;
            break;
          case TT_NAME_ID_WWS_SUBFAMILY:
            meta.tag = FONT_WWSSUBFAMILY;
            break;
          case TT_NAME_ID_SAMPLE_TEXT:
            meta.tag = FONT_SAMPLETEXT;
            break;
        }
      }
      if (meta.tag == -1) {
        SDL_free(name);
      } else {
        meta.value = (char*) name;
        meta.len = outlen;

        if (meta_count == 0) {
          *data = SDL_malloc(sizeof(FontMetaData));
        } else {
          *data = SDL_realloc(*data, sizeof(FontMetaData) * (meta_count+1));
        }
        memcpy((*data)+meta_count, &meta, sizeof(FontMetaData));
        meta_count++;
      }
    }
    *monospaced = FT_IS_FIXED_WIDTH(face);
    *count = meta_count;
  } else if (error != 0) {
    ret_code = 2;
  } else {
    ret_code = 1;
  }

  if (error == 0)
    FT_Done_Face(face);

  return ret_code;
}

void ren_font_group_set_tab_size(RenFont **fonts, int n) {
  for (int j = 0; j < FONT_FALLBACK_MAX && fonts[j]; ++j) {
    fonts[j]->tab_size = n;
  }
}

int ren_font_group_get_tab_size(RenFont **fonts) {
  return fonts[0]->tab_size;
}

float ren_font_group_get_size(RenFont **fonts) {
  return fonts[0]->size;
}

uint32_t ren_font_get_generation(const RenFont *font) {
  return font ? font->generation : 0;
}

float ren_font_get_surface_scale(const RenFont *font) {
  if (!font) return 0.0f;
#ifdef ANVIL_USE_SDL_RENDERER
  return font->scale;
#else
  return 1.0f;
#endif
}

void ren_font_group_set_size(RenFont **fonts, float size, float surface_scale) {
  for (int i = 0; i < FONT_FALLBACK_MAX && fonts[i]; ++i) {
    font_clear_glyph_cache(fonts[i]);
    fonts[i]->size = size;
    fonts[i]->tab_size = 2;
    #ifdef ANVIL_USE_SDL_RENDERER
    fonts[i]->scale = surface_scale;
    #endif
    font_set_face_metrics(fonts[i], fonts[i]->face);
  }
}

int ren_font_group_get_height(RenFont **fonts) {
  return fonts[0]->height;
}

// some fonts provide xadvance for whitespaces (e.g. Unifont), which we need to ignore
float font_get_xadvance(RenFont *font, unsigned int codepoint, GlyphMetric *metric, double curr_x, RenTab tab) {
  if (!is_whitespace(codepoint) && metric && metric->xadvance) {
    return metric->xadvance;
  }
  if (codepoint != '\t') {
    return font->space_advance;
  }
  float tab_size = font->space_advance * font->tab_size;
  if (isnan(tab.offset)) {
    return tab_size;
  }
  double offset = fmodl(curr_x + tab.offset, tab_size);
  float adv = tab_size - offset;
  // If there is not enough space until the next stop, skip it
  if (adv < font->space_advance) {
    adv += tab_size;
  }
  return adv;
}

static double hb_position_to_pixels(hb_position_t value) {
  return value / 64.0;
}

static double hb_position_to_font_pixels(RenFont *font, hb_position_t value) {
  double pixels = hb_position_to_pixels(value);
  if (FT_HAS_COLOR(font->face))
    pixels *= font->color_scale;
  return pixels;
}

static bool text_needs_shaping(const char *text, const char *end) {
  while (text < end) {
    unsigned char c = *(const unsigned char *) text++;
    if (c >= 0x80)
      return true;
    switch (c) {
      case '=': case '-': case '>': case '<': case '!': case '/':
      case '*': case ':': case '.': case '|': case '&': case 'f':
        return true;
    }
  }
  return false;
}

typedef enum {
  TEXT_STATS_WIDTH,
  TEXT_STATS_RENDER
} TextStatsPhase;

static void font_group_prepare_text_resolve_cache(RenFont **fonts);
static RenFont *font_group_resolve_text_font(
  RenFont **fonts, unsigned int codepoint, unsigned int *glyph_id
);

static inline void text_stats_count_char(TextStatsPhase phase) {
  if (phase == TEXT_STATS_WIDTH) g_text_frame_stats.width_chars++;
  else g_text_frame_stats.render_chars++;
}

static const char *next_shaped_run(RenFont **fonts, const char *text, const char *end, RenFont *font, TextStatsPhase phase) {
  const char *p = text;
  while (p < end) {
    const char *char_start = p;
    unsigned int codepoint, glyph_id = 0;
    p = utf8_to_codepoint(p, end, &codepoint);
    text_stats_count_char(phase);
    RenFont *next_font;
    if (phase == TEXT_STATS_WIDTH) {
      bool whitespace = is_whitespace(codepoint);
      glyph_id = font_get_glyph_id(fonts[0], codepoint);
      next_font = fonts[0];
      if (!glyph_id && !whitespace)
        next_font = font_group_resolve_text_font(fonts, codepoint, &glyph_id);
    } else {
      next_font = font_group_find_font(fonts, codepoint, &glyph_id);
    }
    if (is_whitespace(codepoint) || next_font != font || !next_font->ligatures || !glyph_id)
      return char_start;
  }
  return end;
}

static double unshaped_run_get_width(RenFont **fonts, const char *text, const char *end, double width, RenTab tab, int *x_offset, bool *set_x_offset) {
  g_text_frame_stats.width_unshaped_runs++;
  while (text < end) {
    unsigned int codepoint;
    text = utf8_to_codepoint(text, end, &codepoint);
    g_text_frame_stats.width_chars++;
    GlyphMetric *metric = NULL;
    font_group_get_glyph(fonts, codepoint, 0, NULL, &metric);
    width += font_get_xadvance(fonts[0], codepoint, metric, width, tab);
    if (!*set_x_offset && metric) {
      *set_x_offset = true;
      *x_offset = metric->bitmap_left; // TODO: should this be scaled by the surface scale?
    }
  }
  return width;
}

/* Width queries and draws use the same shape, independent of placement,
   clipping, color, and the glyph bitmap phase. */
static void font_set_shaped_run_x_offset(RenFont *font, ShapedRunCacheEntry *run) {
  for (unsigned int i = 0; i < run->glyph_count; i++) {
    GlyphMetric *metric = NULL;
    font_get_glyph_by_id(font, run->glyph_infos[i].codepoint, 0, NULL, &metric);
    if (metric) {
      run->x_offset = metric->bitmap_left
        + hb_position_to_font_pixels(font, run->glyph_positions[i].x_offset);
      run->has_x_offset = true;
      return;
    }
  }
}

static hb_buffer_t *g_scratch_hb_buffer = NULL;

static hb_buffer_t *renderer_scratch_hb_buffer(void) {
  if (!g_scratch_hb_buffer) g_scratch_hb_buffer = hb_buffer_create();
  return g_scratch_hb_buffer;
}

static ShapedRunCacheEntry font_get_shaped_run(
  hb_buffer_t *buffer, RenFont *font, const char *text, size_t len, TextStatsPhase phase
) {
  uint32_t hash_value = 0;
  bool cacheable = len <= SHAPED_RUN_CACHE_MAX_TEXT;

  if (cacheable) {
    hash_value = hash_bytes(text, len);
    ShapedRunCacheEntry *cached = font_lookup_shaped_run_cache(font, text, len, hash_value);
    if (cached) {
      if (phase == TEXT_STATS_WIDTH) g_text_frame_stats.width_shaped_cache_hits++;
      else g_text_frame_stats.render_shaped_cache_hits++;
      if (phase == TEXT_STATS_WIDTH && !cached->has_x_offset)
        font_set_shaped_run_x_offset(font, cached);
      return *cached;
    }
  }
  if (phase == TEXT_STATS_WIDTH) {
    if (cacheable) g_text_frame_stats.width_shaped_cache_misses++;
  } else {
    g_text_frame_stats.render_shaped_cache_misses++;
  }

  hb_buffer_clear_contents(buffer);
  hb_buffer_add_utf8(buffer, text, len, 0, len);
  hb_buffer_guess_segment_properties(buffer);
  uint64_t hb_start = SDL_GetPerformanceCounter();
  hb_shape(font->hb_font, buffer, NULL, 0);
  uint64_t hb_end = SDL_GetPerformanceCounter();
  if (phase == TEXT_STATS_WIDTH) {
    g_text_frame_stats.width_hb_shapes++;
    g_text_frame_stats.width_hb_shape_ms += renderer_perf_ms(hb_start, hb_end);
  } else {
    g_text_frame_stats.render_hb_shapes++;
    g_text_frame_stats.render_hb_shape_ms += renderer_perf_ms(hb_start, hb_end);
  }

  unsigned int glyph_count = 0;
  hb_glyph_info_t *infos = hb_buffer_get_glyph_infos(buffer, &glyph_count);
  hb_glyph_position_t *positions = hb_buffer_get_glyph_positions(buffer, NULL);
  if (!cacheable && phase == TEXT_STATS_RENDER) {
    return (ShapedRunCacheEntry) {
      .glyph_infos = infos, .glyph_positions = positions, .glyph_count = glyph_count,
    };
  }
  ShapedRunCacheEntry run = {
    .glyph_infos = infos, .glyph_positions = positions, .glyph_count = glyph_count,
  };
  for (unsigned int i = 0; i < glyph_count; i++)
    run.width += hb_position_to_font_pixels(font, positions[i].x_advance);
  /* A draw can fill the shape before rasterization establishes its bearing.
     Read that bearing on the first width query, as an uncached query does. */
  if (phase == TEXT_STATS_WIDTH) font_set_shaped_run_x_offset(font, &run);

  if (cacheable)
    font_store_shaped_run_cache(
      font, text, len, hash_value, run.width, run.x_offset,
      run.has_x_offset, infos, positions, glyph_count
    );
  return run;
}

static double shaped_run_get_width(hb_buffer_t *buffer, RenFont *font, const char *text, size_t len, int *x_offset, bool *set_x_offset) {
  ShapedRunCacheEntry run = font_get_shaped_run(buffer, font, text, len, TEXT_STATS_WIDTH);
  if (!*set_x_offset && x_offset && run.has_x_offset) {
    *x_offset = run.x_offset;
    *set_x_offset = true;
  }
  return run.width;
}

double ren_font_group_get_width(RenFont **fonts, const char *text, size_t len, RenTab tab, int *x_offset) {
  font_group_prepare_text_resolve_cache(fonts);
  g_text_frame_stats.width_calls++;
  g_text_frame_stats.width_bytes += len;
  double width = 0;
  const char* end = text + len;

  bool set_x_offset = x_offset == NULL;
  while (text < end) {
    unsigned int codepoint;
    const char *char_start = text;
    text = utf8_to_codepoint(text, end, &codepoint);
    g_text_frame_stats.width_chars++;
    bool whitespace = is_whitespace(codepoint);
    unsigned int glyph_id = font_get_glyph_id(fonts[0], codepoint);
    RenFont *font = fonts[0];
    if (!glyph_id && !whitespace)
      font = font_group_resolve_text_font(fonts, codepoint, &glyph_id);

    if (!whitespace && font && font->ligatures && font->hb_font && glyph_id) {
      const char *run_end = next_shaped_run(fonts, text, end, font, TEXT_STATS_WIDTH);
      g_text_frame_stats.width_shape_probe_bytes += (uint64_t)(run_end - char_start);
      if (text_needs_shaping(char_start, run_end)) {
        g_text_frame_stats.width_shaped_runs++;
        hb_buffer_t *hb_buffer = renderer_scratch_hb_buffer();
        if (hb_buffer)
          width += shaped_run_get_width(hb_buffer, font, char_start, run_end - char_start, x_offset, &set_x_offset);
      } else {
        width = unshaped_run_get_width(fonts, char_start, run_end, width, tab, x_offset, &set_x_offset);
      }
      text = run_end;
    } else {
      GlyphMetric *metric = NULL;
      font_get_glyph_by_id(font, glyph_id, 0, NULL, &metric);
      if ((!metric || !metric->flags) && codepoint != 0x25A1 && !whitespace)
        font_group_get_glyph(fonts, 0x25A1, 0, NULL, &metric);
      width += font_get_xadvance(fonts[0], codepoint, metric, width, tab);
      if (!set_x_offset && metric) {
        set_x_offset = true;
        *x_offset = metric->bitmap_left; // TODO: should this be scaled by the surface scale?
      }
    }
  }
  if (!set_x_offset)
    *x_offset = 0;
#ifdef ANVIL_USE_SDL_RENDERER
  return width / fonts[0]->scale;
#else
  return width;
#endif
}

bool ren_font_group_get_ink_extent(RenFont **fonts, const char *text, size_t len, float *top, float *bottom) {
  const float scale = ren_font_get_surface_scale(fonts[0]);
  const float baseline = fonts[0]->baseline * scale;
  const char *end = text + len;
  bool found = false;
  while (text < end) {
    unsigned int codepoint;
    text = utf8_to_codepoint(text, end, &codepoint);
    if (is_whitespace(codepoint))
      continue;
    SDL_Surface *surface = NULL;
    GlyphMetric *metric = NULL;
    font_group_get_glyph(fonts, codepoint, 0, &surface, &metric);
    if (!surface || !metric || metric->y1 <= metric->y0)
      continue;
    // Text draws each bitmap row at the baseline minus the bitmap's top.
    float glyph_top = (baseline - metric->bitmap_top) / scale;
    float glyph_bottom = glyph_top + (metric->y1 - metric->y0) / scale;
    if (!found || glyph_top < *top) *top = glyph_top;
    if (!found || glyph_bottom > *bottom) *bottom = glyph_bottom;
    found = true;
  }
  return found;
}

typedef struct {
  RenSurface *rs;
  SDL_Surface *surface;
  SDL_Rect clip;
  uint8_t *destination_pixels;
  int clip_end_x, clip_end_y;
  float surface_scale_x, surface_scale_y;
  float output_scale;
  RenColor color;
  bool d3d11;
  bool d3d11_failed;
  SDL_Window *d3d11_window;
  RenRect d3d11_clip;
} DrawGlyphContext;

static void draw_glyph_bitmap_scaled_software(
  DrawGlyphContext *ctx, RenFont **fonts, SDL_Surface *font_surface,
  GlyphMetric *metric, int start_x, double y, double y_offset
) {
  float scale = ctx->output_scale;
  int source_width = metric->x1;
  int source_height = metric->y1 - metric->y0;
  int target_width = lroundf(source_width * scale);
  int target_height = lroundf(source_height * scale);
  if (target_width <= 0 || target_height <= 0) return;
  int target_y = lround(
    y - y_offset * scale - metric->bitmap_top * scale
      + fonts[0]->baseline * ctx->surface_scale_y * scale
  );

  const SDL_PixelFormatDetails *surface_format = SDL_GetPixelFormatDetails(
    ctx->surface->format
  );
  const SDL_PixelFormatDetails *font_surface_format = SDL_GetPixelFormatDetails(
    font_surface->format
  );
  uint8_t *source_pixels = font_surface->pixels;

  for (int dy = 0; dy < target_height; dy++) {
    int destination_y = target_y + dy;
    if (destination_y < ctx->clip.y) continue;
    if (destination_y >= ctx->clip_end_y) break;
    int source_y = metric->y0 + (int)floorf((float)dy / scale);
    if (source_y >= metric->y1) source_y = metric->y1 - 1;

    int first_dx = start_x < ctx->clip.x ? ctx->clip.x - start_x : 0;
    int last_dx = target_width;
    if (start_x + last_dx > ctx->clip_end_x)
      last_dx = ctx->clip_end_x - start_x;
    if (last_dx <= first_dx) continue;

    uint32_t *destination_pixel = (uint32_t *)(
      ctx->destination_pixels + ctx->surface->pitch * destination_y
      + (start_x + first_dx) * surface_format->bytes_per_pixel
    );
    for (int dx = first_dx; dx < last_dx; dx++) {
      int source_x = (int)floorf((float)dx / scale);
      if (source_x >= source_width) source_x = source_width - 1;
      uint8_t *source_pixel = source_pixels
        + source_y * font_surface->pitch
        + source_x * font_surface_format->bytes_per_pixel;
      uint32_t destination_color = *destination_pixel;
      SDL_Color dst = {
        (destination_color & surface_format->Rmask) >> surface_format->Rshift,
        (destination_color & surface_format->Gmask) >> surface_format->Gshift,
        (destination_color & surface_format->Bmask) >> surface_format->Bshift,
        (destination_color & surface_format->Amask) >> surface_format->Ashift
      };
      unsigned int r, g, b;

      if (metric->format == EGlyphFormatColor) {
        unsigned int source_alpha = (source_pixel[3] * ctx->color.a + 127) / 255;
        unsigned int inverse_alpha = 255 - source_alpha;
        r = (source_pixel[2] * ctx->color.a + 127) / 255
          + (dst.r * inverse_alpha + 127) / 255;
        g = (source_pixel[1] * ctx->color.a + 127) / 255
          + (dst.g * inverse_alpha + 127) / 255;
        b = (source_pixel[0] * ctx->color.a + 127) / 255
          + (dst.b * inverse_alpha + 127) / 255;
        unsigned int alpha = source_alpha
          + (dst.a * inverse_alpha + 127) / 255;
        uint32_t packed = ((r << surface_format->Rshift) & surface_format->Rmask)
          | ((g << surface_format->Gshift) & surface_format->Gmask)
          | ((b << surface_format->Bshift) & surface_format->Bmask);
        if (surface_format->Amask)
          packed |= (alpha << surface_format->Ashift) & surface_format->Amask;
        *destination_pixel++ = packed;
        continue;
      }

      SDL_Color src;
      if (metric->format == EGlyphFormatSubpixel) {
        src.r = source_pixel[0];
        src.g = source_pixel[1];
        src.b = source_pixel[2];
      } else {
        src.r = src.g = src.b = source_pixel[0];
      }
      r = (ctx->color.r * src.r * ctx->color.a
        + dst.r * (65025 - src.r * ctx->color.a) + 32767) / 65025;
      g = (ctx->color.g * src.g * ctx->color.a
        + dst.g * (65025 - src.g * ctx->color.a) + 32767) / 65025;
      b = (ctx->color.b * src.b * ctx->color.a
        + dst.b * (65025 - src.b * ctx->color.a) + 32767) / 65025;
      *destination_pixel++ = (unsigned int)dst.a << surface_format->Ashift
        | r << surface_format->Rshift
        | g << surface_format->Gshift
        | b << surface_format->Bshift;
    }
  }
}

static void draw_glyph_bitmap(DrawGlyphContext *ctx, RenFont **fonts, RenFont *font, SDL_Surface *font_surface, GlyphMetric *metric, int pixel_x, double y, double y_offset, bool draw_missing) {
  unsigned int r, g, b;
  float output_scale = ctx->output_scale > 0 ? ctx->output_scale : 1.0f;
  int start_x = pixel_x + lroundf(metric->bitmap_left * output_scale);
  int end_x = lroundf(metric->x1 * output_scale) + start_x; // x0 is assumed to be 0
  bool has_bitmap = font_surface && metric->x1 > 0 && metric->y1 > metric->y0;

  if (!has_bitmap && draw_missing) {
    RenRect missing = {
      start_x + 1, y,
      lroundf((font->space_advance - 1) * output_scale),
      lroundf(ren_font_group_get_height(fonts) * output_scale)
    };
    if (ctx->d3d11) {
      if (!anvil_d3d11_push_rect(ctx->d3d11_window, missing, ctx->d3d11_clip, ctx->color)) {
        ctx->d3d11_failed = true;
      }
    } else {
      ren_draw_rect(ctx->rs, missing, ctx->color, false);
    }
    return;
  }
  if (!has_bitmap)
    return;
  if (ctx->color.a == 0 || end_x < ctx->clip.x || start_x >= ctx->clip_end_x)
    return;

  if (!ctx->d3d11 && output_scale != 1.0f) {
    draw_glyph_bitmap_scaled_software(
      ctx, fonts, font_surface, metric, start_x, y, y_offset
    );
    return;
  }

  if (ctx->d3d11) {
    int target_y = (int)(y - y_offset - metric->bitmap_top + (fonts[0]->baseline * ctx->surface_scale_y));
    RenRect src = { 0, metric->y0, metric->x1, metric->y1 - metric->y0 };
    RenRect dst = { start_x, target_y, metric->x1, metric->y1 - metric->y0 };
    if (!anvil_d3d11_push_texture(ctx->d3d11_window, font_surface, src, dst, ctx->d3d11_clip, ctx->color, metric->format)) {
      ctx->d3d11_failed = true;
    }
    return;
  }

  uint8_t* source_pixels = font_surface->pixels;
  const SDL_PixelFormatDetails* surface_format = SDL_GetPixelFormatDetails(ctx->surface->format);
  const SDL_PixelFormatDetails* font_surface_format = SDL_GetPixelFormatDetails(font_surface->format);

  for (int line = metric->y0; line < metric->y1; ++line) {
    int line_start_x = start_x;
    int glyph_start = 0;
    int glyph_end = metric->x1;
    int target_y = line - metric->y0 + y - y_offset - metric->bitmap_top + (fonts[0]->baseline * ctx->surface_scale_y);
    if (target_y < ctx->clip.y)
      continue;
    if (target_y >= ctx->clip_end_y)
      break;
    if (line_start_x + (glyph_end - glyph_start) >= ctx->clip_end_x)
      glyph_end = glyph_start + (ctx->clip_end_x - line_start_x);
    if (line_start_x < ctx->clip.x) {
      int offset = ctx->clip.x - line_start_x;
      line_start_x += offset;
      glyph_start += offset;
    }

    uint32_t* destination_pixel = (uint32_t*)&(ctx->destination_pixels[ctx->surface->pitch * target_y + line_start_x * surface_format->bytes_per_pixel]);
    uint8_t* source_pixel = &source_pixels[line * font_surface->pitch + glyph_start * font_surface_format->bytes_per_pixel];
    for (int x = glyph_start; x < glyph_end; ++x) {
      uint32_t destination_color = *destination_pixel;
      // the standard way of doing this would be SDL_GetRGBA, but that introduces a performance regression. needs to be investigated
      SDL_Color dst = {
        (destination_color & surface_format->Rmask) >> surface_format->Rshift,
        (destination_color & surface_format->Gmask) >> surface_format->Gshift,
        (destination_color & surface_format->Bmask) >> surface_format->Bshift,
        (destination_color & surface_format->Amask) >> surface_format->Ashift};
      SDL_Color src;

      if (metric->format == EGlyphFormatColor) {
        unsigned int src_a = (source_pixel[3] * ctx->color.a + 127) / 255;
        unsigned int inv_a = 255 - src_a;
        r = (source_pixel[2] * ctx->color.a + 127) / 255 + (dst.r * inv_a + 127) / 255;
        g = (source_pixel[1] * ctx->color.a + 127) / 255 + (dst.g * inv_a + 127) / 255;
        b = (source_pixel[0] * ctx->color.a + 127) / 255 + (dst.b * inv_a + 127) / 255;
        unsigned int a = src_a + (dst.a * inv_a + 127) / 255;
        source_pixel += 4;
        uint32_t packed = ((r << surface_format->Rshift) & surface_format->Rmask)
          | ((g << surface_format->Gshift) & surface_format->Gmask)
          | ((b << surface_format->Bshift) & surface_format->Bmask);
        if (surface_format->Amask)
          packed |= (a << surface_format->Ashift) & surface_format->Amask;
        *destination_pixel++ = packed;
        continue;
      }

      if (metric->format == EGlyphFormatSubpixel) {
        src.r = *(source_pixel++);
        src.g = *(source_pixel++);
      } else {
        src.r = *(source_pixel);
        src.g = *(source_pixel);
      }

      src.b = *(source_pixel++);
      src.a = 0xFF;

      r = (ctx->color.r * src.r * ctx->color.a + dst.r * (65025 - src.r * ctx->color.a) + 32767) / 65025;
      g = (ctx->color.g * src.g * ctx->color.a + dst.g * (65025 - src.g * ctx->color.a) + 32767) / 65025;
      b = (ctx->color.b * src.b * ctx->color.a + dst.b * (65025 - src.b * ctx->color.a) + 32767) / 65025;
      // the standard way of doing this would be SDL_GetRGBA, but that introduces a performance regression. needs to be investigated
      *destination_pixel++ = (unsigned int) dst.a << surface_format->Ashift | r << surface_format->Rshift | g << surface_format->Gshift | b << surface_format->Bshift;
    }
  }
}

static GlyphMetric *draw_resolved_glyph(
  DrawGlyphContext *ctx, RenFont **fonts, RenFont *font,
  unsigned int glyph_id, double glyph_x, double y, double y_offset,
  bool draw_missing
) {
  GlyphXPlacement placement = font_quantize_glyph_x(font, glyph_x);
  SDL_Surface *font_surface = NULL;
  GlyphMetric *metric = NULL;
  font_get_glyph_by_id(
    font, glyph_id, placement.bitmap_index, &font_surface, &metric
  );

  if ((!metric || !metric->flags) && glyph_id == 0) {
    unsigned int fallback_id = 0;
    RenFont *fallback_font = font_group_find_font(fonts, 0x25A1, &fallback_id);
    placement = font_quantize_glyph_x(fallback_font, glyph_x);
    font_surface = NULL;
    metric = NULL;
    font_get_glyph_by_id(
      fallback_font, fallback_id, placement.bitmap_index, &font_surface, &metric
    );
    font = fallback_font;
  }

  if (metric) {
    g_text_frame_stats.render_glyphs++;
    draw_glyph_bitmap(
      ctx, fonts, font, font_surface, metric, placement.pixel_x,
      y, y_offset, draw_missing
    );
  }
  return metric;
}

static double draw_shaped_run(hb_buffer_t *buffer, DrawGlyphContext *ctx, RenFont **fonts, RenFont *font, const char *text, size_t len, double pen_x, double y) {
  g_text_frame_stats.render_shaped_runs++;
  ShapedRunCacheEntry run = font_get_shaped_run(buffer, font, text, len, TEXT_STATS_RENDER);
  unsigned int glyph_count = run.glyph_count;
  hb_glyph_info_t *infos = run.glyph_infos;
  hb_glyph_position_t *positions = run.glyph_positions;

  double clip_break_x = ctx->clip_end_x
    + font->size * ctx->surface_scale_x * ctx->output_scale * 4.0;
  for (unsigned int i = 0; i < glyph_count; i++) {
    if (pen_x >= clip_break_x) {
      g_text_frame_stats.render_chars_after_clip += glyph_count - i;
      break;
    }
    double x_offset = hb_position_to_font_pixels(font, positions[i].x_offset)
      * ctx->output_scale;
    double y_offset = hb_position_to_font_pixels(font, positions[i].y_offset);
    double glyph_x = pen_x + x_offset;
    draw_resolved_glyph(
      ctx, fonts, font, infos[i].codepoint, glyph_x, y, y_offset,
      infos[i].codepoint == 0
    );
    pen_x += hb_position_to_font_pixels(font, positions[i].x_advance)
      * ctx->output_scale;
  }

  return pen_x;
}

static double draw_unshaped_run(DrawGlyphContext *ctx, RenFont **fonts, const char *text, const char *end, double pen_x, double original_pen_x, double y, RenTab tab) {
  g_text_frame_stats.render_unshaped_runs++;
  double clip_break_x = ctx->clip_end_x
    + ren_font_group_get_size(fonts) * ctx->surface_scale_x
      * ctx->output_scale * 4.0;
  while (text < end) {
    if (pen_x >= clip_break_x) {
      g_text_frame_stats.render_chars_after_clip++;
      break;
    }
    unsigned int codepoint;
    text = utf8_to_codepoint(text, end, &codepoint);
    g_text_frame_stats.render_chars++;
    unsigned int glyph_id = 0;
    RenFont *font = font_group_find_font(fonts, codepoint, &glyph_id);
    GlyphMetric *metric = NULL;
    if (is_whitespace(codepoint)) {
      font_get_glyph_by_id(font, glyph_id, 0, NULL, &metric);
      g_text_frame_stats.render_whitespace_chars++;
    } else {
      metric = draw_resolved_glyph(
        ctx, fonts, font, glyph_id, pen_x, y, 0, true
      );
    }
    if (!metric)
      break;
    pen_x += font_get_xadvance(
      fonts[0], codepoint, metric,
      (pen_x - original_pen_x) / ctx->output_scale, tab
    ) * ctx->output_scale;
  }
  return pen_x;
}

static void draw_font_decoration(RenSurface *rs, RenFont *font, double start_x, double end_x, double y, float surface_scale_x, float surface_scale_y, float output_scale, RenColor color, bool underline, bool strikethrough) {
  if (underline)
    ren_draw_rect(rs, (RenRect){start_x / surface_scale_x, y / surface_scale_y + font->height * output_scale - 1, (end_x - start_x) / surface_scale_x, font->underline_thickness * surface_scale_x * output_scale}, color, false);
  if (strikethrough)
    ren_draw_rect(rs, (RenRect){start_x / surface_scale_x, y / surface_scale_y + (float)font->height * output_scale / 2, (end_x - start_x) / surface_scale_x, font->underline_thickness * surface_scale_x * output_scale}, color, false);
}

#ifdef RENDERER_DEBUG
// this function can be used to debug font atlases, it is not public
void ren_font_dump(RenFont *font) {
  char filename[1024];
  for (int glyph_format_idx = 0; glyph_format_idx < EGlyphFormatSize; glyph_format_idx++) {
    for (int atlas_idx = 0; atlas_idx < font->glyphs.natlas[glyph_format_idx]; atlas_idx++) {
      GlyphAtlas *atlas = &font->glyphs.atlas[glyph_format_idx][atlas_idx];
      for (int surface_idx = 0; surface_idx < atlas->nsurface; surface_idx++) {
        snprintf(filename, 1024, "%s-%d-%d-%d.bmp", font->face->family_name, glyph_format_idx, atlas_idx, surface_idx);
        SDL_SaveBMP(atlas->surfaces[surface_idx], filename);
      }
    }
  }
  fprintf(stderr, "%s: %zu bytes\n", font->face->family_name, font->glyphs.bytesize);
}
#endif

double ren_draw_text_transformed(
  RenSurface *rs, RenFont **fonts, const char *text, size_t len,
  float x, float y, RenColor color, RenTab tab, RenTransform transform
) {
  g_text_frame_stats.render_calls++;
  g_text_frame_stats.render_bytes += len;
  int transformed_alpha = lroundf(color.a * transform.opacity);
  color.a = (uint8_t)(transformed_alpha < 0 ? 0
    : (transformed_alpha > 255 ? 255 : transformed_alpha));
  SDL_Surface *surface = rs->surface;
  SDL_Rect clip;
  SDL_GetSurfaceClipRect(surface, &clip);

  const float surface_scale_x = rs->scale_x, surface_scale_y = rs->scale_y;
  float output_scale = transform.scale > 0.0f ? transform.scale : 1.0f;
  double pen_x = (transform.offset_x + x * output_scale) * surface_scale_x;
  double original_pen_x = pen_x;
  y = (transform.offset_y + y * output_scale) * surface_scale_y;
  const char* end = text + len;
  DrawGlyphContext draw_context = {
    .rs = rs,
    .surface = surface,
    .clip = clip,
    .destination_pixels = surface->pixels,
    .clip_end_x = clip.x + clip.w,
    .clip_end_y = clip.y + clip.h,
    .surface_scale_x = surface_scale_x,
    .surface_scale_y = surface_scale_y,
    .output_scale = output_scale,
    .color = color
  };

  RenFont* last = NULL;
  double last_pen_x = pen_x;
  bool underline = fonts[0]->style & FONT_STYLE_UNDERLINE;
  bool strikethrough = fonts[0]->style & FONT_STYLE_STRIKETHROUGH;

  while (text < end) {
    /* Early exit: pen_x is conservatively past the right clip edge;
       remaining glyphs would never be visible, including normal overhangs. */
    if (pen_x >= draw_context.clip_end_x
        + ren_font_group_get_size(fonts) * surface_scale_x * output_scale * 4.0) {
      g_text_frame_stats.render_top_clip_breaks++;
      break;
    }

    unsigned int codepoint, glyph_id = 0;
    const char *char_start = text;
    text = utf8_to_codepoint(text, end, &codepoint);
    g_text_frame_stats.render_chars++;
    RenFont *font = font_group_find_font(fonts, codepoint, &glyph_id);

    if (!is_whitespace(codepoint) && font && font->ligatures && font->hb_font && glyph_id) {
      const char *run_end = next_shaped_run(fonts, text, end, font, TEXT_STATS_RENDER);
      g_text_frame_stats.render_shape_probe_bytes += (uint64_t)(run_end - char_start);
      if(!last) last = font;
      else if(font != last) {
        draw_font_decoration(rs, last, last_pen_x, pen_x, y, surface_scale_x, surface_scale_y, output_scale, color, underline, strikethrough);
        last = font;
        last_pen_x = pen_x;
      }
      if (text_needs_shaping(char_start, run_end)) {
        hb_buffer_t *scratch = renderer_scratch_hb_buffer();
        if (scratch)
          pen_x = draw_shaped_run(scratch, &draw_context, fonts, font, char_start, run_end - char_start, pen_x, y);
      } else {
        pen_x = draw_unshaped_run(&draw_context, fonts, char_start, run_end, pen_x, original_pen_x, y, tab);
      }
      text = run_end;
    } else {
      GlyphMetric *metric = NULL;
      bool white_space = is_whitespace(codepoint);
      if (white_space) {
        font_get_glyph_by_id(font, glyph_id, 0, NULL, &metric);
        g_text_frame_stats.render_whitespace_chars++;
      } else {
        metric = draw_resolved_glyph(
          &draw_context, fonts, font, glyph_id, pen_x, y, 0, true
        );
      }
      if (!metric)
        break;
      float adv = font_get_xadvance(
        fonts[0], codepoint, metric,
        (pen_x - original_pen_x) / output_scale, tab
      ) * output_scale;

      if(!last) last = font;
      else if(font != last) {
        draw_font_decoration(rs, last, last_pen_x, pen_x, y, surface_scale_x, surface_scale_y, output_scale, color, underline, strikethrough);
        last = font;
        last_pen_x = pen_x;
      }

      pen_x += adv;
    }
  }
  if (last)
    draw_font_decoration(rs, last, last_pen_x, pen_x, y, surface_scale_x, surface_scale_y, output_scale, color, underline, strikethrough);
  return x + (pen_x - original_pen_x) / (surface_scale_x * output_scale);
}

double ren_draw_text(
  RenSurface *rs, RenFont **fonts, const char *text, size_t len,
  float x, float y, RenColor color, RenTab tab
) {
  return ren_draw_text_transformed(
    rs, fonts, text, len, x, y, color, tab,
    (RenTransform){ 1.0f, 0.0f, 0.0f, 1.0f }
  );
}

bool ren_draw_text_d3d11(SDL_Window *window, RenRect clip, RenFont **fonts, const char *text, size_t len, float x, float y, RenColor color, RenTab tab) {
  if (!window || !fonts || !fonts[0]) return false;
  g_text_frame_stats.render_calls++;
  g_text_frame_stats.render_bytes += len;

  const float surface_scale_x = 1.0f, surface_scale_y = 1.0f;
  double pen_x = x * surface_scale_x;
  double original_pen_x = pen_x;
  y *= surface_scale_y;
  const char* end = text + len;
  DrawGlyphContext draw_context = {
    .rs = NULL,
    .surface = NULL,
    .clip = { (int)clip.x, (int)clip.y, (int)clip.width, (int)clip.height },
    .destination_pixels = NULL,
    .clip_end_x = (int)(clip.x + clip.width),
    .clip_end_y = (int)(clip.y + clip.height),
    .surface_scale_x = surface_scale_x,
    .surface_scale_y = surface_scale_y,
    .output_scale = 1.0f,
    .color = color,
    .d3d11 = true,
    .d3d11_window = window,
    .d3d11_clip = clip,
  };

  while (text < end) {
    /* Early exit: pen_x is conservatively past the right clip edge;
       remaining glyphs would never be visible, including normal overhangs.
       This avoids per-character UTF-8 decode, font lookup, and glyph lookup
       for long unwrapped lines where most characters lie beyond the viewport. */
    if (pen_x >= draw_context.clip_end_x + ren_font_group_get_size(fonts) * surface_scale_x * 4.0) {
      g_text_frame_stats.render_top_clip_breaks++;
      break;
    }

    unsigned int codepoint, glyph_id = 0;
    const char *char_start = text;
    text = utf8_to_codepoint(text, end, &codepoint);
    g_text_frame_stats.render_chars++;
    RenFont *font = font_group_find_font(fonts, codepoint, &glyph_id);

    if (!is_whitespace(codepoint) && font && font->ligatures && font->hb_font && glyph_id) {
      const char *run_end = next_shaped_run(fonts, text, end, font, TEXT_STATS_RENDER);
      g_text_frame_stats.render_shape_probe_bytes += (uint64_t)(run_end - char_start);
      if (text_needs_shaping(char_start, run_end)) {
        hb_buffer_t *scratch = renderer_scratch_hb_buffer();
        if (scratch)
          pen_x = draw_shaped_run(scratch, &draw_context, fonts, font, char_start, run_end - char_start, pen_x, y);
      } else {
        pen_x = draw_unshaped_run(&draw_context, fonts, char_start, run_end, pen_x, original_pen_x, y, tab);
      }
      text = run_end;
    } else {
      GlyphMetric *metric = NULL;
      bool white_space = is_whitespace(codepoint);
      if (white_space) {
        font_get_glyph_by_id(font, glyph_id, 0, NULL, &metric);
        g_text_frame_stats.render_whitespace_chars++;
      } else {
        metric = draw_resolved_glyph(
          &draw_context, fonts, font, glyph_id, pen_x, y, 0, true
        );
      }
      if (!metric)
        break;
      pen_x += font_get_xadvance(fonts[0], codepoint, metric, pen_x - original_pen_x, tab);
    }
  }
  return !draw_context.d3d11_failed;
}

/* Cell text places every cell at its grid origin. Glyphs inside one cluster
   keep their natural advances, and the cluster is centered in its cell span,
   so a fallback glyph of another width cannot move the cells after it. */

bool ren_text_cells_measure(
  const uint8_t *cells, size_t cells_len, size_t text_len, int *columns
) {
  if (cells_len == 0 || cells_len % REN_TEXT_CELL_BYTES != 0) return false;
  size_t bytes = 0;
  size_t total_columns = 0;
  for (size_t index = 0; index < cells_len; index += REN_TEXT_CELL_BYTES) {
    if (cells[index] == 0 || cells[index + 1] == 0) return false;
    bytes += cells[index];
    total_columns += cells[index + 1];
  }
  if (bytes != text_len || total_columns > INT_MAX) return false;
  if (columns) *columns = (int)total_columns;
  return true;
}

static bool is_default_ignorable(unsigned int codepoint) {
  return codepoint == 0x200C || codepoint == 0x200D
    || (codepoint >= 0xFE00 && codepoint <= 0xFE0F)
    || (codepoint >= 0xE0020 && codepoint <= 0xE007F)
    || (codepoint >= 0xE0100 && codepoint <= 0xE01EF);
}

static bool font_covers_cluster(RenFont *font, const char *text, const char *end) {
  while (text < end) {
    unsigned int codepoint;
    text = utf8_to_codepoint_bounded(text, end, &codepoint);
    if (is_default_ignorable(codepoint) || is_whitespace(codepoint)) continue;
    if (!font_get_glyph_id(font, codepoint)) return false;
  }
  return true;
}

/* Returns the first font that covers every visible codepoint of a cluster.
   Without one, the font of the first codepoint draws the cluster. */
static RenFont *font_group_find_cluster_font(
  RenFont **fonts, const char *text, const char *end,
  unsigned int *codepoint_count, unsigned int *first_codepoint,
  unsigned int *first_glyph_id
) {
  const char *p = utf8_to_codepoint_bounded(text, end, first_codepoint);
  RenFont *font = font_group_find_font(fonts, *first_codepoint, first_glyph_id);
  *codepoint_count = 1;
  while (p < end) {
    unsigned int codepoint;
    p = utf8_to_codepoint_bounded(p, end, &codepoint);
    (*codepoint_count)++;
  }
  g_text_frame_stats.render_chars += *codepoint_count;
  if (*codepoint_count == 1 || font_covers_cluster(font, text, end)) return font;
  for (int i = 0; i < FONT_FALLBACK_MAX && fonts[i]; i++) {
    if (fonts[i] != font && font_covers_cluster(fonts[i], text, end)) {
      *first_glyph_id = font_get_glyph_id(fonts[i], *first_codepoint);
      return fonts[i];
    }
  }
  return font;
}

static void draw_shaped_glyphs_in_span(
  DrawGlyphContext *ctx, RenFont **fonts, RenFont *font,
  const hb_glyph_info_t *infos, const hb_glyph_position_t *positions,
  unsigned int first, unsigned int end, double span_x, double span, double y
) {
  double natural = 0;
  for (unsigned int i = first; i < end; i++)
    natural += hb_position_to_font_pixels(font, positions[i].x_advance) * ctx->output_scale;
  double pen_x = span_x + (span - natural) / 2.0;
  for (unsigned int i = first; i < end; i++) {
    double x_offset = hb_position_to_font_pixels(font, positions[i].x_offset)
      * ctx->output_scale;
    double y_offset = hb_position_to_font_pixels(font, positions[i].y_offset);
    draw_resolved_glyph(
      ctx, fonts, font, infos[i].codepoint, pen_x + x_offset, y, y_offset,
      infos[i].codepoint == 0
    );
    pen_x += hb_position_to_font_pixels(font, positions[i].x_advance)
      * ctx->output_scale;
  }
}

static void draw_text_cell(
  DrawGlyphContext *ctx, RenFont **fonts, hb_buffer_t **buffer,
  const char *text, size_t len, double span_x, double span, double y
) {
  unsigned int codepoint_count = 0, codepoint = 0, glyph_id = 0;
  RenFont *font = font_group_find_cluster_font(
    fonts, text, text + len, &codepoint_count, &codepoint, &glyph_id
  );
  if (codepoint_count == 1 || !font->hb_font) {
    if (is_whitespace(codepoint)) {
      g_text_frame_stats.render_whitespace_chars++;
      return;
    }
    GlyphMetric *metric = NULL;
    if (glyph_id) font_get_glyph_by_id(font, glyph_id, 0, NULL, &metric);
    double advance = metric && metric->xadvance
      ? metric->xadvance * ctx->output_scale : span;
    draw_resolved_glyph(
      ctx, fonts, font, glyph_id, span_x + (span - advance) / 2.0, y, 0, true
    );
    return;
  }
  if (!*buffer) *buffer = hb_buffer_create();
  if (!*buffer) return;
  g_text_frame_stats.render_shaped_runs++;
  ShapedRunCacheEntry run = font_get_shaped_run(*buffer, font, text, len, TEXT_STATS_RENDER);
  draw_shaped_glyphs_in_span(
    ctx, fonts, font, run.glyph_infos, run.glyph_positions,
    0, run.glyph_count, span_x, span, y
  );
}

/* A cell joins a ligature segment only when its font draws all of it. */
static bool text_cell_joins_segment(
  RenFont **fonts, RenFont *font, const char *text, const char *end
) {
  while (text < end) {
    unsigned int codepoint, glyph_id = 0;
    text = utf8_to_codepoint_bounded(text, end, &codepoint);
    if (is_whitespace(codepoint)) return false;
    if (font_group_find_font(fonts, codepoint, &glyph_id) != font || !glyph_id)
      return false;
  }
  return true;
}

#define TEXT_CELL_SEGMENT_STACK 128

/* Shapes cells as one run so ligatures can form, then maps each glyph cluster
   back to the cells that hold its bytes. */
static void draw_text_cell_segment(
  DrawGlyphContext *ctx, RenFont **fonts, RenFont *font, hb_buffer_t **buffer,
  const char *text, const uint8_t *cells, size_t cell_count,
  double origin_x, double cell_width, double y
) {
  size_t len = 0;
  for (size_t cell = 0; cell < cell_count; cell++)
    len += cells[cell * REN_TEXT_CELL_BYTES];
  if (!*buffer) *buffer = hb_buffer_create();
  if (!*buffer) return;

  /* byte_starts and column_starts hold cell_count + 1 entries; next_start
     holds, for each cell, the next cell that begins a glyph cluster. */
  uint32_t stack_storage[TEXT_CELL_SEGMENT_STACK * 3 + 2];
  uint32_t *storage = stack_storage;
  if (cell_count > TEXT_CELL_SEGMENT_STACK) {
    storage = SDL_malloc(sizeof(uint32_t) * (cell_count * 3 + 2));
    if (!storage) return;
  }
  uint32_t *byte_starts = storage;
  uint32_t *column_starts = byte_starts + cell_count + 1;
  uint32_t *next_start = column_starts + cell_count + 1;
  byte_starts[0] = column_starts[0] = 0;
  for (size_t cell = 0; cell < cell_count; cell++) {
    byte_starts[cell + 1] = byte_starts[cell] + cells[cell * REN_TEXT_CELL_BYTES];
    column_starts[cell + 1] = column_starts[cell] + cells[cell * REN_TEXT_CELL_BYTES + 1];
    next_start[cell] = 0;
  }

  g_text_frame_stats.render_shaped_runs++;
  ShapedRunCacheEntry run = font_get_shaped_run(*buffer, font, text, len, TEXT_STATS_RENDER);

  /* Mark each cell that begins a cluster, then link every cell to the next
     such cell. A cluster spans the cells up to the next cluster's cell. */
  for (unsigned int i = 0; i < run.glyph_count; i++) {
    uint32_t cluster = run.glyph_infos[i].cluster;
    size_t low = 0, high = cell_count;
    while (high - low > 1) {
      size_t middle = (low + high) / 2;
      if (byte_starts[middle] <= cluster) low = middle;
      else high = middle;
    }
    next_start[low] = 1;
  }
  uint32_t following = (uint32_t)cell_count;
  for (size_t cell = cell_count; cell-- > 0;) {
    bool starts_cluster = next_start[cell] != 0;
    next_start[cell] = following;
    if (starts_cluster) following = (uint32_t)cell;
  }

  unsigned int first = 0;
  while (first < run.glyph_count) {
    uint32_t cluster = run.glyph_infos[first].cluster;
    unsigned int end = first + 1;
    while (end < run.glyph_count && run.glyph_infos[end].cluster == cluster) end++;
    size_t low = 0, high = cell_count;
    while (high - low > 1) {
      size_t middle = (low + high) / 2;
      if (byte_starts[middle] <= cluster) low = middle;
      else high = middle;
    }
    uint32_t last = next_start[low];
    double span_x = origin_x + column_starts[low] * cell_width;
    double span = (column_starts[last] - column_starts[low]) * cell_width;
    draw_shaped_glyphs_in_span(
      ctx, fonts, font, run.glyph_infos, run.glyph_positions,
      first, end, span_x, span, y
    );
    first = end;
  }

  if (storage != stack_storage) SDL_free(storage);
}

static double draw_text_cells(
  DrawGlyphContext *ctx, RenFont **fonts, const char *text, size_t len,
  const uint8_t *cells, size_t cell_count, double origin_x, double cell_width,
  double y
) {
  (void)len;
  hb_buffer_t *hb_buffer = NULL;
  double clip_break_x = ctx->clip_end_x
    + ren_font_group_get_size(fonts) * ctx->surface_scale_x * ctx->output_scale * 4.0;
  size_t offset = 0;
  int column = 0;
  size_t cell = 0;
  while (cell < cell_count) {
    double cell_x = origin_x + column * cell_width;
    if (cell_x >= clip_break_x) {
      g_text_frame_stats.render_chars_after_clip += cell_count - cell;
      break;
    }
    const char *cell_text = text + offset;
    size_t cell_len = cells[cell * REN_TEXT_CELL_BYTES];
    int cell_columns = cells[cell * REN_TEXT_CELL_BYTES + 1];

    unsigned int codepoint, glyph_id = 0;
    utf8_to_codepoint_bounded(cell_text, cell_text + cell_len, &codepoint);
    RenFont *font = font_group_find_font(fonts, codepoint, &glyph_id);
    size_t segment_end = cell + 1;
    size_t segment_bytes = cell_len;
    int segment_columns = cell_columns;
    if (font->ligatures && font->hb_font
        && text_cell_joins_segment(fonts, font, cell_text, cell_text + cell_len)) {
      while (segment_end < cell_count) {
        const char *next_text = text + offset + segment_bytes;
        size_t next_len = cells[segment_end * REN_TEXT_CELL_BYTES];
        if (!text_cell_joins_segment(fonts, font, next_text, next_text + next_len))
          break;
        segment_bytes += next_len;
        segment_columns += cells[segment_end * REN_TEXT_CELL_BYTES + 1];
        segment_end++;
      }
    }

    if (segment_end - cell > 1) {
      draw_text_cell_segment(
        ctx, fonts, font, &hb_buffer, cell_text,
        cells + cell * REN_TEXT_CELL_BYTES, segment_end - cell,
        cell_x, cell_width, y
      );
    } else {
      draw_text_cell(
        ctx, fonts, &hb_buffer, cell_text, cell_len,
        cell_x, cell_columns * cell_width, y
      );
    }
    offset += segment_bytes;
    column += segment_columns;
    cell = segment_end;
  }
  if (hb_buffer)
    hb_buffer_destroy(hb_buffer);
  return origin_x + column * cell_width;
}

double ren_draw_text_cells_transformed(
  RenSurface *rs, RenFont **fonts, const char *text, size_t len,
  const uint8_t *cells, size_t cell_count, float x, float y, float cell_width,
  RenColor color, RenTransform transform
) {
  g_text_frame_stats.render_calls++;
  g_text_frame_stats.render_bytes += len;
  int transformed_alpha = lroundf(color.a * transform.opacity);
  color.a = (uint8_t)(transformed_alpha < 0 ? 0
    : (transformed_alpha > 255 ? 255 : transformed_alpha));
  SDL_Surface *surface = rs->surface;
  SDL_Rect clip;
  SDL_GetSurfaceClipRect(surface, &clip);

  const float surface_scale_x = rs->scale_x, surface_scale_y = rs->scale_y;
  float output_scale = transform.scale > 0.0f ? transform.scale : 1.0f;
  double origin_x = (transform.offset_x + x * output_scale) * surface_scale_x;
  double pixel_y = (transform.offset_y + y * output_scale) * surface_scale_y;
  DrawGlyphContext draw_context = {
    .rs = rs,
    .surface = surface,
    .clip = clip,
    .destination_pixels = surface->pixels,
    .clip_end_x = clip.x + clip.w,
    .clip_end_y = clip.y + clip.h,
    .surface_scale_x = surface_scale_x,
    .surface_scale_y = surface_scale_y,
    .output_scale = output_scale,
    .color = color
  };
  double end_x = draw_text_cells(
    &draw_context, fonts, text, len, cells, cell_count, origin_x,
    cell_width * output_scale * surface_scale_x, pixel_y
  );
  bool underline = fonts[0]->style & FONT_STYLE_UNDERLINE;
  bool strikethrough = fonts[0]->style & FONT_STYLE_STRIKETHROUGH;
  if (underline || strikethrough)
    draw_font_decoration(rs, fonts[0], origin_x, end_x, pixel_y, surface_scale_x, surface_scale_y, output_scale, color, underline, strikethrough);
  return x + (end_x - origin_x) / (surface_scale_x * output_scale);
}

bool ren_draw_text_cells_d3d11(
  SDL_Window *window, RenRect clip, RenFont **fonts, const char *text,
  size_t len, const uint8_t *cells, size_t cell_count, float x, float y,
  float cell_width, RenColor color
) {
  if (!window || !fonts || !fonts[0]) return false;
  g_text_frame_stats.render_calls++;
  g_text_frame_stats.render_bytes += len;
  DrawGlyphContext draw_context = {
    .clip = { (int)clip.x, (int)clip.y, (int)clip.width, (int)clip.height },
    .clip_end_x = (int)(clip.x + clip.width),
    .clip_end_y = (int)(clip.y + clip.height),
    .surface_scale_x = 1.0f,
    .surface_scale_y = 1.0f,
    .output_scale = 1.0f,
    .color = color,
    .d3d11 = true,
    .d3d11_window = window,
    .d3d11_clip = clip,
  };
  draw_text_cells(&draw_context, fonts, text, len, cells, cell_count, x, cell_width, y);
  return !draw_context.d3d11_failed;
}

int ren_poly_cbox(RenPoint *points, int npoints, RenRect *cbox) {
  if (npoints > MAX_POLY_POINTS) return -1;
  if (npoints == 0) { memset(cbox, 0, sizeof(RenRect)); return 0; }
  // the control box is just the min and max of all points,
  // because the highest point of a curve can't go higher than the control point
  RenPoint *end = points + npoints;
  int xmin, ymin, xmax, ymax;
  xmin = xmax = points->x; ymin = ymax = points->y;
  points++;
  for (; points < end; points++) {
    if (points->x < xmin) xmin = points->x;
    if (points->x > xmax) xmax = points->x;
    if (points->y < ymin) ymin = points->y;
    if (points->y > ymax) ymax = points->y;
  }
  cbox->x = xmin; cbox->y = ymin;
  cbox->width = xmax - xmin; cbox->height = ymax - ymin;
  return 0;
}

void raster_span(int y, int count, const FT_Span *spans, void *user) {
  RenPolyParams *param = (RenPolyParams *) user;
  if (y < param->clip.y || y >= param->clip.y + param->clip.h) return;
  for (int i = 0; i < count; i++) {
    SDL_Rect actual, span = { .x = spans[i].x, .y = y, .w = spans[i].len, .h = 1 };
    if (span.x > param->clip.x + param->clip.w) break;
    if (!SDL_GetRectIntersection(&param->clip, &span, &actual)) continue;
    if (param->window) {
      RenColor color = param->color;
      color.a = (color.a * spans[i].coverage + 127) / 255;
      RenRect rect = { actual.x, actual.y, actual.w, actual.h };
      if (!anvil_d3d11_push_rect(param->window, rect, rect, color)) {
        param->failed = true;
        return;
      }
      continue;
    }
    *((uint32_t *) draw_rect_surface->pixels) = SDL_MapRGBA(
      SDL_GetPixelFormatDetails(draw_rect_surface->format),
      SDL_GetSurfacePalette(draw_rect_surface),
      param->color.r, param->color.g, param->color.b,
      (param->color.a * spans[i].coverage + 127) / 255
    );
    SDL_BlitSurfaceScaled(draw_rect_surface, NULL, param->surface, &actual, SDL_SCALEMODE_LINEAR);
  }
}

typedef struct { double x, y; } PolyVertex;

// FreeType's gray rasterizer multiplies subpixel deltas in a C long, which is
// 32 bits on Windows. An edge longer than about 32768 pixels overflows it and
// the rasterizer never finishes. Polygons that reach this far past the clip
// are clipped to it first.
#define POLY_SAFE_MARGIN 8192.0

// Keeps the part of a straight-edged polygon on the inner side of one clip edge.
// The output has at most twice as many vertices as the input.
static int clip_poly_edge(const PolyVertex *in, int n, PolyVertex *out,
                          bool vertical, double limit, bool keep_greater) {
  int count = 0;
  for (int i = 0; i < n; i++) {
    PolyVertex a = in[i], b = in[(i + 1) % n];
    double da = (vertical ? a.y : a.x) - limit;
    double db = (vertical ? b.y : b.x) - limit;
    if (!keep_greater) { da = -da; db = -db; }
    if (da >= 0) out[count++] = a;
    if ((da >= 0) != (db >= 0)) {
      double t = da / (da - db);
      out[count++] = (PolyVertex) { a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t };
    }
  }
  return count;
}

static bool render_poly_spans(RenPoint *points, unsigned short npoints,
                             float scale_x, float scale_y, RenPolyParams *params) {
  FT_Outline outline;
  if (npoints == 0) return true;
  if (npoints > MAX_POLY_POINTS) return false;
  double min_x = params->clip.x, min_y = params->clip.y;
  double max_x = min_x + params->clip.w, max_y = min_y + params->clip.h;
  double box_x1 = INFINITY, box_y1 = INFINITY, box_x2 = -INFINITY, box_y2 = -INFINITY;
  bool straight = true;
  for (int i = 0; i < npoints; i++) {
    double x = points[i].x * scale_x, y = points[i].y * scale_y;
    box_x1 = fmin(box_x1, x); box_x2 = fmax(box_x2, x);
    box_y1 = fmin(box_y1, y); box_y2 = fmax(box_y2, y);
    if (points[i].tag != POLY_NORMAL) straight = false;
  }
  // Curves stay inside their control points, so this box bounds the whole shape.
  if (box_x2 < min_x || box_x1 > max_x || box_y2 < min_y || box_y1 > max_y) return true;

  PolyVertex *clipped = NULL;
  int count = npoints;
  if (box_x1 < min_x - POLY_SAFE_MARGIN || box_x2 > max_x + POLY_SAFE_MARGIN
      || box_y1 < min_y - POLY_SAFE_MARGIN || box_y2 > max_y + POLY_SAFE_MARGIN) {
    // Curve control points cannot be clipped like vertices. No Anvil curve reaches this far.
    if (!straight) return true;
    // Four passes can each double the vertex count.
    clipped = malloc(sizeof(PolyVertex) * (size_t) npoints * 32);
    if (!clipped) return false;
    PolyVertex *a = clipped, *b = clipped + (size_t) npoints * 16;
    for (int i = 0; i < npoints; i++) a[i] = (PolyVertex) { points[i].x * scale_x, points[i].y * scale_y };
    // One pixel outside the clip keeps antialiased coverage on its edges unchanged.
    count = clip_poly_edge(a, count, b, false, min_x - 1, true);
    count = clip_poly_edge(b, count, a, false, max_x + 1, false);
    count = clip_poly_edge(a, count, b, true, min_y - 1, true);
    count = clip_poly_edge(b, count, a, true, max_y + 1, false);
    if (count < 3 || count > MAX_POLY_POINTS) { free(clipped); return true; }
  }
  if (FT_Outline_New(library, count, 1, &outline) != 0) { free(clipped); return false; }
  for (int i = 0; i < count; i++) {
    // this is undocumented, but freetype seems to expect 26.6 fixed point numbers
    if (clipped) {
      outline.points[i].x = (FT_Pos) lround(clipped[i].x * 64);
      outline.points[i].y = (FT_Pos) lround(clipped[i].y * 64);
      outline.tags[i] = POLY_NORMAL;
    } else {
      outline.points[i].x = points[i].x * scale_x * 64;
      outline.points[i].y = points[i].y * scale_y * 64;
      outline.tags[i] = points[i].tag;
    }
  }
  free(clipped);
  outline.contours[0] = count - 1;
  FT_Error error = FT_Outline_Render(library, &outline, &(FT_Raster_Params) {
    .target = NULL,
    .flags = FT_RASTER_FLAG_AA | FT_RASTER_FLAG_DIRECT | FT_RASTER_FLAG_CLIP,
    .clip_box = { params->clip.x, params->clip.y,
                  params->clip.x + params->clip.w, params->clip.y + params->clip.h },
    .gray_spans = &raster_span,
    .user = params,
  });
  FT_Outline_Done(library, &outline);
  return error == 0 && !params->failed;
}

bool ren_draw_poly_commands(SDL_Window *window, RenPoint *points,
                            unsigned short npoints, RenRect clip, RenColor color) {
  if (color.a == 0 || clip.width <= 0 || clip.height <= 0) return true;
  RenPolyParams params = {
    .window = window, .color = color,
    .clip = { clip.x, clip.y, clip.width, clip.height },
  };
  return render_poly_spans(points, npoints, 1, 1, &params);
}

void ren_draw_poly(RenSurface *rs, RenPoint *points, unsigned short npoints, RenColor color) {
  RenPolyParams params = { .color = color, .surface = rs->surface };
  SDL_GetSurfaceClipRect(rs->surface, &params.clip);
  render_poly_spans(points, npoints, rs->scale_x, rs->scale_y, &params);
}

static size_t shaped_run_get_advances(
  hb_buffer_t *buffer, RenFont *font, const char *text, size_t len,
  uint32_t source_offset, double *width, uint32_t *byte_offsets, double *advances
) {
  ShapedRunCacheEntry run = font_get_shaped_run(buffer, font, text, len, TEXT_STATS_WIDTH);
  double run_width = run.width;
  unsigned int glyph_count = run.glyph_count;
  const hb_glyph_info_t *infos = run.glyph_infos;
  const hb_glyph_position_t *positions = run.glyph_positions;

  size_t count = 0;
  const char *cursor = text;
  while (cursor < text + len) {
    byte_offsets[count] = source_offset + (uint32_t)(cursor - text);
    advances[count++] = NAN;
    unsigned int codepoint;
    cursor = utf8_to_codepoint(cursor, text + len, &codepoint);
  }
  byte_offsets[count] = source_offset + (uint32_t)len;
  advances[count] = 0;
  for (unsigned int i = 0; i < glyph_count; i++) {
    uint32_t cluster = source_offset + infos[i].cluster;
    size_t low = 0, high = count;
    while (low + 1 < high) {
      size_t mid = low + (high - low) / 2;
      if (byte_offsets[mid] <= cluster) low = mid;
      else high = mid;
    }
    if (isnan(advances[low])) advances[low] = 0;
    advances[low] += hb_position_to_font_pixels(font, positions[i].x_advance);
  }

  // Keep every UTF-8 boundary addressable, including characters inside ligatures.
  double pen = *width;
  for (size_t first = 0; first < count;) {
    size_t next = first + 1;
    while (next < count && isnan(advances[next])) next++;
    double cluster_width = isnan(advances[first]) ? 0 : advances[first];
    for (size_t i = first; i < next; i++)
      advances[i] = pen + cluster_width * (double)(i - first) / (next - first);
    pen += cluster_width;
    first = next;
  }
  *width += run_width;
  advances[count] = *width;
  return count;
}

size_t ren_font_group_get_advances(
  RenFont **fonts, const char *text, size_t len, RenTab tab,
  uint32_t *byte_offsets, double *advances
) {
  if (!byte_offsets || !advances) return 0;
  font_group_prepare_text_resolve_cache(fonts);
  g_text_frame_stats.width_calls++;
  g_text_frame_stats.width_bytes += len;
  size_t count = 1;
  double width = 0;
  const char *start = text;
  const char *end = text + len;
  byte_offsets[0] = 0;
  advances[0] = 0;

  // Use the same shaped runs and fallback glyphs as ren_font_group_get_width.
  while (text < end) {
    unsigned int codepoint;
    const char *char_start = text;
    text = utf8_to_codepoint(text, end, &codepoint);
    bool whitespace = is_whitespace(codepoint);
    unsigned int glyph_id = font_get_glyph_id(fonts[0], codepoint);
    RenFont *font = fonts[0];
    if (!glyph_id && !whitespace)
      font = font_group_resolve_text_font(fonts, codepoint, &glyph_id);
    if (!whitespace && font && font->ligatures && font->hb_font && glyph_id) {
      const char *run_end = next_shaped_run(fonts, text, end, font, TEXT_STATS_WIDTH);
      g_text_frame_stats.width_shape_probe_bytes += (uint64_t)(run_end - char_start);
      if (text_needs_shaping(char_start, run_end)) {
        g_text_frame_stats.width_shaped_runs++;
        hb_buffer_t *hb_buffer = renderer_scratch_hb_buffer();
        if (hb_buffer) {
          size_t added = shaped_run_get_advances(
            hb_buffer, font, char_start, run_end - char_start,
            (uint32_t)(char_start - start), &width,
            byte_offsets + count - 1, advances + count - 1
          );
          count += added;
          g_text_frame_stats.width_chars += added;
          text = run_end;
          continue;
        }
      } else {
        g_text_frame_stats.width_unshaped_runs++;
        const char *p = char_start;
        while (p < run_end) {
          unsigned int cp;
          p = utf8_to_codepoint(p, run_end, &cp);
          unsigned int gid = font_get_glyph_id(font, cp);
          GlyphMetric *metric = NULL;
          font_get_glyph_by_id(font, gid, 0, NULL, &metric);
          if ((!metric || !metric->flags) && cp != 0x25A1)
            font_group_get_glyph(fonts, 0x25A1, 0, NULL, &metric);
          width += font_get_xadvance(fonts[0], cp, metric, width, tab);
          byte_offsets[count] = (uint32_t)(p - start);
          advances[count] = width;
          count++;
          g_text_frame_stats.width_chars++;
        }
        text = run_end;
        continue;
      }
    }
    GlyphMetric *metric = NULL;
    font_get_glyph_by_id(font, glyph_id, 0, NULL, &metric);
    if ((!metric || !metric->flags) && codepoint != 0x25A1 && !whitespace)
      font_group_get_glyph(fonts, 0x25A1, 0, NULL, &metric);
    width += font_get_xadvance(fonts[0], codepoint, metric, width, tab);
    byte_offsets[count] = (uint32_t)(text - start);
    advances[count] = width;
    count++;
    g_text_frame_stats.width_chars++;
  }
#ifdef ANVIL_USE_SDL_RENDERER
  for (size_t i = 0; i < count; i++) advances[i] /= fonts[0]->scale;
#endif
  return count;
}

static void font_group_prepare_text_resolve_cache(RenFont **fonts) {
  TextFontResolveCache *cache = &fonts[0]->text_resolve_cache;
  bool current = true;
  for (int index = 0; index < FONT_FALLBACK_MAX; index++) {
    RenFont *font = fonts[index];
    uint64_t instance_id = font ? font->instance_id : 0;
    uint32_t generation = font ? font->generation : 0;
    if (cache->font_ids[index] != instance_id
      || cache->font_generations[index] != generation) {
      current = false;
      break;
    }
  }
  if (current) return;

  for (int row = 0; row < CHARMAP_ROW; row++) {
    if (cache->rows[row])
      memset(cache->rows[row], 0, CHARMAP_COL * sizeof(*cache->rows[row]));
  }
  for (int index = 0; index < FONT_FALLBACK_MAX; index++) {
    RenFont *font = fonts[index];
    cache->font_ids[index] = font ? font->instance_id : 0;
    cache->font_generations[index] = font ? font->generation : 0;
  }
}

static RenFont *font_group_resolve_text_font(
  RenFont **fonts, unsigned int codepoint, unsigned int *glyph_id
) {
  if (codepoint > MAX_UNICODE) {
    RenFont *font = fonts[0];
    for (int index = 1; index < FONT_FALLBACK_MAX && fonts[index]; index++)
      font = fonts[index];
    *glyph_id = 0;
    return font;
  }
  TextFontResolveCache *cache = &fonts[0]->text_resolve_cache;
  unsigned int row = codepoint / CHARMAP_COL;
  unsigned int col = codepoint - row * CHARMAP_COL;
  if (!cache->rows[row])
    cache->rows[row] = check_alloc(SDL_calloc(CHARMAP_COL, sizeof(uint8_t)));

  uint8_t cached_index = cache->rows[row][col];
  int font_index;
  if (cached_index) {
    font_index = cached_index - 1;
  } else {
    font_index = 0;
    for (int index = 1; index < FONT_FALLBACK_MAX && fonts[index]; index++) {
      font_index = index;
      if (font_get_glyph_id(fonts[index], codepoint)) break;
    }
    cache->rows[row][col] = (uint8_t)(font_index + 1);
  }

  RenFont *font = fonts[font_index];
  *glyph_id = font_get_glyph_id(font, codepoint);
  return font;
}

static double font_group_get_standalone_advance(
  RenFont **fonts, const char *text, size_t len, unsigned int codepoint,
  hb_buffer_t **hb_buffer
) {
  bool whitespace = is_whitespace(codepoint);
  unsigned int glyph_id = font_get_glyph_id(fonts[0], codepoint);
  RenFont *font = fonts[0];
  if (!glyph_id && !whitespace)
    font = font_group_resolve_text_font(fonts, codepoint, &glyph_id);
  double advance = 0;

  /* Plain line wrapping historically measured each non-ASCII character with
   * font:get_width(character). Preserve that standalone shaping behavior: it
   * matters for combining marks whose nominal glyph advance may be nonzero
   * even though HarfBuzz positions the standalone mark with zero advance. */
  bool needs_shaping = !is_whitespace(codepoint)
    && font && font->ligatures && font->hb_font && glyph_id
    && text_needs_shaping(text, text + len);
  if (needs_shaping) {
    if (!*hb_buffer) *hb_buffer = hb_buffer_create();
    if (*hb_buffer) {
      int unused_x_offset = 0;
      bool ignore_x_offset = true;
      g_text_frame_stats.width_shaped_runs++;
      g_text_frame_stats.width_shape_probe_bytes += len;
      advance = shaped_run_get_width(
        *hb_buffer, font, text, len, &unused_x_offset, &ignore_x_offset
      );
#ifdef ANVIL_USE_SDL_RENDERER
      advance /= fonts[0]->scale;
#endif
      return advance;
    }
  }

  GlyphMetric *metric = NULL;
  RenTab fixed_tab = { .offset = NAN };
  font_get_glyph_by_id(font, glyph_id, 0, NULL, &metric);
  if ((!metric || !metric->flags) && codepoint != 0x25A1 && !whitespace)
    font_group_get_glyph(fonts, 0x25A1, 0, NULL, &metric);
  advance = font_get_xadvance(fonts[0], codepoint, metric, 0, fixed_tab);
#ifdef ANVIL_USE_SDL_RENDERER
  advance /= fonts[0]->scale;
#endif
  return advance;
}

static bool ascii_letter(unsigned char byte) {
  return (byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z');
}

static bool ascii_digit(unsigned char byte) {
  return byte >= '0' && byte <= '9';
}

bool ren_text_wrap_opportunity_after(
  unsigned int codepoint, int previous_byte, int next_byte
) {
  switch (codepoint) {
    case ' ':
    case ',': case ';':
    case '(': case '[': case '{':
    case '/': case '\\': case ':':
      return true;
    case '.':
      if (next_byte == '.') return false;
      return !(previous_byte >= 0 && next_byte >= 0
        && ascii_digit((unsigned char)previous_byte)
        && ascii_digit((unsigned char)next_byte));
    case '-':
      return previous_byte >= 0 && next_byte >= 0
        && ascii_letter((unsigned char)previous_byte)
        && ascii_letter((unsigned char)next_byte);
    default:
      return false;
  }
}

void ren_font_group_wrap_text(
  RenFont **fonts, const char *text, size_t text_len, size_t start, size_t end,
  const RenTextWrapOptions *options, RenTextWrapEmit emit, void *userdata
) {
  if (!fonts || !fonts[0] || !text || !options || !emit) return;
  font_group_prepare_text_resolve_cache(fonts);

  if (start > text_len) start = text_len;
  if (end > text_len) end = text_len;
  while (start > 0 && start < text_len
    && (((unsigned char)text[start] & 0xc0) == 0x80))
    start--;
  while (end > 0 && end < text_len
    && (((unsigned char)text[end] & 0xc0) == 0x80))
    end--;
  if (end < start) end = start;

  const char *range_start = text + start;
  const char *range_end = text + end;
  const char *cursor = range_start;
  const char *row_start = range_start;
  size_t last_opportunity = SIZE_MAX;
  double last_opportunity_width = 0;
  double row_width = options->first_leading;
  hb_buffer_t *hb_buffer = NULL;

  g_text_frame_stats.width_calls++;
  g_text_frame_stats.width_bytes += end - start;
  emit(start, userdata);

  while (cursor < range_end) {
    const char *char_start = cursor;
    unsigned int codepoint;
    cursor = utf8_to_codepoint_bounded(cursor, range_end, &codepoint);

    double advance;
    if (codepoint == '\t' && !isnan(options->tab_advance)) {
      advance = options->tab_advance;
    } else if (codepoint <= 0x7f && !isnan(options->ascii_advance)) {
      advance = options->ascii_advance;
    } else {
      advance = font_group_get_standalone_advance(
        fonts, char_start, (size_t)(cursor - char_start), codepoint, &hb_buffer
      );
    }
    g_text_frame_stats.width_chars++;
    row_width += advance;

    if (options->width > 0
      && row_width > options->width
      && char_start > row_start) {
      if (options->word_mode && last_opportunity != SIZE_MAX) {
        emit(last_opportunity, userdata);
        row_start = text + last_opportunity;
        /* `row_width - last_opportunity_width` already contains the current
         * character. Do not add its advance a second time. */
        row_width = options->continuation_leading
          + (row_width - last_opportunity_width);
      } else {
        emit((size_t)(char_start - text), userdata);
        row_start = char_start;
        row_width = options->continuation_leading + advance;
      }
      last_opportunity = SIZE_MAX;
    } else if (options->word_mode && ren_text_wrap_opportunity_after(
      codepoint,
      char_start > text ? (unsigned char)char_start[-1] : -1,
      cursor < text + text_len ? (unsigned char)*cursor : -1
    )) {
      last_opportunity = (size_t)(cursor - text);
      last_opportunity_width = row_width;
    }
  }
  if (hb_buffer) hb_buffer_destroy(hb_buffer);
}

static float shape_distance(float px, float py, float cx, float cy, float half_w, float half_h, float radius,
                            float stroke) {
  float qx = fabsf(px - cx) - (half_w - radius);
  float qy = fabsf(py - cy) - (half_h - radius);
  float ox = qx > 0.0f ? qx : 0.0f, oy = qy > 0.0f ? qy : 0.0f;
  float inside = qx > qy ? qx : qy;
  float d = sqrtf(ox * ox + oy * oy) + (inside < 0.0f ? inside : 0.0f) - radius;
  /* An outline is the band of the given width inside the edge. */
  return stroke > 0.0f ? fabsf(d + stroke * 0.5f) - stroke * 0.5f : d;
}

static float shape_coverage(float distance, float edge) {
  float t = (distance + edge) / (2.0f * edge);
  if (t <= 0.0f) return 1.0f;
  if (t >= 1.0f) return 0.0f;
  return 1.0f - t * t * (3.0f - 2.0f * t);
}

static void fill_surface_span(SDL_Surface *surface, int x, int y, int w, RenColor color) {
  if (w <= 0 || color.a == 0) return;
  SDL_Rect span = { x, y, w, 1 };
  if (color.a == 0xff) {
    SDL_FillSurfaceRect(surface, &span, SDL_MapSurfaceRGBA(surface, color.r, color.g, color.b, color.a));
    return;
  }
  /* The 1x1 surface stretches over the span, as in ren_draw_rect. */
  *((uint32_t *)draw_rect_surface->pixels) = SDL_MapSurfaceRGBA(draw_rect_surface, color.r, color.g, color.b, color.a);
  SDL_BlitSurfaceScaled(draw_rect_surface, NULL, surface, &span, SDL_SCALEMODE_NEAREST);
}

/* The software form of the D3D11 shape: a vertical gradient, and an edge that fades over `softness`
   pixels on each side of the outline. The same distance and smoothstep give the same coverage. */
static void draw_shape(RenSurface *rs, RenRect rect, float radius, RenColor top, RenColor bottom, float softness,
                       float stroke) {
  SDL_Surface *surface = rs->surface;
  float scale = rs->scale_x;
  float x0 = rect.x * rs->scale_x, y0 = rect.y * rs->scale_y;
  float w = rect.width * rs->scale_x, h = rect.height * rs->scale_y;
  float half_w = w * 0.5f, half_h = h * 0.5f, cx = x0 + half_w, cy = y0 + half_h;
  radius *= scale;
  softness *= scale;
  stroke *= scale;
  if (radius > half_w) radius = half_w;
  if (radius > half_h) radius = half_h;
  if (radius < 0.0f) radius = 0.0f;
  float min_edge = stroke > 0.0f ? 0.5f : 0.75f;
  float edge = softness > min_edge ? softness : min_edge;
  int reach = (int)ceilf(edge) + 1;
  SDL_Rect clip, area = { (int)floorf(x0) - reach, (int)floorf(y0) - reach,
                          (int)ceilf(w) + 2 * reach, (int)ceilf(h) + 2 * reach };
  SDL_GetSurfaceClipRect(surface, &clip);
  if (!SDL_GetRectIntersection(&clip, &area, &area)) return;
  for (int py = area.y; py < area.y + area.h; py++) {
    float fy = py + 0.5f;
    float t = h > 0.0f ? (fy - y0) / h : 0.0f;
    t = t < 0.0f ? 0.0f : (t > 1.0f ? 1.0f : t);
    float alpha = top.a + (bottom.a - top.a) * t;
    if (alpha <= 0.0f) continue;
    /* Mix the premultiplied colors, as the shader does. */
    float r = (top.r * top.a + (bottom.r * bottom.a - top.r * top.a) * t) / alpha;
    float g = (top.g * top.a + (bottom.g * bottom.a - top.g * top.a) * t) / alpha;
    float b = (top.b * top.a + (bottom.b * bottom.a - top.b * top.a) * t) / alpha;
    RenColor row = { .r = (uint8_t)lroundf(r), .g = (uint8_t)lroundf(g), .b = (uint8_t)lroundf(b),
                     .a = (uint8_t)lroundf(alpha) };
    for (int px = area.x; px < area.x + area.w;) {
      float d = shape_distance(px + 0.5f, fy, cx, cy, half_w, half_h, radius, stroke);
      if (d <= -edge) {
        int end = px + 1;
        while (end < area.x + area.w && shape_distance(end + 0.5f, fy, cx, cy, half_w, half_h, radius, stroke) <= -edge) end++;
        fill_surface_span(surface, px, py, end - px, row);
        px = end;
        continue;
      }
      float coverage = shape_coverage(d, edge);
      int a = (int)lroundf(alpha * coverage);
      if (a > 0) {
        Uint8 dr, dg, db, da;
        if (SDL_ReadSurfacePixel(surface, px, py, &dr, &dg, &db, &da)) {
          /* Blend as SDL's blend mode does for the spans, so a clear canvas also takes the edge's alpha. */
          int ia = 255 - a;
          SDL_WriteSurfacePixel(surface, px, py,
            (Uint8)((row.r * a + dr * ia + 127) / 255), (Uint8)((row.g * a + dg * ia + 127) / 255),
            (Uint8)((row.b * a + db * ia + 127) / 255), (Uint8)(a + (da * ia + 127) / 255));
        }
      }
      px++;
    }
  }
}

void ren_draw_rounded_rect(RenSurface *rs, RenRect rect, float radius, RenColor color, RenColor bottom_color, float softness,
                           float stroke) {
  if (rect.width <= 0 || rect.height <= 0 || (color.a == 0 && bottom_color.a == 0)) return;
  if (softness > 0.0f || stroke > 0.0f || memcmp(&color, &bottom_color, sizeof(color)) != 0) {
    draw_shape(rs, rect, radius, color, bottom_color, softness, stroke);
    return;
  }

  int r = (int)roundf(radius);
  int max_radius = (int)(rect.width < rect.height ? rect.width : rect.height) / 2;
  if (r > max_radius) r = max_radius;
  if (r <= 0) {
    ren_draw_rect(rs, rect, color, false);
    return;
  }

  int x = (int)rect.x;
  int y = (int)rect.y;
  int right = (int)(rect.x + rect.width);
  int bottom = (int)(rect.y + rect.height);
  int k = (int)roundf((float)r * 0.55228475f);
  RenPoint points[] = {
    { x + r, y, POLY_NORMAL },
    { right - r, y, POLY_NORMAL },
    { right - r + k, y, POLY_CONTROL_CUBIC },
    { right, y + r - k, POLY_CONTROL_CUBIC },
    { right, y + r, POLY_NORMAL },
    { right, bottom - r, POLY_NORMAL },
    { right, bottom - r + k, POLY_CONTROL_CUBIC },
    { right - r + k, bottom, POLY_CONTROL_CUBIC },
    { right - r, bottom, POLY_NORMAL },
    { x + r, bottom, POLY_NORMAL },
    { x + r - k, bottom, POLY_CONTROL_CUBIC },
    { x, bottom - r + k, POLY_CONTROL_CUBIC },
    { x, bottom - r, POLY_NORMAL },
    { x, y + r, POLY_NORMAL },
    { x, y + r - k, POLY_CONTROL_CUBIC },
    { x + r - k, y, POLY_CONTROL_CUBIC },
  };
  ren_draw_poly(rs, points, (unsigned short)(sizeof(points) / sizeof(points[0])), color);
}

/******************* Rectangles **********************/
static inline RenColor blend_pixel(RenColor dst, RenColor src) {
  int ia = 0xff - src.a;
  dst.r = ((src.r * src.a) + (dst.r * ia)) >> 8;
  dst.g = ((src.g * src.a) + (dst.g * ia)) >> 8;
  dst.b = ((src.b * src.a) + (dst.b * ia)) >> 8;
  return dst;
}

void ren_draw_rect(RenSurface *rs, RenRect rect, RenColor color, bool replace) {
  if (color.a == 0 && !replace) { return; }

  SDL_Surface *surface = rs->surface;
  const float surface_scale_x = rs->scale_x;
  const float surface_scale_y = rs->scale_y;

  SDL_Rect dest_rect = { rect.x * surface_scale_x,
                         rect.y * surface_scale_y,
                         rect.width * surface_scale_x,
                         rect.height * surface_scale_y };

  if (color.a == 0xff || replace) {
    uint32_t translated = SDL_MapSurfaceRGBA(surface, color.r, color.g, color.b, color.a);
    SDL_FillSurfaceRect(surface, &dest_rect, translated);
  } else {
    // Seems like SDL doesn't handle clipping as we expect when using
    // scaled blitting, so we "clip" manually.
    SDL_Rect clip;
    SDL_GetSurfaceClipRect(surface, &clip);
    if (!SDL_GetRectIntersection(&clip, &dest_rect, &dest_rect)) return;

    uint32_t *pixel = (uint32_t *)draw_rect_surface->pixels;
    *pixel = SDL_MapSurfaceRGBA(draw_rect_surface, color.r, color.g, color.b, color.a);
    SDL_BlitSurfaceScaled(draw_rect_surface, NULL, surface, &dest_rect, SDL_SCALEMODE_LINEAR);
  }
}

/******************* Canvases **********************/

void ren_draw_canvas(RenSurface *rs, SDL_Surface *surface, int x, int y) {
  SDL_Rect dst_pos = {.x = x, .y = y, .w = 0, .h = 0};
  SDL_BlitSurface(surface, NULL, rs->surface, &dst_pos);
}

void ren_draw_canvas_scaled(RenSurface *rs, SDL_Surface *surface, RenRect rect, RenColor color) {
  image_scale_blit(surface, rs->surface, rect.x * rs->scale_x, rect.y * rs->scale_y,
                   rect.width * rs->scale_x, rect.height * rs->scale_y,
                   (SDL_Color){ color.r, color.g, color.b, color.a });
}

/******************** Pixels ***********************/

void ren_draw_pixels(RenSurface *rs, RenRect rect, const char* bytes, size_t len) {
  SDL_Rect dst_pos = { .x = rect.x, .y = rect.y, .w = 0, .h = 0 };
  const SDL_PixelFormatDetails *details = SDL_GetPixelFormatDetails(SDL_PIXELFORMAT_RGBA32);
  int pitch = ((int)(details->bits_per_pixel+0.5)/8) * rect.width;

  // Dropping const on bytes here is likely fine, as we won't be changing it
  // and the surface will be destroyed by the end of this function
  SDL_Surface *src = SDL_CreateSurfaceFrom(
    rect.width, rect.height, SDL_PIXELFORMAT_RGBA32, (void *) bytes, pitch
  );
  SDL_SetSurfaceBlendMode(src, SDL_BLENDMODE_NONE);
  SDL_BlitSurface(src, NULL, rs->surface, &dst_pos);
  SDL_DestroySurface(src);
}


/*************** Window Management ****************/
static void ren_add_window(RenWindow *window_renderer) {
  window_count += 1;
  window_list = SDL_realloc(window_list, window_count * sizeof(RenWindow*));
  window_list[window_count-1] = window_renderer;
}

static void ren_remove_window(RenWindow *window_renderer) {
  for (size_t i = 0; i < window_count; ++i) {
    if (window_list[i] == window_renderer) {
      window_count -= 1;
      memmove(&window_list[i], &window_list[i+1], (window_count - i) * sizeof(RenWindow*));
      return;
    }
  }
}

int video_init(void) {
  static int ren_inited = 0;
  if (!ren_inited) {
    if (!SDL_WasInit(SDL_INIT_VIDEO) && !SDL_InitSubSystem(SDL_INIT_VIDEO))
      return -1;
    SDL_EnableScreenSaver();
    SDL_SetHint(SDL_HINT_VIDEO_X11_NET_WM_BYPASS_COMPOSITOR, "0");
    SDL_SetHint(SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH, "1");
    SDL_SetHint(SDL_HINT_IME_IMPLEMENTED_UI, "composition");
    /* This hint tells SDL to respect borderless window as a normal window.
    ** For example, the window will sit right on top of the taskbar instead
    ** of obscuring it. */
    SDL_SetHint("SDL_BORDERLESS_WINDOWED_STYLE", "1");
    /* This hint tells SDL to allow the user to resize a borderless windoow.
    ** It also enables aero-snap on Windows apparently. */
    SDL_SetHint("SDL_BORDERLESS_RESIZABLE_STYLE", "1");
    SDL_SetHint("SDL_MOUSE_DOUBLE_CLICK_RADIUS", "4");
    SDL_SetHint(SDL_HINT_RENDER_DRIVER, "software");
    ren_inited = 1;
  }
  return 0;
}

int ren_init(void) {
  FT_Error err;

  draw_rect_surface = SDL_CreateSurface(1, 1, SDL_PIXELFORMAT_RGBA32);

  if (!draw_rect_surface)
    return -1; // error set by SDL_CreateRGBSurface

  if ((err = FT_Init_FreeType(&library)) != 0)
    return SDL_SetError("%s", get_ft_error(err));

  FT_Vector lcd_geometry[3] = {
    { -21, 0 }, { 0, 0 }, { 21, 0 }
  };
  err = FT_Library_SetLcdGeometry(library, lcd_geometry);
  if (err == FT_Err_Unimplemented_Feature)
    err = FT_Library_SetLcdFilter(library, FT_LCD_FILTER_LIGHT);
  if (err != FT_Err_Ok) {
    FT_Done_FreeType(library);
    library = NULL;
    SDL_DestroySurface(draw_rect_surface);
    draw_rect_surface = NULL;
    return SDL_SetError("failed to initialize LCD rendering policy: %s", get_ft_error(err));
  }

  return 0;
}

void ren_free(void) {
  if (g_scratch_hb_buffer) {
    hb_buffer_destroy(g_scratch_hb_buffer);
    g_scratch_hb_buffer = NULL;
  }
  anvil_d3d11_shutdown();
  SDL_DestroySurface(draw_rect_surface);
  FT_Done_FreeType(library);
}

RenWindow* ren_create(SDL_Window *win) {
  assert(win);
  RenWindow* window_renderer = renwin_create(win);
  ren_add_window(window_renderer);
  return window_renderer;
}

void ren_destroy(RenWindow* window_renderer) {
  assert(window_renderer);
  ren_remove_window(window_renderer);
  renwin_free(window_renderer);
}

void ren_resize_window(RenWindow *window_renderer) {
  renwin_resize_surface(window_renderer);
  renwin_update_scale(window_renderer);
}


static RenRect scaled_rect(const RenRect rect, const RenSurface *rs) {
#ifdef ANVIL_USE_SDL_RENDERER
  float scale_x = rs->scale_x;
  float scale_y = rs->scale_y;
#else
  int scale_x = 1;
  int scale_y = 1;
#endif
  return (RenRect) {
    rect.x * scale_x,
    rect.y * scale_y,
    rect.width * scale_x,
    rect.height * scale_y
  };
}

void ren_set_clip_rect(RenSurface *rs, RenRect rect) {
  RenRect sr = scaled_rect(rect, rs);
  SDL_SetSurfaceClipRect(rs->surface, &(SDL_Rect){.x = sr.x, .y = sr.y, .w = sr.width, .h = sr.height});
}


void ren_get_size(RenSurface *rs, int *x, int *y) {
  *x = rs->surface->w;
  *y = rs->surface->h;
#ifdef ANVIL_USE_SDL_RENDERER
  *x /= rs->scale_x;
  *y /= rs->scale_y;
#endif
}

size_t ren_get_window_list(RenWindow ***window_list_dest) {
  *window_list_dest = window_list;
  return window_count;
}

RenWindow* ren_find_window(SDL_Window *window) {
  for (size_t i = 0; i < window_count; ++i) {
    RenWindow* window_renderer = window_list[i];
    if (window_renderer->cache.window == window) {
      return window_renderer;
    }
  }

  return NULL;
}

RenWindow* ren_find_window_from_id(uint32_t id) {
  SDL_Window *window = SDL_GetWindowFromID(id);
  return ren_find_window(window);
}

RenWindow* ren_get_target_window(void) {
  return target_window;
}

void ren_set_target_window(RenWindow *window) {
  target_window = window;
}
