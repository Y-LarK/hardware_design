// ============================================================================
// tb_pipeline_mdu.v —— 流水线乘除单元（MDU）CPU 级专项 批处理仿真
// ----------------------------------------------------------------------------
// 装载：IMEM_FILE 宏指定的 hex（由 scripts/sim.sh 传入绝对路径），
//       配套程序为 tests/asm/test_pipe_mdu.s（116 条指令，见其文件头）。
//
// 与 tb_pipeline_branch.v 同构：时钟周期 10（100 MHz）、低有效复位 rst_n、
// 在 posedge 采样 mmio_wr 脉冲时的 (mmio_addr, mmio_wdata)，与 expected
// 表逐笔、按顺序比对。笔数不符同样判 FAIL。
//
// 本程序覆盖 7 条乘除指令（MUL.W / MULH.W / MULH.WU / DIV.W / MOD.W /
// DIV.WU / MOD.WU）的多周期阻塞、结果写回与边界值；每个场景一笔 LED 写，
// 任一「阻塞未生效 / 结果通道错 / 转发断链 / 边界取舍错」都会表现为
// 「某笔数据不匹配」或「笔数不符」。
//
// 期望写序列（23 笔），来源指令见 test_pipe_mdu.s 的场景注释：
//   [ 0] 场景 1  MUL.W  正×正            LED <- 63  (0x0000003F)
//   [ 1] 场景 2  MUL.W  负×正            LED <- -15 (0xFFFFFFF1)
//   [ 2] 场景 3  MUL.W  负×负            LED <- 24  (0x00000018)
//   [ 3] 场景 4  MULH.W 有符号高位       LED <- 1
//   [ 4] 场景 5  MULH.WU 无符号高位      LED <- 2
//   [ 5] 场景 6  DIV.W  正               LED <- 14  (0x0000000E)
//   [ 6] 场景 7  DIV.W  负被除数         LED <- -14 (0xFFFFFFF2)
//   [ 7] 场景 8  DIV.W  负除数           LED <- -14 (0xFFFFFFF2)
//   [ 8] 场景 9  MOD.W  正               LED <- 2
//   [ 9] 场景 10 MOD.W  负余数           LED <- -2  (0xFFFFFFFE)
//   [10] 场景 11 DIV.WU                  LED <- 0x0FFFFFFF
//   [11] 场景 12 MOD.WU                  LED <- 15  (0x0000000F)
//   [12] 场景 13 DIV.W  除 0             LED <- 0xFFFFFFFF
//   [13] 场景 13 MOD.W  除 0             LED <- 1
//   [14] 场景 14 DIV.W  溢出             LED <- 0x80000000
//   [15] 场景 14 MOD.W  溢出             LED <- 0
//   [16] 场景 15 连续乘除                LED <- 4
//   [17] 场景 16 结果紧邻使用            LED <- 43  (0x0000002B)
//   [18] 场景 17 乘除 + 访存             LED <- 25  (0x00000019)
//   [19..22] PASS 序列（LED/seg_cs/seg_data0/seg_data1）
//
// 运行长度估算（等待 1500 拍，留足余量）：
//   本程序共 20 次乘除调用：8 次乘法（MUL.W×6 + MULH.W + MULH.WU，
//   每次约 2~3 拍）+ 12 次除法（DIV/MOD/DIV.WU/MOD.WU，每次约 32 拍迭代
//   + 2 拍符号修正 ≈ 34~35 拍）。粗估：
//       12 × 35 = 420 拍（除法占用）
//        8 ×  3 =  24 拍（乘法占用）
//       静态指令 116 条 + 流水线填充/阻塞气泡 ≈ 150 拍
//   合计约 600 拍量级。取 1500 拍约为估算的 2.5 倍，覆盖实现差异
//   （如除法迭代多几拍、阻塞多用几拍）而不会提前结束。
//
// 运行：./scripts/sim.sh pipeline tb_pipeline_mdu \
//                          tests/hex/test_pipe_mdu.hex
// ============================================================================

module tb_pipeline_mdu;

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

    // 期望写序列（23 笔），来源指令见 test_pipe_mdu.s 的场景注释
    reg  [31:0] exp_addr [0:22];
    reg  [31:0] exp_data [0:22];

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
        // ---- 期望写序列（与 test_pipe_mdu.s 的 store 顺序一一对应） ----
        exp_addr[0]  = 32'hD0000000; exp_data[0]  = 32'h0000003F; // 场景1 7*9=63
        exp_addr[1]  = 32'hD0000000; exp_data[1]  = 32'hFFFFFFF1; // 场景2 -3*5=-15
        exp_addr[2]  = 32'hD0000000; exp_data[2]  = 32'h00000018; // 场景3 -4*-6=24
        exp_addr[3]  = 32'hD0000000; exp_data[3]  = 32'h00000001; // 场景4 0x40000000*4 高位=1
        exp_addr[4]  = 32'hD0000000; exp_data[4]  = 32'h00000002; // 场景5 0xFFFFFFFF*3 高位=2
        exp_addr[5]  = 32'hD0000000; exp_data[5]  = 32'h0000000E; // 场景6 100/7=14
        exp_addr[6]  = 32'hD0000000; exp_data[6]  = 32'hFFFFFFF2; // 场景7 -100/7=-14
        exp_addr[7]  = 32'hD0000000; exp_data[7]  = 32'hFFFFFFF2; // 场景8 100/-7=-14
        exp_addr[8]  = 32'hD0000000; exp_data[8]  = 32'h00000002; // 场景9 100%7=2
        exp_addr[9]  = 32'hD0000000; exp_data[9]  = 32'hFFFFFFFE; // 场景10 -100%7=-2
        exp_addr[10] = 32'hD0000000; exp_data[10] = 32'h0FFFFFFF; // 场景11 0xFFFFFFFF/16
        exp_addr[11] = 32'hD0000000; exp_data[11] = 32'h0000000F; // 场景12 0xFFFFFFFF%16=15
        exp_addr[12] = 32'hD0000000; exp_data[12] = 32'hFFFFFFFF; // 场景13 1/0（本设计商=全1）
        exp_addr[13] = 32'hD0000000; exp_data[13] = 32'h00000001; // 场景13 1%0（余数=被除数）
        exp_addr[14] = 32'hD0000000; exp_data[14] = 32'h80000000; // 场景14 0x80000000/-1
        exp_addr[15] = 32'hD0000000; exp_data[15] = 32'h00000000; // 场景14 0x80000000%-1=0
        exp_addr[16] = 32'hD0000000; exp_data[16] = 32'h00000004; // 场景15 12/3=4
        exp_addr[17] = 32'hD0000000; exp_data[17] = 32'h0000002B; // 场景16 6*7+1=43
        exp_addr[18] = 32'hD0000000; exp_data[18] = 32'h00000019; // 场景17 5*5=25 经 DMEM
        exp_addr[19] = 32'hD0000000; exp_data[19] = 32'hFFFFFFFF; // LED
        exp_addr[20] = 32'hD000000C; exp_data[20] = 32'hFFFFFFFF; // seg_cs
        exp_addr[21] = 32'hD0000004; exp_data[21] = 32'h0000007F; // seg_data0
        exp_addr[22] = 32'hD0000008; exp_data[22] = 32'h0000007F; // seg_data1

        rst_n = 1'b0;
        #20 rst_n = 1'b1;

        // 等测试程序跑完。1500 拍 ≈ 估算 600 拍的 2.5 倍，估算依据见文件头。
        cpu_ok = 1'b1;
        for (i = 0; i < 1500; i = i + 1) @(posedge clk);

        $display("========== MMIO 写序列（%0d 笔，期望 23 笔） ==========", nw);
        for (i = 0; i < nw && i < 32; i = i + 1)
            $display("%0d: addr=%h data=%h", i, w_addr[i], w_data[i]);

        if (nw != 23) begin
            $display("MMIO 笔数不符：期望 23，实际 %0d", nw);
            cpu_ok = 1'b0;
        end
        for (i = 0; i < 23; i = i + 1) begin
            if (w_addr[i] !== exp_addr[i] || w_data[i] !== exp_data[i]) begin
                $display("MISMATCH[%0d]: exp addr=%h data=%h, got addr=%h data=%h",
                         i, exp_addr[i], exp_data[i], w_addr[i], w_data[i]);
                cpu_ok = 1'b0;
            end
        end

        if (cpu_ok)
            $display("== RESULT: PASS —— 乘除 MMIO 序列正确 ==");
        else
            $display("== RESULT: FAIL —— cpu_ok=%0d (nw=%0d) ==", cpu_ok, nw);

        $display("PC = %h", pc_out);
        $finish;
    end

endmodule
