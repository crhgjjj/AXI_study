// =============================================================================
// File       : axi_skid_slice.sv
// Phase      : Phase 5A (南向外挂模块) — 全双向零气泡时序切片 (Full Skid / Spill Register)
// Features   :
//   1. 前向全寄存：m_valid 与 m_data 均为纯触发器输出，切断长前向组合路径
//   2. 反向全寄存：s_ready = !skid_valid_q 为纯触发器输出，彻底切断跨模块 READY 反压链
//   3. 100% 满吞吐零气泡：通过 main_q + skid_q 双槽弹性缓冲，在下游突然拉低 m_ready 时
//      稳稳接住在途 1 拍数据不丢失，恢复后无缝续传，可任意套在 AXI4 五个通道物理端口上
// =============================================================================
module axi_skid_slice #(
    parameter int unsigned WIDTH = 64
) (
    input  logic             clk,
    input  logic             rst_n,

    // 上游输入流 (连接 Master Core 或 Interconnect 出口)
    input  logic             s_valid,
    output logic             s_ready,    // 纯寄存器输出 (!skid_valid_q)
    input  logic [WIDTH-1:0] s_data,

    // 下游输出流 (连接物理总线边界)
    output logic             m_valid,    // 纯寄存器输出 (main_valid_q)
    input  logic             m_ready,
    output logic [WIDTH-1:0] m_data      // 纯寄存器输出 (main_data_q)
);
    logic             main_valid_q;
    logic [WIDTH-1:0] main_data_q;
    logic             skid_valid_q;      // 弹性副槽：专门在下游突发反压时接住上游在途 1 拍
    logic [WIDTH-1:0] skid_data_q;

    // 双向输出全部来自纯寄存器，零跨模块组合穿透！
    assign s_ready = !skid_valid_q;
    assign m_valid = main_valid_q;
    assign m_data  = main_data_q;

    wire s_fire = s_valid && s_ready;
    wire m_fire = m_valid && m_ready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            main_valid_q <= 1'b0;
            main_data_q  <= '0;
            skid_valid_q <= 1'b0;
            skid_data_q  <= '0;
        end else begin
            // 情况 1：主槽满且副槽满 (此前已被反压填满)，等待下游取走主槽后把副槽顶入主槽
            if (skid_valid_q) begin
                if (m_fire) begin
                    main_valid_q <= 1'b1;
                    main_data_q  <= skid_data_q;
                    skid_valid_q <= 1'b0;
                end
            // 情况 2：正常流水态 (副槽空)
            end else begin
                if (main_valid_q && !m_ready) begin
                    // 下游突然反压 (m_ready=0)，主槽不动；若上游有数据发来，存入副槽吸收！
                    if (s_fire) begin
                        skid_valid_q <= 1'b1;
                        skid_data_q  <= s_data;
                    end
                end else begin
                    // 主槽为空，或下游本拍同步取走主槽 (m_fire=1)：直接把新数据装入主槽 (0 气泡!)
                    main_valid_q <= s_fire;
                    if (s_fire) main_data_q <= s_data;
                end
            end
        end
    end
endmodule
