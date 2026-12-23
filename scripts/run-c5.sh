#!/bin/bash
# Run the Nokia C5-00 firmware in QEMU.
#   scripts/run-c5.sh FIRMWARE_DIR [extra qemu args]
#   CARD=card.img   memory card (made with tools/make-card.py)      AUDIO=sdl   sound through this QEMU audio driver
# FIRMWARE_DIR holds the user's own rm645_*_prd.core.fpsx (firmware/c5-00/ is ignored by Git). The core ROM is unpacked once
# into build/c5/ (fpsx-extract.py, then the bytes from the EPOCARM4ROM loader header + 0x100), then QEMU starts with every
# unimplemented RAPU register access logged.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
FW=${1:?firmware directory}; shift || true
QEMU=${QEMU:-$HERE/../qemu-src/build/qemu-system-arm}
OUT=$HERE/build/$(basename "$(cd "$FW" && pwd)")
mkdir -p "$OUT"
if [ ! -f "$OUT/rom.bin" ]; then
  CORE=$(ls "$FW"/*core.fpsx | head -1)
  python3 -I "$HERE/tools/fpsx-extract.py" "$CORE" "$OUT/core" >/dev/null
  python3 -I - "$OUT/core" "$OUT/rom.bin" <<'PY'
import sys, glob
area = open(glob.glob(sys.argv[1] + '/SOS_CORE@*.bin')[0], 'rb').read()
at = area.find(b'EPOCARM4ROM')
assert at >= 0, 'no EPOCARM4ROM header'
open(sys.argv[2], 'wb').write(area[at + 0x100:])
print('rom.bin', len(area) - at - 0x100, 'bytes')
PY
fi
# The cellular (ISA) and DSP software: a 0x400-byte Nokia header (magic 0x809795a3) and a raw-deflate stream each. The phone's
# loader keeps the header and inflates the rest after it. images.bin is an image table (0x20-byte entries: offset, size, load
# address at +0x10, name at +0x14) with both; the load addresses are those of the flash table of contents.
if [ ! -f "$OUT/images.bin" ]; then
  python3 -I - "$OUT" <<'PY'
import glob, hashlib, struct, sys, zlib
out = sys.argv[1]
table, body = b'', b''
for area, name, load in (('ISASW', b'SOS-ISASW', 0x10480000), ('DSP0', b'DSP0', 0x10200000)):
    d = open(glob.glob(out + '/core/SOS[*]' + area + '@*.bin')[0], 'rb').read()
    assert d[:4] == bytes.fromhex('a3959780'), 'not a Nokia image header'
    data = zlib.decompressobj(-15).decompress(d[0x400:])
    assert hashlib.sha1(data).digest() == d[0x24:0x38], area + ': SHA-1 does not match the header'
    image = d[:0x400] + data
    if area == 'ISASW':
        open(out + '/isasw.bin', 'wb').write(image)
    table += struct.pack('<5I12s', 0x200 + len(body), len(image), 0, 0, load, name)
    body += image + bytes(-len(image) % 0x10)
# The signed secure applications and their keys, as they are in flash: the cellular software looks them up by name. Their load
# addresses are assumed (free memory below the DSP image).
for area, load in (('PASUBTOC', 0x103d0000), ('PAPUBKEYS', 0x103e8000)):
    image = open(glob.glob(out + '/core/' + area + '@*.bin')[0], 'rb').read()
    table += struct.pack('<5I12s', 0x200 + len(body), len(image), 0, 0, load, area.encode())
    body += image + bytes(-len(image) % 0x10)
open(out + '/images.bin', 'wb').write(table.ljust(0x200, b'\xff') + body)
PY
fi
# The flash contents. The phone writes to it: delete flash.img, secure.key and clock.txt to start again as a new phone.
[ -f "$OUT/flash.img" ] || python3 -I "$HERE/tools/make-flash.py" "$FW" "$OUT/flash.img"
# secure.key is the random key of this virtual phone; what the phone stores with it is in flash.img, so delete them together. clock.txt is its clock.
[ -z "${AUDIO:-}" ] || set -- -audiodev "$AUDIO,id=snd" "$@"
[ -z "${CARD:-}" ] || set -- -drive "if=none,id=card,format=raw,file=$CARD" "$@"
exec "$QEMU" -M "${MACHINE:-nokia-c5,secure-apps=on,secure-key=$OUT/secure.key,clock=$OUT/clock.txt${AUDIO:+,audiodev=snd}}" -kernel "$OUT/rom.bin" -initrd "$OUT/images.bin" -nographic -serial none -monitor none \
  -drive if=none,id=flash,format=raw,file="$OUT/flash.img" -d unimp,guest_errors -D "$OUT/qemu.log" "$@"
