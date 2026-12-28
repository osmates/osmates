#!/usr/bin/env bash
set -euo pipefail

# usage: uitest-mobile.sh [kind…], each iPhone, iPhone Duo, iPad or Apple Watch; without one, all four.
# Runs the iPhone and iPad app's UI tests on an iPhone, an iPhone Duo and an iPad simulator and the Apple Watch app's on
# an Apple Watch, one after the other. It makes them, opens no window and deletes them afterwards. `make
# build-mobile-app` built the apps and the tests, of which it needs only .build/mobile/Build/Products. A test that fails
# runs once more, as CI's Macs sometimes stall for a minute while an app opens; one that then passes is a warning.
# That is a second run of only those tests: xcodebuild 27's -retry-tests-on-failure runs no failed test again without
# -test-repetition-relaunch-enabled, and with it runs every test twice.

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RESULTS="$ROOT/.build/test-results"
PRODUCTS="$ROOT/.build/mobile/Build/Products"
[[ $# -gt 0 ]] || set -- "iPhone" "iPhone Duo" "iPad" "Apple Watch"
# newest <iPhone|iPhone Duo|iPad|Apple Watch>: a runtime and a device type it has, separated by a space. An iPhone
# Duo's bars stand at the side and its runtime can have no other device, so it counts as a kind of its own.
newest() {
    xcrun simctl list runtimes --json | jq -r --arg kind "$1" '
        [.runtimes[] | select(.isAvailable)] | sort_by(.version | split(".") | map(tonumber)) |
        reverse | [.[] | .identifier as $runtime | .supportedDeviceTypes[] |
            select((if .name == "iPhone Duo" then .name else .productFamily end) == $kind) |
            "\($runtime) \(.identifier)"] | first // empty'
}

device=""
cleanup() {
    [[ -z "$device" ]] || xcrun simctl delete "$device"
}
trap cleanup EXIT

# run <result bundle> [xcodebuild option…]: the tests of $tests on $device.
run() {
    local bundle="$1"
    shift
    xcodebuild -xctestrun "${tests[0]}" -destination "platform=$platform Simulator,id=$device" \
        -resultBundlePath "$bundle" -parallel-testing-enabled NO -collect-test-diagnostics never \
        -test-timeouts-enabled YES -maximum-test-execution-time-allowance 600 -quiet "$@" test-without-building
}

# failures <result bundle>: each failed test as -only-testing takes it.
failures() {
    xcrun xcresulttool get test-results tests --path "$1" | jq -r '
        .. | objects | select(.nodeType == "UI test bundle" or .nodeType == "Unit test bundle") | .name as $bundle |
        .. | objects | select(.nodeType == "Test Case" and .result == "Failed") |
        "\($bundle)/\(.nodeIdentifier | rtrimstr("()"))"'
}

mkdir -p "$RESULTS"
status=0
for kind in "$@"; do
    read -r runtime type <<< "$(newest "$kind")"
    if [[ -z "$runtime" && "$kind" == "iPhone Duo" ]]; then
        echo "note: skipped on an iPhone Duo, whose iOS runtime is not in Xcode > Settings > Components" >&2
        continue
    fi
    [[ -n "$runtime" ]] || {
        echo "error: Xcode has no $kind simulator; add a runtime for one in Settings > Components" >&2
        status=1
        continue
    }
    scheme=OSMatesMobile platform=iOS
    [[ "$kind" != "Apple Watch" ]] || scheme=OSMatesWatch platform=watchOS
    tests=("$PRODUCTS/$scheme"_*.xctestrun)
    [[ ${#tests[@]} -eq 1 && -f "${tests[0]}" ]] || {
        echo "error: $PRODUCTS has to hold one $scheme test run; delete older ones and run make build-mobile-app" >&2
        exit 1
    }
    device="$(xcrun simctl create "OSMates UI tests" "$type" "$runtime")"
    # A new simulator's first start takes minutes on CI, longer than a test's wait for the app.
    xcrun simctl bootstatus "$device" -b
    result="$RESULTS/mobile-${kind// /-}.xcresult"
    again="$RESULTS/mobile-${kind// /-}-again.xcresult"
    rm -rf "$result" "$again"
    code=0
    run "$result" || code=$?
    if [[ $code -ne 0 ]]; then
        failed=()
        while IFS= read -r test; do failed+=("$test"); done < <(failures "$result")
        # 65 is xcodebuild's word for failed tests; after any other end some tests may not have run.
        if [[ $code -ne 65 || ${#failed[@]} -eq 0 ]]; then
            echo "error: the tests on $kind did not end (xcodebuild $code)" >&2
            status=1
        elif run "$again" "${failed[@]/#/-only-testing:}"; then
            printf '::warning title=Passed only on its second run::%s\n' "${failed[@]/%/ on $kind}"
        else
            status=1
        fi
    fi
    xcrun simctl shutdown "$device" 2> /dev/null || true
    xcrun simctl delete "$device"
    device=""
done
exit "$status"
