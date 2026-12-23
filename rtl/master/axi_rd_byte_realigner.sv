// =============================================================================
// File       : axi_rd_byte_realigner.sv
// Phase      : Phase 4 (北向外挂模块 C) — 读侧逆向字节重排 & 窄传输字节槽解包器
// Architecture: 与 axi_byte_realigner 完全镜像对称的 2 × STRB_WIDTH 滑动字节缓冲队列
// Features   :
//   1. 从 Read ROB 输出的 AXI 总线对齐拍中，按 cur_lane_q 与 2^cfg_size 精准抽取有效字节
//      (自动剥离非对齐首拍低位无效字节、末拍高位无效字节以及窄传输的空闲 Byte Lane)
//   2. 重新紧致拼接为字节 0 对齐的北向流式数据 (out_data + out_keep + out_last)
//   3. 透传并累积每拍 RRESP 异常状态 (SLVERR/DECERR 粘滞上报)
// =============================================================================
module axi_rd_byte_realigner #(
    parameter int unsigned DATA_WIDTH   = 64,
    parameter int unsigned LEN_BYTES_W  = 16,
    localparam int unsigned STRB_WIDTH  = DATA_WIDTH / 8,
    localparam int unsigned LOG2_BYTES  = $clog2(STRB_WIDTH)
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // 1. 每笔读子突发的解包配置 (从 u_rd_realign_cfg_fifo 按与 ROB 严格相同的顺序弹出)
    input  logic                    cfg_valid,
    output logic                    cfg_ready,
    input  logic [LOG2_BYTES-1:0]   cfg_start_offset, // 子突发起始地址低位 addr[LOG2_BYTES-1:0]
    input  logic [LEN_BYTES_W-1:0]  cfg_total_bytes,  // 本笔读子突发有效总字节数 (>= 1)
    input  logic [2:0]              cfg_size,         // 每拍字节数编码 2^cfg_size
    input  logic [1:0]              cfg_burst,        // 2'b00=FIXED, 2'b01=INCR, 2'b10=WRAP

    // 2. 来自 Master Core (Read ROB) 的总线字节槽原始读数据流
    input  logic                    in_valid,
    output logic                    in_ready,
    input  logic [DATA_WIDTH-1:0]   in_data,
    input  logic [1:0]              in_resp,
    input  logic                    in_last,

    // 3. 输出给上游用户的紧致重排读数据流 (从 Lane 0 起连续排列，附带有效字节掩码 out_keep)
    output logic                    out_valid,
    input  logic                    out_ready,
    output logic [DATA_WIDTH-1:0]   out_data,
    output logic [STRB_WIDTH-1:0]   out_keep,         // 有效字节掩码 (中间拍全 1，末拍低位连续 1)
    output logic [1:0]              out_resp,         // 当前笔读响应状态 (若曾出错则粘滞报错)
    output logic                    out_last
);
    localparam int unsigned BUF_BYTES   = 2 * STRB_WIDTH;
    localparam int unsigned BUF_CNT_W   = $clog2(BUF_BYTES + 1);
    localparam logic [1:0]  BURST_FIXED = 2'b00;
    localparam logic [1:0]  BURST_WRAP  = 2'b10;

    wire _unused_in_last = in_last; // 本模块精确按 cfg_total_bytes 消费所有输入拍

    logic                   active_q;
    logic [LOG2_BYTES-1:0]  cur_lane_q;
    logic [LEN_BYTES_W-1:0] rem_in_bytes_q;
    logic [LEN_BYTES_W-1:0] rem_out_bytes_q;
    logic [LEN_BYTES_W-1:0] total_bytes_q;
    logic [2:0]             size_q;
    logic [1:0]             burst_q;
    logic [1:0]             resp_acc_q;

    logic [7:0]             byte_buf_q [0:BUF_BYTES-1];
    logic [BUF_CNT_W-1:0]   buf_cnt_q;

    // -------------------------------------------------------------------------
    // 1. 当前输入 AXI 拍的有效字节槽与下一拍推进 (与写侧完全对称)
    // -------------------------------------------------------------------------
    logic [LOG2_BYTES:0]    size_bytes;
    logic [LOG2_BYTES-1:0]  size_mask;
    logic [LOG2_BYTES:0]    avail_lanes;
    logic [LOG2_BYTES:0]    in_beat_bytes;    // 本拍从总线抽取的有效字节数
    logic [LOG2_BYTES:0]    out_emit_bytes;   // 本拍向北向输出的紧致字节数
    logic                   is_last_out;

    assign size_bytes     = (LOG2_BYTES+1)'(1) << size_q;
    assign size_mask      = LOG2_BYTES'(size_bytes - (LOG2_BYTES+1)'(1));
    assign avail_lanes    = size_bytes - {1'b0, (cur_lane_q & size_mask)};
    assign in_beat_bytes  = (rem_in_bytes_q < LEN_BYTES_W'(avail_lanes))
                          ? rem_in_bytes_q[LOG2_BYTES:0] : avail_lanes;

    assign is_last_out    = (rem_out_bytes_q <= LEN_BYTES_W'(STRB_WIDTH));
    assign out_emit_bytes = is_last_out ? rem_out_bytes_q[LOG2_BYTES:0]
                                        : (LOG2_BYTES+1)'(STRB_WIDTH);

    logic [LOG2_BYTES-1:0] aligned_lane, incr_next_lane, wrap_mask, next_lane;
    assign aligned_lane   = cur_lane_q & ~size_mask;
    assign incr_next_lane = aligned_lane + LOG2_BYTES'(size_bytes);
    assign wrap_mask      = (total_bytes_q < LEN_BYTES_W'(STRB_WIDTH))
                          ? (total_bytes_q[LOG2_BYTES-1:0] - LOG2_BYTES'(1))
                          : {LOG2_BYTES{1'b1}};
    assign next_lane      = (burst_q == BURST_FIXED) ? cur_lane_q
                          : (burst_q == BURST_WRAP)  ? ((aligned_lane & ~wrap_mask) | (incr_next_lane & wrap_mask))
                          : incr_next_lane;

    // -------------------------------------------------------------------------
    // 2. 握手控制与紧致数据流输出 (从 byte_buf_q[0..] 连续组装)
    // -------------------------------------------------------------------------
    assign cfg_ready = !active_q;
    assign in_ready  = active_q && (rem_in_bytes_q != '0) && (buf_cnt_q <= BUF_CNT_W'(STRB_WIDTH));
    assign out_valid = active_q && (rem_out_bytes_q != '0) && (buf_cnt_q >= BUF_CNT_W'(out_emit_bytes));
    assign out_last  = out_valid && is_last_out;
    assign out_resp  = resp_acc_q;

    always_comb begin
        for (int b = 0; b < STRB_WIDTH; b++) begin
            if (b < int'(out_emit_bytes)) begin
                out_keep[b]        = 1'b1;
                out_data[b*8 +: 8] = byte_buf_q[b];
            end else begin
                out_keep[b]        = 1'b0;
                out_data[b*8 +: 8] = 8'h00;
            end
        end
    end

    wire cfg_fire = cfg_valid && cfg_ready;
    wire in_fire  = in_valid  && in_ready;
    wire out_fire = out_valid && out_ready;

    // -------------------------------------------------------------------------
    // 3. 滑动字节缓冲次态计算：先按 out_emit_bytes 移出，再从 cur_lane_q 抽取输入字节追加
    // -------------------------------------------------------------------------
    logic [7:0]           shifted_buf [0:BUF_BYTES-1];
    logic [7:0]           next_buf    [0:BUF_BYTES-1];
    logic [BUF_CNT_W-1:0] after_out_cnt;
    logic [BUF_CNT_W-1:0] next_buf_cnt;

    always_comb begin
        for (int i = 0; i < BUF_BYTES; i++) begin
            if (out_fire)
                shifted_buf[i] = ((i + int'(out_emit_bytes)) < BUF_BYTES)
                               ? byte_buf_q[i + int'(out_emit_bytes)] : 8'h00;
            else
                shifted_buf[i] = byte_buf_q[i];
        end
        after_out_cnt = out_fire ? (buf_cnt_q - BUF_CNT_W'(out_emit_bytes)) : buf_cnt_q;

        for (int i = 0; i < BUF_BYTES; i++) begin
            next_buf[i] = shifted_buf[i];
            if (in_fire && (i >= int'(after_out_cnt)) && (i < (int'(after_out_cnt) + int'(in_beat_bytes)))) begin
                next_buf[i] = in_data[(int'(cur_lane_q) + i - int'(after_out_cnt)) * 8 +: 8];
            end
        end
        next_buf_cnt = after_out_cnt + (in_fire ? BUF_CNT_W'(in_beat_bytes) : '0);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active_q        <= 1'b0;
            cur_lane_q      <= '0;
            rem_in_bytes_q  <= '0;
            rem_out_bytes_q <= '0;
            total_bytes_q   <= '0;
            size_q          <= '0;
            burst_q         <= 2'b01;
            resp_acc_q      <= 2'b00;
            buf_cnt_q       <= '0;
            for (int i = 0; i < BUF_BYTES; i++) byte_buf_q[i] <= 8'h00;
        end else if (cfg_fire && (cfg_total_bytes != '0)) begin
            active_q        <= 1'b1;
            cur_lane_q      <= cfg_start_offset;
            rem_in_bytes_q  <= cfg_total_bytes;
            rem_out_bytes_q <= cfg_total_bytes;
            total_bytes_q   <= cfg_total_bytes;
            size_q          <= cfg_size;
            burst_q         <= cfg_burst;
            resp_acc_q      <= 2'b00;
            buf_cnt_q       <= '0;
        end else if (active_q) begin
            for (int i = 0; i < BUF_BYTES; i++) byte_buf_q[i] <= next_buf[i];
            buf_cnt_q <= next_buf_cnt;

            if (in_fire) begin
                rem_in_bytes_q <= rem_in_bytes_q - LEN_BYTES_W'(in_beat_bytes);
                cur_lane_q     <= next_lane;
                // 若任一读拍报 SLVERR/DECERR (resp[1]==1) 则粘滞保留错误码
                if (!resp_acc_q[1] && (in_resp != 2'b00))
                    resp_acc_q <= in_resp;
            end

            if (out_fire) begin
                rem_out_bytes_q <= rem_out_bytes_q - LEN_BYTES_W'(out_emit_bytes);
                if (is_last_out) active_q <= 1'b0;
            end
        end
    end
endmodule
