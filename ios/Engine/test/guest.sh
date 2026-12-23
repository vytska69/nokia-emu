#!/bin/bash
# Make guest.hex (one 32-bit word a line) of guest.c. Only needed after a change of guest.c; needs clang, lld and llvm-objcopy.
set -euo pipefail
cd "$(dirname "$0")"
d=$(mktemp -d)
clang --target=armv6k-none-eabi -mcpu=arm1176jz-s -marm -mfloat-abi=soft -O2 -ffreestanding -fno-builtin -fno-pic \
  -DGUEST_ROUNDS=400 -DGUEST_SUM=${GUEST_SUM:-0xc2fbf94a} -c guest.c -o $d/guest.o
printf 'SECTIONS { . = 0x10900000; .all : { *(.start) *(.text*) *(.rodata*) } . = 0x13005000; .bss (NOLOAD) : { *(.data*) *(.bss*) *(COMMON) } /DISCARD/ : { *(.ARM*) *(.comment*) *(.note*) } }' > $d/l.ld
ld.lld -T $d/l.ld $d/guest.o -o $d/guest.elf
llvm-objcopy -O binary $d/guest.elf $d/guest.bin
python3 - $d/guest.bin guest.hex <<'P'
import struct, sys
d = open(sys.argv[1], 'rb').read()
d += bytes(-len(d) % 4)
open(sys.argv[2], 'w').write(''.join('%08x\n' % w for w in struct.unpack('<%dI' % (len(d) // 4), d)))
P
