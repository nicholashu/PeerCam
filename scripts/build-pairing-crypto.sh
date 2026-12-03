#!/bin/bash
# Builds the vendored BoringSSL static libcrypto used by PeerCam pairing.
#
# Produces a universal (arm64 + x86_64) libcrypto.a under Vendor/BoringSSL.
# Assembly is disabled because the universal build mixes slices; libcrypto's C
# fallbacks cover every path PeerCam uses (SPAKE2, HKDF, SHA-256, AES-GCM).
#
# Usage: scripts/build-pairing-crypto.sh [--clean]
#
# Requires: cmake, clang from Xcode, make. No network access: the source tree is
# already checked out at the pinned revision recorded in Vendor/BoringSSL/PIN.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR_DIR="${REPO_ROOT}/Vendor/BoringSSL"
SOURCE_DIR="${VENDOR_DIR}/boringssl-src"
OUTPUT_DIR="${VENDOR_DIR}/lib"
BUILD_ROOT="${REPO_ROOT}/build/boringssl"

CMAKE="${CMAKE:-/opt/homebrew/bin/cmake}"
DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

if [[ ! -d "${SOURCE_DIR}" ]]; then
  echo "error: vendored BoringSSL source missing at ${SOURCE_DIR}" >&2
  exit 1
fi

if [[ "${1:-}" == "--clean" ]]; then
  rm -rf "${BUILD_ROOT}"
fi

mkdir -p "${OUTPUT_DIR}" "${BUILD_ROOT}"

CLANG="$(xcrun -f clang)"
CLANGXX="$(xcrun -f clang++)"

# Configure and build one architecture slice. OPENSSL_NO_ASM keeps the two
# slices buildable from the same source without per-arch assembly variants.
build_slice() {
  local arch="$1"
  local build_dir="${BUILD_ROOT}/${arch}"

  "${CMAKE}" -S "${SOURCE_DIR}" -B "${build_dir}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="${arch}" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET}" \
    -DOPENSSL_NO_ASM=ON \
    -DCMAKE_C_COMPILER="${CLANG}" \
    -DCMAKE_CXX_COMPILER="${CLANGXX}" \
    -DGO_EXECUTABLE= \
    >/dev/null

  "${CMAKE}" --build "${build_dir}" --target crypto -j "${JOBS}"
}

for arch in arm64 x86_64; do
  echo "==> building libcrypto for ${arch}"
  build_slice "${arch}"
done

echo "==> creating universal libcrypto.a"
lipo -create \
  "${BUILD_ROOT}/arm64/libcrypto.a" \
  "${BUILD_ROOT}/x86_64/libcrypto.a" \
  -output "${OUTPUT_DIR}/libcrypto.a"

lipo -info "${OUTPUT_DIR}/libcrypto.a"

# Mirror the public BoringSSL headers consumed by the Swift C shim, which
# includes <openssl/*>. Keeping a copy here means the workspace builds without
# re-reading the upstream checkout.
rm -rf "${VENDOR_DIR}/include"
mkdir -p "${VENDOR_DIR}/include"
cp -R "${SOURCE_DIR}/include/openssl" "${VENDOR_DIR}/include/openssl"

echo "==> done: ${OUTPUT_DIR}/libcrypto.a"
