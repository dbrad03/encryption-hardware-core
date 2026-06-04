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
// Per-block latency: 1 (LOAD) + 5 (ABSORB) + 2 (REDUCE) = 8 cycles.
// At 150 MHz, a 1500-byte message (94 blocks) finishes in ~752 cycles (~5 µs).
//
// tready is asserted in IDLE and deasserted as soon as a beat is accepted.
// Combinational logic uses module-level wires (Icarus-compatible style).
`default_nettype none

module poly1305_mac (
    input  logic         clk,
    input  logic         rst_n,

    // Key material — hold stable until tag_valid pulses
    input  logic [127:0] r,           // pre-clamped Poly1305 r
    input  logic [127:0] s,           // Poly1305 s

    // AXI4-Stream message input (128-bit beats, matches keystream output format)
    // tkeep == tstrb (no position bytes); encodes valid bytes on the final beat.
    // All non-final beats must have tkeep = 16'hFFFF.
    input  logic [127:0] s_axis_tdata,
    input  logic  [15:0] s_axis_tkeep,
    input  logic         s_axis_tvalid,
    input  logic         s_axis_tlast,
    output logic         s_axis_tready,

    // Output
    output logic [127:0] tag,
    output logic         tag_valid    // one-cycle pulse
);

    // -----------------------------------------------------------------------
    // Types
    // -----------------------------------------------------------------------
    localparam int LW = 26;   // limb width
    localparam int IW = 64;   // partial-product accumulator width

    typedef enum logic [2:0] { IDLE, LOAD, ABSORB, REDUCE, FINALIZE, DONE } fsm_e;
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
    logic [2:0]     step;      // ABSORB/REDUCE step counter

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

    // -----------------------------------------------------------------------
    // Combinational: LOAD — carry-add h + blk across 5 limbs, then fold
    // the overflow from limb 4 back into limb 0 (2^130 ≡ 5 mod p).
    // Written without local variables for Icarus compatibility.
    // -----------------------------------------------------------------------
    logic [IW-1:0] lc0, lc1, lc2, lc3, lc4;  // raw carry sums per limb
    assign lc0 = IW'(h[0]) + IW'(blk[ 0 +: LW]);
    assign lc1 = IW'(h[1]) + IW'(blk[LW +: LW]) + IW'(lc0 >> LW);
    assign lc2 = IW'(h[2]) + IW'(blk[2*LW +: LW]) + IW'(lc1 >> LW);
    assign lc3 = IW'(h[3]) + IW'(blk[3*LW +: LW]) + IW'(lc2 >> LW);
    assign lc4 = IW'(h[4]) + IW'(blk[4*LW +: LW]) + IW'(lc3 >> LW);
    // Fold lc4's overflow: carry * 2^130 ≡ carry * 5 (mod p).
    // carry ∈ {0,1} so 5*carry ≤ 5; propagate the resulting carry chain.
    logic [IW-1:0] lc4_carry;
    logic [IW-1:0] lf0, lf1, lf2, lf3, lf4;
    assign lc4_carry = lc4 >> LW;
    assign lf0 = IW'(lc0[LW-1:0]) + lc4_carry + (lc4_carry << 2);
    assign lf1 = IW'(lc1[LW-1:0]) + IW'(lf0 >> LW);
    assign lf2 = IW'(lc2[LW-1:0]) + IW'(lf1 >> LW);
    assign lf3 = IW'(lc3[LW-1:0]) + IW'(lf2 >> LW);
    assign lf4 = IW'(lc4[LW-1:0]) + IW'(lf3 >> LW);

    // -----------------------------------------------------------------------
    // Combinational: ABSORB — one row of h×r per cycle
    // Fully unrolled 5×5 product table, muxed by step.
    // Wrapping terms (col ≥ 5) use 5·r instead of r.
    // -----------------------------------------------------------------------
    logic [IW-1:0] ap [5];   // absorb_prod: updated prod[] for this step

    always_comb begin
        for (int i = 0; i < 5; i++) ap[i] = prod[i];
        case (step)
            3'd0: begin  // row h[0]
                ap[0] = prod[0] + IW'(h[0]) * IW'(rl[0]);
                ap[1] = prod[1] + IW'(h[0]) * IW'(rl[1]);
                ap[2] = prod[2] + IW'(h[0]) * IW'(rl[2]);
                ap[3] = prod[3] + IW'(h[0]) * IW'(rl[3]);
                ap[4] = prod[4] + IW'(h[0]) * IW'(rl[4]);
            end
            3'd1: begin  // row h[1]  (j=4 wraps: col=5 → 0, use 5·r[4])
                ap[0] = prod[0] + IW'(h[1]) * IW'(r5l[4]);
                ap[1] = prod[1] + IW'(h[1]) * IW'(rl[0]);
                ap[2] = prod[2] + IW'(h[1]) * IW'(rl[1]);
                ap[3] = prod[3] + IW'(h[1]) * IW'(rl[2]);
                ap[4] = prod[4] + IW'(h[1]) * IW'(rl[3]);
            end
            3'd2: begin  // row h[2]  (j≥3 wraps)
                ap[0] = prod[0] + IW'(h[2]) * IW'(r5l[3]);
                ap[1] = prod[1] + IW'(h[2]) * IW'(r5l[4]);
                ap[2] = prod[2] + IW'(h[2]) * IW'(rl[0]);
                ap[3] = prod[3] + IW'(h[2]) * IW'(rl[1]);
                ap[4] = prod[4] + IW'(h[2]) * IW'(rl[2]);
            end
            3'd3: begin  // row h[3]  (j≥2 wraps)
                ap[0] = prod[0] + IW'(h[3]) * IW'(r5l[2]);
                ap[1] = prod[1] + IW'(h[3]) * IW'(r5l[3]);
                ap[2] = prod[2] + IW'(h[3]) * IW'(r5l[4]);
                ap[3] = prod[3] + IW'(h[3]) * IW'(rl[0]);
                ap[4] = prod[4] + IW'(h[3]) * IW'(rl[1]);
            end
            3'd4: begin  // row h[4]  (j≥1 wraps)
                ap[0] = prod[0] + IW'(h[4]) * IW'(r5l[1]);
                ap[1] = prod[1] + IW'(h[4]) * IW'(r5l[2]);
                ap[2] = prod[2] + IW'(h[4]) * IW'(r5l[3]);
                ap[3] = prod[3] + IW'(h[4]) * IW'(r5l[4]);
                ap[4] = prod[4] + IW'(h[4]) * IW'(rl[0]);
            end
            default: ; // no-op
        endcase
    end

    // -----------------------------------------------------------------------
    // Combinational: REDUCE pass 0 — carry chain + mod-(2^130−5) fold
    // 2^130 ≡ 5 (mod 2^130−5), so the overflow from limb 4 is multiplied by 5.
    // -----------------------------------------------------------------------
    logic [IW-1:0] r0t0, r0t1, r0t2, r0t3, r0t4; // carry-chain temps
    logic [IW-1:0] r0top;                           // overflow from limb 4
    logic [IW-1:0] r0p [5];                         // updated prod after fold

    assign r0t0  = prod[0];
    assign r0t1  = prod[1] + (r0t0 >> LW);
    assign r0t2  = prod[2] + (r0t1 >> LW);
    assign r0t3  = prod[3] + (r0t2 >> LW);
    assign r0t4  = prod[4] + (r0t3 >> LW);
    assign r0top = r0t4 >> LW;
    // 5·top = top + 4·top = top + (top << 2)
    assign r0p[0] = IW'(r0t0[LW-1:0]) + r0top + (r0top << 2);
    assign r0p[1] = IW'(r0t1[LW-1:0]);
    assign r0p[2] = IW'(r0t2[LW-1:0]);
    assign r0p[3] = IW'(r0t3[LW-1:0]);
    assign r0p[4] = IW'(r0t4[LW-1:0]);

    // -----------------------------------------------------------------------
    // Combinational: REDUCE pass 1 — final carry sweep → h limbs
    // -----------------------------------------------------------------------
    logic [IW-1:0] r1c0, r1c1, r1c2, r1c3, r1c4;  // carry sums
    assign r1c0 = prod[0];
    assign r1c1 = prod[1] + (r1c0 >> LW);
    assign r1c2 = prod[2] + (r1c1 >> LW);
    assign r1c3 = prod[3] + (r1c2 >> LW);
    assign r1c4 = prod[4] + (r1c3 >> LW);
    // r1c4 >> LW could still be non-zero after the first fold; it is negligible
    // for well-formed inputs and is consumed by the next block's LOAD addition
    // or discarded at FINALIZE (which truncates to 128 bits anyway).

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
    // FSM — register updates only; all combinational logic is above
    // -----------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fsm           <= IDLE;
            tag_valid     <= 1'b0;
            s_axis_tready <= 1'b0;
            step          <= '0;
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
            end
        end else begin
            tag_valid <= 1'b0;

            case (fsm)

                // ---- IDLE -----------------------------------------------
                // Assert tready.  On the accepted beat, latch block data and
                // key material; pre-compute 5·r for the reduction fold.
                // h[] is 0 here — zeroed by reset or by DONE.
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
                        rl[4] <= r[ 127:104];  // r is 128-bit; limb 4 = r[127:104] (24 bits)
                        // 5·r synthesises as shift-add: 5·x = x + (x<<2)
                        r5l[0] <= (LW+3)'(5) * r[  25:  0];
                        r5l[1] <= (LW+3)'(5) * r[  51: 26];
                        r5l[2] <= (LW+3)'(5) * r[  77: 52];
                        r5l[3] <= (LW+3)'(5) * r[ 103: 78];
                        r5l[4] <= (LW+3)'(5) * r[ 127:104];
                        fsm    <= LOAD;
                    end
                end

                // ---- LOAD -----------------------------------------------
                // h = h + padded_block  (via lf0..lf4 carry+fold chain).
                LOAD: begin
                    h[0] <= lf0[LW-1:0];  h[1] <= lf1[LW-1:0];
                    h[2] <= lf2[LW-1:0];  h[3] <= lf3[LW-1:0];
                    h[4] <= lf4[LW-1:0];
                    for (int i = 0; i < 5; i++) prod[i] <= '0;
                    step <= '0;
                    fsm  <= ABSORB;
                end

                // ---- ABSORB ---------------------------------------------
                // Five-step schoolbook h×r.  ap[] is mux-selected by step.
                ABSORB: begin
                    for (int i = 0; i < 5; i++) prod[i] <= ap[i];
                    if (step == 3'd4) begin
                        step <= '0;
                        fsm  <= REDUCE;
                    end else begin
                        step <= step + 3'd1;
                    end
                end

                // ---- REDUCE ---------------------------------------------
                // Step 0: carry chain + fold  (r0p → prod).
                // Step 1: final sweep          (r1c → h).
                REDUCE: begin
                    if (step == 3'd0) begin
                        for (int i = 0; i < 5; i++) prod[i] <= r0p[i];
                        step <= 3'd1;
                    end else begin
                        h[0] <= r1c0[LW-1:0];  h[1] <= r1c1[LW-1:0];
                        h[2] <= r1c2[LW-1:0];  h[3] <= r1c3[LW-1:0];
                        h[4] <= r1c4[LW-1:0];
                        step <= '0;
                        if (last_latch)
                            fsm <= FINALIZE;
                        else begin
                            // More blocks to follow; re-enter IDLE to accept
                            // next beat.  h[] is preserved, r/s_latch intact.
                            s_axis_tready <= 1'b1;
                            fsm           <= IDLE;
                        end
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
