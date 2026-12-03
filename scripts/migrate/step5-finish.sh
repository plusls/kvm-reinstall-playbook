#!/bin/bash
# 阶段 7 步骤 5（真盘，重启后部分）：btrfs resize 到整盘并做最终验证。
# 前提：已执行 step5-commit.sh 并重启，内核已扫描单分区表。
# 用法：sudo bash step5-finish.sh
set -euo pipefail
step() { echo; echo "===== $* ====="; }
fail() { echo "FAIL: $*"; exit 1; }

step "0. 前置检查：单分区布局"
sfdisk -d /dev/vda
sfdisk -d /dev/vda | grep -q "vda2" && fail "vda2 仍然存在"
# btrfs 子卷挂载时 findmnt 的 SOURCE 是 /dev/vda1[/@]，要去掉子卷后缀再比
ROOT_SRC=$(findmnt -n -o SOURCE -T /)
[ "${ROOT_SRC%%\[*}" = "/dev/vda1" ] || fail "当前根不在 vda1（实际 $ROOT_SRC）"
DEV_SECTORS=$(cat /sys/block/vda/vda1/size)
echo "vda1 扇区数=$DEV_SECTORS"
[ "$DEV_SECTORS" -gt 1000000000 ] || fail "vda1 还没有扩到整盘（内核没扫描到新分区表）"

step "1. btrfs resize 到整盘"
btrfs filesystem resize max /
btrfs filesystem show / | head -5
df -h /

step "完成：单分区 btrfs 已扩到 512GiB"
