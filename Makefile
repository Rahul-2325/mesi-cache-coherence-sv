# ============================================================================
# Makefile for MESI 4-Core L1D Cache Coherence RTL & Verification
# ============================================================================
VERILATOR ?= verilator
BUILD_DIR := obj_dir
SIM_BIN   := $(BUILD_DIR)/Vtb_top

RTL_SRCS := \
	rtl/mesi_pkg.sv \
	rtl/mesi_arbiter.sv \
	rtl/shared_mem.sv \
	rtl/l1_dcache.sv \
	rtl/mesi_bus_ctrl.sv \
	rtl/mesi_cache_cluster.sv

TB_SRCS := \
	tb/mesi_assertions.sv \
	tb/mesi_tb_pkg.sv \
	tb/tb_top.sv

TEST     ?= all
SEED     ?= 20261231
NUM_TXNS ?= 500
TRACE    ?= 0

VFLAGS := --binary --timing --assert --timescale 1ns/1ps -Wall -Wno-DECLFILENAME -Wno-TIMESCALEMOD -Wno-SYNCASYNCNET --top-module tb_top
ifeq ($(TRACE),1)
VFLAGS += --trace
RUN_TRACE := +TRACE
else
RUN_TRACE :=
endif

.PHONY: all lint build sim regress clean

all: lint sim

lint:
	$(VERILATOR) --lint-only -Wall --top-module mesi_cache_cluster $(RTL_SRCS)

build: $(SIM_BIN)

$(SIM_BIN): $(RTL_SRCS) $(TB_SRCS)
	$(VERILATOR) $(VFLAGS) -Mdir $(BUILD_DIR) $(RTL_SRCS) $(TB_SRCS)

sim: $(SIM_BIN)
	./$(SIM_BIN) +TEST=$(TEST) +SEED=$(SEED) +NUM_TXNS=$(NUM_TXNS) $(RUN_TRACE)

regress: $(SIM_BIN)
	@bash scripts/run_regression.sh $(SIM_BIN)

clean:
	rm -rf $(BUILD_DIR) dump.vcd logs
