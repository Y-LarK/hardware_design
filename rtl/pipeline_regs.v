// ============================================================================
// pipeline_regs.v —— 四级流水寄存器（IF/ID、ID/EX、EX/MEM、MEM/WB）
// ----------------------------------------------------------------------------
// 本文件包含四个独立的寄存器模块，供 cpu_top 例化：
//   if_id_reg  : 保存 PC 与有效位。指令本身由 imem 的同步读输出寄存器提供
//                （见 imem.v 的时序说明），因此这里**不再存 instr**，避免
//                「BRAM 输出寄存器 + IF/ID 寄存器」两级延迟导致 PC/指令错位。
//   id_ex_reg  : 保存译码后的操作数、立即数、ALU 控制与写回目标。
//   ex_mem_reg : 保存 ALU 结果（兼作访存地址）、存储数据与 MEM 级控制。
//   mem_wb_reg : 保存 MEM 级读数据、ALU 结果与 WB 级控制。
//
// 停顿 / 冲刷约定（Step 2 起）：
//   en    = 0 时整级保持；
//   flush = 1 时清有效位与控制信号，注入 bubble（数据字段保持不清）。
// cpu_top 的接法：停顿拍冻结 PC/IF/ID，ID/EX 灌 bubble（en 常开 + flush=stall），
// EX/MEM 与 MEM/WB 继续前进，使 load 数据能进入 MEM/WB 供下一拍转发。
// ============================================================================

// ----------------------------------------------------------------------------
// IF/ID：PC + 有效位
// ----------------------------------------------------------------------------
module if_id_reg (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        en,
    input  wire        flush,
    input  wire [31:0] pc_in,
    input  wire        valid_in,
    output reg  [31:0] pc_out,
    output reg         valid_out
);

    always @(posedge clk) begin
        if (!rst_n) begin
            pc_out    <= 32'd0;
            valid_out <= 1'b0;
        end else if (flush) begin
            valid_out <= 1'b0;
        end else if (en) begin
            pc_out    <= pc_in;
            valid_out <= valid_in;
        end
    end

endmodule

// ----------------------------------------------------------------------------
// ID/EX：操作数 + 控制
// ----------------------------------------------------------------------------
module id_ex_reg (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        en,
    input  wire        flush,
    input  wire        valid_in,
    input  wire [31:0] pc_in,
    input  wire [4:0]  ra1_in,        // 源寄存器 1 号（指令 rj）：转发判据要在 EX 级比对寄存器号
    input  wire [4:0]  ra2_in,        // 第二源寄存器号（3R 指令为 rk，其余为 rd）
    input  wire [31:0] imm_in,        // 扩展后的立即数（数据字段：分支/JIRL 在 EX 级算跳转目标用）
    input  wire [2:0]  branch_op_in,  // 分支类型（控制字段：0=无 1=BEQ 2=BNE 3=BLT 4=BGE 5=BLTU 6=BGEU）
    input  wire [1:0]  jump_op_in,    // 跳转类型（控制字段：0=无 1=B 2=BL 3=JIRL）
    input  wire        alu_src_in,    // ALU B 口是否用立即数（1=立即数，B 口读 rk 才需转发）
    input  wire [31:0] alu_a_in,
    input  wire [31:0] alu_b_in,
    input  wire [31:0] store_data_in,
    input  wire [4:0]  shamt_in,
    input  wire [5:0]  alu_op_in,
    // 乘除控制（控制字段：flush 时清 0，bubble 不得再发起 MDU 运算）
    input  wire        mul_valid_in,
    input  wire        div_valid_in,
    input  wire [1:0]  mul_op_in,     // 0=MUL.W 1=MULH.W 2=MULH.WU
    input  wire [1:0]  div_op_in,     // 0=DIV.W 1=DIV.WU 2=MOD.W 3=MOD.WU
    input  wire [4:0]  dest_in,
    input  wire        reg_we_in,
    input  wire        mem_wen_in,
    input  wire [2:0]  mem_sel_in,
    input  wire [2:0]  wb_sel_in,
    output reg         valid_out,
    output reg  [31:0] pc_out,
    output reg  [4:0]  ra1_out,
    output reg  [4:0]  ra2_out,
    output reg  [31:0] imm_out,       // 数据字段，与 alu_a/alu_b 同类：flush 不清
    output reg  [2:0]  branch_op_out, // 控制字段：flush 清 0，bubble 不触发分支判定
    output reg  [1:0]  jump_op_out,   // 控制字段：flush 清 0
    output reg         alu_src_out,
    output reg  [31:0] alu_a_out,
    output reg  [31:0] alu_b_out,
    output reg  [31:0] store_data_out,
    output reg  [4:0]  shamt_out,
    output reg  [5:0]  alu_op_out,
    output reg         mul_valid_out,
    output reg         div_valid_out,
    output reg  [1:0]  mul_op_out,
    output reg  [1:0]  div_op_out,
    output reg  [4:0]  dest_out,
    output reg         reg_we_out,
    output reg         mem_wen_out,
    output reg  [2:0]  mem_sel_out,
    output reg  [2:0]  wb_sel_out
);

    always @(posedge clk) begin
        if (!rst_n) begin
            valid_out      <= 1'b0;
            pc_out         <= 32'd0;
            ra1_out        <= 5'd0;
            ra2_out        <= 5'd0;
            imm_out        <= 32'd0;
            branch_op_out  <= 3'd0;
            jump_op_out    <= 2'd0;
            alu_src_out    <= 1'b0;
            alu_a_out      <= 32'd0;
            alu_b_out      <= 32'd0;
            store_data_out <= 32'd0;
            shamt_out      <= 5'd0;
            alu_op_out     <= 6'd0;
            // 乘除控制复位清 0
            mul_valid_out  <= 1'b0;
            div_valid_out  <= 1'b0;
            mul_op_out     <= 2'd0;
            div_op_out     <= 2'd0;
            dest_out       <= 5'd0;
            reg_we_out     <= 1'b0;
            mem_wen_out    <= 1'b0;
            mem_sel_out    <= 3'd0;
            wb_sel_out     <= 3'd0;
        end else if (flush) begin
            valid_out      <= 1'b0;
            alu_op_out     <= 6'd0;
            reg_we_out     <= 1'b0;
            mem_wen_out    <= 1'b0;
            mem_sel_out    <= 3'd0;
            wb_sel_out     <= 3'd0;
            // branch_op/jump_op 属于控制字段：灌 bubble 时必须清 0，否则
            // EX 级的 redirect 判据（jump_op!=0 || branch_op!=0 && taken）
            // 会把 bubble 误判为跳转指令，造成假冲刷。
            branch_op_out  <= 3'd0;
            jump_op_out    <= 2'd0;
            // mul_valid/div_valid 同样是控制字段：bubble 阶段若残留，
            // EX 级会误发起一次 MDU 运算并触发停顿/结果捕获。
            mul_valid_out  <= 1'b0;
            div_valid_out  <= 1'b0;
            mul_op_out     <= 2'd0;
            div_op_out     <= 2'd0;
            // alu_src 属于控制字段：bubble 不读任何寄存器源，清 0 保证
            // 转发判据（基于 ra1/ra2 比对）不会把 bubble 误判为依赖者
            alu_src_out    <= 1'b0;
            // ra1/ra2 是随指令携带的数据字段（与 alu_a/alu_b 同类），
            // bubble 只需靠 valid/reg_we 失效，无需清寄存器号本身
        end else if (en) begin
            valid_out      <= valid_in;
            pc_out         <= pc_in;
            ra1_out        <= ra1_in;
            ra2_out        <= ra2_in;
            imm_out        <= imm_in;
            branch_op_out  <= branch_op_in;
            jump_op_out    <= jump_op_in;
            alu_src_out    <= alu_src_in;
            alu_a_out      <= alu_a_in;
            alu_b_out      <= alu_b_in;
            store_data_out <= store_data_in;
            shamt_out      <= shamt_in;
            alu_op_out     <= alu_op_in;
            mul_valid_out  <= mul_valid_in;
            div_valid_out  <= div_valid_in;
            mul_op_out     <= mul_op_in;
            div_op_out     <= div_op_in;
            dest_out       <= dest_in;
            reg_we_out     <= reg_we_in;
            mem_wen_out    <= mem_wen_in;
            mem_sel_out    <= mem_sel_in;
            wb_sel_out     <= wb_sel_in;
        end
    end

endmodule

// ----------------------------------------------------------------------------
// EX/MEM：ALU 结果（访存地址）+ 存储数据 + MEM 级控制
// ----------------------------------------------------------------------------
module ex_mem_reg (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        en,
    input  wire        flush,
    input  wire        valid_in,
    input  wire [31:0] alu_res_in,
    input  wire [31:0] store_data_in,
    input  wire [31:0] pc_in,
    input  wire [4:0]  dest_in,
    input  wire        reg_we_in,
    input  wire        mem_wen_in,
    input  wire [2:0]  mem_sel_in,
    input  wire [2:0]  wb_sel_in,
    output reg         valid_out,
    output reg  [31:0] alu_res_out,
    output reg  [31:0] store_data_out,
    output reg  [31:0] pc_out,
    output reg  [4:0]  dest_out,
    output reg         reg_we_out,
    output reg         mem_wen_out,
    output reg  [2:0]  mem_sel_out,
    output reg  [2:0]  wb_sel_out
);

    always @(posedge clk) begin
        if (!rst_n) begin
            valid_out      <= 1'b0;
            alu_res_out    <= 32'd0;
            store_data_out <= 32'd0;
            pc_out         <= 32'd0;
            dest_out       <= 5'd0;
            reg_we_out     <= 1'b0;
            mem_wen_out    <= 1'b0;
            mem_sel_out    <= 3'd0;
            wb_sel_out     <= 3'd0;
        end else if (flush) begin
            valid_out      <= 1'b0;
            mem_wen_out    <= 1'b0;
            reg_we_out     <= 1'b0;
            mem_sel_out    <= 3'd0;
            wb_sel_out     <= 3'd0;
        end else if (en) begin
            valid_out      <= valid_in;
            alu_res_out    <= alu_res_in;
            store_data_out <= store_data_in;
            pc_out         <= pc_in;
            dest_out       <= dest_in;
            reg_we_out     <= reg_we_in;
            mem_wen_out    <= mem_wen_in;
            mem_sel_out    <= mem_sel_in;
            wb_sel_out     <= wb_sel_in;
        end
    end

endmodule

// ----------------------------------------------------------------------------
// MEM/WB：访存读数据 + ALU 结果 + WB 级控制
// ----------------------------------------------------------------------------
module mem_wb_reg (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        en,
    input  wire        flush,
    input  wire        valid_in,
    input  wire [31:0] alu_res_in,
    input  wire [31:0] mem_rdata_in,
    input  wire [31:0] pc_in,
    input  wire [4:0]  dest_in,
    input  wire        reg_we_in,
    input  wire [2:0]  wb_sel_in,
    output reg         valid_out,
    output reg  [31:0] alu_res_out,
    output reg  [31:0] mem_rdata_out,
    output reg  [31:0] pc_out,
    output reg  [4:0]  dest_out,
    output reg         reg_we_out,
    output reg  [2:0]  wb_sel_out
);

    always @(posedge clk) begin
        if (!rst_n) begin
            valid_out     <= 1'b0;
            alu_res_out   <= 32'd0;
            mem_rdata_out <= 32'd0;
            pc_out        <= 32'd0;
            dest_out      <= 5'd0;
            reg_we_out    <= 1'b0;
            wb_sel_out    <= 3'd0;
        end else if (flush) begin
            valid_out     <= 1'b0;
            reg_we_out    <= 1'b0;
            wb_sel_out    <= 3'd0;
        end else if (en) begin
            valid_out     <= valid_in;
            alu_res_out   <= alu_res_in;
            mem_rdata_out <= mem_rdata_in;
            pc_out        <= pc_in;
            dest_out      <= dest_in;
            reg_we_out    <= reg_we_in;
            wb_sel_out    <= wb_sel_in;
        end
    end

endmodule
