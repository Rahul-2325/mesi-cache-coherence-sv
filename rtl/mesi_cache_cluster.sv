// ============================================================================
// File: mesi_cache_cluster.sv
// Description: Top-level parameterized 4-core L1D cache cluster with MESI
//              snooping coherence, round-robin arbiter, and shared memory.
// ============================================================================
module mesi_cache_cluster
  import mesi_pkg::*;
(
  input  logic                  clk,
  input  logic                  rst_n,

  // Per-core CPU interfaces
  input  cpu_req_t              cpu_req_i       [0:NUM_CORES-1],
  output logic                  cpu_req_ready_o [0:NUM_CORES-1],
  output cpu_resp_t             cpu_resp_o      [0:NUM_CORES-1]
);

  // Interconnect wires
  bus_req_t             bus_req      [0:NUM_CORES-1];
  logic [NUM_CORES-1:0] arb_req_vec;
  logic [NUM_CORES-1:0] bus_grant;
  logic [CORE_ID_W-1:0] grant_id;
  logic                 grant_valid;

  snoop_req_t           snoop_req;
  snoop_resp_t          snoop_resp   [0:NUM_CORES-1];
  logic                 bus_done;
  logic [LINE_BITS-1:0] bus_rdata;
  logic                 bus_shared;

  logic                  mem_req_valid;
  logic                  mem_req_we;
  logic [ADDR_WIDTH-1:0] mem_req_addr;
  logic [LINE_BITS-1:0]  mem_req_wdata;
  logic                  mem_resp_valid;
  logic [LINE_BITS-1:0]  mem_resp_rdata;

  // Pack per-core valid bits into vector for arbiter
  always_comb begin
    for (int c = 0; c < NUM_CORES; c++) begin
      arb_req_vec[c] = bus_req[c].valid;
    end
  end

  // Instantiate NUM_CORES private L1D caches
  genvar g;
  generate
    for (g = 0; g < NUM_CORES; g++) begin : gen_cores
      l1_dcache #(
        .CORE_ID(g)
      ) u_l1_dcache (
        .clk             (clk),
        .rst_n           (rst_n),
        .cpu_req_i       (cpu_req_i[g]),
        .cpu_req_ready_o (cpu_req_ready_o[g]),
        .cpu_resp_o      (cpu_resp_o[g]),
        .bus_req_o       (bus_req[g]),
        .bus_grant_i     (bus_grant[g]),
        .bus_done_i      (bus_done),
        .bus_rdata_i     (bus_rdata),
        .bus_shared_i    (bus_shared),
        .snoop_req_i     (snoop_req),
        .snoop_resp_o    (snoop_resp[g])
      );
    end
  endgenerate

  // Round-robin coherence bus arbiter
  mesi_arbiter #(
    .NUM_CORES(NUM_CORES),
    .CORE_ID_W(CORE_ID_W)
  ) u_arbiter (
    .clk           (clk),
    .rst_n         (rst_n),
    .req_i         (arb_req_vec),
    .done_i        (bus_done),
    .grant_o       (bus_grant),
    .grant_id_o    (grant_id),
    .grant_valid_o (grant_valid)
  );

  // Snooping coherence bus controller
  mesi_bus_ctrl u_bus_ctrl (
    .clk              (clk),
    .rst_n            (rst_n),
    .grant_valid_i    (grant_valid),
    .grant_id_i       (grant_id),
    .bus_req_i        (bus_req),
    .snoop_resp_i     (snoop_resp),
    .snoop_req_o      (snoop_req),
    .bus_done_o       (bus_done),
    .bus_rdata_o      (bus_rdata),
    .bus_shared_o     (bus_shared),
    .mem_req_valid_o  (mem_req_valid),
    .mem_req_we_o     (mem_req_we),
    .mem_req_addr_o   (mem_req_addr),
    .mem_req_wdata_o  (mem_req_wdata),
    .mem_resp_valid_i (mem_resp_valid),
    .mem_resp_rdata_i (mem_resp_rdata)
  );

  // Shared L2 / backing memory
  shared_mem #(
    .LINES   (MEM_LINES),
    .LATENCY (MEM_LATENCY)
  ) u_shared_mem (
    .clk          (clk),
    .rst_n        (rst_n),
    .req_valid_i  (mem_req_valid),
    .req_we_i     (mem_req_we),
    .req_addr_i   (mem_req_addr),
    .req_wdata_i  (mem_req_wdata),
    .resp_valid_o (mem_resp_valid),
    .resp_rdata_o (mem_resp_rdata)
  );

endmodule
