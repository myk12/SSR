#!/bin/bash
# ind.sh MODEL: the Apalache obligations of an inductive invariant and their
# vacuity checks; one line per obligation.
#   MODEL = MCRoundInd | MCRoundInd5            (SynsusRoundInd: round + rule)
#           MCRoundIndPipe | MCRoundIndPipe5    (the same for any pipeline depth)
#           MCRoundIndNoInf  (negative control: the rule without the
#           uninformed round; RuleSafe must be violated in some conjunct)
#           MCPaxosInd | MCPaxosInd5            (SynsusPaxosInd: decisions)
#           MCPaxosIndNoPromise | MCPaxosIndEager  (negative controls: the
#           induction step must fail and Init => Agreement is searched to
#           LEN steps, default 9: their counterexamples need 8)
# An obligation INIT:INV:LEN is `check --init=INIT --inv=INV --length=LEN`.
# LEN 0 from Init or IndInit*: INV holds there. LEN 1 from IndInit*: the
# induction step, run as one process per conjunct of INV (each query carries
# all of IndInit; they are independent), only after the step (state 1; state
# 0 is the assumption), PAR at a time (default 8); the conjuncts are counted in
# the log of Init:INV:0, which must come first. Every obligation must say
# NoError; every vacuity check (from IndInit) must say Violated. An INV named
# *Split is a conjunction written out in the MC module (RuleSafeSplit), run as
# one process per conjunct the same way.
cd "$(dirname "$0")"
# --discard-disabled=false: no separate query for whether the step is enabled
# (it cost more than the obligation itself at N = 5; a disabled step makes
# the obligation hold trivially, which is right for an induction step).
# stop a run with kill -- -PGID (start it under setsid); timeout runs with
# --foreground so that Apalache stays in the group
trap 'trap - TERM INT; kill 0' TERM INT
export JAVA_HOME=${JAVA_HOME:-${TLA_HOME:-$HOME/opt/tla}/jdk}
export PATH=$JAVA_HOME/bin:$PATH
export A=${APALACHE:-${TLA_HOME:-$HOME/opt/tla}/apalache/bin/apalache-mc}
export M=$1 SPEC=$PWD/$1.tla
export W=${APALACHE_WORK:-/tmp/$USER-apalache}/$M
mkdir -p $W
case $M in
MCRoundInd|MCRoundInd[0-9]|MCRoundIndPipe|MCRoundIndPipe[0-9])
	OBL="Init:QuorumsOK:0 Init:IndRound:0 Init:IndInv:0 L0Init:WitMeet:0 AgrInit:AgreementSplit:0 L1Init:QuorumMeet:0
	     L2aInit:WitHaltSplit:0 L2Init:WitnessHaltSplit:0 L3Init:CandOfCommitSplit:0 RSInit:RuleSafeSplit:0
	     IndInit:IndInv:1"
	VAC="NoTwoCommits NoUninfVoterOfCommit NoHaltBesideCommit NoCandidateCase"
	# the pipeline check (SynsusRoundInd): Violated exactly when AnyD is on
	[[ $M == *Pipe* ]] && PIPE=Violated || PIPE=NoError ;;
MCRoundIndNoInf)
	OBL="IndInit:RuleSafeDirectSplit:0"
	VAC= ;;
MCPaxosInd|MCPaxosInd[0-9])
	OBL="Init:IndInv:0 IndInit:Agreement:0 IndInit:IndInv:1"
	VAC="NoTwoApplied NoUnsafePair" ;;
MCPaxosInd*)
	OBL="Init:IndInv:0 IndInit:Agreement:0 Init:Agreement:${LEN:-9} IndInit:IndInv:1"
	VAC="NoTwoApplied NoUnsafePair" ;;
*)	echo "unknown model $M"; exit 1 ;;
esac
# ONLY="INIT:INV:LEN ...": just those obligations, no vacuity checks
[ -n "$ONLY" ] && { OBL=$ONLY; VAC=; }

verdict() {   # log -> NoError | Violated | FAILED (...)
	if grep -q "Checker reports no error" $1; then echo NoError
	elif grep -q "Checker has found an error" $1; then echo Violated
	else echo "FAILED ($(grep -m1 -E 'rror' $1))"; fi
}
run() {   # init inv length [filter tag [seed [timeout]]] -> one word
	local log=$W/$1_$2_$3${5:+_$5}.log
	local tun=${4:+search.invariantFilter=$4}
	[ -n "$6" ] && tun="${tun:+$tun:}smt.randomSeed=$6"
	(cd $W && timeout --foreground ${7:-${TIMEOUT:-36000}} $A check --discard-disabled=false --no-deadlock --init=$1 --next=${NEXT:-Next} --inv=$2 --length=$3 \
		${tun:+"--tuning-options=$tun"} $SPEC > $log 2>&1)
	verdict $log
}
# One conjunct: Z3's time on these queries is heavy-tailed (most take
# seconds, a few the same query hours), so restart with another random seed
# after a growing timeout instead of waiting.
conj() {   # init inv length filter tag (filter, tag may be "")
	local t s=0 res
	for t in 120 120 300 300 900 900 3600 ${TIMEOUT:-36000}; do
		s=$((s + 1))
		res=$(run "$@" $s $t)
		[[ $res == NoError || $res == Violated ]] && { echo "$res (seed $s)"; return; }
	done
	echo "$res"
}
export -f run verdict conj

for o in $OBL; do IFS=: read i v l <<< "$o"
	t0=$(date +%s)
	if [[ $v == *Split ]]; then
		# a conjunction written out in the MC module: one process per conjunct
		n=$(( $(awk "/^$v ==/{f=1;next} /^\$/{f=0} f" $SPEC | grep -c "^    /") - 1 ))
		seq 0 $n | xargs -P ${PAR:-8} -I{} bash -c "echo \"{} \$(conj $i $v 0 '0->state{}' c{})\"" > $W/split_$v.txt
		bad=$(grep -v " NoError (seed" $W/split_$v.txt | sort -n | tr '\n' ';')
		echo "$M $i => $v ($((n + 1)) conjuncts): ${bad:-NoError}, $(( $(date +%s) - t0 )) s"
	elif [ $l = 1 ] && [[ $i == IndInit* ]]; then
		n=$(grep -oE "State 0: state invariant [0-9]+" $W/Init_${v}_0.log | awk '{print $NF}' | sort -n | tail -1)
		seq 0 $n | xargs -P ${PAR:-8} -I{} bash -c "echo \"{} \$(conj $i $v 1 '1->state{}' c{})\"" > $W/step_$v.txt
		bad=$(grep -v " NoError (seed" $W/step_$v.txt | sort -n | tr '\n' ';')
		echo "$M $i => $v' (step, $((n + 1)) conjuncts): ${bad:-NoError}, $(( $(date +%s) - t0 )) s"
	else
		echo "$M $i => $v (length $l): $(conj $i $v $l "" ""), $(( $(date +%s) - t0 )) s"
	fi
done
if [ -n "$PIPE" ] && [ -z "$ONLY" ]; then
	t0=$(date +%s)
	echo "$M pipeline check NoReturnedSender, one Round step: $(NEXT=Round conj IndInit NoReturnedSender 1 '1->state0' "") (want $PIPE), $(( $(date +%s) - t0 )) s"
fi
for v in $VAC; do
	t0=$(date +%s); echo "$M vacuity $v: $(conj IndInit $v 0 "" "") (want Violated), $(( $(date +%s) - t0 )) s"; done
