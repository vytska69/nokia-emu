/*
 * Nokia C5-00 (RM-645): Nokia RAPU "RapuYama" (RAP3) SoC with an ARM11 core with the security extensions (ARM1176, it executes SMC).
 *
 * Copyright (c) 2026 nokia-emu contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 *
 * Everything here is read from the phone's own firmware (docs/c5-00.md in the nokia-emu repository); Nokia never documented
 * this hardware. Stage 2: the CPU, the memories the Symbian bootstrap uses, and every peripheral window of the bootstrap's
 * I/O map as an unimplemented device, so `-d unimp,guest_errors` names each register the firmware touches.
 *
 * Boot: on the phone the NAND loader copies the core ROM into memory and enters it with r2 pointing at a list of typed
 * records (the bootstrap at the ROM start saves r0-r3 at 0x30003810 and looks records up by type: 4 = a RAM bank, 0x16, 0xd
 * and 0xa must be present, 3 links to another list, 2 ends it; each record starts with its type and its total length).
 * Here a small stub at address 0 plays that loader: it loads r2 with the record list this file writes into internal SRAM and
 * jumps to the ROM's restart vector.
 *
 * The ROM proper (from the EPOCARM4ROM loader header + 0x100 of the SOS+CORE area) is given with -kernel and loaded at its
 * link address 0x80000000.
 */

#include "qemu/osdep.h"
#include <math.h>
#include "qemu/units.h"
#include "qemu/error-report.h"
#include "qapi/error.h"
#include "qapi/visitor.h"
#include "hw/boards.h"
#include "hw/qdev-core.h"
#include "hw/sysbus.h"
#include "hw/irq.h"
#include "hw/loader.h"
#include "hw/sd/sdcard_legacy.h"
#include "qemu/log.h"
#include "qemu/bitops.h"
#include "qemu/timer.h"
#include "qemu/host-utils.h"
#include "exec/address-spaces.h"
#include "sysemu/block-backend.h"
#include "sysemu/cpu-timers.h"
#include "sysemu/reset.h"
#include "sysemu/runstate.h"
#include "ui/console.h"
#include "ui/pixel_ops.h"
#include "ui/input.h"
#include "audio/audio.h"
#include "qemu/guest-random.h"
#include "cpu.h"
#include "exec/exec-all.h"
#include "target/arm/cpregs.h"
#include "crypto/aes.h"
#include "qemu/cutils.h"

#define C5_SDRAM_BASE   0x10000000   /* the bootstrap's pre-MMU debug check reads 0x10001f00 */
#define C5_SRAM_BASE    0x30000000   /* internal SRAM: loader save area 0x30003810, stack 0x30003f00 */
#define C5_SRAM_SIZE    (256 * KiB)
/*
 * The core ROM runs from RAM: its BTF_RomBanks (bootstrap function 3, 0x80001e4c) lists no ROM bank, and the bootstrap
 * (0x800002b0) checks that its own physical PC lies in a RAM bank, reserves the image there and only then maps it at the
 * linear iRomBase 0x80000000. So the image is loaded into SDRAM and entered at its physical address with the MMU off.
 */
/*
 * Where the phone's loader puts it: the flash table of contents (core .fpsx, 0x8a9) loads SOS+CORE at 0x108ff000, SOS*ISASW at
 * 0x10480000 and SOS*DSP0 at 0x10200000; the ROM itself is 0x1000 into the core area (0xf00 to its header, 0x100 of header).
 */
#define C5_ROM_PHYS     0x10900000
#define C5_ROM_SIZE     0x04000000   /* iRomSize: C5 0x2f00000, E52 0x3300000 */
#define C5_STUB_BASE    0xffff0000   /* in the mask ROM, at the high reset vector */
#define C5_NAND_BASE    0x00000000
#define C5_L2CC_BASE    0x20500000
#define C5_BOOTROM_BASE 0xfffd0000
#define C5_SHAM_BASE    0x20024400
#define C5_ISA_AREA     (0x280000)     /* the cellular software's memory at the top of SDRAM (bootstrap 0x80002040) */
#define C5_RAMDRIVE_SIZE (2 * MiB)     /* assumed */
#define C5_RAMDRIVE     0x18000000     /* assumed: free SDRAM, clear of the ROM, ISA image and the top areas */
#define C5_MDI          (C5_RAMDRIVE + C5_RAMDRIVE_SIZE)
#define C5_MDI_SIZE     (256 * KiB)
#define C5_BOOTROM_LINEAR 0xc6070000   /* where the kernel maps it (ISA software calls 0xc6071209 = 0xfffd1209) */
#define C5_MONITOR      0x1300         /* monitor vectors, offset in the boot ROM */
/* 8 ways of 32 KiB = 256 KiB: an assumption (the RAPU's L2 size is not documented); the kernel only needs a valid geometry. */
#define C5_L2_AUX       ((8 << 13) | (2 << 17))
/*
 * The loader's record list and image table of contents live in SDRAM below the ROM: the bootstrap (0x80002594) reserves the
 * pages holding them, and the kernel's RAM allocator faults "RAM-ALLOC -6" when a reserved page is not in a RAM bank.
 */
#define C5_RECORDS      (C5_SDRAM_BASE + 0x8100)
#define C5_TOC          (C5_SDRAM_BASE + 0x9000)   /* record 0xa: the loader's image table of contents */

typedef struct {
    MemoryRegion sram;
    MemoryRegion bootrom;
} NokiaC5State;

static NokiaC5State c5;

/* The RAPU peripheral windows of the bootstrap I/O map (tables at ROM 0x80001e90 / 0x80001f04). */
static const struct {
    const char *name;
    hwaddr base;
    uint64_t size;
} c5_windows[] = {
    { "rapu.08000000",  0x08000000, 64 * KiB },
    { "rapu.09000000",  0x09000000, 64 * KiB },
    { "rapu.20000000",  0x20000000, 16 * MiB },   /* 0x20010000 .. 0x20700000, chip ID 0x20030300 */
    { "rapu.40000000",  0x40000000, 2 * MiB },    /* 0x40000000, 0x40100000 */
};

/*
 * Interrupt controller at 0x20400000 (linear 0xc6060000), read from karap.dll:
 *   +0x08  IRQ vector: number of the pending enabled source, 0xffffffff when none (dispatcher 0x8009a2d8, table 0xc8001f50)
 *   +0x0c  write n: enable source n (Interrupt::Enable, 0x8009b374)
 *   +0x10  write n: disable source n; 0xffffffff disables all (0x8009b3c4, 0x8009b4ec)
 *   +0x20/+0x24  source select / priority 0..7 (0x8009b400)
 *   +0x48/+0x50  the same two for FIQ (nothing is routed to FIQ here)
 *   +0x88  write: lock IRQs, +0x8c write: unlock, +0x90 the lock count. The cellular software brackets its critical sections
 *          with the two (0xc63d75ba / 0xc63d75ac) and nests them, so they are taken to count; the kernel reads and writes
 *          +0x90 when it switches to and from the cellular software (0x8009a2f4, 0x8009a3b8).
 * 421 sources (0..0x1a4). Sources are level-triggered: the peripheral clears its own request (Interrupt::Clear is empty).
 * The five blocks at 0x20033400 (+0x14 disable all, +0x3c vector) are handled the same way: no source pending, so -1.
 */
#define C5_INTC_BASE    0x20400000
#define C5_NIRQ         0x1a5
#define C5_IRQ_WORDS    DIV_ROUND_UP(C5_NIRQ, 64)
static struct {
    qemu_irq cpu_irq;
    uint64_t enabled[C5_IRQ_WORDS];     /* a bit for each source */
    uint64_t level[C5_IRQ_WORDS];
    uint8_t named[C5_NIRQ];   /* already logged */
    uint32_t lock;
} c5_intc;

static int c5_intc_vector(void)
{
    for (int w = 0; w < C5_IRQ_WORDS; w++) {
        uint64_t pending = c5_intc.enabled[w] & c5_intc.level[w];
        if (pending) {
            return w * 64 + ctz64(pending);
        }
    }
    return -1;
}

static void c5_intc_update(void)
{
    qemu_set_irq(c5_intc.cpu_irq, !c5_intc.lock && c5_intc_vector() >= 0);
}

static void c5_set_irq(int n, int level)
{
    uint64_t old = c5_intc.level[n / 64];
    c5_intc.level[n / 64] = deposit64(old, n % 64, 1, level != 0);
    if (c5_intc.level[n / 64] != old) {
        c5_intc_update();
    }
}

static void c5_intc_enable(uint32_t n, bool on)
{
    if (on && n < C5_NIRQ && !c5_intc.named[n]) {
        c5_intc.named[n] = 1;
        qemu_log_mask(LOG_UNIMP, "intc: source 0x%x enabled for the first time\n", n);
    }
    if (n == 0xffffffff) {
        memset(c5_intc.enabled, on ? 0xff : 0, sizeof(c5_intc.enabled));
    } else if (n < C5_NIRQ) {
        c5_intc.enabled[n / 64] = deposit64(c5_intc.enabled[n / 64], n % 64, 1, on);
    }
    c5_intc_update();
}

/*
 * Software interrupts (karap.dll 0x8009a788 raise, 0x8009a7b4 clear, 0x8009a7e0 pending): 0x20040284 sets and 0x20040288 clears
 * bits of 0x20040280. Bit n is interrupt 0x12 + n. Bits 0..5 are the doorbells between the ARM and the DSP (see c5_dsp_step). Bits
 * 12..15 are interrupts 0x1e..0x21: 0x1e and 0x1f in karap.dll, 0x20 and 0x21 are the cellular software's delayed message and
 * function queues (fiqueue.c, 0xc63bb3f0 / 0xc63bb460). sisa_wrapper.dll runs every call into the cellular software
 * from the handler of 0x1e (0x80102550).
 */
static uint32_t c5_swi;

static void c5_swi_set(uint32_t value)
{
    c5_swi = value;
    for (int bit = 0; bit < 16; bit++) {
        c5_set_irq(0x12 + bit, (c5_swi >> bit) & 1);
    }
}

/*
 * The DSP. It is a TI C55x that runs its own program (flash area SOS*DSP0), which is not emulated. This stands in for its end of
 * the mailbox to the cellular software (MDI: hal_mdi.c 0xc63c82b8, hw_mdi_rap.c 0xc63c9020 / 0xc63c9080), so that the software
 * finds a DSP that is present and takes its messages. Symbian's requests to the audio part are answered (c5_dsp_audio); every
 * other request is only logged.
 *
 *   Doorbells: the ARM sets 0 (message sent), 2 (message taken) and 4 (start-up); the DSP sets 1 (message sent), 3 (message
 *   taken, only needed by a full mailbox) and 5 (start-up). The receiver clears the bit.
 *   Mailboxes in internal SRAM: +0x3ce0 to the DSP, +0x3df0 from it. The first word has the sender's write index (15:0) and, for
 *   the other direction, its read index (31:16), both 0..31; then 16 cells of 16 bytes. Byte 0xb of a cell has the flags: 4 =
 *   Phonet message, with 2 = long, payload in SDRAM at the offset in +0xc; 8 = control, kind in byte 0xa (1 start-up, 2 give back
 *   up to 3 buffers: offsets at +0, +4 and +0xc, which of them in byte 8). Offsets count from the start of the SDRAM. A long
 *   message from the DSP has the number of its block in the first word of the cell, in place of the start of the message, and
 *   a byte-reversed copy of it in the word before the message (0xc63c8120). The ARM gives blocks back by that number and stops
 *   the phone if two of three are the same (0xc63c8604). Here it is the block's offset.
 *   Start-up: the DSP sets 5, the ARM answers with 4, the DSP sets 5 again, the ARM clears the mailboxes and sends kind 1.
 *
 * A Phonet device is registered by its first message (pn_reg_host.c 0xc63cb3c0), and the start-up of the cellular software waits
 * for device 0x7c (PN_DEV_DSP_MAIN, 0xc63b484a). The first message of the real DSP is not known. Here it is the request for the
 * ISI version that every Phonet object answers (resource 0xf0, message 0x12).
 */
#define C5_DSP_IN       (C5_SRAM_BASE + 0x3ce0)
#define C5_DSP_OUT      (C5_SRAM_BASE + 0x3df0)
static QEMUTimer *c5_dsp_timer;

static void c5_dsp_kick(void)
{
    timer_mod(c5_dsp_timer, qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + 20 * SCALE_US);
}

static bool c5_dsp_send(const uint8_t *cell)
{
    uint32_t out = address_space_ldl_le(&address_space_memory, C5_DSP_OUT, MEMTXATTRS_UNSPECIFIED, NULL);
    uint32_t in = address_space_ldl_le(&address_space_memory, C5_DSP_IN, MEMTXATTRS_UNSPECIFIED, NULL);
    if (((out - (in >> 16)) & 0x1f) >= 16) {
        return false;
    }
    cpu_physical_memory_write(C5_DSP_OUT + 4 + 16 * (out & 0xf), cell, 16);
    address_space_stl_le(&address_space_memory, C5_DSP_OUT, deposit32(out, 0, 16, (out + 1) & 0x1f), MEMTXATTRS_UNSPECIFIED, NULL);
    c5_swi_set(c5_swi | 1 << 1);
    return true;
}

static bool c5_dsp_message(uint8_t *msg, size_t len)
{
    static unsigned slot;
    uint8_t cell[16] = { 0 };
    stw_be_p(msg + 4, len - 6);
    memcpy(cell, msg, MIN(len, 10));
    if (len <= 14) {
        memcpy(cell + 12, msg + 10, len > 10 ? len - 10 : 0);
        cell[0xb] = 4;
    } else {
        uint32_t at = C5_MDI + 0x20000 + 64 * (slot++ % 64);
        g_assert(len <= 60);
        stl_le_p(cell, at - C5_SDRAM_BASE);
        address_space_stl_be(&address_space_memory, at, at - C5_SDRAM_BASE, MEMTXATTRS_UNSPECIFIED, NULL);
        cpu_physical_memory_write(at + 4, msg, len);
        cell[0xb] = 0x16;
        stl_le_p(cell + 12, at - C5_SDRAM_BASE);
    }
    if (!c5_dsp_send(cell)) {
        qemu_log_mask(LOG_UNIMP, "dsp: no room for message %02x %02x\n", msg[3], msg[9]);
        return false;
    }
    return true;
}

/*
 * PCM streams between Symbian (aamdaif.dll, "raw M-DAIF audio link") and the DSP. A stream is one of the 4 ring buffers of 0x31:
 *   0 playback, 48 kHz stereo, 32-bit words holding 24-bit samples   1 recording, 48 kHz stereo, 16-bit
 *   2 voice playback, 8 or 16 kHz mono, 16-bit                       3 voice recording, the same
 * A buffer is an array of units of 480 samples (44.1/48 kHz), 320 (16 kHz) or 160 (8 kHz), all channels together, and inside a
 * unit the channels follow each other (APE 0x80b85786): 240 left, then 240 right.
 *   0x34  a stream, c position where valid data ends, 10 units after which to ask for more, 12 channels, 14 rate
 *   0x35  a stream, c position up to which the DSP has read: the ARM fills up and sends the next 0x34 (0x80b5c4aa)
 *   0x36  a stream, c position, 10 units after which to report     0x37  a, c position up to which the DSP has written
 * Positions are byte offsets in the buffer. The ARM sends one 0x34 / 0x36 for each 0x35 / 0x37 and one to start, always from
 * position 0. No message names the stream that stops (0x80b5bd32): the ARM just sends no more for it. Playing, the ARM fills up to
 * a lead beyond the last 0x35 and asks for the next report after half of it (0x80b5c3f8); it starts with 10 units and makes the
 * lead longer when the data comes too slowly, up to the whole buffer.
 *
 * Some clients (the voice recorder playing a clip) let the lead grow to the whole buffer on purpose (mode 2, 0x80b5be6c). Then the
 * ARM subscribes to the event 0x6a of resource 0x0b (0x809af2c4), sends 0x51 with a block 0x72 whose first word is 1
 * (0x809b31c6), and after a 0x35 it does nothing until the event comes (0x80b5c4aa, 0x80b5c686). Leaving the mode undoes both.
 * Nothing in the cellular software was found that sends the event, so the block 0x72 is assumed to switch it on in the DSP, and
 * it is assumed to follow each 0x35. The ARM only looks at its number (0x809af592).
 */
typedef struct C5Pcm {
    QEMUTimer *timer;
    SWVoiceOut *out;
    SWVoiceIn *in;
    uint8_t obj, chcode[2], ratecode[2];
    bool started;                       /* a 0x34 has come since the buffer was opened */
    uint32_t bytes, ch, hz, unit;       /* bytes per sample; bytes per unit */
    uint32_t pos, valid;                /* the DSP's position, and how much may still be read or written from there */
    uint32_t told;                      /* position in the last report */
    int64_t due;                        /* when the present unit ends, ns */
    uint32_t left;                      /* units until the next report, 0 = none is wanted */
} C5Pcm;

static const struct { uint32_t at, size; } c5_pcm_buf[4] = {
    { 0x0, 38400 }, { 0xa000, 19200 }, { 0xf000, 6400 }, { 0x11000, 6400 },
};
static C5Pcm c5_pcm[4];
static uint8_t c5_pcm_event;            /* Phonet object that waits for the event 0x6a, 0 = none */
static QEMUSoundCard c5_card;
static bool c5_card_ok;

static void c5_pcm_voice(void *opaque, int avail)
{
    /* the timer below moves the samples; QEMU only needs a callback to exist */
}

/* rate codes of Aamm.dll 0x809b3928; false if the machine does not know the rate */
static bool c5_pcm_format(int n, const uint8_t *channels, const uint8_t *rate)
{
    C5Pcm *s = &c5_pcm[n];
    uint32_t hz, bytes = n == 0 ? 4 : 2, ch = lduw_be_p(channels) + 1;
    switch (lduw_be_p(rate)) {
    case 0x002: hz = 8000; break;
    case 0x010: hz = 16000; break;
    case 0x100: hz = 44100; break;
    case 0x200: hz = 48000; break;
    default: return false;
    }
    if (ch > 2 || c5_pcm_buf[n].size % (bytes * (hz >= 44100 ? 480 : hz / 50))) {
        return false;
    }
    memcpy(s->chcode, channels, 2);
    memcpy(s->ratecode, rate, 2);
    if (s->hz == hz && s->ch == ch) {
        return true;
    }
    s->hz = hz;
    s->ch = ch;
    s->bytes = bytes;
    s->unit = bytes * (hz >= 44100 ? 480 : hz / 50);
    if (c5_card_ok) {
        struct audsettings as = { .freq = hz, .nchannels = ch, .fmt = AUDIO_FORMAT_S16, .endianness = HOST_BIG_ENDIAN };
        if (n & 1) {
            s->in = AUD_open_in(&c5_card, s->in, n == 1 ? "record" : "voice-in", s, c5_pcm_voice, &as);
        } else {
            s->out = AUD_open_out(&c5_card, s->out, n == 0 ? "play" : "voice-out", s, c5_pcm_voice, &as);
        }
    }
    return true;
}

static void c5_pcm_stop(int n)
{
    C5Pcm *s = &c5_pcm[n];
    timer_del(s->timer);
    s->valid = s->left = s->pos = s->told = 0;
    s->started = false;
    AUD_set_active_out(s->out, 0);
    AUD_set_active_in(s->in, 0);
}

static void c5_pcm_report(int n)
{
    C5Pcm *s = &c5_pcm[n];
    uint8_t m[0x14] = { 0x12, 0x6c, 0x7c, 0xf3, 0, 0, s->obj, 0, 0, n & 1 ? 0x37 : 0x35 };
    stw_be_p(m + 0xa, n);
    stl_be_p(m + 0xc, s->pos);
    memcpy(m + 0x10, s->chcode, 2);
    memcpy(m + 0x12, s->ratecode, 2);
    if (c5_dsp_message(m, n & 1 ? 0x14 : 0x10)) {
        s->told = s->pos;
        s->left = 0;
        if (!(n & 1) && c5_pcm_event) {
            uint8_t e[0xc] = { 0x12, 0x6c, 0x7c, 0x0b, 0, 0, c5_pcm_event, 0, 0, 0x6a };
            c5_dsp_message(e, sizeof(e));
        }
    } else {
        s->left = 1;                    /* the mailbox is full: again after the next unit */
    }
}

/* one unit has passed */
static void c5_pcm_unit(void *opaque)
{
    int n = (intptr_t)opaque;
    C5Pcm *s = &c5_pcm[n];
    uint32_t frames = s->unit / (s->bytes * s->ch);
    uint8_t raw[1920];
    int16_t pcm[960] = { 0 };
    if (s->valid < s->unit) {                              /* stopped, or the ARM is late: keep the position, see c5_pcm_request */
        s->valid = 0;
        AUD_set_active_out(s->out, 0);
        AUD_set_active_in(s->in, 0);
        return;
    }
    if (n & 1) {
        if (s->in) {
            AUD_read(s->in, pcm, frames * s->ch * 2);      /* what is missing stays silent */
        }
        for (uint32_t c = 0; c < s->ch; c++) {
            for (uint32_t i = 0; i < frames; i++) {
                stw_le_p(raw + 2 * (c * frames + i), pcm[i * s->ch + c]);
            }
        }
        cpu_physical_memory_write(C5_MDI + c5_pcm_buf[n].at + s->pos, raw, s->unit);
    } else {
        cpu_physical_memory_read(C5_MDI + c5_pcm_buf[n].at + s->pos, raw, s->unit);
        for (uint32_t c = 0; c < s->ch; c++) {
            for (uint32_t i = 0; i < frames; i++) {
                const uint8_t *p = raw + s->bytes * (c * frames + i);
                int64_t v = s->bytes == 4 ? ((int64_t)(int32_t)ldl_le_p(p) + 0x80) >> 8 : (int16_t)lduw_le_p(p);
                pcm[i * s->ch + c] = MIN(MAX(v, INT16_MIN), INT16_MAX);
            }
        }
        if (s->out) {
            AUD_write(s->out, pcm, frames * s->ch * 2);
        }
    }
    s->valid -= s->unit;
    s->pos = (s->pos + s->unit) % c5_pcm_buf[n].size;
    s->due += muldiv64(frames, NANOSECONDS_PER_SECOND, s->hz);     /* timer_expire_time_ns() is -1 inside the callback */
    timer_mod(s->timer, s->due);
    if (s->left && --s->left == 0) {
        c5_pcm_report(n);
    }
}

static void c5_pcm_run(int n)
{
    C5Pcm *s = &c5_pcm[n];
    if (!timer_pending(s->timer)) {
        AUD_set_active_out(s->out, 1);
        AUD_set_active_in(s->in, 1);
        s->due = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + muldiv64(s->unit / (s->bytes * s->ch), NANOSECONDS_PER_SECOND, s->hz);
        timer_mod(s->timer, s->due);
    }
}

/* 0x34 and 0x36; the answer comes later, from c5_pcm_unit */
static void c5_pcm_request(const uint8_t *req, size_t len)
{
    unsigned n = lduw_be_p(req + 0xa);
    uint32_t end = ldl_be_p(req + 0xc), size;
    C5Pcm *s;
    uint32_t wanted = lduw_be_p(req + 0x10);
    bool play = req[9] == 0x34;
    if (n > 3 || play == (n & 1) || len < (play ? 0x16 : 0x12) || end > c5_pcm_buf[n].size ||
        (play && !c5_pcm_format(n, req + 0x12, req + 0x14)) || !c5_pcm[n].hz) {
        qemu_log_mask(LOG_GUEST_ERROR, "dsp: bad audio request %02x, stream %u, position 0x%x\n", req[9], n, end);
        return;
    }
    s = &c5_pcm[n];
    size = c5_pcm_buf[n].size;
    end %= size;
    s->obj = req[7];
    if (play) {
        /*
         * A link starts at 0 again without telling. It is a new start if the last 0x34 has not been answered yet, or if the end is
         * not one lead (twice the wanted units, or one more) beyond the last 0x35 but is one beyond 0. If the last 0x35 was for
         * position 0 the two look the same; it then counts as a new start when the buffer has been dry for as long as it is.
         */
        uint32_t lead = (end + size - s->told) % size, units = size / s->unit;
        int64_t dry = s->valid ? 0 : qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) - s->due;
        lead = lead ? lead / s->unit : units;
        if (!s->started || s->left || (lead / 2 != wanted && (end ? end / s->unit : units) / 2 == wanted) ||
            (!s->told && dry > muldiv64(size / (s->bytes * s->ch), NANOSECONDS_PER_SECOND, s->hz))) {
            s->pos = s->told = 0;
        }
        s->valid = (end + size - s->pos) % size;
        s->valid = s->valid ? s->valid : size;
    } else {
        /* the ARM gives back what the last 0x37 reported, plus a whole buffer: the same offset (0x80b5c2a4) */
        if (!s->started || s->left || end != s->told) {
            s->pos = s->told = end;
        }
        s->valid = size - (s->pos + size - end) % size;
    }
    s->started = true;
    /* counted from the last report, so that a late ARM does not delay the next one */
    s->left = MAX((int)(wanted - (s->pos + size - s->told) % size / s->unit), 1);
    c5_pcm_run(n);
}

/*
 * Tone generator of the DSP: key tones, warning tones, DTMF. The audio server of the cellular software (object 0x2d) starts and
 * stops it with message 0 of resource 0xf3 (built in 0xc630895e), 22 bytes from the transaction number on:
 *   a flags: bit 0 = a tone is on, 0 stops it   c amplitude (table 0xc6662726)   e, 10, 12, 14 up to 4 frequencies in quarters of
 *   a Hz, at most 16000 (0xc630892c; notes 0xc666315a, DTMF pairs 0xc6662a68)   16 four words, always 0, ff0a, ff00 or 3f50, a
 * Bit 1 of the flags, the bits e0 and the last four words are not known. That amplitude 0x10000 is full scale is assumed. The tone
 * stops at its next zero crossing so that it does not click.
 */
#define C5_TONE_HZ      48000
static struct {
    QEMUTimer *timer;
    SWVoiceOut *out;
    double phase[4], step[4], amplitude;        /* in periods; of an S16 sample */
    int64_t start;
    uint64_t done;                              /* samples given to QEMU since start */
    bool on;
} c5_tone;

static void c5_tone_play(void)
{
    uint64_t due = muldiv64(qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) - c5_tone.start, C5_TONE_HZ, NANOSECONDS_PER_SECOND);
    int16_t pcm[480];
    int n = 0;
    while (c5_tone.done < due) {
        double v = 0;
        for (int i = 0; i < 4; i++) {
            v += sin(2 * M_PI * c5_tone.phase[i]);
            c5_tone.phase[i] += c5_tone.step[i];
            c5_tone.phase[i] -= floor(c5_tone.phase[i]);
        }
        pcm[n++] = MIN(MAX(v * c5_tone.amplitude, INT16_MIN), INT16_MAX);
        c5_tone.done++;
        if (n == ARRAY_SIZE(pcm) || c5_tone.done == due) {
            AUD_write(c5_tone.out, pcm, n * 2);
            n = 0;
        }
    }
}

static void c5_tone_stop(void)
{
    int16_t pcm[C5_TONE_HZ / 100];
    int n = 0;
    double last = 0;
    if (!c5_tone.on) {
        return;
    }
    c5_tone_play();
    while (n < ARRAY_SIZE(pcm)) {               /* at most 10 ms more */
        double v = 0;
        for (int i = 0; i < 4; i++) {
            v += sin(2 * M_PI * (c5_tone.phase[i] + n * c5_tone.step[i]));
        }
        if (v * last <= 0 && n) {
            break;
        }
        last = v;
        pcm[n++] = MIN(MAX(v * c5_tone.amplitude, INT16_MIN), INT16_MAX);
    }
    AUD_write(c5_tone.out, pcm, n * 2);
    AUD_set_active_out(c5_tone.out, 0);
    timer_del(c5_tone.timer);
    c5_tone.on = false;
}

static void c5_tone_timer(void *opaque)
{
    c5_tone_play();
    timer_mod(c5_tone.timer, qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + 5 * SCALE_MS);
}

static void c5_tone_request(const uint8_t *req)
{
    c5_tone_stop();
    if (!(lduw_be_p(req + 0xa) & 1) || !c5_tone.out) {
        return;
    }
    c5_tone.amplitude = lduw_be_p(req + 0xc) / 2.0;
    for (int i = 0; i < 4; i++) {
        c5_tone.phase[i] = 0;
        c5_tone.step[i] = lduw_be_p(req + 0xe + 2 * i) / 4.0 / C5_TONE_HZ;
    }
    c5_tone.start = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    c5_tone.done = 0;
    c5_tone.on = true;
    AUD_set_active_out(c5_tone.out, 1);
    timer_mod(c5_tone.timer, c5_tone.start + 5 * SCALE_MS);
}

/* is a sound being played or recorded? */
static bool c5_pcm_busy(void)
{
    for (int n = 0; n < 4; n++) {
        if (timer_pending(c5_pcm[n].timer)) {
            return true;
        }
    }
    return c5_tone.on;
}

static void c5_pcm_init(MachineState *machine)
{
    struct audsettings tone = { .freq = C5_TONE_HZ, .nchannels = 1, .fmt = AUDIO_FORMAT_S16, .endianness = HOST_BIG_ENDIAN };
    if (machine->audiodev) {
        c5_card.state = audio_state_by_name(machine->audiodev, &error_abort);
        c5_card_ok = AUD_register_card("nokia-c5", &c5_card, &error_abort);
        c5_tone.out = AUD_open_out(&c5_card, NULL, "tones", NULL, c5_pcm_voice, &tone);
    }
    for (int n = 0; n < 4; n++) {
        c5_pcm[n].timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, c5_pcm_unit, (void *)(intptr_t)n);
    }
    c5_tone.timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, c5_tone_timer, NULL);
}

/*
 * Audio requests of Symbian (resource 0xf3), as sent and as their answers are read by Aamm.dll (from 0x809b2578). Offsets are
 * from the start of the Phonet header: 7 sender object, 8 transaction, 9 message; the numbers are big endian.
 *
 *   0x30 where the PCM buffers are     0x31: offsets of 4 buffers in the SDRAM at 0xc, their sizes at 0x1c (aamdaif.dll maps them and
 *                                      divides the sizes by 1920, 960, 320 or 640 bytes: 5 ms at 48 kHz stereo, 20 ms for voice)
 *   0x32 connect  a stream, c, e channels, 10, 12 rate, 14        0x33: a, c, e rate
 *   0x34 start    a stream, c (32 bits), 10, 12 channels, 14 rate 0x35: a, c (32 bits)
 *   0x36 stop     a stream, c (32 bits), 10                       0x37: a, c (32 bits), 10 channels, 12 rate
 *   0x3b, 0x3d    a stream, c                                     0x3c, 0x3e: a, c
 *   0x3f, 0x41                                                    0x40, 0x42: a
 *   0x51 sound processing                                         0x52: a number of blocks that failed
 *
 * The names of the messages are guesses. The addresses are the DSP's own choice; the sizes of the real DSP are not known (here
 * 200 ms for the first two buffers, 200 ms at 16 kHz for the others). Nothing is played yet.
 */
static void c5_dsp_audio(const uint8_t *req, size_t len)
{
    uint8_t m[0x2c] = { 0x12, 0x6c, 0x7c, 0xf3, 0, 0, req[7], 0, req[8], req[9] + 1 };
    size_t n;
    switch (req[9]) {
    case 0x30:
        for (int i = 0; i < 4; i++) {
            stl_be_p(m + 0xc + 4 * i, C5_MDI - C5_SDRAM_BASE + c5_pcm_buf[i].at);
            stl_be_p(m + 0x1c + 4 * i, c5_pcm_buf[i].size);
        }
        n = 0x2c;
        break;
    case 0x32:                                            /* c: 2 opens, 0 and 1 close */
        if (lduw_be_p(req + 0xa) < 4) {
            c5_pcm_stop(lduw_be_p(req + 0xa));
            if (lduw_be_p(req + 0xc) == 2 && !c5_pcm_format(lduw_be_p(req + 0xa), req + 0xe, req + 0x12)) {
                qemu_log_mask(LOG_UNIMP, "dsp: format of stream %u is not known\n", lduw_be_p(req + 0xa));
            }
        }
        memcpy(m + 0xa, req + 0xa, 4);
        memcpy(m + 0xe, req + 0x12, 2);
        n = 0x10;
        break;
    case 0x34:
    case 0x36:
        c5_pcm_request(req, len);
        return;
    case 0x3b:
    case 0x3d:
        memcpy(m + 0xa, req + 0xa, req[9] == 0x3b ? 4 : 2);
        n = 0x10;
        break;
    case 0x3f:
    case 0x41:
        n = 0xc;
        break;
    case 0x51:
        if (len >= 0x16 && lduw_be_p(req + 0xe) == 1 && lduw_be_p(req + 0x10) == 0x72) {
            c5_pcm_event = lduw_be_p(req + 0x14) ? req[7] : 0;
        }
        n = 0xc;
        break;
    default:
        qemu_log_mask(LOG_UNIMP, "dsp: audio request %02x (%zu bytes) is not known\n", req[9], len);
        return;
    }
    c5_dsp_message(m, n);
}

static void c5_dsp_step(void *opaque)
{
    static const uint8_t hello[16] = {
        0x12, 0x00, 0x7c, 0xf0, 0x00, 0x06, 0x00, 0x00,   /* medium MDI, receiver, sender, resource, length, objects */
        0x01, 0x12, 0x00, 0x04, 0x00, 0x00,               /* transaction, message, -, flags, data */
    };
    if (c5_swi & 1 << 4) {
        if (c5_swi & 1 << 5) {                            /* the first one is not taken yet */
            c5_dsp_kick();
            return;
        }
        c5_swi_set((c5_swi & ~(1 << 4)) | 1 << 5);
    }
    if (!(c5_swi & 1 << 0)) {
        return;
    }
    c5_swi_set(c5_swi & ~(1 << 0));
    for (;;) {
        uint32_t in = address_space_ldl_le(&address_space_memory, C5_DSP_IN, MEMTXATTRS_UNSPECIFIED, NULL);
        uint32_t out = address_space_ldl_le(&address_space_memory, C5_DSP_OUT, MEMTXATTRS_UNSPECIFIED, NULL);
        uint32_t read = (out >> 16) & 0x1f;
        uint8_t cell[16], reply[16] = { 0 }, msg[64] = { 0 };
        bool sent = true;
        if (read == (in & 0x1f)) {
            break;
        }
        cpu_physical_memory_read(C5_DSP_IN + 4 + 16 * (read & 0xf), cell, sizeof(cell));
        if (cell[0xb] & 8) {
            if (cell[0xa] == 1) {
                sent = c5_dsp_send(hello);
            }
        } else if (cell[0xb] & 2) {
            cpu_physical_memory_read(C5_SDRAM_BASE + ldl_le_p(cell + 0xc), msg, sizeof(msg));
            memcpy(reply, cell + 0xc, 4);                 /* the buffer goes back to the cellular software */
            reply[8] = 1;
            reply[0xa] = 2;
            reply[0xb] = 8;
            sent = c5_dsp_send(reply);
        }
        if (!sent) {                                      /* the way back is full: go on when the ARM has made room */
            c5_swi_set(c5_swi | 1 << 0);
            return;
        }
        if ((cell[0xb] & 0xa) == 2 && cell[2] == 0 && cell[3] == 0xf3 && msg[7] == 0x2d && msg[9] == 0 && lduw_be_p(cell + 4) == 0x18) {
            c5_tone_request(msg);
        }
        if (!(cell[0xb] & 0xa) && cell[3] == 0xda) {
            /*
             * The watchdog of the cellular software (0xc63b7f5c) asks the DSP every 8th time whether it is alive and resets the
             * phone when no message with the same resource comes back (timer 0xdb, 0xc63c7b30, 0xc63c7c16, 0xc63c7d68). The rest of
             * the answer is not looked at there; a copy of the request is assumed.
             */
            uint8_t alive[16] = { 0x12, cell[2], cell[1], 0xda, 0, 4, [0xb] = 4 };
            c5_dsp_send(alive);
        }
        if (!(cell[0xb] & 8) && cell[2] == 0x6c && cell[3] == 0xf3) {
            if (!(cell[0xb] & 2)) {
                memcpy(msg, cell, 10);
                memcpy(msg + 10, cell + 12, 4);
            }
            c5_dsp_audio(msg, lduw_be_p(cell + 4) + 6);
        }
        qemu_log_mask(LOG_UNIMP, "dsp: %08x %08x %08x %08x\n", ldl_be_p(cell), ldl_be_p(cell + 4), ldl_be_p(cell + 8),
                      ldl_be_p(cell + 12));
        address_space_stl_le(&address_space_memory, C5_DSP_OUT, deposit32(address_space_ldl_le(&address_space_memory, C5_DSP_OUT,
                             MEMTXATTRS_UNSPECIFIED, NULL), 16, 16, (read + 1) & 0x1f), MEMTXATTRS_UNSPECIFIED, NULL);
    }
}

/*
 * Timers at 0x20040180. Timer n counts down at +0x20 + 4 n and goes on below zero; writing +0x40 + 4 n adds to the count (the
 * register reads 0 once it has been added) and its interrupt 0x22 + n is asserted while the count is not positive. That is
 * how both users treat them:
 *   timer 1, IRQ 0x23: the kernel tick. karap.dll starts it with 0x1e00 (0x8009c2d4) and its handler (0x8009b778) adds 0x1e00
 *   timer 2, IRQ 0x24: the cellular software's hal_timer.c (0xc63d60cc), which reads the count as signed and uses
 *                      us * 384 / 40 counts, so it runs at 9.6 MHz = 38.4 MHz / 4
 * The kernel tick is 1 ms if timer 1 runs at 38.4 MHz / 5 = 7.68 MHz, which is assumed (0x20040188 is set to 4).
 */
#define C5_TIMER_BASE   0x20040180
#define C5_NTIMER       4
static struct {
    QEMUTimer *timer;
    int64_t zero;             /* when the count is 0, ns */
    bool started;
} c5_timer[C5_NTIMER + 1];

/*
 * The cellular OS has a timer of its own for its time-outs (os_hw_timer_gpt.c, 0xc63baa7c): the same kind of down-counter, at
 * 8192 Hz, count at +0x28, add at +0x48 (+0x68 not zero: the write is not done yet), interrupt 0xf6 (0xc63bacba). It is entry
 * C5_NTIMER here. The other counters of the block are not modelled.
 */
#define C5_GPT          0x20033600

static uint32_t c5_timer_hz(int n)
{
    return n == C5_NTIMER ? 8192 : n == 1 ? 7680000 : 9600000;
}

static int32_t c5_timer_count(int n)
{
    int64_t left = c5_timer[n].zero - qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    if (!c5_timer[n].started) {
        return 0;
    }
    return left >= 0 ? (int32_t)muldiv64(left, c5_timer_hz(n), NANOSECONDS_PER_SECOND)
                     : -(int32_t)muldiv64(-left, c5_timer_hz(n), NANOSECONDS_PER_SECOND);
}

static void c5_timer_expire(void *opaque)
{
    int n = (intptr_t)opaque;
    c5_set_irq(n == C5_NTIMER ? 0xf6 : 0x22 + n, 1);
}

static void c5_timer_write(int n, int32_t value, bool add)
{
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    int64_t ns = (int64_t)value * NANOSECONDS_PER_SECOND / c5_timer_hz(n);
    c5_timer[n].zero = (add && c5_timer[n].started ? c5_timer[n].zero : now) + ns;
    c5_timer[n].started = true;
    c5_set_irq(n == C5_NTIMER ? 0xf6 : 0x22 + n, c5_timer[n].zero <= now);
    if (c5_timer[n].zero > now) {
        timer_mod(c5_timer[n].timer, c5_timer[n].zero);
    } else {
        timer_del(c5_timer[n].timer);
    }
}

/*
 * A RAPU register window: every register keeps what was last written (configuration registers read back), each access is
 * logged under -d unimp the first time it is seen, and the status bits the firmware waits for are forced (c5_status).
 */
typedef struct {
    MemoryRegion mr;
    const char *name;
    hwaddr base;
    uint32_t *regs;
    uint8_t *seen;
} C5Window;

/* Status bits the firmware polls, found by tracing where it spins. */
/*
 * Clock and power registers from 0x20033080: groups of 0x10 with the state at +0, "set bits" at +4 and "clear bits" at +8.
 * The CPU clock as karap.dll (0x8009af8c) computes it and power_resources.dll (0x800aafc4, 0x800aaec0) switches it:
 *   0x20033090 bit 4   0 = PLL 1 (0x20032604), 1 = PLL 2 (0x20032644, set to 192 MHz by ecust.dll)
 *   0x200330b0 bit 10  doubles the PLL 1 clock
 *   0x20033100 bit 7   PLL 1 off
 * A PLL gives 38.4 MHz x M / (N + 1) with M in bits 15:5 and N in bits 4:0.
 */
#define C5_CLOCK_BASE   0x20033080
#define C5_CLOCK_END    0x200331f0
#define C5_PLL(m, n)    ((m) << 5 | (n))
static bool c5_pll1_off;

static uint32_t c5_status(hwaddr addr, uint32_t value)
{
    if (addr == C5_INTC_BASE + 0x08) {
        return c5_intc_vector();
    }
    if (addr == C5_INTC_BASE + 0x90) {
        return c5_intc.lock;
    }
    if (addr == 0x20040280) {
        return c5_swi;
    }
    if (addr == C5_INTC_BASE + 0x48 || (addr >= 0x20033400 && addr < 0x20033540 && (addr & 0x3f) == 0x3c)) {
        return 0xffffffff;
    }
    if (addr == C5_GPT + 0x28) {
        return c5_timer_count(C5_NTIMER);
    }
    if (addr == C5_GPT + 0x48 || addr == C5_GPT + 0x68) {
        return 0;
    }
    if (addr >= C5_TIMER_BASE + 0x20 && addr < C5_TIMER_BASE + 0x20 + 4 * C5_NTIMER) {
        return c5_timer_count((addr - C5_TIMER_BASE - 0x20) >> 2);
    }
    if (addr >= C5_TIMER_BASE + 0x40 && addr < C5_TIMER_BASE + 0x40 + 4 * C5_NTIMER) {
        return 0;
    }
    /*
     * DMA controller channels at 0x20040780 + n * 0x400 (dma.dll, base pointer 0xc80045b8): writing 2 to +0x480 must read
     * back 0x6e (0x800aeef8, assert DMAPSL 1744), the channel's ready state.
     */
    if (addr >= 0x20040c00 && addr < 0x20040c00 + 6 * 0x400 && ((addr - 0x20040c00) & 0x3ff) == 0 && value == 2) {
        return 0x6e;
    }
    /*
     * Cellular timer at 0x20033340: +0x0c counts and wraps at 0x494 (delay loop 0xc63d6cae), +0x10 counts the wraps (the
     * cellular software waits for it to move, 0xc63eabb8). Its rate is not known; one count per microsecond is assumed.
     */
    if (addr == 0x2003334c) {
        return (qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) / 1000) % 0x494;
    }
    if (addr == 0x20033350) {
        return qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) / 1000 / 0x494;
    }
    if (addr == 0x20024034 || addr == 0x2002434c || addr == C5_SHAM_BASE + 0x64) {
        return 1;                      /* DES, AES, SHA reset done */
    }
    if (addr == 0x2002045c || addr == 0x2002065c || addr == 0x20020a5c) {
        return 1;                      /* SPI 1..3: ready after the reset made by writing 0 here (spi1.dll 0x80157800) */
    }
    if (addr == 0x20042c40) {
        return 0;                      /* cpumonitor.dll's measurement, started with 1 here: finished (0x80112efc) */
    }
    switch (addr) {
    /*
     * ASIC version: write 0xa to 0x20030300, read the version (bootstrap 0x80001a44; major 19:16, minor 15:12, eco 11:8). The
     * kernel (0x8010cff8) applies a workaround for 0x1004 and 0x2007 and the cellular software (0xc636aae8) has its own code
     * for 0x1004, 0x2007, 0x1104 and 0x2107, calling into the mask ROM for any other chip. The C5's real value is not known;
     * 0x2107, the newest the software knows, keeps it out of the mask ROM, which is not emulated.
     */
    case 0x20030300:
        return value == 0xa ? 0x2107 : value;
    case 0x2003264c:          /* PLL control (ecust.dll 0x800a1970): bit 4 = locked */
        return value | 0x10;
    /*
     * ARM clock, see C5_CLOCK_BASE: PLL 2 is always locked and usable (0x20033130 bit 14); PLL 1 is locked (0x200331f0 bit 3)
     * and usable (0x20033120 bit 1) unless it is switched off.
     */
    case 0x20033130:
        return value | 0x4400;   /* bit 10: running again after sleep, waited for with 0x20033120 bits 15:14 clear (power.dll 0x8011002c) */
    case 0x20033120:
        return value | (c5_pll1_off ? 0 : 0x2);
    case 0x200331f0:
        return value | (c5_pll1_off ? 0 : 0x8);
    case 0x40000014:          /* XTI trace controller status (bootstrap 0x80001cd4, kernel): bit 1 = idle / ready */
        return value | 0x2;
    }
    return value;
}

/* XTI trace port (Nokia's debug trace): the kernel writes its console bytes here, framed by 0xc0 headers. */
static void c5_xti(hwaddr addr, uint8_t byte)
{
    if (byte == 0xc0 || byte == 0xe0 || byte == 0xe2) {   /* frame start / end markers (ecust.dll 0x800a14a8) */
        return;
    }
    if (byte == 0) {
        byte = '\n';
    }
    if (byte == '\n' || byte == '\t' || (byte >= 0x20 && byte < 0x7f)) {
        fputc(byte, stderr);
        if (byte == '\n') {
            fflush(stderr);
        }
    }
}

/*
 * TI bq24150 USB charger (datasheet SLUS824), I2C address 0x6b. The cellular software's driver em_hal_cha_usb_bq24150 reads
 * it on the bus at 0x20032500 and accepts vendor 2 with part 0 or 1 and revision 1..3 (0xc63332d0). It also has a driver for
 * the bq24156; which of the two the C5 has, and its revision, are not known: part 0 revision 3 is assumed. The registers
 * start at the datasheet's reset values with no USB power, and the register address goes up after each byte.
 */
static struct C5Slave {
    uint8_t address, reg[5], pointer;
} c5_slaves[] = {
    { .address = 0x6b, .reg = { 0x40, 0x30, 0x0a, 0x43, 0x89 } },
    /*
     * TI TPA6130A2 headphone amplifier (hw_audio_tpa6130.c 0xc6307c04): 1 control, 2 volume and mute, 3 output impedance, 4
     * version, which reads 2 (Linux tpa6130a2.c knows 1 and 2, the cellular software takes both). Register 0 does not exist.
     */
    { .address = 0x60, .reg = { 0, 0, 0xc0, 0, 2 } },
};

/* Both are on the bus at 0x20032500. */
static struct C5Slave *c5_slave(int bus, uint32_t address)
{
    for (int i = 0; bus == 2 && i < ARRAY_SIZE(c5_slaves); i++) {
        if (c5_slaves[i].address == address) {
            return &c5_slaves[i];
        }
    }
    return NULL;
}

static void c5_slave_write(struct C5Slave *s, uint8_t value, bool first)
{
    if (first) {
        s->pointer = value;
        return;
    }
    uint8_t n = s->pointer++;
    if (s->address == 0x60) {
        if (n >= 1 && n <= 3) {
            s->reg[n] = value;
        }
    } else if (n == 0) {
        s->reg[0] = (s->reg[0] & ~0x40) | (value & 0x40);   /* EN_STAT; bit 7 resets the timer */
    } else if (n == 4) {
        s->reg[4] = value | 0x80;                           /* bit 7 is reset and reads 1 */
        if (value & 0x80) {
            s->reg[1] = 0x30;
            s->reg[2] = 0x0a;
            s->reg[4] = 0x89;
        }
    } else if (n < 3) {
        s->reg[n] = value;
    }
}

static uint8_t c5_slave_read(struct C5Slave *s)
{
    uint8_t n = s->pointer++;
    return n < ARRAY_SIZE(s->reg) ? s->reg[n] : 0;
}

/*
 * The three I2C controllers are TI's OMAP3 HS-I2C block (OMAP34xx TRM chapter 18; Linux i2c-omap.c), found from the register
 * use in i2c0.dll and in the cellular software (hal_i2c_hsi2c.c 0xc63e799c, interrupts in 0xc63e8ada and 0xc63e8c2e):
 *   +0x04 IE, +0x08 STAT (write 1 to clear), +0x10 SYSS (bit 0 reset done), +0x14 BUF (bits 5:0 transmit and 13:8 receive
 *   threshold - 1), +0x18 CNT, +0x1c DATA, +0x20 SYSC (bit 1 reset), +0x24 CON (bit 0 start, 1 stop, 9 transmit, 10 master,
 *   15 enable), +0x2c slave address, +0x40 BUFSTAT (bits 5:0 bytes still to write, 13:8 bytes to read).
 * Bytes move at once. XRDY and RRDY come back after they are cleared for as long as a whole threshold of bytes is left. XDR
 * and RDR are set once, when less than that is left: the software clears RDR before it reads the bytes. A start to an
 * absent slave is answered with "no acknowledge", for a transmission after the first bytes are in the FIFO: the controller asks
 * for them while it sends the address, and the software counts them for its retry (0xc63e87ca).
 */
#define C5_I2C_STAT_NACK  (1 << 1)
#define C5_I2C_STAT_ARDY  (1 << 2)
#define C5_I2C_STAT_RRDY  (1 << 3)
#define C5_I2C_STAT_XRDY  (1 << 4)
#define C5_I2C_STAT_BF    (1 << 8)
#define C5_I2C_STAT_RDR   (1 << 13)
#define C5_I2C_STAT_XDR   (1 << 14)
static struct {
    hwaddr base;
    int irq;
    uint32_t ie, stat, buf, cnt, left;
    bool active, transmit, first, stop, drained;
    struct C5Slave *slave;
} c5_i2c[] = {
    { 0x20032200, 0x96 },   /* i2c0.dll 0x800b32f0 */
    { 0x20032300, 0x99 },
    { 0x20032500, 0xd3 },
};

static void c5_i2c_update(int i)
{
    if (c5_i2c[i].active && !c5_i2c[i].slave &&
        (!c5_i2c[i].transmit || !c5_i2c[i].left ||
         c5_i2c[i].cnt - c5_i2c[i].left > extract32(c5_i2c[i].buf, 0, 6))) {
        c5_i2c[i].active = false;
        c5_i2c[i].stat &= ~(C5_I2C_STAT_XRDY | C5_I2C_STAT_XDR);
        c5_i2c[i].stat |= C5_I2C_STAT_NACK | C5_I2C_STAT_ARDY;
    } else if (c5_i2c[i].active && c5_i2c[i].left) {
        uint32_t threshold = extract32(c5_i2c[i].buf, c5_i2c[i].transmit ? 0 : 8, 6) + 1;
        if (c5_i2c[i].left >= threshold) {
            c5_i2c[i].stat |= c5_i2c[i].transmit ? C5_I2C_STAT_XRDY : C5_I2C_STAT_RRDY;
        } else if (!c5_i2c[i].drained) {
            c5_i2c[i].drained = true;
            c5_i2c[i].stat |= c5_i2c[i].transmit ? C5_I2C_STAT_XDR : C5_I2C_STAT_RDR;
        }
    } else if (c5_i2c[i].active) {
        c5_i2c[i].active = false;
        c5_i2c[i].stat &= ~(C5_I2C_STAT_XRDY | C5_I2C_STAT_RRDY | C5_I2C_STAT_XDR | C5_I2C_STAT_RDR);
        c5_i2c[i].stat |= C5_I2C_STAT_ARDY | (c5_i2c[i].stop ? C5_I2C_STAT_BF : 0);
    }
    c5_set_irq(c5_i2c[i].irq, (c5_i2c[i].stat & c5_i2c[i].ie) != 0);
}

/* Returns true when the register is handled here; the others keep their value in the window. */
static bool c5_i2c_access(hwaddr addr, bool write, uint32_t *value, uint32_t slave)
{
    for (int i = 0; i < ARRAY_SIZE(c5_i2c); i++) {
        if (addr < c5_i2c[i].base || addr >= c5_i2c[i].base + 0x80) {
            continue;
        }
        switch (addr - c5_i2c[i].base) {
        case 0x04:
            if (write) {
                c5_i2c[i].ie = *value;
            }
            *value = c5_i2c[i].ie;
            break;
        case 0x08:
            if (write) {
                c5_i2c[i].stat &= ~*value;
            }
            *value = c5_i2c[i].stat;
            break;
        case 0x10:
            *value = 1;
            break;
        case 0x14:
            if (write) {
                c5_i2c[i].buf = *value & ~0x4040;   /* the FIFO clear bits read 0 */
            }
            *value = c5_i2c[i].buf;
            break;
        case 0x18:
            if (write) {
                c5_i2c[i].cnt = *value & 0xffff;
            }
            return false;
        case 0x1c:
            if (!c5_i2c[i].active || !c5_i2c[i].left || c5_i2c[i].transmit != write) {
                return false;
            }
            if (write) {
                qemu_log_mask(LOG_UNIMP, "i2c%d: -> %02x\n", i, *value & 0xff);
                if (c5_i2c[i].slave) {
                    c5_slave_write(c5_i2c[i].slave, *value, c5_i2c[i].first);
                }
                c5_i2c[i].first = false;
            } else {
                *value = c5_i2c[i].slave ? c5_slave_read(c5_i2c[i].slave) : 0;
                qemu_log_mask(LOG_UNIMP, "i2c%d: <- %02x\n", i, *value);
            }
            c5_i2c[i].left--;
            break;
        case 0x20:
            if (write && (*value & 2)) {
                c5_i2c[i].ie = c5_i2c[i].stat = 0;
                c5_i2c[i].active = false;
            }
            return false;
        case 0x24:
            if (write && !(*value & 0x8000)) {
                c5_i2c[i].active = false;
                c5_i2c[i].stat = 0;
            } else if (write && (*value & 1)) {
                c5_i2c[i].slave = c5_slave(i, slave);
                qemu_log_mask(LOG_UNIMP, "i2c%d: start %s slave 0x%02x, %u bytes%s\n", i,
                              *value & (1 << 9) ? "write" : "read ", slave, c5_i2c[i].cnt,
                              c5_i2c[i].slave ? "" : ": no such device");
                c5_i2c[i].active = c5_i2c[i].first = true;
                c5_i2c[i].drained = false;
                c5_i2c[i].transmit = (*value >> 9) & 1;
                c5_i2c[i].stop = (*value >> 1) & 1;
                c5_i2c[i].left = c5_i2c[i].cnt;
            } else if (write && (*value & 2)) {
                c5_i2c[i].stat |= C5_I2C_STAT_BF;
            } else {
                return false;
            }
            *value &= ~3;
            c5_i2c_update(i);
            return false;
        case 0x40:
            *value = c5_i2c[i].active ? MIN(c5_i2c[i].left, 63) << (c5_i2c[i].transmit ? 0 : 8) : 0;
            break;
        default:
            return false;
        }
        c5_i2c_update(i);
        return true;
    }
    return false;
}

/*
 * CBUS controller at 0x20030700, Nokia's serial bus to the power ASIC (cellular software hw_csm.c 0xc63ea932 / 0xc63ea998):
 *   +0x04 enable, +0x08 busy, +0x18 read command and +0x1c write command (device << 6 | 0x20 on reads | register), +0x20 data,
 *   +0x2c bit count. 8 devices of 32 registers of 16 bits; transfers finish at once here.
 * Device 1 is the power ASIC ("Gazoo"). Its register 0 is the ID: type 12:8, major 7:4, minor 3:0. The software
 * (em_hal_gazoo.c, 0xc633444c) accepts type 0x0c up to 3.5 and type 0x10 4.0; which one the C5 has is not known and 0x0c 3.5 is
 * used. Register 8 is the ADC (hw_ad.c 0xc63ea81c): bit 10 on, channel 15:11, result 9:0. The other registers only keep what
 * is written.
 *
 * The channels of the battery are in c5_battery_adc below; the others read 0 and are logged.
 */
#define C5_CBUS_BASE    0x20030700
/*
 * Device 2 register 2 holds input levels and is read-only (table 0xc6674ec4). Bit 13 is the SIM detect input (0xc638bbd4). It
 * follows the battery's BSI contact, not the card (RM-645 service manual, page 160), so with a battery it is assumed to be 1. The
 * SIM controller (0x20038300) never gets an answer to reset: the software tries 1.8 V and 3 V, 2 s each, and finds the slot empty.
 * Bit 11 is 1 with a battery in the phone (0xc63349a4); with 0 the software does not measure the battery's type.
 */
#define C5_BATTERY_IN   0x0800
static uint16_t c5_cbus[8][32] = { [1][0] = 0x0c35, [2][2] = 0x2000 };

/*
 * Interrupts of the power ASIC (hw_gazoo.c 0xc63eacba, set up at 0xc63ead54): register 1 of devices 1 and 2 holds the pending
 * sources (write 1 to clear); the masked ones are in register 2 of device 1 and register 3 of device 2 (0x2ffff and 0x23ffff in
 * the handler); the software masks all of them at start. Together they raise bit 24 of line bank 4,
 * high level, interrupt 0x113. Source 10 of the software is bit 0 of device 1: the power key (hal_kbd.c). The key's state is
 * bit 0 of the status register 0x16, 1 = pressed (0xc6343c2c). After the interrupt the software waits 30 ms, then reads the
 * state every 50 ms until the key is up. That the release sets the pending bit too is assumed; the software does not need it.
 */
#define C5_ASIC_ISR     1
#define C5_ASIC_IMR(device) ((device) == 1 ? 2 : 3)
#define C5_ASIC_STATUS  0x16
#define C5_ASIC_POWERKEY 1                     /* the same bit in the three registers */
static void c5_gpio_update(void);

static void c5_power_key(bool down)
{
    uint16_t before = c5_cbus[1][C5_ASIC_STATUS];
    c5_cbus[1][C5_ASIC_STATUS] = down ? before | C5_ASIC_POWERKEY : before & ~C5_ASIC_POWERKEY;
    if (before != c5_cbus[1][C5_ASIC_STATUS]) {
        c5_cbus[1][C5_ASIC_ISR] |= C5_ASIC_POWERKEY;
        c5_gpio_update();
    }
}

/*
 * Battery and charger: -M nokia-c5,battery=0..100,charging=on|off (100, off), also while the phone runs: qom-set /machine battery 20.
 *
 * The energy management measures (channel numbers through 0xc63344a6 and table 0xc6674d98) VBAT on ADC channel 8, the charger's
 * voltage on 3, the battery's BSI resistor on 1 and its temperature on 2. All go through one line first, x = raw * slope / 10000 +
 * offset in mV of a 2500 mV range, then (0xc6334fea, table 0xc6663c38):
 *   VBAT, VCHAR  x * slope / 10000 + offset mV
 *   BSI          x = 2500 * R / (pull-up + R); em_boot (0xc632b910) takes 452..1399 as a normal battery (type 4) of
 *                (4338 * R - 1800000) / (R + 1000) mAh
 *   temperature  an NTC; raw 314 gives 298 K when the software's own code is run. 263..333 K is accepted (0xc6327e14)
 * em_batmon5.c (0xc633797a, table 0xc66640c8) gets the charge from the voltage: 18 pairs of used mAh and mV, then the full and
 * the empty voltage and the capacity (C5-00: 4179, 3650, 1050, a BL-5CT; E52: 4174, 3650, 1500, a BP-4L). It refuses any
 * battery that is not type 4, counts it as empty, and the phone warns. 1..7 bars go to Symbian (0xc6336414, 0xc632cc06).
 * The tables are found in the phone's own SOS-ISASW, so battery= is the part of the charge between the full and empty voltage.
 *
 * Charger: bit 1 of the status register 0x16 (0xc6330f36), with its interrupt source, bit 1 of register 1 (source 9, 0xc63358da).
 * Its 5.0 V is assumed. Charging does not raise battery= by itself.
 */
#define C5_ASIC_CHARGER 2                      /* the same bit in the three registers */
#define C5_ADC_BTEMP_25C 314
/*
 * Detect contact of the 3.5 mm connector (logical channel 6 of 0xc63304ba; channels 0xc63344a6, table 0xc6674d98). The accessory
 * server takes more than 1000 mV as "nothing connected" (0xc6302f7c); with less it starts to identify an accessory and Symbian
 * asks "Select enhancement". The contact is open here, assumed to be pulled up to the full range.
 */
#define C5_ADC_AV_DETECT 4
#define C5_CHARGER_MV   5000
static uint8_t c5_battery = 100;
static bool c5_charging;
static struct {
    uint32_t slope, offset, bat_slope, bat_offset, cha_slope, cha_offset, pullup;   /* slopes in 1/10000 */
    const uint8_t *curve;                      /* the pairs; full, empty, capacity after them */
} c5_bat;
#define C5_BAT_PAIRS    18

static uint16_t c5_adc_raw(double x)
{
    return MAX(0, MIN(1023, lrint((x - c5_bat.offset) * 10000 / c5_bat.slope)));
}

/* The voltage at which the software's table gives this part of the charge. */
static double c5_battery_mv(void)
{
    double used[C5_BAT_PAIRS], mv[C5_BAT_PAIRS], empty = lduw_le_p(c5_bat.curve + 4 * C5_BAT_PAIRS + 2);
    int i;
    for (i = 0; i < C5_BAT_PAIRS; i++) {
        used[i] = lduw_le_p(c5_bat.curve + 4 * i);
        mv[i] = lduw_le_p(c5_bat.curve + 4 * i + 2);
    }
    for (i = 1; i < C5_BAT_PAIRS - 1 && mv[i] > empty; i++) {
    }
    double at = used[i - 1] + (used[i] - used[i - 1]) * (mv[i - 1] - empty) / (mv[i - 1] - mv[i]);
    at *= (100 - c5_battery) / 100.0;
    for (i = 1; i < C5_BAT_PAIRS - 1 && used[i] < at; i++) {
    }
    return mv[i - 1] - (mv[i - 1] - mv[i]) * (at - used[i - 1]) / (used[i] - used[i - 1]);
}

static uint16_t c5_battery_adc(uint32_t channel)
{
    if (!c5_bat.curve) {
        return channel == 8 ? 588 : 0;         /* tables not found: 3.9 V on the C5-00 */
    }
    switch (channel) {
    case 1: {
        double capacity = lduw_le_p(c5_bat.curve + 4 * C5_BAT_PAIRS + 4);
        double bsi = (1000 * capacity + 1800000) / (4338 - capacity);
        return c5_adc_raw(2500 * bsi / (c5_bat.pullup + bsi));
    }
    case 2:
        return C5_ADC_BTEMP_25C;
    case 3:
        return c5_charging ? c5_adc_raw((C5_CHARGER_MV - (double)c5_bat.cha_offset) * 10000 / c5_bat.cha_slope) : 0;
    case C5_ADC_AV_DETECT:
        return 1023;
    case 8:
        return c5_adc_raw((c5_battery_mv() - c5_bat.bat_offset) * 10000 / c5_bat.bat_slope);
    }
    return 0;
}

/* Finds the calibration (0xc6663c40) and the battery's curve (0xc66640c8) in SOS-ISASW, which stays in memory. */
static void c5_battery_tables(const uint8_t *image, size_t length)
{
    static const uint8_t start[12] = { 0xfe, 5, 0, 0, 0x8c, 0x33 };
    const uint8_t *cal = memmem(image, length, start, sizeof(start)), *curve = NULL;
    for (size_t at = 0; at + 4 * C5_BAT_PAIRS + 6 <= length; at += 2) {
        const uint8_t *p = image + at, *end = p + 4 * C5_BAT_PAIRS;
        int i = 1;
        if (lduw_le_p(p) || lduw_le_p(p + 2) < 4000 || lduw_le_p(p + 2) > 4300 || lduw_le_p(p + 2) != lduw_le_p(end)) {
            continue;
        }
        while (i < C5_BAT_PAIRS && lduw_le_p(p + 4 * i) > lduw_le_p(p + 4 * i - 4) &&
               lduw_le_p(p + 4 * i + 2) < lduw_le_p(p + 4 * i - 2)) {
            i++;
        }
        if (i == C5_BAT_PAIRS && lduw_le_p(end + 2) > lduw_le_p(end - 2) && lduw_le_p(end + 4) < 4338) {
            curve = p;
            break;
        }
    }
    if (!curve || !cal || image + length - cal < 0xd0 || lduw_le_p(cal + 0x18) != 0x0101 || lduw_le_p(cal + 0x24) != 0x0102 ||
        lduw_le_p(cal + 0xb4) != 0x0204) {
        warn_report("nokia-c5: no battery tables in this SOS-ISASW; battery= and charging= have no effect");
        return;
    }
    c5_bat.slope = ldl_le_p(cal + 0x10);
    c5_bat.offset = ldl_le_p(cal + 0x14);
    c5_bat.bat_slope = ldl_le_p(cal + 0x1c);
    c5_bat.bat_offset = ldl_le_p(cal + 0x20);
    c5_bat.cha_slope = ldl_le_p(cal + 0x28);
    c5_bat.cha_offset = ldl_le_p(cal + 0x2c);
    c5_bat.pullup = ldl_le_p(cal + 0xb8);
    c5_bat.curve = g_memdup2(curve, 4 * C5_BAT_PAIRS + 6);
    c5_cbus[2][2] |= C5_BATTERY_IN;
}

static uint32_t c5_busy_clock = 25;           /* see c5_clock_look() */

static void c5_get_busy_clock(Object *obj, Visitor *v, const char *name, void *opaque, Error **errp)
{
    visit_type_uint32(v, name, &c5_busy_clock, errp);
}

static void c5_set_busy_clock(Object *obj, Visitor *v, const char *name, void *opaque, Error **errp)
{
    uint32_t value;
    if (!visit_type_uint32(v, name, &value, errp)) {
        return;
    }
    if (value < 5 || value > 100) {
        error_setg(errp, "busy-clock is a percentage, 5 to 100");
        return;
    }
    c5_busy_clock = value;
}

static void c5_get_battery(Object *obj, Visitor *v, const char *name, void *opaque, Error **errp)
{
    visit_type_uint8(v, name, &c5_battery, errp);
}

static void c5_set_battery(Object *obj, Visitor *v, const char *name, void *opaque, Error **errp)
{
    uint8_t value;
    if (!visit_type_uint8(v, name, &value, errp)) {
        return;
    }
    if (value > 100) {
        error_setg(errp, "battery is 0 to 100 percent");
        return;
    }
    c5_battery = value;
}

static bool c5_get_charging(Object *obj, Error **errp)
{
    return c5_charging;
}

static void c5_set_charging(Object *obj, bool value, Error **errp)
{
    if (value == c5_charging) {
        return;
    }
    c5_charging = value;
    c5_cbus[1][C5_ASIC_STATUS] ^= C5_ASIC_CHARGER;
    if (phase_check(PHASE_MACHINE_READY)) {
        c5_cbus[1][C5_ASIC_ISR] |= C5_ASIC_CHARGER;
        c5_gpio_update();
    }
}

/*
 * Clock of the power ASIC (hal_rtc_if.c, RM-645 071.005: read 0xc633d1c4, clear the days 0xc633d31c), as in Nokia's older Retu:
 * register 3 holds days 15:8 and seconds 5:0, register 4 hours 12:8 and minutes 5:0. It only counts, also while the phone is off;
 * the phone keeps the date that belongs to day 0 in its flash. 255 days are refused by the software (0xc633d1e4), so the count stops
 * there.
 *
 * Register 5 is the alarm, hours 12:8 and minutes 5:0, 61 = none. With bit 15 set the same fields set the clock instead (0xc633d242; the
 * alarm is 0xc633d2b0); the seconds are assumed to start at 0 then. The software changes single fields by reading and writing the
 * whole register, so a write that changes bit 15 is assumed to leave the times alone. Register 6 is the calibration. At the start the
 * software compares the alarm and the calibration with its copy in the flash (0xc633b8c6); if they differ, the clock was without
 * power, and the phone asks for the date. The alarm does not ring.
 *
 * -M nokia-c5,clock=FILE keeps all this while the emulator is off: the moment of day 0 (host time in seconds), register 5 and the
 * calibration. Without it the clock starts with QEMU.
 */
#define C5_ASIC_DAYS    3
#define C5_ASIC_HOURS   4
#define C5_ASIC_ALARM   5
#define C5_ASIC_CALIB   6
#define C5_ALARM_TIME   0x1f3f
static struct {
    char *file;
    int64_t zero;                              /* 0 = not read yet */
    unsigned time[2], control, calibration;           /* time: the alarm, the time last set */
} c5_rtc;

static void c5_rtc_save(void)
{
    if (c5_rtc.file) {
        FILE *f = fopen(c5_rtc.file, "w");
        if (!f || fprintf(f, "%" PRId64 " %x %x %x %x\n", c5_rtc.zero, c5_rtc.time[0], c5_rtc.time[1], c5_rtc.control,
                          c5_rtc.calibration) < 0) {
            warn_report_once("nokia-c5: the clock cannot be kept in %s", c5_rtc.file);
        }
        if (f) {
            fclose(f);
        }
    }
}

static int64_t c5_rtc_seconds(void)
{
    int64_t now = qemu_clock_get_ms(QEMU_CLOCK_HOST) / 1000;
    if (!c5_rtc.zero && c5_rtc.file) {
        g_autofree char *text = NULL;
        if (g_file_get_contents(c5_rtc.file, &text, NULL, NULL) &&
            sscanf(text, "%" SCNd64 " %x %x %x %x", &c5_rtc.zero, &c5_rtc.time[0], &c5_rtc.time[1], &c5_rtc.control,
                   &c5_rtc.calibration) != 5) {
            c5_rtc.zero = 0;
        }
    }
    if (c5_rtc.zero <= 0 || c5_rtc.zero > now) {
        c5_rtc.zero = now;
        c5_rtc_save();
    }
    return MIN(now - c5_rtc.zero, 255 * 86400);
}

static uint16_t c5_rtc_access(uint32_t number, bool write, uint16_t data)
{
    int64_t t = c5_rtc_seconds();
    bool set = c5_rtc.control & 0x8000;
    if (write && number == C5_ASIC_DAYS && t / 86400 != data >> 8) {     /* the time of the day goes on */
        c5_rtc.zero += (t / 86400 - (data >> 8)) * 86400;
        t = c5_rtc_seconds();
        c5_rtc_save();
    } else if (write && number == C5_ASIC_CALIB && data != c5_rtc.calibration) {
        c5_rtc.calibration = data;
        c5_rtc_save();
    } else if (write && number == C5_ASIC_ALARM) {
        unsigned old = c5_rtc.control | c5_rtc.time[set];
        if (set == !!(data & 0x8000)) {
            c5_rtc.time[set] = data & C5_ALARM_TIME;
            if (set) {
                c5_rtc.zero += t % 86400 - ((data >> 8 & 0x1f) * 3600 + (data & 0x3f) * 60);
            }
        }
        c5_rtc.control = data & ~C5_ALARM_TIME;
        if (set || data != old) {
            c5_rtc_save();
        }
        set = c5_rtc.control & 0x8000;
    }
    switch (number) {
    case C5_ASIC_DAYS:
        return t / 86400 << 8 | t % 60;
    case C5_ASIC_HOURS:
        return t / 3600 % 24 << 8 | t / 60 % 60;
    case C5_ASIC_ALARM:
        return c5_rtc.control | c5_rtc.time[set];
    }
    return c5_rtc.calibration;
}

static char *c5_get_clock_file(Object *obj, Error **errp)
{
    return g_strdup(c5_rtc.file);
}

static void c5_set_clock_file(Object *obj, const char *value, Error **errp)
{
    g_free(c5_rtc.file);
    c5_rtc.file = g_strdup(value);
}

static uint32_t c5_cbus_command(uint32_t command, bool write, uint32_t data)
{
    uint16_t *reg = &c5_cbus[(command >> 6) & 7][command & 0x1f];
    if (((command >> 6) & 7) == 1 && (command & 0x1f) >= C5_ASIC_DAYS && (command & 0x1f) <= C5_ASIC_CALIB) {
        *reg = c5_rtc_access(command & 0x1f, write, data);
    }
    qemu_log_mask(LOG_UNIMP, "cbus: %s %u.%02x %04x\n", write ? "write" : "read ", (command >> 6) & 7, command & 0x1f,
                  write ? data & 0xffff : *reg);
    uint32_t device = (command >> 6) & 7, number = command & 0x1f;
    if (device == 1 && number >= C5_ASIC_DAYS && number <= C5_ASIC_CALIB) {
        return *reg;
    }
    if (write && number == C5_ASIC_ISR && (device == 1 || device == 2)) {
        *reg &= ~data;                         /* writing 1 clears: the handler acknowledges one source this way (0xc63eac8a) */
        c5_gpio_update();
    } else if (write && number && !(device == 1 && number == C5_ASIC_STATUS) && !(device == 2 && number == 2)) {
        *reg = data;
        if ((device == 1 || device == 2) && number == C5_ASIC_IMR(device)) {
            c5_gpio_update();
        }
    }
    if (((command >> 6) & 7) == 1 && (command & 0x1f) == 8) {
        static uint32_t logged;
        uint32_t channel = *reg >> 11;
        uint16_t raw = c5_battery_adc(channel);
        if (!write && (*reg & 0x400) && !raw && channel != 3 && !(logged & (1u << channel))) {
            logged |= 1u << channel;
            qemu_log_mask(LOG_UNIMP, "adc: channel %u is not modelled\n", channel);
        }
        return (*reg & ~0x3ff) | (*reg & 0x400 ? raw : 0);
    }
    return *reg;
}

/*
 * GPIO (egpio.dll 0x800a37a4..0x800a4694). Pin p has its pad in bank p / 32, bit p % 32:
 *   0x20031990 + 0x10 bank   output level, +4 set, +8 clear
 *   0x200319f0 + 0x10 bank   direction (1 = output), +4 make inputs, +8 make outputs
 * and its input is line l = p (p < 0x58) or p - 0x12 (p >= 0x6a) in bank l / 32, bit l % 32 of 0x20033400 + 0x40 bank:
 *   +0x04 bank enable, +0x08 level, +0x0c pending, +0x10 / +0x14 set / clear enable, +0x18 enabled, +0x20 acknowledge,
 *   +0x28 / +0x2c edge / level, +0x34 / +0x38 high (rising) / low (falling); interrupt 0x13c + l (l < 0x58) or 0xca + l
 * (table 0x800a4830). egpio.dll 0x800a38f8 writes +0x2c for trigger type 0 and +0x28 for type 1. That type 0 is level is
 * assumed: the power ASIC's line uses it with +0x34 (0xc63ead98) and its handler serves one source per interrupt.
 * Only the lines of the keypad are connected here.
 *
 * Keypad (ekeyb.dll): a matrix of inputs, pulled up, and outputs that the driver drives low, so a pressed key pulls its input
 * low. The pins and the key codes (Symbian TStdScanCode) are read from the driver's own tables in the ROM, after its string
 * "KeypadThread": +0x10 input pins (8 words), +0x30 output pins (8 words), +0x50 number of inputs, +0x54 number of outputs,
 * +0x58 key codes, 8 words for each input.
 */
#define C5_GPIO_PAD     0x20031990
#define C5_GPIO_DIR     0x200319f0
#define C5_GPIO_LINE    0x20033400
static struct {
    uint32_t in[8], out[8], nin, nout, code[8][8];
} c5_keypad;
static uint8_t c5_keys_down[8];                /* for each input, a bit for each output */
static uint32_t c5_gpio_level[5], c5_gpio_out[5];
static struct {
    uint32_t enabled, latched, edge, high, level, active;
    bool on;
} c5_gpio[5];

static void c5_gpio_input(uint32_t bank, uint32_t bit, int irq, bool level)
{
    bool active = level == !!(c5_gpio[bank].high & bit);
    c5_gpio[bank].level = level ? c5_gpio[bank].level | bit : c5_gpio[bank].level & ~bit;
    if (active && !(c5_gpio[bank].active & bit)) {
        c5_gpio[bank].latched |= bit;
    }
    c5_gpio[bank].active = active ? c5_gpio[bank].active | bit : c5_gpio[bank].active & ~bit;
    bool pending = c5_gpio[bank].edge & bit ? c5_gpio[bank].latched & bit : active;
    c5_set_irq(irq, pending && c5_gpio[bank].on && (c5_gpio[bank].enabled & bit));
}

#define C5_MMC_DETECT   25              /* card detect line, see the memory card */
static bool c5_card_in;

static void c5_gpio_update(void)
{
    uint32_t low = 0;
    for (int o = 0; o < c5_keypad.nout; o++) {
        uint32_t bank = c5_keypad.out[o] / 32, bit = 1u << c5_keypad.out[o] % 32;
        low |= (c5_gpio_out[bank] & bit) && !(c5_gpio_level[bank] & bit) ? 1u << o : 0;
    }
    for (int i = 0; i < c5_keypad.nin; i++) {
        uint32_t line = c5_keypad.in[i] < 0x58 ? c5_keypad.in[i] : c5_keypad.in[i] - 0x12;
        c5_gpio_input(line / 32, 1u << line % 32, (line < 0x58 ? 0x13c : 0xca) + line, !(c5_keys_down[i] & low));
    }
    c5_gpio_input(C5_MMC_DETECT / 32, 1u << C5_MMC_DETECT % 32, 0x13c + C5_MMC_DETECT, c5_card_in);
    c5_gpio_input(4, 1u << 24, 0x113, (c5_cbus[1][C5_ASIC_ISR] & ~c5_cbus[1][C5_ASIC_IMR(1)]) ||
                                      (c5_cbus[2][C5_ASIC_ISR] & ~c5_cbus[2][C5_ASIC_IMR(2)]));
}

/* Returns true when the register is handled here; the others keep their value in the window. */
static bool c5_gpio_access(hwaddr addr, bool write, uint32_t *value)
{
    if (addr >= C5_GPIO_PAD && addr < C5_GPIO_DIR + 0x50 && (addr < C5_GPIO_PAD + 0x50 || addr >= C5_GPIO_DIR)) {
        uint32_t *bank = addr < C5_GPIO_DIR ? &c5_gpio_level[(addr - C5_GPIO_PAD) >> 4] : &c5_gpio_out[(addr - C5_GPIO_DIR) >> 4];
        uint32_t set = addr < C5_GPIO_DIR ? 4 : 8;
        if ((addr & 0xf) == 0xc || (!write && (addr & 0xf))) {
            return false;
        }
        if (write) {
            *bank = (addr & 0xf) == 0 ? *value : (addr & 0xf) == set ? *bank | *value : *bank & ~*value;
            c5_gpio_update();
        }
        *value = *bank;
        return !write;
    }
    if (addr < C5_GPIO_LINE || addr >= C5_GPIO_LINE + 0x140) {
        return false;
    }
    int bank = (addr - C5_GPIO_LINE) >> 6;
    if (!write) {
        switch (addr & 0x3f) {
        case 0x08:
            *value = c5_gpio[bank].level;
            return true;
        case 0x0c:
            *value = (c5_gpio[bank].edge & c5_gpio[bank].latched) | (~c5_gpio[bank].edge & c5_gpio[bank].active);
            return true;
        case 0x18:
            *value = c5_gpio[bank].enabled;
            return true;
        }
        return false;
    }
    switch (addr & 0x3f) {
    case 0x04:
        c5_gpio[bank].on = *value & 1;
        break;
    case 0x10:
        c5_gpio[bank].enabled |= *value;
        break;
    case 0x14:
        c5_gpio[bank].enabled &= ~*value;
        break;
    case 0x20:
        c5_gpio[bank].latched &= ~*value;
        break;
    case 0x28:
        c5_gpio[bank].edge |= *value;
        break;
    case 0x2c:
        c5_gpio[bank].edge &= ~*value;
        break;
    case 0x34:
        c5_gpio[bank].high |= *value;
        break;
    case 0x38:
        c5_gpio[bank].high &= ~*value;
        break;
    }
    c5_gpio_update();
    return false;
}

/*
 * Two lines the cellular software tests at start-up (hal_st.c); if they fail, it goes to MTC state 8, "self-test failed", and
 * Symbian switches the phone off.
 *   MBUS (0xc63e3acc): its receiver, bit 7 of 0x2003380c, follows its transmitter, bit 6 of 0x20033804, inverted.
 *   SIM (0xc63e3b1e): while bit 13 of the power ASIC's register 0x0e joins them, the data input (line bank 4, bit 5) follows the
 *   clock output (pad bank 4, bit 16); otherwise it does not. No SIM card is modelled.
 */
static void c5_line_read(hwaddr addr, uint32_t mbus, uint32_t *value)
{
    if (addr == 0x2003380c) {
        *value = (*value & ~0x80) | (mbus & 0x40 ? 0 : 0x80);
    } else if (addr == 0x20033508) {
        *value = (*value & ~0x20) | ((c5_cbus[1][0x0e] & 0x2000) && (c5_gpio_level[4] & 0x10000) ? 0x20 : 0);
    }
}

/*
 * The power key is not in the matrix but on the power ASIC. On the C5-00 it is the end key too, so there the end key's host key
 * stands for it; the E52 has both keys. 0xff is not a code of the tables.
 */
#define C5_KEY_POWER    0xff
/* Host keys for the phone's key codes. The keys with another meaning on each model are on F5..F9, but F8 is the power key. */
static const struct {
    uint8_t code;
    QKeyCode key[2];                           /* 0 is Q_KEY_CODE_UNMAPPED */
} c5_host_keys[] = {
    { '0', { Q_KEY_CODE_0, Q_KEY_CODE_KP_0 } }, { '1', { Q_KEY_CODE_1, Q_KEY_CODE_KP_1 } },
    { '2', { Q_KEY_CODE_2, Q_KEY_CODE_KP_2 } }, { '3', { Q_KEY_CODE_3, Q_KEY_CODE_KP_3 } },
    { '4', { Q_KEY_CODE_4, Q_KEY_CODE_KP_4 } }, { '5', { Q_KEY_CODE_5, Q_KEY_CODE_KP_5 } },
    { '6', { Q_KEY_CODE_6, Q_KEY_CODE_KP_6 } }, { '7', { Q_KEY_CODE_7, Q_KEY_CODE_KP_7 } },
    { '8', { Q_KEY_CODE_8, Q_KEY_CODE_KP_8 } }, { '9', { Q_KEY_CODE_9, Q_KEY_CODE_KP_9 } },
    { '*', { Q_KEY_CODE_KP_MULTIPLY, Q_KEY_CODE_ASTERISK } },
    { 0x7f, { Q_KEY_CODE_KP_DIVIDE, Q_KEY_CODE_SLASH } },          /* # */
    { 0x01, { Q_KEY_CODE_BACKSPACE, Q_KEY_CODE_DELETE } },         /* C */
    { 0x0e, { Q_KEY_CODE_LEFT } }, { 0x0f, { Q_KEY_CODE_RIGHT } }, { 0x10, { Q_KEY_CODE_UP } }, { 0x11, { Q_KEY_CODE_DOWN } },
    { 0xa7, { Q_KEY_CODE_RET, Q_KEY_CODE_KP_ENTER } },             /* navigation: select */
    { 0xb4, { Q_KEY_CODE_HOME, Q_KEY_CODE_MENU } },                /* menu */
    { 0xa4, { Q_KEY_CODE_F1 } }, { 0xa5, { Q_KEY_CODE_F2 } },      /* left and right selection */
    { 0xc4, { Q_KEY_CODE_F3 } }, { 0xc5, { Q_KEY_CODE_F4 } },      /* call, end */
    { C5_KEY_POWER, { Q_KEY_CODE_F8, Q_KEY_CODE_POWER } },
    { 0xe4, { Q_KEY_CODE_F5 } }, { 0xec, { Q_KEY_CODE_F6 } }, { 0xf2, { Q_KEY_CODE_F7 } },
    { 0xab, { Q_KEY_CODE_F9, Q_KEY_CODE_AUDIOMUTE } },
    { 0xa2, { Q_KEY_CODE_PGUP, Q_KEY_CODE_VOLUMEUP } }, { 0xa3, { Q_KEY_CODE_PGDN, Q_KEY_CODE_VOLUMEDOWN } },
};

static void c5_key_event(DeviceState *dev, QemuConsole *src, InputEvent *evt)
{
    InputKeyEvent *key = evt->u.key.data;
    int qcode = qemu_input_key_value_to_qcode(key->key);
    for (int k = 0; k < ARRAY_SIZE(c5_host_keys); k++) {
        if (qcode == Q_KEY_CODE_UNMAPPED || (c5_host_keys[k].key[0] != qcode && c5_host_keys[k].key[1] != qcode)) {
            continue;
        }
        for (int i = 0; i < c5_keypad.nin; i++) {
            for (int o = 0; o < c5_keypad.nout; o++) {
                if (c5_keypad.code[i][o] == c5_host_keys[k].code) {
                    c5_keys_down[i] = deposit32(c5_keys_down[i], o, 1, key->down);
                    c5_gpio_update();
                    return;
                }
            }
        }
        if (c5_host_keys[k].code == C5_KEY_POWER || c5_host_keys[k].code == 0xc5) {
            c5_power_key(key->down);
        }
        return;
    }
}

static const QemuInputHandler c5_key_handler = {
    .name = "Nokia keypad",
    .mask = INPUT_EVENT_MASK_KEY,
    .event = c5_key_event,
};

static void c5_keypad_init(const char *rom)
{
    g_autofree gchar *data = NULL;
    gsize size;
    if (!g_file_get_contents(rom, &data, &size, NULL)) {
        return;                                /* reported when it is loaded */
    }
    char *at = memmem(data, size, "KeypadThread", 12);
    if (!at || at - data + 0x158 > size) {
        warn_report("nokia-c5: no keypad tables in the ROM, the keys do not work");
        return;
    }
    uint32_t *to = (uint32_t *)&c5_keypad;
    for (int i = 0; i < sizeof(c5_keypad) / 4; i++) {
        to[i] = ldl_le_p(at + 0x10 + 4 * i);
    }
    bool good = c5_keypad.nin <= 8 && c5_keypad.nout <= 8;
    for (int i = 0; good && i < 8; i++) {
        good = c5_keypad.in[i] < 0x8a && c5_keypad.out[i] < 0x8a;
    }
    if (!good) {
        warn_report("nokia-c5: unknown keypad tables in the ROM, the keys do not work");
        memset(&c5_keypad, 0, sizeof(c5_keypad));
        return;
    }
    qemu_input_handler_register(NULL, &c5_key_handler);
}

/*
 * Hardware semaphores at 0x20040204 + 4 n, shared by the ARM and the DSP (cellular software 0xc63d76f4 / 0xc63d770c): a read
 * that returns 1 or more takes the semaphore and one that returns 0 finds it taken; writing releases it (the software
 * writes 0xffffffff). Nothing else takes them here, so a read after a release always succeeds.
 */
#define C5_SEM_BASE     0x20040204
#define C5_NSEM         32
static bool c5_sem_taken[C5_NSEM];

/*
 * The hash block at 0x20024400 is TI's OMAP2 SHA1/MD5 module (Linux omap-sham.c; cellular software 0xc63681de..0xc636848c):
 *   +0x00 digest (5 words, may be written to go on with an earlier hash), +0x14 bytes hashed before, +0x18 control: bit 0
 *   output ready, 1 input ready, 2 SHA1 (else MD5), 3 start from the initial constants, 4 last data, 31:5 length;
 *   +0x1c..+0x58 data, +0x60 bit 1 reset, +0x64 bit 0 reset done.
 * Next to it are the DES (0x20024000, omap-des.c) and AES (0x20024300, omap-aes.c) modules, of which only the reset works.
 */
static struct {
    uint32_t digest[5], count, control, left;
    uint8_t block[64];
    unsigned fill;
} c5_sham;

static void c5_sha1_block(uint32_t *h, const uint8_t *p)
{
    uint32_t w[80], a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
    for (int i = 0; i < 80; i++) {
        w[i] = i < 16 ? ldl_be_p(p + 4 * i) : rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
        uint32_t f = i < 20 ? ((b & c) | (~b & d)) + 0x5a827999
                   : i < 40 ? (b ^ c ^ d) + 0x6ed9eba1
                   : i < 60 ? ((b & c) | (b & d) | (c & d)) + 0x8f1bbcdc
                   : (b ^ c ^ d) + 0xca62c1d6;
        uint32_t t = rol32(a, 5) + f + e + w[i];
        e = d; d = c; c = rol32(b, 30); b = a; a = t;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
}

static void c5_md5_block(uint32_t *h, const uint8_t *p)
{
    static const uint8_t shift[4][4] = { { 7, 12, 17, 22 }, { 5, 9, 14, 20 }, { 4, 11, 16, 23 }, { 6, 10, 15, 21 } };
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3];
    for (int i = 0; i < 64; i++) {
        int round = i / 16;
        uint32_t f = round == 0 ? (b & c) | (~b & d) : round == 1 ? (d & b) | (~d & c) : round == 2 ? b ^ c ^ d : c ^ (b | ~d);
        int g = round == 0 ? i : round == 1 ? (5 * i + 1) % 16 : round == 2 ? (3 * i + 5) % 16 : (7 * i) % 16;
        uint32_t t = a + f + (uint32_t)floor(fabs(sin(i + 1)) * 4294967296.0) + ldl_le_p(p + 4 * g);
        a = d; d = c; c = b; b += rol32(t, shift[round][i % 4]);
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d;
}

static void c5_sham_block(void)
{
    if (c5_sham.control & 4) {
        c5_sha1_block(c5_sham.digest, c5_sham.block);
    } else {
        c5_md5_block(c5_sham.digest, c5_sham.block);
    }
    memset(c5_sham.block, 0, sizeof(c5_sham.block));
    c5_sham.fill = 0;
}

static void c5_sham_finish(void)
{
    if (c5_sham.control & 0x10) {
        uint64_t bits = (uint64_t)c5_sham.count * 8;
        c5_sham.block[c5_sham.fill] = 0x80;
        if (c5_sham.fill >= 56) {
            c5_sham_block();
        }
        if (c5_sham.control & 4) {
            stq_be_p(c5_sham.block + 56, bits);
        } else {
            stq_le_p(c5_sham.block + 56, bits);
        }
        c5_sham_block();
    }
    c5_sham.control |= 3;
}

static void c5_sham_write(uint32_t reg, uint32_t value)
{
    static const uint32_t start[5] = { 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0 };
    if (reg < 0x14) {
        c5_sham.digest[reg >> 2] = value;
    } else if (reg == 0x14) {
        c5_sham.count = value;
    } else if (reg == 0x18) {
        c5_sham.control = (value & ~3) | 2;
        c5_sham.left = value >> 5;
        c5_sham.fill = 0;
        memset(c5_sham.block, 0, sizeof(c5_sham.block));
        if (value & 8) {
            memcpy(c5_sham.digest, start, sizeof(start));
        }
        if (!c5_sham.left) {
            c5_sham_finish();
        }
    } else if (reg >= 0x1c && reg < 0x5c && c5_sham.left) {
        unsigned n = MIN(4, c5_sham.left);
        for (unsigned i = 0; i < n; i++) {
            c5_sham.block[c5_sham.fill++] = value >> (8 * i);
        }
        c5_sham.left -= n;
        c5_sham.count += n;
        if (c5_sham.fill == sizeof(c5_sham.block)) {
            c5_sham_block();
        }
        if (!c5_sham.left) {
            c5_sham_finish();
        }
    }
}

/*
 * Display: TI's OMAP2 display controller (DISPC, 0x20024800, IRQ 0x92) and remote frame buffer interface (RFBI, 0x20025800),
 * register for register (Linux drivers/video/fbdev/omap2/omapfb/dss/dispc.c, rfbi.c), driven by d_display.ldd.
 *   DISPC  +0x00 revision, +0x14 bit 0 (unlike TI's) in reset, 0x80174058, +0x18 interrupt status (write 1 to clear), +0x1c enable, +0x40 control (bit 0 LCD
 *          on, 5 load the shadow registers, 11 stall mode for the RFBI), +0x70 pixel clock dividers
 *   RFBI   +0x40 control (bit 0 on, 4 start), +0x44 pixels to send, +0x4c command and +0x50 parameter for the panel
 * The panel has its own picture memory and takes MIPI DCS commands: 0x2a columns and 0x2b pages (first and last, high byte first)
 * say where the next pixels go. The driver sends only the part of the picture that has changed.
 * With a stalled output a frame is sent once: then the LCD bit clears and the frame-done interrupt (bit 0) comes.
 */
#define C5_DISPC_BASE   0x20024800
#define C5_RFBI_BASE    0x20025800
static struct {
    uint32_t dispc[0x400 / 4], rfbi[0x100 / 4];
    uint8_t command, nparam, param[4];
    uint16_t column[2], page[2];        /* first and last */
    QEMUTimer *frame;
    QemuConsole *console;
} c5_dss = { .dispc = { [0x00 / 4] = 0x20, [0x70 / 4] = 0x00010002 } };   /* OMAP2420 values, assumed */

/*
 * Rotation engine (TI's VRFB, OMAP3 SMS): context n has its control at 0x08000180 + 0x10 n (bits 1:0 log2 of the pixel size),
 * its size (height 26:16, width 10:0) at +4 and its memory (counted from the start of SDRAM) at +8. The image is seen through
 * four views, turned 0, 90, 180 and 270 degrees, each 16 MiB with 2048 pixels per line; the kernel uses context 3 at
 * 0x9c000000, so contexts 0..3 start at 0x90000000. The real engine stores the image in tiles; here it is stored line by line,
 * which only shows to software that reads the memory itself.
 */
#define C5_VRFB_BASE    0x90000000
#define C5_VRFB_CTX     12
static uint32_t c5_vrfb[C5_VRFB_CTX][4];

static bool c5_vrfb_map(hwaddr offset, hwaddr *phys)
{
    uint32_t *ctx = c5_vrfb[offset >> 26];
    unsigned shift = ctx[0] & 3, view = (offset >> 24) & 3;
    unsigned width = ctx[1] & 0x7ff, height = (ctx[1] >> 16) & 0x7ff;
    unsigned vx = (offset >> shift) & 0x7ff, vy = (offset & 0xffffff) >> (shift + 11);
    unsigned x = view == 0 ? vx : view == 1 ? vy : view == 2 ? width - 1 - vx : width - 1 - vy;
    unsigned y = view == 0 ? vy : view == 1 ? height - 1 - vx : view == 2 ? height - 1 - vy : vx;
    if (x >= width || y >= height) {
        return false;
    }
    *phys = C5_SDRAM_BASE + ctx[2] + ((hwaddr)(y * width + x) << shift) + (offset & ((1 << shift) - 1));
    return true;
}

static uint64_t c5_vrfb_read(void *opaque, hwaddr offset, unsigned size)
{
    uint64_t value = 0;
    for (unsigned i = 0; i < size; i++) {
        hwaddr phys;
        uint8_t byte = 0;
        if (c5_vrfb_map(offset + i, &phys)) {
            cpu_physical_memory_read(phys, &byte, 1);
        }
        value |= (uint64_t)byte << (8 * i);
    }
    return value;
}

static void c5_vrfb_write(void *opaque, hwaddr offset, uint64_t value, unsigned size)
{
    for (unsigned i = 0; i < size; i++) {
        hwaddr phys;
        uint8_t byte = value >> (8 * i);
        if (c5_vrfb_map(offset + i, &phys)) {
            cpu_physical_memory_write(phys, &byte, 1);
        }
    }
}

static const MemoryRegionOps c5_vrfb_ops = {
    .read = c5_vrfb_read,
    .write = c5_vrfb_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid.min_access_size = 1,
    .valid.max_access_size = 8,
    .impl.max_access_size = 8,
};

/*
 * Graphics DMA (TRap2DDmac in dma.dll): channels 0 and 1 at 0x20043100 and 0x20043200, their common registers at 0x20043000;
 * channel 2 at 0x20042900, common at 0x20042800. Interrupts 0x19e..0x1a0, one per channel. A channel is programmed by a list
 * in memory: writing the list's address to +0x44 makes it load {register number, value} pairs up to
 * register 0x11, which is +0x44 itself: the next list, or 0. Registers by number (address = 4 x number), 0x800b0f08:
 *   4 mode (5 memory to memory; 1 and 2 with a device), 7 source, 0xc destination, 0x12 bytes per element, 0x13 elements,
 *   0x16 bit 0 last list: interrupt at the end; for the source 8 bytes to the next element, 0xa elements per line - 1, 0xb bytes
 *   from the last element of a line to the next line; for the destination 0xd, 0xf, 0x10. 9, 0x24, 0xe and 0x25 are 0 in all
 *   copies seen; their meaning is not known.
 */
#define C5_GDMA_LIST    0x44
typedef struct C5Gdma {
    hwaddr base;
    int irq;
    uint32_t regs[64];
} C5Gdma;
static C5Gdma c5_gdma[] = {
    { 0x20043100, 0x19e }, { 0x20043200, 0x19f }, { 0x20042900, 0x1a0 },
};

/* The memory behind an address of the rotation engine, else the address itself. */
static bool c5_gdma_address(hwaddr at, hwaddr *phys)
{
    if (at >= C5_VRFB_BASE && at < C5_VRFB_BASE + 256 * MiB) {
        return c5_vrfb_map(at - C5_VRFB_BASE, phys);
    }
    *phys = at;
    return true;
}

static void c5_gdma_copy(uint32_t *r)
{
    uint32_t from = r[7], to = r[0xc], size = r[0x12], column = 0, row = 0;
    uint8_t element[64];
    if (!size || size > sizeof(element) || r[4] != 5 || r[9] || r[0x24] || r[0xe] || r[0x25]) {
        qemu_log_mask(LOG_UNIMP, "gdma: mode %x, element of %x bytes, %x %x %x %x: not supported\n",
                      r[4], size, r[9], r[0x24], r[0xe], r[0x25]);
        return;
    }
    if (r[0x13] > 256 * MiB / size) {
        qemu_log_mask(LOG_GUEST_ERROR, "gdma: %x elements of %x bytes\n", r[0x13], size);
        return;
    }
    for (uint32_t n = r[0x13]; n; n--) {
        hwaddr a, b;
        memset(element, 0, size);
        if (c5_gdma_address(from, &a)) {
            cpu_physical_memory_read(a, element, size);
        }
        if (c5_gdma_address(to, &b)) {
            cpu_physical_memory_write(b, element, size);
        }
        bool end = column++ == r[0xa];
        from += end ? r[0xb] : r[8];
        column = end ? 0 : column;
        end = row++ == r[0xf];
        to += end ? r[0x10] : r[0xd];
        row = end ? 0 : row;
    }
}

static void c5_gdma_run(C5Gdma *c, uint32_t list)
{
    uint32_t *r = c->regs;
    for (unsigned lists = 0; list; lists++) {
        uint32_t pair[2] = { 0 };
        if (lists == 4096) {
            qemu_log_mask(LOG_GUEST_ERROR, "gdma: endless list at %08x\n", list);
            return;
        }
        for (unsigned i = 0; i < 64 && pair[0] != C5_GDMA_LIST / 4; i++) {
            cpu_physical_memory_read(list + 8 * i, pair, 8);
            pair[0] = le32_to_cpu(pair[0]);
            if (pair[0] < ARRAY_SIZE(c->regs)) {
                r[pair[0]] = le32_to_cpu(pair[1]);
            }
        }
        if (pair[0] != C5_GDMA_LIST / 4) {
            qemu_log_mask(LOG_GUEST_ERROR, "gdma: list at %08x has no end\n", list);
            return;
        }
        list = r[C5_GDMA_LIST / 4];
        c5_gdma_copy(r);
        r[0x13] = 0;                                   /* elements left (read by 0x800b132c) */
    }
    if (r[0x16] & 1) {
        c5_set_irq(c->irq, 1);
    }
}

/* Handles a write when the address is a channel's; the interrupt goes away with the driver's write of 3 to +4. */
static bool c5_gdma_write(hwaddr addr, uint32_t value)
{
    for (int i = 0; i < ARRAY_SIZE(c5_gdma); i++) {
        C5Gdma *c = &c5_gdma[i];
        if (addr < c->base || addr >= c->base + 0x100) {
            continue;
        }
        hwaddr reg = addr - c->base;
        c->regs[reg / 4] = value;
        if (reg == 4) {
            c5_set_irq(c->irq, 0);
        } else if (reg == C5_GDMA_LIST && value) {
            c5_gdma_run(c, value);
        }
        return true;
    }
    return false;
}

static bool c5_gdma_read(hwaddr addr, uint32_t *value)
{
    for (int i = 0; i < ARRAY_SIZE(c5_gdma); i++) {
        if (addr >= c5_gdma[i].base && addr < c5_gdma[i].base + 0x100) {
            hwaddr reg = addr - c5_gdma[i].base;
            *value = reg == 0x80 ? 0 : c5_gdma[i].regs[reg / 4];      /* 0x80: busy */
            return true;
        }
    }
    return false;
}

/*
 * Memory card: TI's OMAP2 MMC/SD controller at 0x20032800, interrupt 0xad (epbusmv.dll, table 0x8013e770), 16-bit registers
 * (as in Linux drivers/mmc/host/omap.c):
 *   +0x00 command (bits 5:0 number, 7 clocks only, 10:8 response type, 11 busy, 13:12 type, 15 read), +0x04 and +0x08 argument,
 *   +0x0c configuration, +0x10 status (write 1 to clear), +0x14 interrupt enable, +0x24 block length - 1, +0x28 blocks - 1,
 *   +0x2c DMA enable, +0x40..+0x5c response, +0x64 bit 1 reset, +0x68 bit 0 reset done.
 * The card is a QEMU SD card on -drive if=none,id=card. The card detect line is GPIO 25, interrupt 0x155, high with a card in the
 * slot: the driver takes the level as its answer (0x8013b3a8; line number at 0x8013dd40). The E52's driver has the same values.
 *
 * The data go through a channel of the DMA controller, 6 channels, interrupts 0..5 (dma.dll 0x800af7fc, 0x800b1ad4):
 *   0x20040808 + 4 n   request number: 0x0f from the card, 0x10 to the card (table 0x800b1754, entry 0x11)
 *   channel n at 0x20040c00 + 0x400 n: +0x08 start (2 paced by a device, 1 memory to memory, 0 stop), +0x10 bits left over in the
 *   channel, +0x14 source, +0x18 its step, +0x1c its width in bits, +0x20 destination, +0x24, +0x28 the same, +0x2c transfers - 1,
 *   counted in the smaller of the two widths; it counts down (read back at 0x800b02f4).
 * Only channels with the card's requests run here, and a transfer takes no time. The 4 channels of the other kind (0x20042400,
 * 0x800af450) are not modelled; the driver has not used them.
 */
#define C5_MMC_BASE     0x20032800
#define C5_MMC_IRQ      0xad
#define C5_SDMA_BASE    0x20040c00
#define C5_SDMA_REQUEST 0x20040808
#define C5_NSDMA        6
#define MMC_EOC         0x0001              /* end of command */
#define MMC_BRS         0x0008              /* data done */
#define MMC_EOFB        0x0010              /* card no longer busy */
#define MMC_CTO         0x0080              /* no answer */
#define MMC_CERR        0x4000              /* error bit in the card's answer */
static struct {
    SDState *card;
    uint16_t regs[0x80 / 4];
    uint32_t left;                          /* bytes of the data phase */
    bool read;
} c5_mmc;
static struct {
    uint32_t request, start, left, at, unit;
    bool fixed;
} c5_sdma[C5_NSDMA];

static void c5_mmc_update(void)
{
    c5_set_irq(C5_MMC_IRQ, (c5_mmc.regs[0x10 / 4] & c5_mmc.regs[0x14 / 4]) != 0);
}

/* Moves data while both the card's data phase and a DMA channel for it are open. */
static void c5_mmc_pump(void)
{
    uint8_t data[512];
    for (int n = 0; n < ARRAY_SIZE(c5_sdma); n++) {
        if (c5_sdma[n].start != 2 || c5_sdma[n].request != (c5_mmc.read ? 0x0f : 0x10)) {
            continue;
        }
        while (c5_mmc.left && c5_sdma[n].left) {
            uint32_t len = MIN(MIN(c5_mmc.left, c5_sdma[n].left), sizeof(data));
            if (c5_mmc.read) {
                for (uint32_t i = 0; i < len; i++) {
                    data[i] = sd_read_byte(c5_mmc.card);
                }
                cpu_physical_memory_write(c5_sdma[n].at, data, len);
            } else {
                cpu_physical_memory_read(c5_sdma[n].at, data, len);
                for (uint32_t i = 0; i < len; i++) {
                    sd_write_byte(c5_mmc.card, data[i]);
                }
            }
            c5_sdma[n].at += c5_sdma[n].fixed ? 0 : len;
            c5_sdma[n].left -= len;
            c5_mmc.left -= len;
            if (!c5_sdma[n].left) {
                c5_set_irq(n, true);
            }
            if (!c5_mmc.left) {
                c5_mmc.regs[0x10 / 4] |= MMC_BRS;
            }
        }
    }
    c5_mmc_update();
}

static void c5_mmc_command(uint16_t command)
{
    uint16_t *r = c5_mmc.regs;
    SDRequest request = { .cmd = command & 0x3f, .arg = r[0x04 / 4] | (uint32_t)r[0x08 / 4] << 16 };
    uint8_t answer[16] = { 0 };
    int type = (command >> 8) & 7, expected = type == 0 ? 0 : type == 2 ? 16 : 4;

    memset(&r[0x40 / 4], 0, 8 * sizeof(r[0]));
    c5_mmc.left = 0;
    if (command & 0x80) {
        r[0x10 / 4] |= MMC_EOC;                                       /* only the 80 clocks before the first command */
        return;
    }
    int length = c5_mmc.card ? sd_do_command(c5_mmc.card, &request, answer) : 0;
    qemu_log_mask(LOG_UNIMP, "mmc: command %d (%04x) %08x: %d bytes %08x\n", request.cmd, command, request.arg, length, ldl_be_p(answer));
    if (length < expected) {
        r[0x10 / 4] |= MMC_CTO;
        return;
    }
    for (int i = 0; i < 8 && expected; i++) {
        r[0x40 / 4 + 7 - i] = lduw_be_p(answer + 2 * i);
    }
    if (type == 1 && (ldl_be_p(answer) & 0xfdf98008)) {               /* the error bits of the card status */
        r[0x10 / 4] |= MMC_CERR;
    }
    r[0x10 / 4] |= MMC_EOC | (command & 0x0800 ? MMC_EOFB : 0);
    if (((command >> 12) & 3) == 3) {
        c5_mmc.read = command & 0x8000;
        c5_mmc.left = ((r[0x24 / 4] & 0x7ff) + 1) * ((r[0x28 / 4] & 0x7ff) + 1);
        c5_mmc_pump();
    }
}

static bool c5_mmc_access(hwaddr addr, bool write, uint32_t *value)
{
    if (addr < C5_MMC_BASE || addr >= C5_MMC_BASE + 0x80) {
        return false;
    }
    uint32_t reg = addr - C5_MMC_BASE;
    if (!write) {
        *value = reg == 0x68 ? 1 : reg == 0x3c ? 0x20 : c5_mmc.regs[reg / 4];       /* revision: assumed */
        return true;
    }
    if (reg == 0x10) {
        c5_mmc.regs[reg / 4] &= ~*value;
    } else if (reg == 0x64 && (*value & 2)) {
        memset(c5_mmc.regs, 0, sizeof(c5_mmc.regs));
        c5_mmc.left = 0;
    } else {
        c5_mmc.regs[reg / 4] = *value;
        if (reg == 0) {
            c5_mmc_command(*value);
        }
    }
    c5_mmc_update();
    return true;
}

/* Returns true when a read is answered here; writes also stay in the window. */
static bool c5_sdma_access(hwaddr addr, bool write, uint32_t *value, const uint32_t *window)
{
    if (write && addr >= C5_SDMA_REQUEST && addr < C5_SDMA_REQUEST + 4 * C5_NSDMA) {
        c5_sdma[(addr - C5_SDMA_REQUEST) >> 2].request = *value;
    }
    if (addr < C5_SDMA_BASE || addr >= C5_SDMA_BASE + 0x400 * C5_NSDMA) {
        return false;
    }
    int n = (addr - C5_SDMA_BASE) >> 10;
    const uint32_t *r = window + (C5_SDMA_BASE + 0x400 * n - 0x20000000) / 4;
    if (!write) {
        if ((addr & 0x3ff) == 0x2c && c5_sdma[n].start == 2) {
            *value = c5_sdma[n].left / c5_sdma[n].unit - 1;
            return true;
        }
        return false;
    }
    if ((addr & 0x3ff) == 0x08) {
        bool read = c5_sdma[n].request == 0x0f;
        c5_set_irq(n, false);
        c5_sdma[n].start = 0;
        if (*value == 2 && (read || c5_sdma[n].request == 0x10)) {
            c5_sdma[n].start = 2;
            c5_sdma[n].unit = MAX(MIN(r[0x1c / 4], r[0x28 / 4]) / 8, 1);
            c5_sdma[n].left = (r[0x2c / 4] + 1) * c5_sdma[n].unit;
            c5_sdma[n].at = r[(read ? 0x20 : 0x14) / 4];
            c5_sdma[n].fixed = !r[(read ? 0x24 : 0x18) / 4];
            c5_mmc_pump();
        } else if (*value) {
            qemu_log_mask(LOG_UNIMP, "dma: channel %d request 0x%x: not modelled\n", n, c5_sdma[n].request);
        }
    }
    return false;
}

static void c5_mmc_init(void)
{
    BlockBackend *blk = blk_by_name("card");
    if (blk) {
        c5_mmc.card = sd_init(blk, false);
        if (!c5_mmc.card) {
            exit(1);
        }
        device_cold_reset(DEVICE(c5_mmc.card));
        c5_card_in = true;
        c5_gpio_update();
    }
}

/* What the panel shows: the graphics layer of the last frame sent (the video layers are not drawn yet). */
static void c5_dss_draw(void)
{
    const uint32_t *d = c5_dss.dispc;
    unsigned width = (d[0x7c / 4] & 0x7ff) + 1, height = ((d[0x7c / 4] >> 16) & 0x7ff) + 1;
    unsigned attr = d[0xa0 / 4], format = (attr >> 1) & 0xf, bytes = format == 6 ? 2 : 4;
    unsigned gw = (d[0x8c / 4] & 0x7ff) + 1, gh = ((d[0x8c / 4] >> 16) & 0x7ff) + 1;
    unsigned gx = d[0x88 / 4] & 0x7ff, gy = (d[0x88 / 4] >> 16) & 0x7ff;
    hwaddr at = d[0x80 / 4];
    DisplaySurface *surface = qemu_console_surface(c5_dss.console);
    /* the panel turns the picture itself (command 0x36): a picture that needs more than 240 columns lies on its side */
    unsigned sw = surface_width(surface), sh = surface_height(surface), px = c5_dss.column[0], py = c5_dss.page[0];
    if (px + width > 320 || py + height > 320) {
        return;
    }
    if ((sw != 240 && sw != 320) || px + width > sw || py + height > sh) {
        sw = px + width > 240 ? 320 : 240;
        sh = 560 - sw;
        if (py + height > sh) {
            return;
        }
        qemu_console_resize(c5_dss.console, sw, sh);
        surface = qemu_console_surface(c5_dss.console);
        memset(surface_data(surface), 0, surface_stride(surface) * sh);
    }
    for (unsigned y = 0; y < height; y++) {
        memset((uint32_t *)((uint8_t *)surface_data(surface) + (py + y) * surface_stride(surface)) + px, 0, width * 4);
    }
    if ((attr & 1) && (format == 6 || format == 8)) {
        for (unsigned y = 0; y < gh; y++) {
            uint32_t *line = gy + y >= height ? NULL : (uint32_t *)((uint8_t *)surface_data(surface) + (py + gy + y) * surface_stride(surface)) + px + gx;
            for (unsigned x = 0; x < gw; x++) {
                uint8_t pixel[4] = { 0 };
                cpu_physical_memory_read(at, pixel, bytes);
                if (line && gx + x < width) {
                    uint32_t v = ldl_le_p(pixel);
                    line[x] = bytes == 4 ? v & 0xffffff
                              : rgb_to_pixel32((v >> 11) << 3, ((v >> 5) & 0x3f) << 2, (v & 0x1f) << 3);
                }
                at += bytes + (int32_t)d[0xb0 / 4] - 1;
            }
            at += (int32_t)d[0xac / 4] - 1;
        }
    }
    dpy_gfx_update_full(c5_dss.console);
}

static void c5_dss_refresh(void *opaque)
{
}

static const GraphicHwOps c5_dss_console_ops = {
    .gfx_update = c5_dss_refresh,      /* the panel keeps its picture: it changes when a frame is sent */
};

static void c5_dss_update(void)
{
    c5_set_irq(0x92, c5_dss.dispc[0x18 / 4] & c5_dss.dispc[0x1c / 4]);
}

static void c5_dss_frame(void *opaque)
{
    uint32_t *control = &c5_dss.dispc[0x40 / 4];
    if (!(*control & 1)) {
        return;
    }
    c5_dss_draw();
    c5_dss.dispc[0x18 / 4] |= (c5_dss.dispc[0xa0 / 4] & 1) << 7;              /* end of the graphics window (OMAP2 numbering) */
    c5_dss.dispc[0x18 / 4] |= (c5_dss.dispc[0xcc / 4] & 1) << 11;             /* and of the video windows */
    c5_dss.dispc[0x18 / 4] |= (c5_dss.dispc[0x15c / 4] & 1) << 13;
    if (*control & 0x800) {
        *control &= ~1;
        c5_dss.rfbi[0x40 / 4] &= ~0x10;
        c5_dss.rfbi[0x44 / 4] = 0;
        c5_dss.dispc[0x18 / 4] |= 1;                                      /* frame done */
    } else {
        c5_dss.dispc[0x18 / 4] |= 2;                                      /* vertical sync */
        timer_mod(c5_dss.frame, qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + NANOSECONDS_PER_SECOND / 60);
    }
    c5_dss_update();
}

/* Handles an access when the address is one of the display's registers. */
static bool c5_dss_access(hwaddr addr, bool write, uint32_t *value)
{
    if (addr >= C5_RFBI_BASE && addr < C5_RFBI_BASE + 0x100) {
        uint32_t reg = addr - C5_RFBI_BASE;
        if (write) {
            c5_dss.rfbi[reg / 4] = *value;
            qemu_log_mask(LOG_UNIMP, "rfbi: +%02x <- %08x\n", reg, *value);
            if (reg == 0x4c) {
                c5_dss.command = *value;
                c5_dss.nparam = 0;
            } else if (reg == 0x50 && c5_dss.nparam < 4) {
                c5_dss.param[c5_dss.nparam++] = *value;
                if (c5_dss.nparam == 4 && (c5_dss.command == 0x2a || c5_dss.command == 0x2b)) {
                    uint16_t *range = c5_dss.command == 0x2a ? c5_dss.column : c5_dss.page;
                    range[0] = lduw_be_p(c5_dss.param);
                    range[1] = lduw_be_p(c5_dss.param + 2);
                }
            }
        } else {
            *value = c5_dss.rfbi[reg / 4];
        }
    } else if (addr >= C5_DISPC_BASE && addr < C5_DISPC_BASE + 0x400) {
        uint32_t reg = addr - C5_DISPC_BASE;
        if (!write) {
            *value = c5_dss.dispc[reg / 4];
            return true;
        }
        qemu_log_mask(LOG_UNIMP, "dispc: +%03x <- %08x\n", reg, *value);
        if (reg == 0x18) {
            c5_dss.dispc[reg / 4] &= ~*value;
        } else {
            c5_dss.dispc[reg / 4] = *value;
        }
        if (reg == 0x40) {
            c5_dss.dispc[reg / 4] &= ~0x20;
        }
        c5_dss_update();
    } else {
        return false;
    }
    uint32_t control = c5_dss.dispc[0x40 / 4];
    bool ready = (control & 1) && (!(control & 0x800) || (c5_dss.rfbi[0x40 / 4] & 0x11) == 0x11);
    if (write && ready && !timer_pending(c5_dss.frame)) {
        timer_mod(c5_dss.frame, qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL) + NANOSECONDS_PER_SECOND / 100);
    }
    return true;
}

/*
 * Calls into the secure environment. command and arguments are physical addresses; the command is a 12-byte application ID and
 * a number at +0xe. Number 0x14 of hal_sec_cmt_api.c (0xc636877a) checks a program image: arguments {flags, image}. An image
 * has a 0x400-byte header: magic, +0x20 length - 1, +0x24 SHA-1 of what follows the header, then signatures. The hash is
 * checked here; the signatures are not, as their format and root key are not known.
 */
#define C5_SECURE       0xfe0
static uint32_t c5_secure_arguments, c5_secure_result;
/* what the monitor gives the normal world besides r0: r4 (1 done, 4 call function r0 with r1-r3 and resume with command 3), r1-r3 */
static uint32_t c5_secure_reply[4];

#include "nokia_c5_pa.c.inc"

/*
 * -M nokia-c5,secure-apps=on[,secure-key=FILE]: run the firmware's secure applications (nokia_c5_pa.c.inc). FILE holds the 32-byte
 * random key of this virtual phone and is made at the first start; without it the key lasts for one run.
 */
#define C5_APPS     0x103d0000
static struct {
    bool on, ready, stopped;
    char *key;
    uint32_t function, store;           /* the normal world's callback and store buffer, command 0x13 */
    enum { C5_PA_IDLE, C5_PA_ALLOC, C5_PA_FREE, C5_PA_SAVE } wait;
    uint32_t buffer[4], buffers;        /* shared buffers given to the application in this call */
} c5_pa;

static bool c5_pa_guest(uint32_t addr, void *buf, uint32_t length, bool write)
{
    if (addr < C5_SDRAM_BASE || length > current_machine->ram_size ||
        addr - C5_SDRAM_BASE > current_machine->ram_size - length) {
        return false;
    }
    cpu_physical_memory_rw(addr, buf, length, write);
    return true;
}

static void c5_pa_random(void *buf, uint32_t length)
{
    qemu_guest_getrandom_nofail(buf, length);
}

static void c5_pa_log(const char *text)
{
    qemu_log_mask(LOG_UNIMP, "secure app: %s\n", text);
}

static void c5_pa_init(void)
{
    g_autofree char *data = NULL;
    gsize length = 0;
    pa.guest = c5_pa_guest;
    pa.random = c5_pa_random;
    pa.log = c5_pa_log;
    if (!c5_pa.on) {
        return;
    }
    if (c5_pa.key && g_file_test(c5_pa.key, G_FILE_TEST_EXISTS)) {
        g_autoptr(GError) error = NULL;
        if (!g_file_get_contents(c5_pa.key, &data, &length, &error)) {
            error_report("nokia-c5: %s", error->message);
            exit(1);
        }
        if (length != sizeof(pa.key)) {
            error_report("nokia-c5: %s is not a key of %zu bytes", c5_pa.key, sizeof(pa.key));
            exit(1);
        }
        memcpy(pa.key, data, length);
        return;
    }
    qemu_guest_getrandom_nofail(pa.key, sizeof(pa.key));
    if (c5_pa.key && (!g_file_set_contents_full(c5_pa.key, (char *)pa.key, sizeof(pa.key), G_FILE_SET_CONTENTS_CONSISTENT, 0600, NULL))) {
        error_report("nokia-c5: cannot write %s", c5_pa.key);
        exit(1);
    }
}

static void c5_pa_ask(int wait, uint32_t operation, uint32_t argument)
{
    c5_pa.wait = wait;
    c5_secure_result = c5_pa.function;
    c5_secure_reply[0] = 4;
    c5_secure_reply[1] = operation;
    c5_secure_reply[2] = argument;
    c5_secure_reply[3] = 0;
}

/* Go on until the application needs the normal world or is done. */
static void c5_pa_continue(bool run)
{
    if (run) {
        int state = pa_run();
        if (state == PA_CALLBACK) {
            c5_pa_ask(C5_PA_ALLOC, pa.callback[0], pa.callback[1]);
            return;
        }
        c5_pa.stopped = state == PA_STOPPED;
        if (!c5_pa.stopped) {
            c5_pa.buffers = 0;
            uint8_t store[PA_STORE];
            if (pa.dirty && pa_store_close(store)) {
                pa.dirty = false;
                cpu_physical_memory_write(c5_pa.store, store, sizeof(store));
                c5_pa_ask(C5_PA_SAVE, 3, 0);
                return;
            }
        }
    }
    if (c5_pa.buffers) {
        c5_pa_ask(C5_PA_FREE, 2, c5_pa.buffer[--c5_pa.buffers]);
        return;
    }
    c5_pa.wait = C5_PA_IDLE;
    c5_secure_result = c5_pa.stopped ? -1 : 1;
    uint8_t status[8];
    cpu_physical_memory_read(pa.args[1], status, sizeof(status));
    qemu_log_mask(LOG_UNIMP, "secure app: %s %s, response %08x %08x, %" PRIu64 " instructions\n",
                  c5_pa.stopped ? "stopped:" : "done", pa.why, ldl_le_p(status), ldl_le_p(status + 4), pa.steps);
}

static bool c5_pa_call(uint8_t number)
{
    uint32_t a[6];
    if (number == 0x03 && c5_pa.wait != C5_PA_IDLE) {
        /* the callback's result is in r5 itself */
        int was = c5_pa.wait;
        if (was == C5_PA_ALLOC) {
            pa.r[0] = c5_secure_arguments;
            if (c5_secure_arguments && c5_pa.buffers < ARRAY_SIZE(c5_pa.buffer)) {
                c5_pa.buffer[c5_pa.buffers++] = c5_secure_arguments;
            }
        }
        qemu_log_mask(LOG_UNIMP, "secure app: callback %d, result 0x%x\n", was, c5_secure_arguments);
        c5_pa_continue(was == C5_PA_ALLOC);
        return true;
    }
    cpu_physical_memory_read(c5_secure_arguments, a, sizeof(a));
    for (int i = 0; i < 6; i++) {
        a[i] = le32_to_cpu(a[i]);
    }
    uint8_t store[PA_STORE];
    if (number == 0x13 && a[3] == PA_STORE && c5_pa_guest(a[2], store, sizeof(store), false)) {
        c5_pa.function = a[1];
        c5_pa.store = a[2];
        int records = pa_store_open(store);
        if (records < 0) {
            c5_pa.ready = false;
            warn_report("nokia-c5: the secure store is damaged or belongs to another secure-key; secure applications are off");
            return true;                /* -1 */
        }
        c5_pa.ready = true;
        qemu_log_mask(LOG_UNIMP, "secure app: store opened, %d records\n", records);
        c5_secure_result = 1;
        return true;
    }
    if (number == 0x12 && c5_pa.ready && c5_pa.wait == C5_PA_IDLE) {
        uint8_t entry[0x20], request[16] = { 0 };
        for (uint32_t at = C5_APPS; at < C5_APPS + 0x200; at += sizeof(entry)) {
            cpu_physical_memory_read(at, entry, sizeof(entry));
            if (memcmp(entry + 0x14, "PA_", 3)) {
                break;
            }
            if (C5_APPS + ldl_le_p(entry) == a[1]) {
                cpu_physical_memory_read(a[3], request, sizeof(request));
                qemu_log_mask(LOG_UNIMP, "secure app: %.12s function 0x%02x overlay %u, request %08x %08x %08x\n", entry + 0x14,
                              request[2], a[5], ldl_le_p(request + 4), ldl_le_p(request + 8), ldl_le_p(request + 12));
                c5_pa.buffers = 0;
                c5_pa.stopped = !pa_start(a[1], ldl_le_p(entry + 4), a[3], a[4], a[5]);
                c5_pa_continue(!c5_pa.stopped);
                return true;
            }
        }
    }
    return false;
}

static bool c5_image_valid(uint32_t image)
{
    uint8_t header[0x38], digest[20];
    gsize digest_len = sizeof(digest);
    cpu_physical_memory_read(image, header, sizeof(header));
    uint32_t end = ldl_le_p(header + 0x20) + 1;
    if (ldl_le_p(header) != 0x809795a3 || end <= 0x400 || end > 16 * MiB) {
        return false;
    }
    g_autofree uint8_t *body = g_malloc(end - 0x400);
    cpu_physical_memory_read(image + 0x400, body, end - 0x400);
    g_autoptr(GChecksum) sum = g_checksum_new(G_CHECKSUM_SHA1);
    g_checksum_update(sum, body, end - 0x400);
    g_checksum_get_digest(sum, digest, &digest_len);
    return memcmp(digest, header + 0x24, sizeof(digest)) == 0;
}

static void c5_secure_call(uint32_t command)
{
    static const uint8_t application[12] = { 0xab, 0x0f, 0xbd, 0x96, 0xaf, 0x2a, 0xc2, 0x71, 0xd2, 0x62, 0x64, 0xaf };
    uint8_t id[16], arguments[12];
    cpu_physical_memory_read(command, id, sizeof(id));
    cpu_physical_memory_read(c5_secure_arguments, arguments, sizeof(arguments));
    uint32_t image = ldl_le_p(arguments + 4);
    c5_secure_result = -1;
    c5_secure_reply[0] = 1;
    if (c5_pa.on && !memcmp(id, application, sizeof(application)) && c5_pa_call(id[14])) {
        return;
    }
    if (!memcmp(id, application, sizeof(application)) && id[14] == 0x14 && c5_image_valid(image)) {
        c5_secure_result = 1;
    }
    /* The hardware random number generator: fill the buffer (physical address, length) (cellular software and E52 alike). */
    uint32_t length = ldl_le_p(arguments + 8);
    if (!memcmp(id, application, sizeof(application)) && id[14] == 0x0a && length <= 0x1000 && image >= C5_SDRAM_BASE &&
        image - C5_SDRAM_BASE < current_machine->ram_size - length) {
        uint8_t random[0x1000];
        qemu_guest_getrandom_nofail(random, length);
        cpu_physical_memory_write(image, random, length);
        c5_secure_result = 1;
    }
    qemu_log_mask(LOG_UNIMP, "secure: %08x %08x %08x %08x (0x%08x) -> %d\n", ldl_be_p(id), ldl_be_p(id + 4), ldl_be_p(id + 8),
                  ldl_be_p(id + 12), image, (int)c5_secure_result);
}

static uint64_t c5_window_read(void *opaque, hwaddr offset, unsigned size)
{
    C5Window *w = opaque;
    hwaddr addr = w->base + offset;
    if (addr == C5_INTC_BASE + C5_SECURE) {
        return c5_secure_result;
    }
    if (addr > C5_INTC_BASE + C5_SECURE && addr <= C5_INTC_BASE + C5_SECURE + 0x10) {
        return c5_secure_reply[(addr - C5_INTC_BASE - C5_SECURE) / 4 - 1];
    }
    if (addr >= C5_SHAM_BASE && addr < C5_SHAM_BASE + 0x1c) {
        uint32_t reg = addr - C5_SHAM_BASE;
        return reg < 0x14 ? c5_sham.digest[reg >> 2] : reg == 0x14 ? c5_sham.count : c5_sham.control;
    }
    if (addr >= C5_SEM_BASE && addr < C5_SEM_BASE + 4 * C5_NSEM) {
        bool *taken = &c5_sem_taken[(addr - C5_SEM_BASE) >> 2];
        uint32_t got = !*taken;
        *taken = true;
        return got;
    }
    uint32_t dss;
    if (c5_dss_access(addr & ~3, false, &dss) || c5_gdma_read(addr & ~3, &dss) || c5_mmc_access(addr & ~3, false, &dss) ||
        c5_sdma_access(addr & ~3, false, &dss, w->regs)) {
        return extract32(dss, (offset & 3) * 8, size * 8);
    }
    uint32_t word = c5_status(addr & ~3, w->regs[offset >> 2]);
    c5_i2c_access(addr & ~3, false, &word, 0);
    c5_gpio_access(addr & ~3, false, &word);
    c5_line_read(addr & ~3, w->base == 0x20000000 ? w->regs[0x33804 >> 2] : 0, &word);
    if (!w->seen[offset >> 2]) {
        w->seen[offset >> 2] = 1;
        qemu_log_mask(LOG_UNIMP, "%s: read  0x%08" HWADDR_PRIx " -> 0x%08x\n", w->name, addr, word);
    }
    return extract32(word, (offset & 3) * 8, size * 8);
}

static void c5_window_write(void *opaque, hwaddr offset, uint64_t value, unsigned size)
{
    C5Window *w = opaque;
    hwaddr addr = w->base + offset;
    if (addr == 0x401e0000 || addr == 0x401e2000) {
        c5_xti(addr, value);
        return;
    }
    /*
     * The cellular software's trace (4 KiB channels from 0x40140000): a header word at +0, then format strings and
     * arguments as words. Printed as text, one message per header, after "[isa]".
     */
    if (addr >= 0x40140000 && addr < 0x40200000) {
        if ((addr & 0xfff) == 0) {
            fputs("\n[isa]", stderr);
        }
        for (int i = 0; i < size; i++) {
            uint8_t c = value >> (8 * i);
            fputc(c >= 0x20 && c < 0x7f ? c : ' ', stderr);
        }
    }
    if (addr >= 0x08000180 && addr < 0x08000180 + 0x10 * C5_VRFB_CTX) {
        c5_vrfb[(addr - 0x08000180) >> 4][(addr >> 2) & 3] = value;
    }
    uint32_t dss = value;
    if (c5_dss_access(addr & ~3, true, &dss) || c5_gdma_write(addr & ~3, value) || c5_mmc_access(addr & ~3, true, &dss)) {
        return;
    }
    c5_sdma_access(addr & ~3, true, &dss, w->regs);
    if (addr == C5_INTC_BASE + C5_SECURE) {
        c5_secure_call(value);
        return;
    }
    if (addr >= C5_SHAM_BASE && addr < C5_SHAM_BASE + 0x5c) {
        c5_sham_write(addr - C5_SHAM_BASE, value);
        return;
    }
    if (addr == C5_INTC_BASE + C5_SECURE + 4) {
        c5_secure_arguments = value;
        return;
    }
    if (addr == C5_INTC_BASE + 0x0c) {
        c5_intc_enable(value, true);
    } else if (addr == C5_INTC_BASE + 0x10) {
        c5_intc_enable(value, false);
    } else if (addr == C5_INTC_BASE + 0x88) {
        c5_intc.lock++;
        c5_intc_update();
    } else if (addr == C5_INTC_BASE + 0x8c) {
        c5_intc.lock -= c5_intc.lock > 0;
        c5_intc_update();
    } else if (addr == C5_INTC_BASE + 0x90) {
        c5_intc.lock = value;
        c5_intc_update();
    } else if (addr == 0x20040284) {
        c5_swi_set((c5_swi | value) & ~(1 << 2));      /* 2, "message taken", needs no more than another try */
        if (value & 0x15) {
            c5_dsp_kick();
        }
    } else if (addr == 0x20033118 && (value & 1)) {
        c5_swi_set(c5_swi | 1 << 5);                   /* the last step of starting the DSP (0xc63c8eca) */
    } else if (addr == 0x20040288) {
        c5_swi_set(c5_swi & ~value);
    } else if (addr == C5_GPT + 0x28 || addr == C5_GPT + 0x48) {
        c5_timer_write(C5_NTIMER, value, addr == C5_GPT + 0x48);
    } else if (addr >= C5_TIMER_BASE + 0x20 && addr < C5_TIMER_BASE + 0x20 + 4 * C5_NTIMER) {
        c5_timer_write((addr - C5_TIMER_BASE - 0x20) >> 2, value, false);
    } else if (addr >= C5_TIMER_BASE + 0x40 && addr < C5_TIMER_BASE + 0x40 + 4 * C5_NTIMER) {
        c5_timer_write((addr - C5_TIMER_BASE - 0x40) >> 2, value, true);
    } else if (addr >= C5_SEM_BASE && addr < C5_SEM_BASE + 4 * C5_NSEM) {
        c5_sem_taken[(addr - C5_SEM_BASE) >> 2] = false;
    }
    if (addr == C5_CBUS_BASE + 0x18) {
        w->regs[(C5_CBUS_BASE + 0x20 - w->base) >> 2] = c5_cbus_command(value, false, 0);
    } else if (addr == C5_CBUS_BASE + 0x1c) {
        c5_cbus_command(value, true, w->regs[(C5_CBUS_BASE + 0x20 - w->base) >> 2]);
    }
    uint32_t slave = w->regs[((offset & ~0x7f) + 0x2c) >> 2];
    uint32_t i2c = value;
    c5_i2c_access(addr & ~3, true, &i2c, slave);
    value = i2c;
    uint32_t gpio = value;
    c5_gpio_access(addr & ~3, true, &gpio);
    if (addr == 0x20033114 && (value & 1)) {
        /* hw_reset_generate() of the cellular software: a new language, a crash. The phone starts again. */
        qemu_log_mask(LOG_UNIMP, "the phone resets itself\n");
        qemu_system_reset_request(SHUTDOWN_CAUSE_GUEST_RESET);
    }
    if (addr == 0x200336a0) {
        if (value & 0x40000) {
            c5_set_irq(0x114, false);
        }
        if (value & 0x80000) {
            c5_set_irq(0x115, false);
        }
    }
    if (addr >= C5_CLOCK_BASE && addr < C5_CLOCK_END && ((addr & 0xf) == 4 || (addr & 0xf) == 8)) {
        uint32_t *state = &w->regs[(offset & ~0xf) >> 2];
        uint32_t before = *state;
        *state = (addr & 0xf) == 4 ? *state | value : *state & ~value;
        if ((addr & ~0xf) == 0x20033150) {
            /*
             * Power domains: clearing bit 13 or 12 switches one on, and the power resource manager (0x800a9bb4) waits for the
             * event that it is up: event 18 (IRQ 0x114) or 19 (IRQ 0x115). The handler (0x800a8908) clears it at 0x200336a0.
             */
            uint32_t on = before & ~*state;
            if (on & 0x2000) {
                c5_set_irq(0x114, true);
            }
            if (on & 0x1000) {
                c5_set_irq(0x115, true);
            }
        }
        if ((addr & ~0xf) == 0x20033100) {
            c5_pll1_off = *state & 0x80;
        }
    }
    uint32_t *reg = &w->regs[offset >> 2];
    *reg = deposit32(*reg, (offset & 3) * 8, size * 8, value);
    if (!(w->seen[offset >> 2] & 2)) {
        w->seen[offset >> 2] |= 2;
        qemu_log_mask(LOG_UNIMP, "%s: write 0x%08" HWADDR_PRIx " <- 0x%08" PRIx64 "\n", w->name, addr, value);
    }
}

static const MemoryRegionOps c5_window_ops = {
    .read = c5_window_read,
    .write = c5_window_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid.min_access_size = 1,
    .valid.max_access_size = 4,
};

static C5Window *c5_window[ARRAY_SIZE(c5_windows)];

static void c5_window_reset(int n)
{
    hwaddr base = c5_windows[n].base;
    memset(c5_window[n]->regs, 0, c5_windows[n].size);
    memset(c5_window[n]->seen, 0, c5_windows[n].size / 4);                /* log the first accesses again */
    if (base <= 0x20032604 && 0x20032604 - base < c5_windows[n].size) {
        /* The power resource manager starts out assuming PLL 1; the loader must have set it to one of the levels. */
        c5_window[n]->regs[(0x20032604 - base) >> 2] = C5_PLL(82, 6);
    }
}

static void c5_window_init(int n)
{
    const char *name = c5_windows[n].name;
    hwaddr base = c5_windows[n].base;
    uint64_t size = c5_windows[n].size;
    C5Window *w = c5_window[n] = g_new0(C5Window, 1);
    w->name = name;
    w->base = base;
    w->regs = g_new0(uint32_t, size / 4);
    w->seen = g_new0(uint8_t, size / 4);
    c5_window_reset(n);
    memory_region_init_io(&w->mr, NULL, &c5_window_ops, w, name, size);
    memory_region_add_subregion(get_system_memory(), base, &w->mr);
}

/* Addresses below the external memory with nothing modelled: reads give 0 and every access is logged with its code address. */
static void c5_hole_log(const char *what, hwaddr addr, uint64_t value)
{
    uint32_t pc = 0, lr = 0;
    if (current_cpu) {
        cpu_restore_state(current_cpu, current_cpu->mem_io_pc);
        pc = ARM_CPU(current_cpu)->env.regs[15];
        lr = ARM_CPU(current_cpu)->env.regs[14];
    }
    qemu_log_mask(LOG_UNIMP, "hole: %s 0x%08" HWADDR_PRIx " %08" PRIx64 " pc %08x lr %08x\n", what, addr, value, pc, lr);
}

static uint64_t c5_hole_read(void *opaque, hwaddr addr, unsigned size)
{
    c5_hole_log("read ", addr, 0);
    return 0;
}

static void c5_hole_write(void *opaque, hwaddr addr, uint64_t value, unsigned size)
{
    c5_hole_log("write", addr, value);
}

static const MemoryRegionOps c5_hole_ops = {
    .read = c5_hole_read,
    .write = c5_hole_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid.min_access_size = 1,
    .valid.max_access_size = 4,
};

/*
 * The flash: a Samsung OneNAND at address 0 (registers as in Linux include/linux/mtd/onenand_regs.h). mednand.pdd (0x800d1080)
 * knows a list of them (0xc8005b30); which one the C5 has is not known. The firmware's flash layout ends at 0x0fa40000, which
 * fits a 2 Gbit chip: 2048 blocks of 64 pages of 2048 + 64 bytes, device 0x0040 version 0x0100, assumed.
 *   bytes 0x00000 boot RAM (1 KiB), 0x00400 and 0x00c00 the two data RAMs (2 KiB each); 0x10000 their spare areas (32, 64, 64
 *   bytes, 16 for each sector); 0x1e000 registers, 16 bits each
 * Contents come from -drive if=none,id=flash: 2112 bytes per page, data then spare. Without one the flash is blank. Operations finish at
 * once; the ECC is not calculated and always good.
 */
#define C5_NAND_PAGE    2112
#define C5_NAND_PAGES   64
#define C5_NAND_BLOCKS  2048
#define C5_NAND_SIZE    ((int64_t)C5_NAND_PAGE * C5_NAND_PAGES * C5_NAND_BLOCKS)
static struct {
    BlockBackend *blk;
    MemoryRegion mr;
    uint8_t ram[0x1400], spare[0xa0];
    uint16_t regs[0x1000];
    uint8_t lock[C5_NAND_BLOCKS];   /* as register F24E: 4 unlocked, 2 locked, 1 locked until reset */
    bool cache;                 /* a cache read is running: the next page to hand over */
    uint16_t cache_block, cache_address, cache_bsa;
} c5_nand;
#define NREG(n)         c5_nand.regs[(n) - 0xf000]

/*
 * Demand paging reads the flash all the time, and each read of the image goes through a thread of QEMU while the phone waits. So 16 pages
 * are read at once and the last 128 such pieces (4 MiB) are kept. Writes go to the image at once.
 */
#define C5_NAND_PIECE   16
#define C5_NAND_KEPT    128
static struct {
    int64_t piece;              /* 0: empty, otherwise its number + 1 */
    uint64_t used;
    uint8_t *data;
} c5_nand_kept[C5_NAND_KEPT];

static uint8_t *c5_nand_keep(int64_t page, bool load)
{
    static uint64_t clock;
    int64_t piece = page / C5_NAND_PIECE;
    int at = 0;
    for (int n = 0; n < C5_NAND_KEPT; n++) {
        if (c5_nand_kept[n].piece == piece + 1) {
            c5_nand_kept[n].used = ++clock;
            return c5_nand_kept[n].data + page % C5_NAND_PIECE * C5_NAND_PAGE;
        }
        if (c5_nand_kept[n].used < c5_nand_kept[at].used) {
            at = n;
        }
    }
    if (!load) {
        return NULL;
    }
    if (!c5_nand_kept[at].data) {
        c5_nand_kept[at].data = g_malloc(C5_NAND_PIECE * C5_NAND_PAGE);
    }
    c5_nand_kept[at].piece = 0;
    if (blk_pread(c5_nand.blk, piece * C5_NAND_PIECE * C5_NAND_PAGE, C5_NAND_PIECE * C5_NAND_PAGE, c5_nand_kept[at].data, 0) < 0) {
        return NULL;
    }
    c5_nand_kept[at].piece = piece + 1;
    c5_nand_kept[at].used = ++clock;
    return c5_nand_kept[at].data + page % C5_NAND_PIECE * C5_NAND_PAGE;
}

static void c5_nand_page(int block, int page, uint8_t *data, bool write)
{
    int64_t at = (int64_t)(block * C5_NAND_PAGES + page) * C5_NAND_PAGE;
    uint8_t *kept = c5_nand.blk ? c5_nand_keep(block * C5_NAND_PAGES + page, !write) : NULL;
    if (kept) {
        memcpy(write ? kept : data, write ? data : kept, C5_NAND_PAGE);
        if (!write) {
            return;
        }
    }
    if (!c5_nand.blk) {
        memset(data, 0xff, write ? 0 : C5_NAND_PAGE);
    } else if ((write ? blk_pwrite(c5_nand.blk, at, C5_NAND_PAGE, data, 0) : blk_pread(c5_nand.blk, at, C5_NAND_PAGE, data, 0)) < 0) {
        error_report("nokia-c5: flash %s error, block %d page %d", write ? "write" : "read", block, page);
    }
}

static void c5_nand_reset(void)
{
    uint16_t setup = NREG(0xf221);
    memset(c5_nand.regs, 0, sizeof(c5_nand.regs));
    NREG(0xf000) = 0x00ec;     /* manufacturer: Samsung */
    NREG(0xf001) = 0x0040;     /* device */
    NREG(0xf002) = 0x0100;     /* version */
    NREG(0xf003) = 0x0800;     /* data RAM, words */
    NREG(0xf004) = 0x0200;     /* boot RAM, words */
    NREG(0xf005) = 0x0201;     /* data RAMs, boot RAMs */
    NREG(0xf221) = setup ? setup : 0x40c0;
    NREG(0xf241) = 0x8080;     /* interrupt: reset done */
    NREG(0xf24e) = 0x0002;     /* locked */
    memset(c5_nand.lock, 2, sizeof(c5_nand.lock));
    c5_nand.cache = false;
}

static void c5_nand_command(uint16_t command)
{
    int block = NREG(0xf100) & (C5_NAND_BLOCKS - 1), page = (NREG(0xf107) >> 2) & 63, sector = NREG(0xf107) & 3;
    int bsa = (NREG(0xf200) >> 8) & 15, count = NREG(0xf200) & 3;
    uint8_t data[C5_NAND_PAGE];
    uint16_t done = 0x8000;
    bool failed = false;
    uint16_t load = command;
    count = count ? count : 4;
    NREG(0xf240) = 0;
    if (command == 0x0e || command == 0x0c) {
        /*
         * Cache read (mednand.pdd 0x800d5b70): start addresses 3 and 4 hold the first page, 1 and 8 the page after it. Every 0x0e
         * hands over one page and takes the address of a further one, 0x0c hands over the last. The data RAMs alternate.
         */
        uint16_t next_block = NREG(0xf100), next_address = NREG(0xf107);
        bool first = !c5_nand.cache;
        uint16_t address = first ? NREG(0xf103) : c5_nand.cache_address;
        block = (first ? NREG(0xf102) : c5_nand.cache_block) & (C5_NAND_BLOCKS - 1);
        page = (address >> 2) & 63;
        sector = address & 3;
        bsa = first ? bsa : c5_nand.cache_bsa;
        c5_nand.cache = command == 0x0e;
        c5_nand.cache_block = next_block;
        c5_nand.cache_address = next_address;
        c5_nand.cache_bsa = bsa ^ 4;
        load = 0x00;
    }
    switch (load) {
    case 0x00: case 0x13: case 0x80: case 0x1a:           /* load, load spare, program, program spare */ {
        bool write = load == 0x80 || load == 0x1a, whole = load == 0x00 || load == 0x80;
        int buffer = bsa & 8 ? (bsa & 4 ? 0xc00 : 0x400) : 0, spare = bsa & 8 ? (bsa & 4 ? 0x60 : 0x20) : 0;
        c5_nand_page(block, page, data, false);
        for (int i = 0; i < count; i++) {
            /* The buffer sectors wrap around within a data RAM, the flash sectors within the page. */
            int from = (sector + i) & 3, to = bsa & 8 ? ((bsa & 3) + i) & 3 : ((bsa & 1) + i) & 1;
            uint8_t *ram = &c5_nand.ram[buffer + 512 * to], *oob = &c5_nand.spare[spare + 16 * to];
            if (!write) {
                if (whole) {
                    memcpy(ram, data + 512 * from, 512);
                }
                memcpy(oob, data + 2048 + 16 * from, 16);
                continue;
            }
            for (int j = 0; whole && j < 512; j++) {
                data[512 * from + j] &= ram[j];
            }
            for (int j = 0; j < 16; j++) {
                data[2048 + 16 * from + j] &= oob[j];
            }
        }
        if (write && (failed = c5_nand.lock[block] != 4)) {
            NREG(0xf240) = 0x4400;                        /* locked, error */
        } else if (write) {
            c5_nand_page(block, page, data, true);
        }
        done |= write ? 0x40 : 0x80;
        break;
    }
    case 0x7d: case 0x7f:                                 /* 2X program: data RAM 0 to this block, 1 to the next (the other plane) */
        for (int plane = 0; plane < 2; plane++) {
            int at = (block & ~1) + plane;
            if (c5_nand.lock[at] != 4) {
                NREG(0xf240) = 0x4400;
                failed = true;
                continue;
            }
            c5_nand_page(at, page, data, false);
            for (int j = 0; j < 2048; j++) {
                data[j] &= c5_nand.ram[0x400 + 0x800 * plane + j];
            }
            for (int j = 0; j < 64; j++) {
                data[2048 + j] &= c5_nand.spare[0x20 + 0x40 * plane + j];
            }
            c5_nand_page(at, page, data, true);
        }
        done |= 0x40;
        break;
    case 0x94: case 0x95:                                 /* erase */
        if (c5_nand.lock[block] != 4) {
            NREG(0xf240) = 0x4400;
            failed = true;
        } else {
            memset(data, 0xff, sizeof(data));
            for (int i = 0; i < C5_NAND_PAGES; i++) {
                c5_nand_page(block, i, data, true);
            }
        }
        done |= 0x20;
        break;
    case 0x71:                                            /* erase verify */
        done |= 0x20;
        break;
    case 0x23: case 0x27: case 0x2a: case 0x2c:           /* unlock, unlock all, lock, lock tight */
        for (int i = command == 0x27 ? 0 : NREG(0xf24c); i < C5_NAND_BLOCKS && (command == 0x27 || i <= NREG(0xf24d) || i == NREG(0xf24c)); i++) {
            if (c5_nand.lock[i] != 1) {
                c5_nand.lock[i] = command == 0x2a ? 2 : command == 0x2c ? 1 : 4;
            }
        }
        break;
    case 0xf0: case 0xf3:
        c5_nand_reset();
        done |= 0x10;
        break;
    default:
        qemu_log_mask(LOG_UNIMP, "onenand: command 0x%02x is not modelled\n", command);
        break;
    }
    NREG(0xf241) |= done;
    qemu_log_mask(LOG_UNIMP, "onenand: %02x block %d page %d sector %d bsa %x count %d%s\n", command, block, page, sector, bsa, count,
                  failed ? " FAILED" : "");
}

static uint64_t c5_nand_read(void *opaque, hwaddr addr, unsigned size)
{
    if (addr < sizeof(c5_nand.ram)) {
        return ldn_le_p(c5_nand.ram + addr, size);
    } else if (addr >= 0x10000 && addr < 0x10000 + sizeof(c5_nand.spare)) {
        return ldn_le_p(c5_nand.spare + addr - 0x10000, size);
    } else if (addr >= 0x1e000) {
        if (addr == 2 * 0xf24e) {                         /* write protection of the block in start address 1 */
            return c5_nand.lock[NREG(0xf100) & (C5_NAND_BLOCKS - 1)];
        }
        return ldn_le_p((uint8_t *)c5_nand.regs + addr - 0x1e000, size);
    }
    qemu_log_mask(LOG_UNIMP, "onenand: read 0x%05" HWADDR_PRIx "\n", addr);
    return 0xffffffff;
}

static void c5_nand_write(void *opaque, hwaddr addr, uint64_t value, unsigned size)
{
    if (addr < 0x400) {                                   /* boot RAM: commands without the registers */
        if (addr == 0 && value == 0x90) {
            stw_le_p(c5_nand.ram, NREG(0xf000));
            stw_le_p(c5_nand.ram + 2, NREG(0xf001));
        } else if (value == 0xf0) {
            c5_nand_reset();
        }
    } else if (addr < sizeof(c5_nand.ram)) {
        stn_le_p(c5_nand.ram + addr, size, value);
    } else if (addr >= 0x10000 && addr < 0x10000 + sizeof(c5_nand.spare)) {
        stn_le_p(c5_nand.spare + addr - 0x10000, size, value);
    } else if (addr == 2 * 0xf220) {
        NREG(0xf220) = value;
        c5_nand_command(value);
    } else if (addr == 2 * 0xf241) {
        NREG(0xf241) &= value;                            /* writing 0 clears */
    } else if (addr >= 2 * 0xf100) {
        stn_le_p((uint8_t *)c5_nand.regs + addr - 0x1e000, size, value);
    }
}

static const MemoryRegionOps c5_nand_ops = {
    .read = c5_nand_read,
    .write = c5_nand_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid.min_access_size = 1,
    .valid.max_access_size = 4,
};

static void c5_nand_init(MemoryRegion *sysmem)
{
    c5_nand.blk = blk_by_name("flash");
    if (c5_nand.blk) {
        if (blk_getlength(c5_nand.blk) != C5_NAND_SIZE) {
            error_report("nokia-c5: the flash image must have %" PRId64 " bytes", C5_NAND_SIZE);
            exit(1);
        }
        blk_set_perm(c5_nand.blk, BLK_PERM_CONSISTENT_READ | BLK_PERM_WRITE, BLK_PERM_ALL, &error_fatal);
    }
    c5_nand_reset();
    memory_region_init_io(&c5_nand.mr, NULL, &c5_nand_ops, NULL, "c5.onenand", 128 * KiB);
    memory_region_add_subregion(sysmem, C5_NAND_BASE, &c5_nand.mr);
}

static void c5_put32(uint8_t *at, uint32_t value)
{
    at[0] = value; at[1] = value >> 8; at[2] = value >> 16; at[3] = value >> 24;
}

/*
 * -M nokia-c5,security-test=pass (off by default; not needed since the phone gets the area PASUBTOC of its firmware, with which
 * the test passes by itself on the C5-00). Without that area the cellular software's start-up self-test ST_SECURITY_TEST fails,
 * because the secure environment returns errors, and then the phone switches itself off. With the option the verdict of that one
 * test is ignored: in the copy of SOS-ISASW in the emulator's RAM, the branch taken when the server's answer is not "passed" is
 * replaced by a NOP (C5-00 071.005 at 0xc63e254c). The firmware files do not change, and the calls about identity, SIM lock,
 * certificates and DRM go on returning errors.
 */
static bool c5_security_test_pass;

static bool c5_get_secure_apps(Object *obj, Error **errp)
{
    return c5_pa.on;
}

static void c5_set_secure_apps(Object *obj, bool value, Error **errp)
{
    c5_pa.on = value;
}

static char *c5_get_secure_key(Object *obj, Error **errp)
{
    return g_strdup(c5_pa.key);
}

static void c5_set_secure_key(Object *obj, const char *value, Error **errp)
{
    g_free(c5_pa.key);
    c5_pa.key = g_strdup(value);
}

static char *c5_get_security_test(Object *obj, Error **errp)
{
    return g_strdup(c5_security_test_pass ? "pass" : "real");
}

static void c5_set_security_test(Object *obj, const char *value, Error **errp)
{
    if (strcmp(value, "pass") && strcmp(value, "real")) {
        error_setg(errp, "security-test is \"real\" or \"pass\"");
        return;
    }
    c5_security_test_pass = !strcmp(value, "pass");
}

static void c5_ignore_security_verdict(uint8_t *image, size_t length)
{
    /* ldrb r0,[r0,#1]; cmp r0,#0x1c; bne fail; ldrb r0,[r5,#2]; cmp r0,#1; bne fail */
    static const uint8_t test[12] = { 0x40, 0x78, 0x1c, 0x28, 0x08, 0xd1, 0xa8, 0x78, 0x01, 0x28, 0x05, 0xd1 };
    uint8_t *at = memmem(image, length, test, sizeof(test));
    if (!at || memmem(at + 1, image + length - at - 1, test, sizeof(test))) {
        error_report("nokia-c5: security-test=pass: the self-test was not found in this SOS-ISASW");
        exit(1);
    }
    stw_le_p(at + 10, 0x46c0);
}

/*
 * -M nokia-c5,startup-check=pass (off by default). sysstart runs start-up plug-ins and stops the phone if one of them fails. The
 * device lock check (strtdevlockplg.dll) fails here, because the phone's lock data cannot be read. With the option sysstart is
 * told that its plug-ins succeeded: in the copy of the ROM in the emulator's RAM, CStrtExtensionPluginContainer (C5-00 071.005 at
 * 0x8075cd9e) passes on 0 instead of the plug-in's result. The lock query itself goes on returning its error.
 */
static bool c5_startup_check_pass;

static char *c5_get_startup_check(Object *obj, Error **errp)
{
    return g_strdup(c5_startup_check_pass ? "pass" : "real");
}

static void c5_set_startup_check(Object *obj, const char *value, Error **errp)
{
    if (strcmp(value, "pass") && strcmp(value, "real")) {
        error_setg(errp, "startup-check is \"real\" or \"pass\"");
        return;
    }
    c5_startup_check_pass = !strcmp(value, "pass");
}

static void c5_ignore_startup_check(void)
{
    /* ldr r0,[r4,#0x34]; ldr r1,[r0]; ldr r1,[r1,#0x10]; blx r1; ldr r1,[r4,#4]; movs r0,r4 */
    static const uint8_t code[12] = { 0x60, 0x6b, 0x01, 0x68, 0x09, 0x69, 0x88, 0x47, 0x61, 0x68, 0x20, 0x00 };
    size_t length = 16 * MiB;                              /* the unpaged part */
    uint8_t *rom = rom_ptr(C5_ROM_PHYS, length);
    uint8_t *at = rom ? memmem(rom, length, code, sizeof(code)) : NULL;
    if (!at || memmem(at + 1, rom + length - at - 1, code, sizeof(code))) {
        error_report("nokia-c5: startup-check=pass: the plug-in container was not found in this ROM");
        exit(1);
    }
    stw_le_p(at + 8, 0x2100);                              /* movs r1,#0 */
}

/*
 * Reset of the machine. The state below goes back to what it was when the phone was first switched on; the images, the records and
 * the L2 controller are reset by QEMU. SDRAM is cleared: with the old contents the cellular software sometimes crashed at the
 * start. On the phone the loader, which is not run here, may do this. That the energy management ASIC goes back to its first state
 * too is assumed. The battery, the card in the slot and this phone's random key stay.
 */
#ifdef CPU_CLOCK_HAS_RATE       /* qemu/patches/clock-rate.patch */
/*
 * `sysstart` gives each program a fixed time to start and goes on without the ones that are late. On a host slower than the phone, or
 * busy with something else, ApsExe.exe is late; then ATSoundServer.exe ends with KErrNotFound, EikSrvs.exe waits for
 * KeySoundServerSemaphore for ever, and the phone stays at the logo. So while the processor has been busy all the time for a quarter
 * of a second, the time of the phone runs slower (busy-clock=PERCENT, 100 is off). An idle phone has the real time, and so has one that plays or records, because sound
 * at a quarter of its speed is chopped. It ends when the phone has once been idle for most of two seconds, which is when it waits for
 * the date or shows the standby screen; later it would only make menus slow.
 */
#define C5_CLOCK_LOOKS  25
static struct {
    QEMUTimer *timer;
    uint32_t idle;                      /* the last looks at the processor, a bit is 1 when it slept */
    bool slow, started;
    int looks, idle_looks;              /* in these two seconds */
} c5_clock;

static void c5_clock_look(void *opaque)
{
    c5_clock.idle = (c5_clock.idle << 1 | first_cpu->halted) & MAKE_64BIT_MASK(0, C5_CLOCK_LOOKS);
    c5_clock.idle_looks += c5_clock.idle & 1;
    if (++c5_clock.looks == 200) {
        c5_clock.started |= c5_clock.idle_looks > 160;
        c5_clock.looks = c5_clock.idle_looks = 0;
    }
    bool slow = !c5_clock.started && ctpop32(c5_clock.idle) <= 1 && c5_busy_clock < 100 && !c5_pcm_busy();
    if (slow != c5_clock.slow) {
        c5_clock.slow = slow;
        cpu_set_clock_rate(slow ? c5_busy_clock * 256 / 100 : 256);
    }
    timer_mod(c5_clock.timer, qemu_clock_get_ms(QEMU_CLOCK_REALTIME) + 10);
}
#endif

#define C5_STATE(x) { &(x), sizeof(x) }
static const struct { void *at; size_t size; } c5_state[] = {
    C5_STATE(c5_intc), C5_STATE(c5_swi), C5_STATE(c5_pcm_event), C5_STATE(c5_timer), C5_STATE(c5_pll1_off), C5_STATE(c5_slaves),
    C5_STATE(c5_i2c), C5_STATE(c5_cbus), C5_STATE(c5_keys_down), C5_STATE(c5_gpio_level), C5_STATE(c5_gpio_out), C5_STATE(c5_gpio),
    C5_STATE(c5_sem_taken), C5_STATE(c5_sham), C5_STATE(c5_dss), C5_STATE(c5_vrfb), C5_STATE(c5_gdma), C5_STATE(c5_mmc),
    C5_STATE(c5_sdma), C5_STATE(c5_secure_arguments), C5_STATE(c5_secure_result), C5_STATE(c5_secure_reply), C5_STATE(c5_pa),
    C5_STATE(pa),
};
static void *c5_first_state[ARRAY_SIZE(c5_state)];

/*
 * What the phone's PMM loader (0xc6604 in the flash of RM-645 061.005, "Copy PMM data to SDRAM") does before the start: it copies the
 * sectors of partition 10 to the RAM drive (record 0x1a), where the cellular software has its settings: the date, among others. It
 * writes changes to both, but never reads the flash itself. So without this it began with empty settings each time.
 *
 * The partition table is in one of the last two blocks (tools/make-flash.py, block_manager). The layout of a partition was read from
 * the driver's STL_Format (0x800b6fec) and from what it wrote, and gives back what the RAM drive held. A unit is two blocks, written
 * page 0, 0 of the second block, 1, 1 ... Page 0 is its head: +0x10 "XSR3", then 0xccdcaca7 when in use, +0x18 its logical
 * unit of 504 sectors, +0x20 its age. Bytes 2 and 3 of a sector's spare area are its number, counted from that unit; the last one written
 * in the youngest unit counts. Sectors never written are left 0, which the software takes for an empty drive.
 */
#define C5_PMM_PARTITION 10
#define C5_STL_SECTORS   504
static void c5_load_settings(void)
{
    g_autofree uint8_t *page = g_malloc(C5_NAND_PAGE);
    uint32_t first = 0, count = 0;
    for (int block = C5_NAND_BLOCKS - 1; block >= C5_NAND_BLOCKS - 2 && !count; block--) {
        c5_nand_page(block, 0, page, false);
        if (!memcmp(page, "LOCKPCHD", 8) && !memcmp(page + 1024, "XSRPARTI", 8)) {
            for (uint32_t n = 0; n < MIN(ldl_le_p(page + 1024 + 12), 31); n++) {
                if (ldl_le_p(page + 1040 + 16 * n) == C5_PMM_PARTITION) {
                    first = ldl_le_p(page + 1040 + 16 * n + 8);
                    count = ldl_le_p(page + 1040 + 16 * n + 12);
                }
            }
        }
    }
    if (!count || first >= C5_NAND_BLOCKS || count > C5_NAND_BLOCKS - first) {
        return;
    }
    uint8_t *drive = (uint8_t *)memory_region_get_ram_ptr(current_machine->ram) + (C5_RAMDRIVE - C5_SDRAM_BASE);
    g_autofree int64_t *age = g_new(int64_t, C5_RAMDRIVE_SIZE / 512);         /* of the unit a sector came from */
    for (int n = 0; n < C5_RAMDRIVE_SIZE / 512; n++) {
        age[n] = -1;
    }
    for (uint32_t unit = first; unit + 1 < first + count; unit += 2) {
        c5_nand_page(unit, 0, page, false);
        if (memcmp(page + 0x10, "XSR3\xa7\xac\xad\xcc", 8)) {
            continue;
        }
        uint64_t base = (uint64_t)ldl_le_p(page + 0x18) * C5_STL_SECTORS;
        uint32_t young = ldl_le_p(page + 0x20);
        for (int n = 2; n < 2 * C5_NAND_PAGES; n++) {
            c5_nand_page(unit + n % 2, n / 2, page, false);
            for (int s = 0; s < 4; s++) {
                uint32_t number = lduw_le_p(page + 2048 + 16 * s + 2);
                uint64_t to = base + number;
                if (number != 0xffff && to < C5_RAMDRIVE_SIZE / 512 && young >= age[to]) {
                    memcpy(drive + 512 * to, page + 512 * s, 512);
                    age[to] = young;
                }
            }
        }
    }
}

static void c5_reset(void *opaque)
{
#ifdef CPU_CLOCK_HAS_RATE
    c5_clock.started = false;
    c5_clock.looks = c5_clock.idle_looks = 0;
#endif
    for (int n = 0; n <= C5_NTIMER; n++) {
        timer_del(c5_timer[n].timer);
    }
    timer_del(c5_dsp_timer);
    timer_del(c5_dss.frame);
    c5_tone_stop();
    for (int n = 0; n < 4; n++) {
        c5_pcm_stop(n);
    }
    if (pa.sha) {
        g_checksum_free(pa.sha);
    }
    for (size_t i = 0; i < ARRAY_SIZE(c5_state); i++) {
        if (!c5_first_state[i]) {
            c5_first_state[i] = g_memdup2(c5_state[i].at, c5_state[i].size);
        }
        memcpy(c5_state[i].at, c5_first_state[i], c5_state[i].size);
    }
    for (int i = 0; i < ARRAY_SIZE(c5_windows); i++) {
        c5_window_reset(i);
    }
    memset(memory_region_get_ram_ptr(&c5.sram), 0, C5_SRAM_SIZE);
    memset(memory_region_get_ram_ptr(current_machine->ram), 0, current_machine->ram_size);     /* QEMU loads the images again after this */
    memset(c5_nand.ram, 0, sizeof(c5_nand.ram));
    memset(c5_nand.spare, 0, sizeof(c5_nand.spare));
    memset(c5_nand.regs, 0, sizeof(c5_nand.regs));
    c5_nand_reset();
    c5_load_settings();
    if (c5_mmc.card) {
        device_cold_reset(DEVICE(c5_mmc.card));
    }
    cpu_reset(first_cpu);
    qemu_set_irq(c5_intc.cpu_irq, 0);
    c5_gpio_update();
}

static void nokia_c5_init(MachineState *machine)
{
    MemoryRegion *sysmem = get_system_memory();
    ARMCPU *cpu = ARM_CPU(object_new(machine->cpu_type));

    /*
     * Cache Type Register. QEMU's arm1136 gives 0x1dd20d2, whose cache type field (bits 28:25) is 0; the Symbian kernel
     * (Cache::Init, 0x8006af50) accepts only 6 or 0xe there and faults "CacheFault 120" otherwise. A real ARM1136 reports a
     * write-back, register-7-clean cache (0xe) with separate I/D caches. 0x1d192992 is that with 32 KiB 4-way caches of
     * 32-byte lines, the value QEMU uses for its other ARM11 cores. The C5's exact cache sizes are not confirmed.
     */
    cpu->ctr = 0x1d192992;
    /*
     * ARM1176 Debug Status and Control Register, which QEMU's arm1176 lacks. The kernel (0x80110284) tests bit 14, halting
     * debug-mode enabled by a debugger: none is attached.
     */
    static const ARMCPRegInfo dscr = {
        .name = "DSCR", .cp = 14, .opc1 = 0, .crn = 0, .crm = 1, .opc2 = 0,
        .access = PL1_R, .type = ARM_CP_CONST, .resetvalue = 0,
    };
    define_one_arm_cp_reg(cpu, &dscr);
    object_property_set_bool(OBJECT(cpu), "reset-hivecs", true, &error_fatal);
    qdev_realize(DEVICE(cpu), NULL, &error_fatal);
#ifdef CPU_HAS_TLB_CONTEXTS
    CPU(cpu)->tb_jmp_global = 0x80000000;      /* ROM, kernel and drivers are at the same address in every process */
#endif
    c5_intc.cpu_irq = qdev_get_gpio_in(DEVICE(cpu), ARM_CPU_IRQ);
    for (int n = 0; n <= C5_NTIMER; n++) {
        c5_timer[n].timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, c5_timer_expire, (void *)(intptr_t)n);
    }
    c5_pcm_init(machine);
    c5_dsp_timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, c5_dsp_step, NULL);
    static MemoryRegion hole;
    memory_region_init_io(&hole, NULL, &c5_hole_ops, NULL, "c5.hole", C5_SDRAM_BASE);
    memory_region_add_subregion_overlap(sysmem, 0, &hole, -1);
    static MemoryRegion vrfb;
    memory_region_init_io(&vrfb, NULL, &c5_vrfb_ops, NULL, "c5.vrfb", 256 * MiB);
    memory_region_add_subregion(sysmem, C5_VRFB_BASE, &vrfb);
    c5_dss.console = graphic_console_init(NULL, 0, &c5_dss_console_ops, NULL);
    c5_dss.frame = timer_new_ns(QEMU_CLOCK_VIRTUAL, c5_dss_frame, NULL);
    object_unref(OBJECT(cpu));

    memory_region_add_subregion(sysmem, C5_SDRAM_BASE, machine->ram);

    memory_region_init_ram(&c5.sram, NULL, "c5.sram", C5_SRAM_SIZE, &error_fatal);
    memory_region_add_subregion(sysmem, C5_SRAM_BASE, &c5.sram);

    c5_nand_init(sysmem);
    c5_mmc_init();

    for (size_t i = 0; i < ARRAY_SIZE(c5_windows); i++) {
        c5_window_init(i);
    }

    /*
     * L2 cache controller (ARM L220 register layout) at 0x20500000. The bootstrap (0x80001aac) stores its address in the
     * super page only when Control (0x100) reads 1, i.e. when the loader already enabled it, and the kernel (0x8006b544)
     * sizes the cache from Aux Control (0x104): bits 16:13 associativity, 19:17 way size. The loader stub below sets both.
     */
    /*
     * RAPU mask ROM at 0xfffd0000 (not part of the firmware files). The bootstrap calls its service at 0xfffd1209 (Thumb) to
     * verify the ISA software it found in the image table (0x80002848) and faults unless it returns 1. Stand-in: that entry
     * returns 1; any other entry falls into an undefined instruction so it shows in the trace.
     */
    static uint16_t bootrom[0x800];
    for (size_t i = 0; i < ARRAY_SIZE(bootrom); i++) {
        bootrom[i] = cpu_to_le16(0xdeff);            /* udf #0xff */
    }
    bootrom[0x1208 / 2 - 0x800] = cpu_to_le16(0x2001);   /* movs r0, #1 */
    bootrom[0x120a / 2 - 0x800] = cpu_to_le16(0x4770);   /* bx lr */
    /*
     * The secure monitor (MVBAR, set by the loader stub, is a virtual address; the kernel maps this ROM page at
     * C5_BOOTROM_LINEAR). The kernel (0x8010cff8) and the cellular software (0xc636a740) call Nokia's TrustZone secure
     * environment with SMC #0 to run its protected applications (PA_SIMLOC30, PA_ESN, PA_DEVLOCK, PA_DRM, PA_CRYPT, ...;
     * r0 = PA storage, r1 = function, r2.. = arguments). On return r4 says what the normal world does next (1 = done, result
     * in r0; 2..5 = callbacks into the normal world) and anything else ends in a hang (0xc636aac4).
     *
     * The secure environment and its signed applications are not emulated, and their answers (lock states, device
     * identities) are not invented: a call returns "done" with an error, as on a phone whose secure side refused it. The one
     * command answered is the check of a program image, and that check is made (c5_secure_call): the vectors hand r4 (command)
     * and r5 (arguments) to it through a register of ours in the interrupt controller's page, which both callers have mapped.
     */
    static const uint32_t monitor[] = {
        [0x08 / 4] = 0xea000004,   /* +08 SMC vector: b +0x20 */
        [0x20 / 4] = 0xe59fd020,   /* +20 ldr sp, [pc, #0x20]   -> +48 */
        [0x24 / 4] = 0xe58d5004,   /* +24 str r5, [sp, #4] */
        [0x28 / 4] = 0xe58d4000,   /* +28 str r4, [sp] */
        [0x2c / 4] = 0xe59d4004,   /* +2c ldr r4, [sp, #4]      1 done, 4 callback */
        [0x30 / 4] = 0xe59d0000,   /* +30 ldr r0, [sp]          result, or the callback's address */
        [0x34 / 4] = 0xe3540001,   /* +34 cmp r4, #1 */
        [0x38 / 4] = 0x159d1008,   /* +38 ldrne r1, [sp, #8] */
        [0x3c / 4] = 0x159d200c,   /* +3c ldrne r2, [sp, #0xc] */
        [0x40 / 4] = 0x159d3010,   /* +40 ldrne r3, [sp, #0x10] */
        [0x44 / 4] = 0xe1b0f00e,   /* +44 movs pc, lr */
        [0x48 / 4] = 0xc6060000 + C5_SECURE,
    };
    for (size_t i = 0; i < ARRAY_SIZE(monitor); i++) {
        uint16_t *at = &bootrom[(C5_MONITOR - 0x1000) / 2 + 2 * i];
        at[0] = cpu_to_le16(monitor[i] ? monitor[i] & 0xffff : 0xdeff);
        at[1] = cpu_to_le16(monitor[i] ? monitor[i] >> 16 : 0xdeff);
    }
    memory_region_init_rom(&c5.bootrom, NULL, "c5.bootrom", 192 * KiB, &error_fatal);
    memory_region_add_subregion(sysmem, C5_BOOTROM_BASE, &c5.bootrom);
    rom_add_blob_fixed("c5.bootrom.services", bootrom, sizeof(bootrom), C5_BOOTROM_BASE + 0x1000);

    DeviceState *l2 = qdev_new("l2x0");
    sysbus_realize_and_unref(SYS_BUS_DEVICE(l2), &error_fatal);
    sysbus_mmio_map_overlap(SYS_BUS_DEVICE(l2), 0, C5_L2CC_BASE, 1);

    if (!machine->kernel_filename) {
        error_report("nokia-c5: give the core ROM with -kernel (scripts/run-c5.sh makes it from the firmware)");
        exit(1);
    }
    if (machine->ram_size < C5_ROM_SIZE + 48 * MiB) {
        error_report("nokia-c5: -m must leave room for the 64 MiB core ROM");
        exit(1);
    }
    if (load_image_targphys(machine->kernel_filename, C5_ROM_PHYS, C5_ROM_SIZE) < 0) {
        error_report("nokia-c5: cannot load the ROM %s", machine->kernel_filename);
        exit(1);
    }

    if (c5_startup_check_pass) {
        c5_ignore_startup_check();
    }

    c5_pa_init();
    c5_keypad_init(machine->kernel_filename);
    qemu_register_reset(c5_reset, NULL);
#ifdef CPU_CLOCK_HAS_RATE
    c5_clock.timer = timer_new_ms(QEMU_CLOCK_REALTIME, c5_clock_look, NULL);
    c5_clock_look(NULL);
#endif

    /* The loader stub: L2 Aux Control and enable, MVBAR (the monitor below), r2 = record list, r0 = r1 = r3 = 0, then the ROM. */
    static uint8_t stub[0x44];
    static const uint32_t code[] = {
        0xe59f0028,   /* 00 ldr r0, [pc, #0x28] -> 0x30 L2CC base */
        0xe59f1028,   /* 04 ldr r1, [pc, #0x28] -> 0x34 aux value */
        0xe5801104,   /* 08 str r1, [r0, #0x104] */
        0xe3a01001,   /* 0c mov r1, #1 */
        0xe5801100,   /* 10 str r1, [r0, #0x100] */
        0xe59f0024,   /* 14 ldr r0, [pc, #0x24] -> 0x40 monitor */
        0xee0c0f30,   /* 18 mcr p15, 0, r0, c12, c0, 1   MVBAR */
        0xe59f2014,   /* 1c ldr r2, [pc, #0x14] -> 0x38 records */
        0xe3a00000,   /* 20 mov r0, #0 */
        0xe3a01000,   /* 24 mov r1, #0 */
        0xe3a03000,   /* 28 mov r3, #0 */
        0xe59ff008,   /* 2c ldr pc, [pc, #8]    -> 0x3c ROM */
        C5_L2CC_BASE, /* 30 */
        C5_L2_AUX,    /* 34 */
        C5_RECORDS,   /* 38 */
        C5_ROM_PHYS,  /* 3c */
        C5_BOOTROM_LINEAR + C5_MONITOR,   /* 40 */
    };
    for (size_t i = 0; i < ARRAY_SIZE(code); i++) {
        c5_put32(stub + 4 * i, code[i]);
    }
    rom_add_blob_fixed("c5.stub", stub, sizeof(stub), C5_STUB_BASE);

    /* Records: {type, total length, data...}. The RAM bank lists all of SDRAM. */
    static uint8_t rec[0x200];
    static const uint32_t words[] = {
        4, 16, 0, C5_SDRAM_BASE,       /* RAM bank: +8 size (filled below), +0xc base (bootstrap 0x80001ad8) */
        0x16, 16, 0, 0,
        /*
         * +8 = why the phone was switched on, bits (cellular software mtc_sys.c 0xc63b7664). None set powers it off again. Bit 0
         * leads to state 1, the ordinary start (assumed to be the power key).
         */
        0x0d, 12, 1,
        0x0a, 12, C5_TOC,
        /*
         * ecust.dll (0x800a04dc) faults "RapidoVariant 0x2e0" unless types 5, 0xa, 0x12, 0x15 and 0x16 are all present. It
         * fills 5 (+0xc = internal SRAM, 0xc6018000) and 0x12 (+8 = mask ROM services, 0xc6071200) itself; their loader
         * contents are not known, so they are empty here.
         */
        0x05, 16, 0x4000, 0,           /* "pdram": hw_mdi_rap.c (0xc63c8dd0) wants 16 KiB or more */
        0x12, 12, 0,
        0x15, 12, 0,
    };
    for (size_t i = 0; i < ARRAY_SIZE(words); i++) {
        c5_put32(rec + 4 * i, words[i]);
    }
    c5_put32(rec + 8, machine->ram_size);
    size_t at = sizeof(words);

    /*
     * Record 0x1a: the cellular software's RAM drive (sbif_ramdrive.c; 0xc6345bdc asserts "rampage_config != 0" without
     * it): +8 size in bytes, of which it uses half as 512-byte sectors, +0xc base. The bootstrap (0x80002000) keeps it out of
     * the kernel's pages and faults unless it ends below the cellular area, the top 2.5 MiB of SDRAM. The phone's size and
     * place are not known; C5_RAMDRIVE_SIZE right below the cellular area is used here.
     */
    c5_put32(rec + at, 0x1a);
    c5_put32(rec + at + 4, 16);
    c5_put32(rec + at + 8, C5_RAMDRIVE_SIZE);
    c5_put32(rec + at + 12, C5_RAMDRIVE);
    at += 16;

    /*
     * Record 0x10: the memory shared with the DSP (MDI, hal_mdi.c 0xc63c82e4): +8 size, at least 256 KiB, +0xc base. ecust.dll
     * (0x800a0520) maps it and puts the linear address in the record. Its place in the phone is not known; it follows the
     * RAM drive here, and the bootstrap keeps it out of the kernel's pages too.
     */
    c5_put32(rec + at, 0x10);
    c5_put32(rec + at + 4, 16);
    c5_put32(rec + at + 8, C5_MDI_SIZE);
    c5_put32(rec + at + 12, C5_MDI);
    at += 16;

    /*
     * Record 0x1b: the CPU performance levels the power resource manager's EPerformance resource is built from
     * (power_resources.dll 0x800ab26c; without it the manager's thread dies and dma.dll faults "DMAPSL 1726"). Level i has its
     * clock in Hz at +0x18 + 36 i and the PLL 1 multiplier M and divider N, 16 bits each, at +0x1c and +0x1e; a zero clock ends
     * the list. The current clock must be one of them. The real table is made by the loader from the phone's PMM data; these
     * levels are the two the code names, 192 MHz (PLL 2, 0x800ab73c) and 449.83 MHz (0x800ab3e0), and the C5's 600 MHz.
     */
    static const struct { uint32_t hz; uint16_t a, b; } levels[] = {
        { 192000000, 15, 2 },
        { 449828571, 82, 6 },
        { 600000000, 125, 7 },
    };
    uint8_t *r = rec + at;
    size_t len = 0x18 + 36 * ARRAY_SIZE(levels) + 4;
    c5_put32(r, 0x1b);
    c5_put32(r + 4, len);
    for (size_t i = 0; i < ARRAY_SIZE(levels); i++) {
        c5_put32(r + 0x18 + 36 * i, levels[i].hz);
        r[0x1c + 36 * i] = levels[i].a; r[0x1d + 36 * i] = levels[i].a >> 8;
        r[0x1e + 36 * i] = levels[i].b; r[0x1f + 36 * i] = levels[i].b >> 8;
    }
    at += len;
    c5_put32(rec + at, 2);             /* end */
    c5_put32(rec + at + 4, 8);
    at += 8;
    rom_add_blob_fixed("c5.records", rec, at, C5_RECORDS);

    /*
     * The image table of contents (record 0xa; bootstrap 0x80002934 looks images up by name in it): 0x20-byte entries
     * {offset from the table, size, ..., 12-byte name at +0x14}, '+' and '-' alike, ended by an entry whose name starts 0xff.
     * The bootstrap asks for "SOS-ISASW" (modem software, optional: skipped when absent); SOS-CORE1/2, SOS-USER, SOS-EXT0 are
     * named next to it. Empty for now: only the end marker.
     */
    static uint8_t toc[0x200];
    memset(toc, 0xff, sizeof(toc));
    if (machine->initrd_filename) {
        /*
         * -initrd (made by scripts/run-c5.sh) is such a table with the load address at +0x10 of each entry, followed by the
         * images: Nokia containers (magic 0x809795a3, checked by the bootstrap at 0x800029e0), inflated after their header.
         *   SOS-ISASW  the cellular (ISA) software; karap.dll (0x8009bd6c) faults "Codecheck" when it is missing
         *   DSP0       the DSP software, flash area SOS*DSP0, for the cellular software's hal_mdi.c
         */
        g_autofree gchar *pack = NULL;
        gsize size;
        if (!g_file_get_contents(machine->initrd_filename, &pack, &size, NULL)) {
            error_report("nokia-c5: cannot read %s", machine->initrd_filename);
            exit(1);
        }
        for (size_t e = 0; e + 0x40 <= sizeof(toc) && e + 0x20 <= size && (uint8_t)pack[e + 0x14] != 0xff; e += 0x20) {
            uint32_t offset = ldl_le_p(pack + e), length = ldl_le_p(pack + e + 4), load = ldl_le_p(pack + e + 0x10);
            if (offset > size || length > size - offset) {
                error_report("nokia-c5: bad image table in %s", machine->initrd_filename);
                exit(1);
            }
            memcpy(toc + e, pack + e, 0x20);
            c5_put32(toc + e, load - C5_TOC);
            if (!memcmp(pack + e + 0x14, "SOS-ISASW", 9)) {
                c5_battery_tables((uint8_t *)pack + offset, length);
            }
            if (c5_security_test_pass && !memcmp(pack + e + 0x14, "SOS-ISASW", 9)) {
                c5_ignore_security_verdict((uint8_t *)pack + offset, length);
            }
            rom_add_blob_fixed("c5.image", pack + offset, length, load);
        }
    }
    rom_add_blob_fixed("c5.toc", toc, sizeof(toc), C5_TOC);
}

static void nokia_c5_machine_init(MachineClass *mc)
{
    mc->desc = "Nokia C5-00 (RM-645, RAPU RapuYama, ARM1176)";
    mc->init = nokia_c5_init;
    mc->default_cpu_type = ARM_CPU_TYPE_NAME("arm1176");   /* SMC: ARMv6Z, see the monitor */
    /*
     * The phone has 128 MiB, but there the core ROM is not a RAM copy; here the 47..51 MiB image sits in RAM, and with
     * 128 MiB the kernel faults "RAM-ALLOC -6". 256 MiB leaves the system the memory it expects.
     */
    mc->default_ram_size = 256 * MiB;
#ifdef CPU_HAS_TLB_CONTEXTS                     /* ios/Engine/patches: the speed changes in QEMU's processor */
    mc->minimum_page_bits = 12;                /* Symbian uses no 1 KiB pages; with them every page counts as a large one */
#endif
    mc->default_ram_id = "c5.sdram";
    mc->ignore_memory_transaction_failures = false;
    machine_add_audiodev_property(mc);
    object_class_property_add(OBJECT_CLASS(mc), "busy-clock", "uint32", c5_get_busy_clock, c5_set_busy_clock, NULL, NULL);
    object_class_property_set_description(OBJECT_CLASS(mc), "busy-clock", "speed of time in percent while the processor is always busy (default 25)");
    object_class_property_add(OBJECT_CLASS(mc), "battery", "uint8", c5_get_battery, c5_set_battery, NULL, NULL);
    object_class_property_set_description(OBJECT_CLASS(mc), "battery", "charge of the battery in percent (100); can be set at run time");
    object_class_property_add_bool(OBJECT_CLASS(mc), "charging", c5_get_charging, c5_set_charging);
    object_class_property_set_description(OBJECT_CLASS(mc), "charging", "on: a charger is connected (off); can be set at run time");
    object_class_property_add_str(OBJECT_CLASS(mc), "startup-check", c5_get_startup_check, c5_set_startup_check);
    object_class_property_set_description(OBJECT_CLASS(mc), "startup-check",
        "pass: go on when a start-up plug-in (the device lock check) fails; real (default): stop as the phone does");
    object_class_property_add_str(OBJECT_CLASS(mc), "security-test", c5_get_security_test, c5_set_security_test);
    object_class_property_set_description(OBJECT_CLASS(mc), "security-test",
        "real (default), or pass: ignore the failed security self-test of the cellular software");
    object_class_property_add_bool(OBJECT_CLASS(mc), "secure-apps", c5_get_secure_apps, c5_set_secure_apps);
    object_class_property_set_description(OBJECT_CLASS(mc), "secure-apps",
        "run the secure applications of the firmware with this virtual phone's own key and store (default off)");
    object_class_property_add_str(OBJECT_CLASS(mc), "clock", c5_get_clock_file, c5_set_clock_file);
    object_class_property_set_description(OBJECT_CLASS(mc), "clock",
        "file that keeps the phone's clock while it is off (default: the clock starts with QEMU)");
    object_class_property_add_str(OBJECT_CLASS(mc), "secure-key", c5_get_secure_key, c5_set_secure_key);
    object_class_property_set_description(OBJECT_CLASS(mc), "secure-key",
        "file with this virtual phone's random key, made at the first start (default: a new key for every run)");
}

DEFINE_MACHINE("nokia-c5", nokia_c5_machine_init)
