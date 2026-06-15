// poly1305_mac.sv
// RFC 7539 §2.5 — Poly1305 one-time authenticator.
//
// Algorithm:
//   r   = pre-clamped 128-bit key  (caller applies RFC 7539 §2.5.1 mask)
//   s   = 128-bit finalization addend
//   h   = 0                         (130-bit accumulator)
//   for each 16-byte message block b:
//     h = (h + b_padded) * r  mod (2^130 - 5)
//   tag = (h + s) mod 2^128         (low 128 bits)
//
// b_padded: for a full 16-byte block, bit 128 is set.  For a partial last
//   block of N bytes (N = $countones(tkeep)), bit 8·N is set.
//   tkeep == tstrb for this design (no position bytes).
//
// Internal representation — 5 limbs of 26 bits:
//   value = L[0] + L[1]·2^26 + L[2]·2^52 + L[3]·2^78 + L[4]·2^104
//   Each partial product is ≤ (2^26)² = 2^52; at most five products
//   accumulate per column → max 5·2^52 < 2^55, well within 64 bits.
//
// ── Timing: carry propagation is SEQUENTIAL (one limb per cycle) ─────────────
// The block-add (h + b) and the mod-(2^130−5) reduction are multi-limb carry
// propagations.  Doing a full 130-bit carry chain combinationally in one cycle
// is a ~26 ns path (it caps the design at ~38 MHz — see docs/IMPLEMENTATION.md).
// Instead each carry sweep walks one 26-bit limb per cycle, so no cycle holds
// more than a single ~56-bit add.  The arithmetic is bit-identical to the
// earlier single-cycle version (a carry-propagate add split across cycles with a
// registered carry yields the same sum); only the latency changes.
//
// The h×r multiply is likewise split: each row registers its 5 products (DSP
// output register) one cycle, then accumulates them the next, so a DSP multiply
// and a 64-bit fabric add never share a cycle.
//
// Per-block latency:
//   1 (accept) + 10 (LADD+LFOLD) + 10 (ABSORB MUL/ADD) + 11 (REDUCE) ≈ 32 cycles.
// The AEAD top sees this only as later tready/tag_valid (AXI-Stream handshake),
// so no top-level change is needed.
//
// tready is asserted in IDLE and deasserted as soon as a beat is accepted.
// Combinational logic uses module-level wires (Icarus-compatible style).
`default_nettype none

module poly1305_mac (
    input  wire         clk,
    input  wire         rst_n,

    // Key material — hold stable until tag_valid pulses
    input  wire [127:0] r,           // pre-clamped Poly1305 r
    input  wire [127:0] s,           // Poly1305 s

    // AXI4-Stream message input (128-bit beats, matches keystream output format)
    // tkeep == tstrb (no position bytes); encodes valid bytes on the final beat.
    // All non-final beats must have tkeep = 16'hFFFF.
    input  wire [127:0] s_axis_tdata,
    input  wire  [15:0] s_axis_tkeep,
    input  wire         s_axis_tvalid,
    input  wire         s_axis_tlast,
    output logic         s_axis_tready,

    // Output
    output logic [127:0] tag,
    output logic         tag_valid    // one-cycle pulse
);

    // -----------------------------------------------------------------------
    // Types
    // -----------------------------------------------------------------------
    localparam int LW = 26;   // limb width
    localparam int IW = 64;   // partial-product / carry accumulator width

    // FSM.  LADD/LFOLD implement h += padded_block; R0SWEEP/R0FOLD/R1SWEEP
    // implement the mod-(2^130−5) reduction after the h×r multiply.
    typedef enum logic [3:0] {
        IDLE, LADD, LFOLD, ABSMUL, ABSADD, R0SWEEP, R0FOLD, R1SWEEP, FINALIZE, DONE
    } fsm_e;
    fsm_e fsm;

    // -----------------------------------------------------------------------
    // Registers
    // -----------------------------------------------------------------------
    logic [LW-1:0]  h   [5];   // 130-bit accumulator as five 26-bit limbs
    logic [LW-1:0]  rl  [5];   // latched r limbs
    logic [LW+2:0]  r5l [5];   // latched 5·r limbs  (max 5·2^26 < 2^29)
    logic [127:0]   s_latch;
    logic [127:0]   data_latch;
    logic [15:0]    keep_latch;
    logic           last_latch;
    logic [IW-1:0]  prod [5];  // per-column partial-product sums
    logic [IW-1:0]  pm   [5];  // registered products for the current ABSORB row
    logic [2:0]     step;      // ABSORB row counter (0..4)
    logic [2:0]     li;        // limb index for sequential carry sweeps (0..4)
    logic [IW-1:0]  cy;        // running carry between limbs in a sweep

    // Combinational sweep temporary (used within a single cycle).
    logic [IW-1:0]  swp;

    // -----------------------------------------------------------------------
    // Combinational: block padding → blk[129:0]
    // -----------------------------------------------------------------------
    // Count of valid bytes: highest set bit in keep_latch plus one.
    logic [4:0] blen;
    always_comb begin
        blen = 5'd0;
        for (int i = 0; i < 16; i++)
            if (keep_latch[i]) blen = 5'(i + 1);
    end

    // 130-bit padded block from latched data/keep/last.
    // For a partial last block of N bytes: include bytes 0..N-1, zero bytes
    // N..15, and set the hi-bit at position 8·N (RFC 7539 §2.5 append-1 rule).
    // For a full block (blen==16) or non-last beat: include all 16 bytes and
    // set bit 128.  All bit indices in the hi-bit case are constants (via
    // explicit case statement) to avoid Icarus variable-LHS-select issues.
    logic [129:0] blk;
    always_comb begin
        // Start from the full data word; zero upper bytes if last+partial.
        blk = {2'b00, data_latch};
        if (last_latch && blen < 5'd16) begin
            for (int b = 0; b < 16; b++)
                if (b >= int'(blen)) blk[b*8 +: 8] = 8'h00;
            // Set hi-bit at position 8·blen using constant indices.
            case (blen)
                5'd0:  blk[  0] = 1'b1;
                5'd1:  blk[  8] = 1'b1;
                5'd2:  blk[ 16] = 1'b1;
                5'd3:  blk[ 24] = 1'b1;
                5'd4:  blk[ 32] = 1'b1;
                5'd5:  blk[ 40] = 1'b1;
                5'd6:  blk[ 48] = 1'b1;
                5'd7:  blk[ 56] = 1'b1;
                5'd8:  blk[ 64] = 1'b1;
                5'd9:  blk[ 72] = 1'b1;
                5'd10: blk[ 80] = 1'b1;
                5'd11: blk[ 88] = 1'b1;
                5'd12: blk[ 96] = 1'b1;
                5'd13: blk[104] = 1'b1;
                5'd14: blk[112] = 1'b1;
                default: blk[120] = 1'b1;  // blen == 15
            endcase
        end else begin
            blk[128] = 1'b1;   // full block or non-last beat: bit 128
        end
    end

    // Per-limb view of the padded block (constant bases → Icarus-safe).
    wire [LW-1:0] blk_l [5];
    genvar gb;
    generate
        for (gb = 0; gb < 5; gb++) begin : gen_blk_limb
            assign blk_l[gb] = blk[gb*LW +: LW];
        end
    endgenerate

    // -----------------------------------------------------------------------
    // Combinational: ABSORB product terms — one row of h×r per cycle.
    // Fully unrolled 5×5 product table, muxed by step; wrapping terms (col ≥ 5)
    // use 5·r instead of r.  These are the *products only* (no accumulate); they
    // are registered into pm[] (DSP output register) so the multiply and the
    // 64-bit accumulate never share a clock cycle — that combined path was the
    // ~14.5 ns critical path after the reduction was pipelined.
    // -----------------------------------------------------------------------
    logic [IW-1:0] pt [5];   // product terms for this step

    always_comb begin
        for (int i = 0; i < 5; i++) pt[i] = '0;
        case (step)
            3'd0: begin  // row h[0]
                pt[0] = IW'(h[0]) * IW'(rl[0]);
                pt[1] = IW'(h[0]) * IW'(rl[1]);
                pt[2] = IW'(h[0]) * IW'(rl[2]);
                pt[3] = IW'(h[0]) * IW'(rl[3]);
                pt[4] = IW'(h[0]) * IW'(rl[4]);
            end
            3'd1: begin  // row h[1]  (j=4 wraps: col=5 → 0, use 5·r[4])
                pt[0] = IW'(h[1]) * IW'(r5l[4]);
                pt[1] = IW'(h[1]) * IW'(rl[0]);
                pt[2] = IW'(h[1]) * IW'(rl[1]);
                pt[3] = IW'(h[1]) * IW'(rl[2]);
                pt[4] = IW'(h[1]) * IW'(rl[3]);
            end
            3'd2: begin  // row h[2]  (j≥3 wraps)
                pt[0] = IW'(h[2]) * IW'(r5l[3]);
                pt[1] = IW'(h[2]) * IW'(r5l[4]);
                pt[2] = IW'(h[2]) * IW'(rl[0]);
                pt[3] = IW'(h[2]) * IW'(rl[1]);
                pt[4] = IW'(h[2]) * IW'(rl[2]);
            end
            3'd3: begin  // row h[3]  (j≥2 wraps)
                pt[0] = IW'(h[3]) * IW'(r5l[2]);
                pt[1] = IW'(h[3]) * IW'(r5l[3]);
                pt[2] = IW'(h[3]) * IW'(r5l[4]);
                pt[3] = IW'(h[3]) * IW'(rl[0]);
                pt[4] = IW'(h[3]) * IW'(rl[1]);
            end
            3'd4: begin  // row h[4]  (j≥1 wraps)
                pt[0] = IW'(h[4]) * IW'(r5l[1]);
                pt[1] = IW'(h[4]) * IW'(r5l[2]);
                pt[2] = IW'(h[4]) * IW'(r5l[3]);
                pt[3] = IW'(h[4]) * IW'(r5l[4]);
                pt[4] = IW'(h[4]) * IW'(rl[0]);
            end
            default: ; // no-op
        endcase
    end

    // -----------------------------------------------------------------------
    // Combinational: FINALIZE — (h + s) mod 2^128
    // h[4][25:24] are bits 128–129 of the accumulator; they are discarded
    // by the mod-2^128 truncation in the specification.
    // -----------------------------------------------------------------------
    logic [127:0] fin_h128;
    logic [128:0] fin_hps;
    assign fin_h128 = {h[4][23:0], h[3][25:0], h[2][25:0], h[1][25:0], h[0][25:0]};
    assign fin_hps  = {1'b0, fin_h128} + {1'b0, s_latch};

    // -----------------------------------------------------------------------
    // FSM
    // -----------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fsm           <= IDLE;
            tag_valid     <= 1'b0;
            s_axis_tready <= 1'b0;
            step          <= '0;
            li            <= '0;
            cy            <= '0;
            tag           <= '0;
            s_latch       <= '0;
            data_latch    <= '0;
            keep_latch    <= '0;
            last_latch    <= '0;
            for (int i = 0; i < 5; i++) begin
                h[i]    <= '0;
                rl[i]   <= '0;
                r5l[i]  <= '0;
                prod[i] <= '0;
                pm[i]   <= '0;
            end
        end else begin
            tag_valid <= 1'b0;

            case (fsm)

                // ---- IDLE -----------------------------------------------
                // Assert tready.  On the accepted beat, latch block data and
                // key material; pre-compute 5·r for the reduction fold.
                IDLE: begin
                    s_axis_tready <= 1'b1;
                    if (s_axis_tvalid) begin
                        s_axis_tready <= 1'b0;
                        data_latch    <= s_axis_tdata;
                        keep_latch    <= s_axis_tkeep;
                        last_latch    <= s_axis_tlast;
                        s_latch       <= s;
                        rl[0] <= r[  25:  0];  rl[1] <= r[  51: 26];
                        rl[2] <= r[  77: 52];  rl[3] <= r[ 103: 78];
                        rl[4] <= r[ 127:104];  // r limb 4 = r[127:104] (24 bits)
                        // 5·r synthesises as shift-add: 5·x = x + (x<<2)
                        r5l[0] <= (LW+3)'(5) * r[  25:  0];
                        r5l[1] <= (LW+3)'(5) * r[  51: 26];
                        r5l[2] <= (LW+3)'(5) * r[  77: 52];
                        r5l[3] <= (LW+3)'(5) * r[ 103: 78];
                        r5l[4] <= (LW+3)'(5) * r[ 127:104];
                        li     <= '0;
                        cy     <= '0;
                        fsm    <= LADD;
                    end
                end

                // ---- LADD -----------------------------------------------
                // Sequential h + padded_block: one limb/cycle.
                //   swp = h[li] + blk_limb[li] + carry
                // After limb 4, `cy` holds the overflow above 2^130.
                LADD: begin
                    swp   = IW'(h[li]) + IW'(blk_l[li]) + cy;
                    h[li] <= swp[LW-1:0];
                    cy    <= swp >> LW;
                    if (li == 3'd4) begin
                        li  <= '0;
                        fsm <= LFOLD;
                    end else begin
                        li <= li + 3'd1;
                    end
                end

                // ---- LFOLD ----------------------------------------------
                // Fold the overflow (2^130 ≡ 5) into limb 0, then propagate the
                // resulting carry forward one limb/cycle.
                LFOLD: begin
                    if (li == 3'd0)
                        swp = IW'(h[0]) + cy + (cy << 2);   // + 5·overflow
                    else
                        swp = IW'(h[li]) + cy;
                    h[li] <= swp[LW-1:0];
                    cy    <= swp >> LW;
                    if (li == 3'd4) begin
                        // h now holds (h_prev + block) mod p; start the multiply.
                        for (int i = 0; i < 5; i++) prod[i] <= '0;
                        step <= '0;
                        li   <= '0;
                        cy   <= '0;
                        fsm  <= ABSMUL;
                    end else begin
                        li <= li + 3'd1;
                    end
                end

                // ---- ABSMUL ---------------------------------------------
                // Schoolbook h×r, row `step`: register the 5 products (DSP
                // output register).  Multiply only — no accumulate this cycle.
                ABSMUL: begin
                    for (int i = 0; i < 5; i++) pm[i] <= pt[i];
                    fsm <= ABSADD;
                end

                // ---- ABSADD ---------------------------------------------
                // Accumulate row `step`'s registered products into prod[].
                // The 64-bit add is isolated from the multiply (separate cycle).
                ABSADD: begin
                    for (int i = 0; i < 5; i++) prod[i] <= prod[i] + pm[i];
                    if (step == 3'd4) begin
                        step <= '0;
                        li   <= '0;
                        cy   <= '0;
                        fsm  <= R0SWEEP;
                    end else begin
                        step <= step + 3'd1;
                        fsm  <= ABSMUL;
                    end
                end

                // ---- R0SWEEP --------------------------------------------
                // Reduction pass 0, carry sweep: normalize prod limbs one/cycle.
                //   swp = prod[li] + carry ; prod[li] = swp[25:0] ; carry = swp>>26
                // After limb 4, `cy` holds the overflow above 2^130.
                R0SWEEP: begin
                    swp      = prod[li] + cy;
                    prod[li] <= IW'(swp[LW-1:0]);
                    cy       <= swp >> LW;
                    if (li == 3'd4) begin
                        li  <= '0;
                        fsm <= R0FOLD;
                    end else begin
                        li <= li + 3'd1;
                    end
                end

                // ---- R0FOLD ---------------------------------------------
                // Fold the overflow ×5 into limb 0 (kept full-width; the next
                // sweep re-normalizes).  2^130 ≡ 5 (mod 2^130−5).
                R0FOLD: begin
                    prod[0] <= prod[0] + cy + (cy << 2);
                    cy      <= '0;
                    li      <= '0;
                    fsm     <= R1SWEEP;
                end

                // ---- R1SWEEP --------------------------------------------
                // Reduction pass 1, final carry sweep → h limbs.
                R1SWEEP: begin
                    swp   = prod[li] + cy;
                    h[li] <= swp[LW-1:0];
                    cy    <= swp >> LW;
                    if (li == 3'd4) begin
                        li <= '0;
                        cy <= '0;
                        if (last_latch)
                            fsm <= FINALIZE;
                        else begin
                            // More blocks to follow; re-enter IDLE to accept the
                            // next beat.  h[] is preserved, r/s_latch intact.
                            s_axis_tready <= 1'b1;
                            fsm           <= IDLE;
                        end
                    end else begin
                        li <= li + 3'd1;
                    end
                end

                // ---- FINALIZE -------------------------------------------
                FINALIZE: begin
                    tag <= fin_hps[127:0];
                    fsm <= DONE;
                end

                // ---- DONE -----------------------------------------------
                DONE: begin
                    tag_valid <= 1'b1;
                    for (int i = 0; i < 5; i++) h[i] <= '0;  // ready for next MAC
                    fsm <= IDLE;
                end

                default: fsm <= IDLE;
            endcase
        end
    end

endmodule
`default_nettype wire
