# ============================================================================
# Makefile —— LA32R 测试程序汇编/反汇编
# ----------------------------------------------------------------------------
# 用法：
#   make                    汇编 -> ELF -> 纯二进制 -> ../hex/test_all.hex
#   make DESIGN=pipeline    同上，但按流水线主频选延时轮数
#   make disasm             反汇编 ELF（核对机器码）
#   make hexdump            查看生成的 hex
#   make clean              清理中间产物
#
# 依赖：loongarch64-linux-gnu-binutils（Fedora 包 binutils-loongarch64-linux-gnu）
#   sudo dnf5 install -y binutils-loongarch64-linux-gnu
#
# 【DESIGN 的作用】
#   两套设计共用这一份汇编源与同一个 hex 输出，唯一随设计变的是进度灯的
#   延时轮数（LED 流水要肉眼可见，轮数取决于 CPU 主频）：
#     single   : CPU 0.5 MHz（CLK_DIV=100）-> 31250 轮 ≈ 125ms
#     pipeline : 目标 100 MHz             -> 需放大约 6250 倍
#   注意 GNU as 的 -D 是「输出调试信息」，定义符号必须用 --defsym。
#   两套设计不会同时上板，所以 hex 保持单一文件名，避免「哪份 hex 生效」的新坑。
#   要临时换设计：make clean && make DESIGN=pipeline
# ============================================================================

AS      := loongarch64-linux-gnu-as
OBJCOPY := loongarch64-linux-gnu-objcopy
OBJDUMP := loongarch64-linux-gnu-objdump

DESIGN ?= single

SRC := test_all.s
ELF := test_all.elf
BIN := test_all.bin
HEX := ../hex/test_all.hex

# ---- 流水线 Step 1 基础测试（独立目标，不影响默认 all/test_all）----
PIPE_SRC := test_pipe_basic.s
PIPE_ELF := test_pipe_basic.elf
PIPE_BIN := test_pipe_basic.bin
PIPE_HEX := ../hex/test_pipe_basic.hex

# ---- 流水线 Step 2 冒险专项（转发 + load-use 停顿），同样独立 ----
HAZ_SRC := test_pipe_hazard.s
HAZ_ELF := test_pipe_hazard.elf
HAZ_BIN := test_pipe_hazard.bin
HAZ_HEX := ../hex/test_pipe_hazard.hex

# ---- 流水线控制冒险专项（分支/跳转判定 + 冲刷），同样独立 ----
BR_SRC := test_pipe_branch.s
BR_ELF := test_pipe_branch.elf
BR_BIN := test_pipe_branch.bin
BR_HEX := ../hex/test_pipe_branch.hex

# ---- 流水线乘除单元专项（多周期阻塞 + 结果写回 + 边界），同样独立 ----
MDU_SRC := test_pipe_mdu.s
MDU_ELF := test_pipe_mdu.elf
MDU_BIN := test_pipe_mdu.bin
MDU_HEX := ../hex/test_pipe_mdu.hex

# ---- 流水线 MMIO 读写双向专项（读拨码/按键 + 读-改-写 + DMEM 不污染），同样独立 ----
MMIO_SRC := test_pipe_mmio.s
MMIO_ELF := test_pipe_mmio.elf
MMIO_BIN := test_pipe_mmio.bin
MMIO_HEX := ../hex/test_pipe_mmio.hex

# 设计 -> 延时轮数
ifeq ($(DESIGN),single)
DELAY_COUNT := 31250
else ifeq ($(DESIGN),pipeline)
DELAY_COUNT := 195312500
else
$(error 未知 DESIGN='$(DESIGN)'，可用值：single / pipeline)
endif

ASFLAGS := --defsym DELAY_COUNT=$(DELAY_COUNT)

# 上次用的 DESIGN 记到文件里：换设计时立即数变了但 .s 时间戳没变，
# 只靠 $(ELF): $(SRC) 的依赖判断不会重编，会静默沿用旧意象。
# 用 stamp 文件把 DESIGN 纳入依赖，改设计必然触发重编。
STAMP := .design-stamp

.PHONY: all disasm hexdump clean test_pipe_basic test_pipe_hazard test_pipe_branch test_pipe_mdu test_pipe_mmio

all: $(HEX)

$(STAMP): FORCE
	@echo '$(DESIGN)' | cmp -s - $@ || echo '$(DESIGN)' > $@
FORCE:

$(ELF): $(SRC) $(STAMP)
	$(AS) $(ASFLAGS) -o $@ $<

# 抽成纯二进制（无 ELF 头），作为 $readmemh 的数据源
$(BIN): $(ELF)
	$(OBJCOPY) -O binary $< $@

# 转成 $readmemh 可读的十六进制文本：每行一个 32 位字
#   od -tx4 在 x86 上按小端解释 4 字节，正好还原出指令字面值
$(HEX): $(BIN)
	od -An -tx4 -v -w4 $< | tr -d ' ' > $@
	@echo "生成 $@ ：$$(wc -l < $@) 条指令（DESIGN=$(DESIGN)，DELAY_COUNT=$(DELAY_COUNT)）"

disasm: $(ELF)
	$(OBJDUMP) -d -M no-aliases $<

# 流水线 Step 1：只汇编，不注入 DELAY_COUNT（程序无软件延时循环）
test_pipe_basic: $(PIPE_HEX)

$(PIPE_ELF): $(PIPE_SRC)
	$(AS) -o $@ $<

$(PIPE_BIN): $(PIPE_ELF)
	$(OBJCOPY) -O binary $< $@

$(PIPE_HEX): $(PIPE_BIN)
	od -An -tx4 -v -w4 $< | tr -d ' ' > $@
	@echo "生成 $@ ：$$(wc -l < $@) 条指令"

# 流水线 Step 2 冒险专项：只汇编，不注入 DELAY_COUNT（程序无软件延时循环）
test_pipe_hazard: $(HAZ_HEX)

$(HAZ_ELF): $(HAZ_SRC)
	$(AS) -o $@ $<

$(HAZ_BIN): $(HAZ_ELF)
	$(OBJCOPY) -O binary $< $@

$(HAZ_HEX): $(HAZ_BIN)
	od -An -tx4 -v -w4 $< | tr -d ' ' > $@
	@echo "生成 $@ ：$$(wc -l < $@) 条指令"

# 流水线控制冒险专项：只汇编，不注入 DELAY_COUNT（程序无软件延时循环）
test_pipe_branch: $(BR_HEX)

$(BR_ELF): $(BR_SRC)
	$(AS) -o $@ $<

$(BR_BIN): $(BR_ELF)
	$(OBJCOPY) -O binary $< $@

$(BR_HEX): $(BR_BIN)
	od -An -tx4 -v -w4 $< | tr -d ' ' > $@
	@echo "生成 $@ ：$$(wc -l < $@) 条指令"

# 流水线乘除专项：只汇编，不注入 DELAY_COUNT（程序无软件延时循环）
test_pipe_mdu: $(MDU_HEX)

$(MDU_ELF): $(MDU_SRC)
	$(AS) -o $@ $<

$(MDU_BIN): $(MDU_ELF)
	$(OBJCOPY) -O binary $< $@

$(MDU_HEX): $(MDU_BIN)
	od -An -tx4 -v -w4 $< | tr -d ' ' > $@
	@echo "生成 $@ ：$$(wc -l < $@) 条指令"

# 流水线 MMIO 读写专项：只汇编，不注入 DELAY_COUNT（程序无软件延时循环）
test_pipe_mmio: $(MMIO_HEX)

$(MMIO_ELF): $(MMIO_SRC)
	$(AS) -o $@ $<

$(MMIO_BIN): $(MMIO_ELF)
	$(OBJCOPY) -O binary $< $@

$(MMIO_HEX): $(MMIO_BIN)
	od -An -tx4 -v -w4 $< | tr -d ' ' > $@
	@echo "生成 $@ ：$$(wc -l < $@) 条指令"

hexdump: $(HEX)
	cat $(HEX)

clean:
	rm -f $(ELF) $(BIN) $(STAMP)
	rm -f $(PIPE_ELF) $(PIPE_BIN)
	rm -f $(HAZ_ELF) $(HAZ_BIN)
	rm -f $(BR_ELF) $(BR_BIN)
	rm -f $(MDU_ELF) $(MDU_BIN)
	rm -f $(MMIO_ELF) $(MMIO_BIN)
