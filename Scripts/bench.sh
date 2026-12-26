#!/usr/bin/env bash
# Benchmark helper for compiler compile-time work.
# Usage:
#   Scripts/bench.sh examples [extra LilaBench args...]
#   Scripts/bench.sh hot-generics [extra LilaBench args...]
#   Scripts/bench.sh large-program|generic-heavy|where-heavy|deep-expressions [extra args...]
#   Scripts/bench.sh fresh [corpus] [extra LilaBench args...]
#   Scripts/bench.sh test-suite [memory|disk|cache-off]
set -euo pipefail

cd "$(dirname "$0")/.."

mode="${1:-examples}"
shift || true
case "$mode" in
  examples|hot-generics|large-program|generic-heavy|where-heavy|deep-expressions)
    swift build -c release --product LilaBench >/dev/null
    args=("$@")
    if [ ${#args[@]} -eq 0 ]; then
      args=(--phase check --iterations 3 --warmup 1)
    fi
    echo "== cache off =="
    LILA_DISABLE_DISK_CACHE=1 .build/release/LilaBench --corpus "$mode" --cache off "${args[@]}"
    echo "== cache on =="
    LILA_DISABLE_DISK_CACHE=1 .build/release/LilaBench --corpus "$mode" --cache on "${args[@]}"
    ;;
  fresh)
    corpus="${1:-examples}"
    if [ $# -gt 0 ]; then shift; fi
    swift build -c release --product LilaBench >/dev/null
    args=("$@")
    if [ ${#args[@]} -eq 0 ]; then
      args=(--phase check --iterations 1 --warmup 0)
    fi
    .build/release/LilaBench --corpus "$corpus" --fresh-process --cache on "${args[@]}"
    ;;
  test-suite)
    swift build --build-tests >/dev/null
    case "${1:-memory}" in
      cache-off)
        echo "== swift test (cache off) =="
        time LILA_DISABLE_CACHE=1 swift test --skip-build
        ;;
      disk)
        echo "== swift test (default disk cache) =="
        time LILA_TEST_USE_DISK_CACHE=1 swift test --skip-build
        ;;
      memory|cache-on)
        echo "== swift test (in-memory cache) =="
        time swift test --skip-build
        ;;
      *)
        echo "usage: Scripts/bench.sh test-suite [memory|disk|cache-off]" >&2
        exit 2
        ;;
    esac
    ;;
  *)
    echo "usage: Scripts/bench.sh examples|hot-generics|large-program|generic-heavy|where-heavy|deep-expressions|fresh [args...] | test-suite [memory|disk|cache-off]" >&2
    exit 2
    ;;
esac
