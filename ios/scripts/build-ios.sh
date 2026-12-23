#!/bin/bash
# Build the engine for iPhones on a Mac: NokiaEngine, NokiaJIT and NokiaTCTI .framework (arm64, iOS 15 and later), not signed.
#   ios/scripts/build-ios.sh OUT           -> OUT/Frameworks/*.framework
# Needs Xcode and: brew install meson ninja pkgconf glib. How UTM builds QEMU for iOS was the model (scripts/build_dependencies.sh of
# github.com/utmapp/UTM, Apache-2.0).
set -euo pipefail
HERE=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$1"; OUT=$(cd "$1" && pwd)
MIN=${IOS_MIN:-15.0}
GLIB=2.83.0; GLIB_SUM=a07d9e1a57a4279c5ece71c26dc44eea12bd518ea9ff695d53e722997032b614
UCONTEXT=9b1d8f01a6e99166f9808c79966abe10786de8b6
source "$HERE/ios/scripts/engine-options.sh"
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CLANG=$(xcrun --sdk iphoneos --find clang)
tool() { xcrun --sdk iphoneos --find "$1"; }
FLAGS="-target arm64-apple-ios$MIN -isysroot $SDK"
DEPS=$OUT/deps
mkdir -p "$DEPS" "$OUT/src"
run() { "$@" > "$OUT/step.log" 2>&1 || { echo "failed: $*"; grep -E -A8 "error:|ERROR|FAILED" "$OUT/step.log" | head -80; tail -30 "$OUT/step.log"; exit 1; }; }

# ---- glib with libffi, pcre2 and a stand-in for libintl, everything in one static library ----
if [ ! -f "$DEPS/lib/pkgconfig/glib-2.0.pc" ]; then
  cd "$OUT/src"
  [ -f glib.tar.xz ] || curl -sSfL --retry 5 --retry-all-errors -o glib.tar.xz "https://download.gnome.org/sources/glib/${GLIB%.*}/glib-$GLIB.tar.xz"
  [ "$(shasum -a 256 glib.tar.xz | cut -d' ' -f1)" = $GLIB_SUM ] || { echo "glib: wrong checksum" >&2; exit 1; }
  rm -rf glib-$GLIB glib-build; tar xf glib.tar.xz
  quoted=$(printf "'%s'," $FLAGS)
  # pipe2 and dup3 are declared by new SDKs but missing on older iPhones; meson's check does not notice (from UTM)
  cat > cross.txt <<X
[binaries]
c = ['$CLANG']
cpp = ['$CLANG++']
objc = ['$CLANG']
ar = ['$(tool ar)']
nm = ['$(tool nm)']
ranlib = ['$(tool ranlib)']
strip = ['$(tool strip)']
pkg-config = ['false']
[built-in options]
c_args = [$quoted '-O2']
cpp_args = [$quoted '-O2']
objc_args = [$quoted '-O2']
c_link_args = [$quoted]
cpp_link_args = [$quoted]
objc_link_args = [$quoted]
[properties]
needs_exe_wrapper = true
has_function_pipe2 = false
has_function_dup3 = false
[host_machine]
system = 'ios'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
X
  run meson setup glib-build glib-$GLIB --cross-file cross.txt --prefix "$DEPS" --libdir lib --default-library static --buildtype release \
    --wrap-mode forcefallback -Dtests=false -Dinstalled_tests=false -Dintrospection=disabled -Dnls=disabled -Dglib_debug=disabled \
    -Dxattr=false -Ddtrace=disabled -Dsysprof=disabled -Dman-pages=disabled -Ddocumentation=false
  run meson compile -C glib-build
  run meson install -C glib-build
  cd "$DEPS/lib"
  merge=(libglib-2.0.a)
  for lib in libpcre2-8.a libintl.a libffi.a; do [ ! -f $lib ] || merge+=("$lib"); done
  echo "in libglib-2.0.a: ${merge[*]}"
  libtool -static -o all.a "${merge[@]}" 2>/dev/null
  mv all.a libglib-2.0.a
fi
export PKG_CONFIG_LIBDIR=$DEPS/lib/pkgconfig PKG_CONFIG_PATH=
export PKG_CONFIG; PKG_CONFIG=$(command -v pkg-config)

# ---- QEMU, two times ----
[ -d "$OUT/qemu" ] || { "$HERE/ios/scripts/prepare-qemu.sh" "$OUT/qemu.new"; mv "$OUT/qemu.new" "$OUT/qemu"; }
if [ ! -d "$OUT/qemu/subprojects/libucontext" ]; then
  git clone -q https://github.com/utmapp/libucontext.git "$OUT/ucontext.new"
  git -C "$OUT/ucontext.new" checkout -q $UCONTEXT
  mv "$OUT/ucontext.new" "$OUT/qemu/subprojects/libucontext"
fi
# QEMU's configure needs a Python with distlib
[ -x "$OUT/python/bin/python3" ] || { ${PYTHON:-python3} -m venv "$OUT/python"; "$OUT/python/bin/pip" -q install distlib; }
mkdir -p "$OUT/Frameworks"
framework() {      # NAME BINARY
  local d=$OUT/Frameworks/$1.framework
  rm -rf "$d"; mkdir -p "$d"
  cp "$2" "$d/$1"
  install_name_tool -id "@rpath/$1.framework/$1" "$d/$1" 2>/dev/null
  "$(tool strip)" -x "$d/$1"
  cat > "$d/Info.plist" <<X
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleExecutable</key><string>$1</string>
<key>CFBundleIdentifier</key><string>lt.nokiaemu.$1</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleName</key><string>$1</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
<key>MinimumOSVersion</key><string>$MIN</string>
</dict></plist>
X
}
for kind in JIT TCTI; do
  mkdir -p "$OUT/$kind"; cd "$OUT/$kind"
  more=(); [ $kind = JIT ] || more=(--enable-tcg-threaded-interpreter)
  if [ ! -f build.ninja ]; then
    CC="$CLANG $FLAGS" CXX="$CLANG++ $FLAGS" OBJCC="$CLANG $FLAGS" AR=$(tool ar) NM=$(tool nm) RANLIB=$(tool ranlib) STRIP=$(tool strip) \
      run "$OUT/qemu/configure" --cross-prefix= --cpu=aarch64 --host-cc=cc --python="$OUT/python/bin/python3" "${ENGINE_OPTIONS[@]}" ${more[@]+"${more[@]}"} \
      --extra-cflags=-Werror=unguarded-availability-new --enable-ucontext --with-coroutine=libucontext --disable-cocoa --disable-coreaudio --extra-ldflags="-framework CoreFoundation -framework Foundation -liconv"
  fi
  run ninja ${JOBS:+-j$JOBS} libqemu-arm-softmmu.dylib
  framework Nokia$kind libqemu-arm-softmmu.dylib
done
"$CLANG" $FLAGS -O2 -Wall -dynamiclib -fvisibility=hidden -install_name @rpath/NokiaEngine.framework/NokiaEngine \
  -o "$OUT/NokiaEngine.dylib" "$HERE/ios/Engine/nokia_engine.c"
framework NokiaEngine "$OUT/NokiaEngine.dylib"
mkdir -p "$OUT/Frameworks/NokiaEngine.framework/Headers" "$OUT/Frameworks/NokiaEngine.framework/Modules"
cp "$HERE/ios/Engine/nokia_engine.h" "$OUT/Frameworks/NokiaEngine.framework/Headers/"
printf 'framework module NokiaEngine {\n  header "nokia_engine.h"\n  export *\n}\n' > "$OUT/Frameworks/NokiaEngine.framework/Modules/module.modulemap"
# what a wrong build would show: another platform, a foreign library, a missing export
for kind in Engine JIT TCTI; do
  b=$OUT/Frameworks/Nokia$kind.framework/Nokia$kind
  ls -la "$b"; xcrun vtool -show-build "$b" | grep -E "platform|minos|sdk"
  otool -L "$b" | tail -n +2
  ! otool -L "$b" | tail -n +3 | grep -vE "/usr/lib/|/System/Library/" || { echo "$b needs a foreign library" >&2; exit 1; }
done
nm -gU "$OUT/Frameworks/NokiaJIT.framework/NokiaJIT" "$OUT/Frameworks/NokiaTCTI.framework/NokiaTCTI"
