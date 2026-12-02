#!/usr/bin/env bash
# Runs tests/*.t against src/Waveform (exposed as Plugins::Waveform). DBD::SQLite comes from LMS if present.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$(mktemp -d)"
trap 'rm -rf "$LIB"' EXIT
mkdir -p "$LIB/Plugins"
cp -r "$ROOT/src/Waveform" "$LIB/Plugins/"
INC=(-I"$LIB")
LMS=/usr/share/squeezeboxserver/CPAN
if [ -d "$LMS" ] && ! perl -MDBD::SQLite -e1 2>/dev/null; then
	V=$(perl -e 'printf "%vd", $^V' | cut -d. -f1,2)
	for A in "$LMS/arch/$V"/*-thread-multi; do INC+=(-I"$A"); done
	INC+=(-I"$LMS/arch/$V")    # arch only: the CPAN root has an old Test::More
fi
fail=0
for t in "$ROOT"/tests/*.t; do echo "== $(basename "$t")"; perl "${INC[@]}" "$t" || fail=1; done
exit $fail
