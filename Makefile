# =============================================================================
# AXI4 Progressive Design — Project Makefile
# =============================================================================
VERILATOR ?= verilator
PYTHON    ?= python3
LINT_FLAGS := --lint-only -Wall

.PHONY: help lint lint-p1 lint-p2 lint-p3 lint-wr lint-rd lint-top sync-html clean

help:
	@echo "AXI4 Progressive Design — Available Targets:"
	@echo "  make lint       - Run Verilator -Wall strict lint across all Master targets"
	@echo "  make lint-wr    - Lint standalone AXI4 Write Core Engine (axi4_wr_core)"
	@echo "  make lint-rd    - Lint standalone AXI4 Read Core Engine  (axi4_rd_core)"
	@echo "  make lint-top   - Lint 4-Stage Full IP Top (ENABLE_SKID_SLICE=1 and 0)"
	@echo "  make lint-p1    - Lint Phase 1 Master baseline (OSD=1)"
	@echo "  make lint-p2    - Lint Phase 2 Master (Sequential OSD=N)"
	@echo "  make lint-p3    - Lint Phase 3 Master Core (wr_core + rd_core)"
	@echo "  make sync-html  - Re-sync edited RTL files into docs/01_axi_master_arch.html"
	@echo "  make clean      - Remove simulation/build artifacts"

lint: lint-p1 lint-p2 lint-p3 lint-wr lint-rd lint-top
	@echo "[PASS] All AXI4 Master targets (Frontend + Write Core + Read Core + Skid Stage + Top & P1-P3) passed Verilator -Wall with 0 warnings!"

lint-p1:
	$(VERILATOR) $(LINT_FLAGS) -f filelist/master_p1.f --top-module axi4_master_p1

lint-p2:
	$(VERILATOR) $(LINT_FLAGS) -f filelist/master_p2.f --top-module axi4_master_p2_osd

lint-p3:
	$(VERILATOR) $(LINT_FLAGS) -f filelist/master_p3.f --top-module axi4_master_p3_ooo

lint-wr:
	$(VERILATOR) $(LINT_FLAGS) rtl/common/axi_fwft_fifo.sv rtl/master/axi_wr_scoreboard.sv rtl/master/axi4_wr_core.sv --top-module axi4_wr_core

lint-rd:
	$(VERILATOR) $(LINT_FLAGS) rtl/common/axi_fwft_fifo.sv rtl/master/axi_read_rob.sv rtl/master/axi4_rd_core.sv --top-module axi4_rd_core

lint-top:
	$(VERILATOR) $(LINT_FLAGS) -f filelist/master_top.f --top-module axi4_master_top
	$(VERILATOR) $(LINT_FLAGS) -GENABLE_SKID_SLICE=0 -f filelist/master_top.f --top-module axi4_master_top

sync-html:
	$(PYTHON) scripts/sync_html_rtl.py

clean:
	rm -rf obj_dir build *.vcd *.fst
