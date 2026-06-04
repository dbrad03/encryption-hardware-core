// chacha20_keystream.sv
// RFC8439 §2.4 / XCHACHA §2.3 — ChaCha20 keystream generator.
//
// Drives chacha20_core repeatedly with an incrementing counter and streams
// keystream blocks out as 128-bit AXI4-Stream beats (4 beats per 64-byte block).
//
// Intended usage by ctrl_fsm:
//   Pass 1 (Poly1305 key): start_ctr=0, num_blocks=1.
//     Sample block_out[255:0] on the cycle block_valid pulses (first 32 bytes
//     are Poly1305 r and s before clamping; clamping happens in axi_lite_regs).
//     The AXI4-Stream output for this pass is ignored.
//   Pass 2 (encryption): start_ctr=1, num_blocks=ceil(msg_len/64).
//     AXI4-Stream output is the keystream for XOR in xor_stage.sv.
//
// AXI4-Stream format:
//   128-bit beats, tkeep=16'hFFFF for all beats (partial-block handling is
//   done by xor_stage using the msg_len register, not tkeep here).
//   tlast asserted on beat 3 of the final block.
//
// Backpressure: tvalid held high while data is available; tready stalls output.
// The core does not stall — it produces one block at a time and waits in IDLE
// until STREAM state finishes and requests the next block.
//
// Latency per block: 42 cycles (see chacha20_core.sv).
// Throughput: limited by max(42-cycle core, downstream tready).
`default_nettype none

module chacha20_keystream (
    input  logic         clk,
    input  logic         rst_n,

    // Key and nonce — hold stable from start until done
    input  logic [255:0] subkey,     // HChaCha20 output; byte 0 at [7:0]
    // nonce96: ChaCha20 nonce for this message.
    // For XChaCha20: {32'h0, xchacha_nonce[191:128]} packed as three LE 32-bit words.
    // Word 13 (bits [31:0])  = 32'h00000000
    // Word 14 (bits [63:32]) = nonce bytes 16-19 (LE)
    // Word 15 (bits [95:64]) = nonce bytes 20-23 (LE)
    input  logic [95:0]  nonce96,

    // Control
    input  logic [31:0]  start_ctr,  // counter value for first block
    input  logic [31:0]  num_blocks, // number of 64-byte blocks to generate (≥1)
    input  logic         start,      // one-cycle pulse to begin
    output logic         done,       // one-cycle pulse when last beat is accepted

    // Raw block output — valid for one cycle when each block computation finishes,
    // before streaming begins.  Use to extract Poly1305 key from counter=0 block.
    output logic [511:0] block_out,
    output logic         block_valid,

    // AXI4-Stream keystream output
    output logic [127:0] m_axis_tdata,
    output logic [15:0]  m_axis_tkeep,
    output logic         m_axis_tvalid,
    output logic         m_axis_tlast,
    input  logic         m_axis_tready
);

    // ChaCha20 constants: "expand 32-byte k"
    localparam logic [31:0] C0 = 32'h61707865;
    localparam logic [31:0] C1 = 32'h3320646e;
    localparam logic [31:0] C2 = 32'h79622d32;
    localparam logic [31:0] C3 = 32'h6b206574;

    // -----------------------------------------------------------------------
    // Core instance
    // -----------------------------------------------------------------------
    logic [511:0] init_state;
    logic [511:0] core_out;
    logic         core_start;
    logic         core_done;

    chacha20_core #(.FINAL_ADD(1'b1)) core (
        .clk        (clk),
        .rst_n      (rst_n),
        .init_state (init_state),
        .start      (core_start),
        .out_state  (core_out),
        .done       (core_done)
    );

    // -----------------------------------------------------------------------
    // FSM
    // -----------------------------------------------------------------------
    typedef enum logic [1:0] { IDLE, COMPUTE, STREAM } fsm_e;
    fsm_e fsm;

    logic [31:0] ctr;            // current block counter
    logic [31:0] blocks_left;   // blocks remaining to stream
    logic [1:0]  beat;           // current 128-bit beat within block (0-3)
    logic [511:0] block_buf;     // latched block for streaming

    // Build initial state from subkey, counter, nonce96
    always_comb begin
        init_state = {
            nonce96,            // words 15-13: bits [511:416]
            ctr,                // word  12:    bits [415:384]
            subkey,             // words 11-4:  bits [383:128]
            C3, C2, C1, C0     // words  3-0:  bits [127:0]
        };
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fsm           <= IDLE;
            done          <= 1'b0;
            block_valid   <= 1'b0;
            core_start    <= 1'b0;
            m_axis_tvalid <= 1'b0;
            m_axis_tlast  <= 1'b0;
        end else begin
            done        <= 1'b0;
            block_valid <= 1'b0;
            core_start  <= 1'b0;

            case (fsm)
                IDLE: begin
                    m_axis_tvalid <= 1'b0;
                    if (start && |num_blocks) begin
                        ctr         <= start_ctr;
                        blocks_left <= num_blocks;
                        core_start  <= 1'b1;
                        fsm         <= COMPUTE;
                    end
                end

                COMPUTE: begin
                    if (core_done) begin
                        block_buf   <= core_out;
                        block_out   <= core_out;
                        block_valid <= 1'b1;
                        beat        <= 2'd0;
                        m_axis_tvalid <= 1'b1;
                        fsm         <= STREAM;
                    end
                end

                STREAM: begin
                    if (m_axis_tready) begin
                        if (beat == 2'd3) begin
                            m_axis_tvalid <= 1'b0;
                            m_axis_tlast  <= 1'b0;
                            if (blocks_left == 32'd1) begin
                                done <= 1'b1;
                                fsm  <= IDLE;
                            end else begin
                                blocks_left <= blocks_left - 32'd1;
                                ctr         <= ctr + 32'd1;
                                core_start  <= 1'b1;
                                fsm         <= COMPUTE;
                            end
                        end else begin
                            beat <= beat + 2'd1;
                            // Assert tlast one beat early so it's registered
                            // and lands on the final handshake
                            if (beat == 2'd2 && blocks_left == 32'd1)
                                m_axis_tlast <= 1'b1;
                        end
                    end
                end

                default: fsm <= IDLE;
            endcase
        end
    end

    // Mux the correct 128-bit slice of the buffered block onto tdata
    always_comb begin
        case (beat)
            2'd0: m_axis_tdata = block_buf[127:0];
            2'd1: m_axis_tdata = block_buf[255:128];
            2'd2: m_axis_tdata = block_buf[383:256];
            2'd3: m_axis_tdata = block_buf[511:384];
            default: m_axis_tdata = '0;
        endcase
    end

    assign m_axis_tkeep = 16'hFFFF;

endmodule

`default_nettype wire
