#!/bin/zsh -f
set -u
zmodload zsh/datetime

repository_root=${0:A:h:h}
bundle_log_dir=
bundles=()
test_extra_env=()
test_helper=
test_platform=

tagged_pids() {
  local root=$1 runner=$2
  {
    pgrep -f -- "$root" || true
    ps -axEww -o pid=,command= | awk -v id="$root" 'BEGIN { tag = "DIRECTA_TEST_RUN_ID=" id } index($0, tag) > 0 { print $1 }'
  } | sort -nu | awk -v me="$$" -v runner="$runner" '$1 != me && $1 != runner'
}

unfinished_tests() {
  awk '
    !match($0, /"testID":"[^"]*"/) { next }
    {
      id = substr($0, RSTART + 10, RLENGTH - 11)
      gsub(/\\\//, "/", id)
      if (id !~ /\.swift:[0-9]+:[0-9]+$/) next
      sub(/\/[^\/]*\.swift:[0-9]+:[0-9]+$/, "", id)
    }
    index($0, "\"kind\":\"testStarted\"") {
      if (!(id in seen)) { seen[id] = 1; order[++count] = id }
      next
    }
    index($0, "\"kind\":\"testEnded\"") || index($0, "\"kind\":\"testSkipped\"") || index($0, "\"kind\":\"testCancelled\"") { finished[id] = 1 }
    END { for (i = 1; i <= count; i++) if (!(order[i] in finished)) print "  " order[i] }
  ' "$1"
}

drain_runner() {
  local runner=$1 limit=$(( EPOCHSECONDS + 5 ))
  while kill -0 $runner 2>/dev/null && (( EPOCHSECONDS < limit )); do
    sleep 0.2
  done
  kill -KILL $runner 2>/dev/null
  wait $runner 2>/dev/null
  return 0
}

kill_tagged() {
  local root=$1 runner=$2 pids
  pids=$(tagged_pids "$root" "$runner")
  [[ -z $pids ]] && return 0
  kill -KILL ${=pids} 2>/dev/null
  return 0
}

prepare_bundles() {
  local toolchain_bin bin_path packaged
  toolchain_bin=$(dirname "$(xcrun --find swift)") || { echo "error: xcrun cannot find swift" >&2; return 1 }
  test_helper="$toolchain_bin/../libexec/swift/pm/swiftpm-testing-helper"
  test_platform=$(xcrun --sdk macosx --show-sdk-platform-path) || { echo "error: xcrun cannot find the macOS platform; check xcode-select -p" >&2; return 1 }
  [[ -x $test_helper ]] || { echo "error: no swiftpm-testing-helper at $test_helper; this toolchain runs tests differently" >&2; return 1 }

  swift build --build-tests || return 1
  bin_path=$(swift build --show-bin-path) || return 1

  bundles=()
  if [[ -d $bin_path/directaPackageTests.xctest ]]; then
    bundles=("$bin_path/directaPackageTests.xctest/Contents/MacOS/directaPackageTests")
  else
    for packaged in "$bin_path"/*Tests.xctest(N); do
      bundles+=("$packaged/Contents/MacOS/${packaged:t:r}")
    done
  fi
  (( ${#bundles} > 0 )) || { echo "error: no test bundle under $bin_path after the build" >&2; return 1 }
  return 0
}

helper_on_bundle() {
  local bundle=$1
  shift
  [[ -x $bundle ]] || { echo "error: no test bundle at $bundle after the build" >&2; return 1 }
  DYLD_FRAMEWORK_PATH="$test_platform/Developer/Library/Frameworks:$test_platform/Developer/Library/PrivateFrameworks" \
  DYLD_LIBRARY_PATH="$test_platform/Developer/usr/lib" \
    "$test_helper" --test-bundle-path "$bundle" "$@" "$bundle" --testing-library swift-testing --event-stream-output-path "$TEST_EVENT_STREAM_PATH"
}

helper_on_bundle_logged() {
  local bundle=$1
  shift
  if [[ -z $bundle_log_dir ]]; then
    helper_on_bundle "$bundle" "$@"
    return
  fi
  local log="$bundle_log_dir/${bundle:t}.log" helper_status
  helper_on_bundle "$bundle" "$@" > "$log" 2>&1
  helper_status=$?
  cat "$log"
  return $helper_status
}

run_bundles() {
  local bundle ran=0 result=0 bundle_status
  for bundle in $bundles; do
    : > "$TEST_EVENT_STREAM_PATH"
    helper_on_bundle_logged "$bundle" "$@"
    bundle_status=$?
    if (( bundle_status == 139 )); then
      echo "error: the test process crashed (exit 139) in ${bundle:t}; its crash report is a swiftpm-testing-helper entry in ~/Library/Logs/DiagnosticReports" >&2
    fi
    if ! grep -q '"kind":"testStarted"' "$TEST_EVENT_STREAM_PATH"; then
      if (( bundle_status == 69 && $# > 0 )); then
        echo "skipped ${bundle:t}: the filter matched no tests"
        continue
      fi
      echo "error: no test started in ${bundle:t} (exit $bundle_status, empty event stream); the bundle ran nothing, so a pass would prove nothing" >&2
      echo "fix: read the helper output above for why ${bundle:t} ran no tests" >&2
      ran=$(( ran + 1 ))
      result=1
      continue
    fi
    ran=$(( ran + 1 ))
    (( bundle_status == 0 )) || result=1
  done
  if (( ran == 0 )); then
    echo "error: nothing matched ($*): no test in any test bundle matched those arguments; check the spelling of the filter" >&2
    return 1
  fi
  return $result
}

run_bounded() {
  local deadline_seconds=${TEST_DEADLINE_SECONDS:-240}
  if [[ $deadline_seconds != <1-> ]]; then
    echo "error: TEST_DEADLINE_SECONDS is '$deadline_seconds', not a whole number of seconds above 0" >&2
    echo "fix: make test TEST_DEADLINE_SECONDS=240" >&2
    return 2
  fi

  if [[ -z ${TEST_PARALLEL_WIDTH:-} ]]; then
    echo "error: TEST_PARALLEL_WIDTH is not set; the Makefile exports it, so this script runs only through make" >&2
    echo "fix: make test (or make test-narrow-pool)" >&2
    return 1
  fi

  local root runner=
  root=$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)directa-run.XXXXXX") || return 1
  echo $$ > "$root/.owner"
  local events=$root/.events status_file=$root/.status
  local limit=$(( EPOCHSECONDS + deadline_seconds ))

  trap 'kill_tagged "$root" "$runner"; [[ -z $runner ]] || kill -KILL $runner 2>/dev/null; rm -rf "$root"; exit 130' INT TERM

  {
    {
      export DIRECTA_TEST_RUN_ID=$root DIRECTA_TEST_TEMP_ROOT=$root SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$TEST_PARALLEL_WIDTH TEST_EVENT_STREAM_PATH=$events
      (( ${#test_extra_env} == 0 )) || export "${test_extra_env[@]}"
      "$@"
      echo $? > "$status_file"
    } &
    runner=$!

    local expired=0
    while [[ ! -e $status_file ]] && kill -0 $runner 2>/dev/null; do
      if (( EPOCHSECONDS >= limit )); then
        expired=1
        break
      fi
      sleep 0.5
    done

    if (( expired )); then
      kill_tagged "$root" "$runner"
      drain_runner $runner
      echo "error: test run exceeded ${deadline_seconds}s; tests still running:" >&2
      local unfinished
      if grep -q '"kind":"testStarted"' "$events" 2>/dev/null; then
        unfinished=$(unfinished_tests "$events")
        echo "${unfinished:-  (none: every test that started has finished, so the run hung outside a test body)}" >&2
      else
        echo "  (none: no test started, so the run hung before its first test)" >&2
      fi
      echo "fix: find why each hung test never returns and fix that cause; raising TEST_DEADLINE_SECONDS only hides a hang" >&2
      rm -rf "$root"
      return 124
    fi

    drain_runner $runner

    local test_status=1
    [[ -s $status_file ]] && test_status=$(<"$status_file")

    local pids
    pids=$(tagged_pids "$root" "$runner")
    if [[ -n $pids ]]; then
      echo "error: the test run left processes running for $root:" >&2
      ps -o pid=,command= -p "${(j:,:)${(f)pids}}" >&2 || echo "$pids" >&2
      kill -KILL ${=pids} 2>/dev/null
      echo "fix: a test must stop every process it spawns before it returns; the processes above were killed" >&2
      rm -rf "$root"
      return 1
    fi

    local left
    left=$(find "$root" -mindepth 1 -maxdepth 1 ! -name .owner ! -name .events ! -name .status)
    if [[ -n $left ]]; then
      echo "error: the test run left temporary trees in $root:" >&2
      echo "$left" >&2
      echo "fix: each test's tree must be gone when it returns; see Tests/DirectaTestSupport/TemporaryTree.swift" >&2
      return 1
    fi

    rm -rf "$root"
    return $test_status
  } always {
    trap - INT TERM
  }
}

main() {
  cd $repository_root || return 1
  prepare_bundles || return 1

  local -a helper_arguments=()
  [[ -z ${FILTER:-} ]] || helper_arguments+=(--filter "$FILTER")
  run_bounded run_bundles "${helper_arguments[@]}"
}

if [[ $ZSH_EVAL_CONTEXT != *:file* ]]; then
  main
  exit $?
fi
