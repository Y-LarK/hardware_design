# ============================================================================
# clk.xdc —— 流水线 CPU 时钟约束（rtl/pipeline/constraints）
# ----------------------------------------------------------------------------
# 【时钟方案】
#   cpu_pipeline_board.v 用寄存器二分频产生 CPU 时钟：
#     CLK_DIV=1 -> 每 1 个 sys_clk 翻转一次 -> 完整周期 2 个 sys_clk = 20ns = 50 MHz
#   100 MHz 直连综合 WNS=-0.492ns（MDU 32x32 组合乘法到 DSP 输出的长路径），
#   故默认降到 50 MHz 保底。若优化乘法路径后可改回直连，本文件的
#   create_generated_clock 需相应删除。
#
# 【必须同步修改的一对】
#   rtl/cpu_pipeline_board.v  parameter CLK_DIV
#   本文件                    -divide_by (2*CLK_DIV)
#
# 【注意】XDC 不支持 if/set 等 Tcl 控制语句，只能靠上面这对手工同步。
# ============================================================================

# ---- 输入时钟：100 MHz ----
create_clock -period 10.000 -name sys_clk [get_ports sys_clk_in]

# ---- CPU 分频时钟：cpu_pipeline_board.v 的 cpu_clk_reg ----
# CLK_DIV=1 -> divide_by 2 (50 MHz)
create_generated_clock -name cpu_clk -source [get_ports sys_clk_in] \
    -divide_by 2 [get_pins cpu_clk_reg/Q]
