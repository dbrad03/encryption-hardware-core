// poly1305_modmul.sv
// Feed-forward pipelined modular multiplier: c = (a · b) mod (2^130 − 5).
//
// Throughput engine for the rᴺ-parallel Poly1305 (see poly1305_mac.sv): fully
// pipelined, initiation interval = 1 (accepts a new operand pair every cycle),
// fixed latency LAT cycles.  Operands and result are 130-bit, represented as
// 5 × 26-bit limbs internally.
//
// Math:
//   a·b = Σ_{k=0..8} cs[k]·2^(26k),  cs[k] = Σ_{i+j=k} a_i·b_j  (≤ 5·2^52 < 2^55)
//   2^(26k) ≡ 5·2^(26(k−5)) (mod 2^130−5) for k≥5, so the high columns fold ×5:
//     fc[m] = cs[m] + 5·cs[m+5]      (m=0..4, cs[9]=0)
//   then a carry-normalise to five 26-bit limbs with a final ×5 fold of the
//   overflow above 2^130.
//
// The result is reduced to < 2^130 (lazy — it may not be the canonical < p).
// That is fine as a multiply input; the caller performs one canonical reduction
// (conditional subtract of p) before the final (h + s) mod 2^128.
//
// NOTE: this first cut keeps the carry-normalise as one combinational stage for
// clarity/correctness; it is split for timing once verified.
`default_nettype none

module poly1305_modmul #(
    parameter int LW = 26
) (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          in_valid,
    input  wire [129:0]  a,
    input  wire [129:0]  b,
    output logic         out_valid,
    output logic [129:0] c
);
    localparam int PW = 2*LW;       // product width (52)
    localparam int CW = PW + 3;     // column-sum width (≤5 products, +3 → 55)
    localparam int FW = 64;         // fold / carry accumulator width

    // -----------------------------------------------------------------------
    // Limb views of the inputs (constant slices → Icarus-safe)
    // -----------------------------------------------------------------------
    wire [LW-1:0] al [5];
    wire [LW-1:0] bl [5];
    genvar gi;
    generate
        for (gi = 0; gi < 5; gi++) begin : gen_limbs
            assign al[gi] = a[gi*LW +: LW];
            assign bl[gi] = b[gi*LW +: LW];
        end
    endgenerate

    // -----------------------------------------------------------------------
    // Stage 0 — register inputs
    // -----------------------------------------------------------------------
    logic [LW-1:0] al0 [5], bl0 [5];
    logic          v0;

    // -----------------------------------------------------------------------
    // Stage 1 — 25 limb products
    // -----------------------------------------------------------------------
    logic [PW-1:0] p1 [5][5];
    logic          v1;

    // -----------------------------------------------------------------------
    // Stage 2 — column sums cs[0..8]
    // -----------------------------------------------------------------------
    logic [CW-1:0] cs2 [9];
    logic [CW-1:0] cs_tmp [9];   // blocking accumulator (combinational, per cycle)
    logic          v2;

    // -----------------------------------------------------------------------
    // Stage 3 — high-column fold ×5  → fc[0..4]
    // -----------------------------------------------------------------------
    logic [FW-1:0] fc3 [5];
    logic          v3;

    // -----------------------------------------------------------------------
    // Stage 4 — carry-normalise + final ×5 fold  → c
    // -----------------------------------------------------------------------
    // Carry-normalise five (possibly wide) limbs to 26-bit limbs, folding the
    // overflow above 2^130 back in as ×5 (2^130 ≡ 5).  The fold can itself
    // overflow, so three sweeps are needed to guarantee a result < 2^130:
    //   sweep 1 normalises fc; sweeps 2–3 fold the (shrinking) top carry ×5.
    function automatic [129:0] norm_fold(input logic [FW-1:0] f0, f1, f2, f3, f4);
        logic [FW-1:0] t, cy, top;
        logic [LW-1:0] l0, l1, l2, l3, l4;
        integer pass;
        // sweep 1: normalise the wide columns
        t = f0;       l0 = t[LW-1:0]; cy = t >> LW;
        t = f1 + cy;  l1 = t[LW-1:0]; cy = t >> LW;
        t = f2 + cy;  l2 = t[LW-1:0]; cy = t >> LW;
        t = f3 + cy;  l3 = t[LW-1:0]; cy = t >> LW;
        t = f4 + cy;  l4 = t[LW-1:0]; top = t >> LW;
        // sweeps 2–3: fold top·5 into limb 0 and re-propagate
        for (pass = 0; pass < 2; pass++) begin
            t = FW'(l0) + top + (top << 2);  l0 = t[LW-1:0]; cy = t >> LW;
            t = FW'(l1) + cy;                l1 = t[LW-1:0]; cy = t >> LW;
            t = FW'(l2) + cy;                l2 = t[LW-1:0]; cy = t >> LW;
            t = FW'(l3) + cy;                l3 = t[LW-1:0]; cy = t >> LW;
            t = FW'(l4) + cy;                l4 = t[LW-1:0]; top = t >> LW;
        end
        return {l4, l3, l2, l1, l0};
    endfunction

    integer i, j, k;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            v0 <= 1'b0; v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; out_valid <= 1'b0;
            c  <= '0;
        end else begin
            // Stage 0: register operands
            v0 <= in_valid;
            for (i = 0; i < 5; i++) begin
                al0[i] <= al[i];
                bl0[i] <= bl[i];
            end

            // Stage 1: products
            v1 <= v0;
            for (i = 0; i < 5; i++)
                for (j = 0; j < 5; j++)
                    p1[i][j] <= al0[i] * bl0[j];

            // Stage 2: column sums (i+j == k).  Accumulate combinationally into
            // a blocking temp, then register — a non-blocking accumulate in the
            // loop would not sum (each <= reads the stale value).
            v2 <= v1;
            for (k = 0; k < 9; k++) cs_tmp[k] = '0;
            for (i = 0; i < 5; i++)
                for (j = 0; j < 5; j++)
                    cs_tmp[i+j] = cs_tmp[i+j] + CW'(p1[i][j]);
            for (k = 0; k < 9; k++) cs2[k] <= cs_tmp[k];

            // Stage 3: fold high columns ×5 (5·x = x + x<<2)
            v3 <= v2;
            for (k = 0; k < 5; k++) begin
                if (k < 4)
                    fc3[k] <= FW'(cs2[k]) + FW'(cs2[k+5]) + (FW'(cs2[k+5]) << 2);
                else
                    fc3[k] <= FW'(cs2[k]);
            end

            // Stage 4: normalise + final fold
            out_valid <= v3;
            c <= norm_fold(fc3[0], fc3[1], fc3[2], fc3[3], fc3[4]);
        end
    end

endmodule
`default_nettype wire
