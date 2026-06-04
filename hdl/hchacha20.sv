// hchacha20.sv
// XCHACHA §2.2 — HChaCha20 subkey derivation.
//
// Derives a 256-bit subkey from a 256-bit key and the first 16 bytes of the
// 192-bit XChaCha20 nonce.  Used once per message to produce the per-message
// ChaCha20 key fed into the keystream and Poly1305 key generation.
//
// Identical to ChaCha20 except:
//   1. Words 12-15 of the initial state are all nonce (no counter slot).
//   2. The 20-round permutation output is NOT added back to the initial state.
//   3. The output is words [0:3] concatenated with words [12:15] — 256 bits.
//
// Initial state layout:
//   [  0: 3] constants: 0x61707865 0x3320646e 0x79622d32 0x6b206574
//   [ 4:11] key bytes 0-31 as eight LE 32-bit words
//   [12:15] nonce_first16 bytes 0-15 as four LE 32-bit words
//
// Handshake: assert start for one cycle with key and nonce_first16 stable.
// done pulses high for one cycle; subkey is valid that same cycle.
// Latency: 42 cycles (same as chacha20_core — see chacha20_core.sv).
`default_nettype none

module hchacha20 (
    input  logic         clk,
    input  logic         rst_n,
    input  logic [255:0] key,           // 256-bit key, byte 0 at [7:0]
    input  logic [127:0] nonce_first16, // first 16 bytes of XChaCha20 nonce, byte 0 at [7:0]
    input  logic         start,
    output logic [255:0] subkey,        // derived subkey, byte 0 at [7:0]
    output logic         done
);

    // ChaCha20 constants: "expand 32-byte k" as four LE 32-bit words
    localparam logic [31:0] C0 = 32'h61707865;
    localparam logic [31:0] C1 = 32'h3320646e;
    localparam logic [31:0] C2 = 32'h79622d32;
    localparam logic [31:0] C3 = 32'h6b206574;

    // Construct the 512-bit initial state
    // Words 0-3:  constants
    // Words 4-11: key (eight 32-bit LE words)
    // Words 12-15: nonce_first16 (four 32-bit LE words) — no counter
    logic [511:0] init_state;
    assign init_state = {
        nonce_first16,  // words 15-12: bits [511:384]
        key,            // words 11-4:  bits [383:128]
        C3, C2, C1, C0 // words 3-0:   bits [127:0]
    };

    // Core runs 20 rounds with no final addition (XCHACHA §2.2)
    logic [511:0] out_state;
    logic         core_done;

    chacha20_core #(.FINAL_ADD(1'b0)) core (
        .clk        (clk),
        .rst_n      (rst_n),
        .init_state (init_state),
        .start      (start),
        .out_state  (out_state),
        .done       (core_done)
    );

    // Extract words [0:3] and [12:15] from post-round state
    // subkey[127:0]   = words 0-3  = out_state[127:0]
    // subkey[255:128] = words 12-15 = out_state[511:384]
    assign subkey = {out_state[511:384], out_state[127:0]};
    assign done   = core_done;

endmodule

`default_nettype wire
