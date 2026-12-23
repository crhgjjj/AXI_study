// =============================================================================
// File       : axi4_master_p2_osd.sv
// Phase      : Phase 2 — 顺序并发流水 (OSD = MAX_OSD, 读空间预留, 跨多笔 W-before-AW)
// Dependency : rtl/common/axi_fwft_fifo.sv
// Features   :
//   1. 顺序多未完成事务 (OSD = MAX_OSD): 读写各自维护在途计数器，连续发射请求隐藏延迟
//   2. 写双队列分叉解耦 (W-before-AW Lv.2): 命令同时压入 AW 地址队列与 W 长度队列，
//      既允许 AW 领先 W 多笔，也允许 W 领先慢速 AW 连发多串完整写突发
//   3. 双未销账计数器控制 BREADY: 精确允许前序写响应落袋而不受后序在途写干扰
//   4. 读空间预留信用环 (Credit Pre-allocation): 接 rd_cmd 当拍即预扣 (len+1) 拍空间，
//      下游从本地 RX FIFO 消费弹出 (rx_buf_pop) 时才归还信用，杜绝 R 通道反压死锁
// =============================================================================
module axi4_master_p2_osd #(
    parameter int unsigned ADDR_WIDTH   = 32,
    parameter int unsigned DATA_WIDTH   = 64,
    parameter int unsigned ID_WIDTH     = 4,
    parameter int unsigned MAX_OSD      = 4,    // 最大未完成事务深度 (2 的幂, >= 2)
    parameter int unsigned RX_BUF_DEPTH = 256,  // 本地下游 RX FIFO 总容量 (拍数, >= 最大单笔拍数)
    localparam int unsigned STRB_WIDTH  = DATA_WIDTH / 8
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // =========================================================================
    // 1. 北向本地用户写接口
    // =========================================================================
    input  logic                    wr_cmd_valid,
    output logic                    wr_cmd_ready,
    input  logic [ADDR_WIDTH-1:0]   wr_cmd_addr,
    input  logic [7:0]              wr_cmd_len,

    input  logic                    wr_data_valid,
    output logic                    wr_data_ready,
    input  logic [DATA_WIDTH-1:0]   wr_data,
    input  logic [STRB_WIDTH-1:0]   wr_strb,

    output logic                    wr_done,        // 每完成 1 笔 B 握手脉冲 1 拍

    // =========================================================================
    // 2. 北向本地用户读接口 (新增 rx_buf_pop 信用归还)
    // =========================================================================
    input  logic                    rd_cmd_valid,
    output logic                    rd_cmd_ready,
    input  logic [ADDR_WIDTH-1:0]   rd_cmd_addr,
    input  logic [7:0]              rd_cmd_len,

    output logic                    rd_data_valid,
    input  logic                    rd_data_ready,
    output logic [DATA_WIDTH-1:0]   rd_data,
    output logic                    rd_last,
    input  logic                    rx_buf_pop,     // [P2新增] 下游从 RX FIFO 读走 1 拍数据时拉高

    output logic                    rd_done,        // 每完成 1 笔 RLAST 交付脉冲 1 拍

    // =========================================================================
    // 3. 南向标准 AXI4 Master 五通道接口
    // =========================================================================
    // --- AW ---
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

    // --- W ---
    output logic [DATA_WIDTH-1:0]   m_axi_wdata,
    output logic [STRB_WIDTH-1:0]   m_axi_wstrb,
    output logic                    m_axi_wlast,
    output logic                    m_axi_wvalid,
    input  logic                    m_axi_wready,

    // --- B ---
    input  logic [ID_WIDTH-1:0]     m_axi_bid,
    input  logic [1:0]              m_axi_bresp,
    input  logic                    m_axi_bvalid,
    output logic                    m_axi_bready,

    // --- AR ---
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

    // --- R ---
    input  logic [ID_WIDTH-1:0]     m_axi_rid,
    input  logic [DATA_WIDTH-1:0]   m_axi_rdata,
    input  logic [1:0]              m_axi_rresp,
    input  logic                    m_axi_rlast,
    input  logic                    m_axi_rvalid,
    output logic                    m_axi_rready
);

    localparam logic [2:0]  AXI_FULL_SIZE  = 3'($clog2(STRB_WIDTH));
    localparam logic [1:0]  AXI_BURST_INCR = 2'b01;
    localparam int unsigned OSD_CNT_W      = $clog2(MAX_OSD + 1);
    localparam int unsigned CRED_W         = $clog2(((RX_BUF_DEPTH > 256) ? RX_BUF_DEPTH : 256) + 1);

    // Phase 2 仍保持单 ID 与默认 OKAY 响应，显式消去未使用端口告警
    wire _unused_ok = &{1'b0, m_axi_bid, m_axi_bresp, m_axi_rid, m_axi_rresp};

    // =========================================================================
    // 内部信号声明
    // =========================================================================
    // --- 写引擎信号 ---
    logic [OSD_CNT_W-1:0]    wr_inflight_cnt_q;   // 写总在途笔数 (0 ~ MAX_OSD)
    logic [OSD_CNT_W-1:0]    aw_done_unacked_q;   // AW 已发完、待 B 销账的笔数
    logic [OSD_CNT_W-1:0]    w_done_unacked_q;    // WLAST 已发完、待 B 销账的笔数

    logic                    aw_fifo_full, aw_fifo_empty;
    logic [ADDR_WIDTH+8-1:0] aw_fifo_dout;

    logic                    w_fifo_full, w_fifo_empty;
    logic [7:0]              curr_w_len;          // 当前正在发送的写突发目标 len
    logic [7:0]              w_beat_cnt_q;        // 当前写突发已发拍计数 (0 ~ curr_w_len)

    logic                    wr_cmd_fire;
    logic                    aw_fire;
    logic                    w_fire, w_last_fire;
    logic                    b_fire;

    // --- 读引擎信号 ---
    logic [OSD_CNT_W-1:0]    rd_inflight_cnt_q;   // 读总在途笔数 (0 ~ MAX_OSD)
    logic [OSD_CNT_W-1:0]    r_expect_cnt_q;      // AR 已握手、正在等待 RLAST 的笔数
    logic [CRED_W-1:0]       rd_free_credits_q;   // 本地 RX FIFO 剩余未预留空间 (单位: 拍)
    logic [8:0]              rd_req_beats;        // 当前请求所需拍数 = rd_cmd_len + 1 (1 ~ 256)
    logic                    rd_has_space;        // 预分配空间是否充足

    logic                    ar_fifo_full, ar_fifo_empty;
    logic [ADDR_WIDTH+8-1:0] ar_fifo_dout;

    logic                    rd_cmd_fire;
    logic                    ar_fire;
    logic                    r_fire, r_last_fire;

    // =========================================================================
    // Part A: 写引擎实现 (OSD = MAX_OSD, 支持 AW 与 W 双向跨多笔异步解耦)
    // =========================================================================
    assign wr_cmd_fire = wr_cmd_valid  && wr_cmd_ready;
    assign aw_fire     = m_axi_awvalid && m_axi_awready;
    assign w_fire      = m_axi_wvalid  && m_axi_wready;
    assign w_last_fire = w_fire        && m_axi_wlast;
    assign b_fire      = m_axi_bvalid  && m_axi_bready;

    // A1. OSD 深度门控：未达上限且双队列未满即可连续接收写命令
    assign wr_cmd_ready = (wr_inflight_cnt_q < OSD_CNT_W'(MAX_OSD)) &&
                          !aw_fifo_full && !w_fifo_full;
    assign wr_done      = b_fire;

    // 命令入口一分为二：同时压入 AW 地址队列与 W 长度队列，实现两通道彻底解耦
    axi_fwft_fifo #(
        .WIDTH (ADDR_WIDTH + 8),
        .DEPTH (MAX_OSD)
    ) u_aw_cmd_fifo (
        .clk   (clk),
        .rst_n (rst_n),
        .push  (wr_cmd_fire),
        .din   ({wr_cmd_addr, wr_cmd_len}),
        .full  (aw_fifo_full),
        .pop   (aw_fire),
        .dout  (aw_fifo_dout),
        .empty (aw_fifo_empty)
    );

    axi_fwft_fifo #(
        .WIDTH (8),
        .DEPTH (MAX_OSD)
    ) u_w_cmd_fifo (
        .clk   (clk),
        .rst_n (rst_n),
        .push  (wr_cmd_fire),
        .din   (wr_cmd_len),
        .full  (w_fifo_full),
        .pop   (w_last_fire),   // 每发完一串突发的 WLAST，立即弹出切向下一笔
        .dout  (curr_w_len),
        .empty (w_fifo_empty)
    );

    // A2. AW 通道输出：直接由 FWFT 队列驱动，天然保稳且支持多笔背靠背连发
    assign {m_axi_awaddr, m_axi_awlen} = aw_fifo_dout;
    assign m_axi_awvalid = !aw_fifo_empty;
    assign m_axi_awid    = '0;
    assign m_axi_awsize  = AXI_FULL_SIZE;
    assign m_axi_awburst = AXI_BURST_INCR;
    assign m_axi_awlock  = 1'b0;
    assign m_axi_awcache = 4'b0000;
    assign m_axi_awprot  = 3'b000;
    assign m_axi_awqos   = 4'b0000;

    // A3. W 通道输出：按 u_w_cmd_fifo 队列顺序逐串吐出写数据流
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_beat_cnt_q <= 8'd0;
        end else if (w_fire) begin
            if (m_axi_wlast)
                w_beat_cnt_q <= 8'd0;            // 本串结束，归零衔接队列下一串
            else
                w_beat_cnt_q <= w_beat_cnt_q + 8'd1;
        end
    end

    assign m_axi_wvalid  = !w_fifo_empty && wr_data_valid;
    assign wr_data_ready = !w_fifo_empty && m_axi_wready;
    assign m_axi_wdata   = wr_data;
    assign m_axi_wstrb   = wr_strb;
    assign m_axi_wlast   = !w_fifo_empty && (w_beat_cnt_q == curr_w_len);

    // A4. 写在途记账与 B 响应回收 (精确兼容同拍 +1 与 -1)
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_inflight_cnt_q <= '0;
            aw_done_unacked_q <= '0;
            w_done_unacked_q  <= '0;
        end else begin
            wr_inflight_cnt_q <= wr_inflight_cnt_q + OSD_CNT_W'(wr_cmd_fire) - OSD_CNT_W'(b_fire);
            aw_done_unacked_q <= aw_done_unacked_q + OSD_CNT_W'(aw_fire)     - OSD_CNT_W'(b_fire);
            w_done_unacked_q  <= w_done_unacked_q  + OSD_CNT_W'(w_last_fire) - OSD_CNT_W'(b_fire);
        end
    end

    // 只要至少有 1 笔在途事务同时完成了 AW 和 WLAST，即开放 BREADY 接收响应
    assign m_axi_bready = (aw_done_unacked_q != '0) && (w_done_unacked_q != '0);

    // =========================================================================
    // Part B: 读引擎实现 (OSD = MAX_OSD, 含发 AR 前的本地缓冲空间预留)
    // =========================================================================
    assign rd_cmd_fire  = rd_cmd_valid  && rd_cmd_ready;
    assign ar_fire      = m_axi_arvalid && m_axi_arready;
    assign r_fire       = m_axi_rvalid  && m_axi_rready;
    assign r_last_fire  = r_fire        && m_axi_rlast;

    // B1. 读空间预留计算：当前请求需要 (rd_cmd_len + 1) 拍空间
    assign rd_req_beats = {1'b0, rd_cmd_len} + 9'd1;
    assign rd_has_space = (rd_free_credits_q >= CRED_W'(rd_req_beats));

    // 仅当 OSD 未满、AR 队列未满、且本地 RX FIFO 剩余未预留额度够装下整笔突发时，才接命令
    assign rd_cmd_ready = (rd_inflight_cnt_q < OSD_CNT_W'(MAX_OSD)) &&
                          !ar_fifo_full && rd_has_space;
    assign rd_done      = r_last_fire;

    axi_fwft_fifo #(
        .WIDTH (ADDR_WIDTH + 8),
        .DEPTH (MAX_OSD)
    ) u_ar_cmd_fifo (
        .clk   (clk),
        .rst_n (rst_n),
        .push  (rd_cmd_fire),
        .din   ({rd_cmd_addr, rd_cmd_len}),
        .full  (ar_fifo_full),
        .pop   (ar_fire),
        .dout  (ar_fifo_dout),
        .empty (ar_fifo_empty)
    );

    // B2. AR 通道输出
    assign {m_axi_araddr, m_axi_arlen} = ar_fifo_dout;
    assign m_axi_arvalid = !ar_fifo_empty;
    assign m_axi_arid    = '0;
    assign m_axi_arsize  = AXI_FULL_SIZE;
    assign m_axi_arburst = AXI_BURST_INCR;
    assign m_axi_arlock  = 1'b0;
    assign m_axi_arcache = 4'b0000;
    assign m_axi_arprot  = 3'b000;
    assign m_axi_arqos   = 4'b0000;

    // B3. 读在途记账与空间预留信用池更新
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_inflight_cnt_q <= '0;
            r_expect_cnt_q    <= '0;
            rd_free_credits_q <= CRED_W'(RX_BUF_DEPTH); // 初始拥有全部 RX FIFO 空间信用
        end else begin
            rd_inflight_cnt_q <= rd_inflight_cnt_q + OSD_CNT_W'(rd_cmd_fire) - OSD_CNT_W'(r_last_fire);
            r_expect_cnt_q    <= r_expect_cnt_q    + OSD_CNT_W'(ar_fire)     - OSD_CNT_W'(r_last_fire);

            // 核心铁律：接命令时一次性预扣 req_beats；下游真正从 RX FIFO 消费弹出 1 拍时才加回 1
            rd_free_credits_q <= rd_free_credits_q
                               - (rd_cmd_fire ? CRED_W'(rd_req_beats) : '0)
                               + CRED_W'(rx_buf_pop);
        end
    end

    // B4. R 通道流控透传：只要总线上已有至少 1 笔 AR 完成握手，即开启接收
    assign rd_data_valid = (r_expect_cnt_q != '0) && m_axi_rvalid;
    assign m_axi_rready  = (r_expect_cnt_q != '0) && rd_data_ready;
    assign rd_data       = m_axi_rdata;
    assign rd_last       = m_axi_rlast;

endmodule
