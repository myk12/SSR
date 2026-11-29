// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * synsusd - the control plane's foothold on one host.
 *
 * One gRPC service over /dev/synsusN (synsus_dev.h). It remembers the run id and
 * membership it was handed at Prepare and, on disk, what the restart decision
 * needs (RECOVERY below); everything else in a reply is read back from the
 * driver on the spot, so synsusctl sees the hardware and not a copy of it. There
 * is no state machine here: the core's own state (disabled / armed /
 * activation pending / running / halted) is the state.
 *
 *   Prepare(run_id, membership, live, [round_offset])
 *                                promise run_id (refused unless above every id
 *                                seen; on disk before the reply); live: stay
 *                                in; else DISABLE, [CONFIGURE O], REBOOT,
 *                                ENABLE so that CUR_ROUND is live for whoever
 *                                picks E
 *   Start(run_id, E, decisions, through, fresh)
 *                                only for the run promised last, not on a
 *                                halted core, a pending activation or the run
 *                                already running; fresh = a new log; decisions
 *                                to disk, ACTIVATE, wait until the run is in
 *   Stop()                       DISABLE (a leave at the next boundary)
 *   GetStatus()                  identity + SYNSUS_IOC_GET_STATUS + the record
 *                                stream + ptp4l's view
 *   FetchRounds(from, to)        committed records and pages still in our rings
 *   SetAuto(on) / Hold(on)       the coordinator on / off; keep this node out
 *
 * WHO WE ARE, AND THE ROUND (synsus.cfg). The dataplane is one bitstream for
 * the whole cluster: node id, node count, quorum, source MAC, round length,
 * the round's instants (control frame x, deadline, pre-window end, cutoff),
 * pacing, pipeline depth, ring geometry and the round offset are registers
 * (synsus_csr 0x040-0x084), and synsusd writes them at start-up. It finds its own
 * [nodeN] section by hostname, derives them from [cluster] (round_ns,
 * prop_ns, ctrl_prop_ns, guard_ns, frags_per_round, pipe_depth,
 * ctrl_offset_ns) and the bitstream's BUILD / LIMITS constants - the
 * arithmetic that used to be localparams in synsus_dataplane.v - checks that a
 * round's paced payload fits, and hands the numbers to the driver
 * (SYNSUS_IOC_CONFIGURE). The FPGA derives nothing.
 *
 * THE TWO PORTS (synsus.cfg). Port 0, synsus_iface, carries the Synsus protocol and
 * nothing else; port 1, ctl_iface, carries everything else - PTP, this
 * service, ssh. The testbed keeps every port in its own network namespace
 * (testbed-fabric: fpgaN_p1, fpgaN_p2), so synsusd runs in ctl_iface's namespace -
 * that is where PTP and its listener live - and reaches over into synsus_netns
 * only to bring synsus_iface up (the MAC has to run for the core's frames).
 *
 * THE CLOCK. The whole replica runs on the NIC's PHC: the core reads it for
 * the round ids. Both ports share that one PHC, so PTP on ctl_iface
 * disciplines the clock the core stamps rounds with on synsus_iface. synsusd starts
 * ptp4l detached, with its own log in state_dir: it outlives synsusd and the next
 * synsusd reuses it (start_ptp). phc2sys, a child that dies with us, runs only
 * with [cluster] phc2sys = 1:
 *
 *   ptp4l -i ctl_iface -H -2 --logSyncInterval=N --step_threshold=500ns
 *         --tx_timestamp_timeout=50 --fault_reset_interval=ASAP [-s]
 *                                              hardware timestamps, L2; -s
 *                                              unless this node is the
 *                                              cluster's grandmaster
 *   phc2sys -s ctl_iface -c CLOCK_REALTIME -w  only with [cluster] phc2sys = 1
 *
 * phc2sys is OFF by default (2026-10-05). CLOCK_REALTIME is the machine's,
 * not ours: on the lab hosts ntpd steers it, and on the GPU servers a lab PTP
 * service (ptp4l-nccl, S5 its grandmaster, CLOCK_REALTIME its source)
 * depends on it - our phc2sys fighting it dragged that whole PTP domain by
 * up to 2 s. Nothing of ours needs the mirror: the core reads the PHC, and
 * synsus-bench keeps its own CLOCK_MONOTONIC_RAW -> PHC mapping.
 *
 * (mqnic sets the PHC from the system time at probe, so the grandmaster's
 * free-running PHC is roughly wall-clock time; run ids need only that it
 * moves forward.) A thread asks ptp4l (pmc over its management socket);
 * GetStatus passes the last answer up with ptp_stable (port locked, within
 * ptp_max_offset_ns for 3 samples), which the coordinator uses; synsusctl and
 * synsustb gate a manual start on it.
 *
 * The data path is not synsusd's business: an application (synsus-bench, or
 * whatever replaces it) opens the same device and uses write()/read() or
 * mmap() itself.
 *
 *   synsusd [--cfg synsus.cfg] [--dev /dev/synsusN] [--node N]
 *
 * --node overrides the hostname match, for a test on one box. Without --dev
 * the device is the /dev/synsusN on the same card as ctl_iface (a host may hold
 * two Synsus cards): both hang off one PCI device in sysfs.
 */
#include <cmath>
#include "synsus_cfg.h"
#include "synsus_control.grpc.pb.h"

#include <grpcpp/grpcpp.h>

extern "C" {
#include "synsus_dev.h"
}

#include <atomic>
#include <condition_variable>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <map>
#include <mutex>
#include <set>
#include <sstream>
#include <thread>
#include <string>
#include <vector>

#include <dirent.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <net/if.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#include <climits>
#include <chrono>

namespace {

/* A child that dies with us (PDEATHSIG) unless detached, output on our stdout. */
pid_t spawn(std::vector<const char *> argv, const char *log = nullptr)
{
    pid_t pid = fork();

    if (pid == 0) {
        if (log) {
            /* detached, and its output in a file of its own: on our stdout it
             * kept writing at its old offset into the synsusd.log the next synsusd
             * truncated, which made the log sparse and unreadable */
            setsid();
            int fd = open(log, O_WRONLY | O_CREAT | O_APPEND, 0644);
            if (fd >= 0) {
                dup2(fd, 1);
                dup2(fd, 2);
                close(fd);
            }
        } else
            prctl(PR_SET_PDEATHSIG, SIGTERM);
        argv.push_back(nullptr);
        execvp(argv[0], const_cast<char *const *>(argv.data()));
        fprintf(stderr, "exec %s: %s\n", argv[0], strerror(errno));
        _exit(127);
    }
    return pid;
}

/* Is a ptp4l running on iface already (one an earlier synsusd started)? */
static bool ptp4l_running(const char *iface)
{
    DIR *d = opendir("/proc");
    if (!d)
        return false;
    bool found = false;
    while (dirent *e = readdir(d)) {
        if (e->d_name[0] < '1' || e->d_name[0] > '9')
            continue;
        char path[300], buf[512];
        snprintf(path, sizeof path, "/proc/%s/cmdline", e->d_name);
        FILE *f = fopen(path, "r");
        if (!f)
            continue;
        size_t n = fread(buf, 1, sizeof buf - 1, f);
        fclose(f);
        buf[n] = 0;
        bool is_ptp4l = !strcmp(buf, "ptp4l"), on_iface = false;
        for (size_t i = 0; i + 1 < n; i++)
            if (!buf[i] && !strcmp(buf + i + 1, iface))
                on_iface = true;
        if (is_ptp4l && on_iface) {
            found = true;
            break;
        }
    }
    closedir(d);
    return found;
}

/* ptp4l and phc2sys on the control port; see the header. */
bool start_ptp(const char *iface, bool gm, bool phc2sys, const std::string &log, int log_sync)
{
    bool kept = false;
    /* ptp4l outlives synsusd (detached, reused by the next one): a synsusd that
     * dies and comes back finds its clock still locked, instead of waiting
     * seconds for a new ptp4l to converge (F1w, 2026-10-08); synsustb stop stops
     * it. A fast Sync rate (ptp_log_sync_interval, below) for fresh samples
     * after a fault, and a step for an offset over 500 ns: a PHC
     * stepped away (F5) comes back at the next Sync instead of slewing for
     * seconds - a running node's offset is +-20 ns, far below it.
     * tx_timestamp_timeout 50 ms and fault_reset_interval ASAP: with the
     * defaults (1 ms, 2^4 s) the grandmaster missed one TX timestamp while its
     * host sent the incast (E11, 2026-10-19 00:49), went FAULTY for 16 s and
     * MASTER again 6 s later; the slaves free-ran for 22 s, drifted ~0.3 us
     * apart and the cluster could not hold a run for 9 s. */
    if (ptp4l_running(iface)) {
        printf("ptp4l: already running on %s, kept\n", iface);
        kept = true;
    } else {
        /* [cluster] ptp_log_sync_interval: log2 seconds between Syncs, -7 (128 a
         * second) unless set; the slaves follow the grandmaster's rate. 128 against
         * 16 (2026-10-19, 5 NICs, 10 min each): sd 7.2 -> 6.9 ns, samples over
         * 50 ns 78 -> 6.5 per million; 256 a second gained nothing more. */
        static std::string sync_arg;
        sync_arg = "--logSyncInterval=" + std::to_string(log_sync);
        std::vector<const char *> ptp4l = {"ptp4l", "-i", iface, "-H", "-2", "-m", "-q",
                                           sync_arg.c_str(), "--step_threshold=0.0000005",
                                           "--tx_timestamp_timeout=50", "--fault_reset_interval=ASAP"};
        if (!gm)
            ptp4l.push_back("-s");
        spawn(ptp4l, log.c_str());
    }
    if (phc2sys)
        spawn({"phc2sys", "-s", iface, "-c", "CLOCK_REALTIME", "-w", "-m", "-q"});
    return kept;
}

grpc::Status errno_status(const char *what, int err)
{
    return grpc::Status(grpc::StatusCode::INTERNAL, std::string(what) + ": " + std::strerror(-err));
}

/* ptp4l's TIME_STATUS_NP and PORT_DATA_SET, through pmc, from the readiness
 * thread (start_threads), never inline in an RPC: a popen is the whole
 * implementation. On the grandmaster gmPresent is false and gmIdentity is its
 * own clock; on a slave that lost its master gmIdentity falls back to its own
 * clock too, so "locked" needs the port state (SLAVE with gmPresent, or
 * MASTER). */
struct Ptp {
    bool ok = false;
    bool gm_present = false;
    std::string port_state;     /* PORT_DATA_SET portState: MASTER, SLAVE, LISTENING, FAULTY, ... */
    long long offset_ns = 0;
    std::string gm;
};

Ptp ptp_query(const std::string &uds)
{
    Ptp p;
    std::string cmd = "pmc -u -b 0 -s " + uds + " 'GET TIME_STATUS_NP' 'GET PORT_DATA_SET' 2>/dev/null";
    FILE *f = popen(cmd.c_str(), "r");
    char line[256], word[64];
    long long v;

    if (!f)
        return p;
    while (fgets(line, sizeof line, f)) {
        if (sscanf(line, " master_offset %lld", &v) == 1) {
            p.offset_ns = v;
            p.ok = true;
        } else if (sscanf(line, " gmPresent %63s", word) == 1) {
            p.gm_present = !strcmp(word, "true");
        } else if (sscanf(line, " gmIdentity %63s", word) == 1) {
            p.gm = word;
        } else if (sscanf(line, " portState %63s", word) == 1) {
            p.port_state = word;
        }
    }
    pclose(f);
    return p;
}

/* THE ROUND, DERIVED. The inputs are the physical facts in synsus.cfg and the
 * bitstream's own constants (synsus_info); the outputs are the instants the
 * core and the tx engine compare against. docs/round_structure.md 3,
 * docs/count_ack.md 5, docs/rev104.md 3 (pacing) and docs/pipeline.md 2 (D,
 * x) are the argument; bench/scripts/derive.py mirrors this arithmetic:
 *
 *   frame_ns     one fragment on the wire: a page (1024 B since rev106, 2048 in
 *                rev104-105, 4096 before) plus FCS, preamble and inter-frame
 *                gap, 1048 B (83.84 ns at 100G)
 *   ctrl_ns      one 64 B control frame (6)
 *   tx_start     x (ctrl_offset_ns, below; default the settle). Our control
 *                frame carries round cur - D's counts, final once its last
 *                fragment has landed and the tracker has settled - and the
 *                cutoff guarantees that, skew included. Two
 *                terms used to sit here and both are gone: a dead zone of a
 *                whole prop (round_structure.md 2's reasoning from before the
 *                cutoff existed, when payload ran to the boundary; count_ack.md
 *                5 carried it over unexamined and on the board it cost a
 *                one-hop delay per round) and a guard, meant to keep a fast
 *                peer's control frame from reaching us before our own boundary.
 *                That needs the frame to cross the fabric in less than the
 *                clock skew; measured, a control hop is ~1.6 us against a skew
 *                of tens of ns, so the fabric absorbs the skew on its own and
 *                the guard belongs where it is still needed: in the deadline
 *                (2026-10-03, the author's observation). Checked below as
 *                ctrl_prop > 2 guard (and prop > 2 guard).
 *   deadline     a peer's control frame left at its tx_start on a clock up to
 *                guard behind ours, arrived ctrl_prop later, N-1 of them
 *                serialised, and the ladder's settle. ctrl_prop is the CONTROL
 *                frame's one-hop delay, apart from prop: at tx_start the egress
 *                queues are empty (the cutoff saw to that), so a 64 B control
 *                frame crosses in ~1.6 us, while a 1 KiB fragment takes ~1.9-2.0
 *                us and may wait behind another peer's fragment at the
 *                receiver's egress (2026-10-05, 4 KiB: 1.6 against 2.5 us).
 *                Defaults to prop.
 *   prop         the FRAGMENT's one-hop delay UNDER LOAD, egress queueing
 *                included: the loaded maximum plus a margin (1 KiB: max 2.03
 *                us at N = 3, one frame more per extra peer: prop 2150 + (N-3)
 *                x 84). Set from an unloaded figure, a fragment started just
 *                before the cutoff landed after a peer's boundary, that peer's
 *                count fell one short and it halted (2026-10-05, 4 KiB)
 *   pay_gap      after our control frame, before payload: 2*guard + ctrl_ns,
 *                so our payload cannot queue ahead of a late peer's control
 *                frame at a switch egress
 *   pace_period  the rate cap: a fragment every (N-1) frame times (plus
 *                PACE_MARGIN), counted from one fragment's start to the next
 *                one's, so a receiver taking from N-1 peers never exceeds line
 *                rate. Until rev104 the tx engine counted a gap from the
 *                frame's last beat, the bus hands a frame over faster than the
 *                wire takes it, and this had to subtract the bus time; with
 *                (N-2) frame times instead the sender spaced fragments 592 ns
 *                apart instead of 659 (2026-10-06), two peers overfilled a
 *                receiver's port by 12 %, the hop reached 4.6 us at 43
 *                fragments a round, past prop_ns, and a node halted. If the
 *                MAC stalls the period between starts only grows, which is safe
 *   geometry     region_shift, pay_depth_log2, prop_depth_log2: below
 *   cutoff       the last start whose fragment is counted at every peer
 *                before that peer's boundary into R+D
 *   pipe_depth   D (docs/pipeline.md): round R's fragments may arrive until the
 *                boundary into R+D, its ack goes out in R+D's control frame and
 *                R is decided at R+D's deadline. 1 is the round without a
 *                pipeline. The cutoff is the earliest of the arrival bound (D x
 *                round + (x - settle) - frame - prop - guard - settle), our own
 *                wire before the next round (round - frame) and the next
 *                round's control band (round + x - (prop - ctrl_prop), see the
 *                code), so no control frame waits behind one of our fragments.
 *                The control frame is not pipelined: it arrives and is judged
 *                inside its own round
 *
 *   ctrl_offset_ns  x, where in the round our control frame leaves (rev107, docs/pipeline.md
 *                "The control-frame offset x"; default the settle = the round's start).
 *                Round cur - D's counts freeze at x - settle, so the arrival bound
 *                above becomes D x round + (x - settle) - frame - prop - guard -
 *                settle, the deadline moves with x, and the round's payload may
 *                also go out BEFORE the control frame: the pre-window [16,
 *                pre_end), pre_end = x - (prop - ctrl_prop) (no fragment of ours
 *                meets the round's control frames at a receiver's egress) and at
 *                least a frame before x (none still on our wire then). With x at
 *                the settle every formula is the one before.
 *
 * and the checks that used to be $error()s at elaboration. */
synsus_config derive_round(const Cfg &cfg, const synsus_info &info, uint32_t node_id, uint32_t node_count)
{
    const long long round = cfg.num("cluster", "round_ns"), prop = cfg.num("cluster", "prop_ns"),
                    guard = cfg.num("cluster", "guard_ns"), frags = cfg.num("cluster", "frags_per_round");
    const long long ctrl_prop = cfg.s.at("cluster").count("ctrl_prop_ns") ? cfg.num("cluster", "ctrl_prop_ns") : prop;
    const long long depth = cfg.s.at("cluster").count("pipe_depth") ? cfg.num("cluster", "pipe_depth") : 1;
    const long long settle = info.settle_ns, clk = info.clk_mhz, rate = info.line_rate_gbps;
    const long long x = cfg.s.at("cluster").count("ctrl_offset_ns") ? cfg.num("cluster", "ctrl_offset_ns") : settle;
    const long long wire_bits = ((long long)info.page_bytes + 4 + 8 + 12) * 8, ctrl_bits = 64 * 8;   /* + FCS, preamble, IFG */
    const long long frame_ns = (wire_bits + rate - 1) / rate, ctrl_ns = (ctrl_bits + rate - 1) / rate;
    const double PACE_MARGIN = 0.02;   /* the senders' combined rate at 98 % of the port: its queue drains */
    auto cycles = [&](long long ns) { return (ns * clk + 999) / 1000; };
    auto fail = [](const std::string &why) { fprintf(stderr, "synsus.cfg: %s\n", why.c_str()); exit(2); };

    synsus_config c{};
    c.node_id = node_id;
    c.node_count = node_count;
    c.quorum = cfg.s.at("cluster").count("quorum") ? (uint32_t)cfg.num("cluster", "quorum") : node_count / 2 + 1;
    const uint8_t mac[6] = {0x02, 0x53, 0x53, 0x52, 0x00, (uint8_t)node_id};   /* "Synsus", then who */
    memcpy(c.src_mac, mac, 6);
    c.round_ns = round;
    c.rounds_per_sec = 1000000000LL / round;
    c.tx_start_ns = x;
    c.ctrl_deadline_ns = c.tx_start_ns + guard + ctrl_prop + (node_count - 1) * ctrl_ns + settle;
    c.pay_gap = cycles(2 * guard + ctrl_ns);
    /* The rate cap is a period, start to start (rev104; until then a gap after
     * the last beat, and this subtracted the bus time): N-1 senders share a
     * receiver's port at 98 % of it. 43 cycles (172 ns) at N = 3, 1 KiB. */
    c.pace_period = (uint32_t)ceil((double)wire_bits * (node_count - 1) / rate * clk / 1000.0 * (1.0 + PACE_MARGIN));
    /* With a pipeline the last fragments of a round are in flight when the next
     * round's control frames are: a fragment started at s passes a receiver's switch
     * egress at about s + prop, the next round's control frames at round + tx_start
     * + ctrl_prop, and a control frame queued behind a fragment misses its deadline
     * (2 us, D = 3, cutoff 1916: 15-25 k late control frames a node in 10 s and a
     * halt every ~75 ms; the same D with the cutoff at 1684: none, 2026-10-12). So
     * the cutoff stays (prop - ctrl_prop) before the next round's control frame.
     * With D = 1 and x at the settle the arrival bound is the smallest of the three. */
    c.pay_cutoff_ns = std::min({depth * round + (x - settle) - frame_ns - prop - guard - settle, round - frame_ns,
                                round + x - (prop - ctrl_prop)});
    /* The pre-window, with the control frame mid-round (above). Its first
     * fragment can start ~24 ns in (the window opens at 16, registered); one
     * that would not fit a whole pace period is not worth a window. */
    const long long PRE_FIRST_NS = 24;
    long long pre_end = 0;
    if (x > settle) {
        pre_end = std::min(x - (prop - ctrl_prop), x - frame_ns - 16);
        if (pre_end < PRE_FIRST_NS + (long long)c.pace_period * 1000 / clk) pre_end = 0;
    }
    c.pay_pre_end_ns = pre_end;
    c.pipe_depth = depth;
    c.frags_per_round = frags;
    c.probe = cfg.s.at("cluster").count("probe") ? (uint32_t)cfg.num("cluster", "probe") : 1;

    /* When the fragments really start (measured 2026-10-07, 8000/2500/16 under a
     * full ring: 15.27 fragments a round, not 16). The tx engine counts in core
     * cycles, and the core clock is the PCIe user clock: the host's reference is
     * spread-spectrum (down to -0.5 %), so a cycle is 4.00 to 4.02 PHC ns, 340.85
     * on average over a pace period (+2500 ppm, the mean of the spread). Counted
     * in cycles from the start pulse, which comes one cycle after the first core
     * cycle whose offset reaches tx_start (so up to two cycles late): first start
     * = pulse + pay_gap + 1 cycles (148..152 ns at 8000 ns, measured), each next
     * one P cycles later. On top, the core's view of the PHC (Corundum's ToD CDC
     * into that clock) wanders: fragment starts 5 periods apart vary by -19..+22
     * ns (p1..p99). The old model (ctrl_ns + pay_gap_ns + (frags-1) P x 4 ns) put
     * the 16th start 6 ns before the cutoff; it really lands 5248..5278 and
     * missed the cutoff in 3 rounds of 4. A config that fails this check still
     * runs safely (the cutoff is enforced in hardware), it just sends fewer
     * fragments a round than it says, and every load computed from frags is off. */
    const double SSC = 0.005;            /* the longest core cycle, relative */
    const long long TOD_WANDER_NS = 20;  /* the core's ToD against the PHC */
    const long long first_start = c.tx_start_ns + 2 * 1000 / clk + (c.pay_gap + 1) * 1000 / clk;
    const long long period_ns = (long long)c.pace_period * 1000 / clk;     /* start to start, nominal */
    /* the pre-window's share (rev107): starts at PRE_FIRST_NS, one a period
     * (slow core clock), the last before pre_end; the rest goes after the
     * control frame and is checked against the cutoff below */
    const long long n_pre = pre_end ? std::max(0LL, (long long)floor((pre_end - PRE_FIRST_NS - TOD_WANDER_NS) /
                                                                   (period_ns * (1.0 + SSC))) + 1) : 0;
    const long long post = std::max(1LL, frags - n_pre);
    const long long last_start = c.tx_start_ns + 2 * 1000 / clk +
        (long long)ceil((c.pay_gap + 1 + (post - 1) * (double)c.pace_period) * 1000.0 / clk * (1.0 + SSC)) + TOD_WANDER_NS;
    if (node_count < 2 || node_count > info.node_count_max)
        fail("node count must be 2.." + std::to_string(info.node_count_max) + " (the bitstream's LIMITS2[31:24]; the ack vector has 8 bytes)");
    if (node_id >= node_count) fail("node id past the node count");
    if (c.quorum < 1 || c.quorum > node_count) fail("quorum must be 1..N");
    if (1000000000LL % round) fail("round_ns must divide 1e9, or every second ends with a short round");
    /* the registers' widths (synsus_csr CFG WIDTHS, RB 0xA00): every instant in the
     * round [14:0], the rounds a second [18:0], the two cycle counts [7:0]; the
     * instants are all below round_ns (checked below) */
    if (round < 1908 || round > 32767) fail("round_ns must be 1908..32767 (CFG_ROUND_NS [14:0], CFG_ROUNDS_PER_SEC [18:0])");
    if (c.pace_period > 255 || c.pay_gap > 255) fail("the pace period and the skew gap must be below 256 cycles (CFG_PACE_PERIOD, CFG_PAY_GAP [7:0])");
    if (c.ctrl_deadline_ns <= c.tx_start_ns + ctrl_prop) fail("no control frame could ever be in time: raise round_ns or cut prop_ns");
    if (ctrl_prop <= 2 * guard) fail("ctrl_prop_ns must exceed twice guard_ns: the fabric delay is what keeps a fast peer's control frame from arriving before our boundary");
    if (prop <= 2 * guard) fail("prop_ns must exceed twice guard_ns: the fabric delay is what keeps a fast peer's control frame from arriving before our boundary");
    if (c.ctrl_deadline_ns + info.eval_settle_cycles * 1000 / clk + 100 >= round)
        fail("the control deadline plus the evaluation settle leaves no payload period");
    if (c.pay_cutoff_ns <= c.tx_start_ns) fail("the payload cutoff is before the control frame: round_ns is too short");
    if (x < settle || x >= round)
        fail("ctrl_offset_ns must be in [the settle (" + std::to_string(settle) + "), round_ns)");
    if (depth < 1 || depth > (long long)info.pipe_depth_max)
        fail("pipe_depth must be 1.." + std::to_string(info.pipe_depth_max));
    if (frags < 1 || frags > (long long)info.region_pages)
        fail("frags_per_round must be 1.." + std::to_string(info.region_pages) + " (the largest region's pages)");

    /* The rings' geometry for this round (docs/rev104.md 2). A region holds a
     * round's fragments of one node, in a power of two of pages; the payload
     * ring as many rounds as the driver's ring (allocated once, pay_ring_mib)
     * holds, so every round length keeps the same memory and the longest span
     * it can (N = 3, 48 MiB, 1 KiB pages: 4 ms at 4 us / 9 frags, 2 ms at 2 us
     * / 9, 8 us / 44 and 16 us / 79). The proposal ring holds two rounds'
     * fragments plus what the NIC holds, at least 2^6. */
    {
        uint32_t page_shift = 0, pages = 1;
        while ((1u << page_shift) < info.page_bytes) page_shift++;
        while (pages < (uint32_t)frags) pages <<= 1;
        c.region_shift = page_shift;
        while ((1u << (c.region_shift - page_shift)) < pages) c.region_shift++;
        if (c.region_shift > info.region_shift_max)
            fail("a region of " + std::to_string(pages) + " pages is past the bitstream's largest");
        c.pay_depth_log2 = 0;
        while (c.pay_depth_log2 + 1 <= info.pay_depth_log2_max &&
               (((uint64_t)node_count << c.region_shift) << (c.pay_depth_log2 + 1)) <= info.pay_ring_bytes)
            c.pay_depth_log2++;
        if (c.pay_depth_log2 < 4)
            fail("the payload ring holds fewer than 16 rounds at this geometry: load the module with a larger pay_ring_mib");
        /* Local delivery (docs/local_delivery.md): an entry is the host's
         * until its round is decided, D+1 rounds after it was sent at the
         * latest, so those rounds' fragments are in use on top of the NIC's
         * slots and the two rounds of queue the ring held before. */
        const uint32_t want = ((uint32_t)c.pipe_depth + 1 + 2) * (uint32_t)frags + info.prop_slots;
        c.prop_depth_log2 = 6;
        while ((1u << c.prop_depth_log2) < want && c.prop_depth_log2 < info.prop_depth_log2_max) c.prop_depth_log2++;
        if ((1u << c.prop_depth_log2) < want)
            fail("the proposal ring cannot hold D+1 rounds in use, two rounds of queue and the NIC's slots");
        /* An experiment may set the depth itself (the rule's adequacy is what is measured). */
        if (cfg.s.at("cluster").count("prop_ring_log2")) {
            c.prop_depth_log2 = (uint32_t)cfg.num("cluster", "prop_ring_log2");
            if (c.prop_depth_log2 < 1 || c.prop_depth_log2 > info.prop_depth_log2_max)
                fail("prop_ring_log2 must be 1.." + std::to_string(info.prop_depth_log2_max));
        }
    }
    /* No check of the receive stage against the round: under speculative delivery a frame holds its slot only
     * until its DMA write completes, so the stage is sized by the port rate times the DMA turnaround plus the PCIe
     * stalls it should ride out, whatever the round length, depth, N or frags. The rule that stood here,
     * (N-1) x frags x rounds still arriving <= stage slots, sized it as if the NIC held whole rounds (2026-11-23,
     * ~/synsus-results/e19_stage: ~25 slots at line rate, ~87 under a 7.9-us PCIe write stall, 256 built). A full
     * stage drops the frame and counts it (STAGE_FULL): that node halts like after a lost frame, never unsafely. */
    if (frags > n_pre && last_start > c.pay_cutoff_ns)
        fail("a round's paced payload does not fit: the last of " + std::to_string(post) + " fragments after the control frame (" +
             std::to_string(n_pre) + " before it) would start at " +
             std::to_string(last_start) + " ns, past the cutoff at " + std::to_string(c.pay_cutoff_ns) +
             " ns; fewer frags_per_round or a longer round_ns");
    printf("round: %u ns, pipeline depth %u, N %u, quorum %u; ctrl frame at %u, deadline %u, payload [24, %u) + [%lld, %u], %u frags, "
           "pace %u cycles (a fragment every %lld ns), skew gap %u cycles (prop %lld, ctrl_prop %lld, guard %lld, settle %lld, frame %lld ns), probe %s; "
           "payload ring 2^%u-byte regions x 2^%u rounds (%.1f ms), proposal ring 2^%u\n",
           c.round_ns, c.pipe_depth, node_count, c.quorum, c.tx_start_ns, c.ctrl_deadline_ns,
           c.pay_pre_end_ns, first_start, c.pay_cutoff_ns, c.frags_per_round, c.pace_period, period_ns, c.pay_gap,
           prop, ctrl_prop, guard, settle, frame_ns, c.probe ? "on" : "off",
           c.region_shift, c.pay_depth_log2, (double)(1u << c.pay_depth_log2) * round / 1e6, c.prop_depth_log2);
    return c;
}

/* KEEP OFF THE BENCHMARK'S CORES. synsus-bench pins its consumer, producer and
 * workers (--cpu C: C, C+2, C+4, C+6; and, for busy RX, the driver's poller) to
 * cores of the NIC's NUMA node and binds its memory there; synsusd's threads - the
 * record observer waking every 100 us, the heartbeats, the kicks - and phc2sys
 * inherit whatever synsusd has, so synsusd takes cores the bench never uses: every
 * core off the NIC's node, or on a one-node host the lower half of the
 * physical cores and their SMT siblings; then only the first [cluster]
 * synsusd_cores of them (the ones keep_awake spins on). A wake-up on a bench core
 * preempts a pinned thread and shows up in the latency tail (E1's max is host
 * noise, EVALUATION.md 2a). [cluster] synsusd_cpus ("0-11", "0,2,4-7") replaces
 * the candidate set; synsusd_cores still applies. A ptp4l kept from an earlier
 * synsusd keeps that one's mask. */
std::vector<int> pin_off_bench(const std::string &dev_path, const std::string &spec, int ncores)
{
    cpu_set_t set;
    CPU_ZERO(&set);
    const int ncpu = (int)sysconf(_SC_NPROCESSORS_CONF);
    if (!spec.empty()) {
        std::string s = spec;
        for (size_t pos = 0; pos <= s.size();) {
            size_t e = s.find(',', pos);
            std::string part = s.substr(pos, e == std::string::npos ? std::string::npos : e - pos);
            int a, b;
            if (sscanf(part.c_str(), "%d-%d", &a, &b) == 2)
                for (int c = a; c <= b; c++) CPU_SET(c, &set);
            else if (sscanf(part.c_str(), "%d", &a) == 1)
                CPU_SET(a, &set);
            if (e == std::string::npos) break;
            pos = e + 1;
        }
    } else {
        const std::string name = dev_path.substr(dev_path.rfind('/') + 1);
        int node = -1;
        if (FILE *f = fopen(("/sys/class/synsus/" + name + "/device/../numa_node").c_str(), "r")) {
            if (fscanf(f, "%d", &node) != 1) node = -1;
            fclose(f);
        }
        auto on_node = [](int cpu, int n) {
            return access(("/sys/devices/system/cpu/cpu" + std::to_string(cpu) + "/node" + std::to_string(n)).c_str(), F_OK) == 0;
        };
        for (int c = 0; c < ncpu; c++)
            if (node < 0 || !on_node(c, node)) CPU_SET(c, &set);
        if (CPU_COUNT(&set) == 0) {
            /* One node (the GPU servers: 16 cores, core c's SMT sibling c + 16):
             * the lower half of the physical cores and their siblings, so the
             * bench has the upper half (--cpu 8: 8, 10, 12, 14) with idle
             * siblings. Until 2026-10-13 synsusd took all but the top four, the
             * cores a 4-thread bench needs. */
            for (int c = 0; c < ncpu; c++)
                if (c % (ncpu / 2) < ncpu / 4) CPU_SET(c, &set);
        }
    }
    /* ncores > 0: only the first ncores of them, kept awake (main) */
    for (int c = 0, kept = 0; c < ncpu && ncores > 0; c++)
        if (CPU_ISSET(c, &set) && ++kept > ncores)
            CPU_CLR(c, &set);
    std::vector<int> cpus;
    if (CPU_COUNT(&set) == 0 || sched_setaffinity(0, sizeof set, &set)) {
        fprintf(stderr, "synsusd: cannot pin off the bench cores (%s); running anywhere\n", strerror(errno));
        return cpus;
    }
    std::string list;
    for (int c = 0; c < ncpu; c++)
        if (CPU_ISSET(c, &set)) {
            list += (list.empty() ? "" : ",") + std::to_string(c);
            cpus.push_back(c);
        }
    printf("synsusd: on cpus %s (off the bench's)\n", list.c_str());
    return cpus;
}

/* KEEP SYNSUSD'S CORES AWAKE. Every RPC of a recovery wakes a sleeping thread on
 * each end, and a core in C6 takes 170 us to come back (intel_idle on the lab
 * Xeons): a GetStatus took 0.4-0.7 ms of which the work is 40 us, and a
 * recovery is three rounds of RPCs. A SCHED_IDLE thread spinning on each of
 * synsusd's cores keeps them in C0 - any normal thread preempts it at once - so a
 * wake-up costs microseconds. Process-local: nothing machine-wide is touched
 * (the hosts are shared: no cpu_dma_latency, no C-state settings); the price
 * is synsusd's cores busy while it runs. [cluster] synsusd_cores (2), 0 = off. */
void keep_awake(const std::vector<int> &cpus)
{
    for (int c : cpus)
        std::thread([c] {
            cpu_set_t one;
            CPU_ZERO(&one);
            CPU_SET(c, &one);
            pthread_setaffinity_np(pthread_self(), sizeof one, &one);
            sched_param sp{};
            pthread_setschedparam(pthread_self(), SCHED_IDLE, &sp);
            for (;;)
                __builtin_ia32_pause();
        }).detach();
}

/* The /dev/synsusN that belongs to the card ctl_iface is a port of. Both are
 * children of the same PCI device: /sys/class/synsus/synsusN/device is the
 * auxiliary device under it, /sys/class/net/IF/device is it. Empty if none;
 * IF must be visible in this namespace, which the control port is. */
std::string dev_for_iface(const std::string &iface)
{
    char buf[PATH_MAX];
    std::string pci;
    if (realpath(("/sys/class/net/" + iface + "/device").c_str(), buf))
        pci = buf;
    for (int n = 0; n < 16 && !pci.empty(); n++) {
        const std::string sys = "/sys/class/synsus/synsus" + std::to_string(n) + "/device/..";
        if (realpath(sys.c_str(), buf) && pci == buf)
            return "/dev/synsus" + std::to_string(n);
    }
    return "";
}

/* RECOVERY (docs/recovery.md). synsusd reads its own core's record stream -
 * commits and the halt / leave / join events, in round order, from the
 * verdict ring the application polls too (docs/count_ack.md 12) - kicks the
 * core's watchdog, and asks every peer for its status every heartbeat. The
 * coordinator - the lowest node id that is running, or the lowest reachable one
 * when none is - acts on what it sees:
 *
 *   some nodes running   a reachable, clock-stable node that is out of their
 *                        sound set and not held is brought back: Prepare
 *                        (members = sound set + it; the running ones live, it
 *                        rebooted), then Start at an E chosen only now: the
 *                        furthest clock seen (replies, our PHC) plus the join
 *                        margin (0.5 ms; no backoff by default) plus 3 rounds. The
 *                        core takes the new run at E without stopping (rounds
 *                        E-D..E-1 carry no payload).
 *   none running         every node halted or left: the reachable, stable
 *                        nodes (a majority) are prepared, the rounds nobody
 *                        among them committed are decided from their replies
 *                        by the recovery rule (verify/README.md: adopt the one
 *                        candidate, cut where there is none, stay down where
 *                        it is ambiguous), and Start carries the decisions.
 *
 * Starting runs can only cost availability, never safety: the dataplane's
 * quorum is fixed to the physical cluster and frames are fenced by run id, so
 * two configurations can never both commit; a node that misses a Start falls
 * behind, halts and is brought back next time. The one decision that matters
 * for safety is the recovery rule's, and it is made like a Paxos value with
 * run ids as ballots (verify/README.md, "Reconfiguration": without this the
 * checker finds two different decisions for one round after one crash and
 * one lost Prepare):
 *   - Prepare(run) is phase 1. A node promises run (refuses any run id not
 *     above) and replies with what the rule reads, kept by synsusd and on disk
 *     so that the Prepare's own reboot does not erase it: its last commit,
 *     its last HALT record (round, row, the set compared under) and the
 *     decisions it accepted last.
 *   - The coordinator takes the decisions of the highest run among the
 *     replies as they are, and decides by the rule only the rounds after
 *     them and after every reply's last commit.
 *   - Start(run, E, decisions) is phase 2: taken only for the run promised
 *     last; the decisions go to disk before the core activates.
 *   - The application applies them only once its node commits a round of
 *     that run: such a commit had a quorum of that run's members as
 *     witnesses, all of which keep the decisions, so every later majority
 *     includes one of them.
 * A node whose synsusd lost its state file sits out decisions until it has
 * committed in a run it was started into. Nothing happens before the first
 * run was started by hand (synsusctl), and synsusctl stop turns it off first. */
struct Peer {
    uint32_t id;
    std::string addr;
    std::unique_ptr<synsus::Node::Stub> stub;
};

class Node final : public synsus::Node::Service {
public:
    /* The PTP status is refreshed by a thread (every 63 ms while not ready,
     * once a second when ready) and only read from a reply. Asking pmc inline used to put tens of milliseconds into
     * every GetStatus, and synsusctl derives the cluster's start round from a
     * GetStatus - the round was stale by ~100 ms and the nodes activated one
     * by one instead of together. */
    Node(synsus_dev *dev, std::string ptp_uds, std::vector<Peer> peers, long long ptp_max_offset,
         uint32_t watchdog_rounds, int heartbeat_ms, int join_margin_us, int join_margin_max_us, std::string state_path,
         std::string synsus_netns, std::string synsus_iface, int phc_fd, const synsus_config &conf)
        : dev_(dev), ptp_uds_(std::move(ptp_uds)), peers_(std::move(peers)), ptp_max_offset_(ptp_max_offset),
          watchdog_rounds_(watchdog_rounds), heartbeat_ms_(heartbeat_ms), join_margin_us_(join_margin_us),
          join_margin_max_us_(std::max(join_margin_max_us, join_margin_us)),
          synsus_iface_(synsus_iface), phc_fd_(phc_fd),
          state_path_(std::move(state_path))
    {
        why_.resize(peers_.size());
        conf_ = conf;
        load_state();
        /* The log's round offset back into the core (docs/run_timebase.md 6):
         * a module reload or a reflash leaves it 0. Same round length only; a
         * different one needs the offset a manual prepare computes from every
         * node's log (synsusctl), until then the core counts with O = 0. */
        if (log_round_ns_ == conf_.round_ns && log_offset_ != conf_.round_offset) {
            synsus_config c = conf_;
            c.round_offset = log_offset_;
            const int r = synsus_dev_configure(dev_, &c);
            if (r)
                fprintf(stderr, "SYNSUS_IOC_CONFIGURE (round offset %llu): %s\n", (unsigned long long)log_offset_, strerror(-r));
            else
                conf_ = c;
        }
        if (log_round_ns_ && log_round_ns_ != conf_.round_ns)
            printf("state: the log counted %u ns rounds (offset %llu), now %u ns: the next manual prepare sets the offset\n",
                   log_round_ns_, (unsigned long long)log_offset_, conf_.round_ns);
        printf("round offset %llu\n", (unsigned long long)conf_.round_offset);
        /* A socket in synsus_netns for the carrier (SIOCGIFFLAGS: microseconds,
         * where asking ip took milliseconds): setns in a thread of its own,
         * the socket keeps the namespace it was made in. */
        int ns = open(("/var/run/netns/" + synsus_netns).c_str(), O_RDONLY);
        if (ns >= 0) {
            std::thread([&] {
                if (setns(ns, CLONE_NEWNET) == 0)
                    link_sock_ = socket(AF_INET, SOCK_DGRAM, 0);
            }).join();
            close(ns);
        }
    }

    void start_threads()
    {
        /* ptp4l once a second, the Synsus link with it - and at once after a
         * halt of our core (drain() asks): until then the halt counts as
         * "not ready", or the coordinator brings the node straight back into
         * the dead link or the stepped clock that halted it, the node halts
         * at its first evaluation, and each attempt costs the running nodes a
         * round (F2, F5, 2026-10-08: 4-6 attempts in the first second). */
        std::thread([this] {
            /* a ptp4l an earlier synsusd left running is locked already: one
             * good sample is enough, not three */
            int good = ptp_kept_ ? 2 : 0;
            bool ready = false;
            auto next = std::chrono::steady_clock::now();
            for (;;) {
                const int pending = recheck_.load();
                const bool sample = std::chrono::steady_clock::now() >= next;
                Ptp p;
                if (sample) {
                    /* pmc: tens of ms, a fork and exec on synsusd's few cores.
                     * Every 63 ms while not ready (3 good samples after a time
                     * fault or a start: ~0.2 s), once a second when ready. */
                    p = ptp_query(ptp_uds_);
                    next = std::chrono::steady_clock::now() + std::chrono::milliseconds(ready ? 1000 : 63);
                }
                const bool checked = true;
                const bool link = link_up();
                bool now_ready;
                {
                    /* Published under the lock drain() takes to mark a halt
                     * "not ready": a halt that came while pmc or ip ran makes
                     * this pass's results stale - its sample does not count
                     * and its link check is not published, the next pass
                     * checks again (a pmc answer from before a time fault had
                     * put the node back to "ready" 16 ms after it, and the
                     * coordinator brought it back into the stepped clock five
                     * times, 2026-10-08). */
                    std::scoped_lock lock(ptp_mu_);
                    const int rc = recheck_.exchange(0);
                    if (sample) {
                        /* Locked, not only a small offset: TIME_STATUS_NP
                         * keeps the last offset of a slave that lost its
                         * master (LISTENING, free-running), and ready stayed
                         * "yes" through the 22 s without a grandmaster. A
                         * slave must be SLAVE with a grandmaster present, the
                         * grandmaster MASTER (not FAULTY / LISTENING). */
                        const bool locked = p.port_state == "MASTER" || (p.port_state == "SLAVE" && p.gm_present);
                        good = (p.ok && locked && (ptp_max_offset_ <= 0 || llabs(p.offset_ns) <= ptp_max_offset_)) ? good + 1 : 0;
                        ptp_ = p;
                    }
                    if (rc == 2)
                        good = 0;       /* a time fault: three fresh samples again */
                    ptp_stable_ = good >= 3;
                    if (rc > pending)
                        recheck_ = rc;  /* came during this pass: check again next time, keep "down" */
                    else if (checked)
                        synsus_link_up_ = link;
                    now_ready = ptp_stable_ && synsus_link_up_;
                }
                if (now_ready != ready) {
                    ready = now_ready;
                    std::string ps;
                    { std::scoped_lock l(ptp_mu_); ps = ptp_.port_state; }
                    printf("ready: %s (PTP port %s, round %llu)\n", ready ? "yes" : "no", ps.empty() ? "?" : ps.c_str(),
                           (unsigned long long)phc_round());
                }
                usleep(1000);
            }
        }).detach();
        std::thread([this] { observe(); }).detach();
        if (watchdog_rounds_)
            std::thread([this] {
                /* a kick a quarter of the timeout: the watchdog fires only if
                 * synsusd itself stops (dies, or this host stops scheduling it) */
                const long long period_us = (long long)watchdog_rounds_ * dev_->info.round_ns / 1000 / 4;
                /* real-time on synsusd's own cores: with a 5 ms watchdog a kick
                 * held up behind the coordinator or an RPC is a leave */
                sched_param sp{};
                sp.sched_priority = 1;
                pthread_setschedparam(pthread_self(), SCHED_FIFO, &sp);
                for (;;) {
                    synsus_dev_kick(dev_);
                    usleep(period_us > 100 ? period_us : 100);
                }
            }).detach();
        std::thread([this] { coordinate(); }).detach();
        std::thread([this] { settle(); }).detach();
    }

    grpc::Status Prepare(grpc::ServerContext *, const synsus::RunConfig *cfg, synsus::Status *out) override
    {
        std::scoped_lock lock(mu_);
        int ret;

        printf("prepare: run 0x%llx membership 0x%02x%s%s (round %llu)\n", (unsigned long long)cfg->run_id(), cfg->membership(),
               cfg->live() ? " (live)" : "",
               cfg->set_round_offset() ? (", round offset " + std::to_string(cfg->round_offset())).c_str() : "",
               (unsigned long long)phc_round());
        if (cfg->set_round_offset() && cfg->live() && cfg->round_offset() != conf_.round_offset)
            return grpc::Status(grpc::StatusCode::INVALID_ARGUMENT, "the round offset changes only with the core stopped (not live)");
        {
            std::scoped_lock l(obs_mu_);
            const uint64_t top = std::max(highest_run_, promised_);
            if (cfg->run_id() <= top)
                return grpc::Status(grpc::StatusCode::FAILED_PRECONDITION,
                                    "run id not above 0x" + hex(top) + ", the largest seen here");
        }
        const auto t0 = std::chrono::steady_clock::now();
        {
            /* The configuration before this one held for t0 - eff_at_. Under
             * 2 x the ceiling it fell while whatever took it down (an incast
             * burst: 1-20 ms) was still there, or its Start came too late:
             * double the margin. Longer: the trouble passed, start from the
             * base again. OFF by default since 2026-10-26 (join_margin_max_us
             * = join_margin_us): E14's ablation, 1 h of the random-port incast
             * trace a setting, ceiling 8 / 1 / 0.5 ms - a victim's outage past
             * its burst's end p50 / p90 (bursts > 10 ms) 3.6 / 11.9, 1.5 / 2.9,
             * 1.2 / 2.4 ms; the cluster below half its rate 7.1, 3.8, 3.3 s an
             * hour; p99.99 29.9, 3.4, 3.1 ms. A try made while the burst lasts
             * fails at no cost to the running members (a live reconfiguration,
             * one empty round); the doubling only made the victim wait for the
             * next try after the burst had ended. */
            int lim = 0;
            while (join_margin_us_ > 0 && (join_margin_us_ << lim) < join_margin_max_us_)
                lim++;
            const bool quick = have_eff_ && t0 - eff_at_ < std::chrono::microseconds(2LL * join_margin_max_us_);
            margin_level_ = quick ? std::min(margin_level_ + 1, lim) : 0;
        }
        if (cfg->live()) {
            /* Stay in: the core takes the new config at the effective round
             * without stopping. Only a running member can. */
            synsus_status s;
            if ((ret = synsus_dev_status(dev_, &s)))
                return errno_status("SYNSUS_IOC_GET_STATUS", ret);
            if (!(s.core_status & SYNSUS_CORE_STATUS_RUNNING) || !(cfg->membership() >> dev_->info.node_id & 1))
                return grpc::Status(grpc::StatusCode::FAILED_PRECONDITION, "not running in the new membership: cannot stay in live");
        } else {
            /* Always reboot: it forgets the halt record and the installed run,
             * so the status reflects this run and not the last one. (Checking
             * HALTED first does not work - DISABLE already leaves S_HALT,
             * clearing the bit.) */
            if ((ret = synsus_dev_disable(dev_)))
                return errno_status("SYNSUS_IOC_DISABLE", ret);
            if (cfg->set_round_offset() && cfg->round_offset() != conf_.round_offset) {
                /* CFG_ROUND_OFFSET moves every round id: only here, with the
                 * core stopped (the 0x040 block is locked otherwise). The log's
                 * mapping follows, saved with the promise below. */
                synsus_config c = conf_;
                c.round_offset = cfg->round_offset();
                if ((ret = synsus_dev_configure(dev_, &c)))
                    return errno_status("SYNSUS_IOC_CONFIGURE (round offset)", ret);
                conf_ = c;
                printf("prepare: round offset %llu (round %u ns)\n", (unsigned long long)conf_.round_offset, conf_.round_ns);
            }
            if (cfg->set_round_offset()) {
                std::scoped_lock l(obs_mu_);
                log_round_ns_ = conf_.round_ns;
                log_offset_ = conf_.round_offset;
            }
            if ((ret = synsus_dev_reboot(dev_)))
                return errno_status("SYNSUS_IOC_REBOOT", ret);
            /* Timing on now: the effective round is read from CUR_ROUND
             * between Prepare and Start. */
            if ((ret = synsus_dev_enable(dev_)))
                return errno_status("SYNSUS_IOC_ENABLE", ret);
        }
        const auto t1 = std::chrono::steady_clock::now();
        {
            /* the promise, on disk before the reply: a later Start of a lower
             * run is refused even across a synsusd restart */
            std::scoped_lock l(obs_mu_);
            drain();
            highest_run_ = promised_ = cfg->run_id();
            save_state();
        }
        const auto t2 = std::chrono::steady_clock::now();
        run_id_ = cfg->run_id();
        membership_ = cfg->membership();
        held_ = false;
        grpc::Status r = fill(out);
        const auto t3 = std::chrono::steady_clock::now();
        auto us = [](auto a, auto b) { return (long long)std::chrono::duration_cast<std::chrono::microseconds>(b - a).count(); };
        printf("prepare: core %lld us, state %lld us, status %lld us\n", us(t0, t1), us(t1, t2), us(t2, t3));
        return r;
    }

    grpc::Status Start(grpc::ServerContext *, const synsus::StartRequest *req, synsus::Status *out) override
    {
        const uint64_t eff = req->effective_round();
        synsus_status s;
        int ret;
        uint64_t run;

        {
        /* Under mu_ only up to ACTIVATE: the wait for the run below used to
         * hold it until E, and with a 1 ms heartbeat every GetStatus, Prepare
         * and the next attempt's Start queued behind it - polls timed out,
         * Starts came late, restarts cascaded (2026-10-08). */
        std::scoped_lock lock(mu_);
        /* The core must be able to take it, checked before anything is
         * accepted. A live Prepare does not reboot: if the core halted since
         * (another coordinator's attempt took its peers away) the activation
         * could never fire (S_HALT leaves only by a reboot); and if an earlier
         * run's activation is still pending (two coordinators' attempts
         * crossed: its Start came first), the configuration registers are
         * locked until it fires, so this one's writes would be dropped and
         * the core would enter the earlier run while we believed the later
         * (E11, 2026-10-19: ad644 entered instead of ad645, the rejoiner alone
         * in ad645). Refuse both: the earlier run goes ahead, the next attempt
         * reboots or brings back whoever is left. */
        if ((ret = synsus_dev_status(dev_, &s)))
            return errno_status("SYNSUS_IOC_GET_STATUS", ret);
        if ((s.core_status & SYNSUS_CORE_STATUS_RUNNING) && s.cur_run_id == (uint32_t)req->run_id()) {
            /* Already in it: a second Start of the same run (an operator's start
             * naming the run a coordinator just started) would activate it again
             * at a later E and cost the run another D quiet rounds (2026-10-19). */
            printf("start: run 0x%llx refused: already running in it\n", (unsigned long long)req->run_id());
            return grpc::Status(grpc::StatusCode::ALREADY_EXISTS, "already running in this run");
        }
        if (s.core_status & (SYNSUS_CORE_STATUS_HALTED | SYNSUS_CORE_STATUS_ACT_PENDING)) {
            eff_at_ = std::chrono::steady_clock::now();
            have_eff_ = true;
            const bool halted = s.core_status & SYNSUS_CORE_STATUS_HALTED;
            printf("start: run 0x%llx refused: %s\n", (unsigned long long)req->run_id(),
                   halted ? "the core halted after the Prepare" : "an earlier run's activation is pending");
            return grpc::Status(grpc::StatusCode::FAILED_PRECONDITION,
                                halted ? "halted since the Prepare: needs a reboot" : "an earlier run's activation is pending");
        }
        {
            /* phase 2: only the run promised last (a Start from a coordinator
             * whose Prepare was overtaken by a later one is refused) */
            std::scoped_lock l(obs_mu_);
            if (req->run_id() != run_id_ || req->run_id() != promised_)
                return grpc::Status(grpc::StatusCode::FAILED_PRECONDITION,
                                    "run 0x" + hex(req->run_id()) + " is not the run promised last (0x" + hex(promised_) + ")");
            if (req->fresh()) {
                /* The rounds still open from the old log can be settled by no
                 * one any more (every node forgets its commits now): the
                 * application hears they are unknown. */
                settle_all(SYNSUS_OUTCOME_UNKNOWN, "a new log");
                /* A new log (docs/run_timebase.md 7): nothing of the old one is
                 * compared with the new one's rounds again. The old round
                 * numbers stayed here before (a running maximum): after a change
                 * to a longer round every new round id was below them, decide()
                 * took lo = the old last commit and decided nothing, and the
                 * pruning floor dropped every new decision. The log's mapping is
                 * the one configured now. */
                kept_halt_ = false;
                no_state_ = false;
                last_commit_round_ = 0;
                last_commit_run_ = 0;
                applied_through_ = 0;
                commit_seq_.clear();
                last_rec_kind_ = SYNSUS_VERDICT_KIND_LEAVE;
                last_rec_round_ = 0;
                log_round_ns_ = conf_.round_ns;
                log_offset_ = conf_.round_offset;
            }
            accepted_run_ = req->run_id();
            accepted_through_ = req->through();
            accepted_.assign(req->decisions().begin(), req->decisions().end());
            accepted_applied_ = accepted_.empty();
            save_state();
        }
        const int act = synsus_dev_activate(dev_, (uint32_t)run_id_, membership_, eff, 0);   /* the low word: the FPGA tests equality */
        if ((ret = synsus_dev_status(dev_, &s)))
            return errno_status("SYNSUS_IOC_GET_STATUS", ret);
        printf("start: run 0x%llx membership 0x%02x at round %llu (now %llu: %lld rounds of slack), %d decisions through %llu%s%s\n",
               (unsigned long long)run_id_, membership_, (unsigned long long)eff, (unsigned long long)s.cur_round,
               (long long)(eff - s.cur_round), req->decisions_size(), (unsigned long long)req->through(),
               req->fresh() ? ", a new log" : "", act ? ": REFUSED" : "");
        have_eff_ = true;
        eff_at_ = std::chrono::steady_clock::now() +
                  std::chrono::nanoseconds(!act && eff > s.cur_round ? (eff - s.cur_round) * dev_->info.round_ns : 0);
        if (act)
            return act == -ETIME ? grpc::Status(grpc::StatusCode::FAILED_PRECONDITION,
                                                "the effective round is too close: the round before it must open with the activation pending")
                                 : errno_status("SYNSUS_IOC_ACTIVATE", act);
        started_ = true;
        run = run_id_;
        }

        /* The activation stays pending until the effective round arrives; a
         * halt on the way is not an RPC error, the status carries it. */
        const uint64_t ahead_ms = eff > s.cur_round ? (eff - s.cur_round) * dev_->info.round_ns / 1000000 : 0;
        ret = synsus_dev_wait_running(dev_, (uint32_t)run, (int)ahead_ms + 2000);
        if (ret && ret != -EIO)
            return errno_status("waiting for the run to become active", ret);
        std::scoped_lock lock(mu_);
        return fill(out);
    }

    grpc::Status Stop(grpc::ServerContext *, const synsus::Empty *, synsus::Status *out) override
    {
        std::scoped_lock lock(mu_);
        int ret = synsus_dev_disable(dev_);

        printf("stop\n");
        if (ret)
            return errno_status("SYNSUS_IOC_DISABLE", ret);
        return fill(out);
    }

    grpc::Status GetStatus(grpc::ServerContext *, const synsus::Empty *, synsus::Status *out) override
    {
        std::scoped_lock lock(mu_);
        return fill(out);
    }

    grpc::Status FetchRounds(grpc::ServerContext *, const synsus::FetchRequest *req, synsus::Rounds *out) override
    {
        std::scoped_lock lock(obs_mu_);
        const uint64_t mask = (1ULL << dev_->info.ver_depth_log2) - 1;
        for (uint64_t r = req->from_round(); r <= req->to_round() && out->rounds_size() < 4096; r++) {
            auto it = commit_seq_.find(r);
            if (it == commit_seq_.end())
                continue;
            const uint8_t *raw = dev_->ver_ring + (it->second & mask) * SYNSUS_VERDICT_RECORD_BYTES;
            synsus_record rec;
            synsus_record_decode(raw, &rec);
            if (rec.seq != it->second || rec.round_id != r)
                continue;                   /* the ring has moved on */
            synsus::RoundData *rd = out->add_rounds();
            rd->set_round(r);
            rd->set_record(raw, SYNSUS_VERDICT_RECORD_BYTES);
            if (req->records_only())
                continue;
            for (uint32_t k = 0; k < rec.node_count; k++) {
                std::string bytes;
                if (k != rec.self_index && (rec.present_set >> k & 1))
                    for (uint32_t f = 0; f < rec.frag_count[k]; f++) {
                        uint32_t len;
                        const uint8_t *page = synsus_zc_page(dev_, r, k, f, &len);
                        uint64_t pr = 0;
                        for (int b = 0; b < 8; b++) pr = pr << 8 | page[20 + b];
                        if (pr != r) { bytes.clear(); break; }     /* the payload ring went round */
                        bytes.append((const char *)page + 64, len);
                    }
                rd->add_pages(bytes);
            }
        }
        return grpc::Status::OK;
    }

    grpc::Status SetAuto(grpc::ServerContext *, const synsus::Flag *f, synsus::Status *out) override
    {
        std::scoped_lock lock(mu_);
        auto_ = f->on();
        printf("automatic recovery %s\n", auto_ ? "on" : "off");
        return fill(out);
    }

    grpc::Status Hold(grpc::ServerContext *, const synsus::Flag *f, synsus::Status *out) override
    {
        std::scoped_lock lock(mu_);
        held_ = f->on();
        printf("%s (round %llu)\n", held_ ? "held: kept out of the cluster" : "released: may rejoin",
               (unsigned long long)phc_round());
        return fill(out);
    }

private:
    static std::string hex(uint64_t v)
    {
        char b[24];
        snprintf(b, sizeof b, "%llx", (unsigned long long)v);
        return b;
    }

    grpc::Status fill(synsus::Status *out)
    {
        synsus_status s;
        int ret = synsus_dev_status(dev_, &s);

        if (ret)
            return errno_status("SYNSUS_IOC_GET_STATUS", ret);
        out->set_node_id(dev_->info.node_id);
        out->set_node_count(dev_->info.node_count);
        out->set_round_ns(dev_->info.round_ns);
        out->set_core_status(s.core_status);
        out->set_cur_run_id(s.cur_run_id);
        out->set_sound_set(s.sound_set);
        out->set_membership(s.membership);
        out->set_cur_round(s.cur_round);
        out->set_round_count(s.round_count);
        out->set_commit_count(s.commit_count);
        out->set_halt_count(s.halt_count);
        out->set_halt_reason(s.halt_reason);
        out->set_halt_round(s.halt_round);
        out->set_halt_witness(s.halt_witness);
        out->set_fault(s.fault);
        out->set_seq(s.seq);
        out->set_tx_ctrl_tod(s.tx_ctrl_tod);
        out->set_tx_mac_tod(s.tx_mac_tod);
        for (int k = 0; k < 8; k++) {
            out->add_rx_mac_tod(s.rx_mac_tod[k]);
            out->add_rx_ladder_tod(s.rx_ladder_tod[k]);
        }
        out->set_halt_self_ack(s.halt_self_ack);
        out->set_halt_sound_set(s.halt_sound_set);
        {
            std::scoped_lock lock(obs_mu_);
            out->set_last_commit_round(last_commit_round_);
            out->set_last_commit_run(last_commit_run_);
            out->set_last_event_kind(last_event_.kind);
            out->set_last_event_reason(last_event_.reason);
            out->set_last_event_round(last_event_.round_id);
            out->set_last_event_run(last_event_.run_id);
            out->set_highest_run(std::max(highest_run_, promised_));
            out->set_kept_halt(kept_halt_);
            out->set_kept_halt_round(kept_halt_round_);
            out->set_kept_halt_row(kept_halt_row_);
            out->set_kept_halt_used_set(kept_halt_used_);
            out->set_accepted_run(accepted_run_);
            out->set_accepted_through(accepted_through_);
            for (const synsus::Decision &d : accepted_)
                *out->add_accepted() = d;
            out->set_accepted_applied(accepted_applied_);
            out->set_no_state(no_state_);
            out->set_uninformed_round(uninformed_round(s));
            out->set_applied_through(applied_through_);
            out->set_log_round_ns(log_round_ns_);
            out->set_log_round_offset(log_offset_);
        }
        out->set_phc_ns(phc_ns());
        out->set_round_offset(conf_.round_offset);
        out->set_held(held_);
        out->set_auto_recover(auto_ && started_);

        Ptp p;
        bool stable;
        { std::scoped_lock lock(ptp_mu_); p = ptp_; stable = ptp_stable_; }
        out->set_ptp_ok(p.ok);
        out->set_ptp_offset_ns(p.offset_ns);
        out->set_ptp_gm_present(p.gm_present);
        out->set_ptp_gm(p.gm);
        out->set_ptp_stable(stable);
        { std::scoped_lock lock(ptp_mu_); out->set_synsus_link_up(synsus_link_up_); }
        return grpc::Status::OK;
    }

    /* The record stream: commits and events, the same ring the application
     * reads, through a cursor of our own (synsus_dev_map_observer). */
    void observe()
    {
        {
            /* The replay of the ring's tail (main put the cursor 64 records
             * back) must reach the last record the state file knows of; if it
             * does not, the ring is not the one this node ran on (the driver
             * was reloaded, the host rebooted) and what happened after the
             * file was written is lost: the node cannot speak for those
             * rounds and sits out decisions until it commits again. */
            std::scoped_lock lock(obs_mu_);
            const uint64_t file_last = last_rec_round_;
            last_rec_round_ = 0;
            drain();
            if (file_last && last_rec_round_ < file_last) {
                printf("state: the record stream does not reach round %llu (the file's last record): "
                       "sitting out decisions until a commit\n", (unsigned long long)file_last);
                no_state_ = true;
                last_rec_round_ = file_last;
                save_state();
            }
        }
        for (;;) {
            int got = 0;
            /* obs_mu_ only when a record is there. Taking it on every turn of
             * the spin (every 1-2 us, a record coming every round) starved the
             * RPCs that need it too: std::mutex is not fair, the observer took
             * it back before a woken Start ran, and Starts were handled 0.4-15
             * ms after they were sent - past the effective round, so refused
             * (2% of the bring-backs in the cross-traffic runs, 2026-10-16). */
            if (synsus_zc_ready(dev_)) {
                std::scoped_lock lock(obs_mu_);
                got = drain();
            }
            /* spin, not sleep: the stream is what wakes the coordinator, and
             * usleep(100) was 150 us with the timer slack; synsusd's cores are
             * kept awake anyway (keep_awake) - with synsusd_cores 0 it sleeps */
            if (!got) {
                if (spin_)
                    for (int i = 0; i < 64; i++) __builtin_ia32_pause();
                else
                    usleep(100);
            }
        }
    }

    /* Every record not yet read, under obs_mu_. Also called by Prepare before
     * it saves the promise, so that a halt record the observer has not come
     * round to is in the reply and the file (the reboot leaves the ring in host
     * memory alone). */
    int drain()
    {
        static const char *kind[] = { "commit", "HALT", "LEAVE", "JOIN" };
        synsus_record r;
        int got = 0;
        while (synsus_zc_poll(dev_, &r, nullptr) > 0) {
            got = 1;
            last_rec_kind_ = r.kind;
            last_rec_round_ = r.round_id;
            if (r.kind != SYNSUS_VERDICT_KIND_COMMIT || r.commit_set != seen_set_) {
                seen_set_ = r.kind == SYNSUS_VERDICT_KIND_COMMIT ? r.commit_set : 0;
                wake();
            }
            if (r.kind == SYNSUS_VERDICT_KIND_COMMIT) {
                own_seen_end_ = r.own_first + r.own_sent[0];
                last_commit_round_ = std::max(last_commit_round_, r.round_id);
                last_commit_run_ = r.run_id;
                commit_seq_[r.round_id] = r.seq;
                if (commit_seq_.size() > (1u << dev_->info.ver_depth_log2))
                    commit_seq_.erase(commit_seq_.begin());
                if (r.run_id == (uint32_t)accepted_run_ && (!accepted_applied_ || no_state_ || applied_through_ < accepted_through_)) {
                    /* a round of the run that carried the decisions is
                     * committed: a quorum of it keeps them, so they
                     * are final - the application applies them now,
                     * by round (a bring-back carries decisions
                     * already applied forward; the benchmark has no
                     * state to apply them to) */
                    if (!accepted_applied_)
                        printf("decisions of run 0x%x final (round %llu committed): %zu applied\n", r.run_id,
                               (unsigned long long)r.round_id, accepted_.size());
                    accepted_applied_ = true;
                    no_state_ = false;
                    applied_through_ = std::max(applied_through_, accepted_through_);
                    save_state();
                }
                continue;
            }
            last_event_ = r;
            if (r.kind == SYNSUS_VERDICT_KIND_HALT || r.kind == SYNSUS_VERDICT_KIND_LEAVE)
                keep_open_rounds(r);
            /* (highest_run_ is not raised from records: they carry the run id's
             * low 32 bits only; Prepare keeps it) */
            if (r.kind == SYNSUS_VERDICT_KIND_HALT) {
                /* not ready until checked again (start_threads) */
                const int what = r.reason == HALT_TIME_FAULT ? 2 : 1;
                std::scoped_lock l(ptp_mu_);
                synsus_link_up_ = link_up();       /* microseconds: checked at once */
                if (what == 2)
                    ptp_stable_ = false;
                if (what == 2 && recheck_.load() < what)
                    recheck_ = what;
            }
            if (r.kind == SYNSUS_VERDICT_KIND_HALT && (!kept_halt_ || r.round_id >= kept_halt_round_)) {
                /* the recovery rule's input: the row (a HALT record's
                 * frag_count) and the set it was compared under */
                kept_halt_ = true;
                kept_halt_round_ = r.round_id;
                kept_halt_row_ = 0;
                for (uint32_t k = 0; k < r.node_count && k < 8; k++)
                    kept_halt_row_ |= (uint64_t)(r.frag_count[k] & 0xff) << (8 * k);
                kept_halt_used_ = r.used_set;
            }
            save_state();   /* with the last commit before it */
            printf("event: %s reason %u round %llu run 0x%x set 0x%02x used 0x%02x\n",
                   r.kind < 4 ? kind[r.kind] : "?", r.reason, (unsigned long long)r.round_id, r.run_id,
                   r.commit_set, r.used_set);
            fflush(stdout);
        }
        return got;
    }

    /* ---- local delivery: the rounds a HALT or LEAVE left open ----
     *
     * Our own entries are delivered from the proposal ring (docs/local_delivery.md):
     * a commit record names them, a HALT or LEAVE names the rounds it left
     * unjudged here and what each sent (U .. U+3). Their outcome is ours to
     * find and post to the driver's outcome ring, where the application reads
     * it: a recovery decision about the round (Start's, once final), else a
     * peer's commit record (FetchRounds), else - a new log, or nobody has it
     * after OPEN_TIMEOUT - unknown. Under obs_mu_ (the observer adds them). */
    struct OpenRound {
        uint32_t run32;
        uint64_t round;
        uint32_t own_first;
        uint32_t sent;
        std::chrono::steady_clock::time_point since;
    };
    static constexpr int OPEN_TIMEOUT_MS = 3000;

    void keep_open_rounds(const synsus_record &r)
    {
        const bool back = r.kind == SYNSUS_VERDICT_KIND_LEAVE || r.reason == HALT_TIME_FAULT;
        const uint64_t u = r.round_id - (back ? dev_->info.pipe_depth : 0);
        uint32_t at = r.own_first;
        for (uint32_t i = 0; i < 4; at += r.own_sent[i], i++) {
            if (!r.own_sent[i] || (int32_t)(at + r.own_sent[i] - own_seen_end_) <= 0)
                continue;       /* nothing sent, or committed here already */
            open_.push_back({r.run_id, u + i, at, r.own_sent[i], std::chrono::steady_clock::now()});
            printf("open: round %llu run 0x%x, entries %u..%u sent, not judged here\n", (unsigned long long)(u + i),
                   r.run_id, at, at + r.own_sent[i] - 1);
        }
        own_seen_end_ = at;
    }

    void post_outcome(const OpenRound &o, uint8_t outcome, uint32_t committed, const uint16_t *counts, const char *why)
    {
        synsus_outcome out{};
        out.run_id = o.run32;
        out.round_id = o.round;
        out.own_first = o.own_first;
        out.sent = (uint16_t)o.sent;
        out.committed = (uint16_t)std::min(committed, o.sent);
        out.outcome = outcome;
        if (counts)
            for (int k = 0; k < 8; k++)
                out.frag_count[k] = counts[k];
        const int ret = synsus_dev_post_outcome(dev_, &out);
        const double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - o.since).count();
        printf("settled: round %llu run 0x%x: %s %u of %u (%s, after %.1f ms)%s\n", (unsigned long long)o.round, o.run32,
               outcome == SYNSUS_OUTCOME_COMMITTED ? "committed" : outcome == SYNSUS_OUTCOME_CUT ? "cut" : "unknown",
               out.committed, o.sent, why, ms, ret ? ": POST FAILED" : "");
        fflush(stdout);
    }

    /* under obs_mu_ */
    void settle_all(uint8_t outcome, const char *why)
    {
        for (const OpenRound &o : open_)
            post_outcome(o, outcome, 0, nullptr, why);
        open_.clear();
    }

    void settle()
    {
        const uint32_t self = dev_->info.node_id;
        for (;;) {
            std::vector<OpenRound> open;
            {
                std::scoped_lock lock(obs_mu_);
                /* a decision about the round, once final (a round of its run committed) */
                for (auto it = open_.begin(); it != open_.end();) {
                    bool done = false;
                    if (accepted_applied_)
                        for (const synsus::Decision &d : accepted_) {
                            /* (a decision names its round only: round ids are one time base across
                             * the runs of a log, docs/run_timebase.md; run_id is unset) */
                            if (d.run_id() && (uint32_t)d.run_id() != it->run32)
                                continue;
                            if (d.outcome() == synsus::Decision::CUT && it->round >= d.round()) {
                                post_outcome(*it, SYNSUS_OUTCOME_CUT, 0, nullptr, "a decision: the log ends before it");
                                done = true;
                                break;
                            }
                            if (d.outcome() == synsus::Decision::ADOPT && d.round() == it->round) {
                                uint16_t c[8] = {};
                                for (int k = 0; k < d.counts_size() && k < 8; k++)
                                    c[k] = (uint16_t)d.counts(k);
                                post_outcome(*it, SYNSUS_OUTCOME_COMMITTED, c[self], c, "a recovery decision");
                                done = true;
                                break;
                            }
                        }
                    if (!done && std::chrono::steady_clock::now() - it->since > std::chrono::milliseconds(OPEN_TIMEOUT_MS)) {
                        post_outcome(*it, SYNSUS_OUTCOME_UNKNOWN, 0, nullptr, "nobody had it");
                        done = true;
                    }
                    it = done ? open_.erase(it) : it + 1;
                }
                open = open_;
            }
            if (open.empty()) {
                usleep(2000);
                continue;
            }
            /* a peer's commit record: the round was committed while we were out */
            uint64_t lo = open[0].round, hi = open[0].round;
            for (const OpenRound &o : open) {
                lo = std::min(lo, o.round);
                hi = std::max(hi, o.round);
            }
            synsus::FetchRequest req;
            req.set_from_round(lo);
            req.set_to_round(hi);
            req.set_records_only(true);
            std::vector<uint32_t> ids;
            for (uint32_t i = 0; i < peers_.size(); i++)
                if (i != self)
                    ids.push_back(i);
            std::vector<synsus::Rounds> rep(peers_.size());
            fanout(ids, 50, [&](uint32_t i, grpc::ClientContext *c, grpc::CompletionQueue *cq) {
                return peers_[i].stub->AsyncFetchRounds(c, req, cq);
            }, rep);
            {
                std::scoped_lock lock(obs_mu_);
                for (uint32_t i : ids)
                    for (const synsus::RoundData &rd : rep[i].rounds()) {
                        if (rd.record().size() != SYNSUS_VERDICT_RECORD_BYTES)
                            continue;
                        synsus_record rec;
                        synsus_record_decode((const uint8_t *)rd.record().data(), &rec);
                        if (rec.kind != SYNSUS_VERDICT_KIND_COMMIT)
                            continue;
                        for (auto it = open_.begin(); it != open_.end(); ++it)
                            if (it->run32 == rec.run_id && it->round == rec.round_id) {
                                post_outcome(*it, SYNSUS_OUTCOME_COMMITTED, rec.frag_count[self], rec.frag_count,
                                             ("node " + std::to_string(i) + "'s commit").c_str());
                                open_.erase(it);
                                break;
                            }
                    }
            }
            usleep(2000);
        }
    }

    /* ---- the coordinator ---- */
    struct View {
        bool ok = false;
        synsus::Status st;
    };

    /* One RPC to each of ids at once, from this thread: gRPC's asynchronous
     * client, every call out before any answer is awaited, the answers taken
     * off one completion queue as they come (at[i]: when node i's came).
     * Not a thread per call: a new thread on a core whose SCHED_IDLE spinner
     * runs (keep_awake) waits for the next tick, up to 4 ms - measured 3.8 ms
     * between deciding and the Prepares leaving (2026-10-08). */
    template <class Rep, class Call>
    std::vector<grpc::Status> fanout(const std::vector<uint32_t> &ids, int deadline_ms, Call call, std::vector<Rep> &rep,
                                     std::vector<std::chrono::steady_clock::time_point> *at = nullptr)
    {
        grpc::CompletionQueue cq;
        std::vector<std::unique_ptr<grpc::ClientContext>> ctx(rep.size());
        std::vector<std::unique_ptr<grpc::ClientAsyncResponseReader<Rep>>> rd(rep.size());
        std::vector<grpc::Status> st(rep.size());
        const auto deadline = std::chrono::system_clock::now() + std::chrono::milliseconds(deadline_ms);
        for (uint32_t i : ids) {
            ctx[i] = std::make_unique<grpc::ClientContext>();
            ctx[i]->set_deadline(deadline);
            rd[i] = call(i, ctx[i].get(), &cq);
            rd[i]->Finish(&rep[i], &st[i], (void *)(uintptr_t)i);
        }
        for (size_t n = 0; n < ids.size(); n++) {
            void *tag;
            bool good;
            if (!cq.Next(&tag, &good))
                break;
            if (at)
                (*at)[(uintptr_t)tag] = std::chrono::steady_clock::now();
        }
        cq.Shutdown();
        void *tag;
        bool good;
        while (cq.Next(&tag, &good)) {}
        return st;
    }

    std::vector<View> poll_all()
    {
        std::vector<View> v(peers_.size());
        std::vector<uint32_t> all;
        for (uint32_t i = 0; i < peers_.size(); i++)
            all.push_back(i);
        std::vector<synsus::Status> st(peers_.size());
        const synsus::Empty empty;
        const auto res = fanout(all, std::max(heartbeat_ms_, 5), [&](uint32_t i, grpc::ClientContext *c, grpc::CompletionQueue *cq) {
            return peers_[i].stub->AsyncGetStatus(c, empty, cq);
        }, st);
        for (uint32_t i : all) {
            v[i].ok = res[i].ok();
            v[i].st = std::move(st[i]);
        }
        return v;
    }

    static bool running(const View &v)
    {
        return v.ok && (v.st.core_status() & SYNSUS_CORE_STATUS_RUNNING) && !(v.st.core_status() & SYNSUS_CORE_STATUS_HALTED);
    }

    void coordinate()
    {
        for (;;) {
            {
                /* a heartbeat, or at once when the record stream changed */
                std::unique_lock l(wake_mu_);
                wake_cv_.wait_for(l, std::chrono::milliseconds(heartbeat_ms_), [this] { return wake_; });
                wake_ = false;
            }
            {
                std::scoped_lock lock(mu_);
                if (!auto_ || !started_)
                    continue;
            }
            std::vector<View> v = poll_all();
            /* a run on its way (an activation pending somewhere: synsusctl start,
             * or our own Start whose E has not come yet) is not "nothing
             * running" - restarting over it threw away every manual start
             * once the heartbeat was 1 ms */
            bool starting = false;
            /* ...but a halted core never takes its activation (S_HALT leaves
             * only by a reboot): counting it as "on its way" stopped every
             * coordinator for good (E11 tuned, 2026-10-18: two coordinators'
             * attempts crossed, two cores halted with ad4 pending, the cluster
             * sat out the remaining 28 minutes) */
            for (const View &x : v)
                if (x.ok && (x.st.core_status() & SYNSUS_CORE_STATUS_ACT_PENDING) &&
                    !(x.st.core_status() & SYNSUS_CORE_STATUS_HALTED)) starting = true;
            if (starting)
                continue;
            int coord = -1;
            for (uint32_t i = 0; i < v.size() && coord < 0; i++)
                if (running(v[i])) coord = (int)i;
            const bool any_running = coord >= 0;
            for (uint32_t i = 0; i < v.size() && coord < 0; i++)
                if (v[i].ok) coord = (int)i;
            if (coord != (int)dev_->info.node_id)
                continue;
            if (any_running)
                try_rejoin(v);
            else
                try_restart(v);
        }
    }

    /* May be brought in: answers, its PTP port is locked and has held within
     * ptp_max_offset_ns for three samples, its Synsus link is up, and nobody
     * stopped it on purpose. (Not whether its own coordinator is on: a
     * host whose synsusd just restarted has not started anything yet, and that
     * is exactly the node to bring back.) */
    static bool stable(const View &v)
    {
        return v.ok && v.st.ptp_stable() && !v.st.held() && v.st.synsus_link_up();
    }

    /* proto Status.uninformed_round, under obs_mu_. */
    uint64_t uninformed_round(const synsus_status &s) const
    {
        if (s.core_status & SYNSUS_CORE_STATUS_RUNNING)
            return 0;
        if (last_rec_kind_ == SYNSUS_VERDICT_KIND_COMMIT && last_rec_round_)
            return last_rec_round_ + 1;
        if (last_rec_kind_ == SYNSUS_VERDICT_KIND_JOIN && last_rec_round_)
            return last_rec_round_;
        return 0;
    }

    /* The Synsus port's carrier (IFF_RUNNING: operationally up), through the
     * socket made in synsus_netns. */
    bool link_up()
    {
        ifreq ifr{};
        strncpy(ifr.ifr_name, synsus_iface_.c_str(), IFNAMSIZ - 1);
        return link_sock_ >= 0 && ioctl(link_sock_, SIOCGIFFLAGS, &ifr) == 0 && (ifr.ifr_flags & IFF_RUNNING);
    }

    /* A node out of the sound set is brought back as soon as it is ready (it
     * answers, its PTP is stable, its Synsus link is up, it is not held, it is not
     * running), with no retry backoff. A bring-back costs the running members
     * almost nothing: a live Prepare neither stops nor reboots them (a status
     * read and a pwrite of the promise), Start switches their core to the new
     * run (a new id, from the coordinator's PHC) at E without stopping, and
     * rounds E-D..E-1 carry no payload (D rounds; one at D = 1). A node that
     * keeps failing is retried once per reconfiguration: two RPC rounds plus
     * the join margin (a backoff up to join_margin_max_us is off by default,
     * see Prepare) - a fraction of a percent of the rounds lost. Until 2026-10-16 there was an exponential backoff (50 ms
     * doubling to 10 s, reset after 1 s in): it was meant for a flapping link,
     * but it turned short, memoryless outages - an incast burst halting the
     * node it congests (docs/xtraffic.md), gone again in ~2 ms - into seconds
     * out of the cluster, because a node hit every ~100 ms never stays in for
     * 1 s: 90-95 % of the victim's time was spent waiting it out. */
    void try_rejoin(const std::vector<View> &v)
    {
        const uint32_t sound = v[dev_->info.node_id].st.sound_set();
        uint32_t join = 0;
        for (uint32_t i = 0; i < v.size(); i++) {
            if (sound >> i & 1)
                continue;
            std::string why = !v[i].ok ? "no answer" : !v[i].st.ptp_stable() ? "PTP not stable"
                            : !v[i].st.synsus_link_up() ? "Synsus link down" : v[i].st.held() ? "held"
                            : running(v[i]) ? "running" : "";
            if (why != why_[i]) {
                /* once a change: why a node out of the sound set is not brought back */
                printf("coordinator: node %u %s (round %llu)\n", i, why.empty() ? "can be brought back" : ("waits: " + why).c_str(),
                       (unsigned long long)phc_round());
                why_[i] = why;
            }
            if (why.empty())
                join |= 1u << i;
        }
        if (!join)
            return;
        printf("coordinator: bringing back 0x%02x into 0x%02x (round %llu)\n", join, sound, (unsigned long long)phc_round());
        reconfigure(v, sound | join, sound);
    }

    /* The decisions a Start carries, from the members' Prepare replies
     * (verify/README.md, "Reconfiguration"): the highest run's accepted
     * decisions as they are, then the recovery rule for the rounds after them
     * and after every last commit, up to the last halt. False if a round is
     * ambiguous, if fewer than a majority can speak for their past (no state
     * file), or if the halts lie too far past the last commit. *new_rounds
     * counts the rounds decided here (a bring-back must decide none). */
    bool decide(const std::vector<synsus::Status> &rep, uint32_t members, std::vector<synsus::Decision> &out,
                int *new_rounds)
    {
        const uint32_t n = dev_->info.node_count;
        uint32_t view = 0;
        for (uint32_t i = 0; i < n; i++)
            if ((members >> i & 1) && !rep[i].no_state()) view |= 1u << i;
        if ((uint32_t)__builtin_popcount(view) < n / 2 + 1) {
            printf("coordinator: only 0x%02x can speak for their past; deciding none\n", view);
            return false;
        }
        uint64_t lo = 0, hi = 0;
        int best = -1;
        for (uint32_t i = 0; i < n; i++) {
            if (!(view >> i & 1)) continue;
            const synsus::Status &st = rep[i];
            lo = std::max<uint64_t>(lo, st.last_commit_round());
            hi = std::max<uint64_t>(hi, st.kept_halt() ? st.kept_halt_round() : st.last_commit_round());
            if (st.accepted_run() && (best < 0 || st.accepted_run() > rep[best].accepted_run()))
                best = (int)i;
        }
        out.clear();
        if (best >= 0) {
            out.assign(rep[best].accepted().begin(), rep[best].accepted().end());
            lo = std::max<uint64_t>(lo, rep[best].accepted_through());
        }
        *new_rounds = 0;
        /* A node that stopped without a record may have voted on one round it
         * has no row for (proto: uninformed_round). The rule's proof needs a
         * row from every node of the view that may have voted, so for that
         * round the node is outside the view - and the rest must still be a
         * majority, or the round cannot be told (stay down until the nodes
         * that know come back). The round is decided even if it lies past
         * every record: a witness's vote may have completed a commit there.
         * (verify/README.md: found on the board 2026-10-08, F4: the restart
         * ran with the two rebooted nodes while the halted one was not ready.) */
        for (uint32_t i = 0; i < n; i++)
            if ((view >> i & 1) && rep[i].uninformed_round())
                hi = std::max<uint64_t>(hi, rep[i].uninformed_round());
        if (hi > lo + 64) {
            printf("coordinator: halts span %llu rounds past the last commit; deciding none\n", (unsigned long long)(hi - lo));
            return false;
        }
        auto byte = [](uint64_t row, uint32_t k) { return (uint32_t)(row >> (8 * k)) & 0xff; };
        for (uint64_t r = lo + 1; r <= hi; r++) {
            uint32_t m = view;           /* the view for round r: who can speak for it */
            for (uint32_t i = 0; i < n; i++)
                if ((view >> i & 1) && rep[i].uninformed_round() == r)
                    m &= ~(1u << i);
            if ((uint32_t)__builtin_popcount(m) < n / 2 + 1) {
                printf("coordinator: round %llu: only 0x%02x can speak for it (0x%02x may have voted without a record); "
                       "staying down\n", (unsigned long long)r, m, view & ~m);
                return false;
            }
            std::vector<std::pair<uint64_t, uint32_t>> rows;   /* (row, the set compared under) */
            for (uint32_t i = 0; i < n; i++)
                if ((m >> i & 1) && rep[i].kept_halt() && rep[i].kept_halt_round() == r)
                    rows.push_back({rep[i].kept_halt_row(), rep[i].kept_halt_used_set()});
            std::set<std::vector<uint32_t>> cands;
            for (auto &[row, used] : rows) {
                bool cand = false;
                for (uint32_t x = 0; x < n; x++) {
                    if ((m >> x & 1) || !(used >> x & 1)) continue;   /* X: not in round r's view, in the set */
                    uint32_t mx = 0;
                    for (auto &[row2, used2] : rows) mx = std::max(mx, byte(row2, x));
                    if (byte(row, x) == mx) cand = true;
                }
                if (!cand) continue;
                std::vector<uint32_t> c(n);
                for (uint32_t k = 0; k < n; k++) c[k] = (used >> k & 1) ? byte(row, k) : 0;
                cands.insert(c);
            }
            if (cands.size() > 1) {
                printf("coordinator: round %llu is ambiguous (%zu candidates): staying down\n", (unsigned long long)r, cands.size());
                return false;
            }
            synsus::Decision d;
            d.set_round(r);
            (*new_rounds)++;
            if (cands.empty()) {
                d.set_outcome(synsus::Decision::CUT);
                out.push_back(d);
                return true;   /* nobody committed r, so nobody committed anything after it */
            }
            d.set_outcome(synsus::Decision::ADOPT);
            for (uint32_t c : *cands.begin()) d.add_counts(c);
            out.push_back(d);
        }
        return true;
    }

    void try_restart(const std::vector<View> &v)
    {
        uint32_t up = 0, reach = 0;
        for (uint32_t i = 0; i < v.size(); i++) {
            if (v[i].ok) reach |= 1u << i;
            if (stable(v[i])) up |= 1u << i;
        }
        if ((uint32_t)__builtin_popcount(reach) < dev_->info.node_count / 2 + 1 ||
            (uint32_t)__builtin_popcount(up) < dev_->info.node_count / 2 + 1)
            return;
        printf("coordinator: no node running; restarting 0x%02x (round %llu)\n", up, (unsigned long long)phc_round());
        reconfigure(v, up, 0);
    }

    /* Two phases. Prepare carries no effective round: whatever it costs (a
     * reboot, a clock check), E is chosen only once every member said yes, a
     * margin past the furthest clock seen in the replies - so it can be close,
     * and a slow Prepare never invalidates it. */
    void reconfigure(const std::vector<View> &v, uint32_t members, uint32_t live)
    {
        /* The ballot (docs/run_timebase.md 5, as built in 10): our PHC in us, our node id in the
         * low RUN_NODE_BITS - unique, ordered by time, never run ahead of the clock.
         * Only if some node has seen an id at or above it (a clock behind, ids
         * from the counter of before) the next id above that, ours in the low bits. */
        uint64_t top = 0;
        for (const View &x : v)
            if (x.ok) top = std::max<uint64_t>(top, x.st.highest_run());
        uint64_t run = (phc_ns() / 1000) << RUN_NODE_BITS | dev_->info.node_id;
        if (run <= top) {
            run = ((top >> RUN_NODE_BITS) + 1) << RUN_NODE_BITS | dev_->info.node_id;
            printf("coordinator: highest run 0x%llx is not below our clock: run 0x%llx\n", (unsigned long long)top,
                   (unsigned long long)run);
        }
        std::vector<uint32_t> ids;
        for (uint32_t i = 0; i < v.size(); i++)
            if (members >> i & 1) ids.push_back(i);
        std::vector<synsus::Status> rep(dev_->info.node_count);
        std::vector<int> ok(v.size(), 0);
        std::vector<std::chrono::steady_clock::time_point> at(v.size());
        const auto t_entry = std::chrono::steady_clock::now();
        auto us = [](auto a, auto b) { return (long long)std::chrono::duration_cast<std::chrono::microseconds>(b - a).count(); };
        std::vector<synsus::RunConfig> cfg(v.size());
        for (uint32_t i : ids) {
            cfg[i].set_run_id(run);
            cfg[i].set_membership(members);
            cfg[i].set_live(live >> i & 1);
        }
        const auto pst = fanout(ids, 500, [&](uint32_t i, grpc::ClientContext *c, grpc::CompletionQueue *cq) {
            return peers_[i].stub->AsyncPrepare(c, cfg[i], cq);
        }, rep, &at);
        for (uint32_t i : ids) {
            ok[i] = pst[i].ok();
            if (!ok[i])
                printf("coordinator: prepare 0x%llx on node %u: %s\n", (unsigned long long)run, i, pst[i].error_message().c_str());
        }
        for (uint32_t i : ids)
            if (!ok[i]) {
                printf("coordinator: run 0x%llx not started\n", (unsigned long long)run);
                return;   /* the live members keep running their current run; rebooted ones wait for the next attempt */
            }
        {
            std::string t;
            for (uint32_t i : ids)
                t += " " + std::to_string(i) + ":" + std::to_string(us(t_entry, at[i]));
            printf("coordinator: run 0x%llx prepared on every member (round %llu; replies after us:%s)\n", (unsigned long long)run,
                   (unsigned long long)phc_round(), t.c_str());
        }
        /* The decisions, from the replies: every member is now promised to
         * run, so no Start of an earlier attempt can still be taken. A
         * bring-back only carries the decisions in force forward; if the rule
         * found an open round there, something is off - do not start. */
        std::vector<synsus::Decision> ds;
        int fresh_rounds = 0, pruned = 0;
        if (!decide(rep, members, ds, &fresh_rounds)) {
            printf("coordinator: run 0x%llx not started (no decision)\n", (unsigned long long)run);
            return;
        }
        if (live && fresh_rounds) {
            printf("coordinator: run 0x%llx is a bring-back but %d rounds are open; not started\n", (unsigned long long)run, fresh_rounds);
            return;
        }
        /* Drop what every application already holds (proto applied_through):
         * only when every node answered the poll - a node we cannot hear may
         * still need them. The values only grow, so the poll's are safe. */
        {
            bool all = true;
            uint64_t floor = UINT64_MAX;
            for (uint32_t i = 0; i < v.size(); i++) {
                if (!v[i].ok) { all = false; break; }
                floor = std::min<uint64_t>(floor, std::max<uint64_t>(v[i].st.applied_through(),
                                                                    (members >> i & 1) ? rep[i].applied_through() : 0));
            }
            if (all && floor && floor != UINT64_MAX) {
                const size_t before = ds.size();
                ds.erase(std::remove_if(ds.begin(), ds.end(), [&](const synsus::Decision &d) { return d.round() <= floor; }), ds.end());
                pruned = (int)(before - ds.size());
            }
        }
        /* Every reply's CUR_ROUND carried forward to now from when that reply
         * came: a live member answers at once, a rebooted one milliseconds
         * later, so the live members' rounds are old by the slowest Prepare
         * (taking "the furthest round + the time since the last reply" put E
         * 1-2 ms in the past and every Start was refused, 2026-10-08). */
        const uint64_t round_ns = dev_->info.round_ns;
        const auto now = std::chrono::steady_clock::now();
        uint64_t cur = 0;
        for (uint32_t i : ids) {
            const uint64_t since = (uint64_t)std::chrono::duration_cast<std::chrono::nanoseconds>(now - at[i]).count();
            cur = std::max<uint64_t>(cur, rep[i].cur_round() + since / round_ns);
        }
        /* ...and our own PHC: a reply's CUR_ROUND was read before the reply
         * travelled, ~100 rounds (200 us) before it came, which the above
         * does not see (Starts came 0.2 ms later than the margin meant) */
        cur = std::max<uint64_t>(cur, phc_round());
        int margin_us;
        {
            std::scoped_lock lock(mu_);
            margin_us = std::min(join_margin_max_us_, join_margin_us_ << margin_level_);
        }
        synsus::StartRequest req;
        req.set_effective_round(cur + (uint64_t)margin_us * 1000 / round_ns + 3);
        req.set_run_id(run);
        req.set_through(req.effective_round() - 1);
        for (const synsus::Decision &d : ds)
            *req.add_decisions() = d;
        printf("coordinator: run 0x%llx membership 0x%02x at round %llu (margin %d us), %zu decisions (%d new, %d dropped); Start sent (round %llu)\n",
               (unsigned long long)run, members, (unsigned long long)req.effective_round(), margin_us, ds.size(), fresh_rounds, pruned,
               (unsigned long long)phc_round());
        std::vector<synsus::Status> o(v.size());
        /* Only until shortly after E: a member's Start waits for its run to
         * begin (for synsusctl), up to 2 s past E when it never does, and the
         * coordinator held up behind it brought nobody back for 2 s (E11,
         * 2026-10-19). Late replies are dropped; the handlers finish alone. */
        const auto sst = fanout(ids, std::max(5, margin_us / 1000 + 5), [&](uint32_t i, grpc::ClientContext *c, grpc::CompletionQueue *cq) {
            return peers_[i].stub->AsyncStart(c, req, cq);
        }, o);
        for (uint32_t i : ids)
            if (!sst[i].ok())
                printf("coordinator: start on node %u: %s\n", i, sst[i].error_message().c_str());
    }

    synsus_dev *dev_;
    std::string ptp_uds_;
    std::vector<Peer> peers_;
    long long ptp_max_offset_;
    uint32_t watchdog_rounds_;
    int heartbeat_ms_, join_margin_us_, join_margin_max_us_;
    /* The join margin backs off (reconfigure()): margin_level_ doublings of
     * join_margin_us_, up to join_margin_max_us_. Kept by every node, in
     * Prepare and Start, so a new coordinator knows how the last
     * configurations fared: eff_at_ is when the last Start's effective round
     * came (or, refused, when it was refused). */
    int margin_level_ = 0;
    bool have_eff_ = false;
    std::chrono::steady_clock::time_point eff_at_{};
    std::mutex mu_;
    std::mutex ptp_mu_;
    Ptp ptp_;
    bool ptp_stable_ = false;
    bool synsus_link_up_ = false;
    std::string synsus_iface_;
    int link_sock_ = -1;
    /* the coordinator, woken by the record stream (a node dropped from our
     * set, our own halt / leave / join) as well as by its heartbeat */
    std::mutex wake_mu_;
    std::condition_variable wake_cv_;
    bool wake_ = false;
    uint32_t seen_set_ = 0;
    void wake()
    {
        { std::scoped_lock l(wake_mu_); wake_ = true; }
        wake_cv_.notify_one();
    }
    int phc_fd_;
    /* The round now, from the card's PHC (round ids are PHC time / round
     * length + O, CFG_ROUND_OFFSET; CUR_ROUND reads 0 while the core's timing
     * is off): the stamp on
     * the coordinator's and the readiness lines, so the failure plots
     * (bench/scripts/e5_plot.py) place them on the records' time axis. */
public:
    uint64_t phc_round_now() { return phc_round(); }

private:
    uint64_t phc_round()
    {
        timespec t{};
        if (phc_fd_ < 0 || clock_gettime((~(clockid_t)phc_fd_ << 3) | 3, &t))
            return 0;
        return ((uint64_t)t.tv_sec * 1000000000ULL + (uint64_t)t.tv_nsec) / dev_->info.round_ns + conf_.round_offset;
    }
    uint64_t phc_ns()
    {
        timespec t{};
        if (phc_fd_ < 0 || clock_gettime((~(clockid_t)phc_fd_ << 3) | 3, &t))
            return 0;
        return (uint64_t)t.tv_sec * 1000000000ULL + (uint64_t)t.tv_nsec;
    }
    std::atomic<int> recheck_{0};      /* 1: the link, 2: the link and the clock (a time fault) */
    static constexpr uint8_t HALT_TIME_FAULT = 6;   /* synsus_core.v HALT_TIME_FAULT */
    uint64_t run_id_ = 0;               /* the ballot; the FPGA gets the low 32 bits */
    uint32_t membership_ = 0;
    synsus_config conf_{};                 /* what CONFIGURE got (round_offset included) */
    bool auto_ = true, started_ = false, held_ = false;
    std::vector<std::string> why_;      /* per node: the last reason it was not brought back (log on change) */
    /* the record stream, written by observe() */
    std::mutex obs_mu_;
    uint64_t last_commit_round_ = 0;
    uint32_t last_commit_run_ = 0;
    synsus_record last_event_{};
    uint64_t highest_run_ = 0;
    std::map<uint64_t, uint64_t> commit_seq_;     /* round -> seq, for FetchRounds */
    std::vector<OpenRound> open_;                 /* local delivery: rounds a HALT / LEAVE left open */
    uint32_t own_seen_end_ = 0;                   /* own_first + sent of the last commit or event seen */
    /* The restart decision's state (phase 1 and 2), under obs_mu_ and on
     * disk at state_path_: written before any reply that depends on it. */
    std::string state_path_;
    int state_fd_ = -1;

public:
    bool spin_ = false;                 /* the observer spins (synsusd_cores > 0) */
    bool ptp_kept_ = false;             /* ptp4l was running when we started */

private:
    uint64_t promised_ = 0;
    bool kept_halt_ = false;
    uint64_t kept_halt_round_ = 0, kept_halt_row_ = 0;
    uint32_t kept_halt_used_ = 0;
    uint64_t accepted_run_ = 0;
    /* The log's mapping (docs/run_timebase.md 6): the round length and offset
     * its round ids are counted with. 0: no log yet. */
    uint32_t log_round_ns_ = 0;
    uint64_t log_offset_ = 0;
    uint64_t accepted_through_ = 0;
    uint64_t applied_through_ = 0;      /* proto Status.applied_through */
    std::vector<synsus::Decision> accepted_;
    bool accepted_applied_ = true;
    bool no_state_ = true;
    uint32_t last_rec_kind_ = SYNSUS_VERDICT_KIND_LEAVE;   /* the last record drained (none yet: nothing open) */
    uint64_t last_rec_round_ = 0;

    /* One line a field; a decision is "d ROUND OUTCOME COUNT...", the last
     * line "end" (how it is written: below). */
    void save_state()
    {
        std::string b;
        char line[256];
        auto add = [&](const char *fmt, auto... a) { snprintf(line, sizeof line, fmt, a...); b += line; };
        add("promised %llu\nlast_commit %llu %u\n", (unsigned long long)promised_, (unsigned long long)last_commit_round_, last_commit_run_);
        add("log %u %llu\n", log_round_ns_, (unsigned long long)log_offset_);
        if (kept_halt_)
            add("halt %llu %llu %u\n", (unsigned long long)kept_halt_round_, (unsigned long long)kept_halt_row_, kept_halt_used_);
        add("accepted %llu %llu %d\n", (unsigned long long)accepted_run_, (unsigned long long)accepted_through_, accepted_applied_ ? 1 : 0);
        add("applied_through %llu\n", (unsigned long long)applied_through_);
        for (const synsus::Decision &d : accepted_) {
            add("d %llu %d", (unsigned long long)d.round(), (int)d.outcome());
            for (uint32_t c : d.counts()) add(" %u", c);
            b += "\n";
        }
        add("no_state %d\nlast_record %u %llu\n", no_state_ ? 1 : 0, last_rec_kind_, (unsigned long long)last_rec_round_);
        b += "end\n";
        /* One pwrite over the file, kept open, then the length: a single write
         * happens whole or not at all when synsusd dies, and the reader stops at
         * "end", so an older, longer tail past it is never read. No fsync and
         * no rename: the file has to survive synsusd, not the host - the page
         * cache does that, and a host that died comes back with a fresh
         * record ring, which the replay check turns into no_state (observe());
         * a file cut short by that crash has no "end" line, the same.
         * fsync was 0.5-1.2 ms and the rename 0.3-0.4 ms, twice on the
         * recovery's critical path (Prepare, Start). */
        if (state_fd_ < 0)
            state_fd_ = open(state_path_.c_str(), O_RDWR | O_CREAT, 0644);
        if (state_fd_ < 0 || pwrite(state_fd_, b.data(), b.size(), 0) != (ssize_t)b.size() ||
            ftruncate(state_fd_, (off_t)b.size()))
            fprintf(stderr, "state: %s: %s\n", state_path_.c_str(), strerror(errno));
    }

    void load_state()
    {
        std::ifstream f(state_path_);
        if (!f) {
            printf("state: no %s: this node sits out decisions until it commits in a run it was started into\n",
                   state_path_.c_str());
            return;
        }
        std::string line;
        bool complete = false;
        while (std::getline(f, line)) {
            if (line == "end") {
                complete = true;
                break;          /* what follows is an older version's tail */
            }
            std::istringstream in(line);
            std::string k;
            in >> k;
            if (k == "promised") in >> promised_;
            else if (k == "last_commit") in >> last_commit_round_ >> last_commit_run_;
            else if (k == "halt") { in >> kept_halt_round_ >> kept_halt_row_ >> kept_halt_used_; kept_halt_ = true; }
            else if (k == "accepted") { int a; in >> accepted_run_ >> accepted_through_ >> a; accepted_applied_ = a; }
            else if (k == "no_state") { int a; in >> a; no_state_ = a; }
            else if (k == "applied_through") in >> applied_through_;
            else if (k == "log") in >> log_round_ns_ >> log_offset_;
            else if (k == "last_record") in >> last_rec_kind_ >> last_rec_round_;
            else if (k == "d") {
                uint64_t r; int o; uint32_t c;
                in >> r >> o;
                synsus::Decision d;
                d.set_round(r);
                d.set_outcome((synsus::Decision::Outcome)o);
                while (in >> c) d.add_counts(c);
                accepted_.push_back(d);
            }
        }
        if (!complete) {
            /* written when the host died: nothing in it can be trusted */
            printf("state: %s is incomplete: this node sits out decisions until it commits\n", state_path_.c_str());
            promised_ = 0;
            last_commit_round_ = 0;
            last_commit_run_ = 0;
            kept_halt_ = false;
            accepted_run_ = 0;
            accepted_through_ = 0;
            applied_through_ = 0;
            log_round_ns_ = 0;
            log_offset_ = 0;
            accepted_.clear();
            accepted_applied_ = true;
            last_rec_kind_ = SYNSUS_VERDICT_KIND_LEAVE;
            last_rec_round_ = 0;
        }
        no_state_ = !complete || no_state_;
        highest_run_ = std::max(highest_run_, promised_);
        printf("state: %s: promised 0x%llx, last commit %llu, %s, %zu decisions of run 0x%llx through %llu%s\n",
               state_path_.c_str(), (unsigned long long)promised_, (unsigned long long)last_commit_round_,
               kept_halt_ ? ("halt record of round " + std::to_string(kept_halt_round_)).c_str() : "no halt record",
               accepted_.size(), (unsigned long long)accepted_run_, (unsigned long long)accepted_through_,
               accepted_applied_ ? "" : " (not yet applied)");
    }
};

} // namespace

int main(int argc, char **argv)
{
    const char *cfg_path = "synsus.cfg", *path = nullptr;
    int node_override = -1;

    /* synsusd runs detached with stdout in a log file: line-buffered, or its
     * own lines sit in the buffer while ptp4l's (a child, unbuffered) appear */
    setvbuf(stdout, nullptr, _IOLBF, 0);

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--cfg") && i + 1 < argc)
            cfg_path = argv[++i];
        else if (!strcmp(argv[i], "--dev") && i + 1 < argc)
            path = argv[++i];
        else if (!strcmp(argv[i], "--node") && i + 1 < argc)
            node_override = atoi(argv[++i]);
        else {
            fprintf(stderr, "usage: %s [--cfg synsus.cfg] [--dev /dev/synsusN] [--node N]\n", argv[0]);
            return 2;
        }
    }

    /* Which node we are: the [nodeN] section naming this host. */
    const Cfg cfg = Cfg::load(cfg_path);
    char hostname[256] = "";
    gethostname(hostname, sizeof hostname - 1);
    std::string me;
    uint32_t node_count = 0;
    for (auto &[sec, keys] : cfg.s) {
        if (sec.rfind("node", 0) != 0)
            continue;
        node_count++;
        if (node_override >= 0 ? sec == "node" + std::to_string(node_override)
                               : keys.count("host") && keys.at("host") == hostname)
            me = sec;
    }
    if (me.empty()) {
        fprintf(stderr, "%s: no [nodeN] section with host = %s\n", cfg_path, hostname);
        return 2;
    }
    const uint32_t node_id = (uint32_t)strtoul(me.c_str() + 4, nullptr, 10);
    const std::string ctl = cfg.get(me, "ctl"), synsus_iface = cfg.get(me, "synsus_iface"),
                      ctl_iface = cfg.get(me, "ctl_iface"), synsus_netns = cfg.get(me, "synsus_netns");
    const bool gm = cfg.num("cluster", "grandmaster") == node_id;

    /* The device: the one on ctl_iface's card unless told otherwise. */
    std::string dev_path = path ? path : dev_for_iface(ctl_iface);
    if (dev_path.empty()) {
        fprintf(stderr, "no /dev/synsusN on the same card as %s (is %s in this namespace? is the card flashed?)\n",
                ctl_iface.c_str(), ctl_iface.c_str());
        return 1;
    }
    synsus_dev dev;
    int ret = synsus_dev_open(&dev, dev_path.c_str());
    if (ret) {
        fprintf(stderr, "open %s: %s\n", dev_path.c_str(), strerror(-ret));
        return 1;
    }
    /* Before any thread or child: they inherit it. */
    const int synsusd_cores = cfg.s.at("cluster").count("synsusd_cores") ? (int)cfg.num("cluster", "synsusd_cores") : 2;
    const std::vector<int> cpus =
        pin_off_bench(dev_path, cfg.s.at("cluster").count("synsusd_cpus") ? cfg.get("cluster", "synsusd_cpus") : "", synsusd_cores);

    /* Whatever the last process left: the core is quiet until Prepare. */
    synsus_dev_disable(&dev);

    /* The cluster and the round into the dataplane, before anything else. */
    const synsus_config conf = derive_round(cfg, dev.info, node_id, node_count);
    if ((ret = synsus_dev_configure(&dev, &conf))) {
        fprintf(stderr, "SYNSUS_IOC_CONFIGURE: %s\n", strerror(-ret));
        return 1;
    }

    int st;
    waitpid(spawn({"ip", "-n", synsus_netns.c_str(), "link", "set", synsus_iface.c_str(), "up"}), &st, 0);
    const std::string state_dir = cfg.s.at("cluster").count("state_dir") ? cfg.get("cluster", "state_dir") : "/var/tmp/synsus";
    mkdir(state_dir.c_str(), 0755);
    const bool ptp_kept = start_ptp(ctl_iface.c_str(), gm,
              cfg.s.at("cluster").count("phc2sys") && cfg.num("cluster", "phc2sys") != 0,
              state_dir + "/ptp4l." + ctl_iface + ".log",
              cfg.s.at("cluster").count("ptp_log_sync_interval") ? (int)cfg.num("cluster", "ptp_log_sync_interval") : -7);

    /* The record stream, read-only, for the coordinator (not the proposal
     * ring: mapping that would tell the driver a zero-copy proposer took over).
     * The cursor starts 64 records back: a halt (and the commits before it)
     * that happened while no synsusd ran is still the stream's tail. */
    if ((ret = synsus_dev_map_observer(&dev))) {
        fprintf(stderr, "mapping the record stream: %s\n", strerror(-ret));
        return 1;
    }
    dev.zc_next_seq = dev.zc_next_seq > 64 ? dev.zc_next_seq - 64 : 0;
    /* The watchdog (count_ack.md 12): if synsusd stops kicking, the node leaves at
     * a round boundary by itself. [cluster] watchdog_ms, 0 = off. */
    auto opt = [&](const char *key, long long dflt) {
        return cfg.s.at("cluster").count(key) ? cfg.num("cluster", key) : dflt;
    };
    const uint32_t watchdog_rounds = (uint32_t)(opt("watchdog_ms", 50) * 1000000LL / dev.info.round_ns);
    if ((ret = synsus_dev_set_watchdog(&dev, watchdog_rounds))) {
        fprintf(stderr, "SYNSUS_IOC_SET_WATCHDOG: %s\n", strerror(-ret));
        return 1;
    }
    std::vector<Peer> peers;
    for (uint32_t i = 0; i < node_count; i++) {
        const std::string sec = "node" + std::to_string(i), addr = cfg.get(sec, "ctl");
        /* gRPC's reconnect backoff after a peer's server went away starts
         * near 1 s and grows: a restarted synsusd answered for a second before
         * its coordinator heard it (F1w, 2026-10-08). 10 ms, at most 100. */
        grpc::ChannelArguments args;
        args.SetInt(GRPC_ARG_INITIAL_RECONNECT_BACKOFF_MS, 10);
        args.SetInt(GRPC_ARG_MIN_RECONNECT_BACKOFF_MS, 10);
        args.SetInt(GRPC_ARG_MAX_RECONNECT_BACKOFF_MS, 100);
        peers.push_back({i, addr, synsus::Node::NewStub(grpc::CreateCustomChannel(addr, grpc::InsecureChannelCredentials(), args))});
    }
    /* The card's PHC, for the log's round stamps (synsus_clock.c's rule). */
    int phc_fd = -1;
    {
        char sys[512], pci[PATH_MAX], cand[PATH_MAX];
        snprintf(sys, sizeof sys, "/sys/class/synsus/%s/device/..", strrchr(dev_path.c_str(), '/') + 1);
        if (realpath(sys, pci))
            for (int i = 0; i < 32 && phc_fd < 0; i++) {
                snprintf(sys, sizeof sys, "/sys/class/ptp/ptp%d/device", i);
                if (realpath(sys, cand) && !strcmp(cand, pci)) {
                    snprintf(sys, sizeof sys, "/dev/ptp%d", i);
                    phc_fd = open(sys, O_RDONLY);
                }
            }
    }
    /* The restart decision's state (promise, halt record, decisions): on a
     * local disk, [cluster] state_dir, default /var/tmp/synsus. */
    Node node(&dev, "/var/run/ptp4l", std::move(peers), opt("ptp_max_offset_ns", 50), watchdog_rounds,
              (int)opt("heartbeat_ms", 10), (int)opt("join_margin_us", 500), (int)opt("join_margin_max_us", 0),
              state_dir + "/synsusd.node" + std::to_string(node_id) + ".state", synsus_netns, synsus_iface, phc_fd, conf);
    grpc::ServerBuilder builder;
    int port = 0;
    builder.AddListeningPort(ctl, grpc::InsecureServerCredentials(), &port);
    builder.RegisterService(&node);
    std::unique_ptr<grpc::Server> server = builder.BuildAndStart();
    if (!server || port <= 0) {
        fprintf(stderr, "cannot listen on %s (an address on %s?)\n", ctl.c_str(), ctl_iface.c_str());
        return 1;
    }
    node.spin_ = synsusd_cores > 0;
    node.ptp_kept_ = ptp_kept;
    node.start_threads();
    if (synsusd_cores > 0)
        keep_awake(cpus);
    printf("synsusd: up (round %llu)\n", (unsigned long long)node.phc_round_now());
    printf("synsusd: %s is node %u of %u, round %u ns; Synsus on %s (netns %s), control on %s, listening on %s, PTP %s\n",
           dev_path.c_str(), dev.info.node_id, dev.info.node_count, dev.info.round_ns, synsus_iface.c_str(), synsus_netns.c_str(),
           ctl_iface.c_str(), ctl.c_str(), gm ? "grandmaster" : "slave");
    server->Wait();
    synsus_dev_close(&dev);
    return 0;
}
