#!/bin/bash
# tlc_all.sh: every TLC model check of the specs, with the expected outcome
# (negative controls must be violated). One cfg + log per row in logs/, one
# summary line per row on stdout. TLC_WORKERS (default 32) as in run.sh.
# Usage: tlc_all.sh [NAME_REGEX]   (only the rows whose name matches)
cd "$(dirname "$0")"
mkdir -p logs
sel=${1:-.}

# TLC with many workers can stay alive for minutes after it printed a
# violation's trace (workers contend in the error path); the run is over once
# the log has the violation and has stopped growing.
tlc() {   # name model
	CFG=logs/$1.cfg TLC_WORKERS=${TLC_WORKERS:-32} ./run.sh $2 > logs/$1.log 2>&1 &
	local pid=$! last=-1 still=0
	while kill -0 $pid 2>/dev/null; do
		sleep 2
		if grep -qE "is violated|were violated" logs/$1.log; then
			local sz=$(stat -c %s logs/$1.log)
			if [ "$sz" = "$last" ]; then still=$((still + 1)); else still=0; last=$sz; fi
			[ $still -ge 5 ] && { kill $pid; break; }
		fi
	done
	wait $pid 2>/dev/null
}

row() {   # name model expect "constants" "spec/invariants/properties"
	[[ $1 =~ $sel ]] || return 0
	printf 'CONSTANTS %s\n%b\nCHECK_DEADLOCK FALSE\n' "$4" "$5" > logs/$1.cfg
	local t0=$(date +%s)
	tlc $1 $2
	local got states
	if grep -qE "is violated|were violated" logs/$1.log; then got=VIOLATED
	elif grep -q "No error has been found" logs/$1.log; then got=OK
	else got=FAILED; fi
	states=$(grep -oE '[0-9]+ distinct states found, 0 states left' logs/$1.log | cut -d' ' -f1)
	printf '%-24s %-9s %-9s %s %10s states %6s s  %s\n' $1 "want $3" "got $got" \
		"$([ $3 = $got ] && echo "  " || echo "!!")" "${states:--}" $(( $(date +%s) - t0 )) \
		"$(grep -m1 -oE 'Invariant [A-Za-z]+ is violated|Action property|Temporal properties were violated' logs/$1.log)"
}

R="N = 3  F = 1  FaultRounds = 0  D = 1  Ack = \"frozen\""
RS='SPECIFICATION RSpec\nINVARIANT Agreement'
row round_k2b2           MCRound    OK        "$R K = 2 B = 2 Variant = \"synsus\"" "$RS"
row round_k3b2           MCRound    OK        "$R K = 3 B = 2 Variant = \"synsus\"" "$RS"
row round_nomask_k2b2      MCRound    OK        "$R K = 2 B = 2 Variant = \"no_mask\"" "$RS"
row round_maskonly_k2b2      MCRound    VIOLATED  "$R K = 2 B = 2 Variant = \"mask_only\"" "$RS"

RR='SPECIFICATION RSpec\nINVARIANT Agreement\nINVARIANT RecoverySafe'
row recovery_cand_k2b2   MCRecovery OK        "$R K = 2 B = 2 Variant = \"synsus\" Rule = \"cand\"" "$RR"
row recovery_cand_k3b2   MCRecovery OK        "$R K = 3 B = 2 Variant = \"synsus\" Rule = \"cand\"" "$RR"
row recovery_nomask_k2b2  MCRecovery VIOLATED  "$R K = 2 B = 2 Variant = \"no_mask\" Rule = \"cand\"" "$RR"
row recovery_min_k2b2    MCRecovery VIOLATED  "$R K = 2 B = 2 Variant = \"synsus\" Rule = \"min\"" "$RR"

C='N = 3  F = 1  Variant = "synsus"  D = 1  Ack = "frozen"'
CS='SPECIFICATION Spec\nINVARIANT Agreement\nINVARIANT DecisionAgreement'
row ctl_eager            MCControl  VIOLATED  "$C K = 3 B = 2 FaultRounds = 0 R = 2 CP = \"eager\" Returns = FALSE" "$CS"
# nopromise needs two runs that each commit after a quiet round: K >= 5
row ctl_nopromise        MCControl  OK        "$C K = 3 B = 2 FaultRounds = 0 R = 2 CP = \"nopromise\" Returns = FALSE" "$CS"
row ctl_nopromise_k5     MCControl  VIOLATED  "$C K = 5 B = 2 FaultRounds = 1 R = 2 CP = \"nopromise\" Returns = FALSE" "$CS"
row ctl_noinf_ret        MCControl  VIOLATED  "$C K = 3 B = 3 FaultRounds = 1 R = 1 CP = \"noinf\" Returns = TRUE" "$CS"
row ctl_ret_k3b3r1       MCControl  OK        "$C K = 3 B = 3 FaultRounds = 1 R = 1 CP = \"synsusd\" Returns = TRUE" "$CS"
row ctl_k3b2r2           MCControl  OK        "$C K = 3 B = 2 FaultRounds = 0 R = 2 CP = \"synsusd\" Returns = FALSE" "$CS"
row ctl_ret_k3b2r2       MCControl  OK        "$C K = 3 B = 2 FaultRounds = 0 R = 2 CP = \"synsusd\" Returns = TRUE" "$CS"

FS='SPECIFICATION Spec\nINVARIANT DecisionAgreement\nPROPERTY Refinement'
row refine               MCRefine   OK        "$C K = 2 B = 2 FaultRounds = 0 R = 1 CP = \"synsusd\" Returns = TRUE" "$FS"

# The pipeline: round e judged in step e+D-1, K rounds judged.
# D = 1, F = 1 are round_k2b2 / round_k3b2 above.
P='N = 3  FaultRounds = 0  Variant = "synsus"'
row pipe_d2_f1_k2b2      MCRound    OK        "$P F = 1 D = 2 K = 2 B = 2 Ack = \"frozen\"" "$RS"
row pipe_d3_f1_k2b2      MCRound    OK        "$P F = 1 D = 3 K = 2 B = 2 Ack = \"frozen\"" "$RS"
row pipe_d2_f1_k3b2      MCRound    OK        "$P F = 1 D = 2 K = 3 B = 2 Ack = \"frozen\"" "$RS"
row pipe_d3_f1_k3b2      MCRound    OK        "$P F = 1 D = 3 K = 3 B = 2 Ack = \"frozen\"" "$RS"
row pipe_d2_f1_k4b2      MCRound    OK        "$P F = 1 D = 2 K = 4 B = 2 Ack = \"frozen\"" "$RS"
row pipe_d3_f1_k4b2      MCRound    OK        "$P F = 1 D = 3 K = 4 B = 2 Ack = \"frozen\"" "$RS"
row pipe_d1_f2_k2b2      MCRound    OK        "$P F = 2 D = 1 K = 2 B = 2 Ack = \"frozen\"" "$RS"
row pipe_d2_f2_k2b2      MCRound    OK        "$P F = 2 D = 2 K = 2 B = 2 Ack = \"frozen\"" "$RS"
row pipe_d3_f2_k2b2      MCRound    OK        "$P F = 2 D = 3 K = 2 B = 2 Ack = \"frozen\"" "$RS"
# F = 2, K = 3, B = 2 does not finish in hours (D = 1: > 18 M states after 40 min, still growing): B = 1
row pipe_d1_f2_k3b1      MCRound    OK        "$P F = 2 D = 1 K = 3 B = 1 Ack = \"frozen\"" "$RS"
row pipe_d2_f2_k3b1      MCRound    OK        "$P F = 2 D = 2 K = 3 B = 1 Ack = \"frozen\"" "$RS"
row pipe_d3_f2_k3b1      MCRound    OK        "$P F = 2 D = 3 K = 3 B = 1 Ack = \"frozen\"" "$RS"
# the recovery rule over the pipelined round (every evaluation's row, no control plane)
row pipe_rec_d2_k2b2     MCRecovery OK        "$P F = 1 D = 2 K = 2 B = 2 Ack = \"frozen\" Rule = \"cand\"" "$RR"
row pipe_rec_d3_k2b2     MCRecovery OK        "$P F = 1 D = 3 K = 2 B = 2 Ack = \"frozen\" Rule = \"cand\"" "$RR"
row pipe_rec_d2_k3b2     MCRecovery OK        "$P F = 1 D = 2 K = 3 B = 2 Ack = \"frozen\" Rule = \"cand\"" "$RR"
# vacuity: each must be VIOLATED (the state is reached)
row pipe_d2_vac_commit   MCRound    VIOLATED  "$P F = 1 D = 2 K = 2 B = 2 Ack = \"frozen\"" 'SPECIFICATION RSpec\nINVARIANT VacAllCommitLast'
row pipe_d2_vac_dropped  MCRound    VIOLATED  "$P F = 1 D = 2 K = 2 B = 2 Ack = \"frozen\"" 'SPECIFICATION RSpec\nINVARIANT VacDroppedCounted'
row pipe_d3_vac_dropped  MCRound    VIOLATED  "$P F = 1 D = 3 K = 2 B = 2 Ack = \"frozen\"" 'SPECIFICATION RSpec\nINVARIANT VacDroppedCounted'
row pipe_d3_vac_inflight MCRound    VIOLATED  "$P F = 1 D = 3 K = 2 B = 2 Ack = \"frozen\"" 'SPECIFICATION RSpec\nINVARIANT VacInFlight'
row pipe_d1_deepdrop_k3  MCRound    OK        "$P F = 1 D = 1 K = 3 B = 1 Ack = \"frozen\"" 'SPECIFICATION RSpec\nINVARIANT VacDeepDrop'
row pipe_d2_vac_deepdrop MCRound    VIOLATED  "$P F = 1 D = 2 K = 3 B = 1 Ack = \"frozen\"" 'SPECIFICATION RSpec\nINVARIANT VacDeepDrop'
row pipe_d2_deeperdrop_k4 MCRound    OK        "$P F = 1 D = 2 K = 4 B = 1 Ack = \"frozen\"" 'SPECIFICATION RSpec\nINVARIANT VacDeeperDrop'
row pipe_d3_vac_deeperdrop MCRound  VIOLATED  "$P F = 1 D = 3 K = 4 B = 1 Ack = \"frozen\"" 'SPECIFICATION RSpec\nINVARIANT VacDeeperDrop'
# negative control: the ack of e in e+1's control frame while e's fragments count until e+D
row pipe_d2_early_k1b1   MCRound    VIOLATED  "$P F = 1 D = 2 K = 1 B = 1 Ack = \"early\"" "$RS"
row pipe_d3_early_k1b1   MCRound    VIOLATED  "$P F = 1 D = 3 K = 1 B = 1 Ack = \"early\"" "$RS"
