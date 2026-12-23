// =============================================================================
// File       : axi4_wr_core.sv
// Role       : AXI4 多 ID 写协议与乱序销账内核 (AW/W 双队列解耦发射 + Write Scoreboard)
// Dependencies:
//   - rtl/common/axi_fwft_fifo.sv
//   - rtl/master/axi_wr_scoreboard.sv
// =============================================================================
module axi4_wr_core #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 64,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned MAX_OSD     = 4,   // 并发在途深度 (2 的幂, >= 2)
    localparam int unsigned STRB_WIDTH = DATA_WIDTH / 8
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // 1. 北向写子突发命令与已对齐写数据流接口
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

    // 2. 南向 AXI4 写三通道接口 (AW / W / B)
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
    output logic                    m_axi_bready
);
    localparam int unsigned SLOT_W    = $clog2(MAX_OSD);
    localparam int unsigned AX_ATTR_W = ID_WIDTH + ADDR_WIDTH + 8 + 3 + 2 + 1 + 4 + 3 + 4;

    logic                        sb_full, sb_empty;
    logic [SLOT_W-1:0]           alloc_wr_slot;

    logic                        aw_fifo_full, aw_fifo_empty;
    logic [SLOT_W+AX_ATTR_W-1:0] aw_fifo_dout;
    logic [SLOT_W-1:0]           aw_head_slot;

    logic                        w_fifo_full, w_fifo_empty;
    logic [SLOT_W+8-1:0]         w_fifo_dout;
    logic [SLOT_W-1:0]           w_head_slot;
    logic [7:0]                  curr_w_len;
    logic [7:0]                  w_beat_cnt_q;

    wire wr_cmd_fire = wr_cmd_valid  && wr_cmd_ready;
    wire aw_fire     = m_axi_awvalid && m_axi_awready;
    wire w_fire      = m_axi_wvalid  && m_axi_wready;
    wire w_last_fire = w_fire        && m_axi_wlast;

    assign wr_cmd_ready = !sb_full && !aw_fifo_full && !w_fifo_full;
    assign wr_idle      = sb_empty;

    // 1. 多 ID 乱序 B 响应写计分板 (同 ID 按单调序号保序)
    axi_wr_scoreboard #(
        .ID_WIDTH (ID_WIDTH),
        .MAX_OSD  (MAX_OSD)
    ) u_wr_scoreboard (
        .clk          (clk),
        .rst_n        (rst_n),
        .sb_full      (sb_full),
        .alloc_en     (wr_cmd_fire),
        .alloc_awid   (wr_cmd_id),
        .alloc_slot   (alloc_wr_slot),
        .aw_done_en   (aw_fire),
        .aw_done_slot (aw_head_slot),
        .w_done_en    (w_last_fire),
        .w_done_slot  (w_head_slot),
        .b_valid      (m_axi_bvalid),
        .b_ready      (m_axi_bready),
        .b_id         (m_axi_bid),
        .b_resp       (m_axi_bresp),
        .wr_done      (wr_done),
        .wr_done_id   (wr_done_id),
        .wr_done_resp (wr_done_resp),
        .sb_empty     (sb_empty)
    );

    // 2. AW 地址命令队列 (附带分配槽位号，AW 握手时向计分板打点)
    axi_fwft_fifo #(
        .WIDTH (SLOT_W + AX_ATTR_W),
        .DEPTH (MAX_OSD)
    ) u_aw_cmd_fifo (
        .clk   (clk),
        .rst_n (rst_n),
        .push  (wr_cmd_fire),
        .din   ({alloc_wr_slot, wr_cmd_id, wr_cmd_addr, wr_cmd_len,
                 wr_cmd_size, wr_cmd_burst, wr_cmd_lock, wr_cmd_cache, wr_cmd_prot, wr_cmd_qos}),
        .full  (aw_fifo_full),
        .pop   (aw_fire),
        .dout  (aw_fifo_dout),
        .empty (aw_fifo_empty)
    );

    assign {aw_head_slot, m_axi_awid, m_axi_awaddr, m_axi_awlen,
            m_axi_awsize, m_axi_awburst, m_axi_awlock, m_axi_awcache,
            m_axi_awprot, m_axi_awqos} = aw_fifo_dout;
    assign m_axi_awvalid = !aw_fifo_empty;

    // 3. W 拍数令牌队列 (严格按 AW 入队顺序连续发完每串写数据，无写交织)
    axi_fwft_fifo #(
        .WIDTH (SLOT_W + 8),
        .DEPTH (MAX_OSD)
    ) u_w_cmd_fifo (
        .clk   (clk),
        .rst_n (rst_n),
        .push  (wr_cmd_fire),
        .din   ({alloc_wr_slot, wr_cmd_len}),
        .full  (w_fifo_full),
        .pop   (w_last_fire),
        .dout  (w_fifo_dout),
        .empty (w_fifo_empty)
    );

    assign {w_head_slot, curr_w_len} = w_fifo_dout;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_beat_cnt_q <= 8'd0;
        end else if (w_fire) begin
            w_beat_cnt_q <= m_axi_wlast ? 8'd0 : (w_beat_cnt_q + 8'd1);
        end
    end

    assign m_axi_wvalid  = !w_fifo_empty && wr_data_valid;
    assign wr_data_ready = !w_fifo_empty && m_axi_wready;
    assign m_axi_wdata   = wr_data;
    assign m_axi_wstrb   = wr_strb;
    assign m_axi_wlast   = !w_fifo_empty && (w_beat_cnt_q == curr_w_len);

endmodule
