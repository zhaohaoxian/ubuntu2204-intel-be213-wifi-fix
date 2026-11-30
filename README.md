# Ubuntu 22.04 启用 Intel Wi-Fi 7 BE213 无线网卡（含 Panther Lake + RTX 5060 踩坑全记录）

在较新的 Intel 平台笔记本（如搭载 Intel Core Ultra / Panther Lake 核显与 RTX 50 系列独显）上安装 **Ubuntu 22.04 LTS** 后，常会遇到 **没有 Wi-Fi、内置有线网卡不可用、强行升级新内核后启动黑屏** 等问题。

本仓库记录了从零定位到彻底解决这一整套问题的完整过程，并提供开箱即用的一键自动化脚本。

---

## 一、背景与硬件环境

- **操作系统**：Ubuntu 22.04 LTS（与 Windows 双系统共存，因 ROS 2 Humble / CUDA 等环境需求必须使用 22.04）
- **无线网卡**：`Intel(R) Wi-Fi 7 BE213 160MHz`（PCI ID：`8086:E340`）
- **内置有线网卡**：`Intel(R) Ethernet Connection (25) I219-V`（PCI ID：`8086:57B4`）
- **双显卡配置**：
  - 核显：`Intel Panther Lake Graphics`（PCI ID：`8086:B0A0`，使用 `xe` 驱动）
  - 独显：`NVIDIA GeForce RTX 5060 Laptop GPU`（PCI ID：`10DE:2D59`）

### 根本原因

1. **Ubuntu 22.04 内核与软件源过老**：22.04 默认内核为 `5.15`，官方最高 HWE 内核仅到 `6.8`；而 Intel Wi-Fi 7 BE213（`8086:E340`）需要 **Linux 7.1+ 内核**中的 `iwlwifi` / `iwlmld` 驱动架构以及配套的新版微码固件（`iwlwifi-sc-a0-wh-b0-c102 ~ c107.ucode`）。
2. **Mainline `.deb` 与 DKMS 均不可用**：
   - 直接下载 Ubuntu Mainline PPA 的 7.x `.deb` 内核包会因为 Ubuntu 22.04 的 `libc6`（2.35）版本过低而报依赖冲突。
   - 22.04 软件源里的 `backport-iwlwifi-dkms` 不支持 BE213，且在 7.x 内核下会编译失败。
3. **有效方案**：在 Ubuntu 22.04 **本机从源码编译并打包安装 Linux 7.3.6 稳定版内核**（自动链接本机 `libc6`），同时从上游拉取最新的 `linux-firmware` 固件，并针对新核显/独显配置正确的启动参数。

---

## 二、完整踩坑记录与解决方案汇总

按实际排查与解决顺序整理如下：

### 坑 1：刚装完 Ubuntu 22.04 既无 Wi-Fi 也无内置有线网，无法联网装依赖
- **现象**：无线网卡 `BE213` 与有线网卡 `I219-V (25)` 在旧内核下均无法驱动。
- **解决**：先通过 **手机 USB 共享网络** 或 **免驱 USB 有线网卡（如 ASIX AX88772C）** 给 Ubuntu 22.04 临时联网；待升级到 Linux `7.3.6` 内核后，内置 `I219-V (25)` 也会直接由 `e1000e` 驱动自动点亮。

### 坑 2：`make bindeb-pkg` 打包内核报错 `Unmet build dependencies: libdw-dev:native`
- **现象**：仅安装常规内核编译依赖后，执行 `make -j$(nproc) bindeb-pkg` 时 `dpkg-checkbuilddeps` 立即报错中止，未生成任何 `.deb` 包。
- **解决**：补齐打包工具所需依赖 `libdw-dev`、`gawk`、`pkg-config`：
  ```bash
  sudo apt install -y libdw-dev gawk pkg-config
  ```

### 坑 3：直接复用 Ubuntu `.config` 编译失败或占用几十 GB 硬盘空间
- **现象**：Ubuntu 原生内核配置开启了 Canonical 签名密钥路径与 DWARF/BTF 调试信息，在非官方构建树下会报错并生成极庞大的 `-dbg` 调试包。
- **解决**：用 `scripts/config` 关闭 `SYSTEM_TRUSTED_KEYS`、`SYSTEM_REVOCATION_KEYS`、`DEBUG_INFO_BTF`、`DEBUG_INFO_DWARF*`，开启 `DEBUG_INFO_NONE`，并显式启用 `IWLWIFI`、`IWLMVM`、`IWLMLD`、`E1000E`、`BT_INTEL_PCIE` 模块，安装时跳过 `-dbg` 调试包。

### 坑 4：安装 `7.3.6` 内核时 `backport-iwlwifi-dkms` 报错干扰
- **现象**：`dpkg -i` 安装新内核或执行 `update-initramfs` 时提示 `/var/lib/dkms/backport-iwlwifi/.../make.log` 构建失败。
- **解决**：7.3.6 已原生包含最新 `iwlwifi` 与 `iwlmld`，直接彻底清理冲突的旧 DKMS 包：
  ```bash
  sudo apt purge -y backport-iwlwifi-dkms
  ```

### 坑 5：`git clone git.kernel.org/.../linux-firmware.git` 卡死不动
- **现象**：完整 `linux-firmware` 仓库接近 1 GB，国内直连 `git.kernel.org` 极慢，且重定向日志时看不到进度条。
- **解决**：改用官方 GitLab 仓库的 **稀疏克隆（Sparse Checkout）**，只拉取所需的 `intel/iwlwifi` 和 `xe` 目录（仅几十 MB，带 `--progress` 实时进度条）：
  ```bash
  git clone --depth 1 --filter=blob:none --sparse --progress \
    https://gitlab.com/kernel-firmware/linux-firmware.git ~/kernel-build/linux-firmware
  git -C ~/kernel-build/linux-firmware sparse-checkout set intel/iwlwifi xe
  ```

### 坑 6：`dmesg` 报 `Direct firmware load for iwlwifi-sc-a0-wh-b0-c102~c107.ucode failed with error -2`
- **现象**：7.3.6 内核已经识别出 `Intel(R) Wi-Fi 7 BE213 160MHz`，但提示 `no suitable firmware found`。
- **解决**：将拉取的固件同时拷贝至 `/lib/firmware/intel/iwlwifi/` 与 `/lib/firmware/`，重建 `initramfs` 并重载 `iwlwifi` 模块：
  ```bash
  sudo mkdir -p /lib/firmware/intel/iwlwifi
  sudo cp -a ~/kernel-build/linux-firmware/intel/iwlwifi/* /lib/firmware/intel/iwlwifi/
  sudo cp -a ~/kernel-build/linux-firmware/intel/iwlwifi/iwlwifi-* /lib/firmware/
  sudo modprobe -r iwlmld iwlmvm iwlwifi 2>/dev/null || true
  sudo modprobe iwlwifi
  ```

### 坑 7：重启进入 Linux 7.3.6 黑屏（即使加了 `quiet splash nomodeset` 仍可能黑屏）
- **现象**：选择 `7.3.6` 内核启动后屏幕全黑；在 GRUB 手动按 `e` 删除 `quiet splash` 并改为 `nomodeset` 后可正常亮屏进桌面。
- **原因**：Panther Lake 核显（`8086:B0A0`，`xe` 驱动）与 RTX 5060 独显（`10DE:2D59`）与 Ubuntu 22.04 较老的用户态图形栈（Mesa / Plymouth 开机动画）配合时，启用 KMS 或 `quiet splash` 会在图形初始化阶段卡死黑屏。
- **解决**：补充 `/lib/firmware/xe/` 固件后，将 `/etc/default/grub` 中的 `GRUB_CMDLINE_LINUX_DEFAULT` 设为仅 `"nomodeset"`（去掉 `quiet splash`），并刷新 GRUB：
  ```bash
  sudo cp /etc/default/grub /etc/default/grub.bak-be213
  sudo sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="nomodeset"/' /etc/default/grub
  sudo update-initramfs -u -k 7.3.6
  sudo update-grub
  ```

### 坑 8：BIOS Secure Boot 与 Windows 快速启动注意事项
- **Secure Boot**：自编译内核没有微软/Canonical 签名，需在 BIOS 中关闭 **Secure Boot**（`Disabled`），否则会报 `bad shim signature` 无法引导。
- **Windows 快速启动**：双系统建议关闭 Windows 的“启用快速启动”，防止关机后网卡处于被 Windows 锁定的状态。
- **安全兜底**：全过程保留 Ubuntu 22.04 原有 `6.8` 内核；若新内核异常，可在开机 GRUB 菜单选择 **`Advanced options for Ubuntu`** 无损切回旧内核。

---

## 三、自动化脚本说明

本仓库提供两个可直接使用的 Bash 脚本（均为 UTF-8 无 BOM + LF 换行）：

### 1. 从零到完成一键脚本：[`install-be213-wifi.sh`](./install-be213-wifi.sh)
适合全新安装的 Ubuntu 22.04：
- 自动校验普通用户权限、后台保活 `sudo`、检测 Secure Boot 状态与磁盘剩余空间（`< 18 GB` 提示）。
- 自动安装编译及打包依赖（已补齐 `libdw-dev` / `gawk` / `pkg-config`）。
- 自动下载、配置并编译安装 Linux `7.3.6` `.deb` 内核包（跳过 `-dbg` 包，支持断点续跑；加 `--rebuild` 可强制重编）。
- 自动清理冲突的 `backport-iwlwifi-dkms`。
- 通过 GitLab 稀疏克隆快速拉取最新 `intel/iwlwifi` 与 `xe` 固件，立即重载 `iwlwifi`，刷新 `initramfs` 与 GRUB，并可交互选择写入 `nomodeset` 防黑屏。

使用方式（**普通用户运行，勿加 `sudo`**）：
```bash
bash install-be213-wifi.sh
```

### 2. 收尾与黑屏修复脚本：[`finish-be213-wifi-and-fix-boot.sh`](./finish-be213-wifi-and-fix-boot.sh)
适合已经编译装好 `7.3.6` 内核、只需要补齐固件并永久解决黑屏的场景：
- 清理 `backport-iwlwifi-dkms`。
- 稀疏拉取并安装 `intel/iwlwifi` 与 `xe` 固件，立刻重载 `iwlwifi`。
- 备份并更新 `/etc/default/grub` 为 `GRUB_CMDLINE_LINUX_DEFAULT="nomodeset"`，刷新 `initramfs` 与 GRUB。

使用方式：
```bash
bash finish-be213-wifi-and-fix-boot.sh
```

---

## 四、验证命令与后续图形加速说明

重启进入系统后，可通过以下命令确认内核与网卡状态：

```bash
uname -r                                  # 应显示 7.3.6
lspci -nnk | grep -iA3 -E "vga|3d|net"    # 8086:e340 下应使用 iwlwifi，8086:57b4 使用 e1000e
sudo dmesg | grep -i iwlwifi | tail -n 20 # 确认固件加载成功，无 error -2
rfkill list                               # 确认无线未被软/硬屏蔽
```

> **后续如需显卡硬件加速 / 外接显示器 / 亮度调节 / CUDA**：
> `nomodeset` 会临时禁用内核级显示模式设置（仅使用基础帧缓冲输出画面）。在 Wi-Fi 稳定可用后，可再安装适配 Linux 7.3 与 RTX 5060 的新版 **NVIDIA Open Kernel Module 驱动**，或通过 PPA 升级 Mesa 配合 `/lib/firmware/xe/` 固件后，将 `nomodeset` 从 `/etc/default/grub` 中移除并执行 `sudo update-grub`。
