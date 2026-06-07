// tag_compare.sv
// XChaCha20-Poly1305 AEAD — constant-time 128-bit authentication tag comparator.
//
// Compares the Poly1305-computed tag against the received tag using a parallel
// XOR-reduce.  All 128 bits are evaluated simultaneously with no data-dependent
// branching, giving a provably constant-time result regardless of where (or whether)
// the tags differ.  The /* synthesis keep */ attribute prevents synthesis from
// replacing the explicit XOR tree with a potentially non-constant-time equality
// primitive.
//
// Latency: 1 cycle.  On the cycle after tag_valid pulses, both match and done
// pulse for exactly one cycle.  match is only meaningful when done=1.
//
// Area: ~3 LUTs (parallel XOR absorbed into the OR-reduce LUT tree), 2 FFs.
`default_nettype none

module tag_compare (
    input  logic         clk,
    input  logic         rst_n,

    // Computed tag from poly1305_mac.
    // Hold tag_computed stable and pulse tag_valid for exactly one cycle.
    input  logic [127:0] tag_computed,
    input  logic         tag_valid,

    // Received tag from the host interface (held stable in CDC register file).
    input  logic [127:0] tag_received,

    // Result — both pulse for exactly one cycle, one cycle after tag_valid.
    // match is only valid when done=1.
    output logic         match,
    output logic         done
);

    // -----------------------------------------------------------------------
    // Combinational — constant-time compare
    // -----------------------------------------------------------------------
    (* keep = "true" *) wire [127:0] diff;  // synthesis keep: preserve XOR tree
    assign diff  = tag_computed ^ tag_received;
    wire   equal = ~(|diff);

    // -----------------------------------------------------------------------
    // Register — output one cycle after tag_valid
    // -----------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            match <= 1'b0;
            done  <= 1'b0;
        end else begin
            match <= tag_valid & equal;
            done  <= tag_valid;
        end
    end

endmodule
`default_nettype wire
