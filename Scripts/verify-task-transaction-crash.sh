#!/bin/bash
set -eu
: "${ZIVVI_DERIVED_DATA:?Run through run-isolated-verify.sh}"
: "${ZIVVI_FIXTURE_DIR:?Missing isolated fixture directory}"
products="$ZIVVI_DERIVED_DATA/Build/Products/Debug"
probe="$ZIVVI_FIXTURE_DIR/task-transaction-crash"
store="$ZIVVI_FIXTURE_DIR/tasks.store"
xcrun swiftc -parse-as-library -F "$products" -Xlinker -rpath -Xlinker "$products" \
    Verification/Fixtures/task-transaction-crash.swift -o "$probe"
"$probe" prepare "$store"
for checkpoint in before after; do
    result=0
    "$probe" "$checkpoint" "$store" || result=$?
    test "$result" = 73
    if test "$checkpoint" = before; then "$probe" empty "$store"; else "$probe" recover "$store"; fi
    echo "PASS task transaction process exit: $checkpoint save"
done
