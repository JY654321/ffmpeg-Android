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

mkdir -p "${DOWNLOAD_DIR}" "${SOURCE_DIR}" "${BUILD_DIR}" "${PREFIX}"

# Keep pkg-config isolated from host libraries. Do NOT set
# PKG_CONFIG_SYSROOT_DIR here: the installed .pc files intentionally point to
# the host-side staging prefix, while their libraries/headers are Android ARM64.
export PKG_CONFIG="$(command -v pkg-config)"
export PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig"
export PKG_CONFIG_LIBDIR="${PREFIX}/lib/pkgconfig"
export PKG_CONFIG_ALLOW_CROSS=1
unset PKG_CONFIG_SYSROOT_DIR || true

export CC CXX AR RANLIB NM STRIP
ANDROID_CFLAGS="${ANDROID_CFLAGS:--O3}"
ANDROID_CXXFLAGS="${ANDROID_CXXFLAGS:--O3}"
export CFLAGS="${ANDROID_CFLAGS} -fPIC"
export CXXFLAGS="${ANDROID_CXXFLAGS} -fPIC"
export LDFLAGS="${LDFLAGS:-}"

HOST_CC="$(command -v cc || command -v gcc)"
BUILD_TRIPLE="$("${HOST_CC}" -dumpmachine)"

log() {
    printf '\n[%s] %s\n' "$(date -u '+%H:%M:%S')" "$*" >&2
}

fetch_source() {
    local name="$1"
    local url="$2"
    local expected_sha="$3"
    local archive="${DOWNLOAD_DIR}/${name}.tar.gz"
    local source_path="${SOURCE_DIR}/${name}"

    if [[ ! -f "${archive}" ]]; then
        log "Downloading ${name}"
        curl --fail --location --retry 4 --retry-delay 2 \
            --connect-timeout 30 --output "${archive}.part" "${url}"
        mv "${archive}.part" "${archive}"
    fi

    log "Verifying ${name} SHA-256"
    printf '%s  %s\n' "${expected_sha}" "${archive}" | sha256sum --check --status || {
        rm -f "${archive}"
        echo "ERROR: SHA-256 mismatch for ${name}; removed the bad archive." >&2
        exit 1
    }

    rm -rf "${source_path}"
    mkdir -p "${source_path}"
    tar --extract --gzip --file "${archive}" \
        --directory "${source_path}" --strip-components=1

    printf '%s\n' "${source_path}"
}

cmake_android_args() {
    # Emits a reusable argument list through the global CMAKE_ANDROID_ARGS array.
    CMAKE_ANDROID_ARGS=(
        -G Ninja
        "-DCMAKE_TOOLCHAIN_FILE=${CMAKE_TOOLCHAIN_FILE}"
        "-DANDROID_ABI=arm64-v8a"
        "-DANDROID_PLATFORM=android-${ANDROID_API_LEVEL}"
        -DANDROID_STL=c++_static
        -DCMAKE_BUILD_TYPE=Release
        "-DCMAKE_INSTALL_PREFIX=${PREFIX}"
        -DCMAKE_INSTALL_LIBDIR=lib
        -DCMAKE_INSTALL_INCLUDEDIR=include
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON
        "-DCMAKE_C_FLAGS_RELEASE=${ANDROID_CFLAGS} -fPIC -DNDEBUG"
        "-DCMAKE_CXX_FLAGS_RELEASE=${ANDROID_CXXFLAGS} -fPIC -DNDEBUG"
        -DBUILD_SHARED_LIBS=OFF
    )
}

build_fdk_aac() {
    local src
    src="$(fetch_source "fdk-aac-${FDK_AAC_VERSION}" "${FDK_AAC_URL}" "${FDK_AAC_SHA256}")"
    local build="${BUILD_DIR}/fdk-aac"

    log "Configuring FDK-AAC ${FDK_AAC_VERSION} (AAC + xHE-AAC)"
    cmake_android_args
    cmake -S "${src}" -B "${build}" "${CMAKE_ANDROID_ARGS[@]}" \
        -DBUILD_PROGRAMS=OFF \
        -DFDK_AAC_INSTALL_CMAKE_CONFIG_MODULE=OFF \
        -DFDK_AAC_INSTALL_PKGCONFIG_MODULE=ON

    log "Building and installing FDK-AAC"
    cmake --build "${build}" --parallel "${BUILD_JOBS}"
    cmake --install "${build}"
}

build_opus() {
    local src
    src="$(fetch_source "opus-${OPUS_VERSION}" "${OPUS_URL}" "${OPUS_SHA256}")"
    local build="${BUILD_DIR}/opus"

    log "Configuring libopus ${OPUS_VERSION}"
    cmake_android_args
    cmake -S "${src}" -B "${build}" "${CMAKE_ANDROID_ARGS[@]}" \
        -DOPUS_BUILD_SHARED_LIBRARY=OFF \
        -DOPUS_BUILD_TESTING=OFF \
        -DOPUS_BUILD_PROGRAMS=OFF \
        -DOPUS_CUSTOM_MODES=OFF \
        -DOPUS_DRED=OFF \
        -DOPUS_OSCE=OFF \
        -DOPUS_INSTALL_PKG_CONFIG_MODULE=ON \
        -DOPUS_INSTALL_CMAKE_CONFIG_MODULE=OFF

    log "Building and installing libopus"
    cmake --build "${build}" --parallel "${BUILD_JOBS}"
    cmake --install "${build}"
}

build_lame() {
    local src
    src="$(fetch_source "lame-${LAME_VERSION}" "${LAME_URL}" "${LAME_SHA256}")"
    local build="${BUILD_DIR}/lame"
    mkdir -p "${build}"

    log "Configuring LAME ${LAME_VERSION}"
    (
        cd "${build}"
        CC="${CC}" \
        AR="${AR}" \
        RANLIB="${RANLIB}" \
        NM="${NM}" \
        STRIP="${STRIP}" \
        CFLAGS="${CFLAGS}" \
        CPPFLAGS="-I${PREFIX}/include" \
        LDFLAGS="-L${PREFIX}/lib" \
        "${src}/configure" \
            --build="${BUILD_TRIPLE}" \
            --host="${TARGET_TRIPLE}" \
            --prefix="${PREFIX}" \
            --libdir="${PREFIX}/lib" \
            --includedir="${PREFIX}/include" \
            --enable-static \
            --disable-shared \
            --enable-pic \
            --disable-frontend \
            --disable-decoder \
            --disable-gtktest \
            --disable-analyzer-hooks

        log "Building and installing LAME"
        make --jobs="${BUILD_JOBS}"
        make install
    )
}

require_file() {
    local path="$1"
    [[ -s "${path}" ]] || {
        echo "ERROR: Expected build output is missing: ${path}" >&2
        exit 1
    }
}

verify_archive_arch() {
    local archive="$1"
    local label="$2"
    local temp_dir member object candidate
    local -a members=()
    temp_dir="$(mktemp -d)"
    mapfile -t members < <("${AR}" t "${archive}")

    member=""
    for candidate in "${members[@]}"; do
        if [[ "${candidate}" == *.o ]]; then
            member="${candidate}"
            break
        fi
    done

    if [[ -z "${member}" ]]; then
        rm -rf "${temp_dir}"
        echo "ERROR: No object member found in ${archive}" >&2
        exit 1
    fi

    (cd "${temp_dir}" && "${AR}" x "${archive}" "${member}")
    object="${temp_dir}/${member##*/}"

    if ! "${READELF}" -h "${object}" | grep -q 'Machine:.*AArch64'; then
        rm -rf "${temp_dir}"
        echo "ERROR: ${label} does not contain an AArch64 object: ${archive}" >&2
        exit 1
    fi
    rm -rf "${temp_dir}"
    log "Verified AArch64 archive: ${label}"
}

verify_outputs() {
    log "Checking installed headers and static archives"
    require_file "${PREFIX}/include/fdk-aac/aacenc_lib.h"
    require_file "${PREFIX}/include/fdk-xhe-aac/xHEAACEnc.h"
    require_file "${PREFIX}/include/opus/opus_multistream.h"
    require_file "${PREFIX}/include/lame/lame.h"

    require_file "${PREFIX}/lib/libfdk-aac.a"
    require_file "${PREFIX}/lib/libfdk-xhe-aac.a"
    require_file "${PREFIX}/lib/libopus.a"
    require_file "${PREFIX}/lib/libmp3lame.a"

    require_file "${PREFIX}/lib/pkgconfig/fdk-aac.pc"
    require_file "${PREFIX}/lib/pkgconfig/fdk-xhe-aac.pc"
    require_file "${PREFIX}/lib/pkgconfig/opus.pc"

    log "Checking pkg-config metadata for the Android libraries"
    pkg-config --exists fdk-aac
    pkg-config --exists fdk-xhe-aac
    pkg-config --exists opus

    printf '  fdk-aac:     %s\n' "$(pkg-config --modversion fdk-aac)"
    printf '  fdk-xhe-aac: %s\n' "$(pkg-config --modversion fdk-xhe-aac)"
    printf '  opus:        %s\n' "$(pkg-config --modversion opus)"

    verify_archive_arch "${PREFIX}/lib/libfdk-aac.a" "libfdk-aac.a"
    verify_archive_arch "${PREFIX}/lib/libfdk-xhe-aac.a" "libfdk-xhe-aac.a"
    verify_archive_arch "${PREFIX}/lib/libopus.a" "libopus.a"
    verify_archive_arch "${PREFIX}/lib/libmp3lame.a" "libmp3lame.a"

    if find "${PREFIX}/lib" -maxdepth 1 -type f -name '*.so*' -print -quit | grep -q .; then
        echo "ERROR: A shared object was installed into ${PREFIX}/lib; expected static dependencies only." >&2
        exit 1
    fi

    log "All four Android ARM64 static dependencies built successfully"
    printf '\nPrefix: %s\n' "${PREFIX}"
    printf 'Target: %s (API %s)\n' "${TARGET_TRIPLE}" "${ANDROID_API_LEVEL}"
}

main() {
    log "Android third-party dependency build"
    printf 'NDK:     %s (%s)\n' "${ANDROID_NDK_ROOT}" "${INSTALLED_NDK_VERSION}"
    printf 'ABI:     arm64-v8a\n'
    printf 'API:     %s\n' "${ANDROID_API_LEVEL}"
    printf 'Prefix:  %s\n' "${PREFIX}"
    printf 'Jobs:    %s\n' "${BUILD_JOBS}"

    build_fdk_aac
    build_opus
    build_lame
    verify_outputs
}

main "$@"
