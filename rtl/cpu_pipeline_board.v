// ============================================================================
// cpu_pipeline_board.v —— 流水线版上板顶层（EGO1）
// ----------------------------------------------------------------------------
// 结构与单周期 cpu_board.v 一致：CPU + MMIO 外设寄存器 + 引脚；
// 差异只在时钟方案——流水线目标 100 MHz 直连（CLK_DIV=1），
// 单周期因组合除法路径过长用 0.5 MHz（CLK_DIV=100）。
//
// 端口与引脚（constraints/pins.xdc，两套设计共用）：
//   sys_clk_in    P17  100 MHz 晶振
//   sys_rst_n     P15  复位按键（低有效）
//   led_pin[15:0]      16 个 LED（高电平点亮）
//   seg_cs_pin / seg_data_0_pin / seg_data_1_pin  数码管（共阴、位选段选高有效）
//   sw_pin[7:0] / dip_pin[7:0] / btn_pin[4:0]     拨码开关与按键
//
// MMIO 映射（DESIGN.md §4.2）：
//   0xD0000000 W led[15:0]        0xD0000004 W seg_data0[7:0]
//   0xD0000008 W seg_data1[7:0]   0xD000000C W seg_cs[7:0]
//   0xD0000010 R {dip_pin,sw_pin} 0xD0000014 R btn_pin[4:0]
//
// 时钟约束见 rtl/pipeline/constraints/clk.xdc：
//   默认 CLK_DIV=1（100 MHz 直连），该文件只约束 sys_clk；
//   若综合时序不收敛而改 CLK_DIV，必须同步在该文件添加
//   create_generated_clock（divide_by = 2*CLK_DIV），否则 CPU 时钟域无约束。
// ============================================================================
module cpu_pipeline_board (
    input  wire        sys_clk_in,
    input  wire        sys_rst_n,
    output wire [15:0] led_pin,
    output wire [7:0]  seg_cs_pin,
    output wire [7:0]  seg_data_0_pin,
    output wire [7:0]  seg_data_1_pin,
    input  wire [7:0]  sw_pin,
    input  wire [7:0]  dip_pin,
    input  wire [4:0]  btn_pin
);

    // ---- 可配置分频器 ----
    //   每 CLK_DIV 个 sys_clk 翻转一次，CPU 时钟频率 = 100/(2*CLK_DIV) MHz：
    //   CLK_DIV = 1 -> 50 MHz（默认；100 MHz 综合 WNS=-0.492ns 不收敛，
    //                        主因是 MDU 的 32x32 组合乘法到 DSP 输出的长路径）
    //   CLK_DIV = 2 -> 25 MHz，CLK_DIV = 4 -> 12.5 MHz（进一步保底）
    // 改 CLK_DIV 时必须同步修改 rtl/pipeline/constraints/clk.xdc 的 divide_by。
    parameter CLK_DIV = 1;

    reg [15:0] clk_cnt;
    reg        cpu_clk = 1'b0;
    always @(posedge sys_clk_in) begin
        if (clk_cnt == CLK_DIV[15:0] - 16'd1) begin
            clk_cnt <= 16'd0;
            cpu_clk <= ~cpu_clk;
        end else begin
            clk_cnt <= clk_cnt + 16'd1;
        end
    end
    wire cpu_clk_out = cpu_clk;

    // ---- 复位同步：输入引脚先过两级同步器，内部统一同步复位 ----
    reg rst_n_s1, rst_n_s2;
    always @(posedge cpu_clk_out) begin
        rst_n_s1 <= sys_rst_n;
        rst_n_s2 <= rst_n_s1;
    end
    wire rst_n = rst_n_s2;

    // ---- MMIO 接口 ----
    wire        mmio_wr;
    wire [31:0] mmio_addr;
    wire [31:0] mmio_wdata;
    wire [2:0]  mmio_sel;
    wire [31:0] mmio_rdata;

    // ---- 外设寄存器 ----
    reg [15:0] led_r;
    reg [7:0]  seg0_r, seg1_r, segcs_r;

    always @(posedge cpu_clk_out) begin
        if (!rst_n) begin
            led_r   <= 16'd0;
            seg0_r  <= 8'd0;
            seg1_r  <= 8'd0;
            segcs_r <= 8'd0;
        end else if (mmio_wr) begin
            // 按地址低 5 位译码（0xD0000000 / 04 / 08 / 0C）
            case (mmio_addr[4:2])
                3'd0: led_r   <= mmio_wdata[15:0];   // 0xD0000000：LED
                3'd1: seg0_r  <= mmio_wdata[7:0];    // 0xD0000004：数码管 0 段选
                3'd2: seg1_r  <= mmio_wdata[7:0];    // 0xD0000008：数码管 1 段选
                3'd3: segcs_r <= mmio_wdata[7:0];    // 0xD000000C：数码管位选
                default: ;
            endcase
        end
    end

    // ---- MMIO 读译码 ----
    assign mmio_rdata = (mmio_addr[4:2] == 3'd4) ? {dip_pin, sw_pin} :   // 0xD0000010：拨码开关
                        (mmio_addr[4:2] == 3'd5) ? {27'd0, btn_pin} :    // 0xD0000014：按键
                        32'd0;

    // ---- CPU 例化（观测端口悬空） ----
    cpu_top u_cpu (
        .clk(cpu_clk_out), .rst_n(rst_n),
        .pc_out(), .reg_we(), .reg_wa(), .reg_wd(),
        .mmio_wr(mmio_wr), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata),
        .mmio_sel(mmio_sel), .mmio_rdata(mmio_rdata)
    );

    // ---- 引脚输出 ----
    assign led_pin        = led_r;
    assign seg_cs_pin     = segcs_r;
    assign seg_data_0_pin = seg0_r;
    assign seg_data_1_pin = seg1_r;

endmodule
