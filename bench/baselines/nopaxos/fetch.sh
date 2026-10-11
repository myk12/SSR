#!/bin/bash
# fetch.sh - NOPaxos as we run it: myk12/NOPaxos (UW NOPaxos with an endianness fix)
# at 3f3e436 into bench/build/nopaxos/NOPaxos (a product, ignored by git) with nopaxos.patch
# applied (busy polling, forced socket buffers, bench/openloop; README.md "What was
# changed"), then built. Our changes live only in the patch.
#   fetch.sh [SOURCE]   SOURCE: another clone to take the commit from (default GitHub)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-https://github.com/myk12/NOPaxos.git}
DST=$(realpath -m "$HERE/../../build/nopaxos/NOPaxos")
mkdir -p "$(dirname "$DST")"
[ -e "$DST" ] && { echo "$DST exists; remove it first"; exit 1; }
git clone -q "$SRC" "$DST"
git -C "$DST" checkout -q 3f3e436
git -C "$DST" apply --index "$HERE/nopaxos.patch"
make -C "$DST" -j"$(nproc)" >/dev/null
ls -l "$DST/bench/replica" "$DST/bench/openloop"
