#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles libzregex (9 static + 5 dynamic targets, ReleaseFast) + SDK + header
# and packs ALL targets into ONE unified archive: dist/v<VERSION>/libzregex-v<VERSION>.tar.gz

VERSION="$(grep '\.version' build.zig.zon | sed -E 's/.*"([^"]+)".*/\1/')"
TAG="v${VERSION}"
DIST_DIR="dist/${TAG}"

STATIC_TARGETS=(
  "x86_64-linux-musl"
  "aarch64-linux-musl"
  "riscv64-linux-musl"
  "aarch64-macos"
  "x86_64-macos"
  "x86_64-freebsd"
  "aarch64-freebsd"
)

DYNAMIC_TARGETS=(
  "x86_64-linux-gnu"
  "aarch64-linux-gnu"
  "riscv64-linux-gnu"
)

WINDOWS_TARGETS=(
  "x86_64-windows-gnu"
  "aarch64-windows-gnu"
)

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
STAGE="${DIST_DIR}/stage"
mkdir -p "${STAGE}/lib" "${STAGE}/sdk" "${STAGE}/include"

echo "=== Building libzregex ${TAG} (9 static + 5 dynamic targets, ReleaseFast) ==="

for target in "${STATIC_TARGETS[@]}"; do
  echo "--> [${target}] Building libzregex.a..."
  PREFIX="${DIST_DIR}/p-${target}"
  rm -rf "${PREFIX}"
  zig build lib -Dlinkage=static -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"
  mkdir -p "${STAGE}/lib/${target}"
  cp -a "${PREFIX}/lib/libzregex.a" "${STAGE}/lib/${target}/"
  cp -a "${PREFIX}/sdk/zregex_sdk.zig" "${STAGE}/sdk/"
  cp -a "${PREFIX}/include/zregex.h" "${STAGE}/include/"
  rm -rf "${PREFIX}"
done

for target in "${DYNAMIC_TARGETS[@]}"; do
  echo "--> [${target}] Building libzregex.so..."
  PREFIX="${DIST_DIR}/p-${target}"
  rm -rf "${PREFIX}"
  zig build lib -Dlinkage=dynamic -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"
  mkdir -p "${STAGE}/lib/${target}"
  cp -a "${PREFIX}/lib"/libzregex.so* "${STAGE}/lib/${target}/"
  rm -rf "${PREFIX}"
done

for target in "${WINDOWS_TARGETS[@]}"; do
  echo "--> [${target}] Building static zregex.lib..."
  PREFIX="${DIST_DIR}/p-${target}-static"
  rm -rf "${PREFIX}"
  zig build lib -Dlinkage=static -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"
  mkdir -p "${STAGE}/lib/${target}"
  cp -a "${PREFIX}/lib"/*zregex* "${STAGE}/lib/${target}/"
  rm -rf "${PREFIX}"

  echo "--> [${target}] Building dynamic zregex.dll..."
  PREFIX="${DIST_DIR}/p-${target}-dyn"
  rm -rf "${PREFIX}"
  zig build lib -Dlinkage=dynamic -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"
  mkdir -p "${STAGE}/lib/${target}-shared"
  [ -d "${PREFIX}/bin" ] && cp -a "${PREFIX}/bin"/*zregex* "${STAGE}/lib/${target}-shared/" || true
  [ -d "${PREFIX}/lib" ] && cp -a "${PREFIX}/lib"/*zregex* "${STAGE}/lib/${target}-shared/" || true
  rm -rf "${PREFIX}"
done

ARCHIVE="libzregex-${TAG}.tar.gz"
tar -czf "${DIST_DIR}/${ARCHIVE}" -C "${STAGE}" lib sdk include
rm -rf "${STAGE}"

(cd "${DIST_DIR}" && sha256sum "${ARCHIVE}" > SHA256SUMS.txt && cat SHA256SUMS.txt)
echo "OK: ${DIST_DIR}/${ARCHIVE} ($(du -h "${DIST_DIR}/${ARCHIVE}" | awk '{print $1}'))"
