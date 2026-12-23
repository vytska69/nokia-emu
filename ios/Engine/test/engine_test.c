/*
 * Test of the engine through the app's interface: starts a phone, presses keys, keeps the last picture and the sound.
 *   engine_test [-e jit|tcti] [-o PREFIX] [-t SECONDS] [-k SECOND:KEY[:MS]]... [-b SECOND:PERCENT:CHARGING]... [-p SECOND:LENGTH]... -- QEMU OPTIONS
 * Writes PREFIX.ppm (last picture) and PREFIX.wav (sound, 48 kHz stereo, without the pauses).
 *
 * Copyright (c) 2026 nokia-emu contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>
#include "nokia_engine.h"

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t *picture;
static int width, height, frames_seen;
static long sound_frames, sound_calls;
static int sound_peak, sound_rate, sound_channels;
static FILE *wav;
static volatile int ended;

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static double cpu(void)
{
    struct rusage u;
    getrusage(RUSAGE_SELF, &u);
    return u.ru_utime.tv_sec + u.ru_stime.tv_sec + (u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6;
}

static void on_frame(const uint32_t *bgra, int w, int h, int stride, void *ctx)
{
    pthread_mutex_lock(&lock);
    picture = realloc(picture, (size_t)w * h * 4);
    for (int y = 0; y < h; y++) {
        memcpy(picture + y * w, (const char *)bgra + y * stride, w * 4);
    }
    width = w;
    height = h;
    frames_seen++;
    pthread_mutex_unlock(&lock);
}

static void on_audio(const int16_t *pcm, int frames, int rate, int channels, void *ctx)
{
    for (int n = 0; n < frames * channels; n++) {
        sound_peak = abs(pcm[n]) > sound_peak ? abs(pcm[n]) : sound_peak;
    }
    fwrite(pcm, 2 * channels, frames, wav);
    sound_frames += frames;
    sound_calls++;
    sound_rate = rate;
    sound_channels = channels;
}

static void on_exit_phone(int status, const char *message, void *ctx)
{
    printf("ended: status %d %s\n", status, message);
    ended = 1;
}

static void put32(FILE *f, uint32_t v)
{
    fwrite(&v, 4, 1, f);
}

int main(int argc, char **argv)
{
    const char *prefix = "engine";
    double seconds = 60;
    struct { double at; char what; char text[32]; int a, b; } todo[256];
    int count = 0, option;
    while ((option = getopt(argc, argv, "e:o:t:k:b:p:")) != -1) {
        double at;
        int a = 0, b = 0;
        char key[32] = "";
        switch (option) {
        case 'e': nokia_set_engine(optarg); continue;
        case 'o': prefix = optarg; continue;
        case 't': seconds = atof(optarg); continue;
        case 'k': a = 300; if (sscanf(optarg, "%lf:%31[^:]:%d", &at, key, &a) < 2) return 2; break;
        case 'b': if (sscanf(optarg, "%lf:%d:%d", &at, &a, &b) != 3) return 2; break;
        case 'p': if (sscanf(optarg, "%lf:%d", &at, &a) != 2) return 2; break;
        default: return 2;
        }
        if (count == 256) { fprintf(stderr, "too many events\n"); return 2; }
        todo[count].at = at; todo[count].what = option; todo[count].a = a; todo[count].b = b;
        strcpy(todo[count++].text, key);
    }
    char name[1024];
    snprintf(name, sizeof(name), "%s.wav", prefix);
    if (!(wav = fopen(name, "wb"))) {
        perror(name);
        return 1;
    }
    fseek(wav, 44, SEEK_SET);
    nokia_set_frame_callback(on_frame, NULL);
    nokia_set_audio_callback(on_audio, NULL);
    nokia_set_exit_callback(on_exit_phone, NULL);
    argv[optind - 1] = "nokia";
    printf("jit available: %d\n", nokia_jit_available());
    if (nokia_start(argc - optind + 1, argv + optind - 1)) {
        printf("not started: %s\n", nokia_last_error());
        return 1;
    }
    printf("engine: %s\n", nokia_engine_name());
    double start = now(), line = 0, used = cpu();
    while (!ended && now() - start < seconds) {
        double t = now() - start;
        for (int n = 0; n < count; n++) {
            if (todo[n].what && todo[n].at <= t) {
                double before = now();
                switch (todo[n].what) {
                case 'k': nokia_key(todo[n].text, true); usleep(todo[n].a * 1000); nokia_key(todo[n].text, false); break;
                case 'b': nokia_set_battery(todo[n].a, todo[n].b); break;
                case 'p':
                    nokia_pause(true);
                    printf("%.1f pause took %.3f s\n", t, now() - before);
                    before = cpu();
                    usleep(todo[n].a * 1000);
                    printf("%.1f cpu in the pause %.3f s\n", t, cpu() - before);
                    nokia_pause(false);
                    break;
                }
                todo[n].what = 0;
            }
        }
        if (t >= line + 10) {
            printf("%5.0f s: cpu %3.0f %%, %d pictures, sound %.1f s peak %d\n", t, 100 * (cpu() - used) / (t - line), frames_seen,
                   sound_rate ? (double)sound_frames / sound_rate : 0, sound_peak);
            fflush(stdout);
            line = t;
            used = cpu();
        }
        usleep(20000);
    }
    double before = now();
    nokia_quit();
    printf("total %.1f s, cpu %.1f s, quit took %.3f s, ended %d, error '%s'\n", now() - start, cpu(), now() - before, ended, nokia_last_error());
    if (picture) {
        snprintf(name, sizeof(name), "%s.ppm", prefix);
        FILE *f = fopen(name, "wb");
        fprintf(f, "P6\n%d %d\n255\n", width, height);
        for (int n = 0; n < width * height; n++) {
            uint8_t rgb[3] = { picture[n] >> 16, picture[n] >> 8, picture[n] };
            fwrite(rgb, 1, 3, f);
        }
        fclose(f);
        printf("picture %dx%d alpha %02x\n", width, height, picture[0] >> 24);
    }
    if (sound_rate) {
        uint32_t bytes = sound_frames * 2 * sound_channels;
        uint16_t format[2] = { 1, sound_channels }, block[2] = { 2 * sound_channels, 16 };
        rewind(wav);
        fwrite("RIFF", 4, 1, wav); put32(wav, bytes + 36); fwrite("WAVEfmt ", 8, 1, wav); put32(wav, 16); fwrite(format, 4, 1, wav);
        put32(wav, sound_rate); put32(wav, sound_rate * 2 * sound_channels); fwrite(block, 4, 1, wav); fwrite("data", 4, 1, wav); put32(wav, bytes);
    }
    printf("sound: %.2f s, %d Hz, %d channels, %ld blocks, peak %d\n", sound_rate ? (double)sound_frames / sound_rate : 0, sound_rate,
           sound_channels, sound_calls, sound_peak);
    fclose(wav);
    return ended ? 0 : 1;
}
