/*
 * Nokia's signed secure applications (flash area PASUBTOC), run by a small ARM/Thumb interpreter.
 *
 * On the phone the secure boot ROM loads an application into secure memory and gives it a table of services. That ROM is not
 * available. This file is a stand-in for the part of it whose meaning can be read from the applications themselves; an application
 * that asks for any other service is stopped, and the caller gets the error it got before (-1). Every answer in a response buffer
 * is written by the application's own code.
 *
 * Image: a 0x2a0-byte header (+0x14 "dead", +0x16 application number, +0x1a size of its work buffer), then overlays: {link address |
 * overlay number, code size, initialised data size, zeroed data size}, code, data. The last argument of command 0x12 is the overlay
 * number. The code does not depend on its address; r9 points to the data.
 * Entry: r0 = {request, response, work buffer, services, u8 reason}. Reason 1 = first call after loading, 2 = later call,
 * 3 = about to be unloaded (PA_SWD saves its state then). The stand-in loads the application for every call: reason 1, then 3.
 */
#define PA_CODE     0x0042ff00u
#define PA_DATA     0x00500000u
#define PA_WORK     0x00510000u
#define PA_STACK    0x00520000u     /* the arguments are at its top */
#define PA_TABLE    0x00530000u
#define PA_SERVICE  0x00540000u     /* a branch to PA_SERVICE + offset is a call of the service at that offset of the table */
#define PA_RETURN   0x00550000u
#define PA_GUEST    0x10000000u
#define PA_STORE    0x2000

enum { PA_DONE, PA_CALLBACK, PA_STOPPED };

typedef struct PaRecord {
    uint8_t id;
    uint16_t length;
    uint8_t data[PA_STORE];
} PaRecord;

static struct {
    /* the environment */
    bool (*guest)(uint32_t addr, void *buf, uint32_t length, bool write);  /* normal-world SDRAM; false outside it */
    void (*random)(void *buf, uint32_t length);
    void (*log)(const char *text);
    /* this phone: a random key, the store and the memory the applications share until the phone is switched off */
    uint8_t key[32];
    PaRecord store[16], store_before[16];
    bool dirty, dirty_before;
    uint8_t shared[0x200], before[0x200];
    /* the application that runs */
    uint32_t r[16];
    bool n, z, c, v, thumb, unloading;
    uint8_t id, code[0x1000], data[0x1000], work[0x1600], stack[0x2000];
    uint32_t code_size, work_size, args[5];
    uint32_t callback[2];
    GChecksum *sha;
    char why[96];
    uint64_t steps;
    void (*trace)(void);
} pa;

static void G_GNUC_PRINTF(1, 2) pa_log(const char *format, ...)
{
    va_list ap;
    va_start(ap, format);
    g_autofree char *text = g_strdup_vprintf(format, ap);
    va_end(ap);
    pa.log(text);
}

static bool G_GNUC_PRINTF(1, 2) pa_stop(const char *format, ...)
{
    va_list ap;
    va_start(ap, format);
    if (!pa.why[0]) {
        vsnprintf(pa.why, sizeof(pa.why), format, ap);
    }
    va_end(ap);
    return false;
}

/* The application's own memory, or the normal world's. */
static bool pa_mem(uint32_t addr, void *buf, uint32_t length, bool write)
{
    struct { uint32_t base; uint8_t *at; uint32_t size; } part[] = {
        { PA_CODE, pa.code, pa.code_size }, { PA_DATA, pa.data, sizeof(pa.data) }, { PA_WORK, pa.work, pa.work_size },
        { PA_STACK, pa.stack, sizeof(pa.stack) },
    };
    for (int i = 0; i < 4; i++) {
        if (addr >= part[i].base && addr - part[i].base < part[i].size) {
            if (length > part[i].size - (addr - part[i].base) || (write && i == 0)) {
                break;
            }
            uint8_t *at = part[i].at + (addr - part[i].base);
            memmove(write ? at : buf, write ? buf : at, length);
            return true;
        }
    }
    if (addr >= PA_TABLE && addr < PA_TABLE + 0x400 && length == 4 && !write) {
        stl_le_p(buf, PA_SERVICE + (addr - PA_TABLE) + 1);
        return true;
    }
    if (addr >= PA_GUEST && pa.guest(addr, buf, length, write)) {
        return true;
    }
    return pa_stop("bad %s of %u bytes at %08x, pc %08x", write ? "write" : "read", length, addr, pa.r[15]);
}

static uint32_t pa_load(uint32_t addr, int size)
{
    uint8_t b[4] = { 0 };
    pa_mem(addr, b, size, false);
    return ldl_le_p(b);
}

static void pa_store(uint32_t addr, uint32_t value, int size)
{
    uint8_t b[4];
    stl_le_p(b, value);
    pa_mem(addr, b, size, true);
}

/* 16 bytes for one purpose (a label chosen by the application) from this machine's random key. */
static void pa_derive(const char *label, uint8_t out[16])
{
    uint8_t digest[32];
    gsize length = sizeof(digest);
    g_autoptr(GHmac) h = g_hmac_new(G_CHECKSUM_SHA256, pa.key, sizeof(pa.key));
    g_hmac_update(h, (const uint8_t *)label, strlen(label));
    g_hmac_get_digest(h, digest, &length);
    memcpy(out, digest, 16);
}

static void pa_cbc(const uint8_t key[16], const uint8_t iv[16], uint8_t *data, uint32_t length, bool encrypt)
{
    AES_KEY k;
    uint8_t last[16], save[16];
    encrypt ? AES_set_encrypt_key(key, 128, &k) : AES_set_decrypt_key(key, 128, &k);
    memcpy(last, iv, 16);
    for (uint32_t at = 0; at + 16 <= length; at += 16) {
        if (encrypt) {
            for (int i = 0; i < 16; i++) {
                data[at + i] ^= last[i];
            }
            AES_encrypt(data + at, data + at, &k);
            memcpy(last, data + at, 16);
        } else {
            memcpy(save, data + at, 16);
            AES_decrypt(save, data + at, &k);
            for (int i = 0; i < 16; i++) {
                data[at + i] ^= last[i];
            }
            memcpy(last, save, 16);
        }
    }
}

/*
 * The store as the cellular software keeps it (opaque to it, 0x2000 bytes): "VMST", length, IV, HMAC, then encrypted
 * {u16 application, u16 length, data}. The layout is this emulator's. Zeros are a new phone; anything else that
 * does not verify is refused (-1), so that a damaged or foreign store never turns into factory defaults.
 */
#define PA_STORE_HEAD 0x40
static void pa_store_mac(const uint8_t *b, uint32_t length, uint8_t out[16])
{
    uint8_t k[16], digest[20];
    gsize n = sizeof(digest);
    pa_derive("VM store authentication", k);
    g_autoptr(GHmac) h = g_hmac_new(G_CHECKSUM_SHA1, k, 16);
    g_hmac_update(h, b, 0x20);
    g_hmac_update(h, b + PA_STORE_HEAD, length);
    g_hmac_get_digest(h, digest, &n);
    memcpy(out, digest, 16);
}

static int pa_store_open(uint8_t b[PA_STORE])
{
    uint8_t k[16], mac[16];
    uint32_t length = ldl_le_p(b + 4);
    int records = 0;
    memset(pa.store, 0, sizeof(pa.store));
    memset(pa.shared, 0, sizeof(pa.shared));
    if (buffer_is_zero(b, PA_STORE)) {
        return 0;
    }
    if (memcmp(b, "VMST", 4) || length > PA_STORE - PA_STORE_HEAD || length % 16) {
        return -1;
    }
    pa_store_mac(b, length, mac);
    if (memcmp(mac, b + 0x20, 16)) {
        return -1;
    }
    pa_derive("VM store encryption", k);
    pa_cbc(k, b + 0x10, b + PA_STORE_HEAD, length, false);
    for (uint32_t at = PA_STORE_HEAD; at + 4 <= PA_STORE_HEAD + length && lduw_le_p(b + at) && records < 16; records++) {
        PaRecord *q = &pa.store[records];
        q->id = lduw_le_p(b + at);
        q->length = lduw_le_p(b + at + 2);
        memcpy(q->data, b + at + 4, q->length);
        at += 4 + q->length;
    }
    return records;
}

static bool pa_store_close(uint8_t b[PA_STORE])
{
    uint8_t k[16];
    uint32_t at = PA_STORE_HEAD;
    memset(b, 0, PA_STORE);
    for (int i = 0; i < 16; i++) {
        PaRecord *q = &pa.store[i];
        if (!q->id) {
            continue;
        }
        if (at + 4 + q->length > PA_STORE) {
            return false;
        }
        stw_le_p(b + at, q->id);
        stw_le_p(b + at + 2, q->length);
        memcpy(b + at + 4, q->data, q->length);
        at += 4 + q->length;
    }
    uint32_t length = ROUND_UP(at - PA_STORE_HEAD, 16);
    memcpy(b, "VMST", 4);
    stl_le_p(b + 4, length);
    pa.random(b + 0x10, 16);
    pa_derive("VM store encryption", k);
    pa_cbc(k, b + 0x10, b + PA_STORE_HEAD, length, true);
    pa_store_mac(b, length, b + 0x20);
    return true;
}

static PaRecord *pa_record(uint8_t id)
{
    for (int i = 0; i < 16; i++) {
        if (pa.store[i].id == id) {
            return &pa.store[i];
        }
    }
    return NULL;
}

/* A block of the application's or the normal world's memory; NULL (and the application stops) if it is not all there. */
static uint8_t *pa_block(uint32_t addr, uint32_t length)
{
    if (length > 32 * MiB) {
        pa_stop("block of %u bytes", length);
        return NULL;
    }
    uint8_t *b = g_malloc(length + 1);
    if (!pa_mem(addr, b, length, false)) {
        g_free(b);
        return NULL;
    }
    return b;
}

/* One call of a service. False: stopped, or a callback into the normal world (pa.callback) must give r0 first. */
static bool pa_service(uint32_t number)
{
    uint32_t *r = pa.r, a = r[0], b = r[1], c = r[2];
    g_autofree uint8_t *m = NULL;
    uint8_t digest[20];
    gsize n = sizeof(digest);
    PaRecord *q;
    r[0] = 1;
    pa_log("  service +%03x(%08x, %08x, %08x, %08x) pc %08x", number, a, b, c, r[3], r[14]);
    switch (number) {
    case 0x0c: case 0x10:           /* shared memory: write(offset, source, length), read(destination, offset, length) */
    {
        uint32_t offset = number == 0x0c ? a : b;
        if (offset >= sizeof(pa.shared) || c > sizeof(pa.shared) - offset) {
            r[0] = 0;
            return true;
        }
        return pa_mem(number == 0x0c ? b : a, pa.shared + offset, c, number == 0x10);
    }
    case 0x14:                      /* load this application's record(destination, size, 0) -> its length, -1 if there is none (PA_RSAKP 0x4301aa) */
        q = pa_record(pa.id);
        r[0] = q ? MIN(q->length, b) : -1;
        return !q || pa_mem(a, q->data, r[0], true);
    case 0x18:                      /* save this application's record(source, length, 2, 0, 0) -> 1 */
    {
        q = pa_record(pa.id) ?: pa_record(0);
        uint32_t used = 0;
        for (int i = 0; i < 16; i++) {
            used += pa.store[i].id && &pa.store[i] != q ? 4 + pa.store[i].length : 0;
        }
        if (!q || b > PA_STORE || used + 4 + b > PA_STORE - PA_STORE_HEAD) {
            r[0] = 0;                   /* no room: the application reports 0x0c */
            return true;
        }
        if (!pa_mem(a, q->data, b, false)) {
            return false;
        }
        q->id = pa.id;
        q->length = b;
        pa.dirty = true;
        return true;
    }
    case 0x1c:                      /* remove this application's record(0, 0) */
        q = pa_record(pa.id);
        if (q) {
            memset(q, 0, sizeof(*q));
            pa.dirty = true;
        }
        return true;
    case 0x24:                      /* key for a purpose(16 bytes, label or 0) -> 1 */
    {
        char label[65] = "";
        uint8_t key[16];
        for (int i = 0; b && i < 64 && (label[i] = pa_load(b + i, 1)); i++) {
        }
        pa_derive(label, key);
        return !pa.why[0] && pa_mem(a, key, 16, true);
    }
    case 0x34:                      /* hashed copy(base, length, SHA-1, 20, {offset, size, destination}) -> 1 if the hash is right */
    {
        uint32_t offset = pa_load(r[13], 4), size = pa_load(r[13] + 4, 4), to = pa_load(r[13] + 8, 4);
        uint8_t want[20];
        m = pa_block(a, b);
        if (!m || !pa_mem(c, want, 20, false)) {
            return false;
        }
        g_autoptr(GChecksum) sum = g_checksum_new(G_CHECKSUM_SHA1);
        g_checksum_update(sum, m, b);
        g_checksum_get_digest(sum, digest, &n);
        r[0] = !memcmp(want, digest, 20) && offset <= b && size <= b - offset;
        return !r[0] || pa_mem(to, m + offset, size, true);
    }
    case 0x40: case 0x4c:           /* encrypt, decrypt(destination, source, length, context) -> 0 */
    {
        uint8_t context[32];
        m = pa_block(b, c);
        if (!m || c % 16 || !pa_mem(r[3], context, 32, false)) {
            return pa_stop("cipher length %u", c);
        }
        pa_cbc(context, context + 16, m, c, number == 0x40);
        r[0] = 0;
        return pa_mem(a, m, c, true);
    }
    case 0x58:                      /* cipher context(context, key, IV, key bits, block bits) -> 0 */
        if (r[3] != 128 || pa_load(r[13], 4) != 128 || !(m = pa_block(b, 16)) || !pa_mem(a, m, 16, true)) {
            return pa_stop("cipher %u bits", r[3]);
        }
        g_free(m);
        r[0] = 0;
        return (m = pa_block(c, 16)) && pa_mem(a + 16, m, 16, true);
    case 0x5c:                      /* end of the cipher() */
        return true;
    case 0x80:                      /* SHA-1(digest, source, length) */
    {
        if (!(m = pa_block(b, c))) {
            return false;
        }
        g_autoptr(GChecksum) sum = g_checksum_new(G_CHECKSUM_SHA1);
        g_checksum_update(sum, m, c);
        g_checksum_get_digest(sum, digest, &n);
        return pa_mem(a, digest, 20, true);
    }
    case 0x84:                      /* SHA-1 in parts: start(), add(source, length), end(digest) */
        g_clear_pointer(&pa.sha, g_checksum_free);
        pa.sha = g_checksum_new(G_CHECKSUM_SHA1);
        return true;
    case 0x88:
        if (!pa.sha || !(m = pa_block(a, b))) {
            return pa_stop("SHA-1 not started");
        }
        g_checksum_update(pa.sha, m, b);
        return true;
    case 0x8c:
        if (!pa.sha) {
            return pa_stop("SHA-1 not started");
        }
        g_checksum_get_digest(pa.sha, digest, &n);
        g_clear_pointer(&pa.sha, g_checksum_free);
        return pa_mem(a, digest, 20, true);
    case 0x90:                      /* random(destination, length) -> 1 */
        if (b > 0x1000) {
            return pa_stop("random length %u", b);
        }
        m = g_malloc(b + 1);
        pa.random(m, b);
        return pa_mem(a, m, b, true);
    case 0xa4:                      /* arm the security watchdog(), after 0x11c(reason): this machine has none, so it is only logged */
        pa_log("  the application arms the security watchdog (not modelled)");
        return true;
    case 0x11c:
        pa_log("  the application gives reason 0x%x for a security reset", a);
        return true;
    case 0xbc:                      /* copy(destination, source, length) */
        return (m = pa_block(b, c)) && pa_mem(a, m, c, true);
    case 0xc0:                      /* fill(destination, value, length) */
        if (c > 1 * MiB) {
            return pa_stop("fill of %u bytes", c);
        }
        m = g_malloc(c + 1);
        memset(m, b, c);
        return !c || pa_mem(a, m, c, true);
    case 0xc4:                      /* compare(a, b, length) -> 0 if equal */
    {
        m = pa_block(a, c);
        g_autofree uint8_t *other = m ? pa_block(b, c) : NULL;
        r[0] = other ? memcmp(m, other, c) : 1;
        return other;
    }
    case 0xec:                      /* is first..last normal-world memory? */
    {
        uint8_t byte;
        r[0] = b >= a && a >= PA_GUEST && pa.guest(a, &byte, 1, false) && pa.guest(b, &byte, 1, false);
        return true;
    }
    case 0xf0:                      /* shared buffer(size) -> its address or 0: operation 1 of the callback of command 0x13 */
        pa.callback[0] = 1;
        pa.callback[1] = a;
        return false;
    }
    return pa_stop("service +0x%x is not known", number);
}

static uint32_t pa_nz(uint32_t v)
{
    pa.n = v >> 31;
    pa.z = !v;
    return v;
}

static uint32_t pa_add(uint32_t a, uint32_t b, bool carry, bool flags)
{
    uint64_t sum = (uint64_t)a + b + carry;
    uint32_t v = sum;
    if (flags) {
        pa_nz(v);
        pa.c = sum >> 32;
        pa.v = ((a ^ v) & (b ^ v)) >> 31;
    }
    return v;
}

/* type 0 LSL, 1 LSR, 2 ASR, 3 ROR; the carry is changed only for n != 0 */
static uint32_t pa_shift(uint32_t v, int type, uint32_t n, bool *carry)
{
    if (!n) {
        return v;
    }
    switch (type) {
    case 0:
        *carry = n <= 32 && ((v >> (32 - n)) & 1);
        return n < 32 ? v << n : 0;
    case 1:
        *carry = n <= 32 && ((v >> (n - 1)) & 1);
        return n < 32 ? v >> n : 0;
    case 2:
        n = MIN(n, 32);
        *carry = ((int64_t)(int32_t)v >> (n - 1)) & 1;
        return (int64_t)(int32_t)v >> n;
    }
    n &= 31;
    v = n ? v >> n | v << (32 - n) : v;
    *carry = v >> 31;
    return v;
}

static bool pa_condition(int cond)
{
    bool t;
    switch (cond >> 1) {
    case 0: t = pa.z; break;
    case 1: t = pa.c; break;
    case 2: t = pa.n; break;
    case 3: t = pa.v; break;
    case 4: t = pa.c && !pa.z; break;
    case 5: t = pa.n == pa.v; break;
    case 6: t = !pa.z && pa.n == pa.v; break;
    default: return true;
    }
    return t ^ (cond & 1);
}

static void pa_jump(uint32_t to)
{
    pa.thumb = to & 1;
    pa.r[15] = to & (pa.thumb ? ~1u : ~3u);
}

static bool pa_thumb(uint32_t op)
{
    uint32_t *r = pa.r, pc = r[15], v, a;
    int d = op & 7, s = (op >> 3) & 7, imm8 = op & 0xff, imm5 = (op >> 6) & 31;
    bool carry = pa.c;
    r[15] = pc + 2;
    switch (op >> 12) {
    case 0: case 1:
        if ((op >> 11) < 3) {               /* shift by a constant */
            int type = op >> 11;
            r[d] = pa_nz(pa_shift(r[s], type, imm5 ?: type ? 32 : 0, &carry));
            pa.c = carry;
        } else {                            /* add, subtract */
            v = op & 0x400 ? (op >> 6) & 7 : r[(op >> 6) & 7];
            r[d] = op & 0x200 ? pa_add(r[s], ~v, 1, true) : pa_add(r[s], v, 0, true);
        }
        return true;
    case 2: case 3:
        d = (op >> 8) & 7;
        switch ((op >> 11) & 3) {
        case 0: r[d] = pa_nz(imm8); break;
        case 1: pa_add(r[d], ~imm8, 1, true); break;
        case 2: r[d] = pa_add(r[d], imm8, 0, true); break;
        case 3: r[d] = pa_add(r[d], ~imm8, 1, true); break;
        }
        return true;
    case 4:
        if (op & 0x800) {                   /* LDR from the literals */
            r[(op >> 8) & 7] = pa_load(((pc + 4) & ~3) + imm8 * 4, 4);
            return true;
        }
        if (op & 0x400) {
            d |= (op >> 4) & 8;
            s = (op >> 3) & 15;
            v = s == 15 ? pc + 4 : r[s];
            a = d == 15 ? pc + 4 : r[d];
            switch ((op >> 8) & 3) {
            case 0: v += a; break;
            case 1: pa_add(a, ~v, 1, true); return true;
            case 3:
                if (op & 0x80) {
                    r[14] = (pc + 2) | 1;
                }
                pa_jump(v);
                return true;
            }
            r[d] = d == 15 ? v & ~1u : v;
            return true;
        }
        v = r[s];
        a = r[d];
        switch ((op >> 6) & 15) {
        case 0: r[d] = pa_nz(a & v); break;
        case 1: r[d] = pa_nz(a ^ v); break;
        case 2: r[d] = pa_nz(pa_shift(a, 0, v & 0xff, &carry)); pa.c = carry; break;
        case 3: r[d] = pa_nz(pa_shift(a, 1, v & 0xff, &carry)); pa.c = carry; break;
        case 4: r[d] = pa_nz(pa_shift(a, 2, v & 0xff, &carry)); pa.c = carry; break;
        case 5: r[d] = pa_add(a, v, pa.c, true); break;
        case 6: r[d] = pa_add(a, ~v, pa.c, true); break;
        case 7: r[d] = pa_nz(pa_shift(a, 3, v & 0xff, &carry)); pa.c = carry; break;
        case 8: pa_nz(a & v); break;
        case 9: r[d] = pa_add(0, ~v, 1, true); break;
        case 10: pa_add(a, ~v, 1, true); break;
        case 11: pa_add(a, v, 0, true); break;
        case 12: r[d] = pa_nz(a | v); break;
        case 13: r[d] = pa_nz(a * v); break;
        case 14: r[d] = pa_nz(a & ~v); break;
        case 15: r[d] = pa_nz(~v); break;
        }
        return true;
    case 5:
        a = r[s] + r[(op >> 6) & 7];
        switch ((op >> 9) & 7) {
        case 0: pa_store(a, r[d], 4); break;
        case 1: pa_store(a, r[d], 2); break;
        case 2: pa_store(a, r[d], 1); break;
        case 3: r[d] = (int8_t)pa_load(a, 1); break;
        case 4: r[d] = pa_load(a, 4); break;
        case 5: r[d] = pa_load(a, 2); break;
        case 6: r[d] = pa_load(a, 1); break;
        case 7: r[d] = (int16_t)pa_load(a, 2); break;
        }
        return true;
    case 6: case 7: case 8:
    {
        int size = (op >> 12) == 6 ? 4 : (op >> 12) == 7 ? 1 : 2;
        a = r[s] + imm5 * size;
        if (op & 0x800) {
            r[d] = pa_load(a, size);
        } else {
            pa_store(a, r[d], size);
        }
        return true;
    }
    case 9:
        a = r[13] + imm8 * 4;
        if (op & 0x800) {
            r[(op >> 8) & 7] = pa_load(a, 4);
        } else {
            pa_store(a, r[(op >> 8) & 7], 4);
        }
        return true;
    case 10:
        r[(op >> 8) & 7] = (op & 0x800 ? r[13] : (pc + 4) & ~3) + imm8 * 4;
        return true;
    case 11:
        if ((op & 0xff00) == 0xb000) {
            r[13] += op & 0x80 ? -(op & 0x7f) * 4 : (op & 0x7f) * 4;
        } else if ((op & 0xfe00) == 0xb400) {
            a = r[13] - 4 * (ctpop8(imm8) + ((op >> 8) & 1));
            r[13] = a;
            for (int i = 0; i < 9; i++) {
                if (op & (1 << i)) {
                    pa_store(a, r[i == 8 ? 14 : i], 4);
                    a += 4;
                }
            }
        } else if ((op & 0xfe00) == 0xbc00) {
            for (int i = 0; i < 8; i++) {
                if (op & (1 << i)) {
                    r[i] = pa_load(r[13], 4);
                    r[13] += 4;
                }
            }
            if (op & 0x100) {
                v = pa_load(r[13], 4);
                r[13] += 4;
                pa_jump(v);
            }
        } else if ((op & 0xff00) == 0xb200) {
            v = r[s];
            r[d] = (op >> 6 & 3) == 0 ? (int16_t)v : (op >> 6 & 3) == 1 ? (int8_t)v : (op >> 6 & 3) == 2 ? (uint16_t)v : (uint8_t)v;
        } else if ((op & 0xffc0) == 0xba00) {
            r[d] = bswap32(r[s]);
        } else {
            return pa_stop("instruction %04x at %08x", op, pc);
        }
        return true;
    case 12:
        s = (op >> 8) & 7;
        a = r[s];
        for (int i = 0; i < 8; i++) {
            if (op & (1 << i)) {
                if (op & 0x800) {
                    r[i] = pa_load(a, 4);
                } else {
                    pa_store(a, r[i], 4);
                }
                a += 4;
            }
        }
        if (!(op & 0x800) || !(op & (1 << s))) {
            r[s] = a;
        }
        return true;
    case 13:
        if (((op >> 8) & 15) >= 14) {
            return pa_stop("instruction %04x at %08x", op, pc);
        }
        if (pa_condition((op >> 8) & 15)) {
            r[15] = pc + 4 + (int8_t)imm8 * 2;
        }
        return true;
    case 14:
        if (op & 0x800) {                   /* BLX, second half */
            v = (r[14] + (op & 0x7ff) * 2) & ~3u;
            r[14] = (pc + 2) | 1;
            pa_jump(v);
        } else {
            r[15] = pc + 4 + sextract32(op, 0, 11) * 2;
        }
        return true;
    case 15:
        if (op & 0x800) {
            v = r[14] + (op & 0x7ff) * 2;
            r[14] = (pc + 2) | 1;
            r[15] = v & ~1u;
        } else {
            r[14] = pc + 4 + (sextract32(op, 0, 11) << 12);
        }
        return true;
    }
    return false;
}

/* ARM state: only what the compiler's helpers use (switch tables, division). */
static bool pa_arm(uint32_t op)
{
    uint32_t *r = pa.r, pc = r[15], a, b;
    bool carry = pa.c;
    r[15] = pc + 4;
    if (!pa_condition(op >> 28)) {
        return true;
    }
    int n = (op >> 16) & 15, d = (op >> 12) & 15, m = op & 15;
    if ((op & 0x0ffffff0) == 0x012fff10) {
        pa_jump(r[m]);
        return true;
    }
    if ((op & 0x0fff0ff0) == 0x016f0f10) {
        r[d] = clz32(r[m]);
        return true;
    }
    if ((op & 0x0f000000) == 0x0a000000) {
        r[15] = pc + 8 + sextract32(op, 0, 24) * 4;
        return true;
    }
    bool memory = (op & 0x0c000000) == 0x04000000, dp = (op & 0x0c000000) == 0;
    if ((dp && !(op & 0x02000000) && (op & 0x90) == 0x90) || (dp && (op & 0x01900000) == 0x01000000) || (!memory && !dp) ||
        (memory && (op & 0x02000010) == 0x02000010)) {
        return pa_stop("instruction %08x at %08x", op, pc);
    }
    a = n == 15 ? pc + 8 : r[n];
    if (memory && !(op & 0x02000000)) {
        b = op & 0xfff;
    } else if (dp && (op & 0x02000000)) {
        b = pa_shift(op & 0xff, 3, ((op >> 8) & 15) * 2, &carry);
    } else {
        int type = (op >> 5) & 3;
        uint32_t by = op & 0x10 ? r[(op >> 8) & 15] & 0xff : (op >> 7) & 31;
        b = m == 15 ? pc + 8 : r[m];
        if (!(op & 0x10) && !by && type == 3) {
            b = b >> 1 | (uint32_t)pa.c << 31;
            carry = r[m] & 1;
        } else {
            b = pa_shift(b, type, !(op & 0x10) && !by && type ? 32 : by, &carry);
        }
    }
    if (memory) {
        uint32_t to = op & 0x00800000 ? a + b : a - b, at = op & 0x01000000 ? to : a;
        int size = op & 0x00400000 ? 1 : 4;
        if (op & 0x00100000) {
            b = pa_load(at, size);
        } else {
            pa_store(at, r[d], size);
        }
        if (!(op & 0x01000000) || (op & 0x00200000)) {
            r[n] = to;
        }
        if (op & 0x00100000) {
            if (d == 15) {
                pa_jump(b);
            } else {
                r[d] = b;
            }
        }
        return true;
    }
    bool set = op & 0x00100000, logical = false;
    int what = (op >> 21) & 15;
    uint32_t v = 0;
    switch (what) {
    case 0: case 8: v = a & b; logical = true; break;
    case 1: case 9: v = a ^ b; logical = true; break;
    case 2: case 10: v = pa_add(a, ~b, 1, set); break;
    case 3: v = pa_add(b, ~a, 1, set); break;
    case 4: case 11: v = pa_add(a, b, 0, set); break;
    case 5: v = pa_add(a, b, pa.c, set); break;
    case 6: v = pa_add(a, ~b, pa.c, set); break;
    case 7: v = pa_add(b, ~a, pa.c, set); break;
    case 12: v = a | b; logical = true; break;
    case 13: v = b; logical = true; break;
    case 14: v = a & ~b; logical = true; break;
    case 15: v = ~b; logical = true; break;
    }
    if (logical && set) {
        pa_nz(v);
        pa.c = carry;
    }
    if (what < 8 || what > 11) {
        r[d] = v;
        if (d == 15) {
            pa.r[15] &= ~3u;
        }
    }
    return true;
}

static void pa_enter(uint8_t reason)
{
    memset(pa.r, 0, sizeof(pa.r));
    memset(pa.stack, 0, sizeof(pa.stack));
    pa.args[4] = reason;
    for (int i = 0; i < 5; i++) {
        stl_le_p(pa.stack + sizeof(pa.stack) - 0x20 + 4 * i, pa.args[i]);
    }
    pa.r[0] = PA_STACK + sizeof(pa.stack) - 0x20;
    pa.r[9] = PA_DATA;
    pa.r[13] = pa.r[0];
    pa.r[14] = PA_RETURN + 1;
    pa_jump(PA_CODE + 1);
}

/*
 * PA_DONE, PA_STOPPED (pa.why; what the application left in the shared memory is taken back, as it did not finish), or PA_CALLBACK: call operation pa.callback[0] of the normal world, put its result in
 * r0, call again.
 */
static int pa_steps(void)
{
    for (;;) {
        uint32_t pc = pa.r[15];
        if (pc == PA_RETURN) {
            if (!pa.unloading) {
                pa.unloading = true;
                pa_enter(3);
                continue;
            }
            return PA_DONE;
        }
        if (pc >= PA_SERVICE && pc < PA_SERVICE + 0x400) {
            bool more = pa_service(pc - PA_SERVICE);
            pa_jump(pa.r[14]);
            if (!more) {
                return pa.why[0] ? PA_STOPPED : PA_CALLBACK;
            }
            continue;
        }
        if (pc < PA_CODE || pc - PA_CODE >= pa.code_size || ++pa.steps > 50000000) {
            pa_stop("pc %08x after %" PRIu64 " instructions", pc, pa.steps);
            return PA_STOPPED;
        }
        if (pa.trace) {
            pa.trace();
        }
        uint32_t op = pa_load(pc, pa.thumb ? 2 : 4);
        if (!pa.why[0]) {
            pa.thumb ? pa_thumb(op) : pa_arm(op);
        }
        if (pa.why[0]) {
            return PA_STOPPED;
        }
    }
}

static int pa_run(void)
{
    int state = pa_steps();
    if (state == PA_STOPPED) {
        memcpy(pa.shared, pa.before, sizeof(pa.shared));
        memcpy(pa.store, pa.store_before, sizeof(pa.store));
        pa.dirty = pa.dirty_before;
    }
    return state;
}

/* Load overlay `number` of the application at `image` (size bytes readable) for one request. */
static bool pa_start(uint32_t image, uint32_t size, uint32_t request, uint32_t response, uint32_t number)
{
    static const uint8_t magic[] = { 0x2f, 0x66, 0xb2, 0x83 };
    uint8_t head[0x2a0], overlay[16];
    uint32_t at = sizeof(head);
    pa.why[0] = 0;
    pa.steps = 0;
    pa.unloading = false;
    pa.code_size = 0;
    if (size < at || !pa.guest(image, head, at, false) || memcmp(head, magic, 4) || lduw_be_p(head + 0x14) != 0xdead) {
        return pa_stop("no application at %08x", image);
    }
    for (;;) {
        if (at + 16 > size || !pa.guest(image + at, overlay, 16, false)) {
            return pa_stop("no overlay %u", number);
        }
        uint32_t code = ldl_le_p(overlay + 4), data = ldl_le_p(overlay + 8);
        at += 16;
        if ((ldl_le_p(overlay) & 0xff00) != 0xff00 || code > sizeof(pa.code) || data + ldl_le_p(overlay + 12) > sizeof(pa.data) ||
            code + data > size - at) {
            return pa_stop("no overlay %u", number);
        }
        if (overlay[0] == number) {
            memset(pa.data, 0, sizeof(pa.data));
            memset(pa.work, 0, sizeof(pa.work));
            pa.guest(image + at, pa.code, code, false);
            pa.guest(image + at + code, pa.data, data, false);
            pa.code_size = code;
            break;
        }
        at += code + data;
    }
    memcpy(pa.before, pa.shared, sizeof(pa.shared));
    memcpy(pa.store_before, pa.store, sizeof(pa.store));
    pa.dirty_before = pa.dirty;
    pa.id = head[0x16];
    pa.work_size = lduw_le_p(head + 0x1a);
    if (pa.work_size > sizeof(pa.work)) {
        return pa_stop("work buffer of 0x%x bytes", pa.work_size);
    }
    pa.args[0] = request;
    pa.args[1] = response;
    pa.args[2] = pa.work_size ? PA_WORK : 0;
    pa.args[3] = PA_TABLE;
    pa_enter(1);
    return true;
}
