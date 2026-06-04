// chacha20_core.sv
// RFC8439 §2.1–2.3 — Iterative ChaCha20 block function.
//
// Timing rationale (clk_fast = 150 MHz, period = 6.67 ns):
//   A full quarter-round (QR) has 4 sequential steps, each an add+XOR pair.
//   On Zynq-7020 (Artix-7), a 32-bit carry-chain add is ~2.2 ns and a 32-bit
//   XOR is ~0.5 ns, so one step ≈ 2.7 ns.  Two steps ≈ 5.4 ns — fits in
//   6.67 ns after routing.  Four steps (one full QR) ≈ 10.8 ns — does not fit.
//
//   Design: register state every two QR steps ("half-round").
//   One double-round (column + diagonal) = 4 half-rounds = 4 cycles.
//   10 double-rounds = 40 cycles.  Total latency: 42 cycles (1 load + 40 + 1 out).
//   Throughput: 150 MHz / 42 cycles × 64 B = 228 MB/s.
//
// FINAL_ADD = 1 (default): adds initial state word-wise after rounds (ChaCha20).
// FINAL_ADD = 0: omits final addition (HChaCha20 subkey derivation).
//
// Handshake: assert start for one cycle with init_state stable.
// done pulses high for one cycle when out_state is valid.
`default_nettype none

module chacha20_core #(
    parameter bit FINAL_ADD = 1'b1
) (
    input  logic         clk,
    input  logic         rst_n,
    // 16 × 32-bit words packed little-endian: word i at bits [i*32 +: 32]
    input  logic [511:0] init_state,
    input  logic         start,
    output logic [511:0] out_state,
    output logic         done
);

    // -----------------------------------------------------------------------
    // Half-round functions: two QR steps applied to all four groups in parallel.
    //
    // Each function returns {d_out, c_out, b_out, a_out} for one (a,b,c,d) group.
    // The caller unpacks the result back into the matching state word slots.
    //
    // Critical path per function: add → XOR → add → XOR ≈ 5.4 ns.
    // -----------------------------------------------------------------------

    // Steps 0+1: a+=b; d=rot16(d^a); c+=d; b=rot12(b^c)
    function automatic [127:0] qr_hi(input logic [31:0] a, b, c, d);
        logic [31:0] na, nb, nc, nd, x;
        na = a + b;   x = d ^ na;    nd = {x[15:0], x[31:16]};
        nc = c + nd;  x = b ^ nc;    nb = {x[19:0], x[31:20]};
        return {nd, nc, nb, na};
    endfunction

    // Steps 2+3: a+=b; d=rot8(d^a); c+=d; b=rot7(b^c)
    function automatic [127:0] qr_lo(input logic [31:0] a, b, c, d);
        logic [31:0] na, nb, nc, nd, x;
        na = a + b;   x = d ^ na;    nd = {x[23:0], x[31:24]};
        nc = c + nd;  x = b ^ nc;    nb = {x[24:0], x[31:25]};
        return {nd, nc, nb, na};
    endfunction

    // Apply one half-round to all four column or diagonal groups.
    // step[1]: 0 = column groups, 1 = diagonal groups.
    // step[0]: 0 = first half (qr_hi), 1 = second half (qr_lo).
    //
    // Column groups  (RFC8439 §2.1): (0,4,8,12) (1,5,9,13) (2,6,10,14) (3,7,11,15)
    // Diagonal groups (RFC8439 §2.1): (0,5,10,15) (1,6,11,12) (2,7,8,13) (3,4,9,14)
    function automatic [511:0] apply_half(
        input logic [511:0] s,
        input logic [1:0]   step
    );
        logic [31:0]  w[0:15];
        logic [127:0] t;
        logic [511:0] result;

        for (int i = 0; i < 16; i++) w[i] = s[i*32 +: 32];

        if (step == 2'b00) begin            // column, first half
            t = qr_hi(w[0],w[4],w[8], w[12]); {w[12],w[8], w[4], w[0]}  = t;
            t = qr_hi(w[1],w[5],w[9], w[13]); {w[13],w[9], w[5], w[1]}  = t;
            t = qr_hi(w[2],w[6],w[10],w[14]); {w[14],w[10],w[6], w[2]}  = t;
            t = qr_hi(w[3],w[7],w[11],w[15]); {w[15],w[11],w[7], w[3]}  = t;
        end else if (step == 2'b01) begin   // column, second half
            t = qr_lo(w[0],w[4],w[8], w[12]); {w[12],w[8], w[4], w[0]}  = t;
            t = qr_lo(w[1],w[5],w[9], w[13]); {w[13],w[9], w[5], w[1]}  = t;
            t = qr_lo(w[2],w[6],w[10],w[14]); {w[14],w[10],w[6], w[2]}  = t;
            t = qr_lo(w[3],w[7],w[11],w[15]); {w[15],w[11],w[7], w[3]}  = t;
        end else if (step == 2'b10) begin   // diagonal, first half
            t = qr_hi(w[0],w[5],w[10],w[15]); {w[15],w[10],w[5], w[0]}  = t;
            t = qr_hi(w[1],w[6],w[11],w[12]); {w[12],w[11],w[6], w[1]}  = t;
            t = qr_hi(w[2],w[7],w[8], w[13]); {w[13],w[8], w[7], w[2]}  = t;
            t = qr_hi(w[3],w[4],w[9], w[14]); {w[14],w[9], w[4], w[3]}  = t;
        end else begin                      // diagonal, second half
            t = qr_lo(w[0],w[5],w[10],w[15]); {w[15],w[10],w[5], w[0]}  = t;
            t = qr_lo(w[1],w[6],w[11],w[12]); {w[12],w[11],w[6], w[1]}  = t;
            t = qr_lo(w[2],w[7],w[8], w[13]); {w[13],w[8], w[7], w[2]}  = t;
            t = qr_lo(w[3],w[4],w[9], w[14]); {w[14],w[9], w[4], w[3]}  = t;
        end

        for (int i = 0; i < 16; i++) result[i*32 +: 32] = w[i];
        return result;
    endfunction

    // -----------------------------------------------------------------------
    // FSM
    // -----------------------------------------------------------------------
    typedef enum logic [1:0] { IDLE, RUNNING, OUTPUT } fsm_e;
    fsm_e fsm;

    logic [511:0] cur;        // working state, updated every half-round
    logic [511:0] init_reg;   // captured initial state (for FINAL_ADD)
    logic [5:0]   step_cnt;   // 0–39: 40 half-rounds (4 per double-round × 10)

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fsm       <= IDLE;
            done      <= 1'b0;
            out_state <= '0;
        end else begin
            done <= 1'b0;

            case (fsm)
                IDLE: begin
                    if (start) begin
                        cur      <= init_state;
                        init_reg <= init_state;
                        step_cnt <= 6'd0;
                        fsm      <= RUNNING;
                    end
                end

                RUNNING: begin
                    // step_cnt[1:0] cycles 00→01→10→11 per double-round
                    cur <= apply_half(cur, step_cnt[1:0]);
                    if (step_cnt == 6'd39) begin
                        fsm <= OUTPUT;
                    end else begin
                        step_cnt <= step_cnt + 6'd1;
                    end
                end

                OUTPUT: begin
                    done <= 1'b1;
                    fsm  <= IDLE;
                    if (FINAL_ADD) begin
                        for (int i = 0; i < 16; i++)
                            out_state[i*32 +: 32] <=
                                cur[i*32 +: 32] + init_reg[i*32 +: 32];
                    end else begin
                        out_state <= cur;
                    end
                end

                default: fsm <= IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
