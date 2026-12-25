#!/usr/bin/env bash
# Benchmark helper for the in-process compilation cache.
# Usage:
#   Scripts/bench.sh examples [extra lila-bench args...]
#   Scripts/bench.sh hot-generics [extra lila-bench args...]
#   Scripts/bench.sh test-suite [cache-on|cache-off]
set -euo pipefail

cd "$(dirname "$0")/.."

mode="${1:-examples}"
shift || true
case "$mode" in
  examples|hot-generics)
    swift build -c release --product LilaBench >/dev/null
    args=("$@")
    if [ ${#args[@]} -eq 0 ]; then
      args=(--phase check --iterations 3 --warmup 1)
    fi
    echo "== cache off =="
    .build/release/LilaBench --corpus "$mode" --cache off "${args[@]}"
    echo "== cache on =="
    .build/release/LilaBench --corpus "$mode" --cache on "${args[@]}"
    ;;
  test-suite)
    swift build --build-tests >/dev/null
    if [ "${1:-cache-on}" = "cache-off" ]; then
      echo "== swift test (cache off) =="
      time LILA_DISABLE_CACHE=1 swift test --skip-build
    else
      echo "== swift test (cache on) =="
      time swift test --skip-build
    fi
    ;;
  *)
    echo "usage: Scripts/bench.sh examples|hot-generics|test-suite [args...]" >&2
    exit 2
    ;;
esac
