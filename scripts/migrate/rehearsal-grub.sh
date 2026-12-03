#!/bin/bash
# 假盘彩排：在 sid 里用 qcow2 + qemu-nbd 模拟"单分区 btrfs + grub-pc"的安装与启动。
# 验证的内容：grub-install 写 MBR/core.img、grub-mkconfig 生成可启动的 grub.cfg、
# grub-reboot 一次性条目被消费后回到默认、只读盘上 grub 能完成启动（生产验收用同一方式）。
# chroot 的根必须是挂载点本身，grub-probe 才能在 /proc/mounts 里看到设备：把假盘子卷 @
# bind 到 $ROOT 再 chroot，与 Debian installer 的 /target 布局相同。grub-editenv 仅在
# 默认路径 /boot/grub/grubenv 上启用 btrfs 外部环境块机制，所以 grub-reboot 必须在 chroot 里跑。
# 全程只操作 /tmp 下的假盘，不碰 /dev/vda。日志和假盘跑完保留在 /tmp/grub-rehearsal/。
# 用法：sudo bash rehearsal-grub.sh
set -euo pipefail
WORK=/tmp/grub-rehearsal
DISK=$WORK/disk.qcow2
MNT=$WORK/mnt
ROOT=$WORK/root
C="chroot $ROOT /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin"
mkdir -p "$WORK"
step() { echo; echo "===== $* ====="; }
fail() { echo "FAIL: $*"; exit 1; }

cleanup_nbd() {
  # 先卸 chroot 的 bind 挂载与子卷，再断开 nbd；重复执行无害
  for m in "$ROOT/run" "$ROOT/sys" "$ROOT/proc" "$ROOT/dev" "$ROOT" "$MNT"; do
    mountpoint -q "$m" && umount "$m" || true
  done
  qemu-nbd -d /dev/nbd0 2>/dev/null || true
}
trap cleanup_nbd EXIT

nbd_connect() {
  modprobe nbd max_part=8
  qemu-nbd -c /dev/nbd0 --format=qcow2 "$DISK"
}

nbd_up() {
  nbd_connect
  blockdev --rereadpt /dev/nbd0
  mount /dev/nbd0p1 "$MNT"
  mkdir -p "$ROOT"
  mount --bind "$MNT/@" "$ROOT"
  for d in dev proc sys run; do mount --bind "/$d" "$ROOT/$d"; done
}

nbd_down() {
  for d in run sys proc dev; do mountpoint -q "$ROOT/$d" && umount "$ROOT/$d" || true; done
  mountpoint -q "$ROOT" && umount "$ROOT" || true
  umount "$MNT"
  qemu-nbd -d /dev/nbd0
}

# ---------- 1. 建 8GiB qcow2 假盘，单分区（扇区 2048 到盘尾），与生产目标布局一致 ----------
step "1. 建假盘与单分区"
rm -rf "$WORK"
mkdir -p "$MNT" "$ROOT"
qemu-img create -f qcow2 "$DISK" 8G >/dev/null
nbd_connect
printf 'label: dos\nstart=2048, type=83, bootable\n' | sfdisk /dev/nbd0 >/dev/null
blockdev --rereadpt /dev/nbd0 || partx -u /dev/nbd0
[ -b /dev/nbd0p1 ] || fail "分区 /dev/nbd0p1 没有出现"
sfdisk -d /dev/nbd0

# ---------- 2. btrfs 与子卷 ----------
step "2. mkfs.btrfs 与子卷"
mkfs.btrfs -L sidrehearsal -f /dev/nbd0p1 >/dev/null
mount /dev/nbd0p1 "$MNT"
btrfs subvolume create "$MNT/@" "$MNT/@home" "$MNT/@snapshots" >/dev/null

# ---------- 3. 复制当前系统 ----------
step "3. 复制当前系统到假盘"
NEW_UUID=$(blkid -s UUID -o value /dev/nbd0p1)
OLD_UUID=$(findmnt -n -o UUID -T /)
echo "old_uuid=$OLD_UUID new_uuid=$NEW_UUID"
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

# ---------- 4. fstab 换成假盘 UUID ----------
step "4. fstab 替换 UUID"
sed -i "s/$OLD_UUID/$NEW_UUID/g" "$MNT/@/etc/fstab"
grep -n "UUID" "$MNT/@/etc/fstab"

# ---------- 5. grub 配置：主文件保持包模板，本机定制写 /etc/default/grub.d/ ----------
# 与生产一致：/etc/default/grub 由 grub-pc 装包时的 ucf 生成（这里复制模板模拟），
# 本机参数放 drop-in，包升级更新模板时不会与本地修改冲突。
# GRUB_TERMINAL=serial 是启动必需：平台 VM 没有显卡，gfxterm 会在无 VGA 的 SeaBIOS 上卡死。
step "5. 写 /etc/default/grub.d/99-serial.cfg"
cp /usr/share/grub/default/grub "$MNT/@/etc/default/grub"
mkdir -p "$MNT/@/etc/default/grub.d"
cat > "$MNT/@/etc/default/grub.d/99-serial.cfg" <<'EOF'
# 平台 VM 域没有显卡，GRUB 默认的 gfxterm 会初始化图形终端并卡死，必须用串口终端。
GRUB_TERMINAL="serial"
GRUB_SERIAL_COMMAND="serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1"
GRUB_CMDLINE_LINUX_DEFAULT=""
GRUB_CMDLINE_LINUX="net.ifnames=0 console=ttyS0,115200n8"
EOF

# ---------- 6. chroot 里 grub-install 与 grub-mkconfig ----------
step "6. chroot 安装 grub"
mkdir -p "$ROOT"
mount --bind "$MNT/@" "$ROOT"
for d in dev proc sys run; do mount --bind "/$d" "$ROOT/$d"; done
$C grub-install --target=i386-pc /dev/nbd0
$C grub-mkconfig -o /boot/grub/grub.cfg
echo "--- 内核命令行检查"
grep -q "quiet" "$ROOT/boot/grub/grub.cfg" && fail "grub.cfg 里仍有 quiet" || true
grep -q "net.ifnames=0" "$ROOT/boot/grub/grub.cfg" || fail "缺少 net.ifnames=0（drop-in 未生效）"
grep -q "console=ttyS0" "$ROOT/boot/grub/grub.cfg" || fail "缺少 console=ttyS0（drop-in 未生效）"
grep -q "terminal_output serial" "$ROOT/boot/grub/grub.cfg" || fail "缺少 serial 终端（无 VGA 时会卡死）"
grep -q "rootflags=subvol=@" "$ROOT/boot/grub/grub.cfg" || fail "缺少自动推断的 rootflags=subvol=@"
grep -nE "net.ifnames|console=ttyS0|rootflags=subvol" "$ROOT/boot/grub/grub.cfg" | head -3
echo "--- env_block 段与菜单"
grep -nE "env_block|^menuentry" "$ROOT/boot/grub/grub.cfg" | head -8

step "7. 解析菜单项"
ENTRY=$($C bash -c "grep -m1 \"^menuentry '\" /boot/grub/grub.cfg | sed \"s/^menuentry '\\([^']*\\)'.*/\\1/\"")
[ -n "$ENTRY" ] || fail "没有解析到菜单项"
echo "entry=[$ENTRY]"

# ---------- 8. 第一次 qemu 启动（默认条目） ----------
# qemu 一律 -machine q35 -vga none：平台 DMI 是 Q35，且域里没有显卡，gfxterm 在这种
# 环境下会卡死（2026-12-02 真机事故），验收必须模拟无 VGA。
step "8. qemu 启动：默认条目"
nbd_down
timeout 60 qemu-system-x86_64 -enable-kvm -m 2G -cpu host -smp 4 \
  -machine q35 -vga none \
  -drive file="$DISK",if=virtio,format=qcow2 -nic none -nographic > "$WORK/boot1.log" 2>&1 || true
grep -q "Linux version" "$WORK/boot1.log" && echo "boot1: 内核启动日志已出现" || fail "boot1 没有内核启动日志"
grep -q "terminal_output serial" "$WORK/boot1.log" && echo "boot1: grub 菜单已输出到串口" || true

# ---------- 9. grub-reboot 一次性条目：设置后启动一次，确认 next_entry 被消费 ----------
step "9. grub-reboot 一次性条目"
nbd_up
$C grub-reboot "$ENTRY"
$C grub-editenv list
echo "--- 外部环境块（分区内 256KiB）"
dd if=/dev/nbd0p1 bs=512 skip=512 count=1 2>/dev/null | head -c 64 | od -c | head -3
nbd_down
timeout 40 qemu-system-x86_64 -enable-kvm -m 2G -cpu host -smp 4 \
  -machine q35 -vga none \
  -drive file="$DISK",if=virtio,format=qcow2 -nic none -nographic > "$WORK/boot2.log" 2>&1 || true
grep -qa "sparse file not allowed" "$WORK/boot2.log" && fail "grub 写外部环境块失败（sparse）" || true
grep -q "Linux version" "$WORK/boot2.log" && echo "boot2: 内核启动日志已出现" || fail "boot2 没有内核启动日志"
nbd_up
LIST=$($C grub-editenv list)
echo "启动一次后 grubenv: [$LIST]"
# grub 的 save_env 把 next_entry 置为空值而不是删除变量，所以判断"是否还有非空值"
grep -qE "next_entry=.+" <<<"$LIST" && fail "next_entry 没有被消费（仍有值）" || echo "next_entry 已消费：一次性条目成立"
nbd_down

# ---------- 10. 只读盘验收（模拟生产 qemu 只读测试） ----------
step "10. 只读启动验收"
timeout 40 qemu-system-x86_64 -enable-kvm -m 2G -cpu host -smp 4 \
  -machine q35 -vga none \
  -drive file="$DISK",if=virtio,format=qcow2,readonly=on -nic none -nographic > "$WORK/boot-ro.log" 2>&1 || true
grep -q "Linux version" "$WORK/boot-ro.log" && echo "只读验收: 内核启动日志已出现" || fail "只读验收没有内核启动日志"

step "全部通过"
echo "假盘与日志保留在 $WORK"
