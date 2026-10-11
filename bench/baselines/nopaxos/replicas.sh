#!/bin/bash
# replicas.sh start|stop|status - the three NOPaxos replicas of cluster.conf.
#
# Replica i runs on the host of the i-th "replica" line, in that card's p1
# namespace (fpgaN_p1, where the group address 177.0.0.255/32 is a local
# address so the replica can bind it), pinned to one core, as root (netns).
# The GPU servers (Debian 13) lack two of the binary's libraries
# (libprotobuf.so.23, libcrypto.so.1.1): bench/build/nopaxos/compat-lib has the copies from
# inet-p4lab-14, used through LD_LIBRARY_PATH; nothing is installed on the hosts.
# Root cannot read the NFS tree (root squash; the experiment is not world-
# readable), so `start` first copies the binary, the config and compat-lib to
# /var/tmp/$USER/nopaxos/ on each host and runs from there.
# Logs: /var/tmp/$USER/nopaxos/replica<i>.log on each host. Processes are matched by
# name (pkill -x replica): -f on the binary path also matched the shell running it.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
NB=$(realpath -m "$HERE/../../build/nopaxos")      # NOPaxos's products: bench/build/nopaxos
CONF=$HERE/cluster.conf
BIN=$NB/NOPaxos/bench/replica
LIB=$NB/compat-lib
ME=$(hostname)

# BUSY=1 (default) runs the replicas busy-polling (env NOPAXOS_BUSY_POLL,
# lib/udptransport.h); BUSY=0 the original epoll loop.
# Before the replicas start: every replica NIC delivers into ONE receive queue
# (RSS indirection all to queue 0), so requests reach the replica in the order
# the switch sequenced them (with 32-48 queues, requests of three clients were
# spread over cores and the replicas crashed together, 2026-10-07); and the
# switch's sequence register is cleared (ops.tofino_setup --mode nopaxos_flat;
# a register that kept counting makes restarted replicas see only gaps).
BUSY=${BUSY:-1}
# SYNC_MS: the leader's sync interval (nopaxos/replica.h SYNC_TIMEOUT); 10 instead of the
# original 1000 spreads the followers' execution into short pauses.
SYNC_MS=${SYNC_MS:-10}
FABRIC=${NCS_FABRIC:-$HOME/ncs-fabric}          # the switch tooling (ops.tofino_setup) stays in ncs-fabric

# replica index -> host, p1 namespace, core (the NIC's NUMA node on -14; any
# quiet core on the single-node GPU servers)
REPLICAS=(
  "inet-p4lab-14     fpga5_p1 43"
  "inet-p4lab-gpu-01 fpga7_p1 13"
  "inet-p4lab-gpu-02 fpga8_p1 13"
)

on() {   # host command
	if [ "$1" = "$ME" ]; then bash -c "$2"; else ssh -o BatchMode=yes "$1" "$2"; fi
}

# Stop every replica and wait until it is gone (SIGKILL after 2 s): a replica
# still alive while the others restart drags them into its old view (a replica
# busy sending a 20k-fragment state transfer outlived a 0.3 s wait, its binary
# could not be replaced, and the new replicas state-transferred 1.5 M ops from
# it; 2026-10-07).
KILL='sudo -n pkill -x replica; for k in $(seq 20); do pgrep -x replica > /dev/null || break; sleep 0.1; done; pgrep -x replica > /dev/null && sudo -n pkill -9 -x replica; for k in $(seq 20); do pgrep -x replica > /dev/null || break; sleep 0.1; done; ! pgrep -x replica > /dev/null'
stop_all() {
	for i in "${!REPLICAS[@]}"; do
		read -r host ns core <<< "${REPLICAS[$i]}"
		on "$host" "$KILL" && echo "$host: replica $i stopped" || { echo "$host: replica $i would not die"; return 1; }
	done
}

case "${1:-status}" in
start)
	stop_all || exit 1
	(cd "$FABRIC" && .venv/bin/python -m ops.tofino_setup --p4-prog nopaxos_tofino --mode nopaxos_flat 2>&1 | grep -E "cleared|ERROR") || { echo "switch reset failed"; exit 1; }
	for i in "${!REPLICAS[@]}"; do
		read -r host ns core <<< "${REPLICAS[$i]}"
		W=/var/tmp/$USER/nopaxos
		on "$host" "mkdir -p $W/lib && cp $BIN $W/replica && cp $CONF $W/cluster.conf && cp $LIB/*.so* $W/lib/ || exit 1;
			IF=\$(sudo -n ip netns exec $ns ip -br link | awk '\$1 != \"lo\" {print \$1}' | head -1); sudo -n ip netns exec $ns ethtool -X \$IF equal 1 || exit 1;
			sudo -n ip netns exec $ns env LD_LIBRARY_PATH=$W/lib NOPAXOS_BUSY_POLL=$BUSY NOPAXOS_SYNC_MS=$SYNC_MS taskset -c $core $W/replica -c $W/cluster.conf -i $i -m nopaxos \
				> /var/tmp/$USER/nopaxos/replica$i.log 2>&1 < /dev/null & disown; sleep 0.5;
			pgrep -x replica > /dev/null && echo '$host: replica $i started (core $core)' || { echo '$host: replica $i FAILED'; tail -5 /var/tmp/$USER/nopaxos/replica$i.log; }"
	done ;;
stop)
	stop_all ;;
status)
	for i in "${!REPLICAS[@]}"; do
		read -r host ns core <<< "${REPLICAS[$i]}"
		on "$host" "pgrep -x replica > /dev/null && echo '$host: replica $i running' || echo '$host: replica $i not running'; tail -2 /var/tmp/$USER/nopaxos/replica$i.log 2>/dev/null"
	done ;;
*) echo "usage: $0 start|stop|status"; exit 1 ;;
esac
