#!/bin/bash
# Run the Nokia C5-00 firmware in QEMU.
#   scripts/run-c5.sh FIRMWARE_DIR [extra qemu args]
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
[ -f "$OUT/isasw.bin" ] || cp "$(ls "$OUT"/core/SOS\*ISASW@*.bin | head -1)" "$OUT/isasw.bin"
exec "$QEMU" -M nokia-c5 -kernel "$OUT/rom.bin" -initrd "$OUT/isasw.bin" -nographic -serial none -monitor none \
  -d unimp,guest_errors -D "$OUT/qemu.log" "$@"
