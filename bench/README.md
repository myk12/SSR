# Measuring Synsus

Everything that measures the prototype lives here, apart from the system itself
(`../fpga`, `../kernel`, `../control`):

```
synsus_bench.c    synsus-bench: Synsus's benchmark (open loop, zero-copy or a kernel path); its header comment is the manual
scar_bench.c   scar-bench: scarHW's and scarHW-P's benchmark
wvr_bench.c    wvr-bench: Waverunner's dataplane alone (E1)
wvr_raft.c     wvr-raft: Waverunner with its control plane (elections, membership, catch-up)
xburst.c       xburst: the incast cross traffic (a ConnectX raw-packet QP, PHC-scheduled bursts)
noise.c        synsus-noise: controlled CPU / memory interference on one host
cfg/           the cluster configurations of the experiments (synsus.cfg = the three-node default)
scripts/       runs, sweeps and figures
baselines/     the compared systems: code and documents only (scarHW, waverunner, swsynsus, mu, nopaxos, erpc)
bin/           every executable                                                     (not in git)
build/         every other product, one directory a system: object files, Vivado builds and
               their bitstreams, kernel modules per release, cocotb's sim_build, the upstream
               trees of Mu / NOPaxos / eRPC with our patch (fetch.sh)                 (not in git)
```

`make` here builds every program above into `bin/` (each needs only its device library,
`../control/synsus_dev.c` or `baselines/X/X_dev.c`, and the driver's headers, no gRPC);
`make -C baselines/swsynsus` builds SW-Synsus into the same `bin/`. Bringing the hosts and the
switch up is the testbed's job (`../testbed/synsustb`, `../testbed/README.md`; testbed-fabric for
the switch).

The results are NOT here: they live in `$SYNSUS_RESULTS` (default `~/synsus-results`, outside
the repository; `results` is a link to it): one directory per experiment with its figures
and tables, and inside it one directory per run, `<YYYYmmdd_HHMMSS>_<tag>`, with the
cluster's cfg and a `meta.txt` (command, nodes, round, mode, tree, binaries). The
experiment names must match `^e[0-9]+_` (`run_dir.sh`). `results/archive/` holds
superseded runs, each with the reason (`archive/README.md`); the experiments of the
paper's appendix figures that were taken before 2026-10-20 are in
`archive/20261020_before_final/<experiment>` (pass it with `--exp`).

Every experiment runs on the zero-copy path except the host-path comparison. Every
timestamp is the NIC's PHC: synsusd runs ptp4l on the control port, and the bench maps
CLOCK_MONOTONIC_RAW onto its card's PHC itself.

## Scripts (`scripts/`)

**Running**

| script | what |
|---|---|
| `sweep.sh EXP/TAG [SECONDS] [LOAD% ...]` | every node at once, a list of loads (% of the configuration's capacity; `SYNSUS_CAP` sets it in requests/s), Poisson, one SUMMARY per node and point -> `sweep.tsv`, `<host>_<load>.{log,hist}`; `SYNSUS_MODE` picks the host path |
| `collect.sh EXP/TAG SECONDS INTERVAL_NS` | one load point on every node with the per-request CSV (every stamp) |
| `run_dir.sh` | sourced by the two above: the run directory, the cfg, `meta.txt` |
| `faults.py` + `fault_helper.py` | the failure experiments (crash, watchdog, leave, two crashes, PHC step), the fault injected at a PHC instant |
| `xtraffic_run.sh` / `xtraffic_base.sh` | Synsus / a baseline under the incast cross traffic (`xt_trace.py` draws the trace once; `phc_offset.py` maps the senders' PTP domain onto the cards') |
| `selfint_synsus.sh` | Synsus's latency breakdown under the hosts' own bulk traffic (Section 2) |
| `ptp_precision.sh` + `ptp_sample.py` | every node's PTP offset from the grandmaster at 128 Hz |
| `noise_run.sh` | one system under a ladder of controlled host interference (`synsus-noise`) |
| `stall_inject.py` | freeze a replica's host software for D ms every P ms |
| `isolate_cores.sh` | keep the bench cores to the bench at run time (apply / restore / show) |
| `raw_phc_pairs.py` | (MONOTONIC_RAW, PHC) pairs for Mu's runs, whose series use the raw clock |
| `synsus_counters.py` | the Synsus core's event counters, read-only |
| `derive.py` | `synsusd`'s derive_round offline: a round's instants and how many fragments it carries |
| `sloc.py` | lines of code without comments and blank lines: with no argument, the three counts the paper's Section 6 quotes (dataplane, driver, daemon) |

**Figures and tables** (`runs.py`: run directories, cfg values, load points from `sweep.tsv`;
`figstyle.py`: the one look of every figure, sizes in its `SIZES` table)

| script | -> | data (results/) |
|---|---|---|
| `e1_plot.py`, `tail_figs.py` | Figures 9 and 10: mean latency against throughput (`e1_cmp_col_full`, `e1_cmp_lin`), throughput under a tail target (`e1_slo_bar`); the command is `e1_comparison/figs_e1_cmp.sh` | `e1_comparison` |
| `e1_table.py` | the appendix table at equal throughput (`paper/tables/e1_eqtp.tex`) | `e1_comparison`, `e16_longrun` |
| `e2_plot.py` | the configuration ladder (`e1_sweep`, `paper/tables/e1_latency.tex`) | `e1_configs` |
| `e3_breakdown.py` | a commit in parts (`e2_series`, `e2_ccdf`, `e2_phase`) | `e2_breakdown` |
| `e4_plot.py` | the host paths (`e3_sweep`, `e3_cdf`) | `e3_host_path` |
| `scal_plot.py` | Synsus's scalability (`e4_scal`, `paper/tables/e4_scal_latency.tex`) | `e4_scalability` |
| `scal_cmp_plot.py`, `scal_ratio_plot.py` | every system's peak against N; Synsus over Waverunner (`e1_scal_ratio`) | `e6_scal_cmp` |
| `s1_selfint_plot.py`, `s1_metrics.py` | Section 2: self-interference (`m_selfint`), bound violations | `s1_selfint` |
| `motiv_breakdown.py`, `motiv_hop.py` | Section 2: the latency breakdown (`m_breakdown_ccdf`), switch latency against hops (`m_hop`) | `e15_selfint`, `motivation` |
| `s0_ptp_plot.py` | Section 2: PTP offsets (`m_ptp_spread`) | `s0_ptp` |
| `ptp_incast.py`, `ptp_servo.py` | PTP under incast (`e14_ptp_incast`); ptp4l's servo, Sync by Sync | `e14_ptp_incast` |
| `e14_1h.py` (+ `e14_common.py`), `e14_mu.py`, `e14_1h_plot.py`, `e14_1h_tput.py`, `e14_1h_zoom.py`, `e14_ablation_plot.py` | the 1-h incast: every burst against each system's timeline, time lost per burst, latency, throughput, single bursts, the rejoin-backoff ablation | `e14_incast_1h` |
| `fo_cmp_plot.py`, `wvr_failover_fig.py`, `wvr_failover_table.py` | failure recovery: Synsus against Mu; Waverunner's leader failure | `e5_failures` |
| `mu_breakdown_plot.py` | Mu's commit latency in parts | `mu_breakdown` |
| `e13_tput_plot.py` | five replicas, 2 h a point under natural noise: throughput against time | `e13_long5` |
| `e89_plot.py` | bursty arrivals and a stalled replica, Synsus against Waverunner | `e8_burst`, `e9_slow_node` |
| `s1_bound_plot.py` | how much load SW-Synsus keeps at each round length | `s1_swsynsus` |
