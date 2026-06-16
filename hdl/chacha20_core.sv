// chacha20_core.sv
// RFC8439 §2.1–2.3 — Iterative ChaCha20 block function.
//
// Timing rationale (clk_fast = 150 MHz, period = 6.67 ns):
//   A quarter-round is 4 sequential ARX steps, each an add → XOR → rotate.
//   Two steps in one cycle (a "half-round") is ~7.3 ns on Artix-7 — it does NOT
//   close 150 MHz.  This core therefore registers state every SINGLE ARX step
//   (one add → XOR → rotate, ~3 ns), so the round logic closes 150 MHz.
//
//   One double-round (column QR + diagonal QR) = 8 ARX steps = 8 cycles.
//   10 double-rounds = 80 cycles.  Total latency: 82 cycles (1 load + 80 + 1 out).
//   Per-core throughput is lower than the 2-step version, but multiple cores run
//   in parallel (chacha20_keystream) to recover and exceed it.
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
    input  wire         clk,
    input  wire         rst_n,
    // 16 × 32-bit words packed little-endian: word i at bits [i*32 +: 32]
    input  wire [511:0] init_state,
    input  wire         start,
    output logic [511:0] out_state,
    output logic         done
);

    // -----------------------------------------------------------------------
    // One ARX step applied to a (a,b,c,d) group.  Returns {d,c,b,a}.
    //   step 0: a += b; d = rotl(d ^ a, 16)        (updates a, d)
    //   step 1: c += d; b = rotl(b ^ c, 12)        (updates c, b)
    //   step 2: a += b; d = rotl(d ^ a,  8)        (updates a, d)
    //   step 3: c += d; b = rotl(b ^ c,  7)        (updates c, b)
    // Steps are sequential across cycles (the registered state carries forward).
    // Critical path: one 32-bit add + XOR + (free) rotate ≈ 3 ns.
    // -----------------------------------------------------------------------
    function automatic [127:0] arx_step(input logic [31:0] a, b, c, d,
                                        input logic [1:0]  st);
        logic [31:0] na, nb, nc, nd, x;
        na = a; nb = b; nc = c; nd = d;
        case (st)
            2'd0: begin na = a + b; x = d ^ na; nd = {x[15:0], x[31:16]}; end
            2'd1: begin nc = c + d; x = b ^ nc; nb = {x[19:0], x[31:20]}; end
            2'd2: begin na = a + b; x = d ^ na; nd = {x[23:0], x[31:24]}; end
            2'd3: begin nc = c + d; x = b ^ nc; nb = {x[24:0], x[31:25]}; end
        endcase
        return {nd, nc, nb, na};
    endfunction

    // Apply one ARX step to all four groups.
    //   phase[2] : 0 = column groups, 1 = diagonal groups
    //   phase[1:0] : which ARX step (0..3)
    // Column groups  : (0,4,8,12) (1,5,9,13) (2,6,10,14) (3,7,11,15)
    // Diagonal groups: (0,5,10,15) (1,6,11,12) (2,7,8,13) (3,4,9,14)
    function automatic [511:0] apply_step(input logic [511:0] s,
                                          input logic [2:0]   phase);
        logic [31:0]  w[0:15];
        logic [127:0] t;
        logic [511:0] result;
        logic [1:0]   st;

        for (int i = 0; i < 16; i++) w[i] = s[i*32 +: 32];
        st = phase[1:0];

        if (!phase[2]) begin            // column groups
            t = arx_step(w[0],w[4],w[8], w[12],st); {w[12],w[8], w[4], w[0]}  = t;
            t = arx_step(w[1],w[5],w[9], w[13],st); {w[13],w[9], w[5], w[1]}  = t;
            t = arx_step(w[2],w[6],w[10],w[14],st); {w[14],w[10],w[6], w[2]}  = t;
            t = arx_step(w[3],w[7],w[11],w[15],st); {w[15],w[11],w[7], w[3]}  = t;
        end else begin                  // diagonal groups
            t = arx_step(w[0],w[5],w[10],w[15],st); {w[15],w[10],w[5], w[0]}  = t;
            t = arx_step(w[1],w[6],w[11],w[12],st); {w[12],w[11],w[6], w[1]}  = t;
            t = arx_step(w[2],w[7],w[8], w[13],st); {w[13],w[8], w[7], w[2]}  = t;
            t = arx_step(w[3],w[4],w[9], w[14],st); {w[14],w[9], w[4], w[3]}  = t;
        end

        for (int i = 0; i < 16; i++) result[i*32 +: 32] = w[i];
        return result;
    endfunction

    // -----------------------------------------------------------------------
    // FSM
    // -----------------------------------------------------------------------
    typedef enum logic [1:0] { IDLE, RUNNING, OUTPUT } fsm_e;
    fsm_e fsm;

    logic [511:0] cur;        // working state, updated every ARX step
    logic [511:0] init_reg;   // captured initial state (for FINAL_ADD)
    logic [6:0]   step_cnt;   // 0–79: 80 ARX steps (8 per double-round × 10)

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
                        step_cnt <= 7'd0;
                        fsm      <= RUNNING;
                    end
                end

                RUNNING: begin
                    // step_cnt[2:0] cycles 0→7 per double-round
                    // (column steps 0-3, then diagonal steps 0-3)
                    cur <= apply_step(cur, step_cnt[2:0]);
                    if (step_cnt == 7'd79) begin
                        fsm <= OUTPUT;
                    end else begin
                        step_cnt <= step_cnt + 7'd1;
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
