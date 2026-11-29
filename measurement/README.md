# measurement

The timing measurements of the paper's Section 2.2 (Quantifying timing).

| Directory | Measures | Paper |
|---|---|---|
| `path_delay/` | one message's one-way delay from an application on one server to an application on another, split into Host, PCIe/DMA, NIC and Switch, with an unloaded host, a busy host and a congested network | Fig. 4 |
| `hop_delay/` | the switch's delay across 1 to 6 hops without congestion, every hop stamped by the switch | Fig. 5, Table 1 |
| `switch/` | the Tofino 2 P4 programs: the transparent-clock fabric of every experiment and the hop-stamping program | - |

The testbed is described in the paper's appendix: six servers with Alveo U200 FPGA NICs running
Corundum, one Tofino 2 switch divided into leaf and spine switches linked by cables between its
ports, PTP (linuxptp 3.1) on the NICs' clocks with the switch as a transparent clock. The switch's
forwarding tables and the testbed's setup scripts are not part of this release.
