// xchacha20_poly1305_axil.sv
// AXI4-Lite control/status wrapper for the XChaCha20-Poly1305 AEAD core.
//
// A thin register file that a Zynq PS-side host (e.g. a Rust userspace driver)
// programs to drive one AEAD operation.  Bulk data does NOT cross this
// interface — plaintext/ciphertext flow over the AXI4-Stream ports, which are
// passed straight through to the core (and on to an AXI DMA in the block
// design).  Only control, status, key, nonce, lengths and the 128-bit tag are
// exchanged here.
//
// All clamping / framing lives in the core; this module is a pure register file
// plus a standard AXI4-Lite slave handshake.  See docs/REGISTER_MAP.md for the
// host-facing contract.
//
// Register map (32-bit, little-endian, byte offsets):
//   0x00 CTRL    W   bit0 start (self-clearing), bit1 mode (0=enc, 1=dec)
//   0x04 STATUS  R   bit0 done, bit1 busy, bit2 auth_ok, bit3 auth_valid
//   0x08 KEY0    W   key word 0 (bytes 0-3) … 0x24 KEY7 (bytes 28-31)
//   0x28 NONCE0  W   nonce word 0 (bytes 0-3) … 0x3C NONCE5 (bytes 20-23)
//   0x40 AAD_LEN W   associated-data length in bytes
//   0x44 MSG_LEN W   payload length in bytes
//   0x50 TAG0    R/W tag word 0 (bytes 0-3) … 0x5C TAG3 (bytes 12-15)
//                    write before start (decrypt: received tag);
//                    read after done  (encrypt: computed tag)
`default_nettype none

// Address ports are a fixed 8 bits, which covers the 0x00..0x5C register space
// (the slave decodes only awaddr[7:2] / araddr[7:2]; an AXI interconnect adapts
// wider host addresses down to this range).
//
// Note: input ports are declared `input wire` (not `input logic`). Under
// `default_nettype none`, an input port with only a data type has net *kind* but
// no explicit net *type*, which Vivado rejects ([Synth 8-6735]); `wire` makes it
// explicit. Outputs stay `logic` (variable kind). This applies to every module.
module xchacha20_poly1305_axil (
    // ── AXI4-Lite clock / reset ─────────────────────────────────────────────
    input  wire                  s_axi_aclk,
    input  wire                  s_axi_aresetn,

    // ── AXI4-Lite write address / data / response ──────────────────────────
    input  wire [7:0]            s_axi_awaddr,
    input  wire                  s_axi_awvalid,
    output logic                  s_axi_awready,
    input  wire [31:0]           s_axi_wdata,
    input  wire [3:0]            s_axi_wstrb,
    input  wire                  s_axi_wvalid,
    output logic                  s_axi_wready,
    output logic [1:0]            s_axi_bresp,
    output logic                  s_axi_bvalid,
    input  wire                  s_axi_bready,

    // ── AXI4-Lite read address / data ──────────────────────────────────────
    input  wire [7:0]            s_axi_araddr,
    input  wire                  s_axi_arvalid,
    output logic                  s_axi_arready,
    output logic [31:0]           s_axi_rdata,
    output logic [1:0]            s_axi_rresp,
    output logic                  s_axi_rvalid,
    input  wire                  s_axi_rready,

    // ── AXI4-Stream data path (passed through to the core) ─────────────────
    input  wire [127:0]          s_axis_tdata,
    input  wire [15:0]           s_axis_tkeep,
    input  wire                  s_axis_tvalid,
    input  wire                  s_axis_tlast,
    output logic                  s_axis_tready,

    output logic [127:0]          m_axis_tdata,
    output logic [15:0]           m_axis_tkeep,
    output logic                  m_axis_tvalid,
    output logic                  m_axis_tlast,
    input  wire                  m_axis_tready
);

    // Register byte offsets (word-aligned).
    localparam logic [7:0] A_CTRL    = 8'h00;
    localparam logic [7:0] A_STATUS  = 8'h04;
    localparam logic [7:0] A_KEY0    = 8'h08;   // 0x08..0x24
    localparam logic [7:0] A_NONCE0  = 8'h28;   // 0x28..0x3C
    localparam logic [7:0] A_AAD_LEN = 8'h40;
    localparam logic [7:0] A_MSG_LEN = 8'h44;
    localparam logic [7:0] A_TAG0    = 8'h50;   // 0x50..0x5C

    // -----------------------------------------------------------------------
    // Register storage
    // -----------------------------------------------------------------------
    logic [31:0] key_regs   [8];
    logic [31:0] nonce_regs [6];
    logic [31:0] tag_regs   [4];
    logic [31:0] aad_len_reg, msg_len_reg;
    logic        mode_reg;
    logic        done_sticky;

    // -----------------------------------------------------------------------
    // Core instance
    // -----------------------------------------------------------------------
    logic         core_start;
    wire          core_busy, core_done;
    wire [127:0]  core_tag;
    wire          core_auth_ok, core_auth_valid;

    wire [255:0] core_key   = {key_regs[7], key_regs[6], key_regs[5], key_regs[4],
                               key_regs[3], key_regs[2], key_regs[1], key_regs[0]};
    wire [191:0] core_nonce = {nonce_regs[5], nonce_regs[4], nonce_regs[3],
                               nonce_regs[2], nonce_regs[1], nonce_regs[0]};
    wire [127:0] core_tagrx = {tag_regs[3], tag_regs[2], tag_regs[1], tag_regs[0]};

    xchacha20_poly1305 u_core (
        .clk           (s_axi_aclk),
        .rst_n         (s_axi_aresetn),
        .start         (core_start),
        .mode          (mode_reg),
        .key           (core_key),
        .nonce         (core_nonce),
        .aad_len       (aad_len_reg),
        .msg_len       (msg_len_reg),
        .tag_received  (core_tagrx),
        .busy          (core_busy),
        .done          (core_done),
        .tag           (core_tag),
        .auth_ok       (core_auth_ok),
        .auth_valid    (core_auth_valid),
        .s_axis_tdata  (s_axis_tdata),
        .s_axis_tkeep  (s_axis_tkeep),
        .s_axis_tvalid (s_axis_tvalid),
        .s_axis_tlast  (s_axis_tlast),
        .s_axis_tready (s_axis_tready),
        .m_axis_tdata  (m_axis_tdata),
        .m_axis_tkeep  (m_axis_tkeep),
        .m_axis_tvalid (m_axis_tvalid),
        .m_axis_tlast  (m_axis_tlast),
        .m_axis_tready (m_axis_tready)
    );

    // -----------------------------------------------------------------------
    // AXI4-Lite write channel
    // -----------------------------------------------------------------------
    typedef enum logic [1:0] { W_IDLE, W_RESP } wstate_e;
    wstate_e wstate;

    wire        wr_fire = (wstate == W_IDLE) && s_axi_awvalid && s_axi_wvalid;
    wire [7:0]  wr_addr = {s_axi_awaddr[7:2], 2'b00};

    integer wi;
    always_ff @(posedge s_axi_aclk or negedge s_axi_aresetn) begin
        if (!s_axi_aresetn) begin
            wstate        <= W_IDLE;
            s_axi_awready <= 1'b0;
            s_axi_wready  <= 1'b0;
            s_axi_bvalid  <= 1'b0;
            s_axi_bresp   <= 2'b00;
            core_start    <= 1'b0;
            mode_reg      <= 1'b0;
            aad_len_reg   <= 32'd0;
            msg_len_reg   <= 32'd0;
            done_sticky   <= 1'b0;
            for (wi = 0; wi < 8; wi++) key_regs[wi]   <= 32'd0;
            for (wi = 0; wi < 6; wi++) nonce_regs[wi] <= 32'd0;
            for (wi = 0; wi < 4; wi++) tag_regs[wi]   <= 32'd0;
        end else begin
            core_start <= 1'b0;   // start is a one-cycle pulse

            // Completion: latch sticky done and capture computed tag.
            if (core_done) begin
                done_sticky <= 1'b1;
                tag_regs[0] <= core_tag[31:0];
                tag_regs[1] <= core_tag[63:32];
                tag_regs[2] <= core_tag[95:64];
                tag_regs[3] <= core_tag[127:96];
            end

            case (wstate)
                W_IDLE: begin
                    if (wr_fire) begin
                        s_axi_awready <= 1'b1;
                        s_axi_wready  <= 1'b1;
                        s_axi_bvalid  <= 1'b1;
                        s_axi_bresp   <= 2'b00;
                        wstate        <= W_RESP;

                        case (wr_addr)
                            A_CTRL: begin
                                mode_reg <= s_axi_wdata[1];
                                if (s_axi_wdata[0]) begin
                                    core_start  <= 1'b1;     // launch operation
                                    done_sticky <= 1'b0;     // clear prior status
                                end
                            end
                            A_AAD_LEN: aad_len_reg <= s_axi_wdata;
                            A_MSG_LEN: msg_len_reg <= s_axi_wdata;
                            default: begin
                                if (wr_addr >= A_KEY0 && wr_addr <= 8'h24)
                                    key_regs[(wr_addr - A_KEY0) >> 2] <= s_axi_wdata;
                                else if (wr_addr >= A_NONCE0 && wr_addr <= 8'h3C)
                                    nonce_regs[(wr_addr - A_NONCE0) >> 2] <= s_axi_wdata;
                                else if (wr_addr >= A_TAG0 && wr_addr <= 8'h5C)
                                    tag_regs[(wr_addr - A_TAG0) >> 2] <= s_axi_wdata;
                            end
                        endcase
                    end
                end

                W_RESP: begin
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b0;
                    if (s_axi_bready && s_axi_bvalid) begin
                        s_axi_bvalid <= 1'b0;
                        wstate       <= W_IDLE;
                    end
                end

                default: wstate <= W_IDLE;
            endcase
        end
    end

    // -----------------------------------------------------------------------
    // AXI4-Lite read channel
    // -----------------------------------------------------------------------
    typedef enum logic [1:0] { R_IDLE, R_RESP } rstate_e;
    rstate_e rstate;
    logic [7:0] rd_addr;

    wire [31:0] status_word = {28'd0, core_auth_valid, core_auth_ok,
                               core_busy, done_sticky};

    always_ff @(posedge s_axi_aclk or negedge s_axi_aresetn) begin
        if (!s_axi_aresetn) begin
            rstate        <= R_IDLE;
            s_axi_arready <= 1'b0;
            s_axi_rvalid  <= 1'b0;
            s_axi_rresp   <= 2'b00;
            s_axi_rdata   <= 32'd0;
        end else begin
            case (rstate)
                R_IDLE: begin
                    if (s_axi_arvalid) begin
                        s_axi_arready <= 1'b1;
                        rd_addr       <= {s_axi_araddr[7:2], 2'b00};
                        rstate        <= R_RESP;
                    end
                end

                R_RESP: begin
                    s_axi_arready <= 1'b0;
                    s_axi_rvalid  <= 1'b1;
                    s_axi_rresp   <= 2'b00;
                    case (rd_addr)
                        A_STATUS:  s_axi_rdata <= status_word;
                        A_AAD_LEN: s_axi_rdata <= aad_len_reg;
                        A_MSG_LEN: s_axi_rdata <= msg_len_reg;
                        default: begin
                            if (rd_addr >= A_TAG0 && rd_addr <= 8'h5C)
                                s_axi_rdata <= tag_regs[(rd_addr - A_TAG0) >> 2];
                            else
                                s_axi_rdata <= 32'd0;
                        end
                    endcase
                    if (s_axi_rready && s_axi_rvalid) begin
                        s_axi_rvalid <= 1'b0;
                        rstate       <= R_IDLE;
                    end
                end

                default: rstate <= R_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
