# xchacha20_poly1305.xdc
# Timing constraints for the XChaCha20-Poly1305 AEAD, out-of-context (OOC)
# synthesis + implementation.
#
# Target: Digilent Zybo Z7-20 — Zynq-7020, xc7z020clg400-1.
# Single clock domain: the AXI-Lite wrapper's s_axi_aclk also drives the AEAD
# core's clk (the wrapper passes it straight through), so one 150 MHz constraint
# covers the whole design.
#
# NOTE: this is an OOC constraint set (no physical pin / IOSTANDARD assignments).
# In a real Zybo design the fabric clock comes from the PS (FCLK_CLK0 programmed
# to 150 MHz); package-pin and I/O constraints belong to the later block-design
# bring-up, not here.

# ---------------------------------------------------------------------------
# Primary clock — 150 MHz (6.667 ns period)
# ---------------------------------------------------------------------------
create_clock -name clk_fast -period 6.667 [get_ports s_axi_aclk]

# ---------------------------------------------------------------------------
# Conservative I/O timing budget (nominal for OOC analysis).
# The headline result is the worst register-to-register (intra-clock) path;
# these I/O delays keep the timing report complete without dominating it. Real
# interface delays come from the eventual AXI-DMA / PS integration.
# ---------------------------------------------------------------------------
set_input_delay  -clock clk_fast 2.000 [filter [all_inputs]  {NAME !~ "*aclk*"}]
set_output_delay -clock clk_fast 2.000 [all_outputs]
