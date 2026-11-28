#!/bin/bash
# fetch.sh - eRPC as we run it: upstream erpc-io/eRPC at de83dab3 into bench/build/erpc/eRPC (a product: bench/build
# is ignored by git) with erpc.patch applied (README.md). Our changes live only in the patch: upstream is not forked.
#   fetch.sh [SOURCE]   SOURCE: another clone to take the commit from (default upstream)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-https://github.com/erpc-io/eRPC.git}
DST=$(realpath -m "$HERE/../../build/erpc/eRPC")
mkdir -p "$(dirname "$DST")"
[ -e "$DST" ] && { echo "$DST exists; remove it first"; exit 1; }
git clone -q "$SRC" "$DST"
git -C "$DST" checkout -q de83dab3
git -C "$DST" apply --index "$HERE/erpc.patch"
echo smr > "$DST/scripts/autorun_app_file"
echo "eRPC de83dab3 + erpc.patch in $DST; build: README.md"
