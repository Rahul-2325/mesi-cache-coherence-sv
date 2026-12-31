// ============================================================================
// File: mesi_assertions.sv
// Description: Protocol assertions and MESI coherence invariants (SWMR,
//              exclusive uniqueness, no duplicate tags, bus arbitration
//              lock, and deadlock watchdog).
// ============================================================================
module mesi_assertions
  import mesi_pkg::*;
(
  input  logic                  clk,
  input  logic                  rst_n,

  // Bus & arbiter observation
  input  logic [NUM_CORES-1:0]  bus_grant_i,
  input  logic                  grant_valid_i,
  input  logic                  bus_done_i,
  input  snoop_req_t            snoop_req_i,
  input  snoop_resp_t           snoop_resp_i    [0:NUM_CORES-1],

  // Cache state & tag arrays for global coherence invariant checks
  input  mesi_state_e           all_states_i    [0:NUM_CORES-1][0:NUM_SETS-1][0:NUM_WAYS-1],
  input  logic [TAG_BITS-1:0]   all_tags_i      [0:NUM_CORES-1][0:NUM_SETS-1][0:NUM_WAYS-1],
  input  logic                  cpu_req_valid_i [0:NUM_CORES-1],
  input  logic                  cpu_req_ready_i [0:NUM_CORES-1],
  input  logic                  cpu_resp_valid_i[0:NUM_CORES-1]
);

  longint unsigned total_checks_o;
  longint unsigned total_failures_o;

  // --------------------------------------------------------------------------
  // 1. Concurrent SVA Properties for Bus Arbitration Protocol
  // --------------------------------------------------------------------------
  property p_grant_onehot0;
    @(posedge clk) disable iff (!rst_n)
    $onehot0(bus_grant_i);
  endproperty
  a_grant_onehot0: assert property (p_grant_onehot0)
    else $error("[SVA FAIL] bus_grant_i is not one-hot0: %b", bus_grant_i);

  property p_grant_locked_until_done;
    @(posedge clk) disable iff (!rst_n)
    (grant_valid_i && !bus_done_i) |=> (bus_grant_i == $past(bus_grant_i));
  endproperty
  a_grant_locked_until_done: assert property (p_grant_locked_until_done)
    else $error("[SVA FAIL] bus_grant_i changed before bus_done_i!");

  // --------------------------------------------------------------------------
  // 2. Global MESI Coherence Invariants & Deadlock Watchdog (every cycle)
  // --------------------------------------------------------------------------
  int unsigned          inflight_cycles [0:NUM_CORES-1];
  logic                 inflight        [0:NUM_CORES-1];
  logic                 prev_locked_q;
  logic [NUM_CORES-1:0] prev_grant_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      total_checks_o   <= 0;
      total_failures_o <= 0;
      prev_locked_q    <= 1'b0;
      prev_grant_q     <= '0;
      for (int c = 0; c < NUM_CORES; c++) begin
        inflight[c]        <= 1'b0;
        inflight_cycles[c] <= 0;
      end
    end else begin
      longint unsigned cyc_checks;
      longint unsigned cyc_fails;
      cyc_checks = 0;
      cyc_fails  = 0;

      // Mirror SVA bus checks into counters
      cyc_checks += 2;
      if (!$onehot0(bus_grant_i)) cyc_fails++;
      if (prev_locked_q && (bus_grant_i != prev_grant_q)) cyc_fails++;
      prev_locked_q <= (grant_valid_i && !bus_done_i);
      prev_grant_q  <= bus_grant_i;

      // A3: No duplicate valid tags within the same cache set
      for (int c = 0; c < NUM_CORES; c++) begin
        for (int s = 0; s < NUM_SETS; s++) begin
          cyc_checks++;
          if ((all_states_i[c][s][0] != MESI_I) && (all_states_i[c][s][1] != MESI_I) &&
              (all_tags_i[c][s][0] == all_tags_i[c][s][1])) begin
            cyc_fails++;
            $error("[ASSERT FAIL] Duplicate tag 0x%06x in Core %0d Set %0d",
                   all_tags_i[c][s][0], c, s);
          end
        end
      end

      // A1 & A2: Single-Writer Multiple-Reader (SWMR) & Exclusive Uniqueness
      for (int s = 0; s < NUM_SETS; s++) begin
        for (int c1 = 0; c1 < NUM_CORES; c1++) begin
          for (int w1 = 0; w1 < NUM_WAYS; w1++) begin
            if (all_states_i[c1][s][w1] == MESI_M || all_states_i[c1][s][w1] == MESI_E) begin
              for (int c2 = 0; c2 < NUM_CORES; c2++) begin
                if (c2 != c1) begin
                  for (int w2 = 0; w2 < NUM_WAYS; w2++) begin
                    cyc_checks++;
                    if ((all_states_i[c2][s][w2] != MESI_I) &&
                        (all_tags_i[c2][s][w2] == all_tags_i[c1][s][w1])) begin
                      cyc_fails++;
                      $error("[ASSERT FAIL] SWMR violation! Set %0d Tag 0x%06x: Core %0d=%s, Core %0d=%s",
                             s, all_tags_i[c1][s][w1],
                             c1, all_states_i[c1][s][w1].name(),
                             c2, all_states_i[c2][s][w2].name());
                    end
                  end
                end
              end
            end
          end
        end
      end

      // A6 & A7: Snoop protocol invariants
      if (snoop_req_i.valid) begin
        int dirty_cnt;
        logic [INDEX_BITS-1:0] sn_idx;
        logic [TAG_BITS-1:0]   sn_tag;
        dirty_cnt = 0;
        sn_idx    = get_index(snoop_req_i.addr);
        sn_tag    = get_tag(snoop_req_i.addr);

        for (int c = 0; c < NUM_CORES; c++) begin
          if (c != int'(snoop_req_i.master_id)) begin
            if (snoop_resp_i[c].dirty) dirty_cnt++;
            if (snoop_req_i.cmd == BUS_UPGR) begin
              for (int w = 0; w < NUM_WAYS; w++) begin
                cyc_checks++;
                if ((all_tags_i[c][sn_idx][w] == sn_tag) &&
                    (all_states_i[c][sn_idx][w] == MESI_M || all_states_i[c][sn_idx][w] == MESI_E)) begin
                  cyc_fails++;
                  $error("[ASSERT FAIL] BUS_UPGR issued by Core %0d while Core %0d holds line in %s",
                         snoop_req_i.master_id, c, all_states_i[c][sn_idx][w].name());
                end
              end
            end
          end
        end
        cyc_checks++;
        if (dirty_cnt > 1) begin
          cyc_fails++;
          $error("[ASSERT FAIL] Multiple caches (%0d) asserted snoop_dirty on addr 0x%08x",
                 dirty_cnt, snoop_req_i.addr);
        end
      end

      // A8: Deadlock watchdog (max 128 cycles per request)
      for (int c = 0; c < NUM_CORES; c++) begin
        if (cpu_req_valid_i[c] && cpu_req_ready_i[c]) begin
          inflight[c]        <= 1'b1;
          inflight_cycles[c] <= 0;
        end else if (cpu_resp_valid_i[c]) begin
          inflight[c]        <= 1'b0;
          inflight_cycles[c] <= 0;
        end else if (inflight[c]) begin
          inflight_cycles[c] <= inflight_cycles[c] + 1;
          cyc_checks++;
          if (inflight_cycles[c] > 128) begin
            cyc_fails++;
            $fatal(1, "[ASSERT FAIL] Deadlock detected on Core %0d (>128 cycles without response)", c);
          end
        end
      end

      total_checks_o   <= total_checks_o + cyc_checks;
      total_failures_o <= total_failures_o + cyc_fails;
    end
  end

endmodule
