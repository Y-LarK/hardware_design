# 流水线 Step 1：骨架直通实现与验收

> 对应分支：`feat/pipeline-core`，基线提交 `4178f16`。
> 本文记录 Step 1 的实现口径、逐拍时序、模块端口与验收结果。
> 设计总纲仍以 [DESIGN.md](DESIGN.md) 为准；本文只补充落地细节。

## 1. 范围

Step 1 只实现「五级流水骨架直通」：

- IF → ID → EX → MEM → WB 五级寄存边界完整；
- IMEM / DMEM 使用 BRAM 同步读，输出寄存器纳入流水时序；
- 寄存器堆支持 2 读 1 写与同拍写穿透；
- MMIO 地址段组合旁路，写外设不写 DMEM；
- `stall` / `flush` 端口预留，Step 1 恒 0；
- PC 每拍 `+4`。

**明确不做**：转发、冒险检测、load-use 停顿、分支/跳转正确执行、MDU 握手、
分支预测、性能计数器、`cpu_pipeline_board.v`。分支/跳转/MUL/DIV 可以译码，
但 Step 1 不保证结果正确，测试程序也不包含它们。

## 2. 五级划分

| 级 | 主要模块 | 寄存器边界 | 说明 |
| --- | --- | --- | --- |
| IF | `pc.v`、`imem.v` | `IF/ID` | PC 送 IMEM 地址；IMEM 同步读输出即 IF/ID 指令部分 |
| ID | `control.v`、`regfile.v`、`imm_ext.v` | `ID/EX` | 译码、读寄存器堆、扩展立即数、算好 ALU B 与 shamt |
| EX | `alu.v` | `EX/MEM` | ALU 运算；访存地址在此产生 |
| MEM | `dmem.v` | `MEM/WB` | DMEM 同步读在 MEM 级有效；写 / MMIO 在 MEM 级末生效 |
| WB | `regfile.v` 写口 | — | 按 `wb_sel` 选 ALU / DMEM / PC+4 写回 |

## 3. 逐拍时序图

### 3.1 取指与 IF/ID 对齐（P0 决策）

约定：`P0` 为复位释放后的第一个时钟上升沿；`Ik` 表示第 k 条指令，
`PCk = 0x1C000000 + 4*k`。

```
周期(沿后)   PC 寄存器   IMEM 输出   IF/ID.pc / 指令      ID/EX   EX/MEM  MEM/WB  WB 写回
------------------------------------------------------------------------------------------
复位期间     1C000000    0           -                     -       -       -       -
P0           1C000004    I0          1C000000 / I0         -       -       -       -
P1           1C000008    I1          1C000004 / I1         I0      -       -       -
P2           1C00000C    I2          1C000008 / I2         I1      I0      -       -
P3           1C000010    I3          1C00000C / I3         I2      I1      I0      -
P4           1C000014    I4          1C000010 / I4         I3      I2      I1      I0
P5           1C000018    I5          1C000014 / I5         I4      I3      I2      I1
```

关键点：

- `pc` 与 `imem` 输出寄存器在**同一个沿**更新；
- `IF/ID` 只再寄存一拍 `pc` 与 `valid`，**不寄存 `instr`**；
- 因此 `P0` 之后，`IF/ID.pc = 1C000000` 与 `IMEM 输出 = I0` 严格配对；
- 若在 `IF/ID` 里再加一级 `instr` 寄存器，就会变成
  「BRAM 输出寄存器 + IF/ID 寄存器」两级延迟，`PC` 与指令错位一拍，
  这是 DESIGN.md §3.5 明确禁止的做法。

### 3.2 指令在各级的边界（以 I0 为例）

```
          P0        P1        P2        P3        P4        P5
IF        I0
ID                  I0
EX                            I0
MEM                                     I0
WB                                                I0(写回)
```

### 3.3 DMEM 同步读对齐

DMEM 的同步读地址取 **EX 级 ALU 结果**，而不是 EX/MEM 里的地址：

```
EX 级（I0）            : alu_res = addr_I0
沿 EX→MEM              : mem_word <= mem[addr_I0]
                         EX/MEM.addr <= addr_I0
MEM 级（I0）           : mem_word = mem[addr_I0]
                         addr = addr_I0, mem_sel = sel_I0
                         组合对齐 / 符号扩展 -> rdata
沿 MEM→WB              : MEM/WB.mem_rdata <= rdata
```

这样 `mem_word` 与 MEM 级的 `addr` / `mem_sel` 同拍，load 数据在 MEM 级末
有效，由 MEM/WB 捕获。若改成「MEM 级才把地址送给同步读」，数据会晚一拍，
MEM/WB 将捕获到上一条指令的数据。

### 3.4 MMIO 旁路

- 段判断沿用归档 `dmem.v`：`addr[31:28] == 4'hD`；
- 写：`mmio_wr = mem_wen && (addr[31:28] == 4'hD)`，在 MEM 级整拍有效，
  testbench 在 `posedge` 采样；
- 读：`rdata = (addr[31:28] == 4'hD) ? mmio_rdata : rd_tmp`，组合旁路；
- 同步读在 EX→MEM 沿若检测到 EX 级地址落在 MMIO 段，则不读 BRAM。

## 4. 模块端口冻结表

> 「冻结」指 Step 2 增加转发 / 冒险逻辑时应保持这些端口语义不变，
> 只允许新增端口。位宽均为十进制标注。

### 4.1 `cpu_top`

| 端口 | 方向 | 位宽 | 说明 |
| --- | --- | --- | --- |
| `clk` | in | 1 | 时钟 |
| `rst_n` | in | 1 | 复位，低有效，同步 |
| `pc_out` | out | 32 | 当前 PC（观测） |
| `reg_we` | out | 1 | 写回使能（观测） |
| `reg_wa` | out | 5 | 写回地址（观测） |
| `reg_wd` | out | 32 | 写回数据（观测） |
| `mmio_wr` | out | 1 | MMIO 写脉冲 |
| `mmio_addr` | out | 32 | MMIO 地址 |
| `mmio_wdata` | out | 32 | MMIO 写数据 |
| `mmio_sel` | out | 3 | 访存类型 |
| `mmio_rdata` | in | 32 | MMIO 读数据 |

内部 `stall` / `flush` 为常量 0；Step 2 接入冒险单元时改为真实信号。

### 4.2 `pc`

| 端口 | 方向 | 位宽 | 说明 |
| --- | --- | --- | --- |
| `clk` | in | 1 | 时钟 |
| `rst_n` | in | 1 | 复位，低有效，同步 |
| `en` | in | 1 | 使能，0 时保持 |
| `next_pc` | in | 32 | 下一 PC |
| `pc` | out | 32 | 当前 PC，复位值 `0x1C000000` |

### 4.3 `imem`

| 端口 | 方向 | 位宽 | 说明 |
| --- | --- | --- | --- |
| `clk` | in | 1 | 时钟 |
| `rst_n` | in | 1 | 复位，低有效，同步 |
| `addr` | in | 10 | 取指地址 `pc[11:2]` |
| `instr` | out | 32 | 同步读指令，下一拍有效 |

`IMEM_FILE` 宏由 `scripts/sim.sh` / `build.tcl` 传绝对路径。

### 4.4 `dmem`

| 端口 | 方向 | 位宽 | 说明 |
| --- | --- | --- | --- |
| `clk` | in | 1 | 时钟 |
| `rst_n` | in | 1 | 复位，低有效，同步（只清读输出寄存器） |
| `raddr` | in | 32 | EX 级访存地址（同步读地址口） |
| `addr` | in | 32 | MEM 级访存地址（写 / MMIO / 宽度选择） |
| `wdata` | in | 32 | 写数据 |
| `mem_wen` | in | 1 | 写使能（已与 `EX/MEM.valid` 相与） |
| `mem_sel` | in | 3 | 访存类型：0=LD.B 1=LD.H 2=LD.W 3=LD.BU 4=LD.HU 5=ST.B 6=ST.H 7=ST.W |
| `mmio_rdata` | in | 32 | MMIO 读数据 |
| `rdata` | out | 32 | MEM 级读数据（对齐 + 符号/零扩展） |
| `mmio_wr` | out | 1 | MMIO 写脉冲 |
| `mmio_addr` | out | 32 | MMIO 地址 |
| `mmio_wdata` | out | 32 | MMIO 写数据 |
| `mmio_sel_out` | out | 3 | MMIO 访存类型 |

### 4.5 `regfile`

| 端口 | 方向 | 位宽 | 说明 |
| --- | --- | --- | --- |
| `clk` | in | 1 | 时钟 |
| `we` | in | 1 | 写使能 |
| `ra1` | in | 5 | 读地址 1 |
| `ra2` | in | 5 | 读地址 2 |
| `wa` | in | 5 | 写地址 |
| `wd` | in | 32 | 写数据 |
| `rd1` | out | 32 | 读数据 1 |
| `rd2` | out | 32 | 读数据 2 |

写穿透：`we && wa != 0 && wa == raN` 时 `rdN = wd`。

### 4.6 `imm_ext` / `alu` / `control`

三者直接复用归档版本，端口未改动：

| 模块 | 端口（方向/位宽） |
| --- | --- |
| `imm_ext` | `instr`(in/32)、`imm_sel`(in/3)、`imm_out`(out/32) |
| `alu` | `a`(in/32)、`b`(in/32)、`pc`(in/32)、`shamt`(in/5)、`alu_op`(in/6)、`result`(out/32) |
| `control` | `instr`(in/32)；`ra1`(out/5)、`ra2`(out/5)、`reg_we`(out/1)、`alu_src`(out/1)、`imm_sel`(out/3)、`alu_op`(out/6)、`mem_wen`(out/1)、`mem_sel`(out/3)、`wb_sel`(out/3)、`mul_valid`(out/1)、`div_valid`(out/1)、`mul_op`(out/2)、`div_op`(out/2)、`branch_op`(out/3)、`jump_op`(out/2)、`shift_imm`(out/1) |

`control` 的 `mul_valid` / `div_valid` / `mul_op` / `div_op` / `branch_op`
在 Step 1 已连接但未使用；Step 2 接 MDU / 分支单元时保持语义不变。

### 4.7 流水寄存器（`pipeline_regs.v`）

| 模块 | 端口 |
| --- | --- |
| `if_id_reg` | `clk`、`rst_n`、`en`、`flush`、`pc_in`(32)、`valid_in`、`pc_out`(32)、`valid_out` |
| `id_ex_reg` | `clk`、`rst_n`、`en`、`flush`、`valid_in`、`pc_in`(32)、`alu_a_in`(32)、`alu_b_in`(32)、`store_data_in`(32)、`shamt_in`(5)、`alu_op_in`(6)、`dest_in`(5)、`reg_we_in`、`mem_wen_in`、`mem_sel_in`(3)、`wb_sel_in`(3)；对应 `*_out` |
| `ex_mem_reg` | `clk`、`rst_n`、`en`、`flush`、`valid_in`、`alu_res_in`(32)、`store_data_in`(32)、`pc_in`(32)、`dest_in`(5)、`reg_we_in`、`mem_wen_in`、`mem_sel_in`(3)、`wb_sel_in`(3)；对应 `*_out` |
| `mem_wb_reg` | `clk`、`rst_n`、`en`、`flush`、`valid_in`、`alu_res_in`(32)、`mem_rdata_in`(32)、`pc_in`(32)、`dest_in`(5)、`reg_we_in`、`wb_sel_in`(3)；对应 `*_out` |

`en = ~stall`，`flush` 清有效位与控制信号。Step 1 两者均为 0。

## 5. Step 1 验收记录

### 5.1 环境

| 项 | 版本 / 路径 |
| --- | --- |
| Vivado Simulator | v2023.2（`~/Software/Xilinx/Vivado/2023.2`） |
| GNU LoongArch binutils | 2.46.1-1.fc44 |
| 工作目录 | `/home/ylk/orca/workspaces/hardware_design/pipeline-core` |

未运行 Vivado 综合 / 实现 / 烧录，本步只做行为仿真。

### 5.2 命令与结果

```bash
make -C tests/asm test_pipe_basic
./scripts/sim.sh pipeline tests/hex/test_pipe_basic.hex
```

`make` 输出：

```
生成 ../hex/test_pipe_basic.hex ：312 条指令
```

`sim.sh` 输出原文：

```
== RESULT: PASS —— 流水线 MMIO 序列与 DMEM 语义均正确 ==
```

退出码：`0`。

### 5.3 MMIO 写序列（xsim.log 原文）

测试程序把**每一条计算指令**的结果依次写到 LED，再以 4 笔 PASS 序列收尾，
共 30 笔。testbench 按顺序逐笔比对全部 30 笔，任一值不符即 FAIL：

```
[315000] MMIO_WR[0]  addr=d0000000 data=0000000a   addi.w  $r4  = 10
[325000] MMIO_WR[1]  addr=d0000000 data=00000003   addi.w  $r5  = 3
[335000] MMIO_WR[2]  addr=d0000000 data=ffffffff   addi.w  $r6  = -1
[345000] MMIO_WR[3]  addr=d0000000 data=12345000   lu12i.w $r7
[355000] MMIO_WR[4]  addr=d0000000 data=00000f0f   ori     $r8
[365000] MMIO_WR[5]  addr=d0000000 data=000000ff   ori     $r9
[375000] MMIO_WR[6]  addr=d0000000 data=d0000000   lu12i.w $r10
[385000] MMIO_WR[7]  addr=d0000000 data=0000000d   add.w
[395000] MMIO_WR[8]  addr=d0000000 data=fffffff9   sub.w
[405000] MMIO_WR[9]  addr=d0000000 data=00000003   addi.w
[415000] MMIO_WR[10] addr=d0000000 data=0000000f   and
[425000] MMIO_WR[11] addr=d0000000 data=00000fff   or
[435000] MMIO_WR[12] addr=d0000000 data=fffff000   nor
[445000] MMIO_WR[13] addr=d0000000 data=00000ff0   xor
[455000] MMIO_WR[14] addr=d0000000 data=00000050   sll.w
[465000] MMIO_WR[15] addr=d0000000 data=1fffffff   srl.w
[475000] MMIO_WR[16] addr=d0000000 data=ffffffff   sra.w
[485000] MMIO_WR[17] addr=d0000000 data=00000001   slt
[495000] MMIO_WR[18] addr=d0000000 data=00000000   sltu
[505000] MMIO_WR[19] addr=d0000000 data=0000000f   andi
[515000] MMIO_WR[20] addr=d0000000 data=000000f0   xori
[525000] MMIO_WR[21] addr=d0000000 data=000000a0   slli.w
[535000] MMIO_WR[22] addr=d0000000 data=0000000f   srli.w
[545000] MMIO_WR[23] addr=d0000000 data=0000007f   ori
[555000] MMIO_WR[24] addr=d0000000 data=ffffffff   srai.w
[565000] MMIO_WR[25] addr=d0000000 data=1c001064   pcaddu12i
[575000] MMIO_WR[26] addr=d0000000 data=ffffffff   LED       <- 0xFFFFFFFF
[585000] MMIO_WR[27] addr=d000000c data=ffffffff   seg_cs    <- 0xFFFFFFFF
[595000] MMIO_WR[28] addr=d0000004 data=0000007f   seg_data0 <- 0x7F
[605000] MMIO_WR[29] addr=d0000008 data=0000007f   seg_data1 <- 0x7F
== RESULT: PASS —— 流水线 MMIO 序列与 DMEM 语义均正确 ==
```

`pcaddu12i $r28, 1` 位于索引 25（地址 `0x1C000064`），因此
`rd = 0x1C000064 + 0x1000 = 0x1C001064`；该地址已用 `objdump` 反汇编核对。

由于 18 条必须覆盖的计算指令（`add.w` / `sub.w` / `addi.w` / `lu12i.w` /
`and` / `or` / `nor` / `xor` / `andi` / `ori` / `xori` / `sll.w` / `srl.w` /
`sra.w` / `slli.w` / `srli.w` / `srai.w` / `slt` / `sltu`）的结果全部进入
写序列，新增了变异验证：把 `alu.v` 的 `6'd2`（AND）改成 OR 后，写序列
第 10、19 笔不匹配、仿真 FAIL；恢复后 PASS。

### 5.3.1 DMEM 单元测试

Step 1 的 CPU 测试程序只写 MMIO、不访问 DMEM，因此 `sim/tb_pipeline.v`
额外例化一个独立的 `dmem` 实例，直接验证：

- `ST.W` / `ST.H` / `ST.B` 的字节使能与小端字节布局（4 个字节通道全覆盖）；
- `LD.W` / `LD.H` / `LD.HU` / `LD.B` / `LD.BU` 的对齐与符号/零扩展；
- MMIO 地址写产生 `mmio_wr` 脉冲且不改动 RAM。

变异验证：把 `dmem.v` 中 `ST.B` 的 `addr[1:0]==2'd2` 字节通道改错后，
该单元测试输出 3 条 `DMEM FAIL` 并整体 FAIL；恢复后 PASS。

### 5.4 测试程序时序约束

`tests/asm/test_pipe_basic.s` 的生产/消费距离均 ≥ 5 条指令：

- 启动常量 `$r4..$r10` 在计算块之前写入；
- 计算块只读这些常量，结果写入互不相同的寄存器；
- 结尾 26 条 `st.w` 才读取结果寄存器，最近的生产/消费距离为 19 条；
- 无分支、无跳转、无乘除、无 DMEM 读写（仅 MMIO 写）；
- 末尾 256 条 `addi.w $zero,$zero,0` 填充，避免 testbench 结束前取到未初始化 IMEM。


## 6. 与计划的偏离

- 无功能偏离。`imem` / `dmem` 按 Step 1 决策改为同步读；`regfile` 增加写穿透；
  其余复用模块（`alu` / `control` / `imm_ext` / `pc`）逻辑未改动，仅在文件头注明来源。
- `tests/asm/Makefile` 只新增独立目标 `test_pipe_basic`，默认 `all` 与
  `tests/hex/test_all.hex` 未改动；`scripts/build.tcl` / `create_project.tcl`
  的 `$hex` 未改动。

## 7. 遗留风险与 Step 2 待办

1. **无转发**：任何相邻 RAW 都会读旧值。Step 1 测试已刻意拉开距离，不能用于
   验证冒险逻辑。
2. **无 load-use 停顿**：DMEM 同步读的时序已按「MEM 级末有效」留对，但
   Step 2 必须补 `EX/MEM -> EX`、`MEM/WB -> EX` 转发与 load-use 停顿。
3. **分支/跳转未实现**：PC 恒 `+4`，`branch_op` / `jump_op` 只译码不执行。
4. **MDU 未实现**：`wb_sel=2/3` 暂按 ALU 结果处理；测试程序不含乘除。
5. **MMIO 读未覆盖**：testbench 将 `mmio_rdata` 接 0，且测试程序不做 MMIO load。
6. **未综合**：同步读与 byte-write-enable 写口是否能按预期推断为 BRAM
   （IMEM 1×BRAM36、DMEM 2×BRAM36）、时序是否收敛，需 Step 2 后跑
   Vivado 综合 / 实现确认；行为仿真无法证明推断结果。
7. **未做 `cpu_pipeline_board.v`**：上板顶层留到后续步骤，当前 `build.tcl`
   的 `pipeline` 顶层 `cpu_pipeline_board` 仍不存在，不能用于综合。

---

## 8. Step 2 实现记录（进行中）

> 本节的实现口径以 `rtl/` 当前代码为准；与 §7 的「Step 1 遗留」对照阅读，
> 已被本节解决的条目会在末尾标注。错误与踩坑的完整清单见
> [ERRORS.md](ERRORS.md)。

### 8.1 转发 + load-use 停顿（2026-12-03 完成）

**ID/EX 新增字段**：`ra1`、`ra2`（源寄存器号，数据字段，flush 不清）、
`alu_src`（B 口是否立即数，控制字段，flush 清 0）。

**转发判据**：

```
exmem_fwd_ok = exmem_valid && exmem_reg_we && exmem_dest != 0 && exmem_wb_sel != 1
memwb_fwd_ok = memwb_valid && memwb_reg_we && memwb_dest != 0
```

- `exmem_fwd_ok` 排除 `wb_sel == 1`（load）：load 数据此时还在 DMEM 同步读的
  下一拍，EX/MEM 里只有访存地址；
- 优先级：EX/MEM 命中优先于 MEM/WB（更近的写者胜出）；
- 转发对象：ALU A 口（`idex_ra1`）、ALU B 口（`idex_ra2`，仅 `alu_src=0`）、
  存储数据（`idex_ra2`，ST 的 rd）。

**load-use 检测（检测点在 ID 级）**：

```
idex_is_load   = idex_valid && idex_reg_we && idex_dest != 0 && idex_wb_sel == 1
id_ra2_is_source = id_mem_wen || (!id_alu_src && !id_jump_no_src)
load_use = idex_is_load && ifid_valid &&
           ((id_ra1_is_source && idex_dest == id_ra1) ||
            (id_ra2_is_source && idex_dest == id_ra2))
```

检测点必须是「load 在 ID/EX、依赖者在 IF/ID」。晚一拍（load 在 EX/MEM 才检测）
会让依赖指令已在 EX 执行并被 EX/MEM 捕获错误结果，同时从 IF/ID 重复执行
（见 ERRORS.md E25）。

**停顿拍的流水使能**：

| 级 | en | flush | 说明 |
| --- | --- | --- | --- |
| PC | `~stall` | — | 冻结 |
| IF/ID | `~stall` | `flush_br` | 冻结 |
| ID/EX | `1'b1` | `stall \| flush_br` | 灌 bubble |
| EX/MEM | `1'b1` | `1'b0` | 继续前进 |
| MEM/WB | `1'b1` | `1'b0` | 继续前进 |

若 ID/EX 在停顿时冻结而非灌 bubble，load 的副本会留在 EX 级被重复执行；
若 EX/MEM 被冻结，load 永远到不了 MEM/WB，依赖指令等不到转发（死锁）。

**IMEM 输出冻结**：`imem` 新增读使能 `en`，接 `~stall`。
`instr_r` 本身就是 IF/ID 的指令寄存器，停顿拍若仍按 `addr=pc` 重新采样，
输出会从 `I(P-4)` 变成 `I(P)`，与冻结的 `IF/ID.pc`（仍是 `P-4`）错位，
依赖指令被整条跳过（见 ERRORS.md E26）。正常流动时 `en` 恒 1，时序不变。

### 8.2 验收记录

命令与结果（Vivado Simulator v2023.2，2026-12-03）：

| 命令 | 结果 |
| --- | --- |
| `./scripts/sim.sh pipeline` | PASS（Step 1 基线无回归） |
| `./scripts/sim.sh pipeline tb_pipeline_hazard tests/hex/test_pipe_hazard.hex` | PASS（13 笔逐笔一致） |
| `./scripts/sim.sh single tests/hex/test_all.hex` | PASS（单周期无影响） |

`test_pipe_hazard.s` 覆盖：EX/MEM→EX 相邻转发、MEM/WB→EX（含 `rd==r0` 排除）、
链式 RAW、load-use 停顿、load→store 数据转发、EX/MEM 与 MEM/WB 同时命中时的
优先级（期望 300，写反则得 200）。该程序经**单周期版跑同一 hex 交叉验证**
（归档版输出 13 笔完全一致），确认期望值本身正确。

### 8.3 本步新增的命令行能力

`scripts/sim.sh` 支持以 `tb_` 开头的参数选择 testbench 顶层
（文件须存在于该设计的 `sim` 目录）：

```
./scripts/sim.sh pipeline tb_pipeline_hazard tests/hex/test_pipe_hazard.hex
```

不指定时仍用各设计的默认 `TOP_TB`，默认行为不变。

### 8.4 分支与跳转（2026-12-03 完成）

**基线方案**：分支在 EX 级判定，静态预测「不跳转」，预测错（实际跳转）
时冲刷 IF/ID 与 ID/EX，代价 2 拍（DESIGN §3.4）。

**立即数**：`imm_ext` 新增两种选择，供 ID 级算好偏移、随 ID/EX 传到 EX：

| imm_sel | 含义 | 位拼接 |
| --- | --- | --- |
| 4 | offs16<<2（分支 / JIRL） | `{{14{instr[25]}}, instr[25:10], 2'b00}` |
| 5 | offs26<<2（B / BL） | `{{4{instr[25]}}, instr[9:0], instr[25:10], 2'b00}` |

I26 的 26 位偏移**分两段存放** `{instr[9:0], instr[25:10]}`，符号位 `instr[25]`，
绝不能写成连续 `instr[25:0]`（ERRORS.md E09）。

**目标计算**：
```
br_target   = idex_pc + idex_imm       // 分支 / B / BL：基线是**本条指令 PC**，不是 PC+4
jirl_target = alu_a_final + idex_imm   // JIRL：rj（已转发）+ offs16<<2
redirect_pc = (jump_op == 3) ? jirl_target : br_target
```

**冲刷**：
```
jump_now   = (idex_jump_op != 0)
branch_now = (idex_branch_op != 0) && br_taken
redirect   = idex_valid && (jump_now || branch_now)
flush_br   = redirect && !stall
next_pc    = flush_br ? redirect_pc : pc + 4
u_if_id : .en(~stall), .flush(flush_br)
u_id_ex : .en(1'b1),   .flush(stall | flush_br)
```

判定时 IF/ID 里是分支后第 1 条、pc 指向第 2 条；`flush_br` 同时丢弃这两条。
ID/EX 里保存的分支本身已完成判定，BL/JIRL 的写回信息由 EX/MEM 捕获，
灌 bubble 不会丢结果。`branch_op`/`jump_op` 属控制字段，bubble 时清 0，
不会把空泡误判为跳转。

**操作数与链接写**：分支比较用转发后的 `alu_a_final`（rj）与 `alu_b_final`（rd）；
BL/JIRL 的链接写走 `wb_sel=4`（`memwb_pc + 4`，完整 32 位地址），
后续指令读 r1/rd 时由 MEM/WB→EX 转发拿到。

**load-use 判定收紧**（消除 B/BL 误停）：
```
id_jump_no_src  = (id_jump_op != 0)                            // B/BL/JIRL 都不把 ra2 当源
id_ra1_is_source = !(id_jump_op == 1 || id_jump_op == 2)       // B/BL 不读 rj
id_ra2_is_source = id_mem_wen || (!id_alu_src && !id_jump_no_src)
```

**验收**：`tb_pipeline_branch` 20 笔逐笔一致，覆盖 6 条条件分支 taken/not-taken、
B 正负偏移、BL/JIRL 链接、分支紧邻生产者（转发）、分支+load-use、5 次循环。
该程序经**单周期版跑同一 hex 交叉验证**，20 笔完全相同。

### 8.5 多周期 MDU（2026-12-03 完成）

**单元**：`rtl/mdu.v`，接口与 DESIGN §3.6 对齐：

| 信号 | 方向 | 说明 |
| --- | --- | --- |
| `start` | in | 发起脉冲，只在 IDLE 被接受 |
| `op[2:0]` | in | 000=MUL.W 001=MULH 010=DIV 011=MOD |
| `is_signed` | in | MULH / DIV / MOD 的符号选择 |
| `a/b[31:0]` | in | 被乘数/被除数、乘数/除数 |
| `busy` | out | 运算中；**DONE 拍为 0** |
| `done` | out | 单拍脉冲，与 `result` 同拍 |
| `result[31:0]` | out | MUL.W 取积低 32；MULH 取积高 32；DIV 取商；MOD 取余 |

**时序**：乘法 2 拍（MUL→DONE）；除法 35 拍（SETUP→32×ITER→FIX→DONE）。
除法为「取绝对值 → 32 拍 restoring → 符号修正」，向零截断；
除 0 返回商 `0xFFFFFFFF`、余数 `a`；`-2^31 / -1` 由算法自然得到 `0x80000000`、余数 0。

**op 映射**（`control` 编码 ≠ `mdu` 编码，不可直连）：

| 指令 | `mul_op`/`div_op` | mdu `op` | `is_signed` |
| --- | --- | --- | --- |
| MUL.W | 0 | 000 | 1（忽略） |
| MULH.W / MULH.WU | 1 / 2 | 001 | 1 / 0 |
| DIV.W / DIV.WU | 0 / 1 | 010 | 1 / 0 |
| MOD.W / MOD.WU | 2 / 3 | 011 | 1 / 0 |

**阻塞式停顿**（DESIGN §3.6 第一档）：

```
mdu_req   = idex_valid && (idex_mul_valid || idex_div_valid)
mdu_go    = mdu_req && !mdu_busy && !mdu_done      // start 单拍脉冲
mdu_stall = mdu_req && !mdu_done                   // 发起拍 + busy 拍；DONE 拍释放
stall     = load_use | mdu_stall
```

**注意**：阻塞窗口必须包含「发起拍」（此时 `busy` 尚未拉高），
不能写成 `busy | done`，否则乘除指令会提前离开 EX（ERRORS.md E28）。

| 级 | en | flush |
| --- | --- | --- |
| PC | `~stall` | — |
| IF/ID | `~stall` | `flush_br` |
| ID/EX | `~mdu_stall` | `load_use \| flush_br` |
| EX/MEM | `1'b1` | `mdu_stall` |
| MEM/WB | `1'b1` | `1'b0` |

- MDU 阻塞时 ID/EX **冻结**（乘除指令驻留 EX），与 load-use 的「灌 bubble」不同；
- EX/MEM 在 `mdu_stall` 期间冲刷（丢弃 busy 期间的垃圾 ALU 结果），
  DONE 拍 `mdu_stall=0` 放行，`alu_res_in = mdu_done ? mdu_result : ex_alu_res`；
- 写回复用 `wb_sel=2/3` → `memwb_alu_res` 的既有路径，无需改动。

**验收**：
- `tb_mdu` 单元测试 24 个向量 + 1 项握手检查全部 OK；
- `tb_pipeline_mdu` 23 笔逐笔一致（7 条乘除指令，含除 0、`-2^31/-1`、
  背靠背乘除、结果紧邻使用、乘除+访存）；
- 该程序经**单周期版跑同一 hex 交叉验证**，23 笔完全相同。

### 8.6 遗留（截至 8.5 完成时）

1. ~~**store→load 同地址相邻**~~：已在 2026-12-03 上板前全指令回归中修复——
   ID 级检测「EX 级是 store、ID 级是 load」时停顿 1 拍（不比较地址），
   语义同 load-use（ERRORS.md E30）。修复后 `test_all` 全指令 PASS。
2. **综合与 BRAM 推断**：已创建 `cpu_pipeline_board.v` 与流水线时钟约束，
   综合结果待本轮构建确认（IMEM 1×BRAM36、DMEM 2×BRAM36、100 MHz WNS）。
3. **`cpu_pipeline_board.v`**：2026-12-03 已创建，默认 100 MHz 直连；
   若时序不收敛，改 `CLK_DIV` 降频并在 `rtl/pipeline/constraints/clk.xdc`
   补 generated clock 约束。
4. **分支预测优化**：当前为静态「不跳转」；BHT/BTB 属可选加分项。
5. **乘法时序风险**：32×32 单拍组合乘法在 100 MHz 下是长路径，需综合报告确认；
   若不收敛可把 MUL 拆成两级（接口多 1 拍）。
6. **测试程序的停机**：`test_pipe_mdu` 已加自跳停机；`sim/tb_pipeline_all.v`
   （全指令回归）用缩短的 `DELAY_COUNT` 验证。后续宜统一给所有测试加停机
   （ERRORS.md E29）。

### 8.7 性能计数器与基线数据（2026-12-03 完成）

**`rtl/perf_counter.v`**（8 个 32 位计数器，自然回绕）：

| 计数器 | 口径 |
| --- | --- |
| `cycles` | 复位释放后的总周期数 |
| `instrs` | 已提交指令数（`memwb_valid`，bubble 不计） |
| `c_stall_load` | load-use 停顿拍 |
| `c_stall_store` | store→load 停顿拍 |
| `c_stall_mdu` | MDU 阻塞拍（含发起拍，比 `mdu_busy` 多 1 拍/次） |
| `c_branch` | EX 级判定的分支/跳转条数 |
| `c_mispred` | 重定向次数（静态预测「不跳转」被推翻） |
| `c_mdu_busy` | MDU 实际运算拍 |

`cpu_top` 末尾新增 8 个 `perf_*` 观测输出，不影响行为，已有 tb 可不接。

**测量方法**（`sim/tb_perf.v`）：程序最后一笔 MMIO 写后静默 60 拍判定结束，
取该笔写后第 2 拍的计数器快照（第 2 拍是为了让最后一条 `st.w` 完成提交）。
静默阈值 60 拍依据实测的相邻写最大间隔（MDU 39 拍）留余量。

**三份程序基线**（2026-12-03，Vivado Simulator 2023.2）：

| 程序 | 负载特征 | cycles | instrs | CPI | 停顿构成 |
| --- | --- | --- | --- | --- | --- |
| `test_pipe_hazard` | RAW 密集 | 51 | 43 | **1.18** | load-use 3 + store→load 1 |
| `test_pipe_branch` | 分支密集 | 120 | 83 | **1.44** | 16 次重定向 × 2 拍 |
| `test_pipe_mdu` | 乘除密集 | 525 | 84 | **6.25** | MDU 阻塞 436 拍（占 83%） |

**结论**：
- 两级转发已把 RAW 停顿压到接近下限（CPI 1.18）；
- 分支冲刷是第二大开销（静态预测不跳转，每次跳转 2 拍）；
- **阻塞式 MDU 是当前最大瓶颈**（乘除密集程序 CPI 6.25），
  DESIGN §5.2 的「非阻塞 MDU / 除法提前结束」收益空间最大。

这些数据是后续优化的对照基线。

### 8.8 转发开关与对照实验（2026-12-03 完成）

**实现**：`cpu_top` 新增编译期参数 `FORWARD_EN`（默认 1）。

- `FORWARD_EN=1`：正常转发（综合时未选支路被优化掉，行为与之前逐位一致）；
- `FORWARD_EN=0`：转发 MUX 直通 + ID 级通用 RAW 检测（`raw1`/`raw2`），
  退化为纯停顿处理器。消费者停在 ID 级，距离 1 停 2 拍、距离 2 停 1 拍，
  最后由寄存器堆写穿透在同一拍送入 ID/EX。

`raw_stall` 有三个必要门控（缺一会出错，代码注释已说明）：
`ifid_valid`（bubble 不参与）、`!mdu_stall`（ID/EX 的 flush 优先于 en，
否则会冲掉驻留的乘除指令）、`!redirect`（重定向优先，否则 BL/JIRL 的
跳转会被 RAW 停顿抑制而丢失）。

**对照数据**（同一程序、同一 `tb_perf` 口径）：

| 程序 | 转发版 CPI | 纯停顿版 CPI | 周期减少 | 加速 |
| --- | --- | --- | --- | --- |
| `test_pipe_hazard`（RAW 密集） | 1.18 | 2.00 | 35 拍（−40.7%） | 1.69× |
| `test_pipe_branch`（分支密集） | 1.44 | 1.95 | 42 拍（−25.9%） | 1.35× |
| `test_pipe_mdu`（乘除密集） | 6.25 | 7.21 | 81 拍（−13.4%） | 1.15× |

两版的 `instrs` 完全相同（43/83/84），差异纯粹来自停顿，证明对照有效。

**纯停顿版正确性**：`sim/tb_pipeline_all_nofwd.v` 跑 `test_all` 全指令 PASS，
与转发版输出一致（LED 全亮 + 数码管 88888888）。

### 8.9 外设 MMIO 读写验证（2026-12-03 完成）

此前所有测试只写外设，`mmio_rdata` 恒接 0，MMIO **读路径**从未验证。
本轮补齐：

- `tests/asm/test_pipe_mmio.s`（53 条）：读拨码开关→LED、读按键→数码管段选、
  读-改-写（读回值经 `andi` 再写出）、MMIO 读不污染 DMEM、4 笔 PASS 序列、自跳停机；
- `sim/tb_pipeline_mmio.v`：按板级 `mmio_rdata` 译码逻辑组合驱动输入
  （`0xD0000010` 返回 `0x0000ABCD`，`0xD0000014` 返回 `0x0000001F`），
  逐笔比对 8 笔 MMIO 写。

结果：8 笔全部命中（`0xABCD` → LED、`0x1F` → 段选、`0xCD` → LED、
DMEM 读回 `0x12345678`），PASS。证明 `dmem.v` 的 MMIO 读旁路
（`rd_mmio` 屏蔽 BRAM 同步读 + 组合取 `mmio_rdata`）端到端正确。
