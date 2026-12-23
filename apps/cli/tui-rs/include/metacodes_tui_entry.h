#ifndef METACODES_TUI_ENTRY_H
#define METACODES_TUI_ENTRY_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MetacodesTuiSlice {
    const uint8_t *ptr;
    size_t len;
} MetacodesTuiSlice;

typedef struct MetacodesTuiLaunchOptions {
    size_t struct_size;
    const MetacodesTuiSlice *args_ptr;
    size_t args_len;
    MetacodesTuiSlice invoked_command;
    MetacodesTuiSlice newline;
    MetacodesTuiSlice recovered_state;
    uint8_t has_invoked_command;
    uint8_t has_newline;
    uint8_t has_recovered_state;
    uint8_t has_sessions_root;
    uint8_t _reserved[4];
    MetacodesTuiSlice sessions_root;
} MetacodesTuiLaunchOptions;

int metacodes_tui_main(const MetacodesTuiLaunchOptions *options);

#ifdef __cplusplus
}
#endif

#endif
