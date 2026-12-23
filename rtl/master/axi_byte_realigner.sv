// =============================================================================
// File       : axi_byte_realigner.sv
// Phase      : Phase 4 (北向外挂模块 B) — 写侧字节重排、窄传输字节槽轮转 & WSTRB 生成器
// Architecture: 2 × STRB_WIDTH 滑动字节缓冲队列 (Sliding Byte Queue)
// Features   :
//   1. 非对齐传输 (#13)：将紧致排列 (字节 0 对齐) 的 TX 数据流精准搬移到 AXI 固定字节槽，
//      自动生成首拍低位屏蔽与末拍高位屏蔽 WSTRB，且无需特殊 FLUSH 状态即可自然吐出残余尾字节
//   2. 窄传输 (#12)：支持任意合法 AxSIZE (1B/2B/4B/8B...)，每拍按 cur_lane_q 自动轮转有效 Byte Lane
//   3. FIXED / WRAP (#02)：FIXED 保持起始字节槽不变；WRAP 按突发总字节数回绕字节槽
//   4. 满位宽对齐态下支持同拍 in_fire && out_fire 的 0 气泡全速流式传输
// =============================================================================
module axi_byte_realigner #(
    parameter int unsigned DATA_WIDTH   = 64,
    parameter int unsigned LEN_BYTES_W  = 16,
    localparam int unsigned STRB_WIDTH  = DATA_WIDTH / 8,
    localparam int unsigned LOG2_BYTES  = $clog2(STRB_WIDTH)
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // 1. 每笔子突发的重排配置 (与进入 Core 的写子命令 1:1 锁步)
    input  logic                    cfg_valid,
    output logic                    cfg_ready,
    input  logic [LOG2_BYTES-1:0]   cfg_start_offset, // 子突发起始地址低位 addr[LOG2_BYTES-1:0]
    input  logic [LEN_BYTES_W-1:0]  cfg_total_bytes,  // 本笔子突发有效总字节数 (>= 1)
    input  logic [2:0]              cfg_size,         // 每拍字节数编码 2^cfg_size
    input  logic [1:0]              cfg_burst,        // 2'b00=FIXED, 2'b01=INCR, 2'b10=WRAP

    // 2. 上游紧致排列的写数据流 (来自本地 TX FIFO，字节从 Lane 0 起连续排列)
    input  logic                    in_valid,
    output logic                    in_ready,
    input  logic [DATA_WIDTH-1:0]   in_data,

    // 3. 下游已按 AXI 字节槽排布 + 带精准 WSTRB 的写数据流 (直连 Master Core wr_data_*)
    output logic                    out_valid,
    input  logic                    out_ready,
    output logic [DATA_WIDTH-1:0]   out_data,
    output logic [STRB_WIDTH-1:0]   out_strb,
    output logic                    out_last
);
    localparam int unsigned BUF_BYTES  = 2 * STRB_WIDTH;
    localparam int unsigned BUF_CNT_W  = $clog2(BUF_BYTES + 1);
    localparam logic [1:0]  BURST_FIXED = 2'b00;
    localparam logic [1:0]  BURST_WRAP  = 2'b10;

    // 内部滑动字节缓冲与突发状态
    logic                   active_q;
    logic [LOG2_BYTES-1:0]  cur_lane_q;       // 当前拍有效字节起始槽 (0 ~ STRB_WIDTH-1)
    logic [LEN_BYTES_W-1:0] rem_in_bytes_q;   // 尚待从上游吃进的有效字节数
    logic [LEN_BYTES_W-1:0] rem_out_bytes_q;  // 尚待吐向 AXI 总线的有效字节数
    logic [LEN_BYTES_W-1:0] total_bytes_q;    // 用于窄 WRAP 边界回绕计算
    logic [2:0]             size_q;
    logic [1:0]             burst_q;

    logic [7:0]             byte_buf_q [0:BUF_BYTES-1];
    logic [BUF_CNT_W-1:0]   buf_cnt_q;        // 缓冲中当前待发字节数 (0 ~ 2*STRB_WIDTH)

    // -------------------------------------------------------------------------
    // 1. 当前输出拍的字节槽容量、有效字节数与下一拍字节槽推进 (兼容 FIXED/INCR/WRAP + Narrow)
    // -------------------------------------------------------------------------
    logic [LOG2_BYTES:0]    size_bytes;
    logic [LOG2_BYTES-1:0]  size_mask;
    logic [LOG2_BYTES:0]    avail_lanes;      // 本拍当前 2^size 窗口剩余可容纳字节数
    logic [LOG2_BYTES:0]    beat_bytes;       // 本拍实际输出的有效字节数
    logic [LOG2_BYTES:0]    in_take_bytes;    // 本次 in_fire 实际吸收的上游有效字节数
    logic                   is_last_out;

    assign size_bytes    = (LOG2_BYTES+1)'(1) << size_q;
    assign size_mask     = LOG2_BYTES'(size_bytes - (LOG2_BYTES+1)'(1));
    assign avail_lanes   = size_bytes - {1'b0, (cur_lane_q & size_mask)};
    assign is_last_out   = (rem_out_bytes_q <= LEN_BYTES_W'(avail_lanes));
    assign beat_bytes    = is_last_out ? rem_out_bytes_q[LOG2_BYTES:0] : avail_lanes;
    assign in_take_bytes = (rem_in_bytes_q < LEN_BYTES_W'(STRB_WIDTH))
                         ? rem_in_bytes_q[LOG2_BYTES:0]
                         : (LOG2_BYTES+1)'(STRB_WIDTH);

    // 计算下一拍起始字节槽 (FIXED 恒定; INCR 对齐递增; WRAP 按总字节块回绕)
    logic [LOG2_BYTES-1:0]  aligned_lane;
    logic [LOG2_BYTES-1:0]  incr_next_lane;
    logic [LOG2_BYTES-1:0]  wrap_mask;
    logic [LOG2_BYTES-1:0]  next_lane;

    assign aligned_lane   = cur_lane_q & ~size_mask;
    assign incr_next_lane = aligned_lane + LOG2_BYTES'(size_bytes);
    assign wrap_mask      = (total_bytes_q < LEN_BYTES_W'(STRB_WIDTH))
                          ? (total_bytes_q[LOG2_BYTES-1:0] - LOG2_BYTES'(1))
                          : {LOG2_BYTES{1'b1}};
    assign next_lane      = (burst_q == BURST_FIXED) ? cur_lane_q
                          : (burst_q == BURST_WRAP)  ? ((aligned_lane & ~wrap_mask) | (incr_next_lane & wrap_mask))
                          : incr_next_lane;

    // -------------------------------------------------------------------------
    // 2. 握手控制与按字节槽精准映射 out_data / out_strb
    // -------------------------------------------------------------------------
    assign cfg_ready = !active_q;
    assign in_ready  = active_q && (rem_in_bytes_q != '0) && (buf_cnt_q <= BUF_CNT_W'(STRB_WIDTH));
    assign out_valid = active_q && (rem_out_bytes_q != '0) && (buf_cnt_q >= BUF_CNT_W'(beat_bytes));
    assign out_last  = out_valid && is_last_out;

    always_comb begin
        for (int b = 0; b < STRB_WIDTH; b++) begin
            if ((b >= int'(cur_lane_q)) && (b < (int'(cur_lane_q) + int'(beat_bytes)))) begin
                out_strb[b]        = 1'b1;
                out_data[b*8 +: 8] = byte_buf_q[b - int'(cur_lane_q)];
            end else begin
                out_strb[b]        = 1'b0;
                out_data[b*8 +: 8] = 8'h00;
            end
        end
    end

    wire cfg_fire = cfg_valid && cfg_ready;
    wire in_fire  = in_valid  && in_ready;
    wire out_fire = out_valid && out_ready;

    // -------------------------------------------------------------------------
    // 3. 滑动字节缓冲次态计算 (支持同拍 out_fire 移出 + in_fire 压入，零气泡!)
    // -------------------------------------------------------------------------
    logic [7:0]           shifted_buf [0:BUF_BYTES-1];
    logic [7:0]           next_buf    [0:BUF_BYTES-1];
    logic [BUF_CNT_W-1:0] after_out_cnt;
    logic [BUF_CNT_W-1:0] next_buf_cnt;

    always_comb begin
        for (int i = 0; i < BUF_BYTES; i++) begin
            if (out_fire)
                shifted_buf[i] = ((i + int'(beat_bytes)) < BUF_BYTES)
                               ? byte_buf_q[i + int'(beat_bytes)] : 8'h00;
            else
                shifted_buf[i] = byte_buf_q[i];
        end
        after_out_cnt = out_fire ? (buf_cnt_q - BUF_CNT_W'(beat_bytes)) : buf_cnt_q;

        for (int i = 0; i < BUF_BYTES; i++) begin
            next_buf[i] = shifted_buf[i];
            if (in_fire && (i >= int'(after_out_cnt)) && (i < (int'(after_out_cnt) + int'(in_take_bytes)))) begin
                next_buf[i] = in_data[(i - int'(after_out_cnt)) * 8 +: 8];
            end
        end
        next_buf_cnt = after_out_cnt + (in_fire ? BUF_CNT_W'(in_take_bytes) : '0);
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
            buf_cnt_q       <= '0;
        end else if (active_q) begin
            for (int i = 0; i < BUF_BYTES; i++) byte_buf_q[i] <= next_buf[i];
            buf_cnt_q <= next_buf_cnt;

            if (in_fire)
                rem_in_bytes_q <= rem_in_bytes_q - LEN_BYTES_W'(in_take_bytes);

            if (out_fire) begin
                rem_out_bytes_q <= rem_out_bytes_q - LEN_BYTES_W'(beat_bytes);
                cur_lane_q      <= next_lane;
                if (is_last_out) active_q <= 1'b0;
            end
        end
    end
endmodule
