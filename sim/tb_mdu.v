// ============================================================================
// tb_mdu.v —— MDU（多周期乘除单元）独立单元测试
// ----------------------------------------------------------------------------
// 只例化 mdu，不涉及 CPU。时钟周期 10 ns。
// 每笔向量：negedge 置 start 与输入 -> 下一 negedge 撤 start ->
//           轮询 done（最多 64 拍，除法约 35 拍）-> 比对 result 与 busy。
//
// 期望值全部按 LA32R 语义独立计算（计算过程见每笔调用的注释）：
//   MUL.W   = (a*b)[31:0]（符号无关）
//   MULH    = 有符号/无符号 64 位积的高 32 位
//   DIV/MOD = 向零截断的商 / 与被除数同号的余数
//   除 0    = 商 0xFFFFFFFF、余数 = 被除数原值
//   -2^31 / -1 = 商 0x80000000、余数 0
//
// 另含握手检查：start 后下一拍 busy 必须为高；除法途中重复 start 必须被忽略。
// 结束打印 == RESULT: PASS/FAIL ==，供 scripts/sim.sh 判定。
// ============================================================================

module tb_mdu;

    reg         clk = 1'b0;
    reg         rst_n = 1'b0;
    reg         start_i = 1'b0;
    reg  [2:0]  op_i = 3'd0;
    reg         signed_i = 1'b0;
    reg  [31:0] a_i = 32'd0;
    reg  [31:0] b_i = 32'd0;

    wire        busy;
    wire        done;
    wire [31:0] result;

    mdu u_mdu (
        .clk(clk),
        .rst_n(rst_n),
        .start(start_i),
        .op(op_i),
        .is_signed(signed_i),
        .a(a_i),
        .b(b_i),
        .busy(busy),
        .done(done),
        .result(result)
    );

    always #5 clk = ~clk;   // 10 ns 周期

    integer n_total = 0;    // 已检查的向量数
    integer n_fail  = 0;    // 不符数

    // ------------------------------------------------------------------
    // 发起一笔运算并比对
    // ------------------------------------------------------------------
    task do_op;
        input [2:0]  x_op;
        input        x_signed;
        input [31:0] x_a;
        input [31:0] x_b;
        input [31:0] x_exp;
        integer k;
        reg     ok;
        begin
            n_total = n_total + 1;
            ok = 1'b1;

            // negedge 建立输入与 start，下一 negedge 撤销
            @(negedge clk);
            op_i = x_op; signed_i = x_signed; a_i = x_a; b_i = x_b;
            start_i = 1'b1;
            @(negedge clk);
            start_i = 1'b0;

            // 等待 done，最多 64 拍（除法 35 拍）
            k = 0;
            while (done !== 1'b1 && k < 64) begin
                @(negedge clk);
                k = k + 1;
            end

            if (done !== 1'b1) begin
                $display("MDU FAIL: op=%0d signed=%b a=%h b=%h exp=%h got=%h (timeout %0d 拍)",
                         x_op, x_signed, x_a, x_b, x_exp, result, k);
                ok = 1'b0;
            end else begin
                // DONE 拍 busy 必须为低（DESIGN §3.6 握手约定）
                if (busy !== 1'b0) begin
                    $display("MDU FAIL: op=%0d signed=%b a=%h b=%h DONE 拍 busy=%b",
                             x_op, x_signed, x_a, x_b, busy);
                    ok = 1'b0;
                end
                if (result !== x_exp) begin
                    $display("MDU FAIL: op=%0d signed=%b a=%h b=%h exp=%h got=%h",
                             x_op, x_signed, x_a, x_b, x_exp, result);
                    ok = 1'b0;
                end
            end

            if (ok) begin
                $display("OK op=%0d signed=%b a=%h b=%h result=%h",
                         x_op, x_signed, x_a, x_b, result);
            end else begin
                n_fail = n_fail + 1;
            end
        end
    endtask

    // ------------------------------------------------------------------
    // 主流程
    // ------------------------------------------------------------------
    integer k;
    initial begin
        // 复位：低有效，释放放在 negedge 避免与 posedge 竞争
        rst_n = 1'b0;
        start_i = 1'b0;
        repeat (3) @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(negedge clk);

        // 复位初值：IDLE、done=0、result=0、busy=0
        if (busy !== 1'b0 || done !== 1'b0 || result !== 32'd0) begin
            $display("MDU FAIL: 复位初值不符 busy=%b done=%b result=%h",
                     busy, done, result);
            n_fail = n_fail + 1;
            n_total = n_total + 1;
        end

        // ================= MUL.W（op=000，低 32 位，符号无关） =================
        // 10*3 = 30 = 0x1E
        do_op(3'd0, 1'b0, 32'd10, 32'd3, 32'h0000_001E);
        // (-1)*1 = 0xFFFFFFFF * 1 = 0xFFFFFFFF（低 32 位）
        do_op(3'd0, 1'b1, 32'hFFFF_FFFF, 32'd1, 32'hFFFF_FFFF);
        // (-5)*(-3) = 15 = 0xF
        do_op(3'd0, 1'b0, 32'hFFFF_FFFB, 32'hFFFF_FFFD, 32'h0000_000F);
        // 0x7FFFFFFF^2 = (2^31-1)^2 = 0x3FFFFFFF_00000001，取低 32 位 = 0x00000001
        do_op(3'd0, 1'b1, 32'h7FFF_FFFF, 32'h7FFF_FFFF, 32'h0000_0001);

        // ================= MULH 有符号（op=001，高 32 位） =================
        // (2^31-1)^2 = 0x3FFFFFFF_00000001，高 32 位 = 0x3FFFFFFF
        do_op(3'd1, 1'b1, 32'h7FFF_FFFF, 32'h7FFF_FFFF, 32'h3FFF_FFFF);
        // (-1)*(-1) = 1 = 0x00000000_00000001，高 32 位 = 0
        do_op(3'd1, 1'b1, 32'hFFFF_FFFF, 32'hFFFF_FFFF, 32'h0000_0000);
        // (-5)*3 = -15 = 0xFFFFFFFF_FFFFFFF1，高 32 位 = 0xFFFFFFFF
        do_op(3'd1, 1'b1, 32'hFFFF_FFFB, 32'd3, 32'hFFFF_FFFF);

        // ================= MULH 无符号（op=001，is_signed=0） =================
        // (2^32-1)^2 = 2^64 - 2^33 + 1 = 0xFFFFFFFE_00000001，高 32 位 = 0xFFFFFFFE
        do_op(3'd1, 1'b0, 32'hFFFF_FFFF, 32'hFFFF_FFFF, 32'hFFFF_FFFE);

        // ================= DIV.W 有符号（op=010） =================
        // 7/2 = 3
        do_op(3'd2, 1'b1, 32'd7, 32'd2, 32'h0000_0003);
        // -7/2 = -3（向零截断）= 0xFFFFFFFD
        do_op(3'd2, 1'b1, 32'hFFFF_FFF9, 32'd2, 32'hFFFF_FFFD);
        // 7/(-2) = -3 = 0xFFFFFFFD
        do_op(3'd2, 1'b1, 32'd7, 32'hFFFF_FFFE, 32'hFFFF_FFFD);
        // (-7)/(-2) = 3
        do_op(3'd2, 1'b1, 32'hFFFF_FFF9, 32'hFFFF_FFFE, 32'h0000_0003);
        // 除 0：商固定 0xFFFFFFFF
        do_op(3'd2, 1'b1, 32'd1, 32'd0, 32'hFFFF_FFFF);
        // -2^31 / -1 溢出：商固定 0x80000000
        do_op(3'd2, 1'b1, 32'h8000_0000, 32'hFFFF_FFFF, 32'h8000_0000);

        // ================= MOD.W 有符号（op=011） =================
        // 7%2 = 1
        do_op(3'd3, 1'b1, 32'd7, 32'd2, 32'h0000_0001);
        // (-7)%2 = -1（余数与被除数同号）= 0xFFFFFFFF
        do_op(3'd3, 1'b1, 32'hFFFF_FFF9, 32'd2, 32'hFFFF_FFFF);
        // 7%(-2) = 1
        do_op(3'd3, 1'b1, 32'd7, 32'hFFFF_FFFE, 32'h0000_0001);
        // (-7)%(-2) = -1
        do_op(3'd3, 1'b1, 32'hFFFF_FFF9, 32'hFFFF_FFFE, 32'hFFFF_FFFF);
        // 除 0：余数 = 被除数原值
        do_op(3'd3, 1'b1, 32'd1, 32'd0, 32'h0000_0001);
        // -2^31 % -1 = 0
        do_op(3'd3, 1'b1, 32'h8000_0000, 32'hFFFF_FFFF, 32'h0000_0000);

        // ================= DIV.WU 无符号（op=010，is_signed=0） =================
        // 0xFFFFFFFF/2 = 0x7FFFFFFF
        do_op(3'd2, 1'b0, 32'hFFFF_FFFF, 32'd2, 32'h7FFF_FFFF);
        // 除 0：商固定 0xFFFFFFFF
        do_op(3'd2, 1'b0, 32'd1, 32'd0, 32'hFFFF_FFFF);

        // ================= MOD.WU 无符号（op=011，is_signed=0） =================
        // 0xFFFFFFFF%2 = 1
        do_op(3'd3, 1'b0, 32'hFFFF_FFFF, 32'd2, 32'h0000_0001);
        // 除 0：余数 = 被除数原值
        do_op(3'd3, 1'b0, 32'd1, 32'd0, 32'h0000_0001);

        // ================= 握手与重复 start 检查 =================
        // 发起 7/2（有符号），确认 start 后下一拍 busy 为高；
        // 运算途中再拉高 start 并给垃圾输入，结果必须仍为 3。
        n_total = n_total + 1;
        @(negedge clk);
        op_i = 3'd2; signed_i = 1'b1; a_i = 32'd7; b_i = 32'd2;
        start_i = 1'b1;
        @(negedge clk);
        start_i = 1'b0;
        // 此刻 state 已离开 IDLE，busy 必须为 1（单周期响应）
        if (busy !== 1'b1) begin
            $display("MDU FAIL: start 后下一拍 busy 不为高（busy=%b）", busy);
            n_fail = n_fail + 1;
        end else begin
            // 运算途中重复 start（只在 IDLE 被接受，应被忽略）
            start_i = 1'b1;
            a_i = 32'hFFFF_FFFF;
            b_i = 32'd1;
            @(negedge clk);
            start_i = 1'b0;

            k = 0;
            while (done !== 1'b1 && k < 64) begin
                @(negedge clk);
                k = k + 1;
            end
            if (done !== 1'b1) begin
                $display("MDU FAIL: 握手测试等待 done 超时");
                n_fail = n_fail + 1;
            end else if (result !== 32'h0000_0003) begin
                $display("MDU FAIL: 重复 start 干扰了结果 exp=00000003 got=%h", result);
                n_fail = n_fail + 1;
            end else begin
                $display("OK 握手: start 单拍响应 busy=1，重复 start 被忽略，7/2=3");
            end
        end

        // ================= 结果 =================
        if (n_fail == 0)
            $display("== RESULT: PASS —— MDU 单元测试通过 ==");
        else
            $display("== RESULT: FAIL —— %0d 笔不符 ==", n_fail);

        $finish;
    end

endmodule
