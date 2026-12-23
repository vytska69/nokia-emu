#include "nokia_ring.h"

#include <stdatomic.h>
#include <stdlib.h>

enum { LOUD = 200 };                                    /* of 32768: about -44 dB */

struct nokia_ring {
    uint32_t size, rate;                                /* size: a power of two, in frames */
    _Atomic uint32_t head, tail;                        /* written by the writer, by the reader; they run freely */
    _Atomic int target, underruns, quiet;
    /* the reader's own */
    bool playing;
    uint32_t waited, starved, steady;                   /* frames: since data came, since it broke off, without a break */
    float fraction, last[2];
    int16_t data[][2];
};

nokia_ring *nokia_ring_new(int rate)
{
    uint32_t size = 1024;

    if (rate < 4000 || rate > 192000) {
        return NULL;
    }
    while (size < (uint32_t)rate) {
        size *= 2;
    }
    nokia_ring *r = calloc(1, sizeof(*r) + size * sizeof(r->data[0]));
    if (r) {
        r->size = size;
        r->rate = rate;
        r->starved = rate;
        atomic_init(&r->target, rate / 25);             /* 40 ms */
        atomic_init(&r->quiet, INT32_MAX);
    }
    return r;
}

void nokia_ring_free(nokia_ring *r)
{
    free(r);
}

void nokia_ring_write(nokia_ring *r, const int16_t *pcm, int frames, int channels)
{
    uint32_t head = atomic_load_explicit(&r->head, memory_order_relaxed);
    uint32_t room = r->size - (head - atomic_load_explicit(&r->tail, memory_order_acquire));

    if (frames <= 0 || channels < 1) {
        return;
    }
    uint32_t n = (uint32_t)frames < room ? (uint32_t)frames : room;
    for (uint32_t i = 0; i < n; i++) {
        int16_t *slot = r->data[(head + i) & (r->size - 1)];
        slot[0] = pcm[(size_t)i * channels];
        slot[1] = pcm[(size_t)i * channels + (channels > 1)];
    }
    atomic_store_explicit(&r->head, head + n, memory_order_release);
}

void nokia_ring_read(nokia_ring *r, float *left, float *right, int frames)
{
    uint32_t tail = atomic_load_explicit(&r->tail, memory_order_relaxed);
    uint32_t fill = atomic_load_explicit(&r->head, memory_order_acquire) - tail;
    int target = atomic_load_explicit(&r->target, memory_order_relaxed);
    int quiet = atomic_load_explicit(&r->quiet, memory_order_relaxed);
    int most = target * 3 + frames;
    int i = 0;

    if (frames <= 0) {
        return;
    }
    if (!r->playing) {
        /* begin with some sound in store, so that the next piece may come late; a sound shorter than that begins after the same time */
        r->starved = r->starved < r->rate ? r->starved + frames : r->rate;
        r->waited = fill ? r->waited + frames : 0;
        if (fill >= (uint32_t)target || (fill > 1 && r->waited >= (uint32_t)target)) {
            if (r->starved < r->rate / 8) {             /* it was a break, not the end of a sound */
                atomic_fetch_add_explicit(&r->underruns, 1, memory_order_relaxed);
                target += r->rate / 100;
                target = target < (int)r->rate / 7 ? target : (int)r->rate / 7;
            }
            r->playing = true;
            r->steady = 0;
            r->fraction = 0;
        }
    }
    if (r->playing) {
        if (fill > (uint32_t)most) {                    /* too late already: skip to the wanted delay */
            uint32_t skip = fill - target;
            tail += skip;
            fill -= skip;
        }
        float off = ((float)fill - (float)target) / (float)target;
        float step = 1.0f + 0.005f * (off < -1 ? -1 : off > 1 ? 1 : off);
        for (; i < frames && fill > 1; i++) {
            const int16_t *a = r->data[tail & (r->size - 1)], *b = r->data[(tail + 1) & (r->size - 1)];
            r->last[0] = (a[0] + (b[0] - a[0]) * r->fraction) / 32768.0f;
            r->last[1] = (a[1] + (b[1] - a[1]) * r->fraction) / 32768.0f;
            left[i] = r->last[0];
            right[i] = r->last[1];
            if (abs(a[0]) > LOUD || abs(a[1]) > LOUD) {
                quiet = 0;
            } else if (quiet < INT32_MAX) {
                quiet++;
            }
            r->fraction += step;
            while (r->fraction >= 1 && fill > 1) {
                r->fraction -= 1;
                tail++;
                fill--;
            }
        }
        r->steady += i;
        if (i < frames) {
            r->playing = false;
            r->waited = 0;
            r->starved = 0;
            r->fraction = 0;
        } else if (r->steady > r->rate * 30) {          /* half a minute without a break: try a shorter delay */
            r->steady = 0;
            target -= r->rate / 200;
            target = target > (int)r->rate / 25 ? target : (int)r->rate / 25;
        }
    }
    for (; i < frames; i++) {                           /* fade out instead of a click */
        left[i] = r->last[0] *= 0.95f;
        right[i] = r->last[1] *= 0.95f;
        if (quiet < INT32_MAX) {
            quiet++;
        }
    }
    atomic_store_explicit(&r->target, target, memory_order_relaxed);
    atomic_store_explicit(&r->quiet, quiet, memory_order_relaxed);
    atomic_store_explicit(&r->tail, tail, memory_order_release);
}

int nokia_ring_fill(const nokia_ring *r)
{
    uint32_t tail = atomic_load_explicit(&((nokia_ring *)r)->tail, memory_order_acquire);
    return (int)(atomic_load_explicit(&((nokia_ring *)r)->head, memory_order_acquire) - tail);
}

int nokia_ring_target(const nokia_ring *r)
{
    return atomic_load_explicit(&((nokia_ring *)r)->target, memory_order_relaxed);
}

int nokia_ring_underruns(const nokia_ring *r)
{
    return atomic_load_explicit(&((nokia_ring *)r)->underruns, memory_order_relaxed);
}

int nokia_ring_quiet_frames(const nokia_ring *r)
{
    return atomic_load_explicit(&((nokia_ring *)r)->quiet, memory_order_relaxed);
}
