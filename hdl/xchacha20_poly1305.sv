// xchacha20_poly1305.sv
// XChaCha20-Poly1305 AEAD core — RFC 8439 §2.8 seal/open over the XChaCha20
// cipher (draft-irtf-cfrg-xchacha-03 §2.3), with associated data.
//
// Wires the seven verified primitives into one authenticated-encryption engine
// driven by a control FSM.  Encrypt and decrypt share one datapath, selected by
// the `mode` input (0 = encrypt/seal, 1 = decrypt/open).  Bulk data flows in and
// out over AXI4-Stream (DMA-friendly); key/nonce/lengths/tag are parallel ports.
//
// ── Operation ───────────────────────────────────────────────────────────────
//   SUBKEY  : subkey   = HChaCha20(key, nonce[127:0])
//   POLYKEY : keystream pass 1 (counter 0, 1 block); the first 32 bytes are the
//             Poly1305 one-time key.  r = block[127:0] clamped (RFC 8439 §2.5.1),
//             s = block[255:128].  r and s are held stable for the whole message
//             (poly1305_mac re-latches them every block).
//   PROCESS : keystream pass 2 (counter 1, ceil(msg_len/64) blocks) → xor_stage.
//             A MAC-feed sequence frames the Poly1305 input exactly as RFC 8439
//             §2.8 requires:
//               FEED_AAD : AAD beats, last beat zero-padded, tkeep forced 0xFFFF
//               FEED_PAY : payload beats; each ciphertext beat is teed to both
//                          the output stream and Poly1305 (consumed only when
//                          BOTH are ready — Poly1305 paces the pipeline), last
//                          beat zero-padded, tkeep forced 0xFFFF
//               FEED_LEN : one synthesized beat {le64(aad_len), le64(msg_len)},
//                          tkeep 0xFFFF, Poly1305 tlast = 1
//             Every Poly1305 block is therefore a zero-padded *full* 16-byte
//             block; poly1305_mac's partial-block path is never exercised here.
//   TAGWAIT : encrypt — latch the computed tag to `tag`.
//             decrypt — feed tag + tag_received to tag_compare (constant-time).
//   VERIFY  : decrypt — latch the match result to auth_ok / auth_valid.
//
// ── Stream contract ─────────────────────────────────────────────────────────
//   Input  s_axis : the AAD segment (ceil(aad_len/16) beats) immediately
//                   followed by the payload segment (ceil(msg_len/16) beats).
//                   Each segment is beat-aligned — a beat never mixes AAD and
//                   payload bytes (AAD and payload arrive as separate DMA
//                   descriptors).  The final beat of each segment carries its
//                   valid byte count in tkeep; the core also derives counts from
//                   aad_len / msg_len.  Input tlast is not required.
//   Output m_axis : ciphertext (encrypt) or plaintext (decrypt), one beat per
//                   payload beat, real tkeep/tlast on the final beat.  On decrypt
//                   the plaintext is released *before* authentication completes —
//                   the host MUST check auth_ok before trusting it.
//
// Nonce packing: nonce[127:0] → HChaCha20; nonce96 = {nonce[191:128], 32'h0}.
`default_nettype none

module xchacha20_poly1305 (
    input  wire         clk,
    input  wire         rst_n,

    // ── Control / parameters — hold stable from start until done ────────────
    input  wire         start,         // one-cycle pulse to begin
    input  wire         mode,          // 0 = encrypt, 1 = decrypt
    input  wire [255:0] key,           // 256-bit key, byte 0 at [7:0]
    input  wire [191:0] nonce,         // 192-bit nonce, byte 0 at [7:0]
    input  wire [31:0]  aad_len,       // associated-data length in bytes
    input  wire [31:0]  msg_len,       // payload length in bytes
    input  wire [127:0] tag_received,  // received tag (decrypt verify)

    // ── Status ──────────────────────────────────────────────────────────────
    output logic         busy,
    output logic         done,          // one-cycle pulse on completion
    output logic [127:0] tag,           // computed tag (valid from done, encrypt)
    output logic         auth_ok,       // decrypt: received tag matched
    output logic         auth_valid,    // decrypt: auth_ok is meaningful

    // ── Input data stream (AAD then payload) — from DMA MM2S ────────────────
    input  wire [127:0] s_axis_tdata,
    input  wire [15:0]  s_axis_tkeep,
    input  wire         s_axis_tvalid,
    input  wire         s_axis_tlast,
    output logic         s_axis_tready,

    // ── Output data stream (ciphertext or plaintext) — to DMA S2MM ──────────
    output logic [127:0] m_axis_tdata,
    output logic [15:0]  m_axis_tkeep,
    output logic         m_axis_tvalid,
    output logic         m_axis_tlast,
    input  wire         m_axis_tready
);

    // RFC 8439 §2.5.1 r-clamp mask (little-endian 128-bit r).
    localparam logic [127:0] CLAMP = 128'h0ffffffc0ffffffc0ffffffc0fffffff;

    // -----------------------------------------------------------------------
    // Captured parameters
    // -----------------------------------------------------------------------
    logic [255:0] key_r;
    logic [191:0] nonce_r;
    logic [31:0]  aad_len_r, msg_len_r;
    logic         mode_r;
    logic [127:0] tag_received_r;
    logic [255:0] subkey_r;
    logic [127:0] r_r, s_r;
    logic [127:0] tag_reg;

    logic [31:0]  aad_beats;   // AAD beats remaining
    logic [31:0]  msg_beats;   // payload beats remaining

    wire is_last_aad = (aad_beats == 32'd1);
    wire is_last_pay = (msg_beats == 32'd1);

    // -----------------------------------------------------------------------
    // Final-beat keep masks (zero-pad the tail of a partial final beat)
    // -----------------------------------------------------------------------
    logic [4:0]  aad_last_bytes, pay_last_bytes;
    always_comb begin
        aad_last_bytes = (aad_len_r[3:0] == 4'd0) ? 5'd16 : {1'b0, aad_len_r[3:0]};
        pay_last_bytes = (msg_len_r[3:0] == 4'd0) ? 5'd16 : {1'b0, msg_len_r[3:0]};
    end
    wire [16:0] aad_keep_full = (17'd1 << aad_last_bytes) - 17'd1;
    wire [16:0] pay_keep_full = (17'd1 << pay_last_bytes) - 17'd1;
    wire [15:0] aad_last_keep = aad_keep_full[15:0];
    wire [15:0] pay_last_keep = pay_keep_full[15:0];

    // Expand the per-byte keep bits into 128-bit data masks (generate avoids
    // Icarus's variable part-select restriction — same idiom as xor_stage).
    wire [127:0] aad_dmask, pay_dmask;
    genvar gi;
    generate
        for (gi = 0; gi < 16; gi++) begin : gen_dmask
            assign aad_dmask[gi*8 +: 8] = {8{aad_last_keep[gi]}};
            assign pay_dmask[gi*8 +: 8] = {8{pay_last_keep[gi]}};
        end
    endgenerate

    // Poly1305 length block: le64(aad_len) ‖ le64(msg_len).
    wire [127:0] lenblock = {32'd0, msg_len_r, 32'd0, aad_len_r};

    // -----------------------------------------------------------------------
    // FSM
    // -----------------------------------------------------------------------
    typedef enum logic [3:0] {
        IDLE, SUBKEY, POLYKEY, FEED_AAD, FEED_PAY, FEED_LEN,
        TAGWAIT, CMP, VERIFY, FINISH
    } state_e;
    state_e state;

    // Submodule control pulses / latched args
    logic        hc_start;
    logic        ks_start;
    logic [31:0] ks_start_ctr, ks_num_blocks;

    // Payload-tee bookkeeping
    logic out_taken, mac_taken;

    // -----------------------------------------------------------------------
    // Submodule nets
    // -----------------------------------------------------------------------
    wire [255:0] hc_subkey;
    wire         hc_done;

    wire [511:0] ks_block_out;
    wire         ks_block_valid;
    wire         ks_done;
    wire [127:0] ks_tdata;
    wire [15:0]  ks_tkeep;
    wire         ks_tvalid, ks_tlast;
    logic        ks_tready;          // driven to keystream m_axis

    wire [127:0] xct_tdata;
    wire [15:0]  xct_tkeep;
    wire         xct_tvalid, xct_tlast;
    logic        xct_tready;
    wire         xor_pt_tready, xor_ks_tready;

    logic [127:0] poly_tdata;
    logic         poly_tvalid, poly_tlast;
    wire          poly_tready;
    wire [127:0]  poly_tag;
    wire          poly_tag_valid;

    wire          tc_match, tc_done;

    // -----------------------------------------------------------------------
    // Payload tee (FEED_PAY): each ciphertext beat fans out to the output
    // stream and Poly1305; xor_stage advances only when both have taken it.
    // While xct_tready is low the xor_stage inputs hold, so xct_tdata is stable.
    // -----------------------------------------------------------------------
    wire         mo_tready;                          // skid-buffer input-ready
    wire pay_ct_valid = xct_tvalid;                 // implies state==FEED_PAY
    wire out_offer    = pay_ct_valid && !out_taken;
    wire out_hs       = out_offer && mo_tready;      // mo_* = skid-buffer input
    wire mac_offer    = pay_ct_valid && !mac_taken;
    wire mac_hs       = mac_offer && poly_tready;
    wire out_ok       = out_taken || out_hs;
    wire mac_ok       = mac_taken || mac_hs;
    wire pay_advance  = pay_ct_valid && out_ok && mac_ok;

    // -----------------------------------------------------------------------
    // Datapath routing
    // -----------------------------------------------------------------------
    // Output stream — the tee drives the skid-buffer input (mo_*); the skid
    // buffer (below) registers the external m_axis port so the combinational
    // datapath never drives the output directly (timing).
    wire         mo_tvalid = out_offer;
    wire [127:0] mo_tdata  = xct_tdata;
    wire [15:0]  mo_tkeep  = xct_tkeep;
    wire         mo_tlast  = xct_tlast;

    axis_skid #(.DW(128), .KW(16)) u_oskid (
        .clk(clk), .rst_n(rst_n),
        .s_tdata(mo_tdata), .s_tkeep(mo_tkeep), .s_tlast(mo_tlast),
        .s_tvalid(mo_tvalid), .s_tready(mo_tready),
        .m_tdata(m_axis_tdata), .m_tkeep(m_axis_tkeep), .m_tlast(m_axis_tlast),
        .m_tvalid(m_axis_tvalid), .m_tready(m_axis_tready)
    );

    // Input stream ready — routed to Poly1305 (AAD) or xor_stage (payload).
    always_comb begin
        unique case (state)
            FEED_AAD: s_axis_tready = poly_tready;
            FEED_PAY: s_axis_tready = xor_pt_tready;
            default:  s_axis_tready = 1'b0;
        endcase
    end

    // Poly1305 input mux.
    always_comb begin
        poly_tdata  = '0;
        poly_tvalid = 1'b0;
        poly_tlast  = 1'b0;
        unique case (state)
            FEED_AAD: begin
                poly_tdata  = is_last_aad ? (s_axis_tdata & aad_dmask) : s_axis_tdata;
                poly_tvalid = s_axis_tvalid;
            end
            FEED_PAY: begin
                // encrypt: MAC the ciphertext from xor_stage (already tail-zeroed).
                // decrypt: MAC the input ciphertext (tail-zeroed here).
                poly_tdata  = mode_r ? (is_last_pay ? (s_axis_tdata & pay_dmask)
                                                    : s_axis_tdata)
                                     : xct_tdata;
                poly_tvalid = mac_offer;
            end
            FEED_LEN: begin
                poly_tdata  = lenblock;
                poly_tvalid = 1'b1;
                poly_tlast  = 1'b1;
            end
            default: ;
        endcase
    end

    // keystream m_axis ready: discard during POLYKEY (pass 1), otherwise follow
    // xor_stage (covers FEED_PAY consumption and the post-payload DRAIN tail).
    assign ks_tready  = (state == POLYKEY) ? 1'b1 : xor_ks_tready;
    // xor_stage consumes the keystream only while paired with payload; xor_stage
    // gates on pt_tvalid so connecting ks_tvalid in every state is safe.
    assign xct_tready = pay_advance;

    // -----------------------------------------------------------------------
    // Submodule instances
    // -----------------------------------------------------------------------
    hchacha20 u_hchacha (
        .clk           (clk),
        .rst_n         (rst_n),
        .key           (key_r),
        .nonce_first16 (nonce_r[127:0]),
        .start         (hc_start),
        .subkey        (hc_subkey),
        .done          (hc_done)
    );

    chacha20_keystream_pipe u_ks (
        .clk           (clk),
        .rst_n         (rst_n),
        .subkey        (subkey_r),
        .nonce96       ({nonce_r[191:128], 32'h0}),
        .start_ctr     (ks_start_ctr),
        .num_blocks    (ks_num_blocks),
        .start         (ks_start),
        .done          (ks_done),
        .block_out     (ks_block_out),
        .block_valid   (ks_block_valid),
        .m_axis_tdata  (ks_tdata),
        .m_axis_tkeep  (ks_tkeep),
        .m_axis_tvalid (ks_tvalid),
        .m_axis_tlast  (ks_tlast),
        .m_axis_tready (ks_tready)
    );

    xor_stage u_xor (
        .clk              (clk),
        .rst_n            (rst_n),
        .s_axis_ks_tdata  (ks_tdata),
        .s_axis_ks_tkeep  (ks_tkeep),
        .s_axis_ks_tvalid (ks_tvalid),
        .s_axis_ks_tlast  (ks_tlast),
        .s_axis_ks_tready (xor_ks_tready),
        .s_axis_pt_tdata  (s_axis_tdata),
        .s_axis_pt_tkeep  (is_last_pay ? pay_last_keep : 16'hFFFF),
        .s_axis_pt_tvalid ((state == FEED_PAY) && s_axis_tvalid),
        .s_axis_pt_tlast  (is_last_pay),
        .s_axis_pt_tready (xor_pt_tready),
        .m_axis_ct_tdata  (xct_tdata),
        .m_axis_ct_tkeep  (xct_tkeep),
        .m_axis_ct_tvalid (xct_tvalid),
        .m_axis_ct_tlast  (xct_tlast),
        .m_axis_ct_tready (xct_tready)
    );

    poly1305_mac u_poly (
        .clk           (clk),
        .rst_n         (rst_n),
        .r             (r_r),
        .s             (s_r),
        .s_axis_tdata  (poly_tdata),
        .s_axis_tkeep  (16'hFFFF),
        .s_axis_tvalid (poly_tvalid),
        .s_axis_tlast  (poly_tlast),
        .s_axis_tready (poly_tready),
        .tag           (poly_tag),
        .tag_valid     (poly_tag_valid)
    );

    tag_compare u_tc (
        .clk          (clk),
        .rst_n        (rst_n),
        .tag_computed (tag_reg),
        .tag_valid    (state == CMP),
        .tag_received (tag_received_r),
        .match        (tc_match),
        .done         (tc_done)
    );

    assign tag = tag_reg;

    // -----------------------------------------------------------------------
    // Control FSM
    // -----------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= IDLE;
            busy       <= 1'b0;
            done       <= 1'b0;
            auth_ok    <= 1'b0;
            auth_valid <= 1'b0;
            hc_start   <= 1'b0;
            ks_start   <= 1'b0;
            out_taken  <= 1'b0;
            mac_taken  <= 1'b0;
        end else begin
            done     <= 1'b0;
            hc_start <= 1'b0;
            ks_start <= 1'b0;

            unique case (state)
                IDLE: begin
                    if (start) begin
                        key_r          <= key;
                        nonce_r        <= nonce;
                        aad_len_r      <= aad_len;
                        msg_len_r      <= msg_len;
                        mode_r         <= mode;
                        tag_received_r <= tag_received;
                        aad_beats      <= (aad_len + 32'd15) >> 4;
                        msg_beats      <= (msg_len + 32'd15) >> 4;
                        auth_ok        <= 1'b0;
                        auth_valid     <= 1'b0;
                        out_taken      <= 1'b0;
                        mac_taken      <= 1'b0;
                        busy           <= 1'b1;
                        hc_start       <= 1'b1;
                        state          <= SUBKEY;
                    end
                end

                SUBKEY: begin
                    if (hc_done) begin
                        subkey_r      <= hc_subkey;
                        ks_start      <= 1'b1;       // pass 1: Poly1305 key
                        ks_start_ctr  <= 32'd0;
                        ks_num_blocks <= 32'd1;
                        state         <= POLYKEY;
                    end
                end

                POLYKEY: begin
                    if (ks_block_valid) begin
                        r_r <= ks_block_out[127:0] & CLAMP;
                        s_r <= ks_block_out[255:128];
                    end
                    if (ks_done) begin
                        if (msg_len_r != 32'd0) begin
                            ks_start      <= 1'b1;   // pass 2: payload keystream
                            ks_start_ctr  <= 32'd1;
                            ks_num_blocks <= (msg_len_r + 32'd63) >> 6;
                        end
                        if      (aad_len_r != 32'd0) state <= FEED_AAD;
                        else if (msg_len_r != 32'd0) state <= FEED_PAY;
                        else                         state <= FEED_LEN;
                    end
                end

                FEED_AAD: begin
                    if (s_axis_tvalid && poly_tready) begin
                        aad_beats <= aad_beats - 32'd1;
                        if (is_last_aad) begin
                            if (msg_len_r != 32'd0) state <= FEED_PAY;
                            else                    state <= FEED_LEN;
                        end
                    end
                end

                FEED_PAY: begin
                    if (out_hs) out_taken <= 1'b1;
                    if (mac_hs) mac_taken <= 1'b1;
                    if (pay_advance) begin
                        out_taken <= 1'b0;
                        mac_taken <= 1'b0;
                        msg_beats <= msg_beats - 32'd1;
                        if (is_last_pay)
                            state <= FEED_LEN;
                    end
                end

                FEED_LEN: begin
                    if (poly_tready)        // lenblock accepted
                        state <= TAGWAIT;
                end

                TAGWAIT: begin
                    if (poly_tag_valid) begin
                        tag_reg <= poly_tag;
                        if (mode_r) state <= CMP;
                        else        state <= FINISH;
                    end
                end

                CMP: begin                  // pulse tag_compare (tag_valid)
                    state <= VERIFY;
                end

                VERIFY: begin
                    if (tc_done) begin
                        auth_ok    <= tc_match;
                        auth_valid <= 1'b1;
                        state      <= FINISH;
                    end
                end

                FINISH: begin
                    done  <= 1'b1;
                    busy  <= 1'b0;
                    state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
