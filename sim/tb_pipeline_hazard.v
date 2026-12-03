// ============================================================================
// tb_pipeline_hazard.v —— 流水线 Step 2「EX 级转发 + load-use 停顿」批处理仿真
// ----------------------------------------------------------------------------
// 装载：IMEM_FILE 宏指定的 hex（由 scripts/sim.sh 传入绝对路径），
//       配套程序为 tests/asm/test_pipe_hazard.s（75 条指令，见其文件头）。
//
// 与 tb_pipeline.v 同构：时钟周期 10（100 MHz）、低有效复位 rst_n、
// 在 posedge 采样 mmio_wr 脉冲时的 (mmio_addr, mmio_wdata)，与 expected
// 表逐笔、按顺序比对。笔数不符同样判 FAIL。
// 不复制 tb_pipeline.v 的 dmem 单元测试——本程序对 DMEM 的访问（场景 4/5
// 的 st/ld）已随 MMIO 序列被覆盖到。
//
// 期望写序列（13 笔），来源指令见 test_pipe_hazard.s 的场景注释：
//   [ 0] 场景 1  EX/MEM→EX 相邻转发        LED <- 15
//   [ 1] 场景 2  相邻 sub.w 依赖           LED <- 5
//   [ 2] 场景 3  MEM/WB→EX 隔一条转发      LED <- 8
//   [ 3] 场景 4  load-use 停顿             LED <- 20
//   [ 4] 场景 5  load 结果作 store 数据    LED <- 10
//   [ 5] 场景 6  链式 RAW                  LED <- 4
//   [ 6] 场景 7  立即数逻辑类相邻依赖      LED <- 3
//   [ 7] 场景 8  EX/MEM 优先于 MEM/WB      LED <- 300
//   [ 8] 场景 9  隔一条后读取（复验）      LED <- 1
//   [ 9..12] PASS 序列（LED/seg_cs/seg_data0/seg_data1）
//
// 运行长度：程序 43 条有效指令（含 1 次load-use 停顿）+ 32 条安全填充，
//           等待 200 拍足以覆盖最后一条写。
// 运行：./scripts/sim.sh pipeline tb_pipeline_hazard \
//                          tests/hex/test_pipe_hazard.hex
// ============================================================================

module tb_pipeline_hazard;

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

    // 期望写序列（13 笔），来源指令见 test_pipe_hazard.s 的场景注释
    reg  [31:0] exp_addr [0:12];
    reg  [31:0] exp_data [0:12];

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
        // ---- 期望写序列（与 test_pipe_hazard.s 的 store 顺序一一对应） ----
        exp_addr[0]  = 32'hD0000000; exp_data[0]  = 32'h0000000F; // 场景1 r5=15
        exp_addr[1]  = 32'hD0000000; exp_data[1]  = 32'h00000005; // 场景2 r6=5
        exp_addr[2]  = 32'hD0000000; exp_data[2]  = 32'h00000008; // 场景3 r8=8
        exp_addr[3]  = 32'hD0000000; exp_data[3]  = 32'h00000014; // 场景4 r10=20
        exp_addr[4]  = 32'hD0000000; exp_data[4]  = 32'h0000000A; // 场景5 r12=10
        exp_addr[5]  = 32'hD0000000; exp_data[5]  = 32'h00000004; // 场景6 r16=4
        exp_addr[6]  = 32'hD0000000; exp_data[6]  = 32'h00000003; // 场景7 r18=3
        exp_addr[7]  = 32'hD0000000; exp_data[7]  = 32'h0000012C; // 场景8 r20=300
        exp_addr[8]  = 32'hD0000000; exp_data[8]  = 32'h00000001; // 场景9 r20=1
        exp_addr[9]  = 32'hD0000000; exp_data[9]  = 32'hFFFFFFFF; // LED
        exp_addr[10] = 32'hD000000C; exp_data[10] = 32'hFFFFFFFF; // seg_cs
        exp_addr[11] = 32'hD0000004; exp_data[11] = 32'h0000007F; // seg_data0
        exp_addr[12] = 32'hD0000008; exp_data[12] = 32'h0000007F; // seg_data1

        rst_n = 1'b0;
        #20 rst_n = 1'b1;

        // 等测试程序跑完（43 条有效指令 + 停顿 + 32 条填充）
        cpu_ok = 1'b1;
        for (i = 0; i < 200; i = i + 1) @(posedge clk);

        $display("========== MMIO 写序列（%0d 笔，期望 13 笔） ==========", nw);
        for (i = 0; i < nw && i < 32; i = i + 1)
            $display("%0d: addr=%h data=%h", i, w_addr[i], w_data[i]);

        if (nw != 13) begin
            $display("MMIO 笔数不符：期望 13，实际 %0d", nw);
            cpu_ok = 1'b0;
        end
        for (i = 0; i < 13; i = i + 1) begin
            if (w_addr[i] !== exp_addr[i] || w_data[i] !== exp_data[i]) begin
                $display("MISMATCH[%0d]: exp addr=%h data=%h, got addr=%h data=%h",
                         i, exp_addr[i], exp_data[i], w_addr[i], w_data[i]);
                cpu_ok = 1'b0;
            end
        end

        if (cpu_ok)
            $display("== RESULT: PASS —— 转发与停顿 MMIO 序列正确 ==");
        else
            $display("== RESULT: FAIL —— cpu_ok=%0d (nw=%0d) ==", cpu_ok, nw);

        $display("PC = %h", pc_out);
        $finish;
    end

endmodule
