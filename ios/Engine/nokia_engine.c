/*
 * NokiaEngine: the interface of nokia_engine.h. Finds out whether this process may run code that it makes, prepares the memory for
 * it, loads one of the two engines and passes the calls on.
 *
 * Copyright (c) 2026 nokia-emu contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include "nokia_engine.h"
#include "nokia_engine_api.h"

#ifdef __APPLE__
#include <TargetConditionals.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <pthread/qos.h>
#include <sys/sysctl.h>
#include <sys/utsname.h>
#endif

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static const NokiaEngineApi *api;              /* the loaded engine */
static bool started, ready, ended;
static bool battery_set, battery_charging, pause_wanted;
static int battery_percent;
static char engine_wanted[8] = "auto", engine_used[8], last_error[512];

static struct {
    void (*frame)(const uint32_t *, int, int, int, void *);
    void *frame_ctx;
    void (*audio)(const int16_t *, int, int, int, void *);
    void *audio_ctx;
    void (*end)(int, const char *, void *);
    void *end_ctx;
} app;
static pthread_mutex_t app_lock = PTHREAD_MUTEX_INITIALIZER;     /* held during a call to the app: a removed callback is not running */

static void set_error(const char *text, const char *detail)
{
    snprintf(last_error, sizeof(last_error), "%s%s%s", text, detail ? ": " : "", detail ? detail : "");
}

/* ---- memory for generated code ---- */

/*
 * One block for all the code that QEMU makes, seen twice: writable at jit_rw, executable at jit_rx (split W^X). iOS never gives a page
 * that is both. 128 MB holds the whole code of the phone's software so that it is not translated again and again.
 */
#define JIT_SIZE ((size_t)128 << 20)
static void *jit_rw, *jit_rx;
static int jit_state;                          /* 0 not tried, 1 works, -1 does not */

#if defined(__APPLE__) && TARGET_OS_IPHONE
extern kern_return_t mach_vm_remap(vm_map_t, mach_vm_address_t *, mach_vm_size_t, mach_vm_offset_t, int, vm_map_t, mach_vm_address_t,
                                   boolean_t, vm_prot_t *, vm_prot_t *, vm_inherit_t);

static __thread sigjmp_buf *trial_failed;
static struct sigaction trial_old[4];
static const int trial_signals[4] = { SIGBUS, SIGSEGV, SIGILL, SIGTRAP };

static void trial_signal(int number, siginfo_t *info, void *context)
{
    if (trial_failed) {
        siglongjmp(*trial_failed, 1);
    }
    signal(number, SIG_DFL);                   /* not ours: let it happen again as usual */
}

#if !TARGET_OS_SIMULATOR
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#define CS_OPS_STATUS   0
#define CS_DEBUGGED     0x10000000             /* a debugger is or was attached: pages without a signature may run */

static bool traced(void)
{
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    struct kinfo_proc info = { 0 };
    size_t size = sizeof(info);
    return !sysctl(mib, 4, &info, &size, NULL, 0) && (info.kp_proc.p_flag & P_TRACED);
}

/*
 * A15 / M2 and newer have the Trusted Execution Monitor; since iOS 26 it only accepts code pages that a debugger prepares. From iOS 27 on
 * StikDebug takes nearly every device for one that needs this.
 */
static bool has_txm(void)
{
    struct utsname name;
    int major = 0, minor = 0;
    if (__builtin_available(iOS 27, *)) {
        return true;
    }
    if (uname(&name)) {
        return true;
    }
    if (sscanf(name.machine, "iPhone%d,%d", &major, &minor) == 2) {
        return major > 14 || (major == 14 && minor >= 2);
    }
    if (sscanf(name.machine, "iPad%d,%d", &major, &minor) == 2) {
        return major > 14 || (major == 14 && minor >= 5);
    }
    return true;
}

/*
 * The calls of StikDebug's script universal.js (github.com/StephenDev0/StikDebug): brk 0xf00d with the command in x16, 1 = make the
 * region x0, length x1 executable, 0 = detach the debugger.
 */
static __attribute__((noinline)) uint64_t stikdebug(uint64_t command, uint64_t address, uint64_t length)
{
    register uint64_t x0 __asm__("x0") = address;
    register uint64_t x1 __asm__("x1") = length;
    register uint64_t x16 __asm__("x16") = command;
    __asm__ volatile("brk #0xf00d" : "+r"(x0) : "r"(x1), "r"(x16) : "memory", "cc");
    return x0;
}
#endif

static bool jit_prepare(void)
{
    volatile bool prepared_by_debugger = false;
    int first = PROT_READ | PROT_WRITE;
#if !TARGET_OS_SIMULATOR
    int flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) || !(flags & CS_DEBUGGED)) {
        set_error("no debugger was attached to the app", NULL);
        return false;
    }
    bool ios26 = false;
    if (__builtin_available(iOS 26, *)) {
        ios26 = true;
        first = PROT_READ | PROT_EXEC;         /* the order that iOS 26 wants, found by UTM (tcg/region.c of its QEMU) */
        if (has_txm()) {
            if (!traced()) {
                set_error("StikDebug is not attached with the script universal.js", NULL);
                return false;
            }
            prepared_by_debugger = true;
        }
    }
#endif
    void *rw = mmap(NULL, JIT_SIZE, first, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (rw == MAP_FAILED) {
        set_error("memory for code", strerror(errno));
        return false;
    }
    mach_vm_address_t rx = 0;
    vm_prot_t now, most;
    kern_return_t result = mach_vm_remap(mach_task_self(), &rx, JIT_SIZE, 0, VM_FLAGS_ANYWHERE, mach_task_self(),
                                         (mach_vm_address_t)rw, false, &now, &most, VM_INHERIT_NONE);
    if (result != KERN_SUCCESS) {
        set_error("second view of the memory for code", mach_error_string(result));
        munmap(rw, JIT_SIZE);
        return false;
    }

    static pthread_mutex_t trial = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&trial);
    struct sigaction action = { .sa_sigaction = trial_signal, .sa_flags = SA_SIGINFO };
    for (int n = 0; n < 4; n++) {
        sigaction(trial_signals[n], &action, &trial_old[n]);
    }
    sigjmp_buf failed;
    volatile bool good = false;
    if (!sigsetjmp(failed, 1)) {
        trial_failed = &failed;
        if (mprotect((void *)rx, JIT_SIZE, PROT_READ | PROT_EXEC)) {
            set_error("mprotect of the code", strerror(errno));
        } else {
#if !TARGET_OS_SIMULATOR
            if (prepared_by_debugger && stikdebug(1, rx, JIT_SIZE) != rx) {
                set_error("the debugger did not prepare the memory", NULL);
            } else
#endif
            if (first != (PROT_READ | PROT_WRITE) && mprotect(rw, JIT_SIZE, PROT_READ | PROT_WRITE)) {
                set_error("mprotect of the writable view", strerror(errno));
            } else {
                static const uint32_t code[2] = { 0x52800540, 0xd65f03c0 };       /* mov w0, #42; ret */
                memcpy(rw, code, sizeof(code));
                sys_dcache_flush(rw, sizeof(code));
                sys_icache_invalidate((void *)rx, sizeof(code));
                good = ((int (*)(void))rx)() == 42;
            }
#if !TARGET_OS_SIMULATOR
            if (prepared_by_debugger && good) {
                stikdebug(0, 0, 0);            /* no further need: every signal would go through the debugger */
            }
#endif
        }
    } else {
        set_error("new code does not run", NULL);
    }
    trial_failed = NULL;
    for (int n = 0; n < 4; n++) {
        sigaction(trial_signals[n], &trial_old[n], NULL);
    }
    pthread_mutex_unlock(&trial);
    if (!good) {
        munmap((void *)rx, JIT_SIZE);
        munmap(rw, JIT_SIZE);
        return false;
    }
    jit_rw = rw;
    jit_rx = (void *)rx;
    last_error[0] = 0;
    return true;
}
#else
static bool jit_prepare(void)
{
    return true;                               /* Linux and macOS: QEMU's own memory works */
}
#endif

bool nokia_jit_available(void)
{
    pthread_mutex_lock(&lock);
    if (jit_state != 1 && !started) {          /* a failure is not final: the debugger may come later */
        jit_state = jit_prepare() ? 1 : -1;
    }
    bool works = jit_state == 1;
    pthread_mutex_unlock(&lock);
    return works;
}

/* ---- from the engine to the app ---- */

static void on_frame(const uint32_t *bgra, int width, int height, int stride_bytes)
{
    pthread_mutex_lock(&app_lock);
    if (app.frame) {
        app.frame(bgra, width, height, stride_bytes, app.frame_ctx);
    }
    pthread_mutex_unlock(&app_lock);
}

static void on_audio(const int16_t *pcm, int frames, int rate, int channels)
{
    pthread_mutex_lock(&app_lock);
    if (app.audio) {
        app.audio(pcm, frames, rate, channels, app.audio_ctx);
    }
    pthread_mutex_unlock(&app_lock);
}

static void *late_pause(void *arg)
{
    api->pause(true);
    return NULL;
}

static void on_ready(void)
{
    pthread_mutex_lock(&lock);
    ready = true;
    if (battery_set) {
        api->battery(battery_percent, battery_charging);
    }
    if (pause_wanted) {                        /* it waits for this thread, so it needs another one */
        pthread_t thread;
        if (!pthread_create(&thread, NULL, late_pause, NULL)) {
            pthread_detach(thread);
        }
    }
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
}

static void on_ended(int status, const char *message)
{
    pthread_mutex_lock(&lock);
    ended = true;
    if (status) {
        set_error(message && *message ? message : "the engine stopped", NULL);
    }
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    void (*end)(int, const char *, void *);
    void *ctx;
    pthread_mutex_lock(&app_lock);
    end = app.end;
    ctx = app.end_ctx;
    pthread_mutex_unlock(&app_lock);
    if (end) {
        end(status, status ? last_error : "", ctx);
    }
}

/* ---- from the app to the engine ---- */

static const NokiaEngineApi *load(const char *name)
{
    char path[1024];
    const char *folder = getenv("NOKIA_ENGINE_DIR");
    if (folder) {
#ifdef __APPLE__
        snprintf(path, sizeof(path), "%s/Nokia%s.framework/Nokia%s", folder, name, name);
#else
        snprintf(path, sizeof(path), "%s/libNokia%s.so", folder, name);
#endif
    } else {
        Dl_info info;                          /* beside this library: Frameworks/NokiaEngine.framework/NokiaEngine */
        if (!dladdr((void *)nokia_start, &info) || !info.dli_fname) {
            set_error("the place of the engine is not known", NULL);
            return NULL;
        }
        snprintf(path, sizeof(path) - 64, "%s", info.dli_fname);
        char *end = strrchr(path, '/');
        end = end ? end : path;
#ifdef __APPLE__
        *end = 0;
        end = strrchr(path, '/') ? strrchr(path, '/') : path;
        sprintf(end, "/Nokia%s.framework/Nokia%s", name, name);
#else
        sprintf(end, "/libNokia%s.so", name);
#endif
    }
    void *library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    const NokiaEngineApi *(*get)(void) = library ? (const NokiaEngineApi *(*)(void))dlsym(library, "nokia_engine_get_api") : NULL;
    if (!get) {
        set_error("cannot load the engine", dlerror());
        return NULL;
    }
    if (get()->version != NOKIA_ENGINE_API_VERSION) {
        set_error("the engine has another version", path);
        return NULL;
    }
    return get();
}

typedef struct {
    int argc;
    char **argv;
    NokiaEngineHooks hooks;
} Start;

static void *engine_thread(void *arg)
{
    Start *start = arg;
#ifdef __APPLE__
    pthread_setname_np("nokia");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
    api->run(start->argc, start->argv, &start->hooks);
    return NULL;
}

int nokia_start(int argc, char **argv)
{
    bool jit = strcmp(engine_wanted, "tcti") && nokia_jit_available();
    if (!jit && !strcmp(engine_wanted, "jit")) {
        return -1;
    }
    pthread_mutex_lock(&lock);
    if (started) {
        set_error("the phone was already started in this process", NULL);
        pthread_mutex_unlock(&lock);
        return -1;
    }
    api = load(jit ? "JIT" : "TCTI");
    if (!api) {
        pthread_mutex_unlock(&lock);
        return -1;
    }
    strcpy(engine_used, jit ? "jit" : "tcti");
    Start *start = calloc(1, sizeof(*start));  /* QEMU keeps pointers into argv: never freed */
    start->argc = argc;
    start->argv = calloc(argc + 1, sizeof(char *));
    for (int n = 0; n < argc; n++) {
        start->argv[n] = strdup(argv[n]);
    }
    start->hooks = (NokiaEngineHooks) {
        .frame = on_frame, .audio = on_audio, .ready = on_ready, .ended = on_ended,
        .jit_rw = jit ? jit_rw : NULL, .jit_rx = jit ? jit_rx : NULL, .jit_size = jit && jit_rw ? JIT_SIZE : 0,
    };
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, (size_t)8 << 20);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t thread;
    int result = pthread_create(&thread, &attr, engine_thread, start);
    pthread_attr_destroy(&attr);
    started = result == 0;
    if (result) {
        set_error("thread of the engine", strerror(result));
    }
    pthread_mutex_unlock(&lock);
    return result ? -1 : 0;
}

static bool running(void)
{
    pthread_mutex_lock(&lock);
    bool value = ready && !ended;
    pthread_mutex_unlock(&lock);
    return value;
}

void nokia_set_frame_callback(void (*cb)(const uint32_t *, int, int, int, void *), void *ctx)
{
    pthread_mutex_lock(&app_lock);
    app.frame = cb;
    app.frame_ctx = ctx;
    pthread_mutex_unlock(&app_lock);
}

void nokia_set_audio_callback(void (*cb)(const int16_t *, int, int, int, void *), void *ctx)
{
    pthread_mutex_lock(&app_lock);
    app.audio = cb;
    app.audio_ctx = ctx;
    pthread_mutex_unlock(&app_lock);
}

void nokia_set_exit_callback(void (*cb)(int, const char *, void *), void *ctx)
{
    pthread_mutex_lock(&app_lock);
    app.end = cb;
    app.end_ctx = ctx;
    pthread_mutex_unlock(&app_lock);
}

void nokia_key(const char *qcode, bool down)
{
    if (qcode && running()) {
        api->key(qcode, down);
    }
}

void nokia_set_battery(int percent, bool charging)
{
    pthread_mutex_lock(&lock);
    battery_set = true;
    battery_percent = percent;
    battery_charging = charging;
    if (ready && !ended) {
        api->battery(percent, charging);
    }
    pthread_mutex_unlock(&lock);
}

void nokia_pause(bool paused)
{
    pthread_mutex_lock(&lock);
    pause_wanted = paused;
    bool now = ready && !ended;
    pthread_mutex_unlock(&lock);
    if (now) {
        api->pause(paused);
    }
}

void nokia_quit(void)
{
    struct timespec limit;
    clock_gettime(CLOCK_REALTIME, &limit);
    limit.tv_sec += 5;
    pthread_mutex_lock(&lock);
    while (started && !ready && !ended && !pthread_cond_timedwait(&changed, &lock, &limit)) {      /* it is still being made */
    }
    bool now = ready && !ended;
    pthread_mutex_unlock(&lock);
    if (!now) {
        return;
    }
    api->quit();
    pthread_mutex_lock(&lock);
    while (!ended && !pthread_cond_timedwait(&changed, &lock, &limit)) {
    }
    pthread_mutex_unlock(&lock);
}

void nokia_restart(void)
{
    if (running()) {
        api->restart();
    }
}

void nokia_set_engine(const char *name)
{
    snprintf(engine_wanted, sizeof(engine_wanted), "%s", name ? name : "auto");
}

const char *nokia_engine_name(void)
{
    return engine_used;
}

const char *nokia_last_error(void)
{
    return last_error;
}
