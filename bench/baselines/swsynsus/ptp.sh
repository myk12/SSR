#!/bin/bash
# ptp.sh start|stop|status: PTP over the RDMA cards' own ports, for SW-Synsus.
#
# SW-Synsus's clock is the ConnectX port's own PHC (sw-synsus --phc), kept in step by
# this ptp4l, so SW-Synsus needs neither the FPGA cards nor synsusd. The RDMA ports
# sit in the switch's `rdma` domain (testbed/manifest.yaml), which forwards PTP.
#
# The grandmaster is the first node of NODES below, S6's card: a
# grandmaster never adjusts its own PHC, and on the GPU servers the same
# ConnectX's other port belongs to the lab's NCCL PTP (ptp4l-nccl on
# ens5f0np0) - whether the two ports' clocks share hardware is not known, so
# ours must never steer it. The others are slave-only. Our own domain number
# and socket (/var/run/ptp4l-rdma), no phc2sys: no system clock is touched.
#
# tx_port_ts on (mlx5 private flag of our own RDMA port): by default a send's
# hardware stamp is taken when the NIC processes the descriptor, before the
# frame waits in the port's queue behind the bulk traffic; under selfint's
# load that early stamp made the path look asymmetric and the slave's offset
# went from 10 ns rms to 150-1400 ns. With the flag the PTP frames go through
# a queue stamped at the port.
set -u
# host, RDMA device (its port's PHC is the clock), role
NODES=(
  "replica-s6 mlx5_1 gm"
  "replica-s4     mlx5_1 slave"
  "replica-s3     mlx5_1 slave"
  "replica-s5 rocep66s0f1 slave"
)
# S5 (rdma3) joined 2026-10-14 for SW-Synsus's four-node runs; the author has since released
# the GPU servers' NCCL PTP (2026-10-13), so a slave on S5's port 1 is allowed.
# PTP_HOSTS="host:dev:role ..." replaces the list (2026-10-26, E14's senders without a GPU server: S4 the
# grandmaster, S3 the slave that also holds a Synsus card for the offset between the domains).
if [ -n "${PTP_HOSTS:-}" ]; then NODES=(); for x in $PTP_HOSTS; do NODES+=("${x//:/ }"); done; fi
DOMAIN=24
UDS=/var/run/ptp4l-rdma
LOG='/var/tmp/$USER/swsynsus/ptp4l.log'
ME=$(hostname)
on() { if [ "$1" = "$ME" ]; then bash -c "$2"; else ssh -o BatchMode=yes "$1" "$2"; fi; }
ifc() { echo "\$(ls /sys/class/infiniband/$1/device/net/)"; }
PTP4L='$(command -v ptp4l || echo /usr/sbin/ptp4l)'
PMC='$(command -v pmc || echo /usr/sbin/pmc)'

case ${1:-status} in
start)
	for n in "${NODES[@]}"; do
		read -r h d role <<< "$n"
		opt=$([ "$role" = gm ] && echo "--priority1 100" || echo "-s")
		on "$h" "i=$(ifc $d); sudo -n /usr/sbin/ethtool --set-priv-flags \$i tx_port_ts on; mkdir -p /var/tmp/\$USER/swsynsus; if pgrep -f '[p]tp4l -i '\$i' ' >/dev/null; then echo \"$h: ptp4l on \$i already runs\"; else
			sudo -n nohup $PTP4L -i \$i -H -2 --domainNumber $DOMAIN --uds_address $UDS --logSyncInterval -4 $opt -m > $LOG 2>&1 < /dev/null &
			echo \"$h: ptp4l on \$i ($role)\"; fi"
	done ;;
stop)
	for n in "${NODES[@]}"; do
		read -r h d role <<< "$n"
		on "$h" "i=$(ifc $d); sudo -n pkill -TERM -f '[p]tp4l -i '\$i' ' && echo \"$h: stopped\" || echo \"$h: none\""
	done ;;
status)
	for n in "${NODES[@]}"; do
		read -r h d role <<< "$n"
		on "$h" "i=$(ifc $d); echo \"$h \$i ($role): \$(sudo -n $PMC -u -b 0 -d $DOMAIN -s $UDS 'GET TIME_STATUS_NP' 2>/dev/null | grep -E 'master_offset|gmIdentity' | tr -s ' ' | tr '\n' ' ')\""
	done ;;
*) echo "usage: $0 start|stop|status"; exit 2 ;;
esac
