Minimal stand-ins for the Apple headers that libASPL includes. They exist only so the
loopback ring-buffer logic in Driver.cpp can be compiled and unit-tested on a non-Mac
machine (see scripts/test_driver_ring.sh). They are NOT used for the real driver build,
which uses the macOS SDK.
