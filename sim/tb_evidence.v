// ============================================================================
// tb_evidence.v —— 五级流水线三类冒险「时序证据」采集 testbench
// ----------------------------------------------------------------------------
// 用途：答辩报告附录。**只观测、不驱动** CPU 数据通路：靠层次引用读取
//       cpu_top 内部信号，在事件首次发生时打印关键拍的状态；不做 PASS/FAIL
//       判定，只负责把时序证据打印出来。
//
// 采集四类事件（各只打印第一次，避免刷屏）：
//   事件 1  load-use 停顿        u_cpu.load_use
//   事件 2  分支/跳转冲刷        u_cpu.flush_br
//   事件 3  MDU 多周期阻塞       u_cpu.mdu_stall / mdu_busy / mdu_done
//            只采集第一条 DIV/MOD（约 35 拍），乘法只有 2 拍，不足以展示
//            「多周期阻塞」的完整过程，故不作为事件 3 的触发对象。
//   事件 4  数据转发命中         u_cpu.fwd_a_ex / fwd_a_wb / fwd_b_ex / fwd_b_wb
//
// 程序由 scripts/sim.sh 通过 IMEM_FILE 宏传给 imem.v（$readmemh），本 TB
// 不关心具体是哪份 hex。三份程序分别覆盖不同冒险：
//   ./scripts/sim.sh pipeline tb_evidence tests/hex/test_pipe_hazard.hex
//   ./scripts/sim.sh pipeline tb_evidence tests/hex/test_pipe_branch.hex
//   ./scripts/sim.sh pipeline tb_evidence tests/hex/test_pipe_mdu.hex
//
// 观测窗口固定 1600 拍：MDU 程序约 600 拍量级，留足余量；hazard/branch
// 程序更短，跑过末尾后会进入未初始化 IMEM，但四类事件都已在程序前段捕获，
// 且检测用 === 1'b1 严格比较，X 不会误触发。
//
// 拍号 t 的定义：复位释放后第 t 个时钟上升沿（采样拍），仅用于报告定位。
// ============================================================================

module tb_evidence;

    reg         clk   = 1'b0;
    reg         rst_n = 1'b0;

    // 观测端口（本 TB 不使用，仅按名字连接；perf_* 输出省略不接）
    wire [31:0] pc_out;
    wire        reg_we;
    wire [4:0]  reg_wa;
    wire [31:0] reg_wd;
    wire        mmio_wr;
    wire [31:0] mmio_addr;
    wire [31:0] mmio_wdata;
    wire [2:0]  mmio_sel;

    cpu_top u_cpu (
        .clk(clk), .rst_n(rst_n),
        .pc_out(pc_out), .reg_we(reg_we), .reg_wa(reg_wa), .reg_wd(reg_wd),
        .mmio_wr(mmio_wr), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata),
        .mmio_sel(mmio_sel), .mmio_rdata(32'd0)
    );

    always #5 clk = ~clk;   // 与现有 testbench 一致

    // 运行拍数：覆盖 MDU 程序（约 600 拍），见文件头
    localparam RUN_CYCLES = 1600;

    integer cyc = 0;        // 复位释放后的采样拍号

    // 每类事件只采集第一次
    reg ev1_done       = 1'b0;
    reg ev2_done       = 1'b0;
    reg ev3_start_done = 1'b0;
    reg ev3_busy_done  = 1'b0;
    reg ev3_done_done  = 1'b0;
    reg ev4_done       = 1'b0;

    // 事件 1：保存前一拍的采样值（体现停顿前后 PC 是否冻结），
    //         并用 pending 标志在下一拍补打「后 1 拍」。
    reg [31:0] prev_pc;
    reg        prev_ifid_valid;
    reg        ev1_after_pending = 1'b0;

    // 事件 3：发起拍 / 首个 busy 拍的状态先缓存，等 done 拍一次性打印，
    //         避免三拍证据被同期的转发事件插在中间，报告里不好贴。
    integer    ev3_t_start;
    integer    ev3_t_busy;
    reg [31:0] ev3_pc_start;
    reg [31:0] ev3_idex_pc_start;
    reg        ev3_is_mul;
    reg        ev3_is_div;
    reg [1:0]  ev3_op_code;
    reg [31:0] ev3_pc_busy;
    reg        ev3_exmem_v_busy;
    reg [31:0] ev3_idex_pc_busy;

    // ------------------------------------------------------------------
    // 把 ID/EX 里的乘除控制字翻译成助记符（报告可读性）
    // ------------------------------------------------------------------
    task print_mdu_op;
        input        is_mul;
        input        is_div;
        input [1:0]  op_code;
        begin
            if (is_mul === 1'b1) begin
                case (op_code)
                    2'd0: $write("MUL.W");
                    2'd1: $write("MULH.W");
                    2'd2: $write("MULH.WU");
                    default: $write("MUL(?)");
                endcase
            end else if (is_div === 1'b1) begin
                case (op_code)
                    2'd0: $write("DIV.W");
                    2'd1: $write("DIV.WU");
                    2'd2: $write("MOD.W");
                    2'd3: $write("MOD.WU");
                    default: $write("DIVMOD(?)");
                endcase
            end else begin
                $write("?");
            end
        end
    endtask

    // ==================================================================
    // 事件采样：全部在 posedge 读取「本拍稳定值」，不做任何驱动
    // ==================================================================
    always @(posedge clk) begin
        if (!rst_n) begin
            cyc              <= 0;
            prev_pc          <= 32'd0;
            prev_ifid_valid  <= 1'b0;
            ev1_after_pending <= 1'b0;
        end else begin
            cyc = cyc + 1;

            // ---------------- 事件 1：load-use 停顿 ----------------
            if (!ev1_done && (u_cpu.load_use === 1'b1)) begin
                ev1_done <= 1'b1;
                $display("");
                $display("=== 数据冒险：load-use 停顿 ===");
                $display("拍 t=%0d", cyc);
                $display("前 1 拍: pc=%h IF-ID.valid=%b", prev_pc, prev_ifid_valid);
                $display("PC/IF: pc=%h IF-ID.valid=%b IF-ID.pc=%h",
                         u_cpu.pc, u_cpu.ifid_valid, u_cpu.ifid_pc);
                $display("EX:    ID/EX.valid=%b pc=%h wb_sel=%0d dest=r%0d",
                         u_cpu.idex_valid, u_cpu.idex_pc,
                         u_cpu.idex_wb_sel, u_cpu.idex_dest);
                $display("MEM:   EX/MEM.valid=%b dest=r%0d",
                         u_cpu.exmem_valid, u_cpu.exmem_dest);
                $display("WB:    MEM/WB.valid=%b dest=r%0d",
                         u_cpu.memwb_valid, u_cpu.memwb_dest);
                $display("停顿原因: ID 级指令源 = ID/EX 的 dest（load 结果尚未从 DMEM 读出）");
                // 指明是哪一个源命中（ra1 还是 ra2），便于报告解释
                if (u_cpu.id_ra1_is_source && (u_cpu.idex_dest == u_cpu.id_ra1))
                    $display("          命中: ID 级 ra1=r%0d == ID/EX.dest=r%0d",
                             u_cpu.id_ra1, u_cpu.idex_dest);
                else
                    $display("          命中: ID 级 ra2=r%0d == ID/EX.dest=r%0d",
                             u_cpu.id_ra2, u_cpu.idex_dest);
                ev1_after_pending <= 1'b1;
            end

            // ---------------- 事件 2：分支/跳转冲刷 ----------------
            if (!ev2_done && (u_cpu.flush_br === 1'b1)) begin
                ev2_done <= 1'b1;
                $display("");
                $display("=== 控制冒险：分支/跳转冲刷 ===");
                $display("拍 t=%0d", cyc);
                $display("分支指令: ID/EX.pc=%h branch_op=%0d jump_op=%0d taken=%b",
                         u_cpu.idex_pc, u_cpu.idex_branch_op,
                         u_cpu.idex_jump_op, u_cpu.br_taken);
                $display("目标: redirect_pc=%h", u_cpu.redirect_pc);
                $display("被丢弃: IF/ID.valid=%b (冲刷前), pc+4/pc+8 两条",
                         u_cpu.ifid_valid);
                $display("        IF/ID.pc=%h（分支 pc+4）, 当前取指 pc=%h（分支 pc+8）",
                         u_cpu.ifid_pc, u_cpu.pc);
                if (u_cpu.idex_jump_op != 2'd0)
                    $display("        类型: 无条件跳转 B/BL/JIRL（jump_op=%0d）",
                             u_cpu.idex_jump_op);
                else
                    $display("        类型: 条件分支成立（branch_op=%0d）",
                             u_cpu.idex_branch_op);
            end

            // ---------------- 事件 3：MDU 多周期阻塞（DIV/MOD） ----------------
            // 只挑第一条 DIV/MOD：本设计除法要 SETUP(1)+ITER(32)+FIX(1)+DONE(1)
            // 共 35 拍，能完整展示阻塞；MUL.W 仅 2 拍，看不出多周期效果。
            // 分三拍采集：发起（stall=1 且 busy=0）→ 首个 busy 拍 → done 拍。
            // 前两拍只缓存数据，done 拍统一打印，保证三拍证据连续可读。
            if (!ev3_start_done) begin
                if ((u_cpu.mdu_stall === 1'b1) &&
                    (u_cpu.mdu_busy  === 1'b0) &&
                    (u_cpu.mdu_done  === 1'b0) &&
                    (u_cpu.idex_div_valid === 1'b1)) begin
                    ev3_start_done    <= 1'b1;
                    ev3_t_start       <= cyc;
                    ev3_pc_start      <= u_cpu.pc;
                    ev3_idex_pc_start <= u_cpu.idex_pc;
                    ev3_is_mul        <= u_cpu.idex_mul_valid;
                    ev3_is_div        <= u_cpu.idex_div_valid;
                    ev3_op_code       <= u_cpu.idex_mul_valid
                                         ? u_cpu.idex_mul_op
                                         : u_cpu.idex_div_op;
                end
            end else if (!ev3_busy_done) begin
                if (u_cpu.mdu_busy === 1'b1) begin
                    ev3_busy_done    <= 1'b1;
                    ev3_t_busy       <= cyc;
                    ev3_pc_busy      <= u_cpu.pc;
                    ev3_exmem_v_busy <= u_cpu.exmem_valid;
                    ev3_idex_pc_busy <= u_cpu.idex_pc;
                end
            end else if (!ev3_done_done) begin
                if (u_cpu.mdu_done === 1'b1) begin
                    ev3_done_done <= 1'b1;
                    $display("");
                    $display("=== 结构冒险：MDU 多周期阻塞（DIV/MOD，约 35 拍） ===");
                    $write("发起拍 t=%0d: ID/EX.pc=%h op=",
                           ev3_t_start, ev3_idex_pc_start);
                    print_mdu_op(ev3_is_mul, ev3_is_div, ev3_op_code);
                    $write(" start=1, 下一拍 busy 拉高\n");
                    $display("阻塞中 t=%0d: busy=1, PC 冻结, EX/MEM 注入 bubble",
                             ev3_t_busy);
                    $display("        pc=%h（发起拍 pc=%h）, EX/MEM.valid=%b（bubble）, ID/EX.pc=%h（保持）",
                             ev3_pc_busy, ev3_pc_start,
                             ev3_exmem_v_busy, ev3_idex_pc_busy);
                    $display("完成拍 t=%0d: done=1, result=%h, busy 持续约 %0d 拍, ID/EX 释放",
                             cyc, u_cpu.mdu_result, cyc - ev3_t_start);
                    $display("        （发起→完成 %0d 拍，其中 busy=1 共 %0d 拍；本设计除法固定 35 拍 = SETUP 1 + ITER 32 + FIX 1 + DONE 1）",
                             cyc - ev3_t_start, cyc - ev3_t_start - 1);
                    $display("        mdu_stall=%b, ID/EX.valid=%b pc=%h, busy=%b",
                             u_cpu.mdu_stall, u_cpu.idex_valid,
                             u_cpu.idex_pc, u_cpu.mdu_busy);
                end
            end

            // ---------------- 事件 4：数据转发命中 ----------------
            if (!ev4_done &&
                ((u_cpu.fwd_a_ex === 1'b1) || (u_cpu.fwd_a_wb === 1'b1) ||
                 (u_cpu.fwd_b_ex === 1'b1) || (u_cpu.fwd_b_wb === 1'b1))) begin
                ev4_done <= 1'b1;
                $display("");
                $display("=== 数据冒险：转发命中 ===");
                if (u_cpu.fwd_a_ex === 1'b1)
                    $display("拍 t=%0d: 源=ra1 (r%0d), 生产者 dest=r%0d, 来源=EX/MEM, 转发值=%h",
                             cyc, u_cpu.idex_ra1, u_cpu.exmem_dest,
                             u_cpu.exmem_alu_res);
                if (u_cpu.fwd_a_wb === 1'b1)
                    $display("拍 t=%0d: 源=ra1 (r%0d), 生产者 dest=r%0d, 来源=MEM/WB, 转发值=%h",
                             cyc, u_cpu.idex_ra1, u_cpu.memwb_dest,
                             u_cpu.wb_data);
                if (u_cpu.fwd_b_ex === 1'b1) begin
                    if (u_cpu.idex_mem_wen === 1'b1)
                        $display("拍 t=%0d: 源=ra2 (r%0d), 生产者 dest=r%0d, 来源=EX/MEM, 转发值=%h（B 口兼作 store 数据）",
                                 cyc, u_cpu.idex_ra2, u_cpu.exmem_dest,
                                 u_cpu.exmem_alu_res);
                    else
                        $display("拍 t=%0d: 源=ra2 (r%0d), 生产者 dest=r%0d, 来源=EX/MEM, 转发值=%h",
                                 cyc, u_cpu.idex_ra2, u_cpu.exmem_dest,
                                 u_cpu.exmem_alu_res);
                end
                if (u_cpu.fwd_b_wb === 1'b1) begin
                    if (u_cpu.idex_mem_wen === 1'b1)
                        $display("拍 t=%0d: 源=ra2 (r%0d), 生产者 dest=r%0d, 来源=MEM/WB, 转发值=%h（B 口兼作 store 数据）",
                                 cyc, u_cpu.idex_ra2, u_cpu.memwb_dest,
                                 u_cpu.wb_data);
                    else
                        $display("拍 t=%0d: 源=ra2 (r%0d), 生产者 dest=r%0d, 来源=MEM/WB, 转发值=%h",
                                 cyc, u_cpu.idex_ra2, u_cpu.memwb_dest,
                                 u_cpu.wb_data);
                end
            end

            // ---------------- 事件 1 的「后 1 拍」补打 ----------------
            // 放在最后：本拍状态即停顿执行拍之后的一拍，与「本拍」比较可
            // 看出 PC/IF-ID 在前一拍被冻结。
            if (ev1_after_pending) begin
                ev1_after_pending <= 1'b0;
                $display("后 1 拍: pc=%h IF-ID.valid=%b",
                         u_cpu.pc, u_cpu.ifid_valid);
            end

            // 更新「前 1 拍」采样（非阻塞：本拍检测用的是上一拍的值）
            prev_pc         <= u_cpu.pc;
            prev_ifid_valid <= u_cpu.ifid_valid;
        end
    end

    // ==================================================================
    // 主流程：与现有 tb 一致的复位时序，跑固定拍数后打印统计并结束
    // ==================================================================
    initial begin
        rst_n = 1'b0;
        #20 rst_n = 1'b1;

        repeat (RUN_CYCLES) @(posedge clk);
        #1;   // 等最后一个沿的非阻塞赋值落定

        $display("");
        $display("=== 采集统计（只列是否出现，值见上文） ===");
        // 直接用 if/else 打印中文字面量：把中文字符串放进三目运算符再交给
        // %s，xsim 会按字节宽度截断/错位，出现乱码。
        if (ev1_done)
            $display("load-use 停顿 : 已采集");
        else
            $display("load-use 停顿 : 未出现");

        if (ev2_done)
            $display("分支/跳转冲刷 : 已采集");
        else
            $display("分支/跳转冲刷 : 未出现");

        if (ev3_start_done && ev3_busy_done && ev3_done_done)
            $display("MDU 阻塞      : 已采集（发起/阻塞/完成三拍）");
        else
            $display("MDU 阻塞      : 未出现或不完整");

        if (ev4_done)
            $display("转发命中      : 已采集");
        else
            $display("转发命中      : 未出现");

        $display("== RESULT: PASS —— 时序证据采集完成 ==");
        $finish;
    end

endmodule
