// =============================================================================
// File       : axi_wr_scoreboard.sv
// Phase      : Phase 3 — 多 ID 写响应记分板 (Write Scoreboard, 替代 P2 的 A4 双计数器)
// Features   :
//   1. 动态分配空闲槽位 (Slot 0 ~ MAX_OSD-1)，追踪每笔在途写的 AWID、AW 完成态与 WLAST 完成态
//   2. 严格遵守 AXI4 写序不对称规则：
//      - W 数据流按 AW 分配顺序通过 slot_id 绑定，绝不交织
//      - B 响应支持按不同 BID 乱序 (OoO) 销账
//   3. 同 ID 强保序：当多笔在途写拥有相同 AWID 时，依靠单调递增序号 (seq_q) 保证
//      总是先销账该 BID 下最老的一笔已完成事务
// =============================================================================
module axi_wr_scoreboard #(
    parameter int unsigned ID_WIDTH = 4,
    parameter int unsigned MAX_OSD  = 4,    // 2 的幂 (>= 2)
    localparam int unsigned SLOT_W  = $clog2(MAX_OSD)
) (
    input  logic                clk,
    input  logic                rst_n,

    // 1. 分配端口 (wr_cmd_fire 发生时申请槽位)
    output logic                sb_full,        // 无空闲槽位，反压入口
    input  logic                alloc_en,       // wr_cmd_fire
    input  logic [ID_WIDTH-1:0] alloc_awid,
    output logic [SLOT_W-1:0]   alloc_slot,     // 分配到的槽位号，传给 AW/W 队列绑定

    // 2. 通道完成打点 (来自 AW 握手与 WLAST 握手)
    input  logic                aw_done_en,     // aw_fire
    input  logic [SLOT_W-1:0]   aw_done_slot,
    input  logic                w_done_en,      // w_last_fire
    input  logic [SLOT_W-1:0]   w_done_slot,

    // 3. AXI B 响应乱序匹配与销账
    input  logic                b_valid,
    output logic                b_ready,        // 存在任意就绪写槽位即开放 (绝不依赖 b_valid!)
    input  logic [ID_WIDTH-1:0] b_id,
    input  logic [1:0]          b_resp,

    // 4. 写完成结果上报 (附带乱序回来的 ID 与错误码)
    output logic                wr_done,
    output logic [ID_WIDTH-1:0] wr_done_id,
    output logic [1:0]          wr_done_resp,
    output logic                sb_empty        // 供 Phase 5 Graceful Drain 检查全部排空
);
    // 序号宽度比 SLOT_W 多 2 bit，利用补码差值符号位可靠比较新旧 (防折返)
    localparam int unsigned SEQ_W = SLOT_W + 2;

    // 槽位状态表 (OTT / Scoreboard Entries)
    logic [MAX_OSD-1:0]  slot_valid_q;
    logic [MAX_OSD-1:0]  slot_aw_done_q;
    logic [MAX_OSD-1:0]  slot_w_done_q;
    logic [ID_WIDTH-1:0] slot_id_q  [0:MAX_OSD-1];
    logic [SEQ_W-1:0]    slot_seq_q [0:MAX_OSD-1];
    logic [SEQ_W-1:0]    next_seq_q;

    // -------------------------------------------------------------------------
    // 1. 空闲槽位查找 (Priority Encoder 找最低号空槽)
    // -------------------------------------------------------------------------
    assign sb_full  = &slot_valid_q;
    assign sb_empty = ~(|slot_valid_q);

    always_comb begin
        alloc_slot = '0;
        for (int i = MAX_OSD - 1; i >= 0; i--) begin
            if (!slot_valid_q[i]) alloc_slot = SLOT_W'(i);
        end
    end

    // -------------------------------------------------------------------------
    // 2. B 通道就绪判别与乱序匹配 (同 BID 取最老槽位，异 BID 自由超车)
    // -------------------------------------------------------------------------
    logic [MAX_OSD-1:0] slot_b_elig; // 该槽位已双双完成 AW 和 WLAST，具备收 B 资格
    assign slot_b_elig = slot_valid_q & slot_aw_done_q & slot_w_done_q;

    // 遵守握手铁律：b_ready 仅取决于内部是否有可收 B 的槽位，不组合依赖 b_valid/b_id
    assign b_ready = |slot_b_elig;

    logic              b_match_found;
    logic [SLOT_W-1:0] b_match_slot;
    logic [SEQ_W-1:0]  b_oldest_seq;

    always_comb begin
        b_match_found = 1'b0;
        b_match_slot  = '0;
        b_oldest_seq  = '0;
        for (int i = 0; i < MAX_OSD; i++) begin
            if (slot_b_elig[i] && (slot_id_q[i] == b_id)) begin
                if (!b_match_found || ($signed(slot_seq_q[i] - b_oldest_seq) < 0)) begin
                    b_match_found = 1'b1;
                    b_match_slot  = SLOT_W'(i);
                    b_oldest_seq  = slot_seq_q[i];
                end
            end
        end
    end

    wire b_fire = b_valid && b_ready;

    assign wr_done      = b_fire && b_match_found;
    assign wr_done_id   = b_id;
    assign wr_done_resp = b_resp;

    // -------------------------------------------------------------------------
    // 3. 记分板时序更新
    // -------------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            slot_valid_q   <= '0;
            slot_aw_done_q <= '0;
            slot_w_done_q  <= '0;
            next_seq_q     <= '0;
            for (int i = 0; i < MAX_OSD; i++) begin
                slot_id_q[i]  <= '0;
                slot_seq_q[i] <= '0;
            end
        end else begin
            // 新写命令分配槽位
            if (alloc_en && !sb_full) begin
                slot_valid_q[alloc_slot]   <= 1'b1;
                slot_aw_done_q[alloc_slot] <= 1'b0;
                slot_w_done_q[alloc_slot]  <= 1'b0;
                slot_id_q[alloc_slot]      <= alloc_awid;
                slot_seq_q[alloc_slot]     <= next_seq_q;
                next_seq_q                 <= next_seq_q + 1'b1;
            end

            // AW 通道与 WLAST 通道异步打点
            if (aw_done_en) slot_aw_done_q[aw_done_slot] <= 1'b1;
            if (w_done_en)  slot_w_done_q[w_done_slot]   <= 1'b1;

            // B 响应按匹配槽位乱序销账
            if (b_fire && b_match_found) begin
                slot_valid_q[b_match_slot]   <= 1'b0;
                slot_aw_done_q[b_match_slot] <= 1'b0;
                slot_w_done_q[b_match_slot]  <= 1'b0;
            end
        end
    end
endmodule
