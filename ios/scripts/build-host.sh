#!/bin/bash
# Build the engine for this computer (Linux or macOS), to test it: OUT/libNokiaEngine, OUT/libNokiaJIT, on arm64 also OUT/libNokiaTCTI,
# and the test program OUT/engine_test.     ios/scripts/build-host.sh OUT [QEMU tree made by prepare-qemu.sh]
# Needs ninja, glib, flex, bison, python3-venv.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$1"; OUT=$(cd "$1" && pwd); QEMU=${2:-$OUT/qemu}
source "$HERE/ios/scripts/engine-options.sh"
[ -d "$QEMU" ] || "$HERE/ios/scripts/prepare-qemu.sh" "$QEMU"
if [ "$(uname)" = Darwin ]; then
  EXT=dylib; NAME='-install_name @rpath/libNokiaEngine.dylib'; DL=
else
  EXT=so; NAME=; DL='-ldl -lpthread'
fi
# QEMU's configure needs a Python with distlib
[ -x "$OUT/python/bin/python3" ] || { ${PYTHON:-python3} -m venv "$OUT/python"; "$OUT/python/bin/pip" -q install distlib; }
kinds=JIT
case $(uname -m) in arm64|aarch64) kinds="JIT TCTI"; export CC=clang CXX=clang++;; esac     # gcc has no naked functions for arm64
for kind in $kinds; do
  mkdir -p "$OUT/$kind"; cd "$OUT/$kind"
  more=(); [ $kind = JIT ] || more=(--enable-tcg-threaded-interpreter)
  [ -f build.ninja ] || "$QEMU/configure" --python="$OUT/python/bin/python3" "${ENGINE_OPTIONS[@]}" ${more[@]+"${more[@]}"} > configure.txt 2>&1 || { tail -40 configure.txt; exit 1; }
  if [ $kind = TCTI ]; then     # clang needs 5 GB for some of these files
    ninja -j1 $(ninja -t targets all | grep -o "tcg/libtcg_system.*_gadgets.c.o" | sort -u) > gadgets.txt 2>&1 || { tail -40 gadgets.txt; exit 1; }
  fi
  ninja ${JOBS:+-j$JOBS} libqemu-arm-softmmu.$EXT > ninja.txt 2>&1 || { grep -A12 "error:\|FAILED" ninja.txt | head -60; exit 1; }
  cp libqemu-arm-softmmu.$EXT "$OUT/libNokia$kind.$EXT"
  if [ $EXT = dylib ]; then     # the names that nokia_engine.c looks for on Apple systems, with NOKIA_ENGINE_DIR=OUT
    mkdir -p "$OUT/Nokia$kind.framework" && ln -sf "../libNokia$kind.dylib" "$OUT/Nokia$kind.framework/Nokia$kind"
  fi
done
cc -O2 -Wall -shared -fPIC -fvisibility=hidden $NAME -o "$OUT/libNokiaEngine.$EXT" "$HERE/ios/Engine/nokia_engine.c" $DL
cc -O2 -Wall -I"$HERE/ios/Engine" -o "$OUT/engine_test" "$HERE/ios/Engine/test/engine_test.c" -L"$OUT" -lNokiaEngine -Wl,-rpath,"$OUT" -lm
ls -la "$OUT"/libNokia* "$OUT/engine_test"
