#!/usr/bin/env bash
# Ubuntu 22.04 自动编译安装 Linux 7.3.6 内核并更新 Intel Wi-Fi 7 BE213 (8086:E340) 固件脚本

set -Eeuo pipefail

KVER="7.3.6"
KMAJOR="v7.x"
WORK_DIR="${HOME}/kernel-build"
SRC_DIR="${WORK_DIR}/linux-${KVER}"
TARBALL="${WORK_DIR}/linux-${KVER}.tar.xz"
FW_DIR="${WORK_DIR}/linux-firmware"
LOG_FILE="${WORK_DIR}/install-be213-wifi.log"
REBUILD=0
SUDO_KEEPALIVE_PID=""

info() {
  printf '\033[1;34m[INFO]\033[0m %s\n' "$*"
}

warn() {
  printf '\033[1;33m[WARN]\033[0m %s\n' "$*"
}

err() {
  printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2
}

usage() {
  cat <<EOF
用法: bash $0 [--rebuild]

选项:
  --rebuild   忽略已编译好的 .deb 包，强制重新编译内核
  -h, --help  显示本帮助信息
EOF
}

for arg in "$@"; do
  case "$arg" in
    --rebuild)
      REBUILD=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      err "未知参数: $arg"
      usage
      exit 1
      ;;
  esac
done

cleanup() {
  if [[ -n "${SUDO_KEEPALIVE_PID}" ]]; then
    kill "${SUDO_KEEPALIVE_PID}" 2>/dev/null || true
  fi
}

on_error() {
  local exit_code=$?
  local line_no=$1
  err "脚本在第 ${line_no} 行执行失败（退出码: ${exit_code}）。"
  err "完整日志请查看: ${LOG_FILE}"
  exit "${exit_code}"
}

trap cleanup EXIT
trap 'on_error $LINENO' ERR

# 1. 基础环境与权限检查
if [[ "${EUID}" -eq 0 ]]; then
  err "请勿直接使用 root / sudo 运行本脚本！请使用普通用户执行: bash $0"
  exit 1
fi

mkdir -p "${WORK_DIR}"
exec > >(tee -a "${LOG_FILE}") 2>&1

info "日志文件: ${LOG_FILE}"
info "正在校验 sudo 权限（需要输入一次当前用户密码）..."
sudo -v

# 保持 sudo 凭据在漫长的内核编译期间不超时失效
(
  while true; do
    sudo -n true 2>/dev/null || exit 0
    sleep 50
    kill -0 "$$" 2>/dev/null || exit 0
  done
) &
SUDO_KEEPALIVE_PID=$!

# 检查 Secure Boot 状态
if command -v mokutil >/dev/null 2>&1; then
  sb_state="$(mokutil --sb-state 2>/dev/null || true)"
  if echo "${sb_state}" | grep -qi "enabled"; then
    warn "检测到 BIOS Secure Boot 当前处于开启状态！"
    warn "自编译内核未签名，若不关闭 Secure Boot，重启后可能无法引导 ${KVER} 内核。"
    warn "请务必在重启后进入 BIOS 将 Secure Boot 设为 Disabled。"
  else
    info "Secure Boot 状态检查: ${sb_state:-未开启或不支持}"
  fi
fi

# 检查已有非调试 .deb 包的函数
find_kernel_debs() {
  local img_deb hdr_deb
  img_deb="$(find "${WORK_DIR}" -maxdepth 1 -type f -name "linux-image-${KVER}_*.deb" ! -name "*-dbg_*.deb" | sort | head -n 1 || true)"
  hdr_deb="$(find "${WORK_DIR}" -maxdepth 1 -type f -name "linux-headers-${KVER}_*.deb" ! -name "*-dbg_*.deb" | sort | head -n 1 || true)"
  if [[ -n "${img_deb}" && -n "${hdr_deb}" ]]; then
    printf '%s\n%s\n' "${img_deb}" "${hdr_deb}"
    return 0
  fi
  return 1
}

# 检查磁盘可用空间（若尚未生成 .deb 包且可用空间不足 18GB 则终止）
avail_gb="$(df -BG --output=avail "${HOME}" | tail -n 1 | tr -dc '0-9')"
if [[ "${REBUILD}" -eq 1 ]] || ! find_kernel_debs >/dev/null 2>&1; then
  if [[ -n "${avail_gb}" && "${avail_gb}" -lt 18 ]]; then
    err "${HOME} 所在分区剩余空间仅 ${avail_gb} GB，编译内核建议至少预留 18~20 GB。请清理空间后重试。"
    exit 1
  fi
fi
info "${HOME} 可用空间: ${avail_gb:-未知} GB"

# 2. 步骤 1：安装编译工具与打包依赖
info "步骤 1/5: 更新软件源并安装内核编译与打包依赖..."
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
  build-essential libncurses-dev libssl-dev libelf-dev libdw-dev \
  bison flex bc git debhelper dpkg-dev rsync kmod cpio zstd \
  wget xz-utils gawk pkg-config ca-certificates

# 3. 步骤 2：下载并解压内核源码
info "步骤 2/5: 准备 Linux ${KVER} 内核源码..."
cd "${WORK_DIR}"
if [[ -f "${SRC_DIR}/Makefile" ]]; then
  info "检测到已解压的源码目录 ${SRC_DIR}，跳过下载和解压。"
else
  if [[ ! -f "${TARBALL}" ]]; then
    info "正在下载 linux-${KVER}.tar.xz..."
    wget -c "https://cdn.kernel.org/pub/linux/kernel/${KMAJOR}/linux-${KVER}.tar.xz" -O "${TARBALL}"
  else
    info "检测到已有源码压缩包 ${TARBALL}，尝试断点续传校验..."
    wget -c "https://cdn.kernel.org/pub/linux/kernel/${KMAJOR}/linux-${KVER}.tar.xz" -O "${TARBALL}" || true
  fi
  info "正在解压 ${TARBALL}..."
  tar -xf "${TARBALL}" -C "${WORK_DIR}"
fi

# 4. 步骤 3：配置内核
info "步骤 3/5: 生成并调整 Linux ${KVER} 内核配置..."
cd "${SRC_DIR}"
if [[ ! -f ".config" ]]; then
  if [[ -f "/boot/config-$(uname -r)" ]]; then
    cp "/boot/config-$(uname -r)" .config
  else
    warn "未找到 /boot/config-$(uname -r)，将使用 defconfig 作为基础配置。"
    make defconfig
  fi
  make olddefconfig
else
  info "检测到已有 .config，直接应用必需配置项。"
fi

scripts/config --disable SYSTEM_TRUSTED_KEYS
scripts/config --disable SYSTEM_REVOCATION_KEYS
scripts/config --disable DEBUG_INFO_BTF
scripts/config --disable DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT
scripts/config --disable DEBUG_INFO_DWARF4
scripts/config --disable DEBUG_INFO_DWARF5
scripts/config --enable DEBUG_INFO_NONE

scripts/config --module IWLWIFI
scripts/config --module IWLMVM
scripts/config --module IWLMLD
scripts/config --module E1000E
scripts/config --module BT_INTEL_PCIE

make olddefconfig

# 5. 步骤 4：编译打包并安装 .deb
info "步骤 4/5: 编译并安装 Linux ${KVER} 内核包..."
existing_debs=()
if [[ "${REBUILD}" -eq 0 ]] && find_kernel_debs >/dev/null 2>&1; then
  mapfile -t existing_debs < <(find_kernel_debs)
  info "检测到已编译好的 .deb 包，跳过编译（如需强制重编请加 --rebuild）。"
else
  info "开始编译（使用 $(nproc) 线程），通常需要 10~30 分钟，请耐心等待..."
  make -j"$(nproc)" bindeb-pkg
  mapfile -t existing_debs < <(find_kernel_debs)
fi

if [[ "${#existing_debs[@]}" -lt 2 ]]; then
  err "未找到完整的 linux-image / linux-headers .deb 包，请检查编译输出。"
  exit 1
fi

if dpkg -s backport-iwlwifi-dkms >/dev/null 2>&1; then
  info "检测到冲突的 backport-iwlwifi-dkms 包，正在清理..."
  sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y backport-iwlwifi-dkms
fi

pkg_installed() {
  local pkg_name="$1"
  local status
  status="$(dpkg-query -W -f='${Status}' "${pkg_name}" 2>/dev/null || true)"
  [[ "${status}" == "install ok installed" ]]
}

if [[ "${REBUILD}" -eq 0 ]] && pkg_installed "linux-image-${KVER}" && pkg_installed "linux-headers-${KVER}"; then
  info "检测到 linux-image-${KVER} 与 linux-headers-${KVER} 已安装，跳过 dpkg -i（如需重编请加 --rebuild）。"
else
  info "即将安装以下内核包（已自动跳过 -dbg 调试包）:"
  printf '  %s\n' "${existing_debs[@]}"
  sudo dpkg -i "${existing_debs[@]}"
fi

# 6. 步骤 5：更新最新 linux-firmware 固件并刷新启动项
info "步骤 5/5: 拉取最新 linux-firmware 并更新 Intel Wi-Fi / 蓝牙 / Xe 核显固件..."
cd "${WORK_DIR}"
if [[ -d "${FW_DIR}/.git" && -d "${FW_DIR}/intel/iwlwifi" && -d "${FW_DIR}/xe" ]]; then
  info "检测到已有 linux-firmware 稀疏仓库，尝试拉取最新提交..."
  git -C "${FW_DIR}" pull --ff-only || warn "固件仓库更新失败，将使用本地已有的 linux-firmware。"
else
  rm -rf "${FW_DIR}"
  info "正在通过 GitLab 稀疏克隆仅拉取 Intel Wi-Fi 与 Xe 固件（速度更快且显示进度）..."
  git clone --depth 1 --filter=blob:none --sparse --progress \
    https://gitlab.com/kernel-firmware/linux-firmware.git "${FW_DIR}"
  git -C "${FW_DIR}" sparse-checkout set intel/iwlwifi xe
fi

sudo mkdir -p /lib/firmware/intel/iwlwifi /lib/firmware/xe
if compgen -G "${FW_DIR}/intel/iwlwifi/*" >/dev/null; then
  sudo cp -a "${FW_DIR}/intel/iwlwifi/"* /lib/firmware/intel/iwlwifi/
fi
if compgen -G "${FW_DIR}/intel/iwlwifi/iwlwifi-*" >/dev/null; then
  sudo cp -a "${FW_DIR}/intel/iwlwifi/iwlwifi-"* /lib/firmware/
fi
if compgen -G "${FW_DIR}/iwlwifi-*" >/dev/null; then
  sudo cp -a "${FW_DIR}/iwlwifi-"* /lib/firmware/
fi
if compgen -G "${FW_DIR}/intel/ibt-*" >/dev/null; then
  sudo cp -a "${FW_DIR}/intel/ibt-"* /lib/firmware/intel/
fi
if compgen -G "${FW_DIR}/xe/*" >/dev/null; then
  sudo cp -a "${FW_DIR}/xe/"* /lib/firmware/xe/
fi

if compgen -G "/lib/firmware/iwlwifi-sc-a0-wh-b0-*" >/dev/null; then
  info "已确认 BE213 固件就位:"
  ls -lh /lib/firmware/iwlwifi-sc-a0-wh-b0-*
else
  warn "未在 /lib/firmware/ 检测到 iwlwifi-sc-a0-wh-b0-* 文件，请检查固件仓库。"
fi

info "尝试立即重载 iwlwifi 无线网卡驱动..."
sudo modprobe -r iwlmld iwlmvm iwlwifi 2>/dev/null || true
sleep 1
sudo modprobe iwlwifi || warn "当前运行内核可能尚未切换到 ${KVER}，重启进入 ${KVER} 后将自动加载。"

# 针对 Panther Lake 核显 / RTX 50 系列笔记本提供写入 nomodeset 防黑屏选项
if [[ -t 0 || -r /dev/tty ]]; then
  read -r -p "若机型为较新 Intel 核显或 RTX 50 系独显，建议写入 nomodeset 防止重启黑屏，是否写入？[Y/n]: " grub_reply </dev/tty || grub_reply="y"
  if [[ -z "${grub_reply}" || "${grub_reply}" =~ ^[Yy]$ ]]; then
    if [[ ! -f /etc/default/grub.bak-be213 ]]; then
      sudo cp /etc/default/grub /etc/default/grub.bak-be213
      info "已备份原 GRUB 配置到 /etc/default/grub.bak-be213"
    fi
    sudo sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="nomodeset"/' /etc/default/grub
    info "已将 GRUB_CMDLINE_LINUX_DEFAULT 设为 \"nomodeset\"（避免 quiet splash 在 nomodeset 下卡黑屏）。"
  fi
fi

info "更新 Linux ${KVER} 的 initramfs 与 GRUB 启动菜单..."
sudo update-initramfs -u -k "${KVER}"
sudo update-grub

cat <<EOF

============================================================
全部安装步骤已完成！
============================================================
1. 重启后系统应默认进入 Linux ${KVER} 内核。
   - 若 BIOS 开启了 Secure Boot，请先进入 BIOS 关闭它。
   - 若启动异常，可在 GRUB 菜单选择 "Advanced options for Ubuntu" 切回旧内核。
2. 重启进入桌面后，建议运行以下命令验证 Wi-Fi 状态:
   uname -r
   lspci -nnk | grep -iA3 net
   sudo dmesg | grep -i iwlwifi
   rfkill list
============================================================
EOF

if [[ -t 0 || -r /dev/tty ]]; then
  read -r -p "是否立即重启电脑使新内核与固件生效？[y/N]: " reply </dev/tty || reply="n"
  if [[ "${reply}" =~ ^[Yy]$ ]]; then
    info "正在重启..."
    sudo reboot
  else
    info "已跳过自动重启。请稍后手动执行 sudo reboot。"
  fi
fi
