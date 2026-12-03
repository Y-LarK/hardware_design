#!/usr/bin/env bash
# ============================================================================
# sim.sh —— 批处理行为仿真，只输出 PASS / FAIL 结论（Linux 用）
# ----------------------------------------------------------------------------
# 用法：
#   ./scripts/sim.sh                       仿真 pipeline（默认），用 test_pipe_basic.hex
#   ./scripts/sim.sh single                仿真单周期基线，用 test_all.hex
#   ./scripts/sim.sh single tests/hex/test_all.hex   指定 hex
#   ./scripts/sim.sh wave                  额外生成波形 out/sim/<design>/wave.wdb
#   ./scripts/sim.sh single wave tests/hex/test_all.hex
#   ./scripts/sim.sh pipeline tb_pipeline_hazard tests/hex/test_pipe_hazard.hex
#                                          以 tb_ 开头且 $SIM_DIR/<参数>.v 存在的
#                                          参数指定 testbench 顶层（位置不限，可
#                                          与设计名/wave/hex 混用；不指定则用该
#                                          设计的默认 TOP_TB，默认行为不变）
#
# 退出码：0 = PASS，1 = FAIL，2 = UNKNOWN 或工具/编译错误
#
# 编译产物与 xsim 日志放在 out/sim/<design>/，不污染仓库根目录。
# wave 模式用 -debug typical 展开，并递归记录 TB 下全部信号到 wave.wdb；
# 它会明显放慢展开与仿真、波形也随运行时长增长，只适合短测试程序。
# 打开波形：cd out/sim/<design> && xsim -gui wave.wdb -view wave.wcfg
# 需要交互式调试仍推荐 Vivado GUI 工程（见 create_project.tcl）。
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

VALID_DESIGNS="pipeline single"

# ---- 解析参数：设计名 / wave 开关 / testbench 顶层 / hex（位置无关）----
DESIGN="pipeline"
HEX_ARG=""
WAVE=0
TB_ARG=""
for arg in "$@"; do
    if [ "$arg" = "wave" ]; then
        WAVE=1
    elif printf '%s\n' $VALID_DESIGNS | grep -qx "$arg"; then
        DESIGN="$arg"
    elif printf '%s' "$arg" | grep -q '^tb_'; then
        # 以 tb_ 开头的参数暂记为 testbench 名；该设计的 SIM_DIR 要到下面
        # 的 case 里才确定，存在性校验放在 case 之后统一做（位置不限）。
        TB_ARG="$arg"
    elif [ -z "$HEX_ARG" ] && { [ -f "$arg" ] || case "$arg" in *.hex|*.mem) true ;; *) false ;; esac; }; then
        # 只有「文件确实存在」或「看起来是 hex 路径」才当程序文件，
        # 否则拼错的参数会被误当成 hex，报出「程序文件不存在」这种误导性错误。
        HEX_ARG="$arg"
    else
        echo "ERROR: 无法识别的参数 '$arg'" >&2
        echo "       用法：$0 [pipeline|single] [wave] [tb_xxx] [hex 文件]" >&2
        exit 2
    fi
done

# ---- 设计 -> 目录/顶层映射（与 create_project.tcl、build.tcl 同构）----
case "$DESIGN" in
    single)
        RTL_DIR="$ROOT/archive/single_cycle/rtl"
        SIM_DIR="$ROOT/archive/single_cycle/sim"
        TOP_TB="tb_all"
        HEX_DEFAULT="$ROOT/tests/hex/test_all.hex"
        ;;
    pipeline)
        RTL_DIR="$ROOT/rtl"
        SIM_DIR="$ROOT/sim"
        TOP_TB="tb_pipeline"
        # tb_pipeline 逐笔比对 test_pipe_basic.s 的 30 笔写序列，test_all.hex 必然对不上
        HEX_DEFAULT="$ROOT/tests/hex/test_pipe_basic.hex"
        ;;
    *)
        echo "ERROR: 未知设计名 '$DESIGN'，可用值：$VALID_DESIGNS" >&2
        exit 2
        ;;
esac

# ---- testbench 覆盖：tb_ 前缀参数 + 该设计 SIM_DIR 下确实存在 <名>.v ----
if [ -n "$TB_ARG" ]; then
    if [ -f "$SIM_DIR/$TB_ARG.v" ]; then
        TOP_TB="$TB_ARG"
    else
        echo "ERROR: testbench '$TB_ARG' 不存在：$SIM_DIR/$TB_ARG.v" >&2
        exit 2
    fi
fi

HEX="${HEX_ARG:-$HEX_DEFAULT}"
HEX="$(cd "$(dirname "$HEX")" && pwd)/$(basename "$HEX")"

# ---- 定位 xvlog / xelab / xsim（与 build.sh 同样的查找顺序）----
XSIM_BIN=""
XVLOG="$(command -v xvlog 2>/dev/null || true)"
if [ -n "$XVLOG" ]; then
    XSIM_BIN="$(dirname "$XVLOG")"
else
    for p in "$HOME/Software/Xilinx/Vivado"/*/bin/xvlog \
             /opt/Xilinx/Vivado/*/bin/xvlog \
             /tools/Xilinx/Vivado/*/bin/xvlog; do
        if [ -x "$p" ]; then XSIM_BIN="$(dirname "$p")"; break; fi
    done
fi

if [ -z "$XSIM_BIN" ]; then
    echo "ERROR: 找不到 xvlog，请把 Vivado 的 bin 目录加入 PATH" >&2
    exit 2
fi

if [ ! -f "$HEX" ]; then
    echo "ERROR: 程序文件不存在：$HEX" >&2
    exit 2
fi

# 该设计的 RTL / TB 是否就位（流水线尚未开工时给出明确信息）
if ! compgen -G "$RTL_DIR/*.v" >/dev/null; then
    echo "ERROR: 设计 '$DESIGN' 的 RTL 目录为空：$RTL_DIR" >&2
    [ "$DESIGN" = "pipeline" ] && echo "       流水线版本尚未开始，先把 RTL 放进 rtl/ 再来。" >&2
    exit 2
fi
if ! compgen -G "$SIM_DIR/*.v" >/dev/null; then
    echo "ERROR: 设计 '$DESIGN' 的 sim 目录为空：$SIM_DIR" >&2
    exit 2
fi

OUT_DIR="$ROOT/out/sim/$DESIGN"
mkdir -p "$OUT_DIR"
LOG="$OUT_DIR/xsim.log"

# ---- 编译 / 展开 / 运行（IMEM_FILE 用绝对路径，与运行目录无关）----
cd "$OUT_DIR"
"$XSIM_BIN/xvlog" -d "IMEM_FILE=\"$HEX\"" \
    "$RTL_DIR"/*.v "$SIM_DIR"/*.v > xvlog.log 2>&1 \
    || { echo "ERROR: xvlog 编译失败，见 $OUT_DIR/xvlog.log" >&2; exit 2; }

if [ "$WAVE" = "1" ]; then
    # 波形需要 HDL 调试信息，必须有 -debug typical（-debug off 下 log_wave 无数据）。
    # log_wave 属于 xsim 的 Tcl 解释器，只能用 -tclbatch 调用；
    # 递归记录 TB 下全部层次，CPU 内部信号才看得见。
    "$XSIM_BIN/xelab" -debug typical "$TOP_TB" -s tb_wave > xelab.log 2>&1 \
        || { echo "ERROR: xelab 展开失败，见 $OUT_DIR/xelab.log" >&2; exit 2; }
    # log_wave 只写 WDB 数据库，不建波形窗口；必须再用 create_wave_config +
    # add_wave 生成 wave.wcfg，打开 WDB 时才看得到波形曲线。
    printf 'log_wave -recursive [get_objects /%s/*]\ncreate_wave_config wave\nadd_wave -recursive [get_objects /%s/*]\nsave_wave_config wave.wcfg\nrun all\nexit\n' \
        "$TOP_TB" "$TOP_TB" > wave.tcl
    "$XSIM_BIN/xsim" tb_wave -wdb wave.wdb -tclbatch wave.tcl > "$LOG" 2>&1 \
        || { echo "ERROR: xsim 运行失败，见 $LOG" >&2; exit 2; }
else
    "$XSIM_BIN/xelab" -debug off "$TOP_TB" -s tb_sim > xelab.log 2>&1 \
        || { echo "ERROR: xelab 展开失败，见 $OUT_DIR/xelab.log" >&2; exit 2; }
    "$XSIM_BIN/xsim" tb_sim -runall > "$LOG" 2>&1 \
        || { echo "ERROR: xsim 运行失败，见 $LOG" >&2; exit 2; }
fi

RESULT_LINE="$(grep -E '== RESULT:' "$LOG" || true)"
if [ -z "$RESULT_LINE" ]; then
    echo "UNKNOWN：日志中没有 RESULT 行，见 $LOG" >&2
    exit 2
fi

echo "$RESULT_LINE"
if [ "$WAVE" = "1" ]; then
    echo "波形文件：$OUT_DIR/wave.wdb"
    # wcfg 内引用的是相对路径 wave.wdb，须在同一目录打开
    echo "打开波形：cd \"$OUT_DIR\" && xsim -gui wave.wdb -view wave.wcfg"
fi
case "$RESULT_LINE" in
    *"RESULT: PASS"*)    exit 0 ;;
    *"RESULT: FAIL"*)    exit 1 ;;
    *)                   exit 2 ;;
esac
