#!/bin/bash
# noise_run.sh - one system at one load under a ladder of controlled host interference (synsus-noise, bench/noise.c).
#
#   noise_run.sh SYSTEM EXPERIMENT/TAG SECONDS LOAD HOSTS LEVEL=SPEC ...
#
# SYSTEM synsus (scripts/sweep.sh; SYNSUS_CFG, SYNSUS_CAP, CONTINUE_ON_HALT pass through) or wvr
# (baselines/waverunner/raft_sweep.sh; WVR_CAP = its capacity argument, HOSTS / CARDS / MACS / IPS / PREFER pass
# through). For each LEVEL in order: start synsus-noise on every host of HOSTS (comma-separated) with SPEC, run the
# system's sweep at LOAD for SECONDS into EXPERIMENT/<stamp>_TAG_LEVEL, stop the noise by its PID, keep its
# NOISE lines in noise_<host>.txt of that run and the spec in meta.txt. SPEC "none" = no noise (the reference
# point; run it first and last to see drift of the background).
#
# SPEC is synsus-noise's arguments without --cpus / --seconds / --pidfile, plus WHERE as the first word:
#   @cons @prod @w1 @w2      one of the bench's cores (the same cores on both systems: Synsus's --cpu C gives
#                            consumer C, producer C+2, workers C+4 / C+6; wvr-raft's --cores P,C,R,X = C+2,C,C+4,C+6)
#   @bench                   all four
#   @sib:ROLE                the SMT sibling of ROLE's core (ROLE one of the above, or bench)
#   @mem:N                   N cores of the bench's NUMA node outside the bench's cores and their siblings, the
#                            highest first, one a physical core
# e.g.  cpu50x1k='@prod --mode cpu --burst-us 50 --rate 1000 --poisson'
#       mem20='@mem:4 --mode mem --gbps 5'          (4 threads x 5 GB/s of copy traffic)
#
# NOISE_DELAY seconds (default 0 for synsus, 6 for wvr): synsus-noise waits that long before the noise starts, so it
# begins with the load and not during the system's start-up. Waverunner's schedule starts 4 s after raft_sweep
# launches the replicas, after its first elections; noise on the leader's host during them can move the
# leadership elsewhere (seen 2026-10-20: noise on S1's core 31 from before the start, S4 won the first election
# and the noise then sat on a follower). For wvr the script also names the replica that led (the one whose bench
# proposed) and marks the level INVALID in its output and meta.txt (noise_valid 0) when that host got no noise.
#
# Run it on one host, as sweep.sh. Every synsus-noise ends by itself SECONDS + 90 s after it started, whatever
# happens to this script; the script also kills it by PID after each level.
set -u
[ $# -ge 6 ] || { sed -n '2,25p' "$0"; exit 2; }
SYSTEM=$1 ET=$2 SECONDS_=$3 LOAD=$4 NHOSTS=${5//,/ }
shift 5
EXP=${ET%%/*} TAG=${ET#*/}
[ -n "${SYNSUS_CFG:-}" ] && export SYNSUS_CFG=$(realpath "$SYNSUS_CFG")             # relative to the caller, not bench/
cd "$(dirname "$0")/.."                                                    # bench/
declare -A BASE=([replica-s2]=31 [replica-s1]=31 [replica-s3]=39 [replica-s4]=31
                 [replica-s5]=8 [replica-s6]=8)              # = sweep.sh's SYNSUS_CPUS, raft_sweep's CORES
on() { if [ "$1" = "$(hostname)" ]; then bash -c "$2"; else ssh -n -o BatchMode=yes "$1" "$2"; fi; }
PIDF=/tmp/synsus_noise.$USER.pid OUTF=/tmp/synsus_noise.$USER.out
DELAY=${NOISE_DELAY:-$([ $SYSTEM = wvr ] && echo 6 || echo 0)}

# WHERE -> a cpu list on host $1 (bench base core $2)
resolve() {
  on "$1" "C=$2; W='$3'"'
    sib() { cut -d, -f1- /sys/devices/system/cpu/cpu$1/topology/thread_siblings_list | tr "," "\n" | grep -vx "$1" | head -1; }
    role() { case $1 in cons) echo $C;; prod) echo $((C+2));; w1) echo $((C+4));; w2) echo $((C+6));;
             bench) echo $C,$((C+2)),$((C+4)),$((C+6));; *) echo "bad role $1" >&2; exit 1;; esac; }
    case $W in
      @sib:*) for c in $(role ${W#@sib:} | tr , " "); do sib $c; done | paste -sd,;;
      @mem:*) n=${W#@mem:}; node=$(ls -d /sys/devices/system/cpu/cpu$C/node* | sed "s/.*node//")
              excl=" "; for c in $C $((C+2)) $((C+4)) $((C+6)); do excl="$excl$c $(sib $c) "; done
              pick=""; k=0
              for c in $(cat /sys/devices/system/node/node$node/cpulist | tr , "\n" | while IFS=- read a b; do seq $a ${b:-$a}; done | sort -rn); do
                case "$excl" in *" $c "*) continue;; esac
                [ $k -lt $n ] || break; pick="$pick,$c"; k=$((k+1)); excl="$excl$c $(sib $c) "
              done; echo ${pick#,};;
      @*) role ${W#@};;
      *) echo "bad WHERE $W" >&2; exit 1;;
    esac'
}

stop_noise() {   # host -> its NOISE lines
  on "$1" "p=\$(cat $PIDF 2>/dev/null); [ -n \"\$p\" ] && sudo -n kill \$p 2>/dev/null; for i in 1 2 3 4 5; do [ -e $PIDF ] || break; sleep 1; done; cat $OUTF 2>/dev/null"
}

for h in $NHOSTS; do on $h "cp ~/Synsus/bench/bin/synsus-noise /tmp/synsus-noise" || exit 1; done
for lv in "$@"; do
  name=${lv%%=*} spec=${lv#*=}
  declare -A CPUS=()
  if [ "$spec" != none ]; then
    where=${spec%% *} args=${spec#* }
    for h in $NHOSTS; do
      CPUS[$h]=$(resolve $h ${BASE[$h]} "$where") || exit 1
      [ -n "${CPUS[$h]}" ] || { echo "no cpus for $where on $h"; exit 1; }
      on $h "sudo -n rm -f $PIDF $OUTF; setsid sudo -n /tmp/synsus-noise $args --cpus ${CPUS[$h]} --delay $DELAY --seconds $((SECONDS_ + 90)) --pidfile $PIDF </dev/null >$OUTF 2>&1 &"
      for i in 1 2 3 4 5 6 7 8 9 10; do on $h "[ -s $PIDF ]" && break; sleep 0.5; done
      on $h "[ -s $PIDF ]" || { echo "synsus-noise did not start on $h:"; on $h "cat $OUTF"; exit 1; }
    done
    echo "== $name: $spec on $(for h in $NHOSTS; do printf '%s[%s] ' $h ${CPUS[$h]}; done)"
  else
    echo "== $name: no noise"
  fi
  if [ $SYSTEM = synsus ]; then
    scripts/sweep.sh $EXP/${TAG}_$name $SECONDS_ $LOAD > /tmp/noise_run.$USER.log 2>&1
    OUT=$(sed -n 's/^done: //p' /tmp/noise_run.$USER.log)
    grep -E "^ *replica-s" /tmp/noise_run.$USER.log | cut -c1-160
  else
    baselines/waverunner/raft_sweep.sh $EXP/${TAG}_$name ${WVR_CAP:?WVR_CAP} $LOAD:$SECONDS_ > /tmp/noise_run.$USER.log 2>&1
    OUT=$(tail -1 /tmp/noise_run.$USER.log)
    grep -E "^load" /tmp/noise_run.$USER.log | cut -c1-200
  fi
  valid=1
  if [ $SYSTEM = wvr ] && [ -d "$OUT" ] && [ "$spec" != none ]; then
    lead=$(grep -l "proposer=1" "$OUT"/*_$LOAD.out 2>/dev/null | head -1 | xargs -r basename | sed "s/_$LOAD.out//")
    case " $NHOSTS " in *" $lead "*) echo "   leader: $lead (noised)";;
      *) valid=0; echo "   INVALID: the leader was ${lead:-unknown}, not a host with noise";; esac
  fi
  [ -d "$OUT" ] && [ $(wc -l < "$OUT/sweep.tsv") -gt 1 ] || { echo "the run failed: $(tail -3 /tmp/noise_run.$USER.log)"; for h in $NHOSTS; do stop_noise $h >/dev/null; done; exit 1; }
  [ -d "$OUT" ] || { echo "no run directory: $(tail -3 /tmp/noise_run.$USER.log)"; for h in $NHOSTS; do stop_noise $h >/dev/null; done; exit 1; }
  cp /tmp/noise_run.$USER.log "$OUT/run.out"
  if [ "$spec" != none ]; then
    for h in $NHOSTS; do stop_noise $h > "$OUT/noise_$h.txt"; grep "NOISE total" "$OUT/noise_$h.txt" | sed "s/^/  $h: /" | cut -c1-200; done
  fi
  { echo "noise    $name: ${spec} (delay ${DELAY} s)"
    [ $valid = 1 ] || echo "noise_valid 0 (the leader got no noise)"
    [ "$spec" != none ] && echo "noise_on $(for h in $NHOSTS; do printf '%s[%s] ' $h ${CPUS[$h]}; done)"
    for h in $NHOSTS; do echo "bg       $h: load $(on $h 'cut -d" " -f1-3 /proc/loadavg'); others $(on $h 'ps -eo user,pcpu,comm --sort=-pcpu | awk "NR>1 && \$1!=\"$USER\" && \$1!=\"root\" && \$2>5 {printf \"%s %s %s; \", \$1, \$2, \$3}" | head -c 200')"; done
  } >> "$OUT/meta.txt"
  echo "   -> $OUT"
done
