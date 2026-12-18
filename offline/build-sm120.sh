#!/usr/bin/env bash
# Offline Linux CUDA source build of Strata (`strata` + GPU `strata-vision`)
# targeting NVIDIA Blackwell (sm_120 / RTX 5090) by default.
#
# Zero network access, zero FetchContent, zero setup.py / strata_control / auto-updater.
# Mirrors upstream tools/packaging/build_cuda_linux.sh release flags while targeting
# a single CUDA architecture and native host CPU (configurable via env vars).
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
CUDA_ARCHS="${CUDA_ARCHS:-120}"
PORTABLE="${PORTABLE:-0}"
BUILD_VISION="${BUILD_VISION:-1}"
BUILD_DIR="${BUILD_DIR:-$REPO_ROOT/build-sm120}"
VISION_BUILD_DIR="${VISION_BUILD_DIR:-$REPO_ROOT/build-vision-sm120}"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/dist/sm120}"
JOBS="${JOBS:-$(nproc)}"

for tool in cmake ninja nvcc; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: required build tool not found on PATH: $tool" >&2
    exit 1
  fi
done

CUDA_VER="$(nvcc --version | sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1)"
if [[ -z "$CUDA_VER" ]]; then
  echo "error: could not parse CUDA version from nvcc --version" >&2
  exit 1
fi

PORTABLE_FLAG="OFF"
if [[ "$PORTABLE" == "1" || "$PORTABLE" == "ON" ]]; then
  PORTABLE_FLAG="ON"
fi

# Build real SASS for every listed arch plus PTX virtual arch for the last arch.
REAL_ARCHS=""
LAST_ARCH=""
for arch in ${CUDA_ARCHS//[;,]/ }; do
  [[ -z "$arch" ]] && continue
  REAL_ARCHS="${REAL_ARCHS:+${REAL_ARCHS};}${arch}-real"
  LAST_ARCH="$arch"
done
if [[ -z "$REAL_ARCHS" ]]; then
  echo "error: CUDA_ARCHS is empty" >&2
  exit 1
fi
CMAKE_ARCH_ARG="${REAL_ARCHS};${LAST_ARCH}-virtual"

ENGINE_VER="$(sed -n 's/^[[:space:]]*project([^)]*VERSION[[:space:]]*\([0-9][0-9.]*\).*/\1/p' "$REPO_ROOT/engine/CMakeLists.txt" | head -n 1)"
GIT_REV="$(git -C "$REPO_ROOT" describe --tags --always --dirty 2>/dev/null || echo unknown)"

echo "[offline-build] repo:      $REPO_ROOT ($GIT_REV)"
echo "[offline-build] engine:    $ENGINE_VER"
echo "[offline-build] cuda:      $CUDA_VER (archs=$CMAKE_ARCH_ARG)"
echo "[offline-build] portable:  $PORTABLE_FLAG"
echo "[offline-build] vision:    $BUILD_VISION"
echo "[offline-build] out:       $OUT_DIR"

cmake -G Ninja \
  -S "$REPO_ROOT/engine" \
  -B "$BUILD_DIR" \
  -DCMAKE_BUILD_TYPE=Release \
  -DSTRATA_ENABLE_CUDA=ON \
  -DSTRATA_BUILD_TESTS=OFF \
  -DSTRATA_EXPERIMENTAL_SM60=OFF \
  -DSTRATA_NATIVE_EXPERTS=ON \
  -DSTRATA_PORTABLE="$PORTABLE_FLAG" \
  -DSTRATA_Q6K_EXPERTS=ON \
  -DSTRATA_BUILD_HY4_FLASH=ON \
  -DCMAKE_CUDA_ARCHITECTURES="$CMAKE_ARCH_ARG" \
  ${STRATA_CMAKE_EXTRA:-}

cmake --build "$BUILD_DIR" --target strata -j "$JOBS"

if [[ "$BUILD_VISION" == "1" ]]; then
  cmake -G Ninja \
    -S "$REPO_ROOT/terminal/tools/vision" \
    -B "$VISION_BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DSTRATA_VISION_CUDA=ON \
    -DSTRATA_PORTABLE="$PORTABLE_FLAG" \
    -DCMAKE_CUDA_ARCHITECTURES="$CMAKE_ARCH_ARG"

  cmake --build "$VISION_BUILD_DIR" --target strata-vision -j "$JOBS"
fi

mkdir -p "$OUT_DIR"
install -m 0755 "$BUILD_DIR/strata" "$OUT_DIR/strata"
if [[ "$BUILD_VISION" == "1" && -f "$VISION_BUILD_DIR/bin/strata-vision" ]]; then
  install -m 0755 "$VISION_BUILD_DIR/bin/strata-vision" "$OUT_DIR/strata-vision"
fi

VISION_BUILT=false
if [[ "$BUILD_VISION" == "1" && -f "$OUT_DIR/strata-vision" ]]; then
  VISION_BUILT=true
fi

cat > "$OUT_DIR/BUILD-INFO.json" <<EOF
{
  "engineVersion": "${ENGINE_VER}",
  "gitRev": "${GIT_REV}",
  "cudaVersion": "${CUDA_VER}",
  "cudaArchitectures": "${CMAKE_ARCH_ARG}",
  "portable": "${PORTABLE_FLAG}",
  "visionBuilt": ${VISION_BUILT},
  "builtAtUtc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF

# Also write upstream-compatible BUILD.json beside `strata` so serve/kqp_default.py,
# strata_control/vision_reader.py, and tools/strata_bench.py recognize the build metadata.
VISION_JSON=""
if [[ "$VISION_BUILT" == "true" ]]; then
  VISION_JSON=", \"vision_archs\": \"${CUDA_ARCHS}\""
fi
WINDOW_MAX_T="$(printf '%s\n' ${STRATA_CMAKE_EXTRA:-} | sed -n 's/^-DSTRATA_WINDOW_MAX_T\(:STRING\)\{0,1\}=\([0-9][0-9]*\)$/\2/p' | tail -n 1)"
WINDOW_JSON=""
if [[ -n "$WINDOW_MAX_T" ]]; then
  WINDOW_JSON=", \"verify_max_t\": ${WINDOW_MAX_T}"
fi
if command -v python3 >/dev/null 2>&1 && [[ -f "$REPO_ROOT/tools/packaging/kqp_fix.py" ]]; then
  KQP_FIX="$(python3 "$REPO_ROOT/tools/packaging/kqp_fix.py" cuda --repo "$REPO_ROOT" 2>/dev/null || true)"
  if [[ -n "$KQP_FIX" ]]; then
    WINDOW_JSON="${WINDOW_JSON}, \"kqp_fix\": ${KQP_FIX}"
  fi
fi
PORTABLE_BOOL="$( [[ "$PORTABLE_FLAG" == "ON" ]] && echo true || echo false )"
cat > "$OUT_DIR/BUILD.json" <<EOF
{"version": "${ENGINE_VER}", "source": "offline/build-sm120.sh", "archs": "${CUDA_ARCHS}", "cuda": "${CUDA_VER}", "portable": ${PORTABLE_BOOL}${VISION_JSON}${WINDOW_JSON}}
EOF

echo "[offline-build] done: $OUT_DIR"
ls -lh "$OUT_DIR"
