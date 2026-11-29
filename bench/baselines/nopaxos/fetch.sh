#!/bin/bash
# fetch.sh - NOPaxos as we run it: UWSysLab/NOPaxos at 7d77d25 into
# bench/build/nopaxos/NOPaxos (a product, ignored by git) with nopaxos.patch applied
# (the Tofino sequencer's byte order, busy polling, forced socket buffers, bench/openloop;
# README.md "What was changed"), then built. Our changes live only in the patch.
#   fetch.sh [SOURCE]   SOURCE: another clone to take the commit from (default GitHub)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-https://github.com/UWSysLab/NOPaxos.git}
DST=$(realpath -m "$HERE/../../build/nopaxos/NOPaxos")
mkdir -p "$(dirname "$DST")"
[ -e "$DST" ] && { echo "$DST exists; remove it first"; exit 1; }
git clone -q "$SRC" "$DST"
git -C "$DST" checkout -q 7d77d25
git -C "$DST" apply --index "$HERE/nopaxos.patch"
make -C "$DST" -j"$(nproc)" >/dev/null
ls -l "$DST/bench/replica" "$DST/bench/openloop"
