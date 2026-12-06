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

MIN_TOTAL_SWIFT_TESTS=65
MIN_CORE_UI_E2E_TESTS=7
MIN_UPDATER_E2E_TESTS=4
MIN_LAUNCH_SYNC_TESTS=6

SMOKE_PID=""
CAP_PID=""
SMOKE_HOME=""
DEMO_HOME=""
XCTEST_LOG=""
SMOKE_LOG=""
CAP_LOG=""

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
  [[ -n "${XCTEST_LOG}" && -f "${XCTEST_LOG}" ]] && rm -f "${XCTEST_LOG}"
  [[ -n "${SMOKE_LOG}" && -f "${SMOKE_LOG}" ]] && rm -f "${SMOKE_LOG}"
  [[ -n "${CAP_LOG}" && -f "${CAP_LOG}" ]] && rm -f "${CAP_LOG}"
  return 0
}
trap cleanup EXIT

echo "============================================================"
echo "AetherMail Zero-Bug Release Gate v2"
echo "============================================================"

echo "============================================================"
echo "[1/9] Running Rust workspace non-perf unit & integration tests"
echo "============================================================"
cargo test --manifest-path "${CORE_DIR}/Cargo.toml" --workspace -- --skip perf_100k

echo "============================================================"
echo "[2/9] Running Rust 100k SQLite & Tantivy release benchmarks"
echo "============================================================"
cargo test --manifest-path "${CORE_DIR}/Cargo.toml" --release -p aethermail-storage --test perf_100k_sqlite -- --include-ignored --nocapture
cargo test --manifest-path "${CORE_DIR}/Cargo.toml" --release -p aethermail-search --test perf_100k -- --include-ignored --nocapture

echo "============================================================"
echo "[3/9] Building Rust core static library & verifying FFI ABI"
echo "============================================================"
"${ROOT_DIR}/scripts/build_rust.sh" --release

echo "============================================================"
echo "[4/9] Generating Xcode project & running full Swift XCTest suite"
echo "============================================================"
XCTEST_LOG="$(mktemp /tmp/aethermail-xctest.XXXXXX.log)"
(
  cd "${APP_DIR}"
  xcodegen generate
  xcodebuild test \
    -project AetherMail.xcodeproj \
    -scheme AetherMail \
    -destination 'platform=macOS,arch=arm64' \
    CODE_SIGNING_ALLOWED=NO 2>&1 | tee "${XCTEST_LOG}"
)

echo "============================================================"
echo "[5/9] Verifying Swift Unit, CoreUI E2E, Updater E2E & Launch/Sync counts"
echo "============================================================"
python3 - "${XCTEST_LOG}" "${MIN_TOTAL_SWIFT_TESTS}" "${MIN_CORE_UI_E2E_TESTS}" "${MIN_UPDATER_E2E_TESTS}" "${MIN_LAUNCH_SYNC_TESTS}" <<'PY'
import re
import sys

log_path, min_total_s, min_core_s, min_upd_s, min_launch_s = sys.argv[1:6]
min_total = int(min_total_s)
min_core = int(min_core_s)
min_upd = int(min_upd_s)
min_launch = int(min_launch_s)

with open(log_path, "r", encoding="utf-8", errors="replace") as f:
    text = f.read()

pattern = re.compile(
    r"Test Suite '([^']+)' (passed|failed) at .*?\n\s*Executed (\d+) tests?, with (\d+) failures? \((\d+) unexpected\)",
    re.MULTILINE,
)

suites = {}
for name, status, executed, failures, unexpected in pattern.findall(text):
    suites[name] = {
        "status": status,
        "executed": int(executed),
        "failures": int(failures),
        "unexpected": int(unexpected),
    }

required = [
    ("AetherMailTests.xctest", min_total),
    ("CoreUIEndToEndTests", min_core),
    ("UpdaterEndToEndTests", min_upd),
    ("LaunchAndScheduledSyncTests", min_launch),
]

errors = []
for suite_name, min_count in required:
    info = suites.get(suite_name)
    if info is None:
        errors.append(f"Missing test suite summary for '{suite_name}'")
        continue
    print(
        f"  Suite {suite_name}: status={info['status']}, "
        f"executed={info['executed']} (min={min_count}), "
        f"failures={info['failures']}, unexpected={info['unexpected']}"
    )
    if info["status"] != "passed":
        errors.append(f"Suite '{suite_name}' did not pass (status={info['status']})")
    if info["failures"] != 0 or info["unexpected"] != 0:
        errors.append(f"Suite '{suite_name}' reported failures={info['failures']}, unexpected={info['unexpected']}")
    if info["executed"] < min_count:
        errors.append(f"Suite '{suite_name}' executed {info['executed']} tests, below minimum {min_count}")

if errors:
    for err in errors:
        print(f"ERROR: {err}", file=sys.stderr)
    sys.exit(1)
PY

echo "============================================================"
echo "[6/9] Building Release arm64 application bundle"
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
echo "[7/9] Verifying Info.plist release contract"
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
echo "[8/9] Isolated real-mode cold-launch smoke & idle check"
echo "============================================================"
SMOKE_HOME="$(mktemp -d /tmp/aethermail-smoke-home.XXXXXX)"
SMOKE_LOG="$(mktemp /tmp/aethermail-smoke.XXXXXX.log)"
CFFIXED_USER_HOME="${SMOKE_HOME}" HOME="${SMOKE_HOME}" "${APP_BIN}" --data-dir "${SMOKE_HOME}/data" >"${SMOKE_LOG}" 2>&1 &
SMOKE_PID=$!

sleep 3
if ! kill -0 "${SMOKE_PID}" 2>/dev/null; then
  echo "ERROR: Real-mode cold launch exited prematurely!" >&2
  cat "${SMOKE_LOG}" >&2 || true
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
echo "[9/9] Isolated Demo idle RSS & UI capture verification"
echo "============================================================"
DEMO_HOME="$(mktemp -d /tmp/aethermail-demo-home.XXXXXX)"
CAP_LOG="$(mktemp /tmp/aethermail-cap.XXXXXX.log)"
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
CFFIXED_USER_HOME="${DEMO_HOME}" HOME="${DEMO_HOME}" "${APP_BIN}" --seed-demo --data-dir "${DEMO_HOME}/data" --capture-ui "${SHOT_DIR}" >"${CAP_LOG}" 2>&1 &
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
  cat "${CAP_LOG}" >&2 || true
  exit 1
fi
echo "  Demo UI capture peak RSS (with offscreen Retina rasterization) = ${PEAK_RSS_KB} KB"

REQUIRED_SHOTS=(
  "shot_01_inbox.png"
  "shot_02_search.png"
  "shot_03_rules.png"
  "shot_04_add_account.png"
  "shot_05_updater.png"
  "shot_06_long_mail.png"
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

echo "============================================================"
echo "RELEASE GATE v2 PASSED: v${BUNDLE_VERSION} (Build ${BUILD_NUMBER})"
echo "============================================================"
