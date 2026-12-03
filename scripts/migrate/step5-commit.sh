#!/bin/bash
# 阶段 7 步骤 5（真盘，重启前部分）：提交新系统为唯一引导，删除旧 vda2。
# 前提：已用步骤 4 从 vda2 系统一次性切换到 vda1 的 32GiB 过渡分区（新系统运行中）。
# 本脚本：grub-install 重建 MBR、初始化 grubenv 裸块、grub-mkconfig、两次 qemu 验收、
# 删 vda2 分区条目并写单分区表把 vda1 扩到盘尾。不自动重启；重启后运行 step5-finish.sh
# 做 btrfs resize（在线 partx 在根挂载时更新分区大小会失败，resize 必须放到重启后）。
# 用法：sudo bash step5-commit.sh
set -euo pipefail
step() { echo; echo "===== $* ====="; }
fail() { echo "FAIL: $*"; exit 1; }
# qemu 一律 -machine q35 -vga none：平台 DMI 是 Q35，且域里没有显卡，验收必须模拟无 VGA。
# 验收前必须 btrfs filesystem sync：qemu 直接读块设备，btrfs 未提交时读到的是磁盘上的旧
# 数据（真盘第一次验收就这样读到了迁移过来的旧 grub.cfg，默认条目还指向 vda2）。
qcow_run() {
  local log=$1
  btrfs filesystem sync /
  timeout 90 qemu-system-x86_64 -enable-kvm -m 2G -cpu host -smp 4 \
    -machine q35 -vga none \
    -drive file=/dev/vda,if=virtio,format=raw,readonly=on -nic none -nographic > "$log" 2>&1 || true
}

step "0. 前置检查：新系统运行在 vda1 过渡分区"
# btrfs 子卷挂载时 findmnt 的 SOURCE 是 /dev/vda1[/@]，要去掉子卷后缀再比
ROOT_SRC=$(findmnt -n -o SOURCE -T /)
[ "${ROOT_SRC%%\[*}" = "/dev/vda1" ] || fail "当前根不在 vda1（实际 $ROOT_SRC）"
[ "$(findmnt -n -o FSTYPE /)" = "btrfs" ] || fail "根不是 btrfs"
CUR_UUID=$(findmnt -n -o UUID -T /)
echo "当前根 UUID=$CUR_UUID"
sfdisk -d /dev/vda

step "1. grub-install 重建 MBR（prefix 指向 vda1）并初始化 grubenv"
grub-install --target=i386-pc /dev/vda
grub-editenv create
grub-mkconfig -o /boot/grub/grub.cfg
grep -q "terminal_output serial" /boot/grub/grub.cfg || fail "grub.cfg 缺少 serial 终端（无 VGA 会卡死）"
grep -q "$CUR_UUID" /boot/grub/grub.cfg || fail "grub.cfg 缺少当前根 UUID"
dd if=/dev/vda1 bs=512 skip=512 count=1 status=none | head -c 30 | grep -q "GRUB Environment Block" \
  && echo "vda1 环境块已初始化" || fail "vda1 环境块未初始化"

step "2. qemu 验收（双分区布局）：新 MBR 引导新系统"
qcow_run /tmp/step5-boot1.log
grep -qa "Kernel command line:.*$CUR_UUID" /tmp/step5-boot1.log || fail "验收 1 cmdline 不对"
grep -qa "login:" /tmp/step5-boot1.log || fail "验收 1 没有到 login"
echo "验收 1 通过"

step "3. 删 vda2，写单分区表把 vda1 扩到盘尾"
sfdisk --no-reread --delete /dev/vda 2
printf 'label: dos\nstart=2048, type=83, bootable\n' | sfdisk --no-reread /dev/vda
partx -u /dev/vda || true
sfdisk -d /dev/vda
echo "注意：根分区挂着时 partx 在线更新会失败，这是预期；resize 放到重启后做"

step "4. qemu 验收（单分区布局，文件系统尚未 resize）"
qcow_run /tmp/step5-boot2.log
grep -qa "Kernel command line:.*$CUR_UUID" /tmp/step5-boot2.log || fail "验收 2 cmdline 不对"
grep -qa "login:" /tmp/step5-boot2.log || fail "验收 2 没有到 login"
echo "验收 2 通过"

step "完成，确认后重启"
echo "重启命令：sudo reboot"
echo "重启后执行：sudo bash step5-finish.sh"
