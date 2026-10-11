#!/bin/bash
# run_st.sh BENCH PAYLOAD OUTSTANDING TAG - one run of Mu's standalone benchmark
# (crash-consensus/demo/using_conan_fully: main-st = throughput, main-st-lat =
# latency) on the SSR testbed's RDMA hosts, as Mu's README runs it:
#   process 1 (leader) inet-p4lab-14 mlx5_1, 2 inet-p4lab-gpu-01 rocep66s0f1,
#   3 inet-p4lab-gpu-02 mlx5_1; the registry is memcached on 177.2.2.1:9999 (-14).
# The GPU servers have one NUMA node (no numactl there); -14 binds to node 0,
# the NIC's. All three start together; when the leader's process ends, the followers are
# stopped (by their PIDs). Output: bench/build/mu/results/TAG/ (the leader's dump file and the
# three logs).
set -u
BENCH=$1 PAYLOAD=$2 OUT=$3 TAG=$4
MU=$(cd "$(dirname "$0")" && pwd)
MB=$(realpath -m "$MU/../../build/mu")      # Mu's products: bench/build/mu
BIN=$MB/mu/crash-consensus/demo/using_conan_fully/build/bin/$BENCH
RES=$MB/results/$TAG
mkdir -p "$RES"
ENV="export DORY_REGISTRY_IP=177.2.2.1:9999 LD_LIBRARY_PATH=$MB/local/root/usr/lib/x86_64-linux-gnu"

# a fresh registry for every run (Mu's README: "start (or restart if already running)")
source "$MU/env.sh"
printf 'flush_all\r\nquit\r\n' | timeout 3 bash -c 'exec 3<>/dev/tcp/177.2.2.1/9999; cat >&3; cat <&3' >/dev/null

start_remote() {   # host id device -> prints the remote PID
    ssh -o BatchMode=yes "$1" "$ENV DORY_DEVICE=$3; cd $RES; nohup $BIN $2 $PAYLOAD $OUT \
        > $RES/node$2.log 2>&1 < /dev/null & echo \$!"
}
P2=$(start_remote inet-p4lab-gpu-01 2 rocep66s0f1)
P3=$(start_remote inet-p4lab-gpu-02 3 mlx5_1)
echo "followers: gpu-01 pid $P2, gpu-02 pid $P3"
cd "$RES"
( eval "$ENV DORY_DEVICE=mlx5_1"; timeout 600 numactl --membind 0 "$BIN" 1 "$PAYLOAD" "$OUT" > node1.log 2>&1 )
echo "leader exit $?"
ssh inet-p4lab-gpu-01 "kill $P2" 2>/dev/null
ssh inet-p4lab-gpu-02 "kill $P3" 2>/dev/null
tail -n 3 node1.log
ls -la "$RES"
