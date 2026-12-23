// =============================================================================
// File       : axi4_master_p1.sv
// Phase      : Phase 1 — 基础突发闭环 (OSD = 1, 单 ID, 对齐满位宽 INCR)
// Features   :
//   1. 五通道不对称双向握手 (Sticky VALID, 源端 VALID 绝不组合依赖 READY)
//   2. 基础 INCR 突发 (1~256 beats) 与字节写掩码 WSTRB (含单拍 AWLEN=0 首拍 WLAST)
//   3. 写通路三通道解耦 (AW 与 W 独立生命周期发车/收尾, 吸收任意相位差, B 握手闭环)
//   4. 读写通道全双工独立运行, 单在途阻塞门控 (OSD = 1)
// =============================================================================
module axi4_master_p1 #(
    parameter int unsigned ADDR_WIDTH  = 32,              // 地址总线位宽 (bits)
    parameter int unsigned DATA_WIDTH  = 64,              // 数据总线位宽 (bits，如 32/64/128)
    parameter int unsigned ID_WIDTH    = 4,               // 事务 ID 位宽 (Phase 1 固定输出 0)
    localparam int unsigned STRB_WIDTH = DATA_WIDTH / 8   // 字节掩码位宽 (每字节 1 bit)
) (
    input  logic                    clk,
    input  logic                    rst_n,

    // =========================================================================
    // 1. 北向本地用户写接口 (User Write Command & Stream Interface)
    // =========================================================================
    input  logic                    wr_cmd_valid,
    output logic                    wr_cmd_ready,
    input  logic [ADDR_WIDTH-1:0]   wr_cmd_addr,
    input  logic [7:0]              wr_cmd_len,     // 突发拍数 - 1 (0 ~ 255)

    input  logic                    wr_data_valid,
    output logic                    wr_data_ready,
    input  logic [DATA_WIDTH-1:0]   wr_data,
    input  logic [STRB_WIDTH-1:0]   wr_strb,

    output logic                    wr_done,        // B 响应握手完成单拍脉冲

    // =========================================================================
    // 2. 北向本地用户读接口 (User Read Command & Stream Interface)
    // =========================================================================
    input  logic                    rd_cmd_valid,
    output logic                    rd_cmd_ready,
    input  logic [ADDR_WIDTH-1:0]   rd_cmd_addr,
    input  logic [7:0]              rd_cmd_len,     // 突发拍数 - 1 (0 ~ 255)

    output logic                    rd_data_valid,
    input  logic                    rd_data_ready,
    output logic [DATA_WIDTH-1:0]   rd_data,
    output logic                    rd_last,

    output logic                    rd_done,        // 末拍 RLAST 交付完成单拍脉冲

    // =========================================================================
    // 3. 南向标准 AXI4 Master 五通道接口
    // =========================================================================
    // --- AW 写地址通道 (Master 为源端) ---
    output logic [ID_WIDTH-1:0]     m_axi_awid,     // 写事务 ID
    output logic [ADDR_WIDTH-1:0]   m_axi_awaddr,   // 写突发起始字节地址
    output logic [7:0]              m_axi_awlen,    // 写突发长度 (beats - 1)
    output logic [2:0]              m_axi_awsize,   // 每拍字节数编码: 2^awsize Bytes
    output logic [1:0]              m_axi_awburst,  // 突发类型: 2'b01 = INCR
    output logic                    m_axi_awlock,   // AXI4 为 1-bit: 0=Normal, 1=Exclusive
    output logic [3:0]              m_axi_awcache,  // 存储与缓冲属性
    output logic [2:0]              m_axi_awprot,   // 特权/安全/指令保护属性
    output logic [3:0]              m_axi_awqos,    // 服务质量优先级编码
    output logic                    m_axi_awvalid,  // 写地址与控制信号有效
    input  logic                    m_axi_awready,  // 从机可接收写地址

    // --- W 写数据通道 (Master 为源端，注意 AXI4 已废除 WID 信号) ---
    output logic [DATA_WIDTH-1:0]   m_axi_wdata,    // 写数据
    output logic [STRB_WIDTH-1:0]   m_axi_wstrb,    // 写字节选通掩码
    output logic                    m_axi_wlast,    // 写突发最后一拍指示
    output logic                    m_axi_wvalid,   // 写数据有效
    input  logic                    m_axi_wready,   // 从机可接收写数据

    // --- B 写响应通道 (Master 为宿端) ---
    input  logic [ID_WIDTH-1:0]     m_axi_bid,      // 写响应 ID (Phase 3 启用比对)
    input  logic [1:0]              m_axi_bresp,    // 写响应状态 (2'b00=OKAY, Phase 4 查错)
    input  logic                    m_axi_bvalid,   // 从机写响应有效
    output logic                    m_axi_bready,   // 主机可接收写响应

    // --- AR 读地址通道 (Master 为源端) ---
    output logic [ID_WIDTH-1:0]     m_axi_arid,     // 读事务 ID
    output logic [ADDR_WIDTH-1:0]   m_axi_araddr,   // 读突发起始字节地址
    output logic [7:0]              m_axi_arlen,    // 读突发长度 (beats - 1)
    output logic [2:0]              m_axi_arsize,   // 每拍字节数编码: 2^arsize Bytes
    output logic [1:0]              m_axi_arburst,  // 突发类型: 2'b01 = INCR
    output logic                    m_axi_arlock,   // 1-bit 独占锁标志
    output logic [3:0]              m_axi_arcache,  // 存储与缓冲属性
    output logic [2:0]              m_axi_arprot,   // 保护属性
    output logic [3:0]              m_axi_arqos,    // 服务质量编码
    output logic                    m_axi_arvalid,  // 读地址有效
    input  logic                    m_axi_arready,  // 从机可接收读地址

    // --- R 读数据通道 (Master 为宿端) ---
    input  logic [ID_WIDTH-1:0]     m_axi_rid,      // 读数据 ID (Phase 3 启用分流)
    input  logic [DATA_WIDTH-1:0]   m_axi_rdata,    // 读回数据
    input  logic [1:0]              m_axi_rresp,    // 当前拍读响应状态 (每拍均附带)
    input  logic                    m_axi_rlast,    // 读突发最后一拍指示
    input  logic                    m_axi_rvalid,   // 从机读数据有效
    output logic                    m_axi_rready    // 主机可接收读数据
);

    // 满位宽传输对应的 AxSIZE 常量 (例如 64-bit 总线 -> STRB_WIDTH=8 -> AXI_FULL_SIZE=3'd3)
    localparam logic [2:0] AXI_FULL_SIZE  = 3'($clog2(STRB_WIDTH));
    localparam logic [1:0] AXI_BURST_INCR = 2'b01;

    // Phase 1 暂不使用 BID/BRESP/RID/RRESP，显式消去未使用端口告警
    wire _unused_ok = &{1'b0, m_axi_bid, m_axi_bresp, m_axi_rid, m_axi_rresp};

    // =========================================================================
    // 内部信号完整声明
    // =========================================================================
    // --- 写引擎寄存器与握手事件线网 ---
    logic                  wr_busy_q;     // 写事务在途总标志 (OSD=1 门控)
    logic                  aw_valid_q;    // AW 发送有效寄存器
    logic [ADDR_WIDTH-1:0] aw_addr_q;     // AW 地址锁存寄存器
    logic [7:0]            aw_len_q;      // AW 长度锁存寄存器
    logic                  w_active_q;    // W 数据流发送窗口寄存器
    logic [7:0]            w_rem_cnt_q;   // W 剩余拍数倒计数器

    logic                  wr_cmd_fire;   // 本地写命令握手成功事件
    logic                  aw_fire;       // AXI AW 通道握手成功事件
    logic                  w_fire;        // AXI W  通道单拍握手成功事件
    logic                  b_fire;        // AXI B  通道握手成功事件

    // --- 读引擎寄存器与握手事件线网 ---
    logic                  rd_busy_q;     // 读事务在途总标志 (OSD=1 门控)
    logic                  ar_valid_q;    // AR 发送有效寄存器
    logic [ADDR_WIDTH-1:0] ar_addr_q;     // AR 地址锁存寄存器
    logic [7:0]            ar_len_q;      // AR 长度锁存寄存器
    logic                  r_active_q;    // R 数据流接收窗口寄存器

    logic                  rd_cmd_fire;   // 本地读命令握手成功事件
    logic                  ar_fire;       // AXI AR 通道握手成功事件
    logic                  r_fire;        // AXI R  通道单拍握手成功事件

    // =========================================================================
    // Part A: 写引擎实现 (Write Engine: AW + W + B)
    // =========================================================================
    assign wr_cmd_fire = wr_cmd_valid  && wr_cmd_ready;
    assign aw_fire     = m_axi_awvalid && m_axi_awready;
    assign w_fire      = m_axi_wvalid  && m_axi_wready;
    assign b_fire      = m_axi_bvalid  && m_axi_bready;

    // A1. 单在途门控与写完成脉冲
    assign wr_cmd_ready = !wr_busy_q;
    assign wr_done      = b_fire;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)           wr_busy_q <= 1'b0;
        else if (wr_cmd_fire) wr_busy_q <= 1'b1;
        else if (b_fire)      wr_busy_q <= 1'b0;
    end

    // A2. AW 通道独立发送控制
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            aw_valid_q <= 1'b0;
            aw_addr_q  <= '0;
            aw_len_q   <= 8'd0;
        end else if (wr_cmd_fire) begin
            aw_valid_q <= 1'b1;
            aw_addr_q  <= wr_cmd_addr;
            aw_len_q   <= wr_cmd_len;
        end else if (aw_fire) begin
            aw_valid_q <= 1'b0;
        end
    end

    assign m_axi_awid    = '0;
    assign m_axi_awaddr  = aw_addr_q;
    assign m_axi_awlen   = aw_len_q;
    assign m_axi_awsize  = AXI_FULL_SIZE;
    assign m_axi_awburst = AXI_BURST_INCR;
    assign m_axi_awlock  = 1'b0;
    assign m_axi_awcache = 4'b0000;
    assign m_axi_awprot  = 3'b000;
    assign m_axi_awqos   = 4'b0000;
    assign m_axi_awvalid = aw_valid_q;

    // A3. W 通道独立发送与 WLAST 拍数控制
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            w_active_q  <= 1'b0;
            w_rem_cnt_q <= 8'd0;
        end else if (wr_cmd_fire) begin
            w_active_q  <= 1'b1;
            w_rem_cnt_q <= wr_cmd_len;
        end else if (w_fire) begin
            if (m_axi_wlast)
                w_active_q  <= 1'b0;
            else
                w_rem_cnt_q <= w_rem_cnt_q - 8'd1;
        end
    end

    assign m_axi_wvalid  = w_active_q && wr_data_valid;
    assign wr_data_ready = w_active_q && m_axi_wready;
    assign m_axi_wdata   = wr_data;
    assign m_axi_wstrb   = wr_strb;
    assign m_axi_wlast   = w_active_q && (w_rem_cnt_q == 8'd0);

    // A4. B 通道接收：AW 与末拍 W 全部握手结束后置位 BREADY
    assign m_axi_bready  = wr_busy_q && !aw_valid_q && !w_active_q;

    // =========================================================================
    // Part B: 读引擎实现 (Read Engine: AR + R)
    // =========================================================================
    assign rd_cmd_fire = rd_cmd_valid  && rd_cmd_ready;
    assign ar_fire     = m_axi_arvalid && m_axi_arready;
    assign r_fire      = m_axi_rvalid  && m_axi_rready;

    // B1. 单在途门控与读完成脉冲
    assign rd_cmd_ready = !rd_busy_q;
    assign rd_done      = r_fire && m_axi_rlast;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_busy_q  <= 1'b0;
            ar_valid_q <= 1'b0;
            ar_addr_q  <= '0;
            ar_len_q   <= 8'd0;
            r_active_q <= 1'b0;
        end else begin
            if (rd_cmd_fire) begin
                rd_busy_q  <= 1'b1;
                ar_valid_q <= 1'b1;
                ar_addr_q  <= rd_cmd_addr;
                ar_len_q   <= rd_cmd_len;
            end

            if (ar_fire) begin
                ar_valid_q <= 1'b0;
                r_active_q <= 1'b1;
            end

            if (r_fire && m_axi_rlast) begin
                r_active_q <= 1'b0;
                rd_busy_q  <= 1'b0;
            end
        end
    end

    // B2. AR 通道输出
    assign m_axi_arid    = '0;
    assign m_axi_araddr  = ar_addr_q;
    assign m_axi_arlen   = ar_len_q;
    assign m_axi_arsize  = AXI_FULL_SIZE;
    assign m_axi_arburst = AXI_BURST_INCR;
    assign m_axi_arlock  = 1'b0;
    assign m_axi_arcache = 4'b0000;
    assign m_axi_arprot  = 3'b000;
    assign m_axi_arqos   = 4'b0000;
    assign m_axi_arvalid = ar_valid_q;

    // B3. R 通道流控透传
    assign rd_data_valid = r_active_q && m_axi_rvalid;
    assign m_axi_rready  = r_active_q && rd_data_ready;
    assign rd_data       = m_axi_rdata;
    assign rd_last       = m_axi_rlast;

endmodule
