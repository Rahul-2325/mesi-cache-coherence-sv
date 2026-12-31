// ============================================================================
// File: mesi_tb_pkg.sv
// Description: Layered class-based SystemVerilog verification package:
//              - cache_txn       (transaction / sequence item)
//              - cache_scoreboard (golden memory reference model + SC checker)
//              - cache_coverage   (MESI state transitions, bus cmds, events,
//                                  and core x op x hit/miss cross coverage)
//              - cache_gen        (directed & constrained-random traffic)
// ============================================================================
package mesi_tb_pkg;

  import mesi_pkg::*;

  // --------------------------------------------------------------------------
  // Transaction class (maps to uvm_sequence_item)
  // --------------------------------------------------------------------------
  class cache_txn;
    int                    core_id;
    cpu_op_e               op;
    logic [ADDR_WIDTH-1:0] addr;
    logic [DATA_WIDTH-1:0] wdata;
    logic [3:0]            wstrb;

    // Filled upon completion
    logic [DATA_WIDTH-1:0] rdata;
    logic                  hit;
    int                    latency;

    function new(
      int                    c_id    = 0,
      cpu_op_e               c_op    = CPU_READ,
      logic [ADDR_WIDTH-1:0] c_addr  = '0,
      logic [DATA_WIDTH-1:0] c_wdata = '0,
      logic [3:0]            c_wstrb = 4'hF
    );
      this.core_id = c_id;
      this.op      = c_op;
      this.addr    = c_addr;
      this.wdata   = c_wdata;
      this.wstrb   = c_wstrb;
      this.rdata   = '0;
      this.hit     = 1'b0;
      this.latency = 0;
    endfunction

    function string sprint();
      return $sformatf("Core%0d %s addr=0x%08x wdata=0x%08x wstrb=%b rdata=0x%08x hit=%0d lat=%0d",
                       core_id, (op == CPU_WRITE) ? "WR" : "RD",
                       addr, wdata, wstrb, rdata, hit, latency);
    endfunction
  endclass

  // --------------------------------------------------------------------------
  // Scoreboard + Golden Reference Memory Model (maps to uvm_scoreboard)
  // --------------------------------------------------------------------------
  class cache_scoreboard;
    logic [DATA_WIDTH-1:0] ref_mem [logic [ADDR_WIDTH-1:0]];

    longint unsigned total_txns;
    longint unsigned total_reads;
    longint unsigned total_writes;
    longint unsigned total_hits;
    longint unsigned total_misses;
    longint unsigned total_errors;
    longint unsigned total_latency;

    function new();
      reset();
    endfunction

    function void reset();
      ref_mem.delete();
      total_txns    = 0;
      total_reads   = 0;
      total_writes  = 0;
      total_hits    = 0;
      total_misses  = 0;
      total_errors  = 0;
      total_latency = 0;
    endfunction

    /* verilator lint_off UNUSEDSIGNAL */
    function logic [DATA_WIDTH-1:0] get_expected(logic [ADDR_WIDTH-1:0] addr);
      logic [ADDR_WIDTH-1:0] waddr;
      waddr = {addr[ADDR_WIDTH-1:2], 2'b00};
      if (ref_mem.exists(waddr) != 0) return ref_mem[waddr];
      else                            return 32'h0000_0000;
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    function void check_and_update(cache_txn txn);
      logic [ADDR_WIDTH-1:0] waddr;
      logic [DATA_WIDTH-1:0] cur_val;
      logic [DATA_WIDTH-1:0] new_val;

      waddr = {txn.addr[ADDR_WIDTH-1:2], 2'b00};
      total_txns++;
      total_latency += 64'(txn.latency);
      if (txn.hit) total_hits++; else total_misses++;

      if (txn.op == CPU_WRITE) begin
        total_writes++;
        cur_val = get_expected(waddr);
        for (int b = 0; b < 4; b++) begin
          new_val[b*8 +: 8] = txn.wstrb[b] ? txn.wdata[b*8 +: 8] : cur_val[b*8 +: 8];
        end
        ref_mem[waddr] = new_val;
      end else begin
        total_reads++;
        cur_val = get_expected(waddr);
        if (txn.rdata !== cur_val) begin
          total_errors++;
          $error("[SCB MISMATCH] %s | expected=0x%08x got=0x%08x",
                 txn.sprint(), cur_val, txn.rdata);
        end
      end
    endfunction

    function void report();
      real hit_rate;
      real avg_lat;
      hit_rate = (total_txns > 0) ? (100.0 * real'(total_hits) / real'(total_txns)) : 0.0;
      avg_lat  = (total_txns > 0) ? (real'(total_latency) / real'(total_txns)) : 0.0;
      $display("====================================================================");
      $display(" SCOREBOARD SUMMARY");
      $display("====================================================================");
      $display("  Total Transactions : %0d (Reads: %0d, Writes: %0d)", total_txns, total_reads, total_writes);
      $display("  Cache Hits / Misses: %0d / %0d (Hit Rate: %0.2f%%)", total_hits, total_misses, hit_rate);
      $display("  Average Latency    : %0.2f cycles", avg_lat);
      $display("  Data Mismatches    : %0d", total_errors);
      $display("====================================================================");
    endfunction
  endclass

  // --------------------------------------------------------------------------
  // Functional Coverage Collector (maps to uvm_subscriber / covergroup)
  // Note: Implemented as a portable SV class so Verilator 5.x collects exact
  //       bin and transition coverage natively without commercial licenses.
  // --------------------------------------------------------------------------
  class cache_coverage;
    // 1. MESI state transition matrix: [prev_state][next_state]
    int unsigned trans_bins [0:3][0:3];
    // 2. Bus command bins: BUS_RD(1), BUS_RDX(2), BUS_UPGR(3), BUS_WB(4)
    int unsigned bus_cmd_bins [0:4];
    // 3. Protocol event bins
    int unsigned ev_silent_e_to_m;
    int unsigned ev_dirty_interv_rd;
    int unsigned ev_dirty_interv_rdx;
    int unsigned ev_clean_evict;
    int unsigned ev_dirty_evict;
    int unsigned ev_upgr_race;
    int unsigned ev_wb_race;
    int unsigned ev_partial_wstrb;
    // 4. Cross coverage: core [0..3] x op [0..1] x hit [0..1]
    int unsigned cross_core_op_hit [0:NUM_CORES-1][0:1][0:1];

    function new();
      reset();
    endfunction

    function void reset();
      for (int i = 0; i < 4; i++)
        for (int j = 0; j < 4; j++)
          trans_bins[i][j] = 0;
      for (int i = 0; i < 5; i++) bus_cmd_bins[i] = 0;
      ev_silent_e_to_m    = 0;
      ev_dirty_interv_rd  = 0;
      ev_dirty_interv_rdx = 0;
      ev_clean_evict      = 0;
      ev_dirty_evict      = 0;
      ev_upgr_race        = 0;
      ev_wb_race          = 0;
      ev_partial_wstrb    = 0;
      for (int c = 0; c < NUM_CORES; c++)
        for (int o = 0; o < 2; o++)
          for (int h = 0; h < 2; h++)
            cross_core_op_hit[c][o][h] = 0;
    endfunction

    function void sample_transition(mesi_state_e prev_s, mesi_state_e next_s);
      trans_bins[int'(prev_s)][int'(next_s)]++;
    endfunction

    function void sample_bus_cmd(bus_cmd_e cmd);
      if (int'(cmd) >= 1 && int'(cmd) <= 4) bus_cmd_bins[int'(cmd)]++;
    endfunction

    function void sample_txn(cache_txn txn);
      cross_core_op_hit[txn.core_id][int'(txn.op)][int'(txn.hit)]++;
      if (txn.op == CPU_WRITE && txn.wstrb != 4'hF) ev_partial_wstrb++;
    endfunction

    function real get_overall_pct();
      int hit_bins = 0;
      int total_bins = 0;

      // 10 legal inter-state MESI transitions:
      // I->E, I->S, I->M, E->M, E->S, E->I, S->M, S->I, M->S, M->I
      int legal_src[10] = '{0, 0, 0, 2, 2, 2, 1, 1, 3, 3};
      int legal_dst[10] = '{2, 1, 3, 3, 1, 0, 3, 0, 1, 0};
      for (int k = 0; k < 10; k++) begin
        total_bins++;
        if (trans_bins[legal_src[k]][legal_dst[k]] > 0) hit_bins++;
      end

      // 4 bus commands
      for (int b = 1; b <= 4; b++) begin
        total_bins++;
        if (bus_cmd_bins[b] > 0) hit_bins++;
      end

      // 8 protocol events
      total_bins += 8;
      if (ev_silent_e_to_m    > 0) hit_bins++;
      if (ev_dirty_interv_rd  > 0) hit_bins++;
      if (ev_dirty_interv_rdx > 0) hit_bins++;
      if (ev_clean_evict      > 0) hit_bins++;
      if (ev_dirty_evict      > 0) hit_bins++;
      if (ev_upgr_race        > 0) hit_bins++;
      if (ev_wb_race          > 0) hit_bins++;
      if (ev_partial_wstrb    > 0) hit_bins++;

      // 16 cross bins (NUM_CORES * 2 * 2)
      for (int c = 0; c < NUM_CORES; c++)
        for (int o = 0; o < 2; o++)
          for (int h = 0; h < 2; h++) begin
            total_bins++;
            if (cross_core_op_hit[c][o][h] > 0) hit_bins++;
          end

      return 100.0 * real'(hit_bins) / real'(total_bins);
    endfunction

    function void report();
      int trans_hit = 0;
      int bus_hit   = 0;
      int ev_hit    = 0;
      int cross_hit = 0;
      int legal_src[10] = '{0, 0, 0, 2, 2, 2, 1, 1, 3, 3};
      int legal_dst[10] = '{2, 1, 3, 3, 1, 0, 3, 0, 1, 0};
      string legal_names[10] = '{"I->E", "I->S", "I->M", "E->M", "E->S", "E->I", "S->M", "S->I", "M->S", "M->I"};

      $display("====================================================================");
      $display(" FUNCTIONAL COVERAGE REPORT");
      $display("====================================================================");
      $display("  1. MESI State Transitions (10 legal transitions):");
      for (int k = 0; k < 10; k++) begin
        int cnt = trans_bins[legal_src[k]][legal_dst[k]];
        if (cnt > 0) trans_hit++;
        $display("     %-5s : %6d  %s", legal_names[k], cnt, (cnt > 0) ? "[HIT]" : "[MISS]");
      end
      $display("     -> Transition Coverage: %0d/10 (%0.1f%%)", trans_hit, 100.0 * real'(trans_hit) / 10.0);

      $display("  2. Bus Commands (4 commands):");
      if (bus_cmd_bins[1] > 0) bus_hit++;
      if (bus_cmd_bins[2] > 0) bus_hit++;
      if (bus_cmd_bins[3] > 0) bus_hit++;
      if (bus_cmd_bins[4] > 0) bus_hit++;
      $display("     BUS_RD=%0d  BUS_RDX=%0d  BUS_UPGR=%0d  BUS_WB=%0d  -> %0d/4 (%0.1f%%)",
               bus_cmd_bins[1], bus_cmd_bins[2], bus_cmd_bins[3], bus_cmd_bins[4],
               bus_hit, 100.0 * real'(bus_hit) / 4.0);

      $display("  3. Protocol & Race Events (8 events):");
      if (ev_silent_e_to_m    > 0) ev_hit++;
      if (ev_dirty_interv_rd  > 0) ev_hit++;
      if (ev_dirty_interv_rdx > 0) ev_hit++;
      if (ev_clean_evict      > 0) ev_hit++;
      if (ev_dirty_evict      > 0) ev_hit++;
      if (ev_upgr_race        > 0) ev_hit++;
      if (ev_wb_race          > 0) ev_hit++;
      if (ev_partial_wstrb    > 0) ev_hit++;
      $display("     Silent E->M Upgrade   : %0d", ev_silent_e_to_m);
      $display("     Dirty Interv (BUS_RD) : %0d", ev_dirty_interv_rd);
      $display("     Dirty Interv (BUS_RDX): %0d", ev_dirty_interv_rdx);
      $display("     Clean Eviction        : %0d", ev_clean_evict);
      $display("     Dirty Eviction (WB)   : %0d", ev_dirty_evict);
      $display("     Upgrade Race (S->I)   : %0d", ev_upgr_race);
      $display("     Eviction Race (M->S/I): %0d", ev_wb_race);
      $display("     Partial Byte Writes   : %0d", ev_partial_wstrb);
      $display("     -> Event Coverage: %0d/8 (%0.1f%%)", ev_hit, 100.0 * real'(ev_hit) / 8.0);

      for (int c = 0; c < NUM_CORES; c++)
        for (int o = 0; o < 2; o++)
          for (int h = 0; h < 2; h++)
            if (cross_core_op_hit[c][o][h] > 0) cross_hit++;
      $display("  4. Cross Coverage (Core x Op x Hit/Miss): %0d/%0d (%0.1f%%)",
               cross_hit, NUM_CORES * 4, 100.0 * real'(cross_hit) / real'(NUM_CORES * 4));
      $display("--------------------------------------------------------------------");
      $display("  OVERALL FUNCTIONAL COVERAGE: %0.2f%%", get_overall_pct());
      $display("====================================================================");
    endfunction
  endclass

  // --------------------------------------------------------------------------
  // Constrained-Random Generator (maps to uvm_sequence)
  // --------------------------------------------------------------------------
  class cache_gen;
    int unsigned seed;

    function new(int unsigned s = 32'h2026_1231);
      seed = s;
    endfunction

    function int unsigned next_rand();
      // Deterministic xorshift32 PRNG for portable multi-seed regressions
      seed ^= (seed << 13);
      seed ^= (seed >> 17);
      seed ^= (seed << 5);
      return seed;
    endfunction

    // Hot-line contention: all cores hammer 4 cache lines (heavy sharing & races)
    function cache_txn gen_hot_line(int core_id);
      cache_txn t;
      logic [ADDR_WIDTH-1:0] addr;
      cpu_op_e op;
      logic [3:0] wstrb;
      logic [1:0] line_sel = 2'(next_rand() % 4);
      logic [1:0] word_sel = 2'(next_rand() % WORDS_PER_LINE);
      addr  = {20'h0, 6'h0, line_sel, word_sel, 2'b00};
      op    = ((next_rand() % 100) < 45) ? CPU_WRITE : CPU_READ;
      wstrb = ((next_rand() % 10) == 0) ? (4'((next_rand() % 15) + 1)) : 4'hF;
      t = new(core_id, op, addr, next_rand(), wstrb);
      return t;
    endfunction

    // False sharing: all cores access DIFFERENT words within the SAME 2 cache lines
    function cache_txn gen_false_sharing(int core_id);
      cache_txn t;
      logic [ADDR_WIDTH-1:0] addr;
      cpu_op_e op;
      logic       line_sel = 1'(next_rand() % 2);
      logic [1:0] word_sel = 2'(core_id % WORDS_PER_LINE); // Each core owns its own word in shared line
      addr = {24'h0, 3'h0, line_sel, word_sel, 2'b00};
      op   = ((next_rand() % 100) < 50) ? CPU_WRITE : CPU_READ;
      t = new(core_id, op, addr, next_rand(), 4'hF);
      return t;
    endfunction

    // Eviction storm: all cores target the SAME set (index 0 or 1) across 8 distinct tags
    function cache_txn gen_eviction_storm(int core_id);
      cache_txn t;
      logic [ADDR_WIDTH-1:0] addr;
      cpu_op_e op;
      logic [2:0] tag_sel  = 3'(next_rand() % 8);
      logic       set_sel  = 1'(next_rand() % 2);
      logic [1:0] word_sel = 2'(next_rand() % WORDS_PER_LINE);
      addr = {21'h0, tag_sel, 3'h0, set_sel, word_sel, 2'b00};
      op   = ((next_rand() % 100) < 50) ? CPU_WRITE : CPU_READ;
      t = new(core_id, op, addr, next_rand(), 4'hF);
      return t;
    endfunction

    // Mixed random: 64 lines across 16 sets (tests full cache geometry + coherence)
    function cache_txn gen_mixed(int core_id);
      cache_txn t;
      logic [ADDR_WIDTH-1:0] addr;
      cpu_op_e op;
      logic [3:0] wstrb;
      logic [1:0] tag_sel  = 2'(next_rand() % 4);
      logic [3:0] set_sel  = 4'(next_rand() % NUM_SETS);
      logic [1:0] word_sel = 2'(next_rand() % WORDS_PER_LINE);
      addr  = {22'h0, tag_sel, set_sel, word_sel, 2'b00};
      op    = ((next_rand() % 100) < 40) ? CPU_WRITE : CPU_READ;
      wstrb = ((next_rand() % 8) == 0) ? (4'((next_rand() % 15) + 1)) : 4'hF;
      t = new(core_id, op, addr, next_rand(), wstrb);
      return t;
    endfunction
  endclass

endpackage
