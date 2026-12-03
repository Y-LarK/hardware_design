// ============================================================================
// 来源：archive/single_cycle/rtl/imm_ext.v（流水线 Step 1 直接复用，逻辑未改动）
// ----------------------------------------------------------------------------
// imm_ext.v —— 立即数扩展单元
// ----------------------------------------------------------------------------
// 按指令类型从 32 位指令中取出立即数字段并扩展：
//   imm_sel=0：无立即数（输出 0）
//   imm_sel=1：si12（12 位有符号，符号扩展）—— ADDI.W / SLTI / SLTUI / LD.* / ST.*
//   imm_sel=2：ui12（12 位无符号，零扩展） —— ANDI / ORI / XORI（掩码语义）
//   imm_sel=3：si20（20 位有符号，符号扩展，ALU 内再 <<12）—— LU12I.W / PCADDU12I
//   imm_sel=4：offs16<<2（16 位偏移符号扩展后左移 2）—— 分支 2RI16 / JIRL
//   imm_sel=5：offs26<<2（26 位偏移符号扩展后左移 2）—— B / BL（I26 格式）
// 注意（DESIGN.md §2.2 易错点）：SLTUI 的立即数虽然做无符号比较，但立即数
//   仍是符号扩展；ANDI/ORI/XORI 才是零扩展。本单元按 imm_sel 严格区分。
// ============================================================================
module imm_ext (
    input  wire [31:0] instr,    // 32 位指令
    input  wire [2:0]  imm_sel,  // 立即数类型选择
    output reg  [31:0] imm_out   // 扩展后的立即数
);

    wire [11:0] si12 = instr[21:10];   // 2RI12 立即数字段
    wire [19:0] si20 = instr[24:5];    // 2RI20 立即数字段

    always @(*) begin
        case (imm_sel)
            3'd1: imm_out = {{20{si12[11]}}, si12};            // 符号扩展 si12
            3'd2: imm_out = {20'd0, si12};                     // 零扩展 ui12
            3'd3: imm_out = {{12{si20[19]}}, si20};            // 符号扩展 si20（<<12 在 ALU 做）
            // 分支 2RI16 的 offs16 在 instr[25:10]，符号位 instr[25]，<<2 直接拼出
            3'd4: imm_out = {{14{instr[25]}}, instr[25:10], 2'b00};
            // I26 格式（B / BL）的 offs26 **分两段存放**（DESIGN §2.4 / DEBUG_LOG 案例 2）：
            //   offs26 = {instr[9:0], instr[25:10]} —— 高 10 位在 instr[9:0]，
            //   低 16 位在 instr[25:10]，符号位是 instr[25]。绝不能写成连续
            //   instr[25:0]，否则 B/BL 会跳飞。binutils 实测 `b +0x10` = 0x50001000。
            3'd5: imm_out = {{4{instr[25]}}, instr[9:0], instr[25:10], 2'b00};
            default: imm_out = 32'd0;
        endcase
    end

endmodule
