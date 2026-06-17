// poly1305_modmul.sv
// Feed-forward pipelined modular multiplier: c = (a · b) mod (2^130 − 5).
//
// Throughput engine for the rᴺ-parallel Poly1305.  Initiation interval = 1
// (a new operand pair every cycle), fixed latency LAT.  130-bit operands/result,
// 5 × 26-bit limbs internally.
//
// Pipeline — every stage is ONE multiply, OR ≤2 *narrow* parallel adds (no stage
// mixes a multiply with an add, and no stage has a long carry chain):
//   s0  register operand limbs
//   s1  25 limb products  a_i·b_j               (multiply only)
//   s2a pairwise column-term adds               (parallel, 1 add)
//   s2b combine partials → 9 column sums cs[]   (≤2 adds)
//   s3a five_hi[m] = 5·cs[m+5]                   (1 add: x + x<<2)
//   s3b fold high columns: fc[m] = cs[m]+five_hi (1 add)  → 5 limbs, ≤2^59
//   norm[0..NI-1]  "split + parallel fold-add" carry-normalise (≤2 adds/stage):
//        new[m] = lo(L[m]) + ( m==0 ? 5·hi(L[4]) : hi(L[m-1]) )
//      where lo=bits[25:0], hi=bits above 26.  2^130 ≡ 5 folds hi(L[4]) into
//      limb 0.  Each stage moves every carry one limb; NI stages fully reduce.
//
// Result is < 2^130 (lazy — not necessarily < p); the caller canonicalises once
// before the final (h + s) mod 2^128.
`default_nettype none

module poly1305_modmul (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          in_valid,
    input  wire [129:0]  a,
    input  wire [129:0]  b,
    input  wire [129:0]  add_in,   // optional addend: result = (a·b + add_in) mod p
    output logic         out_valid,
    output logic [129:0] c
);
    localparam int LW = 26;
    localparam int NI = 9;            // normalise iterations (carries ripple 1 limb each)
    localparam int LAT = 8 + NI;      // total pipeline depth (s0 + 3 mult + 2 col + 2 fold + NI)
    localparam int NW = 60;           // normalise limb width

    // ---- operand limbs ----------------------------------------------------
    wire [LW-1:0] al [5];
    wire [LW-1:0] bl [5];
    genvar gi;
    generate
        for (gi = 0; gi < 5; gi++) begin : g_limb
            assign al[gi] = a[gi*LW +: LW];
            assign bl[gi] = b[gi*LW +: LW];
        end
    endgenerate

    // ---- pipeline registers ----------------------------------------------
    logic [LW-1:0] al0 [5], bl0 [5];          // s0
    // 26×26 limb product done as 4 single-DSP 13×13 sub-products + a pipelined
    // combine, so no DSP cascade spills a slow add into fabric:
    logic [25:0]   sll [5][5], slh [5][5], shl [5][5], shh [5][5]; // s1a sub-products
    logic [26:0]   smid [5][5];               // s1b: slh+shl
    logic [25:0]   shh1 [5][5], sll1 [5][5];  // s1b: carried forward
    logic [51:0]   p1 [5][5];                 // s1c: assembled products
    logic [55:0]   pa [9][3];                 // s2a: column partials (≤3 per col)
    logic [55:0]   cs [9];                    // s2b: column sums
    logic [55:0]   csl [5];                   // s3a: cs[0..4] passed forward
    logic [59:0]   fhi [4];                   // s3a: 5·cs[5..8]
    logic [NW-1:0] norm [NI+1][5];            // normalise pipeline
    logic [LAT-1:0] vsr;                      // valid shift register
    // addend aligned to the s3b fold stage (7 register stages from the input)
    (* shreg_extract = "no" *) logic [129:0]  add_dl [7];

    // limb split helpers
    function automatic [LW-1:0] lo(input logic [NW-1:0] x); return x[LW-1:0];          endfunction
    function automatic [NW-1:0] hi(input logic [NW-1:0] x); return x >> LW;            endfunction

    integer i, j;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            vsr <= '0;
        end else begin
            vsr <= {vsr[LAT-2:0], in_valid};

            // align the addend to the fold stage (s3b)
            add_dl[0] <= add_in;
            for (i = 1; i < 7; i++) add_dl[i] <= add_dl[i-1];

            // s0
            for (i = 0; i < 5; i++) begin al0[i] <= al[i]; bl0[i] <= bl[i]; end

            // s1a: 13×13 sub-products — one DSP each, multiply only
            for (i = 0; i < 5; i++)
                for (j = 0; j < 5; j++) begin
                    sll[i][j] <= al0[i][12:0]  * bl0[j][12:0];
                    slh[i][j] <= al0[i][12:0]  * bl0[j][25:13];
                    shl[i][j] <= al0[i][25:13] * bl0[j][12:0];
                    shh[i][j] <= al0[i][25:13] * bl0[j][25:13];
                end

            // s1b: middle term (1 add); carry hh/ll forward
            for (i = 0; i < 5; i++)
                for (j = 0; j < 5; j++) begin
                    smid[i][j] <= slh[i][j] + shl[i][j];
                    shh1[i][j] <= shh[i][j];
                    sll1[i][j] <= sll[i][j];
                end

            // s1c: assemble  a·b = hh·2^26 + mid·2^13 + ll  ({hh,ll} concat free, 1 add)
            for (i = 0; i < 5; i++)
                for (j = 0; j < 5; j++)
                    p1[i][j] <= {shh1[i][j], sll1[i][j]} + (52'(smid[i][j]) << 13);

            // s2a: pairwise column-term adds (each ≤1 add, all parallel)
            pa[0][0] <= p1[0][0];
            pa[1][0] <= p1[0][1] + p1[1][0];
            pa[2][0] <= p1[0][2] + p1[1][1];  pa[2][1] <= p1[2][0];
            pa[3][0] <= p1[0][3] + p1[1][2];  pa[3][1] <= p1[2][1] + p1[3][0];
            pa[4][0] <= p1[0][4] + p1[1][3];  pa[4][1] <= p1[2][2] + p1[3][1];  pa[4][2] <= p1[4][0];
            pa[5][0] <= p1[1][4] + p1[2][3];  pa[5][1] <= p1[3][2] + p1[4][1];
            pa[6][0] <= p1[2][4] + p1[3][3];  pa[6][1] <= p1[4][2];
            pa[7][0] <= p1[3][4] + p1[4][3];
            pa[8][0] <= p1[4][4];

            // s2b: combine partials → column sums (≤2 adds)
            cs[0] <= pa[0][0];
            cs[1] <= pa[1][0];
            cs[2] <= pa[2][0] + pa[2][1];
            cs[3] <= pa[3][0] + pa[3][1];
            cs[4] <= pa[4][0] + pa[4][1] + pa[4][2];
            cs[5] <= pa[5][0] + pa[5][1];
            cs[6] <= pa[6][0] + pa[6][1];
            cs[7] <= pa[7][0];
            cs[8] <= pa[8][0];

            // s3a: 5·cs_high (= x + x<<2, one add) + carry cs_low forward
            for (i = 0; i < 5; i++) csl[i] <= cs[i];
            for (i = 0; i < 4; i++) fhi[i] <= 60'(cs[i+5]) + (60'(cs[i+5]) << 2);

            // s3b: fold high columns ×5 into low limbs, AND add the (aligned)
            // addend's limbs → norm[0].  ≤2 adds per limb.
            norm[0][0] <= NW'(csl[0]) + NW'(fhi[0]) + NW'(add_dl[6][ 0 +: LW]);
            norm[0][1] <= NW'(csl[1]) + NW'(fhi[1]) + NW'(add_dl[6][26 +: LW]);
            norm[0][2] <= NW'(csl[2]) + NW'(fhi[2]) + NW'(add_dl[6][52 +: LW]);
            norm[0][3] <= NW'(csl[3]) + NW'(fhi[3]) + NW'(add_dl[6][78 +: LW]);
            norm[0][4] <= NW'(csl[4])               + NW'(add_dl[6][104 +: LW]);
        end
    end

    // ---- normalise pipeline: NI iterations of split + parallel fold-add ----
    genvar it;
    generate
        for (it = 0; it < NI; it++) begin : g_norm
            always_ff @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    norm[it+1][0] <= '0; norm[it+1][1] <= '0; norm[it+1][2] <= '0;
                    norm[it+1][3] <= '0; norm[it+1][4] <= '0;
                end else begin
                    // limb 0 folds the overflow above 2^130 (≡ ×5)
                    norm[it+1][0] <= NW'(lo(norm[it][0]))
                                   + hi(norm[it][4]) + (hi(norm[it][4]) << 2);
                    norm[it+1][1] <= NW'(lo(norm[it][1])) + hi(norm[it][0]);
                    norm[it+1][2] <= NW'(lo(norm[it][2])) + hi(norm[it][1]);
                    norm[it+1][3] <= NW'(lo(norm[it][3])) + hi(norm[it][2]);
                    norm[it+1][4] <= NW'(lo(norm[it][4])) + hi(norm[it][3]);
                end
            end
        end
    endgenerate

    assign out_valid = vsr[LAT-1];
    assign c = { norm[NI][4][LW-1:0], norm[NI][3][LW-1:0], norm[NI][2][LW-1:0],
                 norm[NI][1][LW-1:0], norm[NI][0][LW-1:0] };

endmodule
`default_nettype wire
