// ============================================================================
// perf_counter.v —— 硬件性能计数器（DESIGN.md §5.1）
// ----------------------------------------------------------------------------
// 一组 32 位饱和度为「无」的计数器，为「性能优化与量化验证」提供原始数据：
//   cycles        ：复位释放后经过的总周期数（CPI 分母）
//   instrs        ：已提交（WB 级 valid=1）的指令数（CPI 分子）
//   c_stall_load  ：因 load-use 停顿时拍数
//   c_stall_store ：因 store→load 同拍冲突停顿时拍数
//   c_stall_mdu   ：因 MDU 阻塞停顿时拍数
//   c_branch      ：EX 级判定为分支/跳转的指令数（分母）
//   c_mispred     ：发生重定向（静态预测「不跳转」被推翻）的次数
//   c_mdu_busy    ：MDU 处于 busy 的拍数（MDU 占用率）
//
// 约定与取舍：
//   1. 全部计数器 32 位，自然回绕，不做饱和。长时间运行溢出属于预期行为：
//      两个 32 位数相减得到的差值在模 2^32 下仍然正确，加饱和反而要多一组
//      比较器/选择器，并让「窗口差值」的语义变复杂。仿真与上板都按测量窗口
//      读数（本项目的测试程序量级远小于 2^32）。
//   2. 同步、低有效复位，与 CPU 其余时序模块（pc.v 等）保持一致；复位期间
//      全部计数器保持 0，cycles 也不累加，故统计窗口从复位释放后的第一个
//      时钟沿开始。
//   3. 计数使能都是单拍电平：一个事件发生一拍就 +1 一拍，不做「事件沿检测」；
//      上游已保证这些信号是单拍脉冲或本拍状态（见 cpu_top 的接法）。
//   4. 本模块纯观测：输出不参与 CPU 数据通路，综合时不会被优化进关键路径
//      （计数器与 CPU 逻辑之间没有反馈）。
// ============================================================================
module perf_counter (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        commit,         // 本拍有一条指令提交（WB 级有效）
    input  wire        stall_load,     // 本拍因 load-use 停顿
    input  wire        stall_store,    // 本拍因 store→load 停顿
    input  wire        stall_mdu,      // 本拍因 MDU 阻塞
    input  wire        branch_exec,    // 本拍 EX 级判定了一条分支/跳转
    input  wire        branch_mispred, // 本拍发生了重定向（静态预测「不跳转」被推翻）
    input  wire        mdu_busy,       // MDU 运算中
    output reg  [31:0] cycles,         // 复位释放后的总周期数
    output reg  [31:0] instrs,         // 已提交指令数
    output reg  [31:0] c_stall_load,
    output reg  [31:0] c_stall_store,
    output reg  [31:0] c_stall_mdu,
    output reg  [31:0] c_branch,
    output reg  [31:0] c_mispred,
    output reg  [31:0] c_mdu_busy
);

    // 时序逻辑统一用非阻塞赋值；复位值全 0。
    always @(posedge clk) begin
        if (!rst_n) begin
            cycles        <= 32'd0;
            instrs        <= 32'd0;
            c_stall_load  <= 32'd0;
            c_stall_store <= 32'd0;
            c_stall_mdu   <= 32'd0;
            c_branch      <= 32'd0;
            c_mispred     <= 32'd0;
            c_mdu_busy    <= 32'd0;
        end else begin
            // 总周期：每拍无条件 +1（32 位自然回绕）
            cycles <= cycles + 32'd1;
            if (commit)         instrs        <= instrs        + 32'd1;
            if (stall_load)     c_stall_load  <= c_stall_load  + 32'd1;
            if (stall_store)    c_stall_store <= c_stall_store + 32'd1;
            if (stall_mdu)      c_stall_mdu   <= c_stall_mdu   + 32'd1;
            if (branch_exec)    c_branch      <= c_branch      + 32'd1;
            if (branch_mispred) c_mispred     <= c_mispred     + 32'd1;
            if (mdu_busy)       c_mdu_busy    <= c_mdu_busy    + 32'd1;
        end
    end

endmodule
