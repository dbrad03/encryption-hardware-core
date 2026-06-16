// poly1305_mac.sv
// RFC 7539 §2.5 — Poly1305 one-time authenticator, rᴺ-parallel (high throughput).
//
//   tag = (Σ_i c_i · r^(n-i+1) mod p) + s  mod 2^128,   p = 2^130 − 5
//
// Blocks are processed in groups of N using precomputed powers of r
// (group-Horner): per group of g≤N blocks {c_0..c_{g-1}},
//     h ← h·r^g + Σ_{j=0..g-1} c_j · r^(g-j)
// The g+1 multiplies feed one feed-forward pipelined modular multiplier
// (poly1305_modmul, II=1).  Validated bit-exact against the serial form in
// Python over N∈{1..8} and all message/tail lengths.
//
// Timing discipline: no stage does a multiply and an add together, and no stage
// has a long carry chain.  Group products are summed LIMB-WISE (five parallel
// narrow adds), then a "split + parallel fold-add" loop normalises (one fold-add
// iteration per cycle, ≤2 narrow adds each — same idea as poly1305_modmul).
//
// Interface is unchanged from the serial version (128-bit AXI4-Stream block
// input, r/s parallel, tag/tag_valid), so it drops into the AEAD top as-is.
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

    localparam int N  = 4;           // group size / number of r powers
    localparam int NJ = 6;           // group-sum normalise iterations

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
    // Pipelined modular multiplier
    // -----------------------------------------------------------------------
    logic         mm_in_valid_c, mm_in_valid;   // _c = combinational mux,
    logic [129:0] mm_a_c, mm_b_c, mm_a, mm_b;    // registered before the modmul
    wire          mm_out_valid;
    wire  [129:0] mm_c;

    poly1305_modmul u_modmul (
        .clk(clk), .rst_n(rst_n),
        .in_valid(mm_in_valid), .a(mm_a), .b(mm_b),
        .out_valid(mm_out_valid), .c(mm_c)
    );

    // product limbs (constant slices)
    wire [25:0] mm_c_l [5];
    genvar gl;
    generate
        for (gl = 0; gl < 5; gl++) begin : g_ml
            assign mm_c_l[gl] = mm_c[gl*26 +: 26];
        end
    endgenerate

    // -----------------------------------------------------------------------
    // State
    // -----------------------------------------------------------------------
    typedef enum logic [3:0] {
        IDLE, POW_ISSUE, POW_WAIT, ACCEPT, PROC, NORM, FINAL, FRZ_LO, FRZ_HI, DONE
    } fsm_e;
    fsm_e fsm;

    logic [129:0] rp  [N];      // rp[k] = r^(k+1) mod p   (rp[0]=r)
    logic [129:0] buf_ [N];     // current group's padded blocks
    logic [129:0] h;            // accumulator (< 2^130, lazy)
    logic [31:0]  acc_l [5];    // group product sum, per limb (parallel adds)
    logic [127:0] s_latch;
    logic [2:0]   cnt, g_reg, pw, ii, oc, nj;
    logic         last_flag;

    wire group_ready = last_flag || (cnt == N[2:0]);

    // limb split for the normalise fold-add
    logic [31:0] t0, t1, t2, t3, t4;

    // canonical-freeze nets / pipeline regs (the h≥p compare and the 128-bit
    // (hc+s) add are split across cycles so neither is a long single-cycle path)
    logic         ge_p;
    logic [129:0] hc;       // combinational: canonical h mod p
    logic [129:0] hc_r;     // registered hc
    logic [64:0]  lo_r;     // registered low-64 sum + carry

    // -----------------------------------------------------------------------
    // Modular-multiplier input mux.  The selected operands are REGISTERED before
    // the modmul (below): the mux fans 260 bits out to the modmul's ~100 DSPs,
    // and routing that combinationally from the control FSM was a critical path.
    // -----------------------------------------------------------------------
    always_comb begin
        mm_in_valid_c = 1'b0;
        mm_a_c = '0;
        mm_b_c = '0;
        unique case (fsm)
            POW_ISSUE: begin
                mm_in_valid_c = 1'b1;
                mm_a_c = rp[pw-3'd1];
                mm_b_c = rp[0];
            end
            PROC: begin
                if (ii <= g_reg) begin
                    mm_in_valid_c = 1'b1;
                    if (ii == 3'd0) begin
                        mm_a_c = h;                 // h · r^g
                        mm_b_c = rp[g_reg-3'd1];
                    end else begin
                        mm_a_c = buf_[ii-3'd1];     // c_{ii-1} · r^(g-ii+1)
                        mm_b_c = rp[g_reg-ii];
                    end
                end
            end
            default: ;
        endcase
    end

    // Register the selected operands (1-cycle delay; collection is via out_valid
    // so the extra latency is transparent to the issue/collect bookkeeping).
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) mm_in_valid <= 1'b0;
        else begin
            mm_in_valid <= mm_in_valid_c;
            mm_a        <= mm_a_c;
            mm_b        <= mm_b_c;
        end
    end

    assign s_axis_tready = (fsm == IDLE) || ((fsm == ACCEPT) && !group_ready);

    // -----------------------------------------------------------------------
    // FSM
    // -----------------------------------------------------------------------
    integer m;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fsm       <= IDLE;
            tag_valid <= 1'b0;
            tag       <= '0;
            h         <= '0;
            cnt       <= '0;
            last_flag <= 1'b0;
            pw        <= '0;
            ii        <= '0;
            oc        <= '0;
            nj        <= '0;
            for (m = 0; m < 5; m++) acc_l[m] <= '0;
        end else begin
            tag_valid <= 1'b0;

            unique case (fsm)
                IDLE: begin
                    if (s_axis_tvalid) begin
                        rp[0]     <= {2'b00, r};
                        s_latch   <= s;
                        buf_[0]   <= blk;
                        cnt       <= 3'd1;
                        last_flag <= s_axis_tlast;
                        h         <= '0;
                        pw        <= 3'd1;
                        fsm       <= POW_ISSUE;
                    end
                end

                // precompute r² .. r^N
                POW_ISSUE: fsm <= POW_WAIT;
                POW_WAIT: begin
                    if (mm_out_valid) begin
                        rp[pw] <= mm_c;
                        if (pw == N[2:0]-3'd1) fsm <= ACCEPT;
                        else begin pw <= pw + 3'd1; fsm <= POW_ISSUE; end
                    end
                end

                // accept up to N blocks
                ACCEPT: begin
                    if (group_ready) begin
                        g_reg <= cnt;
                        ii    <= '0;
                        oc    <= '0;
                        for (m = 0; m < 5; m++) acc_l[m] <= '0;
                        fsm   <= PROC;
                    end else if (s_axis_tvalid) begin
                        buf_[cnt] <= blk;
                        last_flag <= s_axis_tlast;
                        cnt       <= cnt + 3'd1;
                    end
                end

                // issue g+1 multiplies; sum products LIMB-WISE (parallel adds)
                PROC: begin
                    if (ii <= g_reg) ii <= ii + 3'd1;
                    if (mm_out_valid) begin
                        for (m = 0; m < 5; m++)
                            acc_l[m] <= acc_l[m] + {6'b0, mm_c_l[m]};
                        if (oc == g_reg) begin
                            nj  <= '0;
                            fsm <= NORM;
                        end else begin
                            oc <= oc + 3'd1;
                        end
                    end
                end

                // normalise the limb-wise sum: one fold-add iteration per cycle
                NORM: begin
                    acc_l[0] <= t0; acc_l[1] <= t1; acc_l[2] <= t2;
                    acc_l[3] <= t3; acc_l[4] <= t4;
                    if (nj == NJ[2:0]-3'd1) begin
                        h <= {t4[25:0], t3[25:0], t2[25:0], t1[25:0], t0[25:0]};
                        if (last_flag) fsm <= FINAL;
                        else begin
                            cnt <= '0; last_flag <= 1'b0; fsm <= ACCEPT;
                        end
                    end else nj <= nj + 3'd1;
                end

                // Canonical freeze + s, pipelined over 3 cycles (one-shot at
                // message end, so the added latency is free):
                FINAL: begin           // h ≥ p compare + subtract (no wide add)
                    hc_r <= hc;
                    fsm  <= FRZ_LO;
                end
                FRZ_LO: begin          // low 64-bit half of (hc + s)
                    lo_r <= {1'b0, hc_r[63:0]} + {1'b0, s_latch[63:0]};
                    fsm  <= FRZ_HI;
                end
                FRZ_HI: begin          // high 64-bit half (+ carry) → tag
                    tag <= {(hc_r[127:64] + s_latch[127:64] + {63'b0, lo_r[64]}),
                            lo_r[63:0]};
                    fsm <= DONE;
                end

                DONE: begin
                    tag_valid <= 1'b1;
                    h         <= '0;
                    fsm       <= IDLE;
                end

                default: fsm <= IDLE;
            endcase
        end
    end

    // fold-add iteration (combinational; limb 0 folds the >2^130 part ×5)
    always_comb begin
        t0 = {6'b0, acc_l[0][25:0]} + (acc_l[4] >> 26) + ((acc_l[4] >> 26) << 2);
        t1 = {6'b0, acc_l[1][25:0]} + (acc_l[0] >> 26);
        t2 = {6'b0, acc_l[2][25:0]} + (acc_l[1] >> 26);
        t3 = {6'b0, acc_l[3][25:0]} + (acc_l[2] >> 26);
        t4 = {6'b0, acc_l[4][25:0]} + (acc_l[3] >> 26);
    end

    // Canonical freeze + s.  h < 2^130, so h ≥ p (= 2^130−5) iff bits[129:3] are
    // all ones and h[2:0] ≥ 3 — a cheap AND-reduce, no wide add.  When so,
    // h − p = h[2:0] − 3 (the high limbs of h and p are equal).  Then
    // tag = (hc + s) mod 2^128 needs only hc[127:0] — one 128-bit add.
    always_comb begin
        ge_p = (&h[129:3]) && (h[2:0] >= 3'd3);
        hc   = ge_p ? {127'b0, (h[2:0] - 3'd3)} : h;
    end

endmodule
`default_nettype wire
