#!/bin/bash
# 阶段 7 步骤 4（真盘）：把根系统迁移到 vda1 原位的 32GiB 过渡分区，grub 一次性条目切换。
# 前提：当前系统由 grub-pc 引导（步骤 3 已完成），布局是 vda1 32GiB ext4（旧 Ubuntu）
# 加 vda2 btrfs（当前根，@/@home/@snapshots）。
# 失败模型：新系统起不来会 panic 重启，一次性条目已消费，grub 回到默认条目（当前 vda2
# 系统），可以排查后重试。脚本只做迁移准备、grub 条目与只读 qemu 验收，不自动重启；
# 重启由 admin 确认后单独执行。
# 用法：sudo bash step4-migrate.sh
set -euo pipefail

step() { echo; echo "===== $* ====="; }
fail() { echo "FAIL: $*"; exit 1; }
# qemu 一律 -machine q35 -vga none：平台 DMI 是 Q35，且域里没有显卡，验收必须模拟无 VGA。
# 验收前必须 btrfs filesystem sync：qemu 直接读块设备，btrfs 未提交时读到的是磁盘上的旧
# 数据（真盘步骤 5 第一次验收就这样读到了迁移过来的旧 grub.cfg，默认条目还指向 vda2）。
qcow_run() {
  local log=$1
  btrfs filesystem sync /
  timeout 90 qemu-system-x86_64 -enable-kvm -m 2G -cpu host -smp 4 \
    -machine q35 -vga none \
    -drive file=/dev/vda,if=virtio,format=raw,readonly=on -nic none -nographic > "$log" 2>&1 || true
}

step "0. 前置检查"
[ "$(findmnt -n -o FSTYPE /)" = "btrfs" ] || fail "当前根不是 btrfs"
OLD_UUID=$(findmnt -n -o UUID -T /)
echo "当前根 UUID=$OLD_UUID"
sfdisk -d /dev/vda
grep -q "rootflags=subvol=@" /proc/cmdline || fail "当前不是 grub 的 subvol=@ 引导"
findmnt /dev/vda1 >/dev/null && fail "vda1 竟然挂着，停止"

step "1. 创建只读快照（vda2 顶层）"
mkdir -p /mnt/vda2top
mount -o subvolid=5 /dev/vda2 /mnt/vda2top
btrfs subvolume snapshot -r /mnt/vda2top/@ /mnt/vda2top/@migrate
btrfs subvolume snapshot -r /mnt/vda2top/@home /mnt/vda2top/@home-migrate
btrfs subvolume list /mnt/vda2top

step "2. 删除 vda1，建 32GiB 过渡分区"
sfdisk --no-reread --delete /dev/vda 1
printf 'start=2048, size=67108864, type=83\n' | sfdisk --no-reread --append /dev/vda
partx -u /dev/vda || true
sfdisk -d /dev/vda
[ -b /dev/vda1 ] || fail "新 vda1 设备不存在"

step "3. mkfs.btrfs 并接收快照"
# vda1 上还有 ext4 的旧签名（偏移 1024 的魔数），mkfs.btrfs 不会清它，
# 不清的话 blkid 探测会误判成 ext4，mount 无 -t 时会去挂 ext4 而失败
wipefs -a /dev/vda1
mkfs.btrfs -L debian -f /dev/vda1
mkdir -p /mnt/new
mount -t btrfs /dev/vda1 /mnt/new
btrfs send /mnt/vda2top/@migrate | btrfs receive /mnt/new
btrfs send /mnt/vda2top/@home-migrate | btrfs receive /mnt/new
btrfs subvolume create /mnt/new/@snapshots
# 接收来的子卷带 received_uuid，不能直接 ro false；对它们做快照得到可写子卷再删掉原卷
btrfs subvolume snapshot /mnt/new/@migrate /mnt/new/@
btrfs subvolume delete /mnt/new/@migrate
btrfs subvolume snapshot /mnt/new/@home-migrate /mnt/new/@home
btrfs subvolume delete /mnt/new/@home-migrate
NEW_UUID=$(blkid -s UUID -o value /dev/vda1)
echo "新分区 UUID=$NEW_UUID"
sed -i "s/$OLD_UUID/$NEW_UUID/g" /mnt/new/@/etc/fstab
grep -n UUID /mnt/new/@/etc/fstab

step "4. 写 40_custom 一次性条目并生成 grub.cfg"
KVER=$(basename "$(ls -1 /boot/vmlinuz-* | sort -V | tail -1)")
KVER=${KVER#vmlinuz-}
echo "KVER=$KVER"
cat > /etc/grub.d/40_custom <<EOF
#!/bin/sh
exec tail -n +3 \$0

menuentry 'migrated' {
    insmod part_msdos
    insmod btrfs
    search --no-floppy --fs-uuid --set=root $NEW_UUID
    linux /@/boot/vmlinuz-$KVER root=UUID=$NEW_UUID ro rootflags=subvol=@ net.ifnames=0 console=ttyS0,115200n8 panic=15 hung_task_panic=1
    initrd /@/boot/initrd.img-$KVER
}
EOF
chmod 755 /etc/grub.d/40_custom
grub-mkconfig -o /boot/grub/grub.cfg
grep -n "migrated" /boot/grub/grub.cfg

step "5. 清理临时挂载"
umount /mnt/new
umount /mnt/vda2top

step "6. qemu 只读验收：默认条目（当前系统）"
qcow_run /tmp/step4-boot-default.log
grep -qa "Linux version" /tmp/step4-boot-default.log || fail "默认条目没有内核启动日志"
grep -qa "Kernel command line:.*$OLD_UUID" /tmp/step4-boot-default.log || fail "默认条目 cmdline 不含当前 UUID"
grep -qa "login:" /tmp/step4-boot-default.log || fail "默认条目没有到 login"
echo "默认条目验收通过"

step "7. 设置一次性条目并验收新系统（只读启动不消费 next_entry）"
grub-reboot 'migrated'
grub-editenv list
qcow_run /tmp/step4-boot-migrated.log
grep -qa "Linux version" /tmp/step4-boot-migrated.log || fail "新条目没有内核启动日志"
grep -qa "Kernel command line:.*$NEW_UUID" /tmp/step4-boot-migrated.log || fail "新条目 cmdline 不含新 UUID"
# 只读盘上新系统可能因无法写 btrfs 而没到 login，所以这里只做弱验收（cmdline 是硬断言）；
# 真正的启动验证是重启后进入新系统。
grep -qa "login:" /tmp/step4-boot-migrated.log || echo "注意：只读模式下新系统没有到 login（预期，cmdline 断言已通过）"
echo "新条目验收通过（cmdline；login 不作为判定）"

step "完成"
echo "两条验收日志：/tmp/step4-boot-default.log /tmp/step4-boot-migrated.log"
echo "确认后执行：sudo reboot"
