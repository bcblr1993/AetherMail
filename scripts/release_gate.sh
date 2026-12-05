#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_DIR="${ROOT_DIR}/core"
APP_DIR="${ROOT_DIR}/app"
DERIVED_DATA="${APP_DIR}/build/DerivedData"
APP_PATH="${DERIVED_DATA}/Build/Products/Release/AetherMail.app"
APP_BIN="${APP_PATH}/Contents/MacOS/AetherMail"
PLIST_PATH="${APP_PATH}/Contents/Info.plist"
EXPECTED_TEAM_ID="5984KQD4D7"

SMOKE_PID=""
CAP_PID=""
SMOKE_HOME=""
DEMO_HOME=""

cleanup() {
  if [[ -n "${SMOKE_PID}" ]] && kill -0 "${SMOKE_PID}" 2>/dev/null; then
    kill "${SMOKE_PID}" 2>/dev/null || true
    wait "${SMOKE_PID}" 2>/dev/null || true
  fi
  if [[ -n "${CAP_PID}" ]] && kill -0 "${CAP_PID}" 2>/dev/null; then
    kill "${CAP_PID}" 2>/dev/null || true
    wait "${CAP_PID}" 2>/dev/null || true
  fi
  [[ -n "${SMOKE_HOME}" && -d "${SMOKE_HOME}" ]] && rm -rf "${SMOKE_HOME}"
  [[ -n "${DEMO_HOME}" && -d "${DEMO_HOME}" ]] && rm -rf "${DEMO_HOME}"
  return 0
}
trap cleanup EXIT

echo "============================================================"
echo "[1/8] Running Rust workspace non-perf unit & integration tests"
echo "============================================================"
cargo test --manifest-path "${CORE_DIR}/Cargo.toml" --workspace -- --skip perf_100k

echo "============================================================"
echo "[2/8] Running Rust 100k SQLite & Tantivy release benchmarks"
echo "============================================================"
cargo test --manifest-path "${CORE_DIR}/Cargo.toml" --release -p aethermail-storage --test perf_100k_sqlite -- --include-ignored --nocapture
cargo test --manifest-path "${CORE_DIR}/Cargo.toml" --release -p aethermail-search --test perf_100k -- --include-ignored --nocapture

echo "============================================================"
echo "[3/8] Building Rust core static library & verifying FFI ABI"
echo "============================================================"
"${ROOT_DIR}/scripts/build_rust.sh" --release

echo "============================================================"
echo "[4/8] Generating Xcode project & running Swift XCTest suite"
echo "============================================================"
(
  cd "${APP_DIR}"
  xcodegen generate
  xcodebuild test \
    -project AetherMail.xcodeproj \
    -scheme AetherMail \
    -destination 'platform=macOS,arch=arm64' \
    CODE_SIGNING_ALLOWED=NO
)

echo "============================================================"
echo "[5/8] Building Release arm64 application bundle"
echo "============================================================"
(
  cd "${APP_DIR}"
  xcodebuild \
    -project AetherMail.xcodeproj \
    -scheme AetherMail \
    -configuration Release \
    -arch arm64 \
    -derivedDataPath "${DERIVED_DATA}" \
    CODE_SIGNING_ALLOWED=NO \
    build
)

if [[ ! -x "${APP_BIN}" ]]; then
  echo "ERROR: Built binary not found at ${APP_BIN}" >&2
  exit 1
fi

echo "============================================================"
echo "[6/8] Verifying Info.plist release contract"
echo "============================================================"
BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${PLIST_PATH}")"
BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${PLIST_PATH}")"
FEED_URL="$(/usr/libexec/PlistBuddy -c 'Print :AetherMailUpdateFeedURL' "${PLIST_PATH}")"
GITHUB_URL="$(/usr/libexec/PlistBuddy -c 'Print :AetherMailGitHubReleasesURL' "${PLIST_PATH}")"
TEAM_ID="$(/usr/libexec/PlistBuddy -c 'Print :AetherMailExpectedTeamID' "${PLIST_PATH}")"
CHANNEL="$(/usr/libexec/PlistBuddy -c 'Print :AetherMailUpdateChannel' "${PLIST_PATH}")"

echo "  CFBundleShortVersionString = ${BUNDLE_VERSION}"
echo "  CFBundleVersion            = ${BUILD_NUMBER}"
echo "  AetherMailUpdateFeedURL    = ${FEED_URL}"
echo "  AetherMailGitHubReleasesURL= ${GITHUB_URL}"
echo "  AetherMailExpectedTeamID   = ${TEAM_ID}"
echo "  AetherMailUpdateChannel    = ${CHANNEL}"

[[ -n "${BUNDLE_VERSION}" && -n "${BUILD_NUMBER}" ]]
[[ "${FEED_URL}" == https://* ]]
[[ "${GITHUB_URL}" == https://* ]]
[[ "${TEAM_ID}" == "${EXPECTED_TEAM_ID}" ]]
[[ "${CHANNEL}" == "stable" ]]

echo "============================================================"
echo "[7/8] Isolated real-mode cold-launch smoke & idle check"
echo "============================================================"
SMOKE_HOME="$(mktemp -d /tmp/aethermail-smoke-home.XXXXXX)"
CFFIXED_USER_HOME="${SMOKE_HOME}" HOME="${SMOKE_HOME}" "${APP_BIN}" --data-dir "${SMOKE_HOME}/data" >/tmp/aethermail_smoke.log 2>&1 &
SMOKE_PID=$!

sleep 3
if ! kill -0 "${SMOKE_PID}" 2>/dev/null; then
  echo "ERROR: Real-mode cold launch exited prematurely!" >&2
  cat /tmp/aethermail_smoke.log >&2 || true
  exit 1
fi

SMOKE_RSS_KB="$(ps -o rss= -p "${SMOKE_PID}" | tr -d ' ')"
SMOKE_CPU="$(ps -o %cpu= -p "${SMOKE_PID}" | tr -d ' ')"
echo "  Real-mode smoke PID=${SMOKE_PID}, RSS=${SMOKE_RSS_KB} KB, CPU=${SMOKE_CPU}%"
if (( SMOKE_RSS_KB >= 204800 )); then
  echo "ERROR: Real-mode RSS ${SMOKE_RSS_KB} KB exceeded 200 MB budget (204800 KB)" >&2
  exit 1
fi

kill "${SMOKE_PID}" 2>/dev/null || true
wait "${SMOKE_PID}" 2>/dev/null || true
SMOKE_PID=""
rm -rf "${SMOKE_HOME}"
SMOKE_HOME=""

echo "============================================================"
echo "[8/8] Isolated Demo idle RSS & UI capture verification"
echo "============================================================"
DEMO_HOME="$(mktemp -d /tmp/aethermail-demo-home.XXXXXX)"
CFFIXED_USER_HOME="${DEMO_HOME}" HOME="${DEMO_HOME}" "${APP_BIN}" --seed-demo --data-dir "${DEMO_HOME}/data" >/dev/null 2>&1 &
CAP_PID=$!
sleep 3
if ! kill -0 "${CAP_PID}" 2>/dev/null; then
  echo "ERROR: Demo idle launch exited prematurely!" >&2
  exit 1
fi
DEMO_IDLE_RSS_KB="$(ps -o rss= -p "${CAP_PID}" | tr -d ' ')"
DEMO_IDLE_CPU="$(ps -o %cpu= -p "${CAP_PID}" | tr -d ' ')"
echo "  Demo idle RSS = ${DEMO_IDLE_RSS_KB} KB, CPU = ${DEMO_IDLE_CPU}%"
if (( DEMO_IDLE_RSS_KB >= 204800 )); then
  echo "ERROR: Demo idle RSS ${DEMO_IDLE_RSS_KB} KB exceeded 200 MB budget (204800 KB)" >&2
  exit 1
fi
kill "${CAP_PID}" 2>/dev/null || true
wait "${CAP_PID}" 2>/dev/null || true
CAP_PID=""

SHOT_DIR="${APP_DIR}/build/screenshots-v${BUNDLE_VERSION}"
rm -rf "${SHOT_DIR}"
mkdir -p "${SHOT_DIR}"
CFFIXED_USER_HOME="${DEMO_HOME}" HOME="${DEMO_HOME}" "${APP_BIN}" --seed-demo --data-dir "${DEMO_HOME}/data" --capture-ui "${SHOT_DIR}" >/tmp/aethermail_cap.log 2>&1 &
CAP_PID=$!

PEAK_RSS_KB=0
DEADLINE=$(( $(date +%s) + 30 ))
while kill -0 "${CAP_PID}" 2>/dev/null; do
  CUR_RSS="$(ps -o rss= -p "${CAP_PID}" 2>/dev/null | tr -d ' ' || echo 0)"
  if [[ -n "${CUR_RSS}" && "${CUR_RSS}" =~ ^[0-9]+$ ]] && (( CUR_RSS > PEAK_RSS_KB )); then
    PEAK_RSS_KB="${CUR_RSS}"
  fi
  if (( $(date +%s) >= DEADLINE )); then
    echo "ERROR: Demo UI capture timed out after 30s" >&2
    exit 1
  fi
  sleep 0.3
done

wait "${CAP_PID}"
CAP_EXIT=$?
CAP_PID=""
rm -rf "${DEMO_HOME}"
DEMO_HOME=""

if [[ "${CAP_EXIT}" -ne 0 ]]; then
  echo "ERROR: Demo UI capture failed with exit code ${CAP_EXIT}" >&2
  cat /tmp/aethermail_cap.log >&2 || true
  exit 1
fi
echo "  Demo UI capture peak RSS (with offscreen Retina rasterization) = ${PEAK_RSS_KB} KB"

REQUIRED_SHOTS=(
  "shot_01_inbox.png"
  "shot_02_search.png"
  "shot_03_rules.png"
  "shot_04_add_account.png"
  "shot_05_updater.png"
)
for shot in "${REQUIRED_SHOTS[@]}"; do
  FILE="${SHOT_DIR}/${shot}"
  if [[ ! -s "${FILE}" ]]; then
    echo "ERROR: Missing or empty screenshot: ${FILE}" >&2
    exit 1
  fi
  SIZE_BYTES="$(wc -c < "${FILE}" | tr -d ' ')"
  if (( SIZE_BYTES < 10240 )); then
    echo "ERROR: Screenshot suspiciously small (${SIZE_BYTES} bytes): ${FILE}" >&2
    exit 1
  fi
  echo "  Verified ${shot} (${SIZE_BYTES} bytes)"
done

rm -f /tmp/aethermail_smoke.log /tmp/aethermail_cap.log
echo "============================================================"
echo "RELEASE GATE PASSED: v${BUNDLE_VERSION} (Build ${BUILD_NUMBER})"
echo "============================================================"
