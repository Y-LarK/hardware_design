// ============================================================================
// branch_unit.v —— 分支条件判定单元（EX 级）
// ----------------------------------------------------------------------------
// Step 2 控制冒险：分支在 EX 级判定，静态预测「不跳转」，预测错（实际跳转）
// 时冲刷 IF/ID 与 ID/EX（DESIGN.md §3.4 基线方案，代价 2 拍）。
//
// 操作数 a / b 来自 cpu_top 中已转发的 alu_a_final / alu_b_final：
//   - 分支指令的 alu_src=0，B 口装 rd2 寄存器值，故 b = 转发后的 rd；
//   - a = 转发后的 rj。EX/MEM→EX、MEM/WB→EX 转发路径覆盖「分支判定需要
//     写回结果」的情形（DESIGN.md §3.4 结构冒险表）。
//
// branch_op 编码与 control.v 一致：
//   0=无 1=BEQ 2=BNE 3=BLT 4=BGE 5=BLTU 6=BGEU
// 有符号比较（BLT/BGE）必须 $signed；无符号比较（BLTU/BGEU）直接比。
// ============================================================================
module branch_unit (
    input  wire [31:0] a,          // rj（已转发）
    input  wire [31:0] b,          // rd（已转发）
    input  wire [2:0]  branch_op,  // 0=无 1=BEQ 2=BNE 3=BLT 4=BGE 5=BLTU 6=BGEU
    output wire        taken       // 分支条件成立
);

    assign taken = (branch_op == 3'd1) ? (a == b)  :               // BEQ
                   (branch_op == 3'd2) ? (a != b)  :               // BNE
                   (branch_op == 3'd3) ? ($signed(a) < $signed(b)) : // BLT
                   (branch_op == 3'd4) ? ($signed(a) >= $signed(b)): // BGE
                   (branch_op == 3'd5) ? (a < b)   :               // BLTU（无符号）
                   (branch_op == 3'd6) ? (a >= b)  :               // BGEU（无符号）
                                         1'b0;                     // branch_op=0：不跳

endmodule
