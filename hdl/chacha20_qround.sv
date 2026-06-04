// chacha20_qround.sv
// RFC8439 §2.1 — ChaCha20 quarter-round, purely combinational, zero latency.
// All four rotation amounts (16, 12, 8, 7) map to wire rearrangements in FPGA
// fabric — no LUTs consumed for rotation.
`default_nettype none

module chacha20_qround (
    input  logic [31:0] a_in,
    input  logic [31:0] b_in,
    input  logic [31:0] c_in,
    input  logic [31:0] d_in,
    output logic [31:0] a_out,
    output logic [31:0] b_out,
    output logic [31:0] c_out,
    output logic [31:0] d_out
);
    logic [31:0] a1, b1, c1, d1, a2, b2, c2, d2;
    logic [31:0] xd1, xb1, xd2, xb2;

    // Step 1: a += b; d ^= a; d <<<= 16
    assign a1  = a_in + b_in;
    assign xd1 = d_in ^ a1;
    assign d1  = {xd1[15:0], xd1[31:16]};

    // Step 2: c += d; b ^= c; b <<<= 12
    assign c1  = c_in + d1;
    assign xb1 = b_in ^ c1;
    assign b1  = {xb1[19:0], xb1[31:20]};

    // Step 3: a += b; d ^= a; d <<<= 8
    assign a2  = a1 + b1;
    assign xd2 = d1 ^ a2;
    assign d2  = {xd2[23:0], xd2[31:24]};

    // Step 4: c += d; b ^= c; b <<<= 7
    assign c2  = c1 + d2;
    assign xb2 = b1 ^ c2;
    assign b2  = {xb2[24:0], xb2[31:25]};

    assign a_out = a2;
    assign b_out = b2;
    assign c_out = c2;
    assign d_out = d2;

endmodule

`default_nettype wire
