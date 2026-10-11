#!/bin/bash
# fetch.sh - Mu as we run it: upstream LPD-EPFL/mu at b55b968 into bench/build/mu/mu
# (a product: bench/build is ignored by git) with mu.patch applied (RoCE, DORY_DEVICE, main-ol, gcc 10;
# README.md). Our changes live only in the patch: upstream is not forked.
#   fetch.sh [SOURCE]   SOURCE: another clone to take the commit from (default upstream)
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=${1:-https://github.com/LPD-EPFL/mu.git}
DST=$(realpath -m "$HERE/../../build/mu/mu")
mkdir -p "$(dirname "$DST")"
[ -e "$DST" ] && { echo "$DST exists; remove it first"; exit 1; }
git clone -q "$SRC" "$DST"
git -C "$DST" checkout -q b55b968
git -C "$DST" apply --index "$HERE/mu.patch"
echo "Mu b55b968 + mu.patch in $DST; build: README.md"
