/*
 * nokia_engine_api.h: between NokiaEngine (nokia_engine.c) and the two engines (QEMU libraries with qemu/ui/nokia_ui.c in them).
 * An engine library exports one function, nokia_engine_get_api. Not for the app.
 *
 * Copyright (c) 2026 nokia-emu contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#ifndef NOKIA_ENGINE_API_H
#define NOKIA_ENGINE_API_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* What the engine calls. Set before run(); never changed after it. */
typedef struct NokiaEngineHooks {
    void (*frame)(const uint32_t *bgra, int width, int height, int stride_bytes);
    void (*audio)(const int16_t *pcm, int frames, int rate, int channels);
    void (*ready)(void);                             /* the machine is made and runs */
    void (*ended)(int status, const char *message);  /* the engine's thread returns after this */
    /* Memory for generated code, already prepared: the same pages writable at jit_rw and executable at jit_rx. NULL: QEMU's own. */
    void *jit_rw;
    void *jit_rx;
    size_t jit_size;
} NokiaEngineHooks;

typedef struct NokiaEngineApi {
    int version;                                     /* NOKIA_ENGINE_API_VERSION */
    void (*run)(int argc, char **argv, const NokiaEngineHooks *hooks);   /* returns when the phone has ended */
    /* The rest only after ready(). */
    void (*key)(const char *qcode, bool down);
    void (*battery)(int percent, bool charging);
    void (*pause)(bool paused);                      /* returns when done, 3 s at most */
    void (*quit)(void);                              /* asks only; ended() follows */
    void (*restart)(void);                           /* the phone's reset; asks only */
} NokiaEngineApi;

#define NOKIA_ENGINE_API_VERSION 2

const NokiaEngineApi *nokia_engine_get_api(void);

#endif
