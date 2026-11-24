/* sokol implementation unit for the M0 GPU-layer spike. Backend chosen in build.zig
 * (SOKOL_GLCORE on Linux, SOKOL_D3D11 on Windows). */
#define SOKOL_IMPL
#define SOKOL_NO_ENTRY
#include "sokol_app.h"
#include "sokol_gfx.h"
#include "sokol_log.h"
#include "sokol_glue.h"
