/*
 * Audio backend "nokia": gives the mixed sound to the program that has QEMU inside (ui/nokia_ui.c), at the pace of the clock.
 *
 * Copyright (c) 2026 nokia-emu contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "qemu/module.h"
#include "audio.h"
#include "ui/nokia_ui.h"

#define AUDIO_CAP "nokia"
#include "audio_int.h"

typedef struct NokiaVoiceOut {
    HWVoiceOut hw;
    RateCtl rate;
} NokiaVoiceOut;

static size_t nokia_write(HWVoiceOut *hw, void *buf, size_t len)
{
    NokiaVoiceOut *voice = (NokiaVoiceOut *)hw;
    size_t bytes = audio_rate_get_bytes(&voice->rate, &hw->info, len);
    if (bytes && nokia_hooks.audio) {
        nokia_hooks.audio(buf, bytes / hw->info.bytes_per_frame, hw->info.freq, hw->info.nchannels);
    }
    return bytes;
}

static int nokia_init_out(HWVoiceOut *hw, struct audsettings *as, void *drv_opaque)
{
    NokiaVoiceOut *voice = (NokiaVoiceOut *)hw;
    struct audsettings settings = *as;
    settings.fmt = AUDIO_FORMAT_S16;
    settings.endianness = HOST_BIG_ENDIAN;
    audio_pcm_init_info(&hw->info, &settings);
    hw->samples = 2048;
    audio_rate_start(&voice->rate);
    return 0;
}

static void nokia_fini_out(HWVoiceOut *hw)
{
}

static void nokia_enable_out(HWVoiceOut *hw, bool enable)
{
    if (enable) {
        audio_rate_start(&((NokiaVoiceOut *)hw)->rate);
    }
}

static void *nokia_audio_init(Audiodev *dev, Error **errp)
{
    AudiodevPerDirectionOptions *out = dev->u.nokia.out;
    if (!out->has_frequency) {
        out->has_frequency = true;
        out->frequency = 48000;
    }
    return dev;
}

static void nokia_audio_fini(void *opaque)
{
}

static struct audio_pcm_ops nokia_pcm_ops = {
    .init_out = nokia_init_out,
    .fini_out = nokia_fini_out,
    .write = nokia_write,
    .buffer_get_free = audio_generic_buffer_get_free,
    .run_buffer_out = audio_generic_run_buffer_out,
    .enable_out = nokia_enable_out,
};

static struct audio_driver nokia_audio_driver = {
    .name = "nokia",
    .descr = "sound for the program that has QEMU inside",
    .init = nokia_audio_init,
    .fini = nokia_audio_fini,
    .pcm_ops = &nokia_pcm_ops,
    .max_voices_out = 1,
    .max_voices_in = 0,
    .voice_size_out = sizeof(NokiaVoiceOut),
    .voice_size_in = 0,
};

static void register_audio_nokia(void)
{
    audio_driver_register(&nokia_audio_driver);
}
type_init(register_audio_nokia);
