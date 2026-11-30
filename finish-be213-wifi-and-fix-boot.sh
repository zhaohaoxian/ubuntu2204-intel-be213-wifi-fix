#!/usr/bin/env bash
# 一键完成 Intel Wi-Fi 7 BE213 + Xe 固件安装、立即重载 Wi-Fi 并永久修复 Linux 7.3.6 启动黑屏

set -Eeuo pipefail

KVER="7.3.6"
WORK_DIR="${HOME}/kernel-build"
FW_DIR="${WORK_DIR}/linux-firmware"

info() {
  printf '\033[1;34m[INFO]\033[0m %s\n' "$*"
}

warn() {
  printf '\033[1;33m[WARN]\033[0m %s\n' "$*"
}

err() {
  printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2
}

on_error() {
  local exit_code=$?
  local line_no=$1
  err "脚本在第 ${line_no} 行执行失败（退出码: ${exit_code}）。"
  exit "${exit_code}"
}

trap 'on_error $LINENO' ERR

if [[ "${EUID}" -eq 0 ]]; then
  err "请勿直接使用 root / sudo 运行本脚本！请使用普通用户执行: bash $0"
  exit 1
fi

info "正在校验 sudo 权限（需要输入一次当前用户密码）..."
sudo -v

# 步骤 1：清理不兼容的旧版 backport-iwlwifi-dkms
info "步骤 1/5: 检查并清理冲突的 backport-iwlwifi-dkms..."
if dpkg -s backport-iwlwifi-dkms >/dev/null 2>&1; then
  sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y backport-iwlwifi-dkms
else
  info "未安装 backport-iwlwifi-dkms，跳过。"
fi

# 步骤 2：拉取最新的 Intel Wi-Fi 与 Xe 核显固件（稀疏克隆，仅下载几十 MB）
info "步骤 2/5: 拉取最新的 Intel Wi-Fi 与 Xe 核显固件..."
if ! command -v git >/dev/null 2>&1; then
  err "未找到 git 命令，请先确保联网并执行: sudo apt-get update && sudo apt-get install -y git"
  exit 1
fi

mkdir -p "${WORK_DIR}"
if [[ -d "${FW_DIR}/.git" && -d "${FW_DIR}/intel/iwlwifi" && -d "${FW_DIR}/xe" ]]; then
  info "检测到已有稀疏固件仓库 ${FW_DIR}，尝试拉取最新提交..."
  git -C "${FW_DIR}" pull --ff-only || warn "固件仓库更新失败，将使用本地已有的固件继续。"
else
  rm -rf "${FW_DIR}"
  git clone --depth 1 --filter=blob:none --sparse --progress \
    https://gitlab.com/kernel-firmware/linux-firmware.git "${FW_DIR}"
  git -C "${FW_DIR}" sparse-checkout set intel/iwlwifi xe
fi

# 步骤 3：复制固件到系统 /lib/firmware 目录
info "步骤 3/5: 安装 BE213 无线网卡与 Xe 核显固件到 /lib/firmware..."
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
  warn "未在 /lib/firmware/ 检测到 iwlwifi-sc-a0-wh-b0-* 文件，请检查仓库克隆是否完整。"
fi

# 步骤 4：立即重载无线网卡驱动（无需重启即可查看 Wi-Fi）
info "步骤 4/5: 重新加载 iwlwifi 无线网卡驱动..."
sudo modprobe -r iwlmld iwlmvm iwlwifi 2>/dev/null || true
sleep 1
sudo modprobe iwlwifi
sleep 2

info "最近 iwlwifi 内核日志:"
sudo dmesg | grep -i iwlwifi | tail -n 15 || true
info "当前网络接口列表:"
ip -brief link || true

# 步骤 5：永久写入 nomodeset（去掉 quiet splash 防止黑屏）并更新 initramfs 与 GRUB
info "步骤 5/5: 写入 nomodeset 启动参数并刷新 initramfs / GRUB..."
if [[ ! -f /etc/default/grub.bak-be213 ]]; then
  sudo cp /etc/default/grub /etc/default/grub.bak-be213
  info "已备份原 GRUB 配置到 /etc/default/grub.bak-be213"
fi

if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
  sudo sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="nomodeset"/' /etc/default/grub
  info "已将 GRUB_CMDLINE_LINUX_DEFAULT 设为 \"nomodeset\"（已去掉 quiet splash 防止开机动画黑屏）。"
else
  echo 'GRUB_CMDLINE_LINUX_DEFAULT="nomodeset"' | sudo tee -a /etc/default/grub >/dev/null
  info "已添加 GRUB_CMDLINE_LINUX_DEFAULT=\"nomodeset\""
fi

TARGET_KVER="${KVER}"
if [[ ! -d "/lib/modules/${TARGET_KVER}" ]]; then
  TARGET_KVER="$(uname -r)"
  warn "未找到 /lib/modules/${KVER}，将刷新当前内核 ${TARGET_KVER} 的 initramfs。"
fi

sudo update-initramfs -u -k "${TARGET_KVER}"
sudo update-grub

info "校验 /boot/grub/grub.cfg 中的 ${TARGET_KVER} 启动参数:"
grep "vmlinuz-${TARGET_KVER}" /boot/grub/grub.cfg || true

cat <<EOF

============================================================
全部修复与固件安装已完成！
============================================================
1. 如果右上角已经出现 Wi-Fi 图标，现在就可以直接连接测试。
2. 已将 nomodeset 永久写入 GRUB，下次开机不会再黑屏，无需手动按 e。
3. 建议重启一次电脑验证正常开机进桌面和 Wi-Fi 自动连接。
============================================================
EOF

if [[ -t 0 || -r /dev/tty ]]; then
  read -r -p "是否立即重启电脑进行验证？[y/N]: " reply </dev/tty || reply="n"
  if [[ "${reply}" =~ ^[Yy]$ ]]; then
    info "正在重启..."
    sudo reboot
  else
    info "已跳过自动重启。可随时手动执行 sudo reboot。"
  fi
fi
