#!/bin/bash
# 迁移彩排：在假盘上完整模拟阶段 7 步骤 4-5。
# 假盘 8GiB 两分区：p1 2GiB（模拟 vda1 Ubuntu 占位）、p2 ~6GiB（模拟 vda2，@ 复制当前系统）。
# 验证：删 p1 建新分区、btrfs send/receive 迁移、40_custom 一次性条目切换、坏条目 panic
# 自动回退到默认条目、删 p2 后在线扩到整盘（sfdisk --no-reread + partx -u + btrfs resize）。
# qemu 一律 -machine q35 -vga none：平台 VM 域没有显卡，grub 的 gfxterm 会初始化图形终端
# 并在无 VGA 的 SeaBIOS 上卡死（2026-12-02 真机事故的根因），验收必须模拟无显卡环境。
# 全程只操作 /tmp 下的假盘，不碰 /dev/vda。日志与假盘跑完保留在 /tmp/grub-rehearsal-migrate/。
# 用法：sudo bash rehearsal-migrate.sh
set -euo pipefail
WORK=/tmp/grub-rehearsal-migrate
DISK=$WORK/disk.qcow2
MNT=$WORK/mnt          # p2 顶层（当前系统）
ROOT=$WORK/root        # p2/@ bind，chroot 当前系统
NEW=$WORK/new          # p1 新分区顶层
NEWROOT=$WORK/newroot  # 新分区 @ bind，chroot 新系统
C="chroot $ROOT /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin"
N="chroot $NEWROOT /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin"
mkdir -p "$WORK"
step() { echo; echo "===== $* ====="; }
fail() { echo "FAIL: $*"; exit 1; }

umount_chroot() {
  local r=$1
  for d in run sys proc dev; do mountpoint -q "$r/$d" && umount "$r/$d" || true; done
  mountpoint -q "$r" && umount "$r" || true
}
cleanup() {
  umount_chroot "$NEWROOT"
  umount_chroot "$ROOT"
  for m in "$NEW" "$MNT"; do mountpoint -q "$m" && umount "$m" || true; done
  qemu-nbd -d /dev/nbd0 2>/dev/null || true
}
trap cleanup EXIT

nbd_connect() {
  modprobe nbd max_part=8
  # 上次连接可能残留半死 socket（qemu-nbd -d 报告 disconnected 但设备仍在运行），
  # 重连会失败或之后所有 I/O 报错；先确认设备 pid 为空，残留就强制重置 nbd 模块
  if [ -n "$(cat /sys/block/nbd0/pid 2>/dev/null)" ]; then
    qemu-nbd -d /dev/nbd0 2>/dev/null || true
    sleep 1
    if [ -n "$(cat /sys/block/nbd0/pid 2>/dev/null)" ]; then
      rmmod nbd 2>/dev/null || fail "nbd 设备残留且无法重置"
      modprobe nbd max_part=8
    fi
  fi
  qemu-nbd -c /dev/nbd0 --format=qcow2 "$DISK"
  sleep 1
  blockdev --rereadpt /dev/nbd0 2>/dev/null || partx -u /dev/nbd0
}
nbd_down() {
  umount_chroot "$NEWROOT"
  umount_chroot "$ROOT"
  for m in "$NEW" "$MNT"; do mountpoint -q "$m" && umount "$m" || true; done
  qemu-nbd -d /dev/nbd0 2>/dev/null || true
  # 等设备完全释放，残留的半死连接会让下一次连接之后的所有 I/O 报错
  for i in $(seq 1 10); do
    [ -z "$(cat /sys/block/nbd0/pid 2>/dev/null)" ] && break
    sleep 0.5
  done
}
mount_p2() {
  mount /dev/nbd0p2 "$MNT"
  mkdir -p "$ROOT"
  mount --bind "$MNT/@" "$ROOT"
  for d in dev proc sys run; do mount --bind "/$d" "$ROOT/$d"; done
}
mount_newroot() {
  mkdir -p "$NEWROOT"
  mount --bind "$NEW/@" "$NEWROOT"
  for d in dev proc sys run; do mount --bind "/$d" "$NEWROOT/$d"; done
}
# run_qemu LOGFILE SECONDS：qemu 全程无 VGA，串口是唯一输出
run_qemu() {
  local log=$1 secs=$2
  timeout "$secs" qemu-system-x86_64 -enable-kvm -m 2G -cpu host -smp 4 \
    -machine q35 -vga none \
    -drive file="$DISK",if=virtio,format=qcow2 -nic none -nographic > "$log" 2>&1 || true
}

# ---------- 1. 建假盘：p1 2GiB 模拟 Ubuntu 分区，p2 6GiB 模拟当前系统 ----------
step "1. 建假盘（p1 2GiB + p2 6GiB）"
rm -rf "$WORK"
mkdir -p "$MNT" "$NEW" "$NEWROOT" "$ROOT"
qemu-img create -f qcow2 "$DISK" 8G >/dev/null
nbd_connect
printf 'label: dos\nstart=2048, size=4194304, type=83\nstart=4196352, type=83\n' | sfdisk /dev/nbd0 >/dev/null
blockdev --rereadpt /dev/nbd0 || partx -u /dev/nbd0
[ -b /dev/nbd0p1 ] || fail "p1 不存在"
[ -b /dev/nbd0p2 ] || fail "p2 不存在"
sfdisk -d /dev/nbd0

# ---------- 2. p2 建 btrfs 并复制当前系统（模拟已提交的 sid） ----------
step "2. p2 建 btrfs 并复制当前系统"
mkfs.btrfs -L current -f /dev/nbd0p2 >/dev/null
mount /dev/nbd0p2 "$MNT"
btrfs subvolume create "$MNT/@" "$MNT/@home" "$MNT/@snapshots" >/dev/null
OLD_UUID=$(findmnt -n -o UUID -T /)
P2_UUID=$(blkid -s UUID -o value /dev/nbd0p2)
echo "本机 UUID=$OLD_UUID p2 UUID=$P2_UUID"
rsync -aHAX --numeric-ids -x \
  --exclude=/proc --exclude=/sys --exclude=/dev --exclude=/run --exclude=/mnt --exclude=/media \
  --exclude=/tmp --exclude=/var/tmp --exclude=/var/cache --exclude=/home --exclude=/.snapshots \
  --exclude='/mnt/share*' \
  / "$MNT/@/"
rsync -aHAX --numeric-ids /home/ "$MNT/@home/"
mkdir -p "$MNT/@/proc" "$MNT/@/sys" "$MNT/@/dev" "$MNT/@/run" "$MNT/@/tmp" "$MNT/@/var/tmp" \
  "$MNT/@/home" "$MNT/@/mnt" "$MNT/@/media" "$MNT/@/.snapshots"
chmod 1777 "$MNT/@/tmp" "$MNT/@/var/tmp"
chmod 755 "$MNT/@/home"
sed -i "s/$OLD_UUID/$P2_UUID/g" "$MNT/@/etc/fstab"
grep -n "UUID" "$MNT/@/etc/fstab"

# ---------- 3. p1 建 ext4，模拟 Ubuntu 占位 ----------
step "3. p1 建 ext4（Ubuntu 占位）"
mkfs.ext4 -F -L ubuntu /dev/nbd0p1 >/dev/null

# ---------- 4. p2 装 grub，模拟现状：MBR 引导 p2 的 @ ----------
step "4. p2 装 grub（与真机 2026-12-03 的 serial 配置一致）"
mkdir -p "$ROOT"
mount --bind "$MNT/@" "$ROOT"
for d in dev proc sys run; do mount --bind "/$d" "$ROOT/$d"; done
$C grub-install --target=i386-pc /dev/nbd0
mkdir -p "$ROOT/etc/default/grub.d"
cat > "$ROOT/etc/default/grub.d/99-serial.cfg" <<'EOF2'
# 平台 VM 域没有显卡，GRUB 默认的 gfxterm 会初始化图形终端并卡死，必须用串口终端。
GRUB_TERMINAL="serial"
GRUB_SERIAL_COMMAND="serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1"
GRUB_CMDLINE_LINUX_DEFAULT=""
GRUB_CMDLINE_LINUX="net.ifnames=0 console=ttyS0,115200n8"
EOF2
$C grub-mkconfig -o /boot/grub/grub.cfg

# ---------- 5. 基线验收：p2 系统能启动 ----------
step "5. 基线验收：q35 -vga none 启动 p2 系统"
nbd_down
run_qemu "$WORK/boot-baseline.log" 90
grep -qa "Linux version" "$WORK/boot-baseline.log" || fail "基线没有内核启动日志"
grep -qa "Kernel command line:.*$P2_UUID" "$WORK/boot-baseline.log" || fail "基线 cmdline 不含 p2 UUID"
grep -qa "login:" "$WORK/boot-baseline.log" || fail "基线没有到 login"
echo "基线启动通过"

# ---------- 6. 创建只读快照 ----------
step "6. 创建只读快照"
nbd_connect
mount_p2
btrfs subvolume snapshot -r "$MNT/@" "$MNT/@migrate" >/dev/null
btrfs subvolume snapshot -r "$MNT/@home" "$MNT/@home-migrate" >/dev/null
btrfs subvolume list "$MNT"

# ---------- 7. 删 p1 重建新分区（p2 保持挂载，模拟真机 vda2 是当前根） ----------
step "7. 删 p1 重建新分区"
sfdisk --no-reread --delete /dev/nbd0 1
printf 'start=2048, size=4194304, type=83\n' | sfdisk --no-reread --append /dev/nbd0
partx -u /dev/nbd0 || true
[ -b /dev/nbd0p1 ] || fail "新 p1 设备不存在"
sfdisk -d /dev/nbd0
# qemu-nbd 会话里删/建分区容易留下旧设备对象（内核 reread 因 p2 busy 失败），
# 重连一次让内核对磁盘上的新分区表做一次干净扫描；真机 virtio 没有这一层。
nbd_down
nbd_connect

# ---------- 8. 新分区 mkfs.btrfs 并接收迁移数据 ----------
step "8. 新分区 mkfs.btrfs 并接收迁移数据"
mount_p2
# p1 上还有 ext4 的旧签名（偏移 1024 的魔数），mkfs.btrfs 不会清它，
# 不清的话 blkid 探测会误判成 ext4，mount 无 -t 时会去挂 ext4 而失败
wipefs -a /dev/nbd0p1
mkfs.btrfs -L migrated -f /dev/nbd0p1
mount -t btrfs /dev/nbd0p1 "$NEW" || {
  echo "--- 诊断：mount 新分区失败"
  dmesg | tail -15
  blkid /dev/nbd0p1 || true
  echo "p1 start=$(cat /sys/block/nbd0/nbd0p1/start 2>/dev/null) size=$(cat /sys/block/nbd0/nbd0p1/size 2>/dev/null)"
  dd if=/dev/nbd0p1 iflag=direct bs=4096 skip=16 count=1 status=none | od -A d -c | head -5 || true
  fail "mount 新分区失败"
}
btrfs send "$MNT/@migrate" | btrfs receive "$NEW"
btrfs send "$MNT/@home-migrate" | btrfs receive "$NEW"
btrfs subvolume create "$NEW/@snapshots" >/dev/null
# 接收来的子卷带 received_uuid，不能直接 ro false；对它们做快照得到可写子卷再删掉原卷
btrfs subvolume snapshot "$NEW/@migrate" "$NEW/@" >/dev/null
btrfs subvolume delete "$NEW/@migrate" >/dev/null
btrfs subvolume snapshot "$NEW/@home-migrate" "$NEW/@home" >/dev/null
btrfs subvolume delete "$NEW/@home-migrate" >/dev/null
NEW_UUID=$(blkid -s UUID -o value /dev/nbd0p1)
sed -i "s/$P2_UUID/$NEW_UUID/g" "$NEW/@/etc/fstab"
grep -n "UUID" "$NEW/@/etc/fstab"

# ---------- 9. 当前系统加 40_custom 一次性条目并 grub-reboot ----------
step "9. 写 40_custom 并 grub-reboot"
KVER=$(basename "$(ls -1 /boot/vmlinuz-* | sort -V | tail -1)")
KVER=${KVER#vmlinuz-}
echo "KVER=$KVER"
cat > "$ROOT/etc/grub.d/40_custom" <<EOF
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
chmod 755 "$ROOT/etc/grub.d/40_custom"
$C grub-mkconfig -o /boot/grub/grub.cfg
grep -n "migrated" "$ROOT/boot/grub/grub.cfg" || fail "grub.cfg 里没有新条目"
$C grub-reboot 'migrated'
$C grub-editenv list

# ---------- 10. 一次性条目切换启动新系统 ----------
step "10. 切换启动新系统"
nbd_down
run_qemu "$WORK/boot-migrated.log" 90
grep -qa "Linux version" "$WORK/boot-migrated.log" || fail "新系统没有内核启动日志"
grep -qa "Kernel command line:.*$NEW_UUID" "$WORK/boot-migrated.log" || fail "新系统 cmdline 不含新 UUID"
grep -qa "login:" "$WORK/boot-migrated.log" || fail "新系统没有到 login"
echo "新系统启动通过"
nbd_connect
mount_p2
LIST=$($C grub-editenv list)
echo "grubenv: $LIST"
grep -qE "next_entry=.+" <<<"$LIST" && fail "next_entry 没有被消费（仍有值）" || echo "next_entry 已消费"

# ---------- 11. 坏条目：内核 panic 自动回退到默认条目 ----------
step "11. 坏条目 panic 自动回退"
cat >> "$ROOT/etc/grub.d/40_custom" <<EOF

menuentry 'bad-entry' {
    insmod part_msdos
    insmod btrfs
    search --no-floppy --fs-uuid --set=root $NEW_UUID
    linux /@/boot/vmlinuz-$KVER root=UUID=deadbeef-0000-0000-0000-000000000000 ro rootflags=subvol=@ net.ifnames=0 console=ttyS0,115200n8 panic=15 hung_task_panic=1
    initrd /@/boot/initrd.img-$KVER
}
EOF
$C grub-mkconfig -o /boot/grub/grub.cfg
$C grub-reboot 'bad-entry'
$C grub-editenv list
nbd_down
run_qemu "$WORK/boot-bad.log" 150
grep -qa "Rebooting automatically" "$WORK/boot-bad.log" || grep -qa "Kernel panic" "$WORK/boot-bad.log" || fail "坏条目没有触发 panic 重启"
CNT=$(grep -ca "Linux version" "$WORK/boot-bad.log")
echo "Linux version 出现 $CNT 次"
[ "$CNT" -ge 2 ] || fail "没有自动回到默认条目（Linux version 只出现 $CNT 次）"
grep -a "Kernel command line" "$WORK/boot-bad.log" | tail -1 | grep -qa "$P2_UUID" || fail "回退后启动的不是 p2 系统"
grep -qa "login:" "$WORK/boot-bad.log" || fail "回退后的系统没有到 login"
echo "panic 自动回退通过"

# ---------- 12. 检查消费，模拟步骤 5：新系统里 grub-install 与 grubenv 重建 ----------
step "12. 模拟步骤 5：新系统 grub-install、grub-editenv create、grub-mkconfig"
nbd_connect
mount_p2
LIST=$($C grub-editenv list)
echo "grubenv: $LIST"
grep -qE "next_entry=.+" <<<"$LIST" && fail "坏条目启动后 next_entry 没有被消费" || true
umount_chroot "$ROOT"
mountpoint -q "$MNT" && umount "$MNT" || true
mount /dev/nbd0p1 "$NEW"
mount_newroot
$N grub-install --target=i386-pc /dev/nbd0
$N grub-editenv create
$N grub-mkconfig -o /boot/grub/grub.cfg
grep -q "$NEW_UUID" "$NEWROOT/boot/grub/grub.cfg" || fail "新系统 grub.cfg 没有新 UUID"
grep -q "terminal_output serial" "$NEWROOT/boot/grub/grub.cfg" || fail "新系统 grub.cfg 缺少 serial 终端"
grep -q "rootflags=subvol=@" "$NEWROOT/boot/grub/grub.cfg" || fail "新系统 grub.cfg 缺少自动推断的 rootflags"
dd if=/dev/nbd0p1 bs=512 skip=512 count=1 status=none | head -c 30 | grep -q "GRUB Environment Block" \
  && echo "新分区环境块已初始化" || fail "新分区环境块未初始化"
umount_chroot "$NEWROOT"

# ---------- 13. 删 p2，扩 p1 到盘尾（只写分区表） ----------
step "13. 删 p2、扩 p1 到盘尾（写分区表）"
sfdisk --no-reread --delete /dev/nbd0 2
printf 'label: dos\nstart=2048, type=83, bootable\n' | sfdisk --no-reread /dev/nbd0
partx -u /dev/nbd0 || true
sfdisk -d /dev/nbd0
echo "注意：p1 此时挂着（模拟真机 vda1 是根），partx 在线更新会因 busy 失败；"
echo "真机靠重启让内核重新扫描分区表，文件系统 resize 放到重启后做"
umount "$NEW"

# ---------- 14. 最终验收（分区已扩到盘尾，文件系统仍是原大小）：系统能启动 ----------
step "14. 单分区系统启动验收（文件系统尚未 resize）"
qemu-nbd -d /dev/nbd0 2>/dev/null || true
run_qemu "$WORK/boot-final.log" 90
grep -qa "Linux version" "$WORK/boot-final.log" || fail "单分区系统没有内核启动日志"
grep -qa "Kernel command line:.*$NEW_UUID" "$WORK/boot-final.log" || fail "单分区系统 cmdline 不含新 UUID"
grep -qa "login:" "$WORK/boot-final.log" || fail "单分区系统没有到 login"
echo "单分区系统启动通过"

# ---------- 15. 重启后重新扫描分区表，btrfs 扩到整盘 ----------
step "15. btrfs resize 到整盘（模拟真机重启后执行）"
nbd_connect
mount -t btrfs /dev/nbd0p1 "$NEW"
btrfs filesystem resize max "$NEW"
btrfs filesystem show "$NEW" | head -5
btrfs filesystem show "$NEW" | grep -q "size 8.00GiB" || fail "resize 后设备大小不是整盘"
echo "resize 到整盘通过"
umount "$NEW"

# ---------- 16. resize 后再启动验收 ----------
step "16. resize 后再启动验收"
qemu-nbd -d /dev/nbd0 2>/dev/null || true
run_qemu "$WORK/boot-final2.log" 90
grep -qa "Kernel command line:.*$NEW_UUID" "$WORK/boot-final2.log" || fail "resize 后启动 cmdline 不对"
grep -qa "login:" "$WORK/boot-final2.log" || fail "resize 后没有到 login"
echo "resize 后启动通过"

step "全部通过"
echo "假盘与日志保留在 $WORK"
