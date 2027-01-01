#!/bin/bash
# Build a signed, source-consistent local product in a new directory.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
tool="$repo/scripts/project-tool"
network="$repo/scripts/network-check"
output=
core_bin=
library=
source_archive=
smoke=1
while (( $# )); do
  case "$1" in
    --output) output="${2:?Missing output directory}"; shift 2 ;;
    --core-bin) core_bin="${2:?Missing Geo data directory}"; shift 2 ;;
    --core-library) library="${2:?Missing core library}"; shift 2 ;;
    --source-archive) source_archive="${2:?Missing Xray source archive}"; shift 2 ;;
    --skip-smoke) smoke=0; shift ;;
    *) echo "Unexpected argument: $1" >&2; exit 2 ;;
  esac
done
[[ "$(uname -s)" == Darwin && -n "$output" && ! -e "$output" && -n "$core_bin" && -f "$core_bin/geoip.dat" && -f "$core_bin/geosite.dat" ]] || {
  echo "Use --output <new directory> --core-bin <pinned Geo inputs> on macOS" >&2; exit 1;
}
core_bin=$(cd "$core_bin" && pwd)
if [[ -n "$library" ]]; then library=$(cd "$(dirname "$library")" && pwd)/$(basename "$library"); fi
if [[ -n "$source_archive" ]]; then source_archive=$(cd "$(dirname "$source_archive")" && pwd)/$(basename "$source_archive"); fi
mkdir -p "$(dirname "$output")"
mkdir "$output"
output=$(cd "$output" && pwd)
cd "$repo"
export CORE_BIN_DIR="$core_bin" APP_VERSION="$(cat VERSION)"
export APP_BUILD="$APP_VERSION" NATIVE_SCRATCH_PATH="$output/native-build"
export SWIFTPM_MODULECACHE_OVERRIDE="$output/module-cache"
if [[ -z "${V2RAYM_PROJECT_TOOL_BIN:-}" || ! -x "${V2RAYM_PROJECT_TOOL_BIN:-}" ]]; then
  swift build --package-path scripts/ProjectTools -c release --product ProjectTool
  export V2RAYM_PROJECT_TOOL_BIN="$(swift build --package-path scripts/ProjectTools -c release --show-bin-path)/ProjectTool"
fi
"$tool" check-macos-product-boundaries
export V2RAYM_BOUNDARIES_CHECKED=1
"$tool" check-ddd-boundaries
"$tool" generate-helper-contract --check
snapshot="$output/source-snapshot.json"
app="$output/v2rayM.app"
"$tool" macos-build-manifest snapshot --output "$snapshot"
if [[ -z "$library" ]]; then
  xray_args=(--library --output "$output/xray-library")
  if [[ -z "$source_archive" ]]; then
    xray_version=$(plutil -extract xray.version raw "$repo/contracts/macos-build-inputs.json")
    xray_sha=$(plutil -extract xray.sourceSHA256 raw "$repo/contracts/macos-build-inputs.json")
    cached_archive="$repo/artifacts/inputs/xray-core-$xray_version.tar.gz"
    if [[ -f "$cached_archive" ]]; then
      actual_sha=$(shasum -a 256 < "$cached_archive")
      if [[ "${actual_sha%% *}" == "$xray_sha" ]]; then
        source_archive="$cached_archive"
      fi
    fi
  fi
  if [[ -n "$source_archive" ]]; then
    xray_args+=(--source-archive "$source_archive")
  fi
  scripts/build-macos-xray.sh "${xray_args[@]}"
  library="$output/xray-library/libV2rayMXray.dylib"
fi
scripts/package-macos-app.sh "$core_bin" "$app" "$snapshot" "$library"
smoke_status="not run"
passed=null skipped=null missing=null
if (( smoke )); then
  go_tool="${GO:-go}"
  if ! command -v "$go_tool" >/dev/null && [[ -x "$repo/artifacts/toolchains/go/bin/go" ]]; then
    go_tool="$repo/artifacts/toolchains/go/bin/go"
  fi
  loopback_bin="$output/loopback-check"
  "$go_tool" -C "$repo/scripts/loopback" build -o "$loopback_bin" .
  export V2RAYM_LOOPBACK_BIN="$loopback_bin"
  build=(swift build --disable-sandbox --package-path macos/Native --scratch-path "$NATIVE_SCRATCH_PATH" -c release)
  "${build[@]}" --product V2rayMCheck
  checker=$("${build[@]}" --show-bin-path)/V2rayMCheck
  tool_bin="$V2RAYM_PROJECT_TOOL_BIN"
  shipped="$app/Contents/Frameworks/libV2rayMXray.dylib"
  "$network" custom-pair "$tool_bin" "$shipped"
  "$network" embedded "$checker" "$shipped"
  "$network" dns "$app" "$checker"
  V2RAYM_TEST_SIGNED_APP="$app" swift test --disable-sandbox --disable-swift-testing --package-path macos/Native --scratch-path "$NATIVE_SCRATCH_PATH" -c release 2>&1 | tee "$output/signed-tests.log"
  # Fail on a missing test as well as an explicit skip. Rendering benchmarks
  # are optional, but every test that needs the packaged core must run.
  results="$output/signed-tests.log"
  passed=$(awk '/Test Case .* passed / {n++} END {print n+0}' "$results")
  skipped=$(awk '/Test Case .* skipped / {n++} END {print n+0}' "$results")
  missing=0
  for name in \
    testPackagedCoreTraversesBothPeersAndReachesHTTP \
    testRunningOrdinaryProxyPollsStatusWithoutOpeningAnyHelperChannel \
    testTunnelConflictRollsBackPersistedModeAndRelaunchesProxy \
    testFailedJournalFinalizationReleasesRecoveredListenerBeforeUnlockingStore \
    testCustomProfileStartupDiagnosticsHideCredentialsInHostLogs \
    testEndpointChangesAndStatusCacheWithoutRestarting \
    testPackagedHealthIsScopedAndChecksThroughServingProxy \
    testPackagedManualCityPreservesRunningSession; do
    if ! grep -Eq "Test Case .*$name.* passed " "$results"; then
      echo "Required signed-product regression did not pass: $name" >&2
      missing=$((missing + 1))
    fi
  done
  echo "Signed native suite: $passed passed, $skipped skipped, $missing missing required"
  (( missing == 0 ))
  "$network" product "$app" "$checker"
  "$network" tun-acceptance --check-only --app "$app" --expect-app-version "$APP_VERSION" --result-dir "$output/native-host-preflight"
  smoke_status=passed
fi
"$tool" macos-build-manifest seal-app --app "$app" --output "$output/product-manifest.json"
digest=$(plutil -extract source.sourceDigest raw "$snapshot")
cat > "$output/verification.json" <<JSON
{
  "productVersion": "$APP_VERSION",
  "sourceDigest": "$digest",
  "build": "passed",
  "signature": "passed",
  "signedNativeTests": {"passed": $passed, "skipped": $skipped, "missingRequired": $missing},
  "packagedLoopbackSmoke": "$smoke_status",
  "installed": false,
  "realTUN": false,
  "notarized": false
}
JSON
echo "Verified local product: $app"
