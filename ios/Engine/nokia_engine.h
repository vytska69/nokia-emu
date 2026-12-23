/*
 * nokia_engine.h: the C interface between the iOS app and the phone engine (QEMU with the "nokia-c5" machine).
 *
 * Copyright (c) 2026 nokia-emu contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * The app links NokiaEngine.framework only. That small library chooses one of two engines when the phone starts and loads it:
 *   NokiaJIT.framework    makes native code while the phone runs; the process must be allowed to do that (nokia_jit_available)
 *   NokiaTCTI.framework   a threaded interpreter, for every other case
 * Both must be in the app's Frameworks folder. All functions may be called from any thread.
 */
#ifndef NOKIA_ENGINE_H
#define NOKIA_ENGINE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NOKIA_API __attribute__((visibility("default")))

/*
 * Start the phone: QEMU's main runs in a thread of its own. argv is copied; argv[0] is a name ("nokia"). Once per process: 0 when
 * the thread was started, -1 when it was started before or the engine cannot be loaded (nokia_last_error tells why). An error that
 * QEMU finds later (a missing file) ends the phone, not the app: see nokia_set_exit_callback.
 * Sound needs "-audiodev nokia,id=snd" and audiodev=snd in the -M option. Use "-display none".
 */
NOKIA_API int nokia_start(int argc, char **argv);

/*
 * The picture, after each change of the screen: 32 bits per pixel, bytes B, G, R, A in memory, A always 255. The data is valid only
 * during the call. The size can change (240x320 and 320x240). Called on a thread of the engine: copy and return quickly.
 */
NOKIA_API void nokia_set_frame_callback(void (*cb)(const uint32_t *bgra, int width, int height, int stride_bytes, void *ctx), void *ctx);

/*
 * The sound: signed 16-bit samples, interleaved, 48000 Hz stereo unless the -audiodev option says otherwise. The blocks come at the
 * pace of the clock (about every 10 ms) and only while the phone plays something. Called on a thread of the engine.
 */
NOKIA_API void nokia_set_audio_callback(void (*cb)(const int16_t *pcm, int frames, int rate, int channels, void *ctx), void *ctx);

/* A key of the phone, by the names of QMP's send-key ("1", "ret", "f1"); docs/c5-00.md has the table. Unknown names are ignored. */
NOKIA_API void nokia_key(const char *qcode, bool down);

/* Charge in percent and charger, at run time. Before nokia_start they become the values the phone starts with. */
NOKIA_API void nokia_set_battery(int percent, bool charging);

/*
 * Stop or continue the phone's processor and clocks. nokia_pause(true) returns when the phone stands still and the flash image and the
 * card are written (at most 3 s): call it before iOS suspends the app.
 */
NOKIA_API void nokia_pause(bool paused);

/* End the phone and write the flash image and the card (waits at most 5 s). It cannot be started again in this process. */
NOKIA_API void nokia_quit(void);

/*
 * Whether this process may run code that it makes itself. On a device that needs a debugger that was attached once (AltJIT, StikDebug,
 * Xcode); on iOS 26 and later with A15 or newer StikDebug must still be attached and use its script universal.js. The answer is found
 * by a trial and kept, so call it when the debugger is there: at best directly before nokia_start.
 */
NOKIA_API bool nokia_jit_available(void);

/* ---- additions to the agreed interface; an app may leave them out ---- */

/* Which engine nokia_start takes: "auto" (default), "jit" or "tcti". */
NOKIA_API void nokia_set_engine(const char *name);

/* "jit" or "tcti" after nokia_start, "" before. */
NOKIA_API const char *nokia_engine_name(void);

/* Reset the phone, as if its battery was taken out and put back. What it has written to its flash stays. The process goes on. */
NOKIA_API void nokia_restart(void);

/* The phone ended: status 0 after nokia_quit or when the phone was switched off, otherwise an error with a message in English. */
NOKIA_API void nokia_set_exit_callback(void (*cb)(int status, const char *message, void *ctx), void *ctx);

/* The last error message of the engine, "" when there is none. */
NOKIA_API const char *nokia_last_error(void);

#ifdef __cplusplus
}
#endif
#endif
