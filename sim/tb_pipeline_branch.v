// ============================================================================
// tb_pipeline_branch.v —— 流水线控制冒险专项（分支/跳转判定 + 冲刷）批处理仿真
// ----------------------------------------------------------------------------
// 装载：IMEM_FILE 宏指定的 hex（由 scripts/sim.sh 传入绝对路径），
//       配套程序为 tests/asm/test_pipe_branch.s（114 条指令，见其文件头）。
//
// 与 tb_pipeline_hazard.v 同构：时钟周期 10（100 MHz）、低有效复位 rst_n、
// 在 posedge 采样 mmio_wr 脉冲时的 (mmio_addr, mmio_wdata)，与 expected
// 表逐笔、按顺序比对。笔数不符同样判 FAIL。
//
// 本程序对 MMIO 的依赖比 tb_pipeline_hazard 更深：所有 taken 分支的错误块
// 都是一条 st.w $r20（0xEE）——分支该跳未跳会多出一笔 0xEE 写；not-taken
// 分支的检测写位于分支与目标之间——分支不该跳却跳会少一笔。因此任一
// 判定/冲刷错误都会直接表现为「笔数不符」或「某笔数据不匹配」。
//
// 期望写序列（20 笔），来源指令见 test_pipe_branch.s 的场景注释：
//   [ 0] 场景 1  BEQ taken              LED <- 42
//   [ 1] 场景 2  BEQ not taken          LED <- 1
//   [ 2] 场景 3  BNE taken              LED <- 3
//   [ 3] 场景 4  BNE not taken          LED <- 5
//   [ 4] 场景 5  BLT 有符号（taken）    LED <- 0xFFFFFFFB（-5）
//   [ 5] 场景 6  BGE 有符号（taken）    LED <- 7
//   [ 6] 场景 7  BLTU 正向（not taken） LED <- 0xFFFFFFFF
//   [ 7] 场景 7  BLTU 反向（taken）     LED <- 1
//   [ 8] 场景 8  BGEU 正向（taken）     LED <- 2
//   [ 9] 场景 8  BGEU 反向（not taken） LED <- 2
//   [10] 场景 9  B 无条件跳转           LED <- 8
//   [11] 场景 10 BL 链接（r1 写回）      LED <- 0x1C0000D4（bl 的 PC+4）
//   [12] 场景 11 JIRL 链接+非零偏移     LED <- 0x1C0000DC（jirl 的 PC+4）
//   [13] 场景 12 分支紧邻生产者（转发） LED <- 5
//   [14] 场景 13 分支 + load-use        LED <- 5
//   [15] 场景 14 简单循环 1+2+3+4+5     LED <- 15
//   [16..19] PASS 序列（LED/seg_cs/seg_data0/seg_data1）
//
// 地址高位说明：ELF 链接基址为 0，但 RTL 保持完整 32 位 PC（复位
// 0x1C000000，IMEM 只取 pc[11:2]，见 rtl/imem.v 方案 A），BL/JIRL 的链接写
// wb_data = memwb_pc + 4 也是完整地址，故期望值用运行时地址
// 0x1C000000 + objdump 偏移（推导见 test_pipe_branch.s 场景 10/11 注释）。
//
// 运行长度：程序 82 条静态有效指令；动态路径上循环体 5 次迭代（多 8 条）、
// BL/JIRL/各 taken 分支各有冲刷气泡，加上场景 13 的 load-use 停顿 1 拍，
// 等待 400 拍足以覆盖最后一条写。
// 运行：./scripts/sim.sh pipeline tb_pipeline_branch \
//                          tests/hex/test_pipe_branch.hex
// ============================================================================

module tb_pipeline_branch;

    reg         clk = 1'b0;
    reg         rst_n = 1'b0;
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

    always #5 clk = ~clk;   // 100 MHz

    // ===================== MMIO 写序列采样 =====================
    integer     nw = 0;
    reg  [31:0] w_addr [0:31];
    reg  [31:0] w_data [0:31];

    // 期望写序列（20 笔），来源指令见 test_pipe_branch.s 的场景注释
    reg  [31:0] exp_addr [0:19];
    reg  [31:0] exp_data [0:19];

    always @(posedge clk) begin
        if (mmio_wr) begin
            if (nw < 32) begin
                w_addr[nw] = mmio_addr;
                w_data[nw] = mmio_wdata;
            end
            $display("[%0t] MMIO_WR[%0d] addr=%h data=%h sel=%0d",
                     $time, nw, mmio_addr, mmio_wdata, mmio_sel);
            nw = nw + 1;
        end
    end

    // ===================== 主流程 =====================
    integer     i;
    reg         cpu_ok;

    initial begin
        // ---- 期望写序列（与 test_pipe_branch.s 的 store 顺序一一对应） ----
        exp_addr[0]  = 32'hD0000000; exp_data[0]  = 32'h0000002A; // 场景1 r4=42
        exp_addr[1]  = 32'hD0000000; exp_data[1]  = 32'h00000001; // 场景2 r4=1
        exp_addr[2]  = 32'hD0000000; exp_data[2]  = 32'h00000003; // 场景3 r4=3
        exp_addr[3]  = 32'hD0000000; exp_data[3]  = 32'h00000005; // 场景4 r5=5
        exp_addr[4]  = 32'hD0000000; exp_data[4]  = 32'hFFFFFFFB; // 场景5 r4=-5
        exp_addr[5]  = 32'hD0000000; exp_data[5]  = 32'h00000007; // 场景6 r4=7
        exp_addr[6]  = 32'hD0000000; exp_data[6]  = 32'hFFFFFFFF; // 场景7a r4=0xFFFFFFFF
        exp_addr[7]  = 32'hD0000000; exp_data[7]  = 32'h00000001; // 场景7b r5=1
        exp_addr[8]  = 32'hD0000000; exp_data[8]  = 32'h00000002; // 场景8a r4=2
        exp_addr[9]  = 32'hD0000000; exp_data[9]  = 32'h00000002; // 场景8b r5=2
        exp_addr[10] = 32'hD0000000; exp_data[10] = 32'h00000008; // 场景9 r4=8
        exp_addr[11] = 32'hD0000000; exp_data[11] = 32'h1C0000D4; // 场景10 r1=bl PC+4
        exp_addr[12] = 32'hD0000000; exp_data[12] = 32'h1C0000DC; // 场景11 r2=jirl PC+4
        exp_addr[13] = 32'hD0000000; exp_data[13] = 32'h00000005; // 场景12 r4=5
        exp_addr[14] = 32'hD0000000; exp_data[14] = 32'h00000005; // 场景13 r9=5
        exp_addr[15] = 32'hD0000000; exp_data[15] = 32'h0000000F; // 场景14 sum=15
        exp_addr[16] = 32'hD0000000; exp_data[16] = 32'hFFFFFFFF; // LED
        exp_addr[17] = 32'hD000000C; exp_data[17] = 32'hFFFFFFFF; // seg_cs
        exp_addr[18] = 32'hD0000004; exp_data[18] = 32'h0000007F; // seg_data0
        exp_addr[19] = 32'hD0000008; exp_data[19] = 32'h0000007F; // seg_data1

        rst_n = 1'b0;
        #20 rst_n = 1'b1;

        // 等测试程序跑完（82 条静态指令 + 循环 5 次迭代 + 冲刷/停顿气泡
        // + 32 条填充）
        cpu_ok = 1'b1;
        for (i = 0; i < 400; i = i + 1) @(posedge clk);

        $display("========== MMIO 写序列（%0d 笔，期望 20 笔） ==========", nw);
        for (i = 0; i < nw && i < 32; i = i + 1)
            $display("%0d: addr=%h data=%h", i, w_addr[i], w_data[i]);

        if (nw != 20) begin
            $display("MMIO 笔数不符：期望 20，实际 %0d", nw);
            cpu_ok = 1'b0;
        end
        for (i = 0; i < 20; i = i + 1) begin
            if (w_addr[i] !== exp_addr[i] || w_data[i] !== exp_data[i]) begin
                $display("MISMATCH[%0d]: exp addr=%h data=%h, got addr=%h data=%h",
                         i, exp_addr[i], exp_data[i], w_addr[i], w_data[i]);
                cpu_ok = 1'b0;
            end
        end

        if (cpu_ok)
            $display("== RESULT: PASS —— 分支/跳转 MMIO 序列正确 ==");
        else
            $display("== RESULT: FAIL —— cpu_ok=%0d (nw=%0d) ==", cpu_ok, nw);

        $display("PC = %h", pc_out);
        $finish;
    end

endmodule
