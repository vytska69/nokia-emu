#!/bin/bash
# Compare the Swift memory card with tools/make-card.py, byte for byte, with the clock of the Python tool fixed.
#   ios/Import/Tests/compare-card.sh nokia-import WORK_DIR FILE.sis...
set -euo pipefail
REPO=$(cd "$(dirname "$0")/../../.." && pwd)
TOOL=$1 WORK=$2; shift 2
export SOURCE_DATE_EPOCH=1700000001
py() {
  python3 -I - "$REPO/tools/make-card.py" "$@" >/dev/null <<'PY'
import runpy, sys, time
real, fixed = time.localtime, 1700000001
time.time, time.localtime = lambda: fixed, lambda *a: real(fixed)
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name='__main__')
PY
}
mkdir -p "$WORK"; rm -f "$WORK/py.img" "$WORK/swift.img"
check() { cmp "$WORK/py.img" "$WORK/swift.img" && echo "same: $1"; }
py "$WORK/py.img"; "$TOOL" card "$WORK/swift.img" >/dev/null; check "empty card"
for f; do py "$WORK/py.img" "$f"; "$TOOL" card "$WORK/swift.img" "$f" >/dev/null; check "added $(basename "$f")"; done
py "$WORK/py.img" "$1"; "$TOOL" card "$WORK/swift.img" "$1"; check "replaced $(basename "$1")"
du -k "$WORK/swift.img"; rm -f "$WORK/py.img" "$WORK/swift.img"
