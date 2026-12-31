// ============================================================================
// File: shared_mem.sv
// Description: Shared L2 / backing memory model with configurable access
//              latency. Operates at cache-line granularity (128-bit lines).
// ============================================================================
module shared_mem
  import mesi_pkg::*;
#(
  parameter int LINES   = MEM_LINES,
  parameter int LATENCY = MEM_LATENCY
) (
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic                  req_valid_i,
  input  logic                  req_we_i,
  input  logic [ADDR_WIDTH-1:0] req_addr_i,
  input  logic [LINE_BITS-1:0]  req_wdata_i,
  output logic                  resp_valid_o,
  output logic [LINE_BITS-1:0]  resp_rdata_o
);

  localparam int LINE_ADDR_W = $clog2(LINES);

  logic [LINE_BITS-1:0] mem [0:LINES-1];

  typedef enum logic [1:0] {
    MEM_IDLE = 2'd0,
    MEM_WAIT = 2'd1,
    MEM_RESP = 2'd2
  } mem_state_e;

  mem_state_e            state_q;
  logic [3:0]            cnt_q;
  logic                  we_q;
  logic [LINE_ADDR_W-1:0] addr_q;
  logic [LINE_BITS-1:0]  wdata_q;
  logic [LINE_BITS-1:0]  rdata_q;

  logic [LINE_ADDR_W-1:0] req_line_idx;
  assign req_line_idx = req_addr_i[LINE_OFFSET +: LINE_ADDR_W];
  logic unused_addr;
  assign unused_addr = ^{req_addr_i[ADDR_WIDTH-1:LINE_OFFSET+LINE_ADDR_W], req_addr_i[LINE_OFFSET-1:0]};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state_q      <= MEM_IDLE;
      cnt_q        <= '0;
      we_q         <= 1'b0;
      addr_q       <= '0;
      wdata_q      <= '0;
      rdata_q      <= '0;
      resp_valid_o <= 1'b0;
      resp_rdata_o <= '0;
      for (int i = 0; i < LINES; i++) begin
        mem[i] <= '0;
      end
    end else begin
      resp_valid_o <= 1'b0;
      case (state_q)
        MEM_IDLE: begin
          if (req_valid_i) begin
            we_q    <= req_we_i;
            addr_q  <= req_line_idx;
            wdata_q <= req_wdata_i;
            if (LATENCY <= 1) begin
              if (req_we_i) begin
                mem[req_line_idx] <= req_wdata_i;
              end else begin
                resp_rdata_o <= mem[req_line_idx];
              end
              resp_valid_o <= 1'b1;
              state_q      <= MEM_IDLE;
            end else begin
              cnt_q   <= 4'(LATENCY - 2);
              state_q <= MEM_WAIT;
            end
          end
        end

        MEM_WAIT: begin
          if (cnt_q == 4'd0) begin
            if (we_q) begin
              mem[addr_q] <= wdata_q;
              rdata_q     <= '0;
            end else begin
              rdata_q     <= mem[addr_q];
            end
            state_q <= MEM_RESP;
          end else begin
            cnt_q <= cnt_q - 4'd1;
          end
        end

        MEM_RESP: begin
          resp_valid_o <= 1'b1;
          resp_rdata_o <= rdata_q;
          state_q      <= MEM_IDLE;
        end

        default: state_q <= MEM_IDLE;
      endcase
    end
  end

endmodule
