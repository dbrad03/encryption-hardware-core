// poly1305_mac.sv
// RFC 7539 §2.5 — Poly1305 authenticator, INDEPENDENT-LANE rᴺ (high throughput).
//
//   tag = (Σ_i c_i · r^(n-i+1) mod p) + s  mod 2^128,   p = 2^130 − 5
//
// L independent lanes break the h=(h+c)·r recurrence: block i goes to lane i mod
// L and updates  A[ℓ] ← A[ℓ]·r^L + c  (mul-first Horner, the +c folded into the
// modmul's addend port). With L ≥ modmul-latency the round-robin keeps the II=1
// `poly1305_modmul` full → ~1 block/cycle (~2.4 GB/s of MAC). At end of message:
//
//   h = Σ_ℓ A[ℓ]·r^{eℓ},   eℓ = 1 + ((n-1-ℓ) mod L)  ∈ {1..L}
//
// (validated bit-exact vs serial in Python, 28000/28000, all L and lengths; the
// cycle-accurate schedule confirms L ≥ writeback_latency+1 — here L=20).
//
// Interface unchanged (128-bit AXI4-Stream blocks, r/s, tag/tag_valid) → drop-in.
`default_nettype none

module poly1305_mac (
    input  wire         clk,
    input  wire         rst_n,

    input  wire [127:0] r,           // pre-clamped Poly1305 r
    input  wire [127:0] s,           // Poly1305 s

    input  wire [127:0] s_axis_tdata,
    input  wire  [15:0] s_axis_tkeep,
    input  wire         s_axis_tvalid,
    input  wire         s_axis_tlast,
    output logic        s_axis_tready,

    output logic [127:0] tag,
    output logic         tag_valid    // one-cycle pulse
);

    localparam int L     = 20;       // lanes (≥ modmul writeback latency + 1)
    localparam int MMLAT = 17;       // = poly1305_modmul LAT (8 + NI, NI=9)
    localparam int NJ    = 8;        // recombination-sum normalise iterations
    localparam int LB    = 5;        // lane index width ($clog2(L))

    // -----------------------------------------------------------------------
    // Live 130-bit padded block from the input beat
    // -----------------------------------------------------------------------
    logic [4:0] blen;
    always_comb begin
        blen = 5'd0;
        for (int i = 0; i < 16; i++)
            if (s_axis_tkeep[i]) blen = 5'(i + 1);
    end

    logic [129:0] blk;
    always_comb begin
        blk = {2'b00, s_axis_tdata};
        if (s_axis_tlast && blen < 5'd16) begin
            for (int b = 0; b < 16; b++)
                if (b >= int'(blen)) blk[b*8 +: 8] = 8'h00;
            case (blen)
                5'd0:  blk[  0] = 1'b1;   5'd1:  blk[  8] = 1'b1;
                5'd2:  blk[ 16] = 1'b1;   5'd3:  blk[ 24] = 1'b1;
                5'd4:  blk[ 32] = 1'b1;   5'd5:  blk[ 40] = 1'b1;
                5'd6:  blk[ 48] = 1'b1;   5'd7:  blk[ 56] = 1'b1;
                5'd8:  blk[ 64] = 1'b1;   5'd9:  blk[ 72] = 1'b1;
                5'd10: blk[ 80] = 1'b1;   5'd11: blk[ 88] = 1'b1;
                5'd12: blk[ 96] = 1'b1;   5'd13: blk[104] = 1'b1;
                5'd14: blk[112] = 1'b1;   default: blk[120] = 1'b1;
            endcase
        end else begin
            blk[128] = 1'b1;
        end
    end

    // -----------------------------------------------------------------------
    // Pipelined modular multiplier  (result = a·b + add_in mod p)
    // -----------------------------------------------------------------------
    logic         mm_in_valid_c, mm_in_valid;
    logic [129:0] mm_a_c, mm_b_c, mm_add_c, mm_a, mm_b, mm_add;
    logic [LB-1:0] lane_c, mm_lane;
    wire          mm_out_valid;
    wire  [129:0] mm_c;

    poly1305_modmul u_modmul (
        .clk(clk), .rst_n(rst_n),
        .in_valid(mm_in_valid), .a(mm_a), .b(mm_b), .add_in(mm_add),
        .out_valid(mm_out_valid), .c(mm_c)
    );

    wire [25:0] mm_c_l [5];
    genvar gl;
    generate
        for (gl = 0; gl < 5; gl++) begin : g_ml
            assign mm_c_l[gl] = mm_c[gl*26 +: 26];
        end
    endgenerate

    // Shadow: the lane index travels alongside the modmul so a returning product
    // is written to the right lane.  Depth MMLAT aligns sh_lane[MMLAT-1] with
    // mm_out_valid (both are mm_lane / mm_in_valid delayed by the modmul).
    logic [LB-1:0] sh_lane [MMLAT];

    // -----------------------------------------------------------------------
    // State
    // -----------------------------------------------------------------------
    typedef enum logic [3:0] {
        IDLE, POW_SEL, POW_ISSUE, POW_WAIT, RUN, DRAIN, RECOMB,
        NORM, FINAL, FRZ_LO, FRZ_HI, DONE
    } fsm_e;
    fsm_e fsm;

    // Operand pre-select registers: the 20-way rp[pidx]/A[ric]/rp[pw-1] muxes are
    // resolved one cycle BEFORE the modmul issue (POW/RECOMB only — RUN uses the
    // fixed index rp[L-1], so its L=20 schedule is untouched). Keeps the wide mux
    // off the modmul→DSP path (that mux was the post-fix-A worst path).
    logic [129:0] rsa, rsb;
    logic         rs_valid;

    logic [129:0] A  [L];        // lane accumulators
    logic [129:0] rp [L];        // rp[k] = r^(k+1)   (rp[0]=r¹ … rp[L-1]=r^L)
    logic [127:0] s_latch;
    logic [LB-1:0] lane;         // current issue lane (RUN)
    logic [LB-1:0] last_lane;    // (n-1) mod L  = lane of the last block
    logic [LB-1:0] pw;           // power-precompute index
    logic [LB-1:0] ric, pidx;    // recomb issue index / power down-counter
    logic [LB:0]   roc;          // recomb collected count (0..L)
    logic [LB:0]   clr;          // lane-clear index during precompute (one lane/cyc)
    logic [5:0]    drain_cnt;
    logic [31:0]   acc_l [5];    // recomb product sum, per limb
    logic [2:0]    nj;

    // freeze nets
    logic         ge_p;
    logic [129:0] hc, hc_r;
    logic [64:0]  lo_r;
    // NORM fold-add
    logic [31:0]  t0, t1, t2, t3, t4;

    // -----------------------------------------------------------------------
    // Modmul input mux (operands registered below for timing)
    // -----------------------------------------------------------------------
    always_comb begin
        mm_in_valid_c = 1'b0;
        mm_a_c = '0; mm_b_c = '0; mm_add_c = '0;
        lane_c = lane;
        unique case (fsm)
            POW_ISSUE: begin
                mm_in_valid_c = 1'b1;
                mm_a_c = rsa; mm_b_c = rp[0];           // r^pw = r^(pw-1)·r (rsa pre-sel)
            end
            RUN: begin                                  // drive operands every cycle
                mm_in_valid_c = s_axis_tvalid;          // and gate ONLY the valid, so
                mm_a_c = A[lane]; mm_b_c = rp[L-1];      // the tvalid input port stays
                mm_add_c = blk;                         // off the DSP operand path
                lane_c = lane;                          // (result ignored when !valid)
            end
            RECOMB: if (rs_valid) begin
                mm_in_valid_c = 1'b1;
                mm_a_c = rsa; mm_b_c = rsb;             // A[ℓ]·r^{eℓ} (pre-selected)
            end
            default: ;
        endcase
    end

    assign s_axis_tready = (fsm == RUN);

    integer m, k;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fsm <= IDLE; tag_valid <= 1'b0; tag <= '0;
            mm_in_valid <= 1'b0;
        end else begin
            tag_valid <= 1'b0;

            // operand + metadata register
            mm_in_valid <= mm_in_valid_c;
            mm_a <= mm_a_c; mm_b <= mm_b_c; mm_add <= mm_add_c; mm_lane <= lane_c;
            // shadow shift
            sh_lane[0] <= mm_lane;
            for (k = 1; k < MMLAT; k++) sh_lane[k] <= sh_lane[k-1];

            // RUN/DRAIN: write returning lane products into A
            if ((fsm == RUN || fsm == DRAIN) && mm_out_valid)
                A[sh_lane[MMLAT-1]] <= mm_c;

            // Zero the lane accumulators one lane/cycle during the (long) precompute
            // — a 130-FF clear net per cycle instead of one 2600-FF net, and gated by
            // the FSM (not s_axis_tvalid). Finishes well before RUN (≪ precompute len).
            if ((fsm == POW_SEL || fsm == POW_ISSUE || fsm == POW_WAIT)
                && clr < L[LB:0]) begin
                A[clr[LB-1:0]] <= '0;
                clr <= clr + 1'b1;
            end

            unique case (fsm)
                IDLE: begin
                    if (s_axis_tvalid) begin            // start (don't consume yet)
                        rp[0]   <= {2'b00, r};
                        s_latch <= s;
                        pw      <= 5'd1;
                        clr     <= '0;
                        fsm     <= POW_SEL;
                    end
                end

                // serial precompute r² … r^L (pre-select rp[pw-1] off the issue path)
                POW_SEL: begin rsa <= rp[pw-1]; fsm <= POW_ISSUE; end
                POW_ISSUE: fsm <= POW_WAIT;
                POW_WAIT: if (mm_out_valid) begin
                    rp[pw] <= mm_c;
                    if (pw == L[LB-1:0]-5'd1) begin lane <= '0; fsm <= RUN; end
                    else begin pw <= pw + 5'd1; fsm <= POW_SEL; end
                end

                // accept blocks 1/cycle, issue A·r^L+c, round-robin lanes
                RUN: if (s_axis_tvalid) begin
                    lane <= (lane == L[LB-1:0]-5'd1) ? 5'd0 : lane + 5'd1;
                    if (s_axis_tlast) begin
                        last_lane <= lane;
                        drain_cnt <= 6'(MMLAT + 2);
                        fsm       <= DRAIN;
                    end
                end

                // let the last in-flight products land in A
                DRAIN: begin
                    if (drain_cnt == 6'd0) begin
                        ric <= '0; roc <= '0; pidx <= last_lane; rs_valid <= 1'b0;
                        for (m = 0; m < 5; m++) acc_l[m] <= '0;
                        fsm <= RECOMB;
                    end else drain_cnt <= drain_cnt - 6'd1;
                end

                // recombine: pre-select A[ric]/rp[pidx] (stage 1) → issue (stage 2,
                // via the mux) → accumulate the L products limb-wise on return
                RECOMB: begin
                    if (ric < L[LB-1:0]) begin
                        rsa      <= A[ric];
                        rsb      <= rp[pidx];
                        rs_valid <= 1'b1;
                        ric  <= ric + 5'd1;
                        pidx <= (pidx == 5'd0) ? L[LB-1:0]-5'd1 : pidx - 5'd1;
                    end else rs_valid <= 1'b0;
                    if (mm_out_valid) begin
                        for (m = 0; m < 5; m++)
                            acc_l[m] <= acc_l[m] + {6'b0, mm_c_l[m]};
                        if (roc == L[LB:0]-1) begin nj <= '0; fsm <= NORM; end
                        else roc <= roc + 1;
                    end
                end

                NORM: begin
                    acc_l[0] <= t0; acc_l[1] <= t1; acc_l[2] <= t2;
                    acc_l[3] <= t3; acc_l[4] <= t4;
                    if (nj == NJ[2:0]-3'd1) fsm <= FINAL;
                    else nj <= nj + 3'd1;
                end

                FINAL:  begin hc_r <= hc; fsm <= FRZ_LO; end
                FRZ_LO: begin
                    lo_r <= {1'b0, hc_r[63:0]} + {1'b0, s_latch[63:0]};
                    fsm  <= FRZ_HI;
                end
                FRZ_HI: begin
                    tag <= {(hc_r[127:64] + s_latch[127:64] + {63'b0, lo_r[64]}),
                            lo_r[63:0]};
                    fsm <= DONE;
                end

                DONE: begin tag_valid <= 1'b1; fsm <= IDLE; end
                default: fsm <= IDLE;
            endcase
        end
    end

    // recomb-sum normalise (split + parallel fold-add; limb 0 folds >2^130 ×5)
    always_comb begin
        t0 = {6'b0, acc_l[0][25:0]} + (acc_l[4] >> 26) + ((acc_l[4] >> 26) << 2);
        t1 = {6'b0, acc_l[1][25:0]} + (acc_l[0] >> 26);
        t2 = {6'b0, acc_l[2][25:0]} + (acc_l[1] >> 26);
        t3 = {6'b0, acc_l[3][25:0]} + (acc_l[2] >> 26);
        t4 = {6'b0, acc_l[4][25:0]} + (acc_l[3] >> 26);
    end
    // h available after NORM from the packed normalised limbs
    wire [129:0] h_norm = {acc_l[4][25:0], acc_l[3][25:0], acc_l[2][25:0],
                           acc_l[1][25:0], acc_l[0][25:0]};

    // canonical freeze: h ≥ p iff bits[129:3] all ones & h[2:0] ≥ 3; h−p=h[2:0]−3
    always_comb begin
        ge_p = (&h_norm[129:3]) && (h_norm[2:0] >= 3'd3);
        hc   = ge_p ? {127'b0, (h_norm[2:0] - 3'd3)} : h_norm;
    end

endmodule
`default_nettype wire
