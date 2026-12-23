// Unpacks LZMA ("LZMA1"), written from the description of the format in the public domain LZMA specification.
#include "cimport.h"
#include <stdlib.h>
#include <string.h>

enum { half = 1024, minimum = 2, biggestWindow = 128 << 20 };

typedef struct {
    uint16_t choice, choice2, low[16][8], middle[16][8], high[256];
} Lengths;

struct nki_lzma {
    nki_fill fill;
    void *context;
    uint8_t input[1 << 16];
    size_t at, end;
    int started, failed;
    uint32_t range, code;

    uint8_t *window;
    size_t windowSize, position;
    uint64_t total;                      // bytes unpacked so far
    size_t left;                         // bytes still to copy of the last match

    unsigned lc, lp, pb, state;
    uint32_t back[4];                    // the last four distances, less one
    uint16_t isMatch[12][16], isRep[12], isRep0[12], isRep1[12], isRep2[12], isRep0Long[12][16];
    uint16_t slots[4][64], distances[128], align[16];
    Lengths match, again;
    uint16_t literals[];
};

nki_lzma *nki_lzma_new(const uint8_t properties[5], nki_fill fill, void *context) {
    unsigned p = properties[0];
    if (p >= 9 * 5 * 5) return NULL;
    uint32_t window = properties[1] | properties[2] << 8 | properties[3] << 16 | (uint32_t)properties[4] << 24;
    if (window < 4096) window = 4096;
    if (window > biggestWindow) return NULL;
    size_t literals = (size_t)0x300 << (p % 9 + p / 9 % 5);
    nki_lzma *z = calloc(1, sizeof *z + literals * sizeof(uint16_t));
    if (!z) return NULL;
    z->window = malloc(window);
    if (!z->window) { free(z); return NULL; }
    z->windowSize = window;
    z->fill = fill;
    z->context = context;
    z->lc = p % 9;
    z->lp = p / 9 % 5;
    z->pb = p / 45;
    // everything from isMatch on is a probability
    uint16_t *first = &z->isMatch[0][0], *last = z->literals + literals;
    while (first < last) *first++ = half;
    return z;
}

void nki_lzma_free(nki_lzma *z) {
    if (!z) return;
    free(z->window);
    free(z);
}

static uint8_t next(nki_lzma *z) {
    if (z->at == z->end) {
        long got = z->failed ? 0 : z->fill(z->context, z->input, sizeof z->input);
        if (got <= 0 || (size_t)got > sizeof z->input) { z->failed = 1; return 0; }
        z->at = 0;
        z->end = (size_t)got;
    }
    return z->input[z->at++];
}

static inline void normalize(nki_lzma *z) {
    if (z->range < 1u << 24) {
        z->range <<= 8;
        z->code = z->code << 8 | next(z);
    }
}

static inline unsigned bit(nki_lzma *z, uint16_t *probability) {
    normalize(z);
    uint32_t bound = (z->range >> 11) * *probability;
    if (z->code < bound) {
        z->range = bound;
        *probability += (2048 - *probability) >> 5;
        return 0;
    }
    z->range -= bound;
    z->code -= bound;
    *probability -= *probability >> 5;
    return 1;
}

static inline unsigned tree(nki_lzma *z, uint16_t *probabilities, unsigned bits) {
    unsigned m = 1;
    for (unsigned i = 0; i < bits; i++) m = m << 1 | bit(z, probabilities + m);
    return m - (1u << bits);
}

static inline unsigned reverse(nki_lzma *z, uint16_t *probabilities, unsigned bits) {
    unsigned m = 1, value = 0;
    for (unsigned i = 0; i < bits; i++) {
        unsigned b = bit(z, probabilities + m);
        m = m << 1 | b;
        value |= b << i;
    }
    return value;
}

static unsigned length(nki_lzma *z, Lengths *l, unsigned place) {
    if (!bit(z, &l->choice)) return tree(z, l->low[place], 3);
    if (!bit(z, &l->choice2)) return 8 + tree(z, l->middle[place], 3);
    return 16 + tree(z, l->high, 8);
}

static uint32_t distance(nki_lzma *z, unsigned length) {
    unsigned slot = tree(z, z->slots[length < 4 ? length : 3], 6);
    if (slot < 4) return slot;
    unsigned bits = (slot >> 1) - 1;
    uint32_t value = (2 | (slot & 1)) << bits;
    if (slot < 14) return value + reverse(z, z->distances + value - slot, bits);
    uint32_t direct = 0;
    for (unsigned i = 0; i < bits - 4; i++) {
        normalize(z);
        z->range >>= 1;
        unsigned b = z->code >= z->range;
        if (b) z->code -= z->range;
        direct = direct << 1 | b;
    }
    return value + (direct << 4) + reverse(z, z->align, 4);
}

static inline uint8_t earlier(const nki_lzma *z, uint32_t less) {
    size_t d = (size_t)less + 1;
    return z->window[z->position >= d ? z->position - d : z->position + z->windowSize - d];
}

static inline void put(nki_lzma *z, uint8_t byte) {
    z->window[z->position] = byte;
    if (++z->position == z->windowSize) z->position = 0;
    z->total++;
}

int nki_lzma_read(nki_lzma *z, uint8_t *out, size_t size) {
    if (!z->started) {
        z->started = 1;
        if (next(z) != 0) z->failed = 1;
        z->range = 0xffffffff;
        for (int i = 0; i < 4; i++) z->code = z->code << 8 | next(z);
    }
    while (size) {
        if (z->failed) return -1;
        if (z->left) {
            size_t d = (size_t)z->back[0] + 1, to = z->position;
            size_t from = to >= d ? to - d : to + z->windowSize - d;
            size_t count = z->left < size ? z->left : size;
            if (count > z->windowSize - to) count = z->windowSize - to;
            if (count > z->windowSize - from) count = z->windowSize - from;
            for (size_t i = 0; i < count; i++) z->window[to + i] = z->window[from + i];      // may overlap: bytes repeat
            if (out) {
                memcpy(out, z->window + to, count);
                out += count;
            }
            z->position = to + count == z->windowSize ? 0 : to + count;
            z->total += count;
            z->left -= count;
            size -= count;
            continue;
        }
        unsigned place = z->total & ((1u << z->pb) - 1);
        if (!bit(z, &z->isMatch[z->state][place])) {
            unsigned before = z->total ? earlier(z, 0) : 0;
            unsigned table = ((z->total & ((1u << z->lp) - 1)) << z->lc) + (before >> (8 - z->lc));
            uint16_t *probabilities = z->literals + (size_t)0x300 * table;
            unsigned symbol = 1;
            if (z->state >= 7) {
                unsigned other = earlier(z, z->back[0]);
                while (symbol < 0x100) {
                    unsigned expected = other >> 7 & 1;
                    other <<= 1;
                    unsigned b = bit(z, probabilities + ((1 + expected) << 8) + symbol);
                    symbol = symbol << 1 | b;
                    if (b != expected) break;
                }
            }
            while (symbol < 0x100) symbol = symbol << 1 | bit(z, probabilities + symbol);
            z->state = z->state < 4 ? 0 : z->state < 10 ? z->state - 3 : z->state - 6;
            if (z->failed) return -1;
            put(z, (uint8_t)symbol);
            if (out) *out++ = (uint8_t)symbol;
            size--;
            continue;
        }
        if (bit(z, &z->isRep[z->state])) {
            if (!bit(z, &z->isRep0[z->state])) {
                if (!bit(z, &z->isRep0Long[z->state][place])) {
                    z->state = z->state < 7 ? 9 : 11;
                    z->left = 1;
                }
            } else {
                unsigned which = !bit(z, &z->isRep1[z->state]) ? 1 : !bit(z, &z->isRep2[z->state]) ? 2 : 3;
                uint32_t d = z->back[which];
                for (; which; which--) z->back[which] = z->back[which - 1];
                z->back[0] = d;
            }
            if (!z->left) {
                z->left = minimum + length(z, &z->again, place);
                z->state = z->state < 7 ? 8 : 11;
            }
        } else {
            for (int i = 3; i; i--) z->back[i] = z->back[i - 1];
            unsigned l = length(z, &z->match, place);
            z->state = z->state < 7 ? 7 : 10;
            z->back[0] = distance(z, l);
            z->left = minimum + l;
        }
        // also catches the end mark, which must not come before the last byte
        if (z->back[0] >= z->total || z->back[0] >= z->windowSize) z->failed = 1;
    }
    return 0;
}
