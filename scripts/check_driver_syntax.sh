#!/bin/sh
# Type-checks Driver/Driver.cpp against the vendored libASPL headers using minimal
# stand-ins for the Apple headers (Driver/tests/stubs). Useful on Linux/CI, where the
# real driver cannot be built. On a Mac just build the Xcode target instead.
set -eu
cd "$(dirname "$0")/.."

CXX="${CXX:-clang++}" # g++ rejects libASPL's out-of-order designated initializers
$CXX -std=c++17 -fsyntax-only -Wall -Wno-unused-parameter -Wno-c99-designator -Wno-reorder-init-list \
    -include CoreAudio/AudioServerPlugIn.h -IDriver/tests/stubs -IThirdParty/libASPL/include \
    Driver/Driver.cpp
echo "Driver.cpp type-checks against libASPL"
