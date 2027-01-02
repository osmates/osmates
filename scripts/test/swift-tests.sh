#!/bin/sh
# Usage: scripts/test/swift-tests.sh unit|repository|fuzz-corpus|roaming-model|sandbox-sdk|agent-packages|remote-api|
#                                    mobile-app
# Runs one part of the tests, the package's parts on the build make test-build made. Each swift test runs under a
# deadline (with-deadline.sh) and writes Swift Testing's events to .build/test-results/<run>.jsonl, beside the samples
# of a run that passed its deadline: they name the tests a hung or ended run was in.
set -u

results=${CURDIR:?}/.build/test-results
package=${PACKAGE:-Packages/OSMatesKit}
agent=${AGENT:-osmates-agent}
mkdir -p "$results"
# Earlier runs' settings: macOS writes a suite's file seconds after the test removed the suite.
find "$HOME/Library/Preferences" -maxdepth 1 \
    \( -name 'com.osmates.tests.*-*-*-*-*.plist' -o -name 'com.osmates.OSMates.Tests.*-*-*-*-*.plist' \) -mmin +60 -delete
export SAMPLE_DIR="$results"

# run <seconds> <run> <swift test argument>...
run() {
    seconds=$1
    events="$results/$2.jsonl"
    shift 2
    rm -f "$events"
    scripts/test/with-deadline.sh "$seconds" swift test "$@" --event-stream-version 0 \
        --event-stream-output-path "$events"
}

case ${1:-} in
unit)
    # All three runs go before one fails. Started all at once on CI's 3 cores, the tests of these three targets queue
    # behind each other past the bounds of their waits, or past their time limits (testing.md).
    failed=0
    run 900 unit --package-path "$package" --skip-build --skip OSMatesApplicationTests --skip OSMatesHypervisorTests \
        --skip OSMatesRoamingTests --skip FuzzTests --skip RepositoryChecks || failed=$?
    export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=24
    run 480 application-hypervisor --package-path "$package" --skip-build \
        --filter 'OSMatesApplicationTests|OSMatesHypervisorTests' --skip FuzzTests || failed=$?
    export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=3
    run 300 roaming --package-path "$package" --skip-build --filter OSMatesRoamingTests || failed=$?
    exit "$failed"
    ;;
repository)
    run 300 repository --package-path "$package" --skip-build --filter RepositoryChecks
    ;;
fuzz-corpus)
    # The backtracer only here: in the other runs it upsets exit tests and the output of macOS tools (testing.md).
    export SWIFT_BACKTRACE=enable=yes
    run 1200 fuzz --package-path "$package" --skip-build --filter FuzzTests
    ;;
roaming-model)
    : "${OSMATES_ROAMING_SEEDS:?set it to the first and the last seed, such as 1-200}"
    export OSMATES_ROAMING_SEEDS
    run 720 roaming-model --package-path "$package" --skip-build --filter RoamingModelTests
    ;;
sandbox-sdk)
    : "${OSMATES_SANDBOX_SDK_PYTHON:?set it to the Python that has the SDK, as make test-sandbox-sdk does}"
    run 180 sandbox-sdk --package-path "$package" --skip-build --filter SandboxSDKTests
    ;;
agent-packages)
    # Their builds count in their deadlines.
    run 900 capture --package-path "$agent/macos/capture" --scratch-path "$agent/target/macos-capture" || exit
    run 900 metal --package-path scripts/test/metal-probe --scratch-path "$CURDIR/.build/metal-probe/build"
    ;;
remote-api)
    # Their builds count in their deadlines.
    remote=Packages/OSMatesRemoteAPI
    failed=0
    run 900 remote-api-tools --package-path "$remote/Tools" || failed=$?
    run 900 remote-api --package-path "$remote" || failed=$?
    exit "$failed"
    ;;
mobile-app)
    # Its build counts in its deadline.
    run 900 mobile-app --package-path Packages/OSMatesMobile
    ;;
*)
    echo "usage: $0 unit|repository|fuzz-corpus|roaming-model|sandbox-sdk|agent-packages|remote-api|mobile-app" >&2
    exit 64
    ;;
esac
