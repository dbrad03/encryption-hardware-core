// xor_stage.sv
// XChaCha20-Poly1305 AEAD — AXI4-Stream XOR stage.
//
// XORs two 128-bit AXI4-Stream inputs (keystream + plaintext) to produce
// ciphertext.  Bytes beyond the final beat's tkeep are zeroed to avoid
// leaking keystream past the message boundary.
//
// tkeep and tlast on the output are taken from the plaintext input.
// The keystream input always carries tkeep=16'hFFFF.
//
// DRAIN state: chacha20_keystream always emits complete 512-bit blocks
// (4 × 128-bit beats).  When plaintext ends mid-block — tlast arrives
// before beat 3 — this module enters DRAIN and silently consumes the
// remaining keystream beats until the block boundary (keystream tlast),
// then returns to PASS for the next AEAD operation.
//
// Handshake (PASS): output valid only when both inputs valid; each input
// asserts ready only when its peer is valid and downstream is ready.
// This is the standard AXI4-Stream join pattern; tready may depend on
// the opposite channel's tvalid (per AXI4-Stream spec §2.3, rule A3.2).
//
// Latency: zero (fully combinational datapath).
// Area: ~100 LUTs, 1 FF.  Critical path: < 1 ns (trivially 150 MHz).
`default_nettype none

module xor_stage (
    input  logic         clk,
    input  logic         rst_n,

    // Keystream slave — from chacha20_keystream.
    // tkeep is always 16'hFFFF; tlast on beat 3 of the last block.
    input  logic [127:0] s_axis_ks_tdata,
    input  logic  [15:0] s_axis_ks_tkeep,
    input  logic         s_axis_ks_tvalid,
    input  logic         s_axis_ks_tlast,
    output logic         s_axis_ks_tready,

    // Plaintext slave — from user / top-level controller.
    // tkeep = 16'hFFFF for all non-final beats; (1 << N) - 1 for a final
    // N-byte beat.  Caller must zero-pad the last beat to 16 bytes.
    input  logic [127:0] s_axis_pt_tdata,
    input  logic  [15:0] s_axis_pt_tkeep,
    input  logic         s_axis_pt_tvalid,
    input  logic         s_axis_pt_tlast,
    output logic         s_axis_pt_tready,

    // Ciphertext master — to poly1305_mac and/or user output path.
    // tkeep and tlast are sourced from the plaintext channel.
    output logic [127:0] m_axis_ct_tdata,
    output logic  [15:0] m_axis_ct_tkeep,
    output logic         m_axis_ct_tvalid,
    output logic         m_axis_ct_tlast,
    input  logic         m_axis_ct_tready
);

    // -----------------------------------------------------------------------
    // State — 1 bit
    // -----------------------------------------------------------------------
    typedef enum logic { PASS, DRAIN } fsm_e;
    fsm_e fsm;

    // -----------------------------------------------------------------------
    // Datapath — fully combinational, per-byte masked XOR
    // For bytes past tkeep, output zero rather than a raw keystream byte.
    // Icarus does not support variable-LHS part selects in always_comb, so
    // the byte mask is built via generate + assign (compile-time genvar).
    // -----------------------------------------------------------------------
    wire [127:0] keep_mask;
    genvar g;
    generate
        for (g = 0; g < 16; g++) begin : gen_keep_mask
            assign keep_mask[g*8 +: 8] = {8{s_axis_pt_tkeep[g]}};
        end
    endgenerate

    assign m_axis_ct_tdata = (s_axis_ks_tdata ^ s_axis_pt_tdata) & keep_mask;
    assign m_axis_ct_tkeep = s_axis_pt_tkeep;
    assign m_axis_ct_tlast = s_axis_pt_tlast;

    // -----------------------------------------------------------------------
    // Handshake — combinational
    // -----------------------------------------------------------------------
    assign m_axis_ct_tvalid = (fsm == PASS) && s_axis_ks_tvalid && s_axis_pt_tvalid;

    // PASS : accept each input only when its peer is valid and output is ready.
    // DRAIN: accept keystream unconditionally (draining); block plaintext.
    assign s_axis_ks_tready = (fsm == PASS) ? (m_axis_ct_tready && s_axis_pt_tvalid)
                                             : 1'b1;
    assign s_axis_pt_tready = (fsm == PASS) && m_axis_ct_tready && s_axis_ks_tvalid;

    // -----------------------------------------------------------------------
    // FSM
    // -----------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fsm <= PASS;
        end else begin
            case (fsm)
                PASS: begin
                    if (s_axis_ks_tvalid && s_axis_pt_tvalid && m_axis_ct_tready)
                        // Plaintext ended before the keystream block boundary.
                        // If both tlast arrive together, no stale beats remain.
                        if (s_axis_pt_tlast && !s_axis_ks_tlast)
                            fsm <= DRAIN;
                end
                DRAIN: begin
                    if (s_axis_ks_tvalid && s_axis_ks_tlast)
                        fsm <= PASS;
                end
                default: fsm <= PASS;
            endcase
        end
    end

endmodule
`default_nettype wire
