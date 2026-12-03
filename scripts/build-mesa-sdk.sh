#!/usr/bin/env bash
# build-mesa-sdk.sh -- build the Horizon Mesa SDK zip on Linux, in Docker.
#
#   ./scripts/build-mesa-sdk.sh
#
# Result: dist/mesa-<ver>-switch-unified-horizon-sdk.zip -- the zip the
# Makefile wants installed into devkitPro's portlibs before `make`.
#
# Upstream (danfromtico/mesa-switch) only scripts this for MSYS2 on Windows.
# This clones it at a pinned commit and runs the same build in a container
# (scripts/Dockerfile.mesa + scripts/mesa-sdk-entry.sh).
#
# Environment:
#   MESA_REF    mesa-switch commit to build. Pinned, because upstream moves
#               daily and the wrapper was checked against this one.
#   MESA_REPO   clone URL
#   MESA_WORK   where the checkout and build directories live (several GB)
#   JOBS        parallel jobs inside the container (default: all cores).
#               With 8 GB of RAM or less, use JOBS=2: the C++ and Rust
#               compile units here can each take over a gigabyte.
#   DOCKER_BUILD_ARGS / DOCKER_RUN_ARGS
#               extra arguments for `docker build` / `docker run`, e.g.
#               "--network host" plus proxy settings behind a proxy
#
# x86_64 Linux only. devkitpro/devkita64 is an x86_64 image.
#
# STATUS: written against upstream's scripts but NOT yet run end to end. The
# toolchain is upstream's Docker.rust and the meson options are copied from
# build-unified.sh, so a failure is most likely in the Linux-specific glue
# (wrapper paths, PATH, the removed devkitPro Mesa headers).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MESA_REPO="${MESA_REPO:-https://github.com/danfromtico/mesa-switch.git}"
# Mesa 26.3.1 -- "nvk: merge libvulkan.a with the cross-file archiver",
# 2026-12-02.
MESA_REF="${MESA_REF:-4a04094393d9e0521cf30c377086e339767c3a0f}"
# Outside the repo: the checkout plus build directories run to several GB.
MESA_WORK="${MESA_WORK:-${XDG_CACHE_HOME:-$HOME/.cache}/sts2nx-mesa}"
OUT="$ROOT/dist"
IMAGE=sts2nx-mesa

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

command -v docker >/dev/null || die "docker not found"
command -v git    >/dev/null || die "git not found"
[ "$(uname -m)" = x86_64 ] || die "x86_64 only: the devkitPro image is x86_64."

# ---------------------------------------------------------------- source --
SRC="$MESA_WORK/mesa-switch"
if [ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)" != "$MESA_REF" ]; then
  say "fetching mesa-switch @ ${MESA_REF:0:12}"
  mkdir -p "$SRC"
  git -C "$SRC" init -q
  git -C "$SRC" remote remove origin 2>/dev/null || true
  git -C "$SRC" remote add origin "$MESA_REPO"
  # One commit, no history: a full Mesa clone is ~233k commits.
  git -C "$SRC" fetch -q --depth 1 origin "$MESA_REF"
  git -C "$SRC" checkout -q --force --detach FETCH_HEAD
fi
echo "  $(git -C "$SRC" log -1 --format='%h %cd %s' --date=short)"
echo "  Mesa $(cat "$SRC/VERSION")"

# ----------------------------------------------------------------- image --
say "toolchain image (first run: ~2 GB download, 15-30 min)"
docker build ${DOCKER_BUILD_ARGS:-} -f "$ROOT/scripts/Dockerfile.mesa" -t "$IMAGE" "$ROOT/scripts"

# ----------------------------------------------------------------- build --
say "building (an hour or more on a laptop)"
mkdir -p "$OUT"
docker run --rm ${DOCKER_RUN_ARGS:-} \
  -v "$SRC:/project" -v "$OUT:/out" \
  -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
  ${JOBS:+-e JOBS="$JOBS"} \
  "$IMAGE"

ls -la "$OUT"/mesa-*-switch-unified-horizon-sdk.zip
