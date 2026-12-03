// ============================================================================
// cpu_top.v —— 五级流水线 CPU 顶层（Step 1：骨架直通）
// ----------------------------------------------------------------------------
// 阶段划分（DESIGN.md §3.3）：
//   IF  : pc.v + imem.v（同步读，输出寄存器即 IF/ID 指令部分）
//   ID  : control.v + regfile.v + imm_ext.v -> IF/ID 只存 PC/有效位
//   EX  : alu.v -> ID/EX
//   MEM : dmem.v（同步读，读数据在 MEM 级末有效）-> EX/MEM
//   WB  : 写回寄存器堆 <- MEM/WB
//
// Step 2（本文件现状）：
//   - EX 级实现 EX/MEM→EX、MEM/WB→EX 数据转发（ALU A/B 口与存储数据）；
//   - load-use 冒险检测：ID/EX 为 load 且 ID 级（IF/ID）依赖其 dest 时停 1 拍；
//   - 停顿只冻结 PC 与 IF/ID；ID/EX 灌 bubble，EX/MEM、MEM/WB 继续前进；
//   - 分支/跳转在 EX 级判定（branch_unit）：命中时冲刷 IF/ID 与 ID/EX、
//     next_pc 重定向到目标地址（flush_br）。
//   - 乘除在 EX 级发起 MDU（mdu.v），按 DESIGN §3.6 阻塞式停顿：发起拍至
//     busy 拍冻结 PC/IF/ID 与 ID/EX、冲刷 EX/MEM；DONE 拍把 mdu_result 连同
//     乘除指令的控制捕获进 EX/MEM，写回经 wb_sel=2/3 的默认分支完成。
//
// 关键时序（P0，见 design/PIPELINE_IMPL.md）：
//   pc 与 imem 输出寄存器同沿更新；IF/ID 只再寄存一拍 PC，不寄存 instr。
//   dmem 的同步读地址取 EX 级 ALU 结果，与 EX/MEM 捕获地址同沿，
//   因此 MEM 级期间 mem_word 与 EX/MEM.addr 对齐，MEM/WB 在 MEM 末捕获。
//
// 性能计数器（DESIGN.md §5.1）：
//   文件末尾例化 perf_counter，把总周期、已提交指令数、各类停顿、分支与
//   MDU 占用暴露到端口列表末尾的 perf_* 观测端口。这些端口**纯观测**：
//   没有反馈进 CPU 数据通路，不影响指令执行与流水线控制；上板顶层可把它们
//   接到数码管/LED 做成可读的 CPI 显示（当前 cpu_pipeline_board 未接，悬空）。
//   新增端口全部位于端口列表末尾，已有 testbench 按名字连接、省略这些输出
//   仍然合法，无需改动。
//
// 编译期转发开关（DESIGN §5.2「全数据转发」的对照实验）：
//   FORWARD_EN = 1（默认）：EX 级做 EX/MEM→EX、MEM/WB→EX 两级数据转发，
//     只对 load-use 停 1 拍，是本设计的正常版本。
//   FORWARD_EN = 0：关闭全部转发，改为在 ID 级做通用 RAW 检测（raw_stall），
//     依赖指令原地等待生产者写回寄存器堆，靠 regfile 的同拍写穿透取值。
//     功能等价、只是更慢，用于量化「转发 vs 纯停顿」的 CPI 差异
//     （对照 tb 为 sim/tb_perf_nofwd.v）。
//   默认值必须为 1：所有不传参数的现存 testbench 行为完全不变。
// ============================================================================
module cpu_top #(
    parameter FORWARD_EN = 1        // 1=转发（默认）；0=纯停顿（对照版本）
) (
    input  wire        clk,
    input  wire        rst_n,
    // ---- 观测端口（仿真/调试用；上板顶层悬空不接） ----
    output wire [31:0] pc_out,     // 当前 PC
    output wire        reg_we,     // 寄存器写使能（观测）
    output wire [4:0]  reg_wa,     // 寄存器写地址（观测）
    output wire [31:0] reg_wd,     // 寄存器写数据（观测）
    // ---- MMIO 接口（上板顶层例化外设寄存器） ----
    output wire        mmio_wr,
    output wire [31:0] mmio_addr,
    output wire [31:0] mmio_wdata,
    output wire [2:0]  mmio_sel,
    input  wire [31:0] mmio_rdata,
    // ---- 性能计数器观测端口（DESIGN §5.1；纯观测，不影响 CPU 行为） ----
    // 放在端口列表末尾：已有 testbench 按名字连接且省略这些输出，仍然合法。
    output wire [31:0] perf_cycles,       // 复位释放后的总周期数
    output wire [31:0] perf_instrs,       // 已提交（WB 有效）指令数
    output wire [31:0] perf_stall_load,   // load-use 停顿时拍数
    output wire [31:0] perf_stall_store,  // store→load 停顿时拍数
    output wire [31:0] perf_stall_mdu,    // MDU 阻塞停顿时拍数
    output wire [31:0] perf_branch,       // EX 级判定为分支/跳转的指令数
    output wire [31:0] perf_mispred,      // 分支/跳转重定向（预测错误）次数
    output wire [31:0] perf_mdu_busy      // MDU busy 拍数
);

    // ================= 内部连线 =================
    wire [31:0] pc;
    wire [31:0] next_pc;
    wire        stall;              // 流水线停顿 = load-use | store→load | MDU | RAW
    wire        flush;              // IF/ID 冲刷（= 分支冲刷 flush_br）
    wire [31:0] imem_instr;         // IMEM 同步读输出（IF/ID 指令部分）

    // ---- IF/ID ----
    wire [31:0] ifid_pc;
    wire        ifid_valid;

    // ---- ID ----
    wire [4:0]  id_ra1, id_ra2;
    wire        id_reg_we;
    wire        id_alu_src;
    wire [2:0]  id_imm_sel;
    wire [5:0]  id_alu_op;
    wire        id_mem_wen;
    wire [2:0]  id_mem_sel;
    wire [2:0]  id_wb_sel;
    wire        id_mul_valid, id_div_valid;
    wire [1:0]  id_mul_op, id_div_op;
    wire [2:0]  id_branch_op;
    wire [1:0]  id_jump_op;
    wire        id_shift_imm;
    wire [31:0] id_rd1, id_rd2;
    wire [31:0] id_imm;
    wire [4:0]  id_shamt;
    wire [31:0] id_alu_b;
    wire [4:0]  id_dest;
    // ID 级 load-use 收紧判定用的跳转类型（见下方冒险检测）
    wire        id_jump_no_src;

    // ---- ID/EX ----
    wire        idex_valid;
    wire [31:0] idex_pc;
    wire [4:0]  idex_ra1;
    wire [4:0]  idex_ra2;
    wire [31:0] idex_imm;       // 扩展后的立即数（分支/JIRL 在 EX 级算跳转目标）
    wire [2:0]  idex_branch_op; // 分支类型：0=无 1=BEQ 2=BNE 3=BLT 4=BGE 5=BLTU 6=BGEU
    wire [1:0]  idex_jump_op;   // 跳转类型：0=无 1=B 2=BL 3=JIRL
    wire        idex_alu_src;
    wire [31:0] idex_alu_a;
    wire [31:0] idex_alu_b;
    wire [31:0] idex_store_data;
    wire [4:0]  idex_shamt;
    wire [5:0]  idex_alu_op;
    wire [4:0]  idex_dest;
    wire        idex_reg_we;
    wire        idex_mem_wen;
    wire [2:0]  idex_mem_sel;
    wire [2:0]  idex_wb_sel;
    wire        idex_mul_valid;  // 乘除控制（控制字段，见 pipeline_regs.v）
    wire        idex_div_valid;
    wire [1:0]  idex_mul_op;
    wire [1:0]  idex_div_op;

    // ---- EX ----
    wire [31:0] ex_alu_res;

    // ---- MDU（多周期乘除，DESIGN §3.6 阻塞式） ----
    reg  [2:0]  mdu_op;        // control 编码映射到 mdu 的 op 编码（组合）
    reg         mdu_is_signed; // 对应 mdu 的 is_signed（组合）
    wire        mdu_busy;      // 运算中（DONE 拍为 0）
    wire        mdu_done;      // 单拍完成脉冲，与 mdu_result 同拍有效
    wire [31:0] mdu_result;
    wire        mdu_req;       // ID/EX 中是一条乘除指令
    wire        mdu_go;        // 发起脉冲：只在 MDU 处于 IDLE 的那一拍为高
    wire        mdu_stall;     // 乘除阻塞：冻结 PC/IF/ID 与 ID/EX
    wire [31:0] ex_result;     // 进 EX/MEM 的结果：DONE 拍取 MDU 结果

    // ---- EX/MEM ----
    wire        exmem_valid;
    wire [31:0] exmem_alu_res;
    wire [31:0] exmem_store_data;
    wire [31:0] exmem_pc;
    wire [4:0]  exmem_dest;
    wire        exmem_reg_we;
    wire        exmem_mem_wen;
    wire [2:0]  exmem_mem_sel;
    wire [2:0]  exmem_wb_sel;

    // ---- MEM ----
    wire [31:0] dmem_rdata;

    // ---- MEM/WB ----
    wire        memwb_valid;
    wire [31:0] memwb_alu_res;
    wire [31:0] memwb_mem_rdata;
    wire [31:0] memwb_pc;
    wire [4:0]  memwb_dest;
    wire        memwb_reg_we;
    wire [2:0]  memwb_wb_sel;

    // ---- WB ----
    wire        wb_we;
    wire [31:0] wb_data;
    wire        mem_wen_eff;

    // ---- EX 级转发与 load-use 停顿（Step 2） ----
    // 转发操作数与停顿检测的中间结果
    wire        exmem_fwd_ok;
    wire        memwb_fwd_ok;
    wire        fwd_a_ex;
    wire        fwd_a_wb;
    wire        fwd_b_ex;
    wire        fwd_b_wb;
    wire [31:0] alu_a_fwd;
    wire [31:0] alu_b_fwd;
    wire [31:0] store_data_fwd;
    wire [31:0] alu_a_final;
    wire [31:0] alu_b_final;
    wire [31:0] store_data_final;
    wire        idex_is_load;
    wire        id_ra2_is_source;
    wire        id_ra1_is_source;
    wire        load_use;
    wire        idex_is_store;
    wire        id_is_load;
    wire        store_use;
    // ---- 纯停顿对照版（FORWARD_EN=0）的 ID 级通用 RAW 检测 ----
    wire        raw1;               // 距离 1：生产者 / ID/EX
    wire        raw2;               // 距离 2：生产者 / EX/MEM
    wire        raw_stall;          // 合并后的 RAW 停顿（仅 FORWARD_EN=0 生效）
    // ---- 控制冒险（分支/跳转 EX 级判定 + 冲刷） ----
    wire        br_taken;           // branch_unit 判定：分支条件成立
    wire [31:0] br_target;          // 分支 / B / BL 目标：本条指令 PC + offs<<2
    wire [31:0] jirl_target;        // JIRL 目标：rj + offs16<<2
    wire        jump_now;           // 当前 EX 级指令是无条件跳转（B/BL/JIRL）
    wire        branch_now;         // 当前 EX 级指令是条件分支且条件成立
    wire        redirect;           // 需要改 PC：EX 级发生跳转/成立分支
    wire [31:0] redirect_pc;        // 重定向目标地址
    wire        flush_br;           // 分支冲刷：清 IF/ID、ID/EX 并改 PC

    // ================= EX 级转发与 load-use 停顿（Step 2） =================
    // flush 本步起由分支冲刷驱动（flush_br），见下方「控制冒险」段。
    assign flush = flush_br;

    // ---- 转发判据 ----
    // 优先级：EX/MEM 距 EX 更近（上一条指令，恰好是最新写入者），必须优先于
    // MEM/WB；否则当同一寄存器在两级同时有效时（如两次连续写同一寄存器），
    // 会把旧值转发出去。EX/MEM 命中则直接采纳，MEM/WB 只在 EX/MEM 未命中时兜底。
    // exmem_fwd_ok 排除 wb_sel==3'd1（load）：load 的数据此时还在 DMEM 同步读的
    // 下一拍里，EX/MEM 里只有访存地址，拿 alu_res 当数据转发是错的。距离 1 的
    // load-use 由 ID 级停顿挡下（load 根本到不了 EX/MEM 与依赖指令同处一级）；
    // 距离 2 的依赖（load 在 EX/MEM、依赖指令在 EX 级）由 MEM/WB→EX 转发兜底，
    // 该排除保证 EX/MEM 不会以地址冒充数据抢占 MEM/WB 的转发优先级。
    assign exmem_fwd_ok = exmem_valid && exmem_reg_we && (exmem_dest != 5'd0) && (exmem_wb_sel != 3'd1);
    assign memwb_fwd_ok = memwb_valid && memwb_reg_we && (memwb_dest != 5'd0);
    assign fwd_a_ex = exmem_fwd_ok && (exmem_dest == idex_ra1);
    assign fwd_a_wb = memwb_fwd_ok && (memwb_dest == idex_ra1);
    assign fwd_b_ex = exmem_fwd_ok && (exmem_dest == idex_ra2);
    assign fwd_b_wb = memwb_fwd_ok && (memwb_dest == idex_ra2);
    // ---- 转发后的操作数 ----
    // 先算出「带转发」的候选值，再由编译期常量 FORWARD_EN 二选一：
    //   FORWARD_EN=1：取转发结果（正常版本）；
    //   FORWARD_EN=0：直接取 ID 级锁存进 ID/EX 的寄存器值（纯停顿对照版）。
    // FORWARD_EN 是 parameter，综合时是常量，未选中的支路会被优化掉；
    // 转发判据（fwd_*）本身仍然保留，不影响可读性也无时序代价。
    assign alu_a_fwd = fwd_a_ex ? exmem_alu_res :
                       fwd_a_wb ? wb_data      : idex_alu_a;
    // B 口按 alu_src 分流：alu_src=1 时 B 口装立即数，寄存器源只有一个（A 口），
    // 不需要转发；只有 alu_src=0（B 口读寄存器）才比对 ra2。
    assign alu_b_fwd = idex_alu_src ? idex_alu_b :
                       fwd_b_ex     ? exmem_alu_res :
                       fwd_b_wb     ? wb_data      : idex_alu_b;
    // 存储数据取 ra2（ST 指令的 rd），同样需要 EX/MEM→MEM、MEM/WB→MEM 两级转发
    assign store_data_fwd = fwd_b_ex ? exmem_alu_res :
                            fwd_b_wb ? wb_data      : idex_store_data;

    assign alu_a_final      = FORWARD_EN ? alu_a_fwd      : idex_alu_a;
    assign alu_b_final      = FORWARD_EN ? alu_b_fwd      : idex_alu_b;
    assign store_data_final = FORWARD_EN ? store_data_fwd : idex_store_data;

    // ---- load-use 停顿检测（检测点在 ID 级） ----
    // 检测点必须提前一拍：当 load 在 ID/EX（EX 级）、依赖指令在 ID 级时停顿。
    // 若等 load 到 EX/MEM 才检测（依赖指令已在 EX 级），后果是：
    //   1) 依赖指令本拍已在 EX 级用旧操作数执行，ALU 出错；
    //   2) 同一沿 EX/MEM 会把这条错误结果捕获进 MEM 级，写回类指令写回错值；
    //   3) IF/ID 冻结使该指令下一拍从 ID 级重复执行一次。
    // 在 ID 级停住，依赖指令既不执行也不进 EX/MEM，一次停顿即可。
    // 依赖指令的源寄存器号 = ID 级组合译码输出 id_ra1/id_ra2（由 imem_instr
    // 译码，正好是 IF/ID 里那条指令），源类型判断用 id_mem_wen / id_alu_src。
    assign idex_is_load = idex_valid && idex_reg_we && (idex_dest != 5'd0) && (idex_wb_sel == 3'd1);
    // ID 级指令是否把 ra1 / ra2 当作寄存器源读（收紧判定，消除 B/BL 的误停）：
    //   B/BL：ra1/ra2 字段都是 offs26 的组成部分，不读任何寄存器；
    //   JIRL：读 rj（ra1），rd 字段是写回目的，ra2 不是源；
    //   3R 算术 / 寄存器移位 / 分支：读 rj（ra1）与 rk/rd（ra2，alu_src=0）；
    //   ST.*：读 rd 作为存储数据（mem_wen=1，B 口虽装立即数，store_data 仍是寄存器源）
    //   LD/ADDI/LU12I 等：ra2 字段是目的寄存器 rd，不是源，不能据此判依赖
    assign id_jump_no_src  = (id_jump_op != 2'd0);                          // B/BL/JIRL 都不把 ra2 当源
    assign id_ra1_is_source = !(id_jump_op == 2'd1 || id_jump_op == 2'd2);  // B/BL 不读 rj
    assign id_ra2_is_source = id_mem_wen || (!id_alu_src && !id_jump_no_src);
    assign load_use = idex_is_load && ifid_valid &&
                      ((id_ra1_is_source && (idex_dest == id_ra1)) ||
                       (id_ra2_is_source && (idex_dest == id_ra2)));
    // ---- store→load 同拍冲突（内存 RAW） ----
    // DMEM 是同步读：load 在 EX 级送地址，数据在 EX→MEM 沿采出；而前一条
    // store 的写恰好也落在同一个沿（store 此时在 MEM 级）。非阻塞赋值下
    // load 读到的是写入前的旧值。这里按保守策略处理：只要「EX 级是 store、
    // ID 级是 load」就停顿 1 拍，不比较地址（比较地址要等 EX 级算出，
    // 会引入新的组合路径；相邻访存对在程序中很少，1 拍代价可接受）。
    // 停顿拍与 load-use 同类：load 留在 ID 级，ID/EX 灌 bubble；
    // 下一拍 store 已进入 MEM/WB（写已生效），load 再进 EX 即可读到新值。
    assign idex_is_store = idex_valid && idex_mem_wen;
    assign id_is_load    = ifid_valid && id_reg_we && (id_wb_sel == 3'd1);
    assign store_use     = idex_is_store && id_is_load;

    // ---- 纯停顿对照版：ID 级通用 RAW 检测（仅 FORWARD_EN=0 生效） ----
    // 消费者在 ID 级（IF/ID），生产者按流水距离分两级比较：
    //   距离 1：ID/EX（下一条就要进 EX 的指令）
    //   距离 2：EX/MEM
    // 距离 3（MEM/WB）不必检测：生产者本拍正在写回，regfile.v 的同拍写穿透
    // （we && wa != 0 && wa == raN 时 rdN = wd）让消费者在 ID 级直接读到新值。
    // 源寄存器号取控制译码出的 id_ra1/id_ra2，并用 id_ra1_is_source /
    // id_ra2_is_source 排除「字段不是源」的情形（B/BL 的 offs26 片段、
    // LD/ADDI 的 rd 字段、JIRL 的 rd 等），既防误停也覆盖 ST 的存储数据源。
    //
    // 为什么停 1~2 拍就够（写透传链路）：
    //   距离 1（生产者在 ID/EX）：本拍 raw1 命中 → 停第 1 拍。下一拍生产者
    //     进入 EX/MEM，raw2 仍命中（同一 dest）→ 再停第 2 拍。第 3 拍生产者
    //     进入 MEM/WB 并开始写回，消费者仍在 ID 级读寄存器堆，写穿透把它要的
    //     值直接送进 id_rd1/id_rd2，随下一沿锁存进 ID/EX，此后不再需要停顿。
    //   距离 2（生产者在 EX/MEM）：raw2 命中 → 停 1 拍；下一拍生产者在 MEM/WB
    //     写回，消费者同拍在 ID 级经写穿透取值，进 EX 时操作数已正确。
    //   若生产者是 load，raw2 仍须命中——此时 EX/MEM 里只有访存地址，真正的
    //     数据要到 MEM/WB（dmem 同步读结果）才可用，正好被第 3 拍的写穿透接住。
    //   停顿时拍沿用 load-use 的既有语义：PC/IF/ID 冻结、ID/EX 灌 bubble、
    //     EX/MEM 与 MEM/WB 继续前进，不新增任何使能逻辑。
    //
    // raw_stall 的三个门控（缺一不可）：
    //   ifid_valid —— IF/ID 是 bubble 时 imem_instr 是残值，不参与依赖判定
    //     （与 load_use 同口径），避免凭空停顿或误抑制分支重定向；
    //   !mdu_stall —— 乘除指令驻留 EX 时 ID/EX 只能冻结、绝不能冲刷
    //     （id_ex_reg 的 flush 优先级高于 en），且 mdu_stall 已冻住前端，
    //     此时重复检测没有意义；raw1 与 mdu_stall 可能同时成立，必须互斥；
    //   !redirect  —— 跳转/分支在 EX 级重定向的那一拍，IF/ID 里的指令会被
    //     flush_br 冲刷。若此时因「它依赖 BL/JIRL 的写回目标」而报 raw_stall，
    //     会令 flush_br = redirect && !stall 失效，跳转被丢掉。抑制后重定向优先。
    // 与 load_use 的重叠（load 也是写回指令）只是重复命中，不影响正确性，
    // load_use 保持原样：它负责把 load 的副本从 ID/EX 灌掉，语义更严格。
    assign raw1 = idex_valid && idex_reg_we && (idex_dest != 5'd0) &&
                  ((id_ra1_is_source && (idex_dest == id_ra1)) ||
                   (id_ra2_is_source && (idex_dest == id_ra2)));
    assign raw2 = exmem_valid && exmem_reg_we && (exmem_dest != 5'd0) &&
                  ((id_ra1_is_source && (exmem_dest == id_ra1)) ||
                   (id_ra2_is_source && (exmem_dest == id_ra2)));
    assign raw_stall = (!FORWARD_EN) && ifid_valid && !mdu_stall && !redirect &&
                       (raw1 || raw2);

    // 合并停顿：load-use、store→load、MDU 阻塞三者互斥——分别要求 ID/EX 是
    // load、ID/EX 是 store、ID/EX 是乘除指令，一条指令只能是其中一种。
    // raw_stall 仅在纯停顿对照版可能出现（已与 mdu_stall 互斥）。
    assign stall = load_use | store_use | mdu_stall | raw_stall;

    // ================= IF =================
    // next_pc：默认顺序 pc+4；EX 级判定出跳转/成立分支时（flush_br）改为重定向目标。
    // 冲刷与停顿不会同拍发生：停顿拍 load 在 ID/EX，其 branch_op/jump_op 均为
    // 控制字段且已被清 0（bubble），不会触发 redirect；反之 redirect 拍 ID/EX
    // 在前进，stall=0。保险起见 flush_br 仍与 !stall 相与。
    assign next_pc = flush_br ? redirect_pc : pc + 32'd4;

    pc u_pc (
        .clk(clk), .rst_n(rst_n), .en(~stall),
        .next_pc(next_pc), .pc(pc)
    );

    imem u_imem (
        .clk(clk), .rst_n(rst_n), .en(~stall),
        .addr(pc[11:2]), .instr(imem_instr)
    );
    // en=~stall：停顿拍必须同时冻结 IMEM 输出寄存器。instr_r 本身就是
    // IF/ID 的指令寄存器，若停顿拍仍采样 addr=pc，输出会从 I(P-4) 变成
    // I(P)，与冻结的 IF/ID.pc（仍是 P-4）错位，被停顿的依赖指令会被跳过。

    // IF/ID：只存 PC 与有效位；指令由 imem 输出寄存器直接提供。
    // load-use 停顿只冻结 PC 与 IF/ID，让后面的指令原位等待。
    // flush_br（分支冲刷）：把 IF/ID 灌成 bubble（valid=0）。
    if_id_reg u_if_id (
        .clk(clk), .rst_n(rst_n), .en(~stall), .flush(flush_br),
        .pc_in(pc), .valid_in(1'b1),
        .pc_out(ifid_pc), .valid_out(ifid_valid)
    );

    // ================= ID =================
    control u_control (
        .instr(imem_instr),
        .ra1(id_ra1), .ra2(id_ra2),
        .reg_we(id_reg_we), .alu_src(id_alu_src), .imm_sel(id_imm_sel),
        .alu_op(id_alu_op), .mem_wen(id_mem_wen), .mem_sel(id_mem_sel),
        .wb_sel(id_wb_sel),
        .mul_valid(id_mul_valid), .div_valid(id_div_valid),
        .mul_op(id_mul_op), .div_op(id_div_op),
        .branch_op(id_branch_op), .jump_op(id_jump_op),
        .shift_imm(id_shift_imm)
    );

    regfile u_regfile (
        .clk(clk), .we(wb_we),
        .ra1(id_ra1), .ra2(id_ra2),
        .wa(memwb_dest), .wd(wb_data),
        .rd1(id_rd1), .rd2(id_rd2)
    );

    imm_ext u_imm (
        .instr(imem_instr), .imm_sel(id_imm_sel), .imm_out(id_imm)
    );

    // 移位量：立即数移位取 instr[14:10]，寄存器移位取 rd2[4:0]
    assign id_shamt  = id_shift_imm ? imem_instr[14:10] : id_rd2[4:0];
    // ALU B 源：立即数或寄存器 rd2
    assign id_alu_b  = id_alu_src ? id_imm : id_rd2;
    // 写回地址：BL 隐含写 r1，其余写 rd（instr[4:0]）
    assign id_dest   = (id_jump_op == 2'd2) ? 5'd1 : imem_instr[4:0];

    id_ex_reg u_id_ex (
        // 三种停顿语义不同，不能混用：
        //   load-use：ID/EX 里是 load 的副本，必须灌 bubble（flush=load_use），
        //     否则下一拍 load 会在 EX 级重复执行（还可能重复访存/写 MMIO）；
        //     真正的 load 已在同一沿被 EX/MEM 捕获，数据随后由 MEM/WB→EX 转发。
        //   纯停顿对照版（FORWARD_EN=0）的 raw_stall 与 load_use 完全同路径：
        //     ID/EX 里是被停顿隔开的生产者（下一拍进 EX/MEM），必须让它前进，
        //     bubble 占据 ID/EX，消费者在 IF/ID 原地等待，直到生产者写回。
        //     raw_stall 内部已与 mdu_stall 互斥（乘除驻留时绝不能冲刷）。
        //   MDU 阻塞：乘除指令必须**驻留**在 EX 级等待 done，故 en=~mdu_stall
        //     冻结 ID/EX，绝不能灌 bubble（否则乘除指令被丢掉）；
        //     DONE 拍 mdu_stall 已释放，该指令连同结果一起进入 EX/MEM。
        //   分支冲刷：ID/EX 中是已在 EX 级完成判定的分支，灌 bubble 即可，
        //     BL/JIRL 的写回信息已由 EX/MEM 捕获。
        .clk(clk), .rst_n(rst_n), .en(~mdu_stall),
        .flush(load_use | store_use | flush_br | raw_stall),
        .valid_in(ifid_valid),
        .pc_in(ifid_pc),
        .ra1_in(id_ra1),
        .ra2_in(id_ra2),
        .imm_in(id_imm),
        .branch_op_in(id_branch_op),
        .jump_op_in(id_jump_op),
        .alu_src_in(id_alu_src),
        .alu_a_in(id_rd1),
        .alu_b_in(id_alu_b),
        .store_data_in(id_rd2),
        .shamt_in(id_shamt),
        .alu_op_in(id_alu_op),
        .mul_valid_in(id_mul_valid),
        .div_valid_in(id_div_valid),
        .mul_op_in(id_mul_op),
        .div_op_in(id_div_op),
        .dest_in(id_dest),
        .reg_we_in(id_reg_we),
        .mem_wen_in(id_mem_wen),
        .mem_sel_in(id_mem_sel),
        .wb_sel_in(id_wb_sel),
        .valid_out(idex_valid),
        .pc_out(idex_pc),
        .ra1_out(idex_ra1),
        .ra2_out(idex_ra2),
        .imm_out(idex_imm),
        .branch_op_out(idex_branch_op),
        .jump_op_out(idex_jump_op),
        .alu_src_out(idex_alu_src),
        .alu_a_out(idex_alu_a),
        .alu_b_out(idex_alu_b),
        .store_data_out(idex_store_data),
        .shamt_out(idex_shamt),
        .alu_op_out(idex_alu_op),
        .mul_valid_out(idex_mul_valid),
        .div_valid_out(idex_div_valid),
        .mul_op_out(idex_mul_op),
        .div_op_out(idex_div_op),
        .dest_out(idex_dest),
        .reg_we_out(idex_reg_we),
        .mem_wen_out(idex_mem_wen),
        .mem_sel_out(idex_mem_sel),
        .wb_sel_out(idex_wb_sel)
    );

    // ================= EX =================
    alu u_alu (
        .a(alu_a_final), .b(alu_b_final), .pc(idex_pc),
        .shamt(idex_shamt), .alu_op(idex_alu_op),
        .result(ex_alu_res)
    );

    // ================= EX：MDU（多周期乘除，DESIGN §3.6 阻塞式） =================
    // control 的编码与 mdu 的 op/is_signed 不同，必须按表映射（不能直连）：
    //   指令      mul_op/div_op   mdu op   is_signed
    //   MUL.W          0            000        1（mdu 对 000 忽略）
    //   MULH.W         1            001        1
    //   MULH.WU        2            001        0
    //   DIV.W          0            010        1
    //   DIV.WU         1            010        0
    //   MOD.W          2            011        1
    //   MOD.WU         3            011        0
    // 组合实现并先给默认值，避免综合出锁存器。
    always @(*) begin
        mdu_op        = 3'd0;
        mdu_is_signed = 1'b0;
        if (idex_mul_valid) begin
            case (idex_mul_op)
                2'd0: begin mdu_op = 3'd0; mdu_is_signed = 1'b1; end  // MUL.W
                2'd1: begin mdu_op = 3'd1; mdu_is_signed = 1'b1; end  // MULH.W
                2'd2: begin mdu_op = 3'd1; mdu_is_signed = 1'b0; end  // MULH.WU
                default: begin mdu_op = 3'd0; mdu_is_signed = 1'b0; end
            endcase
        end else if (idex_div_valid) begin
            case (idex_div_op)
                2'd0: begin mdu_op = 3'd2; mdu_is_signed = 1'b1; end  // DIV.W
                2'd1: begin mdu_op = 3'd2; mdu_is_signed = 1'b0; end  // DIV.WU
                2'd2: begin mdu_op = 3'd3; mdu_is_signed = 1'b1; end  // MOD.W
                2'd3: begin mdu_op = 3'd3; mdu_is_signed = 1'b0; end  // MOD.WU
                default: begin mdu_op = 3'd0; mdu_is_signed = 1'b0; end
            endcase
        end
    end

    // ---- 握手 ----
    // req：ID/EX 中驻留的是一条乘除指令。阻塞期间 ID/EX 被冻结，req 持续为高。
    // go ：start 只在 MDU 处于 IDLE 的那一拍有效。下一拍 busy=1 自动拉低，
    //      天然是单拍脉冲；DONE 拍 done=1 同样拉低，不会重复发起。
    // stall：发起拍 + busy 拍冻结 ID/EX，让乘除指令驻留在 EX 级；DONE 拍必须
    //      释放，否则这一拍无法把 mdu_result 连同该指令的 valid/dest/wb_sel
    //      一起捕获进 EX/MEM（任务书写的 busy|done 在发起拍 busy 尚为 0，
    //      会漏冻一拍导致乘除指令提前离开 EX，故这里改为 req && !done）。
    assign mdu_req   = idex_valid && (idex_mul_valid || idex_div_valid);
    assign mdu_go    = mdu_req && !mdu_busy && !mdu_done;
    assign mdu_stall = mdu_req && !mdu_done;

    // 乘除是 3R 指令（alu_src=0），B 口即转发后的 rk；A 口即转发后的 rj。
    // start 与 busy 单周期响应：本拍给 start，下一拍 busy 拉高。
    mdu u_mdu (
        .clk(clk), .rst_n(rst_n),
        .start(mdu_go), .op(mdu_op), .is_signed(mdu_is_signed),
        .a(alu_a_final), .b(alu_b_final),
        .busy(mdu_busy), .done(mdu_done), .result(mdu_result)
    );

    // DONE 拍把 MDU 结果当作 ALU 结果送进 EX/MEM；其余拍仍取 ALU 结果。
    assign ex_result = mdu_done ? mdu_result : ex_alu_res;

    // ================= EX：分支判定与跳转重定向（Step 2 控制冒险） =================
    // 操作数取转发后的 alu_a_final / alu_b_final：
    //   分支的 alu_src=0，B 口装 rd2 寄存器值（alu_b_final 即转发后的 rd），
    //   A 口即转发后的 rj。EX/MEM→EX、MEM/WB→EX 转发覆盖「分支依赖紧邻写回」。
    branch_unit u_branch (
        .a(alu_a_final), .b(alu_b_final), .branch_op(idex_branch_op), .taken(br_taken)
    );

    // 目标计算：
    //   分支 / B / BL：基线是**本条指令的 PC**（LA32R 与 MIPS 差异，DESIGN §3.2），
    //     idex_pc 保存的就是分支指令自身地址，不能加 4。
    //   JIRL：目标 = rj（已转发）+ sext(offs16)<<2（offs16<<2 已在 imm_ext 完成）。
    assign br_target   = idex_pc + idex_imm;
    assign jirl_target = alu_a_final + idex_imm;

    assign jump_now   = (idex_jump_op != 2'd0);                    // B/BL/JIRL 无条件跳
    assign branch_now = (idex_branch_op != 3'd0) && br_taken;      // 条件分支且成立
    assign redirect   = idex_valid && (jump_now || branch_now);
    // B/BL/JIRL 的目标形式相同（都是 offs<<2），JIRL 用 rj 基线，B/BL 用 PC 基线：
    assign redirect_pc = (idex_jump_op == 2'd3) ? jirl_target : br_target;

    // 冲刷窗口：分支在 EX 级判定时，IF/ID 里是分支后的第 1 条指令、pc 已指向
    // 第 2 条。flush_br 一个信号完成三件事：
    //   1) IF/ID 灌 bubble（第 1 条无效）；
    //   2) next_pc 改为 redirect_pc（不再取第 2 条）；
    //   3) ID/EX 灌 bubble（虽然 ID/EX 里保存的是分支本身，但它已经在 EX 级
    //      完成判定，BL/JIRL 的写回信息已由 EX/MEM 捕获，灌 bubble 不会丢结果）。
    // 停顿拍不会同时发生 redirect（bubble 的 branch_op/jump_op 已被清 0），
    // 与 !stall 相与是双保险。
    assign flush_br = redirect && !stall;

    // EX/MEM 与 MEM/WB 的 en 恒为 1（继续前进），flush 只接 MDU 阻塞：
    //   - load-use 停顿拍：EX/MEM 绝不能冻结也不能冲刷——load 的地址/控制就在
    //     这一沿被捕获进 EX/MEM（ID/EX 灌的是副本 bubble），下一拍 DMEM 数据
    //     才能进 MEM/WB 并由 MEM/WB→EX 转发给被停顿的依赖指令。
    //   - MDU 发起拍与 busy 拍（mdu_stall=1）：EX 级 ALU 结果是垃圾，且 ID/EX
    //     中是乘除指令的副本，必须向 EX/MEM 灌 bubble，防止垃圾结果进 MEM
    //     级写内存/写 MMIO，也防止同一乘除指令被重复捕获。
    //   - DONE 拍（mdu_stall 已释放）：不能冲刷，这一拍要把 mdu_result 作为
    //     ALU 结果、连同 ID/EX 中该乘除指令的 valid/dest/wb_sel 捕获进 EX/MEM。
    ex_mem_reg u_ex_mem (
        .clk(clk), .rst_n(rst_n), .en(1'b1), .flush(mdu_stall),
        .valid_in(idex_valid),
        .alu_res_in(ex_result),
        .store_data_in(store_data_final),
        .pc_in(idex_pc),
        .dest_in(idex_dest),
        .reg_we_in(idex_reg_we),
        .mem_wen_in(idex_mem_wen),
        .mem_sel_in(idex_mem_sel),
        .wb_sel_in(idex_wb_sel),
        .valid_out(exmem_valid),
        .alu_res_out(exmem_alu_res),
        .store_data_out(exmem_store_data),
        .pc_out(exmem_pc),
        .dest_out(exmem_dest),
        .reg_we_out(exmem_reg_we),
        .mem_wen_out(exmem_mem_wen),
        .mem_sel_out(exmem_mem_sel),
        .wb_sel_out(exmem_wb_sel)
    );

    // ================= MEM =================
    // DMEM 同步读地址取 EX 级 ALU 结果（与 EX/MEM 捕获地址同沿）；
    // 写 / MMIO / 宽度选择用 MEM 级（EX/MEM）信号。
    assign mem_wen_eff = exmem_valid && exmem_mem_wen;

    dmem u_dmem (
        .clk(clk), .rst_n(rst_n),
        .raddr(ex_alu_res),
        .addr(exmem_alu_res),
        .wdata(exmem_store_data),
        .mem_wen(mem_wen_eff),
        .mem_sel(exmem_mem_sel),
        .mmio_rdata(mmio_rdata),
        .rdata(dmem_rdata),
        .mmio_wr(mmio_wr),
        .mmio_addr(mmio_addr),
        .mmio_wdata(mmio_wdata),
        .mmio_sel_out(mmio_sel)
    );

    mem_wb_reg u_mem_wb (
        .clk(clk), .rst_n(rst_n), .en(1'b1), .flush(1'b0),
        .valid_in(exmem_valid),
        .alu_res_in(exmem_alu_res),
        .mem_rdata_in(dmem_rdata),
        .pc_in(exmem_pc),
        .dest_in(exmem_dest),
        .reg_we_in(exmem_reg_we),
        .wb_sel_in(exmem_wb_sel),
        .valid_out(memwb_valid),
        .alu_res_out(memwb_alu_res),
        .mem_rdata_out(memwb_mem_rdata),
        .pc_out(memwb_pc),
        .dest_out(memwb_dest),
        .reg_we_out(memwb_reg_we),
        .wb_sel_out(memwb_wb_sel)
    );

    // ================= WB =================
    // 写回数据源：0=ALU 1=DMEM 4=PC+4；2=MUL 3=DIV/MOD。
    // 乘除结果不走单独通路：DONE 拍把 mdu_result 送进 EX/MEM 的 alu_res，
    // 因此 wb_sel=2/3 落到 default 分支取 memwb_alu_res 即正确。
    reg [31:0] wb_data_r;
    always @(*) begin
        case (memwb_wb_sel)
            3'd1:    wb_data_r = memwb_mem_rdata;
            3'd4:    wb_data_r = memwb_pc + 32'd4;
            default: wb_data_r = memwb_alu_res;
        endcase
    end

    assign wb_data = wb_data_r;
    assign wb_we   = memwb_valid && memwb_reg_we;

    // ================= 观测输出 =================
    assign pc_out = pc;
    assign reg_we = wb_we;
    assign reg_wa = memwb_dest;
    assign reg_wd = wb_data;

    // ================= 性能计数器（DESIGN §5.1） =================
    // 计数口径说明：
    //   commit         = memwb_valid：进入 WB 级的有效指令。bubble/NOP 的
    //                    valid=0 不计数；程序里 ADDI.W $r0,$r0,0 形式的填充
    //                    是真实指令，按架构语义计入已提交指令数。
    //   stall_load     = load_use  （ID 级检测的 load-use 停顿）
    //   stall_store    = store_use （store→load 同拍冲突停顿）
    //   stall_mdu      = mdu_stall （乘除发起拍与 busy 拍；DONE 拍已释放，
    //                    与 mdu_busy 的统计口径略有差异，二者都保留）
    //   branch_exec    = EX 级有效且 branch_op/jump_op 非 0，表示该拍确实
    //                    判定了一条分支/跳转（不要求条件成立）。
    //   branch_mispred = flush_br：静态预测「不跳转」被推翻而冲刷流水线。
    //                    flush_br 蕴含 branch_now/jump_now，故同一拍 branch_exec
    //                    必为 1，恒有 c_mispred <= c_branch。
    //   mdu_busy       = MDU 内部迭代中（DONE 拍已拉低）。
    // 这些信号只作为计数器输入，不回馈数据通路，因此不影响 CPU 行为。
    perf_counter u_perf_counter (
        .clk(clk),
        .rst_n(rst_n),
        .commit(memwb_valid),
        .stall_load(load_use),
        .stall_store(store_use),
        .stall_mdu(mdu_stall),
        .branch_exec(idex_valid && ((idex_branch_op != 3'd0) || (idex_jump_op != 2'd0))),
        .branch_mispred(flush_br),
        .mdu_busy(mdu_busy),
        .cycles(perf_cycles),
        .instrs(perf_instrs),
        .c_stall_load(perf_stall_load),
        .c_stall_store(perf_stall_store),
        .c_stall_mdu(perf_stall_mdu),
        .c_branch(perf_branch),
        .c_mispred(perf_mispred),
        .c_mdu_busy(perf_mdu_busy)
    );

endmodule
