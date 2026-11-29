// SPDX-License-Identifier: BSD-2-Clause-Views
/*
 * synsusctl - every synsusd from one shell.
 *
 * It keeps no state machine of its own. Each command is fanned out to all
 * nodes in parallel and every reply is the node's status at that moment (its
 * hardware's, plus what its synsusd keeps for recovery); that printout IS the
 * cluster's state, and a command is always allowed - the
 * node's driver refuses what the core cannot do.
 *
 *   status                          GetStatus everywhere, and the hop latencies
 *                                   (below)
 *   prepare [run_id] [membership]   Prepare: a run id (default: the nodes' PHC
 *                                   in us << 4 | 15, docs/run_timebase.md 10,
 *                                   or the next id above every node's highest
 *                                   run) and a membership bitmap (default:
 *                                   every configured node). Across a change of
 *                                   round length it also sends the round
 *                                   offset that continues the log's count
 *                                   (docs/run_timebase.md 6)
 *   start [rounds_ahead] [continue] check the clocks (below), read CUR_ROUND
 *                                   from the first node whose timing is armed,
 *                                   add the margin ([cluster] rounds_ahead,
 *                                   e.g. 2000 = 8 ms at 4 us), Start every
 *                                   node at that round. Round ids are PHC time
 *                                   / round length + O on every node, so one
 *                                   number is the same instant everywhere; the
 *                                   hosts' own clocks never enter into it.
 *                                   Start names the run this session prepared
 *                                   last, else the highest run the nodes
 *                                   report (synsusd takes only the run it
 *                                   promised). Without `continue` it is a new
 *                                   log (docs/run_timebase.md 7): no decisions;
 *                                   the nodes forget their kept halt records
 *                                   and the old log's round numbers.
 *                                   `continue` keeps the log.
 *   stop                            automatic recovery off everywhere, then Stop
 *                                   everywhere (each node leaves at a round boundary)
 *   auto on|off                     the coordinators' automatic rejoin / restart
 *                                   (docs/recovery.md); on by default from the
 *                                   first start after synsusd starts; stop turns it
 *                                   off, and only `auto on` (or a new synsusd)
 *                                   turns it back on
 *   leave N                         Hold node N (keep it out) and Stop it: a clean
 *                                   leave, the others go on without it
 *   rejoin N                        release node N; the coordinator brings it back
 *   quit
 *
 * THE HOP LATENCIES. Every node's dataplane keeps, as ToDs on the shared PHC,
 * when its last control frame left the tx engine and when the MAC finished
 * sending it, and per peer when the MAC finished receiving the peer's last
 * control frame and when it reached the ladder (synsus_probe.v). status prints,
 * for every ordered pair (k -> n):
 *   tx      = k.tx_mac  - k.tx_ctrl           Corundum's transmit pipeline on k
 *   fabric  = n.rx_mac[k] - k.tx_mac          the wire and the switch
 *   rx      = n.rx_ladder[k] - n.rx_mac[k]    Corundum's receive pipeline on n
 * The readings were not taken in the same round (one GetStatus per node,
 * some rounds apart), but every control frame leaves at the same offset into its
 * round, so the differences are taken modulo the round length: right as long
 * as a hop is shorter than a round, which it has to be for the protocol to
 * work at all.
 *
 * THE CLOCK GATE. A run only works if every node's PHC agrees to within the
 * round's guard ([cluster] guard_ns, 50 ns): that is the skew the round
 * structure was designed for, and the FPGA cannot tell for itself (its
 * TIME_VALID is tied high). So start refuses unless every node's ptp4l
 * answers, they all name the same grandmaster, and every |master_offset| is
 * within [cluster] ptp_max_offset_ns (50; 0 turns the gate off, for a
 * single-node test). A step after the start is the core's own time_fault.
 *
 *   synsusctl [--cfg synsus.cfg]     (the configs live in bench/cfg/; synsustb passes one)
 *
 * The nodes are the [nodeN] sections of the file, reached at their ctl
 * addresses.
 */
#include "synsus_cfg.h"
#include "synsus_control.grpc.pb.h"

#include <grpcpp/grpcpp.h>

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fstream>
#include <future>
#include <iostream>
#include <map>
#include <memory>
#include <sstream>
#include <string>
#include <vector>

/* From kernel/synsus_regs.h, for the status bits. */
extern "C" {
#include "synsus_regs.h"
}

namespace {

struct Node {
    uint32_t id;
    std::string addr;
    std::unique_ptr<synsus::Node::Stub> stub;
};

struct Reply {
    uint32_t id;
    grpc::Status rpc;
    synsus::Status st;
};

/* One RPC on every node at once; the result in node order. */
template <class Rpc>
std::vector<Reply> fan_out(std::vector<Node> &nodes, std::chrono::milliseconds timeout, Rpc rpc)
{
    std::vector<std::future<Reply>> futures;
    for (Node &n : nodes)
        futures.push_back(std::async(std::launch::async, [&n, timeout, &rpc] {
            grpc::ClientContext ctx;
            ctx.set_deadline(std::chrono::system_clock::now() + timeout);
            Reply r{n.id, grpc::Status::OK, {}};
            r.rpc = rpc(*n.stub, ctx, &r.st);
            return r;
        }));
    std::vector<Reply> out;
    for (auto &f : futures)
        out.push_back(f.get());
    return out;
}

void print(const std::vector<Node> &nodes, const std::vector<Reply> &replies)
{
    for (size_t i = 0; i < replies.size(); i++) {
        const Reply &r = replies[i];
        printf("node %u @ %s: ", r.id, nodes[i].addr.c_str());
        if (!r.rpc.ok()) {
            printf("RPC failed: %s\n", r.rpc.error_message().c_str());
            continue;
        }
        const synsus::Status &s = r.st;
        printf("status 0x%02x run 0x%x sound 0x%02x member 0x%02x round %llu commits %llu halts %u fault 0x%x seq %llu\n",
               s.core_status(), s.cur_run_id(), s.sound_set(), s.membership(),
               (unsigned long long)s.cur_round(), (unsigned long long)s.commit_count(),
               s.halt_count(), s.fault(), (unsigned long long)s.seq());
        if (s.core_status() & SYNSUS_CORE_STATUS_HALTED)
            printf("    HALTED: reason %u round %llu witness 0x%02x, row %016llx compared under 0x%02x\n", s.halt_reason(),
                   (unsigned long long)s.halt_round(), s.halt_witness(), (unsigned long long)s.halt_self_ack(),
                   (s.halt_sound_set() >> 8) & 0xff);
        static const char *kind[] = { "-", "HALT", "LEAVE", "JOIN" };
        printf("    last commit %llu (run ..%08llx); last event %s reason %u round %llu run ..%08llx;%s%s%s%s\n",
               (unsigned long long)s.last_commit_round(), (unsigned long long)s.last_commit_run(),
               s.last_event_kind() < 4 ? kind[s.last_event_kind()] : "?", s.last_event_reason(),
               (unsigned long long)s.last_event_round(), (unsigned long long)s.last_event_run(),
               (s.core_status() & SYNSUS_CORE_STATUS_RUNNING) ? " running" : "",
               (s.core_status() & SYNSUS_CORE_STATUS_WATCHDOG) ? " watchdog-fenced" : "",
               s.held() ? " held" : "", s.auto_recover() ? " auto" : "");
        if (!s.synsus_link_up())
            printf("    SYNSUS LINK DOWN (not brought back until it is up)\n");
        if (s.kept_halt() || s.accepted_run() || s.no_state() || s.uninformed_round()) {
            printf("    restart state:");
            if (s.uninformed_round())
                printf(" stopped without a record: uninformed about round %llu;", (unsigned long long)s.uninformed_round());
            if (s.kept_halt())
                printf(" halt record round %llu row %016llx under 0x%02x;", (unsigned long long)s.kept_halt_round(),
                       (unsigned long long)s.kept_halt_row(), s.kept_halt_used_set());
            if (s.accepted_run())
                printf(" %d decisions of run 0x%llx through %llu%s;", s.accepted_size(), (unsigned long long)s.accepted_run(),
                       (unsigned long long)s.accepted_through(), s.accepted_applied() ? "" : " (not final yet)");
            printf("%s\n", s.no_state() ? " NO STATE FILE (sits out decisions)" : "");
        }
        if (s.round_offset() || (s.log_round_ns() && s.log_round_ns() != s.round_ns()))
            printf("    round offset %llu; the log: %u ns rounds, offset %llu\n", (unsigned long long)s.round_offset(),
                   s.log_round_ns(), (unsigned long long)s.log_round_offset());
        if (s.ptp_ok())
            printf("    ptp: offset %lld ns, gm %s%s\n", (long long)s.ptp_offset_ns(), s.ptp_gm().c_str(),
                   s.ptp_gm_present() ? "" : " (self)");
        else
            printf("    ptp: ptp4l does not answer\n");
    }
}

/* A ToD from the probes (sec << 32 | ns) as nanoseconds. */
long long tod_ns(uint64_t tod)
{
    return (long long)(tod >> 32) * 1000000000LL + (long long)(tod & 0xffffffffu);
}

/* a - b, modulo the round: the two were sampled in different rounds */
long long mod_round(long long a, long long b, long long round)
{
    long long d = (a - b) % round;
    return d < 0 ? d + round : d;
}

/* The hop latencies from one status fan-out (see the header). */
void print_hops(const std::vector<Reply> &replies)
{
    for (const Reply &to : replies) {
        if (!to.rpc.ok())
            continue;
        const long long round = to.st.round_ns();
        for (const Reply &from : replies) {
            if (!from.rpc.ok() || from.id == to.id || (int)to.st.rx_mac_tod_size() <= (int)from.id)
                continue;
            const uint64_t rx_mac = to.st.rx_mac_tod(from.id), rx_ladder = to.st.rx_ladder_tod(from.id);
            if (!rx_mac || !from.st.tx_mac_tod())
                continue;
            printf("hop %u -> %u: tx %lld ns, fabric %lld ns, rx %lld ns  (control frame, mod %lld ns round)\n",
                   from.id, to.id,
                   mod_round(tod_ns(from.st.tx_mac_tod()), tod_ns(from.st.tx_ctrl_tod()), round),
                   mod_round(tod_ns(rx_mac), tod_ns(from.st.tx_mac_tod()), round),
                   mod_round(tod_ns(rx_ladder), tod_ns(rx_mac), round), round);
        }
    }
}

/* The clock gate: every node synced to one grandmaster within max_offset_ns.
 * Prints why not; true if the cluster may start. */
bool clocks_agree(const std::vector<Reply> &replies, long long max_offset_ns)
{
    bool ok = true;
    const std::string *gm = nullptr;

    for (const Reply &r : replies) {
        if (!r.rpc.ok() || !r.st.ptp_ok()) {
            printf("node %u: no ptp4l status\n", r.id);
            ok = false;
            continue;
        }
        if (!gm)
            gm = &r.st.ptp_gm();
        else if (r.st.ptp_gm() != *gm) {
            printf("node %u: grandmaster %s, but node %u has %s\n", r.id, r.st.ptp_gm().c_str(),
                   replies[0].id, gm->c_str());
            ok = false;
        }
        const long long off = r.st.ptp_offset_ns();
        if (off > max_offset_ns || off < -max_offset_ns) {
            printf("node %u: offset %lld ns, more than %lld\n", r.id, off, max_offset_ns);
            ok = false;
        }
    }
    return ok;
}

} // namespace

int main(int argc, char **argv)
{
    const char *cfg_path = "synsus.cfg";

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--cfg") && i + 1 < argc)
            cfg_path = argv[++i];
        else {
            fprintf(stderr, "usage: %s [--cfg synsus.cfg]\n", argv[0]);
            return 2;
        }
    }
    const Cfg cfg = Cfg::load(cfg_path);
    const long long ptp_max_offset_ns = cfg.num("cluster", "ptp_max_offset_ns");
    const uint64_t default_ahead = (uint64_t)cfg.num("cluster", "rounds_ahead");

    std::vector<Node> nodes;
    uint32_t everyone = 0;
    for (auto &[sec, keys] : cfg.s) {
        if (sec.rfind("node", 0) != 0)
            continue;
        const uint32_t id = (uint32_t)strtoul(sec.c_str() + 4, nullptr, 10);
        const std::string &addr = cfg.get(sec, "ctl");
        nodes.push_back({id, addr, synsus::Node::NewStub(grpc::CreateChannel(addr, grpc::InsecureChannelCredentials()))});
        everyone |= 1u << id;
    }
    if (nodes.empty()) {
        fprintf(stderr, "%s: no [nodeN] sections\n", cfg_path);
        return 2;
    }

    /* The run the last prepare named: start names it (else the nodes' highest). */
    uint64_t prepared_run = 0;
    const std::chrono::milliseconds rpc_timeout(5000);

    printf("synsusctl: %zu nodes; commands: status, prepare [run_id] [membership], start [rounds_ahead] [continue], stop, quit\n",
           nodes.size());
    std::string line;
    while (std::cout << "synsus> " && std::getline(std::cin, line)) {
        std::istringstream in(line);
        std::string cmd;
        in >> cmd;
        if (cmd.empty())
            continue;
        if (cmd == "quit" || cmd == "exit")
            break;

        if (cmd == "status") {
            auto replies = fan_out(nodes, rpc_timeout, [](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                return s.GetStatus(&c, synsus::Empty(), o);
            });
            print(nodes, replies);
            print_hops(replies);
        } else if (cmd == "prepare") {
            std::string a, b;
            in >> a >> b;
            synsus::RunConfig cfg;
            const auto st = fan_out(nodes, rpc_timeout, [](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                return s.GetStatus(&c, synsus::Empty(), o);
            });
            /* The ballot (docs/run_timebase.md 5): the nodes' PHC in us, the
             * operator's id (15) in the low 4 bits; above every run a node has
             * seen, or the next id above that. (A counter seeded from the wall
             * clock in seconds used to run ahead of it: 8000 past it after a halt
             * storm on 2026-10-12.) */
            uint64_t phc = 0, top = 0;
            for (const Reply &r : st)
                if (r.rpc.ok()) {
                    phc = std::max<uint64_t>(phc, r.st.phc_ns());
                    top = std::max<uint64_t>(top, r.st.highest_run());
                }
            uint64_t run = (phc / 1000) << RUN_NODE_BITS | RUN_OPERATOR;
            if (run <= top)
                run = ((top >> RUN_NODE_BITS) + 1) << RUN_NODE_BITS | RUN_OPERATOR;
            if (!a.empty())
                run = strtoull(a.c_str(), nullptr, 0);
            cfg.set_run_id(run);
            cfg.set_membership(b.empty() ? everyone : (uint32_t)strtoul(b.c_str(), nullptr, 0));
            /* Across a change of round length the count continues (docs/run_timebase.md
             * 6): the offset that puts the new round length's first round past the
             * last round of every node's log. Nodes whose log has this round length
             * keep their offset unless another node's log needs more. */
            bool change = false, mixed = false, have = false;
            uint64_t off = 0;
            uint32_t rns = 0;
            for (const Reply &r : st) {
                if (!r.rpc.ok())
                    continue;
                if (rns && r.st.round_ns() != rns)
                    mixed = true;
                rns = r.st.round_ns();
                if (!r.st.log_round_ns())
                    continue;
                uint64_t want = r.st.log_round_offset();
                if (r.st.log_round_ns() != r.st.round_ns()) {
                    change = true;
                    const uint64_t t = r.st.phc_ns();
                    want = t / r.st.log_round_ns() + r.st.log_round_offset() + 1 - t / r.st.round_ns();
                }
                /* O is modulo 2^64 (the core adds it so): going to a shorter round it
                 * is "negative", so the largest is taken by the signed difference */
                if (!have || (int64_t)(want - off) > 0)
                    off = want;
                have = true;
            }
            if (mixed) {
                printf("the nodes run different round lengths (one synsus.cfg for all): not preparing\n");
                continue;
            }
            /* Also without a change of length when the nodes' offsets differ: a node
             * with no log at this length (a newcomer: S4 joining the five whose log
             * already ran 8000-ns rounds, 2026-10-23) keeps O = 0, its round ids are
             * on another count and the Start's E lies years ahead of it. */
            bool differ = false;
            for (const Reply &r : st)
                if (r.rpc.ok() && r.st.round_offset() != off)
                    differ = true;
            if (change || (have && differ)) {
                cfg.set_set_round_offset(true);
                cfg.set_round_offset(off);
            }
            prepared_run = cfg.run_id();
            printf("prepare: run 0x%llx membership 0x%02x%s\n", (unsigned long long)cfg.run_id(), cfg.membership(),
                   cfg.set_round_offset() ? (", round offset " + std::to_string(off) + (change ? " (the round length changed)" : " (the nodes disagreed)")).c_str() : "");
            print(nodes, fan_out(nodes, rpc_timeout, [&cfg](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                return s.Prepare(&c, cfg, o);
            }));
        } else if (cmd == "start") {
            /* start [rounds_ahead] [continue]: continue keeps the log (a restart,
             * e.g. across a change of round length); otherwise a new log */
            std::string a, w;
            bool cont = false;
            while (in >> w) {
                if (w == "continue") cont = true;
                else a = w;
            }
            const uint64_t ahead = a.empty() ? default_ahead : strtoull(a.c_str(), nullptr, 0);

            /* The effective round has to be one number for the whole cluster,
             * read from a clock every node shares: any one node's CUR_ROUND. */
            auto now = fan_out(nodes, rpc_timeout, [](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                return s.GetStatus(&c, synsus::Empty(), o);
            });
            const Reply *ref = nullptr;
            for (const Reply &r : now)
                if (r.rpc.ok() && (r.st.core_status() & SYNSUS_CORE_STATUS_TIMING_ARMED)) {
                    ref = &r;
                    break;
                }
            if (!ref) {
                printf("no node has its timing armed; prepare first\n");
                print(nodes, now);
                continue;
            }
            if (ptp_max_offset_ns > 0 && !clocks_agree(now, ptp_max_offset_ns)) {
                printf("clocks not synced; not starting (ptp_max_offset_ns = 0 in synsus.cfg starts anyway)\n");
                continue;
            }
            /* the run prepared here, or (a fresh synsusctl, as synsustb runs it)
             * the one the nodes promised last */
            uint64_t run = 0;
            for (const Reply &r : now)
                if (r.rpc.ok()) run = std::max<uint64_t>(run, r.st.highest_run());
            if (prepared_run) run = prepared_run;
            synsus::StartRequest req;
            req.set_effective_round(ref->st.cur_round() + ahead);
            req.set_run_id(run);
            req.set_through(req.effective_round() - 1);
            req.set_fresh(!cont);
            printf("start: round %llu (node %u is at %llu, +%llu)\n", (unsigned long long)req.effective_round(),
                   ref->id, (unsigned long long)ref->st.cur_round(), (unsigned long long)ahead);
            /* synsusd waits until that round arrives, so the RPC may too. */
            const auto timeout = rpc_timeout + std::chrono::milliseconds(ahead * ref->st.round_ns() / 1000000);
            print(nodes, fan_out(nodes, timeout, [&req](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                return s.Start(&c, req, o);
            }));
        } else if (cmd == "stop") {
            /* the coordinators first, or they would start the cluster again */
            synsus::Flag off;
            fan_out(nodes, rpc_timeout, [&off](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                return s.SetAuto(&c, off, o);
            });
            print(nodes, fan_out(nodes, rpc_timeout, [](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                return s.Stop(&c, synsus::Empty(), o);
            }));
        } else if (cmd == "auto") {
            std::string a;
            in >> a;
            synsus::Flag f;
            f.set_on(a == "on");
            print(nodes, fan_out(nodes, rpc_timeout, [&f](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                return s.SetAuto(&c, f, o);
            }));
        } else if (cmd == "leave" || cmd == "rejoin") {
            uint32_t n = nodes.size();
            in >> n;
            if (n >= nodes.size()) {
                printf("%s N: N is a node id below %zu\n", cmd.c_str(), nodes.size());
                continue;
            }
            std::vector<Node> one;
            one.push_back({nodes[n].id, nodes[n].addr, std::move(nodes[n].stub)});
            synsus::Flag f;
            f.set_on(cmd == "leave");
            fan_out(one, rpc_timeout, [&f](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                return s.Hold(&c, f, o);
            });
            if (cmd == "leave")
                fan_out(one, rpc_timeout, [](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                    return s.Stop(&c, synsus::Empty(), o);
                });
            nodes[n].stub = std::move(one[0].stub);
            print(nodes, fan_out(nodes, rpc_timeout, [](synsus::Node::Stub &s, grpc::ClientContext &c, synsus::Status *o) {
                return s.GetStatus(&c, synsus::Empty(), o);
            }));
        } else {
            printf("commands: status, prepare [run_id] [membership], start [rounds_ahead], stop, auto on|off, leave N, rejoin N, quit\n");
        }
    }
    return 0;
}
