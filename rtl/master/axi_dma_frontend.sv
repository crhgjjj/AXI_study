// =============================================================================
// File       : axi_dma_frontend.sv
// Role       : 第 1 层 — 北向流式整形整流、跨读写系统门控与宏观完成合并层
// Hierarchy  :
//   axi_dma_frontend
//   ├── u_wr_splitter         (axi_burst_splitter.sv)    : 写跨 4KB / 拍数拆包 + FIXED/WRAP 旁路
//   ├── u_rd_splitter         (axi_burst_splitter.sv)    : 读跨 4KB / 拍数拆包 + FIXED/WRAP 旁路
//   ├── u_sys_guard           (axi_sys_guard.sv)         : 同地址 RAW 保序屏障 + Graceful Drain
//   ├── u_wr_realign_cfg_fifo + u_wr_realigner           : 写滑动字节对齐移位 + WSTRB 生成
//   ├── u_rd_realign_cfg_fifo + u_rd_realigner           : 读逆向滑动字节解包 + rd_rx_keep 生成
//   └── u_macro_merger        (axi_macro_done_merger.sv) : 读写多子突发宏观完成合并 & 错误粘滞
// =============================================================================
module axi_dma_frontend #(
    parameter int unsigned ADDR_WIDTH      = 32,
    parameter int unsigned DATA_WIDTH      = 64,
    parameter int unsigned ID_WIDTH        = 4,
    parameter int unsigned LEN_BYTES_W     = 16,
    parameter int unsigned MAX_OSD         = 4,
    parameter int unsigned MAX_BURST_BEATS = 16,
    localparam int unsigned STRB_WIDTH     = DATA_WIDTH / 8,
    localparam int unsigned LOG2_BYTES     = $clog2(STRB_WIDTH)
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // =========================================================================
    // 1. 系统级排空与 RAW 监测接口
    // =========================================================================
    input  logic                    drain_req,
    output logic                    drain_ack,
    output logic                    raw_stall_mon,

    // =========================================================================
    // 2. 北向用户宏观写接口 (S2MM: Stream-to-AXI4)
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

    // =========================================================================
    // 3. 北向用户宏观读接口 (MM2S: AXI4-to-Stream)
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

    // =========================================================================
    // 4. 对接第 2 层：写协议引擎 (u_wr_core) 的合规子突发接口
    // =========================================================================
    output logic                    core_wr_cmd_valid,
    input  logic                    core_wr_cmd_ready,
    output logic [ID_WIDTH-1:0]     core_wr_cmd_id,
    output logic [ADDR_WIDTH-1:0]   core_wr_cmd_addr,
    output logic [7:0]              core_wr_cmd_len,
    output logic [2:0]              core_wr_cmd_size,
    output logic [1:0]              core_wr_cmd_burst,
    output logic                    core_wr_cmd_lock,
    output logic [3:0]              core_wr_cmd_cache,
    output logic [2:0]              core_wr_cmd_prot,
    output logic [3:0]              core_wr_cmd_qos,

    output logic                    core_wr_data_valid,
    input  logic                    core_wr_data_ready,
    output logic [DATA_WIDTH-1:0]   core_wr_data,
    output logic [STRB_WIDTH-1:0]   core_wr_strb,

    input  logic                    wr_sub_done,
    input  logic [ID_WIDTH-1:0]     wr_sub_done_id,
    input  logic [1:0]              wr_sub_done_resp,
    input  logic                    core_wr_idle,

    // =========================================================================
    // 5. 对接第 3 层：读协议引擎 (u_rd_core) 的合规子突发接口
    // =========================================================================
    output logic                    core_rd_cmd_valid,
    input  logic                    core_rd_cmd_ready,
    output logic [ID_WIDTH-1:0]     core_rd_cmd_id,
    output logic [ADDR_WIDTH-1:0]   core_rd_cmd_addr,
    output logic [7:0]              core_rd_cmd_len,
    output logic [2:0]              core_rd_cmd_size,
    output logic [1:0]              core_rd_cmd_burst,
    output logic                    core_rd_cmd_lock,
    output logic [3:0]              core_rd_cmd_cache,
    output logic [2:0]              core_rd_cmd_prot,
    output logic [3:0]              core_rd_cmd_qos,

    input  logic                    rob_out_valid,
    output logic                    rob_out_ready,
    input  logic [DATA_WIDTH-1:0]   rob_out_data,
    input  logic [1:0]              rob_out_resp,
    input  logic                    rob_out_last,
    input  logic                    core_rd_idle
);

    // -------------------------------------------------------------------------
    // Stage 1A: 读写 4KB / 拍数拆包器 + 宏观边带属性锁存
    // -------------------------------------------------------------------------
    logic                    wr_sp_valid, wr_sp_ready;
    logic [ID_WIDTH-1:0]     wr_sp_id;
    logic [ADDR_WIDTH-1:0]   wr_sp_addr;
    logic [7:0]              wr_sp_len;
    logic [2:0]              wr_sp_size;
    logic [1:0]              wr_sp_burst;
    logic [LEN_BYTES_W-1:0]  wr_sp_bytes;
    logic                    wr_sp_is_last_sub;

    logic                    rd_sp_valid, rd_sp_ready;
    logic [ID_WIDTH-1:0]     rd_sp_id;
    logic [ADDR_WIDTH-1:0]   rd_sp_addr;
    logic [7:0]              rd_sp_len;
    logic [2:0]              rd_sp_size;
    logic [1:0]              rd_sp_burst;
    logic [LEN_BYTES_W-1:0]  rd_sp_bytes;
    logic                    rd_sp_is_last_sub;

    logic [11:0] wr_misc_q, rd_misc_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_misc_q <= '0;
            rd_misc_q <= '0;
        end else begin
            if (wr_req_valid && wr_req_ready)
                wr_misc_q <= {wr_req_lock, wr_req_cache, wr_req_prot, wr_req_qos};
            if (rd_req_valid && rd_req_ready)
                rd_misc_q <= {rd_req_lock, rd_req_cache, rd_req_prot, rd_req_qos};
        end
    end

    axi_burst_splitter #(
        .ADDR_WIDTH      (ADDR_WIDTH),
        .DATA_WIDTH      (DATA_WIDTH),
        .ID_WIDTH        (ID_WIDTH),
        .LEN_BYTES_W     (LEN_BYTES_W),
        .MAX_BURST_BEATS (MAX_BURST_BEATS)
    ) u_wr_splitter (
        .clk                 (clk),
        .rst_n               (rst_n),
        .in_cmd_valid        (wr_req_valid),
        .in_cmd_ready        (wr_req_ready),
        .in_cmd_id           (wr_req_id),
        .in_cmd_addr         (wr_req_addr),
        .in_cmd_bytes        (wr_req_bytes),
        .in_cmd_size         (wr_req_size),
        .in_cmd_burst        (wr_req_burst),
        .out_cmd_valid       (wr_sp_valid),
        .out_cmd_ready       (wr_sp_ready),
        .out_cmd_id          (wr_sp_id),
        .out_cmd_addr        (wr_sp_addr),
        .out_cmd_len         (wr_sp_len),
        .out_cmd_size        (wr_sp_size),
        .out_cmd_burst       (wr_sp_burst),
        .out_cmd_bytes       (wr_sp_bytes),
        .out_cmd_is_last_sub (wr_sp_is_last_sub)
    );

    axi_burst_splitter #(
        .ADDR_WIDTH      (ADDR_WIDTH),
        .DATA_WIDTH      (DATA_WIDTH),
        .ID_WIDTH        (ID_WIDTH),
        .LEN_BYTES_W     (LEN_BYTES_W),
        .MAX_BURST_BEATS (MAX_BURST_BEATS)
    ) u_rd_splitter (
        .clk                 (clk),
        .rst_n               (rst_n),
        .in_cmd_valid        (rd_req_valid),
        .in_cmd_ready        (rd_req_ready),
        .in_cmd_id           (rd_req_id),
        .in_cmd_addr         (rd_req_addr),
        .in_cmd_bytes        (rd_req_bytes),
        .in_cmd_size         (rd_req_size),
        .in_cmd_burst        (rd_req_burst),
        .out_cmd_valid       (rd_sp_valid),
        .out_cmd_ready       (rd_sp_ready),
        .out_cmd_id          (rd_sp_id),
        .out_cmd_addr        (rd_sp_addr),
        .out_cmd_len         (rd_sp_len),
        .out_cmd_size        (rd_sp_size),
        .out_cmd_burst       (rd_sp_burst),
        .out_cmd_bytes       (rd_sp_bytes),
        .out_cmd_is_last_sub (rd_sp_is_last_sub)
    );

    // -------------------------------------------------------------------------
    // Stage 1B: 跨读写系统门控 (RAW 同地址屏障 + Graceful Drain 排空)
    // -------------------------------------------------------------------------
    logic                    wr_gd_valid, wr_gd_ready;
    logic [ID_WIDTH-1:0]     wr_gd_id;
    logic [ADDR_WIDTH-1:0]   wr_gd_addr;
    logic [LEN_BYTES_W-1:0]  wr_gd_bytes;

    logic                    rd_gd_valid, rd_gd_ready;
    logic [ID_WIDTH-1:0]     rd_gd_id;
    logic [ADDR_WIDTH-1:0]   rd_gd_addr;
    logic [LEN_BYTES_W-1:0]  rd_gd_bytes;

    axi_sys_guard #(
        .ADDR_WIDTH  (ADDR_WIDTH),
        .ID_WIDTH    (ID_WIDTH),
        .LEN_BYTES_W (LEN_BYTES_W),
        .MAX_OSD     (MAX_OSD)
    ) u_sys_guard (
        .clk             (clk),
        .rst_n           (rst_n),
        .drain_req       (drain_req),
        .drain_ack       (drain_ack),
        .core_wr_idle    (core_wr_idle),
        .core_rd_idle    (core_rd_idle),
        .in_wr_valid     (wr_sp_valid),
        .in_wr_ready     (wr_sp_ready),
        .in_wr_id        (wr_sp_id),
        .in_wr_addr      (wr_sp_addr),
        .in_wr_bytes     (wr_sp_bytes),
        .out_wr_valid    (wr_gd_valid),
        .out_wr_ready    (wr_gd_ready),
        .out_wr_id       (wr_gd_id),
        .out_wr_addr     (wr_gd_addr),
        .out_wr_bytes    (wr_gd_bytes),
        .core_wr_done    (wr_sub_done),
        .core_wr_done_id (wr_sub_done_id),
        .in_rd_valid     (rd_sp_valid),
        .in_rd_ready     (rd_sp_ready),
        .in_rd_id        (rd_sp_id),
        .in_rd_addr      (rd_sp_addr),
        .in_rd_bytes     (rd_sp_bytes),
        .out_rd_valid    (rd_gd_valid),
        .out_rd_ready    (rd_gd_ready),
        .out_rd_id       (rd_gd_id),
        .out_rd_addr     (rd_gd_addr),
        .out_rd_bytes    (rd_gd_bytes),
        .raw_stall_mon   (raw_stall_mon)
    );

    // -------------------------------------------------------------------------
    // Stage 1C: 读写滑动字节重排整流器 + 锁步配置队列 + 宏观完成合并器
    // -------------------------------------------------------------------------
    localparam int unsigned RECFG_W = LOG2_BYTES + LEN_BYTES_W + 3 + 2;

    logic               wr_mrg_full, rd_mrg_full;
    logic               rd_cur_is_last;

    // 写字节重排通路
    logic               wr_recfg_full, wr_recfg_empty, wr_recfg_ready;
    logic [RECFG_W-1:0] wr_recfg_dout;
    logic               wr_re_out_last;

    assign core_wr_cmd_valid = wr_gd_valid && !wr_recfg_full && !wr_mrg_full;
    assign wr_gd_ready       = core_wr_cmd_ready && !wr_recfg_full && !wr_mrg_full;
    wire   core_wr_cmd_fire  = core_wr_cmd_valid && core_wr_cmd_ready;
    wire   wr_recfg_pop      = !wr_recfg_empty && wr_recfg_ready;

    assign core_wr_cmd_id    = wr_gd_id;
    assign core_wr_cmd_addr  = wr_gd_addr;
    assign core_wr_cmd_len   = wr_sp_len;
    assign core_wr_cmd_size  = wr_sp_size;
    assign core_wr_cmd_burst = wr_sp_burst;
    assign {core_wr_cmd_lock, core_wr_cmd_cache, core_wr_cmd_prot, core_wr_cmd_qos} = wr_misc_q;

    axi_fwft_fifo #(
        .WIDTH (RECFG_W),
        .DEPTH (MAX_OSD)
    ) u_wr_realign_cfg_fifo (
        .clk   (clk),
        .rst_n (rst_n),
        .push  (core_wr_cmd_fire),
        .din   ({wr_gd_addr[LOG2_BYTES-1:0], wr_gd_bytes, wr_sp_size, wr_sp_burst}),
        .full  (wr_recfg_full),
        .pop   (wr_recfg_pop),
        .dout  (wr_recfg_dout),
        .empty (wr_recfg_empty)
    );

    axi_byte_realigner #(
        .DATA_WIDTH  (DATA_WIDTH),
        .LEN_BYTES_W (LEN_BYTES_W)
    ) u_wr_realigner (
        .clk              (clk),
        .rst_n            (rst_n),
        .cfg_valid        (!wr_recfg_empty),
        .cfg_ready        (wr_recfg_ready),
        .cfg_start_offset (wr_recfg_dout[LEN_BYTES_W+5 +: LOG2_BYTES]),
        .cfg_total_bytes  (wr_recfg_dout[5 +: LEN_BYTES_W]),
        .cfg_size         (wr_recfg_dout[4:2]),
        .cfg_burst        (wr_recfg_dout[1:0]),
        .in_valid         (wr_tx_valid),
        .in_ready         (wr_tx_ready),
        .in_data          (wr_tx_data),
        .out_valid        (core_wr_data_valid),
        .out_ready        (core_wr_data_ready),
        .out_data         (core_wr_data),
        .out_strb         (core_wr_strb),
        .out_last         (wr_re_out_last)
    );

    wire _unused_realign_last = wr_re_out_last;

    // 读逆向字节解包通路
    logic               rd_recfg_full, rd_recfg_empty, rd_recfg_ready;
    logic [RECFG_W-1:0] rd_recfg_dout;
    logic               rd_re_sub_last;

    assign core_rd_cmd_valid = rd_gd_valid && !rd_recfg_full && !rd_mrg_full;
    assign rd_gd_ready       = core_rd_cmd_ready && !rd_recfg_full && !rd_mrg_full;
    wire   core_rd_cmd_fire  = core_rd_cmd_valid && core_rd_cmd_ready;
    wire   rd_recfg_pop      = !rd_recfg_empty && rd_recfg_ready;

    assign core_rd_cmd_id    = rd_gd_id;
    assign core_rd_cmd_addr  = rd_gd_addr;
    assign core_rd_cmd_len   = rd_sp_len;
    assign core_rd_cmd_size  = rd_sp_size;
    assign core_rd_cmd_burst = rd_sp_burst;
    assign {core_rd_cmd_lock, core_rd_cmd_cache, core_rd_cmd_prot, core_rd_cmd_qos} = rd_misc_q;

    axi_fwft_fifo #(
        .WIDTH (RECFG_W),
        .DEPTH (MAX_OSD)
    ) u_rd_realign_cfg_fifo (
        .clk   (clk),
        .rst_n (rst_n),
        .push  (core_rd_cmd_fire),
        .din   ({rd_gd_addr[LOG2_BYTES-1:0], rd_gd_bytes, rd_sp_size, rd_sp_burst}),
        .full  (rd_recfg_full),
        .pop   (rd_recfg_pop),
        .dout  (rd_recfg_dout),
        .empty (rd_recfg_empty)
    );

    axi_rd_byte_realigner #(
        .DATA_WIDTH  (DATA_WIDTH),
        .LEN_BYTES_W (LEN_BYTES_W)
    ) u_rd_realigner (
        .clk              (clk),
        .rst_n            (rst_n),
        .cfg_valid        (!rd_recfg_empty),
        .cfg_ready        (rd_recfg_ready),
        .cfg_start_offset (rd_recfg_dout[LEN_BYTES_W+5 +: LOG2_BYTES]),
        .cfg_total_bytes  (rd_recfg_dout[5 +: LEN_BYTES_W]),
        .cfg_size         (rd_recfg_dout[4:2]),
        .cfg_burst        (rd_recfg_dout[1:0]),
        .in_valid         (rob_out_valid),
        .in_ready         (rob_out_ready),
        .in_data          (rob_out_data),
        .in_resp          (rob_out_resp),
        .in_last          (rob_out_last),
        .out_valid        (rd_rx_valid),
        .out_ready        (rd_rx_ready),
        .out_data         (rd_rx_data),
        .out_keep         (rd_rx_keep),
        .out_resp         (rd_rx_resp),
        .out_last         (rd_re_sub_last)
    );

    assign rd_rx_last = rd_re_sub_last && rd_cur_is_last;

    // 读写宏观完成合并与错误粘滞聚合
    wire rd_rx_fire = rd_rx_valid && rd_rx_ready;

    axi_macro_done_merger #(
        .ID_WIDTH (ID_WIDTH),
        .MAX_OSD  (MAX_OSD)
    ) u_macro_merger (
        .clk              (clk),
        .rst_n            (rst_n),
        .wr_mrg_full      (wr_mrg_full),
        .wr_sub_issue     (core_wr_cmd_fire),
        .wr_sub_issue_id  (wr_gd_id),
        .wr_sub_is_last   (wr_sp_is_last_sub),
        .wr_sub_done      (wr_sub_done),
        .wr_sub_done_id   (wr_sub_done_id),
        .wr_sub_done_resp (wr_sub_done_resp),
        .wr_macro_done    (wr_macro_done),
        .wr_macro_done_id (wr_macro_done_id),
        .wr_macro_resp    (wr_macro_resp),
        .rd_mrg_full      (rd_mrg_full),
        .rd_sub_issue     (core_rd_cmd_fire),
        .rd_sub_is_last   (rd_sp_is_last_sub),
        .rd_out_beat_fire (rd_rx_fire),
        .rd_out_beat_resp (rd_rx_resp),
        .rd_out_sub_last  (rd_re_sub_last),
        .rd_cur_is_last   (rd_cur_is_last),
        .rd_macro_done    (rd_macro_done),
        .rd_macro_resp    (rd_macro_resp)
    );

endmodule
