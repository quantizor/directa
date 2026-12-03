#!/bin/zsh -f
set -u

root=${0:A:h:h}
cd "$root" || exit 1
source "$root/scripts/run-tests.sh" || exit 1

sdk=$(xcrun --sdk macosx --show-sdk-path) || { echo "error: xcrun cannot find the macOS SDK; check xcode-select -p" >&2; exit 1 }

mkdir -p .build/narrow-pool
library=$root/.build/narrow-pool/libnarrow-pool.dylib
clang -dynamiclib -O1 -Wall -Werror -isysroot "$sdk" -o "$library" scripts/narrow-pool/narrow-pool.c || exit 1

if [[ ${1:-} == --self-test ]]; then
  churn=$root/.build/narrow-pool/self-test-thread-churn
  blocked=$root/.build/narrow-pool/self-test-blocked-pool-thread
  clang -O1 -Wall -Werror -isysroot "$sdk" -o "$churn" scripts/narrow-pool/self-test-thread-churn.c || exit 1
  clang -O0 -fno-omit-frame-pointer -Wall -Werror -isysroot "$sdk" -o "$blocked" scripts/narrow-pool/self-test-blocked-pool-thread.c || exit 1
  self_test=0

  NARROW_POOL_PROCESS=${churn:t} DYLD_INSERT_LIBRARIES="$library" "$churn" 10
  churn_status=$?
  if (( churn_status == 0 )); then
    echo "self-test ok: a thread-churning process survived the watcher"
  else
    echo "self-test FAILED: the thread-churning process exited $churn_status under the watcher (139 is a crash in the watcher's read of another thread's memory)" >&2
    self_test=1
  fi

  blocked_log=$(NARROW_POOL_PROCESS=${blocked:t} DYLD_INSERT_LIBRARIES="$library" "$blocked" 2>&1)
  if [[ $blocked_log == *'[narrow-pool] BLOCKED:'* && $blocked_log == *'blockThePool'* ]]; then
    echo "self-test ok: a pool thread blocked on a semaphore was reported with its waiting function"
  else
    echo "self-test FAILED: no BLOCKED report naming blockThePool; the watcher printed:" >&2
    echo "$blocked_log" >&2
    self_test=1
  fi
  exit $self_test
fi

prepare_bundles || exit 1

run=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)directa-narrow.XXXXXX") || exit 1
test_extra_env=(DYLD_INSERT_LIBRARIES="$library" NARROW_POOL_SAMPLE_DIR="$run")

result=0
ran=0
for bundle in $bundles; do
  log=$run/${bundle:t}.log

  run_bounded helper_on_bundle "$bundle" "$@" 2>&1 | tee "$log"
  test_status=${pipestatus[1]}
  if (( test_status == 69 )) && ! grep -q 'Test run started' "$log"; then
    echo "skipped ${bundle:t}: the filter matched no tests"
  else
    ran=$(( ran + 1 ))
    (( test_status == 0 )) || result=1
  fi
  if (( test_status == 139 )); then
    echo "error: the test process crashed (exit 139) in ${bundle:t}; a crash inside the narrow-pool watcher shows up as a swiftpm-testing-helper crash report in ~/Library/Logs/DiagnosticReports" >&2
  fi

  if ! grep -q '^\[narrow-pool\] cooperative pool narrowed' "$log"; then
    echo "error: the pool was never narrowed for ${bundle:t} (the library did not load into the test process)" >&2
    result=1
  fi
  if grep -q '^\[narrow-pool\] BLOCKED:' "$log"; then
    echo "--- blocked pool threads in ${bundle:t}, demangled ---" >&2
    grep '^\[narrow-pool\]' "$log" | xcrun swift-demangle --simplified >&2
    echo "error: a cooperative-pool thread was blocked; the stacks above, and full samples in $run/blocked-*.txt" >&2
    echo "fix: move the blocking call off the pool (a BlockingLane in product code, offPool in a test; Tests/DirectaTestSupport/OffPool.swift)" >&2
    result=1
  fi
  echo "run log: $log"
done
if (( ran == 0 )); then
  echo "error: nothing matched ($*): no test in any test bundle matched those arguments; check the spelling of --filter" >&2
  result=1
fi
exit $result
