#!/bin/bash
# isolate_cores.sh apply|restore|show [HOST ...] - keep the bench cores of every host to the bench, at run time.
#
# 2026-10-15, the tail floor: at 10 % load SSR's p99.9 was 12.3-12.8 us on -11 and -12 but 8.9 us on -13,
# same protocol and hardware. Traced on the bench cores during a run: on -11 the NIC's queue interrupts
# (mqnic0-13, -37 on the consumer core, ~790/s each; mqnic0-38 on the producer's) - the affinity set on
# 2026-10-11 does not survive a reflash or a driver reload; on -12 daemons and unbound kworkers
# (containerd, kworker/u98, syslog-ng) scheduled onto the producer's and the workers' cores; -13 clean.
# This moves every interrupt that can be moved off the bench cores, keeps system.slice (the daemons) and
# the unbound workqueues off them, and leaves user.slice alone (the bench runs there). Nothing persists:
# a reboot undoes it, and `restore` puts back what `apply` saved in /var/tmp/$USER/isolate/.
# Not done (the boot line is lab-managed): isolcpus / nohz_full / rcu_nocbs; the per-CPU kworkers and
# the local timer stay.
#
# Bench cores by host: the cores every system's bench uses there (consumer, producer, two workers).
set -u
ACT=${1:?usage: isolate_cores.sh apply|irq|restore|reset|show [HOST ...]}; shift
HOSTS=${*:-inet-p4lab-11 inet-p4lab-12 inet-p4lab-13}
declare -A BENCH=([inet-p4lab-11]=31,33,35,37 [inet-p4lab-12]=31,33,35,37 [inet-p4lab-13]=39,41,43,45
                  [inet-p4lab-14]=31,33,35,37 [inet-p4lab-gpu-01]=8,10,12,14 [inet-p4lab-gpu-02]=8,10,12,14)
# ISO_CORES="host=c,c,... host=..." replaces the map for those hosts (another system's cores: Mu's ThreadBank A
# 0,2,..,10 and its proposer 12 on -14 / gpu-01 / gpu-02, docs/xtraffic.md). restore needs the same hosts only.
for hc in ${ISO_CORES:-}; do BENCH[${hc%%=*}]=${hc#*=}; done
on() { if [ "$1" = "$(hostname)" ]; then bash -c "$2"; else ssh -o BatchMode=yes "$1" "$2"; fi; }
for h in $HOSTS; do
    b=${BENCH[$h]:?no bench cores for $h}
    on "$h" "B=$b; ACT=$ACT; "'
        S=/var/tmp/$USER/isolate; mkdir -p $S
        n=$(nproc --all)
        rest=$(python3 -c "b={int(x) for x in \"$B\".split(\",\")}; print(\",\".join(str(c) for c in range($n) if c not in b))")
        case $ACT in
        apply)
            [ -f $S/irq.saved ] || for d in /proc/irq/[0-9]*; do echo "$(basename $d) $(cat $d/smp_affinity_list)"; done > $S/irq.saved
            moved=0; stuck=0
            for d in /proc/irq/[0-9]*; do echo $rest | sudo -n tee $d/smp_affinity_list >/dev/null 2>&1 && moved=$((moved+1)) || stuck=$((stuck+1)); done
            [ -f $S/wq.saved ] || cat /sys/devices/virtual/workqueue/cpumask > $S/wq.saved
            # the cpumask format of the kernel: hex in 32-bit groups, most significant first, comma-separated
            mask=$(python3 -c "m=sum(1<<c for c in range($n) if c not in {int(x) for x in \"$B\".split(\",\")}); k=($n+31)//32; print(\",\".join(format((m>>(32*i))&0xffffffff, \"08x\" if i<k-1 else \"x\") for i in reversed(range(k))))")
            echo $mask | sudo -n tee /sys/devices/virtual/workqueue/cpumask >/dev/null
            sudo -n systemctl set-property --runtime system.slice AllowedCPUs=$rest
            echo "$(hostname): bench cores $B kept: $moved IRQs moved ($stuck cannot be), workqueue mask $mask, system.slice AllowedCPUs=$rest" ;;
        irq)
            # only the interrupts: the condition the bench cores were chosen for on 2026-10-11 (no NIC
            # vector on them), which a reflash or a driver reload undoes; nothing saved, nothing else moved
            moved=0; stuck=0
            for d in /proc/irq/[0-9]*; do
                cur=$(cat $d/smp_affinity_list)
                hit=$(python3 -c "import sys; b={int(x) for x in \"$B\".split(\",\")}; c=set()
for p in \"$cur\".split(\",\"):
    lo, _, hi = p.partition(\"-\"); c |= set(range(int(lo), int(hi or lo) + 1))
print(1 if c & b else 0)")
                [ "$hit" = 1 ] || continue
                echo $rest | sudo -n tee $d/smp_affinity_list >/dev/null 2>&1 && moved=$((moved+1)) || stuck=$((stuck+1))
            done
            echo "$(hostname): bench cores $B: $moved IRQs moved off them ($stuck cannot be)" ;;
        restore)
            [ -f $S/irq.saved ] && while read i a; do echo $a | sudo -n tee /proc/irq/$i/smp_affinity_list >/dev/null 2>&1; done < $S/irq.saved
            [ -f $S/wq.saved ] && cat $S/wq.saved | sudo -n tee /sys/devices/virtual/workqueue/cpumask >/dev/null
            sudo -n systemctl set-property --runtime system.slice AllowedCPUs=
            rm -f $S/irq.saved $S/wq.saved
            echo "$(hostname): restored" ;;
        reset)
            # the hosts as a fresh driver probe leaves them (E10, 2026-10-17: natural noise, the author decided):
            # every interrupt back to its driver hint, else the kernel default (no irqbalance on these hosts),
            # every CPU for the unbound workqueues, system.slice unrestricted; saved state dropped
            n=0; all=$(cat /proc/irq/default_smp_affinity)
            for d in /proc/irq/[0-9]*; do
                h=$(cat $d/affinity_hint 2>/dev/null | tr -d ",0")
                if [ -n "$h" ]; then v=$(cat $d/affinity_hint); else v=$all; fi
                echo $v | sudo -n tee $d/smp_affinity >/dev/null 2>&1 && n=$((n+1))
            done
            python3 -c "n=$(nproc --all); m=(1<<n)-1; k=(n+31)//32; print(\",\".join(format((m>>(32*i))&0xffffffff, \"08x\" if i<k-1 else \"x\") for i in reversed(range(k))))" | sudo -n tee /sys/devices/virtual/workqueue/cpumask >/dev/null
            sudo -n systemctl set-property --runtime system.slice AllowedCPUs=
            rm -f $S/irq.saved $S/wq.saved
            echo "$(hostname): reset: $n IRQs to their hint / default ($all), workqueue $(cat /sys/devices/virtual/workqueue/cpumask), system.slice unrestricted" ;;
        show)
            echo "$(hostname): bench cores $B; IRQs on them: $(for c in ${B//,/ }; do awk -v c=$c "NR>1 && \$(c+2)>0 && \$1 ~ /^[0-9]+:/{n++} END{print n+0}" /proc/interrupts; done | tr "\n" " ")(nonzero counters, since boot); workqueue $(cat /sys/devices/virtual/workqueue/cpumask); system.slice $(systemctl show -p AllowedCPUs system.slice)" ;;
        esac'
done
