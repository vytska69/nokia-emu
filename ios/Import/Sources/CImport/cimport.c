#include "cimport.h"

#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <zlib.h>

struct nki_inflate {
    z_stream z;
};

nki_inflate *nki_inflate_new(void)
{
    nki_inflate *s = calloc(1, sizeof(*s));
    if (s && inflateInit2(&s->z, -15) != Z_OK) {
        free(s);
        s = NULL;
    }
    return s;
}

int nki_inflate_run(nki_inflate *s, const uint8_t *in, size_t in_len, size_t *in_used, uint8_t *out, size_t out_len, size_t *out_used)
{
    s->z.next_in = (Bytef *)in;
    s->z.avail_in = (uInt)in_len;
    s->z.next_out = out;
    s->z.avail_out = (uInt)out_len;
    int r = inflate(&s->z, Z_NO_FLUSH);
    *in_used = in_len - s->z.avail_in;
    *out_used = out_len - s->z.avail_out;
    return r == Z_STREAM_END ? 1 : r == Z_OK || r == Z_BUF_ERROR ? 0 : -1;
}

void nki_inflate_free(nki_inflate *s)
{
    if (s) {
        inflateEnd(&s->z);
        free(s);
    }
}

uint32_t nki_crc32(uint32_t crc, const uint8_t *data, size_t len)
{
    return (uint32_t)crc32(crc, data, (uInt)len);
}

/* SHA-1, FIPS 180-4 */
static uint32_t rol(uint32_t x, int n)
{
    return x << n | x >> (32 - n);
}

static void sha1_block(uint32_t h[5], const uint8_t *p)
{
    uint32_t w[80], a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
    for (int i = 0; i < 16; i++) {
        w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 | (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
    }
    for (int i = 16; i < 80; i++) {
        w[i] = rol(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    for (int i = 0; i < 80; i++) {
        uint32_t f = i < 20 ? ((b & c) | (~b & d)) + 0x5a827999 : i < 40 ? (b ^ c ^ d) + 0x6ed9eba1
                   : i < 60 ? ((b & c) | (b & d) | (c & d)) + 0x8f1bbcdc : (b ^ c ^ d) + 0xca62c1d6;
        uint32_t t = rol(a, 5) + f + e + w[i];
        e = d;
        d = c;
        c = rol(b, 30);
        b = a;
        a = t;
    }
    h[0] += a;
    h[1] += b;
    h[2] += c;
    h[3] += d;
    h[4] += e;
}

void nki_sha1(const uint8_t *data, size_t len, uint8_t out[20])
{
    uint32_t h[5] = { 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0 };
    uint8_t tail[128] = { 0 };
    size_t whole = len & ~(size_t)63, rest = len - whole, size = rest < 56 ? 64 : 128;
    uint64_t bits = (uint64_t)len * 8;
    for (size_t i = 0; i < whole; i += 64) {
        sha1_block(h, data + i);
    }
    if (rest) {
        memcpy(tail, data + whole, rest);
    }
    tail[rest] = 0x80;
    for (int i = 0; i < 8; i++) {
        tail[size - 1 - i] = (uint8_t)(bits >> (8 * i));
    }
    for (size_t i = 0; i < size; i += 64) {
        sha1_block(h, tail + i);
    }
    for (int i = 0; i < 20; i++) {
        out[i] = (uint8_t)(h[i / 4] >> (24 - 8 * (i % 4)));
    }
}

uint16_t nki_xor16(const uint8_t *data, size_t len)
{
    uint8_t high = 0, low = 0;
    size_t i = 0;
    uint64_t x = 0, v;
    for (; i + 8 <= len; i += 8) {
        memcpy(&v, data + i, 8);
        x ^= v;
    }
    uint8_t b[8];
    memcpy(b, &x, 8);
    for (int k = 0; k < 8; k += 2) {
        high ^= b[k];
        low ^= b[k + 1];
    }
    for (; i < len; i++) {
        if (i & 1) {
            low ^= data[i];
        } else {
            high ^= data[i];
        }
    }
    return (uint16_t)(high << 8 | low);
}

int nki_pread_all(int fd, void *data, size_t len, int64_t at)
{
    for (size_t done = 0; done < len;) {
        ssize_t n = pread(fd, (char *)data + done, len - done, (off_t)(at + (int64_t)done));
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            errno = n ? errno : 0;
            return -1;
        }
        done += (size_t)n;
    }
    return 0;
}

int nki_pwrite_all(int fd, const void *data, size_t len, int64_t at)
{
    for (size_t done = 0; done < len;) {
        ssize_t n = pwrite(fd, (const char *)data + done, len - done, (off_t)(at + (int64_t)done));
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            errno = n ? errno : ENOSPC;
            return -1;
        }
        done += (size_t)n;
    }
    return 0;
}

/* libarchive: only the public functions named here, declared as in its archive.h and archive_entry.h. */
static struct {
    void *(*read_new)(void);
    int (*filter_all)(void *);
    int (*format_all)(void *);
    int (*open_filename)(void *, const char *, size_t);
    int (*next_header)(void *, void **);
    ssize_t (*read_data)(void *, void *, size_t);
    int (*read_free)(void *);
    const char *(*pathname)(void *);
    const char *(*pathname_utf8)(void *);     /* optional */
    int64_t (*size)(void *);
    int (*is_encrypted)(void *);              /* optional */
} la;
static int la_ok;
static pthread_once_t la_once = PTHREAD_ONCE_INIT;

static void la_load(void)
{
    static const char *const names[] = { "/usr/lib/libarchive.2.dylib", "libarchive.so.13", "libarchive.so" };
    void *lib = NULL;
    for (size_t i = 0; !lib && i < sizeof(names) / sizeof(names[0]); i++) {
        lib = dlopen(names[i], RTLD_NOW | RTLD_LOCAL);
    }
    if (!lib) {
        return;
    }
    *(void **)&la.read_new = dlsym(lib, "archive_read_new");
    *(void **)&la.filter_all = dlsym(lib, "archive_read_support_filter_all");
    *(void **)&la.format_all = dlsym(lib, "archive_read_support_format_all");
    *(void **)&la.open_filename = dlsym(lib, "archive_read_open_filename");
    *(void **)&la.next_header = dlsym(lib, "archive_read_next_header");
    *(void **)&la.read_data = dlsym(lib, "archive_read_data");
    *(void **)&la.read_free = dlsym(lib, "archive_read_free");
    *(void **)&la.pathname = dlsym(lib, "archive_entry_pathname");
    *(void **)&la.pathname_utf8 = dlsym(lib, "archive_entry_pathname_utf8");
    *(void **)&la.size = dlsym(lib, "archive_entry_size");
    *(void **)&la.is_encrypted = dlsym(lib, "archive_entry_is_encrypted");
    la_ok = la.read_new && la.filter_all && la.format_all && la.open_filename && la.next_header && la.read_data && la.read_free
            && la.pathname && la.size;
}

struct nki_archive {
    void *a;
};

int nki_archive_available(void)
{
    pthread_once(&la_once, la_load);
    return la_ok;
}

nki_archive *nki_archive_open(const char *path)
{
    if (!nki_archive_available()) {
        return NULL;
    }
    nki_archive *s = calloc(1, sizeof(*s));
    s->a = la.read_new();
    la.filter_all(s->a);
    la.format_all(s->a);
    if (la.open_filename(s->a, path, 65536) != 0) {
        nki_archive_close(s);
        return NULL;
    }
    return s;
}

int nki_archive_next(nki_archive *s, const char **name, int64_t *size, int *encrypted)
{
    void *entry = NULL;
    int r = la.next_header(s->a, &entry);
    if (r == 1) {                              /* ARCHIVE_EOF */
        return 0;
    }
    if (r < -20 || !entry) {                   /* worse than ARCHIVE_WARN */
        return -1;
    }
    *name = la.pathname_utf8 ? la.pathname_utf8(entry) : NULL;
    if (!*name) {
        *name = la.pathname(entry);
    }
    if (!*name) {
        *name = "";
    }
    *size = la.size(entry);
    *encrypted = la.is_encrypted ? la.is_encrypted(entry) : 0;
    return 1;
}

ssize_t nki_archive_read(nki_archive *s, void *data, size_t len)
{
    return la.read_data(s->a, data, len);
}

void nki_archive_close(nki_archive *s)
{
    if (s) {
        if (s->a) {
            la.read_free(s->a);
        }
        free(s);
    }
}
