// ============================================================================
// File: mesi_pkg.sv
// Description: Common parameters, MESI state enums, bus commands, and packed
//              transaction structs for the parameterized multi-core L1D cache
//              coherence cluster.
// ============================================================================
package mesi_pkg;

  parameter int NUM_CORES      = 4;
  parameter int CORE_ID_W      = (NUM_CORES > 1) ? $clog2(NUM_CORES) : 1;

  parameter int ADDR_WIDTH     = 32;
  parameter int DATA_WIDTH     = 32;
  parameter int WORDS_PER_LINE = 4;
  parameter int LINE_BITS      = DATA_WIDTH * WORDS_PER_LINE; // 128 bits (16 B)

  parameter int NUM_SETS       = 16;
  parameter int NUM_WAYS       = 2;

  parameter int BYTE_OFFSET    = 2; // 4 bytes per word
  parameter int WORD_OFFSET    = $clog2(WORDS_PER_LINE); // 2 bits
  parameter int LINE_OFFSET    = BYTE_OFFSET + WORD_OFFSET; // 4 bits
  parameter int INDEX_BITS     = $clog2(NUM_SETS); // 4 bits
  parameter int TAG_BITS       = ADDR_WIDTH - INDEX_BITS - LINE_OFFSET; // 24 bits

  parameter int MEM_LINES      = 1024; // 16 KB shared backing memory
  parameter int MEM_LATENCY    = 2;

  typedef enum logic [1:0] {
    MESI_I = 2'b00, // Invalid
    MESI_S = 2'b01, // Shared (clean, may exist in other caches)
    MESI_E = 2'b10, // Exclusive (clean, only copy)
    MESI_M = 2'b11  // Modified (dirty, only copy)
  } mesi_state_e;

  typedef enum logic {
    CPU_READ  = 1'b0,
    CPU_WRITE = 1'b1
  } cpu_op_e;

  typedef enum logic [2:0] {
    BUS_NONE = 3'd0,
    BUS_RD   = 3'd1, // Read miss (shared/exclusive fetch)
    BUS_RDX  = 3'd2, // Read for ownership (write miss, invalidates sharers)
    BUS_UPGR = 3'd3, // Upgrade S -> M (invalidates sharers, no data fetch)
    BUS_WB   = 3'd4  // Dirty eviction write-back to shared memory
  } bus_cmd_e;

  typedef struct packed {
    logic                  valid;
    cpu_op_e               op;
    logic [ADDR_WIDTH-1:0] addr;
    logic [DATA_WIDTH-1:0] wdata;
    logic [3:0]            wstrb;
  } cpu_req_t;

  typedef struct packed {
    logic                  valid;
    logic [DATA_WIDTH-1:0] rdata;
    logic                  hit;
  } cpu_resp_t;

  typedef struct packed {
    logic                  valid;
    bus_cmd_e              cmd;
    logic [ADDR_WIDTH-1:0] addr;
    logic [LINE_BITS-1:0]  wdata;
  } bus_req_t;

  typedef struct packed {
    logic                  valid;
    logic [CORE_ID_W-1:0]  master_id;
    bus_cmd_e              cmd;
    logic [ADDR_WIDTH-1:0] addr;
  } snoop_req_t;

  typedef struct packed {
    logic                 hit;
    logic                 dirty;
    logic [LINE_BITS-1:0] data;
  } snoop_resp_t;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [TAG_BITS-1:0] get_tag(input logic [ADDR_WIDTH-1:0] addr);
    return addr[ADDR_WIDTH-1 -: TAG_BITS];
  endfunction

  function automatic logic [INDEX_BITS-1:0] get_index(input logic [ADDR_WIDTH-1:0] addr);
    return addr[LINE_OFFSET +: INDEX_BITS];
  endfunction

  function automatic logic [WORD_OFFSET-1:0] get_word_offset(input logic [ADDR_WIDTH-1:0] addr);
    return addr[BYTE_OFFSET +: WORD_OFFSET];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic [ADDR_WIDTH-1:0] make_line_addr(
    input logic [TAG_BITS-1:0]   tag,
    input logic [INDEX_BITS-1:0] idx
  );
    return {tag, idx, {LINE_OFFSET{1'b0}}};
  endfunction

  function automatic logic [LINE_BITS-1:0] apply_word_write(
    input logic [LINE_BITS-1:0]   line_in,
    input logic [WORD_OFFSET-1:0] woff,
    input logic [DATA_WIDTH-1:0]  wdata,
    input logic [3:0]             wstrb
  );
    logic [LINE_BITS-1:0] line_out;
    logic [DATA_WIDTH-1:0] cur_word;
    logic [DATA_WIDTH-1:0] new_word;
    line_out = line_in;
    cur_word = line_in[woff * DATA_WIDTH +: DATA_WIDTH];
    for (int b = 0; b < 4; b++) begin
      new_word[b*8 +: 8] = wstrb[b] ? wdata[b*8 +: 8] : cur_word[b*8 +: 8];
    end
    line_out[woff * DATA_WIDTH +: DATA_WIDTH] = new_word;
    return line_out;
  endfunction

endpackage
