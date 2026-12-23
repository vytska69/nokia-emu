/*
 * A program for the emulated phone that needs no firmware: it checks and times the engine's processor. guest.sh makes guest.hex of it.
 * It ends with a reset of the phone when everything was right (QEMU's -no-reboot then ends the engine) and hangs when not.
 * The milliseconds go to 0x20000100 (work), 0x20000104 (address spaces), 0x20000108 (devices), a failure code to 0x2000010c:
 * -d unimp logs them.
 *
 * Copyright (c) 2026 nokia-emu contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
typedef unsigned int u32;
typedef unsigned char u8;
typedef unsigned short u16;
#define REG(a) (*(volatile u32 *)(a))
#define TIMER_COUNT REG(0x200401a4)            /* timer 1, counts down at 7.68 MHz */
#define TIMER_ADD   REG(0x200401c4)
#define MEM 0x14000000u                        /* free SDRAM for the data */

__asm__(".section .start,\"ax\"\n.arm\n.global _start\n_start: ldr sp, =0x13ff0000\n bl main\n1: b 1b\n.ltorg\n.text\n");

void *memcpy(void *d, const void *s, u32 n) { u8 *a = d; const u8 *b = s; while (n--) *a++ = *b++; return d; }
void *memset(void *d, int c, u32 n) { u8 *a = d; while (n--) *a++ = c; return d; }

static void fail(u32 code)
{
    REG(0x2000010c) = code;
    for (;;) { }
}

/* ---- work: what programs of the phone do, small functions, tables, bytes, calls through pointers ---- */
static u32 seed;
static u32 next(void) { seed = seed * 1103515245 + 12345; return seed >> 8; }
struct node { struct node *next; u32 value; };
typedef u32 (*fn)(u32, u32);
static __attribute__((noinline)) u32 f0(u32 a, u32 b) { return a + (b ^ 0x55); }
static __attribute__((noinline)) u32 f1(u32 a, u32 b) { return (a << 5 | a >> 27) ^ b; }
static __attribute__((noinline)) u32 f2(u32 a, u32 b) { return a * 31 + (u16)b; }
static __attribute__((noinline)) u32 f3(u32 a, u32 b) { return a - (int)(signed char)b; }

static __attribute__((noinline)) void sort(u32 *a, int n)
{
    for (int gap = n / 2; gap; gap /= 2) {
        for (int i = gap; i < n; i++) {
            u32 v = a[i];
            int j = i;
            for (; j >= gap && a[j - gap] > v; j -= gap) a[j] = a[j - gap];
            a[j] = v;
        }
    }
}

static __attribute__((noinline)) u32 crc(u32 c, const u8 *p, int n)
{
    while (n--) {
        c ^= *p++;
        for (int k = 0; k < 8; k++) c = c & 1 ? c >> 1 ^ 0xedb88320 : c >> 1;
    }
    return c;
}

static u32 work(int rounds)
{
    u32 *a = (u32 *)MEM, sum = 0;
    struct node *nodes = (struct node *)(MEM + 0x10000);
    fn table[4] = { f0, f1, f2, f3 };
    seed = 1;
    for (int r = 0; r < rounds; r++) {
        for (int i = 0; i < 1024; i++) a[i] = next();
        sort(a, 1024);
        sum = crc(sum ^ a[7], (u8 *)a, 2048);
        for (int i = 0; i < 1024; i++) { nodes[i].next = &nodes[(i * 5 + 1) & 1023]; nodes[i].value = a[i]; }
        struct node *n = nodes;
        for (int i = 0; i < 4096; i++) { sum = table[n->value & 3](sum, n->value); n = n->next; }
        memcpy(a + 2048, a, 4096);
        sum += a[2048 + (r & 1023)];
    }
    return sum;
}

/* ---- address spaces: many processes, each with its own page at the same address; pages change while their process sleeps ---- */
#define SPACES 40
#define VA 0x00400000u
#define L1(n) ((u32 *)(0x14100000u + 0x4000 * (n)))
#define L2(n) ((u32 *)(0x14200000u + 0x400 * (n)))
#define PAGE(n) (0x14300000u + 0x1000 * (n))
#define CP15(op, value) __asm__ volatile("mcr p15, 0, %0, " op : : "r"(value) : "memory")

static __attribute__((noinline)) void space(int n)
{
    CP15("c7, c10, 4", 0);
    CP15("c13, c0, 1", 0);
    CP15("c2, c0, 0", (u32)L1(n));
    CP15("c13, c0, 1", n + 1);
    CP15("c7, c5, 4", 0);
}
static void drop(u32 va) { CP15("c7, c10, 4", 0); CP15("c8, c7, 1", va); CP15("c7, c10, 4", 0); CP15("c7, c5, 4", 0); }
static void map(int n, u32 page) { L2(n)[0] = page | 0x832; }         /* small page, read and write for all, nG */

static void spaces(int rounds)
{
    typedef u32 (*code)(void);
    for (int n = 0; n < SPACES; n++) {
        for (u32 s = 0; s < 4096; s++) L1(n)[s] = s << 20 | 0xc02;       /* everything at its own address */
        L1(n)[VA >> 20] = (u32)L2(n) | 1;
        for (int k = 0; k < 256; k++) L2(n)[k] = 0;
        map(n, PAGE(n));
        REG(PAGE(n)) = n * 1000;
        REG(PAGE(n) + 0x100) = 0xe3a00000 | n;                           /* mov r0, #n; bx lr: code of its own, too */
        REG(PAGE(n) + 0x104) = 0xe12fff1e;
    }
    space(0);
    CP15("c3, c0, 0", 1);
    CP15("c8, c7, 0", 0);
    u32 control;
    __asm__ volatile("mrc p15, 0, %0, c1, c0, 0" : "=r"(control));
    CP15("c1, c0, 0", control | 1 << 23 | 1);                            /* ARMv6 page tables, MMU on */
    CP15("c7, c5, 4", 0);
    u32 want[SPACES], extra[SPACES];
    for (int n = 0; n < SPACES; n++) { want[n] = n * 1000; extra[n] = n; }
    seed = 7;
    for (int r = 0; r < rounds; r++) {
        u32 x = next();
        int n = (x & 0xffff) * (r & 64 ? 7 : SPACES) >> 16;
        space(n);
        if (REG(VA) != want[n]) fail(0x100 + n);
        if (((code)(VA + 0x100))() != extra[n]) fail(0x200 + n);
        REG(VA) = ++want[n];
        if ((x & 0xf00) == 0) {                                          /* another process gets another page */
            int o = (x >> 12) % SPACES;
            u32 page = PAGE(SPACES + (r & 63) + (o << 6));
            REG(page) = want[o] = x;
            REG(page + 0x100) = 0xe3a00000 | (extra[o] = r & 255);
            REG(page + 0x104) = 0xe12fff1e;
            map(o, page);
            drop(VA | (o + 1));
        }
        if ((x & 0x3f000) == 0) {                                        /* its code changes, seen at the other address */
            REG((L2(n)[0] & ~0xfffu) + 0x100) = 0xe3a00000 | (extra[n] = x & 255);
        }
        if (r % 5000 == 4999) CP15("c8, c7, 0", 0);
    }
    CP15("c1, c0, 0", control);
    CP15("c7, c5, 4", 0);
}

static u32 ms(void) { return -TIMER_COUNT / 7680; }

void main(void)
{
    TIMER_ADD = 1;
    u32 t = ms();
    if (work(GUEST_ROUNDS) != GUEST_SUM) fail(1);
    REG(0x20000100) = ms() - t;
    t = ms();
    spaces(400000);
    REG(0x20000104) = ms() - t;
    t = ms();
    for (int n = 0; n < 1000000; n++) (void)TIMER_COUNT;
    REG(0x20000108) = ms() - t;
    REG(0x20033114) = 1;
}
