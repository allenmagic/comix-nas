#!/bin/bash
# Comix SY-100 (Realtek RTD1296) 主线内核构建脚本
#
# 用法:
#   ./build-kernel.sh [--kernel-src DIR] [--jobs N] [--targets "Image dtbs modules"]
#
# 流程:
#   1. 把 kernel/drivers/ 下的 SoC 驱动拷进内核树对应子目录
#   2. 应用 kernel/patches/linux-mainline/ 里的补丁（Kconfig/Makefile/多核/中断）
#   3. 把 dts/mainline/rtd1296-comix-sy100.dts 拷进 arch/arm64/boot/dts/realtek/
#   4. defconfig + sy100.config 片段合并 → olddefconfig
#   5. 编译 Image / dtbs / modules
#
# 与 BPI-W2 的差异:
#   - 去掉 PiKVM 相关（HID gadget / MSD / NBD）与 HDMI 输入、VE1、ACPU 音频
#   - 增加 SATA: 主线 generic-ahci + phy-rtk-sata.c（厂商 ahci_rtk.c 非必需）
#   - 板级 DTS 换成 SY-100
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
fatal() { echo -e "${RED}[FATAL]${NC} $*" >&2; exit 1; }

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KERNEL_SRC="${KERNEL_SRC:-${PROJECT_ROOT}/kernel/linux}"
JOBS="${JOBS:-$(nproc)}"
TARGETS="${TARGETS:-Image dtbs modules}"
BOARD_DTS="${BOARD_DTS:-rtd1296-comix-sy100.dts}"

while [ $# -gt 0 ]; do
    case "$1" in
        --kernel-src) KERNEL_SRC="$2"; shift 2 ;;
        --jobs)       JOBS="$2"; shift 2 ;;
        --targets)    TARGETS="$2"; shift 2 ;;
        -h|--help)    sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) fatal "未知参数: $1" ;;
    esac
done

export ARCH=arm64
export CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
export LOCALVERSION=""

[ -d "$KERNEL_SRC" ] || fatal "内核源码不存在: $KERNEL_SRC"
[ -f "$KERNEL_SRC/Makefile" ] || fatal "不是内核源码树: $KERNEL_SRC"
command -v "${CROSS_COMPILE}gcc" >/dev/null || fatal "缺少交叉编译器 ${CROSS_COMPILE}gcc"

cd "$KERNEL_SRC"

# ---------------------------------------------------------------- 1. 拷驱动
info "拷贝 SoC 驱动到内核树"
declare -A DRIVER_DEST=(
    [irq-rtd129x.c]="drivers/irqchip/irq-rtd129x.c"
    [sdmmc-rtd129x.c]="drivers/mmc/host/sdmmc-rtd129x.c"
    [emmc-rtd129x.c]="drivers/mmc/host/emmc-rtd129x.c"
    [r8169soc.c]="drivers/net/ethernet/realtek/r8169soc.c"
    [clk-rtd129x-crt.c]="drivers/clk/clk-rtd129x-crt.c"
    [clk-rtd129x-scpu.c]="drivers/clk/clk-rtd129x-scpu.c"
    [g2227-regulator.c]="drivers/regulator/g2227-regulator.c"
    [rtd129x-thermal.c]="drivers/thermal/rtd129x-thermal.c"
    [rtd129x-sb2-sync.c]="arch/arm64/kernel/rtd129x-sb2-sync.c"
    [phy-rtk-sata.c]="drivers/phy/realtek/phy-rtk-sata.c"
)
for src in "${!DRIVER_DEST[@]}"; do
    p="${PROJECT_ROOT}/kernel/drivers/${src}"
    [ -f "$p" ] || { warn "跳过缺失驱动: ${src}"; continue; }
    dst="${DRIVER_DEST[$src]}"
    mkdir -p "$(dirname "$dst")"
    cp "$p" "$dst"
    info "  ${src} -> ${dst}"
done

# DT binding 文档
if [ -f "${PROJECT_ROOT}/kernel/drivers/realtek,rtd1295-irq-mux.yaml" ]; then
    mkdir -p Documentation/devicetree/bindings/interrupt-controller
    cp "${PROJECT_ROOT}/kernel/drivers/realtek,rtd1295-irq-mux.yaml" \
       Documentation/devicetree/bindings/interrupt-controller/
fi

# ---------------------------------------------------------------- 2. 打补丁
# 补丁必须按文件名顺序应用：后面的补丁会把前面插入的块当作 context
# （例如 0014 的 eMMC Kconfig 条目紧跟在 0007 插入的 SD 条目之后）。
#
# 不用 fuzzy(-F) 匹配：Kconfig/Makefile 相邻内容相似，fuzz 会把 hunk 落到
# 错误位置，产生"看起来应用成功、实际内容错乱"的结果。精确匹配在干净的
# 6.18.66 树上可以全部通过（已逐项验证）。
apply_patch() {
    local p="$1"
    if patch -p1 --forward --batch --dry-run < "$p" >/dev/null 2>&1; then
        patch -p1 --forward --batch < "$p" >/dev/null
        return 0
    fi
    if patch -p1 --reverse --batch --dry-run < "$p" >/dev/null 2>&1; then
        return 2          # 已应用
    fi
    return 1
}

PATCH_FAIL=0
for p in "${PROJECT_ROOT}"/kernel/patches/linux-mainline/*.patch \
         "${PROJECT_ROOT}"/kernel/patches/sy100/*.patch; do
    [ -f "$p" ] || continue
    name="$(basename "$p")"
    apply_patch "$p"
    case $? in
        0) info "  应用 ${name}" ;;
        2) info "  已应用，跳过 ${name}" ;;
        *) warn "  ✗ 补丁失败: ${name}"; PATCH_FAIL=1 ;;
    esac
done
[ "$PATCH_FAIL" -eq 0 ] || fatal "有补丁未能应用（内核树可能不干净：git -C \"$KERNEL_SRC\" checkout -- .）"

# ---------------------------------------------------------------- 3. 板级 DTS
DTS_SRC="${PROJECT_ROOT}/dts/mainline/${BOARD_DTS}"
[ -f "$DTS_SRC" ] || fatal "找不到板级 DTS: ${DTS_SRC}"
cp "$DTS_SRC" "arch/arm64/boot/dts/realtek/${BOARD_DTS}"
info "拷贝板级 DTS: ${BOARD_DTS}"

# 在 dts Makefile 里登记（幂等）
DTS_BASE="${BOARD_DTS%.dts}"
if ! grep -q "rtd1296-${DTS_BASE}.dtb" arch/arm64/boot/dts/realtek/Makefile 2>/dev/null; then
    echo "dtb-\$(CONFIG_ARCH_REALTEK) += ${DTS_BASE}.dtb" \
        >> arch/arm64/boot/dts/realtek/Makefile
    info "Makefile 登记 ${DTS_BASE}.dtb"
fi

# ---------------------------------------------------------------- 4. 配置
STAMP=".sy100-fragments"
FRAGMENT="${PROJECT_ROOT}/kernel/sy100.config"
[ -f "$FRAGMENT" ] || fatal "缺少配置片段: ${FRAGMENT}"

regen=0
[ -f .config ] || regen=1
[ "$(cat "$STAMP" 2>/dev/null || true)" != "$FRAGMENT" ] && regen=1
[ "$FRAGMENT" -nt .config ] && regen=1

if [ "$regen" = 1 ]; then
    info "生成配置: defconfig + sy100.config"
    make defconfig
    ./scripts/kconfig/merge_config.sh -m -O . .config "$FRAGMENT"
    make olddefconfig
    echo "$FRAGMENT" > "$STAMP"
else
    info "配置未变，复用 .config（删除 .config 可强制重生成）"
fi

# 关键选项自检：这些是能启动的最低要求，缺任何一个都说明片段没合并上
info "配置自检"
MISSING=0
for opt in ARCH_REALTEK REALTEK_RTD129X_IRQ_MUX COMMON_CLK_RTD129X_CRT \
           COMMON_CLK_RTD129X_SCPU RTD129X_SB2_SYNC RTD129X_THERMAL \
           MMC_SDMMC_RTD129X MMC_RTD129X_EMMC R8169SOC \
           SATA_AHCI_PLATFORM PHY_RTK_RTD_SATAPHY; do
    if grep -qE "^CONFIG_${opt}=(y|m)$" .config; then
        info "  ✓ ${opt}"
    else
        warn "  ✗ ${opt} 未启用"
        MISSING=1
    fi
done
[ "$MISSING" -eq 0 ] || warn "有选项未启用，请检查 kernel/sy100.config 与对应 Kconfig 补丁"

# ---------------------------------------------------------------- 5. 编译
info "编译: ${TARGETS}  (jobs=${JOBS})"
# shellcheck disable=SC2086
make -j"$JOBS" $TARGETS

echo
info "构建完成"
ls -l arch/arm64/boot/Image 2>/dev/null || true
ls -l "arch/arm64/boot/dts/realtek/${DTS_BASE}.dtb" 2>/dev/null || true
