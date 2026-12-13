#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles libzregex.a + zregex_sdk.zig + zregex.h (7 POSIX targets)
# and libzregex.so + zregex_sdk.zig + zregex.h (3 Linux GNU targets).
#
# Usage:
#   cd ~/z-regex && bash scripts/build-release.sh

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

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

echo "=== Building libzregex ${TAG} (7 static .a + 3 Linux dynamic .so, ReleaseFast) ==="

BUILT_STATIC=()
FAILED_STATIC=()
BUILT_DYN=()
FAILED_DYN=()

for target in "${STATIC_TARGETS[@]}"; do
  echo "--> [${target}] Building libzregex.a + zregex_sdk.zig + zregex.h..."
  PREFIX="${DIST_DIR}/stage-a-${target}"
  if zig build lib -Dlinkage=static -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"; then
    ARCHIVE="${DIST_DIR}/libzregex-${target}.tar.gz"
    tar -czf "${ARCHIVE}" -C "${PREFIX}" \
      "lib/libzregex.a" \
      "sdk/zregex_sdk.zig" \
      "include/zregex.h"
    echo "    OK: ${ARCHIVE} ($(du -h "${ARCHIVE}" | awk '{print $1}'))"
    BUILT_STATIC+=("${target}")
  else
    echo "    FAIL (.a): ${target}"
    FAILED_STATIC+=("${target}")
  fi
  rm -rf "${PREFIX}"
done

for target in "${DYNAMIC_TARGETS[@]}"; do
  echo "--> [${target}] Building libzregex.so + zregex_sdk.zig + zregex.h..."
  PREFIX="${DIST_DIR}/stage-so-${target}"
  if zig build lib -Dlinkage=dynamic -Dtarget="${target}" -Doptimize=ReleaseFast --prefix "${PREFIX}"; then
    ARCHIVE="${DIST_DIR}/libzregex-${target}-shared.tar.gz"
    ARCHIVE_ABS="$(pwd)/${ARCHIVE}"
    (
      cd "${PREFIX}" && \
      tar -czf "${ARCHIVE_ABS}" lib/libzregex.so* sdk/zregex_sdk.zig include/zregex.h
    )
    echo "    OK: ${ARCHIVE} ($(du -h "${ARCHIVE}" | awk '{print $1}'))"
    BUILT_DYN+=("${target}")
  else
    echo "    FAIL (.so): ${target}"
    FAILED_DYN+=("${target}")
  fi
  rm -rf "${PREFIX}"
done

echo ""
echo "=== Generating SHA256SUMS.txt ==="
(
  cd "$DIST_DIR"
  sha256sum libzregex-*.tar.gz > SHA256SUMS.txt
)
cat "${DIST_DIR}/SHA256SUMS.txt"

echo ""
echo "Static  Built (${#BUILT_STATIC[@]}): ${BUILT_STATIC[*]}"
if [ "${#FAILED_STATIC[@]}" -gt 0 ]; then
  echo "Static  Failed (${#FAILED_STATIC[@]}): ${FAILED_STATIC[*]}"
fi
echo "Dynamic Built (${#BUILT_DYN[@]}): ${BUILT_DYN[*]}"
if [ "${#FAILED_DYN[@]}" -gt 0 ]; then
  echo "Dynamic Failed (${#FAILED_DYN[@]}): ${FAILED_DYN[*]}"
fi
