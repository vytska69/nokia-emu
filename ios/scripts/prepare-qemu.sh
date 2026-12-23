#!/bin/bash
# Make a QEMU 9.2.4 source tree with the nokia-c5 machine, the library interface of the iOS app, TCTI and the speed changes.
#   ios/scripts/prepare-qemu.sh DEST        (DEST must not exist; QEMU_TARBALL=file uses a copy that is already here)
set -euo pipefail
HERE=$(cd "$(dirname "$0")/../.." && pwd)
DEST=${1:?destination directory}
SUM=f3cc1c4eabfdb288218ac3e33763dbe9e276d8bc890b867a2335d58de2ddd39a
[ ! -e "$DEST" ] || { echo "$DEST exists" >&2; exit 1; }
TAR=${QEMU_TARBALL:-$(dirname "$DEST")/qemu-9.2.4.tar.xz}
[ -f "$TAR" ] || curl -sSfL --retry 5 --retry-all-errors -o "$TAR" https://download.qemu.org/qemu-9.2.4.tar.xz
[ "$( (sha256sum "$TAR" 2>/dev/null || shasum -a 256 "$TAR") | cut -d' ' -f1)" = $SUM ] || { echo "$TAR: wrong checksum" >&2; exit 1; }
mkdir -p "$DEST"
tar xf "$TAR" -C "$DEST" --strip-components 1
cd "$DEST"
for p in "$HERE"/qemu/patches/*.patch "$HERE"/ios/Engine/patches/*.patch; do
  [ -f "$p" ] || continue
  echo "== $(basename "$p")"
  patch -p1 -s --no-backup-if-mismatch < "$p"
done
chmod +x tcg/aarch64-tcti/tcti-gadget-gen.py
cp "$HERE"/qemu/hw/arm/nokia_c5.c "$HERE"/qemu/hw/arm/nokia_c5_pa.c.inc hw/arm/
cp "$HERE"/qemu/audio/nokiaaudio.c audio/
cp "$HERE"/qemu/ui/nokia_ui.c ui/
cp "$HERE"/qemu/ui/nokia_ui.h "$HERE"/ios/Engine/nokia_engine_api.h include/ui/
# the machine, as in scripts/build-qemu.sh
echo "arm_ss.add(when: 'CONFIG_NOKIA_C5', if_true: files('nokia_c5.c'))" >> hw/arm/meson.build
cat >> hw/arm/Kconfig <<'K'

config NOKIA_C5
    bool
    default y
    depends on TCG && ARM
    select UNIMP
    select PL310
    select SD
K
echo 'CONFIG_NOKIA_C5=y' > configs/devices/arm-softmmu/nokia.mak
DECODE=target/arm/tcg/a32.decode
sed -e 's/^CLZ  *\.\.\.\. 0001 0110 1111 \.\.\.\. 1111 0001 \.\.\.\./CLZ              .... 0001 0110 ---- .... ---- 0001 ..../' $DECODE > $DECODE.new
mv $DECODE.new $DECODE
grep -q "^CLZ  *\.\.\.\. 0001 0110 ---- \.\.\.\. ---- 0001" $DECODE || { echo "$DECODE: CLZ not found, not changed" >&2; exit 1; }
