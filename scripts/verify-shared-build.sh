#!/bin/sh
# Check the repair protocol and require every faulty version to violate the intended invariant.
set -eu
cd "$(dirname "$0")/../formal"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
check() {
    config="SharedBuildRepair$1.cfg"
    expected=$2
    mkdir -p "$work/$config.tmp"
    if [ -n "${TLA2TOOLS_JAR:-}" ]; then
        set -- java "-Djava.io.tmpdir=$work/$config.tmp" -jar "$TLA2TOOLS_JAR"
    else
        set -- env "TMPDIR=$work/$config.tmp" "${TLA2TOOLS:-tla2tools}"
    fi
    status=0
    "$@" -workers 1 -metadir "$work/$config.states" -config "$config" SharedBuildRepair.tla > "$work/$config.result" 2>&1 || status=$?
    if [ "$status" -eq 0 ] && [ -z "$expected" ]; then
        echo "$config: $(grep 'distinct states found,' "$work/$config.result" | tail -n 1)"
    elif [ "$status" -ne 0 ] && [ -n "$expected" ] && grep -qF "Invariant $expected is violated" "$work/$config.result"; then
        echo "$config: violates $expected as expected"
    else
        echo "$config: unexpected result"
        cat "$work/$config.result"
        return 1
    fi
}
# The checks are independent and use one thread each.
pids=
check '' '' & pids="$pids $!"
check .liveness '' & pids="$pids $!"
check .negative-limit EveryEditGetsAnOutcome & pids="$pids $!"
check .negative-nonviable NonViableOnlyForRejectedAlternatives & pids="$pids $!"
check .negative-helper NonViableOnlyForRejectedAlternatives & pids="$pids $!"
check .negative-context NonViableOnlyForRejectedAlternatives & pids="$pids $!"
check .negative-trace UnreachedOnlyWithoutReachability & pids="$pids $!"
failed=0
for pid in $pids; do wait "$pid" || failed=1; done
exit "$failed"
