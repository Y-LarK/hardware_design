// ============================================================================
// mdu.v —— 多周期乘除单元（MUL.W / MULH.W / MULH.WU / DIV.W / DIV.WU / MOD.W / MOD.WU）
// ----------------------------------------------------------------------------
// 接口与时序依据 design/DESIGN.md §3.6：
//   op 编码：000=MUL.W  001=MULH  010=DIV  011=MOD
//   is_signed：仅对 MULH / DIV / MOD 有效（MUL.W 忽略）
//   start：发起脉冲，只在 IDLE 状态被接受；运算期间的 start 一律忽略
//   busy：运算中为高；DONE 拍为低（此时 result 有效）
//   done：单拍脉冲，与 result 同拍有效
//
// 时序（以 start 被接受的时钟沿为第 0 拍）：
//   乘法：IDLE -> MUL(1 拍) -> DONE(1 拍)                共 2 拍
//   除法：IDLE -> SETUP(1) -> ITER(32) -> FIX(1) -> DONE(1)  共 35 拍
//
// 实现要点：
//   - 乘法：用 64 位组合乘法器各算一次有符号/无符号积（Vivado 推断 DSP48），
//     在 MUL 状态寄存低 32 位或高 32 位。32x32 单拍组合乘法在 100 MHz 下
//     是长路径，但本步只做单元验证；若后续时序不收敛，可把 MUL 拆成两级
//     寄存器（流水线化），接口时序只需相应增加 1 拍。
//   - 除法：取绝对值 -> 32 拍基 2 恢复余数法（每拍 1 位商）-> 符号修正。
//     不使用 DESIGN 里提到的「不恢复余数法」，恢复余数法每拍逻辑更短、
//     无末尾修正商位的分支，行为更易核对；代价是每拍一次 33 位减法，
//     在 Artix-7 上仍可收敛。
//   - 除 0 与 -2^31 / -1 的边界处理见 ST_SETUP / ST_FIX 处注释。
// ============================================================================
module mdu (
    input  wire        clk,
    input  wire        rst_n,      // 低有效同步复位（与仓库其它流水线模块一致）
    input  wire        start,      // 发起脉冲：仅在 IDLE 时被接受
    input  wire [2:0]  op,         // 000=MUL.W 001=MULH 010=DIV 011=MOD
    input  wire        is_signed,  // op=001/010/011 时的符号选择（000 忽略）
    input  wire [31:0] a,          // 被乘数 / 被除数
    input  wire [31:0] b,          // 乘数 / 除数
    output wire        busy,       // 运算中；DONE 拍为 0
    output reg         done,       // 单拍完成脉冲，与 result 同拍有效
    output reg  [31:0] result
);

    // ---------------- 状态编码 ----------------
    localparam [2:0] ST_IDLE  = 3'd0;
    localparam [2:0] ST_MUL   = 3'd1;
    localparam [2:0] ST_SETUP = 3'd2;
    localparam [2:0] ST_ITER  = 3'd3;
    localparam [2:0] ST_FIX   = 3'd4;
    localparam [2:0] ST_DONE  = 3'd5;

    // ---------------- op 编码 ----------------
    localparam [2:0] OP_MULW = 3'd0;
    localparam [2:0] OP_MULH = 3'd1;
    localparam [2:0] OP_DIV  = 3'd2;
    localparam [2:0] OP_MOD  = 3'd3;

    reg  [2:0]  state;
    reg  [2:0]  state_next;

    // 输入锁存：start 被接受时锁存，整个运算期间保持不变
    reg  [2:0]  op_lat;
    reg         signed_lat;
    reg  [31:0] a_lat;
    reg  [31:0] b_lat;

    // 除法工作寄存器
    reg  [31:0] dividend_r;   // 被除数绝对值，每拍左移，最高位逐位被取走
    reg  [31:0] divisor_r;    // 除数绝对值
    reg  [32:0] rem_r;        // 33 位部分余数（比较时除数零扩展到 33 位）
    reg  [31:0] quot_r;       // 逐位移入的商
    reg  [5:0]  cnt;          // 剩余迭代次数，初值 32
    reg         zero_div_r;   // 除 0 标志：FIX 阶段走固定结果

    // ---------------- 握手输出 ----------------
    // DONE 拍 busy 必须为低，故排除 IDLE 与 DONE 两个状态
    assign busy = (state != ST_IDLE) && (state != ST_DONE);

    // done 与 result 同拍有效：state==DONE 的整拍为高
    // （组合输出，避免寄存器化后相对 state 晚一拍）
    always @(*) begin
        done = (state == ST_DONE);
    end

    // ---------------- 组合：乘法 ----------------
    // 两路 64 位积各算一次：有符号用于 MULH.W，无符号用于 MUL.W / MULH.WU。
    // 上下文宽度由左侧 64 位声明决定，操作数会先扩展到 64 位再相乘。
    wire signed [63:0] prod_signed = $signed(a_lat) * $signed(b_lat);
    wire        [63:0] prod_uns    = a_lat * b_lat;

    // ---------------- 组合：取绝对值 ----------------
    // 仅在有符号模式下对负数取反加一；无符号模式保持原值。
    // a=0x80000000 时 ~a+1 仍为 0x80000000，按 32 位无符号处理即可。
    wire [31:0] a_abs = (signed_lat && a_lat[31]) ? (~a_lat + 32'd1) : a_lat;
    wire [31:0] b_abs = (signed_lat && b_lat[31]) ? (~b_lat + 32'd1) : b_lat;

    // ---------------- 组合：除法单拍迭代 ----------------
    // rem = {rem[31:0], dividend[31]}；dividend <<= 1；
    // rem >= divisor 时 rem -= divisor 且商移入 1，否则商移入 0。
    // rem 用 33 位：移位后最大为 2*divisor-1 < 2^33，不会溢出。
    wire [32:0] divisor_ext   = {1'b0, divisor_r};
    wire [32:0] rem_shift     = {rem_r[31:0], dividend_r[31]};
    wire        rem_ge        = (rem_shift >= divisor_ext);
    wire [32:0] rem_next      = rem_ge ? (rem_shift - divisor_ext) : rem_shift;
    wire [31:0] dividend_next = {dividend_r[30:0], 1'b0};
    wire [31:0] quot_next     = {quot_r[30:0], rem_ge};

    // ---------------- 组合：符号修正 ----------------
    // 商符号 = a_sign ^ b_sign；余数符号 = a_sign（余数与被除数同号）。
    // 向零截断由「先取绝对值再整除、最后补符号」自然得到。
    wire        quot_neg = (a_lat[31] ^ b_lat[31]);
    wire        rem_neg  = a_lat[31];
    wire [31:0] quot_fix = quot_neg ? (~quot_r + 32'd1) : quot_r;
    wire [31:0] rem_fix  = rem_neg  ? (~rem_r[31:0] + 32'd1) : rem_r[31:0];

    // 除 0：商固定 0xFFFFFFFF，余数固定为被除数原值 a_lat（不是绝对值），
    // 不触发任何例外（DESIGN §3.6 边界表）。
    wire [31:0] div_res = zero_div_r ? 32'hFFFFFFFF
                                     : (signed_lat ? quot_fix : quot_r);
    wire [31:0] mod_res = zero_div_r ? a_lat
                                     : (signed_lat ? rem_fix : rem_r[31:0]);
    // DIV(010) 取商，MOD(011) 取余数
    wire [31:0] divmod_res = (op_lat == OP_DIV) ? div_res : mod_res;

    // ---------------- 次态组合逻辑 ----------------
    always @(*) begin
        state_next = state;             // 默认保持，避免锁存器
        case (state)
            ST_IDLE: begin
                // 只在 IDLE 接受 start；运算期间的 start 不会进入此分支
                if (start)
                    state_next = ((op == OP_MULW) || (op == OP_MULH))
                                 ? ST_MUL : ST_SETUP;
            end
            ST_MUL:   state_next = ST_DONE;
            ST_SETUP: state_next = ST_ITER;
            ST_ITER:  state_next = (cnt == 6'd1) ? ST_FIX : ST_ITER;
            ST_FIX:   state_next = ST_DONE;
            ST_DONE:  state_next = ST_IDLE;
            default:  state_next = ST_IDLE;
        endcase
    end

    // ---------------- 时序逻辑 ----------------
    always @(posedge clk) begin
        if (!rst_n) begin
            // 复位后 IDLE、done=0、result=0、busy=0
            state      <= ST_IDLE;
            op_lat     <= OP_MULW;
            signed_lat <= 1'b0;
            a_lat      <= 32'd0;
            b_lat      <= 32'd0;
            dividend_r <= 32'd0;
            divisor_r  <= 32'd0;
            rem_r      <= 33'd0;
            quot_r     <= 32'd0;
            cnt        <= 6'd0;
            zero_div_r <= 1'b0;
            result     <= 32'd0;
        end else begin
            state <= state_next;

            case (state)
                ST_IDLE: begin
                    if (start) begin
                        op_lat     <= op;
                        signed_lat <= is_signed;
                        a_lat      <= a;
                        b_lat      <= b;
                    end
                end

                ST_MUL: begin
                    // MUL.W 取低 32 位（符号无关），MULH 取高 32 位
                    if (op_lat == OP_MULW)
                        result <= prod_uns[31:0];
                    else
                        result <= signed_lat ? prod_signed[63:32]
                                             : prod_uns[63:32];
                end

                ST_SETUP: begin
                    // 装填除法工作寄存器；除 0 标志供 FIX 阶段选择固定结果。
                    // b_lat==0 时仍照常走 32 拍迭代（除数为 0 时减法恒成立，
                    // 迭代本身不会出错），只是结果被 FIX 覆盖为契约值。
                    dividend_r <= a_abs;
                    divisor_r  <= b_abs;
                    rem_r      <= 33'd0;
                    quot_r     <= 32'd0;
                    cnt        <= 6'd32;
                    zero_div_r <= (b_lat == 32'd0);
                end

                ST_ITER: begin
                    // 每拍处理 1 位；cnt==1 时这一拍是第 32 次迭代
                    rem_r      <= rem_next;
                    dividend_r <= dividend_next;
                    quot_r     <= quot_next;
                    cnt        <= cnt - 6'd1;
                end

                ST_FIX: begin
                    // 符号修正并选择商/余数；-2^31 / -1 也由该路径自然得到
                    // 0x80000000（商取反加一仍是自身），无需额外特例。
                    result <= divmod_res;
                end

                ST_DONE: begin
                    // result 保持，done 由组合逻辑给出；下一拍回 IDLE
                end

                default: begin
                    // 非法状态：下一拍由 state_next 拉回 IDLE
                end
            endcase
        end
    end

endmodule
