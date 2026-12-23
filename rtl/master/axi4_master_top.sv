// =============================================================================
// File       : axi4_master_top.sv
// Role       : 全双工双向 Stream <-> AXI4 流式 DMA 主控 IP 四层总顶层
// Hierarchy  :
//   axi4_master_top
//   ├── [1. 前端整形门控层] u_frontend_shaper (axi_dma_frontend.sv) : 4K拆包 + 滑动字节重排 + 宏观合并 + RAW/Drain
//   ├── [2. 独立写协议引擎] u_wr_core         (axi4_wr_core.sv)     : AW/W 双队列解耦发射 + Write Scoreboard 乱序 B
//   ├── [3. 独立读协议引擎] u_rd_core         (axi4_rd_core.sv)     : AR 队列 + Read ROB 乱序 & 拍级读交织重排
//   └── [4. 后级五通道打拍] u_skid_stage      (axi4_skid_stage.sv)  : 五通道全双向纯 FF 零气泡 Skid 切片层
// =============================================================================
module axi4_master_top #(
    parameter int unsigned ADDR_WIDTH        = 32,
    parameter int unsigned DATA_WIDTH        = 64,
    parameter int unsigned ID_WIDTH          = 4,
    parameter int unsigned LEN_BYTES_W       = 16,   // 宏观请求最大字节数位宽 (默认 64KB-1)
    parameter int unsigned MAX_OSD           = 4,    // 读写各自并发在途深度 (2 的幂, >= 2)
    parameter int unsigned MAX_BURST_BEATS   = 16,   // 单笔子突发拍数上限 (与 Read ROB 单槽匹配)
    parameter bit          ENABLE_SKID_SLICE = 1'b1, // 1=启用南向五通道双向全寄存切片, 0=直通旁路
    localparam int unsigned STRB_WIDTH       = DATA_WIDTH / 8
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // =========================================================================
    // 1. 系统低功耗 / 软复位优雅排空与状态监测接口
    // =========================================================================
    input  logic                    drain_req,
    output logic                    drain_ack,
    output logic                    raw_stall_mon,

    // =========================================================================
    // 2. 北向 S2MM 宏观写接口 (Stream-to-AXI4)
    // =========================================================================
    input  logic                    wr_req_valid,
    output logic                    wr_req_ready,
    input  logic [ID_WIDTH-1:0]     wr_req_id,
    input  logic [ADDR_WIDTH-1:0]   wr_req_addr,
    input  logic [LEN_BYTES_W-1:0]  wr_req_bytes,
    input  logic [2:0]              wr_req_size,
    input  logic [1:0]              wr_req_burst,
    input  logic                    wr_req_lock,
    input  logic [3:0]              wr_req_cache,
    input  logic [2:0]              wr_req_prot,
    input  logic [3:0]              wr_req_qos,

    input  logic                    wr_tx_valid,
    output logic                    wr_tx_ready,
    input  logic [DATA_WIDTH-1:0]   wr_tx_data,

    output logic                    wr_macro_done,
    output logic [ID_WIDTH-1:0]     wr_macro_done_id,
    output logic [1:0]              wr_macro_resp,
    output logic                    wr_sub_done,

    // =========================================================================
    // 3. 北向 MM2S 宏观读接口 (AXI4-to-Stream)
    // =========================================================================
    input  logic                    rd_req_valid,
    output logic                    rd_req_ready,
    input  logic [ID_WIDTH-1:0]     rd_req_id,
    input  logic [ADDR_WIDTH-1:0]   rd_req_addr,
    input  logic [LEN_BYTES_W-1:0]  rd_req_bytes,
    input  logic [2:0]              rd_req_size,
    input  logic [1:0]              rd_req_burst,
    input  logic                    rd_req_lock,
    input  logic [3:0]              rd_req_cache,
    input  logic [2:0]              rd_req_prot,
    input  logic [3:0]              rd_req_qos,

    output logic                    rd_rx_valid,
    input  logic                    rd_rx_ready,
    output logic [DATA_WIDTH-1:0]   rd_rx_data,
    output logic [STRB_WIDTH-1:0]   rd_rx_keep,
    output logic [1:0]              rd_rx_resp,
    output logic                    rd_rx_last,

    output logic                    rd_macro_done,
    output logic [1:0]              rd_macro_resp,
    output logic                    rd_sub_done,

    // =========================================================================
    // 4. 南向标准 AXI4 Master 五通道物理总线接口
    // =========================================================================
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

    // -------------------------------------------------------------------------
    // 层间互连信号：1. 前端整形层 <-> 2. 写协议引擎 / 3. 读协议引擎 <-> 4. 后级打拍层
    // -------------------------------------------------------------------------
    logic                    core_wr_cmd_valid, core_wr_cmd_ready;
    logic [ID_WIDTH-1:0]     core_wr_cmd_id;
    logic [ADDR_WIDTH-1:0]   core_wr_cmd_addr;
    logic [7:0]              core_wr_cmd_len;
    logic [2:0]              core_wr_cmd_size;
    logic [1:0]              core_wr_cmd_burst;
    logic                    core_wr_cmd_lock;
    logic [3:0]              core_wr_cmd_cache;
    logic [2:0]              core_wr_cmd_prot;
    logic [3:0]              core_wr_cmd_qos;

    logic                    core_wr_data_valid, core_wr_data_ready;
    logic [DATA_WIDTH-1:0]   core_wr_data;
    logic [STRB_WIDTH-1:0]   core_wr_strb;

    logic [ID_WIDTH-1:0]     wr_sub_done_id;
    logic [1:0]              wr_sub_done_resp;
    logic                    core_wr_idle;

    logic                    core_rd_cmd_valid, core_rd_cmd_ready;
    logic [ID_WIDTH-1:0]     core_rd_cmd_id;
    logic [ADDR_WIDTH-1:0]   core_rd_cmd_addr;
    logic [7:0]              core_rd_cmd_len;
    logic [2:0]              core_rd_cmd_size;
    logic [1:0]              core_rd_cmd_burst;
    logic                    core_rd_cmd_lock;
    logic [3:0]              core_rd_cmd_cache;
    logic [2:0]              core_rd_cmd_prot;
    logic [3:0]              core_rd_cmd_qos;

    logic                    rob_out_valid, rob_out_ready, rob_out_last;
    logic [DATA_WIDTH-1:0]   rob_out_data;
    logic [1:0]              rob_out_resp;
    logic                    core_rd_idle;

    logic [ID_WIDTH-1:0]     core_awid;
    logic [ADDR_WIDTH-1:0]   core_awaddr;
    logic [7:0]              core_awlen;
    logic [2:0]              core_awsize;
    logic [1:0]              core_awburst;
    logic                    core_awlock;
    logic [3:0]              core_awcache;
    logic [2:0]              core_awprot;
    logic [3:0]              core_awqos;
    logic                    core_awvalid, core_awready;

    logic [DATA_WIDTH-1:0]   core_wdata;
    logic [STRB_WIDTH-1:0]   core_wstrb;
    logic                    core_wlast;
    logic                    core_wvalid, core_wready;

    logic [ID_WIDTH-1:0]     core_bid;
    logic [1:0]              core_bresp;
    logic                    core_bvalid, core_bready;

    logic [ID_WIDTH-1:0]     core_arid;
    logic [ADDR_WIDTH-1:0]   core_araddr;
    logic [7:0]              core_arlen;
    logic [2:0]              core_arsize;
    logic [1:0]              core_arburst;
    logic                    core_arlock;
    logic [3:0]              core_arcache;
    logic [2:0]              core_arprot;
    logic [3:0]              core_arqos;
    logic                    core_arvalid, core_arready;

    logic [ID_WIDTH-1:0]     core_rid;
    logic [DATA_WIDTH-1:0]   core_rdata;
    logic [1:0]              core_rresp;
    logic                    core_rlast;
    logic                    core_rvalid, core_rready;

    // =========================================================================
    // 第 1 层：北向整形整流、跨读写系统门控与宏观完成合并层 (axi_dma_frontend)
    // =========================================================================
    axi_dma_frontend #(
        .ADDR_WIDTH      (ADDR_WIDTH),
        .DATA_WIDTH      (DATA_WIDTH),
        .ID_WIDTH        (ID_WIDTH),
        .LEN_BYTES_W     (LEN_BYTES_W),
        .MAX_OSD         (MAX_OSD),
        .MAX_BURST_BEATS (MAX_BURST_BEATS)
    ) u_frontend_shaper (
        .clk                (clk),
        .rst_n              (rst_n),
        .drain_req          (drain_req),
        .drain_ack          (drain_ack),
        .raw_stall_mon      (raw_stall_mon),
        .wr_req_valid       (wr_req_valid),
        .wr_req_ready       (wr_req_ready),
        .wr_req_id          (wr_req_id),
        .wr_req_addr        (wr_req_addr),
        .wr_req_bytes       (wr_req_bytes),
        .wr_req_size        (wr_req_size),
        .wr_req_burst       (wr_req_burst),
        .wr_req_lock        (wr_req_lock),
        .wr_req_cache       (wr_req_cache),
        .wr_req_prot        (wr_req_prot),
        .wr_req_qos         (wr_req_qos),
        .wr_tx_valid        (wr_tx_valid),
        .wr_tx_ready        (wr_tx_ready),
        .wr_tx_data         (wr_tx_data),
        .wr_macro_done      (wr_macro_done),
        .wr_macro_done_id   (wr_macro_done_id),
        .wr_macro_resp      (wr_macro_resp),
        .rd_req_valid       (rd_req_valid),
        .rd_req_ready       (rd_req_ready),
        .rd_req_id          (rd_req_id),
        .rd_req_addr        (rd_req_addr),
        .rd_req_bytes       (rd_req_bytes),
        .rd_req_size        (rd_req_size),
        .rd_req_burst      (rd_req_burst),
        .rd_req_lock        (rd_req_lock),
        .rd_req_cache       (rd_req_cache),
        .rd_req_prot        (rd_req_prot),
        .rd_req_qos         (rd_req_qos),
        .rd_rx_valid        (rd_rx_valid),
        .rd_rx_ready        (rd_rx_ready),
        .rd_rx_data         (rd_rx_data),
        .rd_rx_keep        (rd_rx_keep),
        .rd_rx_resp         (rd_rx_resp),
        .rd_rx_last         (rd_rx_last),
        .rd_macro_done      (rd_macro_done),
        .rd_macro_resp      (rd_macro_resp),
        .core_wr_cmd_valid  (core_wr_cmd_valid),
        .core_wr_cmd_ready  (core_wr_cmd_ready),
        .core_wr_cmd_id     (core_wr_cmd_id),
        .core_wr_cmd_addr   (core_wr_cmd_addr),
        .core_wr_cmd_len    (core_wr_cmd_len),
        .core_wr_cmd_size   (core_wr_cmd_size),
        .core_wr_cmd_burst  (core_wr_cmd_burst),
        .core_wr_cmd_lock   (core_wr_cmd_lock),
        .core_wr_cmd_cache  (core_wr_cmd_cache),
        .core_wr_cmd_prot   (core_wr_cmd_prot),
        .core_wr_cmd_qos    (core_wr_cmd_qos),
        .core_wr_data_valid (core_wr_data_valid),
        .core_wr_data_ready (core_wr_data_ready),
        .core_wr_data       (core_wr_data),
        .core_wr_strb       (core_wr_strb),
        .wr_sub_done        (wr_sub_done),
        .wr_sub_done_id     (wr_sub_done_id),
        .wr_sub_done_resp   (wr_sub_done_resp),
        .core_wr_idle       (core_wr_idle),
        .core_rd_cmd_valid  (core_rd_cmd_valid),
        .core_rd_cmd_ready  (core_rd_cmd_ready),
        .core_rd_cmd_id     (core_rd_cmd_id),
        .core_rd_cmd_addr   (core_rd_cmd_addr),
        .core_rd_cmd_len    (core_rd_cmd_len),
        .core_rd_cmd_size   (core_rd_cmd_size),
        .core_rd_cmd_burst  (core_rd_cmd_burst),
        .core_rd_cmd_lock   (core_rd_cmd_lock),
        .core_rd_cmd_cache  (core_rd_cmd_cache),
        .core_rd_cmd_prot   (core_rd_cmd_prot),
        .core_rd_cmd_qos    (core_rd_cmd_qos),
        .rob_out_valid      (rob_out_valid),
        .rob_out_ready      (rob_out_ready),
        .rob_out_data       (rob_out_data),
        .rob_out_resp       (rob_out_resp),
        .rob_out_last       (rob_out_last),
        .core_rd_idle       (core_rd_idle)
    );

    // =========================================================================
    // 第 2 层：独立 AXI4 写协议与乱序销账引擎 (axi4_wr_core: AW / W / B)
    // =========================================================================
    axi4_wr_core #(
        .ADDR_WIDTH (ADDR_WIDTH),
        .DATA_WIDTH (DATA_WIDTH),
        .ID_WIDTH   (ID_WIDTH),
        .MAX_OSD    (MAX_OSD)
    ) u_wr_core (
        .clk           (clk),
        .rst_n         (rst_n),
        .wr_cmd_valid  (core_wr_cmd_valid),
        .wr_cmd_ready  (core_wr_cmd_ready),
        .wr_cmd_id     (core_wr_cmd_id),
        .wr_cmd_addr   (core_wr_cmd_addr),
        .wr_cmd_len    (core_wr_cmd_len),
        .wr_cmd_size   (core_wr_cmd_size),
        .wr_cmd_burst  (core_wr_cmd_burst),
        .wr_cmd_lock   (core_wr_cmd_lock),
        .wr_cmd_cache  (core_wr_cmd_cache),
        .wr_cmd_prot   (core_wr_cmd_prot),
        .wr_cmd_qos    (core_wr_cmd_qos),
        .wr_data_valid (core_wr_data_valid),
        .wr_data_ready (core_wr_data_ready),
        .wr_data       (core_wr_data),
        .wr_strb       (core_wr_strb),
        .wr_done       (wr_sub_done),
        .wr_done_id    (wr_sub_done_id),
        .wr_done_resp  (wr_sub_done_resp),
        .wr_idle       (core_wr_idle),
        .m_axi_awid    (core_awid),    .m_axi_awaddr  (core_awaddr),
        .m_axi_awlen   (core_awlen),   .m_axi_awsize  (core_awsize),
        .m_axi_awburst (core_awburst), .m_axi_awlock  (core_awlock),
        .m_axi_awcache (core_awcache), .m_axi_awprot  (core_awprot),
        .m_axi_awqos   (core_awqos),   .m_axi_awvalid (core_awvalid),
        .m_axi_awready (core_awready),
        .m_axi_wdata   (core_wdata),   .m_axi_wstrb   (core_wstrb),
        .m_axi_wlast   (core_wlast),   .m_axi_wvalid  (core_wvalid),
        .m_axi_wready  (core_wready),
        .m_axi_bid     (core_bid),     .m_axi_bresp   (core_bresp),
        .m_axi_bvalid  (core_bvalid),  .m_axi_bready  (core_bready)
    );

    // =========================================================================
    // 第 3 层：独立 AXI4 读协议与乱序/交织重排引擎 (axi4_rd_core: AR / R)
    // =========================================================================
    axi4_rd_core #(
        .ADDR_WIDTH      (ADDR_WIDTH),
        .DATA_WIDTH      (DATA_WIDTH),
        .ID_WIDTH        (ID_WIDTH),
        .MAX_OSD         (MAX_OSD),
        .MAX_BURST_BEATS (MAX_BURST_BEATS)
    ) u_rd_core (
        .clk           (clk),
        .rst_n         (rst_n),
        .rd_cmd_valid  (core_rd_cmd_valid),
        .rd_cmd_ready  (core_rd_cmd_ready),
        .rd_cmd_id     (core_rd_cmd_id),
        .rd_cmd_addr   (core_rd_cmd_addr),
        .rd_cmd_len    (core_rd_cmd_len),
        .rd_cmd_size   (core_rd_cmd_size),
        .rd_cmd_burst  (core_rd_cmd_burst),
        .rd_cmd_lock   (core_rd_cmd_lock),
        .rd_cmd_cache  (core_rd_cmd_cache),
        .rd_cmd_prot   (core_rd_cmd_prot),
        .rd_cmd_qos    (core_rd_cmd_qos),
        .rd_data_valid (rob_out_valid),
        .rd_data_ready (rob_out_ready),
        .rd_data       (rob_out_data),
        .rd_resp       (rob_out_resp),
        .rd_last       (rob_out_last),
        .rd_done       (rd_sub_done),
        .rd_idle       (core_rd_idle),
        .m_axi_arid    (core_arid),    .m_axi_araddr  (core_araddr),
        .m_axi_arlen   (core_arlen),   .m_axi_arsize  (core_arsize),
        .m_axi_arburst (core_arburst), .m_axi_arlock  (core_arlock),
        .m_axi_arcache (core_arcache), .m_axi_arprot  (core_arprot),
        .m_axi_arqos   (core_arqos),   .m_axi_arvalid (core_arvalid),
        .m_axi_arready (core_arready),
        .m_axi_rid     (core_rid),     .m_axi_rdata   (core_rdata),
        .m_axi_rresp   (core_rresp),   .m_axi_rlast   (core_rlast),
        .m_axi_rvalid  (core_rvalid),  .m_axi_rready  (core_rready)
    );

    // =========================================================================
    // 第 4 层：南向后级五通道全双向零气泡打拍层 (axi4_skid_stage)
    // =========================================================================
    axi4_skid_stage #(
        .ADDR_WIDTH        (ADDR_WIDTH),
        .DATA_WIDTH        (DATA_WIDTH),
        .ID_WIDTH          (ID_WIDTH),
        .ENABLE_SKID_SLICE (ENABLE_SKID_SLICE)
    ) u_skid_stage (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_axi_awid    (core_awid),    .s_axi_awaddr  (core_awaddr),
        .s_axi_awlen   (core_awlen),   .s_axi_awsize  (core_awsize),
        .s_axi_awburst (core_awburst), .s_axi_awlock  (core_awlock),
        .s_axi_awcache (core_awcache), .s_axi_awprot  (core_awprot),
        .s_axi_awqos   (core_awqos),   .s_axi_awvalid (core_awvalid),
        .s_axi_awready (core_awready),
        .s_axi_wdata   (core_wdata),   .s_axi_wstrb   (core_wstrb),
        .s_axi_wlast   (core_wlast),   .s_axi_wvalid  (core_wvalid),
        .s_axi_wready  (core_wready),
        .s_axi_bid     (core_bid),     .s_axi_bresp   (core_bresp),
        .s_axi_bvalid  (core_bvalid),  .s_axi_bready  (core_bready),
        .s_axi_arid    (core_arid),    .s_axi_araddr  (core_araddr),
        .s_axi_arlen   (core_arlen),   .s_axi_arsize  (core_arsize),
        .s_axi_arburst (core_arburst), .s_axi_arlock  (core_arlock),
        .s_axi_arcache (core_arcache), .s_axi_arprot  (core_arprot),
        .s_axi_arqos   (core_arqos),   .s_axi_arvalid (core_arvalid),
        .s_axi_arready (core_arready),
        .s_axi_rid     (core_rid),     .s_axi_rdata   (core_rdata),
        .s_axi_rresp   (core_rresp),   .s_axi_rlast   (core_rlast),
        .s_axi_rvalid  (core_rvalid),  .s_axi_rready  (core_rready),
        .m_axi_awid    (m_axi_awid),   .m_axi_awaddr  (m_axi_awaddr),
        .m_axi_awlen   (m_axi_awlen),  .m_axi_awsize  (m_axi_awsize),
        .m_axi_awburst (m_axi_awburst),.m_axi_awlock  (m_axi_awlock),
        .m_axi_awcache (m_axi_awcache),.m_axi_awprot  (m_axi_awprot),
        .m_axi_awqos   (m_axi_awqos),  .m_axi_awvalid (m_axi_awvalid),
        .m_axi_awready (m_axi_awready),
        .m_axi_wdata   (m_axi_wdata),  .m_axi_wstrb   (m_axi_wstrb),
        .m_axi_wlast   (m_axi_wlast),  .m_axi_wvalid  (m_axi_wvalid),
        .m_axi_wready  (m_axi_wready),
        .m_axi_bid     (m_axi_bid),    .m_axi_bresp   (m_axi_bresp),
        .m_axi_bvalid  (m_axi_bvalid), .m_axi_bready  (m_axi_bready),
        .m_axi_arid    (m_axi_arid),   .m_axi_araddr  (m_axi_araddr),
        .m_axi_arlen   (m_axi_arlen),  .m_axi_arsize  (m_axi_arsize),
        .m_axi_arburst (m_axi_arburst),.m_axi_arlock  (m_axi_arlock),
        .m_axi_arcache (m_axi_arcache),.m_axi_arprot  (m_axi_arprot),
        .m_axi_arqos   (m_axi_arqos),  .m_axi_arvalid (m_axi_arvalid),
        .m_axi_arready (m_axi_arready),
        .m_axi_rid     (m_axi_rid),    .m_axi_rdata   (m_axi_rdata),
        .m_axi_rresp   (m_axi_rresp),  .m_axi_rlast   (m_axi_rlast),
        .m_axi_rvalid  (m_axi_rvalid), .m_axi_rready  (m_axi_rready)
    );

endmodule
