#!/bin/sh
# Builds and runs the loopback ring-buffer tests (Driver/tests/test_ring.cpp).
# Pure C++17, runs anywhere. Uses address+undefined sanitizers when available.
set -eu
cd "$(dirname "$0")/.."

CXX="${CXX:-c++}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

FLAGS="-std=c++17 -g -O1 -Wall -Wextra"
if $CXX $FLAGS -fsanitize=address,undefined Driver/tests/test_ring.cpp -o "$OUT/ring" 2>/dev/null; then
    echo "(address+undefined sanitizers on)"
else
    echo "(sanitizers unavailable, plain build)"
    $CXX $FLAGS Driver/tests/test_ring.cpp -o "$OUT/ring"
fi
"$OUT/ring"
