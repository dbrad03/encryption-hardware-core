// axis_skid.sv
// AXI4-Stream skid buffer (register slice) — fully registered master outputs,
// full-throughput, with correct tready backpressure (no dropped beats).
//
// Used to register the AEAD's m_axis output so the combinational datapath does
// not drive the output port directly (that path, plus the output-delay budget,
// was a timing limiter).  Two storage slots: the output register plus a skid
// register that catches the in-flight beat when the master side stalls.
`default_nettype none

module axis_skid #(
    parameter int DW = 128,
    parameter int KW = 16
) (
    input  wire          clk,
    input  wire          rst_n,

    // slave (input) side
    input  wire [DW-1:0] s_tdata,
    input  wire [KW-1:0] s_tkeep,
    input  wire          s_tlast,
    input  wire          s_tvalid,
    output wire          s_tready,

    // master (output) side — registered
    output wire [DW-1:0] m_tdata,
    output wire [KW-1:0] m_tkeep,
    output wire          m_tlast,
    output wire          m_tvalid,
    input  wire          m_tready
);
    localparam int PW = DW + KW + 1;
    wire [PW-1:0] s_pl = {s_tlast, s_tkeep, s_tdata};

    logic [PW-1:0] m_pl;   logic m_v;     // output register
    logic [PW-1:0] sk_pl;  logic sk_v;    // skid register

    // Can accept whenever the skid slot is empty.
    assign s_tready = ~sk_v;

    assign m_tvalid = m_v;
    assign {m_tlast, m_tkeep, m_tdata} = m_pl;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_v  <= 1'b0;
            sk_v <= 1'b0;
        end else begin
            if (~m_v || m_tready) begin
                // output slot is free (or draining this cycle): refill it from
                // the skid slot if occupied, else directly from the input.
                if (sk_v) begin
                    m_pl <= sk_pl;
                    m_v  <= 1'b1;
                    sk_v <= 1'b0;
                end else begin
                    m_pl <= s_pl;
                    m_v  <= s_tvalid;   // s_tready is 1 here (sk_v==0)
                end
            end else if (s_tvalid && s_tready) begin
                // output stalled and a beat is being accepted → park it in skid.
                sk_pl <= s_pl;
                sk_v  <= 1'b1;
            end
        end
    end

endmodule
`default_nettype wire
