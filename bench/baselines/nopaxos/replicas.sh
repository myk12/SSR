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
# N (default 3, 2026-10-23: the scalability runs): the first N replicas of REPLICAS below. For N > 3 the
# config (f = (N-1)/2) and a copy of ssr-topo.yaml whose nopaxos.replicas name those N cards (the switch's
# multicast group) are generated into bench/build/nopaxos/; the clients stay on the first three hosts.
N=${N:-3}
BIN=$NB/NOPaxos/bench/replica
LIB=$NB/compat-lib
ME=$(hostname)

# BUSY=1 (default) runs the replicas busy-polling (env NOPAXOS_BUSY_POLL,
# lib/udptransport.h); BUSY=0 the original epoll loop.
# Before the replicas start: the group address goes on the replica's p1 (a local address, so the replica
# can bind it) and the client's p2 gets a permanent neighbour for it at ff:ff:ff:ff:ff:ff (the switch
# sequences and multicasts by IP and port; set by hand until 2026-10-15, lost whenever the netns step
# rebuilt the namespaces); every replica NIC delivers into ONE receive queue
# (RSS indirection all to queue 0), so requests reach the replica in the order
# the switch sequenced them (with 32-48 queues, requests of three clients were
# spread over cores and the replicas crashed together, 2026-10-07); and the
# switch's sequence register is cleared (ops.tofino_setup --mode nopaxos_flat;
# a register that kept counting makes restarted replicas see only gaps).
BUSY=${BUSY:-1}
# SYNC_MS: the leader's sync interval (nopaxos/replica.h SYNC_TIMEOUT); 10 instead of the
# original 1000 spreads the followers' execution into short pauses.
SYNC_MS=${SYNC_MS:-10}
# KV=1 (2026-11-03, docs/kvstore.md): every replica runs SSR's key-value store (NOPAXOS_KV, bench/replica.cc's
# KVApp) with KV_PARTS / KV_KEYS / KV_ZIPF / KV_READ (the clients' too: openloop_point.sh), its apply threads on
# the host's cores below the replica's and the clients' (KV_CORES); stop prints its KVSUMMARY into replica<i>.log
# and writes /var/tmp/$USER/nopaxos/kv.<i>.digest
KV=${KV:-0}
KVENV="NOPAXOS_KV=$KV NOPAXOS_KV_PARTS=${KV_PARTS:-8} NOPAXOS_KV_KEYS=${KV_KEYS:-10000000} NOPAXOS_KV_ZIPF=${KV_ZIPF:-0.99} NOPAXOS_KV_READ=${KV_READ:-50} NOPAXOS_KV_OUT=/var/tmp/$USER/nopaxos/kv"
KV_CORES=${KV_CORES:-17,19,21,23,25,27,29,37}
FABRIC=${NCS_FABRIC:-$HOME/ncs-fabric}          # the switch tooling (ops.tofino_setup) stays in ncs-fabric

# replica index -> host, p1 namespace, core: SSR's three hosts and cards since 2026-10-15 (were -14 /
# gpu-01 / gpu-02); the core is the first of the host's bench cores (bench/scripts/isolate_cores.sh: on the
# NIC's NUMA node, no interrupt on it), the clients take the next two
# (the six cards in SSR's manifest6.yaml order; the GPU servers' bench core is 8)
ALL_REPLICAS=(
  "inet-p4lab-12 fpga2_p1 31"
  "inet-p4lab-13 fpga3_p1 39"
  "inet-p4lab-11 fpga1_p1 31"
  "inet-p4lab-gpu-01 fpga5_p1 8"
  "inet-p4lab-gpu-02 fpga6_p1 8"
  "inet-p4lab-14 fpga4_p1 31"
)
REPLICAS=("${ALL_REPLICAS[@]:0:$N}")
TOPO=ssr-topo.yaml
if [ "$N" != 3 ]; then
	CONF=$NB/cluster_n$N.conf TOPO=$NB/ssr-topo_n$N.yaml
	{ echo "f $(( (N - 1) / 2 ))"
	  for r in "${REPLICAS[@]}"; do read -r host ns core <<< "$r"; c=${ns%_p1}; echo "replica 177.0.${c#fpga}.1:12000"; done
	  echo "multicast 177.0.0.255:12000"; } > "$CONF"
	python3 - "$FABRIC/ssr-topo.yaml" "$TOPO" "${REPLICAS[@]}" <<'PY'
import sys, yaml
src, dst, reps = sys.argv[1], sys.argv[2], sys.argv[3:]
t = yaml.safe_load(open(src))
t["nopaxos"]["replicas"] = [{"id": "replica%d" % i, "endpoint": r.split()[1][:-3], "iface": "p1"} for i, r in enumerate(reps)]
yaml.safe_dump(t, open(dst, "w"), sort_keys=False)
PY
fi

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
	(cd "$FABRIC" && .venv/bin/python -m ops.tofino_setup --topo "$TOPO" --p4-prog nopaxos_tofino --mode nopaxos_flat 2>&1 | grep -E "cleared|ERROR") || { echo "switch reset failed"; exit 1; }
	for i in "${!REPLICAS[@]}"; do
		read -r host ns core <<< "${REPLICAS[$i]}"
		W=/var/tmp/$USER/nopaxos
		on "$host" "mkdir -p $W/lib && cp $BIN $W/replica && cp $CONF $W/cluster.conf && cp $LIB/*.so* $W/lib/ || exit 1;
			IF=\$(sudo -n ip netns exec $ns ip -br link | awk '\$1 != \"lo\" {print \$1}' | head -1); sudo -n ip netns exec $ns ethtool -X \$IF equal 1 || exit 1;
			sudo -n ip netns exec $ns ip addr replace 177.0.0.255/32 dev \$IF || exit 1;
			cns=${ns%_p1}_p2; CIF=\$(sudo -n ip netns exec \$cns ip -br link | awk '\$1 != \"lo\" {print \$1}' | head -1);
			sudo -n ip netns exec \$cns ip neigh replace 177.0.0.255 lladdr ff:ff:ff:ff:ff:ff dev \$CIF nud permanent || exit 1;
			sudo -n ip netns exec $ns env LD_LIBRARY_PATH=$W/lib NOPAXOS_BUSY_POLL=$BUSY NOPAXOS_SYNC_MS=$SYNC_MS $KVENV NOPAXOS_KV_CORES=$KV_CORES taskset -c $core $W/replica -c $W/cluster.conf -i $i -m nopaxos \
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
