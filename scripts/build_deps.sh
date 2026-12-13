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
#
# -----------------------------------------------------------------------------
# !! IMPORTANT !!
# This build uses aggressive big-core tuning:
#
#     -mcpu=cortex-x925
#
# The produced .a archives contain ARMv9.2 code (SVE2 etc.) that WILL crash
# with SIGILL if executed on Cortex-A720 / A7xx little cores. The runtime
# MUST pin every thread that touches these libraries to the performance-core
# cluster of the target SoC (e.g. CPUs 4-7 on Dimensity 9400: X925 + 3x X4).
# Do NOT distribute binaries built from this prefix without enforcing CPU
# affinity at runtime.
# -----------------------------------------------------------------------------

set -Eeuo pipefail

# -----------------------------------------------------------------------------
# Pinned source versions and SHA-256 hashes
# -----------------------------------------------------------------------------
NDK_VERSION="${NDK_VERSION:-30.0.16248370}"
FDK_AAC_VERSION="3.0.0"
FDK_AAC_SHA256="70b95857b958fb8f794489307a87845dde4cc1fcea060f3f29f40e4b2fe16c82"
OPUS_VERSION="1.6.1"
OPUS_SHA256="6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1"
LAME_VERSION="3.100"
LAME_SHA256="ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e"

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

# -----------------------------------------------------------------------------
# Sanity check: does this Clang recognize -mcpu=cortex-x925 ?
# Fails fast before we download anything.
# -----------------------------------------------------------------------------
TARGET_MCPU="cortex-x925"

echo '==> Checking that Clang accepts -mcpu='"${TARGET_MCPU}"
if ! printf 'int main(void){return 0;}\n' \
    | "${CC}" -x c -c -o /dev/null -mcpu="${TARGET_MCPU}" - 2>/tmp/mcpu_probe.err; then
    echo "ERROR: ${CC} does not accept -mcpu=${TARGET_MCPU}." >&2
    echo '--- compiler stderr ---' >&2
    cat /tmp/mcpu_probe.err >&2 || true
    echo '--- clang version ---' >&2
    "${CC}" --version >&2 || true
    echo 'You may need a newer NDK, or lower TARGET_MCPU to cortex-x4 / cortex-a720.' >&2
    rm -f /tmp/mcpu_probe.err
    exit 1
fi
rm -f /tmp/mcpu_probe.err
echo '    [OK] -mcpu='"${TARGET_MCPU}"' is supported'

# =============================================================================
# Helpers
# =============================================================================
log() {
    printf '\n==> %s\n' "$*" >&2
}

sha256_of() {
    sha256sum "$1" | awk '{print $1}'
}

fetch() {
    # fetch <url> <sha256> <output_file>
    local url="$1" sha="$2" out="$3"
    local name
    name="$(basename "$out")"

    # --- reuse cached archive if checksum matches ---
    if [[ -f "$out" ]]; then
        local cached
        cached="$(sha256_of "$out")"
        if [[ "$cached" == "$sha" ]]; then
            log "Using cached ${name}"
            return 0
        fi
        log "Cached archive has wrong checksum, re-downloading: ${name}"
        rm -f "$out"
    fi

    # --- download ---
    log "Downloading ${name}"
    echo "    URL: ${url}"
    mkdir -p "$(dirname "$out")"
    curl -fL --retry 3 --retry-delay 5 -o "${out}.part" "$url"
    mv "${out}.part" "$out"

    # --- verify ---
    local actual
    actual="$(sha256_of "$out")"

    log "SHA256 of ${name}"
    echo "    expected: ${sha}" >&2
    echo "    actual:   ${actual}" >&2

    if [[ "$actual" != "$sha" ]]; then
        echo "ERROR: SHA256 mismatch for ${name}" >&2
        echo "  If the download is known-good, update the pinned *_SHA256" >&2
        echo "  variable in scripts/build_deps.sh to the 'actual' value above." >&2
        exit 1
    fi

    echo "    [OK]" >&2
}

unpack() {
    # unpack <archive> <dest_dir>; tarball contains a single top-level dir
    local archive="$1" dest="$2"
    local name
    name="$(basename "$archive" .tar.gz)"
    local target="${dest}/${name}"

    rm -rf "$target"
    mkdir -p "$dest"
    log "Extracting $(basename "$archive") -> ${dest}"
    tar -xzf "$archive" -C "$dest"
}

# -----------------------------------------------------------------------------
# Common autotools flags for every library.
#
# The flags below are the "big-core only" configuration:
#   -O3                                 aggressive optimisation
#   -mcpu=cortex-x925                   ARMv9.2 features + X925/X4 scheduling
#   -fPIC                               required because these .a go into a .so
#
# Reminder: the produced objects MUST only ever run on X925/X4 cores.
# -----------------------------------------------------------------------------
COMMON_CONFIGURE_FLAGS=(
    --host="${TARGET_TRIPLE}"
    --prefix="${PREFIX}"
    --enable-static
    --disable-shared
    CC="${CC}"
    CXX="${CXX}"
    AR="${AR}"
    RANLIB="${RANLIB}"
    NM="${NM}"
    STRIP="${STRIP}"
    CFLAGS="-fPIC -O3 -DANDROID -mcpu=${TARGET_MCPU}"
    CXXFLAGS="-fPIC -O3 -DANDROID -mcpu=${TARGET_MCPU}"
)

# -----------------------------------------------------------------------------
# libfdk-aac / libfdk-xhe-aac
# -----------------------------------------------------------------------------
build_fdk_aac() {
    local src="${SOURCE_DIR}/fdk-aac-${FDK_AAC_VERSION}"
    local build="${BUILD_DIR}/fdk-aac"

    log "Building fdk-aac ${FDK_AAC_VERSION}"

    if [[ ! -x "${src}/configure" ]]; then
        log "fdk-aac: no pre-generated ./configure, running autoreconf"
        ( cd "$src" && autoreconf -fiv )
    fi

    rm -rf "$build"; mkdir -p "$build"
    (
        cd "$build"
        "${src}/configure" "${COMMON_CONFIGURE_FLAGS[@]}"
        make -j"${BUILD_JOBS}"
        make install
    )
}

# -----------------------------------------------------------------------------
# libopus
# -----------------------------------------------------------------------------
build_opus() {
    local src="${SOURCE_DIR}/opus-${OPUS_VERSION}"
    local build="${BUILD_DIR}/opus"

    log "Building opus ${OPUS_VERSION}"

    rm -rf "$build"; mkdir -p "$build"
    (
        cd "$build"
        "${src}/configure" \
            "${COMMON_CONFIGURE_FLAGS[@]}" \
            --disable-doc \
            --disable-extra-programs
        make -j"${BUILD_JOBS}"
        make install
    )
}

# -----------------------------------------------------------------------------
# libmp3lame
# -----------------------------------------------------------------------------
build_lame() {
    local src="${SOURCE_DIR}/lame-${LAME_VERSION}"
    local build="${BUILD_DIR}/lame"

    log "Building lame ${LAME_VERSION}"

    rm -rf "$build"; mkdir -p "$build"
    (
        cd "$build"
        "${src}/configure" \
            "${COMMON_CONFIGURE_FLAGS[@]}" \
            --disable-frontend \
            --disable-decoder
        make -j"${BUILD_JOBS}"
        make install
    )
}

# -----------------------------------------------------------------------------
# Verification
# -----------------------------------------------------------------------------
verify_installed() {
    local missing=0
    log "Verifying installed static archives under ${PREFIX}/lib"

    for lib in libfdk-aac.a libfdk-xhe-aac.a libopus.a libmp3lame.a; do
        if [[ -s "${PREFIX}/lib/${lib}" ]]; then
            printf '    [OK]   %s\n' "${lib}" >&2
        else
            printf '    [FAIL] %s\n' "${lib}" >&2
            missing=1
        fi
    done

    if (( missing )); then
        echo "ERROR: One or more static archives are missing." >&2
        echo "--- ${PREFIX} contents ---" >&2
        find "${PREFIX}" -type f -printf '%P\n' 2>/dev/null | sort >&2 || true
        exit 1
    fi

    # -------------------------------------------------------------------------
    # Confirm that we really built for the target core by inspecting one object.
    # NOTE: do not use a RETURN trap that references a `local` var here --
    # RETURN fires after the function frame is gone, so `set -u` will abort.
    # -------------------------------------------------------------------------
    log "Sanity-checking one object in libfdk-aac.a"

    local tmpdir
    tmpdir="$(mktemp -d)"

    (
        cd "${tmpdir}" || exit 1
        "${AR}" x "${PREFIX}/lib/libfdk-aac.a"

        local first_obj
        first_obj="$(find . -name '*.o' | head -n1 || true)"
        if [[ -n "${first_obj}" ]]; then
            echo "    Object: $(basename "${first_obj}")"

            # Try ARM/AArch64 build attributes first.
            if ! "${READELF}" -A "${first_obj}" 2>/dev/null \
                    | grep -iE 'Tag_CPU|CPU_arch' >&2; then
                # Fall back to the ELF header (Machine/Flags), which is always present.
                echo "    (no build-attribute tag reported; showing ELF header)" >&2
                "${READELF}" -h "${first_obj}" 2>/dev/null \
                    | grep -E 'Machine|Flags|Class' >&2 || true
            fi
        else
            echo "    (no .o found inside archive?)" >&2
        fi
    )

    rm -rf "${tmpdir}"

    log "All static libraries present in ${PREFIX}"
    echo "    NOTE: These archives are Cortex-X925/X4-only. Runtime MUST pin" >&2
    echo "          worker threads to the performance-core cluster." >&2
}

# =============================================================================
# Main
# =============================================================================
main() {
    mkdir -p "${DOWNLOAD_DIR}" "${SOURCE_DIR}" "${BUILD_DIR}" "${PREFIX}"

    # ---- Download ----
    fetch "${FDK_AAC_URL}" "${FDK_AAC_SHA256}" "${DOWNLOAD_DIR}/fdk-aac-${FDK_AAC_VERSION}.tar.gz"
    fetch "${OPUS_URL}"    "${OPUS_SHA256}"    "${DOWNLOAD_DIR}/opus-${OPUS_VERSION}.tar.gz"
    fetch "${LAME_URL}"    "${LAME_SHA256}"    "${DOWNLOAD_DIR}/lame-${LAME_VERSION}.tar.gz"

    # ---- Extract ----
    unpack "${DOWNLOAD_DIR}/fdk-aac-${FDK_AAC_VERSION}.tar.gz" "${SOURCE_DIR}"
    unpack "${DOWNLOAD_DIR}/opus-${OPUS_VERSION}.tar.gz"       "${SOURCE_DIR}"
    unpack "${DOWNLOAD_DIR}/lame-${LAME_VERSION}.tar.gz"       "${SOURCE_DIR}"

    # ---- Build & install ----
    build_fdk_aac
    build_opus
    build_lame

    # ---- Sanity check ----
    verify_installed
}

main "$@"
