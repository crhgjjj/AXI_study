// =============================================================================
// File       : axi_sys_guard.sv
// Role       : 北向入口系统门控 — 同地址 RAW 保序屏障 + OSD 优雅排空 (Graceful Drain)
// Features   :
//   1. #15 同地址跨读写保序 (RAW Hazard Barrier)：
//      记录所有已发往 Core 但尚未收到 B 响应的在途写地址区间 [base, end]；
//      若新到的读请求区间与任一在途写区间重叠，硬阻塞读命令直至对应写的 B 响应返回！
//   2. #19 OSD 优雅排空 (Graceful Drain / 低功耗与软复位安全断连)：
//      收到 drain_req=1 后立即封锁新读写入口，等待 Core 读写全部归零且跟踪表清空后再拉高 drain_ack
// =============================================================================
module axi_sys_guard #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned LEN_BYTES_W = 16,
    parameter int unsigned MAX_OSD     = 4,
    localparam int unsigned SLOT_W     = $clog2(MAX_OSD)
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // 1. 系统低功耗/软复位优雅排空接口 (#19 Graceful Drain)
    input  logic                    drain_req,
    output logic                    drain_ack,
    input  logic                    core_wr_idle,
    input  logic                    core_rd_idle,

    // 2. 上游写子突发入口 -> 下游送往写引擎内核
    input  logic                    in_wr_valid,
    output logic                    in_wr_ready,
    input  logic [ID_WIDTH-1:0]     in_wr_id,
    input  logic [ADDR_WIDTH-1:0]   in_wr_addr,
    input  logic [LEN_BYTES_W-1:0]  in_wr_bytes,

    output logic                    out_wr_valid,
    input  logic                    out_wr_ready,
    output logic [ID_WIDTH-1:0]     out_wr_id,
    output logic [ADDR_WIDTH-1:0]   out_wr_addr,
    output logic [LEN_BYTES_W-1:0]  out_wr_bytes,

    // 3. 来自写引擎内核的 B 响应完成反馈 (唯有 B 返回才能解除同地址 RAW 阻塞!)
    input  logic                    core_wr_done,
    input  logic [ID_WIDTH-1:0]     core_wr_done_id,

    // 4. 上游读子突发入口 -> 下游送往读引擎内核 (受 RAW 屏障与 Drain 双重保护)
    input  logic                    in_rd_valid,
    output logic                    in_rd_ready,
    input  logic [ID_WIDTH-1:0]     in_rd_id,
    input  logic [ADDR_WIDTH-1:0]   in_rd_addr,
    input  logic [LEN_BYTES_W-1:0]  in_rd_bytes,

    output logic                    out_rd_valid,
    input  logic                    out_rd_ready,
    output logic [ID_WIDTH-1:0]     out_rd_id,
    output logic [ADDR_WIDTH-1:0]   out_rd_addr,
    output logic [LEN_BYTES_W-1:0]  out_rd_bytes,

    output logic                    raw_stall_mon
);
    localparam int unsigned SEQ_W = SLOT_W + 2;

    logic [MAX_OSD-1:0]    trk_valid_q;
    logic [ID_WIDTH-1:0]   trk_id_q   [0:MAX_OSD-1];
    logic [ADDR_WIDTH-1:0] trk_base_q [0:MAX_OSD-1];
    logic [ADDR_WIDTH-1:0] trk_end_q  [0:MAX_OSD-1];
    logic [SEQ_W-1:0]      trk_seq_q  [0:MAX_OSD-1];
    logic [SEQ_W-1:0]      next_seq_q;

    wire trk_full  = &trk_valid_q;
    wire trk_empty = ~(|trk_valid_q);

    // -------------------------------------------------------------------------
    // 1. 找空槽 (用于登记新写区间) & 按 core_wr_done_id 找最老槽位 (B 返回时销账)
    // -------------------------------------------------------------------------
    logic [SLOT_W-1:0] alloc_slot;
    always_comb begin
        alloc_slot = '0;
        for (int i = MAX_OSD - 1; i >= 0; i--) begin
            if (!trk_valid_q[i]) alloc_slot = SLOT_W'(i);
        end
    end

    logic              free_hit;
    logic [SLOT_W-1:0] free_slot;
    logic [SEQ_W-1:0]  oldest_seq;
    always_comb begin
        free_hit   = 1'b0;
        free_slot  = '0;
        oldest_seq = '0;
        for (int i = 0; i < MAX_OSD; i++) begin
            if (trk_valid_q[i] && (trk_id_q[i] == core_wr_done_id)) begin
                if (!free_hit || ($signed(trk_seq_q[i] - oldest_seq) < 0)) begin
                    free_hit   = 1'b1;
                    free_slot  = SLOT_W'(i);
                    oldest_seq = trk_seq_q[i];
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // 2. 同地址 RAW 重叠碰撞检测：判断 [rd_base, rd_end] 是否与任意在途写区间相交
    // -------------------------------------------------------------------------
    logic [ADDR_WIDTH-1:0] rd_base, rd_end;
    logic [MAX_OSD-1:0]    raw_hit_vec;
    logic                  raw_hazard;

    assign rd_base = in_rd_addr;
    assign rd_end  = in_rd_addr + ADDR_WIDTH'(in_rd_bytes) - ADDR_WIDTH'(1);

    always_comb begin
        for (int i = 0; i < MAX_OSD; i++) begin
            raw_hit_vec[i] = trk_valid_q[i] &&
                             (rd_base <= trk_end_q[i]) &&
                             (trk_base_q[i] <= rd_end);
        end
    end

    assign raw_hazard    = |raw_hit_vec;
    assign raw_stall_mon = in_rd_valid && raw_hazard;

    // -------------------------------------------------------------------------
    // 3. 门控透传与优雅排空 (Drain) 逻辑
    // -------------------------------------------------------------------------
    assign out_wr_valid = in_wr_valid && !drain_req && !trk_full;
    assign in_wr_ready  = out_wr_ready && !drain_req && !trk_full;
    assign out_wr_id    = in_wr_id;
    assign out_wr_addr  = in_wr_addr;
    assign out_wr_bytes = in_wr_bytes;

    assign out_rd_valid = in_rd_valid && !drain_req && !raw_hazard;
    assign in_rd_ready  = out_rd_ready && !drain_req && !raw_hazard;
    assign out_rd_id    = in_rd_id;
    assign out_rd_addr  = in_rd_addr;
    assign out_rd_bytes = in_rd_bytes;

    assign drain_ack = drain_req && core_wr_idle && core_rd_idle && trk_empty;

    wire wr_issue_fire = out_wr_valid && out_wr_ready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            trk_valid_q <= '0;
            next_seq_q  <= '0;
            for (int i = 0; i < MAX_OSD; i++) begin
                trk_id_q[i]   <= '0;
                trk_base_q[i] <= '0;
                trk_end_q[i]  <= '0;
                trk_seq_q[i]  <= '0;
            end
        end else begin
            if (wr_issue_fire) begin
                trk_valid_q[alloc_slot] <= 1'b1;
                trk_id_q[alloc_slot]    <= in_wr_id;
                trk_base_q[alloc_slot]  <= in_wr_addr;
                trk_end_q[alloc_slot]   <= in_wr_addr + ADDR_WIDTH'(in_wr_bytes) - ADDR_WIDTH'(1);
                trk_seq_q[alloc_slot]   <= next_seq_q;
                next_seq_q              <= next_seq_q + 1'b1;
            end
            if (core_wr_done && free_hit) begin
                trk_valid_q[free_slot] <= 1'b0;
            end
        end
    end
endmodule
