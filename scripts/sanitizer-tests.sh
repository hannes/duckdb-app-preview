#!/bin/zsh
# The whole test suite under a sanitizer, built in a scratch folder of its own.
#
# In two parts. The tests of the terminal start programs on pseudo-terminals (forkpty) from many threads side by
# side; a process that runs under a sanitizer can stop for good at such a start (seen with the thread sanitizer:
# the start waits in the preparation for the fork for a lock of the Objective-C runtime, and every other thread for
# one of the sanitizer's own; with the address sanitizer the started program is not heard of). Nothing of the kind
# without a sanitizer. So those tests run one after the other, and everything else side by side as usual.
# Code under a sanitizer is several times slower: the bounds of the timing tests are those of a loaded machine
# (DUCKDB_APP_TESTS_LOADED=1).
# usage: scripts/sanitizer-tests.sh thread|address [scratch folder]
set -u
cd "$(dirname "$0")/.." || exit 1
kind=${1:?thread or address}
scratch=${2:-.build/sanitize-$kind}
export DUCKDB_APP_TESTS_LOADED=1
swift build --build-tests --sanitize=$kind --scratch-path "$scratch" || exit 1
swift test --skip-build --sanitize=$kind --scratch-path "$scratch" --skip LauncherCoreTests; first=$?
swift test --skip-build --sanitize=$kind --scratch-path "$scratch" --filter LauncherCoreTests --no-parallel; second=$?
echo "sanitizer-tests ($kind): everything but the terminal's tests: exit $first; the terminal's tests, one after the other: exit $second"
[ $first -eq 0 ] && [ $second -eq 0 ]
