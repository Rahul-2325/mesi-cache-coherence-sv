// ============================================================================
// File: mesi_arbiter.sv
// Description: Round-robin bus arbiter with atomic transaction locking.
//              Once a core is granted the bus, the grant stays locked until
//              the coherence bus controller asserts done_i.
// ============================================================================
module mesi_arbiter #(
  parameter int NUM_CORES = mesi_pkg::NUM_CORES,
  parameter int CORE_ID_W = mesi_pkg::CORE_ID_W
) (
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic [NUM_CORES-1:0] req_i,
  input  logic                 done_i,
  output logic [NUM_CORES-1:0] grant_o,
  output logic [CORE_ID_W-1:0] grant_id_o,
  output logic                 grant_valid_o
);

  logic                 locked_q;
  logic [NUM_CORES-1:0] grant_q;
  logic [CORE_ID_W-1:0] grant_id_q;
  logic [CORE_ID_W-1:0] rr_ptr_q;

  // Combinational round-robin selection starting at rr_ptr_q
  logic                 pick_valid;
  logic [CORE_ID_W-1:0] pick_id;
  logic [NUM_CORES-1:0] pick_oh;

  always_comb begin
    pick_valid = 1'b0;
    pick_id    = '0;
    pick_oh    = '0;
    for (int i = 0; i < NUM_CORES; i++) begin
      logic [CORE_ID_W-1:0] idx;
      idx = CORE_ID_W'((int'(rr_ptr_q) + i) % NUM_CORES);
      if (!pick_valid && req_i[idx]) begin
        pick_valid   = 1'b1;
        pick_id      = idx;
        pick_oh[idx] = 1'b1;
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      locked_q   <= 1'b0;
      grant_q    <= '0;
      grant_id_q <= '0;
      rr_ptr_q   <= '0;
    end else begin
      if (locked_q) begin
        if (done_i) begin
          locked_q <= 1'b0;
          grant_q  <= '0;
        end
      end else if (pick_valid) begin
        locked_q   <= 1'b1;
        grant_q    <= pick_oh;
        grant_id_q <= pick_id;
        rr_ptr_q   <= CORE_ID_W'((int'(pick_id) + 1) % NUM_CORES);
      end
    end
  end

  assign grant_o       = grant_q;
  assign grant_id_o    = grant_id_q;
  assign grant_valid_o = locked_q;

endmodule
