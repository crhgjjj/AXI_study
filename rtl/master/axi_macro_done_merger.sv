// =============================================================================
// File       : axi_macro_done_merger.sv
// Role       : 宏观完成合并与错误粘滞聚合模块 (多子突发归并回单次 wr/rd_macro_done)
// Dependency : rtl/common/axi_fwft_fifo.sv
// =============================================================================
module axi_macro_done_merger #(
    parameter int unsigned ID_WIDTH = 4,
    parameter int unsigned MAX_OSD  = 4,
    localparam int unsigned SLOT_W  = $clog2(MAX_OSD),
    localparam int unsigned NUM_IDS = (1 << ID_WIDTH)
) (
    input  logic                clk,
    input  logic                rst_n,

    // 1. 写子突发发射登记 & 完成回收 (多 ID 乱序安全)
    output logic                wr_mrg_full,
    input  logic                wr_sub_issue,
    input  logic [ID_WIDTH-1:0] wr_sub_issue_id,
    input  logic                wr_sub_is_last,

    input  logic                wr_sub_done,
    input  logic [ID_WIDTH-1:0] wr_sub_done_id,
    input  logic [1:0]          wr_sub_done_resp,

    output logic                wr_macro_done,
    output logic [ID_WIDTH-1:0] wr_macro_done_id,
    output logic [1:0]          wr_macro_resp,

    // 2. 读子突发发射登记 & 重排完成回收 (经 Read ROB 后已严格保序)
    output logic                rd_mrg_full,
    input  logic                rd_sub_issue,
    input  logic                rd_sub_is_last,

    input  logic                rd_out_beat_fire,
    input  logic [1:0]          rd_out_beat_resp,
    input  logic                rd_out_sub_last,

    output logic                rd_cur_is_last,
    output logic                rd_macro_done,
    output logic [1:0]          rd_macro_resp
);
    localparam int unsigned SEQ_W = SLOT_W + 2;

    // =========================================================================
    // Part A: 写宏观完成合并 (支持多 ID 乱序完成 + 同 ID 严格保序归并)
    // =========================================================================
    logic [MAX_OSD-1:0]  wr_v_q;
    logic [MAX_OSD-1:0]  wr_last_q;
    logic [ID_WIDTH-1:0] wr_id_q  [0:MAX_OSD-1];
    logic [SEQ_W-1:0]    wr_seq_q [0:MAX_OSD-1];
    logic [SEQ_W-1:0]    wr_next_seq_q;
    logic [1:0]          wr_id_resp_q [0:NUM_IDS-1];

    assign wr_mrg_full = &wr_v_q;

    logic [SLOT_W-1:0] wr_alloc_slot;
    always_comb begin
        wr_alloc_slot = '0;
        for (int i = MAX_OSD - 1; i >= 0; i--) begin
            if (!wr_v_q[i]) wr_alloc_slot = SLOT_W'(i);
        end
    end

    logic              wr_hit;
    logic [SLOT_W-1:0] wr_hit_slot;
    logic [SEQ_W-1:0]  wr_oldest_seq;
    always_comb begin
        wr_hit        = 1'b0;
        wr_hit_slot   = '0;
        wr_oldest_seq = '0;
        for (int i = 0; i < MAX_OSD; i++) begin
            if (wr_v_q[i] && (wr_id_q[i] == wr_sub_done_id)) begin
                if (!wr_hit || ($signed(wr_seq_q[i] - wr_oldest_seq) < 0)) begin
                    wr_hit        = 1'b1;
                    wr_hit_slot   = SLOT_W'(i);
                    wr_oldest_seq = wr_seq_q[i];
                end
            end
        end
    end

    logic [1:0] wr_prev_resp, wr_merged_resp;
    assign wr_prev_resp   = wr_id_resp_q[wr_sub_done_id];
    assign wr_merged_resp = wr_prev_resp[1]     ? wr_prev_resp
                          : wr_sub_done_resp[1] ? wr_sub_done_resp
                          : (wr_prev_resp != 2'b00 ? wr_prev_resp : wr_sub_done_resp);

    assign wr_macro_done    = wr_sub_done && wr_hit && wr_last_q[wr_hit_slot];
    assign wr_macro_done_id = wr_sub_done_id;
    assign wr_macro_resp    = wr_merged_resp;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_v_q        <= '0;
            wr_last_q     <= '0;
            wr_next_seq_q <= '0;
            for (int i = 0; i < MAX_OSD; i++) begin
                wr_id_q[i]  <= '0;
                wr_seq_q[i] <= '0;
            end
            for (int j = 0; j < NUM_IDS; j++) wr_id_resp_q[j] <= 2'b00;
        end else begin
            if (wr_sub_issue && !wr_mrg_full) begin
                wr_v_q[wr_alloc_slot]    <= 1'b1;
                wr_last_q[wr_alloc_slot] <= wr_sub_is_last;
                wr_id_q[wr_alloc_slot]   <= wr_sub_issue_id;
                wr_seq_q[wr_alloc_slot]  <= wr_next_seq_q;
                wr_next_seq_q            <= wr_next_seq_q + 1'b1;
            end
            if (wr_sub_done && wr_hit) begin
                wr_v_q[wr_hit_slot] <= 1'b0;
                if (wr_last_q[wr_hit_slot])
                    wr_id_resp_q[wr_sub_done_id] <= 2'b00;
                else
                    wr_id_resp_q[wr_sub_done_id] <= wr_merged_resp;
            end
        end
    end

    // =========================================================================
    // Part B: 读宏观完成合并 (因 Read ROB 已严格保序，仅需 1-bit FWFT 队列!)
    // =========================================================================
    logic       rd_last_fifo_empty;
    logic       rd_head_is_last;
    logic [1:0] rd_resp_acc_q;

    wire rd_sub_finish = rd_out_beat_fire && rd_out_sub_last;

    axi_fwft_fifo #(
        .WIDTH (1),
        .DEPTH (MAX_OSD)
    ) u_rd_last_fifo (
        .clk   (clk),
        .rst_n (rst_n),
        .push  (rd_sub_issue),
        .din   (rd_sub_is_last),
        .full  (rd_mrg_full),
        .pop   (rd_sub_finish),
        .dout  (rd_head_is_last),
        .empty (rd_last_fifo_empty)
    );

    logic [1:0] rd_merged_resp;
    assign rd_merged_resp = rd_resp_acc_q[1]    ? rd_resp_acc_q
                          : rd_out_beat_resp[1] ? rd_out_beat_resp
                          : (rd_resp_acc_q != 2'b00 ? rd_resp_acc_q : rd_out_beat_resp);

    assign rd_cur_is_last = !rd_last_fifo_empty && rd_head_is_last;
    assign rd_macro_done  = rd_sub_finish && rd_cur_is_last;
    assign rd_macro_resp  = rd_merged_resp;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_resp_acc_q <= 2'b00;
        end else if (rd_out_beat_fire) begin
            if (rd_out_sub_last && !rd_last_fifo_empty && rd_head_is_last)
                rd_resp_acc_q <= 2'b00;
            else
                rd_resp_acc_q <= rd_merged_resp;
        end
    end
endmodule
