// ============================================================================
// tb_pipeline_mmio.v —— 流水线 MMIO 读写双向验证 批处理仿真
// ----------------------------------------------------------------------------
// 装载：IMEM_FILE 宏指定的 hex（由 scripts/sim.sh 传入绝对路径），
//       配套程序为 tests/asm/test_pipe_mmio.s。
//
// 与 tb_pipeline_mdu.v 同构：时钟周期 10（100 MHz）、低有效复位 rst_n、
// 在 posedge 采样 mmio_wr 脉冲时的 (mmio_addr, mmio_wdata)，与 expected
// 表逐笔、按顺序比对；笔数不符同样判 FAIL。
//
// 与其余 tb 的关键差别：本 tb **驱动 mmio_rdata**，模拟板级外设读译码。
// 其余 tb 把该输入接 0，因此 MMIO 读方向此前从未被验证。
//
// 外设模型（与 cpu_pipeline_board.v 的 mmio_rdata 组合逻辑一致）：
//   0xD0000010 -> 32'h0000_ABCD（dip_pin=0xAB, sw_pin=0xCD）
//   0xD0000014 -> 32'h0000_001F（btn_pin[4:0] 全按下）
//   其余地址   -> 0
//   译码键是 mmio_addr[4:2]（板级顶层同样用地址低 5 位区分外设）。
//
// 期望写序列（8 笔），来源指令见 test_pipe_mmio.s 的注释：
//   [0] 场景 1  读拨码开关 -> LED         LED       <- 0x0000ABCD
//   [1] 场景 2  读按键     -> seg_data0   seg_data0 <- 0x0000001F
//   [2] 场景 3  读-改-写（ANDI 0xFF）     LED       <- 0x000000CD
//   [3] 场景 4  DMEM[0] 哨兵读回          LED       <- 0x12345678
//   [4] PASS    LED                       LED       <- 0xFFFFFFFF
//   [5] PASS    seg_cs                    seg_cs    <- 0xFFFFFFFF
//   [6] PASS    seg_data0                 seg_data0 <- 0x0000007F
//   [7] PASS    seg_data1                 seg_data1 <- 0x0000007F
//   场景 4 的 st.w $r8,$zero,0 是普通 DMEM 写（地址 0x0），
//   wr_mmio=(addr[31:28]==0xD) 为假，不会出现在 MMIO 写序列中。
//
// 读取判定（通过「读回值最终写到哪里」端到端检查）：
//   场景 1：ld.w 0x10 读到 0x0000ABCD -> 写 LED 的 mmio_wdata 应为 0x0000ABCD；
//   场景 2：ld.w 0x14 读到 0x0000001F -> 写 seg_data0 的 mmio_wdata 应为 0x0000001F；
//   场景 3：ANDI 0xFF 后应为 0x000000CD（证明数据经过了 ALU 而非直接搬运）；
//   场景 4：读 MMIO 后 DMEM[0] 仍为 0x12345678（证明 MMIO 读不污染 DMEM）。
//   任一读通路故障（返回 0、返回旧值、误写 BRAM）都会表现为对应笔数据不匹配。
//
// 运行长度：程序共 21 条有效指令（另 32 条末尾填充），无乘除、无软件延时，
//   只有 1 次 store→load 停顿与 1 次 load-use 停顿，加上流水线填充与
//   分支冲刷，约 40 拍即可跑完。留 300 拍余量（约 7 倍），既覆盖实现差异，
//   也不会长到跨过 IMEM 回绕（程序已用 b _halt 自跳停机，双重保险）。
//
// 运行：./scripts/sim.sh pipeline tb_pipeline_mmio \
//                          tests/hex/test_pipe_mmio.hex
// ============================================================================

module tb_pipeline_mmio;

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

    // 模拟板级外设译码（与 cpu_pipeline_board.v 的 mmio_rdata 组合逻辑一致）：
    //   0xD0000010 -> 拨码开关，本 tb 固定返回 32'h0000_ABCD（dip=0xAB, sw=0xCD）
    //   0xD0000014 -> 按键，固定返回 32'h0000_001F（5 个按键全按下）
    //   其余地址 -> 0
    wire [31:0] mmio_rdata_sim = (mmio_addr[4:2] == 3'd4) ? 32'h0000_ABCD :
                                 (mmio_addr[4:2] == 3'd5) ? 32'h0000_001F : 32'd0;

    cpu_top u_cpu (
        .clk(clk), .rst_n(rst_n),
        .pc_out(pc_out), .reg_we(reg_we), .reg_wa(reg_wa), .reg_wd(reg_wd),
        .mmio_wr(mmio_wr), .mmio_addr(mmio_addr), .mmio_wdata(mmio_wdata),
        .mmio_sel(mmio_sel), .mmio_rdata(mmio_rdata_sim)
    );

    always #5 clk = ~clk;   // 100 MHz

    // ===================== MMIO 写序列采样 =====================
    integer     nw = 0;
    reg  [31:0] w_addr [0:31];
    reg  [31:0] w_data [0:31];

    // 期望写序列（8 笔），来源指令见 test_pipe_mmio.s 的注释
    reg  [31:0] exp_addr [0:7];
    reg  [31:0] exp_data [0:7];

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
        // ---- 期望写序列（与 test_pipe_mmio.s 的 store 顺序一一对应） ----
        exp_addr[0] = 32'hD0000000; exp_data[0] = 32'h0000ABCD; // 场景1 读拨码开关 0xABCD -> LED
        exp_addr[1] = 32'hD0000004; exp_data[1] = 32'h0000001F; // 场景2 读按键 0x1F -> seg_data0
        exp_addr[2] = 32'hD0000000; exp_data[2] = 32'h000000CD; // 场景3 0xABCD & 0xFF = 0xCD -> LED
        exp_addr[3] = 32'hD0000000; exp_data[3] = 32'h12345678; // 场景4 DMEM[0] 读回未变 -> LED
        exp_addr[4] = 32'hD0000000; exp_data[4] = 32'hFFFFFFFF; // PASS: LED
        exp_addr[5] = 32'hD000000C; exp_data[5] = 32'hFFFFFFFF; // PASS: seg_cs
        exp_addr[6] = 32'hD0000004; exp_data[6] = 32'h0000007F; // PASS: seg_data0
        exp_addr[7] = 32'hD0000008; exp_data[7] = 32'h0000007F; // PASS: seg_data1

        rst_n = 1'b0;
        #20 rst_n = 1'b1;

        // 等测试程序跑完。程序约 40 拍完成，300 拍约为其 7 倍，
        // 估算依据见文件头「运行长度」。
        cpu_ok = 1'b1;
        for (i = 0; i < 300; i = i + 1) @(posedge clk);

        $display("========== MMIO 写序列（%0d 笔，期望 8 笔） ==========", nw);
        for (i = 0; i < nw && i < 32; i = i + 1)
            $display("%0d: addr=%h data=%h", i, w_addr[i], w_data[i]);

        if (nw != 8) begin
            $display("MMIO 笔数不符：期望 8，实际 %0d", nw);
            cpu_ok = 1'b0;
        end
        for (i = 0; i < 8; i = i + 1) begin
            if (w_addr[i] !== exp_addr[i] || w_data[i] !== exp_data[i]) begin
                $display("MISMATCH[%0d]: exp addr=%h data=%h, got addr=%h data=%h",
                         i, exp_addr[i], exp_data[i], w_addr[i], w_data[i]);
                cpu_ok = 1'b0;
            end
        end

        if (cpu_ok)
            $display("== RESULT: PASS —— MMIO 读写验证通过 ==");
        else
            $display("== RESULT: FAIL —— cpu_ok=%0d (nw=%0d) ==", cpu_ok, nw);

        $display("PC = %h", pc_out);
        $finish;
    end

endmodule
