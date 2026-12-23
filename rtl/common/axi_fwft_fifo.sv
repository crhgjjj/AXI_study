// =============================================================================
// File       : axi_fwft_fifo.sv
// Description: 轻量级 FWFT (First-Word Fall-Through / Show-Ahead) 同步 FIFO
//              非空 (!empty) 当拍队头数据 dout 即刻有效，天然契合流式 valid/ready 直连
// =============================================================================
module axi_fwft_fifo #(
    parameter int unsigned WIDTH = 32,
    parameter int unsigned DEPTH = 4    // 必须为 >= 2 的 2 的幂 (2, 4, 8, 16...)
) (
    input  logic             clk,
    input  logic             rst_n,
    input  logic             push,
    input  logic [WIDTH-1:0] din,
    output logic             full,
    input  logic             pop,
    output logic [WIDTH-1:0] dout,
    output logic             empty
);
    localparam int unsigned PTR_W = $clog2(DEPTH);

    logic [WIDTH-1:0] mem [0:DEPTH-1];
    logic [PTR_W:0]   wr_ptr_q, rd_ptr_q; // 最高位为折返标志位，用于区分空与满

    assign empty = (wr_ptr_q == rd_ptr_q);
    assign full  = (wr_ptr_q[PTR_W] != rd_ptr_q[PTR_W]) &&
                   (wr_ptr_q[PTR_W-1:0] == rd_ptr_q[PTR_W-1:0]);
    assign dout  = mem[rd_ptr_q[PTR_W-1:0]];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_ptr_q <= '0;
            rd_ptr_q <= '0;
        end else begin
            if (push && !full) begin
                mem[wr_ptr_q[PTR_W-1:0]] <= din;
                wr_ptr_q <= wr_ptr_q + 1'b1;
            end
            if (pop && !empty) begin
                rd_ptr_q <= rd_ptr_q + 1'b1;
            end
        end
    end
endmodule
