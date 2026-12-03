# 三类冒险的时序证据

> 课程报告「三类冒险」章节的原始素材。
> 采集方式：`sim/tb_evidence.v` 通过层次引用观测内部信号并打印关键拍；
> 波形文件由 `sim.sh wave` 生成，可在 Vivado GUI 中截图。
> 采集日期：2026-12-03，Vivado Simulator 2023.2。

---

## 0. 复现方式

```bash
# 文本证据（三类冒险各打印一次）
./scripts/sim.sh pipeline tb_evidence tests/hex/test_pipe_hazard.hex
./scripts/sim.sh pipeline tb_evidence tests/hex/test_pipe_branch.hex
./scripts/sim.sh pipeline tb_evidence tests/hex/test_pipe_mdu.hex

# 波形（已生成，每份约 160 KB）
cd out/sim/pipeline && xsim -gui ev_hazard.wdb -view ev_hazard.wcfg
cd out/sim/pipeline && xsim -gui ev_branch.wdb -view ev_branch.wcfg
cd out/sim/pipeline && xsim -gui ev_mdu.wdb   -view ev_mdu.wcfg
```

时间换算：`t=k` 拍约在 `10k+15 ns`。

---

## 1. 数据冒险（RAW）

### 1.1 转发命中（EX/MEM→EX）

`test_pipe_hazard.hex`，t=5：`addi.w r5, r4, 5` 读 r4 时，生产者
`addi.w r4, r0, 10` 正在 EX/MEM 级。

```
=== 数据冒险：转发命中 ===
拍 t=5: 源=ra1 (r4), 生产者 dest=r4, 来源=EX/MEM, 转发值=0000000a
```

分支程序里还能看到**两级同时命中**（t=7）：r4 来自 MEM/WB、r5 来自 EX/MEM，
验证「EX/MEM 优先」的转发优先级。

### 1.2 load-use 停顿（ID 级检测）

`test_pipe_hazard.hex`，t=15：`add.w r10, r9, r9` 依赖紧邻的 `ld.w r9`。

```
=== 数据冒险：load-use 停顿 ===
拍 t=15
前 1 拍: pc=1c000034 IF-ID.valid=1
PC/IF: pc=1c000038 IF-ID.valid=1 IF-ID.pc=1c000034
EX:    ID/EX.valid=1 pc=1c000030 wb_sel=1 dest=r9
MEM:   EX/MEM.valid=1 dest=r0
WB:    MEM/WB.valid=1 dest=r4
停顿原因: ID 级指令源 = ID/EX 的 dest（load 结果尚未从 DMEM 读出）
          命中: ID 级 ra1=r9 == ID/EX.dest=r9
后 1 拍: pc=1c000038 IF-ID.valid=1
```

证据要点：停顿拍与后 1 拍的 `pc=1c000038` 相同（PC 冻结）、`IF-ID.valid=1`
（依赖指令停在 ID 级）、`ID/EX.wb_sel=1 dest=r9`（load 正在 EX 级）。
下一拍 load 进入 MEM/WB，依赖指令恢复执行并由 MEM/WB→EX 转发拿到数据。

---

## 2. 控制冒险（分支/跳转冲刷）

`test_pipe_branch.hex`，t=7：场景 1 的 `beq r4, r5, br1_taken`（42 == 42，成立）。

```
=== 控制冒险：分支/跳转冲刷 ===
拍 t=7
分支指令: ID/EX.pc=1c000010 branch_op=1 jump_op=0 taken=1
目标: redirect_pc=1c000018
被丢弃: IF/ID.valid=1 (冲刷前), pc+4/pc+8 两条
        IF/ID.pc=1c000014（分支 pc+4）, 当前取指 pc=1c000018（分支 pc+8）
        类型: 条件分支成立（branch_op=1）
```

证据要点：
- 分支在 EX 级判定（`ID/EX.pc=0x1C000010`、`taken=1`）；
- 静态预测「不跳转」已取出 `0x1C000014`（IF/ID）与 `0x1C000018`（IF 级）两条；
- `redirect_pc=0x1C000018` 是分支目标，`flush_br` 把这两条丢弃，代价 2 拍。

`test_pipe_mdu.hex` 末尾的 `_halt: b _halt` 提供了一次**无条件跳转**的冲刷样本
（t=524，`jump_op=1`，目标与源地址相同）。

---

## 3. 结构冒险

### 3.1 MDU 多周期阻塞（除法 35 拍）

`test_pipe_mdu.hex`，t=36–71：场景 6 的 `div.w`（100 / 7）。

```
=== 结构冒险：MDU 多周期阻塞（DIV/MOD，约 35 拍） ===
发起拍 t=36: ID/EX.pc=1c00005c op=DIV.W start=1, 下一拍 busy 拉高
阻塞中 t=37: busy=1, PC 冻结, EX/MEM 注入 bubble
        pc=1c000064（发起拍 pc=1c000064）, EX/MEM.valid=0（bubble）, ID/EX.pc=1c00005c（保持）
完成拍 t=71: done=1, result=0000000e, busy 持续约 35 拍, ID/EX 释放
        （发起→完成 35 拍，其中 busy=1 共 34 拍；
          本设计除法固定 35 拍 = SETUP 1 + ITER 32 + FIX 1 + DONE 1）
```

证据要点：
- 发起拍 `start=1`，下一拍 `busy` 拉高（握手单周期响应）；
- 阻塞期间 `pc` 冻结（发起拍与阻塞拍同为 `0x1C000064`）、`ID/EX.pc` 保持
  （乘除指令驻留 EX 级）、`EX/MEM.valid=0`（注入 bubble，防止垃圾结果进 MEM 级）；
- 完成拍 `done=1`、`result=0x0E`（14，100/7 向零截断），`mdu_stall=0` 释放。

### 3.2 寄存器堆写穿透

`regfile.v` 的写口与读口同拍访问同一寄存器时，读口直接取写数据
（`we && wa != 0 && wa == raN → rdN = wd`），消除「ID 级读、WB 级写」的
结构冲突。该路径在转发关闭的纯停顿对照版中承担关键作用（`design/PERF.md` §4）。

---

## 4. 证据覆盖对应表

| 程序 | load-use | 分支冲刷 | MDU 阻塞 | 转发命中 |
| --- | --- | --- | --- | --- |
| `test_pipe_hazard.hex` | ✅ t=15 | — | — | ✅ t=5 |
| `test_pipe_branch.hex` | ✅ t=80 | ✅ t=7 | — | ✅ t=7（双路） |
| `test_pipe_mdu.hex` | ✅ t=515 | ✅ t=524 | ✅ t=36–71（DIV 35 拍） | ✅ t=6（双路） |

`test_pipe_mdu.hex` 一份程序即覆盖四类事件，适合作为答辩演示的主波形；
其余两份用于分项说明。

---

## 5. 截图建议

| 证据 | 波形文件 | 时间点（ns） | 建议显示的信号 |
| --- | --- | --- | --- |
| 转发 | `ev_hazard.wdb` | 65 | `u_cpu.fwd_a_ex`、`u_cpu.exmem_alu_res`、`u_cpu.alu_a_final` |
| load-use | `ev_hazard.wdb` | 165–175 | `u_cpu.stall`、`u_cpu.pc`、`u_cpu.ifid_valid`、`u_cpu.idex_valid` |
| 分支冲刷 | `ev_branch.wdb` | 85 | `u_cpu.flush_br`、`u_cpu.redirect_pc`、`u_cpu.pc`、`u_cpu.ifid_valid` |
| MDU 阻塞 | `ev_mdu.wdb` | 375–725 | `u_cpu.mdu_busy`、`u_cpu.mdu_done`、`u_cpu.mdu_stall`、`u_cpu.pc`、`u_cpu.idex_valid` |

截图时建议把 `pc`、各级 `valid`、`stall` 与对应控制信号放在同一屏，
每张图配一行文字说明「哪一拍、什么冒险、代价几拍」。
