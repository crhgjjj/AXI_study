// =============================================================================
// File       : axi4_master_p3_ooo.sv
// Role       : 多 ID 乱序读写核心顶层 (组合 u_wr_core 与 u_rd_core 双独立内核)
// Dependencies:
//   - rtl/master/axi4_wr_core.sv
//   - rtl/master/axi4_rd_core.sv
// =============================================================================
module axi4_master_p3_ooo #(
    parameter int unsigned ADDR_WIDTH      = 32,
    parameter int unsigned DATA_WIDTH      = 64,
    parameter int unsigned ID_WIDTH        = 4,
    parameter int unsigned MAX_OSD         = 4,
    parameter int unsigned MAX_BURST_BEATS = 16,
    localparam int unsigned STRB_WIDTH     = DATA_WIDTH / 8
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // 1. 北向写子突发接口
    input  logic                    wr_cmd_valid,
    output logic                    wr_cmd_ready,
    input  logic [ID_WIDTH-1:0]     wr_cmd_id,
    input  logic [ADDR_WIDTH-1:0]   wr_cmd_addr,
    input  logic [7:0]              wr_cmd_len,
    input  logic [2:0]              wr_cmd_size,
    input  logic [1:0]              wr_cmd_burst,
    input  logic                    wr_cmd_lock,
    input  logic [3:0]              wr_cmd_cache,
    input  logic [2:0]              wr_cmd_prot,
    input  logic [3:0]              wr_cmd_qos,

    input  logic                    wr_data_valid,
    output logic                    wr_data_ready,
    input  logic [DATA_WIDTH-1:0]   wr_data,
    input  logic [STRB_WIDTH-1:0]   wr_strb,

    output logic                    wr_done,
    output logic [ID_WIDTH-1:0]     wr_done_id,
    output logic [1:0]              wr_done_resp,
    output logic                    wr_idle,

    // 2. 北向读子突发接口
    input  logic                    rd_cmd_valid,
    output logic                    rd_cmd_ready,
    input  logic [ID_WIDTH-1:0]     rd_cmd_id,
    input  logic [ADDR_WIDTH-1:0]   rd_cmd_addr,
    input  logic [7:0]              rd_cmd_len,
    input  logic [2:0]              rd_cmd_size,
    input  logic [1:0]              rd_cmd_burst,
    input  logic                    rd_cmd_lock,
    input  logic [3:0]              rd_cmd_cache,
    input  logic [2:0]              rd_cmd_prot,
    input  logic [3:0]              rd_cmd_qos,

    output logic                    rd_data_valid,
    input  logic                    rd_data_ready,
    output logic [DATA_WIDTH-1:0]   rd_data,
    output logic [1:0]              rd_resp,
    output logic                    rd_last,

    output logic                    rd_done,
    output logic                    rd_idle,

    // 3. 南向标准 AXI4 Master 五通道接口
    output logic [ID_WIDTH-1:0]     m_axi_awid,
    output logic [ADDR_WIDTH-1:0]   m_axi_awaddr,
    output logic [7:0]              m_axi_awlen,
    output logic [2:0]              m_axi_awsize,
    output logic [1:0]              m_axi_awburst,
    output logic                    m_axi_awlock,
    output logic [3:0]              m_axi_awcache,
    output logic [2:0]              m_axi_awprot,
    output logic [3:0]              m_axi_awqos,
    output logic                    m_axi_awvalid,
    input  logic                    m_axi_awready,

    output logic [DATA_WIDTH-1:0]   m_axi_wdata,
    output logic [STRB_WIDTH-1:0]   m_axi_wstrb,
    output logic                    m_axi_wlast,
    output logic                    m_axi_wvalid,
    input  logic                    m_axi_wready,

    input  logic [ID_WIDTH-1:0]     m_axi_bid,
    input  logic [1:0]              m_axi_bresp,
    input  logic                    m_axi_bvalid,
    output logic                    m_axi_bready,

    output logic [ID_WIDTH-1:0]     m_axi_arid,
    output logic [ADDR_WIDTH-1:0]   m_axi_araddr,
    output logic [7:0]              m_axi_arlen,
    output logic [2:0]              m_axi_arsize,
    output logic [1:0]              m_axi_arburst,
    output logic                    m_axi_arlock,
    output logic [3:0]              m_axi_arcache,
    output logic [2:0]              m_axi_arprot,
    output logic [3:0]              m_axi_arqos,
    output logic                    m_axi_arvalid,
    input  logic                    m_axi_arready,

    input  logic [ID_WIDTH-1:0]     m_axi_rid,
    input  logic [DATA_WIDTH-1:0]   m_axi_rdata,
    input  logic [1:0]              m_axi_rresp,
    input  logic                    m_axi_rlast,
    input  logic                    m_axi_rvalid,
    output logic                    m_axi_rready
);

    // 1. 独立写协议与乱序销账内核 (AW / W / B)
    axi4_wr_core #(
        .ADDR_WIDTH (ADDR_WIDTH),
        .DATA_WIDTH (DATA_WIDTH),
        .ID_WIDTH   (ID_WIDTH),
        .MAX_OSD    (MAX_OSD)
    ) u_wr_core (
        .clk           (clk),
        .rst_n         (rst_n),
        .wr_cmd_valid  (wr_cmd_valid),
        .wr_cmd_ready  (wr_cmd_ready),
        .wr_cmd_id     (wr_cmd_id),
        .wr_cmd_addr   (wr_cmd_addr),
        .wr_cmd_len    (wr_cmd_len),
        .wr_cmd_size   (wr_cmd_size),
        .wr_cmd_burst  (wr_cmd_burst),
        .wr_cmd_lock   (wr_cmd_lock),
        .wr_cmd_cache  (wr_cmd_cache),
        .wr_cmd_prot   (wr_cmd_prot),
        .wr_cmd_qos    (wr_cmd_qos),
        .wr_data_valid (wr_data_valid),
        .wr_data_ready (wr_data_ready),
        .wr_data       (wr_data),
        .wr_strb       (wr_strb),
        .wr_done       (wr_done),
        .wr_done_id    (wr_done_id),
        .wr_done_resp  (wr_done_resp),
        .wr_idle       (wr_idle),
        .m_axi_awid    (m_axi_awid),    .m_axi_awaddr  (m_axi_awaddr),
        .m_axi_awlen   (m_axi_awlen),   .m_axi_awsize  (m_axi_awsize),
        .m_axi_awburst (m_axi_awburst), .m_axi_awlock  (m_axi_awlock),
        .m_axi_awcache (m_axi_awcache), .m_axi_awprot  (m_axi_awprot),
        .m_axi_awqos   (m_axi_awqos),   .m_axi_awvalid (m_axi_awvalid),
        .m_axi_awready (m_axi_awready),
        .m_axi_wdata   (m_axi_wdata),   .m_axi_wstrb   (m_axi_wstrb),
        .m_axi_wlast   (m_axi_wlast),   .m_axi_wvalid  (m_axi_wvalid),
        .m_axi_wready  (m_axi_wready),
        .m_axi_bid     (m_axi_bid),     .m_axi_bresp   (m_axi_bresp),
        .m_axi_bvalid  (m_axi_bvalid),  .m_axi_bready  (m_axi_bready)
    );

    // 2. 独立读协议与乱序/交织重排内核 (AR / R)
    axi4_rd_core #(
        .ADDR_WIDTH      (ADDR_WIDTH),
        .DATA_WIDTH      (DATA_WIDTH),
        .ID_WIDTH        (ID_WIDTH),
        .MAX_OSD         (MAX_OSD),
        .MAX_BURST_BEATS (MAX_BURST_BEATS)
    ) u_rd_core (
        .clk           (clk),
        .rst_n         (rst_n),
        .rd_cmd_valid  (rd_cmd_valid),
        .rd_cmd_ready  (rd_cmd_ready),
        .rd_cmd_id     (rd_cmd_id),
        .rd_cmd_addr   (rd_cmd_addr),
        .rd_cmd_len    (rd_cmd_len),
        .rd_cmd_size   (rd_cmd_size),
        .rd_cmd_burst  (rd_cmd_burst),
        .rd_cmd_lock   (rd_cmd_lock),
        .rd_cmd_cache  (rd_cmd_cache),
        .rd_cmd_prot   (rd_cmd_prot),
        .rd_cmd_qos    (rd_cmd_qos),
        .rd_data_valid (rd_data_valid),
        .rd_data_ready (rd_data_ready),
        .rd_data       (rd_data),
        .rd_resp       (rd_resp),
        .rd_last       (rd_last),
        .rd_done       (rd_done),
        .rd_idle       (rd_idle),
        .m_axi_arid    (m_axi_arid),    .m_axi_araddr  (m_axi_araddr),
        .m_axi_arlen   (m_axi_arlen),   .m_axi_arsize  (m_axi_arsize),
        .m_axi_arburst (m_axi_arburst), .m_axi_arlock  (m_axi_arlock),
        .m_axi_arcache (m_axi_arcache), .m_axi_arprot  (m_axi_arprot),
        .m_axi_arqos   (m_axi_arqos),   .m_axi_arvalid (m_axi_arvalid),
        .m_axi_arready (m_axi_arready),
        .m_axi_rid     (m_axi_rid),     .m_axi_rdata   (m_axi_rdata),
        .m_axi_rresp   (m_axi_rresp),   .m_axi_rlast   (m_axi_rlast),
        .m_axi_rvalid  (m_axi_rvalid),  .m_axi_rready  (m_axi_rready)
    );

endmodule
