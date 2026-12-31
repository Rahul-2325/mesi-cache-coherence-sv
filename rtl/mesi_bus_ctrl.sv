// ============================================================================
// File: mesi_bus_ctrl.sv
// Description: Snooping coherence bus controller. Orchestrates snoop
//              broadcasts, cache-to-cache dirty intervention (M->S flush and
//              M->I handoff), and backing memory transactions.
// ============================================================================
module mesi_bus_ctrl
  import mesi_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,

  // From arbiter
  input  logic                 grant_valid_i,
  input  logic [CORE_ID_W-1:0] grant_id_i,

  // From all L1 caches
  input  bus_req_t             bus_req_i     [0:NUM_CORES-1],
  input  snoop_resp_t          snoop_resp_i  [0:NUM_CORES-1],

  // To all L1 caches
  output snoop_req_t           snoop_req_o,
  output logic                 bus_done_o,
  output logic [LINE_BITS-1:0] bus_rdata_o,
  output logic                 bus_shared_o,

  // To / from shared memory
  output logic                 mem_req_valid_o,
  output logic                 mem_req_we_o,
  output logic [ADDR_WIDTH-1:0] mem_req_addr_o,
  output logic [LINE_BITS-1:0] mem_req_wdata_o,
  input  logic                 mem_resp_valid_i,
  input  logic [LINE_BITS-1:0] mem_resp_rdata_i
);

  typedef enum logic [2:0] {
    B_IDLE       = 3'd0,
    B_SNOOP      = 3'd1,
    B_MEM_WAIT   = 3'd2,
    B_FLUSH_WAIT = 3'd3
  } bus_state_e;

  bus_state_e           state_q;
  logic [CORE_ID_W-1:0] active_id_q;
  /* verilator lint_off UNUSEDSIGNAL */
  bus_req_t             active_req_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                 shared_q;
  logic [LINE_BITS-1:0] interv_data_q;

  // Aggregate snoop responses from all non-master caches
  logic                 any_hit;
  logic                 any_dirty;
  logic [LINE_BITS-1:0] dirty_data;

  always_comb begin
    any_hit    = 1'b0;
    any_dirty  = 1'b0;
    dirty_data = '0;
    for (int c = 0; c < NUM_CORES; c++) begin
      if (c != int'(active_id_q)) begin
        if (snoop_resp_i[c].hit)   any_hit = 1'b1;
        if (snoop_resp_i[c].dirty) begin
          any_dirty  = 1'b1;
          dirty_data = snoop_resp_i[c].data;
        end
      end
    end
  end

  // Drive snoop broadcast during B_SNOOP
  always_comb begin
    snoop_req_o = '0;
    if (state_q == B_SNOOP) begin
      snoop_req_o.valid     = 1'b1;
      snoop_req_o.master_id = active_id_q;
      snoop_req_o.cmd       = active_req_q.cmd;
      snoop_req_o.addr      = active_req_q.addr;
    end
  end

  // Combinational completion & memory request signals
  always_comb begin
    bus_done_o      = 1'b0;
    bus_rdata_o     = '0;
    bus_shared_o    = 1'b0;
    mem_req_valid_o = 1'b0;
    mem_req_we_o    = 1'b0;
    mem_req_addr_o  = active_req_q.addr;
    mem_req_wdata_o = active_req_q.wdata;

    case (state_q)
      B_IDLE: begin
        if (grant_valid_i && bus_req_i[grant_id_i].valid) begin
          if (bus_req_i[grant_id_i].cmd == BUS_WB) begin
            mem_req_valid_o = 1'b1;
            mem_req_we_o    = 1'b1;
            mem_req_addr_o  = bus_req_i[grant_id_i].addr;
            mem_req_wdata_o = bus_req_i[grant_id_i].wdata;
          end
        end
      end

      B_SNOOP: begin
        case (active_req_q.cmd)
          BUS_UPGR: begin
            bus_done_o = 1'b1;
          end
          BUS_RDX: begin
            if (any_dirty) begin
              // Direct cache-to-cache dirty handoff (M -> I in owner, I -> M in requester)
              bus_done_o   = 1'b1;
              bus_rdata_o  = dirty_data;
              bus_shared_o = 1'b0;
            end else begin
              mem_req_valid_o = 1'b1;
              mem_req_we_o    = 1'b0;
              mem_req_addr_o  = active_req_q.addr;
            end
          end
          BUS_RD: begin
            if (any_dirty) begin
              // Dirty intervention: flush line to memory so both caches end in clean S
              mem_req_valid_o = 1'b1;
              mem_req_we_o    = 1'b1;
              mem_req_addr_o  = active_req_q.addr;
              mem_req_wdata_o = dirty_data;
            end else begin
              mem_req_valid_o = 1'b1;
              mem_req_we_o    = 1'b0;
              mem_req_addr_o  = active_req_q.addr;
            end
          end
          default: ;
        endcase
      end

      B_MEM_WAIT: begin
        if (mem_resp_valid_i) begin
          bus_done_o   = 1'b1;
          bus_rdata_o  = mem_resp_rdata_i;
          bus_shared_o = shared_q;
        end
      end

      B_FLUSH_WAIT: begin
        if (mem_resp_valid_i) begin
          bus_done_o   = 1'b1;
          bus_rdata_o  = interv_data_q;
          bus_shared_o = 1'b1;
        end
      end

      default: ;
    endcase
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state_q       <= B_IDLE;
      active_id_q   <= '0;
      active_req_q  <= '0;
      shared_q      <= 1'b0;
      interv_data_q <= '0;
    end else begin
      case (state_q)
        B_IDLE: begin
          if (grant_valid_i && bus_req_i[grant_id_i].valid) begin
            active_id_q  <= grant_id_i;
            active_req_q <= bus_req_i[grant_id_i];
            shared_q     <= 1'b0;
            if (bus_req_i[grant_id_i].cmd == BUS_WB) begin
              state_q <= B_MEM_WAIT;
            end else begin
              state_q <= B_SNOOP;
            end
          end
        end

        B_SNOOP: begin
          case (active_req_q.cmd)
            BUS_UPGR: begin
              state_q <= B_IDLE;
            end
            BUS_RDX: begin
              if (any_dirty) begin
                state_q <= B_IDLE;
              end else begin
                shared_q <= 1'b0;
                state_q  <= B_MEM_WAIT;
              end
            end
            BUS_RD: begin
              shared_q <= any_hit;
              if (any_dirty) begin
                interv_data_q <= dirty_data;
                state_q       <= B_FLUSH_WAIT;
              end else begin
                state_q <= B_MEM_WAIT;
              end
            end
            default: state_q <= B_IDLE;
          endcase
        end

        B_MEM_WAIT: begin
          if (mem_resp_valid_i) begin
            state_q <= B_IDLE;
          end
        end

        B_FLUSH_WAIT: begin
          if (mem_resp_valid_i) begin
            state_q <= B_IDLE;
          end
        end

        default: state_q <= B_IDLE;
      endcase
    end
  end

endmodule
