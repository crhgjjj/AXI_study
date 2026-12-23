// =============================================================================
// File       : axi_burst_splitter.sv
// Phase      : Phase 4 (北向外挂模块 A) — 跨 4KB、最大拍数、窄传输与 FIXED/WRAP 拆包器
// Features   :
//   1. INCR 模式：自动在 4KB (0x1000) 物理页边界与 MAX_BURST_BEATS 拍数处切分，
//      且统一支持满位宽 (AxSIZE == LOG2_BYTES) 与窄传输 (AxSIZE < LOG2_BYTES) 及非对齐首地址
//   2. FIXED / WRAP 模式：协议规定 FIXED 不递增地址、WRAP 不可随意拆分，自动旁路整笔透传
//      (out_cmd_is_last_sub = 1)，按 2^AxSIZE 精确计算拍数编码 out_cmd_len
//   3. 每笔子突发携带 out_cmd_is_last_sub 与 out_cmd_bytes，供宏观完成合并器与读写重排器锁步协同
// =============================================================================
module axi_burst_splitter #(
    parameter int unsigned ADDR_WIDTH      = 32,
    parameter int unsigned DATA_WIDTH      = 64,
    parameter int unsigned ID_WIDTH        = 4,
    parameter int unsigned LEN_BYTES_W     = 16,  // 单条宏观命令最大字节数位宽 (默认 64KB)
    parameter int unsigned MAX_BURST_BEATS = 16,  // 单笔子突发拍数上限 (<= 256, 匹配 ROB 单槽)
    localparam int unsigned DATA_BYTES     = DATA_WIDTH / 8,
    localparam int unsigned LOG2_BYTES     = $clog2(DATA_BYTES)
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // 1. 上游宏观请求 (支持 INCR/FIXED/WRAP、满位宽/窄传输、任意非对齐与跨 4KB)
    input  logic                    in_cmd_valid,
    output logic                    in_cmd_ready,
    input  logic [ID_WIDTH-1:0]     in_cmd_id,
    input  logic [ADDR_WIDTH-1:0]   in_cmd_addr,
    input  logic [LEN_BYTES_W-1:0]  in_cmd_bytes,    // 搬运总字节数 (>= 1)
    input  logic [2:0]              in_cmd_size,     // 每拍字节数编码: 2^size <= DATA_BYTES
    input  logic [1:0]              in_cmd_burst,    // 2'b00=FIXED, 2'b01=INCR, 2'b10=WRAP

    // 2. 下游合规子突发命令流 (喂给 Sys Guard / Master Core / Realigner)
    output logic                    out_cmd_valid,
    input  logic                    out_cmd_ready,
    output logic [ID_WIDTH-1:0]     out_cmd_id,
    output logic [ADDR_WIDTH-1:0]   out_cmd_addr,
    output logic [7:0]              out_cmd_len,         // 合法 AxLEN (0 ~ MAX_BURST_BEATS-1)
    output logic [2:0]              out_cmd_size,
    output logic [1:0]              out_cmd_burst,
    output logic [LEN_BYTES_W-1:0]  out_cmd_bytes,       // 本子突发覆盖的有效字节数
    output logic                    out_cmd_is_last_sub  // 1=原宏观任务的最后 1 笔子突发
);
    localparam logic [1:0] BURST_INCR = 2'b01;

    logic                   active_q;
    logic [ID_WIDTH-1:0]    cur_id_q;
    logic [ADDR_WIDTH-1:0]  cur_addr_q;
    logic [LEN_BYTES_W-1:0] rem_bytes_q;
    logic [2:0]             cur_size_q;
    logic [1:0]             cur_burst_q;

    // -------------------------------------------------------------------------
    // 1. 统一支持 Full-Width / Narrow INCR 与 FIXED/WRAP 旁路的切分与拍数计算
    // -------------------------------------------------------------------------
    logic [LEN_BYTES_W-1:0] size_bytes;
    logic [LEN_BYTES_W-1:0] size_mask;
    logic [LEN_BYTES_W-1:0] beat_offset;
    logic [12:0]            dist_to_4k;
    logic [LEN_BYTES_W-1:0] bytes_to_4k;
    logic [LEN_BYTES_W-1:0] max_beats_bytes;
    logic [LEN_BYTES_W-1:0] limit_bytes;
    logic [LEN_BYTES_W-1:0] sub_bytes;
    logic [LEN_BYTES_W-1:0] span_bytes;
    logic                   is_incr;

    // 2^cur_size_q 单拍字节数 (如 1B/2B/4B/8B) 与首拍窗口内偏移
    assign is_incr         = (cur_burst_q == BURST_INCR);
    assign size_bytes      = LEN_BYTES_W'(1) << cur_size_q;
    assign size_mask       = size_bytes - LEN_BYTES_W'(1);
    assign beat_offset     = is_incr ? (LEN_BYTES_W'(cur_addr_q[LOG2_BYTES-1:0]) & size_mask) : '0;

    // 4KB 物理页剩余字节数 (1 ~ 4096)
    assign dist_to_4k      = 13'h1000 - {1'b0, cur_addr_q[11:0]};
    assign bytes_to_4k     = LEN_BYTES_W'(dist_to_4k);

    // 扣除首拍非对齐偏移，确保满位宽或窄传输下均不超过 MAX_BURST_BEATS 拍
    assign max_beats_bytes = (LEN_BYTES_W'(MAX_BURST_BEATS) << cur_size_q) - beat_offset;

    assign limit_bytes = (bytes_to_4k < max_beats_bytes) ? bytes_to_4k : max_beats_bytes;

    // FIXED / WRAP 严禁拆分与地址递增，整笔旁路透传；仅 INCR 按 limit_bytes 切分
    assign sub_bytes           = (!is_incr || (rem_bytes_q <= limit_bytes)) ? rem_bytes_q : limit_bytes;
    assign out_cmd_is_last_sub = active_q && (!is_incr || (rem_bytes_q <= limit_bytes));

    // 统一拍数公式：AxLEN = ((sub_bytes + beat_offset - 1) >> cur_size_q)
    assign span_bytes    = sub_bytes + beat_offset;
    assign out_cmd_valid = active_q;
    assign out_cmd_id    = cur_id_q;
    assign out_cmd_addr  = cur_addr_q;
    assign out_cmd_size  = cur_size_q;
    assign out_cmd_burst = cur_burst_q;
    assign out_cmd_bytes = sub_bytes;
    assign out_cmd_len   = 8'((span_bytes - LEN_BYTES_W'(1)) >> cur_size_q);

    assign in_cmd_ready  = !active_q;

    wire in_fire  = in_cmd_valid  && in_cmd_ready;
    wire out_fire = out_cmd_valid && out_cmd_ready;

    // -------------------------------------------------------------------------
    // 2. 拆分状态推进 (仅 INCR 递增地址，第 2 笔子突发自然对齐到 2^cur_size_q)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active_q    <= 1'b0;
            cur_id_q    <= '0;
            cur_addr_q  <= '0;
            rem_bytes_q <= '0;
            cur_size_q  <= '0;
            cur_burst_q <= BURST_INCR;
        end else if (in_fire) begin
            active_q    <= (in_cmd_bytes != '0);
            cur_id_q    <= in_cmd_id;
            cur_addr_q  <= in_cmd_addr;
            rem_bytes_q <= in_cmd_bytes;
            cur_size_q  <= in_cmd_size;
            cur_burst_q <= in_cmd_burst;
        end else if (out_fire) begin
            if (out_cmd_is_last_sub) begin
                active_q    <= 1'b0;
                rem_bytes_q <= '0;
            end else begin
                cur_addr_q  <= cur_addr_q  + ADDR_WIDTH'(sub_bytes);
                rem_bytes_q <= rem_bytes_q - sub_bytes;
            end
        end
    end
endmodule
