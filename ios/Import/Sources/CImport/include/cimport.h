/* The few things that are easier or faster in C: raw-deflate through zlib, SHA-1, the block checksum, LZMA (lzma.c), and libarchive (for .rar and
 * .7z), which is looked up at run time because its headers are not in the iOS SDK. */
#ifndef CIMPORT_H
#define CIMPORT_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

/* Raw deflate (window bits -15). */
typedef struct nki_inflate nki_inflate;
nki_inflate *nki_inflate_new(void);
/* 0: go on, 1: end of the stream, -1: damaged data. *in_used and *out_used say how much was consumed and produced. */
int nki_inflate_run(nki_inflate *s, const uint8_t *in, size_t in_len, size_t *in_used, uint8_t *out, size_t out_len, size_t *out_used);
void nki_inflate_free(nki_inflate *s);
uint32_t nki_crc32(uint32_t crc, const uint8_t *data, size_t len);

void nki_sha1(const uint8_t *data, size_t len, uint8_t out[20]);
/* Exclusive or of the big-endian 16-bit words; an odd last byte is the high half of a word. */
uint16_t nki_xor16(const uint8_t *data, size_t len);

/* pread / pwrite that go on after a short transfer. Return 0, or -1 with errno; a read past the end gives errno 0. */
int nki_pread_all(int fd, void *data, size_t len, int64_t at);
int nki_pwrite_all(int fd, const void *data, size_t len, int64_t at);

/* libarchive. */
typedef struct nki_archive nki_archive;
int nki_archive_available(void);
nki_archive *nki_archive_open(const char *path);
/* 1: entry, 0: end, -1: error. *name is valid until the next call. */
int nki_archive_next(nki_archive *a, const char **name, int64_t *size, int *encrypted);
ssize_t nki_archive_read(nki_archive *a, void *data, size_t len);
void nki_archive_close(nki_archive *a);

/// An LZMA stream without a container and without an end mark, as in Nokia's .dpc files. `properties` are the usual five bytes.
/// `fill` gives the next packed bytes: how many, 0 at the end, below 0 after an error. NULL when the properties make no sense.
typedef struct nki_lzma nki_lzma;
typedef long (*nki_fill)(void *context, uint8_t *buffer, size_t size);
nki_lzma *nki_lzma_new(const uint8_t properties[5], nki_fill fill, void *context);
void nki_lzma_free(nki_lzma *lzma);
/// Unpacks exactly `size` bytes; `out` NULL skips them. 0, or -1 when the data is damaged or ends too early.
int nki_lzma_read(nki_lzma *lzma, uint8_t *out, size_t size);

#endif
