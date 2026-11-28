"""test_scar_cluster5.py - five scarHW replicas (t = 2): decisions after round 2,
locks relayed, the early stopping of POPUC (min(f + 2, t + 1) rounds). The models
are test_scar_cluster.py's."""
import cocotb

from test_scar_cluster import Cluster, run, R_STATUS, K_DECIDE, K_HALT, rejoin, check_rejoined


@cocotb.test()
async def f0_failure_free(dut):
    """Five proposers, no failure: every instance decides in two rounds (Fig. 4a)."""
    c = Cluster(dut, n=5, seed=11, latency=60)
    await c.start(round_ns=1600)
    await run(c, {k: 12 for k in range(5)})
    c.check_agreement()
    for nd in c.nodes:
        for p in c.nodes:
            c.check_requests(p, 12, nd)
        assert all(r["round"] == 2 for r in nd.decisions())


@cocotb.test()
async def f1_crash_after_one_send(dut):
    """Fig. 4c: in one instance node 4's round-1 message reaches only node 3, then node 4 is
    gone. Node 3 locks at the end of round 1, nodes 0-2 (who suspect node 4) do not; the
    decision moves to round 3, the same set (with node 4's value) everywhere."""
    st = {"inst": None}

    def drop(s, d, f):
        if s != 4:
            return False
        inst = int.from_bytes(f[52:60], "little")
        if st["inst"] is None and f[43] == 1 and f[46] == 1 and inst >= 6 and (f[47] & ~f[48] & 0x10):
            st["inst"] = inst                     # the first instance where node 4 proposes a value
        if st["inst"] is None:
            return False
        if inst == st["inst"] and f[46] == 1 and d == 3:
            return False                          # this one gets through
        return True

    c = Cluster(dut, n=5, seed=12, latency=60)
    c.drop = drop
    await c.start(round_ns=1600)
    await run(c, {0: 15, 1: 15, 2: 15, 3: 15, 4: 15}, count_at=c.nodes[:4], limit=400000, count_from=[0, 1, 2, 3])
    by = c.check_agreement(nodes=c.nodes[:4])
    x = st["inst"]
    assert x is not None
    rounds = {nd.i: [r["round"] for r in nd.decisions() if r["inst"] == x][0] for nd in c.nodes[:4]}
    assert all(v == 3 for v in rounds.values()), rounds
    v, hb, vals = by[x][1]
    assert v & 0x10 and 4 in dict(vals), "node 4's value is in the decision of instance %d" % x
    # afterwards node 4 is missing from every instance: three rounds each (f + 2)
    later = [r for r in c.nodes[0].decisions() if r["inst"] > x + 1]
    assert later and all(r["round"] == 3 and not r["values"] & 0x10 for r in later), [(r["inst"], r["round"]) for r in later]
    sts = [await nd.rd_reg(R_STATUS) for nd in c.nodes[:4]]
    assert all(not s & 4 for s in sts), [hex(s) for s in sts]


@cocotb.test()
async def f2_two_crashes(dut):
    """t = 2 failures (nodes 3 and 4 silent from the start of an instance): nodes 0-2 still
    decide, in three rounds (t + 1)."""
    cut = {"on": False}
    c = Cluster(dut, n=5, seed=13, latency=60)
    c.drop = lambda s, d, f: cut["on"] and s in (3, 4)
    await c.start(round_ns=1600)
    await run(c, {k: 5 for k in range(5)})
    cut["on"] = True
    await run(c, {0: 10, 1: 10, 2: 10}, count_at=c.nodes[:3], limit=400000)
    c.check_agreement(nodes=c.nodes[:3])
    for nd in c.nodes[:3]:
        for p in c.nodes[:3]:
            c.check_requests(p, 15, nd)
    sts = [await nd.rd_reg(R_STATUS) for nd in c.nodes[:3]]
    assert all(not s & 4 for s in sts), [hex(s) for s in sts]


@cocotb.test()
async def f3_rejoin(dut):
    """t10's rejoin at t = 2: node 4 goes silent and crashes, then rejoins (CONTROL.join). With one
    process missing an instance takes three rounds (f1), so its estimate of the next instance's start
    counts three rounds, not two; it must start that instance together with the others."""
    cut = {"on": False, "rx": False}
    c = Cluster(dut, n=5, seed=14, latency=60)
    c.drop = lambda s, d, f: (cut["on"] and s == 4) or (cut["rx"] and d == 4)
    await c.start(round_ns=1600)
    await run(c, {k: 5 for k in range(5)})
    cut["on"] = True
    await run(c, {k: 6 for k in range(4)}, count_at=c.nodes[:4], limit=400000)
    await c.until(lambda: c.nodes[4].recs and c.nodes[4].recs[-1]["kind"] == K_HALT, 40000, "node 4 halts")
    cut["rx"] = True
    await c.cycles(c.latency + 100)
    nd = c.nodes[4]
    first = await rejoin(c, nd, start_cut_off=lambda: cut.update(on=False, rx=False))
    await c.cycles(c.rnd.randint(0, 900))
    await run(c, {k: 8 for k in range(5)}, count_from=list(range(5)), count_at=c.nodes[:4], limit=400000)
    await c.until(lambda: sum(1 for i, k, v in nd.delivered() if k == 4) >= 5 + 8, 80000,
                  "node 4's new requests delivered at node 4")
    j = check_rejoined(c, nd, first, 8)
    later = [r for r in c.nodes[0].decisions() if r["inst"] > j + 1]
    assert later and all(r["round"] == 2 for r in later), [(r["inst"], r["round"]) for r in later][:8]
    cn = [await x.counters() for x in c.nodes]
    dut._log.info("node 4 back at instance %d, catchups %s", j, [x["catchups"] for x in cn])
    sts = [await x.rd_reg(R_STATUS) for x in c.nodes]
    assert all(not s & 4 for s in sts), [hex(s) for s in sts]
