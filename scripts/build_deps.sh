#!/usr/bin/env bash
# Build the static third-party audio libraries required by FFmpeg n9.1
# Target: Android arm64-v8a (AArch64), using Android NDK r30 on Linux x86_64.
#
# Built libraries:
#   libfdk-aac.a
#   libfdk-xhe-aac.a
#   libopus.a
#   libmp3lame.a
#
# The resulting prefix also contains the headers and pkg-config files needed
# by FFmpeg's configure script. No JNI or final .so is built here.

set -Eeuo pipefail

# -----------------------------------------------------------------------------
# Pinned source versions and SHA-256 hashes
# -----------------------------------------------------------------------------
NDK_VERSION="${NDK_VERSION:-30.0.16248370}"
FDK_AAC_VERSION="3.0.0"
FDK_AAC_SHA256="70b95857b958fb8f794489307a87845dde4cc1fcea060f3f29f40e4b2fe16c82"
OPUS_VERSION="1.6.1"
OPUS_SHA256="6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1"
LAME_VERSION="4.1"
LAME_SHA256="9e429838b6f7d222c1c8b13aba22adf51a3dbb5e85ef835a1a9dc3d17967bb11"

FDK_AAC_URL="https://downloads.sourceforge.net/opencore-amr/fdk-aac-${FDK_AAC_VERSION}.tar.gz"
OPUS_URL="https://downloads.xiph.org/releases/opus/opus-${OPUS_VERSION}.tar.gz"
LAME_URL="https://downloads.sourceforge.net/project/lame/lame/${LAME_VERSION}/lame-${LAME_VERSION}.tar.gz"

# -----------------------------------------------------------------------------
# Paths and target configuration
# -----------------------------------------------------------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

WORK_DIR="${WORK_DIR:-${PROJECT_ROOT}/work/android-arm64-v8a}"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-${WORK_DIR}/downloads}"
SOURCE_DIR="${SOURCE_DIR:-${WORK_DIR}/sources}"
BUILD_DIR="${BUILD_DIR:-${WORK_DIR}/build}"
PREFIX="${PREFIX:-${PROJECT_ROOT}/prebuilt/android-arm64-v8a}"

ANDROID_NDK_ROOT="${ANDROID_NDK_ROOT:-${ANDROID_NDK_HOME:-}}"
ANDROID_API_LEVEL="${ANDROID_API_LEVEL:-24}"
BUILD_JOBS="${BUILD_JOBS:-$(nproc)}"

TARGET_TRIPLE="aarch64-linux-android"

if [[ -z "${ANDROID_NDK_ROOT}" ]]; then
    echo "ERROR: Set ANDROID_NDK_ROOT (or ANDROID_NDK_HOME) to the Android NDK r30 directory." >&2
    exit 1
fi

ANDROID_NDK_ROOT="$(cd -- "${ANDROID_NDK_ROOT}" && pwd)"
TOOLCHAIN="${ANDROID_NDK_ROOT}/toolchains/llvm/prebuilt/linux-x86_64"
CMAKE_TOOLCHAIN_FILE="${ANDROID_NDK_ROOT}/build/cmake/android.toolchain.cmake"

if [[ ! -f "${ANDROID_NDK_ROOT}/source.properties" ]]; then
    echo "ERROR: Invalid NDK path: ${ANDROID_NDK_ROOT}" >&2
    exit 1
fi

INSTALLED_NDK_VERSION="$(sed -n 's/^Pkg.Revision = //p' "${ANDROID_NDK_ROOT}/source.properties" | head -n1)"
if [[ "${INSTALLED_NDK_VERSION}" != "${NDK_VERSION}" ]]; then
    echo "ERROR: Expected Android NDK ${NDK_VERSION}, found '${INSTALLED_NDK_VERSION:-unknown}'." >&2
    echo "Set NDK_VERSION explicitly only if you intentionally change the pinned toolchain." >&2
    exit 1
fi

if ! [[ "${ANDROID_API_LEVEL}" =~ ^[0-9]+$ ]] || (( ANDROID_API_LEVEL < 21 )); then
    echo "ERROR: ANDROID_API_LEVEL must be an integer >= 21 for arm64-v8a." >&2
    exit 1
fi

CC="${TOOLCHAIN}/bin/${TARGET_TRIPLE}${ANDROID_API_LEVEL}-clang"
CXX="${TOOLCHAIN}/bin/${TARGET_TRIPLE}${ANDROID_API_LEVEL}-clang++"
AR="${TOOLCHAIN}/bin/llvm-ar"
RANLIB="${TOOLCHAIN}/bin/llvm-ranlib"
NM="${TOOLCHAIN}/bin/llvm-nm"
STRIP="${TOOLCHAIN}/bin/llvm-strip"
READELF="${TOOLCHAIN}/bin/llvm-readelf"

for tool in cmake ninja pkg-config curl tar sha256sum make; do
    command -v "${tool}" >/dev/null 2>&1 || {
        echo "ERROR: Required host tool not found: ${tool}" >&2
        exit 1
    }
done

for tool in "${CC}" "${CXX}" "${AR}" "${RANLIB}" "${NM}" "${STRIP}" "${READELF}"; do
    [[ -x "${tool}" ]] || {
        echo "ERROR: Required NDK tool not found: ${tool}" >&2
        exit 1
    }
done
