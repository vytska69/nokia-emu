#!/bin/bash
# Build QEMU with the nokia-c5 machine.
#   scripts/build-qemu.sh [QEMU_SRC]     (default ../qemu-src; cloned at v9.2.4 when missing)
# Copies qemu/hw/arm/nokia_c5.c and nokia_c5_pa.c.inc into the QEMU tree, adds its Kconfig and meson entries (idempotent), and builds arm-softmmu
# into QEMU_SRC/build. Needs: ninja, glib-2.0, pixman, flex, bison, python3-venv (SDL2 optional for a window).
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
QEMU=${1:-$HERE/../qemu-src}
if [ ! -d "$QEMU/.git" ]; then
  git clone --depth 1 --branch v9.2.4 https://gitlab.com/qemu-project/qemu.git "$QEMU"
fi
cp "$HERE/qemu/hw/arm/nokia_c5.c" "$HERE/qemu/hw/arm/nokia_c5_pa.c.inc" "$QEMU/hw/arm/"
grep -q "CONFIG_NOKIA_C5" "$QEMU/hw/arm/meson.build" || \
  echo "arm_ss.add(when: 'CONFIG_NOKIA_C5', if_true: files('nokia_c5.c'))" >> "$QEMU/hw/arm/meson.build"
grep -q "^config NOKIA_C5" "$QEMU/hw/arm/Kconfig" || cat >> "$QEMU/hw/arm/Kconfig" <<'K'

config NOKIA_C5
    bool
    default y
    depends on TCG && ARM
    select UNIMP
    select PL310
K
# a clock that can run slower while the host cannot keep up, see c5_clock_look()
grep -q CPU_CLOCK_HAS_RATE "$QEMU/include/sysemu/cpu-timers.h" || patch -d "$QEMU" -p1 < "$HERE/qemu/patches/clock-rate.patch"
# address spaces and jumps in QEMU's processor made for how Symbian uses them
grep -q CPU_HAS_TLB_CONTEXTS "$QEMU/include/hw/core/cpu.h" || patch -d "$QEMU" -p1 < "$HERE/ios/Engine/patches/0003-speed.patch"
# libopenvg.dll makes its drawing code at run time and writes CLZ as e1600010 with the registers put in (0x820f10bc on the E52, 0x81edb8ec
# on the C5-00), so with 0 in the two fields that the ARM manual wants to be 1. QEMU refuses that; the E52's icon server then dies and
# the phone resets. Taken from the firmware: the phone's core runs it as CLZ.
DECODE=target/arm/tcg/a32.decode
sed -i 's/^CLZ  *\.\.\.\. 0001 0110 1111 \.\.\.\. 1111 0001 \.\.\.\./CLZ              .... 0001 0110 ---- .... ---- 0001 ..../' "$QEMU/$DECODE"
grep -q "^CLZ  *\.\.\.\. 0001 0110 ---- \.\.\.\. ---- 0001" "$QEMU/$DECODE" || { echo "$DECODE: CLZ not found, not changed" >&2; exit 1; }
cd "$QEMU"
[ -f build/build.ninja ] || ./configure --target-list=arm-softmmu --disable-docs --disable-werror --enable-sdl
ninja -C build qemu-system-arm
ls -la build/qemu-system-arm
