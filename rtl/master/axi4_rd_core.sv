// =============================================================================
// File       : axi4_rd_core.sv
// Role       : AXI4 多 ID 读协议与乱序/交织重排内核 (AR 队列 + Read ROB)
// Dependencies:
//   - rtl/common/axi_fwft_fifo.sv
//   - rtl/master/axi_read_rob.sv
// =============================================================================
module axi4_rd_core #(
    parameter int unsigned ADDR_WIDTH      = 32,
    parameter int unsigned DATA_WIDTH      = 64,
    parameter int unsigned ID_WIDTH        = 4,
    parameter int unsigned MAX_OSD         = 4,   // 并发在途深度 (2 的幂, >= 2)
    parameter int unsigned MAX_BURST_BEATS = 16   // ROB 单槽拍数上限 (2 的幂)
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // 1. 北向读子突发命令与经 ROB 整序后的读数据流接口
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

    // 2. 南向 AXI4 读两通道接口 (AR / R)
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
    localparam int unsigned AX_ATTR_W = ID_WIDTH + ADDR_WIDTH + 8 + 3 + 2 + 1 + 4 + 3 + 4;

    logic                 rob_full, rob_empty;
    logic                 ar_fifo_full, ar_fifo_empty;
    logic [AX_ATTR_W-1:0] ar_fifo_dout;

    wire rd_cmd_fire = rd_cmd_valid  && rd_cmd_ready;
    wire ar_fire     = m_axi_arvalid && m_axi_arready;

    // 准入门控：ROB 有空闲预留槽位 && AR 发送队列未满
    assign rd_cmd_ready = !rob_full && !ar_fifo_full;
    assign rd_idle      = rob_empty && ar_fifo_empty;

    // 1. AR 地址命令发送队列
    axi_fwft_fifo #(
        .WIDTH (AX_ATTR_W),
        .DEPTH (MAX_OSD)
    ) u_ar_cmd_fifo (
        .clk   (clk),
        .rst_n (rst_n),
        .push  (rd_cmd_fire),
        .din   ({rd_cmd_id, rd_cmd_addr, rd_cmd_len,
                 rd_cmd_size, rd_cmd_burst, rd_cmd_lock, rd_cmd_cache, rd_cmd_prot, rd_cmd_qos}),
        .full  (ar_fifo_full),
        .pop   (ar_fire),
        .dout  (ar_fifo_dout),
        .empty (ar_fifo_empty)
    );

    assign {m_axi_arid, m_axi_araddr, m_axi_arlen,
            m_axi_arsize, m_axi_arburst, m_axi_arlock, m_axi_arcache,
            m_axi_arprot, m_axi_arqos} = ar_fifo_dout;
    assign m_axi_arvalid = !ar_fifo_empty;

    // 2. 循环分槽 Read ROB (吸收乱序 RID 与拍级读交织，队头切通按序吐出)
    axi_read_rob #(
        .DATA_WIDTH      (DATA_WIDTH),
        .ID_WIDTH        (ID_WIDTH),
        .MAX_OSD         (MAX_OSD),
        .MAX_BURST_BEATS (MAX_BURST_BEATS)
    ) u_read_rob (
        .clk           (clk),
        .rst_n         (rst_n),
        .rob_full      (rob_full),
        .rob_empty     (rob_empty),
        .alloc_en      (rd_cmd_fire),
        .alloc_arid    (rd_cmd_id),
        .ar_sent_en    (ar_fire),
        .r_valid       (m_axi_rvalid),
        .r_ready       (m_axi_rready),
        .r_id          (m_axi_rid),
        .r_data        (m_axi_rdata),
        .r_resp        (m_axi_rresp),
        .r_last        (m_axi_rlast),
        .rd_data_valid (rd_data_valid),
        .rd_data_ready (rd_data_ready),
        .rd_data       (rd_data),
        .rd_resp       (rd_resp),
        .rd_last       (rd_last),
        .rd_done       (rd_done)
    );

endmodule
