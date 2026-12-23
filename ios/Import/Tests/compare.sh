#!/bin/bash
# Compare the Swift import with the Python tools, byte for byte, on the user's own firmware.
#   ios/Import/Tests/compare.sh nokia-import WORK_DIR FIRMWARE_DIR SOURCE...
# The reference is what scripts/run-c5.sh itself makes from FIRMWARE_DIR (with "true" in place of QEMU, in a copy under WORK_DIR). Each
# SOURCE (that folder, one above it, a .zip or .rar of it) must give the same rom.bin, images.bin and flash.img.
set -euo pipefail
TIMEFORMAT='%R s, processor %U + %S s'
REPO=$(cd "$(dirname "$0")/../../.." && pwd)
TOOL=$1 WORK=$2 FW=$3; shift 3
rm -rf "$WORK/ref"; mkdir -p "$WORK/ref"
cp -r "$REPO/scripts" "$REPO/tools" "$WORK/ref/"
QEMU=true "$WORK/ref/scripts/run-c5.sh" "$FW" >/dev/null
REF=$WORK/ref/build/$(basename "$(cd "$FW" && pwd)")
for SOURCE; do
  rm -rf "$WORK/out"
  time "$TOOL" prepare "$WORK/out" "$SOURCE"
  for f in rom.bin images.bin flash.img; do
    cmp "$REF/$f" "$WORK/out/$f"
    echo "same: $f $(sha256sum < "$WORK/out/$f" | cut -c1-16)"
  done
done
rm -rf "$WORK/ref" "$WORK/out"
