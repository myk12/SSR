#!/bin/bash
# equiv.sh BASE [VARIANT ...] - is the working tree's dataplane the same function as BASE's?
#
# For an RTL change meant to keep behaviour (a refactor, a simplification): tb_synsus_dataplane runs on
# BASE's RTL (any commit) and on the working tree's, as node 0 on interface 0 (n0) and as node 1 on
# interface 1 with a short soak (n1), the regress's two builds. With +trace the bench writes every
# handshake on every DUT port, its cycle and its data (tb_trace.vh); the two traces must be identical.
# Both runs use the working tree's bench. Products in build/fpga/equiv/ (BASE's run is kept and reused
# while the bench is unchanged).
#
# The working tree (fpga/rtl and the bench) is copied at the start, so edits made while the check runs do
# not leak into it, and each invocation runs in its own directory: two may run at once. BASE's runs are
# shared, under a lock.
#
#   fpga/tb/synsus_dataplane/equiv.sh HEAD             # the uncommitted change
#   fpga/tb/synsus_dataplane/equiv.sh HEAD~3 n0        # one variant
#
# Two knobs for a change that is meant to show:
#   EQUIV_IGNORE='ERE'          trace lines matching it are left out of both sides
#                               (e.g. ' csrr 000004 ' - a register read whose value moved on purpose)
#   EQUIV_BASE_SED='FILE|EXPR'  sed EXPR applied to BASE's FILE (relative to fpga/) before it is
#                               built, e.g. to build BASE with a parameter the working tree now
#                               always has; one FILE|EXPR a line, for several
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
[ $# -ge 1 ] || { echo "usage: $0 BASE [n0|n1 ...]" >&2; exit 2; }
BASE=$1; shift
VARIANTS=${*:-n0 n1}
OUT=$REPO/build/fpga/equiv
COR=$REPO/fpga/corundum
B=$OUT/base_$BASE
mkdir -p $OUT
C=$(mktemp -d $OUT/cur.XXXXXX)
mkdir -p $C/fpga/tb && cp -r $REPO/fpga/rtl $C/fpga/ && cp -r $HERE $C/fpga/tb/ || exit 1
# The stimulus is the working tree's bench, run on both: the check is about the RTL, and a stimulus change
# must reach BASE too. BASE's runs are keyed by the bench's hash.
TBH=$(cat $C/fpga/tb/synsus_dataplane/tb_synsus_dataplane.v $C/fpga/tb/synsus_dataplane/tb_trace.vh | md5sum | cut -c1-8)
IGN=${EQUIV_IGNORE:-}
BSED=${EQUIV_BASE_SED:-}
[ -n "$BSED" ] && TBH=${TBH}_$(printf '%s' "$BSED" | md5sum | cut -c1-6)
exec 9> $OUT/base.lock
flock 9
if [ ! -d $B/fpga/rtl ]; then
    mkdir -p $B && (cd $REPO && git archive $BASE fpga/rtl fpga/tb/synsus_dataplane) | tar -x -C $B || exit 1
fi
mkdir -p $B/tb_$TBH && cp -r $B/fpga/rtl $B/tb_$TBH/ && mkdir -p $B/tb_$TBH/tb && cp -r $B/fpga/tb/synsus_dataplane $B/tb_$TBH/tb/ \
    && cp $C/fpga/tb/synsus_dataplane/tb_synsus_dataplane.v $C/fpga/tb/synsus_dataplane/tb_trace.vh $B/tb_$TBH/tb/synsus_dataplane/ || exit 1
while IFS= read -r bs; do
    [ -n "$bs" ] || continue
    bf=$B/tb_$TBH/${bs%%|*}
    cp $bf $bf.orig && sed -i "${bs#*|}" $bf || exit 1
    cmp -s $bf $bf.orig && { echo "  EQUIV_BASE_SED changed nothing in ${bs%%|*}"; exit 1; }
done <<< "$BSED"
run() {   # fpga-tree out variant
    local t=$1 o=$2 v=$3 def=""
    [ $v = n1 ] && def="-DSYNSUS_TB_NODE_ID=1 -DSYNSUS_TB_IF=1 -DSYNSUS_TB_SOAK_ROUNDS=12"
    mkdir -p $o
    local src=$(sed -n '/^SYNSUS_DATAPLANE_SRC/,/PSDPRAM)$/p' $t/tb/synsus_dataplane/Makefile | tr -d '\\' | sed 's/SYNSUS_DATAPLANE_SRC *=//' \
        | sed "s#\$(RTL_DIR)#$t/rtl#g; s#\$(PSDPRAM)#$COR/fpga/lib/pcie/rtl/dma_psdpram.v#g; s#\$(CORUNDUM_DIR)#$COR#g")
    iverilog -g2012 -I $t/rtl -I $t/tb/synsus_dataplane -DSYNSUS_TB_BUILD="\"$o\"" $def -o $o/tb.out \
        $t/tb/synsus_dataplane/tb_synsus_dataplane.v $src || return 1
    vvp $o/tb.out +trace > $o/log.txt 2>&1
    grep -qE "PASS" $o/log.txt && ! grep -qE "FAIL|ERROR" $o/log.txt || { echo "  $t $v: the bench failed ($o/log.txt)"; return 1; }
    md5sum < $o/trace.txt | cut -c1-32 > $o/trace.md5
}
# BASE's runs first, under the lock; then the working tree's, in parallel, without it
for v in $VARIANTS; do
    [ -s $B/run_${v}_$TBH/trace.md5 ] || run $B/tb_$TBH $B/run_${v}_$TBH $v || exit 1
done
flock -u 9
for v in $VARIANTS; do run $C/fpga $C/run_$v $v > $C/run_$v.msg 2>&1 & done
wait
rc=0
# the traces as compared: whole, or without the lines EQUIV_IGNORE names
view() { if [ -n "$IGN" ]; then grep -vE "$IGN" $1; else cat $1; fi; }
for v in $VARIANTS; do
    cat $C/run_$v.msg
    if [ ! -s $C/run_$v/trace.md5 ]; then rc=1
    elif [ "$(view $B/run_${v}_$TBH/trace.txt | md5sum)" = "$(view $C/run_$v/trace.txt | md5sum)" ]; then
        echo "  $v: IDENTICAL to $BASE ($(view $C/run_$v/trace.txt | wc -l) transactions${IGN:+, '$IGN' left out: $(grep -cE "$IGN" $C/run_$v/trace.txt) here, $(grep -cE "$IGN" $B/run_${v}_$TBH/trace.txt) in $BASE})"
    else
        echo "  $v: DIFFERENT from $BASE; first difference:"
        diff <(view $B/run_${v}_$TBH/trace.txt) <(view $C/run_$v/trace.txt) | head -n 6 | cut -c1-200
        rc=1
    fi
done
# a run that matched keeps nothing; one that did not keeps its directory for a look
[ $rc = 0 ] && rm -rf $C || echo "  products in $C"
exit $rc
