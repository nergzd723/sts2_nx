#!/usr/bin/env bash
# mesa-sdk-entry.sh -- runs INSIDE the Dockerfile.mesa image.
#
# Mounts:
#   /project   a mesa-switch checkout (scripts/build-mesa-sdk.sh clones it)
#   /out       where the SDK zip is written
#
# Builds the same thing as upstream's build-unified.sh -- same meson options,
# same required-file check, same deterministic packager -- with the Linux
# cross file instead of the MSYS2 one.

set -euo pipefail

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

SRC=/project
OUT=/out
[ -f "$SRC/meson.build" ] && [ -f "$SRC/switch_cross_file.txt" ] \
  || die "mount a mesa-switch checkout at $SRC"
mkdir -p "$OUT"

cd "$SRC"
# The checkout belongs to the host user; git refuses it to root by default.
git config --global --add safe.directory "$SRC"

# Everything this container writes into the checkout (build directories,
# meson's downloaded subprojects) is root-owned. Hand it back on the way out,
# success or not, so the host user can rebuild or delete it without sudo.
if [ -n "${HOST_UID:-}" ]; then
  trap 'chown -R "${HOST_UID}:${HOST_GID:-$HOST_UID}" "$SRC" 2>/dev/null || true' EXIT
fi

VERSION="$(cat VERSION)"
SDK_BASENAME="${SDK_BASENAME:-mesa-${VERSION}-switch-unified-horizon-sdk}"
STAGE=/tmp/mesa-stage
SDK_DIR="$STAGE/opt/devkitpro/portlibs/switch"
JOBS="${JOBS:-$(nproc)}"

export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(git show -s --format=%ct HEAD)}"
export ZERO_AR_DATE=1 LC_ALL=C TZ=UTC

# --------------------------------------------------------------- wrappers --
# The cross file names these by absolute path. The rustc wrapper turns
# MESA_SWITCH_RUST_TARGET into --target for Switch code; bindgen's injects a
# C11-atomics shim and the devkitA64/libnx include paths.
mkdir -p /usr/local/libexec
install -m755 bindgen-switch-wrapper.sh /usr/local/libexec/bindgen
install -m755 rustc-switch-wrapper.sh   /usr/local/libexec/rustc
install -m644 bindgen-atomic-shim.h     /usr/local/libexec/bindgen-atomic-shim.h
export MESA_SWITCH_RUST_TARGET=aarch64-unknown-linux-gnu

# ------------------------------------------------------ host build tools --
# mesa_clc and vtn_bindgen2 run on the BUILD machine during the cross build
# (NVK's precompiled OpenCL kernels). Built once; reused on later runs.
NATIVE=builddir-native
if [ ! -x "$NATIVE/src/compiler/clc/mesa_clc" ] || \
   [ ! -x "$NATIVE/src/compiler/spirv/vtn_bindgen2" ]; then
  say "host tools (mesa_clc, vtn_bindgen2)"
  rm -rf "$NATIVE"
  meson setup "$NATIVE" \
    -Dvulkan-drivers= -Dgallium-drivers= -Dshader-cache=disabled -Dplatforms= \
    -Dglx=disabled -Degl=disabled -Dopengl=false -Dgles1=disabled -Dgles2=disabled \
    -Dtools=[] -Dllvm=enabled -Dmesa-clc=enabled -Dprecomp-compiler=enabled \
    -Dinstall-mesa-clc=true
  ninja -C "$NATIVE" -j"$JOBS" src/compiler/clc/mesa_clc src/compiler/spirv/vtn_bindgen2
fi

# Only these two directories go on PATH. Putting /usr/local/libexec there
# too (as build-switch.sh does) would hand the rustc WRAPPER to meson's
# native Rust compiler, and with MESA_SWITCH_RUST_TARGET set it would build
# the proc-macro crates for aarch64 -- which the host then cannot load.
export PATH="$SRC/$NATIVE/src/compiler/clc:$SRC/$NATIVE/src/compiler/spirv:$PATH"

# ---------------------------------------------------------- cross build --
say "configure (unified: NVK + nouveau/zink GL, GLES1/2/3, EGL)"
BUILD=builddir-unified-linux
rm -rf "$BUILD"
# Options copied from build-unified.sh. Keep them in step with it: the zip
# this produces is meant to be the same SDK, built on a different host.
meson setup "$BUILD" \
  --cross-file switch_cross_file.txt \
  --default-library=static \
  --prefix=/opt/devkitpro/portlibs/switch \
  --libdir=lib \
  --buildtype=release \
  -Doptimization=2 \
  -Db_lto=false \
  -Db_ndebug=true \
  -Dvulkan-drivers=nouveau \
  -Dgallium-drivers=nouveau,zink \
  -Dgallium-rusticl=false \
  -Dplatforms=switch \
  -Degl-native-platform=switch \
  -Dglx=disabled \
  -Degl=enabled \
  -Dopengl=true \
  -Dgles1=enabled \
  -Dgles2=enabled \
  -Dvideo-codecs= \
  -Dshader-cache=enabled \
  -Dxmlconfig=enabled \
  -Dexpat=enabled \
  -Dtools=[] \
  -Dllvm=disabled \
  -Dshared-glapi=disabled \
  -Dshared-llvm=disabled \
  -Dmesa-clc=system \
  -Dprecomp-compiler=system \
  -Dcpp_rtti=false \
  -Dbuild-tests=false \
  -Dnvk-build-id="$(git rev-parse HEAD)"

say "build (-j$JOBS)"
ninja -C "$BUILD" -j"$JOBS"

# --------------------------------------------------------------- stage --
say "stage"
rm -rf "$STAGE"
meson install -C "$BUILD" --destdir "$STAGE" >/dev/null

# Relocatable .pc files, exactly as build-unified.sh does.
for pc in "$SDK_DIR"/lib/pkgconfig/*.pc; do
  sed -i 's|^prefix=.*|prefix=${pcfiledir}/../..|' "$pc"
done

# build-unified.sh's own completeness list.
missing=0
for f in lib/libEGL.a lib/libGL.a lib/libGLESv1_CM.a lib/libGLESv2.a \
         lib/libglapi.a lib/libvulkan.a \
         lib/pkgconfig/egl.pc lib/pkgconfig/gl.pc lib/pkgconfig/glesv1_cm.pc \
         lib/pkgconfig/glesv2.pc lib/pkgconfig/glapi.pc lib/pkgconfig/vulkan.pc \
         lib/cmake/OpenGL/OpenGLConfig.cmake lib/cmake/Vulkan/VulkanConfig.cmake \
         include/EGL/egl.h include/EGL/eglext.h include/GL/gl.h \
         include/GL/glcorearb.h include/GLES2/gl2.h include/vulkan/vulkan.h \
         include/vulkan/vulkan_vi.h share/drirc.d/00-zink-defaults.conf; do
  [ -f "$SDK_DIR/$f" ] || { echo "  MISSING $f"; missing=1; }
done
[ "$missing" = 0 ] || die "the SDK is incomplete; see above"

# ------------------------------------------------------------- package --
say "package"
ZIP="$OUT/$SDK_BASENAME.zip"
python3 tools/package-switch-sdk.py --stage "$STAGE" --output "$ZIP" \
  --epoch "$SOURCE_DATE_EPOCH"

if [ -n "${HOST_UID:-}" ]; then
  chown "${HOST_UID}:${HOST_GID:-$HOST_UID}" "$ZIP"
fi

say "done"
ls -la "$ZIP"
echo "mesa-switch $(git rev-parse --short HEAD), Mesa $VERSION"
