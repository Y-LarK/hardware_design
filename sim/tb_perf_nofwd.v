// ============================================================================
// tb_perf_nofwd.v —— 纯停顿对照版（FORWARD_EN=0）的性能快照自检
// ----------------------------------------------------------------------------
// 本文件由 tb_perf.v 复制而来，只改两处功能点，其余（静默快照逻辑、一致性
// 检查、打印格式）完全保持一致，便于两份数据直接对比 CPI：
//   1) 模块名改为 tb_perf_nofwd；
//   2) 例化改为 cpu_top #(.FORWARD_EN(0))，关闭 EX 级转发，改用 ID 级通用
//      RAW 停顿 + regfile 同拍写穿透。
// 用它与 tb_perf（FORWARD_EN=1）跑同一 hex，即可量化「全数据转发」相对
// 「纯停顿」的 CPI 收益（DESIGN §5.2 第一项）。
//
// 目的：验证 cpu_top 例化的 perf_counter 计数口径合理、无 X、各计数器之间
//       满足基本一致性关系，并打印「程序执行快照」供人工核对 CPI。
//
// 装载：IMEM_FILE 宏由 scripts/sim.sh 传入绝对路径。本 tb 适用于
//       test_pipe_mdu / test_pipe_branch / test_pipe_hazard 等以 MMIO 写
//       序列作为结果的测试程序。
//
// 快照口径（本文件的核心）：
//   固定等待 2000 拍再读当前值是错的——短程序几百拍就跑完，余下时间停在
//   停机自跳循环或空指令上，读到的 cycles/instrs 主要是空转，CPI 无法用于
//   性能对比。因此改为在「程序最后一笔 MMIO 写」处取快照：
//
//   1) 静默检测：每拍记录最近一次 mmio_wr 的拍号 last_wr_cyc；当
//      (cyc_cnt - last_wr_cyc) > SILENCE_CYCLES 且此前有过写、尚未快照时，
//      判定最后一笔写已过去，触发快照。
//      SILENCE_CYCLES = 60 拍（600 ns）的取值依据（本机 2023.2 实测相邻
//      MMIO 写的最大间隔）：
//        test_pipe_mdu    ：39 拍（一次 DIV/MOD 约 35 拍阻塞 + 写回路径）
//        test_pipe_branch ：27 拍
//        test_pipe_hazard ： 8 拍
//      取 60 拍 > 39 拍留出约 21 拍余量，避免在 MDU 除法阻塞期间误判程序
//      结束；同时又远小于 2000 拍等待窗口，不会漏掉快照。
//      （先前草案按 20 拍静默，但 20 < 39，会在两次除法写之间误触发。）
//      纯停顿版只会让相邻 MMIO 写的间隔变长（RAW 停顿最多 2 拍/条），
//      仍在 60 拍阈值内，无需调整。
//
//   2) 「最后一笔写后 2 拍」的候选快照：不能直接用静默触发时的计数值——
//      那已经晚了几十拍，会把停机自跳循环算进去。做法是每笔 MMIO 写之后
//      延迟 2 拍把 8 个计数器锁存到 cand_*；静默判定成立时，cand_* 恰好就是
//      最后一笔写之后 2 拍的值。
//      为什么是 2 拍：store 在 MEM 级产生 mmio_wr，下一拍才进入 WB 级并让
//      memwb_valid 为 1，perf_counter 再下一拍才把 instrs +1。故「写后 1 拍」
//      仍会漏掉最后这条 st.w 的提交，「写后 2 拍」才把它算进去。
//      候选快照在相邻写很密时会被后一笔覆盖，最终保留的正是最后一笔。
//
//   3) 分支数说明：MDU 程序的最后一笔写在 PASS 序列末尾，`_halt` 恰在写后
//      进入 EX，快照中 c_branch 应为 0~3（流水线填充）；branch 专项程序的
//      分支在此前已执行完，c_branch 较大属正常。
//
// 检查项（基于快照，不要求等于某个精确值）：
//   1) s_cycles > s_instrs > 0（存在流水线填充与停顿，CPI > 1）；
//   2) 三类停顿时拍之和 <= s_cycles（三者互斥）；
//   3) s_mispred <= s_branch；
//   4) 程序含乘除时（s_stall_mdu > 0）必有 MDU 占用：s_mdu_busy > 0；
//      hazard/branch 程序不含乘除，s_mdu_busy == 0 属正确，不做正断言。
//   5) MDU 程序在最后一笔写时不应已执行大量分支：若 s_mdu_busy > 0 且
//      s_branch > 3 则判 FAIL（结果意外地不符合程序结构）。
//
// 注意：纯停顿版新增的 raw_stall 不计入 perf_stall_load/store/mdu 任何一项
//       （perf_counter 端口未改），它体现为 cycles 相对 instrs 增大、CPI 上升。
//
// 运行：
//   ./scripts/sim.sh pipeline tb_perf_nofwd tests/hex/test_pipe_mdu.hex
//   ./scripts/sim.sh pipeline tb_perf_nofwd tests/hex/test_pipe_branch.hex
//   ./scripts/sim.sh pipeline tb_perf_nofwd tests/hex/test_pipe_hazard.hex
// ============================================================================

module tb_perf_nofwd;

    // 静默判定阈值（单位：时钟拍）。取值依据见文件头。
    localparam integer SILENCE_CYCLES = 60;

    reg         clk = 1'b0;
    reg         rst_n = 1'b0;

    // ---- cpu_top 原有观测/MMIO 端口 ----
    wire [31:0] pc_out;
    wire        reg_we;
    wire [4:0]  reg_wa;
    wire [31:0] reg_wd;
    wire        mmio_wr;
    wire [31:0] mmio_addr;
    wire [31:0] mmio_wdata;
    wire [2:0]  mmio_sel;

    // ---- 性能计数器观测端口 ----
    wire [31:0] perf_cycles;
    wire [31:0] perf_instrs;
    wire [31:0] perf_stall_load;
    wire [31:0] perf_stall_store;
    wire [31:0] perf_stall_mdu;
    wire [31:0] perf_branch;
    wire [31:0] perf_mispred;
    wire [31:0] perf_mdu_busy;

    // 唯一的功能差异：关闭转发，走 ID 级纯停顿路径
    cpu_top #(.FORWARD_EN(0)) u_cpu (
        .clk(clk), .rst_n(rst_n),
        .pc_out(pc_out), .reg_we(reg_we), .reg_wa(reg_wa), .reg_wd(reg_wd),
        .mmio_wr(mmio_wr), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata),
        .mmio_sel(mmio_sel), .mmio_rdata(32'd0),
        // 8 个性能计数器输出全部接上（验证端口存在且可观测）
        .perf_cycles(perf_cycles),
        .perf_instrs(perf_instrs),
        .perf_stall_load(perf_stall_load),
        .perf_stall_store(perf_stall_store),
        .perf_stall_mdu(perf_stall_mdu),
        .perf_branch(perf_branch),
        .perf_mispred(perf_mispred),
        .perf_mdu_busy(perf_mdu_busy)
    );

    always #5 clk = ~clk;   // 100 MHz

    // ===================== MMIO 写序列采样 =====================
    integer nw = 0;
    always @(posedge clk) begin
        if (mmio_wr) nw = nw + 1;
    end

    // ===================== 程序结束（静默）检测与快照 =====================
    // 拍号与最近一次写的拍号：用 blocking 赋值，保证同一 always 内比较一致。
    // 这些只影响仿真观测，不进入 RTL。
    integer cyc_cnt     = 0;   // 复位前也开始计，仅用于计算间隔
    integer last_wr_cyc = 0;
    reg     have_wr     = 1'b0;
    reg     snap_done   = 1'b0;

    // mmio_wr 的两级延迟：wr_d2 高表示「某笔 MMIO 写之后第 2 拍」
    // 注意赋值顺序：先移 wr_d2（取旧 wr_d1），再更新 wr_d1，否则两级会并成一级。
    reg     wr_d1 = 1'b0;
    reg     wr_d2 = 1'b0;

    // 候选快照：每笔写之后 2 拍更新，最终保留最后一笔写对应的值
    reg [31:0] cand_cycles        = 32'd0;
    reg [31:0] cand_instrs        = 32'd0;
    reg [31:0] cand_stall_load    = 32'd0;
    reg [31:0] cand_stall_store   = 32'd0;
    reg [31:0] cand_stall_mdu     = 32'd0;
    reg [31:0] cand_branch        = 32'd0;
    reg [31:0] cand_mispred       = 32'd0;
    reg [31:0] cand_mdu_busy      = 32'd0;

    // 最终快照（静默判定成立时从 cand_* 复制）
    reg [31:0] s_cycles        = 32'd0;
    reg [31:0] s_instrs        = 32'd0;
    reg [31:0] s_stall_load    = 32'd0;
    reg [31:0] s_stall_store   = 32'd0;
    reg [31:0] s_stall_mdu     = 32'd0;
    reg [31:0] s_branch        = 32'd0;
    reg [31:0] s_mispred       = 32'd0;
    reg [31:0] s_mdu_busy      = 32'd0;
    integer    s_nw            = 0;      // 快照时的 MMIO 写笔数（即程序笔数）

    always @(posedge clk) begin
        cyc_cnt = cyc_cnt + 1;

        // 本拍 wr_d2 为高 = 「某笔 MMIO 写之后第 2 拍」（wr_d2 是上一沿寄存的值）。
        // 必须**先判断再移位**，否则本拍刚把它移成新值，判断永远落空。
        // 此时读到的 perf_* 是上一沿完成更新后的值，已包含该 st.w 的提交。
        if (wr_d2) begin
            cand_cycles      = perf_cycles;
            cand_instrs      = perf_instrs;
            cand_stall_load  = perf_stall_load;
            cand_stall_store = perf_stall_store;
            cand_stall_mdu   = perf_stall_mdu;
            cand_branch      = perf_branch;
            cand_mispred     = perf_mispred;
            cand_mdu_busy    = perf_mdu_busy;
        end

        // 两级延迟移位：先移第二级（取旧 wr_d1），再更新第一级
        wr_d2 = wr_d1;
        wr_d1 = mmio_wr;

        if (mmio_wr) begin
            last_wr_cyc = cyc_cnt;
            have_wr     = 1'b1;
        end

        // 静默判定：最后一笔写之后超过 SILENCE_CYCLES 拍且尚无新写，取快照。
        // 此刻 cand_* 仍是「最后一笔写后 2 拍」的锁存值，不含停机空转。
        if (!snap_done && have_wr &&
            ((cyc_cnt - last_wr_cyc) > SILENCE_CYCLES)) begin
            s_cycles      = cand_cycles;
            s_instrs      = cand_instrs;
            s_stall_load  = cand_stall_load;
            s_stall_store = cand_stall_store;
            s_stall_mdu   = cand_stall_mdu;
            s_branch      = cand_branch;
            s_mispred     = cand_mispred;
            s_mdu_busy    = cand_mdu_busy;
            s_nw          = nw;
            snap_done     = 1'b1;
        end
    end

    // ===================== 主流程 =====================
    integer    i;
    reg        ok;
    reg [63:0] cpi_x100;   // CPI × 100，用 64 位避免乘法中间结果溢出

    initial begin
        rst_n = 1'b0;
        #20 rst_n = 1'b1;

        // 等待窗口保留 2000 拍：保证程序跑完、静默判定成立、快照已锁存。
        for (i = 0; i < 2000; i = i + 1) @(posedge clk);
        #1;   // 让最后一个时钟沿的非阻塞赋值完成后再读数

        if (!snap_done) begin
            $display("FAIL: 2000 拍内未检测到程序结束（从未出现 MMIO 写或静默判定未成立）");
            $display("== RESULT: FAIL —— 未能取得性能快照 ==");
            $finish;
        end

        $display("------- 程序执行快照（最后一笔 MMIO 写后 2 拍，共 %0d 笔） -------", s_nw);
        $display("cycles      = %0d", s_cycles);
        $display("instrs      = %0d", s_instrs);
        if (s_instrs != 32'd0) begin
            cpi_x100 = ({32'd0, s_cycles} * 64'd100) / {32'd0, s_instrs};
            $display("CPI         = %0d.%02d（cycles / instrs）",
                     cpi_x100 / 64'd100, cpi_x100 % 64'd100);
        end else begin
            $display("CPI         = 未定义（instrs = 0）");
        end
        $display("stall_load  = %0d", s_stall_load);
        $display("stall_store = %0d", s_stall_store);
        $display("stall_mdu   = %0d", s_stall_mdu);
        $display("branch      = %0d（MDU 程序在最后一笔写时应为 0~3；branch 程序较大属正常）",
                 s_branch);
        $display("mispred     = %0d", s_mispred);
        $display("mdu_busy    = %0d（hazard/branch 程序无乘除，应为 0）", s_mdu_busy);
        $display("（对照）2000 拍窗口结束时：cycles=%0d instrs=%0d，MMIO 总写笔数=%0d",
                 perf_cycles, perf_instrs, nw);

        // ---- 基于快照的一致性检查 ----
        ok = 1'b1;
        if (s_instrs == 32'd0) begin
            $display("FAIL: instrs == 0（没有任何指令提交）");
            ok = 1'b0;
        end
        if (!(s_cycles > s_instrs)) begin
            $display("FAIL: cycles (%0d) 未大于 instrs (%0d)，与「存在停顿/填充、CPI > 1」不符",
                     s_cycles, s_instrs);
            ok = 1'b0;
        end
        if ((s_stall_load + s_stall_store + s_stall_mdu) > s_cycles) begin
            $display("FAIL: 三类停顿时拍合计 %0d 超过总周期 %0d（三者应互斥）",
                     s_stall_load + s_stall_store + s_stall_mdu, s_cycles);
            ok = 1'b0;
        end
        if (s_mispred > s_branch) begin
            $display("FAIL: mispred (%0d) 大于 branch (%0d)，重定向次数不可能超过分支条数",
                     s_mispred, s_branch);
            ok = 1'b0;
        end
        // 含乘除的程序（阻塞式 MDU 下 stall_mdu > 0）必须有 MDU 占用。
        // 注意：若将来改为非阻塞 MDU，stall_mdu 可能为 0，此条件需改为显式传入
        // 程序类型（例如 +EXP_MDU 参数）。
        if ((s_stall_mdu > 32'd0) && (s_mdu_busy == 32'd0)) begin
            $display("FAIL: 存在 MDU 阻塞 (%0d 拍) 但 mdu_busy == 0", s_stall_mdu);
            ok = 1'b0;
        end
        if ((s_mdu_busy > 32'd0) && (s_branch > 32'd3)) begin
            $display("FAIL: MDU 程序在最后一笔写时 branch=%0d，超出预期的 0~3 拍流水线填充",
                     s_branch);
            ok = 1'b0;
        end

        if (ok)
            $display("== RESULT: PASS —— 性能计数器一致性检查通过 ==");
        else
            $display("== RESULT: FAIL —— 性能计数器一致性检查未通过 ==");

        $display("PC = %h", pc_out);
        $finish;
    end

endmodule
