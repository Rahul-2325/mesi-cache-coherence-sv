# Mapping This SystemVerilog Testbench to UVM 1.2

This verification environment is built as a UVM-free, layered SystemVerilog class-based testbench so that it compiles and executes natively on open-source **Verilator 5.032** without requiring commercial simulator licenses. Every component is intentionally structured to map 1-to-1 onto standard **UVM 1.2** components when migrating to Questa, VCS, or Xcelium:

| Current Component (`tb/`) | UVM 1.2 Equivalent | Role |
|---|---|---|
| `cache_txn` (`mesi_tb_pkg.sv`) | `uvm_sequence_item` | Encapsulates core ID, op, address, write data, byte strobe, response data, hit flag, and latency. |
| `cache_gen` (`mesi_tb_pkg.sv`) | `uvm_sequence` + `uvm_sequencer` | Produces directed and constrained-random multi-core traffic (hot-line contention, false sharing, eviction storms, mixed). |
| `exec_txn()` (`tb_top.sv`) | `uvm_driver` + `uvm_monitor` (inside `uvm_agent`) | Drives the `req_valid / req_ready` handshake, waits for `resp_valid`, and forwards completed transactions. |
| `cache_scoreboard` (`mesi_tb_pkg.sv`) | `uvm_scoreboard` (with `uvm_analysis_imp`) | Maintains the golden associative-array memory reference model and checks per-address sequential consistency on every load. |
| `cache_coverage` (`mesi_tb_pkg.sv`) | `uvm_subscriber` wrapping `covergroup` | Samples all 10 legal MESI transitions, 4 bus commands, 8 protocol/race events, and 16 Core x Op x Hit/Miss cross bins. |
| `mesi_assertions` (`mesi_assertions.sv`) | Bound SVA assertion module (`bind`) | Enforces SWMR coherence invariants, bus grant one-hot/atomic-lock SVA properties, and deadlock watchdog. |

## Commercial Simulator Notes (Questa / VCS / Xcelium)

- **Native `covergroup` support:** Verilator 5.032 does not yet execute SystemVerilog `covergroup` / `cross` constructs, so `cache_coverage` implements exact bin and transition counting in a portable SV class. On Questa/VCS/Xcelium, the same sampling hooks can feed native `covergroup` blocks for UCDB/vPlan merging.
- **Constrained `randomize()`:** `cache_gen` uses a deterministic seeded PRNG (`xorshift32`) so multi-seed regressions are 100% reproducible across machines without requiring an external SMT solver. On commercial simulators, `cache_txn` fields can be marked `rand` with declarative `constraint` blocks.
