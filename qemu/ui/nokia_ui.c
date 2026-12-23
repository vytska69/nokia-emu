/*
 * The nokia-c5 machine as a library: screen, sound, keys and run-time properties for a program that has QEMU inside
 * (ios/Engine/nokia_engine.c in the nokia-emu repository). Used only in builds with -Dshared_lib=true.
 *
 * Copyright (c) 2026 nokia-emu contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "qemu/main-loop.h"
#include "qemu/thread.h"
#include "qapi/error.h"
#include "qapi/qapi-types-ui.h"
#include "qom/object.h"
#include "hw/boards.h"
#include "sysemu/sysemu.h"
#include "sysemu/runstate.h"
#include "block/aio.h"
#include "ui/console.h"
#include "ui/input.h"
#include "ui/nokia_ui.h"

NokiaEngineHooks nokia_hooks;

/* ---- end of the engine ---- */

static char nokia_message[512];
static size_t nokia_message_len;
static bool nokia_ended;

/* util/error-report.c: the text of error_report() and friends, piece by piece. The last line is kept for the app. */
void nokia_error_text(const char *text)
{
    static QemuSpin lock;
    qemu_spin_lock(&lock);
    for (; *text; text++) {
        static bool newline;
        if (newline) {
            nokia_message_len = 0;
            newline = false;
        }
        if (*text == '\n') {
            newline = true;
        } else if (nokia_message_len < sizeof(nokia_message) - 1) {
            nokia_message[nokia_message_len++] = *text;
            nokia_message[nokia_message_len] = 0;
        }
    }
    qemu_spin_unlock(&lock);
}

static void nokia_end(int status)
{
    if (!qatomic_xchg(&nokia_ended, true) && nokia_hooks.ended) {
        nokia_hooks.ended(status, status ? nokia_message : "");
    }
}

/*
 * QEMU calls exit() for every error in its options. In an app that would end the app, so the library is compiled with
 * -Dexit=nokia_exit: the thread that wanted to exit ends here, with its locks held, and the engine is dead.
 */
void nokia_exit(int status)
{
    nokia_end(status);
    pthread_exit(NULL);
}

/* ---- screen ---- */

static uint32_t *nokia_picture;
static int nokia_width, nokia_height;

static void nokia_dpy_update(DisplayChangeListener *dcl, int x, int y, int w, int h)
{
    DisplaySurface *surface = qemu_console_surface(dcl->con);
    if (!surface || surface_bits_per_pixel(surface) != 32 || (surface->flags & QEMU_PLACEHOLDER_FLAG)) {
        return;
    }
    int width = surface_width(surface), height = surface_height(surface);
    bool changed = false;
    if (width != nokia_width || height != nokia_height) {
        g_free(nokia_picture);
        nokia_picture = g_new0(uint32_t, (size_t)width * height);
        nokia_width = width;
        nokia_height = height;
        changed = true;
    }
    for (int row = 0; row < height; row++) {
        const uint32_t *from = (uint32_t *)((uint8_t *)surface_data(surface) + row * surface_stride(surface));
        uint32_t *to = nokia_picture + row * width, differ = 0;
        for (int column = 0; column < width; column++) {
            uint32_t pixel = from[column] | 0xff000000;
            differ |= pixel ^ to[column];
            to[column] = pixel;
        }
        changed |= differ != 0;
    }
    if (changed && nokia_hooks.frame) {
        nokia_hooks.frame(nokia_picture, width, height, width * 4);
    }
}

static void nokia_dpy_switch(DisplayChangeListener *dcl, DisplaySurface *surface)
{
}

static const DisplayChangeListenerOps nokia_dpy_ops = {
    .dpy_name = "nokia",
    .dpy_gfx_update = nokia_dpy_update,
    .dpy_gfx_switch = nokia_dpy_switch,
};

static DisplayChangeListener nokia_dcl = { .ops = &nokia_dpy_ops };

/* ---- calls from the app: carried out in the main loop's thread ---- */

/*
 * QEMU runs the bottom halves that wait at the same time newest first. A key that went down and up while the main loop was busy would
 * stay down, and the release before a pause would be lost, as a stopped machine takes no keys. So the calls wait in a queue of their own.
 */
typedef struct {
    QEMUBHFunc *run;
    void *opaque;
} NokiaCall;

static GAsyncQueue *nokia_calls;

static void nokia_call_bh(void *opaque)
{
    g_autofree NokiaCall *call = g_async_queue_try_pop(nokia_calls);
    if (call) {
        call->run(call->opaque);
    }
}

static void nokia_call(QEMUBHFunc *run, void *opaque)
{
    NokiaCall *call = g_new(NokiaCall, 1);
    call->run = run;
    call->opaque = opaque;
    g_async_queue_push(nokia_calls, call);
    aio_bh_schedule_oneshot(qemu_get_aio_context(), nokia_call_bh, NULL);
}

typedef struct {
    int code;
    bool down;
} NokiaKey;

static void nokia_key_bh(void *opaque)
{
    g_autofree NokiaKey *key = opaque;
    qemu_input_event_send_key_qcode(nokia_dcl.con, key->code, key->down);
}

static void nokia_key(const char *name, bool down)
{
    int code = qapi_enum_parse(&QKeyCode_lookup, name, -1, NULL);
    if (code < 0) {
        return;
    }
    NokiaKey *key = g_new(NokiaKey, 1);
    key->code = code;
    key->down = down;
    nokia_call(nokia_key_bh, key);
}

static void nokia_battery_bh(void *opaque)
{
    int value = (intptr_t)opaque;
    object_property_set_uint(OBJECT(current_machine), "battery", value & 0xff, NULL);
    object_property_set_bool(OBJECT(current_machine), "charging", value >> 8, NULL);
}

static void nokia_battery(int percent, bool charging)
{
    nokia_call(nokia_battery_bh, (void *)(intptr_t)(MIN(MAX(percent, 0), 100) | charging << 8));
}

typedef struct {
    QemuSemaphore done;
    int users;
    bool paused;
} NokiaPause;

static void nokia_pause_put(NokiaPause *p)
{
    if (qatomic_fetch_dec(&p->users) == 1) {
        qemu_sem_destroy(&p->done);
        g_free(p);
    }
}

static void nokia_pause_bh(void *opaque)
{
    NokiaPause *p = opaque;
    if (p->paused) {
        vm_stop(RUN_STATE_PAUSED);          /* also writes the block devices' caches */
    } else {
        vm_start();
    }
    qemu_sem_post(&p->done);
    nokia_pause_put(p);
}

static void nokia_pause(bool paused)
{
    NokiaPause *p = g_new0(NokiaPause, 1);
    qemu_sem_init(&p->done, 0);
    p->users = 2;
    p->paused = paused;
    nokia_call(nokia_pause_bh, p);
    qemu_sem_timedwait(&p->done, 3000);
    nokia_pause_put(p);
}

static void nokia_quit(void)
{
    qemu_system_shutdown_request(SHUTDOWN_CAUSE_HOST_UI);
}

static void nokia_restart(void)
{
    qemu_system_reset_request(SHUTDOWN_CAUSE_HOST_UI);
}

static void nokia_run(int argc, char **argv, const NokiaEngineHooks *hooks)
{
    nokia_hooks = *hooks;
    nokia_calls = g_async_queue_new();
    qemu_init(argc, argv);
    nokia_dcl.con = qemu_console_lookup_by_index(0);
    if (nokia_dcl.con) {
        register_displaychangelistener(&nokia_dcl);
    }
    if (nokia_hooks.ready) {
        nokia_hooks.ready();
    }
    int status = qemu_main_loop();
    qemu_cleanup(status);
    nokia_end(status);
}

static const NokiaEngineApi nokia_api = {
    .version = NOKIA_ENGINE_API_VERSION,
    .run = nokia_run,
    .key = nokia_key,
    .battery = nokia_battery,
    .pause = nokia_pause,
    .quit = nokia_quit,
    .restart = nokia_restart,
};

const NokiaEngineApi *nokia_engine_get_api(void)
{
    return &nokia_api;
}
