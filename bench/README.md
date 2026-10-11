# Measuring SSR

Everything that measures the prototype lives here, apart from the system itself
(`../fpga`, `../kernel`, `../control`):

```
ssr_bench.c  scar_bench.c  wvr_bench.c   the benchmark programs (SSR, scarHW, Waverunner)
scripts/       runs, sweeps and figures
baselines/     the compared systems: code and documents only (scarHW, waverunner, swssr, mu, nopaxos)
bin/           every executable: ssr-bench, scar-bench, wvr-bench, sw-ssr, selfint      (not in git)
build/         every other product, one directory a system: object files, Vivado builds and
               their bitstreams (build/<x>/fpga/<build>/rev/), kernel modules per release
               (build/<x>/kernel/<release>/), cocotb's sim_build, Mu's and NOPaxos's upstream
               trees with our patch (fetch.sh) and Mu's user-local toolchain   (not in git)
```

`make` here builds the three benchmark programs into `bin/`; each needs only its device
library (`../control/ssr_dev.c`, `baselines/X/X_dev.c`) and the driver's headers, no gRPC.
`make -C baselines/swssr` builds SW-SSR's two programs into the same `bin/`.

- `ssr_bench.c` — the benchmark: proposes one 1984-byte request (a batch: one 2 KiB fragment less its header) at a
  time, open loop on a Poisson or periodic schedule, on one of three host paths
  (`--mode zc | copy | copyfast | copybusy`); consumes verdict records; reports commit latency
  (own request in, record out) and, from the probe header every request carries (an
  id, t0, t1 and t6 from the application, ten stamps from the NICs when `ssr.cfg` says
  `probe = 1`), the peers' requests segment by segment. `--out FILE` is one CSV line
  per request seen. One `SUMMARY key=value ...` line per run. Its header comment is
  the manual.
- The results are NOT here: they live in `$SSR_RESULTS` (default `~/ssr-results`,
  outside the repository; `results/` below means that directory): one directory per
  experiment with its figures and tables, and inside it one directory per run,
  `<YYYYmmdd_HHMMSS>_<tag>`, with the `ssr.cfg` and a `meta.txt` (command, nodes,
  round, mode, tree, bench binary, what else the hosts were running). The baselines'
  sweep scripts (Mu and NOPaxos included) write into the same directory.

## Scripts (`scripts/`)

Every experiment runs on the zero-copy path except E4, the comparison of the host
paths. Bringing the hosts and the switch up is the testbed's job
(`../testbed/ssrtb`: status, flash, the driver, ssrd and a run, `../testbed/README.md`;
ncs-fabric for the switch).

| script | what | experiments |
|---|---|---|
| `sweep.sh NAME [SECONDS] [LOAD% ...]` | every node at once, a list of loads (% of frags x rounds/s), Poisson, one SUMMARY per node and point -> `sweep.tsv` | E1, E2, E4 (`SSR_MODE=copy` / `copyfast`) |
| `collect.sh NAME SECONDS INTERVAL_NS` | one load point on every node with the per-request CSV (all 13 stamps) | E2, E3, E4 |
| `run_dir.sh` | sourced by the two above: the run directory, `ssr.cfg`, `meta.txt` | |
| `runs.py` | for the plot scripts: run directories, the cfg values, load points from `sweep.tsv` (which nodes count, the worst node's tail), the port-saturation bound, path names | |
| `figstyle.py` | the one look of every figure; **the sizes are the `SIZES` table at its top** | |
| `e1_plot.py` | SSR (and the baselines, `--system NAME=EXP`) over the load ladder: mean, p99.9 (worst node), max (worst node) against throughput -> `e1_mean`, `e1_tail`, `e1_max`, `e1_table.tsv` | E1 |
| `e2_plot.py` | the round lengths: mean latency against throughput with the port-saturation bound -> `e2_sweep`; mean / p99.9 / max against the round length at one load -> `e2_latency`; `e2_table.tsv` | E2 |
| `e3_breakdown.py` | the four parts of a commit and the finer segments -> `e3_series`, `e3_ccdf`, `e3_phase`, `breakdown.tsv` | E3 |
| `e4_plot.py` | the four host paths -> `e4_sweep` (latency against throughput), `e4_cdf` (CDF of each path's host time) + tables | E4 |
| `s1_selfint_plot.py RUN [--part P] [--loads L,...]` | S1's host microbenchmark (`bench/baselines/swssr/selfint.sh`), both directions pooled, lost probes infinitely late: the latency CCDF, a curve a load (`*` = not sustained), lost probes in a "lost" column right of the axis -> `s1_<tag>_<part>_ccdf`, `s1_<tag>_table.tsv` | S1 |
| `s1_metrics.py RUN [--bounds 10,50,100,500] [--merge-us 1000]` | S1 beyond latency: bound violations per second against the load, a line a bound -> `s1_<tag>_violations` + `s1_<tag>_violations.tsv` (with the mean time between them); `s1_<tag>_metrics.tsv` (where the lateness went, loop gaps, PHC read window, clock error, dropped clock samples, PTP) | S1 |

Every experiment has ONE directory under `results/`, holding its figures and tables;
each run is a directory inside it, `<YYYYmmdd_HHMMSS>_<tag>` (sweep.sh / collect.sh
take `EXPERIMENT/TAG`; the plot scripts take the newest run of each tag):

| results/ | runs (tag: how it is made) | plotted by -> into results/EXP/ |
|---|---|---|
| `e1_comparison` | `ssr`: `sweep.sh e1_comparison/ssr 20 10 20 30 40 50 60 70 80 90 99 110` at 8000/16; a baseline adds its own tag | `e1_plot.py` -> `e1` (mean, p99.9, max side by side), `e1_table.tsv` |
| `e2_round_length` | `r<T>_sweep`: the E1 ladder with ssr.cfg at T = 4000/4, 8000/16, 16000/39, 32000/86 | `e2_plot.py` -> `e2_sweep` (mean latency against throughput), `e2_latency` (mean / p99.9 / max against T at one load), `e2_table.tsv` |
| `e3_breakdown` | `zc`: `collect.sh e3_breakdown/zc 60 250000` at 8000/16 | `e3_breakdown.py` -> `e3_series`, `e3_ccdf`, `e3_phase`, `breakdown.tsv` |
| `e4_host_path` | `zc_sweep`, `copy_sweep`, `lazy_sweep`, `busy_sweep` (`SSR_MODE=copy` / `copyfast` / `copybusy` sweep.sh); `zc_cdf`, `copy_cdf`, `lazy_cdf`, `busy_cdf` (collect.sh, 60 s at 250000 ns) | `e4_plot.py` -> `e4_sweep`, `e4_cdf` + tables |
| `s1_selfint` | `dram`: `bench/baselines/swssr/selfint.sh dram 1200 10 30 50 70 90` (payload copies through 256-MiB buffers, 20 min a point); `cache`: the same with `EXTRA="--app-mib 2"` (cache-resident buffers) | `s1_selfint_plot.py` -> `s1_<tag>_e2e_ccdf`, `s1_<tag>_table.tsv`; `s1_metrics.py` -> `s1_<tag>_violations`, `s1_<tag>_violations.tsv`, `s1_<tag>_metrics.tsv` |

A run shared by two experiments (E4's zero-copy runs are E1's and E3's) is a
hard-linked copy with an `origin.txt`. `results/archive/` holds superseded, aborted and diagnostic
runs, each with the reason (`archive/README.md`).

Every timestamp is the NIC's PHC: ssrd runs ptp4l on the control port (not the
SSR port), and the bench maps CLOCK_MONOTONIC_RAW onto its card's PHC itself (a
fit refreshed every 2 ms), so it never depends on the host's CLOCK_REALTIME.
