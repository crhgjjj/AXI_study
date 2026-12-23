// =============================================================================
// File       : axi4_skid_stage.sv
// Role       : 第 4 层 — 南向后级五通道全双向零气泡打拍层 (5-Channel AXI4 Skid Slice Stage)
// Dependency : rtl/common/axi_skid_slice.sv
// Note       : ENABLE_SKID_SLICE=1 时五通道双向输出全为纯触发器 (零组合穿透, 0 气泡);
//              ENABLE_SKID_SLICE=0 时零延迟直通旁路。可作为通用 AXI4 Register Slice 复用。
// =============================================================================
module axi4_skid_stage #(
    parameter int unsigned ADDR_WIDTH        = 32,
    parameter int unsigned DATA_WIDTH        = 64,
    parameter int unsigned ID_WIDTH          = 4,
    parameter bit          ENABLE_SKID_SLICE = 1'b1,
    localparam int unsigned STRB_WIDTH       = DATA_WIDTH / 8
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // 1. 上游侧 (连接内部写协议引擎 u_wr_core 与读协议引擎 u_rd_core)
    input  logic [ID_WIDTH-1:0]     s_axi_awid,
    input  logic [ADDR_WIDTH-1:0]   s_axi_awaddr,
    input  logic [7:0]              s_axi_awlen,
    input  logic [2:0]              s_axi_awsize,
    input  logic [1:0]              s_axi_awburst,
    input  logic                    s_axi_awlock,
    input  logic [3:0]              s_axi_awcache,
    input  logic [2:0]              s_axi_awprot,
    input  logic [3:0]              s_axi_awqos,
    input  logic                    s_axi_awvalid,
    output logic                    s_axi_awready,

    input  logic [DATA_WIDTH-1:0]   s_axi_wdata,
    input  logic [STRB_WIDTH-1:0]   s_axi_wstrb,
    input  logic                    s_axi_wlast,
    input  logic                    s_axi_wvalid,
    output logic                    s_axi_wready,

    output logic [ID_WIDTH-1:0]     s_axi_bid,
    output logic [1:0]              s_axi_bresp,
    output logic                    s_axi_bvalid,
    input  logic                    s_axi_bready,

    input  logic [ID_WIDTH-1:0]     s_axi_arid,
    input  logic [ADDR_WIDTH-1:0]   s_axi_araddr,
    input  logic [7:0]              s_axi_arlen,
    input  logic [2:0]              s_axi_arsize,
    input  logic [1:0]              s_axi_arburst,
    input  logic                    s_axi_arlock,
    input  logic [3:0]              s_axi_arcache,
    input  logic [2:0]              s_axi_arprot,
    input  logic [3:0]              s_axi_arqos,
    input  logic                    s_axi_arvalid,
    output logic                    s_axi_arready,

    output logic [ID_WIDTH-1:0]     s_axi_rid,
    output logic [DATA_WIDTH-1:0]   s_axi_rdata,
    output logic [1:0]              s_axi_rresp,
    output logic                    s_axi_rlast,
    output logic                    s_axi_rvalid,
    input  logic                    s_axi_rready,

    // 2. 下游侧 (连接芯片物理南向 AXI4 总线端口)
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

    generate
        if (ENABLE_SKID_SLICE) begin : gen_skid
            localparam int unsigned AW_W = ID_WIDTH + ADDR_WIDTH + 8 + 3 + 2 + 1 + 4 + 3 + 4;
            localparam int unsigned W_W  = DATA_WIDTH + STRB_WIDTH + 1;
            localparam int unsigned B_W  = ID_WIDTH + 2;
            localparam int unsigned AR_W = AW_W;
            localparam int unsigned R_W  = ID_WIDTH + DATA_WIDTH + 2 + 1;

            // 写三通道双向 Skid 切片 (AW / W / B)
            axi_skid_slice #(.WIDTH(AW_W)) u_aw_slice (
                .clk(clk), .rst_n(rst_n),
                .s_valid(s_axi_awvalid), .s_ready(s_axi_awready),
                .s_data ({s_axi_awid, s_axi_awaddr, s_axi_awlen, s_axi_awsize, s_axi_awburst,
                          s_axi_awlock, s_axi_awcache, s_axi_awprot, s_axi_awqos}),
                .m_valid(m_axi_awvalid), .m_ready(m_axi_awready),
                .m_data ({m_axi_awid, m_axi_awaddr, m_axi_awlen, m_axi_awsize, m_axi_awburst,
                          m_axi_awlock, m_axi_awcache, m_axi_awprot, m_axi_awqos})
            );

            axi_skid_slice #(.WIDTH(W_W)) u_w_slice (
                .clk(clk), .rst_n(rst_n),
                .s_valid(s_axi_wvalid), .s_ready(s_axi_wready),
                .s_data ({s_axi_wdata, s_axi_wstrb, s_axi_wlast}),
                .m_valid(m_axi_wvalid), .m_ready(m_axi_wready),
                .m_data ({m_axi_wdata, m_axi_wstrb, m_axi_wlast})
            );

            axi_skid_slice #(.WIDTH(B_W)) u_b_slice (
                .clk(clk), .rst_n(rst_n),
                .s_valid(m_axi_bvalid), .s_ready(m_axi_bready),
                .s_data ({m_axi_bid, m_axi_bresp}),
                .m_valid(s_axi_bvalid), .m_ready(s_axi_bready),
                .m_data ({s_axi_bid, s_axi_bresp})
            );

            // 读两通道双向 Skid 切片 (AR / R)
            axi_skid_slice #(.WIDTH(AR_W)) u_ar_slice (
                .clk(clk), .rst_n(rst_n),
                .s_valid(s_axi_arvalid), .s_ready(s_axi_arready),
                .s_data ({s_axi_arid, s_axi_araddr, s_axi_arlen, s_axi_arsize, s_axi_arburst,
                          s_axi_arlock, s_axi_arcache, s_axi_arprot, s_axi_arqos}),
                .m_valid(m_axi_arvalid), .m_ready(m_axi_arready),
                .m_data ({m_axi_arid, m_axi_araddr, m_axi_arlen, m_axi_arsize, m_axi_arburst,
                          m_axi_arlock, m_axi_arcache, m_axi_arprot, m_axi_arqos})
            );

            axi_skid_slice #(.WIDTH(R_W)) u_r_slice (
                .clk(clk), .rst_n(rst_n),
                .s_valid(m_axi_rvalid), .s_ready(m_axi_rready),
                .s_data ({m_axi_rid, m_axi_rdata, m_axi_rresp, m_axi_rlast}),
                .m_valid(s_axi_rvalid), .m_ready(s_axi_rready),
                .m_data ({s_axi_rid, s_axi_rdata, s_axi_rresp, s_axi_rlast})
            );
        end else begin : gen_bypass
            wire _unused_clk_rst = &{1'b0, clk, rst_n};

            assign {m_axi_awid, m_axi_awaddr, m_axi_awlen, m_axi_awsize, m_axi_awburst,
                    m_axi_awlock, m_axi_awcache, m_axi_awprot, m_axi_awqos, m_axi_awvalid} =
                   {s_axi_awid, s_axi_awaddr, s_axi_awlen, s_axi_awsize, s_axi_awburst,
                    s_axi_awlock, s_axi_awcache, s_axi_awprot, s_axi_awqos, s_axi_awvalid};
            assign s_axi_awready = m_axi_awready;

            assign {m_axi_wdata, m_axi_wstrb, m_axi_wlast, m_axi_wvalid} =
                   {s_axi_wdata, s_axi_wstrb, s_axi_wlast, s_axi_wvalid};
            assign s_axi_wready = m_axi_wready;

            assign {s_axi_bid, s_axi_bresp, s_axi_bvalid} = {m_axi_bid, m_axi_bresp, m_axi_bvalid};
            assign m_axi_bready = s_axi_bready;

            assign {m_axi_arid, m_axi_araddr, m_axi_arlen, m_axi_arsize, m_axi_arburst,
                    m_axi_arlock, m_axi_arcache, m_axi_arprot, m_axi_arqos, m_axi_arvalid} =
                   {s_axi_arid, s_axi_araddr, s_axi_arlen, s_axi_arsize, s_axi_arburst,
                    s_axi_arlock, s_axi_arcache, s_axi_arprot, s_axi_arqos, s_axi_arvalid};
            assign s_axi_arready = m_axi_arready;

            assign {s_axi_rid, s_axi_rdata, s_axi_rresp, s_axi_rlast, s_axi_rvalid} =
                   {m_axi_rid, m_axi_rdata, m_axi_rresp, m_axi_rlast, m_axi_rvalid};
            assign m_axi_rready = s_axi_rready;
        end
    endgenerate

endmodule
