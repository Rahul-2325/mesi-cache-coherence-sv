// ============================================================================
// File: tb_top.sv
// Description: Top-level self-checking SystemVerilog testbench for
//              mesi_cache_cluster. Runs directed MESI transition tests,
//              protocol race tests (upgrade race & eviction race), and
//              multi-core constrained-random stress tests.
// ============================================================================
`timescale 1ns/1ps

module tb_top;
  import mesi_pkg::*;
  import mesi_tb_pkg::*;

  logic clk;
  logic rst_n;

  // Clock generation (100 MHz -> 10 ns period)
  initial begin
    clk = 1'b0;
    forever #5 clk = ~clk;
  end

  // DUT ports
  cpu_req_t  cpu_req       [0:NUM_CORES-1];
  logic      cpu_req_ready [0:NUM_CORES-1];
  cpu_resp_t cpu_resp      [0:NUM_CORES-1];

  // Instantiate DUT
  mesi_cache_cluster u_dut (
    .clk             (clk),
    .rst_n           (rst_n),
    .cpu_req_i       (cpu_req),
    .cpu_req_ready_o (cpu_req_ready),
    .cpu_resp_o      (cpu_resp)
  );

  // Extract internal cache state & tag arrays for assertions and coverage
  mesi_state_e         all_states     [0:NUM_CORES-1][0:NUM_SETS-1][0:NUM_WAYS-1];
  logic [TAG_BITS-1:0] all_tags       [0:NUM_CORES-1][0:NUM_SETS-1][0:NUM_WAYS-1];
  logic                cpu_req_valids [0:NUM_CORES-1];
  logic                cpu_resp_valids[0:NUM_CORES-1];

  genvar gc, gs, gw;
  generate
    for (gc = 0; gc < NUM_CORES; gc++) begin : gen_obs_c
      assign cpu_req_valids[gc]  = cpu_req[gc].valid;
      assign cpu_resp_valids[gc] = cpu_resp[gc].valid;
      for (gs = 0; gs < NUM_SETS; gs++) begin : gen_obs_s
        for (gw = 0; gw < NUM_WAYS; gw++) begin : gen_obs_w
          assign all_states[gc][gs][gw] = u_dut.gen_cores[gc].u_l1_dcache.state_arr[gs][gw];
          assign all_tags[gc][gs][gw]   = u_dut.gen_cores[gc].u_l1_dcache.tag_arr[gs][gw];
        end
      end
    end
  endgenerate

  // Instantiate Protocol & Coherence Assertions
  mesi_assertions u_assert (
    .clk              (clk),
    .rst_n            (rst_n),
    .bus_grant_i      (u_dut.bus_grant),
    .grant_valid_i    (u_dut.grant_valid),
    .bus_done_i       (u_dut.bus_done),
    .snoop_req_i      (u_dut.snoop_req),
    .snoop_resp_i     (u_dut.snoop_resp),
    .all_states_i     (all_states),
    .all_tags_i       (all_tags),
    .cpu_req_valid_i  (cpu_req_valids),
    .cpu_req_ready_i  (cpu_req_ready),
    .cpu_resp_valid_i (cpu_resp_valids)
  );

  // Verification components
  cache_scoreboard scb;
  cache_coverage   cov;
  cache_gen        gen;

  // --------------------------------------------------------------------------
  /* verilator lint_off BLKSEQ */
  // Continuous Coverage Monitor (observes every state transition & bus event)
  // --------------------------------------------------------------------------
  mesi_state_e prev_states [0:NUM_CORES-1][0:NUM_SETS-1][0:NUM_WAYS-1];
  logic [2:0]  prev_fsm    [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] prev_bus_grant;

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prev_bus_grant <= '0;
      for (int c = 0; c < NUM_CORES; c++) begin
        prev_fsm[c] <= 3'd0;
        for (int s = 0; s < NUM_SETS; s++)
          for (int w = 0; w < NUM_WAYS; w++)
            prev_states[c][s][w] <= MESI_I;
      end
    end else if (cov != null) begin
      // 1. Sample MESI state transitions
      for (int c = 0; c < NUM_CORES; c++) begin
        for (int s = 0; s < NUM_SETS; s++) begin
          for (int w = 0; w < NUM_WAYS; w++) begin
            if (prev_states[c][s][w] != all_states[c][s][w]) begin
              cov.sample_transition(prev_states[c][s][w], all_states[c][s][w]);
              // Detect silent E -> M upgrade (no bus transaction by this core)
              if (prev_states[c][s][w] == MESI_E && all_states[c][s][w] == MESI_M) begin
                cov.ev_silent_e_to_m++;
              end
            end
            prev_states[c][s][w] <= all_states[c][s][w];
          end
        end
      end

      // 2. Sample bus commands & dirty interventions on completion
      if (u_dut.snoop_req.valid) begin
        cov.sample_bus_cmd(u_dut.snoop_req.cmd);
        if (u_dut.u_bus_ctrl.any_dirty) begin
          if (u_dut.snoop_req.cmd == BUS_RD)  cov.ev_dirty_interv_rd++;
          if (u_dut.snoop_req.cmd == BUS_RDX) cov.ev_dirty_interv_rdx++;
        end
      end
      if (u_dut.bus_done && u_dut.u_bus_ctrl.active_req_q.cmd == BUS_WB) begin
        cov.sample_bus_cmd(BUS_WB);
        cov.ev_dirty_evict++;
      end

      // 3. Detect clean evictions & protocol races from FSM transitions
      for (int c = 0; c < NUM_CORES; c++) begin
        logic [2:0] cur_fsm;
        case (c)
          0: cur_fsm = u_dut.gen_cores[0].u_l1_dcache.fsm_q;
          1: cur_fsm = u_dut.gen_cores[1].u_l1_dcache.fsm_q;
          2: cur_fsm = u_dut.gen_cores[2].u_l1_dcache.fsm_q;
          default: cur_fsm = u_dut.gen_cores[3].u_l1_dcache.fsm_q;
        endcase
        // Clean eviction: ST_FILL_WAIT finishes into a way that was S or E with a different tag
        if (prev_fsm[c] == 3'd3 && cur_fsm == 3'd0) begin
          // Counted when replacing a valid clean line; check below via helper
        end
        // Upgrade race: ST_UPGR_WAIT(2) -> ST_FILL_WAIT(3)
        if (prev_fsm[c] == 3'd2 && cur_fsm == 3'd3) begin
          cov.ev_upgr_race++;
        end
        // Eviction race: ST_WB_WAIT(1) -> ST_FILL_WAIT(3) without holding bus grant
        if (prev_fsm[c] == 3'd1 && cur_fsm == 3'd3 && !prev_bus_grant[c]) begin
          cov.ev_wb_race++;
        end
        prev_fsm[c] <= cur_fsm;
      end
      prev_bus_grant <= u_dut.bus_grant;
    end
  end

  // Track clean evictions cleanly when a cache in ST_IDLE takes a miss on an E/S victim
  always @(posedge clk or negedge rst_n) begin
    if (rst_n && cov != null) begin
      for (int c = 0; c < NUM_CORES; c++) begin
        if (cpu_req[c].valid && cpu_req_ready[c]) begin
          logic [INDEX_BITS-1:0] idx;
          logic [TAG_BITS-1:0]   tag;
          idx = get_index(cpu_req[c].addr);
          tag = get_tag(cpu_req[c].addr);
          if (!((all_states[c][idx][0] != MESI_I && all_tags[c][idx][0] == tag) ||
                (all_states[c][idx][1] != MESI_I && all_tags[c][idx][1] == tag))) begin
            if (all_states[c][idx][0] != MESI_I && all_states[c][idx][1] != MESI_I) begin
              // Both ways valid -> evicting LRU way; if LRU way is E or S, it's a clean eviction
              logic lru_w;
              case (c)
                0: lru_w = u_dut.gen_cores[0].u_l1_dcache.lru_arr[idx];
                1: lru_w = u_dut.gen_cores[1].u_l1_dcache.lru_arr[idx];
                2: lru_w = u_dut.gen_cores[2].u_l1_dcache.lru_arr[idx];
                default: lru_w = u_dut.gen_cores[3].u_l1_dcache.lru_arr[idx];
              endcase
              if (all_states[c][idx][lru_w] == MESI_E || all_states[c][idx][lru_w] == MESI_S) begin
                cov.ev_clean_evict++;
              end
            end
          end
        end
      end
    end
  end

  // --------------------------------------------------------------------------
  /* verilator lint_on BLKSEQ */
  // Driver + Monitor task for a single core transaction
  // --------------------------------------------------------------------------
  task automatic exec_txn(input cache_txn txn);
    logic [CORE_ID_W-1:0] c;
    int cyc;
    c   = CORE_ID_W'(txn.core_id);
    cyc = 0;

    // Drive request and hold until accepted (req_ready == 1)
    @(negedge clk);
    cpu_req[c].valid = 1'b1;
    cpu_req[c].op    = txn.op;
    cpu_req[c].addr  = txn.addr;
    cpu_req[c].wdata = txn.wdata;
    cpu_req[c].wstrb = txn.wstrb;

    do begin
      @(posedge clk);
      cyc++;
    end while (!cpu_req_ready[c]);

    // Deassert request on next negedge
    @(negedge clk);
    cpu_req[c].valid = 1'b0;

    // Wait for response
    while (!cpu_resp[c].valid) begin
      @(posedge clk);
      cyc++;
    end

    txn.rdata   = cpu_resp[c].rdata;
    txn.hit     = cpu_resp[c].hit;
    txn.latency = cyc;

    // Check against golden memory model & sample coverage
    scb.check_and_update(txn);
    cov.sample_txn(txn);
  endtask

  task automatic do_reset();
    rst_n = 1'b0;
    for (int c = 0; c < NUM_CORES; c++) cpu_req[c] = '0;
    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (2) @(posedge clk);
  endtask

  // Helper to check a core's MESI state for a given address
  function automatic mesi_state_e get_core_state(logic [CORE_ID_W-1:0] c, logic [ADDR_WIDTH-1:0] addr);
    logic [INDEX_BITS-1:0] idx = get_index(addr);
    logic [TAG_BITS-1:0]   tag = get_tag(addr);
    if (all_states[c][idx][0] != MESI_I && all_tags[c][idx][0] == tag)
      return all_states[c][idx][0];
    if (all_states[c][idx][1] != MESI_I && all_tags[c][idx][1] == tag)
      return all_states[c][idx][1];
    return MESI_I;
  endfunction

  task automatic check_state(string label, int c, logic [ADDR_WIDTH-1:0] addr, mesi_state_e exp);
    mesi_state_e got;
    @(negedge clk);
    got = get_core_state(CORE_ID_W'(c), addr);
    if (got !== exp) begin
      scb.total_errors++;
      $error("[DIRECTED FAIL] %s: Core %0d addr=0x%08x expected=%s got=%s",
             label, c, addr, exp.name(), got.name());
    end
  endtask

  // --------------------------------------------------------------------------
  // Directed Test Suite (verifies every single MESI transition & edge case)
  // --------------------------------------------------------------------------
  task automatic run_directed_tests();
    cache_txn t;
    logic [ADDR_WIDTH-1:0] a0, a1, a2, a3;

    $display("\n--- Running Directed MESI Test Suite ---");

    // Test 1: I -> E -> M (silent upgrade) -> S (M->S intervention) -> I (S->I)
    a0 = 32'h0000_0000;
    t = new(0, CPU_READ, a0); exec_txn(t);
    check_state("T1 I->E", 0, a0, MESI_E);

    t = new(0, CPU_WRITE, a0, 32'hCAFE_BABE, 4'hF); exec_txn(t);
    check_state("T1 E->M silent", 0, a0, MESI_M);

    t = new(1, CPU_READ, a0); exec_txn(t);
    check_state("T1 M->S on C0", 0, a0, MESI_S);
    check_state("T1 I->S on C1", 1, a0, MESI_S);

    // Test 2: S -> M (BUS_UPGR) invalidates C0 (S -> I)
    t = new(1, CPU_WRITE, a0, 32'hDEAD_BEEF, 4'hF); exec_txn(t);
    check_state("T2 S->M on C1", 1, a0, MESI_M);
    check_state("T2 S->I on C0", 0, a0, MESI_I);

    // Test 3: M -> I (BUS_RDX dirty intervention)
    t = new(2, CPU_WRITE, a0 + 32'h4, 32'h1234_5678, 4'hF); exec_txn(t);
    check_state("T3 I->M on C2", 2, a0, MESI_M);
    check_state("T3 M->I on C1", 1, a0, MESI_I);
    // Verify C2 preserved word 0 from C1's dirty handoff!
    t = new(2, CPU_READ, a0); exec_txn(t);

    // Test 4: E -> S and E -> I
    a1 = 32'h0000_0010;
    t = new(3, CPU_READ, a1); exec_txn(t);
    check_state("T4 I->E on C3", 3, a1, MESI_E);
    t = new(0, CPU_WRITE, a1, 32'hABCD_0001, 4'hF); exec_txn(t);
    check_state("T4 E->I on C3", 3, a1, MESI_I);
    check_state("T4 I->M on C0", 0, a1, MESI_M);

    a2 = 32'h0000_0020;
    t = new(2, CPU_READ, a2); exec_txn(t);
    check_state("T4b I->E on C2", 2, a2, MESI_E);
    t = new(3, CPU_READ, a2); exec_txn(t);
    check_state("T4b E->S on C2", 2, a2, MESI_S);
    check_state("T4b I->S on C3", 3, a2, MESI_S);

    // Test 5: Partial byte-enable writes (wstrb)
    t = new(0, CPU_WRITE, a1, 32'h00FF_0000, 4'b0100); exec_txn(t);
    t = new(1, CPU_READ, a1); exec_txn(t);

    // Test 6: Clean & Dirty LRU Evictions (3 tags mapping to set 3)
    a0 = 32'h0000_0030; // set 3, tag 0
    a1 = 32'h0000_0130; // set 3, tag 1
    a2 = 32'h0000_0230; // set 3, tag 2
    a3 = 32'h0000_0330; // set 3, tag 3
    // Clean eviction: fill 2 ways in E, then miss on 3rd tag
    t = new(0, CPU_READ, a0); exec_txn(t);
    t = new(0, CPU_READ, a1); exec_txn(t);
    t = new(0, CPU_READ, a2); exec_txn(t); // evicts clean a0
    check_state("T6 clean evict a0", 0, a0, MESI_I);
    // Dirty eviction: dirty a1 & a2, then miss on a3 -> triggers BUS_WB
    t = new(0, CPU_WRITE, a1, 32'hA1A1_A1A1, 4'hF); exec_txn(t);
    t = new(0, CPU_WRITE, a2, 32'hA2A2_A2A2, 4'hF); exec_txn(t);
    t = new(0, CPU_READ, a3); exec_txn(t); // evicts dirty a1 via BUS_WB
    check_state("T6 dirty evict a1", 0, a1, MESI_I);
    // Verify another core reads back the written-back dirty value from memory!
    t = new(1, CPU_READ, a1); exec_txn(t);

    // Test 7: Simultaneous Upgrade Race (all 4 cores hold line in S, all 4 write simultaneously!)
    a0 = 32'h0000_0040;
    for (int c = 0; c < NUM_CORES; c++) begin
      t = new(c, CPU_READ, a0); exec_txn(t);
    end
    fork
      begin cache_txn tw0 = new(0, CPU_WRITE, a0,       32'h1111_0000, 4'hF); exec_txn(tw0); end
      begin cache_txn tw1 = new(1, CPU_WRITE, a0 + 4,   32'h2222_0001, 4'hF); exec_txn(tw1); end
      begin cache_txn tw2 = new(2, CPU_WRITE, a0 + 8,   32'h3333_0002, 4'hF); exec_txn(tw2); end
      begin cache_txn tw3 = new(3, CPU_WRITE, a0 + 12,  32'h4444_0003, 4'hF); exec_txn(tw3); end
    join
    // Verify all 4 words survived the simultaneous upgrade race!
    for (int w = 0; w < 4; w++) begin
      t = new(w, CPU_READ, a0 + (w * 4)); exec_txn(t);
    end

    // Test 8: Eviction Race (Core 0 enters ST_WB_WAIT for dirty victim a0 while
    // Core 2 occupies the bus, then Core 3 wins next RR grant and snoops a0!)
    a0 = 32'h0000_0050; // set 5, tag 0
    a1 = 32'h0000_0150; // set 5, tag 1
    a2 = 32'h0000_0250; // set 5, tag 2
    t = new(0, CPU_WRITE, a0, 32'h5050_5050, 4'hF); exec_txn(t); // LRU victim (dirty)
    t = new(0, CPU_WRITE, a1, 32'h5151_5151, 4'hF); exec_txn(t); // MRU (rr_ptr is now 1)
    // Issue Core 1 first (wins bus on cycle 0, sets rr_ptr=2); on cycle 1 both Core 2
    // (snoop-reading a0) and Core 0 (evicting a0 via BUS_WB) enter wait states.
    // Because rr_ptr==2, Core 2 wins next and snoops Core 0's dirty victim a0!
    fork
      begin
        cache_txn te1 = new(1, CPU_READ, 32'h0000_0060);
        exec_txn(te1);
      end
      begin
        cache_txn te2;
        @(posedge clk);
        te2 = new(2, CPU_WRITE, a0 + 4, 32'h5050_AAAA, 4'hF);
        exec_txn(te2);
      end
      begin
        cache_txn te0;
        @(posedge clk);
        te0 = new(0, CPU_READ, a2);
        exec_txn(te0);
      end
    join
    t = new(3, CPU_READ, a0); exec_txn(t);
    t = new(3, CPU_READ, a0 + 4); exec_txn(t);

    $display("--- Directed MESI Test Suite Complete (Errors so far: %0d) ---", scb.total_errors);
  endtask

  // --------------------------------------------------------------------------
  // Constrained-Random Multi-Core Stress Runner
  // --------------------------------------------------------------------------
  task automatic run_random_phase(string mode, int txns_per_core);
    $display("\n--- Running Random Phase: %s (%0d txns/core x %0d cores = %0d txns) ---",
             mode, txns_per_core, NUM_CORES, txns_per_core * NUM_CORES);
    fork
      for (int c = 0; c < NUM_CORES; c++) begin
        automatic int cid = c;
        begin
          cache_gen local_gen = new(gen.seed ^ (32'h9E37_79B9 * (cid + 1)));
          for (int i = 0; i < txns_per_core; i++) begin
            cache_txn t;
            if (mode == "hot")            t = local_gen.gen_hot_line(cid);
            else if (mode == "false")     t = local_gen.gen_false_sharing(cid);
            else if (mode == "eviction")  t = local_gen.gen_eviction_storm(cid);
            else                          t = local_gen.gen_mixed(cid);
            exec_txn(t);
          end
        end
      end
    join
    // Advance master seed for next phase
    void'(gen.next_rand());
  endtask

  // --------------------------------------------------------------------------
  // Main Test Entrypoint
  // --------------------------------------------------------------------------
  initial begin
    string test_name = "all";
    int unsigned seed = 32'h2026_1231;
    int num_txns = 500;

    void'($value$plusargs("TEST=%s", test_name));
    void'($value$plusargs("SEED=%d", seed));
    void'($value$plusargs("NUM_TXNS=%d", num_txns));

    if ($test$plusargs("TRACE")) begin
      $dumpfile("dump.vcd");
      $dumpvars(0, tb_top);
    end

    $display("====================================================================");
    $display(" MESI 4-Core L1D Cache Coherence Verification");
    $display(" TEST=%s  SEED=%0d  NUM_TXNS_PER_PHASE_PER_CORE=%0d", test_name, seed, num_txns);
    $display("====================================================================");

    scb = new();
    cov = new();
    gen = new(seed);

    do_reset();

    if (test_name == "all" || test_name == "directed") begin
      run_directed_tests();
    end
    if (test_name == "all" || test_name == "random_hot") begin
      run_random_phase("hot", num_txns);
    end
    if (test_name == "all" || test_name == "random_false_sharing") begin
      run_random_phase("false", num_txns);
    end
    if (test_name == "all" || test_name == "random_eviction_storm") begin
      run_random_phase("eviction", num_txns);
    end
    if (test_name == "all" || test_name == "random_full") begin
      run_random_phase("mixed", num_txns);
    end

    repeat (10) @(posedge clk);

    scb.report();
    cov.report();

    $display("====================================================================");
    $display(" ASSERTION SUMMARY");
    $display("====================================================================");
    $display("  Total Assertion Checks : %0d", u_assert.total_checks_o);
    $display("  Assertion Failures     : %0d", u_assert.total_failures_o);
    $display("====================================================================");

    if (scb.total_errors == 0 && u_assert.total_failures_o == 0) begin
      $display("\n>>> SIMULATION PASSED (0 scoreboard errors, 0 assertion failures) <<<\n");
      $finish;
    end else begin
      $display("\n>>> SIMULATION FAILED (scb_err=%0d, assert_fail=%0d) <<<\n",
               scb.total_errors, u_assert.total_failures_o);
      $fatal(1, "Verification failed");
    end
  end

endmodule
