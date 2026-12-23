/* Sound buffer between the emulator's thread (one writer) and the sound hardware's thread (one reader). Neither side locks, waits or
 * allocates memory. The reader follows small differences between the two clocks by playing up to 0.5 % faster or slower. */
#ifndef NOKIA_RING_H
#define NOKIA_RING_H

#include <stdbool.h>
#include <stdint.h>

typedef struct nokia_ring nokia_ring;

/* rate: frames a second. The ring holds about a second. */
nokia_ring *nokia_ring_new(int rate);
void nokia_ring_free(nokia_ring *ring);

/* Writer. channels: 1 (goes to both sides) or 2, interleaved. What does not fit is dropped. */
void nokia_ring_write(nokia_ring *ring, const int16_t *pcm, int frames, int channels);

/* Reader. Always fills both buffers, with silence when there is nothing to play. */
void nokia_ring_read(nokia_ring *ring, float *left, float *right, int frames);

/* Any thread: frames waiting, the delay aimed at in frames, how often the sound broke off, and frames played since the last sound
 * that was loud enough to hear (INT32_MAX when there was none yet). */
int nokia_ring_fill(const nokia_ring *ring);
int nokia_ring_target(const nokia_ring *ring);
int nokia_ring_underruns(const nokia_ring *ring);
int nokia_ring_quiet_frames(const nokia_ring *ring);

#endif
