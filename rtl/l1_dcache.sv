// ============================================================================
// File: l1_dcache.sv
// Description: Private L1 Data Cache with 2-way set associativity, true LRU
//              replacement, write-back / write-allocate policy, and full MESI
//              snooping coherence including upgrade-race and eviction-race
//              handling.
// ============================================================================
module l1_dcache
  import mesi_pkg::*;
#(
  parameter int CORE_ID = 0
) (
  input  logic                 clk,
  input  logic                 rst_n,

  // CPU interface
  input  cpu_req_t             cpu_req_i,
  output logic                 cpu_req_ready_o,
  output cpu_resp_t            cpu_resp_o,

  // Bus request / grant interface
  output bus_req_t             bus_req_o,
  input  logic                 bus_grant_i,
  input  logic                 bus_done_i,
  input  logic [LINE_BITS-1:0] bus_rdata_i,
  input  logic                 bus_shared_i,

  // Snoop interface
  input  snoop_req_t           snoop_req_i,
  output snoop_resp_t          snoop_resp_o
);

  // Cache arrays
  mesi_state_e           state_arr [0:NUM_SETS-1][0:NUM_WAYS-1];
  logic [TAG_BITS-1:0]   tag_arr   [0:NUM_SETS-1][0:NUM_WAYS-1];
  logic [LINE_BITS-1:0]  data_arr  [0:NUM_SETS-1][0:NUM_WAYS-1];
  logic                  lru_arr   [0:NUM_SETS-1]; // 0 => way 0 is LRU, 1 => way 1 is LRU

  typedef enum logic [2:0] {
    ST_IDLE      = 3'd0,
    ST_WB_WAIT   = 3'd1,
    ST_UPGR_WAIT = 3'd2,
    ST_FILL_WAIT = 3'd3
  } fsm_state_e;

  fsm_state_e            fsm_q;
  /* verilator lint_off UNUSEDSIGNAL */
  cpu_req_t              pend_req_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                  pend_way_q;
  logic [ADDR_WIDTH-1:0] wb_addr_q;
  logic [LINE_BITS-1:0]  wb_data_q;

  // Snoop lookup (active when another core broadcasts on the bus)
  logic                  snoop_active;
  logic [INDEX_BITS-1:0] snoop_idx;
  logic [TAG_BITS-1:0]   snoop_tag;
  logic                  snoop_hit_w0;
  logic                  snoop_hit_w1;
  logic                  snoop_hit_any;
  logic                  snoop_hit_way;
  mesi_state_e           snoop_cur_state;

  assign snoop_active  = snoop_req_i.valid && (int'(snoop_req_i.master_id) != CORE_ID);
  assign snoop_idx     = get_index(snoop_req_i.addr);
  assign snoop_tag     = get_tag(snoop_req_i.addr);
  assign snoop_hit_w0  = (state_arr[snoop_idx][0] != MESI_I) && (tag_arr[snoop_idx][0] == snoop_tag);
  assign snoop_hit_w1  = (state_arr[snoop_idx][1] != MESI_I) && (tag_arr[snoop_idx][1] == snoop_tag);
  assign snoop_hit_any = snoop_hit_w0 || snoop_hit_w1;
  assign snoop_hit_way = snoop_hit_w1 ? 1'b1 : 1'b0;
  assign snoop_cur_state = state_arr[snoop_idx][snoop_hit_way];

  always_comb begin
    snoop_resp_o = '0;
    if (snoop_active && snoop_hit_any) begin
      snoop_resp_o.hit   = 1'b1;
      snoop_resp_o.dirty = (snoop_cur_state == MESI_M);
      snoop_resp_o.data  = data_arr[snoop_idx][snoop_hit_way];
    end
  end

  // CPU lookup (combinational for ST_IDLE)
  logic [INDEX_BITS-1:0]  cpu_idx;
  logic [TAG_BITS-1:0]    cpu_tag;
  logic [WORD_OFFSET-1:0] cpu_woff;
  logic                   cpu_hit_w0;
  logic                   cpu_hit_w1;
  logic                   cpu_hit_any;
  logic                   cpu_hit_way;
  mesi_state_e            cpu_hit_state;
  logic                   alloc_way;

  assign cpu_idx       = get_index(cpu_req_i.addr);
  assign cpu_tag       = get_tag(cpu_req_i.addr);
  assign cpu_woff      = get_word_offset(cpu_req_i.addr);
  assign cpu_hit_w0    = (state_arr[cpu_idx][0] != MESI_I) && (tag_arr[cpu_idx][0] == cpu_tag);
  assign cpu_hit_w1    = (state_arr[cpu_idx][1] != MESI_I) && (tag_arr[cpu_idx][1] == cpu_tag);
  assign cpu_hit_any   = cpu_hit_w0 || cpu_hit_w1;
  assign cpu_hit_way   = cpu_hit_w1 ? 1'b1 : 1'b0;
  assign cpu_hit_state = state_arr[cpu_idx][cpu_hit_way];

  always_comb begin
    if (state_arr[cpu_idx][0] == MESI_I)      alloc_way = 1'b0;
    else if (state_arr[cpu_idx][1] == MESI_I) alloc_way = 1'b1;
    else                                      alloc_way = lru_arr[cpu_idx];
  end

  // Pending request decoded fields
  logic [INDEX_BITS-1:0]  pend_idx;
  logic [TAG_BITS-1:0]    pend_tag;
  logic [WORD_OFFSET-1:0] pend_woff;
  logic [ADDR_WIDTH-1:0]  pend_line_addr;

  assign pend_idx       = get_index(pend_req_q.addr);
  assign pend_tag       = get_tag(pend_req_q.addr);
  assign pend_woff      = get_word_offset(pend_req_q.addr);
  assign pend_line_addr = make_line_addr(pend_tag, pend_idx);

  // Ready when idle and no incoming snoop on this cycle
  assign cpu_req_ready_o = (fsm_q == ST_IDLE) && !snoop_active;

  // Bus request generation
  always_comb begin
    bus_req_o = '0;
    case (fsm_q)
      ST_WB_WAIT: begin
        bus_req_o.valid = 1'b1;
        bus_req_o.cmd   = BUS_WB;
        bus_req_o.addr  = wb_addr_q;
        bus_req_o.wdata = wb_data_q;
      end
      ST_UPGR_WAIT: begin
        bus_req_o.valid = 1'b1;
        bus_req_o.cmd   = BUS_UPGR;
        bus_req_o.addr  = pend_line_addr;
        bus_req_o.wdata = '0;
      end
      ST_FILL_WAIT: begin
        bus_req_o.valid = 1'b1;
        bus_req_o.cmd   = (pend_req_q.op == CPU_WRITE) ? BUS_RDX : BUS_RD;
        bus_req_o.addr  = pend_line_addr;
        bus_req_o.wdata = '0;
      end
      default: begin
        bus_req_o = '0;
      end
    endcase
  end

  // Main sequential state machine + snoop state updates
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fsm_q       <= ST_IDLE;
      pend_req_q  <= '0;
      pend_way_q  <= 1'b0;
      wb_addr_q   <= '0;
      wb_data_q   <= '0;
      cpu_resp_o  <= '0;
      for (int s = 0; s < NUM_SETS; s++) begin
        lru_arr[s] <= 1'b0;
        for (int w = 0; w < NUM_WAYS; w++) begin
          state_arr[s][w] <= MESI_I;
          tag_arr[s][w]   <= '0;
          data_arr[s][w]  <= '0;
        end
      end
    end else begin
      // Default: single-cycle response pulse
      cpu_resp_o.valid <= 1'b0;

      // ------------------------------------------------------------------
      // 1. Snoop state transitions (highest priority on tag/state arrays)
      // ------------------------------------------------------------------
      if (snoop_active && snoop_hit_any) begin
        case (snoop_req_i.cmd)
          BUS_RD: begin
            if (snoop_cur_state == MESI_M || snoop_cur_state == MESI_E) begin
              state_arr[snoop_idx][snoop_hit_way] <= MESI_S;
            end
          end
          BUS_RDX, BUS_UPGR: begin
            state_arr[snoop_idx][snoop_hit_way] <= MESI_I;
          end
          default: ;
        endcase
      end

      // ------------------------------------------------------------------
      // 2. CPU / Bus FSM
      // ------------------------------------------------------------------
      case (fsm_q)
        ST_IDLE: begin
          if (cpu_req_i.valid && !snoop_active) begin
            if (cpu_hit_any) begin
              if (cpu_req_i.op == CPU_READ) begin
                // Read hit in S, E, or M
                lru_arr[cpu_idx] <= ~cpu_hit_way;
                cpu_resp_o.valid <= 1'b1;
                cpu_resp_o.hit   <= 1'b1;
                cpu_resp_o.rdata <= data_arr[cpu_idx][cpu_hit_way][cpu_woff * DATA_WIDTH +: DATA_WIDTH];
              end else begin
                // Write hit
                if (cpu_hit_state == MESI_M || cpu_hit_state == MESI_E) begin
                  // Silent upgrade E -> M, or stay in M
                  state_arr[cpu_idx][cpu_hit_way] <= MESI_M;
                  data_arr[cpu_idx][cpu_hit_way]  <= apply_word_write(
                    data_arr[cpu_idx][cpu_hit_way], cpu_woff, cpu_req_i.wdata, cpu_req_i.wstrb
                  );
                  lru_arr[cpu_idx] <= ~cpu_hit_way;
                  cpu_resp_o.valid <= 1'b1;
                  cpu_resp_o.hit   <= 1'b1;
                  cpu_resp_o.rdata <= '0;
                end else begin
                  // Write hit in S -> must upgrade via BUS_UPGR
                  pend_req_q <= cpu_req_i;
                  pend_way_q <= cpu_hit_way;
                  fsm_q      <= ST_UPGR_WAIT;
                end
              end
            end else begin
              // Cache miss
              pend_req_q <= cpu_req_i;
              pend_way_q <= alloc_way;
              if (state_arr[cpu_idx][alloc_way] == MESI_M) begin
                // Dirty victim -> write back first
                wb_addr_q <= make_line_addr(tag_arr[cpu_idx][alloc_way], cpu_idx);
                wb_data_q <= data_arr[cpu_idx][alloc_way];
                fsm_q     <= ST_WB_WAIT;
              end else begin
                // Clean victim or invalid way -> fetch directly
                fsm_q <= ST_FILL_WAIT;
              end
            end
          end
        end

        ST_WB_WAIT: begin
          if (bus_grant_i && bus_done_i) begin
            state_arr[pend_idx][pend_way_q] <= MESI_I;
            fsm_q <= ST_FILL_WAIT;
          end else if (!bus_grant_i && snoop_active && snoop_hit_any &&
                       (snoop_idx == pend_idx) && (snoop_hit_way == pend_way_q) &&
                       (snoop_req_i.cmd == BUS_RD || snoop_req_i.cmd == BUS_RDX)) begin
            // Eviction race: another core snooped our dirty victim before we got the bus.
            // The snoop handler above already flushed/handed off the line (M->S or M->I),
            // so the victim is now clean and we can skip BUS_WB.
            fsm_q <= ST_FILL_WAIT;
          end
        end

        ST_UPGR_WAIT: begin
          if (bus_grant_i && bus_done_i) begin
            state_arr[pend_idx][pend_way_q] <= MESI_M;
            data_arr[pend_idx][pend_way_q]  <= apply_word_write(
              data_arr[pend_idx][pend_way_q], pend_woff, pend_req_q.wdata, pend_req_q.wstrb
            );
            lru_arr[pend_idx] <= ~pend_way_q;
            cpu_resp_o.valid  <= 1'b1;
            cpu_resp_o.hit    <= 1'b1;
            cpu_resp_o.rdata  <= '0;
            fsm_q             <= ST_IDLE;
          end else if (!bus_grant_i && snoop_active && snoop_hit_any &&
                       (snoop_idx == pend_idx) && (snoop_hit_way == pend_way_q) &&
                       (snoop_req_i.cmd == BUS_RDX || snoop_req_i.cmd == BUS_UPGR)) begin
            // Upgrade race: another core invalidated our Shared line before we won the bus.
            // Convert pending BUS_UPGR into a full BUS_RDX fill.
            fsm_q <= ST_FILL_WAIT;
          end
        end

        ST_FILL_WAIT: begin
          if (bus_grant_i && bus_done_i) begin
            tag_arr[pend_idx][pend_way_q] <= pend_tag;
            lru_arr[pend_idx]             <= ~pend_way_q;
            cpu_resp_o.valid              <= 1'b1;
            cpu_resp_o.hit                <= 1'b0;
            if (pend_req_q.op == CPU_READ) begin
              data_arr[pend_idx][pend_way_q]  <= bus_rdata_i;
              state_arr[pend_idx][pend_way_q] <= bus_shared_i ? MESI_S : MESI_E;
              cpu_resp_o.rdata                <= bus_rdata_i[pend_woff * DATA_WIDTH +: DATA_WIDTH];
            end else begin
              data_arr[pend_idx][pend_way_q]  <= apply_word_write(
                bus_rdata_i, pend_woff, pend_req_q.wdata, pend_req_q.wstrb
              );
              state_arr[pend_idx][pend_way_q] <= MESI_M;
              cpu_resp_o.rdata                <= '0;
            end
            fsm_q <= ST_IDLE;
          end
        end

        default: fsm_q <= ST_IDLE;
      endcase
    end
  end

endmodule
