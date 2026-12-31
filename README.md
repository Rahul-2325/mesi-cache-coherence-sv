# Multi-Core MESI Cache Coherence Cluster (SystemVerilog RTL & Verification)

A parameterized, synthesizable **4-core private L1 data cache cluster** implementing the **MESI snooping cache coherence protocol** over a shared round-robin coherence bus and shared backing memory, paired with a **layered class-based SystemVerilog verification environment**, **SVA protocol assertions**, a **golden memory reference scoreboard**, and **100% functional coverage** verified on **Verilator 5.032**.

---

## Key Features

### RTL Design (`rtl/`)
- **Parameterized Multi-Core Cluster (`mesi_cache_cluster.sv`):** Configurable core count (`NUM_CORES = 4`), cache geometry (16 sets x 2 ways x 16-byte lines = 512 B/core), 32-bit address/data paths, and 4-bit byte-enable write strobes (`wstrb`).
- **Private L1 Data Caches (`l1_dcache.sv`):** 2-way set-associative, true 1-bit LRU replacement, write-back / write-allocate policy, 1-cycle read/write hits, silent `E -> M` upgrades (zero bus traffic), and explicit handling of **upgrade races** (`ST_UPGR_WAIT -> ST_FILL_WAIT`) and **eviction races** (`ST_WB_WAIT -> ST_FILL_WAIT`).
- **Atomic Round-Robin Coherence Arbiter (`mesi_arbiter.sv`):** Rotating fair priority with transaction-level bus locking until `bus_done`, guaranteeing a single global order of coherence transactions.
- **Snooping Coherence Bus Controller (`mesi_bus_ctrl.sv`):** Broadcasts `BUS_RD`, `BUS_RDX`, and `BUS_UPGR` snoops; performs **cache-to-cache dirty intervention** (`M -> S` with memory flush on `BUS_RD`, direct `M -> I` dirty handoff on `BUS_RDX`).
- **Shared Backing Memory (`shared_mem.sv`):** 16 KB (1,024 x 128-bit lines) configurable-latency memory model.
- **Lint-Clean SystemVerilog:** Zero warnings under `verilator --lint-only -Wall`.

### Verification Environment (`tb/`)
- **Layered Class-Based SV Testbench (`mesi_tb_pkg.sv`, `tb_top.sv`):** Clean separation of `cache_txn`, `cache_gen`, driver/monitor tasks, `cache_scoreboard`, and `cache_coverage` (structured for 1-to-1 migration to UVM 1.2 — see [`docs/uvm_mapping.md`](docs/uvm_mapping.md)).
- **Golden Memory Reference Model (`cache_scoreboard`):** Associative-array reference memory verifying that every load across all 4 cores observes the latest completed store (per-address sequential consistency, including partial byte-enable writes).
- **SVA & Coherence Invariant Assertions (`mesi_assertions.sv`):**
  - Single-Writer Multiple-Reader (SWMR): no two cores hold the same line in `M` or `E`, and no core holds `S` while another holds `M` or `E`.
  - No duplicate valid tags within any cache set.
  - Concurrent SVA properties: `$onehot0(bus_grant)` and atomic bus-grant lock until `bus_done`.
  - Valid `BUS_UPGR` precondition (no other core in `E`/`M`) and unique dirty-intervention responder.
  - Per-core 128-cycle deadlock watchdog.
- **Directed + Constrained-Random Multi-Seed Regression:** 8 directed tests covering all 10 legal MESI transitions and race conditions, followed by 4 constrained-random multi-core stress phases (hot-line contention, false sharing, eviction storms, and mixed traffic).

---

## Architecture

```mermaid
flowchart TB
  subgraph Cores["4-Core Private L1D Cache Cluster (mesi_cache_cluster)"]
    C0["Core 0 L1D<br/>2-Way LRU | MESI"]
    C1["Core 1 L1D<br/>2-Way LRU | MESI"]
    C2["Core 2 L1D<br/>2-Way LRU | MESI"]
    C3["Core 3 L1D<br/>2-Way LRU | MESI"]
  end

  ARB["Round-Robin Arbiter<br/>(mesi_arbiter)<br/>Atomic Bus Lock"]
  BUS["Snooping Coherence Bus Controller<br/>(mesi_bus_ctrl)<br/>Snoop Broadcast + Dirty Intervention"]
  MEM["Shared L2 / Backing Memory<br/>(shared_mem)<br/>1024 x 128-bit Lines"]

  C0 <-->|bus_req / snoop| BUS
  C1 <-->|bus_req / snoop| BUS
  C2 <-->|bus_req / snoop| BUS
  C3 <-->|bus_req / snoop| BUS
  C0 & C1 & C2 & C3 -->|req| ARB
  ARB -->|grant_id, lock| BUS
  BUS <-->|128-bit line R/W| MEM
```

### MESI Protocol State Transitions

| Current State | Trigger | Bus Action | Next State | Notes |
|---|---|---|---|---|
| **I (Invalid)** | CPU Read Miss | `BUS_RD` | **E** (`shared=0`) / **S** (`shared=1`) | Exclusive if no other core holds the line |
| **I (Invalid)** | CPU Write Miss | `BUS_RDX` | **M** | Invalidates all other copies; dirty intervention if owned |
| **E (Exclusive)** | CPU Read Hit | None | **E** | 1-cycle local hit |
| **E (Exclusive)** | CPU Write Hit | None | **M** | **Silent upgrade** — no bus transaction required |
| **E (Exclusive)** | Snoop `BUS_RD` | Assert `snoop_hit` | **S** | Downgrades to Shared |
| **E (Exclusive)** | Snoop `BUS_RDX` / Clean Evict | None | **I** | Invalidated |
| **S (Shared)** | CPU Read Hit | None | **S** | 1-cycle local hit |
| **S (Shared)** | CPU Write Hit | `BUS_UPGR` | **M** | Invalidates all other sharers without memory read |
| **S (Shared)** | Snoop `BUS_RDX` / `BUS_UPGR` | None | **I** | Invalidated |
| **M (Modified)** | CPU Read / Write Hit | None | **M** | 1-cycle local hit |
| **M (Modified)** | Snoop `BUS_RD` | Supply dirty line | **S** | **Dirty intervention** + flush to shared memory |
| **M (Modified)** | Snoop `BUS_RDX` | Supply dirty line | **I** | **Cache-to-cache dirty handoff** directly to requester |
| **M (Modified)** | Capacity Eviction | `BUS_WB` | **I** | Dirty line written back before new fill |

---

## Verification Results (Verilator 5.032)

All results below are from actual runs on **Verilator 5.032** (`make lint && make sim && make regress`):

### Default Full Run (`SEED=20261231`, `NUM_TXNS=500` per phase per core)
- **RTL Lint (`verilator --lint-only -Wall`):** **0 warnings, 0 errors**
- **Transactions Verified:** **8,038** (4,293 reads, 3,745 writes; 67.85% hit rate; 4.11-cycle average latency)
- **Scoreboard Data Mismatches:** **0**
- **Assertion Checks:** **6,610,750** checks, **0 failures**
- **Overall Functional Coverage:** **100.00% (38/38 bins)**
  - MESI State Transitions: **10/10 (100.0%)** (`I->E`: 723, `I->S`: 112, `I->M`: 710, `E->M`: 675, `E->S`: 65, `E->I`: 18, `S->M`: 93, `S->I`: 97, `M->S`: 60, `M->I`: 1,397)
  - Bus Commands: **4/4 (100.0%)** (`BUS_RD`: 1,405, `BUS_RDX`: 1,179, `BUS_UPGR`: 50, `BUS_WB`: 1,359)
  - Protocol & Race Events: **8/8 (100.0%)** (Silent `E->M`: 675, Dirty Interv `BUS_RD`: 60, Dirty Interv `BUS_RDX`: 38, Clean Eviction: 1,039, Dirty Eviction: 1,359, Upgrade Race: 3, Eviction Race: 1, Partial Byte Writes: 165)
  - Cross Coverage (Core x Op x Hit/Miss): **16/16 (100.0%)**

### Multi-Seed Regression (`make regress` — 5 Seeds)

| Seed | Transactions | Assertion Checks | Functional Coverage | Result |
|---|---|---|---|---|
| 101 | 8,038 | 6,726,379 | 100.00% | **PASS** |
| 202 | 8,038 | 6,557,672 | 100.00% | **PASS** |
| 303 | 8,038 | 6,603,211 | 100.00% | **PASS** |
| 404 | 8,038 | 6,589,906 | 100.00% | **PASS** |
| 505 | 8,038 | 6,561,636 | 100.00% | **PASS** |
| **Total** | **40,190** | **33,038,804** | **100.00% (all seeds)** | **5/5 PASS** |

---

## How to Run

### Prerequisites
- **Verilator 5.x** (tested on Verilator 5.032 with `--binary --timing --assert`)
- `g++` and `make`

### Commands
```bash
# 1. Lint synthesizable RTL with -Wall
make lint

# 2. Build and run full directed + constrained-random suite
make sim

# 3. Run a specific test phase with custom seed and transaction count
make sim TEST=directed
make sim TEST=random_hot SEED=42 NUM_TXNS=1000
make sim TEST=random_false_sharing SEED=99
make sim TEST=random_eviction_storm SEED=7

# 4. Generate VCD waveform (dump.vcd) for GTKWave
make sim TEST=directed TRACE=1

# 5. Run 5-seed regression suite
make regress
```

---

## Repository Structure

```text
mesi-cache-coherence-sv/
├── rtl/
│   ├── mesi_pkg.sv            # Parameters, MESI enums, bus commands, packed structs
│   ├── mesi_arbiter.sv        # Round-robin bus arbiter with atomic transaction lock
│   ├── shared_mem.sv          # Configurable-latency shared backing memory
│   ├── l1_dcache.sv           # 2-way LRU L1D cache with MESI FSM & race handling
│   ├── mesi_bus_ctrl.sv       # Snooping bus controller & dirty intervention logic
│   └── mesi_cache_cluster.sv  # Top-level 4-core cache coherence cluster
├── tb/
│   ├── mesi_assertions.sv     # SVA bus properties, SWMR invariants, deadlock watchdog
│   ├── mesi_tb_pkg.sv         # Class-based txn, scoreboard, coverage, random generator
│   └── tb_top.sv              # Directed tests + multi-core random stress runner
├── scripts/
│   └── run_regression.sh      # Multi-seed regression runner
├── docs/
│   └── uvm_mapping.md         # 1-to-1 UVM 1.2 & commercial simulator migration guide
└── Makefile
```

---

## Design Decisions & Lessons Learned

1. **Handling the Upgrade Race (`S -> I` before Bus Grant):** When two cores both hold a line in `S` and issue writes simultaneously, both enter `ST_UPGR_WAIT` requesting `BUS_UPGR`. The core that loses arbitration snoops the winner's `BUS_UPGR` and drops from `S -> I`. Detecting this in `ST_UPGR_WAIT` and automatically converting the pending request into `BUS_RDX` (`ST_FILL_WAIT`) prevents silent data loss and preserves sequential consistency.
2. **Handling the Eviction Race (Snooping a Pending Dirty Victim):** If a core enters `ST_WB_WAIT` to write back a dirty LRU victim (`M`) and another core wins the bus first with `BUS_RD` or `BUS_RDX` for that exact victim line, the snoop handler supplies the dirty data and transitions the victim to `S` or `I`. Cancelling the now-redundant `BUS_WB` avoids overwriting newer data in memory with a stale write-back.
3. **Snoop Priority Over Local CPU Hits:** Stalling `cpu_req_ready` for 1 cycle whenever an external snoop is active eliminates tag/state read-write hazards between local CPU lookups and incoming snoop invalidations without needing dual-ported tag arrays.
4. **Tooling Notes:** Verified on open-source Verilator 5.032. Native SystemVerilog `covergroup` and full UVM 1.2 execution require commercial simulators (Questa/VCS/Xcelium); `cache_coverage` provides equivalent exact bin tracking natively in Verilator, and `docs/uvm_mapping.md` documents the direct UVM mapping. Open-source Yosys 0.52's built-in SV parser does not natively support SV package functions/packed structs without a frontend such as `sv2v` or `yosys-slang`.
