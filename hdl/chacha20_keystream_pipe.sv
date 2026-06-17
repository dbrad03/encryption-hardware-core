// chacha20_keystream_pipe.sv
// High-throughput ChaCha20 keystream — partial-unroll + interleave.
//
// A ring of U=8 unrolled apply_step stages = one double-round; B(=U) independent
// blocks circulate, so all 8 ARX datapaths are busy every cycle (8 ARX-steps/cyc).
// Each block carries its keystream counter + a double-round count (0..9); the
// block leaving the last stage either loops back (count+1) or, after 10
// double-rounds, gets the ChaCha final-add and is emitted while a fresh block
// (next counter) is injected.  Blocks complete in counter order → ~1 block/10 cyc
// ≈ 960 MB/s @ 150 MHz (vs ~116 MB/s for the single iterative core).
//
// Emitted blocks go to a small FIFO; a streamer drains 4×128-bit beats/block.
// The ring stalls (clock-enable) when an emit would overflow the FIFO, so
// downstream backpressure is honoured losslessly.
//
// Same interface as chacha20_keystream.sv (incl. block_out/block_valid for the
// counter-0 Poly1305 key) → drop-in for the AEAD top's u_ks.  Control de-risked
// in sim/model_chacha_ring.py (bit-exact vs chacha20_block, all num_blocks).
`default_nettype none

module chacha20_keystream_pipe #(
    parameter int U  = 8,    // unrolled apply_step stages (one double-round)
    parameter int DF = 8     // emitted-block FIFO depth (≥U: absorb a completion
                             // burst — blocks finish U-at-a-time every 80 cyc, so
                             // a smaller FIFO stalls the ring and throttles output)
) (
    input  wire          clk,
    input  wire          rst_n,

    input  wire [255:0]  subkey,
    input  wire [95:0]   nonce96,

    input  wire [31:0]   start_ctr,
    input  wire [31:0]   num_blocks,
    input  wire          start,
    output logic         done,

    output logic [511:0] block_out,
    output logic         block_valid,

    output logic [127:0] m_axis_tdata,
    output logic [15:0]  m_axis_tkeep,
    output logic         m_axis_tvalid,
    output logic         m_axis_tlast,
    input  wire          m_axis_tready
);

    localparam int NDR = 10;                 // double-rounds
    localparam logic [31:0] C0 = 32'h61707865, C1 = 32'h3320646e,
                            C2 = 32'h79622d32, C3 = 32'h6b206574;

    // -------- ARX step / double-round phase (identical to chacha20_core) -----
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

    function automatic [511:0] apply_step(input logic [511:0] s,
                                          input logic [2:0]   phase);
        logic [31:0]  w[0:15];
        logic [127:0] t;
        logic [511:0] result;
        logic [1:0]   st;
        for (int i = 0; i < 16; i++) w[i] = s[i*32 +: 32];
        st = phase[1:0];
        if (!phase[2]) begin
            t = arx_step(w[0],w[4],w[8], w[12],st); {w[12],w[8], w[4], w[0]} = t;
            t = arx_step(w[1],w[5],w[9], w[13],st); {w[13],w[9], w[5], w[1]} = t;
            t = arx_step(w[2],w[6],w[10],w[14],st); {w[14],w[10],w[6], w[2]} = t;
            t = arx_step(w[3],w[7],w[11],w[15],st); {w[15],w[11],w[7], w[3]} = t;
        end else begin
            t = arx_step(w[0],w[5],w[10],w[15],st); {w[15],w[10],w[5], w[0]} = t;
            t = arx_step(w[1],w[6],w[11],w[12],st); {w[12],w[11],w[6], w[1]} = t;
            t = arx_step(w[2],w[7],w[8], w[13],st); {w[13],w[8], w[7], w[2]} = t;
            t = arx_step(w[3],w[4],w[9], w[14],st); {w[14],w[9], w[4], w[3]} = t;
        end
        for (int i = 0; i < 16; i++) result[i*32 +: 32] = w[i];
        return result;
    endfunction

    // initial state for a counter (words 15-13 nonce, 12 ctr, 11-4 key, 3-0 const)
    function automatic [511:0] mk_init(input logic [31:0] ctr);
        return {nonce96, ctr, subkey, C3, C2, C1, C0};
    endfunction

    // ChaCha final-add: out = post-round state + initial state (word-wise)
    function automatic [511:0] final_add(input logic [511:0] s,
                                         input logic [31:0]   ctr);
        logic [511:0] iv, r;
        iv = mk_init(ctr);
        for (int i = 0; i < 16; i++)
            r[i*32 +: 32] = s[i*32 +: 32] + iv[i*32 +: 32];
        return r;
    endfunction

    // -------- ring state -----------------------------------------------------
    logic [511:0] st_r  [U];
    logic [31:0]  ctr_r [U];
    logic [3:0]   rc_r  [U];
    logic         vld_r [U];

    logic         started;
    logic [31:0]  next_ctr, injected, total, total_m1;

    // -------- emit / advance -------------------------------------------------
    wire [511:0] fb_state = apply_step(st_r[U-1], 3'(U-1));    // last ARX step
    (* max_fanout = 4 *) wire [511:0] fb_final = final_add(fb_state, ctr_r[U-1]);

    // -------- output FIFO ----------------------------------------------------
    logic [511:0] fifo [DF];
    logic [$clog2(DF+1)-1:0] fcount;
    logic [$clog2(DF)-1:0]   wptr, rptr;
    wire fifo_full  = (fcount == DF[$clog2(DF+1)-1:0]);
    wire fifo_empty = (fcount == 0);

    wire emit_this = started && vld_r[U-1] && (rc_r[U-1] == NDR-1);
    wire adv       = started && !(emit_this && fifo_full);
    wire wr_en     = adv && emit_this;

    // -------- streamer -------------------------------------------------------
    typedef enum logic { S_IDLE, S_STREAM } sfsm_e;
    sfsm_e        sfsm;
    logic [511:0] sbuf;
    logic [1:0]   beat;
    logic [31:0]  streamed;
    // Equality compares (no 32-bit subtract/magnitude carry chain): streamed and
    // injected only count up to total, so `< total` ≡ `!= total`, and the `-1` is
    // precomputed once at start (total_m1).
    wire          last_blk = (streamed == total_m1);
    wire          rd_en    = (sfsm == S_IDLE) && started && !fifo_empty
                             && (streamed != total);

    integer s;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            started <= 1'b0; done <= 1'b0; block_valid <= 1'b0;
            m_axis_tvalid <= 1'b0; m_axis_tlast <= 1'b0;
            fcount <= '0; wptr <= '0; rptr <= '0;
            sfsm <= S_IDLE;
            for (s = 0; s < U; s++) vld_r[s] <= 1'b0;
        end else begin
            done <= 1'b0; block_valid <= 1'b0;

            // ---- start a new run ----
            if (start && |num_blocks && !started) begin
                started  <= 1'b1;
                total    <= num_blocks;
                total_m1 <= num_blocks - 32'd1;
                next_ctr <= start_ctr;
                injected <= '0;
                streamed <= '0;
                fcount   <= '0; wptr <= '0; rptr <= '0;
                beat     <= '0;
                m_axis_tvalid <= 1'b0; m_axis_tlast <= 1'b0;
                sfsm     <= S_IDLE;
                for (s = 0; s < U; s++) vld_r[s] <= 1'b0;
            end

            // ---- ring advance ----
            if (adv) begin
                // stages 0..U-2 advance to 1..U-1 (transition applies phase s)
                for (s = 0; s < U-1; s++) begin
                    st_r[s+1]  <= apply_step(st_r[s], 3'(s));
                    ctr_r[s+1] <= ctr_r[s];
                    rc_r[s+1]  <= rc_r[s];
                    vld_r[s+1] <= vld_r[s];
                end
                // feedback into stage 0: loop (count+1) or inject fresh
                if (vld_r[U-1] && rc_r[U-1] != NDR-1) begin
                    st_r[0]  <= fb_state;
                    ctr_r[0] <= ctr_r[U-1];
                    rc_r[0]  <= rc_r[U-1] + 4'd1;
                    vld_r[0] <= 1'b1;
                end else if (injected != total) begin
                    st_r[0]  <= mk_init(next_ctr);
                    ctr_r[0] <= next_ctr;
                    rc_r[0]  <= 4'd0;
                    vld_r[0] <= 1'b1;
                    next_ctr <= next_ctr + 32'd1;
                    injected <= injected + 32'd1;
                end else begin
                    vld_r[0] <= 1'b0;
                end
                // emit a completed block
                if (emit_this) begin
                    fifo[wptr]  <= fb_final;
                    block_out   <= fb_final;
                    block_valid <= 1'b1;
                    wptr        <= (wptr == DF[$clog2(DF)-1:0]-1) ? '0 : wptr + 1'b1;
                end
            end

            // ---- streamer ----
            case (sfsm)
                S_IDLE: if (rd_en) begin
                    sbuf <= fifo[rptr];
                    rptr <= (rptr == DF[$clog2(DF)-1:0]-1) ? '0 : rptr + 1'b1;
                    beat <= 2'd0;
                    m_axis_tvalid <= 1'b1;
                    sfsm <= S_STREAM;
                end
                S_STREAM: if (m_axis_tready) begin
                    if (beat == 2'd3) begin
                        m_axis_tvalid <= 1'b0;
                        m_axis_tlast  <= 1'b0;
                        if (last_blk) begin done <= 1'b1; started <= 1'b0; end
                        else streamed <= streamed + 32'd1;
                        sfsm <= S_IDLE;
                    end else begin
                        beat <= beat + 2'd1;
                        if (beat == 2'd2 && last_blk) m_axis_tlast <= 1'b1;
                    end
                end
                default: sfsm <= S_IDLE;
            endcase

            // ---- FIFO occupancy (write from ring, read from streamer) ----
            fcount <= fcount + (wr_en ? 1'b1 : 1'b0) - (rd_en ? 1'b1 : 1'b0);
        end
    end

    always_comb begin
        case (beat)
            2'd0: m_axis_tdata = sbuf[127:0];
            2'd1: m_axis_tdata = sbuf[255:128];
            2'd2: m_axis_tdata = sbuf[383:256];
            default: m_axis_tdata = sbuf[511:384];
        endcase
    end
    assign m_axis_tkeep = 16'hFFFF;

endmodule
`default_nettype wire
