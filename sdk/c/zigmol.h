/* zigmol plugin SDK for C (host API v1, docs/SPEC.md §9).
 * Compile with clang --target=wasm32 -nostdlib -Wl,--no-entry -Wl,--export=zm_init -Wl,--export=zm_run */
#ifndef ZIGMOL_PLUGIN_H
#define ZIGMOL_PLUGIN_H
#include <stdint.h>
#define ZM_IMPORT(name) __attribute__((import_module("zigmol"), import_name(name)))
#define ZM_EXPORT __attribute__((visibility("default")))
enum { ZM_LOG_INFO = 0, ZM_LOG_WARN = 1, ZM_LOG_ERR = 2 };
enum { ZM_FIELD_ELEMENT = 0, ZM_FIELD_RESIDUE_INDEX = 1, ZM_FIELD_CHAIN_INDEX = 2, ZM_FIELD_BFACTOR = 3,
       ZM_FIELD_RESIDUE_SEQ = 4, ZM_FIELD_HETERO = 5, ZM_FIELD_ATOM_NAME = 6, ZM_FIELD_RESIDUE_NAME = 7,
       ZM_FIELD_SECONDARY_STRUCTURE = 8 };
enum { ZM_GEOM_LINES = 0, ZM_GEOM_SPHERES = 1, ZM_GEOM_TRIANGLES = 2 };
ZM_IMPORT("zm_log") void zm_log(int32_t level, const char *msg, int32_t len);
ZM_IMPORT("zm_register_command") int32_t zm_register_command(const char *name, int32_t nlen, const char *desc, int32_t dlen);
ZM_IMPORT("zm_api_version") int32_t zm_api_version(void);
ZM_IMPORT("zm_atom_count") int32_t zm_atom_count(void);
ZM_IMPORT("zm_residue_count") int32_t zm_residue_count(void);
ZM_IMPORT("zm_read_coords") int32_t zm_read_coords(float *out, int32_t cap_bytes);
ZM_IMPORT("zm_read_atom_info") int32_t zm_read_atom_info(int32_t field, void *out, int32_t cap_bytes);
ZM_IMPORT("zm_read_selection") int32_t zm_read_selection(uint8_t *out, int32_t cap_bytes);
ZM_IMPORT("zm_write_colors") int32_t zm_write_colors(const uint32_t *rgba, int32_t cap_bytes);
ZM_IMPORT("zm_write_selection") int32_t zm_write_selection(const uint8_t *flags, int32_t cap_bytes);
ZM_IMPORT("zm_run_command") int32_t zm_run_command(const char *cmd, int32_t len);
ZM_IMPORT("zm_add_geometry") int32_t zm_add_geometry(int32_t kind, const float *data, int32_t cap_bytes, uint32_t rgba);
ZM_IMPORT("zm_clear_geometry") void zm_clear_geometry(void);
ZM_IMPORT("zm_panel_clear") void zm_panel_clear(void);
ZM_IMPORT("zm_panel_label") void zm_panel_label(const char *text, int32_t len);
ZM_IMPORT("zm_panel_button") void zm_panel_button(int32_t id, const char *label, int32_t len);
ZM_IMPORT("zm_panel_slider") void zm_panel_slider(int32_t id, const char *label, int32_t len, float min, float max, float value);
ZM_IMPORT("zm_panel_table") void zm_panel_table(const char *text, int32_t len);
/* Plugins export: int32_t zm_init(void); int32_t zm_run(int32_t cmd, const char *args, int32_t len);
 *                 int32_t zm_event(int32_t id, float value);  (optional) */
#endif
