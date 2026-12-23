# QEMU's configure options for the engine: only the phone. Sourced by the build scripts.
ENGINE_OPTIONS=(--target-list=arm-softmmu --without-default-features --without-default-devices --with-devices-arm=nokia
  --enable-tcg --enable-fdt=internal --enable-shared-lib --disable-plugins --disable-werror --disable-docs --disable-tools --disable-debug-info
  -Db_staticpic=true --extra-cflags=-Dexit=nokia_exit)
