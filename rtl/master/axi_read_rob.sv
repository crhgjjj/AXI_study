// =============================================================================
// File       : axi_read_rob.sv
// Phase      : Phase 3 — 读重排序缓冲 (Read ROB, 替代 P2 的 B4 R 透传门)
// Features   :
//   1. 支持多 ARID 乱序返回 (Burst-level OoO) 与拍级读数据交织 (Beat-level Read Interleaving)
//   2. 循环槽位队列 (head_q -> tail_q 天然按发起先后排序)：
//      - 同一 RID 有多笔在途读时，从 head_q 顺次扫描自动命中“最老未收完”的同 ID 槽位 (同 ID 强保序)
//      - 不同 RID 的数据拍交叉到达时，按各自独立的 slot_wr_beat_q 写入专属 RAM 块
//   3. 天然内嵌读缓冲预分配：每槽预留整块 MAX_BURST_BEATS 空间，只要槽位已分配，
//      R 通道吸收乱序/交织数据时永不溢出反压片上互联
//   4. 切通式按序吐出 (Cut-Through In-Order Readout)：队头槽位有数据即可流式吐给北向，
//      后序槽位即使早已收齐也须等队头 RLAST 交付完毕后再无缝接力弹出
// =============================================================================
module axi_read_rob #(
    parameter int unsigned DATA_WIDTH      = 64,
    parameter int unsigned ID_WIDTH        = 4,
    parameter int unsigned MAX_OSD         = 4,   // 槽位数 (2 的幂, >= 2)
    parameter int unsigned MAX_BURST_BEATS = 16,  // 单槽最大突发拍数 (如 16 拍, 2 的幂)
    localparam int unsigned SLOT_W         = $clog2(MAX_OSD),
    localparam int unsigned BEAT_W         = $clog2(MAX_BURST_BEATS)
) (
    input  logic                  clk,
    input  logic                  rst_n,

    // 1. 命令入口按原序分配 ROB 槽位 (rd_cmd_fire)
    output logic                  rob_full,       // 无空闲槽位，反压 rd_cmd_ready
    output logic                  rob_empty,      // 供 Phase 5 Graceful Drain 检查
    input  logic                  alloc_en,       // rd_cmd_fire
    input  logic [ID_WIDTH-1:0]   alloc_arid,

    // 2. AR 握手确认 (防止提前接收未握手 AR 的噪声 RVALID)
    input  logic                  ar_sent_en,     // ar_fire

    // 3. AXI R 通道输入 (支持乱序 RID 与拍级读交织)
    input  logic                  r_valid,
    output logic                  r_ready,
    input  logic [ID_WIDTH-1:0]   r_id,
    input  logic [DATA_WIDTH-1:0] r_data,
    input  logic [1:0]            r_resp,
    input  logic                  r_last,

    // 4. 北向严格保序读数据流输出
    output logic                  rd_data_valid,
    input  logic                  rd_data_ready,
    output logic [DATA_WIDTH-1:0] rd_data,
    output logic [1:0]            rd_resp,
    output logic                  rd_last,
    output logic                  rd_done         // 队头整笔突发按序交付完成脉冲
);
    localparam int unsigned BEAT_CNT_W = BEAT_W + 1; // 0 ~ MAX_BURST_BEATS

    // 槽位循环指针 (额外 1-bit 折返位区分满与空)
    logic [SLOT_W:0]      head_q, tail_q;
    logic [SLOT_W-1:0]    head_idx, tail_idx;

    // 各槽位元数据
    logic [MAX_OSD-1:0]   slot_valid_q;                // 槽位已分配未弹出
    logic [MAX_OSD-1:0]   slot_rx_done_q;              // 该槽位已收到 AXI RLAST
    logic [ID_WIDTH-1:0]  slot_arid_q    [0:MAX_OSD-1];
    logic [BEAT_CNT_W-1:0] slot_wr_cnt_q [0:MAX_OSD-1]; // 该槽位已写入几拍 (独立拍指针支持交织!)

    // 分槽数据与响应缓存 RAM (总容量 MAX_OSD × MAX_BURST_BEATS 拍)
    logic [DATA_WIDTH-1:0] data_mem [0:MAX_OSD-1][0:MAX_BURST_BEATS-1];
    logic [1:0]            resp_mem [0:MAX_OSD-1][0:MAX_BURST_BEATS-1];
    logic                  last_mem [0:MAX_OSD-1][0:MAX_BURST_BEATS-1];

    // 队头顺序弹出拍指针 & 已发 AR 待收 R 计数
    logic [BEAT_CNT_W-1:0] head_rd_cnt_q;
    logic [SLOT_W:0]       ar_pending_cnt_q;

    assign head_idx  = head_q[SLOT_W-1:0];
    assign tail_idx  = tail_q[SLOT_W-1:0];
    assign rob_empty = (head_q == tail_q);
    assign rob_full  = (head_q[SLOT_W] != tail_q[SLOT_W]) && (head_idx == tail_idx);

    // -------------------------------------------------------------------------
    // 1. R 通道乱序/交织写入路由：从 head_q 顺次扫描，命中“最老未收完”的同 RID 槽位
    // -------------------------------------------------------------------------
    logic              r_slot_hit;
    logic [SLOT_W-1:0] r_slot_idx;

    always_comb begin
        r_slot_hit = 1'b0;
        r_slot_idx = '0;
        for (int k = 0; k < MAX_OSD; k++) begin
            logic [SLOT_W-1:0] s;
            s = head_idx + SLOT_W'(k);
            if (!r_slot_hit && slot_valid_q[s] && !slot_rx_done_q[s] && (slot_arid_q[s] == r_id)) begin
                r_slot_hit = 1'b1;
                r_slot_idx = s;
            end
        end
    end

    // 只要已有 AR 发出且存在未收完的 ROB 槽位，即开放 RREADY (每槽空间已预分配，绝不溢出!)
    assign r_ready = (ar_pending_cnt_q != '0) && (|(slot_valid_q & ~slot_rx_done_q));

    wire r_fire      = r_valid && r_ready;
    wire r_last_fire = r_fire  && r_last;

    // -------------------------------------------------------------------------
    // 2. 队头按原序流式弹出 (仅允许 head_idx 槽位吐出，后序槽位自动排队等待)
    // -------------------------------------------------------------------------
    wire head_has_beat = slot_valid_q[head_idx] && (head_rd_cnt_q < slot_wr_cnt_q[head_idx]);

    assign rd_data_valid = head_has_beat;
    assign rd_data       = data_mem[head_idx][head_rd_cnt_q[BEAT_W-1:0]];
    assign rd_resp       = resp_mem[head_idx][head_rd_cnt_q[BEAT_W-1:0]];
    assign rd_last       = last_mem[head_idx][head_rd_cnt_q[BEAT_W-1:0]];

    wire out_fire      = rd_data_valid && rd_data_ready;
    wire out_last_fire = out_fire      && rd_last;
    assign rd_done     = out_last_fire;

    // -------------------------------------------------------------------------
    // 3. ROB 指针、槽位状态与 RAM 写入更新
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            head_q           <= '0;
            tail_q           <= '0;
            head_rd_cnt_q    <= '0;
            ar_pending_cnt_q <= '0;
            slot_valid_q     <= '0;
            slot_rx_done_q   <= '0;
            for (int i = 0; i < MAX_OSD; i++) begin
                slot_arid_q[i]   <= '0;
                slot_wr_cnt_q[i] <= '0;
            end
        end else begin
            // 待收 R 的 AR 笔数追踪
            ar_pending_cnt_q <= ar_pending_cnt_q
                              + (SLOT_W+1)'(ar_sent_en)
                              - (SLOT_W+1)'(r_last_fire);

            // (A) 新读命令在 tail 分配槽位
            if (alloc_en && !rob_full) begin
                slot_valid_q[tail_idx]   <= 1'b1;
                slot_rx_done_q[tail_idx] <= 1'b0;
                slot_arid_q[tail_idx]    <= alloc_arid;
                slot_wr_cnt_q[tail_idx]  <= '0;
                tail_q                   <= tail_q + 1'b1;
            end

            // (B) AXI R 乱序/交织单拍写入对应槽位的独立拍偏移
            if (r_fire && r_slot_hit) begin
                data_mem[r_slot_idx][slot_wr_cnt_q[r_slot_idx][BEAT_W-1:0]] <= r_data;
                resp_mem[r_slot_idx][slot_wr_cnt_q[r_slot_idx][BEAT_W-1:0]] <= r_resp;
                last_mem[r_slot_idx][slot_wr_cnt_q[r_slot_idx][BEAT_W-1:0]] <= r_last;
                slot_wr_cnt_q[r_slot_idx] <= slot_wr_cnt_q[r_slot_idx] + 1'b1;
                if (r_last) slot_rx_done_q[r_slot_idx] <= 1'b1;
            end

            // (C) 队头按原序弹出数据，末拍交付后释放队头槽位并推进 head_q
            if (out_fire) begin
                if (rd_last) begin
                    slot_valid_q[head_idx]   <= 1'b0;
                    slot_rx_done_q[head_idx] <= 1'b0;
                    head_rd_cnt_q            <= '0;
                    head_q                   <= head_q + 1'b1;
                end else begin
                    head_rd_cnt_q            <= head_rd_cnt_q + 1'b1;
                end
            end
        end
    end
endmodule
