# switch

The Tofino 2 P4 programs of the measurements (Intel SDE 9.12.0).

| File | What |
|---|---|
| `fabric_qos_tc.p4` | the switch program of every experiment: forwarding by (ingress port, destination MAC), a per-ethertype / UDP-port egress queue, and a one-step end-to-end PTP transparent clock (the switch adds each Sync's and Delay_Req's residence time to its correctionField). Used by the path-delay measurement and by Synsus's runs. |
| `hybrid_arch.p4` | the program of the hop-delay measurement: forwarding by (ingress port, destination MAC, chosen spine), and the two measurement headers - `meas_hdr_h` (the switch's ingress stamp) and `hopvar_hdr_h` (an ingress stamp into the next slot at every traversal). |
| `include/measurement_headers.p4` | our two measurement headers |

Both programs include `include/headers.p4` and `include/util.p4`, the common files of the SDE's
P4-16 examples (`p4_16_programs/common/`). Their license does not allow redistribution, so they
are not in this repository. To compile, copy them from the SDE into `include/` and append the
contents of `include/measurement_headers.p4` to `headers.p4` before its closing `#endif`.
The forwarding tables (which ingress port and destination go where, and so how many hops a path
takes) are filled from the switch's control plane at run time and are not part of this release.
