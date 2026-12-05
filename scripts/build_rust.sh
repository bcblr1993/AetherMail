#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_DIR="${ROOT_DIR}/core"
VENDOR_DIR="${ROOT_DIR}/app/Vendor"
TARGET_TRIPLE="aarch64-apple-darwin"
PROFILE="release"

for arg in "$@"; do
  case "${arg}" in
    --debug)
      PROFILE="debug"
      ;;
    --release)
      PROFILE="release"
      ;;
    *)
      echo "Unknown argument: ${arg}" >&2
      echo "Usage: $0 [--debug|--release]" >&2
      exit 1
      ;;
  esac
done

echo "[build_rust] Checking workspace disk space..."
df -h "${ROOT_DIR}"

CARGO_FLAGS=(--manifest-path "${CORE_DIR}/Cargo.toml" -p aethermail-ffi --target "${TARGET_TRIPLE}")
if [[ "${PROFILE}" == "release" ]]; then
  CARGO_FLAGS+=(--release)
fi

echo "[build_rust] Building aethermail-ffi (${TARGET_TRIPLE}, ${PROFILE})..."
cargo build "${CARGO_FLAGS[@]}"

LIB_SRC="${CORE_DIR}/target/${TARGET_TRIPLE}/${PROFILE}/libaethermail_core.a"
LIB_DST="${VENDOR_DIR}/libaethermail_core.a"

if [[ ! -f "${LIB_SRC}" ]]; then
  echo "[build_rust] ERROR: expected static library not found at ${LIB_SRC}" >&2
  exit 1
fi

mkdir -p "${VENDOR_DIR}"
cp -f "${LIB_SRC}" "${LIB_DST}"

echo "[build_rust] Verifying exported C ABI symbols in ${LIB_DST}..."
REQUIRED_SYMBOLS=(
  "_aether_create"
  "_aether_destroy"
  "_aether_invoke"
  "_aether_poll_events"
  "_aether_wait_events"
  "_aether_free_string"
)

NM_OUTPUT="$(nm -gU "${LIB_DST}" 2>/dev/null || true)"
for sym in "${REQUIRED_SYMBOLS[@]}"; do
  if ! grep -qE "[[:space:]]${sym}\$" <<< "${NM_OUTPUT}"; then
    echo "[build_rust] ERROR: missing required exported symbol: ${sym}" >&2
    exit 1
  fi
done

echo "[build_rust] Success: ${LIB_DST} ($(du -h "${LIB_DST}" | awk '{print $1}'))"
