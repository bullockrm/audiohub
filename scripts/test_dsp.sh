#!/bin/sh
# Builds and runs the DSP unit tests with whatever C compiler is installed.
# Runs three passes: plain, AddressSanitizer+UBSan, ThreadSanitizer.
set -eu
cd "$(dirname "$0")/../DSP"

CC="${CC:-cc}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

CFLAGS="-std=c11 -O2 -Wall -Wextra -Wno-unused-function -Iinclude"
SRC="AHDSP.c tests/test_dsp.c"

echo "== plain =="
$CC $CFLAGS $SRC -o "$OUT/plain" -lm -lpthread
"$OUT/plain"

echo "== address + undefined =="
$CC $CFLAGS -g -fsanitize=address,undefined -fno-omit-frame-pointer $SRC -o "$OUT/asan" -lm -lpthread
"$OUT/asan"

echo "== thread =="
$CC $CFLAGS -g -fsanitize=thread $SRC -o "$OUT/tsan" -lm -lpthread
"$OUT/tsan"
